import UIKit

/// The list that opens on a leading slash: what can be run, filtered by what
/// has been typed, one row each. A skill says so, since the same name shape
/// comes from two places and only one of them is a skill.
final class ComposerCommandMenu: UIView {
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var glassEffectView: UIVisualEffectView?
    private var liquidGlassView: LiquidGlassView?
    private let contentHost: UIView
    private var appearanceObserver: NSObjectProtocol?
    private(set) var commands: [ComposerCommand] = []

    /// Chosen by tap: the row's own name.
    var onPick: ((ComposerCommand) -> Void)?

    weak var backdropSourceView: UIView? {
        didSet {
            liquidGlassView?.backdropSourceView = backdropSourceView
        }
    }

    private let rowHeight: CGFloat = 44

    override init(frame: CGRect) {
        let host = UIView()
        if #available(iOS 26, *) {
            let effect = UIVisualEffectView(effect: UIGlassEffect())
            effect.layer.cornerRadius = ComposerMetrics.Radius.lg
            effect.layer.cornerCurve = .continuous
            effect.clipsToBounds = true
            glassEffectView = effect
            contentHost = effect.contentView
        } else {
            let liquidGlass = LiquidGlassView(
                style: .custom(LiquidGlassPreset.surface(shadowOpacity: 0.16)),
                shape: .roundedRect(cornerRadius: ComposerMetrics.Radius.lg, continuous: true),
                isInteractive: false
            )
            liquidGlass.isUserInteractionEnabled = false
            liquidGlass.captureScale = 1.0
            LiquidGlassPreset.bind(liquidGlass) { LiquidGlassPreset.surface(shadowOpacity: 0.16) }
            liquidGlassView = liquidGlass
            contentHost = host
        }
        super.init(frame: frame)

        layer.cornerRadius = ComposerMetrics.Radius.lg
        layer.cornerCurve = .continuous
        if let glassEffectView {
            backgroundColor = .clear
            clipsToBounds = false
            addSubview(glassEffectView)
        } else if let liquidGlassView {
            addSubview(liquidGlassView)
            addSubview(contentHost)
            appearanceObserver = NotificationCenter.default.addObserver(
                forName: LiquidGlassAppearance.changed,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.applyGlassAppearance()
                }
            }
            applyGlassAppearance()
        }

        tableView.dataSource = self
        tableView.delegate = self
        tableView.backgroundColor = .clear
        tableView.separatorInset = UIEdgeInsets(
            top: 0, left: ComposerMetrics.Spacing.md, bottom: 0, right: 0,
        )
        tableView.rowHeight = rowHeight
        tableView.register(CommandCell.self, forCellReuseIdentifier: "command")
        tableView.keyboardDismissMode = .none
        contentHost.addSubview(tableView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    deinit {
        if let appearanceObserver {
            NotificationCenter.default.removeObserver(appearanceObserver)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyGlassAppearance()
    }

    private func applyGlassAppearance() {
        guard #unavailable(iOS 26) else { return }
        let useGlass = LiquidGlassAppearance.isEnabled
        liquidGlassView?.isHidden = !useGlass
        if useGlass {
            backgroundColor = .clear
            layer.borderWidth = 0
            clipsToBounds = false
        } else {
            backgroundColor = .secondarySystemGroupedBackground
            layer.borderWidth = 1 / UIScreen.main.scale
            layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
            clipsToBounds = true
        }
    }

    func show(_ commands: [ComposerCommand]) {
        let changed = commands.map(\.id) != self.commands.map(\.id)
        self.commands = commands
        if changed {
            tableView.reloadData()
        }
        isHidden = commands.isEmpty
        setNeedsLayout()
    }

    /// As tall as the rows, up to a limit past which it scrolls.
    var preferredHeight: CGFloat {
        guard !commands.isEmpty else { return 0 }
        let rows = CGFloat(min(commands.count, 4)) * rowHeight
        return rows + ComposerMetrics.Spacing.xs * 2
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glassEffectView?.frame = bounds
        liquidGlassView?.frame = bounds
        if glassEffectView == nil {
            contentHost.frame = bounds
        }
        tableView.frame = contentHost.bounds.insetBy(dx: 0, dy: ComposerMetrics.Spacing.xs)
    }
}

extension ComposerCommandMenu: UITableViewDataSource, UITableViewDelegate {
    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        commands.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "command", for: indexPath)
        guard let cell = cell as? CommandCell else { return cell }
        cell.show(commands[indexPath.row])
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard commands.indices.contains(indexPath.row) else { return }
        onPick?(commands[indexPath.row])
    }
}

private final class CommandCell: UITableViewCell {
    private let nameLabel = UILabel()
    private let summaryLabel = UILabel()
    private let kindLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)

        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .default

        nameLabel.font = .preferredFont(forTextStyle: .subheadline)
        nameLabel.adjustsFontForContentSizeCategory = true
        nameLabel.textColor = .tintColor
        nameLabel.setContentHuggingPriority(.required, for: .horizontal)
        nameLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        summaryLabel.font = .preferredFont(forTextStyle: .caption1)
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.textColor = .secondaryLabel
        summaryLabel.lineBreakMode = .byTruncatingTail

        kindLabel.font = .preferredFont(forTextStyle: .caption2)
        kindLabel.adjustsFontForContentSizeCategory = true
        kindLabel.textColor = .tintColor

        for label in [nameLabel, summaryLabel, kindLabel] {
            label.isUserInteractionEnabled = false
            contentView.addSubview(label)
        }
        // The cell joins three labels into one sentence, which UIKit only reads
        // when the cell is the element; a cell it does not treat as one is
        // walked past and its subviews read instead.
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(style:reuseIdentifier:)")
    }

    func show(_ command: ComposerCommand) {
        nameLabel.text = command.display
        summaryLabel.text = command.summary
        // A skill and a plugin command both stay in the box until the reader
        // sends them; an action runs the moment its row is tapped. The label
        // is where the reader sees which is which.
        let kind: String? = switch command.kind {
        case .skill: String(localized: "Skill")
        case .plugin: String(localized: "Plugin")
        case .action: nil
        }
        kindLabel.text = kind
        kindLabel.isHidden = kind == nil
        accessibilityLabel = [
            command.display,
            command.summary,
            kind ?? String(localized: "Command"),
        ].joined(separator: ", ")
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        let inset = ComposerMetrics.Spacing.md
        let kindWidth = kindLabel.isHidden ? 0 : kindLabel.intrinsicContentSize.width
        let kindRoom = kindLabel.isHidden ? 0 : kindWidth + ComposerMetrics.Spacing.sm

        nameLabel.frame = CGRect(
            x: inset,
            y: 6,
            width: max(0, contentView.bounds.width - inset * 2 - kindRoom),
            height: nameLabel.font.lineHeight,
        )
        kindLabel.frame = directionalFrame(CGRect(
            x: contentView.bounds.width - inset - kindWidth,
            y: nameLabel.frame.minY,
            width: kindWidth,
            height: nameLabel.font.lineHeight,
        ))
        summaryLabel.frame = CGRect(
            x: inset,
            y: nameLabel.frame.maxY + 2,
            width: max(0, contentView.bounds.width - inset * 2),
            height: summaryLabel.font.lineHeight,
        )
    }
}
