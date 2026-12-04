import LurosCore
import LurosProtocol
import Then
import UIKit
import UniformTypeIdentifiers

extension Notification.Name {
    static let lurosPluginsDidChange = Notification.Name("com.fluoxetine.luros.plugins.ui-changed")
    static let lurosOpenCreatorPrompt = Notification.Name("com.fluoxetine.luros.plugins.open-creator-prompt")
}

/// Settings ▸ Agent ▸ Plugins: manages installed full-stack JS plugins, live host
/// runtime status, ZIP import, custom catalog sources, and the official LurosPlugins store.
final class PluginsController: TableController, UIDocumentPickerDelegate {
    private enum Section: Hashable {
        case runtime
        case installed
        case store
    }

    private enum RowID: Hashable {
        case status
        case reloadAll
        case installedEmpty
        case installed(String)
        case storeLoading
        case storeEmpty
        case storeError
        case storeEntry(String)
    }

    private enum Row: Equatable {
        case status(PluginHostMode)
        case reloadAll
        case installedEmpty
        case installed(PluginSummary)
        case storeLoading
        case storeEmpty
        case storeError(String)
        case storeEntry(CatalogItem, installedVersion: String?, isInstalling: Bool)

        var id: RowID {
            switch self {
            case .status: .status
            case .reloadAll: .reloadAll
            case .installedEmpty: .installedEmpty
            case let .installed(summary): .installed(summary.manifest.id)
            case .storeLoading: .storeLoading
            case .storeEmpty: .storeEmpty
            case .storeError: .storeError
            case let .storeEntry(item, _, _): .storeEntry(item.entry.id)
            }
        }
    }

    private struct CatalogItem: Equatable {
        var entry: PluginCatalogEntry
        var sourceURL: String
    }

    private var hostMode: PluginHostMode = .idle
    private var summaries: [PluginSummary] = []
    private var catalogItems: [CatalogItem] = []
    private var catalogLoading = false
    private var catalogError: String?
    private var installingIDs: Set<String> = []
    private var hostLoader: Task<Void, Never>?

    private lazy var dataSource = TableDataSource<Section, RowID, Row>(
        tableView: tableView,
        identifier: \.id,
    ) { [weak self] table, _, row in
        self?.cell(in: table, for: row)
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
        title = String(localized: "Plugins")
        navigationItem.backButtonDisplayMode = .minimal

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: buildBarMenu()
        ).then {
            $0.accessibilityLabel = String(localized: "Plugin Actions")
        }

        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(pullToRefresh), for: .valueChanged)
        tableView.refreshControl = refresh
        dataSource.headerTitle = { section in
            switch section {
            case .runtime: String(localized: "Plugin Host")
            case .installed: String(localized: "Installed Plugins")
            case .store: String(localized: "Plugin Store")
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .runtime:
                String(localized: "Plugins run in an isolated mobile JavaScriptCore host with full tool, hook, UI panel, and desktop pet integration.")
            case .installed: nil
            case .store:
                String(localized: "Community plugins are synced from your configured plugin catalog sources.")
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalChange),
            name: .lurosPluginsDidChange,
            object: nil
        )

        refreshCatalog()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        dataSource.beginLoad()
        reloadState(fetchStore: false)
    }

    private func buildBarMenu() -> UIMenu {
        UIMenu(children: [
            UIAction(
                title: String(localized: "Create Plugin with Agent"),
                image: UIImage(systemName: "sparkles")
            ) { [weak self] _ in
                self?.createWithAgent()
            },
            UIAction(
                title: String(localized: "Import Plugin ZIP"),
                image: UIImage(systemName: "square.and.arrow.down")
            ) { [weak self] _ in
                self?.importZip()
            },
            UIAction(
                title: String(localized: "Plugin Sources"),
                image: UIImage(systemName: "globe")
            ) { [weak self] _ in
                self?.openSources()
            },
            UIAction(
                title: String(localized: "View Runtime Logs"),
                image: UIImage(systemName: "doc.text.magnifyingglass")
            ) { [weak self] _ in
                self?.openAllLogs()
            },
            UIAction(
                title: String(localized: "Refresh Store"),
                image: UIImage(systemName: "arrow.clockwise")
            ) { [weak self] _ in
                self?.reloadState(fetchStore: true)
            },
        ])
    }

    @objc private func pullToRefresh() {
        reloadState(fetchStore: true)
    }

    @objc private func handleExternalChange() {
        reloadState(fetchStore: false)
    }

    @objc(luros_reloadPluginState:) private dynamic func reloadState(fetchStore: Bool) {
        if fetchStore {
            refreshCatalog()
        }

        hostLoader?.cancel()
        hostLoader = Task { [weak self] in
            let host = PluginHostClient.shared
            let list = await host.listSummaries()
            guard !Task.isCancelled else { return }
            let mode = await host.currentMode()
            guard let self, !Task.isCancelled else { return }
            self.hostMode = mode
            self.summaries = list
            self.updateRows()
            if !self.catalogLoading {
                self.tableView.refreshControl?.endRefreshing()
            }
        }
    }

    @objc(luros_refreshPluginCatalog) private dynamic func refreshCatalog() {
        guard !catalogLoading else { return }
        catalogLoading = true
        catalogError = nil
        // Fill the visible list even while the plugin host and catalogs are loading.
        updateRows()
        Task { [weak self] in await self?.fetchAllCatalogs() }
    }

    private func fetchAllCatalogs() async {
        let sources = PluginStore.shared.readState().sources.items
        var loaded: [CatalogItem] = []
        var firstError: String?
        var seenIDs = Set<String>()

        for source in sources {
            do {
                let entries = try await PluginStore.shared.fetchCatalog(from: source)
                for entry in entries where !seenIDs.contains(entry.id) {
                    seenIDs.insert(entry.id)
                    loaded.append(CatalogItem(entry: entry, sourceURL: source.url))
                }
            } catch {
                if firstError == nil {
                    firstError = error.localizedDescription
                }
            }
        }

        catalogLoading = false
        catalogItems = loaded
        catalogError = loaded.isEmpty ? firstError : nil
        tableView.refreshControl?.endRefreshing()
        updateRows()
    }

    // MARK: - Actions

    private func createWithAgent() {
        let prompt = String(localized: "Please help me create a new Luros JS plugin using the luros-create-plugin skill. Ask me what capability I want it to add, then write manifest.json, backend.js, and optional ui/index.html, enable it, reload it, and verify its logs.")
        NotificationCenter.default.post(name: .lurosOpenCreatorPrompt, object: prompt)
    }

    private func importZip() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip], asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = false
        present(picker, animated: true)
    }

    func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let data = try Data(contentsOf: url)
                let manifest = try PluginStore.shared.installFromZip(data: data, enable: true)
                _ = try? await PluginHostClient.shared.reload(pluginID: manifest.id)
                await MainActor.run {
                    NotificationCenter.default.post(name: .lurosPluginsDidChange, object: nil)
                    self.reloadState(fetchStore: false)
                    self.presentNotice(
                        title: "Plugin Installed",
                        message: String(localized: "\(manifest.localizedName()) v\(manifest.version) is ready.")
                    )
                }
            } catch {
                await MainActor.run {
                    self.presentNotice(
                        title: "Import Failed",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    private func openSources() {
        let page = PluginSourcesController { [weak self] in
            self?.reloadState(fetchStore: true)
        }
        navigationController?.pushViewController(page, animated: true)
    }

    private func openAllLogs() {
        let page = PluginLogsController(pluginID: nil, pluginTitle: String(localized: "All Plugins"))
        navigationController?.pushViewController(page, animated: true)
    }

    private func togglePlugin(id: String, enabled: Bool) {
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await PluginHostClient.shared.setEnabled(enabled, pluginID: id)
                await MainActor.run {
                    NotificationCenter.default.post(name: .lurosPluginsDidChange, object: nil)
                    self.reloadState(fetchStore: false)
                }
            } catch {
                await MainActor.run {
                    self.presentNotice(title: "Plugin Error", message: error.localizedDescription)
                    self.reloadState(fetchStore: false)
                }
            }
        }
    }

    private func installCatalogItem(_ item: CatalogItem) {
        guard !installingIDs.contains(item.entry.id) else { return }
        installingIDs.insert(item.entry.id)
        updateRows()

        Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await PluginStore.shared.installFromCatalog(item.entry, sourceURL: item.sourceURL)
                _ = try? await PluginHostClient.shared.reload(pluginID: manifest.id)
                await MainActor.run {
                    self.installingIDs.remove(item.entry.id)
                    self.updateRows()
                    NotificationCenter.default.post(name: .lurosPluginsDidChange, object: nil)
                    self.reloadState(fetchStore: false)
                }
            } catch {
                await MainActor.run {
                    self.installingIDs.remove(item.entry.id)
                    self.updateRows()
                    self.presentNotice(
                        title: "Installation Failed",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    // MARK: - Plugin List

    @objc(luros_updatePluginRows) private dynamic func updateRows() {
        var seenIDs: Set<String> = []
        let installed = summaries
            .filter { seenIDs.insert($0.manifest.id).inserted }
            .map(Row.installed)

        let store: [Row]
        if !catalogItems.isEmpty {
            let installedVersions = Dictionary(
                summaries.map { ($0.manifest.id, $0.manifest.version) },
                uniquingKeysWith: { first, _ in first }
            )
            store = catalogItems.map { item in
                .storeEntry(
                    item,
                    installedVersion: installedVersions[item.entry.id],
                    isInstalling: installingIDs.contains(item.entry.id)
                )
            }
        } else if catalogLoading {
            store = [.storeLoading]
        } else if let catalogError {
            store = [.storeError(catalogError)]
        } else {
            store = [.storeEmpty]
        }

        dataSource.update([
            (.runtime, [.status(hostMode), .reloadAll]),
            (.installed, installed.isEmpty ? [.installedEmpty] : installed),
            (.store, store),
        ])
    }

    private func cell(in tableView: UITableView, for row: Row) -> UITableViewCell {
        switch row {
        case let .status(mode):
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var config = UIListContentConfiguration.valueCell()
            config.text = String(localized: "Host Status")
            config.secondaryText = switch mode {
            case .standaloneDaemon: String(localized: "Standalone Mobile Host")
            case .inProcessFallback: String(localized: "In-App Fallback")
            case .idle: String(localized: "Idle")
            }
            cell.contentConfiguration = config
            cell.selectionStyle = .none
            return cell

        case .reloadAll:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var config = UIListContentConfiguration.cell()
            config.text = String(localized: "Reload All Plugins")
            config.image = UIImage(systemName: "arrow.clockwise")
            config.textProperties.color = .tintColor
            cell.contentConfiguration = config
            return cell

        case .installedEmpty:
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            var config = UIListContentConfiguration.subtitleCell()
            config.text = String(localized: "No Plugins Installed")
            config.secondaryText = String(localized: "Install from the Plugin Store below, import a ZIP, or ask the Agent to build one.")
            config.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = config
            cell.selectionStyle = .none
            return cell

        case let .installed(summary):
            let cell = tableView.dequeueReusableCell(withIdentifier: "installed")
                ?? UITableViewCell(style: .subtitle, reuseIdentifier: "installed")
            var config = UIListContentConfiguration.subtitleCell()
            config.text = summary.manifest.localizedName()
            let statusLabel: String = switch summary.state {
            case .running: String(localized: "Running")
            case .disabled: String(localized: "Disabled")
            case .error: String(localized: "Error")
            case .stopped: String(localized: "Stopped")
            }
            let desc = summary.manifest.localizedDescription()
            config.secondaryText = desc.isEmpty
                ? "v\(summary.manifest.version) · \(statusLabel)"
                : "v\(summary.manifest.version) · \(statusLabel) — \(desc)"
            config.secondaryTextProperties.color = summary.state == .error ? .systemRed : .secondaryLabel
            config.secondaryTextProperties.numberOfLines = 2
            config.image = UIImage(systemName: "puzzlepiece.extension")
            cell.contentConfiguration = config

            let toggle = UISwitch()
            toggle.isOn = summary.enabled
            toggle.accessibilityLabel = String(localized: "Enable \(summary.manifest.localizedName())")
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                self.togglePlugin(id: summary.manifest.id, enabled: toggle.isOn)
            }, for: .valueChanged)
            cell.accessoryView = toggle
            cell.selectionStyle = .default
            return cell

        case .storeLoading:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var config = UIListContentConfiguration.cell()
            config.text = String(localized: "Loading Plugin Store…")
            config.textProperties.color = .secondaryLabel
            cell.contentConfiguration = config
            cell.selectionStyle = .none
            return cell

        case .storeEmpty:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var config = UIListContentConfiguration.cell()
            config.text = String(localized: "No Store Plugins Found")
            config.textProperties.color = .secondaryLabel
            cell.contentConfiguration = config
            cell.selectionStyle = .none
            return cell

        case let .storeError(error):
            let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
            var config = UIListContentConfiguration.subtitleCell()
            config.text = String(localized: "Store Unavailable")
            config.secondaryText = error
            config.secondaryTextProperties.color = .secondaryLabel
            cell.contentConfiguration = config
            cell.selectionStyle = .default
            return cell

        case let .storeEntry(item, installedVersion, isInstalling):
            let cell = tableView.dequeueReusableCell(withIdentifier: "store")
                ?? UITableViewCell(style: .subtitle, reuseIdentifier: "store")
            var config = UIListContentConfiguration.subtitleCell()
            config.text = item.entry.localizedName()
            let desc = item.entry.localizedDescription()
            let authorPart = item.entry.author.map { " · \($0)" } ?? ""
            config.secondaryText = desc.isEmpty
                ? "v\(item.entry.version)\(authorPart)"
                : "v\(item.entry.version)\(authorPart) — \(desc)"
            config.secondaryTextProperties.color = .secondaryLabel
            config.secondaryTextProperties.numberOfLines = 2
            config.image = UIImage(systemName: "arrow.down.circle")
            cell.contentConfiguration = config

            if isInstalling {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            } else {
                let badge = UILabel()
                badge.font = .preferredFont(forTextStyle: .footnote)
                if installedVersion == item.entry.version {
                    badge.text = String(localized: "Installed")
                    badge.textColor = .secondaryLabel
                } else {
                    badge.text = installedVersion == nil ? String(localized: "Install") : String(localized: "Update")
                    badge.textColor = .tintColor
                }
                badge.sizeToFit()
                cell.accessoryView = badge
            }
            cell.accessoryType = .none
            cell.selectionStyle = .default
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath) else { return }
        switch row {
        case .reloadAll:
            Task { [weak self] in
                _ = await PluginHostClient.shared.reloadAll()
                self?.reloadState(fetchStore: false)
            }

        case let .installed(summary):
            let detail = PluginDetailController(summary: summary) { [weak self] in
                self?.reloadState(fetchStore: false)
            }
            navigationController?.pushViewController(detail, animated: true)

        case .storeError:
            reloadState(fetchStore: true)

        case let .storeEntry(item, _, _):
            installCatalogItem(item)

        default:
            break
        }
    }
}

/// Detail, declarative settings editor, hot reload, export, and uninstall page for one plugin.
final class PluginDetailController: TableController {
    private var summary: PluginSummary
    private var configValues: [String: JSONValue] = [:]
    private let onChanged: () -> Void

    private enum Section {
        case overview
        case settings
        case actions
    }

    init(summary: PluginSummary, onChanged: @escaping () -> Void) {
        self.summary = summary
        self.onChanged = onChanged
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = summary.manifest.localizedName()
        navigationItem.backButtonDisplayMode = .minimal
        loadCurrentConfig()
    }

    private func loadCurrentConfig() {
        configValues = PluginStore.shared.pluginRecord(id: summary.manifest.id)?.config ?? [:]
        tableView.reloadData()
    }

    private var settingsDescriptors: [PluginSettingDescriptor] {
        summary.manifest.settings ?? []
    }

    private var sections: [Section] {
        settingsDescriptors.isEmpty ? [.overview, .actions] : [.overview, .settings, .actions]
    }

    override func numberOfSections(in _: UITableView) -> Int {
        sections.count
    }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .overview: summary.lastError == nil ? 4 : 5
        case .settings: settingsDescriptors.count
        case .actions: summary.hasUI ? 5 : 4
        }
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .overview: String(localized: "Information")
        case .settings: String(localized: "Configuration")
        case .actions: String(localized: "Actions")
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch sections[indexPath.section] {
        case .overview:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var config = UIListContentConfiguration.valueCell()
            cell.selectionStyle = .none
            switch indexPath.row {
            case 0:
                config.text = String(localized: "Identifier")
                config.secondaryText = summary.manifest.id
            case 1:
                config.text = String(localized: "Version")
                config.secondaryText = summary.manifest.version
            case 2:
                config.text = String(localized: "Tools")
                config.secondaryText = summary.toolNames.isEmpty ? String(localized: "None") : summary.toolNames.joined(separator: ", ")
            case 3:
                config.text = String(localized: "Hooks")
                config.secondaryText = summary.hookNames.isEmpty ? String(localized: "None") : summary.hookNames.joined(separator: ", ")
            default:
                config.text = String(localized: "Last Error")
                config.secondaryText = summary.lastError
                config.secondaryTextProperties.color = .systemRed
            }
            cell.contentConfiguration = config
            return cell

        case .settings:
            let desc = settingsDescriptors[indexPath.row]
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            let title = PluginManifest.resolveLocalized(desc.localizedTitles, fallback: desc.title)
            let current = configValues[desc.key] ?? desc.defaultValue
            if desc.type == .boolean {
                var config = UIListContentConfiguration.cell()
                config.text = title
                cell.contentConfiguration = config
                let toggle = UISwitch()
                toggle.isOn = current?.boolValue ?? false
                toggle.accessibilityLabel = title
                toggle.addAction(UIAction { [weak self, weak toggle] _ in
                    guard let self, let toggle else { return }
                    self.saveConfigValue(.bool(toggle.isOn), for: desc.key)
                }, for: .valueChanged)
                cell.accessoryView = toggle
                cell.selectionStyle = .none
            } else {
                var config = UIListContentConfiguration.valueCell()
                config.text = title
                config.secondaryText = Self.displayValue(current)
                cell.contentConfiguration = config
                cell.accessoryType = .disclosureIndicator
            }
            return cell

        case .actions:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var config = UIListContentConfiguration.cell()
            let row = summary.hasUI ? indexPath.row : indexPath.row + 1
            switch row {
            case 0:
                config.text = String(localized: "Open Plugin Panel")
                config.image = UIImage(systemName: "rectangle.on.rectangle")
                config.textProperties.color = .tintColor
            case 1:
                config.text = String(localized: "Hot Reload Plugin")
                config.image = UIImage(systemName: "arrow.clockwise")
                config.textProperties.color = .tintColor
            case 2:
                config.text = String(localized: "View Plugin Logs")
                config.image = UIImage(systemName: "doc.text.magnifyingglass")
            case 3:
                config.text = String(localized: "Export Plugin ZIP")
                config.image = UIImage(systemName: "square.and.arrow.up")
            default:
                config.text = String(localized: "Uninstall Plugin")
                config.image = UIImage(systemName: "trash")
                config.textProperties.color = .systemRed
                config.imageProperties.tintColor = .systemRed
            }
            cell.contentConfiguration = config
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section] {
        case .overview:
            break

        case .settings:
            let desc = settingsDescriptors[indexPath.row]
            guard desc.type != .boolean else { return }
            editSetting(desc)

        case .actions:
            let row = summary.hasUI ? indexPath.row : indexPath.row + 1
            switch row {
            case 0:
                if let record = PluginStore.shared.pluginRecord(id: summary.manifest.id) {
                    let panel = PluginWebPanelController(record: record) { prompt in
                        NotificationCenter.default.post(name: .lurosOpenCreatorPrompt, object: prompt)
                    }
                    navigationController?.pushViewController(panel, animated: true)
                }
            case 1:
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        let reloaded = try await PluginHostClient.shared.reload(pluginID: summary.manifest.id)
                        await MainActor.run {
                            self.summary = reloaded
                            self.tableView.reloadData()
                            self.onChanged()
                        }
                    } catch {
                        await MainActor.run {
                            self.presentNotice(title: "Reload Failed", message: error.localizedDescription)
                        }
                    }
                }
            case 2:
                let logs = PluginLogsController(pluginID: summary.manifest.id, pluginTitle: summary.manifest.localizedName())
                navigationController?.pushViewController(logs, animated: true)
            case 3:
                exportPluginZip()
            default:
                confirmUninstall()
            }
        }
    }

    private func editSetting(_ desc: PluginSettingDescriptor) {
        let title = PluginManifest.resolveLocalized(desc.localizedTitles, fallback: desc.title)
        if desc.type == .select, let options = desc.options, !options.isEmpty {
            let sheet = UIAlertController(title: title, message: nil, preferredStyle: .actionSheet)
            for opt in options {
                let label = PluginManifest.resolveLocalized(opt.localizedLabels, fallback: opt.label)
                sheet.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                    self?.saveConfigValue(.string(opt.value), for: desc.key)
                })
            }
            sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
            sheet.popoverPresentationController?.sourceView = view
            present(sheet, animated: true)
            return
        }

        let alert = UIAlertController(
            title: title,
            message: desc.description.map { PluginManifest.resolveLocalized(desc.localizedDescriptions, fallback: $0) },
            preferredStyle: .alert
        )
        alert.addTextField { [weak self] field in
            let current = self?.configValues[desc.key] ?? desc.defaultValue
            field.text = Self.displayValue(current)
            if desc.type == .number {
                field.keyboardType = .decimalPad
            }
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self] _ in
            guard let self, let text = alert.textFields?.first?.text else { return }
            if desc.type == .number, let num = Double(text) {
                self.saveConfigValue(.number(num), for: desc.key)
            } else {
                self.saveConfigValue(.string(text), for: desc.key)
            }
        })
        present(alert, animated: true)
    }

    private func saveConfigValue(_ value: JSONValue, for key: String) {
        configValues[key] = value
        tableView.reloadData()
        Task { [weak self] in
            guard let self else { return }
            try? await PluginHostClient.shared.updateConfig(configValues, pluginID: summary.manifest.id)
        }
    }

    private func exportPluginZip() {
        do {
            let data = try PluginStore.shared.exportZip(id: summary.manifest.id)
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(summary.manifest.id)-\(summary.manifest.version).zip")
            try data.write(to: tmp, options: .atomic)
            let activity = UIActivityViewController(activityItems: [tmp], applicationActivities: nil)
            activity.popoverPresentationController?.sourceView = view
            present(activity, animated: true)
        } catch {
            presentNotice(title: "Export Failed", message: error.localizedDescription)
        }
    }

    private func confirmUninstall() {
        presentConfirmation(
            title: "Uninstall Plugin?",
            message: "Remove \(summary.manifest.localizedName()) and stop its background services?",
            confirmTitle: "Uninstall",
            destructive: true
        ) { [weak self] in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try PluginStore.shared.uninstall(id: summary.manifest.id)
                    _ = await PluginHostClient.shared.reloadAll()
                    await MainActor.run {
                        NotificationCenter.default.post(name: .lurosPluginsDidChange, object: nil)
                        self.onChanged()
                        self.navigationController?.popViewController(animated: true)
                    }
                } catch {
                    await MainActor.run {
                        self.presentNotice(title: "Uninstall Failed", message: error.localizedDescription)
                    }
                }
            }
        }
    }

    private static func displayValue(_ value: JSONValue?) -> String {
        guard let value else { return "" }
        switch value {
        case let .string(s): return s
        case let .number(n): return n.truncatingRemainder(dividingBy: 1) == 0 ? String(Int(n)) : String(n)
        case let .bool(b): return b ? String(localized: "On") : String(localized: "Off")
        case .null: return ""
        default:
            return (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self)) ?? ""
        }
    }
}

/// Real-time console log viewer for one or all JS plugins.
final class PluginLogsController: UIViewController {
    private let pluginID: String?
    private let pluginTitle: String
    private let textView = UITextView()

    init(pluginID: String?, pluginTitle: String) {
        self.pluginID = pluginID
        self.pluginTitle = pluginTitle
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = pluginTitle
        view.backgroundColor = .systemBackground

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "arrow.clockwise"),
            style: .plain,
            target: self,
            action: #selector(refresh)
        ).then {
            $0.accessibilityLabel = String(localized: "Refresh Logs")
        }

        textView.frame = view.bounds
        textView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = UIEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        view.addSubview(textView)

        refresh()
    }

    @objc private func refresh() {
        Task { [weak self] in
            guard let self else { return }
            let logs = await PluginHostClient.shared.recentLogs(pluginID: pluginID, limit: 200)
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            let body = logs.isEmpty
                ? String(localized: "No logs recorded yet.")
                : logs.map { entry in
                    let time = formatter.string(from: Date(timeIntervalSince1970: entry.timestamp))
                    return "[\(time)] [\(entry.level.uppercased())] [\(entry.pluginID)] \(entry.message)"
                }.joined(separator: "\n")
            await MainActor.run {
                self.textView.text = body
            }
        }
    }
}

/// Manages official and custom GitHub plugin catalog source URLs.
final class PluginSourcesController: TableController {
    private var sources: [PluginCatalogSource] = []
    private let onChanged: () -> Void

    init(onChanged: @escaping () -> Void) {
        self.onChanged = onChanged
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Plugin Sources")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "plus"),
            style: .plain,
            target: self,
            action: #selector(addSource)
        ).then {
            $0.accessibilityLabel = String(localized: "Add Source")
        }
        reload()
    }

    private func reload() {
        sources = PluginStore.shared.readState().sources.items
        tableView.reloadData()
    }

    @objc private func addSource() {
        let alert = UIAlertController(
            title: String(localized: "Add Plugin Source"),
            message: String(localized: "Enter a plugin catalog index.json URL."),
            preferredStyle: .alert
        )
        alert.addTextField { $0.placeholder = String(localized: "Source Name") }
        alert.addTextField {
            $0.placeholder = "https://raw.githubusercontent.com/user/repo/main/index.json"
            $0.keyboardType = .URL
            $0.autocapitalizationType = .none
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Add"), style: .default) { [weak self] _ in
            guard let self,
                  let name = alert.textFields?[0].text,
                  let url = alert.textFields?[1].text?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty
            else { return }
            do {
                try PluginStore.shared.addSource(name: name, url: url)
                self.reload()
                self.onChanged()
            } catch {
                self.presentNotice(title: "Invalid Source", message: error.localizedDescription)
            }
        })
        present(alert, animated: true)
    }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        sources.count
    }

    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let source = sources[indexPath.row]
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var config = UIListContentConfiguration.subtitleCell()
        config.text = source.name
        config.secondaryText = source.url
        config.secondaryTextProperties.color = .secondaryLabel
        config.secondaryTextProperties.numberOfLines = 2
        cell.contentConfiguration = config
        cell.selectionStyle = .none
        return cell
    }

    override func tableView(
        _: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        let source = sources[indexPath.row]
        guard !source.isDefault else { return nil }
        let delete = UIContextualAction(style: .destructive, title: String(localized: "Delete")) { [weak self] _, _, done in
            try? PluginStore.shared.removeSource(url: source.url)
            self?.reload()
            self?.onChanged()
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [delete])
    }
}
