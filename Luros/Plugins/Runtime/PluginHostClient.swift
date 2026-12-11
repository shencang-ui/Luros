import Darwin
import Foundation
import LurosCore
import LurosProtocol

enum PluginHostMode: String, Sendable {
    case standaloneDaemon
    case inProcessFallback
    case idle
}

/// App-side & HUD-side client for communicating with the plugin runtime.
///
/// Prefers the standalone `Luros --plugin-host` mobile process supervised by
/// `lurosd-session`; automatically falls back to the in-process `PluginRuntimeEngine`
/// when `lurosd` is unavailable (per `AGENTS.md`).
final class PluginHostClient: @unchecked Sendable {
    static let shared = PluginHostClient()

    private let socketPath: String

    init(home: String = RoothideRoot.mobileHome(for: Bundle.main.bundlePath), uid: UInt32 = geteuid()) {
        self.socketPath = PluginPaths.socketPath(home: home, uid: uid)
    }

    func currentMode() async -> PluginHostMode {
        if await pingSocket() {
            return .standaloneDaemon
        }
        if let status = try? await LurosService.app.pluginHostEnsure(forceStart: false), status.running {
            if await pingSocket() {
                return .standaloneDaemon
            }
        }
        if PluginStore.shared.readState().hasEnabledPlugins {
            PluginRuntimeEngine.shared.startIfNeeded()
            return .inProcessFallback
        }
        return .idle
    }

    func ensureHostStarted(forceStart: Bool = false) async {
        if await pingSocket() { return }
        if let status = try? await LurosService.app.pluginHostEnsure(forceStart: forceStart), status.running {
            return
        }
        if forceStart || PluginStore.shared.readState().hasEnabledPlugins {
            PluginRuntimeEngine.shared.startIfNeeded()
        }
    }

    func listSummaries() async -> [PluginSummary] {
        if let summaries: [PluginSummary] = try? await callSocket(method: "listPlugins", params: nil) {
            return summaries
        }
        await ensureHostStarted(forceStart: false)
        if let summaries: [PluginSummary] = try? await callSocket(method: "listPlugins", params: nil) {
            return summaries
        }
        PluginRuntimeEngine.shared.startIfNeeded()
        return PluginRuntimeEngine.shared.listSummaries()
    }

    func reloadAll() async -> [PluginSummary] {
        await ensureHostStarted(forceStart: true)
        if let summaries: [PluginSummary] = try? await callSocket(method: "reloadAll", params: nil) {
            return summaries
        }
        PluginRuntimeEngine.shared.reloadAll()
        return PluginRuntimeEngine.shared.listSummaries()
    }

    func reload(pluginID: String) async throws -> PluginSummary {
        await ensureHostStarted(forceStart: false)
        if let summary: PluginSummary = try? await callSocket(
            method: "reloadPlugin",
            params: .object(["pluginID": .string(pluginID)])
        ) {
            return summary
        }
        return try PluginRuntimeEngine.shared.reload(pluginID: pluginID)
    }

    func setEnabled(_ enabled: Bool, pluginID: String) async throws -> PluginSummary {
        try PluginStore.shared.setEnabled(enabled, for: pluginID)
        if enabled {
            await ensureHostStarted(forceStart: true)
        }
        if let summary: PluginSummary = try? await callSocket(
            method: "setEnabled",
            params: .object(["pluginID": .string(pluginID), "enabled": .bool(enabled)])
        ) {
            return summary
        }
        return try PluginRuntimeEngine.shared.reload(pluginID: pluginID)
    }

    func updateConfig(_ config: [String: JSONValue], pluginID: String) async throws {
        try PluginStore.shared.updateConfig(config, for: pluginID)
        if let _: JSONValue = try? await callSocket(
            method: "updateConfig",
            params: .object(["pluginID": .string(pluginID), "config": .object(config)])
        ) {
            return
        }
        try PluginRuntimeEngine.shared.updateConfig(config, pluginID: pluginID)
    }

    func invokeUIMessage(pluginID: String, method: String, payload: JSONValue) async throws -> JSONValue {
        await ensureHostStarted(forceStart: true)
        do {
            return try await callSocketRaw(
                method: "uiInvoke",
                params: .object([
                    "pluginID": .string(pluginID),
                    "method": .string(method),
                    "payload": payload,
                ])
            )
        } catch {
            // Fall back to in-process engine only when standalone socket is unreachable.
            if !(await pingSocket()) {
                PluginRuntimeEngine.shared.startIfNeeded()
                return try await PluginRuntimeEngine.shared.invokeUIMessage(pluginID: pluginID, method: method, payload: payload)
            }
            throw error
        }
    }

    func runPetAction(pluginID: String, actionID: String) async throws -> String? {
        if let res = try? await callSocketRaw(
            method: "runPetAction",
            params: .object([
                "pluginID": .string(pluginID),
                "actionID": .string(actionID),
            ])
        ) {
            return res.objectValue?["text"]?.stringValue
        }
        PluginRuntimeEngine.shared.startIfNeeded()
        return try await PluginRuntimeEngine.shared.invokePetAction(pluginID: pluginID, actionID: actionID)
    }

    func fetchUISlots() async -> PluginUISlotsSnapshot {
        if let snapshot: PluginUISlotsSnapshot = try? await callSocket(method: "getUISlots", params: nil) {
            return snapshot
        }
        let url = PluginStore.shared.pluginsDirectory.appendingPathComponent("ui-slots.json")
        // persisted-read: transient live mirror written by the plugin host; never written back by the client.
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(PluginUISlotsSnapshot.self, from: data)
        {
            return decoded
        }
        return .empty
    }

    func invokeUISlot(
        pluginID: String,
        surface: String,
        targetID: String,
        payload: JSONValue = .object([:])
    ) async throws -> PluginUIActionResponse {
        await ensureHostStarted(forceStart: true)
        if let response: PluginUIActionResponse = try? await callSocket(
            method: "invokeUISlot",
            params: .object([
                "pluginID": .string(pluginID),
                "surface": .string(surface),
                "targetID": .string(targetID),
                "payload": payload,
            ])
        ) {
            return response
        }
        PluginRuntimeEngine.shared.startIfNeeded()
        return try await PluginRuntimeEngine.shared.invokeUISlot(
            pluginID: pluginID,
            surface: surface,
            targetID: targetID,
            payload: payload
        )
    }

    func recentLogs(pluginID: String? = nil, limit: Int = 100) async -> [PluginLogEntry] {
        var params: [String: JSONValue] = ["limit": .number(Double(limit))]
        if let pluginID { params["pluginID"] = .string(pluginID) }
        if let entries: [PluginLogEntry] = try? await callSocket(method: "getLogs", params: .object(params)) {
            return entries
        }
        return PluginRuntimeEngine.shared.recentLogs(pluginID: pluginID, limit: limit)
    }

    func pingSocket() async -> Bool {
        (try? await callSocketRaw(method: "ping", params: nil)) != nil
    }

    private func callSocket<T: Decodable>(method: String, params: JSONValue?) async throws -> T {
        let raw = try await callSocketRaw(method: method, params: params)
        let data = try JSONEncoder().encode(raw)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func callSocketRaw(method: String, params: JSONValue?) async throws -> JSONValue {
        let path = socketPath
        let req = PluginRPCRequest(method: method, params: params)
        return try await Task.detached(priority: .userInitiated) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw LurosError(.unavailable, "Unable to open plugin socket")
            }
            defer { close(fd) }

            var timeout = timeval(tv_sec: 15, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let utf8 = Array(path.utf8)
            guard utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else {
                throw LurosError(.badRequest, "Plugin socket path too long")
            }
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                for i in 0 ..< utf8.count { raw[i] = utf8[i] }
                raw[utf8.count] = 0
            }

            let connected = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else {
                throw LurosError(.unavailable, "Plugin host is not running")
            }

            let data = try JSONEncoder().encode(req)
            guard PluginHostServer.writeFrame(fd: fd, payload: data),
                  let replyData = PluginHostServer.readFrame(fd: fd)
            else {
                throw LurosError(.unavailable, "Plugin host closed the connection")
            }

            let resp = try JSONDecoder().decode(PluginRPCResponse.self, from: replyData)
            if let error = resp.error {
                throw LurosError(.internal, error)
            }
            return resp.result ?? .null
        }.value
    }
}
