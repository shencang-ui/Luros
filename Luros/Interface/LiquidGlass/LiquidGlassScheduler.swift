import Metal
import QuartzCore
import UIKit

/// Internal protocol implemented by `LiquidGlassView` and `LiquidGlassContainerView`
/// so all active glass surfaces share one event-driven 120Hz `CADisplayLink` and one `MTLCommandBuffer` per frame.
@MainActor
protocol LiquidGlassRenderable: AnyObject {
    var glassLayerForExclusion: CALayer { get }
    var glassHostView: UIView { get }
    var isEffectivelyVisible: Bool { get }
    var requiresContinuousTick: Bool { get }
    func prepareAndEncode(
        timestamp: CFTimeInterval,
        commandBufferProvider: () -> MTLCommandBuffer?,
        excludedLayersFor: (UIView) -> [CALayer]
    ) -> Bool
}

/// Centralized event-driven 120Hz scheduler that automatically sleeps (`isPaused = true`, 0 Hz)
/// when visible glass surfaces are idle, and wakes immediately on scroll, touch, layout, or motion.
@MainActor
final class LiquidGlassScheduler {
    static let shared = LiquidGlassScheduler()

    private final class WeakBox {
        weak var value: LiquidGlassRenderable?
        init(_ value: LiquidGlassRenderable) {
            self.value = value
        }
    }

    @MainActor
    private final class DisplayLinkTarget {
        weak var scheduler: LiquidGlassScheduler?
        init(_ scheduler: LiquidGlassScheduler) {
            self.scheduler = scheduler
        }
        @objc func step(_ link: CADisplayLink) {
            scheduler?.tick(link)
        }
    }

    private var entries: [WeakBox] = []
    private var displayLink: CADisplayLink?
    private var isAppActive = true
    private var awakeUntil: CFTimeInterval = 0
    private var idleTickCount = 0

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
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
            selector: #selector(appWillEnterForeground),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accessibilityDidChange),
            name: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(accessibilityDidChange),
            name: UIAccessibility.reduceMotionStatusDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func register(_ renderable: LiquidGlassRenderable) {
        pruneDead()
        if !entries.contains(where: { $0.value === renderable }) {
            entries.append(WeakBox(renderable))
        }
        wake(minimumDuration: 0.30)
    }

    func unregister(_ renderable: LiquidGlassRenderable) {
        entries.removeAll { $0.value == nil || $0.value === renderable }
        updateDisplayLinkState()
    }

    /// Wakes the display link immediately for `minimumDuration` seconds (e.g. during scroll, drag, or animation),
    /// after which it automatically goes back to 0 Hz sleep if nothing changes.
    func wake(minimumDuration: CFTimeInterval = 0.25) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.wake(minimumDuration: minimumDuration)
            }
            return
        }
        pruneDead()
        guard isAppActive, entries.contains(where: { $0.value?.glassHostView.window != nil }) else {
            return
        }
        let targetUntil = CACurrentMediaTime() + minimumDuration
        if targetUntil > awakeUntil {
            awakeUntil = targetUntil
        }
        idleTickCount = 0
        startDisplayLinkIfNeeded()
        displayLink?.isPaused = false
    }

    func updateDisplayLinkState() {
        pruneDead()
        let hasActive = isAppActive && entries.contains {
            guard let item = $0.value else { return false }
            return item.glassHostView.window != nil && item.isEffectivelyVisible
        }
        if !hasActive {
            displayLink?.isPaused = true
        }
    }

    private func pruneDead() {
        entries.removeAll { $0.value == nil }
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil, LiquidGlassEngine.shared != nil else { return }
        let target = DisplayLinkTarget(self)
        let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.step(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        }
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func appDidEnterBackground() {
        isAppActive = false
        displayLink?.isPaused = true
    }

    @objc private func appWillEnterForeground() {
        isAppActive = true
        wake(minimumDuration: 0.45)
    }

    @objc private func accessibilityDidChange() {
        wake(minimumDuration: 0.30)
    }

    private func excludedLayers(for sourceView: UIView) -> [CALayer] {
        var result: [CALayer] = []
        for box in entries {
            guard let item = box.value else { continue }
            let host = item.glassHostView
            if host !== sourceView && (sourceView is UIWindow || host.isDescendant(of: sourceView)) {
                result.append(item.glassLayerForExclusion)
            }
        }
        return result
    }

    /// Immediately encodes and commits one render frame synchronously on the main thread
    /// (e.g. before hiding an underlying source button when presenting a morphing surface).
    func renderNow() {
        renderFrame(timestamp: CACurrentMediaTime())
    }

    private func tick(_ link: CADisplayLink) {
        renderFrame(timestamp: link.timestamp)
    }

    private func renderFrame(timestamp: CFTimeInterval) {
        guard isAppActive, let engine = LiquidGlassEngine.shared else { return }
        pruneDead()

        var frameCommandBuffer: MTLCommandBuffer?
        let commandBufferProvider: () -> MTLCommandBuffer? = {
            if frameCommandBuffer == nil {
                frameCommandBuffer = engine.commandQueue.makeCommandBuffer()
            }
            return frameCommandBuffer
        }

        var didRenderAny = false
        var needsContinuous = false

        for box in entries {
            guard let renderable = box.value, renderable.isEffectivelyVisible else {
                continue
            }
            if renderable.requiresContinuousTick {
                needsContinuous = true
            }
            if renderable.prepareAndEncode(
                timestamp: timestamp,
                commandBufferProvider: commandBufferProvider,
                excludedLayersFor: { [weak self] source in
                    self?.excludedLayers(for: source) ?? []
                }
            ) {
                didRenderAny = true
            }
        }

        frameCommandBuffer?.commit()

        if didRenderAny {
            idleTickCount = 0
        } else if !needsContinuous && timestamp >= awakeUntil {
            idleTickCount += 1
            if idleTickCount >= 8 {
                displayLink?.isPaused = true
            }
        }
    }
}
