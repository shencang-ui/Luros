import LurosCore
import LurosProtocol
import Then
import UIKit

/// Creates a project through the same template API the agent host uses: its
/// name first, then every template the installed extensions offer, one
/// section per kind, the chosen one ticked. Contextual options appear directly
/// beneath the template they belong to: an inline `.deb` / `.ipa` segmented
/// control under App templates, and an optional Git repository field below the
/// Workspace section when the empty workspace is selected.
final class NewProjectController: TableController, UITextFieldDelegate {
    /// The project made, and the message its first conversation sends, if any.
    var onCreate: ((ProjectSummary, _ firstPrompt: String?) -> Void)?
    var onCanCreateChange: ((Bool) -> Void)?
    private let dismissesOnCreate: Bool
    private let preferredTemplateID: String?

    private struct Choice: Equatable {
        let template: TemplateSummary
        let kind: DevelopmentExtensionKind
    }

    private enum Section: Hashable {
        case name
        case kind(DevelopmentExtensionKind)
        case repository
    }

    private enum AndroidRequirementState: Equatable {
        case checking
        case ready
        case missingBase
        case missingNDK
        case missingBaseAndNDK
        case unavailable(String)
    }

    private enum Row: Equatable {
        case name
        case outputFormat(ProjectOutputFormat)
        case androidEnvironment(AndroidRequirementState)
        case androidVersion(AndroidComponentKind, selected: String, options: [String])
        case template(Choice, selected: Bool)
        case repository

        var id: String {
            switch self {
            case .name: "name"
            case .outputFormat: "outputFormat"
            case .androidEnvironment: "androidEnvironment"
            case let .androidVersion(kind, _, _): "androidVersion:" + kind.rawValue
            case let .template(choice, _): "template:" + choice.template.id
            case .repository: "repository"
            }
        }
    }

    /// What the page offers until the catalog is read, or when it cannot be:
    /// the build worker's built-in workspace, which needs no SDK or toolchain.
    /// Its words are the worker's, looked up in the catalogue when drawn.
    private static let emptyWorkspace = Choice(
        template: TemplateSummary(
            id: "com.fluoxetine.luros.workspace/empty",
            displayName: "Empty",
            summary: "An empty workspace. No SDK or toolchain is required.",
        ),
        kind: .workspace,
    )

    private var choices = [NewProjectController.emptyWorkspace]
    private var selectedID = NewProjectController.emptyWorkspace.template.id
    /// What an app template's build makes; only shown, and only sent, for an
    /// app template. A deb is what every template wrote until this choice
    /// existed, so it stays the default.
    private var outputFormat = ProjectOutputFormat.deb
    private var draft = ProjectCreationDraft()
    private var loading = false
    private var androidStatus: AndroidStatusResponse?
    private var androidStatusChecking = true
    private var androidStatusError: String?
    private var androidStatusTask: Task<Void, Never>?
    private var selectedAndroidVersions: [AndroidComponentKind: String] = [:]
    private let selectionFeedback = UISelectionFeedbackGenerator()

    private let nameField = UITextField()
    private lazy var nameCell = Self.cell(containing: nameField)
    private let repositoryField = UITextField()
    private lazy var repositoryCell = Self.cell(containing: repositoryField)
    private lazy var outputFormatCell = OutputFormatCell { [weak self] format in
        guard let self, outputFormat != format else { return }
        outputFormat = format
        selectionFeedback.selectionChanged()
        updateRows()
    }

    private static func cell(containing field: UITextField) -> UITableViewCell {
        UITableViewCell(style: .default, reuseIdentifier: nil).then { cell in
            cell.selectionStyle = .none
            cell.isAccessibilityElement = false
            field.translatesAutoresizingMaskIntoConstraints = false
            cell.contentView.addSubview(field)
            NSLayoutConstraint.activate([
                field.leadingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.leadingAnchor),
                field.trailingAnchor.constraint(equalTo: cell.contentView.layoutMarginsGuide.trailingAnchor),
                field.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 12),
                field.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -12),
            ])
        }
    }

    private static let templateCellID = "template"
    private static let androidStatusCellID = "androidStatus"
    private static let androidVersionCellID = "androidVersion"

    private lazy var dataSource = TableDataSource<Section, String, Row>(
        tableView: tableView,
        identifier: \.id,
    ) { [weak self] table, indexPath, row in
        guard let self else { return nil }
        switch row {
        case .name:
            return nameCell
        case .repository:
            return repositoryCell
        case let .outputFormat(format):
            outputFormatCell.setFormat(format)
            return outputFormatCell
        case let .androidEnvironment(state):
            let cell = table.dequeueReusableCell(withIdentifier: Self.androidStatusCellID, for: indexPath)
            configureAndroidStatus(cell, state: state)
            return cell
        case let .androidVersion(kind, selected, _):
            let cell = table.dequeueReusableCell(withIdentifier: Self.androidVersionCellID, for: indexPath)
            configureAndroidVersion(cell, kind: kind, selected: selected)
            return cell
        case let .template(choice, selected):
            let cell = table.dequeueReusableCell(withIdentifier: Self.templateCellID, for: indexPath)
            configure(cell, choice: choice, selected: selected)
            return cell
        }
    }

    var canCreate: Bool {
        !loading && draft.isValid
    }

    init(templateID: String? = nil, dismissesOnCreate: Bool = true) {
        preferredTemplateID = templateID
        self.dismissesOnCreate = dismissesOnCreate
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "New Project")
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.templateCellID)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.androidStatusCellID)
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: Self.androidVersionCellID)
        tableView.keyboardDismissMode = .onDrag
        nameField.delegate = self
        // empty until typed in: the generated name is the placeholder, and
        // the one the project starts with when nothing is typed
        nameField.placeholder = draft.suggestion
        nameField.accessibilityLabel = String(localized: "Project Name")
        nameField.font = .preferredFont(forTextStyle: .body)
        nameField.adjustsFontForContentSizeCategory = true
        nameField.autocorrectionType = .no
        nameField.clearButtonMode = .whileEditing
        nameField.returnKeyType = .done
        nameField.addTarget(self, action: #selector(nameChanged), for: .editingChanged)
        repositoryField.delegate = self
        repositoryField.placeholder = String(localized: "https://github.com/owner/repository")
        repositoryField.accessibilityLabel = String(localized: "Git Repository")
        repositoryField.font = .preferredFont(forTextStyle: .body)
        repositoryField.adjustsFontForContentSizeCategory = true
        repositoryField.keyboardType = .URL
        repositoryField.textContentType = .URL
        repositoryField.autocapitalizationType = .none
        repositoryField.autocorrectionType = .no
        repositoryField.spellCheckingType = .no
        repositoryField.clearButtonMode = .whileEditing
        repositoryField.returnKeyType = .done
        repositoryField.addTarget(self, action: #selector(repositoryChanged), for: .editingChanged)
        navigationItem.rightBarButtonItem = createButton
        dataSource.headerTitle = { section in
            switch section {
            case .name: String(localized: "Name")
            case let .kind(kind): kind.displayName
            case .repository: String(localized: "Git Repository")
            }
        }
        dataSource.footerTitle = { [weak self] section in
            guard let self else { return nil }
            switch section {
            case .name:
                return String(localized: "Leave it empty to use the name shown for now. Your agent will name the project once it knows what you’re making.")
            case .kind(.app) where isAndroidTemplate:
                return String(localized: "The build compiles an Android .apk with Gradle. Install it on an Android device over Wireless ADB, or share it in Distribute…")
            case .kind(.app) where isIOSAppTemplate:
                return outputFormat == .ipa
                    ? String(localized: "The build makes one minimal app as an .ipa. Install it on this device, or export it in Distribute… to sign it for another.")
                    : String(localized: "The build makes a .deb your package manager installs on a jailbroken device.")
            case .repository:
                if let address = repositoryAddress, !Self.isImportable(address) {
                    return String(localized: "Enter an HTTPS address, such as https://github.com/owner/repository, with no username or token in it. Save a token in Settings ▸ Git instead.")
                }
                return String(localized: "Optional. Your agent imports the repository into the new project and works out how to build it.")
            case .kind:
                return nil
            }
        }
        updateCreate()
        updateRows()
        dataSource.beginLoad()
        Task { [weak self] in
            guard let self else { return }
            let existing = await (try? ProjectSummary.load()) ?? []
            guard !Task.isCancelled else { return }
            draft.avoidExisting(existing.map(\.name))
            nameField.placeholder = draft.suggestion
            updateCreate()
            do {
                let catalog = try await LurosService.app.extensionList()
                guard !Task.isCancelled else { return }
                var seen = Set<String>()
                let available = catalog.extensions.filter(\.problems.isEmpty).flatMap { item in
                    item.templates.map { Choice(template: $0, kind: item.kind) }
                }.filter { seen.insert($0.template.id).inserted }
                guard !available.isEmpty else { return }
                choices = available
                selectedID = initialSelection(in: available)
                updateRows()
            } catch { presentNotice(title: "Templates Unavailable", message: error.readableMessage) }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshAndroidStatus()
    }

    private func refreshAndroidStatus() {
        androidStatusTask?.cancel()
        if androidStatus == nil {
            androidStatusChecking = true
        }
        androidStatusTask = Task { [weak self] in
            guard let self else { return }
            do {
                let fetched = try await LurosService.app.androidStatus()
                guard !Task.isCancelled else { return }
                androidStatus = fetched
                androidStatusError = nil
                androidStatusChecking = false
                updateRows()
            } catch {
                guard !Task.isCancelled else { return }
                androidStatus = nil
                androidStatusError = error.readableMessage
                androidStatusChecking = false
                updateRows()
            }
        }
    }

    /// The template asked for, else the one already ticked, else the
    /// workspace, else the first.
    private func initialSelection(in available: [Choice]) -> String {
        let wanted = [preferredTemplateID, selectedID].compactMap { $0 }
        if let id = wanted.first(where: { id in available.contains { $0.template.id == id } }) {
            return id
        }
        return (available.first { $0.kind == .workspace } ?? available[0]).template.id
    }

    private lazy var createButton = UIBarButtonItem(
        title: String(localized: "Create"),
        primaryAction: UIAction { [weak self] _ in self?.createProject() },
    )

    private lazy var creatingIndicator = UIBarButtonItem(customView: UIActivityIndicatorView(style: .medium).then {
        $0.startAnimating()
        $0.isAccessibilityElement = true
        $0.accessibilityLabel = String(localized: "Creating Project…")
    })

    /// Contextual controls appear directly beneath the template group they
    /// belong to: the output format row inside the App section, and the
    /// repository field right after the Workspace section.
    private func updateRows() {
        var sections: [(Section, [Row])] = [(.name, [.name])]
        for kind in DevelopmentExtensionKind.displayOrder {
            var rows = choices.filter { $0.kind == kind }
                .map { Row.template($0, selected: $0.template.id == selectedID) }
            guard !rows.isEmpty else { continue }
            if kind == .app, isIOSAppTemplate {
                rows.append(.outputFormat(outputFormat))
            } else if kind == .app, isAndroidTemplate {
                if androidRequirementState != .ready {
                    rows.append(.androidEnvironment(androidRequirementState))
                } else {
                    rows.append(contentsOf: androidVersionRows())
                }
            }
            sections.append((.kind(kind), rows))
            if kind == .workspace, importsRepository {
                sections.append((.repository, [.repository]))
            }
        }
        dataSource.update(sections, reconfigure: true)
    }

    private var importsRepository: Bool {
        selectedID == Self.emptyWorkspace.template.id
    }

    /// Android templates build an `.apk` with Gradle and never offer iOS `.deb`/`.ipa` output formats.
    private var isAndroidTemplate: Bool {
        selectedID.hasPrefix("com.fluoxetine.luros.android/")
    }

    private var isAndroidNDKTemplate: Bool {
        selectedID == "com.fluoxetine.luros.android/kotlin-ndk-cmake"
    }

    private var androidRequirementState: AndroidRequirementState {
        if androidStatusChecking, androidStatus == nil {
            return .checking
        }
        guard let status = androidStatus else {
            return .unavailable(androidStatusError ?? String(localized: "Unable to check Android environment status."))
        }
        if !status.baseReady, isAndroidNDKTemplate, !status.ndkReady {
            return .missingBaseAndNDK
        }
        if !status.baseReady {
            return .missingBase
        }
        if isAndroidNDKTemplate, !status.ndkReady {
            return .missingNDK
        }
        return .ready
    }

    /// Only an iOS app template offers the `.deb` / `.ipa` output choice;
    /// Android templates build `.apk` and every other template builds what
    /// its own description declares.
    private var isIOSAppTemplate: Bool {
        choices.first { $0.template.id == selectedID }?.kind == .app && !isAndroidTemplate
    }

    /// The address typed, when the empty workspace takes one; nil when
    /// nothing is typed.
    private var repositoryAddress: String? {
        guard importsRepository else { return nil }
        let address = (repositoryField.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty ? nil : address
    }

    /// Only the basics: HTTPS, a host, and no user or token written into it,
    /// which would go into the conversation. The agent reports the rest.
    private static func isImportable(_ address: String) -> Bool {
        guard let url = URLComponents(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return false }
        return true
    }

    private func configure(_ cell: UITableViewCell, choice: Choice, selected: Bool) {
        var content = UIListContentConfiguration.explanatoryCell()
        content.image = choice.template.id.hasPrefix("com.fluoxetine.luros.android/")
            ? ProjectIcon.androidImage(side: 36)
            : ProjectIcon.image(for: choice.kind)
        content.imageProperties.maximumSize = CGSize(width: 36, height: 36)
        content.imageProperties.reservedLayoutSize = CGSize(width: 36, height: 36)
        content.text = Self.catalogText(choice.template.displayName)
        content.secondaryText = choice.template.summary.map(Self.catalogText)
        content.secondaryTextProperties.color = .secondaryLabel

        cell.contentConfiguration = content
        cell.accessoryType = selected ? .checkmark : .none
        // the tick is drawn; the trait says it
        cell.isAccessibilityElement = true
        cell.accessibilityLabel = [content.text, content.secondaryText].compactMap { $0 }.joined(separator: ", ")
        cell.accessibilityTraits = selected ? [.button, .selected] : .button
    }

    /// A template's name and summary are its extension's English; the
    /// catalogue has the shipped ones, and anything else stays as written.
    private static func catalogText(_ text: String) -> String {
        String(localized: String.LocalizationValue(text))
    }

    private func configureAndroidStatus(_ cell: UITableViewCell, state: AndroidRequirementState) {
        var content = UIListContentConfiguration.stackedValueCell()
        content.textProperties.numberOfLines = 0
        content.secondaryTextProperties.numberOfLines = 0
        content.secondaryTextProperties.color = .secondaryLabel
        cell.accessoryView = nil
        cell.accessoryType = .none
        cell.selectionStyle = .default
        cell.isAccessibilityElement = true

        switch state {
        case .checking:
            content.text = String(localized: "Checking Android environment…")
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            cell.accessoryView = spinner
            cell.selectionStyle = .none
            cell.accessibilityTraits = .staticText
        case .missingBase:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.text = String(localized: "Android Environment Not Installed")
            content.secondaryText = String(localized: "Base Suite is required before creating an Android project. Tap to install.")
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityTraits = .button
        case .missingNDK:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.text = String(localized: "Android NDK & CMake Not Installed")
            content.secondaryText = String(localized: "This NDK C++ template requires NDK r27d & CMake. Tap to install.")
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityTraits = .button
        case .missingBaseAndNDK:
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemOrange
            content.text = String(localized: "Android Environment Not Installed")
            content.secondaryText = String(localized: "Base Suite and NDK & CMake are required for this template. Tap to install.")
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityTraits = .button
        case let .unavailable(reason):
            content.image = UIImage(systemName: "exclamationmark.triangle.fill")
            content.imageProperties.tintColor = .systemRed
            content.text = String(localized: "Android Environment Unavailable")
            content.secondaryText = reason
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityTraits = .button
        case .ready:
            break
        }

        cell.contentConfiguration = content
        cell.accessibilityLabel = [content.text, content.secondaryText].compactMap { $0 }.joined(separator: ", ")
    }

    private func installedVersions(for kind: AndroidComponentKind) -> [String] {
        let versions = (androidStatus?.components ?? [])
            .filter { $0.kind == kind }
            .map(\.version)
        return Array(Set(versions)).sorted { lhs, rhs in
            lhs.compare(rhs, options: .numeric) == .orderedDescending
        }
    }

    private func resolvedAndroidVersion(for kind: AndroidComponentKind) -> String? {
        let options = installedVersions(for: kind)
        guard !options.isEmpty else { return nil }
        if let picked = selectedAndroidVersions[kind], options.contains(picked) {
            return picked
        }
        if let preferred = androidStatus?.defaultVersions?[kind.rawValue], options.contains(preferred) {
            return preferred
        }
        return options.first
    }

    private func androidVersionRows() -> [Row] {
        var kinds: [AndroidComponentKind] = [.platform, .gradle]
        if isAndroidNDKTemplate {
            kinds.append(contentsOf: [.ndk, .cmake])
        }
        return kinds.compactMap { kind in
            let options = installedVersions(for: kind)
            guard let selected = resolvedAndroidVersion(for: kind) else { return nil }
            return .androidVersion(kind, selected: selected, options: options)
        }
    }

    private static func androidVersionLabel(for kind: AndroidComponentKind) -> String {
        switch kind {
        case .platform: String(localized: "SDK Platform")
        case .buildTools: String(localized: "Build-Tools")
        case .gradle: String(localized: "Gradle")
        case .ndk: String(localized: String.LocalizationValue("NDK"))
        case .cmake: String(localized: "CMake")
        case .jdk: String(localized: "OpenJDK")
        case .platformTools: String(localized: "Platform-Tools")
        }
    }

    private static func formatAndroidVersion(_ version: String, for kind: AndroidComponentKind) -> String {
        kind == .platform ? "API \(version)" : version
    }

    private func configureAndroidVersion(_ cell: UITableViewCell, kind: AndroidComponentKind, selected: String) {
        var content = UIListContentConfiguration.valueCell()
        content.text = Self.androidVersionLabel(for: kind)
        content.secondaryText = Self.formatAndroidVersion(selected, for: kind)
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryView = nil
        cell.accessoryType = .disclosureIndicator
        cell.selectionStyle = .default
    }

    private func presentAndroidVersionPicker(
        for kind: AndroidComponentKind,
        selected: String,
        options: [String],
        at indexPath: IndexPath
    ) {
        let sheet = UIAlertController(
            title: Self.androidVersionLabel(for: kind),
            message: nil,
            preferredStyle: .actionSheet,
        )
        for option in options {
            let label = Self.formatAndroidVersion(option, for: kind)
            let title = option == selected ? "\(label) ✓" : label
            sheet.addAction(UIAlertAction(title: title, style: .default) { [weak self] _ in
                self?.selectedAndroidVersions[kind] = option
                self?.selectionFeedback.selectionChanged()
                self?.updateRows()
            })
        }
        sheet.addAction(UIAlertAction(title: String(localized: "Install More Versions…"), style: .default) { [weak self] _ in
            self?.openAndroidEnvironmentSettings()
        })
        sheet.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        if let pop = sheet.popoverPresentationController, let cell = tableView.cellForRow(at: indexPath) {
            pop.sourceView = cell
            pop.sourceRect = cell.bounds
        }
        present(sheet, animated: true)
    }

    private func openAndroidEnvironmentSettings() {
        let controller = AndroidEnvironmentController()
        if let nav = navigationController {
            nav.pushViewController(controller, animated: true)
        } else {
            let nav = UINavigationController(rootViewController: controller)
            controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
                barButtonSystemItem: .close,
                target: self,
                action: #selector(dismissPresentedEnvironment),
            )
            present(nav, animated: true)
        }
    }

    @objc private func dismissPresentedEnvironment() {
        dismiss(animated: true) { [weak self] in
            self?.refreshAndroidStatus()
        }
    }

    private func presentAndroidEnvironmentRequiredAlert(for state: AndroidRequirementState) {
        let title: String
        let message: String
        switch state {
        case .missingBase:
            title = String(localized: "Android Environment Not Installed")
            message = String(localized: "Install the Android Base Suite (OpenJDK 17, Android SDK, Build-Tools, Gradle, Wireless ADB) in Settings ▸ Environment ▸ Android before creating an Android project.")
        case .missingNDK:
            title = String(localized: "Android NDK & CMake Required")
            message = String(localized: "This template requires Android NDK r27d and CMake 3.22.1. Install them in Settings ▸ Environment ▸ Android before creating this project.")
        case .missingBaseAndNDK:
            title = String(localized: "Android Environment Not Installed")
            message = String(localized: "Install both the Android Base Suite and NDK & CMake in Settings ▸ Environment ▸ Android before creating this NDK C++ project.")
        case let .unavailable(reason):
            title = String(localized: "Android Environment Unavailable")
            message = reason
        case .checking, .ready:
            return
        }
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Install Environment"), style: .default) { [weak self] _ in
            self?.openAndroidEnvironmentSettings()
        })
        present(alert, animated: true)
    }

    override func tableView(_: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        switch dataSource.value(at: indexPath) {
        case .template, .androidVersion:
            return indexPath
        case let .androidEnvironment(state):
            return state == .checking ? nil : indexPath
        case .outputFormat:
            return nil
        case .repository:
            repositoryField.becomeFirstResponder()
            return nil
        default:
            // a tap beside the field still means the field
            nameField.becomeFirstResponder()
            return nil
        }
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        switch dataSource.value(at: indexPath) {
        case let .template(choice, _):
            guard selectedID != choice.template.id else { return }
            selectedID = choice.template.id
            selectionFeedback.selectionChanged()
            updateRows()
        case let .androidEnvironment(state) where state != .checking:
            openAndroidEnvironmentSettings()
        case let .androidVersion(kind, selected, options):
            presentAndroidVersionPicker(for: kind, selected: selected, options: options, at: indexPath)
        default:
            break
        }
    }

    @objc private func nameChanged() {
        draft.edit(nameField.text ?? "")
        updateCreate()
    }

    @objc private func repositoryChanged() {
        updateRows()
    }

    private func updateCreate() {
        createButton.isEnabled = canCreate
        onCanCreateChange?(canCreate)
    }

    /// While the request is out the page holds still: no edits, no other
    /// template, no close, and the spinner where Create was.
    private func setCreating(_ creating: Bool) {
        loading = creating
        navigationItem.rightBarButtonItem = creating ? creatingIndicator : createButton
        navigationItem.leftBarButtonItem?.isEnabled = !creating
        navigationItem.hidesBackButton = creating
        navigationController?.isModalInPresentation = creating
        tableView.isUserInteractionEnabled = !creating
        updateCreate()
    }

    func textFieldShouldReturn(_: UITextField) -> Bool {
        if canCreate {
            createProject()
        }
        return false
    }

    func createProject() {
        guard canCreate, let entry = choices.first(where: { $0.template.id == selectedID }) else { return }
        let address = repositoryAddress
        if let address, !Self.isImportable(address) {
            presentNotice(title: "Check the Repository Address", message: "Enter an HTTPS address, such as https://github.com/owner/repository, with no username or token in it. Save a token in Settings ▸ Git instead.")
            return
        }
        let firstPrompt = address.map { address in
            String(localized: "Import the Git repository \(address) into this workspace with git_clone, then work out how to build it and tell me what you find.")
        }
        if isAndroidTemplate {
            let state = androidRequirementState
            if state != .ready, state != .checking {
                presentAndroidEnvironmentRequiredAlert(for: state)
                return
            }
        }
        view.endEditing(true)
        let name = draft.trimmedName
        let automaticallyName = draft.automaticallyName
        let checkAndroidFirst = isAndroidTemplate && androidRequirementState == .checking
        let needsNDK = isAndroidNDKTemplate
        setCreating(true)
        Task {
            defer { setCreating(false) }
            if checkAndroidFirst {
                do {
                    let fetched = try await LurosService.app.androidStatus()
                    androidStatus = fetched
                    androidStatusError = nil
                    androidStatusChecking = false
                    updateRows()
                    if !fetched.baseReady || (needsNDK && !fetched.ndkReady) {
                        presentAndroidEnvironmentRequiredAlert(for: androidRequirementState)
                        return
                    }
                } catch {
                    androidStatus = nil
                    androidStatusError = error.readableMessage
                    androidStatusChecking = false
                    updateRows()
                    presentAndroidEnvironmentRequiredAlert(for: .unavailable(error.readableMessage))
                    return
                }
            }
            do {
                var values: [String: JSONValue] = [:]
                if isAndroidTemplate {
                    if let platform = resolvedAndroidVersion(for: .platform) {
                        values["compileSdk"] = .string(platform)
                        let buildTools = installedVersions(for: .buildTools)
                        if let matchingBT = buildTools.first(where: { $0.hasPrefix("\(platform).") }) {
                            values["buildToolsVersion"] = .string(matchingBT)
                        } else if let defaultBT = resolvedAndroidVersion(for: .buildTools) {
                            values["buildToolsVersion"] = .string(defaultBT)
                        }
                    }
                    if let gradle = resolvedAndroidVersion(for: .gradle) {
                        values["gradleVersion"] = .string(gradle)
                    }
                    if isAndroidNDKTemplate {
                        if let ndk = resolvedAndroidVersion(for: .ndk) {
                            values["ndkVersion"] = .string(ndk)
                        }
                        if let cmake = resolvedAndroidVersion(for: .cmake) {
                            values["cmakeVersion"] = .string(cmake)
                        }
                    }
                }
                let created = try await LurosService.app.projectCreate(ProjectCreateRequest(
                    templateID: entry.template.id,
                    name: name,
                    values: values,
                    automaticallyName: automaticallyName,
                    outputFormat: isIOSAppTemplate ? outputFormat : nil,
                ))
                NotificationCenter.default.post(name: .lurosProjectsChanged, object: nil)
                let project = ProjectSummary(
                    name: created.name,
                    kind: entry.kind,
                    displayName: created.name,
                    projectID: created.projectID,
                    automaticallyNamed: automaticallyName,
                )
                if dismissesOnCreate {
                    dismiss(animated: true) { [onCreate] in onCreate?(project, firstPrompt) }
                } else {
                    onCreate?(project, firstPrompt)
                }
            } catch {
                if isAndroidTemplate,
                   let lurosError = error as? LurosError,
                   lurosError.code == .conflict,
                   lurosError.message.contains("Android")
                {
                    refreshAndroidStatus()
                    let alert = UIAlertController(
                        title: String(localized: "Android Environment Required"),
                        message: error.readableMessage,
                        preferredStyle: .alert,
                    )
                    alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
                    alert.addAction(UIAlertAction(title: String(localized: "Install Environment"), style: .default) { [weak self] _ in
                        self?.openAndroidEnvironmentSettings()
                    })
                    present(alert, animated: true)
                } else {
                    presentNotice(title: "Unable to Create Project", message: error.readableMessage)
                }
            }
        }
    }
}

/// An inline segmented-control row for choosing an App template's output
/// package format (`.deb` or `.ipa`) right beneath the App templates.
/// Stacks vertically at accessibility text sizes so neither the label nor the
/// segments ever clip.
private final class OutputFormatCell: UITableViewCell {
    private let titleLabel = UILabel().then {
        $0.text = String(localized: "Output")
        $0.font = .preferredFont(forTextStyle: .body)
        $0.adjustsFontForContentSizeCategory = true
        $0.textColor = .label
        $0.numberOfLines = 0
        $0.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private let control = UISegmentedControl(items: [".deb", ".ipa"]).then {
        $0.accessibilityLabel = String(localized: "Output")
        $0.setContentHuggingPriority(.required, for: .horizontal)
    }

    private let stack = UIStackView().then {
        $0.spacing = 12
        $0.translatesAutoresizingMaskIntoConstraints = false
    }

    private let onSelect: (ProjectOutputFormat) -> Void
    private let formats: [ProjectOutputFormat] = [.deb, .ipa]

    init(onSelect: @escaping (ProjectOutputFormat) -> Void) {
        self.onSelect = onSelect
        super.init(style: .default, reuseIdentifier: nil)
        selectionStyle = .none
        isAccessibilityElement = false

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(control)
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -10),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])

        control.addAction(UIAction { [weak self] _ in
            guard let self, formats.indices.contains(control.selectedSegmentIndex) else { return }
            self.onSelect(formats[control.selectedSegmentIndex])
        }, for: .valueChanged)
        updateLayoutAxis()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(onSelect:)")
    }

    func setFormat(_ format: ProjectOutputFormat) {
        if let index = formats.firstIndex(of: format), control.selectedSegmentIndex != index {
            control.selectedSegmentIndex = index
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateLayoutAxis()
        }
    }

    private func updateLayoutAxis() {
        let isAccessibility = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        stack.axis = isAccessibility ? .vertical : .horizontal
        stack.alignment = isAccessibility ? .fill : .center
    }
}

extension Notification.Name {
    static let lurosProjectsChanged = Notification.Name("com.fluoxetine.luros.projectsChanged")
}
