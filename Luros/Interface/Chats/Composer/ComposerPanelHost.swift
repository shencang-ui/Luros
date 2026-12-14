import Combine
import UIKit

/// One panel that opens above the composer: a card that holds a header and a
/// body, grows into place, and gets out of the way when something else opens.
///
/// The bands belong to the composer, so a panel takes its room from the row it
/// sits in rather than from a window of its own.
class ComposerPanel: UIView {
    /// How tall the panel wants to be, header and body together. Zero keeps it
    /// out of the layout entirely.
    let heightPublisher: CurrentValueSubject<CGFloat, Never> = .init(0)
    var cancellables: Set<AnyCancellable> = .init()

    /// What a caller tells a panel to do when another one opens.
    var collapseAction: (() -> Void)?

    /// A panel opens only when something asks it to. It starts folded, with
    /// the height it publishes at zero, so the first tap on the control that
    /// opens it does what it says rather than folding what was never there.
    private(set) var isExpanded = false {
        didSet { updateExpansion() }
    }

    /// Set by the host when the composer is covered by something else: the
    /// panel stays built, and draws nothing.
    var isSuppressed = false {
        didSet { updateExpansion() }
    }

    let header = UIControl()
    let titleLabel = UILabel()
    let chevron = UIImageView()
    let body = UIView()

    private var wasExpandedBeforeSuppressing = true
    /// The glass the composer itself is made of, so a panel opening over it
    /// is the same surface rather than a white card.
    private var glassView: UIVisualEffectView?
    private var liquidGlassView: LiquidGlassView?
    private var appearanceObserver: NSObjectProtocol?

    weak var backdropSourceView: UIView? {
        didSet {
            liquidGlassView?.backdropSourceView = backdropSourceView
        }
    }

    required init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        clipsToBounds = false

        layer.cornerRadius = ComposerMetrics.Radius.lg
        layer.cornerCurve = .continuous
        backgroundColor = .clear
        layer.borderWidth = 0
        if #available(iOS 26, *) {
            let glass = UIGlassEffect()
            let effect = UIVisualEffectView(effect: glass)
            effect.isUserInteractionEnabled = false
            effect.layer.cornerRadius = ComposerMetrics.Radius.lg
            effect.layer.cornerCurve = .continuous
            effect.clipsToBounds = true
            effect.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(effect)
            glassView = effect
        } else {
            let effect = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
            effect.isUserInteractionEnabled = false
            effect.layer.cornerRadius = ComposerMetrics.Radius.lg
            effect.layer.cornerCurve = .continuous
            effect.clipsToBounds = true
            effect.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(effect)
            glassView = effect

            let liquidGlass = LiquidGlassView(
                style: .custom(LiquidGlassPreset.surface(shadowOpacity: 0.14)),
                shape: .roundedRect(cornerRadius: ComposerMetrics.Radius.lg, continuous: true),
                isInteractive: false
            )
            liquidGlass.isUserInteractionEnabled = false
            liquidGlass.captureScale = 1.0
            LiquidGlassPreset.bind(liquidGlass) { LiquidGlassPreset.surface(shadowOpacity: 0.14) }
            insertSubview(liquidGlass, at: 0)
            liquidGlassView = liquidGlass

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

        titleLabel.font = .preferredFont(forTextStyle: .subheadline)
        titleLabel.textColor = .secondaryLabel
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 1

        chevron.image = UIImage(systemName: "chevron.down")
        chevron.tintColor = .tertiaryLabel
        chevron.contentMode = .scaleAspectFit
        chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(scale: .small)

        header.isAccessibilityElement = true
        header.accessibilityTraits = .button
        header.addTarget(self, action: #selector(toggled), for: .primaryActionTriggered)
        // `primaryActionTriggered` reaches a plain UIControl only when the
        // system decides it is a button; on some versions it does not. The
        // touch itself is the one event that always arrives.
        header.addTarget(self, action: #selector(toggled), for: .touchUpInside)

        for view in [header, body] {
            addSubview(view)
        }
        header.addSubview(titleLabel)
        header.addSubview(chevron)

        initializeViews()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    /// Builds what the body holds. Overrides call `super` first.
    func initializeViews() {}

    /// The header's sentence, drawn and read.
    func setTitle(_ text: String) {
        titleLabel.text = text
        header.accessibilityLabel = text
    }

    /// Whether a tap can fold it: a panel with nothing to hide says no.
    func setCollapsible(_ collapsible: Bool) {
        header.isUserInteractionEnabled = collapsible
        header.accessibilityTraits = collapsible ? .button : .staticText
        chevron.isHidden = !collapsible
    }

    /// A panel that is only a body: no title band, no chevron, nothing to fold
    /// by tapping what it draws. The control that opened it folds it again,
    /// and the panel takes the room its content asks for.
    func setHeaderless() {
        header.isHidden = true
        setCollapsible(false)
    }

    func setExpanded(_ expanded: Bool) {
        guard isExpanded != expanded else { return }
        isExpanded = expanded
    }

    @objc private func toggled() {
        // Inside an open panel that is shutting, a tap lands on nothing.
        guard !isSuppressed else { return }
        isExpanded.toggle()
    }

    /// A host closing every panel before one opens elsewhere.
    func collapse() {
        collapseAction?()
    }

    private func updateExpansion() {
        let shown = isExpanded && !isSuppressed
        chevron.transform = CGAffineTransform(rotationAngle: shown ? 0 : -.pi / 2)
        body.isHidden = !shown
        publishHeight()
        expansionDidChange()
        setNeedsLayout()
    }

    /// Opened, folded, covered or uncovered, whoever asked. A subclass whose
    /// own drawing follows the state overrides it.
    func expansionDidChange() {}

    /// Tells the composer the height the panel takes now: all of it while
    /// open, `foldedHeight` while folded, nothing while something covers the
    /// composer. A subclass calls it when what it holds changes.
    func publishHeight() {
        let height = isSuppressed ? 0 : isExpanded ? preferredHeight : foldedHeight
        heightPublisher.send(height)
    }

    /// The height the panel keeps while folded. Zero takes it out of the
    /// layout until something opens it; a panel whose folded line is worth
    /// reading on its own (the to-do list's) keeps that line.
    var foldedHeight: CGFloat { 0 }

    /// What the panel measures once it is built. A subclass overrides it when
    /// its body has a fixed height of its own.
    var preferredHeight: CGFloat {
        ComposerMetrics.Spacing.sm
            + headerHeight
            + (body.isHidden ? 0 : maxBodyHeight)
            + ComposerMetrics.Spacing.sm
    }

    /// The header's own height: what a subclass measures its body against. A
    /// headerless panel has none, and its body starts where the header would.
    var headerHeight: CGFloat {
        guard !header.isHidden else { return 0 }
        return max(titleLabel.font.lineHeight, chevron.intrinsicContentSize.height) + ComposerMetrics.Spacing.sm
    }

    /// How tall the body may grow before it scrolls.
    var maxBodyHeight: CGFloat { ComposerMetrics.Panel.maxBodyHeight }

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
        glassView?.isHidden = useGlass
        if useGlass {
            layer.borderWidth = 0
        } else {
            layer.borderWidth = 1 / UIScreen.main.scale
            layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        glassView?.frame = bounds
        liquidGlassView?.frame = bounds
        let inset = ComposerMetrics.Spacing.md
        let chevronSize = chevron.isHidden ? 0 : chevron.intrinsicContentSize.width
        let chevronRoom = chevron.isHidden ? 0 : chevronSize + ComposerMetrics.Spacing.sm

        header.frame = CGRect(
            x: inset,
            y: ComposerMetrics.Spacing.sm,
            width: bounds.width - inset * 2,
            height: headerHeight,
        )
        titleLabel.frame = CGRect(
            x: 0,
            y: (header.bounds.height - titleLabel.font.lineHeight) / 2,
            width: max(0, header.bounds.width - chevronRoom),
            height: titleLabel.font.lineHeight,
        )
        chevron.frame = directionalFrame(CGRect(
            x: header.bounds.width - chevronSize,
            y: (header.bounds.height - chevron.intrinsicContentSize.height) / 2,
            width: chevronSize,
            height: chevron.intrinsicContentSize.height,
        ))

        body.frame = CGRect(
            x: inset,
            y: header.frame.maxY,
            width: bounds.width - inset * 2,
            height: max(0, bounds.height - header.frame.maxY - ComposerMetrics.Spacing.sm),
        )
    }
}

/// The panels above a composer, and the rule that only one is open at a time:
/// opening one closes the rest, and something covering the composer closes all.
final class ComposerPanelHost {
    private(set) var panels: [ComposerPanel] = []
    private var cancellables: Set<AnyCancellable> = .init()

    /// Told when any panel's height changes, so the composer lays out again.
    var onHeightChanged: (() -> Void)?

    /// Whether anything is open, which a caller asks before it decides to cover
    /// the composer.
    var isAnyExpanded: Bool {
        panels.contains { $0.isExpanded && !$0.isSuppressed }
    }

    func add(_ panel: ComposerPanel) {
        panels.append(panel)
        // A panel that folds its own way keeps the way; one that does not
        // folds to nothing.
        if panel.collapseAction == nil {
            panel.collapseAction = { [weak panel] in
                panel?.setExpanded(false)
            }
        }
        panel.heightPublisher
            .removeDuplicates()
            .ensureMainThread()
            .sink { [weak self] _ in self?.onHeightChanged?() }
            .store(in: &cancellables)
    }

    /// Everything out of the way: a sheet, an approval, a keyboard on a small
    /// screen.
    func suppressAll(_ suppressed: Bool) {
        for panel in panels {
            panel.isSuppressed = suppressed
        }
    }

    /// Close every panel, for a tap on the page or a send.
    func collapseAll() {
        for panel in panels where panel.isExpanded {
            panel.setExpanded(false)
        }
    }
}
