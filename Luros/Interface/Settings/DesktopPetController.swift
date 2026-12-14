import AlertController
import UIKit

/// Settings ▸ Desktop Pet: manages the system-wide floating pet HUD, bubble
/// timing, lifecycle strategy, and hot-updatable pets from `1103945342/LurosPets`.
final class DesktopPetController: TableController {
    private enum Section: Hashable, CaseIterable {
        case control
        case behavior
        case appearance
        case installedPets
        case remoteCatalog
    }

    private enum RowID: Hashable {
        case enabled
        case showInApp
        case interactionMode
        case lifecycleMode
        case tapAction
        case edgeDocking
        case lockPosition
        case resetPosition
        case bubbleMode
        case sizeSlider
        case fpsSlider
        case idleOpacitySlider
        case installedAvatar(String)
        case refreshCatalog
        case remoteAvatar(String)
        case catalogEmpty
    }

    private struct Row: Equatable {
        let id: RowID
        var title: String
        var subtitle: String?
        var selected: Bool = false
        var switchOn: Bool? = nil
        var sliderValue: Float? = nil
        var sliderMin: Float = 0
        var sliderMax: Float = 1
        var busy: Bool = false
    }

    private lazy var dataSource = TableDataSource<Section, RowID, Row>(
        tableView: tableView,
        identifier: { $0.id },
    ) { [weak self] table, _, row in
        self?.cell(in: table, row: row)
    }

    private let previewHeader = DesktopPetPreviewHeader()
    private var catalogEntries: [RemotePetCatalogEntry] = []
    private var loadingCatalog = false
    private var catalogStatus: String?
    private var downloadingIDs: Set<String> = []
    private var stateObserver: NSObjectProtocol?

    init() {
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    deinit {
        if let stateObserver {
            NotificationCenter.default.removeObserver(stateObserver)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Desktop Pet")
        navigationItem.backButtonDisplayMode = .minimal

        previewHeader.frame = CGRect(x: 0, y: 0, width: 320, height: 124)
        tableView.tableHeaderView = previewHeader

        stateObserver = NotificationCenter.default.addObserver(
            forName: .lurosPetHUDDidChange,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reloadAll()
            }
        }
        reloadAll()
        refreshCatalog(silent: true)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        PetHUDController.shared.ensureRunningIfEnabled()
        reloadAll()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let width = tableView.bounds.width
        if width > 0, abs(previewHeader.frame.width - width) > 0.5 {
            previewHeader.frame = CGRect(x: 0, y: 0, width: width, height: 124)
            tableView.tableHeaderView = previewHeader
        }
    }

    private func reloadAll() {
        let ctrl = PetHUDController.shared
        previewHeader.configure(
            avatarID: ctrl.avatarID,
            avatarName: PetPackStore.shared.displayName(for: ctrl.avatarID),
            statusText: ctrl.statusText,
            fps: ctrl.settings.fps,
            active: ctrl.state == .running,
        )

        let installed = PetPackStore.shared.allInstalledChoices()
        let installedByID = Dictionary(installed.map { ($0.id, $0) }) { first, _ in first }

        var sections: [(Section, [Row])] = []

        sections.append((.control, [
            Row(
                id: .enabled,
                title: String(localized: "Show Desktop Pet"),
                switchOn: ctrl.isEnabled,
            ),
            Row(
                id: .showInApp,
                title: String(localized: "Show in Luros"),
                switchOn: ctrl.showInApp,
            ),
            Row(
                id: .interactionMode,
                title: String(localized: "Interaction"),
                subtitle: ctrl.interactive
                    ? String(localized: "Interactive")
                    : String(localized: "Pass-Through"),
            ),
            Row(
                id: .lifecycleMode,
                title: String(localized: "Lifecycle"),
                subtitle: ctrl.lifecycleMode.title,
            ),
        ]))

        sections.append((.behavior, [
            Row(
                id: .tapAction,
                title: String(localized: "Tap Action"),
                subtitle: ctrl.tapAction.title,
            ),
            Row(
                id: .edgeDocking,
                title: String(localized: "Edge Docking"),
                switchOn: ctrl.edgeDocking,
            ),
            Row(
                id: .lockPosition,
                title: String(localized: "Lock Position"),
                switchOn: ctrl.lockPosition,
            ),
            Row(
                id: .resetPosition,
                title: String(localized: "Reset Position"),
            ),
        ]))

        let idlePercent = Int(round(ctrl.idleOpacity * 100))
        sections.append((.appearance, [
            Row(
                id: .bubbleMode,
                title: String(localized: "Bubble"),
                subtitle: ctrl.bubbleMode.title,
            ),
            Row(
                id: .sizeSlider,
                title: String(localized: "Size"),
                subtitle: "\(Int(ctrl.settings.size)) pt",
                sliderValue: Float(ctrl.settings.size),
                sliderMin: 32,
                sliderMax: 144,
            ),
            Row(
                id: .fpsSlider,
                title: String(localized: "Frame Rate"),
                subtitle: "\(Int(ctrl.settings.fps)) fps",
                sliderValue: Float(ctrl.settings.fps),
                sliderMin: 4,
                sliderMax: 16,
            ),
            Row(
                id: .idleOpacitySlider,
                title: String(localized: "Idle Opacity"),
                subtitle: "\(idlePercent)%",
                sliderValue: Float(idlePercent),
                sliderMin: 30,
                sliderMax: 100,
            ),
        ]))

        sections.append((.installedPets, installed.map { choice in
            let subtitle: String = if choice.isBuiltin && choice.hasLocalOverride {
                choice.version.map { "v\($0)" } ?? String(localized: "Built-in")
            } else if choice.isBuiltin {
                String(localized: "Built-in")
            } else {
                choice.version.map { "v\($0)" } ?? String(localized: "Downloaded")
            }
            return Row(
                id: .installedAvatar(choice.id),
                title: choice.name,
                subtitle: subtitle,
                selected: ctrl.avatarID == choice.id,
            )
        }))

        var remoteRows: [Row] = [
            Row(
                id: .refreshCatalog,
                title: loadingCatalog
                    ? String(localized: "Checking…")
                    : String(localized: "Check for Updates"),
                subtitle: catalogStatus,
                busy: loadingCatalog,
            ),
        ]
        if catalogEntries.isEmpty && !loadingCatalog {
            remoteRows.append(Row(
                id: .catalogEmpty,
                title: String(localized: "No Pets Loaded"),
            ))
        } else {
            for entry in catalogEntries {
                let busy = downloadingIDs.contains(entry.id)
                let installedPack = installedByID[entry.id]
                let subtitle: String
                if busy {
                    subtitle = String(localized: "Downloading…")
                } else if let existing = installedPack {
                    if existing.version == entry.version {
                        subtitle = "v\(entry.version)"
                    } else {
                        subtitle = String(localized: "Update · v\(entry.version)")
                    }
                } else {
                    subtitle = "v\(entry.version)"
                }
                remoteRows.append(Row(
                    id: .remoteAvatar(entry.id),
                    title: entry.localizedName,
                    subtitle: subtitle,
                    selected: installedPack?.version == entry.version,
                    busy: busy,
                ))
            }
        }
        sections.append((.remoteCatalog, remoteRows))

        dataSource.headerTitle = { section in
            switch section {
            case .control: String(localized: "Floating HUD")
            case .behavior: String(localized: "Behavior")
            case .appearance: String(localized: "Appearance")
            case .installedPets: String(localized: "Installed")
            case .remoteCatalog: String(localized: "Store")
            }
        }
        dataSource.footerTitle = { _ in nil }
        dataSource.update(sections, reconfigure: true)
    }

    private func cell(in tableView: UITableView, row: Row) -> UITableViewCell {
        if let switchOn = row.switchOn {
            let cell = tableView.dequeueReusableCell(withIdentifier: "pet-switch")
                ?? UITableViewCell(style: .default, reuseIdentifier: "pet-switch")
            var content = UIListContentConfiguration.cell()
            content.text = row.title
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            let toggle = LurosSwitch.reuse(cell.accessoryView)
            toggle.isOn = switchOn
            toggle.accessibilityLabel = row.title
            let rowID = row.id
            toggle.removeTarget(nil, action: nil, for: .valueChanged)
            toggle.addAction(UIAction(identifier: UIAction.Identifier("pet-switch")) { [weak self] action in
                guard let sender = action.sender as? LurosToggleControl else { return }
                self?.switchChanged(rowID, isOn: sender.isOn)
            }, for: .valueChanged)
            cell.accessoryView = toggle
            return cell
        }

        if let sliderVal = row.sliderValue {
            let cell = tableView.dequeueReusableCell(withIdentifier: "pet-slider") as? DesktopPetSliderCell
                ?? DesktopPetSliderCell(style: .default, reuseIdentifier: "pet-slider")
            let rowID = row.id
            let step: Float = switch rowID {
            case .sizeSlider: 2
            case .idleOpacitySlider: 5
            default: 1
            }
            cell.configure(
                title: row.title,
                valueText: row.subtitle ?? "",
                value: sliderVal,
                min: row.sliderMin,
                max: row.sliderMax,
                step: step,
            ) { newValue in
                let ctrl = PetHUDController.shared
                switch rowID {
                case .sizeSlider:
                    var next = ctrl.settings
                    next.size = Double(newValue)
                    ctrl.updateSettings(next, mask: LPFieldMask.size.rawValue)
                case .fpsSlider:
                    var next = ctrl.settings
                    next.fps = Double(newValue)
                    ctrl.updateSettings(next, mask: LPFieldMask.rate.rawValue)
                case .idleOpacitySlider:
                    ctrl.idleOpacity = Double(newValue) / 100.0
                default:
                    break
                }
            }
            return cell
        }

        let cell = tableView.dequeueReusableCell(withIdentifier: "pet-row")
            ?? UITableViewCell(style: .value1, reuseIdentifier: "pet-row")
        var content = UIListContentConfiguration.valueCell()
        content.text = row.title
        content.secondaryText = row.subtitle
        content.secondaryTextProperties.color = .secondaryLabel
        content.textProperties.color = (row.id == .resetPosition || row.id == .refreshCatalog)
            ? .tintColor
            : .label
        cell.contentConfiguration = content
        cell.accessoryView = nil
        cell.selectionStyle = .default
        cell.accessoryType = .none

        switch row.id {
        case .interactionMode, .lifecycleMode, .bubbleMode, .tapAction:
            cell.accessoryType = .disclosureIndicator
        case .installedAvatar:
            cell.accessoryType = row.selected ? .checkmark : .none
        case .refreshCatalog:
            if row.busy {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            }
        case .remoteAvatar:
            if row.busy {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            } else {
                cell.accessoryType = row.selected ? .checkmark : .none
            }
        case .catalogEmpty:
            cell.selectionStyle = .none
        case .resetPosition, .enabled, .showInApp, .edgeDocking, .lockPosition,
             .sizeSlider, .fpsSlider, .idleOpacitySlider:
            break
        }
        return cell
    }

    private func switchChanged(_ id: RowID, isOn: Bool) {
        let ctrl = PetHUDController.shared
        switch id {
        case .enabled: ctrl.setEnabled(isOn)
        case .showInApp: ctrl.showInApp = isOn
        case .edgeDocking: ctrl.edgeDocking = isOn
        case .lockPosition: ctrl.lockPosition = isOn
        default: break
        }
        reloadAll()
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.value(at: indexPath) else { return }

        switch row.id {
        case .interactionMode:
            let picker = SettingChoiceController(
                title: String(localized: "Interaction Mode"),
                options: [
                    String(localized: "Interactive (tap, drag & long-press menu)"),
                    String(localized: "Pass-Through (touches go to app below)"),
                ],
                selected: PetHUDController.shared.interactive ? 0 : 1,
            ) { [weak self] index in
                PetHUDController.shared.setInteractive(index == 0)
                self?.reloadAll()
            }
            navigationController?.pushViewController(picker, animated: true)

        case .lifecycleMode:
            let modes = PetHUDLifecycleMode.allCases
            let picker = SettingChoiceController(
                title: String(localized: "Background Lifecycle"),
                options: modes.map { "\($0.title) — \($0.subtitle)" },
                selected: PetHUDController.shared.lifecycleMode.rawValue,
            ) { [weak self] index in
                if let mode = PetHUDLifecycleMode(rawValue: index) {
                    PetHUDController.shared.lifecycleMode = mode
                    self?.reloadAll()
                }
            }
            navigationController?.pushViewController(picker, animated: true)

        case .bubbleMode:
            let modes = PetHUDBubbleMode.allCases
            let picker = SettingChoiceController(
                title: String(localized: "Mini Bubble Timing"),
                options: modes.map { "\($0.title) — \($0.subtitle)" },
                selected: PetHUDController.shared.bubbleMode.rawValue,
            ) { [weak self] index in
                if let mode = PetHUDBubbleMode(rawValue: index) {
                    PetHUDController.shared.bubbleMode = mode
                    self?.reloadAll()
                }
            }
            navigationController?.pushViewController(picker, animated: true)

        case .tapAction:
            let actions = PetHUDTapAction.allCases
            let picker = SettingChoiceController(
                title: String(localized: "Tap Action"),
                options: actions.map(\.title),
                selected: PetHUDController.shared.tapAction.rawValue,
            ) { [weak self] index in
                if let action = PetHUDTapAction(rawValue: index) {
                    PetHUDController.shared.tapAction = action
                    self?.reloadAll()
                }
            }
            navigationController?.pushViewController(picker, animated: true)

        case .resetPosition:
            PetHUDController.shared.resetPosition()

        case let .installedAvatar(id):
            PetHUDController.shared.selectAvatar(id)
            reloadAll()

        case .refreshCatalog:
            refreshCatalog(silent: false)

        case let .remoteAvatar(id):
            guard let entry = catalogEntries.first(where: { $0.id == id }),
                  !downloadingIDs.contains(id)
            else { return }
            let installed = PetPackStore.shared.allInstalledChoices().first { $0.id == id }
            if let existing = installed, existing.version == entry.version {
                presentUpToDateAlert(for: entry)
            } else {
                installRemotePack(entry)
            }

        case .enabled, .showInApp, .edgeDocking, .lockPosition,
             .sizeSlider, .fpsSlider, .idleOpacitySlider, .catalogEmpty:
            break
        }
    }

    override func tableView(_: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        guard let row = dataSource.value(at: indexPath),
              case let .installedAvatar(id) = row.id
        else { return false }
        return PetPackStore.shared.hasLocalOverride(id: id)
    }

    override func tableView(
        _: UITableView,
        commit editingStyle: UITableViewCell.EditingStyle,
        forRowAt indexPath: IndexPath,
    ) {
        guard editingStyle == .delete,
              let row = dataSource.value(at: indexPath),
              case let .installedAvatar(id) = row.id
        else { return }
        do {
            try PetPackStore.shared.removePack(id: id)
            reloadAll()
        } catch {
            presentError(error)
        }
    }

    private func refreshCatalog(silent: Bool) {
        guard !loadingCatalog else { return }
        loadingCatalog = true
        catalogStatus = nil
        reloadAll()

        Task { [weak self] in
            do {
                let items = try await PetPackStore.shared.fetchCatalog()
                guard let self else { return }
                self.loadingCatalog = false
                self.catalogEntries = items
                self.catalogStatus = String(localized: "\(items.count) pets available")
                self.reloadAll()
            } catch {
                guard let self else { return }
                self.loadingCatalog = false
                self.catalogStatus = silent ? nil : error.localizedDescription
                self.reloadAll()
                if !silent {
                    self.presentError(error)
                }
            }
        }
    }

    private func presentUpToDateAlert(for entry: RemotePetCatalogEntry) {
        let isActive = PetHUDController.shared.avatarID == entry.id
        let alert = UIAlertController(
            title: entry.localizedName,
            message: String(localized: "Already installed at the latest version (v\(entry.version))."),
            preferredStyle: .alert,
        )
        if !isActive {
            alert.addAction(UIAlertAction(title: String(localized: "Use This Pet"), style: .default) { [weak self] _ in
                PetHUDController.shared.selectAvatar(entry.id)
                self?.reloadAll()
            })
        }
        alert.addAction(UIAlertAction(title: String(localized: "Redownload"), style: .default) { [weak self] _ in
            self?.installRemotePack(entry)
        })
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        present(alert, animated: true)
    }

    private func installRemotePack(_ entry: RemotePetCatalogEntry) {
        downloadingIDs.insert(entry.id)
        reloadAll()
        Task { [weak self] in
            do {
                try await PetPackStore.shared.installOrUpdate(entry)
                guard let self else { return }
                self.downloadingIDs.remove(entry.id)
                PetHUDController.shared.selectAvatar(entry.id)
                self.reloadAll()
            } catch {
                guard let self else { return }
                self.downloadingIDs.remove(entry.id)
                self.reloadAll()
                self.presentError(error)
            }
        }
    }

    private func presentError(_ error: Error) {
        let alert = UIAlertController(
            title: String(localized: "Desktop Pet Error"),
            message: error.localizedDescription,
            preferredStyle: .alert,
        )
        alert.addAction(UIAlertAction(title: String(localized: "Close"), style: .default))
        present(alert, animated: true)
    }
}

private final class DesktopPetLayerView: UIView {
    let petLayer = LPNewPreviewLayer()
    var onGeometryChanged: (() -> Void)?
    private var lastSize: CGSize = .zero
    private var lastScale: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        petLayer.frame = CGRect(x: 0, y: 0, width: 72, height: 72)
        petLayer.contentsScale = UIScreen.main.scale
        layer.addSublayer(petLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncLayerGeometry()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        syncLayerGeometry()
    }

    private func syncLayerGeometry() {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if bounds.width > 0, bounds.height > 0 {
            petLayer.frame = bounds
        }
        petLayer.contentsScale = scale
        CATransaction.commit()

        if bounds.width > 0, bounds.height > 0, bounds.size != lastSize || scale != lastScale {
            lastSize = bounds.size
            lastScale = scale
            onGeometryChanged?()
        }
    }
}

private final class DesktopPetPreviewHeader: UIView {
    private let card = UIView()
    private let petContainer = DesktopPetLayerView()
    private let nameLabel = UILabel()
    private let statusLabel = UILabel()
    private var currentAvatarID: String?
    private var currentFPS: Double = 8
    private var currentActive = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear

        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 14
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)

        petContainer.translatesAutoresizingMaskIntoConstraints = false
        petContainer.onGeometryChanged = { [weak self] in
            self?.applyAnimation()
        }
        card.addSubview(petContainer)

        nameLabel.font = .preferredFont(forTextStyle: .headline)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(nameLabel)

        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(statusLabel)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),

            petContainer.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            petContainer.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            petContainer.widthAnchor.constraint(equalToConstant: 72),
            petContainer.heightAnchor.constraint(equalToConstant: 72),

            nameLabel.leadingAnchor.constraint(equalTo: petContainer.trailingAnchor, constant: 16),
            nameLabel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            nameLabel.bottomAnchor.constraint(equalTo: card.centerYAnchor, constant: -2),

            statusLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            statusLabel.topAnchor.constraint(equalTo: card.centerYAnchor, constant: 4),
        ])

        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    func configure(avatarID: String, avatarName: String, statusText: String, fps: Double, active: Bool) {
        nameLabel.text = avatarName
        statusLabel.text = statusText
        accessibilityLabel = avatarName
        accessibilityValue = statusText
        currentAvatarID = avatarID
        currentFPS = fps
        currentActive = active
        applyAnimation()
    }

    private func applyAnimation() {
        guard let avatarID = currentAvatarID else { return }
        let mood: LPMood = currentActive ? .happy : .idle
        LPAnimateLayerWithAvatar(
            petContainer.petLayer,
            avatarID,
            mood,
            currentFPS,
            UIAccessibility.isReduceMotionEnabled,
            .free,
            PetPackStore.shared.petsDirectory.path,
        )
    }
}

private final class DesktopPetSliderCell: UITableViewCell {
    private let titleLabel = UILabel()
    private let valueLabel = UILabel()
    private let sliderHost = UIView()
    private let nativeSlider = UISlider()
    private let glassSlider: LiquidGlassSlider?
    private var appearanceObserver: NSObjectProtocol?
    private var activeSlider: UIView {
        if #unavailable(iOS 26), let glassSlider, LiquidGlassAppearance.isEnabled {
            return glassSlider
        }
        return nativeSlider
    }
    private var step: Float = 1
    private var onChange: ((Float) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        if #available(iOS 26, *) {
            glassSlider = nil
        } else {
            glassSlider = LiquidGlassSlider()
        }
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        clipsToBounds = false
        contentView.clipsToBounds = false

        titleLabel.font = .preferredFont(forTextStyle: .body)
        valueLabel.font = .preferredFont(forTextStyle: .subheadline)
        valueLabel.textColor = .secondaryLabel
        valueLabel.textAlignment = .right

        let topRow = UIStackView(arrangedSubviews: [titleLabel, valueLabel])
        topRow.axis = .horizontal
        topRow.spacing = 8

        sliderHost.clipsToBounds = false
        nativeSlider.isContinuous = true
        nativeSlider.addTarget(self, action: #selector(sliderChanged), for: .valueChanged)
        nativeSlider.translatesAutoresizingMaskIntoConstraints = false
        sliderHost.addSubview(nativeSlider)
        NSLayoutConstraint.activate([
            nativeSlider.leadingAnchor.constraint(equalTo: sliderHost.leadingAnchor),
            nativeSlider.trailingAnchor.constraint(equalTo: sliderHost.trailingAnchor),
            nativeSlider.topAnchor.constraint(equalTo: sliderHost.topAnchor),
            nativeSlider.bottomAnchor.constraint(equalTo: sliderHost.bottomAnchor),
        ])

        if let glassSlider {
            glassSlider.activeTrackColor = .tintColor
            glassSlider.onValueChanged = { [weak self] val in
                self?.handleStepChanged(Float(val))
            }
            glassSlider.translatesAutoresizingMaskIntoConstraints = false
            sliderHost.addSubview(glassSlider)
            NSLayoutConstraint.activate([
                glassSlider.leadingAnchor.constraint(equalTo: sliderHost.leadingAnchor),
                glassSlider.trailingAnchor.constraint(equalTo: sliderHost.trailingAnchor),
                glassSlider.topAnchor.constraint(equalTo: sliderHost.topAnchor),
                glassSlider.bottomAnchor.constraint(equalTo: sliderHost.bottomAnchor),
            ])
            appearanceObserver = NotificationCenter.default.addObserver(
                forName: LiquidGlassAppearance.changed,
                object: nil,
                queue: .main,
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applySliderMode()
                }
            }
        }
        applySliderMode()

        let stack = UIStackView(arrangedSubviews: [topRow, sliderHost])
        stack.axis = .vertical
        stack.spacing = 6
        stack.clipsToBounds = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentView.layoutMarginsGuide.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: contentView.layoutMarginsGuide.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    deinit {
        if let appearanceObserver {
            NotificationCenter.default.removeObserver(appearanceObserver)
        }
    }

    private func applySliderMode() {
        let useGlass: Bool
        if #available(iOS 26, *) {
            useGlass = false
        } else {
            useGlass = glassSlider != nil && LiquidGlassAppearance.isEnabled
        }
        nativeSlider.isHidden = useGlass
        glassSlider?.isHidden = !useGlass
        activeSlider.accessibilityLabel = titleLabel.text
        activeSlider.accessibilityValue = valueLabel.text
    }

    func configure(
        title: String,
        valueText: String,
        value: Float,
        min: Float,
        max: Float,
        step: Float,
        onChange: @escaping (Float) -> Void,
    ) {
        titleLabel.text = title
        valueLabel.text = valueText
        self.step = step
        self.onChange = onChange
        nativeSlider.minimumValue = min
        nativeSlider.maximumValue = max
        if abs(nativeSlider.value - value) > 0.01 {
            nativeSlider.value = value
        }
        if let glassSlider {
            glassSlider.minimumValue = CGFloat(min)
            glassSlider.maximumValue = CGFloat(max)
            if abs(Float(glassSlider.value) - value) > 0.01 {
                glassSlider.setValue(CGFloat(value), animated: false)
            }
        }
        applySliderMode()
    }

    @objc private func sliderChanged() {
        handleStepChanged(nativeSlider.value)
    }

    private func handleStepChanged(_ rawValue: Float) {
        let stepped = (rawValue / step).rounded() * step
        nativeSlider.setValue(stepped, animated: false)
        glassSlider?.setValue(CGFloat(stepped), animated: false)
        onChange?(stepped)
    }
}
