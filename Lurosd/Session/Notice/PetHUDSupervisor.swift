import CAppXPC
import Darwin
import Dispatch
import Foundation
import LurosCore
import LurosProtocol

/// Supervises the standalone desktop pet HUD child process from `lurosd-session`.
///
/// Spawning `--pet-hud` / `--pet-hud-touch` here with `POSIX_SPAWN_SETSID` and
/// `SpawnIdentity.mobile` places the HUD outside the foreground app's RunningBoard
/// coalition so lock-screen transitions do not suspend or kill it. Does not add to
/// `WorkReport.activeTasks`, allowing `lurosd` to idle-exit normally.
final class PetHUDSupervisor: @unchecked Sendable {
    private let installRoot: String
    private let home: String
    private let desiredStateURL: URL
    private let lockPath: String
    private let queue = DispatchQueue(label: "com.fluoxetine.lurosd.pet-hud-supervisor")

    private var controlToken: Int32 = 0
    private var lockToken: Int32 = 0
    private var blankToken: Int32 = 0
    private var observingControl = false
    private var observingLock = false
    private var observingBlank = false
    private var stopped = false

    private var isLocked = false
    private var isBlanked = false
    private var lastSpawnAttempt: Date = .distantPast
    private var recentRespawnDates: [Date] = []

    init(installRoot: String, home: String, dataRoot: URL) {
        self.installRoot = installRoot
        self.home = home
        self.desiredStateURL = dataRoot.appendingPathComponent(PetHUDPaths.desiredStateFileName)
        self.lockPath = LurosControlDirectory.entry(
            LurosControlDirectory.petHUDLockName,
            home: home,
            uid: WorkerRole.mobileUID
        )
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            registerObservers()
            reconcileOnQueue(reason: "startup")
        }
    }

    func stopObserving() {
        queue.sync {
            stopped = true
            if observingControl {
                notify_cancel(controlToken)
                observingControl = false
            }
            if observingLock {
                notify_cancel(lockToken)
                observingLock = false
            }
            if observingBlank {
                notify_cancel(blankToken)
                observingBlank = false
            }
        }
    }

    private func registerObservers() {
        guard !observingControl else { return }

        var cToken: Int32 = 0
        if notify_register_dispatch(
            PetHUDPaths.controlNotification,
            &cToken,
            queue
        ) { [weak self] _ in
            self?.reconcileOnQueue(reason: "control")
        } == NOTIFY_STATUS_OK {
            controlToken = cToken
            observingControl = true
        }

        var lToken: Int32 = 0
        if notify_register_dispatch(
            "com.apple.springboard.lockstate",
            &lToken,
            queue
        ) { [weak self] token in
            var value: UInt64 = 0
            notify_get_state(token, &value)
            self?.handleLockChange(locked: value != 0)
        } == NOTIFY_STATUS_OK {
            lockToken = lToken
            observingLock = true
            var initial: UInt64 = 0
            notify_get_state(lToken, &initial)
            isLocked = (initial != 0)
        }

        var bToken: Int32 = 0
        if notify_register_dispatch(
            "com.apple.springboard.hasBlankedScreen",
            &bToken,
            queue
        ) { [weak self] token in
            var value: UInt64 = 0
            notify_get_state(token, &value)
            self?.handleBlankChange(blanked: value != 0)
        } == NOTIFY_STATUS_OK {
            blankToken = bToken
            observingBlank = true
            var initial: UInt64 = 0
            notify_get_state(bToken, &initial)
            isBlanked = (initial != 0)
        }
    }

    private func handleLockChange(locked: Bool) {
        isLocked = locked
        guard !locked, !isBlanked, !stopped else { return }
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.reconcileOnQueue(reason: "unlock")
        }
    }

    private func handleBlankChange(blanked: Bool) {
        isBlanked = blanked
        guard !blanked, !isLocked, !stopped else { return }
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.reconcileOnQueue(reason: "unblank")
        }
    }

    private func readDesiredState() -> PetHUDDesiredState? {
        // persisted-read: transient desired-state intent written by the app/HUD and never overwritten with empty state.
        guard let data = try? Data(contentsOf: desiredStateURL) else { return nil }
        return try? JSONDecoder().decode(PetHUDDesiredState.self, from: data)
    }

    private func isHUDRunning() -> Bool {
        let fd = open(lockPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    private func resolveHUDExecutable() -> String? {
        let base = installRoot == "/" ? "/Applications/Luros.app/Luros" : installRoot + "/Applications/Luros.app/Luros"
        guard let canonical = canonicalPath(base), isRootOwnedExecutable(canonical) else {
            return nil
        }
        return canonical
    }

    private func reconcileOnQueue(reason: String) {
        guard !stopped else { return }
        guard let desired = readDesiredState(), desired.enabled else { return }
        if isHUDRunning() { return }
        if reason != "control" && (isLocked || isBlanked) { return }

        let now = Date()
        if reason != "control", now.timeIntervalSince(lastSpawnAttempt) < 1.2 {
            return
        }
        lastSpawnAttempt = now

        guard let executable = resolveHUDExecutable() else {
            NSLog("lurosd-session: pet-hud executable not trusted or missing")
            return
        }

        do {
            let pid = try spawnHUDProcess(executable: executable, interactive: desired.interactive)
            NSLog("lurosd-session: spawned pet-hud pid=%d interactive=%d reason=%@", pid, desired.interactive ? 1 : 0, reason)
            reapWhenExited(pid, queue: queue) { [weak self] status in
                self?.handleChildExit(pid: pid, waitStatus: status)
            }
        } catch {
            NSLog("lurosd-session: failed to spawn pet-hud (%@)", String(describing: error))
        }
    }

    private func handleChildExit(pid: pid_t, waitStatus: Int32) {
        guard !stopped else { return }
        // Clean exit (exit code 0, e.g. user tapped "Close Pet HUD" or switched mode): do not auto-respawn.
        let exitedNormally = (waitStatus & 0x7f) == 0
        let exitCode = (waitStatus >> 8) & 0xff
        if exitedNormally && exitCode == 0 {
            recentRespawnDates.removeAll()
            return
        }

        NSLog("lurosd-session: pet-hud pid=%d exited abnormally (status=%d)", pid, waitStatus)
        guard !isLocked && !isBlanked else { return }
        guard let desired = readDesiredState(), desired.enabled else { return }

        let now = Date()
        recentRespawnDates = recentRespawnDates.filter { now.timeIntervalSince($0) < 30.0 }
        guard recentRespawnDates.count < 4 else {
            NSLog("lurosd-session: pet-hud respawn throttled after 4 rapid exits")
            return
        }
        recentRespawnDates.append(now)

        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.reconcileOnQueue(reason: "crash-recovery")
        }
    }

    private func spawnHUDProcess(executable: String, interactive: Bool) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        for fd: Int32 in 0 ... 2 {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }

        var everySignal = sigset_t()
        var noSignal = sigset_t()
        sigfillset(&everySignal)
        sigemptyset(&noSignal)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        posix_spawnattr_setsigmask(&attributes, &noSignal)

        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)
            | app_posix_spawn_setsid_flag()
        posix_spawnattr_setflags(&attributes, flags)

        let identity = SpawnIdentity.mobile
        var groups = [identity.gid]
        let groupErr = spawnSetGroups(&attributes, 1, &groups, identity.uid)
        if groupErr != 0 { throw SpawnError.failed }
        let gidErr = spawnSetGID(&attributes, identity.gid)
        if gidErr != 0 { throw SpawnError.failed }
        let uidErr = spawnSetUID(&attributes, identity.uid)
        if uidErr != 0 { throw SpawnError.failed }

        let tmpDir = LurosControlDirectory.ensureTemporaryDirectory(home: home)
            ?? (installRoot == "/" ? "/tmp" : installRoot + "/var/tmp")
        let args = [executable, interactive ? "--pet-hud-touch" : "--pet-hud"]
        let env = [
            "HOME=\(home)",
            "TMPDIR=\(LurosControlDirectory.temporaryDirectoryEnvironmentValue(tmpDir))",
            "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        ]

        var pid: pid_t = 0
        let status = Self.withCStrings(args) { argv in
            Self.withCStrings(env) { envp in
                posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            }
        }
        guard status == 0 else {
            NSLog("lurosd-session: posix_spawn pet-hud failed: %d (%s)", status, strerror(status))
            throw SpawnError.failed
        }

        do {
            try verifyDropped(pid, to: identity)
        } catch {
            var ignored: Int32 = 0
            waitpid(pid, &ignored, 0)
            throw error
        }
        return pid
    }

    private static func withCStrings<T>(
        _ strings: [String],
        _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T
    ) -> T {
        var pointers = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
