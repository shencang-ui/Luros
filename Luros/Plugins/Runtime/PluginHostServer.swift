import CAppXPC
import Darwin
import Dispatch
import Foundation
import LurosCore
import LurosProtocol

/// Standalone mobile plugin host daemon (`Luros --plugin-host`).
///
/// Serves length-prefixed JSON-RPC 2.0 over a local Unix domain socket in the
/// app's control directory (`LurosControlDirectory`), validating peer UID
/// (`mobile` or `root`) on every accepted connection.
final class PluginHostServer: @unchecked Sendable {
    private let engine: PluginRuntimeEngine
    let nativeBridge = PluginNativeBridge()
    private let home: String
    private let uid: UInt32
    private let socketPath: String
    private let lockPath: String
    private var lockFD: Int32 = -1
    private var listenFD: Int32 = -1
    private let acceptQueue = DispatchQueue(label: "com.fluoxetine.luros.plugin-host.accept")
    private let clientQueue = DispatchQueue(label: "com.fluoxetine.luros.plugin-host.clients", attributes: .concurrent)
    private var changedToken: Int32 = 0

    init(engine: PluginRuntimeEngine = .shared) {
        self.engine = engine
        self.home = RoothideRoot.mobileHome(for: Bundle.main.bundlePath)
        self.uid = geteuid()
        self.socketPath = PluginPaths.socketPath(home: home, uid: uid)
        self.lockPath = PluginPaths.lockPath(home: home, uid: uid)
    }

    func runForever() {
        signal(SIGPIPE, SIG_IGN)

        guard acquireSingleInstanceLock() else {
            NSLog("Luros --plugin-host: another instance already holds %@", lockPath)
            return
        }
        guard bindSocket() else {
            NSLog("Luros --plugin-host: failed to bind %@", socketPath)
            return
        }

        engine.startIfNeeded()
        engine.isStandaloneHost = true
        engine.nativeBridge = nativeBridge
        nativeBridge.onEvent = { [weak engine] pluginID, subID, payload in
            engine?.notifyNativeEvent(pluginID: pluginID, subID: subID, payload: payload)
        }
        registerStateObserver()
        startAcceptLoop()

        NSLog("Luros --plugin-host: listening on %@ (pid=%d)", socketPath, getpid())
        CFRunLoopRun()
        engine.shutdown()
    }

    private func acquireSingleInstanceLock() -> Bool {
        guard LurosControlDirectory.ensureDirectory(home: home, uid: uid) else { return false }
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return false
        }
        lockFD = fd
        return true
    }

    private func bindSocket() -> Bool {
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        let utf8 = Array(socketPath.utf8)
        guard utf8.count < maxLen else {
            close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for i in 0 ..< utf8.count {
                raw[i] = utf8[i]
            }
            raw[utf8.count] = 0
        }

        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len)
            }
        }
        guard bound == 0 else {
            close(fd)
            return false
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 32) == 0 else {
            close(fd)
            return false
        }
        listenFD = fd
        return true
    }

    private func registerStateObserver() {
        var token: Int32 = 0
        if notify_register_dispatch(PluginPaths.changedNotification, &token, acceptQueue, { [weak self] _ in
            self?.engine.syncWithDisk()
        }) == NOTIFY_STATUS_OK {
            changedToken = token
        }
    }

    private func startAcceptLoop() {
        acceptQueue.async { [self] in
            while listenFD >= 0 {
                let clientFD = accept(listenFD, nil, nil)
                if clientFD < 0 {
                    if errno == EINTR { continue }
                    usleep(50_000)
                    continue
                }
                var one: Int32 = 1
                _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

                var peerUID: uid_t = 0
                var peerGID: gid_t = 0
                guard getpeereid(clientFD, &peerUID, &peerGID) == 0,
                      peerUID == uid || peerUID == 0
                else {
                    close(clientFD)
                    continue
                }

                clientQueue.async { [weak self] in
                    self?.handleConnection(fd: clientFD)
                }
            }
        }
    }

    private func handleConnection(fd: Int32) {
        guard let reqData = Self.readFrame(fd: fd),
              let req = try? JSONDecoder().decode(PluginRPCRequest.self, from: reqData)
        else {
            close(fd)
            return
        }
        if req.method == PluginNativeRPC.registerAppExecutor {
            // Upgrade to a persistent bidirectional connection; the bridge owns
            // the fd from here and closes it on detach.
            nativeBridge.attach(fd: fd)
            if let ack = try? JSONEncoder().encode(PluginRPCResponse(id: req.id, result: .object(["ok": .bool(true)]))) {
                Self.writeFrame(fd: fd, payload: ack)
            }
            let engine = self.engine
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) {
                engine.reloadNativePlugins()
            }
            return
        }
        defer { close(fd) }

        let sem = DispatchSemaphore(value: 0)
        var response = PluginRPCResponse(id: req.id, error: "Internal error")
        Task { [engine] in
            response = await Self.dispatch(request: req, engine: engine)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 65.0)

        if let outData = try? JSONEncoder().encode(response) {
            Self.writeFrame(fd: fd, payload: outData)
        }
    }

    private static func dispatch(request: PluginRPCRequest, engine: PluginRuntimeEngine) async -> PluginRPCResponse {
        let params = request.params?.objectValue ?? [:]
        do {
            switch request.method {
            case "ping":
                return PluginRPCResponse(id: request.id, result: .object([
                    "ok": .bool(true),
                    "pid": .number(Double(getpid())),
                ]))
            case "listPlugins":
                return try encodeResult(request.id, engine.listSummaries())
            case "listTools":
                return try encodeResult(request.id, engine.listTools())
            case "listPetActions":
                return try encodeResult(request.id, engine.listPetActions())
            case "reloadAll":
                engine.reloadAll()
                return try encodeResult(request.id, engine.listSummaries())
            case "reloadPlugin":
                guard let pluginID = params["pluginID"]?.stringValue else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID")
                }
                let summary = try engine.reload(pluginID: pluginID)
                return try encodeResult(request.id, summary)
            case "setEnabled":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let enabled = params["enabled"]?.boolValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or enabled")
                }
                let summary = try engine.setEnabled(enabled, pluginID: pluginID)
                return try encodeResult(request.id, summary)
            case "updateConfig":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let config = params["config"]?.objectValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or config")
                }
                try engine.updateConfig(config, pluginID: pluginID)
                return PluginRPCResponse(id: request.id, result: .object(["ok": .bool(true)]))
            case "callTool":
                guard let name = params["name"]?.stringValue else {
                    return PluginRPCResponse(id: request.id, error: "Missing tool name")
                }
                let args = params["arguments"] ?? .object([:])
                let meta = params["meta"] ?? .object([:])
                let outcome = try await engine.callTool(name: name, arguments: args, meta: meta)
                return try encodeResult(request.id, outcome)
            case "runHook":
                guard let eventRaw = params["event"]?.stringValue,
                      let event = PluginHookEvent(rawValue: eventRaw)
                else {
                    return PluginRPCResponse(id: request.id, error: "Invalid hook event")
                }
                let payload = params["payload"] ?? .object([:])
                let outcome = await engine.runHook(event: event, payload: payload)
                return try encodeResult(request.id, outcome)
            case "uiInvoke":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let method = params["method"]?.stringValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or method")
                }
                let payload = params["payload"] ?? .null
                let result = try await engine.invokeUIMessage(pluginID: pluginID, method: method, payload: payload)
                return PluginRPCResponse(id: request.id, result: result)
            case "runPetAction":
                guard let pluginID = params["pluginID"]?.stringValue,
                      let actionID = params["actionID"]?.stringValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing pluginID or actionID")
                }
                let text = try await engine.invokePetAction(pluginID: pluginID, actionID: actionID)
                let textVal: JSONValue = text.map { .string($0) } ?? .null
                return PluginRPCResponse(id: request.id, result: .object(["text": textVal]))
            case "getUISlots":
                return try encodeResult(request.id, engine.uiSlotsSnapshot())
            case "invokeUISlot":
                let pluginID = params["pluginID"]?.stringValue ?? ""
                guard let surface = params["surface"]?.stringValue,
                      let targetID = params["targetID"]?.stringValue
                else {
                    return PluginRPCResponse(id: request.id, error: "Missing surface or targetID")
                }
                let payload = params["payload"] ?? .object([:])
                let response = try await engine.invokeUISlot(
                    pluginID: pluginID,
                    surface: surface,
                    targetID: targetID,
                    payload: payload
                )
                return try encodeResult(request.id, response)
            case "getLogs":
                let pluginID = params["pluginID"]?.stringValue
                let limit = Int(params["limit"]?.doubleValue ?? 100)
                return try encodeResult(request.id, engine.recentLogs(pluginID: pluginID, limit: limit))
            default:
                return PluginRPCResponse(id: request.id, error: "Unknown method: \(request.method)")
            }
        } catch {
            return PluginRPCResponse(id: request.id, error: error.localizedDescription)
        }
    }

    private static func encodeResult<T: Encodable>(_ id: String, _ value: T) throws -> PluginRPCResponse {
        let data = try JSONEncoder().encode(value)
        let json = try JSONDecoder().decode(JSONValue.self, from: data)
        return PluginRPCResponse(id: id, result: json)
    }

    static func readFrame(fd: Int32) -> Data? {
        var header = [UInt8](repeating: 0, count: 4)
        guard readExact(fd: fd, into: &header, count: 4) else { return nil }
        let length = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        guard length > 0, length <= 16 * 1024 * 1024 else { return nil }
        var body = [UInt8](repeating: 0, count: length)
        guard readExact(fd: fd, into: &body, count: length) else { return nil }
        return Data(body)
    }

    @discardableResult
    static func writeFrame(fd: Int32, payload: Data) -> Bool {
        let len = UInt32(payload.count)
        var framed = Data(capacity: 4 + payload.count)
        framed.append(UInt8((len >> 24) & 0xff))
        framed.append(UInt8((len >> 16) & 0xff))
        framed.append(UInt8((len >> 8) & 0xff))
        framed.append(UInt8(len & 0xff))
        framed.append(payload)
        return framed.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return false }
            var sent = 0
            while sent < framed.count {
                let n = write(fd, base.advanced(by: sent), framed.count - sent)
                if n <= 0 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += n
            }
            return true
        }
    }

    private static func readExact(fd: Int32, into buffer: inout [UInt8], count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = buffer.withUnsafeMutableBytes { raw in
                read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
            }
            if n <= 0 {
                if errno == EINTR { continue }
                return false
            }
            offset += n
        }
        return true
    }
}
