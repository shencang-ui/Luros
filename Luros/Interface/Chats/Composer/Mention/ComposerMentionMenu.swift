import UIKit

/// The files behind an `@`, filtered by what has been typed, one row each.
/// Paths are shown relative to the project, which is how they are written into
/// the message.
final class ComposerMentionMenu: UIView {
    private let tableView = UITableView(frame: .zero, style: .plain)
    private var glassEffectView: UIVisualEffectView?
    private var liquidGlassView: LiquidGlassView?
    private let contentHost: UIView
    private var appearanceObserver: NSObjectProtocol?
    private(set) var state: ComposerMentionState = .idle

    var onPick: ((String) -> Void)?

    weak var backdropSourceView: UIView? {
        didSet {
            liquidGlassView?.backdropSourceView = backdropSourceView
        }
    }

    private let rowHeight: CGFloat = 36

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
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "mention")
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

    func show(_ state: ComposerMentionState) {
        let changed = !sameRows(state, self.state)
        self.state = state
        if changed {
            tableView.reloadData()
        }
        isHidden = preferredHeight == 0
        setNeedsLayout()
    }

    private func sameRows(_ lhs: ComposerMentionState, _ rhs: ComposerMentionState) -> Bool {
        switch (lhs, rhs) {
        case let (.ready(a), .ready(b)): a == b
        case (.loading, .loading), (.unavailable, .unavailable), (.idle, .idle): true
        case let (.failed(a), .failed(b)): a == b
        default: false
        }
    }

    /// The rows on offer; one row for a sentence when there is nothing to pick.
    private var rows: [String] {
        switch state {
        case .idle: []
        case .loading: [String(localized: "Reading the project…")]
        case let .ready(files): files
        case .unavailable: [String(localized: "This conversation has no project")]
        case let .failed(message): [message]
        }
    }

    private var isPickable: Bool {
        if case .ready = state { return true }
        return false
    }

    var preferredHeight: CGFloat {
        let count = rows.count
        guard count > 0 else { return 0 }
        return CGFloat(min(count, 5)) * rowHeight + ComposerMetrics.Spacing.xs * 2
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

extension ComposerMentionMenu: UITableViewDataSource, UITableViewDelegate {
    func tableView(_: UITableView, numberOfRowsInSection _: Int) -> Int {
        rows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "mention", for: indexPath)
        cell.backgroundColor = .clear
        cell.contentView.backgroundColor = .clear
        var content = cell.defaultContentConfiguration()
        content.text = rows[indexPath.row]
        content.textProperties.font = .preferredFont(forTextStyle: .footnote)
        content.textProperties.color = isPickable ? .label : .secondaryLabel
        content.textProperties.numberOfLines = 1
        content.textProperties.lineBreakMode = .byTruncatingMiddle
        cell.contentConfiguration = content
        cell.selectionStyle = isPickable ? .default : .none
        cell.accessibilityLabel = content.text
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard isPickable, rows.indices.contains(indexPath.row) else { return }
        onPick?(rows[indexPath.row])
    }
}
