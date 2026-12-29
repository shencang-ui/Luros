import Foundation
@testable import LurosAgent
@testable import LurosAgentWorker
import LurosProtocol
import KWWKAI
import Testing

struct ProviderModelsTests {
    @Test
    func codexCatalogEndpoint() throws {
        let credentials = OAuthCredentials(access: "mock", refresh: "", expires: .max, extras: [
            "accountId": .string("mock-account"),
            "baseUrl": .string("https://example.invalid"),
        ])
        let request = try ProviderLiveDiscovery.codexRequest(credentials: credentials)
        #expect(request.url?.absoluteString == "https://chatgpt.com/backend-api/codex/models?client_version=0.180.0")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer mock")
        #expect(request.value(forHTTPHeaderField: "ChatGPT-Account-Id") == "mock-account")
        let fallback = try ProviderLiveDiscovery.codexRequest(credentials: credentials, versioned: false)
        #expect(fallback.url?.absoluteString == "https://chatgpt.com/backend-api/codex/models")
    }

    @Test
    func codexDiscoveryAndConversation() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let root = LurosDataRoot(home: home)
        let account = "openai-codex#2"
        defer { ProviderModelCache.shared.remove(storeID: account, dataRoot: root) }
        let credentials = OAuthCredentials(access: "mock", refresh: "", expires: .max, extras: [
            "accountId": .string("mock-account"),
        ])
        let payload = Data(#"""
        {"models":[
          {"slug":"gpt-6.3-astra","visibility":"list","supported_in_api":true,"context_window":272000,
           "input_modalities":["text","image","audio"],"service_tiers":[{"id":"priority","name":"Fast"}],
           "supported_reasoning_levels":[{"effort":"low"},{"effort":"max"},{"effort":"future"}]},
          {"slug":"hidden","visibility":"hide"},null,{"slug":"internal","visibility":"none"},
          {"slug":"gpt-6.3-astra","visibility":"list"},{"slug":"bad\nid","visibility":"list"},
          {"slug":"future-model","visibility":"list","supported_in_api":false,"context_window":123456,
           "input_modalities":["text"],"supported_reasoning_levels":["none","high"],"service_tiers":[]},
          {"slug":"plain-model","visibility":"list","supported_reasoning_levels":[]}
        ]}
        """#.utf8)
        let ids = try await ProviderModels.fetch(.openAICodex, storeID: account, credentials: credentials, dataRoot: root) { _ in
            try ProviderLiveDiscovery.parseCodexModels(payload)
        }
        #expect(ids == ["gpt-6.3-astra", "future-model", "plain-model"])
        #expect(ProviderModels.list(.openAICodex, storeID: account, credentials: credentials, dataRoot: root) == ids)
        #expect(!ProviderModels.list(.openAICodex, credentials: credentials, dataRoot: root).contains("future-model"))
        #expect(ProviderModelCache().models(for: account, dataRoot: root)?.map(\.id) == ids)
        let facts = ProviderModels.catalogFacts(.openAICodex, storeID: account, credentials: credentials, models: ids, dataRoot: root)
        #expect(facts.reasoningEfforts["gpt-6.3-astra"] == [.low, .max])
        #expect(facts.serviceTiers["gpt-6.3-astra"] == [.priority])
        #expect(facts.capabilities["gpt-6.3-astra"]?.acceptsImages == true)
        #expect(facts.reasoningEfforts["plain-model"] == nil)
        #expect(facts.reasoningEfforts["future-model"] == [.off, .high])
        let manager = OAuthManager(source: DeliveredCredentialSource([account: credentials]))
        let resolved = try await ProviderRegistration.resolve(
            storeID: account, manager: manager, modelOverride: "future-model", dataRoot: root,
        )
        let model = try #require(resolved?.model)
        #expect(model.id == "future-model")
        #expect(model.api == "chatgpt-codex")
        #expect(model.contextWindow == 123_456)
        #expect(model.maxTokens == 0)
        #expect(!model.input.contains(.image))
        #expect(model.thinkingLevelMap?["off"] == "none")
        #expect(model.thinkingLevelMap?["minimal"] == .some(nil))
        #expect(supportedThinkingLevels(model).map(\.rawValue) == ["off", "high"])

        let custom = ProviderResolver.applying(
            AgentModelParameters(contextWindow: 40_000, reasoningEfforts: [.off, .medium]), to: model,
        )
        #expect(custom.contextWindow == 40_000)
        #expect(custom.thinkingLevelMap?["off"] == "none")
        #expect(supportedThinkingLevels(custom).map(\.rawValue) == ["off", "medium"])

        for bad in [#"{"models":[]}"#, #"{"models":[{"slug":"internal","visibility":"hide"}]}"#, "invalid"] {
            await #expect(throws: (any Error).self) {
                _ = try await ProviderModels.fetch(.openAICodex, storeID: account, credentials: credentials, dataRoot: root) { _ in
                    try ProviderLiveDiscovery.parseCodexModels(Data(bad.utf8))
                }
            }
        }
        await #expect(throws: URLError.self) {
            _ = try await ProviderModels.fetch(.openAICodex, storeID: account, credentials: credentials, dataRoot: root) { _ in
                throw URLError(.notConnectedToInternet)
            }
        }
        #expect(ProviderModels.list(.openAICodex, storeID: account, credentials: credentials, dataRoot: root) == ids)
    }

    @Test(arguments: [(AgentProvider.openCodeGo, OpenCodePlan.go), (AgentProvider.openCodeZen, OpenCodePlan.zen)])
    func `OpenCode lists its plan's catalog and discovers at the plan's root`(provider: AgentProvider, plan: OpenCodePlan) throws {
        let key = OAuthCredentials(access: "key", refresh: "", expires: .max)
        #expect(ProviderModels.list(provider, credentials: key).contains(plan.defaultModel))
        let request = try #require(ProviderModels.modelRequest(provider, credentials: key))
        #expect(request.url?.absoluteString == plan.rootURL + "/v1/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key")
        // the key goes to opencode.ai alone, whatever an imported credential names
        let imported = OAuthCredentials(access: "key", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://example.com/v1"),
        ])
        #expect(ProviderModels.modelRequest(provider, credentials: imported)?.url?.absoluteString
            == plan.rootURL + "/v1/models")
        #expect(try AgentWorker.provider(.init(provider: provider)) == .stored(storeID: plan.id, model: nil))
    }

    /// Antigravity's models are kwwk's list for it, as every subscription's
    /// are: nothing to discover, and its session is kwwk's stored provider.
    @Test
    func `Antigravity lists kwwk's catalog for it and is kwwk's stored provider`() throws {
        let subscription = OAuthCredentials(access: "token", refresh: "refresh", expires: 1)
        let models = ProviderModels.list(.antigravity, credentials: subscription)
        #expect(models.contains("gemini-4-argon"))
        #expect(models.contains("claude-opus-5-5"))
        #expect(ProviderModels.reasoningEfforts(.antigravity, credentials: subscription)["gemini-4-argon"]?.isEmpty == false)
        #expect(!ProviderModels.usesAPIKey(.antigravity, credentials: subscription))
        #expect(ProviderModels.modelRequest(.antigravity, credentials: subscription) == nil)
        #expect(try AgentWorker.provider(.init(provider: .antigravity)) == .stored(storeID: "antigravity", model: nil))
        #expect(try AgentWorker.provider(.init(provider: .antigravity, model: "gemini-4-argon"))
            == .stored(storeID: "antigravity", model: "gemini-4-argon"))
    }

    /// What Settings shows beside an empty limit field (#68): each model as
    /// a session resolves it, from the stored key, with no request.
    @Test
    func `the automatic limits are each model's as a session resolves it`() async {
        let relay = OAuthCredentials(access: "key", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://relay.example/v1"),
            "defaultModel": .string("relay-model"),
        ])
        let relayed = await ProviderModels.automaticLimits(.openAICompatible, credentials: relay, models: ["relay-model", "other"])
        // kwwk assumes one window and reply for every model behind an endpoint
        #expect(relayed["relay-model"] == AgentModelLimits(contextWindow: 131_072, maxOutputTokens: 32000))
        #expect(relayed["other"] == AgentModelLimits(contextWindow: 131_072, maxOutputTokens: 32000))
        let official = OAuthCredentials(access: "key", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://api.deepseek.com"),
            "defaultModel": .string("deepseek-v4-pro"),
        ])
        let deepSeek = await ProviderModels.automaticLimits(.openAICompatible, credentials: official, models: ["deepseek-v4-pro"])
        // DeepSeek's catalog row, the reply at kwwk's ceiling for an OpenAI wire
        #expect(deepSeek["deepseek-v4-pro"] == AgentModelLimits(
            contextWindow: 1_000_000,
            maxOutputTokens: OutputTokenPolicy.openAIMaximumOutputTokens,
        ))
        let key = OAuthCredentials(access: "key", refresh: "", expires: .max)
        #expect(await ProviderModels.automaticLimits(.anthropic, credentials: key, models: ["unknown-claude"])["unknown-claude"]
            == AgentModelLimits(contextWindow: 200_000, maxOutputTokens: 128_000))
    }

    @Test
    func `DeepSeek offers its own models and discovery with only an API key`() throws {
        let key = OAuthCredentials(access: "key", refresh: "", expires: .max)
        #expect(ProviderModels.list(.deepSeek, credentials: key) == ["deepseek-flash", "deepseek-v4-pro"])
        #expect(ProviderModels.reasoningEfforts(.deepSeek, credentials: key)["deepseek-flash"]?.contains(.high) == true)
        let request = try #require(ProviderModels.modelRequest(.deepSeek, credentials: key))
        #expect(request.url?.absoluteString == "https://api.deepseek.com/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer key")
        #expect(try AgentWorker.provider(.init(provider: .deepSeek)) == .stored(storeID: CredentialProviderID.deepSeek, model: nil))
    }

    @Test
    func `DeepSeek's Anthropic endpoint lists its real models, not Claude aliases`() {
        let credentials = OAuthCredentials(access: "test", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://api.deepseek.com/anthropic"),
        ])
        #expect(ProviderModels.list(.anthropic, credentials: credentials) == ["deepseek-flash", "deepseek-v4-pro"])
    }

    @Test
    func `DeepSeek reasoning levels come from kwwk, while unknown models have no guessed capability`() {
        let credentials = OAuthCredentials(access: "test", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://api.deepseek.com/anthropic"),
        ])
        let efforts = ProviderModels.reasoningEfforts(.anthropic, credentials: credentials)
        #expect(efforts["deepseek-v4-pro"]?.contains(.high) == true)
        #expect(efforts["custom-unknown"] == nil)
    }

    @Test
    func `Codex models offer the tiers kwwk's catalog lists, and other providers none`() {
        let subscription = OAuthCredentials(access: "test", refresh: "", expires: .max)
        let tiers = ProviderModels.serviceTiers(.openAICodex, credentials: subscription)
        #expect(tiers["gpt-6.1-sol"] == [.priority, .ultrafast])
        #expect(tiers["gpt-6-sol"] == [.priority])
        let deepSeek = OAuthCredentials(access: "test", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://api.deepseek.com/anthropic"),
        ])
        #expect(ProviderModels.serviceTiers(.anthropic, credentials: deepSeek).isEmpty)
    }

    @Test
    func `a similarly named host does not receive DeepSeek's mapping`() {
        let credentials = OAuthCredentials(access: "test", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://api.deepseek.com.example.org/anthropic"),
        ])
        #expect(!ProviderModels.isDeepSeek(credentials))
    }

    @Test
    func `a configured custom model remains selectable`() {
        let credentials = OAuthCredentials(access: "test", refresh: "", expires: .max, extras: [
            "baseUrl": .string("https://example.invalid/v1"), "defaultModel": .string("custom-model"),
        ])
        #expect(ProviderModels.list(.openAICompatible, credentials: credentials) == ["custom-model"])
    }

    @Test
    func `model discovery uses the endpoint's list path and keeps the key out of the URL`() throws {
        let credentials = OAuthCredentials(access: "secret", refresh: "", expires: .max, extras: ["baseUrl": .string("https://api.deepseek.com/anthropic")])
        let request = try #require(ProviderModels.modelRequest(.anthropic, credentials: credentials))
        #expect(request.url?.absoluteString == "https://api.deepseek.com/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        #expect(request.url?.query == nil)
    }

    @Test
    func `OAuth accounts remain outside API-key configuration`() {
        let credentials = OAuthCredentials(access: "session", refresh: "refresh", expires: 123_456)
        #expect(!ProviderModels.usesAPIKey(.githubCopilot, credentials: credentials))
        #expect(ProviderModels.usesAPIKey(.anthropic, credentials: credentials))
    }

    /// The account list reads an account's levels and its capabilities in one
    /// pass; both must still be what the catalogs say, and a model no catalog
    /// knows is still left unmeasured.
    @Test
    func `an account's levels and capabilities come from one read of the catalogs`() {
        let subscription = OAuthCredentials(access: "token", refresh: "refresh", expires: 1)
        let facts = ProviderModels.catalogFacts(
            .antigravity,
            credentials: subscription,
            models: ["gemini-4-argon", "made-up-model"],
        )
        #expect(facts.reasoningEfforts["gemini-4-argon"]?.isEmpty == false)
        #expect(facts.capabilities["gemini-4-argon"] != nil)
        #expect(facts.capabilities["made-up-model"] == nil)
        #expect(ProviderModels.capabilities(.antigravity, credentials: subscription, models: ["gemini-4-argon"])
            == facts.capabilities)
        // Nothing to read for an account with no model.
        let quiet = ProviderModels.catalogFacts(.antigravity, credentials: subscription, models: [])
        #expect(quiet.capabilities.isEmpty)
    }

    @Test
    func `Antigravity live parser includes new models, folds variants, and drops disabled or retired ones`() async throws {
        let payload: [String: Any] = [
            "agentModelSorts": [
                ["groups": [["modelIds": ["gemini-4-neon-low", "gemini-4-neon-high", "gemini-4-hydrogen-medium"]]]],
            ],
            "models": [
                "gemini-4-neon-low": ["displayName": "Gemini 4 Neon (Low)"],
                "gemini-4-neon-high": ["displayName": "Gemini 4 Neon (High)"],
                "gemini-4-hydrogen-medium": ["displayName": "Gemini 4 Hydrogen (Medium)"],
                "gemini-4-argon-disabled": ["displayName": "Gemini 4 Argon", "disabled": true],
                "gemini-4-carbon-high": ["displayName": "Gemini 4 Carbon (High)", "tagTitle": "Unavailable"],
                "claude-opus-5-5-high": ["displayName": "Claude Opus 5.5 (High)", "disabled": true],
                "gemini-3.1-flash-image": ["displayName": "Gemini 3.1 Flash Image"],
                "gemini-2.5-pro": ["displayName": "Gemini 2.5 Pro"],
                "chat_20706": ["displayName": "Chat"],
                "tab_flash_lite_preview": ["displayName": "Tab"],
            ],
        ]
        let parsed = AntigravityModelParser.parse(payload: payload)
        #expect(parsed.map(\.id) == ["gemini-4-neon", "gemini-4-hydrogen"])
        #expect(parsed[0].name == "Gemini 4 Neon")
        #expect(parsed[0].efforts == ["low", "high"])
        #expect(parsed[0].thinkingLevelMap?["high"] == "gemini-4-neon-high")
        #expect(parsed[0].thinkingLevelMap?["medium"] == .some(nil))
        #expect(parsed[1].efforts == ["medium"])

        let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("ag-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempHome) }
        let root = LurosDataRoot(home: tempHome)
        AntigravityModelCache.shared.store(parsed, for: "antigravity#2", dataRoot: root)
        defer { AntigravityModelCache.shared.remove(storeID: "antigravity#2", dataRoot: root) }

        let creds1 = OAuthCredentials(access: "t1", refresh: "r1", expires: .max)
        let creds2 = OAuthCredentials(access: "t2", refresh: "r2", expires: .max, extras: ["projectId": .string("p2")])
        // Account 1 sees bundled fallback; Account 2 sees its live cached roster.
        #expect(ProviderModels.list(.antigravity, storeID: "antigravity", credentials: creds1, dataRoot: root).contains("gemini-4-carbon"))
        #expect(ProviderModels.list(.antigravity, storeID: "antigravity#2", credentials: creds2, dataRoot: root) == ["gemini-4-neon", "gemini-4-hydrogen"])

        let facts = ProviderModels.catalogFacts(
            .antigravity,
            storeID: "antigravity#2",
            credentials: creds2,
            models: ["gemini-4-neon"],
            dataRoot: root,
        )
        #expect(facts.reasoningEfforts["gemini-4-neon"] == [.low, .high])
        #expect(facts.capabilities["gemini-4-neon"]?.catalogTitle == "Gemini 4 Neon")

        let manager = OAuthManager(source: DeliveredCredentialSource(["antigravity#2": creds2]))
        let resolved = try #require(try await ProviderRegistration.resolve(
            storeID: "antigravity#2",
            manager: manager,
            modelOverride: "gemini-4-neon",
            dataRoot: root,
        ))
        #expect(resolved.model.name == "Gemini 4 Neon")
        #expect(resolved.model.thinkingLevelMap?["high"] == "gemini-4-neon-high")
        #expect(AntigravityModels.variantId(model: resolved.model, reasoning: .high) == "gemini-4-neon-high")
        #expect(AntigravityModels.variantId(model: resolved.model, reasoning: .low) == "gemini-4-neon-low")
    }

    @Test
    func `Antigravity parser captures groupedModels, model enums, tiered variants, and filters isInternal`() async throws {
        let payload: [String: Any] = [
            "groupedModels": [
                "gemini-4-neon": [
                    "supportedThinkingLevels": [
                        ["thinkingSuffix": "low"],
                        ["thinkingSuffix": "medium"],
                        ["thinkingSuffix": "high"],
                        ["thinkingSuffix": "xhigh"],
                    ],
                ],
            ],
            "models": [
                "gemini-4-neon-low": ["displayName": "Gemini 4 Neon (Low)", "model": "MODEL_PLACEHOLDER_M667", "maxTokens": 512_000, "maxOutputTokens": 65_536],
                "gemini-4-neon-medium": ["displayName": "Gemini 4 Neon (Medium)", "model": "MODEL_PLACEHOLDER_M667"],
                "gemini-4-neon-high": ["displayName": "Gemini 4 Neon (High)", "model": "MODEL_PLACEHOLDER_M667"],
                "gemini-4-neon-xhigh": ["displayName": "Gemini 4 Neon (XHigh)", "model": "MODEL_PLACEHOLDER_M667"],
                "gemini-4-carbon-tiered": ["displayName": "Gemini 4 Carbon", "model": "MODEL_PLACEHOLDER_M500", "maxOutputTokens": 262_144],
                "internal-probe": ["displayName": "Internal", "isInternal": true],
            ],
        ]
        let parsed = AntigravityModelParser.parse(payload: payload)
        let byID = Dictionary(uniqueKeysWithValues: parsed.map { ($0.id, $0) })
        #expect(byID["internal-probe"] == nil)

        let neon = try #require(byID["gemini-4-neon"])
        #expect(neon.efforts == ["low", "medium", "high", "xhigh"])
        #expect(neon.contextWindow == 512_000)
        #expect(neon.variantEnums?["gemini-4-neon-xhigh"] == "MODEL_PLACEHOLDER_M667")

        let carbon = try #require(byID["gemini-4-carbon"])
        #expect(carbon.thinkingLevelMap?["high"] == "gemini-4-carbon-tiered")
        #expect(carbon.variantEnums?["gemini-4-carbon-tiered"] == "MODEL_PLACEHOLDER_M500")
    }

    @Test
    func `Antigravity supplement supplies Gemini 4 Neon when live cache is absent`() async throws {
        let creds = OAuthCredentials(
            access: "ya29-ag",
            refresh: "1//ag",
            expires: .max,
            extras: ["projectId": .string("proj-neon")],
        )
        let manager = OAuthManager(source: DeliveredCredentialSource(["antigravity": creds]))
        let resolved = try #require(try await ProviderRegistration.resolve(
            storeID: "antigravity",
            manager: manager,
            modelOverride: "gemini-4-neon",
        ))
        #expect(resolved.model.name == "Gemini 4 Neon")
        #expect(resolved.model.contextWindow == 512_000)
        #expect(AntigravityModels.variantId(model: resolved.model, reasoning: .high) == "gemini-4-neon-high")
        #expect(AntigravityModels.variantId(model: resolved.model, reasoning: .xhigh) == "gemini-4-neon-xhigh")
    }

    @Test
    func `Antigravity transport upgrades User-Agent, prepends identity, adds agent labels, keeps xhigh, and handles 404 host fallback`() async throws {
        let ua = AntigravityHubVersionClient.formatUserAgent(version: "2.9.1")
        #expect(ua == "antigravity/hub/2.35.2 (aidev_client; os_type=darwin; arch=arm64; cl=1029311855)")
        #expect(AntigravityHubVersionClient.formatUserAgent(version: "9.9.9") == ua)

        let tempHome = FileManager.default.temporaryDirectory.appendingPathComponent("ag-tx-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempHome) }
        let root = LurosDataRoot(home: tempHome)
        let parsed = AntigravityModelParser.parse(payload: [
            "models": [
                "gemini-4-neon-xhigh": [
                    "displayName": "Gemini 4 Neon (XHigh)",
                    "model": "MODEL_PLACEHOLDER_M667",
                    "modelProvider": "MODEL_PROVIDER_GOOGLE",
                ],
            ],
        ])
        AntigravityModelCache.shared.store(parsed, for: "antigravity", projectID: "proj-tx", dataRoot: root)
        defer { AntigravityModelCache.shared.remove(storeID: "antigravity", dataRoot: root) }

        final class RecordingHTTPClient: HTTPClient, @unchecked Sendable {
            private let lock = NSLock()
            var seenURLs: [URL] = []
            var seenHeaders: [[String: String]] = []
            var seenBodies: [[String: Any]] = []
            var handler: @Sendable (URL, [String: String], Data?) -> (Int, Data)

            init(handler: @escaping @Sendable (URL, [String: String], Data?) -> (Int, Data)) {
                self.handler = handler
            }

            func stream(
                url: URL,
                method _: String,
                headers: [String: String],
                body: Data?,
                cancellation _: CancellationHandle?,
            ) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
                let parsedBody = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                lock.withLock {
                    seenURLs.append(url)
                    seenHeaders.append(headers)
                    seenBodies.append(parsedBody)
                }
                let (status, payload) = handler(url, headers, body)
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    continuation.yield(payload)
                    continuation.finish()
                }
                return (response, stream)
            }
        }

        let recording = RecordingHTTPClient { url, _, _ in
            if url.host == "daily-cloudcode-pa.googleapis.com" {
                let body = Data(#"{"error":{"code":404,"message":"Requested entity was not found.","status":"NOT_FOUND"}}"#.utf8)
                return (404, body)
            }
            if url.host == "cloudcode-pa.googleapis.com" {
                let body = Data("data: {\"response\":{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"ok\"}]}}]}}\n\n".utf8)
                return (200, body)
            }
            return (404, Data())
        }
        let client = AntigravityTransportClient(
            inner: recording,
            versionClient: AntigravityHubVersionClient(fixed: "2.35.2"),
        )
        let envelope: [String: Any] = [
            "model": "gemini-4-neon-xhigh",
            "project": "proj-tx",
            "userAgent": "antigravity",
            "requestType": "agent",
            "requestId": "agent-old",
            "request": [
                "sessionId": "-12345",
                "contents": [["role": "user", "parts": [["text": "hi"]]]],
                "generationConfig": ["thinkingConfig": ["includeThoughts": true, "thinkingLevel": "high"]],
            ],
        ]
        let rawBody = try JSONSerialization.data(withJSONObject: envelope)
        let (response, stream) = try await client.stream(
            url: URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse")!,
            method: "POST",
            headers: ["User-Agent": "antigravity/hub/2.9.1 darwin/arm64"],
            body: rawBody,
            cancellation: nil,
        )
        var collected = Data()
        for try await chunk in stream { collected.append(chunk) }

        #expect(response.statusCode == 200)
        #expect(recording.seenURLs.map(\.host) == ["daily-cloudcode-pa.googleapis.com", "cloudcode-pa.googleapis.com"])
        #expect(recording.seenHeaders[0]["User-Agent"]?.contains("aidev_client;") == true)
        #expect(recording.seenHeaders[0]["User-Agent"]?.contains("antigravity/hub/2.35.2") == true)

        let body0 = recording.seenBodies[0]
        #expect((body0["requestId"] as? String)?.hasPrefix("agent/") == true)
        let req0 = try #require(body0["request"] as? [String: Any])
        let sys0 = try #require(req0["systemInstruction"] as? [String: Any])
        let sysParts = try #require(sys0["parts"] as? [[String: Any]])
        #expect((sysParts.first?["text"] as? String)?.contains("<identity>") == true)
        let labels = try #require(req0["labels"] as? [String: String])
        #expect(labels["model_enum"] == "MODEL_PLACEHOLDER_M667")
        #expect(labels["used_claude"] == "false")
        #expect(labels["used_claude_conservative"] == "false")
        #expect(labels["used_non_gemini_model"] == "false")
        let thinking = try #require((req0["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any])
        #expect(thinking["thinkingLevel"] as? String == "xhigh")

        // Enriches 403 error payloads with ErrorInfo reason codes so UI diagnostics show why.
        let deniedClient = AntigravityTransportClient(
            inner: RecordingHTTPClient { _, _, _ in
                let payload = Data(#"{"error":{"code":403,"message":"Verify your account to continue.","status":"PERMISSION_DENIED","details":[{"reason":"VALIDATION_REQUIRED"}]}}"#.utf8)
                return (403, payload)
            },
            versionClient: AntigravityHubVersionClient(fixed: "2.35.2"),
        )
        let (deniedResp, deniedStream) = try await deniedClient.stream(
            url: URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse")!,
            method: "POST",
            headers: [:],
            body: rawBody,
            cancellation: nil,
        )
        var deniedBytes = Data()
        for try await chunk in deniedStream { deniedBytes.append(chunk) }
        #expect(deniedResp.statusCode == 403)
        let deniedText = String(decoding: deniedBytes, as: UTF8.self)
        #expect(deniedText.contains("VALIDATION_REQUIRED"))
    }
}
