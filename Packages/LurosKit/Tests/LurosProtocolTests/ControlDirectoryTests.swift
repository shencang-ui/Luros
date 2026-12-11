import Darwin
import Foundation
import LurosProtocol
import XCTest

final class ControlDirectoryTests: XCTestCase {
    private let roothideHomeWithPrivate =
        "/private/var/containers/Bundle/Application/.jbroot-F1E6FD3C82204430/var/mobile"
    private let roothideHomeNormalized =
        "/var/containers/Bundle/Application/.jbroot-F1E6FD3C82204430/var/mobile"

    func testRoothideControlSocketPathsFitSunPath() {
        let addr = sockaddr_un()
        let maxBytes = MemoryLayout.size(ofValue: addr.sun_path)

        let dirFromPrivate = LurosControlDirectory.path(home: roothideHomeWithPrivate, uid: 501)
        let dirFromVar = LurosControlDirectory.path(home: roothideHomeNormalized, uid: 501)
        XCTAssertEqual(dirFromPrivate, dirFromVar)
        XCTAssertEqual(dirFromPrivate, roothideHomeNormalized + "/.l.501")

        for uid: UInt32 in [501, 99999, UInt32.max] {
            for entry in LurosControlDirectory.entryNames {
                let full = LurosControlDirectory.entry(entry, home: roothideHomeWithPrivate, uid: uid)
                XCTAssertTrue(full.hasPrefix(roothideHomeNormalized + "/"))
                XCTAssertLessThan(
                    full.utf8.count,
                    maxBytes,
                    "\(full) (\(full.utf8.count) bytes) must fit sun_path (\(maxBytes) bytes including NUL)",
                )
            }
        }
    }

    func testRootlessControlPathsStayOutOfSystemTmp() {
        let socket = PluginPaths.socketPath(home: "/var/mobile", uid: 501)
        let lock = PluginPaths.lockPath(home: "/var/mobile", uid: 501)
        XCTAssertEqual(socket, "/var/mobile/.l.501/plugin-host.sock")
        XCTAssertEqual(lock, "/var/mobile/.l.501/plugin-host.lock")
        XCTAssertFalse(socket.hasPrefix("/tmp/"))
        XCTAssertFalse(socket.hasPrefix("/var/tmp/"))
    }

    func testEnsureDirectoryAndTemporaryDirectoryCreateOwned0700Folders() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("luros-ctrl-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let uid = geteuid()
        let gid = getegid()
        XCTAssertTrue(LurosControlDirectory.ensureDirectory(home: base.path, uid: uid))

        let ctrlPath = LurosControlDirectory.path(home: base.path, uid: uid)
        var info = stat()
        XCTAssertEqual(lstat(ctrlPath, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(info.st_mode & 0o077, 0)

        let tmpPath = LurosControlDirectory.ensureTemporaryDirectory(home: base.path, uid: uid, gid: gid)
        XCTAssertNotNil(tmpPath)
        XCTAssertEqual(lstat(tmpPath!, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFDIR)
        XCTAssertEqual(
            LurosControlDirectory.temporaryDirectoryEnvironmentValue(tmpPath!),
            tmpPath! + "/"
        )
        XCTAssertEqual(
            LurosControlDirectory.temporaryDirectoryEnvironmentValue(tmpPath! + "/"),
            tmpPath! + "/"
        )
    }

    func testRemoveKnownDirectoryOnlyRemovesExpectedEntriesAndNeverFollowsSymlinks() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("luros-legacy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let uid = geteuid()

        // 1. Directory with only known entries is cleanly removed.
        let clean = base.appendingPathComponent("clean", isDirectory: true)
        try FileManager.default.createDirectory(at: clean, withIntermediateDirectories: false)
        for name in LurosControlDirectory.entryNames {
            try Data().write(to: clean.appendingPathComponent(name))
        }
        XCTAssertTrue(LurosControlDirectory.removeKnownDirectory(at: clean.path, expectedUID: uid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: clean.path))

        // 2. Directory with an unexpected file is left completely untouched.
        let dirty = base.appendingPathComponent("dirty", isDirectory: true)
        try FileManager.default.createDirectory(at: dirty, withIntermediateDirectories: false)
        try Data().write(to: dirty.appendingPathComponent(LurosControlDirectory.petHUDLockName))
        try Data().write(to: dirty.appendingPathComponent("user-file.txt"))
        XCTAssertFalse(LurosControlDirectory.removeKnownDirectory(at: dirty.path, expectedUID: uid))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dirty.appendingPathComponent("user-file.txt").path))

        // 3. A symlink pointing to a directory is refused.
        let target = base.appendingPathComponent("target", isDirectory: true)
        let link = base.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: target.path)
        XCTAssertFalse(LurosControlDirectory.removeKnownDirectory(at: link.path, expectedUID: uid))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))

        // 4. Directory holding an active flock on a lock file is left untouched,
        // and removed cleanly once the lock is released.
        let active = base.appendingPathComponent("active", isDirectory: true)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: false)
        let lockURL = active.appendingPathComponent(LurosControlDirectory.petHUDLockName)
        let sockURL = active.appendingPathComponent(LurosControlDirectory.petHUDSocketName)
        try Data().write(to: sockURL)
        let lockFD = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
        XCTAssertFalse(LurosControlDirectory.removeKnownDirectory(at: active.path, expectedUID: uid))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sockURL.path))
        close(lockFD)
        XCTAssertTrue(LurosControlDirectory.removeKnownDirectory(at: active.path, expectedUID: uid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: active.path))
    }
}
