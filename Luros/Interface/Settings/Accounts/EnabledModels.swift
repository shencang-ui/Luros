import LurosProtocol
import Foundation

extension Notification.Name {
    static let enabledModelsChanged = Notification.Name("com.fluoxetine.luros.enabledModelsChanged")
}

/// A device preference, separate from the provider's credentials and catalog.
enum EnabledModels {
    private static func accountKey(_ provider: AgentProvider, storeID: String?) -> String {
        AccountNames.storageKey(provider: provider, storeID: storeID)
    }

    private static func key(_ provider: AgentProvider, storeID: String? = nil) -> String {
        "enabledModels.\(accountKey(provider, storeID: storeID))"
    }

    static func ids(for provider: AgentProvider, storeID: String? = nil) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: key(provider, storeID: storeID)) ?? [])
    }

    static func save(
        _ models: Set<String>,
        custom: Set<String>,
        hidden: Set<String>,
        for provider: AgentProvider,
        storeID: String? = nil,
    ) {
        let suffix = accountKey(provider, storeID: storeID)
        UserDefaults.standard.set(models.sorted(), forKey: "enabledModels.\(suffix)")
        UserDefaults.standard.set(custom.sorted(), forKey: "customModels.\(suffix)")
        UserDefaults.standard.set(hidden.sorted(), forKey: "hiddenModels.\(suffix)")
        NotificationCenter.default.post(name: .enabledModelsChanged, object: nil)
    }

    static func remove(for provider: AgentProvider, storeID: String? = nil) {
        let suffix = accountKey(provider, storeID: storeID)
        UserDefaults.standard.removeObject(forKey: "enabledModels.\(suffix)")
        UserDefaults.standard.removeObject(forKey: "customModels.\(suffix)")
        UserDefaults.standard.removeObject(forKey: "hiddenModels.\(suffix)")
        ModelLimitsStore.remove(for: provider, storeID: storeID)
        ModelParameters.removeAll(for: provider, storeID: storeID)
        NotificationCenter.default.post(name: .enabledModelsChanged, object: nil)
    }

    static func customIDs(for provider: AgentProvider, storeID: String? = nil) -> [String] {
        UserDefaults.standard.stringArray(forKey: "customModels.\(accountKey(provider, storeID: storeID))") ?? []
    }

    static func hiddenIDs(for provider: AgentProvider, storeID: String? = nil) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: "hiddenModels.\(accountKey(provider, storeID: storeID))") ?? [])
    }

    /// Every provider this device keeps enabled models for: the ones there
    /// are to sign in to, and each further OpenAI-compatible endpoint.
    ///
    /// `AgentProvider.allCases` names only the providers a sign-in form
    /// offers: a further endpoint (`openAICompatible.<number>`) exists once
    /// the reader adds it, so it is read from the keys this device keeps for
    /// it. Leaving it out here left the account listing no model to read a
    /// catalog for, and a model only the catalogs know (`gpt-6.2-astra` on a
    /// relay) came back with no reasoning levels at all, so its effort pill
    /// never appeared.
    static var providers: [AgentProvider] {
        var providers = AgentProvider.allCases
        let prefix = "enabledModels."
        var endpoints: [AgentProvider] = []
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            let raw = String(key.dropFirst(prefix.count))
            guard !raw.contains(AgentAccountID.separator),
                  let provider = AgentProvider(rawValue: raw),
                  !providers.contains(provider),
                  !endpoints.contains(provider)
            else { continue }
            endpoints.append(provider)
        }
        providers.append(contentsOf: endpoints.sorted { $0.rawValue < $1.rawValue })
        return providers
    }

    /// Every `(accountKey, provider, storeID)` stored in defaults so multi-account
    /// selections (`#2..#9`) are included alongside primary accounts.
    static var configuredAccounts: [(key: String, provider: AgentProvider, storeID: String?)] {
        var entries: [(key: String, provider: AgentProvider, storeID: String?)] = providers.map {
            (key: $0.rawValue, provider: $0, storeID: nil)
        }
        var seen = Set(entries.map(\.key))
        let prefixes = ["enabledModels.", "customModels."]
        for prefix in prefixes {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                let raw = String(key.dropFirst(prefix.count))
                guard AgentAccountID.number(of: raw) != nil,
                      seen.insert(raw).inserted,
                      let provider = provider(forStoreID: AgentAccountID.base(of: raw))
                else { continue }
                entries.append((key: raw, provider: provider, storeID: raw))
            }
        }
        return entries
    }

    private static func provider(forStoreID baseStoreID: String) -> AgentProvider? {
        if let fixed = AgentProvider.allCases.first(where: { storeID(of: $0) == baseStoreID }) {
            return fixed
        }
        let compatPrefix = "openai-compatible."
        if baseStoreID.hasPrefix(compatPrefix),
           let number = Int(baseStoreID.dropFirst(compatPrefix.count)),
           AgentProvider.endpointNumbers.contains(number)
        {
            return .openAICompatibleEndpoint(number)
        }
        return nil
    }

    static func storeID(of provider: AgentProvider) -> String {
        switch provider {
        case .githubCopilot: "github-copilot"
        case .anthropic: "anthropic-api-key"
        case .anthropicOAuth: "anthropic"
        case .openAICompatible: "openai-compatible"
        case .openAICodex: "openai-codex"
        case .cursor: "cursor"
        case .devin: "devin"
        case .kiro: "kiro"
        case .antigravity: "antigravity"
        case .qoder: "qoder"
        case .qoderCN: "qoder-cn"
        case .workBuddy: "workbuddy"
        case .workBuddyAI: "workbuddy-ai"
        case .trae: "trae"
        case .traeIntl: "trae-intl"
        case .raccoon: "raccoon"
        case .kimiCoding: "kimi-coding"
        case .kimiCodingGlobal: "kimi-coding-ai"
        case .xai: "xai"
        case .zai: "zai"
        case .zaiCodingCN: "zai-coding-cn"
        case .openRouter: "openrouter"
        case .openAI: "openai-api-key"
        case .google: "google-api-key"
        case .deepSeek: "deepseek-api-key"
        case .openCodeGo: "opencode-go"
        case .openCodeZen: "opencode"
        case let .openAICompatibleEndpoint(number): "openai-compatible.\(number)"
        }
    }

    /// The model ids this device keeps for each account, keyed by `provider.rawValue`
    /// for primary accounts and `storeID` for extra accounts (`#2..#9`).
    static func knownModelIDs() -> [String: [String]] {
        var known: [String: [String]] = [:]
        for entry in configuredAccounts {
            let models = ids(for: entry.provider, storeID: entry.storeID)
                .union(customIDs(for: entry.provider, storeID: entry.storeID))
                .subtracting(hiddenIDs(for: entry.provider, storeID: entry.storeID))
            if !models.isEmpty {
                known[entry.key] = models.sorted()
            }
        }
        return known
    }

    /// Only the choices the composer can show, not disabled custom IDs. Kept
    /// separate from knownModelIDs(), which settings needs in full.
    static func selectedModelIDs() -> [String: [String]] {
        var selected: [String: [String]] = [:]
        for entry in configuredAccounts {
            let models = ids(for: entry.provider, storeID: entry.storeID)
                .subtracting(hiddenIDs(for: entry.provider, storeID: entry.storeID))
            if !models.isEmpty { selected[entry.key] = models.sorted() }
        }
        return selected
    }

    static func accounts(from accounts: [AgentAccount]) -> [AgentAccount] {
        accounts.compactMap { account in
            guard account.signedIn else { return nil }
            var enabled = account
            let ids = ids(for: account.provider, storeID: account.storeID)
                .subtracting(hiddenIDs(for: account.provider, storeID: account.storeID))
            let listed = (account.models ?? []).filter { ids.contains($0) }
            let extra = ids.subtracting(listed).sorted()
            enabled.models = account.isAPIKeyAccount ? ids.sorted() : (listed + extra)
            return enabled.models?.isEmpty == false ? enabled : nil
        }
    }
}
