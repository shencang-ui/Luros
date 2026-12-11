import Darwin
import LurosCore
import LurosProtocol
import UIKit

/// The first step of distributing a project. The release packages builds
/// already made of its current version, roothide and rootless, come first
/// (`DistributionPackages`), each Built, Shared or Published: the selected
/// ones are published together in one commit, and any one is shared from
/// its row, as its build made it, so a version already packaged needs no
/// second build. Below them, pick a target, see what the package should not
/// carry yet, then build on its own page (`DistributionBuildController`).
/// What the check finds is advice: Build still goes ahead after a
/// confirmation, which a version packaged before does not ask for when its
/// package is listed above, and Ask Agent to Prepare hands the work to the
/// project's conversation. What stops the build — an error the check
/// finds, such as a workspace script that is not in the project — is listed
/// and Build waits for it to be fixed. A workspace is built by its own
/// script, whose package is checked once it is written, and its newest
/// release packages are listed whatever their version. A project with no
/// build description or script (`ProjectBuildMethod`) has nothing to
/// package: the page says so and offers no target.
@MainActor
final class ProjectDistributionController: TableController {
    private enum Section: Hashable {
        case project, packages, target, readiness
    }

    private enum Row: Hashable {
        case project, platform, obfuscation(BuildConfiguration), androidPerformance, androidSigning, package(BuildBootstrap), apk(BuildConfiguration), publish, target(BuildBootstrap), configuration(BuildConfiguration), checking, ready, blocker(Int), configureSigning, issue(Int), prepare, unavailable
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String?
        var secondaryText: String?
        /// What VoiceOver reads for the row when it is not the two texts.
        var spokenText: String?
        var spokenValue: String?
        var selected = false
        var enabled = true
    }

    private let projectName: String
    /// Asks the project's conversation to prepare the package; nil where
    /// the page was not opened from one.
    private let onPrepare: ((String) -> Void)?
    @objc private dynamic var displayName: String?
    private var selectedTarget: BuildBootstrap? = .roothide
    /// The configuration an `.ipa` project builds: it has no bootstrap to
    /// choose between, only Debug or Release.
    private var selectedConfiguration: BuildConfiguration = .release
    /// Whether each configuration asks for obfuscation, by configuration name,
    /// read from the manifest with the rest of the project.
    @objc private dynamic var obfuscationEnabled: [String: Bool] = [:]
    /// Whether the description builds one app as an `.ipa`; read with the
    /// manifest, so the page offers no target for one.
    private var isIPA = false
    /// Both `.ipa` and Android Gradle projects choose Debug or Release rather
    /// than an iOS jailbreak bootstrap (`roothide` / `rootless`).
    private var choosesConfiguration: Bool {
        isIPA || method == .gradle
    }
    /// Nil until the manifest is read; one that cannot build takes the
    /// targets away.
    private var method: ProjectBuildMethod?
    private var androidKeystoreID: String?
    private var hasOwnAndroidReleaseSigning = false
    private var androidKeystores: [AndroidKeystoreSummary] = []
    private var androidPerformanceProfile: AndroidBuildPerformanceProfile = .balanced
    private var isUpdatingPerformanceProfile = false
    /// The check's errors: the build would stop at them.
    private var blockers: [ProjectDiagnostic] = []
    /// Errors relevant to the currently selected configuration (Debug APK builds
    /// use Gradle's built-in debug keystore and never block on Release signing).
    private var activeBlockers: [ProjectDiagnostic] {
        if method == .gradle, selectedConfiguration == .debug {
            return blockers.filter { $0.code != "android.signing.missing" }
        }
        return blockers
    }
    private var issues: [ProjectDiagnostic] = []
    @objc private dynamic var checking = true
    @objc private dynamic var showsChecking = false
    @objc private dynamic var hasCheckResult = false
    private var loadingDelay: Task<Void, Never>?
    @objc private dynamic var checkFailure: String?
    private var check: Task<Void, Never>?
    /// The release packages builds left, per target, read again each time
    /// the page appears; the ones picked to publish, by artifact.
    private var packages: [BuildBootstrap: DistributionPackage] = [:]
    /// Built Android APKs (Release and Debug) already on disk in `Builds/`.
    private var androidAPKs: [BuildConfiguration: DistributionAPK] = [:]
    @objc private dynamic var selectedPackages: Set<String> = []
    private var packageReader: Task<Void, Never>?
    /// While a package is read back to be shared or published.
    @objc private dynamic var isPreparingPackage = false
    @objc private dynamic var hasAppeared = false
    private var dataSource: TableDataSource<Section, Row, RowContent>!

    init(projectName: String, onPrepare: ((String) -> Void)? = nil) {
        self.projectName = projectName
        self.onPrepare = onPrepare
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:onPrepare:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Distribute Project")
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Build"),
            primaryAction: UIAction { [weak self] _ in self?.build() },
        )
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Distribution")
        dataSource = TableDataSource(
            tableView: tableView,
            identifier: { $0.row },
        ) { [weak self] tableView, indexPath, content in
            let cell = tableView.dequeueReusableCell(withIdentifier: "Distribution", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.headerTitle = { [weak self] section in
            switch section {
            case .project: nil
            case .packages:
                self?.method == .gradle
                    ? String(localized: "Built APKs")
                    : String(localized: "Packages")
            case .target:
                self?.choosesConfiguration == true
                    ? String(localized: "Build Configuration")
                    : String(localized: "Target")
            case .readiness: String(localized: "Before Distributing")
            }
        }
        dataSource.footerTitle = { [weak self] section in
            switch section {
            case .packages:
                self?.method == .gradle
                    ? String(localized: "Share an .apk or install it on a connected Android device over Wireless ADB without rebuilding.")
                    : String(localized: "Publish the selected packages to your package repository together, or share one. Each is the file its build made, unchanged.")
            case .target:
                self?.choosesConfiguration == true
                    ? String(localized: "Choose Debug or Release, then tap “Build”.")
                    : String(localized: "Choose one target, then tap “Build”. To build the other target, come back and build again.")
            case .readiness:
                self?.activeBlockers.isEmpty == false
                    ? String(localized: "Fix these before building.")
                    : self?.issues.isEmpty == false
                    ? String(localized: "These are suggestions. You can still build the package.")
                    : nil
            case .project: nil
            }
        }
        updateRows()
        refreshCheck()
        Task { [weak self] in
            guard let self else { return }
            displayName = await (try? ProjectSummary.load())?.first { $0.name == self.projectName }?.displayTitle
            updateRows()
        }
    }

    /// A project changed while the build page was open is checked again
    /// on the way back, and its packages are read again each time: a build
    /// or a publish may have changed them.
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if hasAppeared {
            refreshCheck()
        }
        refreshPackages()
        hasAppeared = true
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: !UIAccessibility.isReduceMotionEnabled)
        switch dataSource.itemIdentifier(for: indexPath) {
        case let .package(target):
            guard let package = packages[target] else { return }
            if selectedPackages.remove(package.artifactID) == nil {
                selectedPackages.insert(package.artifactID)
            }
            updateRows()
        case let .apk(configuration):
            guard let apk = androidAPKs[configuration] else { return }
            presentAPKActions(apk, at: indexPath)
        case .publish:
            publish()
        case let .target(target) where target != selectedTarget:
            selectedTarget = target
            refreshCheck()
        case let .configuration(configuration) where configuration != selectedConfiguration:
            selectedConfiguration = configuration
            updateRows()
        case let .obfuscation(configuration):
            navigationController?.pushViewController(
                ProjectObfuscationController(projectName: projectName, configuration: configuration),
                animated: true,
            )
        case .androidPerformance:
            guard !isUpdatingPerformanceProfile else { return }
            presentAndroidPerformancePicker(at: indexPath)
        case .androidSigning, .configureSigning:
            presentAndroidSigningPicker(at: indexPath)
        case .prepare:
            prepare()
        default:
            break
        }
    }

    // MARK: - Rows

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content: UIListContentConfiguration = switch value.row {
        case .project, .platform: .valueCell()
        case .ready, .issue: .explanatoryCell()
        default: .stackedValueCell()
        }
        content.text = value.text
        content.secondaryText = value.secondaryText
        content.secondaryTextProperties.color = .secondaryLabel
        cell.accessoryType = .none
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        cell.accessibilityCustomActions = nil
        switch value.row {
        case .project, .platform:
            break
        case let .apk(configuration):
            content.image = UIImage(systemName: "shippingbox.fill")
            content.imageProperties.tintColor = .systemGreen
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
            cell.accessoryView = shareAPKButton(for: configuration)
            cell.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Share .apk")) { [weak self, weak cell] _ in
                    guard let self, let cell else { return false }
                    shareAPK(configuration, from: cell)
                    return true
                },
            ]
        case let .package(target):
            content.image = UIImage(systemName: value.selected ? "checkmark.circle.fill" : "circle")
            content.imageProperties.tintColor = value.selected ? .tintColor : .tertiaryLabel
            cell.selectionStyle = .default
            cell.accessibilityTraits = value.selected ? [.button, .selected] : .button
            cell.accessoryView = shareButton(for: target)
            // the row is the element, so its Share button is reached as an action
            cell.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: String(localized: "Share Package")) { [weak self, weak cell] _ in
                    guard let self, let cell else { return false }
                    share(target, from: cell)
                    return true
                },
            ]
        case .publish:
            content.textProperties.color = value.enabled ? .tintColor : .tertiaryLabel
            cell.selectionStyle = value.enabled ? .default : .none
            cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
        case .target, .configuration:
            cell.accessoryType = value.selected ? .checkmark : .none
            cell.selectionStyle = .default
            cell.accessibilityTraits = value.selected ? [.button, .selected] : .button
        case .obfuscation:
            content.image = UIImage(systemName: value.selected ? "lock.shield.fill" : "lock.shield")
            content.imageProperties.tintColor = value.selected ? .tintColor : .tertiaryLabel
            cell.selectionStyle = value.enabled ? .default : .none
            cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
        case .androidPerformance:
            content.image = UIImage(systemName: "speedometer")
            content.imageProperties.tintColor = value.enabled ? .tintColor : .tertiaryLabel
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = value.enabled ? .default : .none
            cell.accessibilityTraits = value.enabled ? .button : [.button, .notEnabled]
        case .androidSigning:
            content.image = UIImage(systemName: value.selected ? "key.fill" : "key")
            content.imageProperties.tintColor = value.selected ? .systemGreen : .systemOrange
            cell.accessoryType = .disclosureIndicator
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .configureSigning:
            content.textProperties.color = .tintColor
            content.image = UIImage(systemName: "key")
            content.imageProperties.tintColor = .tintColor
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .checking:
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
        case .ready:
            content.image = UIImage(systemName: "checkmark.seal.fill")
            content.imageProperties.tintColor = .systemGreen
        case .blocker:
            content.image = UIImage(systemName: "xmark.octagon.fill")
            content.imageProperties.tintColor = .systemRed
            content.textProperties.numberOfLines = 0
        case .issue:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
        case .prepare:
            content.textProperties.color = .tintColor
            cell.selectionStyle = .default
            cell.accessibilityTraits = .button
        case .unavailable:
            content.textProperties.numberOfLines = 0
            content.textProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        cell.accessibilityLabel = value.spokenText
            ?? [value.text, value.secondaryText].compactMap { $0 }.joined(separator: ", ")
        cell.accessibilityValue = value.spokenValue
    }

    /// The Share button at an Android APK row's trailing edge.
    private func shareAPKButton(for configuration: BuildConfiguration) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        button.accessibilityLabel = String(localized: "Share .apk")
        button.sizeToFit()
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self, let button else { return }
            shareAPK(configuration, from: button)
        }, for: .touchUpInside)
        return button
    }

    /// The Share button at a package row's trailing edge.
    private func shareButton(for target: BuildBootstrap) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        button.accessibilityLabel = String(localized: "Share Package")
        button.sizeToFit()
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self, let button else { return }
            share(target, from: button)
        }, for: .touchUpInside)
        return button
    }

    @objc private dynamic func updateRows() {
        let canBuild = method?.canBuild ?? true
        let effectiveBlockers = activeBlockers
        var readiness: [RowContent]
        if let blocker = method?.blocker {
            readiness = [RowContent(row: .unavailable, text: blocker)]
        } else if showsChecking {
            readiness = [RowContent(row: .checking, text: String(localized: "Checking…"))]
        } else if !hasCheckResult {
            readiness = []
        } else if let checkFailure {
            readiness = [RowContent(row: .unavailable, text: checkFailure)]
        } else if effectiveBlockers.isEmpty, issues.isEmpty {
            readiness = [RowContent(
                row: .ready,
                text: String(localized: "Ready to distribute"),
                secondaryText: method == .script
                    ? String(localized: "The package is checked after the build script writes it.")
                    : nil,
            )]
        } else {
            readiness = effectiveBlockers.indices.map { index in
                RowContent(row: .blocker(index), text: effectiveBlockers[index].message)
            }
            if method == .gradle, effectiveBlockers.contains(where: { $0.code == "android.signing.missing" }) {
                readiness.append(RowContent(
                    row: .configureSigning,
                    text: String(localized: "Select or Create Release Keystore…"),
                ))
            }
            readiness += issues.indices.map { index in
                RowContent(
                    row: .issue(index),
                    text: DistributionAdvice.title(of: issues[index]),
                    secondaryText: DistributionAdvice.advice(for: issues[index]),
                )
            }
            if onPrepare != nil {
                readiness.append(RowContent(row: .prepare, text: String(localized: "Ask Agent to Prepare")))
            }
        }
        var projectRows: [RowContent] = [
            RowContent(row: .project, text: String(localized: "Project"), secondaryText: displayName ?? projectName),
        ]
        if method == .gradle {
            projectRows.append(RowContent(
                row: .platform,
                text: String(localized: "Platform"),
                secondaryText: "Android (.apk)",
            ))
            let performanceText = Self.performanceTitle(for: androidPerformanceProfile)
            projectRows.append(RowContent(
                row: .androidPerformance,
                text: String(localized: "Build Performance"),
                secondaryText: performanceText,
                spokenText: String(localized: "Build Performance"),
                spokenValue: performanceText,
                enabled: !isUpdatingPerformanceProfile,
            ))
        }
        if method == .description {
            // The switch writes the configuration the page will build: an .ipa
            // project builds the configuration chosen below it, a package Release.
            let obfuscationConfiguration: BuildConfiguration = isIPA ? selectedConfiguration : .release
            let obfuscationOn = obfuscationEnabled[obfuscationConfiguration.rawValue] ?? false
            let obfuscationState = obfuscationOn ? String(localized: "On") : String(localized: "Off")
            projectRows.append(RowContent(
                row: .obfuscation(obfuscationConfiguration),
                text: String(localized: "Protection"),
                secondaryText: obfuscationState,
                spokenValue: obfuscationState,
                selected: obfuscationOn,
            ))
        } else if method == .gradle, selectedConfiguration == .release {
            let signingValue: String
            let signingReady: Bool
            if let keystoreID = androidKeystoreID, !keystoreID.isEmpty,
               !effectiveBlockers.contains(where: { $0.code == "android.signing.missing" })
            {
                signingValue = keystoreID
                signingReady = true
            } else if hasOwnAndroidReleaseSigning {
                signingValue = String(localized: "Project Gradle Config")
                signingReady = true
            } else {
                signingValue = String(localized: "Not Configured")
                signingReady = false
            }
            projectRows.append(RowContent(
                row: .androidSigning,
                text: String(localized: "Signing Keystore"),
                secondaryText: signingValue,
                spokenValue: signingValue,
                selected: signingReady,
            ))
        }
        var sections: [(Section, [RowContent])] = [(.project, projectRows)]
        if method == .gradle {
            let builtAPKs = [BuildConfiguration.release, .debug].compactMap { androidAPKs[$0] }
            if !builtAPKs.isEmpty {
                let rows = builtAPKs.map { apk in
                    let title = apk.configuration == .release
                        ? String(localized: "Release APK")
                        : String(localized: "Debug APK")
                    let sizeText = ByteCountFormatter.string(fromByteCount: apk.byteCount, countStyle: .file)
                    let state = apk.state.title
                    return RowContent(
                        row: .apk(apk.configuration),
                        text: title,
                        secondaryText: "\(apk.version) · \(sizeText) · \(state)",
                        spokenText: "\(title), \(apk.version), \(sizeText)",
                        spokenValue: state,
                    )
                }
                sections.append((.packages, rows))
            }
        } else {
            let listed = BuildBootstrap.allCases.compactMap { packages[$0] }
            if !listed.isEmpty {
                let rows = listed.map { package in
                    let state = package.state.title
                    return RowContent(
                        row: .package(package.bootstrap),
                        text: package.bootstrap.rawValue,
                        secondaryText: "\(package.version) · \(state)",
                        spokenText: "\(package.bootstrap.rawValue), \(package.version)",
                        spokenValue: state,
                        selected: selectedPackages.contains(package.artifactID),
                    )
                }
                let canPublish = !isPreparingPackage && listed.contains { selectedPackages.contains($0.artifactID) }
                let publish = RowContent(row: .publish, text: String(localized: "Publish to Repository"), enabled: canPublish)
                sections.append((.packages, rows + [publish]))
            }
        }
        if method != nil, canBuild {
            sections.append((.target, choosesConfiguration
                ? [BuildConfiguration.debug, .release].map { configuration in
                    RowContent(
                        row: .configuration(configuration),
                        text: configuration == .debug ? String(localized: "Debug") : String(localized: "Release"),
                        selected: configuration == selectedConfiguration,
                    )
                }
                : BuildBootstrap.allCases.map { target in
                    RowContent(row: .target(target), text: target.rawValue, selected: target == selectedTarget)
                }))
        }
        if !readiness.isEmpty {
            sections.append((.readiness, readiness))
        }
        dataSource.update(sections, reconfigure: true)
        navigationItem.rightBarButtonItem?.isEnabled = canBuild && effectiveBlockers.isEmpty && !checking
            && checkFailure == nil && selectedTarget != nil
    }

    // MARK: - The check

    /// The distribution check for the chosen target (any, before one is
    /// chosen); a newer one replaces a check still running.
    @objc private dynamic func refreshCheck() {
        check?.cancel()
        loadingDelay?.cancel()
        checking = true
        showsChecking = false
        updateRows()
        loadingDelay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self, !Task.isCancelled, checking else { return }
            showsChecking = true
            updateRows()
        }
        let target = selectedTarget
        check = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    loadingDelay?.cancel()
                    checking = false
                    showsChecking = false
                    hasCheckResult = true
                    updateRows()
                }
            }
            do {
                let project = try await DistributionProject.resolve(named: projectName)
                guard !Task.isCancelled else { return }
                method = project.method
                isIPA = project.isIPA
                obfuscationEnabled = project.obfuscation
                androidKeystoreID = project.androidKeystoreID
                hasOwnAndroidReleaseSigning = project.hasOwnAndroidReleaseSigning
                if project.method == .gradle {
                    async let keystores = try? LurosService.app.androidKeystoreList().keystores
                    async let androidStatus = try? LurosService.app.androidStatus()
                    androidKeystores = await keystores ?? []
                    if let profile = await androidStatus?.buildPerformanceProfile {
                        androidPerformanceProfile = profile
                    }
                }
                guard project.method.canBuild else {
                    blockers = []
                    issues = []
                    checkFailure = nil
                    return
                }
                let response = try await LurosService.app.projectCheck(
                    projectID: project.id,
                    purpose: .distribution,
                    bootstrap: target,
                )
                guard !Task.isCancelled else { return }
                checkFailure = nil
                blockers = response.diagnostics.filter { $0.severity == .error }
                issues = response.diagnostics.filter { $0.code.hasPrefix("distribution.") && $0.severity != .error }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                blockers = []
                issues = []
                checkFailure = error.readableMessage
            }
        }
    }

    // MARK: - Packages

    /// The release packages of the version the manifest names now, and
    /// whether the linked repository holds each.
    @objc private dynamic func refreshPackages() {
        packageReader?.cancel()
        dataSource.beginLoad()
        packageReader = Task { [weak self] in
            guard let self else { return }
            var found: [BuildBootstrap: DistributionPackage] = [:]
            var foundAPKs: [BuildConfiguration: DistributionAPK] = [:]
            var resolvedMethod: ProjectBuildMethod?
            if let project = try? await DistributionProject.resolve(named: projectName), project.method.canBuild {
                resolvedMethod = project.method
                isIPA = project.isIPA
                if project.method == .gradle {
                    foundAPKs = await DistributionPackages.newestAPKs(projectID: project.id)
                } else {
                    // the link needs no network; a failure leaves every package unpublished
                    let linked = try? await LurosService.app.distributionRepositoryList(repositories: false).linked
                    found = await DistributionPackages.newest(
                        projectID: project.id,
                        package: project.package,
                        isWorkspace: project.method == .script,
                        repository: linked,
                    )
                }
            }
            guard !Task.isCancelled else { return }
            if let resolvedMethod, method == nil {
                method = resolvedMethod
            }
            androidAPKs = foundAPKs
            show(found)
        }
    }

    /// A package seen for the first time is picked unless it is published
    /// already; one seen before keeps the reader's choice until it becomes
    /// published.
    private func show(_ found: [BuildBootstrap: DistributionPackage]) {
        let before = Dictionary(packages.values.map { ($0.artifactID, $0) }) { first, _ in first }
        selectedPackages = Set(found.values.filter { package in
            guard let earlier = before[package.artifactID] else { return !package.isPublished }
            return selectedPackages.contains(package.artifactID) && (earlier.isPublished || !package.isPublished)
        }.map(\.artifactID))
        packages = found
        updateRows()
    }

    private func shareAPK(_ configuration: BuildConfiguration, from anchor: UIView) {
        guard let apk = androidAPKs[configuration], !isPreparingPackage, presentedViewController == nil else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(apk.item, from: self, anchor: anchor) { [weak self] in
                self?.updateRows()
            }
            isPreparingPackage = false
        }
    }

    private func presentAPKActions(_ apk: DistributionAPK, at indexPath: IndexPath) {
        let title = apk.configuration == .release
            ? String(localized: "Release APK")
            : String(localized: "Debug APK")
        let sizeText = ByteCountFormatter.string(fromByteCount: apk.byteCount, countStyle: .file)
        let sheet = UIAlertController(
            title: title,
            message: "\(apk.file.lastPathComponent)\n\(apk.packageID) · \(apk.version) · \(sizeText)",
            preferredStyle: .actionSheet,
        )
        sheet.addAction(UIAlertAction(title: String(localized: "Share .apk"), style: .default) { [weak self] _ in
            guard let self, let cell = tableView.cellForRow(at: indexPath) else { return }
            shareAPK(apk.configuration, from: cell)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Install via Wireless ADB"), style: .default) { [weak self] _ in
            self?.installAPKViaADB(apk, at: indexPath)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func installAPKViaADB(_ apk: DistributionAPK, at indexPath: IndexPath) {
        guard !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let response = try await LurosService.app.androidDevices()
                let online = response.devices.filter { $0.state == "device" }
                isPreparingPackage = false
                if online.isEmpty {
                    let alert = UIAlertController(
                        title: String(localized: "No Android Device Connected"),
                        message: String(localized: "Connect a device over Wireless ADB in Settings ▸ Environment ▸ Android first."),
                        preferredStyle: .alert,
                    )
                    alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
                    alert.addAction(UIAlertAction(title: String(localized: "Open Android Settings"), style: .default) { [weak self] _ in
                        self?.navigationController?.pushViewController(AndroidEnvironmentController(), animated: true)
                    })
                    present(alert, animated: true)
                } else if online.count == 1, let only = online.first {
                    runADBInstall(apk: apk, serial: only.serial)
                } else {
                    let picker = UIAlertController(
                        title: String(localized: "Choose an Android Device"),
                        message: nil,
                        preferredStyle: .actionSheet,
                    )
                    for device in online {
                        let label = device.model.map { "\($0) (\(device.serial))" } ?? device.serial
                        picker.addAction(UIAlertAction(title: label, style: .default) { [weak self] _ in
                            self?.runADBInstall(apk: apk, serial: device.serial)
                        })
                    }
                    picker.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
                    if let pop = picker.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
                        pop.sourceView = cell
                        pop.sourceRect = cell.bounds
                    }
                    present(picker, animated: true)
                }
            } catch {
                isPreparingPackage = false
                presentNotice(title: "Wireless ADB Install Failed", message: error.readableMessage)
            }
        }
    }

    private func runADBInstall(apk: DistributionAPK, serial: String) {
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await LurosService.app.androidInstallAPK(
                    serial: serial,
                    artifactID: apk.artifactID,
                )
                isPreparingPackage = false
                let alert = UIAlertController(
                    title: String(localized: "Installed on Android"),
                    message: "\(result.serial)\n\(result.output)",
                    preferredStyle: .alert,
                )
                alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
                present(alert, animated: true)
            } catch {
                isPreparingPackage = false
                presentNotice(title: "Wireless ADB Install Failed", message: error.readableMessage)
            }
        }
    }

    private func share(_ target: BuildBootstrap, from anchor: UIView) {
        guard let package = packages[target], !isPreparingPackage, presentedViewController == nil else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(package.item, from: self, anchor: anchor) { [weak self] in
                self?.updateRows()
            }
            isPreparingPackage = false
        }
    }

    /// The selected packages, roothide's first, in one publish.
    @objc private dynamic func publish() {
        let chosen = BuildBootstrap.allCases.compactMap { packages[$0] }.filter { selectedPackages.contains($0.artifactID) }
        guard !chosen.isEmpty, !isPreparingPackage else { return }
        isPreparingPackage = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.publish(chosen.map(\.item), from: self)
            isPreparingPackage = false
            updateRows()
        }
    }

    // MARK: - Actions

    @objc private dynamic func build() {
        guard !checking, checkFailure == nil, let target = selectedTarget, let method, method.canBuild, activeBlockers.isEmpty else { return }
        let open = { [weak self] in
            guard let self else { return }
            navigationController?.pushViewController(
                DistributionBuildController(
                    projectName: projectName,
                    target: target,
                    method: method,
                    configuration: selectedConfiguration,
                    isIPA: isIPA,
                ),
                animated: true,
            )
        }
        // a version packaged before needs no question when its package is listed above
        let asked = issues.filter { $0.code != DistributionAdvice.versionPackaged || packages[target] == nil }
        guard !asked.isEmpty else {
            open()
            return
        }
        presentConfirmation(
            title: "Build Anyway?",
            message: "Some details still need attention before other people install this package.",
            confirmTitle: "Build",
            onConfirm: open,
        )
    }

    @objc private dynamic func prepare() {
        guard !checking, let onPrepare else { return }
        let prompt = if method == .script {
            String(localized: "Prepare this workspace for distribution: run luros_project_check_distribution and fix everything it lists, and make sure its build script writes a release package for each target when LUROS_CONFIGURATION is release, with the package’s real name, identifier, author and a new version. Then tell me what you changed. Do not build yet.")
        } else if method == .gradle {
            String(localized: "Prepare this Android project for distribution: check luros_android_status, fix any Gradle or signing issues reported by project check, then tell me what you changed. Do not build yet.")
        } else if let target = selectedTarget, !isIPA {
            String(localized: "Prepare this project for distribution to \(target.rawValue): run luros_project_check_distribution, fix everything it lists (the package’s name, description, author and version, its identifiers, and the app’s icon if it has one), then tell me what you changed. Do not build yet.")
        } else {
            String(localized: "Prepare this project for distribution: run luros_project_check_distribution, fix everything it lists (the package’s name, description, author and version, its identifiers, and the app’s icon if it has one), then tell me what you changed. Do not build yet.")
        }
        dismiss(animated: true) { onPrepare(prompt) }
    }

    // MARK: - Android Build Performance

    private static func performanceTitle(for profile: AndroidBuildPerformanceProfile) -> String {
        switch profile {
        case .conservative: String(localized: "Conservative")
        case .balanced: String(localized: "Balanced")
        case .fast: String(localized: "Fast")
        }
    }

    private func presentAndroidPerformancePicker(at indexPath: IndexPath) {
        let current = androidPerformanceProfile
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
                self?.saveAndroidPerformanceProfile(profile)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func saveAndroidPerformanceProfile(_ profile: AndroidBuildPerformanceProfile) {
        guard profile != androidPerformanceProfile, !isUpdatingPerformanceProfile else { return }
        isUpdatingPerformanceProfile = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            do {
                let updated = try await LurosService.app.androidSetDefaults(buildPerformanceProfile: profile)
                androidPerformanceProfile = updated.buildPerformanceProfile ?? profile
                isUpdatingPerformanceProfile = false
                updateRows()
            } catch {
                isUpdatingPerformanceProfile = false
                updateRows()
                presentNotice(title: "Unable to Update Setting", message: error.readableMessage)
            }
        }
    }

    // MARK: - Android Release Signing

    private func presentAndroidSigningPicker(at indexPath: IndexPath) {
        let sheet = UIAlertController(
            title: String(localized: "Release Signing Keystore"),
            message: androidKeystores.isEmpty
                ? String(localized: "No Release Keystore exists yet. Create one now to sign Release APKs.")
                : String(localized: "Choose a managed keystore for Release APK builds, or create a new one."),
            preferredStyle: .actionSheet,
        )
        for ks in androidKeystores {
            let selectedMark = ks.id == androidKeystoreID ? " ✓" : ""
            sheet.addAction(UIAlertAction(title: "\(ks.id) (\(ks.alias))\(selectedMark)", style: .default) { [weak self] _ in
                self?.selectAndroidKeystore(ks)
            })
        }
        if hasOwnAndroidReleaseSigning, androidKeystoreID != nil {
            sheet.addAction(UIAlertAction(title: String(localized: "Use Project Gradle Signing"), style: .default) { [weak self] _ in
                self?.bindAndroidKeystoreID(nil)
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Create Release Keystore…"), style: .default) { [weak self] _ in
            self?.promptCreateAndroidKeystore()
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Android Environment Settings…"), style: .default) { [weak self] _ in
            self?.navigationController?.pushViewController(AndroidEnvironmentController(), animated: true)
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func selectAndroidKeystore(_ ks: AndroidKeystoreSummary) {
        let secretURL = DataFolder.app.androidKeystores.appendingPathComponent("\(ks.id).signing.json")
        if FileManager.default.fileExists(atPath: secretURL.path) {
            bindAndroidKeystoreID(ks.id)
            return
        }
        // Keystore was created before credential persistence was added; ask once
        // for its password and store it in 0600 Android/keystores/<id>.signing.json.
        let alert = UIAlertController(
            title: ks.id,
            message: String(localized: "Enter the password for keystore “\(ks.id)” (alias \(ks.alias)). It will be saved privately outside your project."),
            preferredStyle: .alert,
        )
        alert.addTextField {
            $0.placeholder = String(localized: "Keystore password")
            $0.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Save & Select"), style: .default) { [weak self] _ in
            guard let self else { return }
            let pass = alert.textFields?[0].text ?? ""
            guard !pass.isEmpty else { return }
            do {
                try Self.saveKeystoreSecret(id: ks.id, alias: ks.alias, password: pass)
                self.bindAndroidKeystoreID(ks.id)
            } catch {
                self.presentNotice(title: "Unable to Save Credentials", message: error.readableMessage)
            }
        })
        present(alert, animated: true)
    }

    private func promptCreateAndroidKeystore() {
        let alert = UIAlertController(
            title: String(localized: "Create Release Keystore"),
            message: String(localized: "Generates a local RSA-2048 keystore stored privately under Android/keystores/ and selects it for this project."),
            preferredStyle: .alert,
        )
        alert.addTextField { $0.placeholder = "release" }
        alert.addTextField {
            $0.placeholder = String(localized: "Password (at least 6 characters)")
            $0.isSecureTextEntry = true
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Create"), style: .default) { [weak self] _ in
            guard let self else { return }
            let rawID = alert.textFields?[0].text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let id = rawID.isEmpty ? "release" : rawID
            let pass = alert.textFields?[1].text ?? ""
            guard pass.count >= 6 else {
                self.presentNotice(
                    title: "Invalid Password",
                    message: "Keystore password must be at least 6 characters.",
                )
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    let created = try await LurosService.app.androidKeystoreCreate(
                        id: id,
                        storePassword: pass,
                        keyPassword: pass,
                    )
                    self.bindAndroidKeystoreID(created.id)
                } catch {
                    self.presentNotice(title: "Keystore Error", message: error.readableMessage)
                }
            }
        })
        present(alert, animated: true)
    }

    private func bindAndroidKeystoreID(_ keystoreID: String?) {
        let name = projectName
        Task { [weak self] in
            do {
                try await DistributionProject.setAndroidKeystoreID(keystoreID, forProjectNamed: name)
                await MainActor.run {
                    self?.androidKeystoreID = keystoreID
                    self?.refreshCheck()
                }
            } catch {
                await MainActor.run {
                    self?.presentNotice(title: "Unable to Update Project", message: error.readableMessage)
                }
            }
        }
    }

    private static func saveKeystoreSecret(id: String, alias: String, password: String) throws {
        struct StoredSecret: Codable {
            var id: String
            var alias: String
            var storePassword: String
            var keyPassword: String
        }
        let dir = DataFolder.app.androidKeystores
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(id).signing.json")
        let data = try JSONCoding.encode(StoredSecret(id: id, alias: alias, storePassword: password, keyPassword: password))
        try data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }
}

/// The project folder's identity, read from its own manifest after the
/// folder is resolved inside `Projects/`.
enum DistributionProject {
    /// The project's ID; throws for one with nothing to build its package
    /// from, saying what it needs.
    static func id(named name: String) async throws -> String {
        let project = try await resolve(named: name)
        if let blocker = project.method.blocker {
            throw LurosError(.badRequest, blocker)
        }
        return project.id
    }

    /// What the distribution pages read from a project's manifest.
    struct Manifest {
        var id: String
        /// How its package is built.
        var method: ProjectBuildMethod
        /// The package its description builds, and the version; nil for a
        /// workspace, whose script decides both, and a description that
        /// names neither.
        var package: (id: String, version: String)?
        /// Whether the description packages one app as an `.ipa`, which is
        /// built for a configuration rather than for a bootstrap.
        var isIPA: Bool
        /// Per configuration, whether its `obfuscation` asks for anything.
        var obfuscation: [String: Bool]
        /// Per configuration, each option's state by the name it has in
        /// `obfuscation`: `swiftReflection` is on when it names anything but
        /// `full`, every other option is on when it is true.
        var obfuscationMembers: [String: [String: Bool]]
        /// Bound managed Android Release keystore ID (`android.keystoreID`).
        var androidKeystoreID: String?
        /// Whether an Android project's own Gradle script declares release signing.
        var hasOwnAndroidReleaseSigning: Bool
    }

    /// The options the obfuscation page lists, by their name in `obfuscation`.
    static let obfuscationOptionNames = [
        "stringEncryption", "bogusControlFlow", "instructionSubstitution",
        "autoObjCRename", "deadStrip", "stripAll", "hideInlines",
        "cxxObfusheader", "swiftReflection",
    ]

    static func resolve(named name: String) async throws -> Manifest {
        try await Task.detached { () throws -> Manifest in
            guard let root = DataFolder.app.project(named: name), let canonical = CanonicalPath.resolve(root.path),
                  let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
                  canonical == projects + "/" + name,
                  let manifest = CanonicalPath.resolve(root.appendingPathComponent("luros-project.json").path),
                  manifest == canonical + "/luros-project.json"
            else {
                throw LurosError(.notFound, String(localized: "This project is no longer available."))
            }
            let rootURL = URL(fileURLWithPath: canonical, isDirectory: true)
            let manifestURL = URL(fileURLWithPath: manifest)
            let rawValue = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: manifestURL))
            let value = ProjectBuildMethod.syncAndroidManifestIfNeeded(
                at: rootURL,
                manifestURL: manifestURL,
                manifest: rawValue,
            )
            guard let id = value["projectID"]?.stringValue else {
                throw LurosError(.notFound, String(localized: "This project is no longer available."))
            }
            let method = ProjectBuildMethod(manifest: value, projectRoot: rootURL)
            var package: (id: String, version: String)?
            if method == .description, let packageID = value["package"]?["id"]?.stringValue,
               let version = value["package"]?["version"]?.stringValue
            {
                package = (packageID, version)
            }
            var obfuscation: [String: Bool] = [:]
            var obfuscationMembers: [String: [String: Bool]] = [:]
            for (name, config): (String, BuildConfiguration) in [("Debug", .debug), ("Release", .release)] {
                guard case let .object(members)? = value["configurations"]?[name]?["obfuscation"] else { continue }
                var options: [String: Bool] = [:]
                for option in obfuscationOptionNames {
                    options[option] = option == "swiftReflection"
                        ? ((members[option]?.stringValue).map { $0 != "full" } ?? false)
                        : members[option]?.boolValue == true
                }
                obfuscationMembers[config.rawValue] = options
                let hasPlugin: (String) -> Bool = { key in
                    if case let .array(items)? = members[key] {
                        return !items.isEmpty
                    }
                    return false
                }
                obfuscation[config.rawValue] = options.values.contains(true)
                    || members["objcHeaderMap"]?.stringValue != nil
                    || hasPlugin("clangPassPlugins")
                    || hasPlugin("swiftPassPlugins")
            }
            let androidModule = value["android"]?["module"]?.stringValue ?? "app"
            let hasOwnAndroidSigning: Bool = {
                guard method == .gradle else { return false }
                let modDir = URL(fileURLWithPath: canonical).appendingPathComponent(androidModule, isDirectory: true)
                let candidates = [
                    modDir.appendingPathComponent("build.gradle.kts"),
                    modDir.appendingPathComponent("build.gradle"),
                ]
                guard let text = candidates.compactMap({ try? String(contentsOf: $0, encoding: .utf8) }).first else {
                    return false
                }
                let cleaned = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
                    if let range = line.range(of: "//") { return String(line[..<range.lowerBound]) }
                    return String(line)
                }.joined(separator: "\n")
                let hasConfigs = cleaned.contains("signingConfigs")
                let assigns = cleaned.contains("signingConfig =")
                    || cleaned.contains("signingConfig=")
                    || cleaned.range(of: #"signingConfig\s+signingConfigs\."#, options: .regularExpression) != nil
                return hasConfigs && assigns
            }()
            return Manifest(
                id: id,
                method: method,
                package: package,
                // the description's own format; absent means a .deb
                isIPA: value["package"]?["format"]?.stringValue == BuildArtifact.ipaFormat,
                obfuscation: obfuscation,
                obfuscationMembers: obfuscationMembers,
                androidKeystoreID: value["android"]?["keystoreID"]?.stringValue,
                hasOwnAndroidReleaseSigning: hasOwnAndroidSigning,
            )
        }.value
    }

    static func setAndroidKeystoreID(_ keystoreID: String?, forProjectNamed name: String) async throws {
        try await Task.detached { () throws in
            guard let root = DataFolder.app.project(named: name),
                  let canonical = CanonicalPath.resolve(root.path),
                  let projects = CanonicalPath.resolve(DataFolder.app.projects.path),
                  canonical == projects + "/" + name,
                  let manifestPath = CanonicalPath.resolve(root.appendingPathComponent("luros-project.json").path),
                  manifestPath == canonical + "/luros-project.json"
            else {
                throw LurosError(.notFound, String(localized: "This project is no longer available."))
            }
            let url = URL(fileURLWithPath: manifestPath)
            var doc = try JSONCoding.decode(JSONValue.self, from: Data(contentsOf: url))
            guard case var .object(rootObj) = doc else {
                throw LurosError(.badRequest, String(localized: "Invalid project manifest."))
            }
            var androidObj: [String: JSONValue]
            if case let .object(existing)? = rootObj["android"] {
                androidObj = existing
            } else {
                androidObj = [:]
            }
            if let keystoreID, !keystoreID.isEmpty {
                androidObj["keystoreID"] = .string(keystoreID)
            } else {
                androidObj.removeValue(forKey: "keystoreID")
            }
            rootObj["android"] = .object(androidObj)
            doc = .object(rootObj)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(doc)
            try data.write(to: url, options: .atomic)
        }.value
    }
}
