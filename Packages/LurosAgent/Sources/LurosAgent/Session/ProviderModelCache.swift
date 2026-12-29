import Foundation
import KWWKAI
import LurosCore
import LurosProtocol

/// One model served by a provider account's live model listing, persisted
/// under `LurosDataRoot` without credentials so both account lists and chat
/// sessions know brand-new models immediately.
public struct ProviderCachedModel: Codable, Sendable, Equatable {
    public var id: String
    public var name: String
    public var contextWindow: Int
    public var maxTokens: Int
    public var acceptsImages: Bool
    public var reasoning: Bool
    public var efforts: [String]
    public var thinkingLevelMap: [String: String?]?
    public var serviceTiers: [String]?
    public var wireAPI: String?

    public init(
        id: String,
        name: String,
        contextWindow: Int,
        maxTokens: Int,
        acceptsImages: Bool,
        reasoning: Bool,
        efforts: [String],
        thinkingLevelMap: [String: String?]? = nil,
        serviceTiers: [String]? = nil,
        wireAPI: String? = nil,
    ) {
        self.id = id
        self.name = name
        self.contextWindow = contextWindow
        self.maxTokens = maxTokens
        self.acceptsImages = acceptsImages
        self.reasoning = reasoning
        self.efforts = efforts
        self.thinkingLevelMap = thinkingLevelMap
        self.serviceTiers = serviceTiers
        self.wireAPI = wireAPI
    }

    /// Converts a `KWWKAI.Model` returned by a provider's live catalog into a cached entry.
    public init(from model: Model, includeWireAPI: Bool = true) {
        let levels = model.reasoning ? supportedThinkingLevels(model).map(\.rawValue) : []
        let tiers = model.compat?.serviceTiers?.map(\.rawValue)
        self.init(
            id: model.id,
            name: model.name.isEmpty ? model.id : model.name,
            contextWindow: model.contextWindow,
            maxTokens: model.maxTokens,
            acceptsImages: model.input.contains(.image),
            reasoning: model.reasoning,
            efforts: levels,
            thinkingLevelMap: model.thinkingLevelMap,
            serviceTiers: tiers?.isEmpty == false ? tiers : nil,
            wireAPI: includeWireAPI && !model.api.isEmpty ? model.api : nil,
        )
    }

    /// Applies this live entry onto `original` while preserving provider auth,
    /// endpoint URL, headers, and Codex's zero `maxTokens` rule.
    public func applying(to original: Model, allowWireAPIOverride: Bool = false) -> Model {
        var model = original
        if !name.isEmpty {
            model.name = name
        }
        if contextWindow > 0 {
            model.contextWindow = contextWindow
        }
        if original.api != "chatgpt-codex", maxTokens > 0 {
            model.maxTokens = maxTokens
        }
        model.input = acceptsImages ? [.text, .image] : [.text]
        model.reasoning = reasoning
        if let thinkingLevelMap, !thinkingLevelMap.isEmpty {
            model.thinkingLevelMap = thinkingLevelMap
        }
        if allowWireAPIOverride, let wireAPI, !wireAPI.isEmpty {
            model.api = wireAPI
        }
        if let tiers = serviceTiers?.compactMap(ServiceTier.init(rawValue:)), !tiers.isEmpty || wireAPI == "chatgpt-codex" {
            var compat = model.compat ?? ModelCompat()
            compat.serviceTiers = tiers
            model.compat = compat
        }
        return model
    }

    /// Capabilities representation for Settings inspection.
    public func capabilities(catalogProvider: String? = nil) -> AgentModelCapabilities {
        AgentModelCapabilities(
            contextWindow: contextWindow > 0 ? contextWindow : nil,
            maxTokens: maxTokens > 0 ? maxTokens : nil,
            acceptsImages: acceptsImages,
            reasoning: reasoning,
            catalogName: id,
            catalogTitle: name,
            catalogProvider: catalogProvider,
            source: "live",
            wireAPI: wireAPI,
        )
    }

    /// Supported reasoning efforts in `AgentReasoningEffort` order.
    public var reasoningEfforts: [AgentReasoningEffort] {
        guard reasoning else { return [] }
        var levels: [AgentReasoningEffort] = []
        for effort in efforts {
            switch effort.lowercased() {
            case "none":
                if !levels.contains(.off) { levels.append(.off) }
            default:
                guard let level = AgentReasoningEffort(rawValue: effort.lowercased()),
                      !levels.contains(level)
                else { continue }
                levels.append(level)
            }
        }
        if wireAPI != "chatgpt-codex", !levels.isEmpty, !levels.contains(.off) {
            levels.insert(.off, at: 0)
        }
        return levels
    }

    /// Supported processing tiers (`priority`, `ultrafast`).
    public var resolvedServiceTiers: [AgentServiceTier] {
        (serviceTiers ?? []).compactMap(AgentServiceTier.init(rawValue:))
    }
}

/// Per-account live model catalog cache, persisted without credentials under
/// `LurosDataRoot` so account pickers and chat sessions resolve brand-new models
/// without depending solely on kwwk's bundled catalog.
public final class ProviderModelCache: @unchecked Sendable {
    public static let shared = ProviderModelCache()

    private struct StoredCatalog: Codable {
        var fetchedAt: Date
        var models: [ProviderCachedModel]
    }

    private struct Key: Hashable {
        var rootPath: String
        var storeID: String
    }

    private let lock = NSLock()
    private var memory: [Key: StoredCatalog] = [:]

    public init() {}

    public func models(for storeID: String, dataRoot: LurosDataRoot? = nil) -> [ProviderCachedModel]? {
        catalog(for: storeID, dataRoot: dataRoot)?.models
    }

    public func model(for storeID: String, id: String, dataRoot: LurosDataRoot? = nil) -> ProviderCachedModel? {
        models(for: storeID, dataRoot: dataRoot)?.first { $0.id == id }
    }

    public func store(
        _ models: [ProviderCachedModel],
        for storeID: String,
        dataRoot: LurosDataRoot? = nil,
    ) {
        let root = dataRoot ?? .current
        let key = Key(rootPath: root.url.path, storeID: storeID)
        let entry = StoredCatalog(fetchedAt: Date(), models: models)
        lock.withLock {
            memory[key] = entry
        }
        writeToDisk(entry, storeID: storeID, dataRoot: root)
    }

    public func remove(storeID: String, dataRoot: LurosDataRoot? = nil) {
        let root = dataRoot ?? .current
        let key = Key(rootPath: root.url.path, storeID: storeID)
        lock.withLock {
            _ = memory.removeValue(forKey: key)
        }
        let url = root.providerModelsFile(for: storeID)
        try? FileManager.default.removeItem(at: url)
    }

    private func catalog(for storeID: String, dataRoot: LurosDataRoot?) -> StoredCatalog? {
        let root = dataRoot ?? .current
        let key = Key(rootPath: root.url.path, storeID: storeID)
        if let cached = lock.withLock({ memory[key] }) {
            return cached
        }
        guard let disk = readFromDisk(storeID: storeID, dataRoot: root) else { return nil }
        lock.withLock {
            memory[key] = disk
        }
        return disk
    }

    private func readFromDisk(storeID: String, dataRoot: LurosDataRoot) -> StoredCatalog? {
        let url = dataRoot.providerModelsFile(for: storeID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONCoding.decode(StoredCatalog.self, from: data)
        } catch {
            UnreadableFile.setAside(url)
            return nil
        }
    }

    private func writeToDisk(_ catalog: StoredCatalog, storeID: String, dataRoot: LurosDataRoot) {
        let url = dataRoot.providerModelsFile(for: storeID)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONCoding.encode(catalog)
            try data.write(to: url, options: .atomic)
        } catch {
            // Non-fatal: in-memory cache still holds the fetched roster for this process.
        }
    }
}
