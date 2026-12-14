import LurosProtocol
import UIKit

/// One provider's models, each with the figures the app reads it against:
/// what its catalog entry, or its own record, says unless the user set
/// something here.
final class ModelParametersController: TableController {
    private let account: AgentAccount
    private var models: [String]
    /// What the catalogs say about these models: the listing the page was
    /// opened with, then whatever a read that asks the agent about exactly
    /// these ids answers. The full listing names only the models the
    /// provider's own catalog holds, so a model models.dev knows and the
    /// provider's list does not came out "Not in Any Catalog" here.
    private var capabilities: [String: AgentModelCapabilities]
    private var reasoningEfforts: [String: [AgentReasoningEffort]]
    private var serviceTiers: [String: [AgentServiceTier]]
    private var capabilitiesTask: Task<Void, Never>?

    init(account: AgentAccount) {
        self.account = account
        capabilities = account.capabilities ?? [:]
        reasoningEfforts = account.reasoningEfforts ?? [:]
        serviceTiers = account.serviceTiers ?? [:]
        let enabled = EnabledModels.ids(for: account.provider, storeID: account.storeID)
        let known = account.models ?? []
        models = Set(known)
            .union(enabled)
            .union(EnabledModels.customIDs(for: account.provider, storeID: account.storeID))
            .subtracting(EnabledModels.hiddenIDs(for: account.provider, storeID: account.storeID))
            .sorted()
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(account:)")
    }

    deinit {
        capabilitiesTask?.cancel()
    }

    /// Asks the agent about exactly the models this page lists, so one the
    /// provider's own list does not name is measured from its catalog entry
    /// rather than left blank.
    private func loadCapabilities() {
        let provider = account.provider
        let storeID = account.storeID
        let extraKey = AccountNames.storageKey(provider: provider, storeID: storeID)
        let models = models
        guard !models.isEmpty else { return }
        capabilitiesTask?.cancel()
        capabilitiesTask = Task { [weak self] in
            let response = try? await LurosService.app.agentAccountList(
                extraModels: [extraKey: models],
                onlyExtraModels: true,
            )
            guard !Task.isCancelled,
                  let foundAccount = response?.accounts.first(where: {
                      AccountNames.matching($0, provider: provider, storeID: storeID)
                  }),
                  let self
            else { return }
            if let found = foundAccount.capabilities, !found.isEmpty {
                capabilities.merge(found) { _, newer in newer }
            }
            if let foundEfforts = foundAccount.reasoningEfforts, !foundEfforts.isEmpty {
                reasoningEfforts.merge(foundEfforts) { _, newer in newer }
            }
            if let foundTiers = foundAccount.serviceTiers, !foundTiers.isEmpty {
                serviceTiers.merge(foundTiers) { _, newer in newer }
            }
            dataSource.update([(0, self.models)])
        }
    }

    private lazy var dataSource = TableDataSource<Int, String, String>(
        tableView: tableView,
        identifier: { $0 },
    ) { [weak self] _, _, model in
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        // The catalog's name where one knows the model; its id under it stays
        // one tap away, on the model's own page.
        content.text = self?.account.displayName(for: model) ?? model
        content.textProperties.numberOfLines = 0
        let values = self.map {
            ModelParameters.values(for: $0.account.provider, storeID: $0.account.storeID, model: model)
        }
        let catalog = self?.capabilities[model]
        // The figure a conversation is read against: the user's when set, and
        // the catalog entry's otherwise.
        let window = values?.contextWindow ?? catalog?.contextWindow
        content.secondaryText = window.map { String(localized: "\($0.formatted()) tokens") }
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.accessoryType = .disclosureIndicator
        cell.accessibilityValue = window.map { String(localized: "\($0.formatted()) tokens") }
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Model Parameters")
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        dataSource.headerTitle = { [weak self] _ in
            self.map { AccountNames.groupTitle(for: $0.account, among: [$0.account]) }
        }
        dataSource.footerTitle = { _ in
            String(localized: "A figure set here is the one your conversations read this model against, in place of what the catalog and the provider report.")
        }
        dataSource.update([(0, models)])
        loadCapabilities()
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let model = dataSource.itemIdentifier(for: indexPath) else { return }
        navigationController?.pushViewController(
            ModelParameterFormController(
                model: model,
                provider: account.provider,
                storeID: account.storeID,
                catalog: capabilities[model],
                catalogEfforts: reasoningEfforts[model] ?? [],
                catalogTiers: serviceTiers[model] ?? [],
                onSave: { [weak self] in self?.dataSource.update([(0, self?.models ?? [])], reconfigure: true) },
            ),
            animated: true,
        )
    }
}

/// One model's figures: the window a conversation is measured against, the
/// most a reply may be, and what the model itself takes — the catalog's answer
/// for it shown first, and the user's where they set one.
final class ModelParameterFormController: TableController {
    private let model: String
    private let provider: AgentProvider
    private let storeID: String?
    /// What the catalogs read this model as, when either named it.
    private let catalog: AgentModelCapabilities?
    private let catalogEfforts: [AgentReasoningEffort]
    private let catalogTiers: [AgentServiceTier]
    private let onSave: () -> Void
    private var values: ModelParameters.Values
    private var window = UITextField()
    private var output = UITextField()
    private var follow = LurosSwitch.make()
    private var images = LurosSwitch.make()
    private var reasoning = LurosSwitch.make()

    private enum Section: Hashable { case catalog, window, output, model, routing }
    private enum Row: Hashable { case entry, follow, window, output, images, reasoning, efforts, wireProtocol, serviceTiers }

    init(
        model: String,
        provider: AgentProvider,
        storeID: String? = nil,
        catalog: AgentModelCapabilities?,
        catalogEfforts: [AgentReasoningEffort] = [],
        catalogTiers: [AgentServiceTier] = [],
        onSave: @escaping () -> Void,
    ) {
        self.model = model
        self.provider = provider
        self.storeID = storeID
        self.catalog = catalog
        self.catalogEfforts = catalogEfforts
        self.catalogTiers = catalogTiers
        self.onSave = onSave
        values = ModelParameters.values(for: provider, storeID: storeID, model: model)
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(model:provider:catalog:onSave:)")
    }

    /// The entry the catalogs found, in their own words: the copy it was read
    /// from, the provider key and the name it spells, and the figures a
    /// conversation is read against — so the window is on the row that names
    /// the entry, not only in a field left empty.
    private var catalogLine: String {
        guard let catalog else { return String(localized: "Not in Any Catalog") }
        let name = catalog.catalogName ?? model
        let copy: String = switch catalog.source {
        case "live":
            String(localized: "Live Provider")
        case "models.dev":
            "models.dev"
        case "family":
            String(localized: "Inherited from \(name)")
        default:
            String(localized: "Built-in Catalog")
        }
        var line: String
        if catalog.source == "family" {
            line = copy
        } else {
            line = catalog.catalogProvider.flatMap { $0.isEmpty ? nil : "\(copy) · \($0)/\(name)" }
                ?? "\(copy) · \(name)"
        }
        var figures: [String] = []
        if let window = catalog.contextWindow {
            figures.append(String(localized: "\(window.formatted()) tokens"))
        }
        if let tokens = catalog.maxTokens {
            figures.append(String(localized: "\(tokens.formatted()) tokens"))
        }
        if let wire = catalog.wireAPI, !wire.isEmpty {
            figures.append(wire)
        }
        if !figures.isEmpty {
            line += " · " + figures.joined(separator: " / ")
        }
        return line
    }

    private var supportsWireProtocolOverride: Bool {
        provider == .githubCopilot || provider.kind == .openAICompatible
    }

    private var supportsServiceTierOverride: Bool {
        provider == .openAICodex
    }

    private var effortsSummary: String {
        if let custom = values.reasoningEfforts, !custom.isEmpty {
            return custom.map(\.rawValue).joined(separator: ", ")
        }
        if !catalogEfforts.isEmpty {
            return String(localized: "Automatic (\(catalogEfforts.map(\.rawValue).joined(separator: ", ")))")
        }
        return String(localized: "Automatic")
    }

    private var wireProtocolSummary: String {
        switch values.wireAPI {
        case "openai-responses": "OpenAI Responses"
        case "openai-completions": "OpenAI Chat Completions"
        case "anthropic-messages": "Anthropic Messages"
        default:
            if let detected = catalog?.wireAPI, !detected.isEmpty {
                String(localized: "Automatic (\(detected))")
            } else {
                String(localized: "Automatic")
            }
        }
    }

    private var serviceTiersSummary: String {
        if let custom = values.serviceTiers {
            if custom.isEmpty {
                return String(localized: "None")
            }
            return custom.map(\.rawValue).joined(separator: ", ")
        }
        if !catalogTiers.isEmpty {
            return String(localized: "Automatic (\(catalogTiers.map(\.rawValue).joined(separator: ", ")))")
        }
        return String(localized: "Automatic")
    }

    private lazy var dataSource = TableDataSource<Section, Row, Row>(
        tableView: tableView,
        identifier: { $0 },
    ) { [weak self] _, _, row in
        guard let self else { return nil }
        switch row {
        case .entry:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            content.text = String(localized: "Catalog Entry")
            content.secondaryText = catalogLine
            content.leadingGlyph(.catalogEntry)
            content.secondaryTextProperties.color = catalog == nil ? .secondaryLabel : .label
            content.secondaryTextProperties.numberOfLines = 0
            cell.contentConfiguration = content
            cell.selectionStyle = .none
            cell.accessibilityValue = catalogLine
            return cell
        case .follow:
            return switchCell(follow, titled: String(localized: "Apply Catalog Figures"))
        case .images:
            return switchCell(images, titled: String(localized: "Takes Images"))
        case .reasoning:
            return switchCell(reasoning, titled: String(localized: "Reasons Before Answering"))
        case .window, .output:
            let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            content.text = row == .window
                ? String(localized: "Context Window")
                : String(localized: "Max Output Tokens")
            content.leadingGlyph(.parameter)
            cell.contentConfiguration = content
            let field = row == .window ? window : output
            field.accessibilityLabel = content.text
            field.frame = CGRect(x: 0, y: 0, width: 120, height: 30)
            cell.accessoryView = field
            return cell
        case .efforts:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            content.text = String(localized: "Reasoning Efforts")
            content.secondaryText = effortsSummary
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            content.leadingGlyph(.parameter)
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityValue = effortsSummary
            return cell
        case .wireProtocol:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            content.text = String(localized: "Wire Protocol")
            content.secondaryText = wireProtocolSummary
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            content.leadingGlyph(.parameter)
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityValue = wireProtocolSummary
            return cell
        case .serviceTiers:
            let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
            var content = cell.defaultContentConfiguration()
            content.text = String(localized: "Service Tiers")
            content.secondaryText = serviceTiersSummary
            content.secondaryTextProperties.color = .secondaryLabel
            content.secondaryTextProperties.numberOfLines = 0
            content.leadingGlyph(.parameter)
            cell.contentConfiguration = content
            cell.accessoryType = .disclosureIndicator
            cell.accessibilityValue = serviceTiersSummary
            return cell
        }
    }

    /// A row that names its switch: the switch speaks its own on and off, and
    /// the row's name is what tells it apart from the others.
    private func switchCell(_ toggle: UIControl & LurosToggleControl, titled title: String) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var content = cell.defaultContentConfiguration()
        content.text = title
        content.textProperties.numberOfLines = 0
        content.leadingGlyph(.parameter)
        cell.contentConfiguration = content
        cell.selectionStyle = .none
        toggle.accessibilityLabel = title
        cell.accessoryView = toggle
        return cell
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // The catalog's name, with the provider's own id above it — the id is
        // what the conversation sends and what a provider's list calls it.
        let name = catalog?.displayName(for: model)
        title = name ?? model
        if name != nil {
            navigationItem.prompt = model
        }
        navigationItem.largeTitleDisplayMode = .never
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        for field in [window, output] {
            let size = UIFont.preferredFont(forTextStyle: .body).pointSize
            field.font = .monospacedDigitSystemFont(ofSize: size, weight: .regular)
            field.adjustsFontForContentSizeCategory = true
            field.keyboardType = .numberPad
            field.textAlignment = .right
            field.placeholder = String(localized: "Model's Own")
            field.accessibilityValue = field.placeholder
        }
        window.text = values.contextWindow.map { "\($0)" }
        output.text = values.maxTokens.map { "\($0)" }
        // A switch starts where the model is read now: the user's answer when
        // they set one, and the catalog's otherwise. Only a switch they move
        // is saved as theirs.
        follow.isOn = values.followsCatalog ?? true
        follow.addAction(UIAction { [weak self] _ in
            self?.values.followsCatalog = self?.follow.isOn
        }, for: .valueChanged)
        images.isOn = values.acceptsImages ?? catalog?.acceptsImages ?? false
        images.addAction(UIAction { [weak self] _ in
            self?.values.acceptsImages = self?.images.isOn
        }, for: .valueChanged)
        reasoning.isOn = values.reasoning ?? catalog?.reasoning ?? false
        reasoning.addAction(UIAction { [weak self] _ in
            self?.values.reasoning = self?.reasoning.isOn
        }, for: .valueChanged)
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: String(localized: "Save"),
            primaryAction: UIAction { [weak self] _ in self?.save() },
        )
        dataSource.footerTitle = { [weak self] section in
            guard let self else { return nil }
            switch section {
            case .catalog:
                return catalog == nil
                    ? String(localized: "Neither the catalog Luros ships nor its models.dev copy names this model, so what your provider reports is used.")
                    : String(localized: "Luros looks a model up by the full name your provider is asked for, and reads it by what the catalog says. Turn this off for an endpoint that refuses a figure it does not honour.")
            case .window:
                return String(localized: "Tokens a conversation may take before your agent compacts it. Leave it empty to use the catalog's figure, or the model's own.")
            case .output:
                return String(localized: "The most a reply may be. Leave it empty to use the catalog's figure, or the model's own.")
            case .model:
                return String(localized: "A switch here overrides the catalog. A model read as text only is sent no images: theirs are dropped before the message goes.")
            case .routing:
                return String(localized: "Leave these options on Automatic unless a newly released model is missing thinking levels, service tiers, or uses a different wire protocol.")
            }
        }
        var routingRows: [Row] = [.efforts]
        if supportsWireProtocolOverride { routingRows.append(.wireProtocol) }
        if supportsServiceTierOverride { routingRows.append(.serviceTiers) }
        dataSource.update([
            (.catalog, [.entry, .follow]),
            (.window, [.window]),
            (.output, [.output]),
            (.model, [.images, .reasoning]),
            (.routing, routingRows),
        ])
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = dataSource.itemIdentifier(for: indexPath) else { return }
        switch row {
        case .efforts:
            let picker = ModelOptionMultiPickerController(
                title: String(localized: "Reasoning Efforts"),
                options: AgentReasoningEffort.allCases.map { ($0.rawValue, $0.rawValue) },
                selected: values.reasoningEfforts?.map(\.rawValue),
            ) { [weak self] picked in
                self?.values.reasoningEfforts = picked?.compactMap(AgentReasoningEffort.init(rawValue:))
                self?.dataSource.update(self?.currentSections() ?? [], reconfigure: true)
            }
            navigationController?.pushViewController(picker, animated: true)
        case .wireProtocol:
            let picker = ModelProtocolPickerController(selected: values.wireAPI) { [weak self] picked in
                self?.values.wireAPI = picked
                self?.dataSource.update(self?.currentSections() ?? [], reconfigure: true)
            }
            navigationController?.pushViewController(picker, animated: true)
        case .serviceTiers:
            let picker = ModelOptionMultiPickerController(
                title: String(localized: "Service Tiers"),
                options: AgentServiceTier.allCases.map { ($0.rawValue, $0.rawValue.capitalized) },
                selected: values.serviceTiers?.map(\.rawValue),
            ) { [weak self] picked in
                self?.values.serviceTiers = picked?.compactMap(AgentServiceTier.init(rawValue:))
                self?.dataSource.update(self?.currentSections() ?? [], reconfigure: true)
            }
            navigationController?.pushViewController(picker, animated: true)
        default:
            break
        }
    }

    private func currentSections() -> [(Section, [Row])] {
        var routingRows: [Row] = [.efforts]
        if supportsWireProtocolOverride { routingRows.append(.wireProtocol) }
        if supportsServiceTierOverride { routingRows.append(.serviceTiers) }
        return [
            (.catalog, [.entry, .follow]),
            (.window, [.window]),
            (.output, [.output]),
            (.model, [.images, .reasoning]),
            (.routing, routingRows),
        ]
    }

    private func save() {
        guard let contextWindow = figure(window.text), let maxTokens = figure(output.text) else {
            presentNotice(
                title: "Invalid Value",
                message: "Enter a whole number of tokens, or leave the field empty.",
            )
            return
        }
        values.contextWindow = contextWindow
        values.maxTokens = maxTokens
        ModelParameters.save(values, for: provider, storeID: storeID, model: model)
        onSave()
        navigationController?.popViewController(animated: true)
    }

    /// A field's figure: nil for an empty one, and `Int.min` for text that is
    /// not a whole positive number, which `save` refuses.
    private func figure(_ text: String?) -> Int?? {
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .some(nil) }
        guard let value = Int(trimmed), value > 0 else { return nil }
        return .some(value)
    }
}

private final class ModelOptionMultiPickerController: TableController {
    private let options: [(value: String, title: String)]
    private var selected: Set<String>?
    private let onChange: ([String]?) -> Void

    init(
        title: String,
        options: [(value: String, title: String)],
        selected: [String]?,
        onChange: @escaping ([String]?) -> Void,
    ) {
        self.options = options
        self.selected = selected.map(Set.init)
        self.onChange = onChange
        super.init(style: .insetGrouped)
        self.title = title
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "option")
    }

    override func numberOfSections(in _: UITableView) -> Int {
        2
    }

    override func tableView(_: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 ? 1 : options.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "option", for: indexPath)
        var content = cell.defaultContentConfiguration()
        if indexPath.section == 0 {
            content.text = String(localized: "Automatic")
            let isAuto = selected == nil || selected?.isEmpty == true
            cell.accessoryType = isAuto ? .checkmark : .none
            cell.accessibilityTraits = isAuto ? [.button, .selected] : [.button]
        } else {
            let option = options[indexPath.row]
            content.text = option.title
            let isSelected = selected?.contains(option.value) == true
            cell.accessoryType = isSelected ? .checkmark : .none
            cell.accessibilityTraits = isSelected ? [.button, .selected] : [.button]
        }
        cell.contentConfiguration = content
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            selected = nil
            onChange(nil)
        } else {
            let value = options[indexPath.row].value
            var next = selected ?? []
            if !next.insert(value).inserted {
                next.remove(value)
            }
            if next.isEmpty {
                selected = nil
                onChange(nil)
            } else {
                selected = next
                let ordered = options.map(\.value).filter { next.contains($0) }
                onChange(ordered)
            }
        }
        tableView.reloadData()
    }
}

private final class ModelProtocolPickerController: TableController {
    private let options: [(value: String?, title: String)] = [
        (nil, String(localized: "Automatic")),
        ("openai-responses", "OpenAI Responses"),
        ("openai-completions", "OpenAI Chat Completions"),
        ("anthropic-messages", "Anthropic Messages"),
    ]
    private var selected: String?
    private let onChange: (String?) -> Void

    init(selected: String?, onChange: @escaping (String?) -> Void) {
        self.selected = selected
        self.onChange = onChange
        super.init(style: .insetGrouped)
        title = String(localized: "Wire Protocol")
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.largeTitleDisplayMode = .never
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "protocol")
    }

    override func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        options.count
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "protocol", for: indexPath)
        let option = options[indexPath.row]
        var content = cell.defaultContentConfiguration()
        content.text = option.title
        cell.contentConfiguration = content
        let isSelected = selected == option.value
        cell.accessoryType = isSelected ? .checkmark : .none
        cell.accessibilityTraits = isSelected ? [.button, .selected] : [.button]
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        selected = options[indexPath.row].value
        onChange(selected)
        tableView.reloadData()
    }
}
