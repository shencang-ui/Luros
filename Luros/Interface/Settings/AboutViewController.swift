import LurosCore
import SnapKit
import UIKit

/// Settings ▸ About: the icon, the slogan beneath it, and what names this
/// build — its version, the licences of what it carries, and its logs.
///
/// The header is the table's own: a centred `AppIconView` over one line of
/// the slogan in secondary text, sized to the table's width so a rotation or
/// a larger text size lays it out again.
final class AboutViewController: UITableViewController {
    private enum Row: Int, CaseIterable {
        /// This build's version and build number, read-only.
        case version
        case checkForUpdates
        case sourceCode
        case licenses
        case logs
    }

    private static let repositoryURL = URL(string: "https://github.com/1103945342/Luros")!
    private static let repositoryDisplayText = "github.com/1103945342/Luros"

    private enum UpdateRowState {
        case idle
        case checking
        case upToDate
        case available(AppUpdateRelease)
        case failed(String)
    }

    private var updateState: UpdateRowState = .idle
    private var checkTask: Task<Void, Never>?

    /// Luros · A loom in your palm — the hand makes the thing.
    private static let slogan = String(localized: "Luros · A loom in your palm")

    private lazy var header: UIView = {
        let view = UIView()
        let icon = AppIconView()
        icon.isAccessibilityElement = false
        let line = UILabel()
        line.text = Self.slogan
        line.font = .preferredFont(forTextStyle: .subheadline)
        line.adjustsFontForContentSizeCategory = true
        line.textColor = .secondaryLabel
        line.textAlignment = .center
        line.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [icon, line])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 14
        view.addSubview(stack)
        stack.snp.makeConstraints { make in
            make.centerX.equalToSuperview()
            make.top.equalToSuperview().offset(24)
            make.bottom.equalToSuperview().offset(-24)
            make.leading.greaterThanOrEqualToSuperview().offset(24)
            make.trailing.lessThanOrEqualToSuperview().offset(-24)
        }
        return view
    }()

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "About")
        navigationItem.backButtonDisplayMode = .minimal
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "about")
        tableView.tableHeaderView = header
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutHeader()
    }

    /// The header takes the table's width and the height its one stack needs;
    /// only a change of either rewrites it, so scrolling never fights it.
    private func layoutHeader() {
        let width = tableView.bounds.width
        guard width > 0 else { return }
        let fitting = header.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel,
        )
        guard abs(header.frame.width - width) > 0.5 || abs(header.frame.height - fitting.height) > 0.5 else {
            return
        }
        header.frame = CGRect(x: 0, y: 0, width: width, height: fitting.height)
        tableView.tableHeaderView = header
    }

    // MARK: - The table

    override func numberOfSections(in _: UITableView) -> Int {
        1
    }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        Row.allCases.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "about", for: indexPath)
        guard let row = Row(rawValue: indexPath.row) else { return cell }
        var content = UIListContentConfiguration.valueCell()
        cell.accessoryType = .disclosureIndicator
        cell.accessoryView = nil
        cell.selectionStyle = .default
        switch row {
        case .version:
            let info = Bundle.main.infoDictionary
            let version = info?["CFBundleShortVersionString"] as? String ?? "?"
            let build = info?["CFBundleVersion"] as? String ?? "?"
            content.text = String(localized: "Version")
            content.secondaryText = "\(version) (\(build))"
            content.leadingGlyph(.version)
            cell.accessoryType = .none
            cell.selectionStyle = .none
        case .checkForUpdates:
            content.text = String(localized: "Check for Updates")
            content.leadingGlyph(.update)
            switch updateState {
            case .idle:
                content.secondaryText = nil
            case .checking:
                content.secondaryText = String(localized: "Checking…")
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
                cell.selectionStyle = .none
            case .upToDate:
                content.secondaryText = String(localized: "Up to Date")
                cell.accessoryType = .none
            case let .available(release):
                content.secondaryText = "v\(release.version)"
                content.secondaryTextProperties.color = view.tintColor
            case .failed:
                content.secondaryText = String(localized: "Check Failed")
            }
        case .sourceCode:
            content.text = String(localized: "Source Code")
            content.secondaryText = Self.repositoryDisplayText
            content.leadingGlyph(.sourceCode)
        case .licenses:
            content.text = String(localized: "Open Source Licenses")
            content.leadingGlyph(.licenses)
        case .logs:
            content.text = String(localized: "Logs")
            content.leadingGlyph(.logs)
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        guard let row = Row(rawValue: indexPath.row) else { return false }
        if row == .version { return false }
        if row == .checkForUpdates, case .checking = updateState { return false }
        return true
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch Row(rawValue: indexPath.row) {
        case .checkForUpdates: handleCheckForUpdatesTap()
        case .sourceCode: UIApplication.shared.open(Self.repositoryURL)
        case .licenses: navigationController?.pushViewController(LicensesViewController(), animated: true)
        case .logs: navigationController?.pushViewController(LogsController(), animated: true)
        case .version, .none: break
        }
    }

    override func tableView(
        _: UITableView,
        contextMenuConfigurationForRowAt indexPath: IndexPath,
        point _: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard Row(rawValue: indexPath.row) == .sourceCode else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            let openAction = UIAction(
                title: String(localized: "Open in Browser"),
                image: UIImage(systemName: "safari")
            ) { _ in
                UIApplication.shared.open(Self.repositoryURL)
            }
            let copyAction = UIAction(
                title: String(localized: "Copy Link"),
                image: UIImage(systemName: "doc.on.doc")
            ) { _ in
                UIPasteboard.general.string = Self.repositoryURL.absoluteString
            }
            return UIMenu(children: [openAction, copyAction])
        }
    }

    private func handleCheckForUpdatesTap() {
        switch updateState {
        case .checking:
            return
        case let .available(release):
            presentUpdateSheet(for: release)
            return
        case .idle, .upToDate, .failed:
            break
        }

        updateState = .checking
        reloadUpdateRow()
        checkTask?.cancel()
        checkTask = Task { @MainActor [weak self] in
            let result = await AppUpdateManager.shared.checkForUpdates()
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .upToDate:
                self.updateState = .upToDate
                self.reloadUpdateRow()
            case let .available(release):
                self.updateState = .available(release)
                self.reloadUpdateRow()
                self.presentUpdateSheet(for: release)
            case let .failed(message):
                self.updateState = .failed(message)
                self.reloadUpdateRow()
                let alert = UIAlertController(
                    title: String(localized: "Update Check Failed"),
                    message: message,
                    preferredStyle: .alert
                )
                alert.addAction(UIAlertAction(title: String(localized: "Done"), style: .default))
                self.present(alert, animated: true)
            }
        }
    }

    private func reloadUpdateRow() {
        let indexPath = IndexPath(row: Row.checkForUpdates.rawValue, section: 0)
        if tableView.numberOfRows(inSection: 0) > indexPath.row {
            tableView.reloadRows(at: [indexPath], with: .none)
        }
    }

    private func presentUpdateSheet(for release: AppUpdateRelease) {
        let sheet = AppUpdateSheetController(release: release)
        let nav = UINavigationController(rootViewController: sheet)
        if let presentation = nav.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        present(nav, animated: true)
    }

    deinit {
        checkTask?.cancel()
    }
}
