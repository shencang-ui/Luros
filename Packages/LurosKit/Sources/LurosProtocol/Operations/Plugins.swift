import Foundation
import LurosCore

// Luros full-stack JS plugin platform protocol & models.
// The runtime itself lives in the mobile `Luros --plugin-host` process (or
// in-process inside the app when lurosd is unavailable), while lurosd-session
// supervises its lifecycle through `PluginHostSupervisor`.

public enum PluginPaths {
    public static let directoryName = "Plugins"
    public static let stateFileName = "state.json"
    public static let defaultCatalogURL = "https://raw.githubusercontent.com/1103945342/LurosPlugins/main/index.json"
    public static let defaultCatalogName = "Luros Official Plugins"
    public static let changedNotification = "com.fluoxetine.luros.plugins.changed"
    public static let controlNotification = "com.fluoxetine.luros.plugins.control"
    public static let petActionsNotification = "com.fluoxetine.luros.plugins.pet-actions"
    public static let uiSlotsNotification = "com.fluoxetine.luros.plugins.ui-slots"
    public static let screenChangedNotification = "com.fluoxetine.luros.plugins.screen-changed"

    // The plugin host's socket and lock live in `LurosControlDirectory` inside
    // mobile's home (`<jbroot>/var/mobile/.l.<uid>` on roothide,
    // `/var/mobile/.l.<uid>` on rootless).
    public static func socketPath(home: String? = nil, uid: UInt32 = WorkerRole.mobileUID) -> String {
        LurosControlDirectory.entry(LurosControlDirectory.pluginHostSocketName, home: home, uid: uid)
    }

    public static func lockPath(home: String? = nil, uid: UInt32 = WorkerRole.mobileUID) -> String {
        LurosControlDirectory.entry(LurosControlDirectory.pluginHostLockName, home: home, uid: uid)
    }

    public static func socketDirectory(home: String? = nil, uid: UInt32 = WorkerRole.mobileUID) -> String {
        LurosControlDirectory.path(home: home, uid: uid)
    }
}

public enum PluginSettingType: String, Codable, Sendable, Hashable {
    case string
    case number
    case boolean
    case select
}

public struct PluginSettingOption: Codable, Sendable, Hashable {
    public var value: String
    public var label: String
    public var localizedLabels: [String: String]?

    public init(value: String, label: String, localizedLabels: [String: String]? = nil) {
        self.value = value
        self.label = label
        self.localizedLabels = localizedLabels
    }
}

public struct PluginSettingDescriptor: Codable, Sendable, Hashable {
    public var key: String
    public var type: PluginSettingType
    public var title: String
    public var localizedTitles: [String: String]?
    public var description: String?
    public var localizedDescriptions: [String: String]?
    public var defaultValue: JSONValue?
    public var options: [PluginSettingOption]?

    enum CodingKeys: String, CodingKey {
        case key, type, title, localizedTitles, description, localizedDescriptions, options
        case defaultValue = "default"
    }

    public init(
        key: String,
        type: PluginSettingType,
        title: String,
        localizedTitles: [String: String]? = nil,
        description: String? = nil,
        localizedDescriptions: [String: String]? = nil,
        defaultValue: JSONValue? = nil,
        options: [PluginSettingOption]? = nil
    ) {
        self.key = key
        self.type = type
        self.title = title
        self.localizedTitles = localizedTitles
        self.description = description
        self.localizedDescriptions = localizedDescriptions
        self.defaultValue = defaultValue
        self.options = options
    }
}

public struct PluginUIManifest: Codable, Sendable, Hashable {
    public var entry: String
    public var placement: [String]?
    public var title: String?
    public var localizedTitles: [String: String]?
    public var presentation: String?

    public init(
        entry: String,
        placement: [String]? = nil,
        title: String? = nil,
        localizedTitles: [String: String]? = nil,
        presentation: String? = nil
    ) {
        self.entry = entry
        self.placement = placement
        self.title = title
        self.localizedTitles = localizedTitles
        self.presentation = presentation
    }

    public var showsInSidebar: Bool {
        placement?.contains("sidebar") == true
    }

    public var prefersFullScreen: Bool {
        presentation?.lowercased() == "fullscreen"
    }
}

public struct PluginContributes: Codable, Sendable, Hashable {
    public var tools: Bool?
    public var hooks: [String]?
    public var petActions: Bool?
    public var backgroundService: Bool?

    public init(
        tools: Bool? = nil,
        hooks: [String]? = nil,
        petActions: Bool? = nil,
        backgroundService: Bool? = nil
    ) {
        self.tools = tools
        self.hooks = hooks
        self.petActions = petActions
        self.backgroundService = backgroundService
    }
}

public struct PluginManifest: Codable, Sendable, Hashable {
    public var schemaVersion: Int
    public var id: String
    public var name: String
    public var localizedNames: [String: String]?
    public var version: String
    public var author: String?
    public var description: String?
    public var localizedDescriptions: [String: String]?
    public var icon: String?
    public var main: String?
    public var ui: PluginUIManifest?
    public var settings: [PluginSettingDescriptor]?
    public var contributes: PluginContributes?
    /// Opt-in capabilities the plugin asks for, e.g. `["native"]`. Granting is
    /// per-plugin and reversible; absent means the declarative surface only.
    public var capabilities: [String]?

    public init(
        schemaVersion: Int = 1,
        id: String,
        name: String,
        localizedNames: [String: String]? = nil,
        version: String = "1.0.0",
        author: String? = nil,
        description: String? = nil,
        localizedDescriptions: [String: String]? = nil,
        icon: String? = nil,
        main: String? = "backend.js",
        ui: PluginUIManifest? = nil,
        settings: [PluginSettingDescriptor]? = nil,
        contributes: PluginContributes? = nil,
        capabilities: [String]? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.name = name
        self.localizedNames = localizedNames
        self.version = version
        self.author = author
        self.description = description
        self.localizedDescriptions = localizedDescriptions
        self.icon = icon
        self.main = main
        self.ui = ui
        self.settings = settings
        self.contributes = contributes
        self.capabilities = capabilities
    }

    public static func isValidID(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1 ... 96).contains(trimmed.count), trimmed == id else { return false }
        guard !id.hasPrefix("."), !id.hasSuffix("."), !id.contains("..") else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "-" || scalar == "_"
        }
    }

    public func localizedName(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        Self.resolveLocalized(localizedNames, fallback: name, preferredLanguages: preferredLanguages)
    }

    public func localizedDescription(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        Self.resolveLocalized(localizedDescriptions, fallback: description ?? "", preferredLanguages: preferredLanguages)
    }

    public static func resolveLocalized(
        _ map: [String: String]?,
        fallback: String,
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> String {
        guard let map, !map.isEmpty else { return fallback }
        var normalized: [String: String] = [:]
        for (key, value) in map {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            normalized[key.lowercased().replacingOccurrences(of: "_", with: "-")] = trimmed
        }
        for raw in preferredLanguages {
            let tag = raw.lowercased().replacingOccurrences(of: "_", with: "-")
            if let exact = normalized[tag] { return exact }
            if tag.hasPrefix("zh") {
                if tag.contains("hant") || tag.contains("-tw") || tag.contains("-hk") || tag.contains("-mo") {
                    if let hit = normalized["zh-hant"] { return hit }
                } else if let hit = normalized["zh-hans"] {
                    return hit
                }
            }
            if tag.hasPrefix("pt-br"), let hit = normalized["pt-br"] { return hit }
            if let base = tag.split(separator: "-").first.map(String.init), let hit = normalized[base] {
                return hit
            }
        }
        if let en = normalized["en"] { return en }
        return fallback
    }
}

public struct PluginStateEntry: Codable, Sendable, Hashable {
    public var id: String
    public var enabled: Bool
    public var sourceURL: String?
    public var installedVersion: String?
    public var config: [String: JSONValue]
    /// Whether the user granted this plugin the `native` capability. Reversible
    /// from Settings; revoking restores everything the plugin injected/hooked.
    public var nativeGranted: Bool?

    public init(
        id: String,
        enabled: Bool = true,
        sourceURL: String? = nil,
        installedVersion: String? = nil,
        config: [String: JSONValue] = [:],
        nativeGranted: Bool? = nil
    ) {
        self.id = id
        self.enabled = enabled
        self.sourceURL = sourceURL
        self.installedVersion = installedVersion
        self.config = config
        self.nativeGranted = nativeGranted
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
        installedVersion = try container.decodeIfPresent(String.self, forKey: .installedVersion)
        config = try container.decodeIfPresent([String: JSONValue].self, forKey: .config) ?? [:]
        nativeGranted = try container.decodeIfPresent(Bool.self, forKey: .nativeGranted)
    }
}

public struct PluginCatalogSource: Codable, Sendable, Hashable, Identifiable {
    public var id: String { url }
    public var name: String
    public var url: String
    public var isDefault: Bool

    public init(name: String, url: String, isDefault: Bool = false) {
        self.name = name
        self.url = url
        self.isDefault = isDefault
    }
}

public struct PluginRegistryState: Codable, @unchecked Sendable {
    public var plugins: PreservedList<PluginStateEntry>
    public var sources: PreservedList<PluginCatalogSource>
    /// Global kill switch for the `native` capability. Nil means on; turning it
    /// off restores every plugin's injected views, hooks and observers.
    public var nativeMasterEnabled: Bool?

    public init(
        plugins: PreservedList<PluginStateEntry> = PreservedList(),
        sources: PreservedList<PluginCatalogSource> = PreservedList([
            PluginCatalogSource(
                name: PluginPaths.defaultCatalogName,
                url: PluginPaths.defaultCatalogURL,
                isDefault: true
            ),
        ]),
        nativeMasterEnabled: Bool? = nil
    ) {
        self.plugins = plugins
        self.sources = sources
        self.nativeMasterEnabled = nativeMasterEnabled
    }

    public var nativeMasterOn: Bool { nativeMasterEnabled ?? true }

    public var hasEnabledPlugins: Bool {
        plugins.items.contains { $0.enabled }
    }

    public func entry(for id: String) -> PluginStateEntry? {
        plugins.items.first { $0.id == id }
    }

    public mutating func upsert(_ entry: PluginStateEntry) {
        var list = plugins.items
        if let index = list.firstIndex(where: { $0.id == entry.id }) {
            list[index] = entry
        } else {
            list.append(entry)
        }
        plugins.items = list
    }

    public mutating func remove(id: String) {
        plugins.items.removeAll { $0.id == id }
    }
}

public struct PluginCatalogEntry: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var localizedNames: [String: String]?
    public var version: String
    public var author: String?
    public var description: String?
    public var localizedDescriptions: [String: String]?
    public var icon: String?
    public var downloadURL: String
    public var sha256: String?
    public var homepage: String?
    public var tags: [String]?

    public init(
        id: String,
        name: String,
        localizedNames: [String: String]? = nil,
        version: String,
        author: String? = nil,
        description: String? = nil,
        localizedDescriptions: [String: String]? = nil,
        icon: String? = nil,
        downloadURL: String,
        sha256: String? = nil,
        homepage: String? = nil,
        tags: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.localizedNames = localizedNames
        self.version = version
        self.author = author
        self.description = description
        self.localizedDescriptions = localizedDescriptions
        self.icon = icon
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.homepage = homepage
        self.tags = tags
    }

    public func localizedName(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        PluginManifest.resolveLocalized(localizedNames, fallback: name, preferredLanguages: preferredLanguages)
    }

    public func localizedDescription(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        PluginManifest.resolveLocalized(localizedDescriptions, fallback: description ?? "", preferredLanguages: preferredLanguages)
    }
}

public struct PluginCatalogIndex: Codable, Sendable, Hashable {
    public var schemaVersion: Int?
    public var generatedAt: String?
    public var plugins: [PluginCatalogEntry]

    public init(schemaVersion: Int? = 1, generatedAt: String? = nil, plugins: [PluginCatalogEntry] = []) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.plugins = plugins
    }
}

public enum PluginRuntimeState: String, Codable, Sendable, Hashable {
    case running
    case disabled
    case error
    case stopped
}

public struct PluginToolDescriptor: Codable, Sendable, Hashable {
    public var pluginID: String
    public var pluginName: String
    public var name: String
    public var description: String
    public var parameters: JSONValue

    public init(
        pluginID: String,
        pluginName: String,
        name: String,
        description: String,
        parameters: JSONValue
    ) {
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.name = name
        self.description = description
        self.parameters = parameters
    }
}

public struct PluginChatCard: Codable, Sendable, Hashable {
    public var id: String
    public var pluginID: String
    public var pluginName: String
    public var title: String
    public var html: String
    public var height: Double?
    public var panelID: String?

    public init(
        id: String = UUID().uuidString.lowercased(),
        pluginID: String,
        pluginName: String,
        title: String,
        html: String,
        height: Double? = nil,
        panelID: String? = nil
    ) {
        self.id = id
        self.pluginID = pluginID
        self.pluginName = pluginName
        self.title = title
        self.html = html
        self.height = height
        self.panelID = panelID
    }
}

public struct PluginPetAction: Codable, Sendable, Hashable {
    public var pluginID: String
    public var actionID: String
    public var title: String
    public var icon: String?

    public init(pluginID: String, actionID: String, title: String, icon: String? = nil) {
        self.pluginID = pluginID
        self.actionID = actionID
        self.title = title
        self.icon = icon
    }
}

public struct PluginPetBubble: Codable, Sendable, Hashable {
    public var id: String
    public var pluginID: String
    public var text: String
    public var duration: Double
    public var timestamp: Double

    public init(
        id: String = UUID().uuidString.lowercased(),
        pluginID: String,
        text: String,
        duration: Double = 4.0,
        timestamp: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.pluginID = pluginID
        self.text = text
        self.duration = duration
        self.timestamp = timestamp
    }
}

public struct PluginSummary: Codable, Sendable, Hashable {
    public var manifest: PluginManifest
    public var enabled: Bool
    public var state: PluginRuntimeState
    public var lastError: String?
    public var toolNames: [String]
    public var hookNames: [String]
    public var petActionCount: Int
    public var hasUI: Bool

    public init(
        manifest: PluginManifest,
        enabled: Bool,
        state: PluginRuntimeState,
        lastError: String? = nil,
        toolNames: [String] = [],
        hookNames: [String] = [],
        petActionCount: Int = 0,
        hasUI: Bool = false
    ) {
        self.manifest = manifest
        self.enabled = enabled
        self.state = state
        self.lastError = lastError
        self.toolNames = toolNames
        self.hookNames = hookNames
        self.petActionCount = petActionCount
        self.hasUI = hasUI
    }
}

public enum PluginHookEvent: String, Codable, Sendable, Hashable {
    case preToolUse = "PreToolUse"
    case postToolUse = "PostToolUse"
    case beforePrompt = "BeforePrompt"
    case afterTurn = "AfterTurn"
}

public struct PluginHookOutcome: Codable, Sendable, Equatable {
    public var blocked: Bool
    public var reason: String?
    public var modifiedArguments: JSONValue?
    public var modifiedOutput: String?
    public var promptSections: [String]
    public var card: PluginChatCard?

    public init(
        blocked: Bool = false,
        reason: String? = nil,
        modifiedArguments: JSONValue? = nil,
        modifiedOutput: String? = nil,
        promptSections: [String] = [],
        card: PluginChatCard? = nil
    ) {
        self.blocked = blocked
        self.reason = reason
        self.modifiedArguments = modifiedArguments
        self.modifiedOutput = modifiedOutput
        self.promptSections = promptSections
        self.card = card
    }
}

public struct PluginToolCallOutcome: Codable, Sendable, Equatable {
    public var text: String
    public var isError: Bool
    public var card: PluginChatCard?

    public init(text: String, isError: Bool = false, card: PluginChatCard? = nil) {
        self.text = text
        self.isError = isError
        self.card = card
    }
}

public struct PluginLogEntry: Codable, Sendable, Hashable {
    public var timestamp: Double
    public var level: String
    public var pluginID: String
    public var message: String

    public init(timestamp: Double, level: String, pluginID: String, message: String) {
        self.timestamp = timestamp
        self.level = level
        self.pluginID = pluginID
        self.message = message
    }
}

public struct PluginRPCRequest: Codable, Sendable {
    public var id: String
    public var method: String
    public var params: JSONValue?

    public init(id: String = UUID().uuidString.lowercased(), method: String, params: JSONValue? = nil) {
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct PluginRPCResponse: Codable, Sendable {
    public var id: String
    public var result: JSONValue?
    public var error: String?

    public init(id: String, result: JSONValue? = nil, error: String? = nil) {
        self.id = id
        self.result = result
        self.error = error
    }

    /// A result that cannot be serialized must still resolve the original request.
    public func encodedReply() throws -> Data {
        let encoder = JSONEncoder()
        do {
            return try encoder.encode(self)
        } catch {
            return try encoder.encode(Self(id: id, error: "Unable to encode plugin RPC result"))
        }
    }
}

// MARK: - Native capability reverse channel

/// The opt-in capability that unlocks `ctx.native.*`. Declared in the manifest,
/// granted per-plugin by the user, revocable from Settings.
public enum PluginNativeCapability {
    public static let native = "native"
}

/// Method names on the same length-prefixed plugin socket. `registerAppExecutor`
/// upgrades a connection to a persistent bidirectional one; the host then sends
/// `native.exec` / `native.requestGrant` requests down it and the app answers
/// with response frames, while the app pushes `native.event` requests up it.
public enum PluginNativeRPC {
    public static let registerAppExecutor = "registerAppExecutor"
    public static let exec = "native.exec"
    public static let event = "native.event"
    public static let requestGrant = "native.requestGrant"
}

/// Executor operations carried by `native.exec`.
public enum PluginNativeOp {
    public static let query = "query"
    public static let tree = "tree"
    public static let layerTree = "layerTree"
    public static let controllers = "controllers"
    public static let menuItems = "menuItems"
    public static let create = "create"
    public static let set = "set"
    public static let add = "add"
    public static let remove = "remove"
    public static let constrain = "constrain"
    public static let animate = "animate"
    public static let subscribe = "subscribe"
    public static let unsubscribe = "unsubscribe"
    public static let invoke = "invoke"
    public static let hook = "hook"
    public static let unhook = "unhook"
    public static let release = "release"
    public static let restore = "restore"
}

// MARK: - Declarative Native UI Slots

/// Native control contributed to the chat composer toolbar beside the context usage ring.
public struct PluginComposerSlotItem: Codable, Sendable, Hashable {
    public var pluginID: String
    public var itemID: String
    /// `"ring"`, `"badge"`, or `"icon"`.
    public var kind: String
    public var title: String
    public var text: String?
    /// Normalized 0...1 fill for `"ring"` items.
    public var progress: Double?
    /// Semantic token (`accent`, `green`, `orange`, `red`, `purple`, `teal`) or `#RRGGBB`.
    public var color: String?
    public var symbol: String?
    public var order: Int

    public init(
        pluginID: String,
        itemID: String,
        kind: String = "ring",
        title: String,
        text: String? = nil,
        progress: Double? = nil,
        color: String? = nil,
        symbol: String? = nil,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.itemID = itemID
        self.kind = kind
        self.title = title
        self.text = text
        self.progress = progress
        self.color = color
        self.symbol = symbol
        self.order = order
    }
}

/// Declarative mutation targeting a native menu slot (`chat.more`, `settings.more`).
public struct PluginMenuSlotMutation: Codable, Sendable, Hashable {
    public var pluginID: String
    public var mutationID: String
    /// `"chat.more"` or `"settings.more"`.
    public var slot: String
    /// `"add"`, `"hide"`, or `"rename"`.
    public var operation: String
    /// Matches an existing item's English/localized title for `"hide"` / `"rename"`.
    public var target: String?
    public var title: String?
    public var symbol: String?
    public var destructive: Bool
    public var order: Int

    public init(
        pluginID: String,
        mutationID: String,
        slot: String,
        operation: String,
        target: String? = nil,
        title: String? = nil,
        symbol: String? = nil,
        destructive: Bool = false,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.mutationID = mutationID
        self.slot = slot
        self.operation = operation
        self.target = target
        self.title = title
        self.symbol = symbol
        self.destructive = destructive
        self.order = order
    }
}

/// Declarative mutation targeting `SettingsViewController` rows.
public struct PluginSettingsSlotMutation: Codable, Sendable, Hashable {
    public var pluginID: String
    public var mutationID: String
    /// `"add"`, `"hide"`, or `"override"`.
    public var operation: String
    /// `"chat"`, `"agent"`, `"environment"`, `"other"`, or `"about"`.
    public var section: String?
    /// Built-in row key (`"preferences"`, `"desktopPet"`, `"skills"`, `"git"`, etc.).
    public var targetRow: String?
    public var title: String?
    public var detail: String?
    public var toggleValue: Bool?
    public var symbol: String?
    public var order: Int

    public init(
        pluginID: String,
        mutationID: String,
        operation: String,
        section: String? = nil,
        targetRow: String? = nil,
        title: String? = nil,
        detail: String? = nil,
        toggleValue: Bool? = nil,
        symbol: String? = nil,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.mutationID = mutationID
        self.operation = operation
        self.section = section
        self.targetRow = targetRow
        self.title = title
        self.detail = detail
        self.toggleValue = toggleValue
        self.symbol = symbol
        self.order = order
    }
}

/// Action directive returned by a JS UI slot handler (`onTap` / `onToggle`).
public struct PluginUIActionResponse: Codable, Sendable, Equatable {
    public var title: String?
    public var message: String?
    public var openPanel: Bool?
    public var sendPrompt: String?
    public var bubble: String?

    public init(
        title: String? = nil,
        message: String? = nil,
        openPanel: Bool? = nil,
        sendPrompt: String? = nil,
        bubble: String? = nil
    ) {
        self.title = title
        self.message = message
        self.openPanel = openPanel
        self.sendPrompt = sendPrompt
        self.bubble = bubble
    }
}

/// Top status banner rendered globally at the top of the chat interface.
public struct PluginBannerItem: Codable, Sendable, Hashable {
    public var pluginID: String
    public var bannerID: String
    public var title: String
    public var detail: String?
    public var color: String?
    public var actionTitle: String?
    public var order: Int

    public init(
        pluginID: String,
        bannerID: String,
        title: String,
        detail: String? = nil,
        color: String? = nil,
        actionTitle: String? = nil,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.bannerID = bannerID
        self.title = title
        self.detail = detail
        self.color = color
        self.actionTitle = actionTitle
        self.order = order
    }
}

/// Custom global chat slash command (`/name args`) intercepted before sending.
public struct PluginSlashCommandItem: Codable, Sendable, Hashable {
    public var pluginID: String
    public var name: String
    public var description: String

    public init(pluginID: String, name: String, description: String) {
        self.pluginID = pluginID
        self.name = name
        self.description = description
    }
}

/// Custom native quick entry row injected into the sidebar footer area.
public struct PluginSidebarItem: Codable, Sendable, Hashable {
    public var pluginID: String
    public var itemID: String
    public var title: String
    public var subtitle: String?
    public var symbol: String?
    public var order: Int

    public init(
        pluginID: String,
        itemID: String,
        title: String,
        subtitle: String? = nil,
        symbol: String? = nil,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.itemID = itemID
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.order = order
    }
}

/// Active push directive emitted by any plugin (including background services) to
/// present a native toast, alert, or plugin panel on top of the active Luros UI.
public struct PluginUIPresentDirective: Codable, Sendable, Hashable {
    public var id: String
    public var pluginID: String
    /// `"toast"`, `"alert"`, or `"panel"`.
    public var kind: String
    public var title: String?
    public var message: String?
    public var timestamp: Double

    public init(
        id: String = UUID().uuidString.lowercased(),
        pluginID: String,
        kind: String,
        title: String? = nil,
        message: String? = nil,
        timestamp: Double = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.pluginID = pluginID
        self.kind = kind
        self.title = title
        self.message = message
        self.timestamp = timestamp
    }
}

/// Declarative navigation bar item injected into any matching `UIViewController`.
public struct PluginNavBarItem: Codable, Sendable, Hashable {
    public var pluginID: String
    public var itemID: String
    /// Screen class pattern (`"*"`, `"ChatController"`, `"Settings*"`, or comma-separated list).
    public var screen: String
    /// `"right"` (default) or `"left"`.
    public var position: String
    /// `"icon"`, `"text"`, `"ring"`, or `"badge"`.
    public var kind: String
    public var title: String
    public var text: String?
    public var progress: Double?
    public var symbol: String?
    public var color: String?
    public var iconSize: Double?
    public var spacing: Double?
    public var order: Int

    public init(
        pluginID: String,
        itemID: String,
        screen: String = "*",
        position: String = "right",
        kind: String = "icon",
        title: String,
        text: String? = nil,
        progress: Double? = nil,
        symbol: String? = nil,
        color: String? = nil,
        iconSize: Double? = nil,
        spacing: Double? = nil,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.itemID = itemID
        self.screen = screen
        self.position = position
        self.kind = kind
        self.title = title
        self.text = text
        self.progress = progress
        self.symbol = symbol
        self.color = color
        self.iconSize = iconSize
        self.spacing = spacing
        self.order = order
    }
}

/// Cross-screen floating overlay widget rendered on top of the app key window.
public struct PluginOverlayItem: Codable, Sendable, Hashable {
    public var pluginID: String
    public var overlayID: String
    /// Screen class pattern (`"*"` for all screens, or specific screen name(s)).
    public var screen: String
    /// `"ring"`, `"pill"`, `"button"`, or `"html"`.
    public var kind: String
    public var title: String
    public var text: String?
    public var progress: Double?
    public var symbol: String?
    public var color: String?
    public var html: String?
    /// `"topLeft"`, `"topRight"`, `"bottomLeft"`, `"bottomRight"`, `"topCenter"`, or `"bottomCenter"`.
    public var anchor: String
    public var offsetX: Double
    public var offsetY: Double
    public var width: Double?
    public var height: Double?
    public var draggable: Bool
    public var order: Int

    public init(
        pluginID: String,
        overlayID: String,
        screen: String = "*",
        kind: String = "pill",
        title: String,
        text: String? = nil,
        progress: Double? = nil,
        symbol: String? = nil,
        color: String? = nil,
        html: String? = nil,
        anchor: String = "bottomRight",
        offsetX: Double = 16,
        offsetY: Double = 110,
        width: Double? = nil,
        height: Double? = nil,
        draggable: Bool = true,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.overlayID = overlayID
        self.screen = screen
        self.kind = kind
        self.title = title
        self.text = text
        self.progress = progress
        self.symbol = symbol
        self.color = color
        self.html = html
        self.anchor = anchor
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.width = width
        self.height = height
        self.draggable = draggable
        self.order = order
    }
}

/// Universal declarative view-tree patch applied across any matching `UIViewController`.
/// Original state is cached by the global UI engine and automatically restored when removed/disabled.
public struct PluginViewPatch: Codable, Sendable, Hashable {
    public var pluginID: String
    public var patchID: String
    /// Screen class pattern (`"*"` or specific controller name(s)).
    public var screen: String
    /// Target UIView class name (`"UILabel"`, `"UIButton"`, `"UIStackView"`, `"UITableView"`, etc.).
    public var targetType: String?
    /// Target `accessibilityIdentifier` match.
    public var targetID: String?
    /// Case-insensitive substring or exact match against `text` / `title` / `accessibilityLabel`.
    public var targetText: String?
    /// `"setText"`, `"setColor"`, `"hide"`, `"inject"`, or `"addTableRow"`.
    public var operation: String
    /// Value payload (new text for `"setText"`, or subtitle/detail for `"addTableRow"`).
    public var value: String?
    /// Control kind for `"inject"` (`"ring"`, `"badge"`, `"icon"`, `"label"`).
    public var kind: String?
    public var title: String?
    public var detail: String?
    public var progress: Double?
    public var symbol: String?
    public var color: String?
    public var backgroundColor: String?
    /// `"start"` / `"end"` for stack/container injection.
    public var position: String?
    public var toggleValue: Bool?
    public var order: Int

    public init(
        pluginID: String,
        patchID: String,
        screen: String = "*",
        targetType: String? = nil,
        targetID: String? = nil,
        targetText: String? = nil,
        operation: String,
        value: String? = nil,
        kind: String? = nil,
        title: String? = nil,
        detail: String? = nil,
        progress: Double? = nil,
        symbol: String? = nil,
        color: String? = nil,
        backgroundColor: String? = nil,
        position: String? = nil,
        toggleValue: Bool? = nil,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.patchID = patchID
        self.screen = screen
        self.targetType = targetType
        self.targetID = targetID
        self.targetText = targetText
        self.operation = operation
        self.value = value
        self.kind = kind
        self.title = title
        self.detail = detail
        self.progress = progress
        self.symbol = symbol
        self.color = color
        self.backgroundColor = backgroundColor
        self.position = position
        self.toggleValue = toggleValue
        self.order = order
    }
}

/// App-wide appearance token override contributed by a plugin.
public struct PluginThemeOverride: Codable, Sendable, Hashable {
    public var pluginID: String
    public var accentColor: String?
    public var pageBackground: String?
    public var navBarTint: String?
    public var order: Int

    public init(
        pluginID: String,
        accentColor: String? = nil,
        pageBackground: String? = nil,
        navBarTint: String? = nil,
        order: Int = 0
    ) {
        self.pluginID = pluginID
        self.accentColor = accentColor
        self.pageBackground = pageBackground
        self.navBarTint = navBarTint
        self.order = order
    }
}

/// Lightweight node exported to `<DataRoot>/Plugins/ui-tree.json` for `ctx.ui.inspect()`.
public struct PluginViewTreeNode: Codable, Sendable, Equatable {
    public var viewClass: String
    public var id: String?
    public var text: String?
    public var label: String?
    public var hidden: Bool
    public var frame: [Double]
    public var children: [PluginViewTreeNode]?

    public init(
        viewClass: String,
        id: String? = nil,
        text: String? = nil,
        label: String? = nil,
        hidden: Bool = false,
        frame: [Double] = [],
        children: [PluginViewTreeNode]? = nil
    ) {
        self.viewClass = viewClass
        self.id = id
        self.text = text
        self.label = label
        self.hidden = hidden
        self.frame = frame
        self.children = children
    }
}

/// Live active screen stack + summarized view tree exported by the app for `ctx.ui.screens` & `ctx.ui.inspect()`.
public struct PluginScreenTreeSnapshot: Codable, Sendable, Equatable {
    public var updatedAt: Double
    public var topScreen: String
    public var title: String?
    public var visibleScreens: [String]
    public var tree: PluginViewTreeNode?

    public init(
        updatedAt: Double = 0,
        topScreen: String = "",
        title: String? = nil,
        visibleScreens: [String] = [],
        tree: PluginViewTreeNode? = nil
    ) {
        self.updatedAt = updatedAt
        self.topScreen = topScreen
        self.title = title
        self.visibleScreens = visibleScreens
        self.tree = tree
    }
}

/// Aggregated native UI slots snapshot written atomically to `<DataRoot>/Plugins/ui-slots.json`.
public struct PluginUISlotsSnapshot: Codable, Sendable, Equatable {
    public var updatedAt: Double
    public var composerItems: [PluginComposerSlotItem]
    public var banners: [PluginBannerItem]
    public var menuMutations: [PluginMenuSlotMutation]
    public var settingsMutations: [PluginSettingsSlotMutation]
    public var sidebarItems: [PluginSidebarItem]
    public var commands: [PluginSlashCommandItem]
    public var navbarItems: [PluginNavBarItem]
    public var overlays: [PluginOverlayItem]
    public var viewPatches: [PluginViewPatch]
    public var themeOverrides: [PluginThemeOverride]
    public var latestPresent: PluginUIPresentDirective?

    public init(
        updatedAt: Double = 0,
        composerItems: [PluginComposerSlotItem] = [],
        banners: [PluginBannerItem] = [],
        menuMutations: [PluginMenuSlotMutation] = [],
        settingsMutations: [PluginSettingsSlotMutation] = [],
        sidebarItems: [PluginSidebarItem] = [],
        commands: [PluginSlashCommandItem] = [],
        navbarItems: [PluginNavBarItem] = [],
        overlays: [PluginOverlayItem] = [],
        viewPatches: [PluginViewPatch] = [],
        themeOverrides: [PluginThemeOverride] = [],
        latestPresent: PluginUIPresentDirective? = nil
    ) {
        self.updatedAt = updatedAt
        self.composerItems = composerItems
        self.banners = banners
        self.menuMutations = menuMutations
        self.settingsMutations = settingsMutations
        self.sidebarItems = sidebarItems
        self.commands = commands
        self.navbarItems = navbarItems
        self.overlays = overlays
        self.viewPatches = viewPatches
        self.themeOverrides = themeOverrides
        self.latestPresent = latestPresent
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? 0
        composerItems = try c.decodeIfPresent([PluginComposerSlotItem].self, forKey: .composerItems) ?? []
        banners = try c.decodeIfPresent([PluginBannerItem].self, forKey: .banners) ?? []
        menuMutations = try c.decodeIfPresent([PluginMenuSlotMutation].self, forKey: .menuMutations) ?? []
        settingsMutations = try c.decodeIfPresent([PluginSettingsSlotMutation].self, forKey: .settingsMutations) ?? []
        sidebarItems = try c.decodeIfPresent([PluginSidebarItem].self, forKey: .sidebarItems) ?? []
        commands = try c.decodeIfPresent([PluginSlashCommandItem].self, forKey: .commands) ?? []
        navbarItems = try c.decodeIfPresent([PluginNavBarItem].self, forKey: .navbarItems) ?? []
        overlays = try c.decodeIfPresent([PluginOverlayItem].self, forKey: .overlays) ?? []
        viewPatches = try c.decodeIfPresent([PluginViewPatch].self, forKey: .viewPatches) ?? []
        themeOverrides = try c.decodeIfPresent([PluginThemeOverride].self, forKey: .themeOverrides) ?? []
        latestPresent = try c.decodeIfPresent(PluginUIPresentDirective.self, forKey: .latestPresent)
    }

    public static let empty = PluginUISlotsSnapshot()
}

// MARK: - Daemon Supervision Operations

public struct PluginHostStatusResponse: Codable, Sendable, Equatable {
    public var running: Bool
    public var pid: Int32?
    public var socketPath: String

    public init(running: Bool, pid: Int32? = nil, socketPath: String) {
        self.running = running
        self.pid = pid
        self.socketPath = socketPath
    }
}

public struct PluginHostEnsureRequest: OperationRequest {
    public typealias Response = PluginHostStatusResponse
    public static let operation = AppOperation.pluginHostEnsure
    public var forceStart: Bool

    public init(forceStart: Bool = false) {
        self.forceStart = forceStart
    }
}

public struct PluginHostRestartRequest: OperationRequest {
    public typealias Response = PluginHostStatusResponse
    public static let operation = AppOperation.pluginHostRestart
    public init() {}
}

public struct PluginHostStatusRequest: OperationRequest {
    public typealias Response = PluginHostStatusResponse
    public static let operation = AppOperation.pluginHostStatus
    public init() {}
}

public extension LurosService {
    func pluginHostEnsure(forceStart: Bool = false) async throws -> PluginHostStatusResponse {
        try await send(PluginHostEnsureRequest(forceStart: forceStart))
    }

    func pluginHostRestart() async throws -> PluginHostStatusResponse {
        try await send(PluginHostRestartRequest())
    }

    func pluginHostStatus() async throws -> PluginHostStatusResponse {
        try await send(PluginHostStatusRequest())
    }
}
