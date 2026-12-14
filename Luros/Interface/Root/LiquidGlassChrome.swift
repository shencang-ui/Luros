import ObjectiveC
import UIKit

/// Controls whether iOS 16–25 Liquid Glass surfaces are enabled and whether they
/// render with the default frosted `.regular` or optional crystal `.clear` style.
@MainActor
enum LiquidGlassAppearance {
    static let changed = Notification.Name("com.fluoxetine.luros.liquidGlassAppearanceChanged")
    private static let enabledKey = "ui.liquidGlass.enabled"
    private static let clearKey = "ui.liquidGlass.clearStyle"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set {
            let current = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
            guard newValue != current else { return }
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            NotificationCenter.default.post(name: changed, object: nil)
            if newValue {
                LiquidGlass.invalidateAllBackdrops()
            } else {
                LiquidGlassScheduler.shared.updateDisplayLinkState()
            }
        }
    }

    static var isClearStyle: Bool {
        get { UserDefaults.standard.bool(forKey: clearKey) }
        set {
            guard newValue != UserDefaults.standard.bool(forKey: clearKey) else { return }
            UserDefaults.standard.set(newValue, forKey: clearKey)
            NotificationCenter.default.post(name: changed, object: nil)
            LiquidGlass.invalidateAllBackdrops()
        }
    }
}

/// Shared optical Liquid Glass configurations for Luros on iOS 16–25, switching
/// dynamically between `.regular` (default) and `.clear` via `LiquidGlassAppearance`.
enum LiquidGlassPreset {
    private static var bindingKey: UInt8 = 0

    private final class AppearanceToken: NSObject {
        private var observer: NSObjectProtocol?

        init(onUpdate: @escaping @MainActor () -> Void) {
            super.init()
            observer = NotificationCenter.default.addObserver(
                forName: LiquidGlassAppearance.changed,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated {
                    onUpdate()
                }
            }
        }

        deinit {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    /// Binds a `LiquidGlassView` so its configuration updates live when the user toggles Clear Glass.
    @MainActor
    static func bind(_ glassView: LiquidGlassView, provider: @escaping @MainActor () -> LiquidGlassConfiguration) {
        glassView.configuration = provider()
        let token = AppearanceToken { [weak glassView] in
            glassView?.configuration = provider()
        }
        objc_setAssociatedObject(glassView, &bindingKey, token, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// Binds a `LiquidGlassContainerView` so its configuration updates live when the user toggles Clear Glass.
    @MainActor
    static func bind(_ container: LiquidGlassContainerView, provider: @escaping @MainActor () -> LiquidGlassConfiguration) {
        container.configuration = provider()
        let token = AppearanceToken { [weak container] in
            container?.configuration = provider()
        }
        objc_setAssociatedObject(container, &bindingKey, token, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    /// Optical glass for floating pills, buttons, and overlays.
    @MainActor
    static func control(shadowOpacity: CGFloat = 0.14) -> LiquidGlassConfiguration {
        if LiquidGlassAppearance.isClearStyle {
            var config = LiquidGlassStyle.clear.resolvedConfiguration
            config.blurRadius = 2.0
            config.refractionIndex = 1.52
            config.refractionStrength = 1.18
            config.bevelWidth = 16.0
            config.interiorMagnification = 0.032
            config.chromaticDispersion = 0.62
            config.specularIntensity = 1.15
            config.fresnelIntensity = 0.85
            config.adaptiveLuminance = true
            config.shadowOpacity = shadowOpacity
            config.shadowRadius = 10.0
            config.shadowOffset = CGSize(width: 0, height: 4)
            return config
        }
        var config = LiquidGlassStyle.regular.resolvedConfiguration
        config.blurRadius = 8.5
        config.refractionIndex = 1.50
        config.refractionStrength = 1.02
        config.bevelWidth = 16.0
        config.interiorMagnification = 0.025
        config.chromaticDispersion = 0.45
        config.specularIntensity = 1.05
        config.fresnelIntensity = 0.78
        config.vibrancySaturation = 1.24
        config.adaptiveLuminance = true
        config.shadowOpacity = shadowOpacity
        config.shadowRadius = 10.0
        config.shadowOffset = CGSize(width: 0, height: 4)
        return config
    }

    /// Optical glass for larger surfaces: composer, panels, menus, search fields.
    @MainActor
    static func surface(shadowOpacity: CGFloat = 0.16) -> LiquidGlassConfiguration {
        if LiquidGlassAppearance.isClearStyle {
            var config = LiquidGlassStyle.clear.resolvedConfiguration
            config.blurRadius = 2.8
            config.refractionIndex = 1.52
            config.refractionStrength = 1.15
            config.bevelWidth = 20.0
            config.interiorMagnification = 0.030
            config.chromaticDispersion = 0.58
            config.specularIntensity = 1.12
            config.fresnelIntensity = 0.82
            config.adaptiveLuminance = true
            config.shadowOpacity = shadowOpacity
            config.shadowRadius = 14.0
            config.shadowOffset = CGSize(width: 0, height: 6)
            return config
        }
        var config = LiquidGlassStyle.regular.resolvedConfiguration
        config.blurRadius = 9.0
        config.refractionIndex = 1.50
        config.refractionStrength = 1.00
        config.bevelWidth = 18.0
        config.interiorMagnification = 0.025
        config.chromaticDispersion = 0.44
        config.specularIntensity = 1.02
        config.fresnelIntensity = 0.78
        config.vibrancySaturation = 1.24
        config.adaptiveLuminance = true
        config.shadowOpacity = shadowOpacity
        config.shadowRadius = 14.0
        config.shadowOffset = CGSize(width: 0, height: 6)
        return config
    }

    /// Optical glass for modal sheets (model picker, message actions, Git sheets).
    @MainActor
    static func sheet() -> LiquidGlassConfiguration {
        if LiquidGlassAppearance.isClearStyle {
            var config = LiquidGlassStyle.clear.resolvedConfiguration
            config.blurRadius = 3.5
            config.refractionIndex = 1.52
            config.refractionStrength = 1.12
            config.bevelWidth = 22.0
            config.interiorMagnification = 0.025
            config.chromaticDispersion = 0.52
            config.specularIntensity = 1.08
            config.fresnelIntensity = 0.80
            config.adaptiveLuminance = true
            config.shadowOpacity = 0.0
            return config
        }
        var config = LiquidGlassStyle.regular.resolvedConfiguration
        config.blurRadius = 11.0
        config.refractionIndex = 1.50
        config.refractionStrength = 0.96
        config.bevelWidth = 20.0
        config.interiorMagnification = 0.020
        config.chromaticDispersion = 0.38
        config.specularIntensity = 1.00
        config.fresnelIntensity = 0.80
        config.vibrancySaturation = 1.24
        config.adaptiveLuminance = true
        config.shadowOpacity = 0.0
        return config
    }

    /// Tinted optical glass preserving refraction and specular highlights.
    @MainActor
    static func tinted(
        _ color: UIColor,
        intensity: CGFloat,
        shadowOpacity: CGFloat = 0.12
    ) -> LiquidGlassConfiguration {
        var config = control(shadowOpacity: shadowOpacity)
        config.tintColor = color
        config.tintOpacity = max(0, min(1, intensity))
        return config
    }

    /// Lens configuration for active segmented-control capsules.
    @MainActor
    static func lens() -> LiquidGlassConfiguration {
        var lensConfig = (LiquidGlassAppearance.isClearStyle ? LiquidGlassStyle.clear : LiquidGlassStyle.regular).resolvedConfiguration
        lensConfig.blurRadius = LiquidGlassAppearance.isClearStyle ? 1.4 : 3.2
        lensConfig.refractionStrength = 1.25
        lensConfig.bevelWidth = 12.0
        lensConfig.chromaticDispersion = 0.58
        lensConfig.shadowOpacity = 0.10
        lensConfig.shadowRadius = 6.0
        lensConfig.shadowOffset = CGSize(width: 0, height: 2)
        return lensConfig
    }

    @MainActor
    static func clearControl(shadowOpacity: CGFloat = 0.14) -> LiquidGlassConfiguration {
        control(shadowOpacity: shadowOpacity)
    }

    @MainActor
    static func clearSurface(shadowOpacity: CGFloat = 0.16) -> LiquidGlassConfiguration {
        surface(shadowOpacity: shadowOpacity)
    }

    @MainActor
    static func clearSheet() -> LiquidGlassConfiguration {
        sheet()
    }

    @MainActor
    static func clearTinted(
        _ color: UIColor,
        intensity: CGFloat,
        shadowOpacity: CGFloat = 0.12
    ) -> LiquidGlassConfiguration {
        tinted(color, intensity: intensity, shadowOpacity: shadowOpacity)
    }
}

/// Floating Liquid Glass button for navigation bars and toolbars on iOS 16–25.
@MainActor
final class LiquidGlassBarButton: UIButton {
    enum Shape {
        case circle(diameter: CGFloat = 38)
        case capsule(height: CGFloat = 34)
    }

    private let buttonShape: Shape
    private let buttonImage: UIImage?
    private let buttonTitle: String?
    private let buttonPointSize: CGFloat?
    private let classicContentInsets: NSDirectionalEdgeInsets?
    private let classicSymbolWeight: UIImage.SymbolWeight
    private let glassView: LiquidGlassView
    private var appearanceObserver: NSObjectProtocol?

    weak var backdropSourceView: UIView? {
        didSet {
            glassView.backdropSourceView = backdropSourceView
        }
    }

    var backdropCaptureMethod: LiquidGlassCaptureMethod {
        get { glassView.captureMethod }
        set { glassView.captureMethod = newValue }
    }

    /// `shadowOpacity` is 0 for a button hosted in a navigation bar: UIKit clips a
    /// custom bar item to its own frame, which turns a soft shadow into a gray smudge
    /// at the corners of the circle.
    init(
        shape: Shape = .circle(),
        image: UIImage? = nil,
        title: String? = nil,
        pointSize: CGFloat? = nil,
        shadowOpacity: CGFloat = 0.14,
        classicContentInsets: NSDirectionalEdgeInsets? = nil,
        classicSymbolWeight: UIImage.SymbolWeight = .regular
    ) {
        self.buttonShape = shape
        self.buttonImage = image
        self.buttonTitle = title
        self.buttonPointSize = pointSize
        self.classicContentInsets = classicContentInsets
        self.classicSymbolWeight = classicSymbolWeight

        let config = LiquidGlassPreset.control(shadowOpacity: shadowOpacity)

        let lgShape: LiquidGlassShape = switch shape {
        case .circle: .circle
        case .capsule: .capsule
        }
        self.glassView = LiquidGlassView(
            style: .custom(config),
            shape: lgShape,
            isInteractive: false
        )
        super.init(frame: .zero)

        clipsToBounds = false
        glassView.isUserInteractionEnabled = false
        glassView.captureScale = 1.0
        LiquidGlassPreset.bind(glassView) { LiquidGlassPreset.control(shadowOpacity: shadowOpacity) }
        insertSubview(glassView, at: 0)
        appearanceObserver = NotificationCenter.default.addObserver(
            forName: LiquidGlassAppearance.changed,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.applyAppearance()
            }
        }
        applyAppearance()

        if case let .circle(diameter) = shape {
            frame = CGRect(origin: .zero, size: CGSize(width: diameter, height: diameter))
        } else {
            sizeToFit()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(shape:image:title:pointSize:)")
    }

    deinit {
        if let appearanceObserver {
            NotificationCenter.default.removeObserver(appearanceObserver)
        }
    }

    private func applyAppearance() {
        let glassEnabled = LiquidGlassAppearance.isEnabled
        glassView.isHidden = !glassEnabled

        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.background.backgroundColor = .clear
        buttonConfig.baseForegroundColor = glassEnabled ? .label : .tintColor
        if let buttonImage {
            buttonConfig.image = buttonImage
            let resolvedPointSize: CGFloat
            let resolvedWeight: UIImage.SymbolWeight
            if glassEnabled {
                resolvedPointSize = buttonPointSize ?? (buttonTitle == nil ? 16 : 14)
                resolvedWeight = .semibold
            } else {
                resolvedPointSize = buttonTitle == nil ? (buttonPointSize ?? 17) : 14
                resolvedWeight = classicSymbolWeight
            }
            buttonConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
                pointSize: resolvedPointSize,
                weight: resolvedWeight
            )
        }
        if let buttonTitle {
            buttonConfig.title = buttonTitle
            buttonConfig.imagePadding = 6
            buttonConfig.contentInsets = glassEnabled
                ? NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
                : (classicContentInsets ?? NSDirectionalEdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
            buttonConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = .preferredFont(forTextStyle: .subheadline)
                return outgoing
            }
        } else {
            buttonConfig.contentInsets = .zero
        }
        self.configuration = buttonConfig
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: CGSize {
        switch buttonShape {
        case let .circle(diameter):
            return CGSize(width: diameter, height: diameter)
        case let .capsule(height):
            let base = super.intrinsicContentSize
            let targetHeight = LiquidGlassAppearance.isEnabled ? height : max(28, ceil(base.height))
            return CGSize(width: max(targetHeight, ceil(base.width)), height: targetHeight)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        glassView.frame = bounds
        sendSubviewToBack(glassView)
    }

    override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            guard LiquidGlassAppearance.isEnabled else {
                transform = .identity
                alpha = isHighlighted ? 0.35 : 1.0
                return
            }
            guard !UIAccessibility.isReduceMotionEnabled else {
                transform = .identity
                alpha = isHighlighted ? 0.5 : 1.0
                return
            }
            alpha = 1.0
            let target = isHighlighted ? CGAffineTransform(scaleX: 1.06, y: 1.06) : .identity
            UIView.animate(
                withDuration: isHighlighted ? 0.14 : 0.36,
                delay: 0,
                usingSpringWithDamping: isHighlighted ? 0.72 : 0.58,
                initialSpringVelocity: 0.6,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.transform = target
            }
        }
    }
}

/// `UIBarButtonItem` wrapping a `LiquidGlassBarButton` so `menu` mutations
/// (such as `PluginGlobalUIEngine`) and `isEnabled` forward transparently.
@MainActor
final class LiquidGlassMenuBarButtonItem: UIBarButtonItem {
    let glassButton: LiquidGlassBarButton

    init(glassButton: LiquidGlassBarButton) {
        self.glassButton = glassButton
        super.init()
        self.customView = glassButton
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(glassButton:)")
    }

    override var menu: UIMenu? {
        get { glassButton.menu }
        set {
            glassButton.menu = newValue
            glassButton.showsMenuAsPrimaryAction = (newValue != nil)
        }
    }

    override var isEnabled: Bool {
        get { glassButton.isEnabled }
        set {
            super.isEnabled = newValue
            glassButton.isEnabled = newValue
        }
    }

    override var accessibilityLabel: String? {
        get { glassButton.accessibilityLabel }
        set {
            super.accessibilityLabel = newValue
            glassButton.accessibilityLabel = newValue
        }
    }
}

/// iOS 26-style Liquid Glass capsule segmented control with a sliding
/// refractive selection lens for iOS 16–25.
@MainActor
final class LiquidGlassSegmentedControl: UIView {
    private let barGlassView: LiquidGlassView
    private let selectionLensView: LiquidGlassView
    private let reducedTransparencyPill = UIView()
    private var segmentViews: [SegmentView] = []
    private var isScrubbing = false
    private let haptic = UISelectionFeedbackGenerator()
    private var observer: NSObjectProtocol?

    private(set) var selectedIndex: Int = 0
    var onSelect: ((Int) -> Void)?

    weak var backdropSourceView: UIView? {
        didSet {
            barGlassView.backdropSourceView = backdropSourceView
            selectionLensView.backdropSourceView = backdropSourceView
        }
    }

    var backdropCaptureMethod: LiquidGlassCaptureMethod {
        get { barGlassView.captureMethod }
        set {
            barGlassView.captureMethod = newValue
            selectionLensView.captureMethod = newValue
        }
    }

    init(titles: [String]) {
        let barConfig = LiquidGlassPreset.control(shadowOpacity: 0.14)
        self.barGlassView = LiquidGlassView(
            style: .custom(barConfig),
            shape: .capsule,
            isInteractive: false
        )

        let lensConfig = LiquidGlassPreset.lens()
        self.selectionLensView = LiquidGlassView(
            style: .custom(lensConfig),
            shape: .capsule,
            isInteractive: false
        )

        super.init(frame: .zero)
        clipsToBounds = false
        isAccessibilityElement = false
        accessibilityContainerType = .semanticGroup

        barGlassView.isUserInteractionEnabled = false
        barGlassView.captureScale = 1.0
        LiquidGlassPreset.bind(barGlassView) { LiquidGlassPreset.control(shadowOpacity: 0.14) }
        addSubview(barGlassView)

        reducedTransparencyPill.isUserInteractionEnabled = false
        reducedTransparencyPill.backgroundColor = UIColor.label.withAlphaComponent(0.14)
        reducedTransparencyPill.clipsToBounds = true
        reducedTransparencyPill.isHidden = true
        barGlassView.contentView.addSubview(reducedTransparencyPill)

        selectionLensView.isUserInteractionEnabled = false
        selectionLensView.captureScale = 1.0
        LiquidGlassPreset.bind(selectionLensView) { LiquidGlassPreset.lens() }
        addSubview(selectionLensView)

        for title in titles {
            let view = SegmentView(title: title)
            view.isUserInteractionEnabled = false
            addSubview(view)
            segmentViews.append(view)
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)

        observer = NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.updateAccessibilityState()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateAccessibilityState),
            name: LiquidGlassAppearance.changed,
            object: nil
        )

        updateAccessibilityState()
        updateSelectionAppearance(animated: false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(titles:)")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func select(_ index: Int, animated: Bool = false) {
        guard segmentViews.indices.contains(index) else { return }
        selectedIndex = index
        updateSelectionAppearance(animated: animated)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        barGlassView.frame = bounds

        guard !segmentViews.isEmpty else {
            selectionLensView.isHidden = true
            reducedTransparencyPill.isHidden = true
            return
        }
        let useClassicPill = UIAccessibility.isReduceTransparencyEnabled || !LiquidGlassAppearance.isEnabled
        selectionLensView.isHidden = useClassicPill
        reducedTransparencyPill.isHidden = !useClassicPill
        if useClassicPill {
            updateClassicPillAppearance()
        }

        let insetX: CGFloat = 4
        let insetY: CGFloat = 4
        let usableWidth = max(1, bounds.width - insetX * 2)
        let segWidth = usableWidth / CGFloat(segmentViews.count)
        let segHeight = max(1, bounds.height - insetY * 2)

        for (idx, view) in segmentViews.enumerated() {
            let visualIdx = laysOutRightToLeft ? (segmentViews.count - 1 - idx) : idx
            view.frame = CGRect(
                x: insetX + CGFloat(visualIdx) * segWidth,
                y: insetY,
                width: segWidth,
                height: segHeight
            )
        }

        if !isScrubbing {
            let frame = lensFrame(forIndex: selectedIndex)
            selectionLensView.frame = frame
            reducedTransparencyPill.frame = frame
            reducedTransparencyPill.layer.cornerRadius = frame.height * 0.5
        }
    }

    private func lensFrame(forIndex index: Int) -> CGRect {
        guard segmentViews.indices.contains(index) else { return .zero }
        return segmentViews[index].frame
    }

    @objc private func updateAccessibilityState() {
        let useClassicPill = UIAccessibility.isReduceTransparencyEnabled || !LiquidGlassAppearance.isEnabled
        selectionLensView.isHidden = useClassicPill || segmentViews.isEmpty
        reducedTransparencyPill.isHidden = !useClassicPill || segmentViews.isEmpty
        if useClassicPill {
            updateClassicPillAppearance()
        }
        setNeedsLayout()
    }

    private func updateClassicPillAppearance() {
        if UIAccessibility.isReduceTransparencyEnabled {
            reducedTransparencyPill.backgroundColor = UIColor.label.withAlphaComponent(0.14)
            reducedTransparencyPill.layer.shadowOpacity = 0
        } else {
            reducedTransparencyPill.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.92)
            reducedTransparencyPill.layer.shadowColor = UIColor.black.cgColor
            reducedTransparencyPill.layer.shadowOpacity = 0.12
            reducedTransparencyPill.layer.shadowRadius = 4
            reducedTransparencyPill.layer.shadowOffset = CGSize(width: 0, height: 1)
        }
    }

    private func updateSelectionAppearance(animated: Bool) {
        for (idx, view) in segmentViews.enumerated() {
            view.setSelected(idx == selectedIndex)
        }
        guard !segmentViews.isEmpty else { return }
        let targetFrame = lensFrame(forIndex: selectedIndex)
        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled
        let apply = {
            self.selectionLensView.frame = targetFrame
            self.reducedTransparencyPill.frame = targetFrame
            self.reducedTransparencyPill.layer.cornerRadius = targetFrame.height * 0.5
            self.selectionLensView.transform = (self.isScrubbing && LiquidGlassAppearance.isEnabled && !UIAccessibility.isReduceMotionEnabled)
                ? CGAffineTransform(scaleX: 1.05, y: 1.08)
                : .identity
        }
        if shouldAnimate {
            UIView.animate(
                withDuration: 0.38,
                delay: 0,
                usingSpringWithDamping: 0.74,
                initialSpringVelocity: 0.6,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                apply()
            }
        } else {
            apply()
        }
    }

    private func indexForX(_ x: CGFloat) -> Int {
        let insetX: CGFloat = 4
        let usableWidth = max(1, bounds.width - insetX * 2)
        let normalized = max(0, min(0.9999, (x - insetX) / usableWidth))
        let visualIdx = Int(normalized * CGFloat(segmentViews.count))
        return laysOutRightToLeft ? (segmentViews.count - 1 - visualIdx) : visualIdx
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard !segmentViews.isEmpty else { return }
        let idx = indexForX(gesture.location(in: self).x)
        haptic.selectionChanged()
        if selectedIndex != idx {
            selectedIndex = idx
            updateSelectionAppearance(animated: true)
            onSelect?(idx)
        } else {
            updateSelectionAppearance(animated: true)
        }
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !segmentViews.isEmpty else { return }
        let location = gesture.location(in: self)
        let insetX: CGFloat = 4
        let insetY: CGFloat = 4
        let usableWidth = max(1, bounds.width - insetX * 2)
        let segWidth = usableWidth / CGFloat(segmentViews.count)
        let segHeight = max(1, bounds.height - insetY * 2)

        switch gesture.state {
        case .began:
            isScrubbing = true
            haptic.prepare()
            if !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(
                    withDuration: 0.18,
                    delay: 0,
                    usingSpringWithDamping: 0.75,
                    initialSpringVelocity: 0.4,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.selectionLensView.transform = CGAffineTransform(scaleX: 1.05, y: 1.08)
                }
            }
        case .changed:
            let clampedCenterX = max(insetX + segWidth * 0.5, min(bounds.width - insetX - segWidth * 0.5, location.x))
            let scrubFrame = CGRect(
                x: clampedCenterX - segWidth * 0.5,
                y: insetY,
                width: segWidth,
                height: segHeight
            )
            selectionLensView.frame = scrubFrame
            reducedTransparencyPill.frame = scrubFrame
            reducedTransparencyPill.layer.cornerRadius = scrubFrame.height * 0.5
            let hovered = indexForX(clampedCenterX)
            if hovered != selectedIndex {
                selectedIndex = hovered
                for (idx, view) in segmentViews.enumerated() {
                    view.setSelected(idx == selectedIndex)
                }
                haptic.selectionChanged()
                onSelect?(hovered)
            }
        case .ended, .cancelled, .failed:
            isScrubbing = false
            updateSelectionAppearance(animated: true)
        default:
            break
        }
    }

    private final class SegmentView: UIView {
        private let label = UILabel()

        init(title: String) {
            super.init(frame: .zero)
            isAccessibilityElement = true
            accessibilityLabel = title
            accessibilityTraits = .button

            label.text = title
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textAlignment = .center
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.75
            label.isUserInteractionEnabled = false
            addSubview(label)
            setSelected(false)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("Use init(title:)")
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            label.frame = bounds.insetBy(dx: 6, dy: 2)
        }

        func setSelected(_ selected: Bool) {
            label.font = .systemFont(ofSize: 13, weight: selected ? .semibold : .medium)
            label.textColor = selected ? .label : .secondaryLabel
            accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }
}

/// Interactive iOS 26-style Liquid Glass popup menu that splits cleanly out of its
/// anchor button with metaball SDF bridging and fuses back into it in exact reverse on close.
@MainActor
final class LiquidGlassMorphMenu: UIView {
    private let dismissControl = UIControl()
    private let glassContainer: LiquidGlassContainerView
    private let anchorItem: LiquidGlassContainerItem
    private let panelItem: LiquidGlassContainerItem
    private let anchorIconView = UIImageView()
    private let menuScrollView = UIScrollView()
    private let menuStackView = UIStackView()

    private weak var sourceButton: UIView?
    private weak var senderAnchor: AnyObject?
    private let anchorFrameInHost: CGRect
    private var expandedFrameInHost: CGRect = .zero
    private var menuStack: [(title: String?, elements: [UIMenuElement])] = []

    private var morphProgress: CGFloat = 0
    private var morphStartProgress: CGFloat = 0
    private var morphTargetProgress: CGFloat = 0
    private var animStartTime: CFTimeInterval = 0
    private var animDuration: CFTimeInterval = 0.54
    private var isAnimating = false
    private var isSubmenuTransition = false
    private var submenuFromFrame: CGRect = .zero
    private var currentShadowOpacity: CGFloat = 0
    private var dismissCompletion: (() -> Void)?
    private var isClosing = false
    var onDismiss: (() -> Void)?

    init(
        elements: [UIMenuElement],
        anchorFrameInHost: CGRect,
        hostBounds: CGRect,
        safeAreaInsets: UIEdgeInsets,
        backdropSourceView: UIView?,
        sourceButton: UIView?,
        senderAnchor: AnyObject?,
        anchorSymbol: String = "ellipsis"
    ) {
        self.anchorFrameInHost = anchorFrameInHost
        self.sourceButton = sourceButton
        self.senderAnchor = senderAnchor
        self.menuStack = [(title: nil, elements: elements)]

        let glassConfig = LiquidGlassPreset.surface(shadowOpacity: 0.0)
        self.glassContainer = LiquidGlassContainerView(
            style: .custom(glassConfig),
            mergeSpacing: 58.0
        )
        self.anchorItem = LiquidGlassContainerItem(
            id: "anchor",
            frame: anchorFrameInHost,
            shape: .circle
        )
        let dropletSide = min(34.0, min(anchorFrameInHost.width, anchorFrameInHost.height) - 2.0)
        let startDroplet = CGRect(
            x: anchorFrameInHost.midX - dropletSide * 0.5,
            y: anchorFrameInHost.midY - dropletSide * 0.5,
            width: dropletSide,
            height: dropletSide
        )
        self.panelItem = LiquidGlassContainerItem(
            id: "panel",
            frame: startDroplet,
            shape: .roundedRect(cornerRadius: dropletSide * 0.5, continuous: true)
        )
        super.init(frame: hostBounds)

        clipsToBounds = false
        backgroundColor = .clear
        isAccessibilityElement = false

        dismissControl.frame = bounds
        dismissControl.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dismissControl.backgroundColor = .clear
        dismissControl.isAccessibilityElement = true
        dismissControl.accessibilityLabel = String(localized: "Close")
        dismissControl.accessibilityTraits = .button
        dismissControl.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, for: .touchUpInside)
        addSubview(dismissControl)

        glassContainer.frame = bounds
        glassContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        glassContainer.captureScale = 1.0
        glassContainer.backdropSourceView = backdropSourceView
        glassContainer.isUserInteractionEnabled = true
        glassContainer.onBeforeRender = { [weak self] timestamp in
            self?.stepMorphAnimation(timestamp: timestamp)
        }
        LiquidGlassPreset.bind(glassContainer) { [weak self] in
            LiquidGlassPreset.surface(shadowOpacity: self?.currentShadowOpacity ?? 0.18)
        }
        addSubview(glassContainer)

        anchorItem.contentView.layer.mask = nil
        anchorItem.contentView.layer.cornerRadius = anchorFrameInHost.height * 0.5
        anchorItem.contentView.layer.cornerCurve = .continuous
        anchorItem.contentView.clipsToBounds = true
        let anchorTap = UIControl(frame: anchorItem.contentView.bounds)
        anchorTap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        anchorTap.accessibilityLabel = String(localized: "Close")
        anchorTap.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, for: .touchUpInside)
        anchorItem.contentView.addSubview(anchorTap)

        anchorIconView.image = UIImage(
            systemName: anchorSymbol,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        )
        anchorIconView.tintColor = .label
        anchorIconView.contentMode = .scaleAspectFit
        anchorIconView.isUserInteractionEnabled = false
        anchorIconView.frame = anchorItem.contentView.bounds
        anchorIconView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        anchorItem.contentView.addSubview(anchorIconView)

        panelItem.contentView.layer.mask = nil
        panelItem.contentView.layer.cornerRadius = dropletSide * 0.5
        panelItem.contentView.layer.cornerCurve = .continuous
        panelItem.contentView.clipsToBounds = true

        menuScrollView.showsVerticalScrollIndicator = true
        menuScrollView.alwaysBounceVertical = false
        menuScrollView.backgroundColor = .clear
        menuScrollView.alpha = 0
        panelItem.contentView.addSubview(menuScrollView)

        menuStackView.axis = .vertical
        menuStackView.spacing = 0
        menuStackView.alignment = .fill
        menuScrollView.addSubview(menuStackView)

        glassContainer.setItems([anchorItem, panelItem])
        rebuildMenuRows(animated: false, safeAreaInsets: safeAreaInsets)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(elements:anchorFrameInHost:hostBounds:safeAreaInsets:backdropSourceView:sourceButton:senderAnchor:)")
    }

    override func accessibilityPerformEscape() -> Bool {
        dismiss(animated: true)
        return true
    }

    func present(in hostView: UIView) {
        frame = hostView.bounds
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hostView.addSubview(self)
        layoutIfNeeded()

        menuScrollView.isUserInteractionEnabled = true

        if UIAccessibility.isReduceMotionEnabled {
            isAnimating = false
            morphProgress = 1
            applyMorphState(rawProgress: 1)
            LiquidGlassScheduler.shared.renderNow()
            sourceButton?.alpha = 0
            return
        }

        isClosing = false
        isAnimating = false
        morphProgress = 0
        applyMorphState(rawProgress: 0)
        // Render frame 0 before hiding the underlying nav-bar button so the handoff never blinks.
        LiquidGlassScheduler.shared.renderNow()
        sourceButton?.alpha = 0
        startDisplayAnimation(targetProgress: 1.0, duration: 0.54)
    }

    func dismiss(animated: Bool, completion: (() -> Void)? = nil) {
        guard !isClosing else { return }
        isClosing = true
        menuScrollView.isUserInteractionEnabled = false
        dismissCompletion = completion

        if !animated || UIAccessibility.isReduceMotionEnabled {
            completeDismiss()
            return
        }

        let remaining = max(0.08, Double(min(1.0, morphProgress)))
        startDisplayAnimation(targetProgress: 0.0, duration: 0.36 * remaining)
    }

    private func completeDismiss() {
        isAnimating = false
        isSubmenuTransition = false
        sourceButton?.alpha = 1
        removeFromSuperview()
        let onDone = dismissCompletion
        dismissCompletion = nil
        onDismiss?()
        onDone?()
    }

    private func startDisplayAnimation(targetProgress: CGFloat, duration: CFTimeInterval) {
        isSubmenuTransition = false
        isAnimating = true
        morphStartProgress = min(1.0, max(0.0, morphProgress))
        morphTargetProgress = targetProgress
        animStartTime = CACurrentMediaTime()
        animDuration = max(0.01, duration)
        LiquidGlassScheduler.shared.wake(minimumDuration: animDuration + 0.25)
    }

    private func startSubmenuResizeAnimation(from oldFrame: CGRect) {
        isSubmenuTransition = true
        isAnimating = false
        submenuFromFrame = oldFrame
        animStartTime = CACurrentMediaTime()
        animDuration = 0.28
        LiquidGlassScheduler.shared.wake(minimumDuration: animDuration + 0.16)
    }

    private func stepMorphAnimation(timestamp: CFTimeInterval) {
        guard isAnimating || isSubmenuTransition else { return }
        let elapsed = max(0.0, timestamp - animStartTime)
        let rawT = min(1.0, elapsed / animDuration)

        if isSubmenuTransition {
            let eased = smoothstep(0.0, 1.0, CGFloat(rawT))
            let curFrame = CGRect(
                x: submenuFromFrame.origin.x + (expandedFrameInHost.origin.x - submenuFromFrame.origin.x) * eased,
                y: submenuFromFrame.origin.y + (expandedFrameInHost.origin.y - submenuFromFrame.origin.y) * eased,
                width: submenuFromFrame.width + (expandedFrameInHost.width - submenuFromFrame.width) * eased,
                height: submenuFromFrame.height + (expandedFrameInHost.height - submenuFromFrame.height) * eased
            )
            panelItem.frame = curFrame
            panelItem.shape = .roundedRect(cornerRadius: 22, continuous: true)
            panelItem.contentView.layer.cornerRadius = 22
            layoutScrollInsidePanel(panelSize: curFrame.size, contentScale: 1.0, yOffset: 0)
            menuScrollView.alpha = 1
            glassContainer.syncItemContentFrames()
            if rawT >= 1.0 {
                isSubmenuTransition = false
            } else {
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.16)
            }
            return
        }

        let nextRawProgress: CGFloat
        if morphTargetProgress > morphStartProgress {
            let springVal = springOpenCurve(CGFloat(rawT))
            nextRawProgress = morphStartProgress + (morphTargetProgress - morphStartProgress) * springVal
        } else {
            let t = CGFloat(rawT)
            let eased = t * t * (3.0 - 2.0 * t)
            nextRawProgress = morphStartProgress + (morphTargetProgress - morphStartProgress) * eased
        }
        morphProgress = nextRawProgress

        if rawT >= 1.0 {
            morphProgress = morphTargetProgress
            applyMorphState(rawProgress: morphTargetProgress)
            isAnimating = false
            if isClosing {
                completeDismiss()
            }
        } else {
            applyMorphState(rawProgress: nextRawProgress)
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.16)
        }
    }

    /// Analytical underdamped spring (zeta = 0.76, omega = 13.8) giving a crisp
    /// liquid bloom with a gentle ~2.5% elastic settle over ~0.54s.
    private func springOpenCurve(_ t: CGFloat) -> CGFloat {
        let clamped = max(0, min(1, t))
        if clamped >= 1 { return 1 }
        let sec = clamped * CGFloat(animDuration)
        let zeta: CGFloat = 0.76
        let omega: CGFloat = 13.8
        let wd = omega * sqrt(1.0 - zeta * zeta)
        let env = exp(-zeta * omega * sec)
        let osc = cos(wd * sec) + (zeta / sqrt(1.0 - zeta * zeta)) * sin(wd * sec)
        return 1.0 - env * osc
    }

    private func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
        let t = max(0, min(1, (x - edge0) / max(0.0001, edge1 - edge0)))
        return t * t * (3.0 - 2.0 * t)
    }

    /// Three-phase symmetric split/fuse liquid geometry:
    /// - Bud & neck (`0.00 → 0.48`): teardrop buds downward out of `…` with dynamic
    ///   `mergeSpacing` (`58 → 0`) forming an elongated refractive liquid bridge that snaps cleanly.
    /// - Corner bloom (`0.28 → 1.00`): expands toward trailing edge into full glass sheet with subtle spring settle.
    /// - Close (`1.00 → 0.00`): content fades out early (`0.92 → 0.56`), panel contracts to droplet,
    ///   re-bridges at `58pt` mergeSpacing, and fuses symmetrically back into `…`.
    private func applyMorphState(rawProgress p: CGFloat) {
        let u = min(1.0, max(0.0, p))
        let overshoot = max(0.0, p - 1.0)
        let expanded = expandedFrameInHost
        let dropletSide = min(34.0, min(anchorFrameInHost.width, anchorFrameInHost.height) - 2.0)

        let posT = smoothstep(0.00, 0.48, u)
        let sizeT = smoothstep(0.28, 1.00, u)
        let xT = smoothstep(0.24, 0.92, u)

        let stretch = sin(.pi * smoothstep(0.06, 0.48, u)) * (1.0 - sizeT)
        let baseWidth = dropletSide + (expanded.width - dropletSide) * sizeT
        let baseHeight = dropletSide + (expanded.height - dropletSide) * sizeT
        let curWidth = max(24.0, (baseWidth - 4.0 * stretch) * (1.0 + overshoot * 0.35))
        let curHeight = max(24.0, (baseHeight + 10.0 * stretch) * (1.0 + overshoot * 0.55))

        let startCenterX = anchorFrameInHost.midX
        let endCenterX: CGFloat = laysOutRightToLeft
            ? (expanded.minX + curWidth * 0.5)
            : (expanded.maxX - curWidth * 0.5)
        let curCenterX = startCenterX + (endCenterX - startCenterX) * xT

        let startMinY = anchorFrameInHost.midY - dropletSide * 0.5
        let endMinY = expanded.minY
        let curMinY = startMinY + (endMinY - startMinY) * posT

        let currentFrame = CGRect(
            x: curCenterX - curWidth * 0.5,
            y: curMinY,
            width: curWidth,
            height: curHeight
        )

        let maxRadius = min(curWidth, curHeight) * 0.5
        let currentRadius = min(maxRadius, dropletSide * 0.5 + (22.0 - dropletSide * 0.5) * sizeT)

        let bridgeFactor = 1.0 - smoothstep(0.34, 0.56, u)
        let nextMergeSpacing = 58.0 * bridgeFactor
        if abs(glassContainer.mergeSpacing - nextMergeSpacing) > 0.2 {
            glassContainer.mergeSpacing = nextMergeSpacing
        }

        let targetShadow = 0.18 * smoothstep(0.04, 0.44, u)
        if abs(targetShadow - currentShadowOpacity) > 0.002 || (u == 0 && currentShadowOpacity != 0) {
            currentShadowOpacity = targetShadow
            var cfg = glassContainer.configuration
            cfg.shadowOpacity = targetShadow
            glassContainer.configuration = cfg
        }

        if isClosing {
            let swell = sin(.pi * smoothstep(0.00, 0.42, u))
            anchorItem.pressScale = 1.0 + 0.11 * swell
        } else {
            let recoil = sin(.pi * smoothstep(0.00, 0.46, u))
            anchorItem.pressScale = 1.0 - 0.09 * recoil
        }

        panelItem.frame = currentFrame
        panelItem.shape = .roundedRect(cornerRadius: currentRadius, continuous: true)
        panelItem.contentView.layer.cornerRadius = currentRadius

        let contentScale = 0.84 + 0.16 * sizeT
        let yOffset = -10.0 * (1.0 - sizeT)
        layoutScrollInsidePanel(panelSize: currentFrame.size, contentScale: contentScale, yOffset: yOffset)
        if isClosing {
            menuScrollView.alpha = smoothstep(0.56, 0.92, u)
        } else {
            menuScrollView.alpha = smoothstep(0.36, 0.78, u)
        }

        glassContainer.syncItemContentFrames()
    }

    private func layoutScrollInsidePanel(panelSize: CGSize, contentScale: CGFloat, yOffset: CGFloat) {
        let fullSize = expandedFrameInHost.size
        menuScrollView.transform = .identity
        menuScrollView.bounds = CGRect(origin: .zero, size: fullSize)
        let scaledW = fullSize.width * contentScale
        let scaledH = fullSize.height * contentScale
        let centerX = laysOutRightToLeft ? (scaledW * 0.5) : (panelSize.width - scaledW * 0.5)
        menuScrollView.center = CGPoint(x: centerX, y: scaledH * 0.5 + yOffset)
        menuScrollView.transform = CGAffineTransform(scaleX: contentScale, y: contentScale)
    }

    private func rebuildMenuRows(animated: Bool, safeAreaInsets: UIEdgeInsets) {
        let previousExpanded = expandedFrameInHost
        for sub in menuStackView.arrangedSubviews {
            menuStackView.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }

        guard let current = menuStack.last else { return }
        var totalHeight: CGFloat = 8

        if menuStack.count > 1 {
            let backRow = MorphMenuRow(
                title: current.title ?? String(localized: "Back"),
                subtitle: nil,
                image: UIImage(systemName: "chevron.left"),
                isDestructive: false,
                isDisabled: false,
                isBackRow: true
            ) { [weak self] in
                guard let self else { return }
                if self.menuStack.count > 1 {
                    self.menuStack.removeLast()
                    self.rebuildMenuRows(animated: true, safeAreaInsets: self.superview?.safeAreaInsets ?? safeAreaInsets)
                }
            }
            menuStackView.addArrangedSubview(backRow)
            totalHeight += backRow.rowHeight
            totalHeight += appendDivider()
        }

        let sections = flattenSections(from: current.elements)
        for (sectionIndex, section) in sections.enumerated() {
            if sectionIndex > 0 {
                totalHeight += appendDivider()
            }
            if let headerTitle = section.title, !headerTitle.isEmpty {
                let header = UILabel()
                header.text = headerTitle
                header.font = .preferredFont(forTextStyle: .caption2)
                header.textColor = .secondaryLabel
                header.numberOfLines = 1
                let wrapper = UIView()
                wrapper.addSubview(header)
                header.frame = CGRect(x: 16, y: 6, width: 224, height: 18)
                wrapper.heightAnchor.constraint(equalToConstant: 26).isActive = true
                menuStackView.addArrangedSubview(wrapper)
                totalHeight += 26
            }
            for element in section.elements {
                if let action = element as? UIAction {
                    let isDestructive = action.attributes.contains(.destructive)
                    let isDisabled = action.attributes.contains(.disabled)
                    let isSelected = action.state == .on
                    let row = MorphMenuRow(
                        title: action.title,
                        subtitle: action.subtitle,
                        image: isSelected ? UIImage(systemName: "checkmark") : action.image,
                        isDestructive: isDestructive,
                        isDisabled: isDisabled,
                        isBackRow: false
                    ) { [weak self] in
                        guard let self else { return }
                        let sender = self.senderAnchor
                        self.dismiss(animated: true) {
                            action.performWithSender(sender, target: nil)
                        }
                    }
                    menuStackView.addArrangedSubview(row)
                    totalHeight += row.rowHeight
                } else if let submenu = element as? UIMenu {
                    let row = MorphMenuRow(
                        title: submenu.title,
                        subtitle: submenu.subtitle,
                        image: submenu.image ?? UIImage(systemName: "chevron.right"),
                        isDestructive: false,
                        isDisabled: false,
                        isBackRow: false
                    ) { [weak self] in
                        guard let self else { return }
                        self.menuStack.append((title: submenu.title, elements: submenu.children))
                        self.rebuildMenuRows(animated: true, safeAreaInsets: self.superview?.safeAreaInsets ?? safeAreaInsets)
                    }
                    menuStackView.addArrangedSubview(row)
                    totalHeight += row.rowHeight
                }
            }
        }
        totalHeight += 8

        let menuWidth = min(256.0, max(180.0, bounds.width - 24.0))
        let topY = anchorFrameInHost.maxY + 14.0
        let maxAvailableHeight = max(120.0, bounds.height - topY - safeAreaInsets.bottom - 20.0)
        let clampedHeight = min(totalHeight, min(bounds.height * 0.68, maxAvailableHeight))

        let targetX: CGFloat
        if laysOutRightToLeft {
            targetX = max(12.0, min(bounds.width - menuWidth - 12.0, anchorFrameInHost.minX))
        } else {
            targetX = max(12.0, min(bounds.width - menuWidth - 12.0, anchorFrameInHost.maxX - menuWidth))
        }
        expandedFrameInHost = CGRect(x: targetX, y: topY, width: menuWidth, height: clampedHeight)

        menuStackView.frame = CGRect(x: 0, y: 4, width: menuWidth, height: max(0, totalHeight - 8))
        menuScrollView.contentSize = CGSize(width: menuWidth, height: totalHeight)

        if animated {
            startSubmenuResizeAnimation(from: previousExpanded)
        }
    }

    @discardableResult
    private func appendDivider() -> CGFloat {
        let holder = UIView()
        holder.isUserInteractionEnabled = false
        let line = UIView()
        line.backgroundColor = UIColor.label.withAlphaComponent(0.10)
        holder.addSubview(line)
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            holder.heightAnchor.constraint(equalToConstant: 7),
            line.heightAnchor.constraint(equalToConstant: 0.5),
            line.centerYAnchor.constraint(equalTo: holder.centerYAnchor),
            line.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 14),
            line.trailingAnchor.constraint(equalTo: holder.trailingAnchor, constant: -14),
        ])
        menuStackView.addArrangedSubview(holder)
        return 7
    }

    private func flattenSections(from elements: [UIMenuElement]) -> [(title: String?, elements: [UIMenuElement])] {
        var sections: [(title: String?, elements: [UIMenuElement])] = []
        var loose: [UIMenuElement] = []

        func flushLoose() {
            if !loose.isEmpty {
                sections.append((title: nil, elements: loose))
                loose.removeAll()
            }
        }

        for el in elements {
            if let menu = el as? UIMenu, menu.options.contains(.displayInline) {
                flushLoose()
                let nested = flattenSections(from: menu.children)
                if let first = nested.first, !menu.title.isEmpty {
                    sections.append((title: menu.title, elements: first.elements))
                    sections.append(contentsOf: nested.dropFirst())
                } else {
                    sections.append(contentsOf: nested)
                }
            } else {
                loose.append(el)
            }
        }
        flushLoose()
        return sections
    }

    private final class MorphMenuRow: UIControl {
        let rowHeight: CGFloat
        private let highlightView = UIView()
        private let titleLabel = UILabel()
        private let subtitleLabel = UILabel()
        private let iconView = UIImageView()
        private let onTap: () -> Void

        init(
            title: String,
            subtitle: String?,
            image: UIImage?,
            isDestructive: Bool,
            isDisabled: Bool,
            isBackRow: Bool,
            onTap: @escaping () -> Void
        ) {
            self.onTap = onTap
            let hasSub = !(subtitle ?? "").isEmpty
            self.rowHeight = hasSub ? 54 : 44
            super.init(frame: CGRect(x: 0, y: 0, width: 256, height: rowHeight))

            isEnabled = !isDisabled
            isAccessibilityElement = true
            accessibilityLabel = [title, subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            accessibilityTraits = isDisabled ? [.button, .notEnabled] : .button

            highlightView.backgroundColor = UIColor.label.withAlphaComponent(0.10)
            highlightView.layer.cornerRadius = 12
            highlightView.layer.cornerCurve = .continuous
            highlightView.alpha = 0
            highlightView.isUserInteractionEnabled = false
            addSubview(highlightView)

            let color: UIColor = if isDisabled {
                .tertiaryLabel
            } else if isDestructive {
                .systemRed
            } else if isBackRow {
                .secondaryLabel
            } else {
                .label
            }

            titleLabel.text = title
            titleLabel.font = .systemFont(ofSize: 15, weight: isBackRow ? .semibold : .regular)
            titleLabel.textColor = color
            titleLabel.lineBreakMode = .byTruncatingTail
            titleLabel.isUserInteractionEnabled = false
            addSubview(titleLabel)

            subtitleLabel.text = subtitle
            subtitleLabel.font = .systemFont(ofSize: 12)
            subtitleLabel.textColor = .secondaryLabel
            subtitleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.isHidden = !hasSub
            subtitleLabel.isUserInteractionEnabled = false
            addSubview(subtitleLabel)

            iconView.image = image
            iconView.tintColor = color
            iconView.contentMode = .scaleAspectFit
            iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
            iconView.isHidden = (image == nil)
            iconView.isUserInteractionEnabled = false
            addSubview(iconView)

            heightAnchor.constraint(equalToConstant: rowHeight).isActive = true
            addAction(UIAction { [weak self] _ in
                self?.onTap()
            }, for: .touchUpInside)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError("Use init(title:...)")
        }

        override var isHighlighted: Bool {
            didSet {
                UIView.animate(withDuration: isHighlighted ? 0.08 : 0.18) {
                    self.highlightView.alpha = self.isHighlighted ? 1 : 0
                }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            highlightView.frame = bounds.insetBy(dx: 6, dy: 2)
            let iconSize: CGFloat = 18
            let padX: CGFloat = 16
            let hasIcon = !iconView.isHidden
            if hasIcon {
                let iconX = laysOutRightToLeft ? padX : (bounds.width - padX - iconSize)
                iconView.frame = CGRect(x: iconX, y: (bounds.height - iconSize) * 0.5, width: iconSize, height: iconSize)
            }
            let textLeft = (laysOutRightToLeft && hasIcon) ? (padX + iconSize + 10) : padX
            let textRight = (!laysOutRightToLeft && hasIcon) ? (bounds.width - padX - iconSize - 10) : (bounds.width - padX)
            let textWidth = max(0, textRight - textLeft)

            if subtitleLabel.isHidden {
                titleLabel.frame = CGRect(x: textLeft, y: 0, width: textWidth, height: bounds.height)
            } else {
                titleLabel.frame = CGRect(x: textLeft, y: 8, width: textWidth, height: 20)
                subtitleLabel.frame = CGRect(x: textLeft, y: 29, width: textWidth, height: 16)
            }
        }
    }
}
