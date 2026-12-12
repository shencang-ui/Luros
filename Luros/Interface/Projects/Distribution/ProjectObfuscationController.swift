import LurosCore
import LurosProtocol
import UIKit

/// Every obfuscation option a configuration has, each with its own switch,
/// rather than one switch that writes the whole preset. The first row is that
/// preset: it turns on every option the project can use, and the options
/// below it move on their own, so a project can keep string encryption but
/// drop the mixed boolean-arithmetic rewrite, or add one option to a preset
/// that was set from here.
///
/// Each switch writes `configurations.<configuration>.obfuscation` through
/// `AppOperation.projectConfigureObfuscation`, and the page reads the
/// manifest again afterwards, so what it shows is what the next build reads.
@MainActor
final class ProjectObfuscationController: TableController {
    private enum Section: Hashable {
        case master, options
    }

    private enum Row: Hashable {
        case all
        case option(String)
    }

    private struct RowContent: Equatable {
        var row: Row
        var text: String
        var isOn: Bool
        var enabled = true
    }

    private let projectName: String
    private let configuration: BuildConfiguration
    private var projectID: String?
    /// Each option's state, by the name it has in `obfuscation`.
    private var members: [String: Bool] = [:]
    /// While a switch is being written to the manifest.
    @objc private dynamic var setting = false
    private var dataSource: TableDataSource<Section, Row, RowContent>!
    private var loadTask: Task<Void, Never>?

    /// The options this page writes, in the order it lists them.
    private static let optionNames = [
        "stringEncryption", "bogusControlFlow", "instructionSubstitution",
        "autoObjCRename", "deadStrip", "stripAll", "hideInlines",
        "cxxObfusheader", "swiftReflection",
    ]

    /// The members the preset always writes; the first row shows on only
    /// when all of them are.
    private static let presetNames = [
        "deadStrip", "stringEncryption", "bogusControlFlow", "instructionSubstitution",
    ]

    init(projectName: String, configuration: BuildConfiguration) {
        self.projectName = projectName
        self.configuration = configuration
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(projectName:configuration:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Protection Options")
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Option")
        dataSource = TableDataSource(
            tableView: tableView,
            identifier: { $0.row },
        ) { [weak self] tableView, indexPath, content in
            let cell = tableView.dequeueReusableCell(withIdentifier: "Option", for: indexPath)
            self?.configure(cell, value: content)
            return cell
        }
        dataSource.headerTitle = { section in
            switch section {
            case .master: nil
            case .options: String(localized: "Protection Options")
            }
        }
        dataSource.footerTitle = { section in
            switch section {
            case .master:
                String(localized: "Turns on every option this project can use.")
            case .options:
                String(localized: "These options are written to the configuration this page builds, and the project’s build reads them. One the project cannot use is skipped.")
            }
        }
        updateRows()
        reload()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reload()
    }

    // MARK: - Rows

    private func updateRows() {
        let presetOn = Self.presetNames.allSatisfy { members[$0] == true }
        let master = RowContent(
            row: .all,
            text: String(localized: "Enable All Options"),
            isOn: presetOn,
            enabled: !setting,
        )
        let options = Self.optionNames.map { name in
            RowContent(
                row: .option(name),
                text: Self.title(of: name),
                isOn: members[name] == true,
                enabled: !setting,
            )
        }
        dataSource.update([(.master, [master]), (.options, options)], reconfigure: true)
    }

    private static func title(of member: String) -> String {
        switch member {
        case "stringEncryption": String(localized: "String Encryption")
        case "bogusControlFlow": String(localized: "Opaque Branches")
        case "instructionSubstitution": String(localized: "Instruction Substitution")
        case "autoObjCRename": String(localized: "Rename Objective-C Symbols")
        case "deadStrip": String(localized: "Strip Unused Code")
        case "stripAll": String(localized: "Strip All Symbols")
        case "hideInlines": String(localized: "Hide Inline Symbols")
        case "cxxObfusheader": String(localized: "obfusheader.h Macros")
        case "swiftReflection": String(localized: "Hide Swift Type Names")
        default: member
        }
    }

    private func configure(_ cell: UITableViewCell, value: RowContent) {
        var content = UIListContentConfiguration.valueCell()
        content.text = value.text
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        cell.accessoryType = .none
        let toggle = (cell.accessoryView as? (UIControl & LurosToggleControl)) ?? LurosSwitch.make()
        toggle.isOn = value.isOn
        toggle.isEnabled = value.enabled
        // the row's text names the switch, which has no text of its own
        toggle.accessibilityLabel = value.text
        toggle.removeTarget(nil, action: nil, for: .valueChanged)
        toggle.addAction(UIAction { [weak self] _ in
            self?.write(value.row, on: toggle.isOn)
        }, for: .valueChanged)
        cell.accessoryView = toggle
    }

    // MARK: - The manifest

    private func reload() {
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let project = try await DistributionProject.resolve(named: projectName)
                guard !Task.isCancelled else { return }
                projectID = project.id
                members = project.obfuscationMembers[configuration.rawValue] ?? [:]
                updateRows()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                presentNotice(title: "Unable to Read Protection", message: error.readableMessage)
            }
        }
    }

    // MARK: - Writing

    private func write(_ row: Row, on: Bool) {
        guard !setting, let projectID else { return }
        setting = true
        updateRows()
        Task { [weak self] in
            guard let self else { return }
            do {
                let request: ProjectConfigureObfuscationRequest = switch row {
                case .all:
                    .init(projectID: projectID, configuration: configuration, enabled: on)
                case let .option(name):
                    .init(projectID: projectID, configuration: configuration, members: [name: on])
                }
                _ = try await LurosService.app.projectConfigureObfuscation(request)
                setting = false
                reload()
            } catch is CancellationError {
                setting = false
                updateRows()
            } catch {
                setting = false
                updateRows()
                presentNotice(
                    title: "Unable to Change Protection",
                    message: error.readableMessage,
                )
            }
        }
    }
}