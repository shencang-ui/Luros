import Darwin
import Foundation
import LurosCore

/// The directory the app, `lurosd-session`, `luros-agent`, the plugin host and
/// the desktop pet HUD share for local Unix domain sockets and single-instance
/// locks.
///
/// On roothide this lives inside the randomized bootstrap's mobile home
/// (`<jbroot>/var/mobile/.l.<uid>`), keeping every runtime socket and lock
/// inside `.jbroot-<16 hex>` and out of world-visible `/tmp` and `/var/tmp`.
/// On rootless it lives in `/var/mobile/.l.<uid>`, outside `/tmp` and
/// `/var/tmp` where sandboxed apps can stat entries.
///
/// A leading `/private` is stripped from `/private/var/...` (Darwin's
/// immutable `/var -> private/var` root symlink) so a roothide path is
/// 59 + 11 = 70 bytes for mobile's home and 94 bytes (+ NUL = 95 <= 104) for
/// `plugin-host.sock`, staying safely inside `sockaddr_un.sun_path` (104 bytes)
/// even for multi-digit UIDs. The path is derived at run time from the process's
/// own path or `home` and never persisted, so a roothide reboot that renames
/// `.jbroot-*` moves cleanly with the process.
public enum LurosControlDirectory {
    /// Short hidden directory prefix under mobile's home. Mirrored in
    /// `Luros/PetHUD/LurosControlDirectory.h` and checked by
    /// `Scripts/check-control-directory.py`.
    public static let token = ".l"

    public static let petHUDSocketName = "pet-hud.sock"
    public static let petHUDLockName = "pet-hud.lock"
    public static let pluginHostSocketName = "plugin-host.sock"
    public static let pluginHostLockName = "plugin-host.lock"

    /// Every entry name the control directory holds, and the only names
    /// legacy cleanup unlinks.
    public static let entryNames = [
        petHUDLockName,
        petHUDSocketName,
        pluginHostLockName,
        pluginHostSocketName,
    ]

    /// Single-instance lock filenames checked before legacy cleanup unlinks
    /// anything from an existing directory.
    public static let lockEntryNames = [
        petHUDLockName,
        pluginHostLockName,
    ]

    /// Legacy directories outside the bootstrap used by 1.0.x or experimental
    /// `/var/tmp` builds. Kept only so startup removes them safely.
    public static let legacyLocations: [(parent: String, token: String)] = [
        ("/tmp", "com.fluoxetine.luros"),
        ("/var/tmp", "com.fluoxetine.luros"),
        ("/var/tmp", ".c1f4a7d3"),
    ]

    /// Strips trailing slashes and a leading `/private` from `/private/var/...`
    /// so every process agrees on one short spelling that fits `sun_path`
    /// (104 bytes) on roothide.
    public static func normalizedHome(_ home: String) -> String {
        var trimmed = home
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        if trimmed.hasPrefix("/private/var/") || trimmed == "/private/var" {
            return String(trimmed.dropFirst("/private".count))
        }
        return trimmed
    }

    /// Mobile's home derived from this process's own bundle/executable path:
    /// `<jbroot>/var/mobile` on roothide, `/var/mobile` elsewhere.
    public static func processMobileHome() -> String {
        let bundlePath = Bundle.main.bundlePath
        if !bundlePath.isEmpty, BootstrapRootPath.containing(bundlePath) != nil {
            return normalizedHome(BootstrapRootPath.mobileHome(for: bundlePath))
        }
        if let executablePath = Bundle.main.executablePath,
           !executablePath.isEmpty,
           BootstrapRootPath.containing(executablePath) != nil
        {
            return normalizedHome(BootstrapRootPath.mobileHome(for: executablePath))
        }
        if let envHome = ProcessInfo.processInfo.environment["HOME"],
           BootstrapRootPath.containing(envHome) != nil
        {
            return normalizedHome(BootstrapRootPath.mobileHome(for: envHome))
        }
        return "/var/mobile"
    }

    public static func name(uid: UInt32) -> String {
        "\(token).\(uid)"
    }

    public static func path(home: String? = nil, uid: UInt32 = WorkerRole.mobileUID) -> String {
        let base = normalizedHome(home ?? processMobileHome())
        return "\(base)/\(name(uid: uid))"
    }

    /// One of `entryNames`, spelled in full under the resolved control directory.
    public static func entry(
        _ entry: String,
        home: String? = nil,
        uid: UInt32 = WorkerRole.mobileUID
    ) -> String {
        "\(path(home: home, uid: uid))/\(entry)"
    }

    /// Per-bootstrap temporary directory inside mobile's home (`<home>/tmp`),
    /// keeping `TMPDIR` inside `.jbroot-*` on roothide and out of `/tmp`.
    public static func temporaryDirectory(home: String? = nil) -> String {
        "\(normalizedHome(home ?? processMobileHome()))/tmp"
    }

    /// Formats a `TMPDIR` path with a trailing slash (matching Darwin's
    /// convention and shell helpers like `${TMPDIR:?}stage.XXXXXX`).
    public static func temporaryDirectoryEnvironmentValue(_ path: String) -> String {
        path.hasSuffix("/") ? path : path + "/"
    }

    /// Ensures `<home>/tmp` exists (created 0700 and owned by `uid`, or an
    /// existing real directory owned by `uid`, never following a symlink).
    /// Safe to call from both `root` (`lurosd`) and `mobile` (`Luros`).
    @discardableResult
    public static func ensureTemporaryDirectory(
        home: String? = nil,
        uid: UInt32 = WorkerRole.mobileUID,
        gid: UInt32 = WorkerRole.mobileGID
    ) -> String? {
        let dir = temporaryDirectory(home: home)
        let euid = geteuid()
        guard euid == 0 || euid == uid else { return nil }
        let created = mkdir(dir, 0o700) == 0
        if !created, errno != EEXIST {
            return nil
        }
        let fd = open(dir, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR
        else { return nil }
        if created, euid == 0 {
            guard fchown(fd, uid, gid) == 0,
                  fstat(fd, &info) == 0
            else { return nil }
        }
        guard info.st_uid == uid else { return nil }
        return dir
    }

    /// Makes the control directory when missing, and answers whether it may be
    /// used: a real directory owned by `uid`, mode 0700, opened with `O_NOFOLLOW`.
    public static func ensureDirectory(
        home: String? = nil,
        uid: UInt32 = WorkerRole.mobileUID
    ) -> Bool {
        guard geteuid() == uid else { return false }
        let dir = path(home: home, uid: uid)
        if mkdir(dir, 0o700) != 0, errno != EEXIST { return false }
        let directory = open(dir, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { return false }
        defer { close(directory) }
        var info = stat()
        return fstat(directory, &info) == 0
            && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == uid
            && info.st_mode & 0o077 == 0
    }

    /// Removes legacy directories left outside the bootstrap, best effort, once
    /// at each entry point (`Luros/main.swift` and `Lurosd/main.swift`).
    ///
    /// Never follows a symlink and never recurses: each candidate must be a
    /// real directory owned by `uid` containing only `entryNames`, unlinked
    /// individually with `unlinkat` before `rmdir`.
    @discardableResult
    public static func removeLegacyDirectories(uid: UInt32 = WorkerRole.mobileUID) -> Bool {
        var removedAny = false
        for legacy in legacyLocations {
            let legacyPath = "\(legacy.parent)/\(legacy.token).\(uid)"
            if removeKnownDirectory(at: legacyPath, expectedUID: uid) {
                removedAny = true
            }
        }
        return removedAny
    }

    /// Removes one control directory when it is a real directory owned by
    /// `expectedUID` containing nothing but `entryNames`, and none of its lock
    /// files are currently held by a live process.
    @discardableResult
    public static func removeKnownDirectory(at path: String, expectedUID: UInt32) -> Bool {
        let directory = open(path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { return false }
        defer { close(directory) }

        var info = stat()
        guard fstat(directory, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == expectedUID,
              geteuid() == 0 || geteuid() == expectedUID
        else { return false }

        guard let listed = listedNames(in: directory),
              listed.allSatisfy(entryNames.contains)
        else { return false }

        var heldLocks: [Int32] = []
        defer {
            for fd in heldLocks {
                close(fd)
            }
        }
        for lockName in lockEntryNames where listed.contains(lockName) {
            let lockFD = openat(directory, lockName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            if lockFD < 0 {
                if errno == ENOENT { continue }
                return false
            }
            if flock(lockFD, LOCK_EX | LOCK_NB) != 0 {
                close(lockFD)
                return false
            }
            heldLocks.append(lockFD)
        }

        for name in listed {
            unlinkat(directory, name, 0)
        }
        return rmdir(path) == 0
    }

    /// The entry names `directory` holds, read through the validated descriptor.
    private static func listedNames(in directory: Int32) -> [String]? {
        let duplicate = dup(directory)
        guard duplicate >= 0, let stream = fdopendir(duplicate) else {
            if duplicate >= 0 {
                close(duplicate)
            }
            return nil
        }
        defer { closedir(stream) }
        rewinddir(stream)
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { bytes in
                String(decoding: bytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
        return names
    }
}
