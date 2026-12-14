import LurosProtocol
import Foundation

extension Notification.Name {
    /// A model's figures were saved; an open conversation reads them with
    /// its next message.
    static let modelParametersChanged = Notification.Name("com.fluoxetine.luros.modelParametersChanged")
}

/// What one model is read as, as the user set it in Settings ▸ Models: a
/// device preference, separate from the provider's credentials and its
/// catalog, kept per provider and model.
///
/// Absent is never the same as `false` here: a figure left alone is what the
/// catalog entry says, and one set is the user's answer in its place.
enum ModelParameters {
    /// One model's figures: nil is what its catalog entry, or its own record,
    /// says.
    struct Values: Equatable {
        var contextWindow: Int?
        var maxTokens: Int?
        /// Whether the model takes images; `false` is a relay that serves it
        /// as text only, `true` one whose record does not say so.
        var acceptsImages: Bool?
        /// Whether it thinks before it answers.
        var reasoning: Bool?
        /// Whether the catalog's figures apply at all: an endpoint that
        /// refuses a figure it does not honour. Absent is on.
        var followsCatalog: Bool?
        /// Explicit reasoning efforts offered for this model (`nil` or empty
        /// falls back to live/catalog/family).
        var reasoningEfforts: [AgentReasoningEffort]?
        /// Explicit service tiers offered for this model (`nil` falls back to
        /// live/catalog/family).
        var serviceTiers: [AgentServiceTier]?
        /// Explicit wire API (`openai-responses`, `openai-completions`,
        /// `anthropic-messages`), nil for automatic.
        var wireAPI: String?

        var isEmpty: Bool {
            contextWindow == nil && maxTokens == nil && acceptsImages == nil
                && reasoning == nil && followsCatalog == nil
                && (reasoningEfforts?.isEmpty != false)
                && serviceTiers == nil
                && (wireAPI?.isEmpty != false)
        }

        var wire: AgentModelParameters? {
            isEmpty ? nil : AgentModelParameters(
                contextWindow: contextWindow,
                maxTokens: maxTokens,
                acceptsImages: acceptsImages,
                reasoning: reasoning,
                followsCatalog: followsCatalog,
                reasoningEfforts: reasoningEfforts?.isEmpty == false ? reasoningEfforts : nil,
                serviceTiers: serviceTiers,
                wireAPI: wireAPI?.isEmpty == false ? wireAPI : nil,
            )
        }
    }

    private static func key(_ provider: AgentProvider, storeID: String? = nil, _ model: String) -> String {
        "modelParameters.\(AccountNames.storageKey(provider: provider, storeID: storeID)).\(model)"
    }

    static func values(for provider: AgentProvider?, storeID: String? = nil, model: String?) -> Values {
        guard let provider, let model, !model.isEmpty,
              let stored = UserDefaults.standard.dictionary(forKey: key(provider, storeID: storeID, model))
        else { return Values() }
        let rawEfforts = stored["reasoningEfforts"] as? [String]
        let efforts = rawEfforts?.compactMap(AgentReasoningEffort.init(rawValue:))
        let rawTiers = stored["serviceTiers"] as? [String]
        let tiers = rawTiers?.compactMap(AgentServiceTier.init(rawValue:))
        let rawWire = (stored["wireAPI"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Values(
            contextWindow: stored["contextWindow"] as? Int,
            maxTokens: stored["maxTokens"] as? Int,
            acceptsImages: stored["acceptsImages"] as? Bool,
            reasoning: stored["reasoning"] as? Bool,
            followsCatalog: stored["followsCatalog"] as? Bool,
            reasoningEfforts: efforts?.isEmpty == false ? efforts : nil,
            serviceTiers: tiers,
            wireAPI: rawWire?.isEmpty == false ? rawWire : nil,
        )
    }

    static func save(_ values: Values, for provider: AgentProvider, storeID: String? = nil, model: String) {
        if values.isEmpty {
            UserDefaults.standard.removeObject(forKey: key(provider, storeID: storeID, model))
        } else {
            // Only what the user set is stored: a plist cannot hold an
            // optional, and an absent key is what the catalog or the record
            // says.
            var stored: [String: Any] = [:]
            if let contextWindow = values.contextWindow { stored["contextWindow"] = contextWindow }
            if let maxTokens = values.maxTokens { stored["maxTokens"] = maxTokens }
            if let acceptsImages = values.acceptsImages { stored["acceptsImages"] = acceptsImages }
            if let reasoning = values.reasoning { stored["reasoning"] = reasoning }
            if let followsCatalog = values.followsCatalog { stored["followsCatalog"] = followsCatalog }
            if let efforts = values.reasoningEfforts, !efforts.isEmpty {
                stored["reasoningEfforts"] = efforts.map(\.rawValue)
            }
            if let tiers = values.serviceTiers {
                stored["serviceTiers"] = tiers.map(\.rawValue)
            }
            if let wireAPI = values.wireAPI, !wireAPI.isEmpty {
                stored["wireAPI"] = wireAPI
            }
            UserDefaults.standard.set(stored, forKey: key(provider, storeID: storeID, model))
        }
        NotificationCenter.default.post(name: .modelParametersChanged, object: nil)
    }

    static func removeAll(for provider: AgentProvider, storeID: String? = nil) {
        let prefix = "modelParameters.\(AccountNames.storageKey(provider: provider, storeID: storeID))."
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
