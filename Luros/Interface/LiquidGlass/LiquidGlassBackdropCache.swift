import Metal
import QuartzCore
import UIKit

/// Public helpers for controlling Liquid Glass backdrop caching and feeding zero-copy GPU textures.
@MainActor
public enum LiquidGlass {
    /// Marks the cached backdrop for `sourceView` as stale so it will be re-captured
    /// once on the next display refresh. Call this when static views inside `sourceView`
    /// change appearance without changing size or trait collection.
    public static func invalidateBackdrop(for sourceView: UIView) {
        LiquidGlassBackdropCache.shared.invalidate(for: sourceView)
    }

    /// Marks all cached backdrops as stale.
    public static func invalidateAllBackdrops() {
        LiquidGlassBackdropCache.shared.invalidateAll()
    }

    /// Feeds an external GPU `MTLTexture` (such as a video frame, camera preview, or Metal render target)
    /// directly into the shared Liquid Glass Dual Kawase pyramid with zero CPU copy.
    ///
    /// - Parameters:
    ///   - texture: Source `MTLTexture` in `.bgra8Unorm` (or compatible) pixel format. Pass `nil` to revert to UIKit capture.
    ///   - sourceView: The backdrop view whose glasses should sample this texture.
    ///   - origin: Origin of the texture in `sourceView.bounds` points (defaults to `.zero`).
    ///   - sizeInPoints: Logical point size covered by `texture` (defaults to `sourceView.bounds.size`).
    public static func updateExternalBackdrop(
        _ texture: MTLTexture?,
        for sourceView: UIView,
        origin: CGPoint = .zero,
        sizeInPoints: CGSize? = nil
    ) {
        LiquidGlassBackdropCache.shared.updateExternalBackdrop(
            texture,
            for: sourceView,
            origin: origin,
            sizeInPoints: sizeInPoints
        )
    }

    /// Removes any previously attached external GPU backdrop texture for `sourceView`.
    public static func clearExternalBackdrop(for sourceView: UIView) {
        LiquidGlassBackdropCache.shared.updateExternalBackdrop(nil, for: sourceView, origin: .zero, sizeInPoints: nil)
    }
}

/// Shared backdrop snapshot & pre-blurred mip-pyramid cache keyed weakly by `sourceView`.
/// Supports 2D scroll band caching (horizontal + vertical), `.drawHierarchy` capture,
/// and zero-copy external `MTLTexture` ingestion.
@MainActor
final class LiquidGlassBackdropCache {
    static let shared = LiquidGlassBackdropCache()

    final class BackdropEntry {
        final class Slot {
            var buffer: MTLBuffer
            var texture: MTLTexture
            var pixelWidth: Int
            var pixelHeight: Int
            var bytesPerRow: Int
            var isInFlight: Bool = false

            init(
                buffer: MTLBuffer,
                texture: MTLTexture,
                pixelWidth: Int,
                pixelHeight: Int,
                bytesPerRow: Int
            ) {
                self.buffer = buffer
                self.texture = texture
                self.pixelWidth = pixelWidth
                self.pixelHeight = pixelHeight
                self.bytesPerRow = bytesPerRow
            }
        }

        private var slots: [Slot?] = [nil, nil, nil]
        private var currentSlotIndex = 0

        var sharpTexture: MTLTexture?
        var blurLight: MTLTexture?
        var blurMedium: MTLTexture?
        var blurHeavy: MTLTexture?
        var ds2: MTLTexture?
        var ds3: MTLTexture?
        var pyramidWidth = 0
        var pyramidHeight = 0

        var externalTexture: MTLTexture?
        var externalOrigin: CGPoint = .zero
        var externalSize: CGSize = .zero
        var externalDirty = false

        var capturedOrigin: CGPoint = .zero
        var capturedSize: CGSize = .zero
        var captureScale: CGFloat = 1.5
        var generation: UInt64 = 0
        var isDirty = true
        var lastCaptureTime: CFTimeInterval = -1
        var lastTraitStyle: UIUserInterfaceStyle = .unspecified
        var lastCaptureMethod: LiquidGlassCaptureMethod = .layerRender
        var scrollObservation: NSKeyValueObservation?

        deinit {
            scrollObservation?.invalidate()
        }

        func releaseMemory() {
            slots = [nil, nil, nil]
            currentSlotIndex = 0
            sharpTexture = nil
            blurLight = nil
            blurMedium = nil
            blurHeavy = nil
            ds2 = nil
            ds3 = nil
            pyramidWidth = 0
            pyramidHeight = 0
            isDirty = true
            if externalTexture != nil {
                externalDirty = true
            }
        }

        func nextSlot(
            device: MTLDevice,
            alignment: Int,
            pixelWidth: Int,
            pixelHeight: Int,
            slotCount: Int
        ) -> Slot? {
            let clampedSlots = max(1, min(3, slotCount))
            var chosenIndex: Int?
            for offset in 0..<clampedSlots {
                let candidate = (currentSlotIndex + offset) % clampedSlots
                if let existing = slots[candidate] {
                    if !existing.isInFlight {
                        chosenIndex = candidate
                        break
                    }
                } else {
                    chosenIndex = candidate
                    break
                }
            }

            guard let idx = chosenIndex else {
                // All slots are still being read by in-flight GPU command buffers;
                // skip this capture tick so the CPU never mutates active GPU memory.
                return nil
            }
            currentSlotIndex = (idx + 1) % clampedSlots

            if let existing = slots[idx],
               existing.pixelWidth == pixelWidth,
               existing.pixelHeight == pixelHeight {
                return existing
            }

            let rawBytesPerRow = pixelWidth * 4
            let alignedBytesPerRow = ((rawBytesPerRow + alignment - 1) / alignment) * alignment
            let totalBytes = alignedBytesPerRow * pixelHeight

            guard let buffer = device.makeBuffer(length: totalBytes, options: [.storageModeShared]) else {
                return nil
            }

            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: pixelWidth,
                height: pixelHeight,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared

            guard let texture = buffer.makeTexture(
                descriptor: desc,
                offset: 0,
                bytesPerRow: alignedBytesPerRow
            ) else {
                return nil
            }

            let slot = Slot(
                buffer: buffer,
                texture: texture,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                bytesPerRow: alignedBytesPerRow
            )
            slots[idx] = slot
            return slot
        }

        func selectBlurPair(for blurRadius: CGFloat) -> (texA: MTLTexture, texB: MTLTexture, mix: Float)? {
            guard let sharp = sharpTexture else { return nil }
            let light = blurLight ?? sharp
            let medium = blurMedium ?? light
            let heavy = blurHeavy ?? medium

            let r = max(0, min(24, blurRadius))
            if r < 0.25 {
                return (sharp, sharp, 0.0)
            } else if r <= 3.5 {
                return (sharp, light, Float(r / 3.5))
            } else if r <= 9.5 {
                return (light, medium, Float((r - 3.5) / 6.0))
            } else {
                return (medium, heavy, Float(min(1.0, (r - 9.5) / 10.5)))
            }
        }
    }

    private let entries = NSMapTable<UIView, BackdropEntry>.weakToStrongObjects()
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private var pendingAppearanceWork: [DispatchWorkItem] = []

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(purgeCachedTextures),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(purgeCachedTextures),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        for work in pendingAppearanceWork {
            work.cancel()
        }
    }

    func invalidate(for sourceView: UIView) {
        if let entry = entries.object(forKey: sourceView) {
            entry.isDirty = true
        }
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
    }

    func invalidateAll() {
        let enumerator = entries.objectEnumerator()
        while let entry = enumerator?.nextObject() as? BackdropEntry {
            entry.isDirty = true
        }
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
    }

    /// Invalidates all backdrop caches immediately and again after UIKit finishes
    /// committing dynamic-color redraws and blur recomposition for a Dark/Light switch.
    func scheduleAppearanceRefresh() {
        invalidateAll()
        for work in pendingAppearanceWork {
            work.cancel()
        }
        pendingAppearanceWork.removeAll()
        for delay in [0.06, 0.28] {
            let work = DispatchWorkItem { [weak self] in
                self?.invalidateAll()
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.45)
            }
            pendingAppearanceWork.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    func updateExternalBackdrop(
        _ texture: MTLTexture?,
        for sourceView: UIView,
        origin: CGPoint,
        sizeInPoints: CGSize?
    ) {
        let entry: BackdropEntry
        if let existing = entries.object(forKey: sourceView) {
            entry = existing
        } else {
            entry = BackdropEntry()
            entries.setObject(entry, forKey: sourceView)
        }
        entry.externalTexture = texture
        entry.externalOrigin = origin
        entry.externalSize = sizeInPoints ?? sourceView.bounds.size
        entry.externalDirty = true
        entry.isDirty = true
        LiquidGlassScheduler.shared.wake(minimumDuration: 0.20)
    }

    @objc private func purgeCachedTextures() {
        let enumerator = entries.objectEnumerator()
        while let entry = enumerator?.nextObject() as? BackdropEntry {
            entry.releaseMemory()
        }
    }

    @objc private func appWillEnterForeground() {
        scheduleAppearanceRefresh()
    }

    @objc private func appDidBecomeActive() {
        scheduleAppearanceRefresh()
    }

    /// Returns a ready-to-sample `BackdropEntry` for `sourceView`, capturing and building
    /// its shared blur pyramid only when required by `mode` or invalidated state.
    func entry(
        for sourceView: UIView,
        mode: LiquidGlassBackdropUpdateMode,
        captureMethod: LiquidGlassCaptureMethod,
        requestedScale: CGFloat,
        timestamp: CFTimeInterval,
        engine: LiquidGlassEngine,
        excludingLayers: [CALayer],
        commandBufferProvider: () -> MTLCommandBuffer?
    ) -> BackdropEntry? {
        let entry: BackdropEntry
        if let existing = entries.object(forKey: sourceView) {
            entry = existing
        } else {
            entry = BackdropEntry()
            entries.setObject(entry, forKey: sourceView)
        }

        // Fast-path: zero-copy external GPU texture ingestion (e.g. video / camera / Metal).
        if let extTex = entry.externalTexture {
            if entry.externalDirty || entry.sharpTexture !== extTex {
                guard let commandBuffer = commandBufferProvider() else {
                    return entry.sharpTexture != nil ? entry : nil
                }
                let size = (entry.externalSize.width >= 2 && entry.externalSize.height >= 2)
                    ? entry.externalSize
                    : sourceView.bounds.size
                entry.sharpTexture = extTex
                entry.capturedOrigin = entry.externalOrigin
                entry.capturedSize = size
                entry.lastCaptureTime = timestamp
                entry.generation &+= 1
                entry.externalDirty = false
                entry.isDirty = false
                engine.encodeSharedBlurPyramid(sharpTexture: extTex, entry: entry, commandBuffer: commandBuffer)
            }
            return entry
        }

        if entry.scrollObservation == nil, let scrollView = sourceView as? UIScrollView {
            entry.scrollObservation = scrollView.observe(\.contentOffset, options: [.new]) { _, _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
                    }
                } else {
                    Task { @MainActor in
                        LiquidGlassScheduler.shared.wake(minimumDuration: 0.30)
                    }
                }
            }
        }

        let currentStyle = sourceView.traitCollection.userInterfaceStyle
        let desiredRect = computeDesiredCaptureRect(for: sourceView, captureMethod: captureMethod)
        guard desiredRect.width >= 4, desiredRect.height >= 4 else {
            return nil
        }

        let needsInitial = (entry.sharpTexture == nil)
        let styleChanged = (entry.lastTraitStyle != currentStyle)
        let methodChanged = (entry.lastCaptureMethod != captureMethod)
        let alreadyCapturedThisTick = (entry.lastCaptureTime == timestamp)

        var shouldCapture = needsInitial || entry.isDirty || styleChanged || methodChanged
        if styleChanged && !needsInitial {
            scheduleAppearanceRefresh()
        }
        let slotCount = 3

        if !shouldCapture && !alreadyCapturedThisTick {
            switch mode {
            case .automatic:
                if captureMethod == .layerRender,
                   let scrollView = sourceView as? UIScrollView,
                   scrollView.contentSize.height > 1 || scrollView.contentSize.width > 1 {
                    let vis = scrollView.bounds
                    let capMinX = entry.capturedOrigin.x
                    let capMaxX = entry.capturedOrigin.x + entry.capturedSize.width
                    let capMinY = entry.capturedOrigin.y
                    let capMaxY = entry.capturedOrigin.y + entry.capturedSize.height
                    let contentW = max(scrollView.contentSize.width, vis.width)
                    let contentH = max(scrollView.contentSize.height, vis.height)
                    let margin: CGFloat = 80
                    if (vis.minX < capMinX + margin && capMinX > 1.0) ||
                       (vis.maxX > capMaxX - margin && capMaxX < contentW - 1.0) ||
                       (vis.minY < capMinY + margin && capMinY > 1.0) ||
                       (vis.maxY > capMaxY - margin && capMaxY < contentH - 1.0) {
                        shouldCapture = true
                    }
                } else {
                    if abs(entry.capturedSize.width - desiredRect.width) > 1.0 ||
                       abs(entry.capturedSize.height - desiredRect.height) > 1.0 ||
                       abs(entry.capturedOrigin.x - desiredRect.origin.x) > 1.0 ||
                       abs(entry.capturedOrigin.y - desiredRect.origin.y) > 1.0 {
                        shouldCapture = true
                    }
                }
            case .continuous:
                shouldCapture = true
            case let .throttled(fps):
                let interval = 1.0 / Double(max(1, fps))
                if (timestamp - entry.lastCaptureTime) >= interval {
                    shouldCapture = true
                }
            case .onDemand:
                break
            }
        }

        if shouldCapture && !alreadyCapturedThisTick {
            guard let commandBuffer = commandBufferProvider() else {
                return entry.sharpTexture != nil ? entry : nil
            }
            if captureIntoEntry(
                entry,
                sourceView: sourceView,
                captureRect: desiredRect,
                captureMethod: captureMethod,
                requestedScale: requestedScale,
                slotCount: slotCount,
                timestamp: timestamp,
                traitStyle: currentStyle,
                engine: engine,
                excludingLayers: excludingLayers,
                commandBuffer: commandBuffer
            ) {
                entry.isDirty = false
            }
        }

        return entry.sharpTexture != nil ? entry : nil
    }

    private func computeDesiredCaptureRect(
        for sourceView: UIView,
        captureMethod: LiquidGlassCaptureMethod
    ) -> CGRect {
        if captureMethod == .layerRender,
           let scrollView = sourceView as? UIScrollView,
           scrollView.contentSize.height > 1,
           scrollView.contentSize.width > 1 {
            let contentW = max(scrollView.contentSize.width, scrollView.bounds.width)
            let contentH = max(scrollView.contentSize.height, scrollView.bounds.height)
            if contentW <= 2200 && contentH <= 2600 {
                return CGRect(x: 0, y: 0, width: contentW, height: contentH)
            }
            let bandW = min(contentW, max(scrollView.bounds.width * 2.5, 1400))
            let bandH = min(contentH, max(scrollView.bounds.height * 2.5, 1600))
            let centeredX = scrollView.bounds.midX - bandW * 0.5
            let centeredY = scrollView.bounds.midY - bandH * 0.5
            let clampedX = max(0, min(contentW - bandW, centeredX))
            let clampedY = max(0, min(contentH - bandH, centeredY))
            return CGRect(x: clampedX, y: clampedY, width: bandW, height: bandH)
        }
        return sourceView.bounds
    }

    private func captureIntoEntry(
        _ entry: BackdropEntry,
        sourceView: UIView,
        captureRect: CGRect,
        captureMethod: LiquidGlassCaptureMethod,
        requestedScale: CGFloat,
        slotCount: Int,
        timestamp: CFTimeInterval,
        traitStyle: UIUserInterfaceStyle,
        engine: LiquidGlassEngine,
        excludingLayers: [CALayer],
        commandBuffer: MTLCommandBuffer
    ) -> Bool {
        let maxDimPts = max(captureRect.width, captureRect.height)
        let scaleByLimit = 3840.0 / max(1.0, maxDimPts)
        let scale = max(0.5, min(requestedScale, min(1.5, scaleByLimit)))

        let pixelWidth = max(16, Int((captureRect.width * scale).rounded(.up)))
        let pixelHeight = max(16, Int((captureRect.height * scale).rounded(.up)))

        let alignment = max(64, engine.device.minimumLinearTextureAlignment(for: .bgra8Unorm))
        guard let slot = entry.nextSlot(
            device: engine.device,
            alignment: alignment,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            slotCount: slotCount
        ) else {
            return false
        }

        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: slot.buffer.contents(),
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: slot.bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return false
        }

        let canvasRect = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
        if let bgColor = resolvedBackgroundColor(for: sourceView) {
            ctx.setFillColor(bgColor.cgColor)
            ctx.fill(canvasRect)
        } else {
            ctx.clear(canvasRect)
        }

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
        ctx.scaleBy(x: scale, y: -scale)

        let isScrollView = sourceView is UIScrollView
        let prevMasksToBounds = sourceView.layer.masksToBounds
        let needsMasksToggle = (captureMethod == .layerRender && isScrollView && prevMasksToBounds)
        let layersToHide = excludingLayers.filter { $0 !== sourceView.layer && !$0.isHidden }
        let needsTransaction = needsMasksToggle || !layersToHide.isEmpty

        if needsTransaction {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if needsMasksToggle {
                sourceView.layer.masksToBounds = false
            }
            for layer in layersToHide {
                layer.isHidden = true
            }
        }

        sourceView.traitCollection.performAsCurrent {
            switch captureMethod {
            case .layerRender:
                let originOffsetX = captureRect.origin.x - sourceView.bounds.origin.x
                let originOffsetY = captureRect.origin.y - sourceView.bounds.origin.y
                ctx.translateBy(x: -originOffsetX, y: -originOffsetY)
                sourceView.layer.render(in: ctx)
            case .drawHierarchy:
                UIGraphicsPushContext(ctx)
                sourceView.drawHierarchy(
                    in: CGRect(origin: .zero, size: sourceView.bounds.size),
                    afterScreenUpdates: false
                )
                UIGraphicsPopContext()
            }
        }

        if needsTransaction {
            if needsMasksToggle {
                sourceView.layer.masksToBounds = prevMasksToBounds
            }
            for layer in layersToHide {
                layer.isHidden = false
            }
            CATransaction.commit()
        }

        ctx.restoreGState()

        slot.isInFlight = true
        commandBuffer.addCompletedHandler { _ in
            DispatchQueue.main.async {
                slot.isInFlight = false
            }
        }

        entry.sharpTexture = slot.texture
        entry.capturedOrigin = captureRect.origin
        entry.capturedSize = captureRect.size
        entry.captureScale = scale
        entry.lastCaptureTime = timestamp
        entry.lastTraitStyle = traitStyle
        entry.lastCaptureMethod = captureMethod
        entry.generation &+= 1

        engine.encodeSharedBlurPyramid(sharpTexture: slot.texture, entry: entry, commandBuffer: commandBuffer)
        return true
    }

    private func resolvedBackgroundColor(for view: UIView) -> UIColor? {
        var current: UIView? = view
        while let v = current {
            if let bg = v.backgroundColor, bg != .clear {
                return bg.resolvedColor(with: view.traitCollection)
            }
            current = v.superview
        }
        return UIColor.systemBackground.resolvedColor(with: view.traitCollection)
    }
}
