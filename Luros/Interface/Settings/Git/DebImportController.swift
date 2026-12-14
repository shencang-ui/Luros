import LurosCore
import LurosDebArchive
import UIKit
import UniformTypeIdentifiers

func debImportText(_ value: String.LocalizationValue) -> String {
    String(localized: value, table: "DebImport")
}

/// Only a person's action in Settings or on a chat message can open this.
final class DebImportController: UITableViewController, UIDocumentPickerDelegate {
    private var inputs: [DebRepositoryImport.Input]
    private var destination: URL?
    private var preview: DebRepositoryImport.Preview?
    private var sections: [String: String] = [:]
    @objc private dynamic var busy = false

    init(inputs: [DebRepositoryImport.Input] = []) {
        self.inputs = inputs
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("Use init(inputs:)") }

    static func show(from presenter: UIViewController, attachments: [ComposerAttachment] = []) {
        let inputs = attachments.map { item in
            if let file = item.fileURL { return DebRepositoryImport.Input.file(name: item.name, url: file) }
            return .inline(name: item.name, data: item.data)
        }
        let navigation = UINavigationController(rootViewController: DebImportController(inputs: inputs))
        navigation.modalPresentationStyle = .formSheet
        presenter.present(navigation, animated: true)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = debImportText("Import Third-Party Packages")
        navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: debImportText("Close"),
            primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) },
        )
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: debImportText("Import"),
            primaryAction: UIAction { [weak self] _ in self?.confirmImport() },
        )
        refresh()
    }

    @objc private dynamic func refresh() {
        navigationItem.leftBarButtonItem?.isEnabled = !busy
        navigationController?.isModalInPresentation = busy
        navigationItem.rightBarButtonItem?.isEnabled = !busy && readyToImport
        tableView.reloadData()
    }

    @objc private dynamic var readyToImport: Bool {
        guard let preview, preview.rows.contains(where: { $0.status == .add }),
              !preview.rows.contains(where: { $0.status == .conflict }) else { return false }
        return preview.rows.allSatisfy { row in
            row.status != .add || section(for: row) != nil
        }
    }

    private func section(for row: DebRepositoryImport.Row) -> String? {
        guard let overrides = preview?.overrides else { return row.package.section }
        return overrides[row.package.id] ?? sections[row.package.id]
    }

    override func numberOfSections(in _: UITableView) -> Int { 2 }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 3 : (preview?.rows.count ?? 0)
    }

    override func tableView(_: UITableView, titleForHeaderInSection section: Int) -> String? {
        section == 1 ? debImportText("Package Preview") : nil
    }

    override func tableView(_: UITableView, titleForFooterInSection section: Int) -> String? {
        guard section == 0 else { return nil }
        return debImportText("Choose a local APT repository containing a debs folder. Importing does not install packages, update indexes, or publish anything.")
    }

    override func tableView(_: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        var content = UIListContentConfiguration.subtitleCell()
        content.secondaryTextProperties.numberOfLines = 0
        if indexPath.section == 0 {
            switch indexPath.row {
            case 0:
                content.text = debImportText("Choose Package Files…")
                if !inputs.isEmpty { content.secondaryText = debImportText("Selected files: \(inputs.count)") }
            case 1:
                content.text = debImportText("Choose Local Repository…")
                content.secondaryText = destination?.lastPathComponent
            default:
                content.text = busy ? debImportText("Working…") : debImportText("Preview Import")
                if destination == nil || inputs.isEmpty || busy { cell.accessibilityTraits.insert(.notEnabled) }
            }
            cell.accessoryType = .disclosureIndicator
        } else if let row = preview?.rows[indexPath.row] {
            let status: String = switch row.status {
            case .add: debImportText("New Package")
            case .duplicate: debImportText("Duplicate — Skip")
            case .conflict: debImportText("Conflict — Not Imported")
            }
            let section = section(for: row) ?? debImportText("No Section")
            content.text = row.package.id
            content.secondaryText = [row.name, "\(row.package.version) · \(row.package.architecture)", section, status, "SHA-256: \(row.sha256)"].joined(separator: "\n")
            if isEditable(row) { cell.accessoryType = .disclosureIndicator }
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !busy else { return }
        if indexPath.section == 1 {
            guard let row = preview?.rows[indexPath.row], isEditable(row) else { return }
            chooseSection(for: row)
            return
        }
        switch indexPath.row {
        case 0: pickFiles(folders: false)
        case 1: pickRepository()
        default: inspect()
        }
    }

    @objc private dynamic func pickRepository() {
        let data = DataFolder.app
        // Git workspaces may not be visible in the system's Files picker.
        guard let projectsRoot = CanonicalPath.resolve(data.projects.path) else { pickFiles(folders: true); return }
        let projects = (try? FileManager.default.contentsOfDirectory(at: data.projects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let repositories = projects.filter { project in
            guard CanonicalPath.resolve(project.path) == projectsRoot + "/" + project.lastPathComponent else { return false }
            let debs = project.appendingPathComponent("debs", isDirectory: true)
            return (try? debs.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !repositories.isEmpty else { pickFiles(folders: true); return }
        let alert = UIAlertController(title: debImportText("Choose Local Repository…"), message: nil, preferredStyle: .alert)
        for url in repositories {
            alert.addAction(UIAlertAction(title: url.lastPathComponent, style: .default) { [weak self] _ in self?.selectRepository(url) })
        }
        alert.addAction(UIAlertAction(title: debImportText("Browse Files…"), style: .default) { [weak self] _ in self?.pickFiles(folders: true) })
        alert.addAction(UIAlertAction(title: debImportText("Cancel"), style: .cancel))
        present(alert, animated: true)
    }

    @objc private dynamic func pickFiles(folders: Bool) {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [folders ? .folder : .data], asCopy: false)
        picker.allowsMultipleSelection = !folders
        picker.delegate = self
        present(picker, animated: true)
    }

    @objc dynamic func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let first = urls.first else { return }
        if !controller.allowsMultipleSelection {
            selectRepository(first)
            return
        }
        guard urls.count <= DebRepositoryImport.maximumFiles, urls.allSatisfy({ $0.pathExtension.lowercased() == "deb" }) else {
            presentNotice(title: "Unable to Import Packages", message: "Choose up to 16 .deb files at a time.")
            return
        }
        inputs = urls.map { .file(name: $0.lastPathComponent, url: $0) }
        clearPreview()
    }

    @objc private dynamic func selectRepository(_ url: URL) {
        destination = url
        clearPreview()
    }

    @objc private dynamic func clearPreview() {
        preview = nil
        sections = [:]
        refresh()
    }

    @objc private dynamic func inspect() {
        guard let destination, !inputs.isEmpty, !busy else { return }
        let selected = inputs
        busy = true
        clearPreview()
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try DebRepositoryImport.prepare(selected, destination: destination) }
            }.value
            guard let self else { return }
            busy = false
            switch result {
            case let .success(preview): self.preview = preview
            case let .failure(error): showFailure(error)
            }
            refresh()
        }
    }

    private func isEditable(_ row: DebRepositoryImport.Row) -> Bool {
        guard let overrides = preview?.overrides else { return false }
        return row.status == .add && overrides[row.package.id] == nil
    }

    private func chooseSection(for row: DebRepositoryImport.Row) {
        let defaults = ["系统级插件", "应用级插件", "微信插件", "去广告", "主题美化", "应用与工具"]
        var choices = defaults
        for value in (preview?.overrides?.values.sorted() ?? []) where !choices.contains(value) {
            choices.append(value)
        }
        if let value = row.package.section, !choices.contains(value) { choices.append(value) }
        let alert = UIAlertController(title: debImportText("Choose Section"), message: row.package.id, preferredStyle: .alert)
        for value in choices {
            alert.addAction(UIAlertAction(title: value, style: .default) { [weak self] _ in
                self?.sections[row.package.id] = value
                self?.refresh()
            })
        }
        alert.addAction(UIAlertAction(title: debImportText("Cancel"), style: .cancel))
        present(alert, animated: true)
    }

    @objc private dynamic func confirmImport() {
        guard !busy, readyToImport, let preview else { return }
        let repository = preview.repositoryName
        let count = preview.rows.filter { $0.status == .add }.count
        presentConfirmation(
            title: "Import \(count) Packages?",
            message: "Copy the reviewed packages into \(repository) on this device. Nothing is installed, committed, or published.",
            confirmTitle: "Import",
        ) { [weak self] in self?.apply() }
    }

    @objc(luros_apply) private dynamic func apply() {
        guard !busy, readyToImport, let preview else { return }
        let choices = sections
        busy = true
        refresh()
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { Result { try preview.apply(sections: choices) } }.value
            guard let self else { return }
            busy = false
            clearPreview()
            switch result {
            case let .success(count):
                inputs = []
                refresh()
                presentNotice(title: "Packages Imported Locally", message: "Added \(count) packages. Run the repository’s own index and release checks before publishing separately.")
            case let .failure(error): showFailure(error)
            }
        }
    }

    @objc private dynamic func showFailure(_ error: Error) {
        let message: String.LocalizationValue = switch error as? DebRepositoryImport.Failure {
        case .invalidBatch?: "Choose up to 16 .deb files at a time."
        case .invalidRepository?: "Choose a readable repository with a real debs directory and a valid section override table, if present."
        case .changed?: "The repository or preview changed. Preview the import again."
        case let .unreadable(name)?: "Unable to read package metadata from \(name)."
        case let .tooLarge(name)?: "\(name) exceeds the import size limit."
        default: "The import could not be completed. Check the selected files and the repository, then preview again."
        }
        presentNotice(title: "Unable to Import Packages", message: message)
    }
}
