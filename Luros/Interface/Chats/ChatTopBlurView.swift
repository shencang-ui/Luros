import UIKit

/// WindowServer GPU progressive variable blur over the chat's navigation bar.
/// Uses `CABackdropLayer` + `CAFilter("variableBlur")` on iOS 17+ (0% app CPU,
/// zero `CALayer.render(in:)` snapshots) and a clean gradient fallback on iOS 16.
/// Reference: https://github.com/nikstar/VariableBlur
final class ChatTopBlurView: UIView {
    override class var layerClass: AnyClass {
        guard #available(iOS 17, *) else { return CALayer.self }
        return NSClassFromString("CABackdropLayer") ?? CALayer.self
    }

    /// What the conversation is drawn on, so the frost above it matches the
    /// page or paper seamlessly without graying out custom wallpapers.
    var background: ChatBackground = .none {
        didSet { updateFrost() }
    }

    private let frost = CAGradientLayer()
    private var variableBlurFilter: NSObject?
    private var observer: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        isOpaque = false
        backgroundColor = .clear
        frost.locations = [0, 1]
        layer.addSublayer(frost)
        observer = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            self?.updateFrost()
        }
        if #available(iOS 17, *),
           let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
           let filter = filterClass.perform(
               NSSelectorFromString("filterWithType:"),
               with: "variableBlur",
           )?.takeUnretainedValue() as? NSObject
        {
            let gradient = CAGradientLayer()
            gradient.frame = CGRect(x: 0, y: 0, width: 2, height: 128)
            gradient.colors = [
                UIColor.black.cgColor,
                UIColor.black.cgColor,
                UIColor.clear.cgColor,
            ]
            gradient.locations = [0, 0.62, 1]
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let mask = UIGraphicsImageRenderer(size: gradient.bounds.size, format: format)
                .image { gradient.render(in: $0.cgContext) }
            filter.setValue(10.0, forKey: "inputRadius")
            filter.setValue(mask.cgImage, forKey: "inputMaskImage")
            filter.setValue(true, forKey: "inputNormalizeEdges")
            variableBlurFilter = filter
        }
        updateFrost()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frost.frame = bounds
        CATransaction.commit()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        updateFrost()
    }

    @objc dynamic private func updateFrost() {
        let color: UIColor
        switch background {
        case .none:
            color = UIColor.pageBackground.resolvedColor(with: traitCollection)
        case let .paper(paper):
            color = ChatBackgroundView.base(paper, traits: traitCollection)
                .resolvedColor(with: traitCollection)
        case .image:
            let picture = ChatBackgroundView.topTint() ?? ChatBackgroundView.pictureTint()
            let fade = CGFloat(ChatBackground.opacity)
            color = picture.map { ChatBackgroundView.over($0, on: UIColor.pageBackground, opacity: fade) }
                ?? UIColor.pageBackground.resolvedColor(with: traitCollection)
        }

        let reduceTransparency = UIAccessibility.isReduceTransparencyEnabled
        let useBackdropBlur = !reduceTransparency && variableBlurFilter != nil
        layer.filters = useBackdropBlur ? variableBlurFilter.map { [$0] } : nil
        if layer.isKind(of: NSClassFromString("CABackdropLayer") ?? CALayer.self),
           layer.responds(to: NSSelectorFromString("setEnabled:"))
        {
            layer.setValue(useBackdropBlur, forKey: "enabled")
        }

        if reduceTransparency {
            frost.locations = [0, 0.85, 1]
            frost.colors = [color.cgColor, color.cgColor, color.withAlphaComponent(0).cgColor]
            return
        }

        if case .image = background {
            let cleanTint: UIColor = traitCollection.userInterfaceStyle == .dark ? .black : .white
            let topAlpha: CGFloat = useBackdropBlur ? 0.18 : 0.45
            let midAlpha: CGFloat = useBackdropBlur ? 0.06 : 0.18
            frost.locations = [0, 0.65, 1]
            frost.colors = [
                cleanTint.withAlphaComponent(topAlpha).cgColor,
                cleanTint.withAlphaComponent(midAlpha).cgColor,
                cleanTint.withAlphaComponent(0).cgColor,
            ]
        } else {
            let topAlpha: CGFloat = useBackdropBlur ? 0.72 : 0.90
            let midAlpha: CGFloat = useBackdropBlur ? 0.32 : 0.50
            frost.locations = [0, 0.62, 1]
            frost.colors = [
                color.withAlphaComponent(topAlpha).cgColor,
                color.withAlphaComponent(midAlpha).cgColor,
                color.withAlphaComponent(0).cgColor,
            ]
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window, layer.isKind(of: NSClassFromString("CABackdropLayer") ?? CALayer.self) else { return }
        layer.setValue(window.traitCollection.displayScale, forKey: "scale")
    }
}
