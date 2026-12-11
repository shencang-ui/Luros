import LurosCore
import LurosProject
import LurosProtocol
import Darwin
import Foundation

/// Drives the retargeted official `adb` binary under
/// `~/Documents/com.fluoxetine.luros/Android/sdk/platform-tools/adb` for
/// wireless Android debugging: pairing (Android 11+), TCP/IP connection,
/// APK installation, activity launch, and logcat retrieval.
public struct AndroidADBService: Sendable {
    public let layout: EnvironmentLayout

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    private func resolveADB() throws -> URL {
        let candidates = [
            layout.data.androidSDK.appendingPathComponent("platform-tools/adb"),
            layout.data.android.appendingPathComponent("bin/adb"),
        ]
        if let found = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
            return found
        }
        throw LurosError(
            .unavailable,
            "adb is not installed. Install Android Platform-Tools in Settings ▸ Environment ▸ Android."
        )
    }

    public func devices() throws -> AndroidDevicesResponse {
        let result = try runADB(["devices", "-l"])
        guard result.status == 0 else {
            throw LurosError(.unavailable, "adb devices failed: \(result.output)")
        }
        var parsed: [AndroidDevice] = []
        for rawLine in result.output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("List of devices") || line.hasPrefix("*") {
                continue
            }
            let parts = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 2 else { continue }
            var model: String?
            var product: String?
            var transportID: String?
            for token in parts.dropFirst(2) {
                if token.hasPrefix("model:") {
                    model = String(token.dropFirst("model:".count))
                } else if token.hasPrefix("product:") {
                    product = String(token.dropFirst("product:".count))
                } else if token.hasPrefix("transport_id:") {
                    transportID = String(token.dropFirst("transport_id:".count))
                }
            }
            parsed.append(AndroidDevice(
                serial: parts[0],
                state: parts[1],
                model: model,
                product: product,
                transportID: transportID
            ))
        }
        return AndroidDevicesResponse(devices: parsed)
    }

    public func pair(_ request: AndroidPairRequest) throws -> AndroidADBCommandResponse {
        let address = request.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = request.pairingCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, !code.isEmpty else {
            throw LurosError(.badRequest, "address (host:port) and pairingCode are required")
        }
        let result = try runADB(["pair", address, code])
        return AndroidADBCommandResponse(
            succeeded: result.status == 0 && !result.output.lowercased().contains("failed"),
            output: result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public func connect(_ request: AndroidConnectRequest) throws -> AndroidADBCommandResponse {
        let address = request.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            throw LurosError(.badRequest, "address (host:port) is required")
        }
        let result = try runADB(["connect", address])
        let lower = result.output.lowercased()
        let ok = result.status == 0 && (lower.contains("connected to") || lower.contains("already connected"))
        return AndroidADBCommandResponse(
            succeeded: ok,
            output: result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public func installAPK(_ request: AndroidInstallAPKRequest) throws -> AndroidInstallAPKResponse {
        let serial = try resolveTargetSerial(requested: request.serial)
        let apkPath = try resolveAPKPath(artifactID: request.artifactID, apkPath: request.apkPath)
        let installResult = try runADB(["-s", serial, "install", "-r", apkPath])
        guard installResult.status == 0 else {
            throw LurosError(.internal, "adb install failed: \(installResult.output)")
        }

        var combinedOutput = installResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        var launched = false
        if let component = request.launchComponent?.trimmingCharacters(in: .whitespacesAndNewlines), !component.isEmpty {
            let launchResult = try runADB(["-s", serial, "shell", "am", "start", "-n", component])
            launched = launchResult.status == 0
            combinedOutput += "\n" + launchResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return AndroidInstallAPKResponse(serial: serial, output: combinedOutput, launched: launched)
    }

    public func logcat(_ request: AndroidLogcatRequest) throws -> AndroidLogcatResponse {
        let serial = try resolveTargetSerial(requested: request.serial)
        let clampedLines = max(1, min(request.lines, 2000))
        if request.clearBeforeRead {
            _ = try? runADB(["-s", serial, "logcat", "-c"])
        }
        var args = ["-s", serial, "logcat", "-d", "-t", "\(clampedLines)"]
        if let filter = request.filterSpec?.trimmingCharacters(in: .whitespacesAndNewlines), !filter.isEmpty {
            args.append(filter)
        }
        let result = try runADB(args)
        guard result.status == 0 else {
            throw LurosError(.internal, "adb logcat failed: \(result.output)")
        }
        return AndroidLogcatResponse(serial: serial, text: result.output)
    }

    // MARK: Helpers

    private func resolveTargetSerial(requested: String?) throws -> String {
        if let serial = requested?.trimmingCharacters(in: .whitespacesAndNewlines), !serial.isEmpty {
            return serial
        }
        let online = try devices().devices.filter { $0.state == "device" }
        guard let first = online.first else {
            throw LurosError(.unavailable, "no online wireless Android device; run androidConnect first")
        }
        return first.serial
    }

    private func resolveAPKPath(artifactID: String?, apkPath: String?) throws -> String {
        if let artifactID, !artifactID.isEmpty {
            let store = ProjectStore(dataFolder: layout.data)
            let recordURL = store.buildsDirectory
                .appendingPathComponent("artifacts", isDirectory: true)
                .appendingPathComponent("\(artifactID).json")
            guard let data = try? Data(contentsOf: recordURL),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let path = json["path"] as? String
            else {
                throw LurosError(.notFound, "artifact \(artifactID) not found")
            }
            let rebased = BootstrapRootPath.rebased(path, onto: layout.installRoot)
            guard let resolved = CanonicalPath.resolve(rebased),
                  resolved.hasSuffix(".apk"),
                  FileManager.default.fileExists(atPath: resolved)
            else {
                throw LurosError(.notFound, "APK file for artifact \(artifactID) is missing")
            }
            return resolved
        }
        if let raw = apkPath, !raw.isEmpty {
            guard !CanonicalPath.containsNUL(raw),
                  let resolved = CanonicalPath.resolve(raw),
                  resolved.hasSuffix(".apk"),
                  FileManager.default.fileExists(atPath: resolved)
            else {
                throw LurosError(.notFound, "APK path does not exist: \(raw)")
            }
            return resolved
        }
        throw LurosError(.badRequest, "provide either artifactID or apkPath")
    }

    private func runADB(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let adb = try resolveADB()
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)

        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        let env: [String: String] = [
            "HOME": layout.data.android.path,
            "ANDROID_USER_HOME": layout.data.android.appendingPathComponent(".android").path,
            "PATH": "\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin",
        ]

        let argv = [adb.path] + arguments
        let envStrings = env.map { "\($0.key)=\($0.value)" }
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            cArgv.forEach { free($0) }
            cEnv.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, adb.path, &actions, nil, cArgv, cEnv)
        close(writeEnd)
        guard rc == 0 else {
            close(readEnd)
            throw LurosError(.unavailable, "failed to launch adb: \(String(cString: strerror(rc)))")
        }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(readEnd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            out.append(buf, count: n)
        }
        close(readEnd)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let exitCode: Int32 = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
        return (exitCode, String(decoding: out, as: UTF8.self))
    }
}
