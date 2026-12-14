import SnapKit
import Then
import UIKit

/// The sidebar, laid out as aimini's drawer is: three pages side by side —
/// Workspaces, Sessions, Files — above one group at the foot that opens
/// Settings.
///
/// It owns what all three read: the projects in `Projects/`, the one open,
/// and the conversations' runtime. A page is a child controller that reads
/// nothing else, so one can be rebuilt without the other two noticing.
final class SidebarController: UIViewController {
    /// The pages, in the order the tabs show them: the workspace first, then
    /// the conversations it holds, then its files.
    enum Page: Int, CaseIterable {
        case workspaces
        case sessions
        case files

        var title: String.LocalizationValue {
            switch self {
            case .workspaces: "Workspaces"
            case .sessions: "Sessions"
            case .files: "Files"
            }
        }
    }

    /// The conversation to show, as it is picked, made or deleted: nil when
    /// none is left picked. `picked` when the reader chose it, by its row or
    /// New Chat, which puts a drawer away; a conversation that follows a
    /// workspace switch, a deletion or the launch changes behind it.
    var onSelect: ((ChatSummary?, _ picked: Bool) -> Void)?
    var onProjectsLoaded: (() -> Void)?
    /// A message to send in the conversation just picked, as if typed.
    var onSendPrompt: ((String) -> Void)?
    /// Settings as a page of its own, pushed where the app's pages are.
    var onOpenSettings: (() -> Void)?
    private(set) var hasLoadedProjects = false

    var runtime: ChatRuntime! {
        didSet { sessions.runtime = runtime }
    }

    private let workspacesPage = SidebarWorkspacesController()
    private let sessions = SidebarSessionsController()
    private let filesPage = SidebarFilesController()

    /// The page on screen. Sessions first: the launch opens a conversation,
    /// and the reader is looking at it.
    private var page: Page = .sessions {
        didSet {
            guard page != oldValue else { return }
            applyPage()
        }
    }

    /// The projects in `Projects/`, once the host lists them; none until then.
    private var projects: [ProjectSummary] = []
    private let projectMonitor = ProjectCatalogMonitor()

    /// The open workspace. Nil is General Chat, the conversations no project
    /// holds — aimini has no such workspace, Luros keeps them reachable.
    private var project: ProjectSummary? {
        didSet {
            UserDefaults.standard.set(project?.name, forKey: "chat.selectedProject")
            guard oldValue?.name != project?.name else {
                workspacesPage.update(projects: projects, current: project, chats: runtime?.summaries ?? [])
                filesPage.update(project: project)
                return
            }
            sessions.switchProject(to: project?.name)
            workspacesPage.update(projects: projects, current: project, chats: runtime?.summaries ?? [])
            filesPage.update(project: project)
        }
    }

    /// The picked conversation, kept here because the sessions page rebuilds
    /// its list and would otherwise forget what the reader left on.
    private var selectedID: UUID?

    private var nativeTabs: UISegmentedControl?
    private var glassTabs: LiquidGlassSegmentedControl?

    private lazy var tabs: UIView = {
        let host = UIView()
        let control = UISegmentedControl(items: Page.allCases.map { String(localized: $0.title) })
        control.selectedSegmentIndex = Page.sessions.rawValue
        // The picked page is a pane of the drawer's glass, not a white pill
        // laid on it: a faint tint of the text's own colour, so the wallpaper
        // behind the sidebar reads through the selection as well.
        control.selectedSegmentTintColor = UIColor.label.withAlphaComponent(0.14)
        control.addAction(
            UIAction { [weak self, weak control] _ in
                guard let self, let control else { return }
                page = Page(rawValue: control.selectedSegmentIndex) ?? .sessions
            },
            for: .valueChanged,
        )
        host.addSubview(control)
        control.snp.makeConstraints { $0.edges.equalToSuperview() }
        nativeTabs = control

        if #unavailable(iOS 26) {
            let segmented = LiquidGlassSegmentedControl(titles: Page.allCases.map { String(localized: $0.title) })
            segmented.backdropSourceView = backdropStage
            segmented.backdropCaptureMethod = .drawHierarchy
            segmented.select(Page.sessions.rawValue, animated: false)
            segmented.onSelect = { [weak self] index in
                self?.page = Page(rawValue: index) ?? .sessions
            }
            host.addSubview(segmented)
            segmented.snp.makeConstraints { $0.edges.equalToSuperview() }
            glassTabs = segmented
        }
        return host
    }()

    /// Where a page is put; the other two stay loaded behind it, keeping
    /// their scroll position and what is expanded.
    private let content = UIView()
    /// Hosts both the chat paper/picture and the sidebar's blurred glass layer so
    /// sidebar buttons, tabs, search fields, and footer cards refract the blurred
    /// sidebar surface instead of the raw unblurred wallpaper.
    private let backdropStage = UIView()
    /// The paper or picture the conversation is written on, drawn here too:
    /// the drawer comes out from under the page, so what is behind this
    /// column is the empty ground the page left, not the page's own sheet.
    /// The glass above it is thin, so the sheet reads through as it does on
    /// the page rather than as a pale plate.
    private let background = ChatBackgroundView()

    private lazy var pluginsRow = SidebarFooterRow(
        symbol: "cube.transparent",
        title: String(localized: "Plugins"),
    ) { [weak self] in
        self?.openSidebarPlugins()
    }

    private lazy var settingsRow = SidebarFooterRow(
        symbol: "gearshape",
        title: String(localized: "Settings"),
    ) { [weak self] in
        guard let self else { return }
        onOpenSettings?()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The sidebar is a material, not a panel: the sheet behind it stays
        // legible through the glass, as the system's own sidebars do.
        view.backgroundColor = .clear
        backdropStage.backgroundColor = .panelBackground
        backdropStage.isUserInteractionEnabled = false
        backdropStage.frame = view.bounds
        backdropStage.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropStage)

        background.frame = backdropStage.bounds
        background.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdropStage.addSubview(background)
        reloadBackground()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reloadBackground),
            name: ChatBackground.changed,
            object: nil,
        )
        let glass = GlassSurfaceView(material: .systemThinMaterial)
        backdropStage.addSubview(glass)
        glass.snp.makeConstraints { x in x.edges.equalToSuperview() }

        pluginsRow.backdropSourceView = backdropStage
        pluginsRow.backdropCaptureMethod = .drawHierarchy
        settingsRow.backdropSourceView = backdropStage
        settingsRow.backdropCaptureMethod = .drawHierarchy
        sessions.setBackdropSourceView(backdropStage)
        filesPage.setBackdropSourceView(backdropStage)
        workspacesPage.setBackdropSourceView(backdropStage)

        addChild(workspacesPage)
        addChild(sessions)
        addChild(filesPage)
        for page in [workspacesPage as UIViewController, sessions, filesPage] {
            content.addSubview(page.view)
            page.view.snp.makeConstraints { x in x.edges.equalToSuperview() }
            page.didMove(toParent: self)
        }

        view.addSubview(tabs)
        view.addSubview(content)
        view.addSubview(pluginsRow)
        view.addSubview(settingsRow)

        tabs.snp.makeConstraints { x in
            x.top.equalTo(view.safeAreaLayoutGuide).offset(10)
            x.leading.trailing.equalTo(view).inset(16)
            x.height.equalTo(42)
        }
        settingsRow.snp.makeConstraints { x in
            x.leading.trailing.equalTo(view).inset(16)
            x.bottom.equalTo(view.safeAreaLayoutGuide).inset(10)
        }
        pluginsRow.snp.makeConstraints { x in
            x.leading.trailing.equalTo(view).inset(16)
            x.bottom.equalTo(settingsRow.snp.top).offset(-8)
        }
        content.snp.makeConstraints { x in
            x.top.equalTo(tabs.snp.bottom).offset(12)
            x.leading.trailing.equalTo(view)
            x.bottom.equalTo(pluginsRow.snp.top).offset(-10)
        }

        workspacesPage.onPick = { [weak self] summary in
            guard let self else { return }
            switchWorkspace(to: summary)
            // aimini goes back to the conversations once a workspace is
            // picked: the files and the list are about to change under the
            // reader, and the conversations are what they came for.
            page = .sessions
        }
        workspacesPage.onCreate = { [weak self] in self?.openNewProject() }
        workspacesPage.onRename = { [weak self] summary in
            guard let self else { return }
            ProjectActions.rename(summary.name, from: self)
        }
        workspacesPage.onDelete = { [weak self] summary in
            self?.confirmDeleteWorkspace(summary)
        }

        sessions.onSelect = { [weak self] summary, picked in
            guard let self else { return }
            selectedID = summary?.id
            onSelect?(summary, picked)
        }
        sessions.onSendPrompt = { [weak self] text in self?.onSendPrompt?(text) }

        filesPage.onPresent = { [weak self] page in
            guard let self else { return }
            presentPageAsFormSheet(page, openedAt: nil)
        }

        projectMonitor.start()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(projectsChanged),
            name: .lurosProjectsChanged,
            object: nil,
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(liquidGlassAppearanceChanged),
            name: LiquidGlassAppearance.changed,
            object: nil,
        )
        updateTabsMode()
        applyPage()
        Task { await refreshProjects() }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // The pages carry their own headers; a bar above them would repeat
        // the workspace's name the workspaces page already shows.
        navigationController?.setNavigationBarHidden(true, animated: animated)
        // The navigation controller's own ground would be a second, opaque
        // layer over the glass at the edges.
        navigationController?.view.backgroundColor = .clear
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        invalidateBackdrop()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            invalidateBackdrop()
            if #unavailable(iOS 26) {
                LiquidGlassBackdropCache.shared.scheduleAppearanceRefresh()
            }
        }
    }

    @objc private dynamic func liquidGlassAppearanceChanged() {
        updateTabsMode()
        invalidateBackdrop()
    }

    private func updateTabsMode() {
        if #available(iOS 26, *) {
            nativeTabs?.isHidden = false
            glassTabs?.isHidden = true
            return
        }
        let useGlass = LiquidGlassAppearance.isEnabled
        glassTabs?.isHidden = !useGlass
        nativeTabs?.isHidden = useGlass
        if useGlass {
            glassTabs?.select(page.rawValue, animated: false)
        } else {
            nativeTabs?.selectedSegmentIndex = page.rawValue
        }
    }

    func invalidateBackdrop() {
        if #available(iOS 26, *) { return }
        guard LiquidGlassAppearance.isEnabled else { return }
        LiquidGlass.invalidateBackdrop(for: backdropStage)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            LiquidGlass.invalidateBackdrop(for: self.backdropStage)
        }
    }

    /// Shows the page. A file list and a conversation list both go stale
    /// behind the reader's back, so the one arriving reads its source again.
    @objc private func reloadBackground() {
        background.opacity = ChatBackground.opacity
        background.background = ChatBackground.current
        invalidateBackdrop()
    }

    private func applyPage() {
        nativeTabs?.selectedSegmentIndex = page.rawValue
        glassTabs?.select(page.rawValue, animated: true)
        let shown: UIViewController = switch page {
        case .workspaces: workspacesPage
        case .sessions: sessions
        case .files: filesPage
        }
        for child in [workspacesPage as UIViewController, sessions, filesPage] {
            child.view.isHidden = child !== shown
        }
        if page == .files { filesPage.reload() }
        if page == .workspaces {
            workspacesPage.update(projects: projects, current: project, chats: runtime?.summaries ?? [])
        }
    }

    // MARK: - What the root asks for

    /// Shows `summary`'s workspace with that conversation picked, and nothing
    /// else: the page belongs to the root, whose `open(_:picked:)` calls this
    /// and then puts the same conversation on it. Nothing else calls this,
    /// so a highlight never moves without a page and a page never without a
    /// highlight (`Scripts/check-chat-pairing.py`).
    ///
    /// One already picked, in the workspace already open, leaves its row
    /// alone — the reader's search stays, and the row is not rebuilt and
    /// scrolled under the tap that picked it — but the conversations are still
    /// the page, since that is where the page went.
    func highlight(_ summary: ChatSummary) {
        page = .sessions
        guard selectedID != summary.id || project?.name != summary.projectName else { return }
        if project?.name != summary.projectName {
            project = summary.projectName.map { name in
                projects.first { $0.name == name } ?? ProjectSummary(name: name, kind: .workspace)
            }
        }
        selectedID = summary.id
        sessions.select(summary)
    }

    /// The conversation the sidebar highlights, which `open(_:picked:)` keeps
    /// the same as the one on the page: nil when none is picked or the picked
    /// one has gone from the runtime.
    var selectedChat: ChatSummary? {
        selectedID.flatMap { runtime.summary($0) }
    }

    /// The conversation the sidebar had is gone from the runtime — deleted
    /// here, or taken with its project's folder while the page showed it: the
    /// highlight, and with it the page (`open(_:picked:)` through `onSelect`),
    /// leaves for the newest one the workspace still has, and for none when
    /// it has none. A delete does not put a row back into the list it was just
    /// taken out of, so no empty conversation is made here.
    func recovered(from id: UUID) {
        guard selectedID == id else { return }
        let next = SidebarOrder.newest(sessions.summaries.filter { $0.id != id })
        selectedID = next?.id
        if let next { sessions.select(next) }
        onSelect?(next, false)
    }

    func refresh() {
        sessions.refresh()
        workspacesPage.update(projects: projects, current: project, chats: runtime?.summaries ?? [])
        if page == .files { filesPage.reload() }
    }

    /// An empty conversation at the top of today, picked and shown: the
    /// workspace's untouched one if it has one, so empty rows never pile up.
    func startNewChat(picked: Bool = true) {
        let chat = runtime.newChat(project: project?.name, preferring: selectedID)
        selectedID = chat.id
        sessions.refresh()
        sessions.select(chat)
        page = .sessions
        onSelect?(chat, picked)
    }

    func delete(_ id: UUID, from origin: ChatDeletion.Origin, presenter: UIViewController? = nil) {
        sessions.delete(id, from: origin, presenter: presenter ?? self) { [weak self] in
            self?.recovered(from: id)
        }
    }

    /// Opens a workspace just made on a new conversation, which sends
    /// `firstPrompt` when there is one.
    func openCreatedProject(_ project: ProjectSummary, firstPrompt: String? = nil) {
        projects.removeAll { $0.name == project.name }
        projects.append(project)
        self.project = project
        startNewChat()
        if let firstPrompt { onSendPrompt?(firstPrompt) }
    }

    // MARK: - The workspaces

    private func switchWorkspace(to summary: ProjectSummary?) {
        guard summary?.name != project?.name else { return }
        project = summary
        // The workspace is opened on its most recent conversation, as the
        // menu that used to switch them did.
        let newest = SidebarOrder.newest(sessions.summaries)
        selectedID = newest?.id
        if let newest { sessions.select(newest) }
        onSelect?(newest, false)
    }

    @objc private func projectsChanged() {
        Task { await refreshProjects() }
    }

    private func openSidebarPlugins() {
        let sidebarPanels = PluginStore.shared.installedPlugins().filter { record in
            record.enabled && record.manifest.ui != nil && (record.manifest.ui?.showsInSidebar == true)
        }
        let dynamicItems = PluginUISlotManager.shared.snapshot.sidebarItems
        if sidebarPanels.isEmpty && dynamicItems.isEmpty {
            presentPageAsFormSheet(PluginsController())
            return
        }
        let sheet = UIAlertController(
            title: String(localized: "Plugins"),
            message: nil,
            preferredStyle: .actionSheet
        )
        for record in sidebarPanels {
            sheet.addAction(UIAlertAction(title: record.manifest.localizedName(), style: .default) { [weak self] _ in
                guard let self else { return }
                PluginWebPanelController.present(record: record, from: self) { prompt in
                    NotificationCenter.default.post(name: .lurosOpenCreatorPrompt, object: prompt)
                }
            })
        }
        for item in dynamicItems {
            let label = (item.subtitle?.isEmpty == false) ? "\(item.title) — \(item.subtitle!)" : item.title
            sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                Task { @MainActor in
                    await PluginUISlotManager.shared.performSlotAction(
                        pluginID: item.pluginID,
                        surface: "sidebar",
                        targetID: item.itemID,
                        from: self
                    )
                }
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Manage Plugins"), style: .default) { [weak self] _ in
            self?.presentPageAsFormSheet(PluginsController())
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        sheet.popoverPresentationController?.sourceView = pluginsRow
        present(sheet, animated: true)
    }

    private func refreshProjects() async {
        do {
            projects = try await ProjectSummary.load()
            // A project whose folder went takes its conversations, and the
            // sidebar leaves it for General Chat, as Delete in All Projects
            // does.
            let deleted = await runtime.forgetDeletedProjects()
            CustomInstructionsUpkeep.removeGoneProjects()
            if let name = project?.name, deleted.contains(name) {
                switchWorkspace(to: nil)
            } else if let name = project?.name, let resolved = projects.first(where: { $0.name == name }),
                      resolved != project
            {
                project = resolved
            } else if let name = UserDefaults.standard.string(forKey: "chat.selectedProject"),
                      let saved = projects.first(where: { $0.name == name }), project == nil
            {
                project = saved
            }
            workspacesPage.update(projects: projects, current: project, chats: runtime?.summaries ?? [])
            filesPage.update(project: project)
            if !hasLoadedProjects {
                hasLoadedProjects = true
                onProjectsLoaded?()
            }
        } catch { presentNotice(title: "Projects Unavailable", message: error.readableMessage) }
    }

    private func openNewProject() {
        let page = NewProjectController()
        page.onCreate = { [weak self] project, firstPrompt in
            self?.openCreatedProject(project, firstPrompt: firstPrompt)
        }
        presentPageAsFormSheet(page)
    }

    private func confirmDeleteWorkspace(_ summary: ProjectSummary) {
        presentConfirmation(
            title: "Delete Workspace?",
            message: "“\(summary.displayTitle)” and every conversation in it will be deleted. This cannot be undone.",
            confirmTitle: "Delete",
            destructive: true,
        ) { [weak self] in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await runtime.deleteProject(summary.name)
                    projects.removeAll { $0.name == summary.name }
                    if project?.name == summary.name { switchWorkspace(to: nil) }
                    workspacesPage.update(projects: projects, current: project, chats: runtime?.summaries ?? [])
                    NotificationCenter.default.post(name: .lurosProjectsChanged, object: nil)
                } catch {
                    presentNotice(title: "Unable to Delete Workspace", message: error.readableMessage)
                }
            }
        }
    }
}
