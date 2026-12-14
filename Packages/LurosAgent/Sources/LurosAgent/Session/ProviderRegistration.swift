import LurosProtocol
import Foundation
import KWWKAI

/// The same registration for account verification and conversation requests.
/// kwwk owns the transports; Luros adds DeepSeek's separate credential and
/// restores the catalog capabilities its generic Chat Completions login loses.
public enum ProviderRegistration {
    public static func resolve(
        storeID: String,
        manager: OAuthManager,
        modelOverride: String? = nil,
        parameters: AgentModelParameters? = nil,
        quotaStore: QuotaCacheStore? = nil,
        dataRoot: LurosDataRoot? = nil,
        refreshAntigravityCatalog: Bool = false,
    ) async throws -> ResolvedAuth? {
        guard let credentials = try await manager.credentials(for: storeID) else { return nil }
        // A second account of one provider (`anthropic#2`) registers as the
        // provider, from its own credentials, the way a further endpoint does
        // (owner, 2026-11-28).
        let baseStoreID = AccountIDs.base(of: storeID)
        if baseStoreID == CredentialProviderID.deepSeek {
            let id = modelOverride ?? DeepSeekProvider.extra("defaultModel", in: credentials) ?? DeepSeekProvider.defaultModel
            let base = DeepSeekProvider.extra("baseUrl", in: credentials) ?? DeepSeekProvider.baseURL
            let fallback = Model(id: id, api: "openai-completions", provider: "deepseek", baseURL: base)
            let model = ModelResolver.resolving(
                DeepSeekProvider.applyingCatalog(to: fallback),
                catalogKey: "deepseek",
                parameters: parameters,
            )
            await APIRegistry.shared.register(OpenAICompletionsProvider(), scope: model.provider)
            return ResolvedAuth(model: model, modelLabel: "\(model.name) from DeepSeek", authResolver: { _, _ in
                ResolvedProviderAuth(token: credentials.access, scheme: .bearer)
            })
        }
        let registered: ResolvedAuth? = if CredentialProviderID.endpointNumber(baseStoreID) != nil {
            // kwwk knows one OpenAI-compatible login, by its store id. A
            // further endpoint is registered as that login, from its own
            // credentials: the model carries its base URL, and the key is
            // bound to this resolution below.
            try await registerStored(
                storeId: CredentialProviderID.openAICompatible,
                manager: OAuthManager(
                    source: DeliveredCredentialSource([CredentialProviderID.openAICompatible: credentials]),
                ),
                modelOverride: modelOverride,
            )
        } else if baseStoreID != storeID {
            try await registerStored(
                storeId: baseStoreID,
                manager: OAuthManager(
                    source: AccountAliasedCredentialSource(manager: manager, alias: baseStoreID, target: storeID),
                    providers: KimiIdentity.refreshers(for: baseStoreID),
                ),
                modelOverride: modelOverride,
            )
        } else {
            try await registerStored(storeId: storeID, manager: manager, modelOverride: modelOverride)
        }
        guard let resolved = registered else { return nil }
        if let quotaStore {
            if baseStoreID == CredentialProviderID.anthropicOAuth,
               let existing = await APIRegistry.shared.provider(scope: "anthropic", api: resolved.model.api) as? AnthropicProvider
            {
                let existingObserver = existing.client as? QuotaHeaderObservingHTTPClient
                if existingObserver?.storeID != storeID {
                    let observingClient = QuotaHeaderObservingHTTPClient(
                        inner: existingObserver?.inner ?? existing.client,
                        storeID: storeID,
                        store: quotaStore,
                    )
                    let wrapped = AnthropicProvider(
                        api: existing.api,
                        client: observingClient,
                        defaultBaseURL: existing.defaultBaseURL,
                        defaultAPIKey: existing.defaultAPIKey,
                        apiVersion: existing.apiVersion,
                        extraHeaders: existing.extraHeaders,
                        authHeaderBuilder: existing.authHeaderBuilder,
                        systemPromptPrefix: existing.systemPromptPrefix,
                        maximumOutputTokens: existing.maximumOutputTokens,
                    )
                    await APIRegistry.shared.register(wrapped, scope: "anthropic")
                }
            } else if baseStoreID == "openai-codex",
                      let existing = await APIRegistry.shared.provider(scope: "chatgpt-codex", api: resolved.model.api) as? OpenAIResponsesProvider
            {
                let existingObserver = existing.client as? QuotaHeaderObservingHTTPClient
                if existingObserver?.storeID != storeID {
                    let observingClient = QuotaHeaderObservingHTTPClient(
                        inner: existingObserver?.inner ?? existing.client,
                        storeID: storeID,
                        store: quotaStore,
                    )
                    let wrapped = OpenAIResponsesProvider(
                        api: existing.api,
                        client: observingClient,
                        webSocketClient: existing.webSocketClient,
                        defaultBaseURL: existing.defaultBaseURL,
                        defaultAPIKey: existing.defaultAPIKey,
                        extraHeaders: existing.extraHeaders,
                        bodyOverrides: existing.bodyOverrides,
                        urlBuilder: existing.urlBuilder,
                        webSocketURLBuilder: existing.webSocketURLBuilder,
                        maxWebSocketFailures: existing.maxWebSocketFailures,
                        authHeaderBuilder: existing.authHeaderBuilder,
                        webSocketEndpoints: existing.webSocketEndpoints,
                    )
                    await APIRegistry.shared.register(wrapped, scope: "chatgpt-codex")
                }
            }
        }
        if let dataRoot { ModelCatalogIndex.use(dataRoot: dataRoot) }
        let baseCatalogKey = catalogKey(storeID: baseStoreID)
        let allowWireOverride = baseStoreID == CredentialProviderID.githubCopilot
        var model = DeepSeekProvider.isOfficial(credentials)
            ? DeepSeekProvider.applyingCatalog(to: resolved.model)
            : resolved.model
        if baseStoreID == "antigravity" {
            await APIRegistry.shared.register(
                AntigravityProvider(
                    client: AntigravityTransportClient.shared,
                    hubVersion: AntigravityHubVersion(fixed: AntigravityHubVersionClient.fallbackVersion),
                ),
                scope: AntigravityModels.provider,
            )
            var discoveredProjectID: String?
            if refreshAntigravityCatalog,
               !AntigravityModelCache.shared.isFresh(for: storeID, maxAge: 600, dataRoot: dataRoot)
            {
                discoveredProjectID = await warmAntigravityCatalog(
                    storeID: storeID,
                    credentials: credentials,
                    manager: manager,
                    dataRoot: dataRoot,
                )
            }
            if let projectID = discoveredProjectID ?? AntigravityOAuth.projectId(credentials) {
                AntigravityModelCache.shared.bindProject(projectID, to: storeID, dataRoot: dataRoot)
            }
            model = ModelResolver.resolving(model, catalogKey: baseCatalogKey, parameters: nil)
            if let live = AntigravityModelCache.shared.model(for: storeID, id: model.id, dataRoot: dataRoot) {
                model = live.applying(to: model)
            } else if AntigravityCatalogSupplement.entry(for: model.id) != nil {
                model = AntigravityCatalogSupplement.applying(to: model)
            } else if parameters?.followsCatalog ?? true,
                      let inherited = ModelFamilyFallback.resolve(
                          for: model.id,
                          storeID: storeID,
                          catalogKey: baseCatalogKey,
                          dataRoot: dataRoot,
                      )
            {
                model = inherited.applying(to: model, allowWireAPIOverride: false)
            }
            if let parameters {
                model = ProviderResolver.applying(parameters, to: model)
            }
            return ResolvedAuth(
                model: model,
                modelLabel: resolved.modelLabel,
                authResolver: antigravityAuthResolver(storeID: storeID, manager: manager, dataRoot: dataRoot),
                providerSlots: resolved.providerSlots,
                authResolvers: resolved.authResolvers,
            )
        }
        // Precedence when resolving model capabilities & wire routing:
        // live provider cache > bundled catalog / models.dev > same-provider
        // family inheritance (`gpt-6.3-astra` -> `gpt-6.2-astra`) > user overrides.
        if parameters?.followsCatalog ?? true {
            let bundledKnown = baseCatalogKey.flatMap { ModelsCatalog.model(provider: $0, id: model.id) } != nil
            if let live = ProviderModelCache.shared.model(for: storeID, id: model.id, dataRoot: dataRoot) {
                model = live.applying(to: model, allowWireAPIOverride: allowWireOverride)
                if !bundledKnown, (model.compat == nil || model.thinkingLevelMap == nil),
                   let inherited = ModelFamilyFallback.resolve(
                       for: model.id,
                       storeID: storeID,
                       catalogKey: baseCatalogKey,
                       dataRoot: dataRoot,
                   )
                {
                    if model.compat == nil, let compat = inherited.compat {
                        model.compat = compat
                    }
                    if model.thinkingLevelMap == nil, let map = inherited.thinkingLevelMap {
                        model.thinkingLevelMap = map
                    }
                }
            } else if ModelResolver.entry(for: model.id, catalogKey: baseCatalogKey) != nil {
                model = ModelResolver.resolving(model, catalogKey: baseCatalogKey, parameters: nil)
                if !bundledKnown, (model.compat == nil || model.thinkingLevelMap == nil || allowWireOverride),
                   let inherited = ModelFamilyFallback.resolve(
                       for: model.id,
                       storeID: storeID,
                       catalogKey: baseCatalogKey,
                       dataRoot: dataRoot,
                   )
                {
                    if model.compat == nil, let compat = inherited.compat {
                        model.compat = compat
                    }
                    if model.thinkingLevelMap == nil, let map = inherited.thinkingLevelMap {
                        model.thinkingLevelMap = map
                    }
                    if allowWireOverride, let wire = inherited.wireAPI, !wire.isEmpty {
                        model.api = wire
                    }
                }
            } else if !bundledKnown,
                      let inherited = ModelFamilyFallback.resolve(
                          for: model.id,
                          storeID: storeID,
                          catalogKey: baseCatalogKey,
                          dataRoot: dataRoot,
                      )
            {
                model = inherited.applying(to: model, allowWireAPIOverride: allowWireOverride)
            }
        }
        if let parameters {
            model = ProviderResolver.applying(parameters, to: model)
        }
        if CredentialProviderID.isOpenAICompatible(baseStoreID) {
            if model.api == "openai-responses" {
                await APIRegistry.shared.register(
                    OpenAIResponsesProvider(defaultAPIKey: credentials.access),
                    scope: model.provider,
                )
            } else if model.api == "anthropic-messages" {
                await APIRegistry.shared.register(
                    AnthropicProvider(defaultAPIKey: credentials.access),
                    scope: model.provider,
                )
            }
        }
        // Nobody promised a hand-entered endpoint takes OpenAI's `developer`
        // role, and a reasoning model sends its system prompt under it: the
        // prompt goes as `system` instead, which every endpoint takes.
        let spoken = CredentialProviderID.isOpenAICompatible(baseStoreID) ? model.keepingSystemRole : model
        // Keep kwwk's own resolver whenever it built one: OAuth logins (Codex,
        // Copilot, Anthropic OAuth, Cursor, Devin, Trae, WorkBuddy, Raccoon,
        // xAI) and metadata-bearing logins (Qoder, Kiro) rely on it to refresh
        // expired tokens, exchange session tokens, retry after a 401, and
        // attach account metadata. Pinning the pre-refresh `credentials.access`
        // broke token renewal and dropped Copilot's session token / proxy URL.
        if let existingResolver = resolved.authResolver {
            return ResolvedAuth(
                model: spoken,
                modelLabel: resolved.modelLabel,
                authResolver: existingResolver,
                providerSlots: resolved.providerSlots,
                authResolvers: resolved.authResolvers,
            )
        }
        // API-key providers return `authResolver: nil` and put their key on
        // the shared `APIRegistry` transport. Bind the key (using the wire
        // scheme that provider expects) to this resolution so another account
        // or auxiliary task (title generation, vision, compaction, account
        // verification) cannot overwrite an in-flight key.
        let scheme = apiKeyAuthScheme(for: baseStoreID)
        return ResolvedAuth(
            model: spoken,
            modelLabel: resolved.modelLabel,
            authResolver: { _, _ in ResolvedProviderAuth(token: credentials.access, scheme: scheme) },
            providerSlots: resolved.providerSlots,
            authResolvers: resolved.authResolvers,
        )
    }

    private static func apiKeyAuthScheme(for baseStoreID: String) -> AuthScheme {
        switch baseStoreID {
        case CredentialProviderID.anthropicAPIKey:
            .apiKeyHeader(name: "x-api-key")
        case "google-api-key":
            .queryKey(name: "key")
        default:
            .bearer
        }
    }

    private static func antigravityAuthResolver(
        storeID: String,
        manager: OAuthManager,
        dataRoot: LurosDataRoot?,
    ) -> @Sendable (Model, String?) async throws -> ResolvedProviderAuth? {
        { _, _ in
            do {
                let authorization = try await manager.authorization(for: storeID)
                guard let credentials = try await manager.credentials(for: storeID) else { return nil }
                var metadata = credentials.extras.filter { ["projectId", "email", "tier", "paidTier"].contains($0.key) }
                if AntigravityOAuth.projectId(credentials) == nil,
                   let cachedProjectID = AntigravityModelCache.shared.projectID(for: storeID, dataRoot: dataRoot),
                   !cachedProjectID.isEmpty
                {
                    metadata["projectId"] = .string(cachedProjectID)
                }
                return ResolvedProviderAuth(
                    token: authorization.apiKey,
                    scheme: .bearer,
                    metadata: metadata,
                    onRejected: authorization.onRejected,
                )
            } catch OAuthError.missing, OAuthError.unknownProvider {
                return nil
            }
        }
    }

    private static func warmAntigravityCatalog(
        storeID: String,
        credentials: OAuthCredentials,
        manager: OAuthManager,
        dataRoot: LurosDataRoot?,
    ) async -> String? {
        var liveCredentials = credentials
        if let freshToken = try? await manager.apiKey(for: storeID), !freshToken.isEmpty {
            liveCredentials = (try? await manager.credentials(for: storeID)) ?? credentials
            liveCredentials.access = freshToken
        }
        if let meta = await AntigravityLiveDiscovery.loadCodeAssist(access: liveCredentials.access) {
            if let projectId = meta.projectId, !projectId.isEmpty {
                liveCredentials.extras["projectId"] = .string(projectId)
            }
            if let tier = meta.tier, !tier.isEmpty {
                liveCredentials.extras["tier"] = .string(tier)
            }
            if let paidTier = meta.paidTier, !paidTier.isEmpty {
                liveCredentials.extras["paidTier"] = .string(paidTier)
            }
        }
        let snapshot = liveCredentials
        guard let projectID = AntigravityOAuth.projectId(snapshot) else { return nil }
        if let parsed = try? await Deadline.within(.seconds(5), {
            let payload = try await AntigravityLiveDiscovery.fetchAvailableModels(credentials: snapshot)
            return AntigravityModelParser.parse(payload: payload)
        }), !parsed.isEmpty {
            AntigravityModelCache.shared.store(
                parsed,
                for: storeID,
                projectID: projectID,
                dataRoot: dataRoot,
            )
        }
        return projectID
    }

    /// The catalog a store id's models are filed under, when the two names
    /// differ (a store id is `openai-api-key`, its catalog `openai`). Nil is an
    /// endpoint the catalogs do not key, read from every provider's copy.
    static func catalogKey(storeID: String) -> String? {
        switch storeID {
        case CredentialProviderID.openAICompatible: nil
        case "openai-api-key": "openai"
        case "anthropic-api-key": "anthropic"
        case "google-api-key": "google"
        case CredentialProviderID.deepSeek: "deepseek"
        default: storeID
        }
    }
}

public enum DeepSeekProvider {
    public static let baseURL = "https://api.deepseek.com"
    public static let defaultModel = "deepseek-flash"

    public static func isOfficial(_ credentials: OAuthCredentials) -> Bool {
        guard let base = extra("baseUrl", in: credentials) else { return false }
        return URLComponents(string: base)?.host?.lowercased() == "api.deepseek.com"
    }

    /// Only documented aliases inherit Flash's capabilities. Unknown IDs keep
    /// their original configuration, and the selected wire ID is never renamed.
    static func applyingCatalog(to original: Model) -> Model {
        let catalogID: String = switch original.id {
        case "deepseek-v4-flash", "deepseek-v4-flash-vision-exp": defaultModel
        default: original.id
        }
        guard var model = ModelsCatalog.model(provider: "deepseek", id: catalogID) else { return original }
        model.id = original.id
        model.api = original.api
        model.provider = original.provider
        model.baseURL = original.baseURL
        model.headers = original.headers
        return model
    }

    static func extra(_ key: String, in credentials: OAuthCredentials) -> String? {
        guard case let .string(value)? = credentials.extras[key], !value.isEmpty else { return nil }
        return value
    }
}

/// Presents `target` (e.g. `openai-codex#2`) under `alias` (`openai-codex`) so
/// kwwk's `registerStored` and its `oauthResolver` read the second account's
/// credentials and still have the provider's own refresher when tokens expire.
private struct AccountAliasedCredentialSource: OAuthCredentialSource {
    let manager: OAuthManager
    let alias: String
    let target: String

    func providerIds() async -> [String] {
        [alias]
    }

    func credentials(for providerId: String) async throws -> OAuthCredentials? {
        guard providerId == alias else { return nil }
        return try await manager.credentials(for: target)
    }
}
