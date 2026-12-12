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

    private enum Row: Hashable {
        case status
        case reloadAll
        case installedEmpty
        case installed(String)
        case storeLoading
        case storeError(String)
        case storeEntry(id: String, sourceURL: String)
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

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExternalChange),
            name: .lurosPluginsDidChange,
            object: nil
        )

        reloadState(fetchStore: true)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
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

    private func reloadState(fetchStore: Bool) {
        Task { [weak self] in
            guard let self else { return }
            let mode = await PluginHostClient.shared.currentMode()
            let list = await PluginHostClient.shared.listSummaries()
            await MainActor.run {
                self.hostMode = mode
                self.summaries = list
                self.tableView.reloadData()
                if !fetchStore {
                    self.tableView.refreshControl?.endRefreshing()
                }
            }
            if fetchStore {
                await self.fetchAllCatalogs()
            }
        }
    }

    private func fetchAllCatalogs() async {
        await MainActor.run {
            catalogLoading = true
            catalogError = nil
            tableView.reloadData()
        }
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

        await MainActor.run {
            catalogLoading = false
            catalogItems = loaded
            catalogError = loaded.isEmpty ? firstError : nil
            tableView.refreshControl?.endRefreshing()
            tableView.reloadData()
        }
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
        tableView.reloadData()

        Task { [weak self] in
            guard let self else { return }
            do {
                let manifest = try await PluginStore.shared.installFromCatalog(item.entry, sourceURL: item.sourceURL)
                _ = try? await PluginHostClient.shared.reload(pluginID: manifest.id)
                await MainActor.run {
                    self.installingIDs.remove(item.entry.id)
                    NotificationCenter.default.post(name: .lurosPluginsDidChange, object: nil)
                    self.reloadState(fetchStore: false)
                }
            } catch {
                await MainActor.run {
                    self.installingIDs.remove(item.entry.id)
                    self.tableView.reloadData()
                    self.presentNotice(
                        title: "Installation Failed",
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    // MARK: - Table Data Source

    private var sections: [Section] {
        [.runtime, .installed, .store]
    }

    override func numberOfSections(in _: UITableView) -> Int {
        sections.count
    }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .runtime: return 3
        case .installed: return max(1, summaries.count)
        case .store:
            if catalogLoading && catalogItems.isEmpty { return 1 }
            if catalogError != nil && catalogItems.isEmpty { return 1 }
            return max(1, catalogItems.count)
        }
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .runtime: String(localized: "Plugin Host")
        case .installed: String(localized: "Installed Plugins")
        case .store: String(localized: "Plugin Store")
        }
    }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        switch sections[section] {
        case .runtime:
            String(localized: "Plugins run in an isolated mobile JavaScriptCore host with full tool, hook, UI panel, and desktop pet integration.")
        case .installed: nil
        case .store:
            String(localized: "Community plugins are synced from your configured plugin catalog sources.")
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        switch sections[indexPath.section] {
        case .runtime:
            let cell = tableView.dequeueReusableCell(withIdentifier: "runtime")
                ?? UITableViewCell(style: .value1, reuseIdentifier: "runtime")
            var config = UIListContentConfiguration.valueCell()
            if indexPath.row == 0 {
                config.text = String(localized: "Host Status")
                config.secondaryText = switch hostMode {
                case .standaloneDaemon: String(localized: "Standalone Mobile Host")
                case .inProcessFallback: String(localized: "In-App Fallback")
                case .idle: String(localized: "Idle")
                }
                cell.accessoryType = .none
                cell.selectionStyle = .none
            } else if indexPath.row == 1 {
                config.text = String(localized: "Reload All Plugins")
                config.image = UIImage(systemName: "arrow.clockwise")
                config.textProperties.color = .tintColor
                cell.accessoryType = .none
                cell.selectionStyle = .default
            } else {
                config.text = String(localized: "Native Capability")
                config.secondaryText = String(localized: "Allow granted plugins to inspect and modify the interface")
                cell.accessoryType = .none
                cell.selectionStyle = .none
                let toggle = LurosSwitch.make()
                toggle.isOn = PluginStore.shared.readState().nativeMasterOn
                toggle.accessibilityLabel = String(localized: "Native Capability")
                toggle.addAction(UIAction { [weak toggle] _ in
                    guard let toggle else { return }
                    try? PluginStore.shared.setNativeMasterEnabled(toggle.isOn)
                }, for: .valueChanged)
                cell.accessoryView = toggle
                cell.contentConfiguration = config
                return cell
            }
            cell.contentConfiguration = config
            cell.accessoryView = nil
            return cell

        case .installed:
            if summaries.isEmpty {
                let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
                var config = UIListContentConfiguration.subtitleCell()
                config.text = String(localized: "No Plugins Installed")
                config.secondaryText = String(localized: "Install from the Plugin Store below, import a ZIP, or ask the Agent to build one.")
                config.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = config
                cell.selectionStyle = .none
                return cell
            }
            let summary = summaries[indexPath.row]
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

            let toggle = LurosSwitch.make()
            toggle.isOn = summary.enabled
            toggle.accessibilityLabel = String(localized: "Enable \(summary.manifest.localizedName())")
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                self.togglePlugin(id: summary.manifest.id, enabled: toggle.isOn)
            }, for: .valueChanged)
            cell.accessoryView = toggle
            cell.selectionStyle = .default
            return cell

        case .store:
            if catalogLoading && catalogItems.isEmpty {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                var config = UIListContentConfiguration.cell()
                config.text = String(localized: "Loading Plugin Store…")
                config.textProperties.color = .secondaryLabel
                cell.contentConfiguration = config
                cell.selectionStyle = .none
                return cell
            }
            if let error = catalogError, catalogItems.isEmpty {
                let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
                var config = UIListContentConfiguration.subtitleCell()
                config.text = String(localized: "Store Unavailable")
                config.secondaryText = error
                config.secondaryTextProperties.color = .secondaryLabel
                cell.contentConfiguration = config
                cell.selectionStyle = .default
                return cell
            }
            if catalogItems.isEmpty {
                let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
                var config = UIListContentConfiguration.cell()
                config.text = String(localized: "No Store Plugins Found")
                config.textProperties.color = .secondaryLabel
                cell.contentConfiguration = config
                cell.selectionStyle = .none
                return cell
            }

            let item = catalogItems[indexPath.row]
            let installed = summaries.first { $0.manifest.id == item.entry.id }
            let isInstalling = installingIDs.contains(item.entry.id)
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
                cell.accessoryType = .none
            } else {
                let badge = UILabel()
                badge.font = .preferredFont(forTextStyle: .footnote)
                if let installed {
                    if installed.manifest.version == item.entry.version {
                        badge.text = String(localized: "Installed")
                        badge.textColor = .secondaryLabel
                    } else {
                        badge.text = String(localized: "Update")
                        badge.textColor = .tintColor
                    }
                } else {
                    badge.text = String(localized: "Install")
                    badge.textColor = .tintColor
                }
                badge.sizeToFit()
                cell.accessoryView = badge
                cell.accessoryType = .none
            }
            cell.selectionStyle = .default
            return cell
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch sections[indexPath.section] {
        case .runtime:
            if indexPath.row == 1 {
                Task { [weak self] in
                    guard let self else { return }
                    let updated = await PluginHostClient.shared.reloadAll()
                    let mode = await PluginHostClient.shared.currentMode()
                    await MainActor.run {
                        self.hostMode = mode
                        self.summaries = updated
                        self.tableView.reloadData()
                    }
                }
            }

        case .installed:
            guard indexPath.row < summaries.count else { return }
            let summary = summaries[indexPath.row]
            let detail = PluginDetailController(summary: summary) { [weak self] in
                self?.reloadState(fetchStore: false)
            }
            navigationController?.pushViewController(detail, animated: true)

        case .store:
            if catalogError != nil && catalogItems.isEmpty {
                reloadState(fetchStore: true)
                return
            }
            guard indexPath.row < catalogItems.count else { return }
            installCatalogItem(catalogItems[indexPath.row])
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
        case native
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
        var list: [Section] = [.overview]
        if !settingsDescriptors.isEmpty { list.append(.settings) }
        if summary.manifest.capabilities?.contains(PluginNativeCapability.native) == true { list.append(.native) }
        list.append(.actions)
        return list
    }

    override func numberOfSections(in _: UITableView) -> Int {
        sections.count
    }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch sections[section] {
        case .overview: summary.lastError == nil ? 4 : 5
        case .settings: settingsDescriptors.count
        case .native: 1
        case .actions: summary.hasUI ? 5 : 4
        }
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch sections[section] {
        case .overview: String(localized: "Information")
        case .settings: String(localized: "Configuration")
        case .native: String(localized: "Native Access")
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
                let toggle = LurosSwitch.make()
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

        case .native:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var config = UIListContentConfiguration.cell()
            config.text = String(localized: "Grant Native Access")
            config.secondaryText = String(localized: "Inspect, modify, animate and hook. Revoking restores everything.")
            config.secondaryTextProperties.numberOfLines = 2
            cell.contentConfiguration = config
            cell.selectionStyle = .none
            let toggle = LurosSwitch.make()
            toggle.isOn = PluginStore.shared.nativeGranted(pluginID: summary.manifest.id)
            toggle.accessibilityLabel = String(localized: "Grant Native Access")
            toggle.addAction(UIAction { [weak self, weak toggle] _ in
                guard let self, let toggle else { return }
                try? PluginStore.shared.setNativeGranted(toggle.isOn, pluginID: self.summary.manifest.id)
                self.onChanged()
            }, for: .valueChanged)
            cell.accessoryView = toggle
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

        case .native:
            break

        case .actions:
            let row = summary.hasUI ? indexPath.row : indexPath.row + 1
            switch row {
            case 0:
                if let record = PluginStore.shared.pluginRecord(id: summary.manifest.id) {
                    let panel = PluginWebPanelController(record: record) { prompt in
                        NotificationCenter.default.post(name: .lurosOpenCreatorPrompt, object: prompt)
                    }
                    if record.manifest.ui?.prefersFullScreen == true {
                        presentPageFullScreen(panel)
                    } else {
                        navigationController?.pushViewController(panel, animated: true)
                    }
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
