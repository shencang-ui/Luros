import LurosProtocol
import UIKit

/// Settings ▸ Environment ▸ Android: manages the on-device Android development
/// toolchain (OpenJDK 17, Android SDK, Build-Tools, Gradle, Platform-Tools ADB,
/// optional CMake/NDK r27d), active background environment tasks with native
/// progress & cancellation, wireless ADB pairing & logcat, persistent mirror
/// configuration, and managed Release keystores.
final class AndroidEnvironmentController: UITableViewController {
    private enum Section: Int, CaseIterable {
        case tasks
        case overview
        case components
        case devices
        case signing
    }

    private struct RememberedTask: Codable, Equatable {
        var taskID: String
        var workKind: String // "setup" | "removal" | "selftest"
        var title: String
        var doneTitle: String

        var handle: TaskHandle {
            TaskHandle(taskID: TaskID(taskID), kind: .environment)
        }

        var work: EnvironmentTaskProgress.Work {
            switch workKind {
            case "removal": .androidRemoval
            case "selftest": .androidSelfTest
            default: .androidSetup
            }
        }
    }

    private static let activeTasksDefaultsKey = "androidEnvironmentActiveTasks"
    private static let mirrorURLDefaultsKey = "androidEnvironmentMirrorBaseURL"
    private static let ndkPresetIDs: Set<String> = ["cmake-3.22.1", "ndk-27.3.13750724"]

    private enum ComponentEntry {
        case category(AndroidComponentKind)
        case single(AndroidCatalogItem)
    }

    private var componentEntries: [ComponentEntry] {
        guard !catalog.isEmpty else { return [] }
        var entries: [ComponentEntry] = [
            .category(.platform),
            .category(.buildTools),
            .category(.gradle),
            .category(.ndk),
            .category(.cmake),
        ]
        if let jdk = catalog.first(where: { $0.kind == .jdk }) {
            entries.append(.single(jdk))
        }
        if let pt = catalog.first(where: { $0.kind == .platformTools }) {
            entries.append(.single(pt))
        }
        return entries
    }

    private static func categoryTitle(for kind: AndroidComponentKind) -> String {
        switch kind {
        case .platform: String(localized: "SDK Platforms")
        case .buildTools: String(localized: "Build-Tools")
        case .gradle: String(localized: "Gradle")
        case .ndk: String(localized: String.LocalizationValue("NDK"))
        case .cmake: String(localized: "CMake")
        case .jdk: String(localized: "OpenJDK")
        case .platformTools: String(localized: "Platform-Tools")
        }
    }

    private static func categorySymbol(for kind: AndroidComponentKind) -> String {
        switch kind {
        case .platform: "square.stack.3d.up"
        case .buildTools: "hammer"
        case .gradle: "gearshape.2"
        case .ndk: "cpu"
        case .cmake: "wrench.and.screwdriver"
        case .jdk: "cup.and.saucer"
        case .platformTools: "antenna.radiowaves.left.and.right"
        }
    }

    private var status: AndroidStatusResponse?
    private var catalog: [AndroidCatalogItem] = []
    private var devices: [AndroidDevice] = []
    private var keystores: [AndroidKeystoreSummary] = []
    private var activeTasks: [RememberedTask] = []
    private var loadError: String?
    private var loading = true
    private var busyAction = false
    private var loadTask: Task<Void, Never>?

    init() {
        super.init(style: .insetGrouped)
        title = String(localized: "Android")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "row")

        let refreshControl = UIRefreshControl()
        refreshControl.addAction(UIKit.UIAction { [weak self] _ in self?.reloadAll() }, for: .valueChanged)
        self.refreshControl = refreshControl

        let actionsMenu = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis.circle"),
            menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.navigationMenuElements() ?? [])
            }])
        )
        actionsMenu.accessibilityLabel = String(localized: "More")
        navigationItem.rightBarButtonItem = actionsMenu
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadAll()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        loadTask?.cancel()
    }

    // MARK: - Persistence helpers

    private var effectiveMirrorURL: String? {
        if let saved = UserDefaults.standard.string(forKey: Self.mirrorURLDefaultsKey) {
            let trimmed = saved.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return status?.mirrorBaseURL
    }

    private func saveMirrorURL(_ raw: String?) {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            UserDefaults.standard.set("", forKey: Self.mirrorURLDefaultsKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: Self.mirrorURLDefaultsKey)
        }
    }

    private static func loadRememberedTasks() -> [RememberedTask] {
        guard let data = UserDefaults.standard.data(forKey: activeTasksDefaultsKey),
              let decoded = try? JSONDecoder().decode([RememberedTask].self, from: data)
        else { return [] }
        return decoded
    }

    private static func saveRememberedTasks(_ tasks: [RememberedTask]) {
        if let data = try? JSONEncoder().encode(tasks) {
            UserDefaults.standard.set(data, forKey: activeTasksDefaultsKey)
        }
    }

    private func rememberTask(_ task: RememberedTask) {
        var list = Self.loadRememberedTasks()
        list.removeAll { $0.taskID == task.taskID }
        list.insert(task, at: 0)
        Self.saveRememberedTasks(list)
        activeTasks = list
    }

    private func forgetTask(id: String) {
        var list = Self.loadRememberedTasks()
        list.removeAll { $0.taskID == id }
        Self.saveRememberedTasks(list)
        activeTasks = list
    }

    // MARK: - Loading

    private func reloadAll() {
        loadTask?.cancel()
        if status == nil {
            loading = true
            tableView.reloadData()
        }
        loadTask = Task { [weak self] in
            var capturedError: String?
            var fetchedStatus: AndroidStatusResponse?
            var fetchedCatalog: [AndroidCatalogItem] = []
            var fetchedDevices: [AndroidDevice] = []
            var fetchedKeystores: [AndroidKeystoreSummary] = []

            do {
                fetchedStatus = try await LurosService.app.androidStatus()
            } catch {
                capturedError = error.localizedDescription
            }

            if let cat = try? await LurosService.app.androidCatalog() {
                fetchedCatalog = cat.items
            }
            if let devs = try? await LurosService.app.androidDevices() {
                fetchedDevices = devs.devices
            }
            if let ks = try? await LurosService.app.androidKeystoreList() {
                fetchedKeystores = ks.keystores
            }

            // Probe remembered tasks so only still-running ones appear in "In Progress"
            let remembered = Self.loadRememberedTasks()
            var running: [RememberedTask] = []
            for item in remembered {
                if let batch = try? await LurosService.app.attach(item.handle, afterSeq: .start, waitMilliseconds: 0),
                   !batch.state.isTerminal
                {
                    running.append(item)
                }
            }
            if running != remembered {
                Self.saveRememberedTasks(running)
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.status = fetchedStatus
                self.catalog = fetchedCatalog
                self.devices = fetchedDevices
                self.keystores = fetchedKeystores
                self.activeTasks = running
                self.loadError = capturedError
                self.loading = false
                self.refreshControl?.endRefreshing()
                self.tableView.reloadData()
            }
        }
    }

    private func navigationMenuElements() -> [UIMenuElement] {
        let installedCount = status?.components.count ?? 0
        let hasBase = status?.components.contains(where: { item in
            catalog.first(where: { $0.id == item.id })?.requiredForBase == true
        }) ?? false
        let hasNDK = status?.components.contains(where: { $0.kind == .ndk || $0.kind == .cmake }) ?? false

        var items: [UIMenuElement] = [
            UIKit.UIAction(
                title: String(localized: "Refresh"),
                image: UIImage(systemName: "arrow.clockwise")
            ) { [weak self] _ in
                self?.reloadAll()
            },
            UIKit.UIAction(
                title: String(localized: "Run Self-Test"),
                image: UIImage(systemName: "checkmark.shield"),
                attributes: installedCount > 0 ? [] : [.disabled]
            ) { [weak self] _ in
                self?.runSelfTest()
            },
        ]

        if installedCount > 0 {
            var removeActions: [UIKit.UIAction] = []
            if hasBase {
                removeActions.append(UIKit.UIAction(
                    title: String(localized: "Remove Base Suite"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { [weak self] _ in
                    self?.confirmBatchRemove(
                        title: String(localized: "Remove Base Suite?"),
                        message: String(localized: "Removes OpenJDK 17, Android Platform, Build-Tools, Gradle, and Wireless ADB."),
                        componentIDs: ["base"]
                    )
                })
            }
            if hasNDK {
                removeActions.append(UIKit.UIAction(
                    title: String(localized: "Remove NDK & CMake"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { [weak self] _ in
                    self?.confirmBatchRemove(
                        title: String(localized: "Remove NDK & CMake?"),
                        message: String(localized: "Removes CMake, Ninja, and NDK r27d."),
                        componentIDs: ["ndk"]
                    )
                })
            }
            removeActions.append(UIKit.UIAction(
                title: String(localized: "Remove All Components"),
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { [weak self] _ in
                self?.confirmBatchRemove(
                    title: String(localized: "Remove All Android Components?"),
                    message: String(localized: "Deletes all installed Android SDK, JDK, Gradle, and NDK components. Your projects and keystores are kept."),
                    componentIDs: ["all"]
                )
            })
            items.append(UIMenu(options: .displayInline, children: removeActions))
        }
        return items
    }

    // MARK: - Table

    override func numberOfSections(in tableView: UITableView) -> Int {
        Section.allCases.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .tasks: activeTasks.isEmpty ? nil : String(localized: "In Progress")
        case .overview: String(localized: "Android Runtime")
        case .components: String(localized: "Components")
        case .devices: String(localized: "Wireless ADB")
        case .signing: String(localized: "Release Signing & Mirror")
        case nil: nil
        }
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        switch Section(rawValue: section) {
        case .tasks:
            return activeTasks.isEmpty ? nil : String(localized: "Tap an active task to view live download speed, step progress, logs, or stop it.")
        case .overview:
            if let loadError {
                return loadError
            }
            return String(localized: "Base Suite installs OpenJDK 17, Android API 35, Build-Tools, Gradle 8.7, and Wireless ADB. NDK adds CMake 3.22.1, Ninja, and selective arm64-v8a NDK r27d.")
        case .components:
            return catalog.isEmpty ? nil : String(localized: "Tap a category to install multiple versions, switch the default version, or remove unused ones.")
        case .devices:
            return String(localized: "Enable Wireless debugging in Developer options on your Android device, pair once, then connect over Wi-Fi. Tap a connected device to view Logcat.")
        default:
            return nil
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch Section(rawValue: section) {
        case .tasks: activeTasks.count
        case .overview: 5
        case .components: max(1, componentEntries.count)
        case .devices: devices.count + 2
        case .signing: keystores.count + 2
        case nil: 0
        }
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "row", for: indexPath)
        var content = cell.defaultContentConfiguration()
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.selectionStyle = .default

        switch Section(rawValue: indexPath.section) {
        case .tasks:
            let task = activeTasks[indexPath.row]
            content.text = task.title
            content.secondaryText = String(localized: "Tap to view progress or stop")
            content.secondaryTextProperties.color = .secondaryLabel
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
            cell.accessoryType = .disclosureIndicator

        case .overview:
            switch indexPath.row {
            case 0:
                content.text = String(localized: "Status")
                if loading {
                    content.secondaryText = String(localized: "Checking…")
                } else if let status {
                    let base = status.baseReady ? String(localized: "Base Ready") : String(localized: "Base Not Installed")
                    let ndk = status.ndkReady ? String(localized: "NDK Ready") : String(localized: "NDK Optional")
                    let count = status.components.count
                    let countText = count > 0 ? " (\(String(localized: "\(count) installed")))" : ""
                    content.secondaryText = "\(base) · \(ndk)\(countText)"
                } else {
                    content.secondaryText = String(localized: "Unavailable")
                    content.secondaryTextProperties.color = .systemRed
                }
                cell.selectionStyle = .none
            case 1:
                let baseBytes = catalog.filter(\.requiredForBase).reduce(Int64(0)) { $0 + $1.downloadBytes }
                content.text = status?.baseReady == true
                    ? String(localized: "Reinstall Base Suite")
                    : String(localized: "Install Base Suite")
                if baseBytes > 0 {
                    content.secondaryText = ByteCountFormatter.string(fromByteCount: baseBytes, countStyle: .file)
                    content.secondaryTextProperties.color = .secondaryLabel
                }
                content.textProperties.color = busyAction ? .secondaryLabel : view.tintColor
                content.image = UIImage(systemName: "arrow.down.circle")
                content.imageProperties.tintColor = busyAction ? .secondaryLabel : view.tintColor
                cell.selectionStyle = busyAction ? .none : .default
            case 2:
                let ndkBytes = catalog.filter { Self.ndkPresetIDs.contains($0.id) }.reduce(Int64(0)) { $0 + $1.downloadBytes }
                content.text = status?.ndkReady == true
                    ? String(localized: "Reinstall NDK & CMake")
                    : String(localized: "Install NDK & CMake")
                if ndkBytes > 0 {
                    content.secondaryText = ByteCountFormatter.string(fromByteCount: ndkBytes, countStyle: .file)
                    content.secondaryTextProperties.color = .secondaryLabel
                }
                content.textProperties.color = busyAction ? .secondaryLabel : view.tintColor
                content.image = UIImage(systemName: "arrow.down.circle")
                content.imageProperties.tintColor = busyAction ? .secondaryLabel : view.tintColor
                cell.selectionStyle = busyAction ? .none : .default
            case 3:
                let installedCount = status?.components.count ?? 0
                content.text = String(localized: "Run Self-Test")
                content.secondaryText = installedCount > 0
                    ? String(localized: "Verify \(installedCount) installed component(s)")
                    : String(localized: "Install components first")
                content.secondaryTextProperties.color = .secondaryLabel
                let enabled = !busyAction && installedCount > 0
                content.textProperties.color = enabled ? view.tintColor : .secondaryLabel
                content.image = UIImage(systemName: "checkmark.shield")
                content.imageProperties.tintColor = enabled ? view.tintColor : .secondaryLabel
                cell.selectionStyle = enabled ? .default : .none
            default:
                let profile = status?.buildPerformanceProfile ?? .balanced
                content.text = String(localized: "Build Performance")
                content.secondaryText = Self.performanceTitle(for: profile)
                content.secondaryTextProperties.color = .secondaryLabel
                content.image = UIImage(systemName: "speedometer")
                content.imageProperties.tintColor = view.tintColor
                cell.accessoryType = .disclosureIndicator
                cell.selectionStyle = busyAction ? .none : .default
            }

        case .components:
            let entries = componentEntries
            if entries.isEmpty {
                content.text = loading ? String(localized: "Loading catalog…") : String(localized: "No components available")
                content.textProperties.color = .secondaryLabel
                cell.selectionStyle = .none
            } else {
                switch entries[indexPath.row] {
                case let .category(kind):
                    let installed = status?.components.filter { $0.kind == kind } ?? []
                    let defaultVer = status?.defaultVersions?[kind.rawValue]
                    content.text = Self.categoryTitle(for: kind)
                    content.image = UIImage(systemName: Self.categorySymbol(for: kind))
                    if installed.isEmpty {
                        content.secondaryText = String(localized: "Not Installed")
                        content.secondaryTextProperties.color = .secondaryLabel
                        content.imageProperties.tintColor = .secondaryLabel
                    } else {
                        let summary: String
                        if let defaultVer {
                            let label = kind == .platform ? "API \(defaultVer)" : defaultVer
                            if installed.count > 1 {
                                summary = "\(label) (\(String(localized: "Default"))) · \(String(localized: "\(installed.count) installed"))"
                            } else {
                                summary = label
                            }
                        } else {
                            summary = String(localized: "\(installed.count) installed")
                        }
                        let allPassed = installed.allSatisfy(\.selfTestPassed)
                        content.secondaryText = summary
                        content.secondaryTextProperties.color = allPassed ? .secondaryLabel : .systemOrange
                        content.imageProperties.tintColor = allPassed ? .systemGreen : .systemOrange
                    }
                    cell.accessoryType = .disclosureIndicator

                case let .single(item):
                    let installed = status?.components.first { $0.id == item.id }
                    content.text = item.displayName
                    let sizeText = ByteCountFormatter.string(fromByteCount: item.downloadBytes, countStyle: .file)
                    if let installed {
                        let testMark = installed.selfTestPassed
                            ? String(localized: "Verified")
                            : String(localized: "Check Failed")
                        content.secondaryText = "\(String(localized: "Installed")) · \(installed.version) · \(testMark)"
                        content.secondaryTextProperties.color = installed.selfTestPassed ? .secondaryLabel : .systemOrange
                        content.image = UIImage(
                            systemName: installed.selfTestPassed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        content.imageProperties.tintColor = installed.selfTestPassed ? .systemGreen : .systemOrange
                        cell.accessoryType = .disclosureIndicator
                    } else {
                        let group = item.requiredForBase ? String(localized: "Base") : String(localized: "Optional")
                        content.secondaryText = "\(item.version) · \(sizeText) · \(group)"
                        content.secondaryTextProperties.color = .secondaryLabel
                        content.image = UIImage(systemName: "arrow.down.circle")
                        content.imageProperties.tintColor = .secondaryLabel
                        cell.accessoryType = .disclosureIndicator
                    }
                }
            }

        case .devices:
            if indexPath.row < devices.count {
                let device = devices[indexPath.row]
                content.text = device.model ?? device.serial
                content.secondaryText = "\(device.serial) · \(device.state)"
                content.secondaryTextProperties.color = .secondaryLabel
                content.image = UIImage(systemName: "antenna.radiowaves.left.and.right")
                content.imageProperties.tintColor = device.state == "device" ? .systemGreen : .systemOrange
                cell.accessoryType = .disclosureIndicator
            } else if indexPath.row == devices.count {
                content.text = String(localized: "Pair Wireless Device…")
                content.textProperties.color = view.tintColor
            } else {
                content.text = String(localized: "Connect Device…")
                content.textProperties.color = view.tintColor
            }

        case .signing:
            if indexPath.row < keystores.count {
                let ks = keystores[indexPath.row]
                content.text = ks.id
                content.secondaryText = "\(ks.alias) · \(ks.relativePath)"
                content.secondaryTextProperties.color = .secondaryLabel
                content.image = UIImage(systemName: "key")
                cell.accessoryType = .disclosureIndicator
            } else if indexPath.row == keystores.count {
                content.text = String(localized: "Create Release Keystore…")
                content.textProperties.color = view.tintColor
            } else {
                content.text = String(localized: "Download Mirror")
                content.secondaryText = effectiveMirrorURL ?? String(localized: "Official (dl.google.com)")
                content.secondaryTextProperties.color = .secondaryLabel
                content.image = UIImage(systemName: "globe")
                cell.accessoryType = .disclosureIndicator
            }

        case nil:
            break
        }

        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        let entries = componentEntries
        guard Section(rawValue: indexPath.section) == .components,
              indexPath.row < entries.count,
              case let .single(item) = entries[indexPath.row]
        else { return nil }
        guard status?.components.contains(where: { $0.id == item.id }) == true else { return nil }
        let remove = UIContextualAction(style: .destructive, title: String(localized: "Remove")) { [weak self] _, _, done in
            self?.confirmRemove(item)
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [remove])
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Section(rawValue: indexPath.section) {
        case .tasks:
            let task = activeTasks[indexPath.row]
            openTaskPage(task)

        case .overview:
            guard !busyAction else { return }
            switch indexPath.row {
            case 1:
                confirmInstall(
                    title: status?.baseReady == true
                        ? String(localized: "Reinstall Base Suite?")
                        : String(localized: "Install Base Suite?"),
                    componentIDs: ["base"],
                    taskTitle: String(localized: "Android Base Suite"),
                    doneTitle: String(localized: "Android Base Ready")
                )
            case 2:
                confirmInstall(
                    title: status?.ndkReady == true
                        ? String(localized: "Reinstall NDK & CMake?")
                        : String(localized: "Install NDK & CMake?"),
                    componentIDs: ["ndk"],
                    taskTitle: String(localized: "Android NDK & CMake"),
                    doneTitle: String(localized: "Android NDK Ready")
                )
            case 3:
                if (status?.components.count ?? 0) > 0 {
                    runSelfTest()
                }
            case 4:
                promptPerformanceProfile(at: indexPath)
            default:
                break
            }

        case .components:
            let entries = componentEntries
            guard !entries.isEmpty, indexPath.row < entries.count else { return }
            switch entries[indexPath.row] {
            case let .category(kind):
                let page = AndroidVersionListController(
                    kind: kind,
                    title: Self.categoryTitle(for: kind),
                    items: catalog.filter { $0.kind == kind },
                    status: status,
                    mirrorBaseURL: effectiveMirrorURL
                )
                navigationController?.pushViewController(page, animated: true)
            case let .single(item):
                presentComponentActions(item, at: indexPath)
            }

        case .devices:
            if indexPath.row < devices.count {
                presentDeviceActions(devices[indexPath.row], at: indexPath)
            } else if indexPath.row == devices.count {
                promptPairDevice()
            } else {
                promptConnectDevice()
            }

        case .signing:
            if indexPath.row < keystores.count {
                presentKeystoreActions(keystores[indexPath.row], at: indexPath)
            } else if indexPath.row == keystores.count {
                promptCreateKeystore()
            } else {
                promptMirrorOptions(at: indexPath)
            }

        case nil:
            break
        }
    }

    // MARK: - Task Launcher (Native EnvironmentTaskController)

    private func openTaskPage(_ remembered: RememberedTask) {
        let page = EnvironmentTaskController(
            handle: remembered.handle,
            work: remembered.work,
            title: remembered.title,
            doneTitle: remembered.doneTitle
        )
        page.onFinish = { [weak self] in
            self?.forgetTask(id: remembered.taskID)
            self?.reloadAll()
        }
        navigationController?.pushViewController(page, animated: true)
    }

    private func confirmInstall(title: String, componentIDs: [String], taskTitle: String, doneTitle: String) {
        let matching: [AndroidCatalogItem]
        if componentIDs == ["base"] {
            matching = catalog.filter(\.requiredForBase)
        } else if componentIDs == ["ndk"] {
            matching = catalog.filter { Self.ndkPresetIDs.contains($0.id) }
        } else {
            let wanted = Set(componentIDs)
            matching = catalog.filter { wanted.contains($0.id) }
        }
        let totalBytes = matching.reduce(Int64(0)) { $0 + $1.downloadBytes }
        let sizeText = totalBytes > 0
            ? ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
            : ""
        let names = matching.map(\.displayName).joined(separator: ", ")
        let mirrorNote = effectiveMirrorURL.map { "\n" + String(localized: "Mirror: \($0)") } ?? ""
        let message = sizeText.isEmpty
            ? "\(names)\(mirrorNote)"
            : "\(names)\n\(String(localized: "Download size: \(sizeText)"))\(mirrorNote)"

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Install"), style: .default) { [weak self] _ in
            self?.startInstall(componentIDs: componentIDs, taskTitle: taskTitle, doneTitle: doneTitle)
        })
        present(alert, animated: true)
    }

    private func startInstall(componentIDs: [String], taskTitle: String, doneTitle: String) {
        busyAction = true
        tableView.reloadSections(IndexSet(integer: Section.overview.rawValue), with: .none)
        let mirror = effectiveMirrorURL
        Task { [weak self] in
            guard let self else { return }
            do {
                let handle = try await LurosService.app.androidInstall(
                    componentIDs: componentIDs,
                    mirrorBaseURL: mirror
                )
                let remembered = RememberedTask(
                    taskID: handle.taskID.rawValue,
                    workKind: "setup",
                    title: taskTitle,
                    doneTitle: doneTitle
                )
                await MainActor.run {
                    self.busyAction = false
                    self.rememberTask(remembered)
                    self.tableView.reloadData()
                    self.openTaskPage(remembered)
                }
            } catch {
                await MainActor.run {
                    self.busyAction = false
                    self.tableView.reloadData()
                    self.presentMessage(title: String(localized: "Android Setup Failed"), message: error.localizedDescription)
                }
            }
        }
    }

    private func startRemove(componentIDs: [String], taskTitle: String) {
        busyAction = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let handle = try await LurosService.app.androidRemove(componentIDs: componentIDs)
                let remembered = RememberedTask(
                    taskID: handle.taskID.rawValue,
                    workKind: "removal",
                    title: taskTitle,
                    doneTitle: String(localized: "Removed")
                )
                await MainActor.run {
                    self.busyAction = false
                    self.rememberTask(remembered)
                    self.tableView.reloadData()
                    self.openTaskPage(remembered)
                }
            } catch {
                await MainActor.run {
                    self.busyAction = false
                    self.presentMessage(title: String(localized: "Remove Failed"), message: error.localizedDescription)
                }
            }
        }
    }

    private func runSelfTest() {
        busyAction = true
        tableView.reloadSections(IndexSet(integer: Section.overview.rawValue), with: .none)
        let includeNDK = status?.components.contains(where: { $0.kind == .ndk || $0.kind == .cmake }) ?? false
        Task { [weak self] in
            guard let self else { return }
            do {
                let handle = try await LurosService.app.androidSelfTest(includeNDK: includeNDK)
                let remembered = RememberedTask(
                    taskID: handle.taskID.rawValue,
                    workKind: "selftest",
                    title: String(localized: "Android Self-Test"),
                    doneTitle: String(localized: "Self-Test Complete")
                )
                await MainActor.run {
                    self.busyAction = false
                    self.rememberTask(remembered)
                    self.tableView.reloadData()
                    self.openTaskPage(remembered)
                }
            } catch {
                await MainActor.run {
                    self.busyAction = false
                    self.tableView.reloadData()
                    self.presentMessage(title: String(localized: "Self-Test Failed"), message: error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Component Management

    private func presentComponentActions(_ item: AndroidCatalogItem, at indexPath: IndexPath) {
        let installed = status?.components.first { $0.id == item.id }
        let sizeText = ByteCountFormatter.string(fromByteCount: item.downloadBytes, countStyle: .file)
        var lines: [String] = []
        if let installed {
            let stateText = installed.selfTestPassed ? String(localized: "Verified") : String(localized: "Check Failed")
            lines.append("\(String(localized: "Version")): \(installed.version) (\(stateText))")
            lines.append("\(String(localized: "Path")): Android/\(installed.relativePath)")
        } else {
            lines.append("\(String(localized: "Version")): \(item.version) · \(sizeText)")
        }
        if let notes = item.notes, !notes.isEmpty {
            lines.append(notes)
        }

        let sheet = UIAlertController(title: item.displayName, message: lines.joined(separator: "\n"), preferredStyle: .actionSheet)
        if let installed {
            sheet.addAction(UIAlertAction(title: String(localized: "Reinstall / Repair"), style: .default) { [weak self] _ in
                self?.startInstall(
                    componentIDs: [item.id],
                    taskTitle: item.displayName,
                    doneTitle: String(localized: "Installed")
                )
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Run Self-Test"), style: .default) { [weak self] _ in
                self?.runSelfTest()
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Copy Path"), style: .default) { _ in
                UIPasteboard.general.string = "Android/\(installed.relativePath)"
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Remove"), style: .destructive) { [weak self] _ in
                self?.confirmRemove(item)
            })
        } else {
            sheet.addAction(UIAlertAction(title: String(localized: "Install (\(sizeText))"), style: .default) { [weak self] _ in
                self?.startInstall(
                    componentIDs: [item.id],
                    taskTitle: item.displayName,
                    doneTitle: String(localized: "Installed")
                )
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        configurePopover(sheet, for: indexPath)
        present(sheet, animated: true)
    }

    private func confirmRemove(_ item: AndroidCatalogItem) {
        let alert = UIAlertController(
            title: item.displayName,
            message: String(localized: "Remove this Android component from the device?"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Remove"), style: .destructive) { [weak self] _ in
            self?.startRemove(componentIDs: [item.id], taskTitle: String(localized: "Removing \(item.displayName)"))
        })
        present(alert, animated: true)
    }

    private func confirmBatchRemove(title: String, message: String, componentIDs: [String]) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Remove"), style: .destructive) { [weak self] _ in
            self?.startRemove(componentIDs: componentIDs, taskTitle: String(localized: "Removing Android Components"))
        })
        present(alert, animated: true)
    }

    // MARK: - Wireless ADB & Devices

    private func presentDeviceActions(_ device: AndroidDevice, at indexPath: IndexPath) {
        let sheet = UIAlertController(
            title: device.model ?? device.serial,
            message: "\(device.serial) · \(device.state)",
            preferredStyle: .actionSheet
        )
        sheet.addAction(UIAlertAction(title: String(localized: "View Recent Logcat"), style: .default) { [weak self] _ in
            self?.openLogcat(serial: device.serial)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Copy Serial"), style: .default) { _ in
            UIPasteboard.general.string = device.serial
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        configurePopover(sheet, for: indexPath)
        present(sheet, animated: true)
    }

    private func openLogcat(serial: String) {
        Task { [weak self] in
            do {
                let response = try await LurosService.app.androidLogcat(serial: serial, lines: 200)
                let lines = response.text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
                await MainActor.run {
                    let page = TaskLogController(lines: lines.isEmpty ? [String(localized: "(No log output)")] : lines)
                    page.title = "Logcat · \(serial)"
                    self?.navigationController?.pushViewController(page, animated: true)
                }
            } catch {
                await MainActor.run {
                    self?.presentMessage(title: String(localized: "Logcat Failed"), message: error.localizedDescription)
                }
            }
        }
    }

    private func promptPairDevice() {
        let alert = UIAlertController(
            title: String(localized: "Pair Wireless Device"),
            message: String(localized: "Enter the IP address:port and 6-digit pairing code shown in Wireless debugging."),
            preferredStyle: .alert
        )
        alert.addTextField { $0.placeholder = "192.168.1.20:37123" }
        alert.addTextField {
            $0.placeholder = "123456"
            $0.keyboardType = .numberPad
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Pair"), style: .default) { [weak self] _ in
            let address = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let code = alert.textFields?[1].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !address.isEmpty, !code.isEmpty else { return }
            Task { [weak self] in
                do {
                    let reply = try await LurosService.app.androidPair(address: address, pairingCode: code)
                    await MainActor.run {
                        self?.presentMessage(
                            title: reply.succeeded ? String(localized: "Paired") : String(localized: "Pairing Failed"),
                            message: reply.output
                        )
                        self?.reloadAll()
                    }
                } catch {
                    await MainActor.run {
                        self?.presentMessage(title: String(localized: "Pairing Failed"), message: error.localizedDescription)
                    }
                }
            }
        })
        present(alert, animated: true)
    }

    private func promptConnectDevice() {
        let alert = UIAlertController(
            title: String(localized: "Connect Device"),
            message: String(localized: "Enter the wireless debugging IP address:port."),
            preferredStyle: .alert
        )
        alert.addTextField { $0.placeholder = "192.168.1.20:5555" }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Connect"), style: .default) { [weak self] _ in
            let address = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !address.isEmpty else { return }
            Task { [weak self] in
                do {
                    let reply = try await LurosService.app.androidConnect(address: address)
                    await MainActor.run {
                        self?.presentMessage(
                            title: reply.succeeded ? String(localized: "Connected") : String(localized: "Connection Failed"),
                            message: reply.output
                        )
                        self?.reloadAll()
                    }
                } catch {
                    await MainActor.run {
                        self?.presentMessage(title: String(localized: "Connection Failed"), message: error.localizedDescription)
                    }
                }
            }
        })
        present(alert, animated: true)
    }

    // MARK: - Keystores & Mirror

    private func presentKeystoreActions(_ ks: AndroidKeystoreSummary, at indexPath: IndexPath) {
        let sheet = UIAlertController(
            title: ks.id,
            message: "\(String(localized: "Alias")): \(ks.alias)\n\(String(localized: "Path")): Android/\(ks.relativePath)",
            preferredStyle: .actionSheet
        )
        sheet.addAction(UIAlertAction(title: String(localized: "Copy Path"), style: .default) { _ in
            UIPasteboard.general.string = "Android/\(ks.relativePath)"
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Copy Keystore ID"), style: .default) { _ in
            UIPasteboard.general.string = ks.id
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        configurePopover(sheet, for: indexPath)
        present(sheet, animated: true)
    }

    private func promptCreateKeystore() {
        let alert = UIAlertController(
            title: String(localized: "Create Release Keystore"),
            message: String(localized: "Generates a local RSA-2048 keystore stored under Android/keystores/."),
            preferredStyle: .alert
        )
        alert.addTextField { $0.placeholder = "release" }
        alert.addTextField {
            $0.placeholder = String(localized: "Password (at least 6 characters)")
            $0.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Create"), style: .default) { [weak self] _ in
            let id = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "release"
            let pass = alert.textFields?[1].text ?? ""
            guard pass.count >= 6 else {
                self?.presentMessage(
                    title: String(localized: "Invalid Password"),
                    message: String(localized: "Keystore password must be at least 6 characters.")
                )
                return
            }
            Task { [weak self] in
                do {
                    _ = try await LurosService.app.androidKeystoreCreate(
                        id: id.isEmpty ? "release" : id,
                        storePassword: pass,
                        keyPassword: pass
                    )
                    await MainActor.run { self?.reloadAll() }
                } catch {
                    await MainActor.run {
                        self?.presentMessage(title: String(localized: "Keystore Error"), message: error.localizedDescription)
                    }
                }
            }
        })
        present(alert, animated: true)
    }

    private static func performanceTitle(for profile: AndroidBuildPerformanceProfile) -> String {
        switch profile {
        case .conservative: String(localized: "Conservative")
        case .balanced: String(localized: "Balanced")
        case .fast: String(localized: "Fast")
        }
    }

    private func promptPerformanceProfile(at indexPath: IndexPath) {
        let current = status?.buildPerformanceProfile ?? .balanced
        let sheet = UIAlertController(
            title: String(localized: "Build Performance"),
            message: String(localized: "Balances Gradle/R8 speed against iOS stability. Release builds with R8 automatically reserve an extra CPU core and limit parallel workers."),
            preferredStyle: .actionSheet,
        )
        let choices: [(AndroidBuildPerformanceProfile, String)] = [
            (.balanced, String(localized: "Balanced (Recommended)")),
            (.conservative, String(localized: "Conservative (Lowest Heat & RAM)")),
            (.fast, String(localized: "Fast (Higher CPU & RAM)")),
        ]
        for (profile, label) in choices {
            let title = profile == current ? "\(label) ✓" : label
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.savePerformanceProfile(profile)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        configurePopover(sheet, for: indexPath)
        present(sheet, animated: true)
    }

    private func savePerformanceProfile(_ profile: AndroidBuildPerformanceProfile) {
        busyAction = true
        tableView.reloadSections(IndexSet(integer: Section.overview.rawValue), with: .none)
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await LurosService.app.androidSetDefaults(buildPerformanceProfile: profile)
                await MainActor.run {
                    self.busyAction = false
                    self.status = updated
                    self.tableView.reloadSections(IndexSet(integer: Section.overview.rawValue), with: .none)
                }
            } catch {
                await MainActor.run {
                    self.busyAction = false
                    self.tableView.reloadSections(IndexSet(integer: Section.overview.rawValue), with: .none)
                    self.presentMessage(title: String(localized: "Unable to Update Setting"), message: error.localizedDescription)
                }
            }
        }
    }

    private func promptMirrorOptions(at indexPath: IndexPath) {
        let sheet = UIAlertController(
            title: String(localized: "Download Mirror"),
            message: effectiveMirrorURL ?? String(localized: "Currently using Official (dl.google.com)"),
            preferredStyle: .actionSheet
        )
        sheet.addAction(UIAlertAction(title: String(localized: "Official (dl.google.com)"), style: .default) { [weak self] _ in
            self?.saveMirrorURL(nil)
            self?.tableView.reloadSections(IndexSet(integer: Section.signing.rawValue), with: .none)
        })
        sheet.addAction(UIAlertAction(title: "Tencent Cloud (mirrors.cloud.tencent.com)", style: .default) { [weak self] _ in
            self?.saveMirrorURL("https://mirrors.cloud.tencent.com/AndroidSDK")
            self?.tableView.reloadSections(IndexSet(integer: Section.signing.rawValue), with: .none)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Custom URL…"), style: .default) { [weak self] _ in
            self?.promptCustomMirrorURL()
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        configurePopover(sheet, for: indexPath)
        present(sheet, animated: true)
    }

    private func promptCustomMirrorURL() {
        let alert = UIAlertController(
            title: String(localized: "Custom Download Mirror"),
            message: String(localized: "Mirror base URL replacing https://dl.google.com/android/repository. Leave empty for official."),
            preferredStyle: .alert
        )
        alert.addTextField {
            $0.placeholder = "https://mirrors.cloud.tencent.com/AndroidSDK"
            $0.text = self.effectiveMirrorURL
            $0.keyboardType = .URL
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save"), style: .default) { [weak self] _ in
            guard let self else { return }
            let raw = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.saveMirrorURL(raw.isEmpty ? nil : raw)
            self.tableView.reloadSections(IndexSet(integer: Section.signing.rawValue), with: .none)
        })
        present(alert, animated: true)
    }

    private func configurePopover(_ controller: UIAlertController, for indexPath: IndexPath) {
        guard let pop = controller.popoverPresentationController,
              let cell = tableView.cellForRow(at: indexPath)
        else { return }
        pop.sourceView = cell
        pop.sourceRect = cell.bounds
    }

    private func presentMessage(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
        present(alert, animated: true)
    }
}

/// Lists all curated versions for one multi-version Android component category
/// (SDK Platforms, Build-Tools, Gradle, NDK, or CMake), allowing side-by-side
/// installation, switching the active default version, and individual removal.
final class AndroidVersionListController: UITableViewController {
    private let kind: AndroidComponentKind
    private var items: [AndroidCatalogItem]
    private var status: AndroidStatusResponse?
    private let mirrorBaseURL: String?
    private var busy = false

    init(
        kind: AndroidComponentKind,
        title: String,
        items: [AndroidCatalogItem],
        status: AndroidStatusResponse?,
        mirrorBaseURL: String?
    ) {
        self.kind = kind
        self.items = items
        self.status = status
        self.mirrorBaseURL = mirrorBaseURL
        super.init(style: .insetGrouped)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.backButtonDisplayMode = .minimal
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "version")
        let refresh = UIRefreshControl()
        refresh.addAction(UIKit.UIAction { [weak self] _ in self?.reload() }, for: .valueChanged)
        refreshControl = refresh
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    private func reload() {
        Task { [weak self] in
            guard let self else { return }
            let fetchedStatus = try? await LurosService.app.androidStatus()
            let fetchedCatalog = try? await LurosService.app.androidCatalog()
            await MainActor.run {
                if let fetchedStatus { self.status = fetchedStatus }
                if let fetchedCatalog {
                    self.items = fetchedCatalog.items.filter { $0.kind == self.kind }
                }
                self.refreshControl?.endRefreshing()
                self.tableView.reloadData()
            }
        }
    }

    private var defaultVersion: String? {
        status?.defaultVersions?[kind.rawValue]
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        1
    }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        String(localized: "Multiple versions can be installed side by side. Tap an installed version to set it as the default, reinstall, or remove it.")
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        max(1, items.count)
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "version", for: indexPath)
        var content = cell.defaultContentConfiguration()
        cell.accessoryType = .none
        cell.selectionStyle = .default

        guard !items.isEmpty else {
            content.text = String(localized: "No components available")
            content.textProperties.color = .secondaryLabel
            cell.selectionStyle = .none
            cell.contentConfiguration = content
            return cell
        }

        let item = items[indexPath.row]
        let installed = status?.components.first { $0.id == item.id }
        let isDefault = installed != nil && defaultVersion == item.version
        let sizeText = ByteCountFormatter.string(fromByteCount: item.downloadBytes, countStyle: .file)

        content.text = item.displayName
        if let installed {
            var parts: [String] = [String(localized: "Installed")]
            if isDefault { parts.append(String(localized: "Default")) }
            parts.append(installed.selfTestPassed ? String(localized: "Verified") : String(localized: "Check Failed"))
            content.secondaryText = parts.joined(separator: " · ")
            content.secondaryTextProperties.color = installed.selfTestPassed ? .secondaryLabel : .systemOrange
            content.image = UIImage(
                systemName: installed.selfTestPassed ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
            )
            content.imageProperties.tintColor = installed.selfTestPassed ? .systemGreen : .systemOrange
            cell.accessoryType = isDefault ? .checkmark : .disclosureIndicator
        } else {
            content.secondaryText = "\(item.version) · \(sizeText)"
            content.secondaryTextProperties.color = .secondaryLabel
            content.image = UIImage(systemName: "arrow.down.circle")
            content.imageProperties.tintColor = .secondaryLabel
            cell.accessoryType = .disclosureIndicator
        }

        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard indexPath.row < items.count else { return nil }
        let item = items[indexPath.row]
        guard status?.components.contains(where: { $0.id == item.id }) == true else { return nil }
        let remove = UIContextualAction(style: .destructive, title: String(localized: "Remove")) { [weak self] _, _, done in
            self?.confirmRemove(item)
            done(true)
        }
        return UISwipeActionsConfiguration(actions: [remove])
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !busy, indexPath.row < items.count else { return }
        presentActions(for: items[indexPath.row], at: indexPath)
    }

    private func presentActions(for item: AndroidCatalogItem, at indexPath: IndexPath) {
        let installed = status?.components.first { $0.id == item.id }
        let isDefault = installed != nil && defaultVersion == item.version
        let sizeText = ByteCountFormatter.string(fromByteCount: item.downloadBytes, countStyle: .file)

        var lines: [String] = []
        if let installed {
            let stateText = installed.selfTestPassed ? String(localized: "Verified") : String(localized: "Check Failed")
            lines.append("\(String(localized: "Version")): \(installed.version) (\(stateText))")
            lines.append("\(String(localized: "Path")): Android/\(installed.relativePath)")
        } else {
            lines.append("\(String(localized: "Version")): \(item.version) · \(sizeText)")
        }
        if let notes = item.notes, !notes.isEmpty {
            lines.append(notes)
        }

        let sheet = UIAlertController(title: item.displayName, message: lines.joined(separator: "\n"), preferredStyle: .actionSheet)
        if let installed {
            if !isDefault {
                sheet.addAction(UIAlertAction(title: String(localized: "Set as Default"), style: .default) { [weak self] _ in
                    self?.setAsDefault(version: installed.version)
                })
            }
            sheet.addAction(UIAlertAction(title: String(localized: "Reinstall / Repair"), style: .default) { [weak self] _ in
                self?.startInstall(item)
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Copy Path"), style: .default) { _ in
                UIPasteboard.general.string = "Android/\(installed.relativePath)"
            })
            sheet.addAction(UIAlertAction(title: String(localized: "Remove"), style: .destructive) { [weak self] _ in
                self?.confirmRemove(item)
            })
        } else {
            sheet.addAction(UIAlertAction(title: String(localized: "Install (\(sizeText))"), style: .default) { [weak self] _ in
                self?.startInstall(item)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func setAsDefault(version: String) {
        busy = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await LurosService.app.androidSetDefaults([kind.rawValue: version])
                await MainActor.run {
                    self.busy = false
                    self.status = updated
                    self.tableView.reloadData()
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.presentMessage(title: String(localized: "Unable to Set Default"), message: error.localizedDescription)
                }
            }
        }
    }

    private func startInstall(_ item: AndroidCatalogItem) {
        busy = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let handle = try await LurosService.app.androidInstall(
                    componentIDs: [item.id],
                    mirrorBaseURL: mirrorBaseURL
                )
                await MainActor.run {
                    self.busy = false
                    let page = EnvironmentTaskController(
                        handle: handle,
                        work: .androidSetup,
                        title: item.displayName,
                        doneTitle: String(localized: "Installed")
                    )
                    page.onFinish = { [weak self] in self?.reload() }
                    self.navigationController?.pushViewController(page, animated: true)
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.presentMessage(title: String(localized: "Android Setup Failed"), message: error.localizedDescription)
                }
            }
        }
    }

    private func confirmRemove(_ item: AndroidCatalogItem) {
        let alert = UIAlertController(
            title: item.displayName,
            message: String(localized: "Remove this Android component from the device?"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Remove"), style: .destructive) { [weak self] _ in
            self?.startRemove(item)
        })
        present(alert, animated: true)
    }

    private func startRemove(_ item: AndroidCatalogItem) {
        busy = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let handle = try await LurosService.app.androidRemove(componentIDs: [item.id])
                await MainActor.run {
                    self.busy = false
                    let page = EnvironmentTaskController(
                        handle: handle,
                        work: .androidRemoval,
                        title: String(localized: "Removing \(item.displayName)"),
                        doneTitle: String(localized: "Removed")
                    )
                    page.onFinish = { [weak self] in self?.reload() }
                    self.navigationController?.pushViewController(page, animated: true)
                }
            } catch {
                await MainActor.run {
                    self.busy = false
                    self.presentMessage(title: String(localized: "Remove Failed"), message: error.localizedDescription)
                }
            }
        }
    }

    private func presentMessage(title: String, message: String) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
        present(alert, animated: true)
    }
}
