import Darwin
import LurosCore
import LurosProtocol
import Then
import UIKit

/// One release build for one distribution target, started as the page
/// opens: its stages while it runs, then Distribute for the one `.deb` it
/// made, or Retry. Distribute is the page's prominent action, and its menu
/// keeps the ways out apart: Share Package hands the file to the share
/// sheet, Publish to Repository adds it to the linked package repository
/// and pushes it, or, with none linked, opens Settings ▸ Git, where
/// Publishing creates or links one, and Publish to GitHub Release puts it
/// on the release of its version on the project's GitHub repository. A
/// workspace's build runs its own script, and what the build finds in the
/// package it wrote (a placeholder identifier, a version packaged before,
/// another package for the other target) is listed under the outcome. The
/// `…` menu holds the build's whole log and, once the package is ready,
/// the same choices.
@MainActor
final class DistributionBuildController: TableController {
    private enum Stage: Int {
        case preparing, compiling, running, packaging, verifying, readyToDistribute

        /// luros-build's own stages, or a workspace's script's
        /// (`ExternalBuild`: `script`, then `verify`).
        static func stages(for method: ProjectBuildMethod) -> [Stage] {
            method == .script ? [.preparing, .running, .verifying, .readyToDistribute] : [.preparing, .compiling, .packaging, .verifying, .readyToDistribute]
        }

        var title: String {
            switch self {
            case .preparing: String(localized: "Preparing")
            case .compiling: String(localized: "Compiling")
            case .running: String(localized: "Running Build Script")
            case .packaging: String(localized: "Packaging")
            case .verifying: String(localized: "Verifying Package")
            case .readyToDistribute: String(localized: "Ready to Distribute")
            }
        }

        init(event: String) {
            switch event {
            case "check": self = .preparing
            case "script": self = .running
            case "package": self = .packaging
            case "verify": self = .verifying
            default: self = .compiling
            }
        }
    }

    private enum Section: Hashable {
        case progress, outcome, log
    }

    private enum Row: Hashable {
        case stage(Stage), outcome, finding(Int), install, liveLog, resources
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String?
        var secondaryText: String?
    }

    private let projectName: String
    private let target: BuildBootstrap
    private let method: ProjectBuildMethod
    /// What the build is made for: an `.ipa` has no bootstrap to choose
    /// between, so it is chosen in Debug or Release.
    private let configuration: BuildConfiguration
    /// Whether the build makes one app as an `.ipa`, which this page can
    /// put on the device; a package is the installer's business.
    private let isIPA: Bool
    @objc private dynamic var installStatus: String?
    private var installWork: Task<Void, Never>?
    private var stage = Stage.preparing
    private var artifact: BuildArtifact?
    /// The build's `distribution.*` warnings about the package it wrote.
    private var findings: [ProjectDiagnostic] = []
    private var work: Task<Void, Never>?
    @objc private dynamic var outcome: String?
    private var finishedState: TaskState?
    private lazy var stepCells = Dictionary(uniqueKeysWithValues: Stage.stages(for: method).map { ($0, TaskStepCell(stage: String($0.rawValue))) })
    private lazy var liveLogCell = LiveBuildLogCell()
    private lazy var resourceCell = BuildResourceCell()
    private var resourceMonitor = DeviceResourceSampler()
    private var resourceTimer: Timer?
    private var logLines: [String] = []
    private var logRefreshPending = false
    @objc private dynamic weak var logPage: TaskLogController?
    private var dataSource: TableDataSource<Section, Row, RowContent>!
    /// While the package is read back for Share Package or Publish to
    /// Repository: neither starts again until it is done.
    @objc private dynamic var isPreparingPackage = false {
        didSet { distributeButton.isEnabled = !isPreparingPackage }
    }

    /// The menus read the page as they open, so neither is rebuilt when the
    /// build ends or a package is being read back.
    @objc private dynamic lazy var distributeButton: UIBarButtonItem = .init(
        title: String(localized: "Distribute"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            completion(distributionActions(anchor: distributeButton))
        }]),
    ).then {
        // iOS 26's prominent style (the same value), a bold title before it
        $0.style = .done
    }

    @objc private dynamic lazy var moreButton = UIBarButtonItem(
        image: UIImage(systemName: "ellipsis"),
        menu: UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self?.moreMenuElements() ?? [])
        }]),
    ).then { $0.accessibilityLabel = String(localized: "More") }

    /// Distribute's choices once there is a package, then the log.
    @objc private dynamic func moreMenuElements() -> [UIMenuElement] {
        var elements: [UIMenuElement] = []
        if artifact != nil, work == nil {
            elements.append(UIMenu(options: .displayInline, children: distributionActions(anchor: moreButton)))
        }
        elements.append(UIAction(title: String(localized: "Build Log"), image: UIImage(systemName: "doc.plaintext")) { [weak self] _ in
            self?.openLog()
        })
        return elements
    }

    /// Share Package and Publish to Repository; an `.ipa` is only shared,
    /// since a package repository takes no app. The share sheet points at
    /// `anchor`, the item whose menu they were chosen from.
    @objc private dynamic func distributionActions(anchor: UIBarButtonItem) -> [UIMenuElement] {
        let attributes: UIMenuElement.Attributes = isPreparingPackage ? .disabled : []
        let shareTitle: String = if artifact?.isIPA == true {
            String(localized: "Share .ipa")
        } else if artifact?.isAPK == true {
            String(localized: "Share .apk")
        } else {
            String(localized: "Share Package")
        }
        let share = UIAction(
            title: shareTitle,
            image: UIImage(systemName: "square.and.arrow.up"),
            attributes: attributes,
        ) { [weak self, weak anchor] _ in
            guard let anchor else { return }
            self?.sharePackage(from: anchor)
        }
        if artifact?.isAPK == true {
            let wirelessInstall = UIAction(
                title: String(localized: "Install via Wireless ADB"),
                image: UIImage(systemName: "wifi"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.installAPKViaADB()
            }
            return [share, wirelessInstall]
        }
        guard artifact?.isIPA != true else { return [share] }
        return [
            share,
            UIAction(
                title: String(localized: "Publish to Repository"),
                image: UIImage(systemName: "shippingbox"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publish()
            },
            UIAction(
                title: String(localized: "Publish to GitHub Release"),
                image: UIImage(systemName: "tag"),
                attributes: attributes,
            ) { [weak self] _ in
                self?.publishRelease()
            },
        ]
    }

    init(
        projectName: String,
        target: BuildBootstrap,
        method: ProjectBuildMethod,
        configuration: BuildConfiguration = .release,
        isIPA: Bool = false,
    ) {
        self.projectName = projectName
        self.target = target
        self.method = method
        self.configuration = configuration
        self.isIPA = isIPA
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:target:method:configuration:isIPA:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = (isIPA || method == .gradle)
            ? (configuration == .debug ? String(localized: "Debug") : String(localized: "Release"))
            : target.rawValue
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Build")
        dataSource = TableDataSource(
            tableView: tableView,
            identifier: { $0.row },
        ) { [weak self] tableView, indexPath, content in
            if case let .stage(stage) = content.row {
                return self?.stepCells[stage]
            }
            if content.row == .liveLog {
                return self?.liveLogCell
            }
            if content.row == .resources {
                return self?.resourceCell
            }
            let cell = tableView.dequeueReusableCell(withIdentifier: "Build", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.headerTitle = { section in
            switch section {
            case .progress: String(localized: "Steps")
            case .outcome: nil
            case .log: String(localized: "Build Log")
            }
        }
        start()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        startResourceMonitoring()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopResourceMonitoring()
    }

    private func startResourceMonitoring() {
        stopResourceMonitoring()
        resourceCell.update(resourceMonitor.sample())
        resourceTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.resourceCell.update(self.resourceMonitor.sample())
            }
        }
    }

    private func stopResourceMonitoring() {
        resourceTimer?.invalidate()
        resourceTimer = nil
    }

    // MARK: - Rows

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content: UIListContentConfiguration = switch value.row {
        case .finding: .explanatoryCell()
        default: .stackedValueCell()
        }
        content.text = value.text
        content.secondaryText = value.secondaryText
        content.secondaryTextProperties.color = .secondaryLabel
        cell.accessoryView = nil
        cell.selectionStyle = .none
        cell.isAccessibilityElement = true
        cell.accessibilityTraits = .staticText
        cell.accessibilityValue = nil
        switch value.row {
        case .stage, .liveLog, .resources:
            break
        case .outcome:
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
            if finishedState == .failed || finishedState == .cancelled {
                content.image = UIImage(systemName: finishedState == .cancelled ? "stop.circle.fill" : "exclamationmark.triangle.fill")
                content.imageProperties.tintColor = finishedState == .cancelled ? .secondaryLabel : .systemRed
            }
        case .finding:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.textProperties.numberOfLines = 0
            content.secondaryTextProperties.numberOfLines = 0
        case .install:
            content.textProperties.numberOfLines = 0
            content.textProperties.color = .secondaryLabel
        }
        cell.contentConfiguration = content
        cell.accessibilityLabel = [value.text, value.secondaryText].compactMap { $0 }.joined(separator: ", ")
    }

    @objc private dynamic func updateRows() {
        for item in Stage.stages(for: method) {
            let state: EnvironmentTaskProgress.StageState = if finishedState == .succeeded || item.rawValue < stage.rawValue {
                .done
            } else if item == stage {
                finishedState == nil ? .running(nil) : .failed
            } else {
                .pending
            }
            let status: String = switch state {
            case .done: String(localized: "Completed")
            case .running: String(localized: "In Progress")
            case .failed: finishedState == .cancelled ? String(localized: "Stopped") : String(localized: "Failed")
            default: finishedState == nil ? String(localized: "Waiting") : String(localized: "Not Started")
            }
            stepCells[item]?.show(state, status: status, animated: tableView.window != nil && !UIAccessibility.isReduceMotionEnabled, title: item.title)
        }
        var sections: [(Section, [RowContent])] = [
            (.progress, Stage.stages(for: method).map { item in
                RowContent(
                    row: .stage(item),
                    text: item.title,
                )
            }),
        ]
        if let outcome {
            let title = switch finishedState {
            case .succeeded: String(localized: "Completed")
            case .cancelled: String(localized: "Stopped")
            default: String(localized: "Failed")
            }
            var rows: [RowContent] = finishedState == .succeeded ? [] : [RowContent(row: .outcome, text: title, secondaryText: EnvironmentTaskProgress.readableDetail(outcome))]
            rows += findings.indices.map { index in
                RowContent(
                    row: .finding(index),
                    text: DistributionAdvice.title(of: findings[index]),
                    secondaryText: DistributionAdvice.advice(for: findings[index]),
                )
            }
            if let installStatus {
                rows.append(RowContent(row: .install, text: installStatus))
            }
            if !rows.isEmpty {
                sections.append((.outcome, rows))
            }
        }
        sections.append((.log, [RowContent(row: .liveLog), RowContent(row: .resources)]))
        dataSource.update(sections, reconfigure: true)
    }

    @objc private dynamic func updateNavigation() {
        let running = work != nil
        navigationController?.isModalInPresentation = running
        navigationItem.hidesBackButton = running
        let primary: UIBarButtonItem = if running {
            UIBarButtonItem(
                title: String(localized: "Stop"),
                primaryAction: UIAction { [weak self] _ in self?.work?.cancel() },
            )
        } else if artifact != nil {
            distributeButton
        } else {
            UIBarButtonItem(
                title: String(localized: "Retry"),
                primaryAction: UIAction { [weak self] _ in self?.start() },
            )
        }
        // the right bar's items run from the trailing edge in
        navigationItem.rightBarButtonItems = [primary, moreButton]
    }

    // MARK: - The build

    @objc private dynamic func start() {
        guard work == nil else { return }
        artifact = nil
        outcome = nil
        finishedState = nil
        findings = []
        installStatus = nil
        stage = .preparing
        logLines = []
        liveLogCell.update([])
        logPage?.update(logLines)
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let id = try await DistributionProject.id(named: projectName)
                try Task.checkCancellation()
                artifact = try await build(projectID: id)
                finishedState = .succeeded
                outcome = if artifact?.isIPA == true {
                    String(localized: "The .ipa is ready to share and sign for a device.")
                } else if artifact?.isAPK == true {
                    String(localized: "The .apk is ready to share or install via Wireless ADB.")
                } else {
                    String(localized: "The package is ready to export.")
                }
                StarPrompt.buildsCompleted(1, from: self)
            } catch is CancellationError {
                finishedState = .cancelled
                outcome = String(localized: "Distribution stopped. You can try again.")
            } catch {
                finishedState = .failed
                outcome = error.readableMessage
            }
            work = nil
            updateNavigation()
            updateRows()
            if finishedState == .succeeded, isIPA, artifact != nil, presentedViewController == nil {
                askToInstall()
            }
        }
        updateNavigation()
        updateRows()
    }

    private func installAPKViaADB() {
        guard let artifact else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await LurosService.app.androidInstallAPK(artifactID: artifact.artifactID)
                await MainActor.run {
                    let alert = UIAlertController(
                        title: String(localized: "Installed on Android"),
                        message: "\(result.serial)\n\(result.output)",
                        preferredStyle: .alert,
                    )
                    alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
                    self.present(alert, animated: true)
                }
            } catch {
                await MainActor.run {
                    let alert = UIAlertController(
                        title: String(localized: "Wireless ADB Install Failed"),
                        message: error.readableMessage,
                        preferredStyle: .alert,
                    )
                    alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
                    self.present(alert, animated: true)
                }
            }
        }
    }

    private func build(projectID: String) async throws -> BuildArtifact {
        let handle = try await LurosService.app.buildStart(
            projectID: projectID,
            configuration: configuration,
            bootstrap: target,
        )
        return try await withTaskCancellationHandler {
            var artifact: BuildArtifact?
            var succeeded = false
            var failure: String?
            for try await event in LurosService.app.events(of: handle) {
                try Task.checkCancellation()
                record(event)
                if event.kind == "stage", let name = event.payload?["stage"]?.stringValue {
                    let next = Stage(event: name)
                    if next != stage {
                        stage = next
                        updateRows()
                    }
                } else if event.kind == "artifact" {
                    // persisted-read: a live task event, not saved data
                    artifact = try event.payload?.decode(BuildArtifact.self)
                } else if event.kind == "diagnostic",
                          let finding = try? event.payload?.decode(ProjectDiagnostic.self),
                          finding.code.hasPrefix("distribution.")
                {
                    findings.append(finding)
                } else if event.kind == TaskEvent.stateKind {
                    succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                    failure = event.payload?["message"]?.stringValue
                }
            }
            try Task.checkCancellation()
            guard succeeded, let artifact, artifact.isAPK || artifact.bootstrap == target.rawValue else {
                throw LurosError(
                    .internal,
                    failure ?? (method == .script
                        ? String(localized: "The package could not be built. Check the build script’s log and try again.")
                        : method == .gradle
                        ? String(localized: "The APK could not be built. Check the Gradle build log and try again.")
                        : String(localized: "The package could not be built. Check the project’s build description and try again.")),
                )
            }
            return artifact
        } onCancel: {
            Task { try? await LurosService.app.buildCancel(taskID: handle.taskID) }
        }
    }

    // MARK: - Installing the app

    /// Asked once the build has made an `.ipa`: the app can go on this
    /// device from here, the file being signed by the host as it installs.
    private func askToInstall() {
        guard installWork == nil, presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: String(localized: "Install on This Device?"),
            message: nil,
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Not Now"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Install"), style: .default) { [weak self] _ in
            self?.install()
        })
        present(alert, animated: true)
    }

    /// The host unpacks the `.ipa`, signs it with the bootstrap's `ldid`
    /// and registers it through the bundled icli registrar, so the app appears on the Home
    /// Screen; its task's own outcome is what the row below says.
    @objc private dynamic func install() {
        guard installWork == nil, let artifact else { return }
        installStatus = String(localized: "Installing…")
        updateRows()
        installWork = Task { [weak self] in
            guard let self else { return }
            var failure: String?
            var succeeded = false
            do {
                let handle = try await LurosService.app.installPackage(
                    artifactID: artifact.artifactID,
                    digest: artifact.digest,
                )
                for try await event in LurosService.app.events(of: handle) {
                    if event.kind == TaskEvent.stateKind {
                        succeeded = event.payload?["state"]?.stringValue == TaskState.succeeded.rawValue
                        failure = event.payload?["message"]?.stringValue
                    }
                }
            } catch {
                failure = error.readableMessage
            }
            installStatus = succeeded
                ? String(localized: "Installed. Open it from the Home Screen.")
                : failure ?? String(localized: "The app could not be installed.")
            installWork = nil
            updateRows()
        }
    }

    /// The build's own words for the log: its stages, log lines and
    /// diagnostics, and how it ended.
    private func record(_ event: TaskEvent) {
        let line: String? = switch event.kind {
        case "stage": event.payload?["stage"]?.stringValue.map { "▸ " + $0 }
        case "log": event.payload?["line"]?.stringValue
        case "diagnostic": event.payload?["message"]?.stringValue
        case TaskEvent.stateKind:
            [event.payload?["state"]?.stringValue, event.payload?["message"]?.stringValue]
                .compactMap { $0 }.joined(separator: ": ")
        default: nil
        }
        guard let line else { return }
        logLines.append(line)
        logPage?.update(logLines)
        scheduleLiveLogRefresh()
    }

    /// Coalesces rapid compiler/Gradle log bursts to at most 10 updates/sec
    /// so the inline log stays smooth without competing with the build.
    private func scheduleLiveLogRefresh() {
        guard !logRefreshPending else { return }
        logRefreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.logRefreshPending = false
            self.liveLogCell.update(self.logLines)
        }
    }

    @objc private dynamic func openLog() {
        let page = TaskLogController(lines: logLines)
        logPage = page
        navigationController?.pushViewController(page, animated: true)
    }

    /// The package this build made, as sharing and publishing take it.
    private var item: DistributionPublishing.Item? {
        guard let artifact, artifact.isAPK || artifact.bootstrap == target.rawValue else { return nil }
        return DistributionPublishing.Item(
            path: artifact.path,
            digest: artifact.digest,
            packageID: artifact.packageID,
            version: artifact.version,
            bootstrap: target,
        )
    }

    @objc private dynamic func sharePackage(from anchor: UIBarButtonItem) {
        guard let item, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.share(item, from: self, anchor: anchor)
            isPreparingPackage = false
        }
    }

    @objc private dynamic func publish() {
        guard let item, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.publish([item], from: self)
            isPreparingPackage = false
        }
    }

    /// This build's one package as a GitHub Release; the other target's
    /// joins the release when it is published from its own build page, or
    /// both from the distribution page.
    @objc private dynamic func publishRelease() {
        guard let item, work == nil, !isPreparingPackage else { return }
        isPreparingPackage = true
        Task { [weak self] in
            guard let self else { return }
            await DistributionPublishing.release([item], projectName: projectName, from: self)
            isPreparingPackage = false
        }
    }
}

/// Embedded live monospace log viewer shown directly below the distribution
/// build stages for both iOS and Android builds. Keeps the trailing 250 lines
/// rendered in a compact scrollable viewport and auto-follows the end unless
/// the user scrolls up to inspect earlier output.
private final class LiveBuildLogCell: UITableViewCell {
    private static let maxDisplayedLines = 250
    private let textView = UITextView()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        isAccessibilityElement = false

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.isEditable = false
        textView.isSelectable = true
        textView.alwaysBounceVertical = true
        textView.backgroundColor = .clear
        textView.font = .monospacedSystemFont(
            ofSize: max(11, UIFont.preferredFont(forTextStyle: .caption2).pointSize),
            weight: .regular,
        )
        textView.textColor = .secondaryLabel
        textView.textContainerInset = UIEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        textView.textContainer.lineFragmentPadding = 0
        textView.text = String(localized: "Waiting for build output…")
        textView.accessibilityLabel = String(localized: "Build Log")

        contentView.addSubview(textView)
        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: contentView.topAnchor),
            textView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            textView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            textView.heightAnchor.constraint(equalToConstant: 240),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    func update(_ lines: [String]) {
        guard !lines.isEmpty else {
            textView.text = String(localized: "Waiting for build output…")
            textView.textColor = .secondaryLabel
            return
        }
        let distanceFromBottom = textView.contentSize.height - (textView.contentOffset.y + textView.bounds.height)
        let shouldFollow = !textView.isTracking && !textView.isDecelerating && distanceFromBottom <= 36

        let tail = lines.count > Self.maxDisplayedLines
            ? Array(lines.suffix(Self.maxDisplayedLines))
            : lines
        textView.textColor = .label
        textView.text = tail.joined(separator: "\n")

        if shouldFollow {
            textView.layoutIfNeeded()
            let maxOffsetY = max(0, textView.contentSize.height - textView.bounds.height)
            textView.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
        }
    }
}

/// Live system-wide CPU and memory sampler using Mach host statistics
/// (`HOST_CPU_LOAD_INFO` + `HOST_VM_INFO64`), zero heap allocation per tick.
private struct DeviceResourceSample {
    let cpuFraction: Double?
    let memoryUsedBytes: UInt64
    let memoryTotalBytes: UInt64

    var memoryFraction: Double {
        guard memoryTotalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(memoryUsedBytes) / Double(memoryTotalBytes)))
    }
}

private struct DeviceResourceSampler {
    private var previousTicks: (user: UInt32, system: UInt32, idle: UInt32, nice: UInt32)?

    mutating func sample() -> DeviceResourceSample {
        let cpu = sampleCPU()
        let (used, total) = sampleMemory()
        return DeviceResourceSample(
            cpuFraction: cpu,
            memoryUsedBytes: used,
            memoryTotalBytes: total,
        )
    }

    private mutating func sampleCPU() -> Double? {
        var load = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &load) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let current = (load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3)
        defer { previousTicks = current }
        guard let prev = previousTicks else { return nil }
        let dUser = UInt64(current.0 &- prev.user)
        let dSys = UInt64(current.1 &- prev.system)
        let dIdle = UInt64(current.2 &- prev.idle)
        let dNice = UInt64(current.3 &- prev.nice)
        let total = dUser + dSys + dIdle + dNice
        guard total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(dUser + dSys + dNice) / Double(total)))
    }

    private func sampleMemory() -> (used: UInt64, total: UInt64) {
        let total = ProcessInfo.processInfo.physicalMemory
        var vm = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &vm) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, total) }
        let pageSize = UInt64(vm_kernel_page_size)
        let internalPages = UInt64(vm.internal_page_count)
        let purgeablePages = UInt64(vm.purgeable_count)
        let appPages = internalPages > purgeablePages ? (internalPages - purgeablePages) : 0
        let wiredPages = UInt64(vm.wire_count)
        let compressedPages = UInt64(vm.compressor_page_count)
        let used = min(total, (appPages + wiredPages + compressedPages) * pageSize)
        return (used, total)
    }
}

/// Compact live CPU & Memory gauge row placed directly beneath the inline
/// build log. Updates in place once per second without diffing the table.
private final class BuildResourceCell: UITableViewCell {
    private let cpuValueLabel = UILabel()
    private let cpuBar = UIProgressView(progressViewStyle: .default)
    private let memValueLabel = UILabel()
    private let memBar = UIProgressView(progressViewStyle: .default)

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "System Resources")
        accessibilityTraits = .updatesFrequently

        let cpuColumn = makeMetricColumn(
            symbol: "cpu",
            title: String(localized: String.LocalizationValue("CPU")),
            valueLabel: cpuValueLabel,
            progressBar: cpuBar,
        )
        let memColumn = makeMetricColumn(
            symbol: "memorychip",
            title: String(localized: String.LocalizationValue("RAM")),
            valueLabel: memValueLabel,
            progressBar: memBar,
        )

        let stack = UIStackView(arrangedSubviews: [cpuColumn, memColumn])
        stack.axis = .horizontal
        stack.spacing = 16
        stack.distribution = .fillEqually
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    private func makeMetricColumn(
        symbol: String,
        title: String,
        valueLabel: UILabel,
        progressBar: UIProgressView,
    ) -> UIView {
        let icon = UIImageView(image: UIImage(systemName: symbol))
        icon.tintColor = .secondaryLabel
        icon.contentMode = .scaleAspectFit
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
        ])

        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = .preferredFont(forTextStyle: .caption1)
        titleLabel.textColor = .secondaryLabel
        titleLabel.setContentHuggingPriority(.required, for: .horizontal)

        valueLabel.font = .monospacedDigitSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize,
            weight: .medium,
        )
        valueLabel.textColor = .label
        valueLabel.textAlignment = .right
        valueLabel.adjustsFontSizeToFitWidth = true
        valueLabel.minimumScaleFactor = 0.8
        valueLabel.text = "—"

        let header = UIStackView(arrangedSubviews: [icon, titleLabel, valueLabel])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = 4

        progressBar.trackTintColor = .systemFill
        progressBar.progress = 0
        progressBar.layer.cornerRadius = 2
        progressBar.clipsToBounds = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.heightAnchor.constraint(equalToConstant: 4).isActive = true

        let col = UIStackView(arrangedSubviews: [header, progressBar])
        col.axis = .vertical
        col.spacing = 6
        return col
    }

    func update(_ sample: DeviceResourceSample) {
        let cpuText: String
        if let cpu = sample.cpuFraction {
            let pct = Int((cpu * 100).rounded())
            cpuText = "\(pct)%"
            cpuBar.setProgress(Float(cpu), animated: true)
            cpuBar.progressTintColor = Self.tint(for: cpu, warn: 0.65, critical: 0.85)
        } else {
            cpuText = "—"
            cpuBar.setProgress(0, animated: false)
            cpuBar.progressTintColor = .systemGreen
        }
        cpuValueLabel.text = cpuText

        let memFrac = sample.memoryFraction
        let usedGB = Double(sample.memoryUsedBytes) / 1_073_741_824.0
        let totalGB = Double(sample.memoryTotalBytes) / 1_073_741_824.0
        let memText = String(format: "%.1f / %.1f GB", usedGB, totalGB)
        memValueLabel.text = memText
        memBar.setProgress(Float(memFrac), animated: true)
        memBar.progressTintColor = Self.tint(for: memFrac, warn: 0.65, critical: 0.82)

        accessibilityValue = "\(String(localized: String.LocalizationValue("CPU"))) \(cpuText), \(String(localized: String.LocalizationValue("RAM"))) \(memText)"
    }

    private static func tint(for fraction: Double, warn: Double, critical: Double) -> UIColor {
        if fraction >= critical { return .systemRed }
        if fraction >= warn { return .systemOrange }
        return .systemGreen
    }
}
