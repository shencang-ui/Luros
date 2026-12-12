import LurosCore
import LurosProtocol
import Then
import UIKit

/// Settings groups agent preferences, the development environment, Git and About.
/// Only Memories shows a count, refreshed whenever Settings appears.
/// The `…` in the bar opens onboarding again or a new GitHub issue.
final class SettingsViewController: TableController {
    private enum Section: Hashable, CaseIterable {
        case chat
        case agent
        case environment
        /// Storage, Git and the channel, together under one word: the pages
        /// that keep something — what Luros holds on the device, what it
        /// commits as, and where a phone reaches it.
        case other
        case about

        var slotKey: String {
            switch self {
            case .chat: "chat"
            case .agent: "agent"
            case .environment: "environment"
            case .other: "other"
            case .about: "about"
            }
        }
    }

    private enum Row: Hashable {
        case preferences
        case desktopPet
        case modelProviders
        case defaultModels
        case permissionMode
        /// Settings ▸ Agent ▸ Prompt Injection: the text before every prompt.
        case promptInjection
        case memories
        case skills
        case plugins
        case toolchain
        case sdks
        /// Settings ▸ Environment ▸ Android: OpenJDK 17, Android SDK/Gradle/NDK,
        /// wireless ADB devices, and release keystores.
        case android
        /// Settings ▸ Environment ▸ Third-Party Tools: the device programs
        /// Luros's own work needs, and installing a missing one.
        case developmentTools
        /// Settings ▸ Apps: the apps under the bootstrap's `Applications`.
        case apps
        case templates
        /// Settings ▸ Storage: what Luros keeps on the device, and clearing it.
        case storage
        /// Settings ▸ Other: the WeChat ClawBot channel.
        case weChat
        case git
        /// Settings ▸ About: the icon, the slogan and what names this build.
        case about
        /// Plugin-injected native row inside any section.
        case pluginRow(pluginID: String, mutationID: String)

        var slotKey: String? {
            switch self {
            case .preferences: "preferences"
            case .desktopPet: "desktopPet"
            case .modelProviders: "modelProviders"
            case .defaultModels: "defaultModels"
            case .permissionMode: "permissionMode"
            case .promptInjection: "promptInjection"
            case .memories: "memories"
            case .skills: "skills"
            case .plugins: "plugins"
            case .toolchain: "toolchain"
            case .sdks: "sdks"
            case .android: "android"
            case .developmentTools: "developmentTools"
            case .apps: "apps"
            case .templates: "templates"
            case .storage: "storage"
            case .weChat: "weChat"
            case .git: "git"
            case .about: "about"
            case .pluginRow: nil
            }
        }
    }

    private struct RowContent: Equatable {
        let row: Row
        let titleOverride: String?
        let detail: String?
        let symbol: String?
        let toggleValue: Bool?
    }

    private lazy var dataSource = TableDataSource<Section, Row, RowContent>(
        tableView: tableView,
        identifier: { $0.row },
    ) { [weak self] table, _, row in
        self?.cell(in: table, content: row)
    }

    @objc private dynamic func updateRows() {
        dataSource.headerTitle = { [weak self] in self?.header(for: $0) }
        dataSource.footerTitle = { [weak self] in self?.footer(for: $0) }
        let mutations = PluginUISlotManager.shared.snapshot.settingsMutations
        var overridesByTarget: [String: PluginSettingsSlotMutation] = [:]
        var additionsByKey: [String: PluginSettingsSlotMutation] = [:]
        for mut in mutations {
            if mut.operation == "override", let target = mut.targetRow {
                overridesByTarget[target.lowercased()] = mut
            } else if mut.operation == "add" {
                additionsByKey["\(mut.pluginID)::\(mut.mutationID)"] = mut
            }
        }
        dataSource.update(Section.allCases.map { section in
            (section, rows(in: section).map { row in
                if case let .pluginRow(pluginID, mutationID) = row,
                   let mut = additionsByKey["\(pluginID)::\(mutationID)"]
                {
                    return RowContent(
                        row: row,
                        titleOverride: mut.title,
                        detail: mut.detail,
                        symbol: mut.symbol,
                        toggleValue: mut.toggleValue
                    )
                }
                let baseDetail: String? = switch row {
                case .desktopPet: PetHUDController.shared.summaryDetail
                case .defaultModels: Preferences.DefaultModels.summary
                case .permissionMode: AgentPermissions.title(for: AgentPermissions.mode)
                case .promptInjection: Preferences.PromptInjection.enabled
                    ? String(localized: "On")
                    : String(localized: "Off")
                case .weChat: channelSummary
                case .memories: memorySummary
                case .plugins: pluginSummary
                default: nil
                }
                let overrideMut = row.slotKey.flatMap { overridesByTarget[$0.lowercased()] }
                return RowContent(
                    row: row,
                    titleOverride: overrideMut?.title,
                    detail: overrideMut?.detail ?? baseDetail,
                    symbol: overrideMut?.symbol,
                    toggleValue: nil
                )
            })
        }, reconfigure: true)
    }

    @objc private dynamic var memorySummary: String?
    /// Whether the WeChat channel is on, as the background service has it.
    @objc private dynamic var channelSummary: String?
    private var pluginSummary: String?
    private var loader: Task<Void, Never>?

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Settings")
        navigationItem.backButtonDisplayMode = .minimal
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis"),
            menu: UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    let base: [UIMenuElement] = [
                        UIAction(
                            title: String(localized: "Open Onboarding"),
                            image: UIImage(systemName: "hand.wave"),
                        ) { [weak self] _ in self?.openOnboarding() },
                        UIAction(
                            title: String(localized: "Report a Problem"),
                            image: UIImage(systemName: "exclamationmark.bubble"),
                        ) { _ in Self.reportProblem() },
                    ]
                    let merged = PluginUISlotManager.shared.applyMenuMutations(
                        slot: "settings.more",
                        to: base,
                        from: self
                    )
                    completion(merged)
                },
            ]),
        ).then { $0.accessibilityLabel = String(localized: "More") }
        NotificationCenter.default.addObserver(
            forName: .lurosPetHUDDidChange,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateRows()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .lurosPluginsDidChange,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.loadPluginSummary()
            }
        }
        NotificationCenter.default.addObserver(
            forName: .lurosPluginUISlotsDidChange,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateRows()
            }
        }
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dataSource.beginLoad()
        updateRows()
        loadMemorySummary()
        loadChannelSummary()
        loadPluginSummary()
    }

    private func loadPluginSummary() {
        let enabledCount = PluginStore.shared.installedPlugins().filter(\.enabled).count
        pluginSummary = enabledCount > 0 ? enabledCount.formatted() : nil
        updateRows()
    }

    /// The channel's switch, read from the service that holds it: the page
    /// that changes it is the one that knows, and this row follows.
    private func loadChannelSummary() {
        Task { [weak self] in
            let state = try? await LurosService.app.channelStatus()
            guard let self, let state else { return }
            channelSummary = state.enabled ? String(localized: "On") : String(localized: "Off")
            updateRows()
        }
    }

    private func rows(in section: Section) -> [Row] {
        let base: [Row] = switch section {
        case .chat: [.preferences, .desktopPet]
        case .agent: [.modelProviders, .defaultModels, .permissionMode, .promptInjection, .memories, .skills, .plugins]
        case .environment: [.toolchain, .sdks, .android, .developmentTools, .apps, .templates]
        case .other: [.storage, .git, .weChat]
        case .about: [.about]
        }
        let mutations = PluginUISlotManager.shared.snapshot.settingsMutations
        let hiddenKeys = Set(
            mutations
                .filter { $0.operation == "hide" }
                .compactMap { $0.targetRow?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        var filtered = base.filter { row in
            // Never allow hiding `.plugins` so the user can always disable/uninstall plugins.
            if row == .plugins { return true }
            guard let key = row.slotKey?.lowercased() else { return true }
            return !hiddenKeys.contains(key)
        }
        let additions = mutations.filter {
            $0.operation == "add" && $0.section?.lowercased() == section.slotKey
        }
        for add in additions {
            filtered.append(.pluginRow(pluginID: add.pluginID, mutationID: add.mutationID))
        }
        return filtered
    }

    @objc private dynamic func loadMemorySummary() {
        loader?.cancel()
        let store = MemoryStore(root: DataFolder.app.root)
        loader = Task { [weak self] in
            let count = await Task.detached { try? store.read().records.count }.value
            guard !Task.isCancelled, let self else { return }
            memorySummary = count?.formatted()
            updateRows()
        }
    }

    private func header(for section: Section) -> String? {
        switch section {
        // The section's one row names itself; the list at the top needs no
        // heading over a single word.
        case .chat: nil
        case .agent: String(localized: "Agent")
        case .environment: String(localized: "Environment")
        // Three pages that each name themselves, together under one word.
        case .other: String(localized: "Other")
        // The row names itself; a heading over that one word is noise.
        case .about: nil
        }
    }

    private func footer(for section: Section) -> String? {
        nil
    }

    private func cell(in tableView: UITableView, content value: RowContent) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "setting")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "setting")
        var content = UIListContentConfiguration.valueCell()
        content.directionalLayoutMargins = .init(top: 8, leading: 16, bottom: 8, trailing: 16)
        content.secondaryText = value.detail
        cell.accessoryView = nil
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        if case let .pluginRow(pluginID, mutationID) = value.row {
            content.text = value.titleOverride ?? mutationID
            content.image = PluginSafeSymbol.image(
                named: value.symbol,
                configuration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium)
            )
            content.imageProperties.tintColor = .tintColor
            if let toggleValue = value.toggleValue {
                let toggle = LurosSwitch.make()
                toggle.isOn = toggleValue
                toggle.accessibilityLabel = content.text
                toggle.addAction(UIAction { [weak self, weak toggle] _ in
                    guard let toggle else { return }
                    let isOn = toggle.isOn
                    Task { @MainActor in
                        await PluginUISlotManager.shared.performSlotAction(
                            pluginID: pluginID,
                            surface: "settingsToggle",
                            targetID: mutationID,
                            payload: .object(["value": .bool(isOn)]),
                            from: self
                        )
                    }
                }, for: .valueChanged)
                cell.accessoryView = toggle
                cell.accessoryType = .none
                cell.selectionStyle = .none
            }
            cell.contentConfiguration = content
            return cell
        }
        let (glyph, defaultTitle): (SettingsGlyph, String) = switch value.row {
        case .preferences: (.preferences, String(localized: "Preferences"))
        case .desktopPet: (.desktopPet, String(localized: "Desktop Pet"))
        case .modelProviders: (.modelProviders, String(localized: "Model Providers"))
        case .defaultModels: (.defaultModels, String(localized: "Default Models"))
        case .permissionMode: (.permissionMode, String(localized: "Permission Mode"))
        case .promptInjection: (.promptInjection, String(localized: "Prompt Injection"))
        case .memories: (.memories, String(localized: "Memories"))
        case .skills: (.skills, String(localized: "Skills"))
        case .plugins: (.plugins, String(localized: "Plugins"))
        case .toolchain: (.toolchains, String(localized: "Toolchains"))
        case .sdks: (.sdks, String(localized: "SDKs"))
        case .android: (.android, String(localized: "Android"))
        case .developmentTools: (.developmentTools, String(localized: "Third-Party Tools"))
        case .apps: (.apps, String(localized: "Apps"))
        case .templates: (.templates, String(localized: "Templates"))
        case .storage: (.storage, String(localized: "Storage"))
        case .weChat: (.channel, String(localized: "WeChat ClawBot"))
        case .git: (.git, String(localized: "Git"))
        case .about: (.about, String(localized: "About"))
        case .pluginRow: (.plugins, "")
        }
        content.text = value.titleOverride ?? defaultTitle
        content.leadingGlyph(glyph)
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        if let content = dataSource.value(at: indexPath), content.toggleValue != nil {
            return false
        }
        return true
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let content = dataSource.value(at: indexPath) else { return }
        if case let .pluginRow(pluginID, mutationID) = content.row {
            guard content.toggleValue == nil else { return }
            Task { @MainActor in
                await PluginUISlotManager.shared.performSlotAction(
                    pluginID: pluginID,
                    surface: "settings",
                    targetID: mutationID,
                    from: self
                )
            }
            return
        }
        let page: UIViewController
        switch content.row {
        case .preferences: page = ChatPreferencesController()
        case .desktopPet: page = DesktopPetController()
        case .modelProviders: page = ModelProvidersController()
        case .defaultModels: page = DefaultModelsController()
        case .permissionMode: page = PermissionModeController()
        case .promptInjection: page = PromptInjectionController()
        case .memories: page = MemoriesController()
        case .skills: page = SkillsController()
        case .plugins: page = PluginsController()
        case .toolchain: page = ToolchainController()
        case .sdks: page = SDKListController()
        case .android: page = AndroidEnvironmentController()
        case .developmentTools: page = DevelopmentToolController()
        case .apps: page = AppsController()
        case .templates: page = TemplatesController()
        case .storage: page = StorageController()
        case .weChat: page = ChannelController()
        case .git: page = GitSettingsController()
        case .about: page = AboutViewController()
        case .pluginRow: return
        }
        navigationController?.pushViewController(page, animated: true)
    }

    /// Settings as the sidebar's gear opens it, but already at Git, for a
    /// page whose next step is set up there: a package repository, and the
    /// GitHub sign-in it needs. Back leads to the rest of Settings.
    @objc dynamic static func presentGit(from presenter: UIViewController) {
        let settings = SettingsViewController()
        // the Git page's Back is made from the title and back button mode
        // this page sets as it loads
        settings.loadViewIfNeeded()
        presenter.presentPageAsFormSheet(settings, openedAt: GitSettingsController())
    }

    /// Opens Settings directly at the Desktop Pet page (`lurosdev://pet-settings`).
    @objc dynamic static func presentDesktopPet(from presenter: UIViewController) {
        let settings = SettingsViewController()
        settings.loadViewIfNeeded()
        presenter.presentPageAsFormSheet(settings, openedAt: DesktopPetController())
    }

    /// Closes Settings and shows the welcome pages from the start.
    @objc private dynamic func openOnboarding() {
        guard let root = view.window?.rootViewController as? RootInterfaceController else { return }
        navigationController?.dismiss(animated: true) { [weak root] in root?.presentWelcome() }
    }

    /// A new issue on Luros's repository, in the browser.
    @objc private dynamic static func reportProblem() {
        guard let url = URL(string: "https://github.com/1103945342/Luros/issues/new") else { return }
        UIApplication.shared.open(url)
    }
}

/// Settings ▸ Preferences: what the chat itself does before a word is typed —
/// where a launch lands, what the return key sends, and when a conversation
/// that has grown long compacts itself.
///
/// Each answer is a page of its own, pushed as every other setting here is
/// (owner, 2026-11-08): a sheet that closed on every tap hid both what was
/// chosen and what was left to choose.
final class ChatPreferencesController: TableController {
    private enum Section: Hashable { case app, chat }

    private enum Row: Hashable {
        /// The language the next launch draws the interface in.
        case language
        case launch
        case returnKey
        case compression
        case background
    }

    private struct RowContent: Equatable {
        let row: Row
        let detail: String
    }

    private lazy var dataSource = TableDataSource<Section, Row, RowContent>(
        tableView: tableView,
        identifier: { $0.row },
    ) { [weak self] table, _, row in
        self?.cell(in: table, content: row)
    }

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Preferences")
        navigationItem.backButtonDisplayMode = .minimal
        updateRows()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        updateRows()
    }

    private func updateRows() {
        dataSource.headerTitle = { section in
            section == .chat ? String(localized: "Chat") : nil
        }
        dataSource.footerTitle = { section in
            section == .app ? String(localized: "The interface changes the next time Luros starts.") : nil
        }
        dataSource.update([
            (.app, [
                RowContent(row: .language, detail: Preferences.Language.summary),
            ]),
            (.chat, [
                RowContent(row: .launch, detail: Preferences.launch.title),
                RowContent(
                    row: .returnKey,
                    detail: ComposerBehavior.useConfirmationOnSend
                        ? String(localized: "New Line")
                        : String(localized: "Send"),
                ),
                RowContent(row: .compression, detail: Preferences.percentText(Preferences.compressionThreshold)),
                RowContent(row: .background, detail: Self.backgroundSummary),
            ]),
        ], reconfigure: true)
    }

    private func cell(in tableView: UITableView, content value: RowContent) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "chat-preference")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "chat-preference")
        var content = UIListContentConfiguration.valueCell()
        content.secondaryText = value.detail
        let (glyph, title): (SettingsGlyph, String) = switch value.row {
        case .language: (.language, String(localized: "Language"))
        case .launch: (.launch, String(localized: "On Launch"))
        case .returnKey: (.returnKey, String(localized: "Return Key"))
        case .compression: (.compression, String(localized: "Compression Threshold"))
        case .background: (.theme, String(localized: "Theme"))
        }
        content.text = title
        content.leadingGlyph(glyph)
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath)?.row else { return }
        switch row {
        case .language:
            let choices = Preferences.Language.choices
            let selected = Preferences.Language.chosen
                .flatMap { code in choices.firstIndex { $0.code == code } }
                .map { $0 + 1 } ?? 0
            push(
                SettingChoiceController(
                    title: String(localized: "Language"),
                    options: [String(localized: "Follow System")] + choices.map { $0.title },
                    selected: selected,
                ) { [weak self] index in
                    let code = index == 0 ? nil : choices[index - 1].code
                    // read before the choice lands: following the system
                    // changes nothing while the app already follows it
                    let changes = Preferences.Language.changes(code)
                    Preferences.Language.choose(code)
                    if changes { self?.offerRestart() }
                },
            )
        case .launch:
            let launches = Preferences.Launch.allCases
            push(
                SettingChoiceController(
                    title: String(localized: "On Launch"),
                    options: launches.map(\.title),
                    selected: launches.firstIndex(of: Preferences.launch) ?? 0,
                ) { index in
                    Preferences.launch = launches[index]
                },
            )
        case .returnKey:
            push(
                SettingChoiceController(
                    title: String(localized: "Return Key"),
                    options: [String(localized: "Send"), String(localized: "New Line")],
                    selected: ComposerBehavior.useConfirmationOnSend ? 1 : 0,
                ) { index in ComposerBehavior.useConfirmationOnSend = index == 1 },
            )
        case .background:
            push(ChatBackgroundController())
        case .compression:
            let choices = Preferences.compressionChoices
            let current = Preferences.compressionThreshold
            push(
                SettingChoiceController(
                    title: String(localized: "Compression Threshold"),
                    options: choices.map { Preferences.percentText($0) },
                    selected: choices.firstIndex { abs($0 - current) < 0.001 } ?? choices.count - 1,
                ) { index in Preferences.compressionThreshold = choices[index] },
            )
        }
    }

    /// What the Background row says the chat is drawn on.
    private static var backgroundSummary: String {
        switch ChatBackground.current {
        case .none: String(localized: "None")
        case let .paper(paper): paper.title
        case .image: String(localized: "Your Own Image")
        }
    }

    private func push(_ page: UIViewController) {
        navigationController?.pushViewController(page, animated: true)
    }

    /// A bundle settles its language when it starts, so the choice is kept for
    /// the next launch: say so, and offer to leave now to see it.
    private func offerRestart() {
        let alert = UIAlertController(
            title: String(localized: "Language"),
            message: String(localized: "The interface changes the next time Luros starts."),
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Later"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Quit"), style: .destructive) { _ in
            QuietExit.run()
        })
        // the page that took the tap is on top of the same stack; presenting
        // from it would be presenting from a view that is not on screen
        (navigationController ?? self).present(alert, animated: true)
    }
}

/// A handful of answers with the one in use ticked. The page stays open after
/// a tap, as Permission Mode does, so the reader sees what they picked before
/// going back.
final class SettingChoiceController: TableController {
    private enum Section: Hashable { case options }

    private struct Row: Equatable {
        let index: Int
        let title: String
        let selected: Bool
    }

    private let titles: [String]
    private let choose: (Int) -> Void
    private var selected: Int

    private lazy var dataSource = TableDataSource<Section, Int, Row>(
        tableView: tableView,
        identifier: { $0.index },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    init(title: String, options: [String], selected: Int, choose: @escaping (Int) -> Void) {
        titles = options
        self.selected = selected
        self.choose = choose
        super.init(style: .insetGrouped)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(title:options:selected:choose:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        updateRows()
    }

    private func updateRows() {
        dataSource.update([(.options, titles.enumerated().map { index, title in
            Row(index: index, title: title, selected: index == selected)
        })], reconfigure: true)
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "setting-choice")
            ?? UITableViewCell(style: .default, reuseIdentifier: "setting-choice")
        var content = cell.defaultContentConfiguration()
        content.text = row.title
        cell.contentConfiguration = content
        cell.accessoryType = row.selected ? .checkmark : .none
        cell.accessibilityTraits = row.selected ? [.button, .selected] : [.button]
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath), row.index != selected else { return }
        selected = row.index
        choose(row.index)
        updateRows()
    }
}
