import LurosAgent
import LurosProtocol
import Dispatch
import Foundation
import KWWKAI
import os

/// The endpoint's model family is distinct from its wire format. DeepSeek's
/// Anthropic endpoint accepts Claude aliases but still runs DeepSeek models.
enum ProviderModels {
    /// The extra a sign-in records its method in, where the provider offers more than one.
    static let signInMethodExtra = "lurosSignInMethod"

    static func usesAPIKey(_ provider: AgentProvider, credentials: OAuthCredentials) -> Bool {
        if case let .string(method)? = credentials.extras[signInMethodExtra] {
            return method == AgentSignInMethod.apiKey.rawValue
        }
        return provider.signInMethod == .apiKey
    }

    static func isDeepSeek(_ credentials: OAuthCredentials) -> Bool {
        DeepSeekProvider.isOfficial(credentials)
    }

    /// The kwwk model catalog the account's models come from.
    private static func catalogKey(_ provider: AgentProvider, credentials: OAuthCredentials) -> String? {
        provider == .deepSeek || isDeepSeek(credentials)
            ? "deepseek"
            : providerDescriptor(forStoreId: provider.kind.storeID)?.catalogKey
    }

    static func list(
        _ provider: AgentProvider,
        storeID: String? = nil,
        credentials: OAuthCredentials,
        dataRoot: LurosDataRoot? = nil,
    ) -> [String] {
        let accountStoreID = storeID ?? provider.storeID
        var models: [String]
        if provider == .antigravity,
           let cached = AntigravityModelCache.shared.models(for: accountStoreID, dataRoot: dataRoot),
           !cached.isEmpty
        {
            return cached.map(\.id)
        } else if provider != .antigravity,
                  !isDeepSeek(credentials),
                  let cached = ProviderModelCache.shared.models(for: accountStoreID, dataRoot: dataRoot),
                  !cached.isEmpty
        {
            models = cached.map(\.id)
        } else {
            let catalog = catalogKey(provider, credentials: credentials)
            models = catalog.map { ModelsCatalog.models(for: $0).map(\.id) } ?? []
            if provider == .antigravity {
                for supplement in AntigravityCatalogSupplement.entries where !models.contains(supplement.id) {
                    models.insert(supplement.id, at: 0)
                }
            }
        }
        if case let .string(model)? = credentials.extras[AgentSignInField.defaultModel.rawValue], !model.isEmpty {
            models.removeAll { $0 == model }
            models.insert(model, at: 0)
        }
        return models
    }

    /// What the catalogs and live caches say about an account's models, all
    /// answers at once: reasoning levels, capabilities, and service tiers.
    struct CatalogFacts: Sendable {
        var reasoningEfforts: [String: [AgentReasoningEffort]]
        var capabilities: [String: AgentModelCapabilities]
        var serviceTiers: [String: [AgentServiceTier]] = [:]
    }

    static func catalogFacts(
        _ provider: AgentProvider,
        storeID: String? = nil,
        credentials: OAuthCredentials,
        models: [String],
        dataRoot: LurosDataRoot? = nil,
    ) -> CatalogFacts {
        if let dataRoot { ModelCatalogIndex.use(dataRoot: dataRoot) }
        let started = DispatchTime.now().uptimeNanoseconds
        let accountStoreID = storeID ?? provider.storeID
        let catalog = catalogKey(provider, credentials: credentials)
        var efforts: [String: [AgentReasoningEffort]] = [:]
        var tiers: [String: [AgentServiceTier]] = [:]
        if let catalog {
            for model in ModelsCatalog.models(for: catalog) {
                if model.reasoning {
                    efforts[model.id] = supportedThinkingLevels(model).compactMap { AgentReasoningEffort(rawValue: $0.rawValue) }
                }
                let catalogTiers = (model.compat?.serviceTiers ?? []).compactMap { AgentServiceTier(rawValue: $0.rawValue) }
                if !catalogTiers.isEmpty {
                    tiers[model.id] = catalogTiers
                }
            }
        }
        let found: [String: ModelCatalogIndex.Entry] = models.isEmpty
            ? [:]
            : ModelCatalogIndex().entries(for: models, catalogKey: catalog)
        for id in models where efforts[id] == nil {
            guard let levels = found[id]?.reasoningEfforts, !levels.isEmpty else { continue }
            efforts[id] = levels
        }
        var capabilities: [String: AgentModelCapabilities] = [:]
        for id in models {
            guard let entry = found[id] else { continue }
            capabilities[id] = entry.capabilities
        }
        if provider == .antigravity,
           let cached = AntigravityModelCache.shared.models(for: accountStoreID, dataRoot: dataRoot)
        {
            let byID = Dictionary(uniqueKeysWithValues: cached.map { ($0.id, $0) })
            for id in models {
                guard let live = byID[id] else { continue }
                let liveEfforts = live.efforts.compactMap { AgentReasoningEffort(rawValue: $0) }
                if !liveEfforts.isEmpty {
                    efforts[id] = liveEfforts
                } else if !live.reasoning {
                    efforts[id] = nil
                }
                capabilities[id] = AgentModelCapabilities(
                    contextWindow: live.contextWindow > 0 ? live.contextWindow : capabilities[id]?.contextWindow,
                    maxTokens: live.maxTokens > 0 ? live.maxTokens : capabilities[id]?.maxTokens,
                    acceptsImages: live.acceptsImages,
                    reasoning: live.reasoning,
                    catalogName: capabilities[id]?.catalogName ?? live.id,
                    catalogTitle: live.name,
                    catalogProvider: capabilities[id]?.catalogProvider ?? AntigravityModels.provider,
                    source: "live",
                )
            }
        } else if provider == .antigravity {
            for id in models {
                guard let supplement = AntigravityCatalogSupplement.entry(for: id) else { continue }
                let supplementEfforts = supplement.efforts.compactMap { AgentReasoningEffort(rawValue: $0) }
                if !supplementEfforts.isEmpty {
                    efforts[id] = supplementEfforts
                }
                capabilities[id] = AgentModelCapabilities(
                    contextWindow: supplement.contextWindow,
                    maxTokens: supplement.maxTokens,
                    acceptsImages: supplement.acceptsImages,
                    reasoning: supplement.reasoning,
                    catalogName: capabilities[id]?.catalogName ?? supplement.id,
                    catalogTitle: supplement.name,
                    catalogProvider: capabilities[id]?.catalogProvider ?? AntigravityModels.provider,
                    source: capabilities[id]?.source ?? "catalog",
                )
            }
        } else if let cached = ProviderModelCache.shared.models(for: accountStoreID, dataRoot: dataRoot) {
            var byID: [String: ProviderCachedModel] = [:]
            for item in cached where byID[item.id] == nil {
                byID[item.id] = item
            }
            for id in models {
                guard let live = byID[id] else { continue }
                let liveEfforts = live.reasoningEfforts
                if !liveEfforts.isEmpty {
                    efforts[id] = liveEfforts
                } else if !live.reasoning {
                    efforts[id] = nil
                }
                let liveTiers = live.resolvedServiceTiers
                if !liveTiers.isEmpty || (provider == .openAICodex && live.serviceTiers != nil) {
                    tiers[id] = liveTiers
                }
                capabilities[id] = live.capabilities(catalogProvider: catalog ?? accountStoreID)
            }
        }
        // Any model missing catalog/live capabilities, service tiers, or
        // multi-protocol wire routing (including models matched only by
        // models.dev) inherits missing fields from its closest same-provider
        // sibling (`gpt-6.3-astra` <- `gpt-6.2-astra`).
        for id in models where capabilities[id] == nil
            || tiers[id] == nil
            || (provider == .githubCopilot && capabilities[id]?.wireAPI == nil)
        {
            guard let inherited = ModelFamilyFallback.resolve(
                for: id,
                storeID: accountStoreID,
                catalogKey: catalog,
                dataRoot: dataRoot,
            ) else { continue }
            if capabilities[id] == nil {
                capabilities[id] = inherited.capabilities
            } else if provider == .githubCopilot, capabilities[id]?.wireAPI == nil,
                      let wire = inherited.wireAPI, !wire.isEmpty
            {
                capabilities[id]?.wireAPI = wire
            }
            if efforts[id] == nil, !inherited.reasoningEfforts.isEmpty,
               !(provider == .openAICodex && capabilities[id]?.reasoning == false)
            {
                efforts[id] = inherited.reasoningEfforts
            }
            if tiers[id] == nil, !inherited.resolvedServiceTiers.isEmpty {
                tiers[id] = inherited.resolvedServiceTiers
            }
        }
        Logger(subsystem: "com.fluoxetine.luros", category: "ModelCatalog")
            .notice("named \(capabilities.count, privacy: .public) of \(models.count, privacy: .public) \(accountStoreID, privacy: .public) models, key \(catalog ?? "-", privacy: .public), \(Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000), privacy: .public) ms")
        return CatalogFacts(reasoningEfforts: efforts, capabilities: capabilities, serviceTiers: tiers)
    }

    static func reasoningEfforts(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String] = [],
    ) -> [String: [AgentReasoningEffort]] {
        catalogFacts(provider, credentials: credentials, models: models).reasoningEfforts
    }

    static func capabilities(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String],
    ) -> [String: AgentModelCapabilities] {
        catalogFacts(provider, credentials: credentials, models: models).capabilities
    }

    /// The tiers Luros offers that the catalog, live cache, or family
    /// inheritance lists for each of the provider's models.
    static func serviceTiers(
        _ provider: AgentProvider,
        storeID: String? = nil,
        credentials: OAuthCredentials,
        models: [String] = [],
        dataRoot: LurosDataRoot? = nil,
    ) -> [String: [AgentServiceTier]] {
        catalogFacts(
            provider,
            storeID: storeID,
            credentials: credentials,
            models: models,
            dataRoot: dataRoot,
        ).serviceTiers
    }

    static func automaticLimits(
        _ provider: AgentProvider,
        storeID: String? = nil,
        credentials: OAuthCredentials,
        models: [String],
        dataRoot: LurosDataRoot? = nil,
    ) async -> [String: AgentModelLimits] {
        let resolvedStoreID = storeID ?? provider.storeID
        let base = AccountIDs.base(of: resolvedStoreID)
        let refreshers = KimiIdentity.refreshers(for: base)
        let manager = OAuthManager(
            source: DeliveredCredentialSource([resolvedStoreID: credentials]),
            providers: base == resolvedStoreID ? refreshers : refreshers.map { AccountRefresher(base: $0, id: resolvedStoreID) },
        )
        var limits: [String: AgentModelLimits] = [:]
        for model in models where limits[model] == nil && !model.isEmpty && model.count <= 256 {
            guard let resolved = try? await ProviderRegistration.resolve(
                storeID: resolvedStoreID,
                manager: manager,
                modelOverride: model,
                dataRoot: dataRoot,
            ) else { continue }
            limits[model] = AgentModelLimits.automatic(of: resolved.model)
        }
        return limits
    }

    static func fetch(
        _ provider: AgentProvider,
        storeID: String? = nil,
        credentials: OAuthCredentials,
        dataRoot: LurosDataRoot? = nil,
        codexDiscovery: @Sendable (OAuthCredentials) async throws -> [ProviderCachedModel] = ProviderLiveDiscovery.fetchCodexModels,
    ) async throws -> [String] {
        let accountStoreID = storeID ?? provider.storeID
        if provider == .antigravity {
            let payload = try await AntigravityLiveDiscovery.fetchAvailableModels(
                credentials: credentials,
                client: URLSessionHTTPClient.shared,
            )
            let parsed = AntigravityModelParser.parse(payload: payload)
            guard !parsed.isEmpty else {
                throw LurosError(.unavailable, "The provider did not return a model list.")
            }
            AntigravityModelCache.shared.store(
                parsed,
                for: accountStoreID,
                projectID: AntigravityOAuth.projectId(credentials),
                dataRoot: dataRoot,
            )
            return parsed.map(\.id)
        }
        if !usesAPIKey(provider, credentials: credentials) {
            if let live = try await fetchOAuthModels(
                provider,
                storeID: accountStoreID,
                credentials: credentials,
                codexDiscovery: codexDiscovery,
            ), !live.isEmpty {
                try Task.checkCancellation()
                ProviderModelCache.shared.store(live, for: accountStoreID, dataRoot: dataRoot)
                return live.map(\.id)
            }
            return list(provider, storeID: accountStoreID, credentials: credentials, dataRoot: dataRoot)
        }
        guard let request = modelRequest(provider, credentials: credentials) else {
            return list(provider, storeID: accountStoreID, credentials: credentials, dataRoot: dataRoot)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  data.count <= 4 * 1024 * 1024,
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let models = (root["data"] ?? root["models"]) as? [[String: Any]]
            else { throw LurosError(.unavailable, "The provider did not return a model list.") }
            let ids = models.compactMap { ($0["id"] ?? $0["name"]) as? String }
                .map { $0.hasPrefix("models/") ? String($0.dropFirst(7)) : $0 }
                .filter { !$0.isEmpty && $0.count <= 256 }
            return Array(Set(ids)).sorted()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LurosError(.unavailable, "Unable to fetch models. You can retry or add a model ID manually.")
        }
    }

    private static func fetchOAuthModels(
        _ provider: AgentProvider,
        storeID: String,
        credentials: OAuthCredentials,
        codexDiscovery: @Sendable (OAuthCredentials) async throws -> [ProviderCachedModel],
    ) async throws -> [ProviderCachedModel]? {
        let baseProvider = provider.kind
        switch baseProvider {
        case .openAICodex:
            return try await codexDiscovery(credentials)
        case .githubCopilot:
            return try await ProviderLiveDiscovery.fetchCopilotModels(credentials: credentials)
        case .anthropicOAuth:
            return try await ProviderLiveDiscovery.fetchAnthropicOAuthModels(credentials: credentials)
        case .xai:
            return try await ProviderLiveDiscovery.fetchXAIModels(credentials: credentials)
        case .cursor:
            let live = try await CursorModelCatalog.fetchUsableModels(apiKey: credentials.access)
            return live.map { ProviderCachedModel(from: $0, includeWireAPI: false) }
        case .devin:
            let live = try await DevinModels.fetch(apiKey: credentials.access)
            return live.map { ProviderCachedModel(from: $0, includeWireAPI: false) }
        case .kiro:
            let live = try await KiroModels.fetch(credentials: credentials)
            return live.map { ProviderCachedModel(from: $0, includeWireAPI: false) }
        case .qoder, .qoderCN:
            let site = QoderSite.of(baseProvider.storeID)
            let live = try await QoderModels.fetch(site: site, credentials: credentials)
            return live.map { ProviderCachedModel(from: $0, includeWireAPI: false) }
        case .trae, .traeIntl:
            guard let site = TraeSite.site(id: baseProvider.storeID) else { return nil }
            guard let live = try? await TraeModels.fetch(site: site, credentials: credentials), !live.isEmpty else {
                return nil
            }
            return live.map { ProviderCachedModel(from: $0, includeWireAPI: false) }
        case .raccoon:
            guard let live = try? await RaccoonModels.fetch(credentials: credentials), !live.isEmpty else {
                return nil
            }
            return live.map { ProviderCachedModel(from: $0, includeWireAPI: false) }
        case .workBuddy, .workBuddyAI:
            guard let site = WorkBuddySite.site(id: baseProvider.storeID),
                  let live = try? await WorkBuddyModels.fetch(site: site, credentials: credentials),
                  !live.isEmpty
            else { return nil }
            return live.map { ProviderCachedModel(from: $0.model, includeWireAPI: false) }
        case .kimiCoding, .kimiCodingGlobal:
            guard let site = KimiSite.site(id: baseProvider.storeID) else { return nil }
            return await ProviderLiveDiscovery.fetchKimiModels(site: site, credentials: credentials)
        case .zai, .zaiCodingCN:
            return await ProviderLiveDiscovery.fetchZAIModels(storeID: storeID, credentials: credentials)
        default:
            return nil
        }
    }

    static func modelRequest(_ provider: AgentProvider, credentials: OAuthCredentials) -> URLRequest? {
        // OpenCode lists a plan's models at `<root>/v1/models`. Its key goes
        // to opencode.ai alone, as kwwk's routes send it, whatever address an
        // imported credential names.
        if let plan = OpenCodePlan.plan(id: provider.storeID) {
            guard let url = URL(string: plan.rootURL + "/v1/models") else { return nil }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
            return request
        }
        let configured: String? = if case let .string(value)? = credentials.extras[AgentSignInField.baseURL.rawValue] {
            value
        } else {
            nil
        }
        let defaultURL = provider.keyFields.first { $0.field == .baseURL }?.defaultValue
            ?? (provider == .openRouter ? "https://openrouter.ai/api/v1" : nil)
        guard let base = configured ?? defaultURL, var url = URLComponents(string: base) else { return nil }
        if url.host?.lowercased() == "api.deepseek.com" {
            url.path = "/models"
        } else if provider == .anthropic {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            url.path = "/" + path + (path.hasSuffix("v1") ? "/models" : "/v1/models")
            url.path = url.path.replacingOccurrences(of: "//", with: "/")
        } else if [.openAI, .openAICompatible, .openRouter, .deepSeek].contains(provider.kind) {
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            url.path = "/" + (path.isEmpty ? "v1" : path) + "/models"
        } else if provider == .google {
            url.path = "/v1beta/models"
        } else {
            return nil
        }
        guard let endpoint = url.url else { return nil }
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        if provider == .anthropic, !isDeepSeek(credentials) {
            request.setValue(credentials.access, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else if provider == .google {
            request.setValue(credentials.access, forHTTPHeaderField: "x-goog-api-key")
        } else {
            request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}
