import Foundation
import KWWKAI
import LurosCore
import LurosProtocol
import os

/// Fetches live per-account model rosters for OAuth and subscription providers
/// that kwwk does not expose dedicated runtime discovery helpers for.
public enum ProviderLiveDiscovery {
    private static let log = Logger(subsystem: "com.fluoxetine.luros", category: "ModelCatalog")

    public enum DiscoveryError: Error, LocalizedError {
        case unauthorized(status: Int)
        case unavailable(String, status: Int? = nil)

        public var status: Int? {
            switch self {
            case let .unauthorized(status): status
            case let .unavailable(_, status): status
            }
        }

        public var errorDescription: String? {
            switch self {
            case let .unauthorized(status):
                "Provider rejected authorization (HTTP \(status))."
            case let .unavailable(message, _):
                message
            }
        }
    }

    private static let maximumResponseBytes = 4 * 1024 * 1024

    // MARK: - ChatGPT Codex

    /// Fetches available models from ChatGPT Codex's backend catalog endpoint.
    public static func fetchCodexModels(credentials: OAuthCredentials) async throws -> [ProviderCachedModel] {
        let accountID: String? = if case let .string(stored)? = credentials.extras["accountId"], !stored.isEmpty {
            stored
        } else {
            OpenAICodexOAuthProvider.extractAccountId(fromJWT: credentials.access)
        }

        let candidates = [
            "https://chatgpt.com/backend-api/codex/models?client_version=0.162.0",
            "https://chatgpt.com/backend-api/codex/models?client_version=1.0.0",
            "https://chatgpt.com/backend-api/codex/models",
        ]

        var data: Data?
        var lastError: Error?
        for urlString in candidates {
            guard let url = URL(string: urlString) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 15)
            request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
            request.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")
            request.setValue("codex_cli_rs", forHTTPHeaderField: "Originator")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if let accountID, !accountID.isEmpty {
                request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
            }
            do {
                data = try await performGET(request)
                break
            } catch let error as DiscoveryError where error.status == 400 || error.status == 422 {
                lastError = error
                continue
            } catch {
                log.notice("codex model fetch failed: \(error.localizedDescription, privacy: .public)")
                throw error
            }
        }
        guard let data else {
            if let lastError {
                log.notice("codex model fetch failed across client_version fallbacks: \(lastError.localizedDescription, privacy: .public)")
                throw lastError
            }
            throw DiscoveryError.unavailable("Codex did not return a model list.")
        }

        let json = try? JSONSerialization.jsonObject(with: data)
        let rows: [[String: Any]]? = if let dict = json as? [String: Any] {
            (dict["models"] as? [[String: Any]]) ?? (dict["data"] as? [[String: Any]])
        } else {
            json as? [[String: Any]]
        }
        guard let rows, !rows.isEmpty else {
            throw DiscoveryError.unavailable("Codex did not return a model list.")
        }

        let parsedVisible = parseCodexRows(rows, filterVisibility: true)
        let result = parsedVisible.isEmpty ? parseCodexRows(rows, filterVisibility: false) : parsedVisible
        guard !result.isEmpty else {
            throw DiscoveryError.unavailable("Codex returned no available models.")
        }
        return result
    }

    private static func parseCodexRows(_ rows: [[String: Any]], filterVisibility: Bool) -> [ProviderCachedModel] {
        var result: [ProviderCachedModel] = []
        var seen: Set<String> = []
        for row in rows {
            if filterVisibility {
                let visibility = (row["visibility"] as? String)?.lowercased()
                if visibility == "hide" || visibility == "hidden" { continue }
                if row["supported_in_api"] as? Bool == false { continue }
            }
            guard let rawID = (row["slug"] as? String) ?? (row["id"] as? String),
                  !rawID.isEmpty, rawID.count <= 256,
                  seen.insert(rawID).inserted
            else { continue }

            let catalog = ModelsCatalog.model(provider: "openai-codex", id: rawID)
            let displayName = (row["display_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedName = (displayName?.isEmpty == false ? displayName! : nil)
                ?? catalog?.name
                ?? rawID
            let contextWindow = integer(row["context_window"]) ?? catalog?.contextWindow ?? 272_000

            let acceptsImages: Bool = if let modalities = row["input_modalities"] as? [String] {
                modalities.contains { $0.lowercased() == "image" }
            } else {
                catalog?.input.contains(.image) ?? true
            }

            let parsedEfforts = parseCodexEfforts(row["supported_reasoning_levels"])
            let catalogEfforts = catalog.map { supportedThinkingLevels($0).map(\.rawValue) } ?? []
            let efforts = !parsedEfforts.isEmpty
                ? parsedEfforts
                : (!catalogEfforts.isEmpty ? catalogEfforts : ["low", "medium", "high", "xhigh"])
            let reasoning = !efforts.isEmpty

            // Codex rejects `"minimal"` and any unsupported reasoning effort with HTTP 400.
            let thinkingLevelMap: [String: String?]? = if !parsedEfforts.isEmpty {
                codexThinkingLevelMap(supported: efforts)
            } else {
                catalog?.thinkingLevelMap ?? codexThinkingLevelMap(supported: efforts)
            }

            let parsedTiers = parseCodexTiers(row)
            let catalogTiers = catalog?.compat?.serviceTiers?.map(\.rawValue)
            let tiers = parsedTiers ?? catalogTiers

            result.append(ProviderCachedModel(
                id: rawID,
                name: resolvedName,
                contextWindow: contextWindow,
                maxTokens: 0,
                acceptsImages: acceptsImages,
                reasoning: reasoning,
                efforts: efforts,
                thinkingLevelMap: thinkingLevelMap,
                serviceTiers: tiers,
                wireAPI: "chatgpt-codex",
            ))
        }
        return result
    }

    private static func parseCodexEfforts(_ raw: Any?) -> [String] {
        var found: [String] = []
        if let strings = raw as? [String] {
            for item in strings {
                let normalized = normalizeEffortName(item)
                if AgentReasoningEffort(rawValue: normalized) != nil, !found.contains(normalized) {
                    found.append(normalized)
                }
            }
        } else if let dicts = raw as? [[String: Any]] {
            for dict in dicts {
                guard let value = (dict["effort"] as? String) ?? (dict["level"] as? String) ?? (dict["id"] as? String) else { continue }
                let normalized = normalizeEffortName(value)
                if AgentReasoningEffort(rawValue: normalized) != nil, !found.contains(normalized) {
                    found.append(normalized)
                }
            }
        }
        return found
    }

    private static func normalizeEffortName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "none" ? "off" : lower
    }

    private static func codexThinkingLevelMap(supported: [String]) -> [String: String?] {
        let supportedSet = Set(supported)
        var map: [String: String?] = [:]
        for level in AgentReasoningEffort.allCases {
            if supportedSet.contains(level.rawValue) {
                map[level.rawValue] = level.rawValue
            } else {
                map[level.rawValue] = nil
            }
        }
        return map
    }

    private static func parseCodexTiers(_ row: [String: Any]) -> [String]? {
        var tiers: [String] = []
        if let rawTiers = row["service_tiers"] as? [String] {
            for raw in rawTiers {
                switch raw.lowercased() {
                case "priority", "fast":
                    if !tiers.contains("priority") { tiers.append("priority") }
                case "ultrafast":
                    if !tiers.contains("ultrafast") { tiers.append("ultrafast") }
                default:
                    break
                }
            }
        }
        if row["priority_processing"] as? Bool == true, !tiers.contains("priority") {
            tiers.append("priority")
        }
        return tiers.isEmpty ? nil : tiers
    }

    // MARK: - GitHub Copilot

    /// Fetches available chat models from the account's GitHub Copilot endpoint.
    public static func fetchCopilotModels(credentials: OAuthCredentials) async throws -> [ProviderCachedModel] {
        var base = "https://api.individual.githubcopilot.com"
        if case let .string(endpoint)? = credentials.extras["endpoint"], !endpoint.isEmpty {
            base = endpoint.hasSuffix("/") ? String(endpoint.dropLast()) : endpoint
        }
        guard let url = URL(string: "\(base)/models") else {
            throw DiscoveryError.unavailable("Invalid Copilot models URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("vscode/1.107.0", forHTTPHeaderField: "editor-version")
        request.setValue("copilot-chat/0.35.0", forHTTPHeaderField: "editor-plugin-version")
        request.setValue("GitHubCopilotChat/0.35.0", forHTTPHeaderField: "user-agent")
        request.setValue("vscode-chat", forHTTPHeaderField: "copilot-integration-id")
        request.setValue("conversation-panel", forHTTPHeaderField: "openai-intent")
        request.setValue("2025-05-01", forHTTPHeaderField: "x-github-api-version")

        let data = try await performGET(request)
        let json = try? JSONSerialization.jsonObject(with: data)
        let rows: [[String: Any]]? = if let dict = json as? [String: Any] {
            (dict["data"] as? [[String: Any]]) ?? (dict["models"] as? [[String: Any]])
        } else {
            json as? [[String: Any]]
        }
        guard let rows, !rows.isEmpty else {
            throw DiscoveryError.unavailable("Copilot did not return a model list.")
        }

        let pickerEnabledRows = rows.filter { row in
            guard isCopilotChatRow(row) else { return false }
            return (row["model_picker_enabled"] as? Bool) != false
        }
        let candidateRows = pickerEnabledRows.isEmpty ? rows.filter(isCopilotChatRow) : pickerEnabledRows

        var result: [ProviderCachedModel] = []
        var seen: Set<String> = []
        for row in candidateRows {
            guard let id = row["id"] as? String, !id.isEmpty, id.count <= 256,
                  seen.insert(id).inserted
            else { continue }

            let catalog = ModelsCatalog.model(provider: "github-copilot", id: id)
            let rawName = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName?.isEmpty == false ? rawName! : nil) ?? catalog?.name ?? id

            let caps = row["capabilities"] as? [String: Any]
            let limits = caps?["limits"] as? [String: Any]
            let supports = caps?["supports"] as? [String: Any]

            let contextWindow = integer(limits?["max_context_window_tokens"])
                ?? integer(limits?["max_prompt_tokens"])
                ?? catalog?.contextWindow
                ?? 200_000
            let maxTokens = integer(limits?["max_output_tokens"])
                ?? catalog?.maxTokens
                ?? 64_000
            let acceptsImages = (supports?["vision"] as? Bool)
                ?? catalog?.input.contains(.image)
                ?? true

            let endpoints = row["supported_endpoints"] as? [String] ?? []
            let wireAPI = resolveCopilotWireAPI(endpoints: endpoints, id: id, fallback: catalog?.api)

            let parsedEfforts = parseCopilotEfforts(supports)
            let catalogEfforts = catalog.map { supportedThinkingLevels($0).map(\.rawValue) } ?? []
            let supportsThinking = (supports?["thinking"] as? Bool)
                ?? (supports?["adaptive_thinking"] as? Bool)
                ?? (supports?["reasoning_effort"] != nil)
            let reasoning = supportsThinking || !parsedEfforts.isEmpty || (catalog?.reasoning ?? false)
            let efforts: [String] = if !parsedEfforts.isEmpty {
                parsedEfforts
            } else if !catalogEfforts.isEmpty {
                catalogEfforts
            } else if reasoning {
                ["low", "medium", "high"]
            } else {
                []
            }

            result.append(ProviderCachedModel(
                id: id,
                name: name,
                contextWindow: contextWindow,
                maxTokens: maxTokens,
                acceptsImages: acceptsImages,
                reasoning: reasoning,
                efforts: efforts,
                thinkingLevelMap: catalog?.thinkingLevelMap,
                serviceTiers: catalog?.compat?.serviceTiers?.map(\.rawValue),
                wireAPI: wireAPI,
            ))
        }
        guard !result.isEmpty else {
            throw DiscoveryError.unavailable("Copilot returned no chat models.")
        }
        return result
    }

    private static func isCopilotChatRow(_ row: [String: Any]) -> Bool {
        if let caps = row["capabilities"] as? [String: Any],
           let type = caps["type"] as? String
        {
            return type.lowercased() == "chat"
        }
        return true
    }

    private static func resolveCopilotWireAPI(endpoints: [String], id: String, fallback: String?) -> String {
        let lowerEndpoints = endpoints.map { $0.lowercased() }
        if lowerEndpoints.contains(where: { $0.contains("/messages") }) {
            return "anthropic-messages"
        }
        let hasResponses = lowerEndpoints.contains(where: { $0.contains("/responses") })
        let hasCompletions = lowerEndpoints.contains(where: { $0.contains("/chat/completions") })
        if hasResponses && !hasCompletions {
            return "openai-responses"
        }
        if hasResponses {
            let lower = id.lowercased()
            if lower.hasPrefix("gpt-5") || lower.hasPrefix("gpt-6") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.contains("codex") {
                return "openai-responses"
            }
        }
        if hasCompletions {
            return "openai-completions"
        }
        return fallback ?? "openai-completions"
    }

    private static func parseCopilotEfforts(_ supports: [String: Any]?) -> [String] {
        guard let raw = supports?["reasoning_effort"] as? [String] else { return [] }
        return raw.compactMap { item -> String? in
            let normalized = normalizeEffortName(item)
            return AgentReasoningEffort(rawValue: normalized) != nil ? normalized : nil
        }
    }

    // MARK: - Anthropic OAuth

    /// Fetches models from Anthropic's `/v1/models` endpoint using OAuth.
    /// Returns `nil` when the OAuth token lacks catalog listing scope (HTTP 403/404).
    public static func fetchAnthropicOAuthModels(credentials: OAuthCredentials) async throws -> [ProviderCachedModel]? {
        guard let url = URL(string: "https://api.anthropic.com/v1/models?limit=100") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        do {
            data = try await performGET(request)
        } catch DiscoveryError.unauthorized(let status) where status == 403 {
            return nil
        } catch DiscoveryError.unavailable(_, let status) where status == 400 || status == 404 {
            return nil
        }
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]]
        else { return nil }

        let index = ModelCatalogIndex()
        var result: [ProviderCachedModel] = []
        var seen: Set<String> = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty, id.count <= 256,
                  seen.insert(id).inserted
            else { continue }
            let rawName = (row["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = rawName?.isEmpty == false ? rawName! : id
            result.append(enrichedOpenModel(
                id: id,
                name: name,
                catalogKey: "anthropic",
                defaultAPI: "anthropic-messages",
                defaultContext: 200_000,
                defaultMaxTokens: 64_000,
                defaultReasoning: true,
                index: index,
            ))
        }
        return result.isEmpty ? nil : result
    }

    // MARK: - xAI Grok

    public static func fetchXAIModels(credentials: OAuthCredentials) async throws -> [ProviderCachedModel] {
        guard let url = URL(string: "https://api.x.ai/v1/models") else {
            throw DiscoveryError.unavailable("Invalid xAI models URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(credentials.access)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data = try await performGET(request)
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["data"] as? [[String: Any]]
        else {
            throw DiscoveryError.unavailable("xAI did not return a model list.")
        }

        let index = ModelCatalogIndex()
        var result: [ProviderCachedModel] = []
        var seen: Set<String> = []
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty, id.count <= 256,
                  seen.insert(id).inserted
            else { continue }
            result.append(enrichedOpenModel(
                id: id,
                name: id,
                catalogKey: "xai",
                defaultAPI: "openai-completions",
                defaultContext: 1_000_000,
                defaultMaxTokens: 30_000,
                defaultReasoning: true,
                index: index,
            ))
        }
        guard !result.isEmpty else {
            throw DiscoveryError.unavailable("xAI returned no models.")
        }
        return result
    }

    // MARK: - Kimi / Z.AI (best-effort)

    public static func fetchKimiModels(site: KimiSite, credentials: OAuthCredentials) async -> [ProviderCachedModel]? {
        let base = site.apiBaseURL.hasSuffix("/") ? String(site.apiBaseURL.dropLast()) : site.apiBaseURL
        let endpoint = base.hasSuffix("/v1") ? "\(base)/models" : "\(base)/v1/models"
        return await fetchBestEffortOpenAIList(
            urlString: endpoint,
            accessToken: credentials.access,
            extraHeaders: ["User-Agent": "KimiCLI/1.5"],
            catalogKey: site.id,
            defaultAPI: "anthropic-messages",
            defaultContext: 262_144,
            defaultMaxTokens: 32_768,
            defaultReasoning: true,
        )
    }

    public static func fetchZAIModels(storeID: String, credentials: OAuthCredentials) async -> [ProviderCachedModel]? {
        let base = storeID == "zai-coding-cn"
            ? "https://open.bigmodel.cn/api/coding/paas/v4"
            : "https://api.z.ai/api/coding/paas/v4"
        return await fetchBestEffortOpenAIList(
            urlString: "\(base)/models",
            accessToken: credentials.access,
            extraHeaders: [:],
            catalogKey: storeID,
            defaultAPI: "openai-completions",
            defaultContext: 204_800,
            defaultMaxTokens: 131_072,
            defaultReasoning: true,
        )
    }

    private static func fetchBestEffortOpenAIList(
        urlString: String,
        accessToken: String,
        extraHeaders: [String: String],
        catalogKey: String,
        defaultAPI: String,
        defaultContext: Int,
        defaultMaxTokens: Int,
        defaultReasoning: Bool,
    ) async -> [ProviderCachedModel]? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (key, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count <= maximumResponseBytes,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = (root["data"] ?? root["models"]) as? [[String: Any]]
        else { return nil }

        let index = ModelCatalogIndex()
        var result: [ProviderCachedModel] = []
        var seen: Set<String> = []
        for row in rows {
            guard let id = (row["id"] ?? row["name"]) as? String,
                  !id.isEmpty, id.count <= 256,
                  seen.insert(id).inserted
            else { continue }
            let title = (row["display_name"] as? String) ?? (row["name"] as? String) ?? id
            result.append(enrichedOpenModel(
                id: id,
                name: title,
                catalogKey: catalogKey,
                defaultAPI: defaultAPI,
                defaultContext: defaultContext,
                defaultMaxTokens: defaultMaxTokens,
                defaultReasoning: defaultReasoning,
                index: index,
            ))
        }
        return result.isEmpty ? nil : result
    }

    // MARK: - Helpers

    private static func enrichedOpenModel(
        id: String,
        name: String,
        catalogKey: String,
        defaultAPI: String,
        defaultContext: Int,
        defaultMaxTokens: Int,
        defaultReasoning: Bool,
        index: ModelCatalogIndex,
    ) -> ProviderCachedModel {
        if let catalog = ModelsCatalog.model(provider: catalogKey, id: id) {
            var cached = ProviderCachedModel(from: catalog)
            if name != id {
                cached.name = name
            }
            return cached
        }
        if let entry = index.entry(for: id, catalogKey: catalogKey) {
            return ProviderCachedModel(
                id: id,
                name: name == id ? entry.name : name,
                contextWindow: entry.contextWindow > 0 ? entry.contextWindow : defaultContext,
                maxTokens: entry.maxTokens > 0 ? entry.maxTokens : defaultMaxTokens,
                acceptsImages: entry.acceptsImages,
                reasoning: entry.reasoning,
                efforts: entry.efforts,
                thinkingLevelMap: entry.thinkingLevelMap,
                wireAPI: defaultAPI,
            )
        }
        let fallbackEfforts = defaultReasoning ? ["low", "medium", "high"] : []
        return ProviderCachedModel(
            id: id,
            name: name,
            contextWindow: defaultContext,
            maxTokens: defaultMaxTokens,
            acceptsImages: true,
            reasoning: defaultReasoning,
            efforts: fallbackEfforts,
            wireAPI: defaultAPI,
        )
    }

    private static func performGET(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DiscoveryError.unavailable("The provider did not return an HTTP response.")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw DiscoveryError.unauthorized(status: http.statusCode)
        }
        guard http.statusCode == 200, data.count <= maximumResponseBytes else {
            throw DiscoveryError.unavailable("The provider returned HTTP \(http.statusCode).", status: http.statusCode)
        }
        return data
    }

    private static func integer(_ value: Any?) -> Int? {
        if let int = value as? Int, int > 0 { return int }
        if let double = value as? Double, double > 0 { return Int(double) }
        if let string = value as? String, let int = Int(string), int > 0 { return int }
        return nil
    }
}
