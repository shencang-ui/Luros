import LurosAgent
import LurosProtocol
import Dispatch
import Foundation
import KWWKAI
import os

/// The reasoning levels each WorkBuddy model was last seen offering, per
/// store id, for ten minutes.
///
/// `fetch` reads the account's config, which names the models and their
/// levels together, while the account list needs the same levels without a
/// request of its own: what a fetch kept answers the list, and a model no
/// fetch has covered yet falls back to the bundled rows. Ten minutes is
/// what kwwk keeps a gate's own listing for: the config does not change
/// often, and an account list is drawn every time Settings opens.
final class WorkBuddyEffortCache: @unchecked Sendable {
    static let shared = WorkBuddyEffortCache()

    private let lock = NSLock()
    private var entries: [String: (efforts: [String: [AgentReasoningEffort]], at: Date)] = [:]
    private let lifetime: TimeInterval = 10 * 60

    /// Objective-C cannot carry these dictionaries, so the accessors stay
    /// plain (AGENTS.md ▸ Hard rules).
    func efforts(for storeID: String) -> [String: [AgentReasoningEffort]]? {
        lock.withLock {
            guard let entry = entries[storeID], Date().timeIntervalSince(entry.at) < lifetime else { return nil }
            return entry.efforts
        }
    }

    func store(_ efforts: [String: [AgentReasoningEffort]], for storeID: String) {
        lock.withLock { entries[storeID] = (efforts, Date()) }
    }
}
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
        if provider == .antigravity,
           let cached = AntigravityModelCache.shared.models(for: accountStoreID, dataRoot: dataRoot),
           !cached.isEmpty
        {
            return cached.map(\.id)
        }
        let catalog = catalogKey(provider, credentials: credentials)
        var models = catalog.map { ModelCatalogIndex.providerModels(for: $0).map(\.id) } ?? []
        if provider == .antigravity {
            for supplement in AntigravityCatalogSupplement.entries where !models.contains(supplement.id) {
                models.insert(supplement.id, at: 0)
            }
        }
        if case let .string(model)? = credentials.extras[AgentSignInField.defaultModel.rawValue], !model.isEmpty {
            models.removeAll { $0 == model }
            models.insert(model, at: 0)
        }
        return models
    }

    /// What the catalogs say about an account's models, both answers at once:
    /// the reasoning levels each model takes and what it was read as.
    ///
    /// An account list asks for both for every signed-in account, so they are
    /// found together: kwwk's rows for the account's key first, then one
    /// batched lookup over the catalogs Luros reads for whatever those rows
    /// did not name — `cn:deepseek-v4.1-flash` reasons, and at the levels
    /// DeepSeek's entry gives it. One read of the two tables and one check of
    /// models.dev's file serve the whole account, where a lookup per model and
    /// per answer used to sit behind each of them.
    struct CatalogFacts: Sendable {
        var reasoningEfforts: [String: [AgentReasoningEffort]]
        var capabilities: [String: AgentModelCapabilities]
    }

    /// A model the live WorkBuddy config named keeps its own levels; one it did
    /// not is what the catalogs say — see `fetch`, which fills the cache.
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
        if let catalog {
            for model in ModelCatalogIndex.providerModels(for: catalog) where model.reasoning {
                efforts[model.id] = supportedThinkingLevels(model).compactMap { AgentReasoningEffort(rawValue: $0.rawValue) }
            }
        }
        // Nothing to read for an account with no model, and an empty batch
        // would check models.dev's file for nothing.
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
                    source: capabilities[id]?.source ?? "catalog",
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
        }
        // A model the live config named keeps its own levels; one it did not
        // is what the catalogs above say.
        let levels = efforts.merging(WorkBuddyEffortCache.shared.efforts(for: accountStoreID) ?? [:]) { _, live in live }
        // Says in the device log how the catalogs read this account's models: a
        // model with no entry and a page that has not reloaded look the same on
        // screen, and this tells the two apart. The timing is the whole read:
        // the bundled rows and the batched lookup, never a credential.
        Logger(subsystem: "com.fluoxetine.luros", category: "ModelCatalog")
            .notice("named \(capabilities.count, privacy: .public) of \(models.count, privacy: .public) \(accountStoreID, privacy: .public) models, key \(catalog ?? "-", privacy: .public), \(Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000), privacy: .public) ms")
        return CatalogFacts(reasoningEfforts: levels, capabilities: capabilities)
    }

    /// The reasoning levels each model takes, keyed by its id.
    ///
    /// WorkBuddy's own config is the authority: `fetch` reads it and keeps
    /// what each model offers, and a model it named answers from there. A
    /// model the config has not been read for — the account list is drawn
    /// before any fetch, and again after a restart — falls back to the
    /// bundled row, which is what the picker showed before this was
    /// live; `catalogFacts` answers for what neither named.
    static func reasoningEfforts(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String] = [],
    ) -> [String: [AgentReasoningEffort]] {
        catalogFacts(provider, credentials: credentials, models: models).reasoningEfforts
    }

    /// What the catalogs say about each of the account's models, for the
    /// settings page to name and to fill its overrides from.
    static func capabilities(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
        models: [String],
    ) -> [String: AgentModelCapabilities] {
        catalogFacts(provider, credentials: credentials, models: models).capabilities
    }

    /// The tiers Luros offers that the catalog lists for each of the
    /// provider's models (only ChatGPT Codex's, today); a model with none is
    /// left out.
    static func serviceTiers(
        _ provider: AgentProvider,
        credentials: OAuthCredentials,
    ) -> [String: [AgentServiceTier]] {
        guard let catalog = catalogKey(provider, credentials: credentials) else { return [:] }
        return Dictionary(uniqueKeysWithValues: ModelsCatalog.models(for: catalog).compactMap { model in
            let tiers = (model.compat?.serviceTiers ?? []).compactMap { AgentServiceTier(rawValue: $0.rawValue) }
            return tiers.isEmpty ? nil : (model.id, tiers)
        })
    }

    /// The limits each of `models` has when the user sets none, as a session
    /// resolves it: what the settings show beside a field left empty. The
    /// registration is kwwk's, from the stored key, and asks the network
    /// nothing. A model that does not resolve is left out.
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
        // Trae's roster and Raccoon's catalogue are the account's own, read
        // from its gate; kwwk's bundled rows are a seed for when the gate
        // does not answer. The token goes as it is stored; a session renews
        // its own.
        if let site = TraeSite.site(id: provider.storeID) {
            let live = try? await TraeModels.fetch(site: site, credentials: credentials)
            return live?.map(\.id) ?? list(provider, storeID: accountStoreID, credentials: credentials, dataRoot: dataRoot)
        }
        if provider == .raccoon {
            let live = try? await RaccoonModels.fetch(credentials: credentials)
            return live?.map(\.id) ?? list(provider, storeID: accountStoreID, credentials: credentials, dataRoot: dataRoot)
        }
        // WorkBuddy's plans answer their own model list, which is the one its
        // picker shows: the bundled rows are magpie's written-in picks and
        // miss the models the account's config adds. Both builds sign in in
        // the browser, so this sits before the key check below. A config
        // that cannot be read leaves the bundled rows in place rather than
        // emptying the picker.
        if let site = WorkBuddySite.site(id: provider.storeID) {
            if let live = try? await WorkBuddyModels.fetch(site: site, credentials: credentials),
               !live.isEmpty
            {
                // The levels are the same answer as the list: keeping them
                // here saves `reasoningEfforts` a request of its own, and
                // keeps the two from disagreeing.
                // Keyed by id: a config that names one twice keeps the
                // first, where `uniqueKeysWithValues` would trap.
                var levels: [String: [AgentReasoningEffort]] = [:]
                for listing in live where levels[listing.model.id] == nil {
                    levels[listing.model.id] = supportedThinkingLevels(listing.model)
                        .compactMap { AgentReasoningEffort(rawValue: $0.rawValue) }
                }
                WorkBuddyEffortCache.shared.store(levels, for: accountStoreID)
                return live.map(\.model.id)
            }
            return list(provider, storeID: accountStoreID, credentials: credentials, dataRoot: dataRoot)
        }
        guard usesAPIKey(provider, credentials: credentials),
              let request = modelRequest(provider, credentials: credentials)
        else { return list(provider, storeID: accountStoreID, credentials: credentials, dataRoot: dataRoot) }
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
        } catch is CancellationError { throw CancellationError() }
        catch { throw LurosError(.unavailable, "Unable to fetch models. You can retry or add a model ID manually.") }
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
