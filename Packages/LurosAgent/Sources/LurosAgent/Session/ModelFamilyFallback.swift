import Foundation
import KWWKAI
import LurosProtocol

/// Resolves metadata, wire protocol, and thinking maps for a brand-new model ID
/// (such as `gpt-6.3-astra`) that is absent from both the bundled catalog and
/// `models.dev`, by inheriting from the closest newer sibling on the same
/// provider (such as `gpt-6.2-astra`).
public enum ModelFamilyFallback {
    public struct InheritedEntry: Sendable, Equatable {
        public var siblingID: String
        public var siblingProvider: String
        public var wireAPI: String?
        public var contextWindow: Int
        public var maxTokens: Int
        public var acceptsImages: Bool
        public var reasoning: Bool
        public var efforts: [String]
        public var thinkingLevelMap: [String: String?]?
        public var serviceTiers: [String]?
        public var compat: ModelCompat?

        /// Applies inherited figures onto `original` while keeping `original.id`,
        /// `original.name`, `original.provider`, `original.baseURL`, and `original.headers`.
        public func applying(to original: Model, allowWireAPIOverride: Bool = false) -> Model {
            var model = original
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
            if var inheritedCompat = compat {
                if let existing = model.compat {
                    if inheritedCompat.serviceTiers == nil {
                        inheritedCompat.serviceTiers = existing.serviceTiers
                    }
                    if inheritedCompat.supportsDeveloperRole == nil {
                        inheritedCompat.supportsDeveloperRole = existing.supportsDeveloperRole
                    }
                }
                model.compat = inheritedCompat
            } else if let tiers = serviceTiers?.compactMap(ServiceTier.init(rawValue:)), !tiers.isEmpty {
                var merged = model.compat ?? ModelCompat()
                merged.serviceTiers = tiers
                model.compat = merged
            }
            return model
        }

        public var capabilities: AgentModelCapabilities {
            AgentModelCapabilities(
                contextWindow: contextWindow > 0 ? contextWindow : nil,
                maxTokens: maxTokens > 0 ? maxTokens : nil,
                acceptsImages: acceptsImages,
                reasoning: reasoning,
                catalogName: siblingID,
                catalogProvider: siblingProvider,
                source: "family",
                wireAPI: wireAPI,
            )
        }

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
            if !levels.isEmpty, !levels.contains(.off) {
                levels.insert(.off, at: 0)
            }
            return levels
        }

        public var resolvedServiceTiers: [AgentServiceTier] {
            (serviceTiers ?? []).compactMap(AgentServiceTier.init(rawValue:))
        }
    }

    private struct Candidate {
        let entry: InheritedEntry
        let tokens: [String]
        let skeleton: String
        let prefix: String
        let version: [Int]
        let priority: Int
    }

    /// Attempts to find the highest-versioned sibling in the same provider
    /// (live cache first, then kwwk's bundled catalog for `catalogKey`).
    public static func resolve(
        for modelID: String,
        storeID: String?,
        catalogKey: String?,
        dataRoot: LurosDataRoot? = nil,
    ) -> InheritedEntry? {
        let query = parsed(id: modelID)
        guard !query.tokens.isEmpty else { return nil }

        var candidates: [Candidate] = []
        var seen: Set<String> = []

        if let storeID, let liveModels = ProviderModelCache.shared.models(for: storeID, dataRoot: dataRoot) {
            let providerLabel = catalogKey ?? storeID
            for live in liveModels where live.id.caseInsensitiveCompare(modelID) != .orderedSame {
                guard seen.insert(live.id.lowercased()).inserted else { continue }
                let meta = parsed(id: live.id)
                let bundledMatch = catalogKey.flatMap { ModelsCatalog.model(provider: $0, id: live.id) }
                let inherited = InheritedEntry(
                    siblingID: live.id,
                    siblingProvider: providerLabel,
                    wireAPI: live.wireAPI ?? bundledMatch?.api,
                    contextWindow: live.contextWindow,
                    maxTokens: live.maxTokens,
                    acceptsImages: live.acceptsImages,
                    reasoning: live.reasoning,
                    efforts: live.efforts,
                    thinkingLevelMap: live.thinkingLevelMap ?? bundledMatch?.thinkingLevelMap,
                    serviceTiers: live.serviceTiers ?? bundledMatch?.compat?.serviceTiers?.map(\.rawValue),
                    compat: bundledMatch?.compat,
                )
                candidates.append(Candidate(
                    entry: inherited,
                    tokens: meta.tokens,
                    skeleton: meta.skeleton,
                    prefix: meta.prefix,
                    version: meta.version,
                    priority: 2,
                ))
            }
        }

        if let catalogKey, !catalogKey.isEmpty {
            for model in ModelsCatalog.models(for: catalogKey) where model.id.caseInsensitiveCompare(modelID) != .orderedSame {
                guard seen.insert(model.id.lowercased()).inserted else { continue }
                let meta = parsed(id: model.id)
                let inherited = InheritedEntry(
                    siblingID: model.id,
                    siblingProvider: catalogKey,
                    wireAPI: model.api,
                    contextWindow: model.contextWindow,
                    maxTokens: model.maxTokens,
                    acceptsImages: model.input.contains(.image),
                    reasoning: model.reasoning,
                    efforts: model.reasoning ? supportedThinkingLevels(model).map(\.rawValue) : [],
                    thinkingLevelMap: model.thinkingLevelMap,
                    serviceTiers: model.compat?.serviceTiers?.map(\.rawValue),
                    compat: model.compat,
                )
                candidates.append(Candidate(
                    entry: inherited,
                    tokens: meta.tokens,
                    skeleton: meta.skeleton,
                    prefix: meta.prefix,
                    version: meta.version,
                    priority: 1,
                ))
            }
        }

        guard !candidates.isEmpty else { return nil }

        // Tier 1: exact normalized skeleton (e.g. `gpt-*-astra` matches `gpt-6.2-astra`).
        let skeletonMatches = candidates.filter { !$0.skeleton.isEmpty && $0.skeleton == query.skeleton }
        if let best = bestMatch(in: skeletonMatches) {
            return best.entry
        }

        // Tier 2: same family prefix (`gpt`, `claude`, `gemini`, `deepseek`, `grok`, ...),
        // picking the sibling sharing the most non-version tokens and highest version.
        guard query.prefix.count >= 2 else { return nil }
        let queryWords = Set(query.tokens.filter { !isVersionToken($0) })
        let prefixMatches = candidates.filter { $0.prefix == query.prefix }
        let scored = prefixMatches.max { left, right in
            let leftOverlap = queryWords.intersection(left.tokens.filter { !isVersionToken($0) }).count
            let rightOverlap = queryWords.intersection(right.tokens.filter { !isVersionToken($0) }).count
            if leftOverlap != rightOverlap {
                return leftOverlap < rightOverlap
            }
            let versionOrder = compareVersions(left.version, right.version)
            if versionOrder != .orderedSame {
                return versionOrder == .orderedAscending
            }
            if left.priority != right.priority {
                return left.priority < right.priority
            }
            return left.entry.siblingID < right.entry.siblingID
        }
        return scored?.entry
    }

    private static func bestMatch(in candidates: [Candidate]) -> Candidate? {
        candidates.max { left, right in
            let versionOrder = compareVersions(left.version, right.version)
            if versionOrder != .orderedSame {
                return versionOrder == .orderedAscending
            }
            if left.priority != right.priority {
                return left.priority < right.priority
            }
            return left.entry.siblingID < right.entry.siblingID
        }
    }

    private static func parsed(id: String) -> (tokens: [String], skeleton: String, prefix: String, version: [Int]) {
        let lower = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let rawTokens = lower.split(whereSeparator: { ["-", "_", ".", "/", ":"].contains($0) }).map(String.init)
        guard !rawTokens.isEmpty else { return ([], "", "", []) }

        // Strip trailing vendor/channel prefix if slash-delimited (`anthropic/claude-opus-4-9`).
        let effectiveTokens: [String]
        if let slash = lower.lastIndex(of: "/"), slash < lower.endIndex {
            let tail = String(lower[lower.index(after: slash)...])
            let tailTokens = tail.split(whereSeparator: { ["-", "_", ".", ":"].contains($0) }).map(String.init)
            effectiveTokens = tailTokens.isEmpty ? rawTokens : tailTokens
        } else {
            effectiveTokens = rawTokens
        }

        var skeletonParts: [String] = []
        var version: [Int] = []
        for token in effectiveTokens {
            if let numbers = parseVersionToken(token) {
                if skeletonParts.last != "*" {
                    skeletonParts.append("*")
                }
                // Keep non-date components ahead of 8-digit date stamps.
                if numbers.count == 1, numbers[0] >= 20_200_101 {
                    version.append(contentsOf: [0, 0, numbers[0]])
                } else {
                    version.append(contentsOf: numbers)
                }
            } else if let split = splitAlphanumericFamily(token) {
                skeletonParts.append(split.prefix)
                skeletonParts.append("*")
                version.append(split.number)
            } else {
                skeletonParts.append(token)
            }
        }
        let skeleton = skeletonParts.joined(separator: "-")
        let prefix = familyPrefix(from: effectiveTokens)
        return (effectiveTokens, skeleton, prefix, version)
    }

    private static func familyPrefix(from tokens: [String]) -> String {
        guard let first = tokens.first else { return "" }
        if let split = splitAlphanumericFamily(first) {
            // `o3`, `o4` stay in the `o` reasoning family, `glm4` -> `glm`.
            return split.prefix == "o" ? "o" : split.prefix
        }
        return first
    }

    private static func isVersionToken(_ token: String) -> Bool {
        parseVersionToken(token) != nil
    }

    private static func parseVersionToken(_ token: String) -> [Int]? {
        if let direct = Int(token) {
            return [direct]
        }
        if token.hasPrefix("v"), token.count > 1, let direct = Int(token.dropFirst()) {
            return [direct]
        }
        // Handle e.g. `4p1` -> [4, 1].
        let pParts = token.split(separator: "p")
        if pParts.count == 2, let major = Int(pParts[0]), let minor = Int(pParts[1]) {
            return [major, minor]
        }
        return nil
    }

    private static func splitAlphanumericFamily(_ token: String) -> (prefix: String, number: Int)? {
        guard let firstDigit = token.firstIndex(where: \.isNumber), firstDigit > token.startIndex else {
            return nil
        }
        let prefix = String(token[..<firstDigit])
        let rest = String(token[firstDigit...])
        guard let number = Int(rest) else { return nil }
        return (prefix, number)
    }

    private static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> ComparisonResult {
        let count = max(lhs.count, rhs.count)
        for index in 0 ..< count {
            let l = index < lhs.count ? lhs[index] : 0
            let r = index < rhs.count ? rhs[index] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }
}
