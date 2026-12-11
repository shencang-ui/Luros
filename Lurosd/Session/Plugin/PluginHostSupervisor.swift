import CAppXPC
import Darwin
import Dispatch
import Foundation
import LurosCore
import LurosProtocol

/// Supervises the standalone mobile JS plugin host process (`Luros --plugin-host`)
/// from `lurosd-session`.
///
/// Runs as `mobile` in its own session (`POSIX_SPAWN_SETSID`) so background plugin
/// services survive app suspension and plugin crashes never affect `lurosd` or the UI.
/// Does not count toward `WorkReport.activeTasks`, preserving `lurosd` idle exit.
final class PluginHostSupervisor: @unchecked Sendable {
    private let installRoot: String
    private let home: String
    private let stateURL: URL
    private let lockPath: String
    private let socketPath: String
    private let queue = DispatchQueue(label: "com.fluoxetine.lurosd.plugin-host-supervisor")

    private var controlToken: Int32 = 0
    private var observingControl = false
    private var stopped = false
    private var currentPID: pid_t?
    private var lastSpawnAttempt: Date = .distantPast
    private var recentRespawnDates: [Date] = []

    init(installRoot: String, home: String, dataRoot: URL) {
        self.installRoot = installRoot
        self.home = home
        let pluginsDir = dataRoot.appendingPathComponent(PluginPaths.directoryName, isDirectory: true)
        self.stateURL = pluginsDir.appendingPathComponent(PluginPaths.stateFileName)
        let uid = UInt32(WorkerRole.mobileUID)
        self.lockPath = PluginPaths.lockPath(home: home, uid: uid)
        self.socketPath = PluginPaths.socketPath(home: home, uid: uid)
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            registerObservers()
            reconcileOnQueue(forceStart: false, reason: "startup")
        }
    }

    func stopObserving() {
        queue.sync {
            stopped = true
            if observingControl {
                notify_cancel(controlToken)
                observingControl = false
            }
        }
    }

    func status() -> PluginHostStatusResponse {
        queue.sync {
            let running = isHostRunning()
            if !running {
                currentPID = nil
            }
            return PluginHostStatusResponse(
                running: running,
                pid: running ? currentPID : nil,
                socketPath: socketPath
            )
        }
    }

    func ensure(forceStart: Bool) -> PluginHostStatusResponse {
        queue.sync {
            reconcileOnQueue(forceStart: forceStart, reason: forceStart ? "ensure-force" : "ensure")
            let running = isHostRunning()
            return PluginHostStatusResponse(
                running: running,
                pid: running ? currentPID : nil,
                socketPath: socketPath
            )
        }
    }

    func restart() -> PluginHostStatusResponse {
        queue.sync {
            terminateExistingOnQueue()
            lastSpawnAttempt = .distantPast
            reconcileOnQueue(forceStart: true, reason: "restart")
            let running = isHostRunning()
            return PluginHostStatusResponse(
                running: running,
                pid: running ? currentPID : nil,
                socketPath: socketPath
            )
        }
    }

    private func registerObservers() {
        guard !observingControl else { return }
        var token: Int32 = 0
        if notify_register_dispatch(
            PluginPaths.controlNotification,
            &token,
            queue
        ) { [weak self] _ in
            self?.reconcileOnQueue(forceStart: false, reason: "control")
        } == NOTIFY_STATUS_OK {
            controlToken = token
            observingControl = true
        }
    }

    private func hasEnabledPlugins() -> Bool {
        // persisted-read: read-only check whether any plugin is enabled; never written back.
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(PluginRegistryState.self, from: data)
        else {
            return false
        }
        return state.hasEnabledPlugins
    }

    private func isHostRunning() -> Bool {
        let fd = open(lockPath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }

    private func terminateExistingOnQueue() {
        if let pid = currentPID, pid > 0 {
            kill(pid, SIGTERM)
            usleep(250_000)
            if isHostRunning() {
                kill(pid, SIGKILL)
                usleep(100_000)
            }
            currentPID = nil
        }
    }

    private func resolveExecutable() -> String? {
        let base = installRoot == "/" ? "/Applications/Luros.app/Luros" : installRoot + "/Applications/Luros.app/Luros"
        guard let canonical = canonicalPath(base), isRootOwnedExecutable(canonical) else {
            return nil
        }
        return canonical
    }

    private func reconcileOnQueue(forceStart: Bool, reason: String) {
        guard !stopped else { return }
        if isHostRunning() { return }
        if !forceStart && !hasEnabledPlugins() { return }

        let now = Date()
        if !forceStart && reason != "control" && now.timeIntervalSince(lastSpawnAttempt) < 1.2 {
            return
        }
        lastSpawnAttempt = now

        guard let executable = resolveExecutable() else {
            NSLog("lurosd-session: plugin-host executable not trusted or missing")
            return
        }

        do {
            let pid = try spawnHostProcess(executable: executable)
            currentPID = pid
            NSLog("lurosd-session: spawned plugin-host pid=%d reason=%@", pid, reason)
            reapWhenExited(pid, queue: queue) { [weak self] status in
                self?.handleChildExit(pid: pid, waitStatus: status)
            }
            // Wait briefly for lock/socket readiness so callers can connect immediately.
            for _ in 0 ..< 25 {
                if isHostRunning() && access(socketPath, F_OK) == 0 {
                    break
                }
                usleep(40_000)
            }
        } catch {
            NSLog("lurosd-session: failed to spawn plugin-host (%@)", String(describing: error))
        }
    }

    private func handleChildExit(pid: pid_t, waitStatus: Int32) {
        guard !stopped else { return }
        if currentPID == pid {
            currentPID = nil
        }
        let exitedNormally = (waitStatus & 0x7f) == 0
        let exitCode = (waitStatus >> 8) & 0xff
        if exitedNormally && exitCode == 0 {
            recentRespawnDates.removeAll()
            return
        }

        NSLog("lurosd-session: plugin-host pid=%d exited abnormally (status=%d)", pid, waitStatus)
        guard hasEnabledPlugins() else { return }

        let now = Date()
        recentRespawnDates = recentRespawnDates.filter { now.timeIntervalSince($0) < 30.0 }
        guard recentRespawnDates.count < 4 else {
            NSLog("lurosd-session: plugin-host respawn throttled after 4 rapid exits")
            return
        }
        recentRespawnDates.append(now)

        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.reconcileOnQueue(forceStart: false, reason: "crash-recovery")
        }
    }

    private func spawnHostProcess(executable: String) throws -> pid_t {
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
        if spawnSetGroups(&attributes, 1, &groups, identity.uid) != 0 { throw SpawnError.failed }
        if spawnSetGID(&attributes, identity.gid) != 0 { throw SpawnError.failed }
        if spawnSetUID(&attributes, identity.uid) != 0 { throw SpawnError.failed }

        let prefix = installRoot == "/" ? "" : installRoot
        let tmpDir = LurosControlDirectory.ensureTemporaryDirectory(home: home)
            ?? (prefix.isEmpty ? "/tmp" : prefix + "/var/tmp")
        let args = [executable, "--plugin-host"]
        let env = [
            "HOME=\(home)",
            "TMPDIR=\(LurosControlDirectory.temporaryDirectoryEnvironmentValue(tmpDir))",
            "LUROS_PREFIX=\(prefix)",
            "PATH=\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        ]

        var pid: pid_t = 0
        let status = Self.withCStrings(args) { argv in
            Self.withCStrings(env) { envp in
                posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
            }
        }
        guard status == 0 else {
            NSLog("lurosd-session: posix_spawn plugin-host failed: %d (%s)", status, strerror(status))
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
