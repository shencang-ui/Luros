import Metal
import QuartzCore
import UIKit
import simd

/// Represents an individual glass element inside a `LiquidGlassContainerView`.
/// Nearby items blend smoothly into unified metaball shapes with continuous refraction.
@MainActor
public final class LiquidGlassContainerItem {
    public let id: String
    public var frame: CGRect
    public var shape: LiquidGlassShape
    public var pressScale: CGFloat
    public var isHidden: Bool
    public let contentView: UIView

    fileprivate let maskLayer = CAShapeLayer()

    public init(
        id: String,
        frame: CGRect,
        shape: LiquidGlassShape = .circle,
        pressScale: CGFloat = 1.0,
        isHidden: Bool = false
    ) {
        self.id = id
        self.frame = frame
        self.shape = shape
        self.pressScale = pressScale
        self.isHidden = isHidden
        self.contentView = UIView(frame: frame)
        self.contentView.backgroundColor = .clear
        self.contentView.clipsToBounds = true
        self.contentView.layer.mask = maskLayer
    }
}

/// Multi-element Liquid Glass container that fuses adjacent glass shapes into liquid metaballs
/// using polynomial smooth-minimum SDF blending and a shared cached backdrop.
@MainActor
open class LiquidGlassContainerView: UIView, LiquidGlassRenderable {
    private struct ItemSnapshot: Equatable {
        var id: String
        var x: Int
        var y: Int
        var w: Int
        var h: Int
        var shape: LiquidGlassShape
        var scale: Int
    }

    private struct RenderFingerprint: Equatable {
        var backdropGeneration: UInt64
        var captureOriginX: Int
        var captureOriginY: Int
        var captureWidth: Int
        var captureHeight: Int
        var mergeSpacing: Int
        var configuration: LiquidGlassConfiguration
        var lightX: Int
        var lightY: Int
        var userInterfaceStyle: UIUserInterfaceStyle
        var items: [ItemSnapshot]
    }

    /// Material preset applied across all merged elements in this container.
    public var style: LiquidGlassStyle {
        didSet {
            configuration = style.resolvedConfiguration
        }
    }

    /// Detailed optical parameters shared across the merged glass field.
    public var configuration: LiquidGlassConfiguration {
        didSet {
            if oldValue.motionResponsiveLight != configuration.motionResponsiveLight {
                syncMotionLightSubscription()
            }
            if oldValue.respectsAccessibilitySettings != configuration.respectsAccessibilitySettings {
                updateAccessibilityState()
            }
            setNeedsBackdropUpdate()
        }
    }

    /// Smooth-minimum metaball blending radius in points (`0` = no merge, `16...36` = fluid liquid bridge).
    public var mergeSpacing: CGFloat = 24.0 {
        didSet {
            needsRender = true
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
        }
    }

    /// Optional explicit backdrop view to refract.
    public weak var backdropSourceView: UIView? {
        didSet {
            setNeedsBackdropUpdate()
        }
    }

    /// Controls backdrop capture cadence. Defaults to `.automatic` for zero CPU capture cost during interaction.
    public var updateMode: LiquidGlassBackdropUpdateMode = .automatic {
        didSet {
            setNeedsBackdropUpdate()
        }
    }

    /// Capture strategy for `backdropSourceView`.
    public var captureMethod: LiquidGlassCaptureMethod = .layerRender {
        didSet {
            if oldValue != captureMethod {
                setNeedsBackdropUpdate()
            }
        }
    }

    /// Capture resolution multiplier.
    public var captureScale: CGFloat = min(UIScreen.main.scale, 1.5)

    /// Active glass items managed by this container (up to 16 rendered simultaneously).
    public private(set) var items: [LiquidGlassContainerItem] = []

    /// Optional per-frame hook invoked on the shared display link right before items are sampled and encoded.
    public var onBeforeRender: ((_ timestamp: CFTimeInterval) -> Void)?

    private var metalLayer: CAMetalLayer?
    private var isMotionSubscribed = false
    private var needsRender = true
    private var lastFingerprint: RenderFingerprint?

    // MARK: - LiquidGlassRenderable

    var glassLayerForExclusion: CALayer { layer }
    var glassHostView: UIView { self }
    var isEffectivelyVisible: Bool { LiquidGlassHelpers.isEffectivelyVisible(self) }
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
        mergeSpacing: CGFloat = 24.0
    ) {
        self.style = style
        self.configuration = style.resolvedConfiguration
        self.mergeSpacing = mergeSpacing
        super.init(frame: .zero)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        self.style = .regular
        self.configuration = LiquidGlassStyle.regular.resolvedConfiguration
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
        }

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
        updateAccessibilityState()
    }

    private var shouldUseReducedTransparency: Bool {
        configuration.respectsAccessibilitySettings && UIAccessibility.isReduceTransparencyEnabled
    }

    private var shouldReduceMotion: Bool {
        configuration.respectsAccessibilitySettings && UIAccessibility.isReduceMotionEnabled
    }

    @objc private func accessibilitySettingsDidChange() {
        syncMotionLightSubscription()
        updateAccessibilityState()
        setNeedsBackdropUpdate()
    }

    private func updateAccessibilityState() {
        let reduced = shouldUseReducedTransparency
        metalLayer?.isHidden = reduced
        let fill = reduced
            ? LiquidGlassHelpers.reducedTransparencyFillColor(configuration: configuration, traitCollection: traitCollection)
            : .clear
        let borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        for item in items {
            item.contentView.backgroundColor = fill
            item.contentView.layer.borderWidth = reduced ? 0.5 : 0.0
            item.contentView.layer.borderColor = reduced ? borderColor : nil
        }
    }

    private func metalContentsScale() -> CGFloat {
        let displayScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
        return min(displayScale, 2.0)
    }

    public func setItems(_ newItems: [LiquidGlassContainerItem]) {
        for item in items where !newItems.contains(where: { $0 === item }) {
            item.contentView.removeFromSuperview()
        }
        items = Array(newItems.prefix(kLiquidGlassMaxShapes))
        for item in items where item.contentView.superview !== self {
            addSubview(item.contentView)
        }
        syncItemContentFrames()
        needsRender = true
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.35)
    }

    public func addItem(_ item: LiquidGlassContainerItem) {
        guard items.count < kLiquidGlassMaxShapes, !items.contains(where: { $0 === item }) else { return }
        items.append(item)
        addSubview(item.contentView)
        syncItemContentFrames()
        needsRender = true
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.35)
    }

    public func item(withId id: String) -> LiquidGlassContainerItem? {
        items.first { $0.id == id }
    }

    public func syncItemContentFrames() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in items {
            item.contentView.isHidden = item.isHidden
            item.contentView.transform = .identity
            item.contentView.bounds = CGRect(origin: .zero, size: item.frame.size)
            item.contentView.center = CGPoint(x: item.frame.midX, y: item.frame.midY)
            if item.pressScale != 1.0 {
                item.contentView.transform = CGAffineTransform(scaleX: item.pressScale, y: item.pressScale)
            }
            item.maskLayer.frame = item.contentView.bounds
            item.maskLayer.path = LiquidGlassHelpers.makeMaskPath(
                bounds: item.contentView.bounds,
                shape: item.shape
            )
        }
        CATransaction.commit()
        needsRender = true
        if window != nil {
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.55)
        }
    }

    public func setNeedsBackdropUpdate() {
        needsRender = true
        if updateMode == .onDemand,
           let sourceView = LiquidGlassHelpers.resolveBackdropSource(for: self, explicitSource: backdropSourceView) {
            LiquidGlassBackdropCache.shared.invalidate(for: sourceView)
        }
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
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
        syncItemContentFrames()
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

    private func syncMotionLightSubscription() {
        let shouldSubscribe = window != nil &&
            configuration.motionResponsiveLight &&
            !shouldReduceMotion &&
            !shouldUseReducedTransparency &&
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
        onBeforeRender?(timestamp)
        if shouldUseReducedTransparency {
            return false
        }
        guard let engine = LiquidGlassEngine.shared,
              let metalLayer,
              let sourceView = LiquidGlassHelpers.resolveBackdropSource(for: self, explicitSource: backdropSourceView) else {
            return false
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

        let visibleItems = items.filter { !$0.isHidden && $0.frame.width > 1 && $0.frame.height > 1 }
        var liveFrames: [(LiquidGlassContainerItem, CGRect)] = []
        var snapshots: [ItemSnapshot] = []
        liveFrames.reserveCapacity(visibleItems.count)
        snapshots.reserveCapacity(visibleItems.count)

        var unionRect = CGRect.null
        for item in visibleItems.prefix(kLiquidGlassMaxShapes) {
            let liveFrame: CGRect
            if item.contentView.layer.animationKeys()?.isEmpty == false,
               let pres = item.contentView.layer.presentation() {
                let size = pres.bounds.size
                liveFrame = CGRect(
                    x: pres.position.x - size.width * 0.5,
                    y: pres.position.y - size.height * 0.5,
                    width: size.width,
                    height: size.height
                )
            } else {
                liveFrame = item.frame
            }
            liveFrames.append((item, liveFrame))
            let scale = max(item.pressScale, 0.25)
            let visualRect = CGRect(
                x: liveFrame.midX - liveFrame.width * scale * 0.5,
                y: liveFrame.midY - liveFrame.height * scale * 0.5,
                width: liveFrame.width * scale,
                height: liveFrame.height * scale
            )
            unionRect = unionRect.union(visualRect)
            snapshots.append(ItemSnapshot(
                id: item.id,
                x: Int((liveFrame.origin.x * 4).rounded()),
                y: Int((liveFrame.origin.y * 4).rounded()),
                w: Int((liveFrame.width * 4).rounded()),
                h: Int((liveFrame.height * 4).rounded()),
                shape: item.shape,
                scale: Int((item.pressScale * 100).rounded())
            ))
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
            mergeSpacing: Int((mergeSpacing * 4).rounded()),
            configuration: configuration,
            lightX: Int((lightDir.x * 200).rounded()),
            lightY: Int((lightDir.y * 200).rounded()),
            userInterfaceStyle: traitCollection.userInterfaceStyle,
            items: snapshots
        )

        if !needsRender, lastFingerprint == fingerprint {
            return false
        }

        guard let commandBuffer = commandBufferProvider() else {
            return false
        }

        needsRender = false
        lastFingerprint = fingerprint

        let canvasSize = canvasRectInSelf.size
        var uniforms = LiquidGlassHelpers.buildUniforms(
            configuration: configuration,
            canvasSize: canvasSize,
            captureRectInSource: captureRectInSource,
            entry: entry,
            blurMix: blurPair.mix,
            lightDirection: lightDir,
            touchPointInCanvas: nil,
            touchIntensity: 0,
            traitCollection: traitCollection,
            shapeCount: liveFrames.count,
            mergeSmoothingK: mergeSpacing,
            time: timestamp
        )
        if blurPair.texA === sharpBackdrop {
            uniforms.optics1.w = 0.0
        }

        for (index, pair) in liveFrames.enumerated() {
            let frameInCanvas = pair.1.offsetBy(dx: margin, dy: margin)
            uniforms.setShape(
                LiquidGlassHelpers.makeGPUShape(
                    frameInCanvas: frameInCanvas,
                    canvasSize: canvasSize,
                    shape: pair.0.shape,
                    pressScale: pair.0.pressScale,
                    enabled: true
                ),
                at: index
            )
        }

        var scissorRect: MTLScissorRect?
        if !unionRect.isNull {
            let shadowOffsetMax = hypot(configuration.shadowOffset.width, configuration.shadowOffset.height)
            let pad = mergeSpacing + configuration.shadowRadius * 2.8 + shadowOffsetMax + 6.0
            let activeInCanvas = unionRect.offsetBy(dx: margin, dy: margin).insetBy(dx: -pad, dy: -pad)
            let scale = metalLayer.contentsScale
            let dW = Int(metalLayer.drawableSize.width)
            let dH = Int(metalLayer.drawableSize.height)
            let x0 = max(0, Int(floor(activeInCanvas.minX * scale)))
            let y0 = max(0, Int(floor(activeInCanvas.minY * scale)))
            let x1 = min(dW, Int(ceil(activeInCanvas.maxX * scale)))
            let y1 = min(dH, Int(ceil(activeInCanvas.maxY * scale)))
            if x1 > x0 && y1 > y0 {
                scissorRect = MTLScissorRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
            }
        }

        engine.encodeLiquidGlass(
            into: metalLayer,
            sharpBackdrop: sharpBackdrop,
            blurA: blurPair.texA,
            blurB: blurPair.texB,
            uniforms: &uniforms,
            scissorRect: scissorRect,
            commandBuffer: commandBuffer
        )
        return true
    }
}
