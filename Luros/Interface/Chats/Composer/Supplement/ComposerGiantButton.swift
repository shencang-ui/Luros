// Lakr233's Inhouse Code, from FlowDown.
// I CAN DO WHAT THE FUCK I WANT.

import UIKit

/// FlowDown's square icon tile with its caption underneath.
///
/// The panel sits below the composer's glass card, on the chat's background
/// rather than on it, so the tile carries that same material itself: its 5%
/// wash was all but invisible over a picture, and the icon and caption with
/// it.
final class ComposerGiantButton: UIButton {
    private let iconView = UIImageView()
    private var backgroundView: UIVisualEffectView?
    private var liquidGlassView: LiquidGlassView?
    private let contentContainer: UIView
    private let labelView = UILabel()
    @objc dynamic var actionBlock: () -> Void = {}

    weak var backdropSourceView: UIView? {
        didSet {
            liquidGlassView?.backdropSourceView = backdropSourceView
        }
    }

    init(title: String, icon: String) {
        if #available(iOS 26, *) {
            let effect = UIVisualEffectView(effect: UIGlassEffect())
            effect.clipsToBounds = true
            effect.layer.cornerRadius = 16
            effect.layer.cornerCurve = .continuous
            effect.isUserInteractionEnabled = false
            backgroundView = effect
            contentContainer = effect.contentView
        } else {
            let liquidGlass = LiquidGlassView(
                style: .custom(LiquidGlassPreset.control(shadowOpacity: 0.14)),
                shape: .roundedRect(cornerRadius: 16, continuous: true),
                isInteractive: false
            )
            liquidGlass.isUserInteractionEnabled = false
            liquidGlass.captureScale = 1.0
            LiquidGlassPreset.bind(liquidGlass) { LiquidGlassPreset.control(shadowOpacity: 0.14) }
            liquidGlassView = liquidGlass
            contentContainer = liquidGlass.contentView
        }
        super.init(frame: .zero)
        clipsToBounds = false
        if let backgroundView {
            addSubview(backgroundView)
        } else if let liquidGlassView {
            addSubview(liquidGlassView)
        }
        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .label.withAlphaComponent(0.75)
        iconView.image = UIImage(named: icon)?.withRenderingMode(.alwaysTemplate)
        contentContainer.addSubview(iconView)
        labelView.text = title
        labelView.textAlignment = .center
        labelView.font = .preferredFont(forTextStyle: .footnote)
        labelView.adjustsFontForContentSizeCategory = true
        labelView.adjustsFontSizeToFitWidth = true
        labelView.minimumScaleFactor = 0.7
        labelView.textColor = .secondaryLabel
        contentContainer.addSubview(labelView)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = title
        addTarget(self, action: #selector(onTapped), for: .primaryActionTriggered)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(title:icon:)")
    }

    @objc dynamic private func onTapped() {
        actionBlock()
    }

    override var isHighlighted: Bool {
        didSet {
            contentContainer.alpha = isHighlighted ? 0.45 : 1
            if let liquidGlassView {
                let target: CGAffineTransform = (isHighlighted && !UIAccessibility.isReduceMotionEnabled)
                    ? CGAffineTransform(scaleX: 1.045, y: 1.045)
                    : .identity
                UIView.animate(
                    withDuration: isHighlighted ? 0.16 : 0.36,
                    delay: 0,
                    usingSpringWithDamping: isHighlighted ? 0.72 : 0.60,
                    initialSpringVelocity: 0.6,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    liquidGlassView.transform = target
                }
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backgroundView?.frame = bounds
        liquidGlassView?.frame = bounds
        // The caption is on the glass with the icon now, so the tile's height
        // is the button's whole height: the icon sits in what the caption
        // leaves over it.
        let labelHeight = max(32, labelView.font.lineHeight + 12)
        let iconArea = max(0, bounds.height - labelHeight)
        iconView.frame = CGRect(
            x: (bounds.width - 28) / 2,
            y: (iconArea - 28) / 2,
            width: 28,
            height: 28,
        )
        labelView.frame = CGRect(
            x: 8,
            y: iconArea,
            width: max(0, bounds.width - 16),
            height: min(labelHeight, bounds.height),
        )
    }
}