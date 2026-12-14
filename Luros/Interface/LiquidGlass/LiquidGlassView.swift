import Metal
import QuartzCore
import UIKit
import simd

/// Shared internal helpers for SDF shape conversion, visibility culling, coordinate mapping, and uniform building.
@MainActor
enum LiquidGlassHelpers {
    static let canvasMargin: CGFloat = 28.0

    static func isEffectivelyVisible(_ view: UIView) -> Bool {
        guard view.window != nil, view.bounds.width >= 2, view.bounds.height >= 2 else {
            return false
        }
        var current: UIView? = view
        while let v = current {
            if v.isHidden || v.alpha <= 0.01 {
                return false
            }
            current = v.superview
        }
        return true
    }

    static func convertRectUsingPresentationIfActive(
        _ rect: CGRect,
        from view: UIView,
        to sourceView: UIView
    ) -> CGRect {
        if let srcPres = view.layer.presentation(),
           let dstPres = sourceView.layer.presentation(),
           view.window != nil,
           view.window === sourceView.window {
            return srcPres.convert(rect, to: dstPres)
        }
        return view.convert(rect, to: sourceView)
    }

    static func makeGPUShape(
        frameInCanvas: CGRect,
        canvasSize: CGSize,
        shape: LiquidGlassShape,
        pressScale: CGFloat = 1.0,
        enabled: Bool = true
    ) -> GlassShapeGPU {
        let centerX = Float(frameInCanvas.midX - canvasSize.width * 0.5)
        let centerY = Float(frameInCanvas.midY - canvasSize.height * 0.5)
        let halfW = Float(max(1.0, frameInCanvas.width * 0.5))
        let halfH = Float(max(1.0, frameInCanvas.height * 0.5))

        let cornerRadius: Float
        let exponent: Float
        switch shape {
        case .capsule:
            cornerRadius = min(halfW, halfH)
            exponent = 2.0
        case .circle:
            let r = min(halfW, halfH)
            return GlassShapeGPU(
                center: SIMD2<Float>(centerX, centerY),
                halfSize: SIMD2<Float>(r, r),
                cornerRadius: r,
                cornerExponent: 2.0,
                pressScale: Float(pressScale),
                enabled: enabled ? 1.0 : 0.0
            )
        case let .roundedRect(radius, continuous):
            cornerRadius = Float(max(0, min(radius, CGFloat(min(halfW, halfH)))))
            exponent = continuous ? 2.35 : 2.0
        }

        return GlassShapeGPU(
            center: SIMD2<Float>(centerX, centerY),
            halfSize: SIMD2<Float>(halfW, halfH),
            cornerRadius: cornerRadius,
            cornerExponent: exponent,
            pressScale: Float(pressScale),
            enabled: enabled ? 1.0 : 0.0
        )
    }

    static func makeMaskPath(bounds: CGRect, shape: LiquidGlassShape) -> CGPath {
        switch shape {
        case .capsule:
            let r = min(bounds.width, bounds.height) * 0.5
            return UIBezierPath(roundedRect: bounds, cornerRadius: r).cgPath
        case .circle:
            let side = min(bounds.width, bounds.height)
            let circleRect = CGRect(
                x: bounds.midX - side * 0.5,
                y: bounds.midY - side * 0.5,
                width: side,
                height: side
            )
            return UIBezierPath(ovalIn: circleRect).cgPath
        case let .roundedRect(radius, _):
            let clamped = max(0, min(radius, min(bounds.width, bounds.height) * 0.5))
            return UIBezierPath(roundedRect: bounds, cornerRadius: clamped).cgPath
        }
    }

    static func buildUniforms(
        configuration: LiquidGlassConfiguration,
        canvasSize: CGSize,
        captureRectInSource: CGRect,
        entry: LiquidGlassBackdropCache.BackdropEntry,
        blurMix: Float,
        lightDirection: SIMD2<Float>,
        touchPointInCanvas: CGPoint?,
        touchIntensity: CGFloat,
        traitCollection: UITraitCollection,
        shapeCount: Int,
        mergeSmoothingK: CGFloat,
        time: CFTimeInterval
    ) -> LiquidGlassUniforms {
        var u = LiquidGlassUniforms()
        u.canvasSize = SIMD2<Float>(Float(canvasSize.width), Float(canvasSize.height))
        u.captureSize = SIMD2<Float>(Float(entry.capturedSize.width), Float(entry.capturedSize.height))

        let canvasCenterInCaptureX = Float(captureRectInSource.midX - entry.capturedOrigin.x)
        let canvasCenterInCaptureY = Float(captureRectInSource.midY - entry.capturedOrigin.y)
        let scaleX = Float(captureRectInSource.width / max(1.0, canvasSize.width))
        let scaleY = Float(captureRectInSource.height / max(1.0, canvasSize.height))
        u.captureMapping = SIMD4<Float>(canvasCenterInCaptureX, canvasCenterInCaptureY, scaleX, scaleY)

        u.optics0 = SIMD4<Float>(
            Float(configuration.refractionIndex),
            Float(configuration.refractionStrength),
            Float(configuration.bevelWidth),
            Float(configuration.interiorMagnification)
        )

        let edgeClarity: Float = configuration.blurRadius < 3.0 ? 0.12 : 0.34
        u.optics1 = SIMD4<Float>(
            Float(configuration.chromaticDispersion),
            blurMix,
            Float(configuration.vibrancySaturation),
            edgeClarity
        )

        u.lighting0 = SIMD4<Float>(
            lightDirection.x,
            lightDirection.y,
            Float(configuration.specularIntensity),
            Float(configuration.fresnelIntensity)
        )

        u.shadowAndMerge = SIMD4<Float>(
            Float(configuration.shadowOpacity),
            Float(configuration.shadowRadius),
            Float(configuration.shadowOffset.width),
            Float(configuration.shadowOffset.height)
        )

        if let tint = configuration.tintColor {
            let resolved = tint.resolvedColor(with: traitCollection)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
            u.tintColor = SIMD4<Float>(Float(r), Float(g), Float(b), Float(configuration.tintOpacity * a))
        } else {
            u.tintColor = .zero
        }

        let tx = touchPointInCanvas.map { Float($0.x - canvasSize.width * 0.5) } ?? 0
        let ty = touchPointInCanvas.map { Float($0.y - canvasSize.height * 0.5) } ?? 0
        u.touchState = SIMD4<Float>(
            tx,
            ty,
            Float(max(0, min(1, touchIntensity))),
            configuration.adaptiveLuminance ? 1.0 : 0.0
        )

        let isDark = traitCollection.userInterfaceStyle == .dark ? Float(1.0) : Float(0.0)
        u.metaInfo = SIMD4<Float>(
            Float(shapeCount),
            Float(max(0, mergeSmoothingK)),
            Float(time),
            isDark
        )
        return u
    }

    /// Walks up the view hierarchy skipping transparent layout wrappers (`UIStackView`, SwiftUI host wrappers)
    /// when `explicitSource` is `nil`, stopping at the first meaningful backdrop view.
    static func resolveBackdropSource(for view: UIView, explicitSource: UIView?) -> UIView? {
        if let explicitSource, explicitSource.window != nil {
            return explicitSource
        }

        var child = view
        while let parent = child.superview {
            if parent is UIScrollView {
                return parent
            }
            if parent === view.window || parent.superview === view.window || parent.superview == nil {
                return parent
            }

            let hasBackgroundColor = (parent.backgroundColor?.cgColor.alpha ?? 0) > 0.01
            let hasLayerContents = parent.layer.contents != nil
            let hasCustomSublayer = parent.layer.sublayers?.contains(where: {
                $0 !== child.layer && !($0.delegate is UIView) && !$0.isHidden && $0.opacity > 0.01
            }) ?? false

            var hasLowerVisibleSibling = false
            if let childIdx = parent.subviews.firstIndex(of: child), childIdx > 0 {
                for idx in 0..<childIdx {
                    let sibling = parent.subviews[idx]
                    if !sibling.isHidden && sibling.alpha > 0.01 {
                        hasLowerVisibleSibling = true
                        break
                    }
                }
            }

            if hasBackgroundColor || hasLayerContents || hasCustomSublayer || hasLowerVisibleSibling {
                return parent
            }
            child = parent
        }
        return view.superview ?? view.window
    }

    static func reducedTransparencyFillColor(
        configuration: LiquidGlassConfiguration,
        traitCollection: UITraitCollection
    ) -> UIColor {
        let base: UIColor = traitCollection.userInterfaceStyle == .dark
            ? UIColor(white: 0.16, alpha: 0.94)
            : UIColor(white: 0.96, alpha: 0.94)
        guard let tint = configuration.tintColor, configuration.tintOpacity > 0.01 else {
            return base
        }
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        var tr: CGFloat = 0, tg: CGFloat = 0, tb: CGFloat = 0, ta: CGFloat = 0
        base.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        tint.resolvedColor(with: traitCollection).getRed(&tr, green: &tg, blue: &tb, alpha: &ta)
        let w = min(0.5, configuration.tintOpacity * ta)
        return UIColor(
            red: br * (1 - w) + tr * w,
            green: bg * (1 - w) + tg * w,
            blue: bb * (1 - w) + tb * w,
            alpha: ba
        )
    }
}

/// A real-time optical Liquid Glass view for iOS 16+ matching Apple's iOS 26 Liquid Glass material.
///
/// Shares a cached backdrop & pre-blurred mip pyramid per `backdropSourceView` and renders
/// all active surfaces via one event-driven 120Hz `MTLCommandBuffer` per frame.
@MainActor
open class LiquidGlassView: UIView, LiquidGlassRenderable {
    private struct RenderFingerprint: Equatable {
        var backdropGeneration: UInt64
        var captureOriginX: Int
        var captureOriginY: Int
        var captureWidth: Int
        var captureHeight: Int
        var boundsWidth: Int
        var boundsHeight: Int
        var configuration: LiquidGlassConfiguration
        var shape: LiquidGlassShape
        var lightX: Int
        var lightY: Int
        var touchIntensity: Int
        var touchX: Int
        var touchY: Int
        var userInterfaceStyle: UIUserInterfaceStyle
    }

    /// Container for foreground labels, icons, and controls rendered above the glass surface.
    public let contentView = UIView()

    /// Preset material style. Setting this updates `configuration`.
    public var style: LiquidGlassStyle {
        didSet {
            configuration = style.resolvedConfiguration
        }
    }

    /// Detailed optical and physical parameters for the glass surface.
    public var configuration: LiquidGlassConfiguration {
        didSet {
            syncMotionLightSubscription()
            updateAccessibilityState()
            setNeedsBackdropUpdate()
        }
    }

    /// Geometric silhouette of the glass surface.
    public var shape: LiquidGlassShape {
        didSet {
            if oldValue != shape {
                updateContentMask()
                setNeedsBackdropUpdate()
            }
        }
    }

    /// Enables spring press bounce and touch radial shimmer.
    public var isInteractive: Bool {
        didSet {
            configuration.isInteractive = isInteractive
        }
    }

    /// Optional explicit backdrop view to capture (e.g. an underlying `UIScrollView` or wallpaper container).
    /// When `nil`, automatically skips transparent wrapper views to locate the true backdrop ancestor.
    public weak var backdropSourceView: UIView? {
        didSet {
            setNeedsBackdropUpdate()
        }
    }

    /// Controls how frequently the backdrop is re-captured. Defaults to `.automatic` (0ms CPU during scroll/drag).
    public var updateMode: LiquidGlassBackdropUpdateMode = .automatic {
        didSet {
            setNeedsBackdropUpdate()
        }
    }

    /// Capture strategy for `backdropSourceView`. Use `.drawHierarchy` over `AVPlayerLayer`, `MKMapView`, or `WKWebView`.
    public var captureMethod: LiquidGlassCaptureMethod = .layerRender {
        didSet {
            if oldValue != captureMethod {
                setNeedsBackdropUpdate()
            }
        }
    }

    /// When `true` and built with an iOS 26+ SDK on iOS 26+, bridges to Apple's native `UIGlassEffect`.
    public var prefersNativeGlassOnSupportedOS: Bool = false {
        didSet {
            if oldValue != prefersNativeGlassOnSupportedOS {
                configureNativeGlassIfNeeded()
            }
        }
    }

    /// Pixel resolution multiplier used when capturing the backdrop (`0.5...2.0`).
    public var captureScale: CGFloat = min(UIScreen.main.scale, 1.5)

    private var metalLayer: CAMetalLayer?
    private var fallbackBlurView: UIVisualEffectView?
    private var fallbackTintView: UIView?
    private var nativeGlassView: UIVisualEffectView?
    private var reducedTransparencyView: UIView?

    private let contentMaskLayer = CAShapeLayer()
    private let fallbackBlurMaskLayer = CAShapeLayer()
    private let reducedTransparencyMaskLayer = CAShapeLayer()
    private var isMotionSubscribed = false
    private var needsRender = true
    private var lastFingerprint: RenderFingerprint?

    private var currentTouchPoint: CGPoint?
    private var targetTouchIntensity: CGFloat = 0
    private var currentTouchIntensity: CGFloat = 0

    // MARK: - LiquidGlassRenderable

    var glassLayerForExclusion: CALayer { layer }
    var glassHostView: UIView { self }
    var isEffectivelyVisible: Bool {
        !shouldUseClassicFallback && LiquidGlassHelpers.isEffectivelyVisible(self)
    }
    var requiresContinuousTick: Bool {
        switch updateMode {
        case .continuous, .throttled:
            return true
        case .automatic, .onDemand:
            return false
        }
    }

    public init(
        style: LiquidGlassStyle = .regular,
        shape: LiquidGlassShape = .roundedRect(cornerRadius: 22, continuous: true),
        isInteractive: Bool = false
    ) {
        self.style = style
        var resolved = style.resolvedConfiguration
        resolved.isInteractive = isInteractive
        self.configuration = resolved
        self.shape = shape
        self.isInteractive = isInteractive
        super.init(frame: .zero)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        self.style = .regular
        self.configuration = LiquidGlassStyle.regular.resolvedConfiguration
        self.shape = .roundedRect(cornerRadius: 22, continuous: true)
        self.isInteractive = false
        super.init(coder: coder)
        commonInit()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        let motion = LiquidGlassMotionLight.shared
        let shouldReleaseMotion = isMotionSubscribed
        Task { @MainActor in
            LiquidGlassScheduler.shared.updateDisplayLinkState()
        }
        if shouldReleaseMotion {
            motion.release()
        }
    }

    private func commonInit() {
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false

        if let engine = LiquidGlassEngine.shared {
            let mLayer = CAMetalLayer()
            mLayer.device = engine.device
            mLayer.pixelFormat = .bgra8Unorm
            mLayer.isOpaque = false
            mLayer.framebufferOnly = true
            mLayer.allowsNextDrawableTimeout = false
            mLayer.contentsScale = metalContentsScale()
            layer.addSublayer(mLayer)
            self.metalLayer = mLayer
        } else {
            ensureFallbackBlurView()
        }

        contentView.backgroundColor = .clear
        contentView.clipsToBounds = true
        contentView.layer.mask = contentMaskLayer
        addSubview(contentView)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accessibilitySettingsDidChange),
            name: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accessibilitySettingsDidChange),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accessibilitySettingsDidChange),
            name: LiquidGlassAppearance.changed,
            object: nil
        )

        configureNativeGlassIfNeeded()
        updateAccessibilityState()
    }

    private func ensureFallbackBlurView() {
        guard fallbackBlurView == nil else { return }
        let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterial))
        blur.isUserInteractionEnabled = false
        blur.layer.mask = fallbackBlurMaskLayer
        let tint = UIView()
        tint.isUserInteractionEnabled = false
        tint.isHidden = true
        blur.contentView.addSubview(tint)
        tint.frame = blur.contentView.bounds
        tint.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        insertSubview(blur, belowSubview: contentView)
        fallbackBlurView = blur
        fallbackTintView = tint
    }

    /// Feeds an external GPU `MTLTexture` (video/camera/Metal output) directly into this glass's backdrop.
    public func setExternalBackdropTexture(
        _ texture: MTLTexture?,
        origin: CGPoint = .zero,
        sizeInPoints: CGSize? = nil
    ) {
        guard let source = LiquidGlassHelpers.resolveBackdropSource(for: self, explicitSource: backdropSourceView) ?? superview else {
            return
        }
        LiquidGlass.updateExternalBackdrop(texture, for: source, origin: origin, sizeInPoints: sizeInPoints)
    }

    /// Marks this view (and its backdrop cache when needed) for redraw on the next display refresh.
    public func setNeedsBackdropUpdate() {
        needsRender = true
        if updateMode == .onDemand,
           let sourceView = LiquidGlassHelpers.resolveBackdropSource(for: self, explicitSource: backdropSourceView) {
            LiquidGlassBackdropCache.shared.invalidate(for: sourceView)
        }
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
    }

    private var shouldUseReducedTransparency: Bool {
        configuration.respectsAccessibilitySettings && UIAccessibility.isReduceTransparencyEnabled
    }

    private var shouldReduceMotion: Bool {
        configuration.respectsAccessibilitySettings && UIAccessibility.isReduceMotionEnabled
    }

    private var shouldUseClassicFallback: Bool {
        (nativeGlassView == nil || nativeGlassView?.isHidden == true) && !LiquidGlassAppearance.isEnabled
    }

    private func configureNativeGlassIfNeeded() {
        #if compiler(>=6.2)
        if prefersNativeGlassOnSupportedOS, #available(iOS 26.0, *) {
            if nativeGlassView == nil {
                let effectView = UIVisualEffectView(effect: UIGlassEffect())
                effectView.isUserInteractionEnabled = false
                insertSubview(effectView, belowSubview: contentView)
                nativeGlassView = effectView
            }
            metalLayer?.isHidden = true
            nativeGlassView?.isHidden = false
            return
        }
        #endif
        nativeGlassView?.isHidden = true
    }

    @objc private func accessibilitySettingsDidChange() {
        syncMotionLightSubscription()
        updateAccessibilityState()
        setNeedsBackdropUpdate()
    }

    private func updateAccessibilityState() {
        if shouldUseReducedTransparency {
            if reducedTransparencyView == nil {
                let v = UIView()
                v.isUserInteractionEnabled = false
                v.layer.mask = reducedTransparencyMaskLayer
                v.layer.borderWidth = 0.5
                insertSubview(v, belowSubview: contentView)
                reducedTransparencyView = v
            }
            reducedTransparencyView?.isHidden = false
            reducedTransparencyView?.backgroundColor = LiquidGlassHelpers.reducedTransparencyFillColor(
                configuration: configuration,
                traitCollection: traitCollection
            )
            reducedTransparencyView?.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
            metalLayer?.isHidden = true
            fallbackBlurView?.isHidden = true
            layer.shadowOpacity = 0
        } else if shouldUseClassicFallback {
            ensureFallbackBlurView()
            reducedTransparencyView?.isHidden = true
            metalLayer?.isHidden = true
            fallbackBlurView?.isHidden = false
            if let tint = configuration.tintColor, configuration.tintOpacity > 0.01 {
                fallbackTintView?.backgroundColor = tint.resolvedColor(with: traitCollection)
                    .withAlphaComponent(min(0.88, configuration.tintOpacity))
                fallbackTintView?.isHidden = false
            } else {
                fallbackTintView?.isHidden = true
            }
            if configuration.shadowOpacity > 0.001 {
                layer.shadowColor = UIColor.black.cgColor
                layer.shadowOpacity = Float(configuration.shadowOpacity * 0.75)
                layer.shadowRadius = configuration.shadowRadius
                layer.shadowOffset = configuration.shadowOffset
            } else {
                layer.shadowOpacity = 0
            }
            setNeedsLayout()
        } else {
            reducedTransparencyView?.isHidden = true
            layer.shadowOpacity = 0
            if nativeGlassView == nil || nativeGlassView?.isHidden == true {
                metalLayer?.isHidden = false
                fallbackBlurView?.isHidden = (metalLayer != nil)
            }
        }
    }

    private func metalContentsScale() -> CGFloat {
        let displayScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
        let maxSide = max(bounds.width, bounds.height)
        return maxSide > 180 ? min(displayScale, 2.0) : displayScale
    }

    open override var frame: CGRect {
        didSet {
            if frame != oldValue, window != nil {
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.45)
            }
        }
    }

    open override var bounds: CGRect {
        didSet {
            if bounds != oldValue, window != nil {
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.45)
            }
        }
    }

    open override var center: CGPoint {
        didSet {
            if center != oldValue, window != nil {
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.45)
            }
        }
    }

    open override var transform: CGAffineTransform {
        didSet {
            if transform != oldValue, window != nil {
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.45)
            }
        }
    }

    open override var alpha: CGFloat {
        didSet {
            if alpha != oldValue, window != nil, alpha > 0.01 {
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
            }
        }
    }

    open override func layoutSubviews() {
        super.layoutSubviews()

        let margin = LiquidGlassHelpers.canvasMargin
        let canvasFrame = bounds.insetBy(dx: -margin, dy: -margin)
        let scale = metalContentsScale()
        let targetDrawableSize = CGSize(
            width: max(2, canvasFrame.width * scale),
            height: max(2, canvasFrame.height * scale)
        )

        if let metalLayer,
           metalLayer.frame != canvasFrame ||
           metalLayer.contentsScale != scale ||
           metalLayer.drawableSize != targetDrawableSize {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            metalLayer.frame = canvasFrame
            metalLayer.contentsScale = scale
            metalLayer.drawableSize = targetDrawableSize
            CATransaction.commit()
        }

        if let fallbackBlurView {
            fallbackBlurView.frame = bounds
            fallbackBlurMaskLayer.frame = bounds
            fallbackBlurMaskLayer.path = LiquidGlassHelpers.makeMaskPath(bounds: bounds, shape: shape)
            if fallbackBlurView.layer.mask !== fallbackBlurMaskLayer {
                fallbackBlurView.layer.mask = fallbackBlurMaskLayer
            }
        }

        if let nativeGlassView {
            nativeGlassView.frame = bounds
        }

        if let reducedTransparencyView {
            reducedTransparencyView.frame = bounds
            reducedTransparencyMaskLayer.frame = bounds
            reducedTransparencyMaskLayer.path = LiquidGlassHelpers.makeMaskPath(bounds: bounds, shape: shape)
        }

        contentView.frame = bounds
        updateContentMask()
        needsRender = true
        if window != nil {
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
        }
    }

    open override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            LiquidGlassScheduler.shared.register(self)
            syncMotionLightSubscription()
            updateAccessibilityState()
            needsRender = true
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.35)
        } else {
            LiquidGlassScheduler.shared.updateDisplayLinkState()
            if isMotionSubscribed {
                LiquidGlassMotionLight.shared.release()
                isMotionSubscribed = false
            }
        }
    }

    open override var isHidden: Bool {
        didSet {
            if !isHidden {
                needsRender = true
                if window != nil {
                    LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
                }
            }
        }
    }

    open override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            lastFingerprint = nil
            needsRender = true
            updateAccessibilityState()
            LiquidGlassBackdropCache.shared.scheduleAppearanceRefresh()
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.45)
        } else if traitCollection.displayScale != previousTraitCollection?.displayScale {
            setNeedsLayout()
        }
    }

    // MARK: - Interactive Touch Feedback

    open override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard configuration.isInteractive || isInteractive else { return }
        if let touch = touches.first {
            currentTouchPoint = touch.location(in: self)
        }
        targetTouchIntensity = 1.0
        animateInteractiveScale(pressed: true)
        needsRender = true
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.45)
    }

    open override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        guard configuration.isInteractive || isInteractive else { return }
        if let touch = touches.first {
            currentTouchPoint = touch.location(in: self)
            needsRender = true
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.25)
        }
    }

    open override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard configuration.isInteractive || isInteractive else { return }
        targetTouchIntensity = 0.0
        animateInteractiveScale(pressed: false)
        needsRender = true
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.50)
    }

    open override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        guard configuration.isInteractive || isInteractive else { return }
        targetTouchIntensity = 0.0
        animateInteractiveScale(pressed: false)
        needsRender = true
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.50)
    }

    private func animateInteractiveScale(pressed: Bool) {
        guard !shouldReduceMotion else {
            transform = .identity
            return
        }
        let target: CGAffineTransform = pressed ? CGAffineTransform(scaleX: 1.045, y: 1.045) : .identity
        UIView.animate(
            withDuration: pressed ? 0.18 : 0.42,
            delay: 0,
            usingSpringWithDamping: pressed ? 0.72 : 0.56,
            initialSpringVelocity: pressed ? 0.5 : 0.8,
            options: [.allowUserInteraction, .beginFromCurrentState]
        ) {
            self.transform = target
        }
    }

    private func updateContentMask() {
        contentMaskLayer.frame = contentView.bounds
        contentMaskLayer.path = LiquidGlassHelpers.makeMaskPath(bounds: contentView.bounds, shape: shape)
        reducedTransparencyMaskLayer.frame = bounds
        reducedTransparencyMaskLayer.path = LiquidGlassHelpers.makeMaskPath(bounds: bounds, shape: shape)
    }

    private func syncMotionLightSubscription() {
        let shouldSubscribe = window != nil &&
            configuration.motionResponsiveLight &&
            !shouldReduceMotion &&
            !shouldUseReducedTransparency &&
            !shouldUseClassicFallback &&
            LiquidGlassEngine.shared != nil
        if shouldSubscribe && !isMotionSubscribed {
            LiquidGlassMotionLight.shared.acquire()
            isMotionSubscribed = true
        } else if !shouldSubscribe && isMotionSubscribed {
            LiquidGlassMotionLight.shared.release()
            isMotionSubscribed = false
        }
    }

    // MARK: - Centralized Render Encoding

    func prepareAndEncode(
        timestamp: CFTimeInterval,
        commandBufferProvider: () -> MTLCommandBuffer?,
        excludedLayersFor: (UIView) -> [CALayer]
    ) -> Bool {
        if shouldUseReducedTransparency || shouldUseClassicFallback || (nativeGlassView != nil && nativeGlassView?.isHidden == false) {
            return false
        }
        guard let engine = LiquidGlassEngine.shared,
              let metalLayer,
              let sourceView = LiquidGlassHelpers.resolveBackdropSource(for: self, explicitSource: backdropSourceView) else {
            return false
        }

        var isAnimatingTouch = false
        if abs(currentTouchIntensity - targetTouchIntensity) > 0.005 {
            currentTouchIntensity += (targetTouchIntensity - currentTouchIntensity) * 0.22
            needsRender = true
            isAnimatingTouch = true
        } else if currentTouchIntensity != targetTouchIntensity {
            currentTouchIntensity = targetTouchIntensity
            needsRender = true
        }

        let margin = LiquidGlassHelpers.canvasMargin
        let canvasRectInSelf = bounds.insetBy(dx: -margin, dy: -margin)
        let captureRectInSource = LiquidGlassHelpers.convertRectUsingPresentationIfActive(
            canvasRectInSelf,
            from: self,
            to: sourceView
        )
        guard captureRectInSource.width >= 4, captureRectInSource.height >= 4 else {
            return false
        }

        guard let entry = LiquidGlassBackdropCache.shared.entry(
            for: sourceView,
            mode: updateMode,
            captureMethod: captureMethod,
            requestedScale: captureScale,
            timestamp: timestamp,
            engine: engine,
            excludingLayers: excludedLayersFor(sourceView),
            commandBufferProvider: commandBufferProvider
        ),
        let sharpBackdrop = entry.sharpTexture,
        let blurPair = entry.selectBlurPair(for: configuration.blurRadius) else {
            return false
        }

        let lightDir = (configuration.motionResponsiveLight && !shouldReduceMotion)
            ? LiquidGlassMotionLight.shared.currentDirection
            : LiquidGlassMotionLight.defaultDirection

        let fingerprint = RenderFingerprint(
            backdropGeneration: entry.generation,
            captureOriginX: Int((captureRectInSource.origin.x * 4).rounded()),
            captureOriginY: Int((captureRectInSource.origin.y * 4).rounded()),
            captureWidth: Int((captureRectInSource.width * 4).rounded()),
            captureHeight: Int((captureRectInSource.height * 4).rounded()),
            boundsWidth: Int((bounds.width * 4).rounded()),
            boundsHeight: Int((bounds.height * 4).rounded()),
            configuration: configuration,
            shape: shape,
            lightX: Int((lightDir.x * 200).rounded()),
            lightY: Int((lightDir.y * 200).rounded()),
            touchIntensity: Int((currentTouchIntensity * 200).rounded()),
            touchX: Int(((currentTouchPoint?.x ?? 0) * 2).rounded()),
            touchY: Int(((currentTouchPoint?.y ?? 0) * 2).rounded()),
            userInterfaceStyle: traitCollection.userInterfaceStyle
        )

        if !needsRender, lastFingerprint == fingerprint {
            return isAnimatingTouch
        }

        guard let commandBuffer = commandBufferProvider() else {
            return false
        }

        needsRender = false
        lastFingerprint = fingerprint

        let canvasSize = canvasRectInSelf.size
        let touchInCanvas = currentTouchPoint.map { CGPoint(x: $0.x + margin, y: $0.y + margin) }

        var uniforms = LiquidGlassHelpers.buildUniforms(
            configuration: configuration,
            canvasSize: canvasSize,
            captureRectInSource: captureRectInSource,
            entry: entry,
            blurMix: blurPair.mix,
            lightDirection: lightDir,
            touchPointInCanvas: touchInCanvas,
            touchIntensity: currentTouchIntensity,
            traitCollection: traitCollection,
            shapeCount: 1,
            mergeSmoothingK: 0,
            time: timestamp
        )
        if blurPair.texA === sharpBackdrop {
            uniforms.optics1.w = 0.0
        }

        let shapeFrame = CGRect(origin: CGPoint(x: margin, y: margin), size: bounds.size)
        uniforms.setShape(
            LiquidGlassHelpers.makeGPUShape(
                frameInCanvas: shapeFrame,
                canvasSize: canvasSize,
                shape: shape
            ),
            at: 0
        )

        engine.encodeLiquidGlass(
            into: metalLayer,
            sharpBackdrop: sharpBackdrop,
            blurA: blurPair.texA,
            blurB: blurPair.texB,
            uniforms: &uniforms,
            commandBuffer: commandBuffer
        )
        return true
    }
}
