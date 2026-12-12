import Metal
import QuartzCore
import simd
import UIKit

/// VariableBlur's alpha-mask CAFilter approach, on a backdrop UIKit does not reconfigure.
/// Reference: https://github.com/nikstar/VariableBlur
final class ChatTopBlurView: UIView, LiquidGlassRenderable {
    private struct RenderFingerprint: Equatable {
        var backdropGeneration: UInt64
        var originX: Int
        var originY: Int
        var width: Int
        var height: Int
        var viewWidth: Int
        var viewHeight: Int
        var background: ChatBackground
        var userInterfaceStyle: UIUserInterfaceStyle
    }

    private static let featherTail: CGFloat = 20.0

    /// The backdrop is only worth having where the variable blur can read it.
    /// Before iOS 26 that filter does not exist, and a backdrop layer left
    /// with no filter to run draws itself as one opaque sheet in the page's
    /// colour — the black (or white) slab the conversation disappeared under
    /// whenever it scrolled beneath the bar. There a plain layer leaves the
    /// material below to do the work.
    override class var layerClass: AnyClass {
        guard #available(iOS 26, *) else { return CALayer.self }
        return NSClassFromString("CABackdropLayer") ?? CALayer.self
    }

    /// What the conversation is drawn on, so the frost above it takes that
    /// colour rather than the app's own background: a paper's own shade, the
    /// colour a picture shows across its top, or the page's background.
    var background: ChatBackground = .none {
        didSet { updateFrost() }
    }

    /// Shared backdrop source refracted by the Metal progressive variable blur on iOS 16–25.
    weak var backdropSourceView: UIView? {
        didSet {
            guard backdropSourceView !== oldValue else { return }
            needsRender = true
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
        }
    }

    private let frost = CAGradientLayer()
    private var metalLayer: CAMetalLayer?
    private var needsRender = true
    private var lastFingerprint: RenderFingerprint?
    /// Opaque fallback veil for Reduce Transparency (and when Metal is unavailable) before iOS 26.
    private var veil: TintVeil?
    private var variableBlurFilter: NSObject?
    private var observer: NSObjectProtocol?

    // MARK: - LiquidGlassRenderable

    var glassLayerForExclusion: CALayer { layer }
    var glassHostView: UIView { self }
    var isEffectivelyVisible: Bool { LiquidGlassHelpers.isEffectivelyVisible(self) }
    var requiresContinuousTick: Bool { false }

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
        guard #available(iOS 26, *) else {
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
            let veil = TintVeil()
            veil.isUserInteractionEnabled = false
            veil.isAccessibilityElement = false
            veil.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(veil)
            self.veil = veil
            updateFrost()
            return
        }
        guard let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
              let filter = filterClass.perform(
                  NSSelectorFromString("filterWithType:"),
                  with: "variableBlur",
              )?.takeUnretainedValue() as? NSObject
        else { return }

        let gradient = CAGradientLayer()
        gradient.frame = CGRect(x: 0, y: 0, width: 2, height: 128)
        gradient.colors = [UIColor.black.cgColor, UIColor.clear.cgColor]
        gradient.locations = frost.locations
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let mask = UIGraphicsImageRenderer(size: gradient.bounds.size, format: format)
            .image { gradient.render(in: $0.cgContext) }
        filter.setValue(5.0, forKey: "inputRadius")
        filter.setValue(mask.cgImage, forKey: "inputMaskImage")
        filter.setValue(true, forKey: "inputNormalizeEdges")
        variableBlurFilter = filter
        updateFrost()
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if #unavailable(iOS 26) {
            Task { @MainActor in
                LiquidGlassScheduler.shared.updateDisplayLinkState()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }

    private func metalContentsScale() -> CGFloat {
        let displayScale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
        return min(displayScale, 2.0)
    }

    private var canvasBoundsForMetal: CGRect {
        guard bounds.width > 0, bounds.height > 0 else { return bounds }
        return CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height + Self.featherTail)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frost.frame = bounds
        veil?.frame = bounds
        if let metalLayer {
            let canvas = canvasBoundsForMetal
            let scale = metalContentsScale()
            let drawableSize = CGSize(
                width: max(2, canvas.width * scale),
                height: max(2, canvas.height * scale)
            )
            if metalLayer.frame != canvas || metalLayer.contentsScale != scale || metalLayer.drawableSize != drawableSize {
                metalLayer.frame = canvas
                metalLayer.contentsScale = scale
                metalLayer.drawableSize = drawableSize
                needsRender = true
            }
        }
        CATransaction.commit()
        if #unavailable(iOS 26), window != nil {
            LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
        }
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if #unavailable(iOS 26), traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            lastFingerprint = nil
            needsRender = true
            LiquidGlassBackdropCache.shared.scheduleAppearanceRefresh()
        }
        updateFrost()
    }

    @objc dynamic private func updateFrost() {
        let color: UIColor?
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
        layer.filters = reduceTransparency ? nil : variableBlurFilter.map { [$0] }
        if let veil {
            frost.colors = [UIColor.clear.cgColor, UIColor.clear.cgColor]
            let useMetalBlur = !reduceTransparency && (metalLayer != nil)
            metalLayer?.isHidden = !useMetalBlur
            veil.isHidden = useMetalBlur
            if useMetalBlur {
                needsRender = true
                if window != nil {
                    LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
                }
                return
            }
            veil.gradient.locations = [0, 0.85, 1]
            veil.gradient.colors = color.map {
                [$0.cgColor, $0.cgColor, $0.withAlphaComponent(0).cgColor]
            } ?? [UIColor.clear.cgColor, UIColor.clear.cgColor, UIColor.clear.cgColor]
            return
        }
        frost.locations = reduceTransparency ? [0, 0.85, 1] : [0, 1]
        frost.colors = color.map {
            reduceTransparency
                ? [$0.cgColor, $0.cgColor, $0.withAlphaComponent(0).cgColor]
                : [$0.cgColor, $0.withAlphaComponent(0).cgColor]
        } ?? [UIColor.clear.cgColor, UIColor.clear.cgColor]
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if #unavailable(iOS 26) {
            if window != nil {
                LiquidGlassScheduler.shared.register(self)
                needsRender = true
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
            } else {
                LiquidGlassScheduler.shared.updateDisplayLinkState()
            }
            return
        }
        guard let window, layer.isKind(of: NSClassFromString("CABackdropLayer") ?? CALayer.self) else { return }
        layer.setValue(window.traitCollection.displayScale, forKey: "scale")
    }

    func prepareAndEncode(
        timestamp: CFTimeInterval,
        commandBufferProvider: () -> MTLCommandBuffer?,
        excludedLayersFor: (UIView) -> [CALayer]
    ) -> Bool {
        if #available(iOS 26, *) {
            return false
        }
        if UIAccessibility.isReduceTransparencyEnabled {
            return false
        }
        guard let engine = LiquidGlassEngine.shared,
              let metalLayer,
              !metalLayer.isHidden,
              let sourceView = LiquidGlassHelpers.resolveBackdropSource(for: self, explicitSource: backdropSourceView) else {
            return false
        }

        let canvasRect = canvasBoundsForMetal
        guard canvasRect.width >= 4, canvasRect.height >= 4 else {
            return false
        }

        let captureRectInSource = LiquidGlassHelpers.convertRectUsingPresentationIfActive(
            canvasRect,
            from: self,
            to: sourceView
        )
        guard captureRectInSource.width >= 4, captureRectInSource.height >= 4 else {
            return false
        }

        guard let entry = LiquidGlassBackdropCache.shared.entry(
            for: sourceView,
            mode: .automatic,
            captureMethod: .layerRender,
            requestedScale: 1.0,
            timestamp: timestamp,
            engine: engine,
            excludingLayers: excludedLayersFor(sourceView),
            commandBufferProvider: commandBufferProvider
        ),
        let blurLight = entry.blurLight,
        let blurMedium = entry.blurMedium,
        let blurHeavy = entry.blurHeavy else {
            return false
        }

        let fingerprint = RenderFingerprint(
            backdropGeneration: entry.generation,
            originX: Int((captureRectInSource.origin.x * 4).rounded()),
            originY: Int((captureRectInSource.origin.y * 4).rounded()),
            width: Int((captureRectInSource.width * 4).rounded()),
            height: Int((captureRectInSource.height * 4).rounded()),
            viewWidth: Int((canvasRect.width * 4).rounded()),
            viewHeight: Int((canvasRect.height * 4).rounded()),
            background: background,
            userInterfaceStyle: traitCollection.userInterfaceStyle
        )
        if !needsRender, lastFingerprint == fingerprint {
            return false
        }

        guard let commandBuffer = commandBufferProvider() else {
            return false
        }
        needsRender = false
        lastFingerprint = fingerprint

        let safeCapW = max(1.0, entry.capturedSize.width)
        let safeCapH = max(1.0, entry.capturedSize.height)
        let uvRect = SIMD4<Float>(
            Float((captureRectInSource.origin.x - entry.capturedOrigin.x) / safeCapW),
            Float((captureRectInSource.origin.y - entry.capturedOrigin.y) / safeCapH),
            Float(captureRectInSource.width / safeCapW),
            Float(captureRectInSource.height / safeCapH)
        )

        let tintVec: SIMD4<Float>
        let imageMode: Float
        switch background {
        case .none:
            tintVec = Self.rgbaSIMD(UIColor.pageBackground, traits: traitCollection, alphaOverride: 0.60)
            imageMode = 0.0
        case let .paper(paper):
            let base = ChatBackgroundView.base(paper, traits: traitCollection)
            tintVec = Self.rgbaSIMD(base, traits: traitCollection, alphaOverride: 0.60)
            imageMode = 0.0
        case .image:
            tintVec = .zero
            imageMode = 1.0
        }

        let solidStop = Float(max(0.55, (bounds.height - 6.0) / max(1.0, canvasRect.height)))
        let darkHint: Float = traitCollection.userInterfaceStyle == .dark ? 1.0 : 0.0
        var uniforms = VariableBlurUniforms(
            uvRect: uvRect,
            tintColor: tintVec,
            params: SIMD4<Float>(solidStop, darkHint, imageMode, 0.0)
        )

        engine.encodeVariableBlur(
            into: metalLayer,
            blurLight: blurLight,
            blurMedium: blurMedium,
            blurHeavy: blurHeavy,
            uniforms: &uniforms,
            commandBuffer: commandBuffer
        )
        return true
    }

    private static func rgbaSIMD(_ color: UIColor, traits: UITraitCollection, alphaOverride: Float) -> SIMD4<Float> {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
        return SIMD4<Float>(Float(r), Float(g), Float(b), alphaOverride)
    }
}

/// A view whose layer is the gradient itself, so the veil is one layer and
/// nothing else: it sits over the material and thins out downwards.
private final class TintVeil: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }

    var gradient: CAGradientLayer { layer as! CAGradientLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        gradient.locations = [0, 1]
        gradient.startPoint = CGPoint(x: 0.5, y: 0)
        gradient.endPoint = CGPoint(x: 0.5, y: 1)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init(frame:)")
    }
}
