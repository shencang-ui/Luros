import Darwin
import Foundation
import KWWKAI
import LurosCore
import LurosProtocol

public struct PluginToolBinding: Sendable, Hashable {
    public var name: String
    public var pluginID: String
    public var pluginName: String
    public var isCreatorTool: Bool
    public var isReadOnly: Bool

    public init(
        name: String,
        pluginID: String,
        pluginName: String,
        isCreatorTool: Bool = false,
        isReadOnly: Bool = false
    ) {
        self.name = name
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.isCreatorTool = isCreatorTool
        self.isReadOnly = isReadOnly
    }
}

/// Bridges `AgentSession` and `ToolRunner` to the standalone mobile plugin host
/// (`Luros --plugin-host`) over its Unix domain socket, and provides the built-in
/// Creator management tools (`luros_plugin_list`, `luros_plugin_reload`,
/// `luros_plugin_logs`, `luros_plugin_toggle`).
actor AgentPluginClient {
    private let backend: any AgentHostBackend
    private let socketPath: String
    private let pluginsDirectory: URL?

    init(backend: any AgentHostBackend, dataRoot: URL?) {
        self.backend = backend
        let home = Self.resolveHome(from: dataRoot)
        self.socketPath = PluginPaths.socketPath(home: home, uid: geteuid())
        self.pluginsDirectory = dataRoot?.appendingPathComponent(PluginPaths.directoryName, isDirectory: true)
    }

    private static func resolveHome(from dataRoot: URL?) -> String? {
        guard let dataRoot else { return nil }
        if let root = BootstrapRootPath.containing(dataRoot.path) {
            return root + "/var/mobile"
        }
        let parent = dataRoot.deletingLastPathComponent()
        if parent.lastPathComponent == "Documents" {
            return parent.deletingLastPathComponent().path
        }
        return nil
    }

    static let creatorToolNames: Set<String> = [
        "luros_plugin_list",
        "luros_plugin_reload",
        "luros_plugin_logs",
        "luros_plugin_toggle",
    ]

    nonisolated static func creatorDefinitions() -> [(binding: PluginToolBinding, description: String, parameters: KWWKAI.JSONValue)] {
        [
            (
                PluginToolBinding(
                    name: "luros_plugin_list",
                    pluginID: "luros.builtin",
                    pluginName: "Luros Plugins",
                    isCreatorTool: true,
                    isReadOnly: true
                ),
                "List installed Luros JS plugins, their enabled state, runtime status, registered tools, hooks, and last error.",
                .object([
                    "type": .string("object"),
                    "properties": .object([:]),
                ])
            ),
            (
                PluginToolBinding(
                    name: "luros_plugin_reload",
                    pluginID: "luros.builtin",
                    pluginName: "Luros Plugins",
                    isCreatorTool: true,
                    isReadOnly: false
                ),
                "Hot-reload one Luros JS plugin (or all enabled plugins when plugin_id is omitted) immediately after creating or editing files under ~/Documents/com.fluoxetine.luros/Plugins/<id>/.",
                .object([
                    "type": .string("object"),
                    "properties": .object([
                        "plugin_id": .object([
                            "type": .string("string"),
                            "description": .string("Optional plugin ID to reload. Omit to reload all enabled plugins."),
                        ]),
                    ]),
                ])
            ),
            (
                PluginToolBinding(
                    name: "luros_plugin_logs",
                    pluginID: "luros.builtin",
                    pluginName: "Luros Plugins",
                    isCreatorTool: true,
                    isReadOnly: true
                ),
                "Read recent runtime console logs and errors emitted by Luros JS plugins.",
                .object([
                    "type": .string("object"),
                    "properties": .object([
                        "plugin_id": .object([
                            "type": .string("string"),
                            "description": .string("Optional plugin ID filter."),
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "description": .string("Maximum log lines to return (default 50)."),
                        ]),
                    ]),
                ])
            ),
            (
                PluginToolBinding(
                    name: "luros_plugin_toggle",
                    pluginID: "luros.builtin",
                    pluginName: "Luros Plugins",
                    isCreatorTool: true,
                    isReadOnly: false
                ),
                "Enable or disable a Luros JS plugin by ID and apply the change immediately.",
                .object([
                    "type": .string("object"),
                    "properties": .object([
                        "plugin_id": .object([
                            "type": .string("string"),
                            "description": .string("The plugin ID."),
                        ]),
                        "enabled": .object([
                            "type": .string("boolean"),
                            "description": .string("Whether the plugin should be enabled."),
                        ]),
                    ]),
                    "required": .array([.string("plugin_id"), .string("enabled")]),
                ])
            ),
        ]
    }

    func discoverDynamicTools() async -> [(binding: PluginToolBinding, description: String, parameters: KWWKAI.JSONValue)] {
        guard hasEnabledPluginsOnDisk() else { return [] }
        await ensureHostRunning(forceStart: false)
        guard let list: [PluginToolDescriptor] = try? await callSocket(method: "listTools", params: nil) else {
            return []
        }

        var seen: Set<String> = Self.creatorToolNames
        var result: [(PluginToolBinding, String, KWWKAI.JSONValue)] = []
        for tool in list {
            guard ToolExtensionOffer.isProviderSafe(tool.name),
                  AgentToolName.canonical(tool.name) == nil,
                  !seen.contains(tool.name)
            else { continue }
            seen.insert(tool.name)
            let params = Self.convertToKWWK(tool.parameters)
            let desc = tool.description.trimmingCharacters(in: .whitespacesAndNewlines)
            let fullDesc = desc.isEmpty
                ? "Dynamic tool from Luros plugin \(tool.pluginName) (\(tool.pluginID))."
                : "\(desc) (From Luros plugin \(tool.pluginName).)"
            result.append((
                PluginToolBinding(
                    name: tool.name,
                    pluginID: tool.pluginID,
                    pluginName: tool.pluginName,
                    isCreatorTool: false,
                    isReadOnly: false
                ),
                fullDesc,
                params
            ))
        }
        return result
    }

    func beforePromptSections(projectID: String, projectRoot: String) async -> [String] {
        guard hasEnabledPluginsOnDisk() else { return [] }
        await ensureHostRunning(forceStart: false)
        let outcome = await runHook(
            event: .beforePrompt,
            payload: .object([
                "projectID": .string(projectID),
                "projectRoot": .string(projectRoot),
            ])
        )
        return outcome.promptSections
    }

    func runHook(event: PluginHookEvent, payload: LurosCore.JSONValue) async -> PluginHookOutcome {
        guard hasEnabledPluginsOnDisk() else { return PluginHookOutcome() }
        if !isSocketReachable() {
            await ensureHostRunning(forceStart: false)
        }
        guard let outcome: PluginHookOutcome = try? await callSocket(
            method: "runHook",
            params: .object([
                "event": .string(event.rawValue),
                "payload": payload,
            ])
        ) else {
            return PluginHookOutcome()
        }
        return outcome
    }

    func callTool(
        binding: PluginToolBinding,
        arguments: KWWKAI.JSONValue,
        projectID: String,
        sessionID: String
    ) async throws -> PluginToolCallOutcome {
        let coreArgs = Self.convertToCore(arguments)
        if binding.isCreatorTool {
            return try await runCreatorTool(name: binding.name, arguments: coreArgs)
        }
        await ensureHostRunning(forceStart: true)
        let outcome: PluginToolCallOutcome = try await callSocket(
            method: "callTool",
            params: .object([
                "name": .string(binding.name),
                "arguments": coreArgs,
                "meta": .object([
                    "projectID": .string(projectID),
                    "sessionID": .string(sessionID),
                ]),
            ])
        )
        return outcome
    }

    private func runCreatorTool(name: String, arguments: LurosCore.JSONValue) async throws -> PluginToolCallOutcome {
        await ensureHostRunning(forceStart: true)
        switch name {
        case "luros_plugin_list":
            let summaries: [PluginSummary] = try await callSocket(method: "listPlugins", params: nil)
            if summaries.isEmpty {
                return PluginToolCallOutcome(text: "No plugins installed under ~/Documents/com.fluoxetine.luros/Plugins/.")
            }
            let lines = summaries.map { item -> String in
                let err = item.lastError.map { " | error: \($0)" } ?? ""
                let tools = item.toolNames.isEmpty ? "none" : item.toolNames.joined(separator: ", ")
                let hooks = item.hookNames.isEmpty ? "none" : item.hookNames.joined(separator: ", ")
                return "- \(item.manifest.id) v\(item.manifest.version) [\(item.state.rawValue)] enabled=\(item.enabled) tools=[\(tools)] hooks=[\(hooks)] petActions=\(item.petActionCount) ui=\(item.hasUI)\(err)"
            }
            return PluginToolCallOutcome(text: lines.joined(separator: "\n"))

        case "luros_plugin_reload":
            if let pluginID = arguments["plugin_id"]?.stringValue, !pluginID.isEmpty {
                let summary: PluginSummary = try await callSocket(
                    method: "reloadPlugin",
                    params: .object(["pluginID": .string(pluginID)])
                )
                let err = summary.lastError.map { "\nError: \($0)" } ?? ""
                return PluginToolCallOutcome(
                    text: "Reloaded \(summary.manifest.id) v\(summary.manifest.version): state=\(summary.state.rawValue), tools=\(summary.toolNames), hooks=\(summary.hookNames)\(err)",
                    isError: summary.state == .error
                )
            } else {
                let summaries: [PluginSummary] = try await callSocket(method: "reloadAll", params: nil)
                return PluginToolCallOutcome(text: "Reloaded \(summaries.count) plugin(s).")
            }

        case "luros_plugin_logs":
            var params: [String: LurosCore.JSONValue] = [
                "limit": .number(arguments["limit"]?.doubleValue ?? 50),
            ]
            if let pluginID = arguments["plugin_id"]?.stringValue, !pluginID.isEmpty {
                params["pluginID"] = .string(pluginID)
            }
            let logs: [PluginLogEntry] = try await callSocket(method: "getLogs", params: .object(params))
            if logs.isEmpty {
                return PluginToolCallOutcome(text: "(No plugin logs recorded yet.)")
            }
            let text = logs.map { entry in
                "[\(entry.level.uppercased())] [\(entry.pluginID)] \(entry.message)"
            }.joined(separator: "\n")
            return PluginToolCallOutcome(text: text)

        case "luros_plugin_toggle":
            guard let pluginID = arguments["plugin_id"]?.stringValue,
                  let enabled = arguments["enabled"]?.boolValue
            else {
                return PluginToolCallOutcome(text: "Missing required arguments: plugin_id and enabled.", isError: true)
            }
            let summary: PluginSummary = try await callSocket(
                method: "setEnabled",
                params: .object(["pluginID": .string(pluginID), "enabled": .bool(enabled)])
            )
            let err = summary.lastError.map { " (\($0))" } ?? ""
            return PluginToolCallOutcome(
                text: "Plugin \(summary.manifest.id) is now \(summary.enabled ? "enabled" : "disabled") [state=\(summary.state.rawValue)]\(err).",
                isError: summary.state == .error
            )

        default:
            return PluginToolCallOutcome(text: "Unknown creator plugin tool: \(name)", isError: true)
        }
    }

    private func ensureHostRunning(forceStart: Bool) async {
        if isSocketReachable() { return }
        await backend.ensurePluginHost(forceStart: forceStart)
    }

    private func hasEnabledPluginsOnDisk() -> Bool {
        guard let dir = pluginsDirectory else { return false }
        let stateURL = dir.appendingPathComponent(PluginPaths.stateFileName)
        // persisted-read: read-only check before opening plugin-host socket; never written back.
        guard let data = try? Data(contentsOf: stateURL),
              let state = try? JSONDecoder().decode(PluginRegistryState.self, from: data)
        else {
            return false
        }
        return state.hasEnabledPlugins
    }

    private func isSocketReachable() -> Bool {
        access(socketPath, F_OK) == 0
    }

    private func callSocket<T: Decodable & Sendable>(method: String, params: LurosCore.JSONValue?) async throws -> T {
        let path = socketPath
        let req = PluginRPCRequest(method: method, params: params)
        return try await Task.detached(priority: .userInitiated) {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw LurosError(.unavailable, "Unable to open plugin host socket")
            }
            defer { close(fd) }

            var timeout = timeval(tv_sec: 35, tv_usec: 0)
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

            let ok = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard ok == 0 else {
                throw LurosError(.unavailable, "Plugin host is not running")
            }

            let payload = try JSONEncoder().encode(req)
            guard Self.writeFrame(fd: fd, payload: payload),
                  let replyData = Self.readFrame(fd: fd)
            else {
                throw LurosError(.unavailable, "Plugin host closed the connection")
            }

            let resp = try JSONDecoder().decode(PluginRPCResponse.self, from: replyData)
            if let error = resp.error {
                throw LurosError(.internal, error)
            }
            let resultValue = resp.result ?? .null
            let encoded = try JSONEncoder().encode(resultValue)
            return try JSONDecoder().decode(T.self, from: encoded)
        }.value
    }

    private static func readFrame(fd: Int32) -> Data? {
        var header = [UInt8](repeating: 0, count: 4)
        guard readExact(fd: fd, into: &header, count: 4) else { return nil }
        let length = (Int(header[0]) << 24) | (Int(header[1]) << 16) | (Int(header[2]) << 8) | Int(header[3])
        guard length > 0, length <= 16 * 1024 * 1024 else { return nil }
        var body = [UInt8](repeating: 0, count: length)
        guard readExact(fd: fd, into: &body, count: length) else { return nil }
        return Data(body)
    }

    private static func writeFrame(fd: Int32, payload: Data) -> Bool {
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

    static func convertToKWWK(_ value: LurosCore.JSONValue) -> KWWKAI.JSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let converted = try? JSONDecoder().decode(KWWKAI.JSONValue.self, from: data)
        else {
            return .object(["type": .string("object"), "properties": .object([:])])
        }
        return converted
    }

    static func convertToCore(_ value: KWWKAI.JSONValue) -> LurosCore.JSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let converted = try? JSONDecoder().decode(LurosCore.JSONValue.self, from: data)
        else {
            return .object([:])
        }
        return converted
    }
}
