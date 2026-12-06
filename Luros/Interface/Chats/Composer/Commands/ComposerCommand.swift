import LurosProtocol
import Foundation
import UIKit

/// Where a command comes from: one the app runs itself, a skill the agent
/// reads by name, or a command a plugin registered.
enum ComposerCommandKind: Equatable, Sendable {
    case action
    case skill
    case plugin
}

/// One entry in the menu that opens on a leading slash.
struct ComposerCommand: Equatable, Sendable, Identifiable {
    /// Without the slash, as it is typed: `compact`, `pdf-report`.
    var name: String
    /// One line, in the reader's language where the app has one.
    var summary: String
    var kind: ComposerCommandKind
    /// Whether the menu may add a space and let the reader type arguments.
    var acceptsArguments: Bool

    var id: String { name }

    /// The line the menu draws, which is what a reader scans for.
    var display: String { "/" + name }
}

/// Runs a command the app does itself. Each one is a small type registered in
/// `ComposerCommandTable`, so adding one touches this file and its own, and
/// nothing else.
protocol ComposerActionCommand {
    var name: String { get }
    var summary: String { get }
    var acceptsArguments: Bool { get }
    func run(arguments: String, in context: ComposerCommandContext)
}

/// What a command may ask of the conversation. Deliberately small: a command
/// that needs more than this belongs in the agent, not in the composer.
protocol ComposerCommandContext: AnyObject {
    /// Ask the agent to compact this conversation now.
    func compactConversation()
    /// Turn this conversation's usage into a message the reader can read.
    func showUsage()
    /// Start a turn from `prompt`, as if it had been typed and sent.
    func send(prompt: String)
    /// Put `text` in the composer without sending it.
    func fillComposer(with text: String)
}

/// Every name a leading slash can mean, and where a draft's `/name args` is
/// read: the menu, the send path and the transcript all ask this one table, so
/// none of them tells a different story about what is a command.
///
/// A draft is never rewritten on its way out. A skill or a plugin command goes
/// to the agent as the reader typed it — `/grill-me the topic` — and the
/// instructions behind it are fetched where they belong (`luros_skill_read`
/// for a skill, the plugin host for a plugin), the way other agents keep the
/// command line as the message and the content as an activation.
@MainActor
final class ComposerCommandTable {
    static let shared = ComposerCommandTable()

    /// What a draft's leading `/name args` names.
    struct Named: Equatable {
        /// The name as the table spells it, without the slash.
        var name: String
        var kind: ComposerCommandKind
        /// `/name` in the draft, the slash included, in UTF-16 units: what the
        /// box and the transcript draw in the accent colour.
        var nameRange: NSRange
        /// What follows the name, trimmed.
        var arguments: String
        /// The plugin whose command it is, for the one kind that has one.
        var plugin: PluginSlashCommandItem?
    }

    /// The app's own commands, keyed by their lowercased name.
    private var actions: [String: ComposerActionCommand] = [:]
    /// The skills the agent reported, keyed the same way.
    private var skills: [String: AgentSkill] = [:]

    private init() {}

    // MARK: - Filling the table

    func register(actions: [ComposerActionCommand]) {
        for action in actions {
            self.actions[action.name.lowercased()] = action
        }
    }

    /// What the agent offers a conversation. A skill added, edited or removed
    /// reaches the menu at the conversation's next listing.
    func setSkills(_ listed: [AgentSkill]) {
        skills = Dictionary(
            listed.map { ($0.name.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first },
        )
    }

    /// The commands plugins registered, read where they live rather than
    /// copied here: a plugin loaded or unloaded mid-session is in the menu
    /// without anything having to tell this table.
    private var plugins: [PluginSlashCommandItem] {
        PluginUISlotManager.shared.snapshot.commands
    }

    // MARK: - Answering

    /// The action behind `name`, when it is one.
    func action(named name: String) -> ComposerActionCommand? {
        actions[name.lowercased()]
    }

    /// The commands matching what has been typed after the slash, in the order
    /// the menu shows them: a bare slash lists everything. One name is one row:
    /// an action answers before a skill of that name, and a skill before a
    /// plugin's.
    func matching(_ query: String) -> [ComposerCommand] {
        let lowered = query.lowercased()
        let takes = { (name: String) in lowered.isEmpty || name.lowercased().hasPrefix(lowered) }
        var rows: [ComposerCommand] = []
        var seen: Set<String> = []
        let add = { (name: String, summary: String, kind: ComposerCommandKind, arguments: Bool) in
            guard seen.insert(name.lowercased()).inserted else { return }
            rows.append(ComposerCommand(name: name, summary: summary, kind: kind, acceptsArguments: arguments))
        }
        for action in actions.values.sorted(by: { $0.name < $1.name }) where takes(action.name) {
            add(action.name, action.summary, .action, action.acceptsArguments)
        }
        for skill in skills.values.sorted(by: { $0.name < $1.name }) where takes(skill.name) {
            add(skill.name, skill.description, .skill, true)
        }
        for plugin in plugins.sorted(by: { $0.name < $1.name }) where takes(plugin.name) {
            add(plugin.name, plugin.summary, .plugin, true)
        }
        return rows
    }

    /// What a draft beginning with `/` names, or nil when its leading slash
    /// begins nothing the table knows — an ordinary message about a path, say,
    /// which stays an ordinary message.
    func leading(in text: String) -> Named? {
        guard text.hasPrefix("/") else { return nil }
        let body = text.dropFirst()
        let end = body.firstIndex { $0.isWhitespace || $0.isNewline } ?? body.endIndex
        let typed = String(body[..<end])
        guard !typed.isEmpty, let match = match(named: typed) else { return nil }
        return Named(
            name: match.name,
            kind: match.kind,
            nameRange: NSRange(location: 0, length: 1 + typed.utf16.count),
            arguments: String(body[end...]).trimmingCharacters(in: .whitespacesAndNewlines),
            plugin: match.plugin,
        )
    }

    /// The one command a name may be, in the order a name is claimed: the
    /// app's own first, a skill of the agent's next, a plugin's last.
    private func match(named raw: String) -> Match? {
        let lowered = raw.lowercased()
        if let action = actions[lowered] {
            return Match(
                name: action.name,
                summary: action.summary,
                kind: .action,
                acceptsArguments: action.acceptsArguments,
            )
        }
        if let skill = skills[lowered] {
            return Match(name: skill.name, summary: skill.description, kind: .skill, acceptsArguments: true)
        }
        if let plugin = plugins.first(where: { $0.name.lowercased() == lowered }) {
            return Match(name: plugin.name, summary: plugin.summary, kind: .plugin, acceptsArguments: true, plugin: plugin)
        }
        return nil
    }

    private struct Match {
        var name: String
        var summary: String
        var kind: ComposerCommandKind
        var acceptsArguments: Bool
        var plugin: PluginSlashCommandItem?
    }
}

private extension PluginSlashCommandItem {
    /// What the menu says under the name: the plugin's own line, or the plugin
    /// it belongs to when it wrote none.
    var summary: String {
        description.isEmpty ? pluginID : description
    }
}

/// How a command's name draws wherever it is read — in the box while it is
/// being written, and in the transcript once it is sent, so the two match.
///
/// The colour is the system's own blue, as iOS 16 draws the accent, and the
/// letters are heavier than the message's. Not `UIColor.tintColor`: that is a
/// dynamic colour resolved from the tint in force, and Luros's own tint is the
/// text's own colour before iOS 26 — a command drawn in it could not be told
/// from the words it names at all (owner, 2026-12-06).
enum ComposerCommandStyle {
    static var color: UIColor { .systemBlue }

    /// `font` — the reading font — as the name draws it.
    static func font(_ font: UIFont) -> UIFont {
        let descriptor = font.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold],
        ])
        return UIFont(descriptor: descriptor, size: 0)
    }

    /// The attributes the name's run carries, over a reading font.
    static func attributes(font: UIFont) -> [NSAttributedString.Key: Any] {
        [.font: Self.font(font), .foregroundColor: color]
    }
}
