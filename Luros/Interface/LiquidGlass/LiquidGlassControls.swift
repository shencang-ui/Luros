import UIKit

// MARK: - LiquidGlassButton

/// Interactive iOS 26-style Liquid Glass pill/circle button with spring bounce and haptic feedback.
open class LiquidGlassButton: UIControl {
    public let glassView: LiquidGlassView

    public var title: String? {
        didSet { updateContent() }
    }

    public var image: UIImage? {
        didSet { updateContent() }
    }

    public var onTap: (() -> Void)?

    public weak var backdropSourceView: UIView? {
        get { glassView.backdropSourceView }
        set { glassView.backdropSourceView = newValue }
    }

    public var captureMethod: LiquidGlassCaptureMethod {
        get { glassView.captureMethod }
        set { glassView.captureMethod = newValue }
    }

    private let stackView = UIStackView()
    private let imageView = UIImageView()
    private let titleLabel = UILabel()
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    public init(
        title: String? = nil,
        image: UIImage? = nil,
        style: LiquidGlassStyle = .regular,
        shape: LiquidGlassShape = .capsule,
        onTap: (() -> Void)? = nil
    ) {
        self.glassView = LiquidGlassView(style: style, shape: shape, isInteractive: true)
        self.title = title
        self.image = image
        self.onTap = onTap
        super.init(frame: .zero)
        setup()
    }

    public required init?(coder: NSCoder) {
        self.glassView = LiquidGlassView(style: .regular, shape: .capsule, isInteractive: true)
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        clipsToBounds = false
        glassView.isUserInteractionEnabled = false
        addSubview(glassView)

        imageView.contentMode = .scaleAspectFit
        imageView.tintColor = .label

        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        titleLabel.textColor = .label
        titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        stackView.axis = .horizontal
        stackView.alignment = .center
        stackView.spacing = 6
        stackView.isUserInteractionEnabled = false
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(imageView)
        stackView.addArrangedSubview(titleLabel)
        glassView.contentView.addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.centerXAnchor.constraint(equalTo: glassView.contentView.centerXAnchor),
            stackView.centerYAnchor.constraint(equalTo: glassView.contentView.centerYAnchor),
            stackView.leadingAnchor.constraint(greaterThanOrEqualTo: glassView.contentView.leadingAnchor, constant: 14),
            stackView.trailingAnchor.constraint(lessThanOrEqualTo: glassView.contentView.trailingAnchor, constant: -14),
        ])

        updateContent()
    }

    private func updateContent() {
        imageView.image = image
        imageView.isHidden = (image == nil)
        titleLabel.text = title
        titleLabel.isHidden = (title == nil || title?.isEmpty == true)
    }

    open override func layoutSubviews() {
        super.layoutSubviews()
        glassView.frame = bounds
    }

    open override var isHighlighted: Bool {
        didSet {
            guard isHighlighted != oldValue else { return }
            let scale: CGFloat = isHighlighted ? 1.06 : 1.0
            UIView.animate(
                withDuration: isHighlighted ? 0.16 : 0.42,
                delay: 0,
                usingSpringWithDamping: isHighlighted ? 0.72 : 0.56,
                initialSpringVelocity: 0.7,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.glassView.transform = scale == 1.0 ? .identity : CGAffineTransform(scaleX: scale, y: scale)
            }
        }
    }

    open override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        haptic.prepare()
        return super.beginTracking(touch, with: event)
    }

    open override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        if let touch, bounds.insetBy(dx: -12, dy: -12).contains(touch.location(in: self)) {
            haptic.impactOccurred(intensity: 0.65)
            onTap?()
            sendActions(for: .touchUpInside)
        }
    }
}

// MARK: - LiquidGlassTabBar

/// Item descriptor for `LiquidGlassTabBar`.
public struct LiquidGlassTabItem: Sendable {
    public var title: String
    public var image: UIImage?
    public var selectedImage: UIImage?

    public init(title: String, image: UIImage?, selectedImage: UIImage? = nil) {
        self.title = title
        self.image = image
        self.selectedImage = selectedImage
    }
}

/// Iconic iOS 26 floating Liquid Glass capsule tab bar with a sliding refractive selection lens.
open class LiquidGlassTabBar: UIView {
    public let barGlassView = LiquidGlassView(style: .regular, shape: .capsule, isInteractive: false)
    public let selectionLensView: LiquidGlassView

    public var items: [LiquidGlassTabItem] = [] {
        didSet { rebuildTabs() }
    }

    public var selectedIndex: Int = 0 {
        didSet {
            let clamped = items.isEmpty ? 0 : max(0, min(selectedIndex, items.count - 1))
            if selectedIndex != clamped {
                selectedIndex = clamped
                return
            }
            updateTabAppearance(animated: true)
        }
    }

    public var onSelect: ((Int) -> Void)?

    public weak var backdropSourceView: UIView? {
        didSet {
            barGlassView.backdropSourceView = backdropSourceView
            selectionLensView.backdropSourceView = backdropSourceView
        }
    }

    public var captureMethod: LiquidGlassCaptureMethod = .layerRender {
        didSet {
            barGlassView.captureMethod = captureMethod
            selectionLensView.captureMethod = captureMethod
        }
    }

    private var tabItemViews: [TabItemView] = []
    private var isScrubbing = false
    private let haptic = UISelectionFeedbackGenerator()

    public init(items: [LiquidGlassTabItem] = []) {
        var lensConfig = LiquidGlassStyle.clear.resolvedConfiguration
        lensConfig.blurRadius = 1.5
        lensConfig.refractionStrength = 1.28
        lensConfig.bevelWidth = 14.0
        lensConfig.chromaticDispersion = 0.65
        lensConfig.shadowOpacity = 0.12
        lensConfig.shadowRadius = 8.0
        lensConfig.shadowOffset = CGSize(width: 0, height: 3)
        self.selectionLensView = LiquidGlassView(
            style: .custom(lensConfig),
            shape: .capsule,
            isInteractive: false
        )
        self.items = items
        super.init(frame: .zero)
        setup()
        rebuildTabs()
    }

    public required init?(coder: NSCoder) {
        self.selectionLensView = LiquidGlassView(style: .clear, shape: .capsule, isInteractive: false)
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        clipsToBounds = false
        barGlassView.isUserInteractionEnabled = false
        addSubview(barGlassView)

        selectionLensView.isUserInteractionEnabled = false
        addSubview(selectionLensView)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        addGestureRecognizer(tap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        addGestureRecognizer(pan)
    }

    private func rebuildTabs() {
        tabItemViews.forEach { $0.removeFromSuperview() }
        tabItemViews.removeAll()

        for item in items {
            let view = TabItemView(item: item)
            view.isUserInteractionEnabled = false
            addSubview(view)
            tabItemViews.append(view)
        }

        setNeedsLayout()
        updateTabAppearance(animated: false)
    }

    open override func layoutSubviews() {
        super.layoutSubviews()
        barGlassView.frame = bounds

        guard !tabItemViews.isEmpty else {
            selectionLensView.isHidden = true
            return
        }
        selectionLensView.isHidden = false

        let insetX: CGFloat = 5
        let insetY: CGFloat = 5
        let usableWidth = max(1, bounds.width - insetX * 2)
        let tabWidth = usableWidth / CGFloat(tabItemViews.count)
        let tabHeight = max(1, bounds.height - insetY * 2)

        for (index, view) in tabItemViews.enumerated() {
            view.frame = CGRect(
                x: insetX + CGFloat(index) * tabWidth,
                y: insetY,
                width: tabWidth,
                height: tabHeight
            )
        }

        if !isScrubbing {
            selectionLensView.frame = lensFrame(forIndex: selectedIndex)
        }
    }

    private func lensFrame(forIndex index: Int) -> CGRect {
        guard index >= 0, index < tabItemViews.count else { return .zero }
        return tabItemViews[index].frame
    }

    private func updateTabAppearance(animated: Bool) {
        for (idx, view) in tabItemViews.enumerated() {
            view.setSelected(idx == selectedIndex)
        }
        guard !tabItemViews.isEmpty else { return }
        let targetFrame = lensFrame(forIndex: selectedIndex)
        let update = {
            self.selectionLensView.frame = targetFrame
            self.selectionLensView.transform = self.isScrubbing
                ? CGAffineTransform(scaleX: 1.07, y: 1.09)
                : .identity
        }
        if animated {
            UIView.animate(
                withDuration: 0.42,
                delay: 0,
                usingSpringWithDamping: 0.72,
                initialSpringVelocity: 0.6,
                options: [.allowUserInteraction, .beginFromCurrentState],
                animations: update
            )
        } else {
            update()
        }
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard !tabItemViews.isEmpty else { return }
        let x = gesture.location(in: self).x
        let idx = indexForX(x)
        haptic.selectionChanged()
        if selectedIndex != idx {
            selectedIndex = idx
        } else {
            updateTabAppearance(animated: true)
        }
        onSelect?(idx)
    }

    @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard !tabItemViews.isEmpty else { return }
        let location = gesture.location(in: self)
        let insetX: CGFloat = 5
        let insetY: CGFloat = 5
        let usableWidth = max(1, bounds.width - insetX * 2)
        let tabWidth = usableWidth / CGFloat(tabItemViews.count)
        let tabHeight = max(1, bounds.height - insetY * 2)

        switch gesture.state {
        case .began:
            isScrubbing = true
            haptic.prepare()
            UIView.animate(
                withDuration: 0.2,
                delay: 0,
                usingSpringWithDamping: 0.75,
                initialSpringVelocity: 0.4,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                self.selectionLensView.transform = CGAffineTransform(scaleX: 1.08, y: 1.12)
            }
        case .changed:
            let clampedCenterX = max(insetX + tabWidth * 0.5, min(bounds.width - insetX - tabWidth * 0.5, location.x))
            selectionLensView.frame = CGRect(
                x: clampedCenterX - tabWidth * 0.5,
                y: insetY,
                width: tabWidth,
                height: tabHeight
            )
            let hoveredIdx = indexForX(clampedCenterX)
            if hoveredIdx != selectedIndex {
                selectedIndex = hoveredIdx
                haptic.selectionChanged()
                onSelect?(hoveredIdx)
            }
        case .ended, .cancelled, .failed:
            isScrubbing = false
            updateTabAppearance(animated: true)
        default:
            break
        }
    }

    private func indexForX(_ x: CGFloat) -> Int {
        let insetX: CGFloat = 5
        let usableWidth = max(1, bounds.width - insetX * 2)
        let normalized = max(0, min(0.9999, (x - insetX) / usableWidth))
        return Int(normalized * CGFloat(tabItemViews.count))
    }

    private final class TabItemView: UIView {
        private let item: LiquidGlassTabItem
        private let imageView = UIImageView()
        private let titleLabel = UILabel()

        init(item: LiquidGlassTabItem) {
            self.item = item
            super.init(frame: .zero)

            imageView.contentMode = .scaleAspectFit
            imageView.image = item.image

            titleLabel.text = item.title
            titleLabel.font = .systemFont(ofSize: 10.5, weight: .semibold)
            titleLabel.textAlignment = .center

            let stack = UIStackView(arrangedSubviews: [imageView, titleLabel])
            stack.axis = .vertical
            stack.alignment = .center
            stack.spacing = 2
            stack.translatesAutoresizingMaskIntoConstraints = false
            addSubview(stack)

            NSLayoutConstraint.activate([
                imageView.heightAnchor.constraint(equalToConstant: 21),
                imageView.widthAnchor.constraint(equalToConstant: 24),
                stack.centerXAnchor.constraint(equalTo: centerXAnchor),
                stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
            setSelected(false)
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func setSelected(_ selected: Bool) {
            let color: UIColor = selected ? .systemBlue : .label
            imageView.tintColor = color
            imageView.image = selected ? (item.selectedImage ?? item.image) : item.image
            titleLabel.textColor = color
        }
    }
}

// MARK: - LiquidGlassSlider

/// Interactive iOS 26-style slider whose capsule thumb morphs into an expanded
/// crystal-clear refractive Liquid Glass droplet while scrubbing.
open class LiquidGlassSlider: UIControl {
    public var minimumValue: CGFloat = 0.0 {
        didSet { setValue(value, animated: false) }
    }

    public var maximumValue: CGFloat = 1.0 {
        didSet { setValue(value, animated: false) }
    }

    public var value: CGFloat = 0.5 {
        didSet {
            let clamped = clampValue(value)
            if clamped != value {
                value = clamped
                return
            }
            layoutThumbAndTrack()
        }
    }

    public var activeTrackColor: UIColor = .systemBlue {
        didSet { fillTrackView.backgroundColor = activeTrackColor }
    }

    public var onValueChanged: ((CGFloat) -> Void)?

    public weak var backdropSourceView: UIView? {
        get { thumbGlassView.backdropSourceView }
        set { thumbGlassView.backdropSourceView = newValue }
    }

    public var captureMethod: LiquidGlassCaptureMethod {
        get { thumbGlassView.captureMethod }
        set { thumbGlassView.captureMethod = newValue }
    }

    public let thumbGlassView: LiquidGlassView

    private let trackView = UIView()
    private let fillTrackView = UIView()
    private let classicThumbView = UIView()
    private var isDraggingThumb = false

    public override init(frame: CGRect) {
        var thumbConfig = LiquidGlassStyle.clear.resolvedConfiguration
        thumbConfig.blurRadius = 1.2
        thumbConfig.refractionStrength = 1.35
        thumbConfig.bevelWidth = 14.0
        thumbConfig.chromaticDispersion = 0.72
        thumbConfig.specularIntensity = 1.2
        thumbConfig.shadowOpacity = 0.20
        thumbConfig.shadowRadius = 10.0
        thumbConfig.shadowOffset = CGSize(width: 0, height: 4)
        self.thumbGlassView = LiquidGlassView(style: .custom(thumbConfig), shape: .capsule, isInteractive: true)
        super.init(frame: frame)
        setup()
    }

    public required init?(coder: NSCoder) {
        self.thumbGlassView = LiquidGlassView(style: .clear, shape: .capsule, isInteractive: true)
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        clipsToBounds = false
        isAccessibilityElement = true
        accessibilityTraits = .adjustable

        trackView.backgroundColor = UIColor.label.withAlphaComponent(0.16)
        trackView.isUserInteractionEnabled = false
        addSubview(trackView)

        fillTrackView.backgroundColor = activeTrackColor
        fillTrackView.isUserInteractionEnabled = false
        trackView.addSubview(fillTrackView)

        thumbGlassView.isUserInteractionEnabled = false
        thumbGlassView.captureScale = 1.0
        thumbGlassView.backdropSourceView = self
        addSubview(thumbGlassView)

        classicThumbView.isUserInteractionEnabled = false
        classicThumbView.backgroundColor = .white
        classicThumbView.layer.cornerRadius = 14
        classicThumbView.layer.shadowColor = UIColor.black.cgColor
        classicThumbView.layer.shadowOpacity = 0.16
        classicThumbView.layer.shadowRadius = 4
        classicThumbView.layer.shadowOffset = CGSize(width: 0, height: 2)
        addSubview(classicThumbView)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateAppearanceMode),
            name: LiquidGlassAppearance.changed,
            object: nil
        )
        updateAppearanceMode()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func updateAppearanceMode() {
        let enabled = LiquidGlassAppearance.isEnabled
        thumbGlassView.isHidden = !enabled
        classicThumbView.isHidden = enabled
        setNeedsLayout()
    }

    open override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 36)
    }

    open override func accessibilityIncrement() {
        let step = (maximumValue - minimumValue) * 0.05
        let next = clampValue(value + step)
        if abs(next - value) > 1e-4 {
            value = next
            onValueChanged?(value)
            sendActions(for: .valueChanged)
        }
    }

    open override func accessibilityDecrement() {
        let step = (maximumValue - minimumValue) * 0.05
        let next = clampValue(value - step)
        if abs(next - value) > 1e-4 {
            value = next
            onValueChanged?(value)
            sendActions(for: .valueChanged)
        }
    }

    public func setValue(_ newValue: CGFloat, animated: Bool) {
        value = clampValue(newValue)
        if animated {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut]) {
                self.layoutThumbAndTrack()
            }
        }
    }

    private func clampValue(_ v: CGFloat) -> CGFloat {
        let lo = min(minimumValue, maximumValue)
        let hi = max(minimumValue, maximumValue)
        return max(lo, min(hi, v))
    }

    private var normalizedProgress: CGFloat {
        let span = maximumValue - minimumValue
        guard abs(span) > 1e-6 else { return 0 }
        return (value - minimumValue) / span
    }

    open override func layoutSubviews() {
        super.layoutSubviews()
        layoutThumbAndTrack()
    }

    open override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            trackView.backgroundColor = UIColor.label.withAlphaComponent(0.16)
            fillTrackView.backgroundColor = activeTrackColor
            LiquidGlassBackdropCache.shared.scheduleAppearanceRefresh()
        }
    }

    private func layoutThumbAndTrack() {
        let glassEnabled = LiquidGlassAppearance.isEnabled
        let trackHeight: CGFloat = glassEnabled ? 7 : 4
        let thumbW: CGFloat = glassEnabled ? 38 : 28
        let thumbH: CGFloat = glassEnabled ? 24 : 28
        let usableWidth = max(1, bounds.width - thumbW)
        let thumbX = normalizedProgress * usableWidth

        trackView.frame = CGRect(
            x: thumbW * 0.5,
            y: bounds.midY - trackHeight * 0.5,
            width: max(1, bounds.width - thumbW),
            height: trackHeight
        )
        trackView.layer.cornerRadius = trackHeight * 0.5
        trackView.clipsToBounds = true

        let newFillFrame = CGRect(
            x: 0,
            y: 0,
            width: trackView.bounds.width * normalizedProgress,
            height: trackHeight
        )
        let fillChanged = fillTrackView.frame != newFillFrame
        fillTrackView.frame = newFillFrame
        if glassEnabled, fillChanged, window != nil {
            LiquidGlass.invalidateBackdrop(for: self)
        }

        let thumbFrame = CGRect(
            x: thumbX,
            y: bounds.midY - thumbH * 0.5,
            width: thumbW,
            height: thumbH
        )
        thumbGlassView.frame = thumbFrame
        classicThumbView.frame = thumbFrame
        classicThumbView.layer.cornerRadius = thumbH * 0.5
    }

    open override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        !(gestureRecognizer is UIPanGestureRecognizer)
    }

    open override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        isDraggingThumb = true
        updateValue(for: touch)
        animateThumbExpansion(expanded: true)
        return true
    }

    open override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        updateValue(for: touch)
        return true
    }

    open override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch {
            updateValue(for: touch)
        }
        isDraggingThumb = false
        animateThumbExpansion(expanded: false)
    }

    open override func cancelTracking(with event: UIEvent?) {
        isDraggingThumb = false
        animateThumbExpansion(expanded: false)
    }

    private func updateValue(for touch: UITouch) {
        let thumbW: CGFloat = 38
        let usableWidth = max(1, bounds.width - thumbW)
        let x = touch.location(in: self).x - thumbW * 0.5
        let progress = max(0, min(1, x / usableWidth))
        let newValue = minimumValue + progress * (maximumValue - minimumValue)
        if abs(newValue - value) > 1e-4 {
            value = newValue
            onValueChanged?(value)
            sendActions(for: .valueChanged)
        }
    }

    private func animateThumbExpansion(expanded: Bool) {
        guard LiquidGlassAppearance.isEnabled else {
            thumbGlassView.transform = .identity
            return
        }
        UIView.animate(
            withDuration: expanded ? 0.2 : 0.38,
            delay: 0,
            usingSpringWithDamping: expanded ? 0.72 : 0.58,
            initialSpringVelocity: 0.5,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.thumbGlassView.transform = expanded
                ? CGAffineTransform(scaleX: 1.36, y: 1.42)
                : .identity
        }
    }
}

// MARK: - LurosToggleControl & LiquidGlassSwitch

/// Shared interface between `UISwitch` (iOS 26+) and `LiquidGlassSwitch` (iOS 16–25).
@MainActor
public protocol LurosToggleControl: AnyObject {
    var isOn: Bool { get set }
    var onTintColor: UIColor? { get set }
    func setOn(_ on: Bool, animated: Bool)
}

extension UISwitch: LurosToggleControl {}

@MainActor
public enum LurosSwitch {
    public static func make() -> UIControl & LurosToggleControl {
        if #available(iOS 26, *) {
            return UISwitch()
        }
        return LiquidGlassAppearance.isEnabled ? LiquidGlassSwitch() : UISwitch()
    }

    public static func reuse(_ existing: UIView?) -> UIControl & LurosToggleControl {
        if #available(iOS 26, *) {
            return (existing as? UISwitch) ?? UISwitch()
        }
        if LiquidGlassAppearance.isEnabled {
            return (existing as? LiquidGlassSwitch) ?? LiquidGlassSwitch()
        }
        return (existing as? UISwitch) ?? UISwitch()
    }
}

/// Interactive iOS 26-style Liquid Glass toggle switch whose elongated pill thumb
/// morphs into a crystal-clear refractive droplet when pressed, tapped, or dragged.
@MainActor
open class LiquidGlassSwitch: UIControl, LurosToggleControl {
    public static let defaultSize = CGSize(width: 58, height: 30)

    private var _isOn: Bool = false
    public var isOn: Bool {
        get { _isOn }
        set { setOn(newValue, animated: false) }
    }

    public var onTintColor: UIColor? = .systemGreen {
        didSet {
            updateTrackColor()
        }
    }

    private let refractionStage = UIView()
    private let trackView = UIView()
    private let thumbContainer = UIView()
    private let glassThumbView: LiquidGlassView
    private let restingThumbView = UIView()
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    private var isDragging = false
    private var dragStartX: CGFloat = 0
    private var dragMoved = false
    private var dragThumbCenterX: CGFloat?
    private var previewOn: Bool?
    private var bloomGeneration: UInt64 = 0

    public override init(frame: CGRect) {
        let initialFrame = frame.size == .zero ? CGRect(origin: .zero, size: Self.defaultSize) : frame
        self.glassThumbView = LiquidGlassView(
            style: .custom(Self.makeThumbConfig()),
            shape: .capsule,
            isInteractive: false
        )
        super.init(frame: initialFrame)
        setup()
    }

    public required init?(coder: NSCoder) {
        self.glassThumbView = LiquidGlassView(
            style: .custom(Self.makeThumbConfig()),
            shape: .capsule,
            isInteractive: false
        )
        super.init(coder: coder)
        setup()
    }

    private static func makeThumbConfig() -> LiquidGlassConfiguration {
        var thumbConfig = LiquidGlassStyle.clear.resolvedConfiguration
        thumbConfig.blurRadius = 1.0
        thumbConfig.refractionStrength = 1.38
        thumbConfig.bevelWidth = 12.0
        thumbConfig.chromaticDispersion = 0.72
        thumbConfig.specularIntensity = 1.25
        thumbConfig.shadowOpacity = 0.16
        thumbConfig.shadowRadius = 6.0
        thumbConfig.shadowOffset = CGSize(width: 0, height: 2)
        return thumbConfig
    }

    private func setup() {
        clipsToBounds = false
        isAccessibilityElement = true
        accessibilityTraits = .button

        refractionStage.isUserInteractionEnabled = false
        refractionStage.backgroundColor = .clear
        refractionStage.clipsToBounds = false
        addSubview(refractionStage)

        trackView.isUserInteractionEnabled = false
        trackView.layer.cornerCurve = .continuous
        trackView.clipsToBounds = true
        refractionStage.addSubview(trackView)

        thumbContainer.clipsToBounds = false
        thumbContainer.isUserInteractionEnabled = false
        addSubview(thumbContainer)

        glassThumbView.isUserInteractionEnabled = false
        glassThumbView.captureScale = 1.0
        glassThumbView.backdropSourceView = refractionStage
        glassThumbView.alpha = 0.55
        thumbContainer.addSubview(glassThumbView)

        restingThumbView.isUserInteractionEnabled = false
        restingThumbView.backgroundColor = .white
        restingThumbView.alpha = 0.88
        restingThumbView.layer.cornerCurve = .continuous
        restingThumbView.layer.shadowColor = UIColor.black.cgColor
        restingThumbView.layer.shadowOpacity = 0.14
        restingThumbView.layer.shadowRadius = 4
        restingThumbView.layer.shadowOffset = CGSize(width: 0, height: 1.5)
        thumbContainer.addSubview(restingThumbView)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(updateGlassMode),
            name: LiquidGlassAppearance.changed,
            object: nil
        )
        updateGlassMode()
        applyVisualState(animated: false)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func updateGlassMode() {
        let enabled = LiquidGlassAppearance.isEnabled
        glassThumbView.isHidden = !enabled
        restingThumbView.alpha = enabled ? 0.88 : 1.0
        if !enabled {
            thumbContainer.transform = .identity
        }
    }

    open override var intrinsicContentSize: CGSize {
        Self.defaultSize
    }

    open override func sizeThatFits(_ size: CGSize) -> CGSize {
        Self.defaultSize
    }

    open override var isEnabled: Bool {
        didSet {
            alpha = isEnabled ? 1.0 : 0.5
        }
    }

    open override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        setOn(!_isOn, animated: true)
        sendActions(for: .valueChanged)
        return true
    }

    public func setOn(_ on: Bool, animated: Bool) {
        guard _isOn != on else { return }
        _isOn = on
        applyVisualState(animated: animated)
    }

    private var effectiveOn: Bool {
        previewOn ?? _isOn
    }

    open override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width > 0 ? bounds.width : Self.defaultSize.width
        let h = bounds.height > 0 ? bounds.height : Self.defaultSize.height
        let centeredTrack = CGRect(
            x: (w - Self.defaultSize.width) * 0.5,
            y: (h - Self.defaultSize.height) * 0.5,
            width: Self.defaultSize.width,
            height: Self.defaultSize.height
        )
        let pad: CGFloat = 14
        refractionStage.frame = centeredTrack.insetBy(dx: -pad, dy: -pad)
        trackView.frame = CGRect(origin: CGPoint(x: pad, y: pad), size: Self.defaultSize)
        trackView.layer.cornerRadius = Self.defaultSize.height * 0.5

        layoutThumb()
        updateTrackColor()
        if self.window != nil, LiquidGlassAppearance.isEnabled {
            LiquidGlass.invalidateBackdrop(for: refractionStage)
        }
    }

    open override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            updateTrackColor()
            LiquidGlassBackdropCache.shared.scheduleAppearanceRefresh()
        }
    }

    private func layoutThumb() {
        let w = bounds.width > 0 ? bounds.width : Self.defaultSize.width
        let h = bounds.height > 0 ? bounds.height : Self.defaultSize.height
        let trackRect = CGRect(
            x: (w - Self.defaultSize.width) * 0.5,
            y: (h - Self.defaultSize.height) * 0.5,
            width: Self.defaultSize.width,
            height: Self.defaultSize.height
        )
        let pad: CGFloat = 3
        let thumbW: CGFloat = 34
        let thumbH: CGFloat = trackRect.height - pad * 2
        let leftCenterX = trackRect.minX + pad + thumbW * 0.5
        let rightCenterX = trackRect.maxX - pad - thumbW * 0.5

        let centerX: CGFloat
        if let dragThumbCenterX {
            centerX = min(max(dragThumbCenterX, leftCenterX), rightCenterX)
        } else {
            let onIsRight = !laysOutRightToLeft
            let onRight = effectiveOn ? onIsRight : !onIsRight
            centerX = onRight ? rightCenterX : leftCenterX
        }
        let center = CGPoint(x: centerX, y: trackRect.midY)

        thumbContainer.bounds = CGRect(origin: .zero, size: CGSize(width: thumbW, height: thumbH))
        thumbContainer.center = center
        glassThumbView.frame = thumbContainer.bounds
        restingThumbView.frame = thumbContainer.bounds
        restingThumbView.layer.cornerRadius = thumbH * 0.5
    }

    private func updateTrackColor() {
        let activeColor = (onTintColor ?? .systemGreen).resolvedColor(with: traitCollection)
        let offColor = UIColor.label.withAlphaComponent(0.18).resolvedColor(with: traitCollection)
        trackView.backgroundColor = effectiveOn ? activeColor : offColor
        accessibilityValue = _isOn ? "1" : "0"
    }

    private func applyVisualState(animated: Bool) {
        let apply = {
            self.updateTrackColor()
            self.layoutThumb()
            if self.window != nil, LiquidGlassAppearance.isEnabled {
                LiquidGlass.invalidateBackdrop(for: self.refractionStage)
            }
        }
        if animated && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(
                withDuration: 0.32,
                delay: 0,
                usingSpringWithDamping: 0.72,
                initialSpringVelocity: 0.6,
                options: [.allowUserInteraction, .beginFromCurrentState]
            ) {
                apply()
            }
        } else {
            apply()
        }
    }

    private func setExpanded(_ expanded: Bool) {
        let apply = {
            let allowExpand = LiquidGlassAppearance.isEnabled && !UIAccessibility.isReduceMotionEnabled
            if expanded && allowExpand {
                self.thumbContainer.transform = CGAffineTransform(scaleX: 1.24, y: 1.32)
            } else {
                self.thumbContainer.transform = .identity
            }
            if LiquidGlassAppearance.isEnabled {
                self.restingThumbView.alpha = expanded ? 0.08 : 0.88
                self.glassThumbView.alpha = expanded ? 1.0 : 0.55
            } else {
                self.restingThumbView.alpha = 1.0
            }
        }
        if UIAccessibility.isReduceMotionEnabled {
            apply()
            return
        }
        UIView.animate(
            withDuration: expanded ? 0.16 : 0.34,
            delay: 0,
            usingSpringWithDamping: expanded ? 0.72 : 0.68,
            initialSpringVelocity: 0.6,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            apply()
        }
    }

    open override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        !(gestureRecognizer is UIPanGestureRecognizer)
    }

    open override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        super.beginTracking(touch, with: event)
        bloomGeneration &+= 1
        isDragging = true
        dragMoved = false
        dragThumbCenterX = nil
        dragStartX = touch.location(in: self).x
        previewOn = _isOn
        haptic.prepare()
        setExpanded(true)
        if self.window != nil, LiquidGlassAppearance.isEnabled {
            LiquidGlass.invalidateBackdrop(for: refractionStage)
        }
        return true
    }

    open override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        super.continueTracking(touch, with: event)
        let x = touch.location(in: self).x
        if abs(x - dragStartX) > 3 {
            dragMoved = true
        }
        if dragMoved {
            dragThumbCenterX = x
            layoutThumb()
            let isRightHalf = x >= bounds.midX
            let nextOn = laysOutRightToLeft ? !isRightHalf : isRightHalf
            if nextOn != previewOn {
                previewOn = nextOn
                haptic.impactOccurred(intensity: 0.55)
                applyVisualState(animated: true)
            } else if window != nil {
                LiquidGlass.invalidateBackdrop(for: refractionStage)
            }
        }
        return true
    }

    open override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        super.endTracking(touch, with: event)
        let wasDrag = dragMoved
        let newValue: Bool
        if wasDrag {
            newValue = previewOn ?? _isOn
        } else if let touch, bounds.insetBy(dx: -16, dy: -16).contains(touch.location(in: self)) {
            newValue = !_isOn
        } else {
            newValue = _isOn
        }
        isDragging = false
        dragThumbCenterX = nil
        previewOn = nil

        if newValue != _isOn {
            _isOn = newValue
            haptic.impactOccurred(intensity: 0.65)
            applyVisualState(animated: true)
            sendActions(for: .valueChanged)
        } else {
            applyVisualState(animated: true)
        }

        if wasDrag || UIAccessibility.isReduceMotionEnabled {
            setExpanded(false)
        } else {
            // Brief refractive glass bloom while the pill glides across on tap.
            bloomGeneration &+= 1
            let token = bloomGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
                guard let self, self.bloomGeneration == token, !self.isDragging else { return }
                self.setExpanded(false)
            }
        }
    }

    open override func cancelTracking(with event: UIEvent?) {
        super.cancelTracking(with: event)
        isDragging = false
        dragThumbCenterX = nil
        previewOn = nil
        setExpanded(false)
        applyVisualState(animated: true)
    }
}
