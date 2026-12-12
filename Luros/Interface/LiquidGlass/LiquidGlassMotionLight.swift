import CoreMotion
import UIKit
import simd

/// Shared low-power gyroscope-driven light vector provider for reactive specular rim highlights.
/// Polls at 25Hz with an angular deadband and automatically disables in iOS Low Power Mode.
final class LiquidGlassMotionLight: @unchecked Sendable {
    static let shared = LiquidGlassMotionLight()

    /// Default Apple-like top-left overhead light direction.
    static let defaultDirection = SIMD2<Float>(-0.62, -0.78)

    private let motionManager = CMMotionManager()
    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.liquidglass.motionlight"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        return q
    }()

    private let lock = NSLock()
    private var subscriberCount = 0
    private var smoothedDirection = LiquidGlassMotionLight.defaultDirection
    private var publishedDirection = LiquidGlassMotionLight.defaultDirection
    private var isAppActive = true
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(powerStateDidChange),
            name: NSNotification.Name.NSProcessInfoPowerStateDidChange,
            object: nil
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(self.appDidEnterBackground),
                name: UIApplication.didEnterBackgroundNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(self.appWillEnterForeground),
                name: UIApplication.willEnterForegroundNotification,
                object: nil
            )
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        motionManager.stopDeviceMotionUpdates()
    }

    var currentDirection: SIMD2<Float> {
        lock.lock()
        let dir = publishedDirection
        lock.unlock()
        return dir
    }

    func acquire() {
        lock.lock()
        subscriberCount += 1
        let shouldStart = subscriberCount == 1 && isAppActive && !isLowPowerMode
        lock.unlock()
        if shouldStart {
            startUpdatesIfAvailable()
        }
    }

    func release() {
        lock.lock()
        subscriberCount = max(0, subscriberCount - 1)
        let shouldStop = subscriberCount == 0
        lock.unlock()
        if shouldStop {
            motionManager.stopDeviceMotionUpdates()
            lock.lock()
            smoothedDirection = Self.defaultDirection
            publishedDirection = Self.defaultDirection
            lock.unlock()
        }
    }

    @objc private func appDidEnterBackground() {
        lock.lock()
        isAppActive = false
        lock.unlock()
        motionManager.stopDeviceMotionUpdates()
    }

    @objc private func appWillEnterForeground() {
        lock.lock()
        isAppActive = true
        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let shouldStart = subscriberCount > 0 && !isLowPowerMode
        lock.unlock()
        if shouldStart {
            startUpdatesIfAvailable()
        }
    }

    @objc private func powerStateDidChange() {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        lock.lock()
        isLowPowerMode = lowPower
        let shouldStart = subscriberCount > 0 && isAppActive && !lowPower
        if lowPower {
            smoothedDirection = Self.defaultDirection
            publishedDirection = Self.defaultDirection
        }
        lock.unlock()

        if lowPower {
            motionManager.stopDeviceMotionUpdates()
            Task { @MainActor in
                LiquidGlassScheduler.shared.wake(minimumDuration: 0.15)
            }
        } else if shouldStart {
            startUpdatesIfAvailable()
        }
    }

    private func startUpdatesIfAvailable() {
        guard motionManager.isDeviceMotionAvailable, !motionManager.isDeviceMotionActive else {
            return
        }
        motionManager.deviceMotionUpdateInterval = 1.0 / 25.0
        motionManager.startDeviceMotionUpdates(to: queue) { [weak self] motion, _ in
            guard let self, let motion else { return }
            let rollOffset = Float(max(-0.85, min(0.85, motion.attitude.roll))) * 0.55
            let pitchOffset = Float(max(-0.85, min(0.85, motion.attitude.pitch - 0.5))) * 0.45
            let raw = SIMD2<Float>(
                Self.defaultDirection.x + rollOffset,
                Self.defaultDirection.y + pitchOffset
            )
            let len = simd_length(raw)
            let normalized = len > 1e-4 ? (raw / len) : Self.defaultDirection

            self.lock.lock()
            let alpha: Float = 0.22
            let blended = self.smoothedDirection * (1.0 - alpha) + normalized * alpha
            let bLen = simd_length(blended)
            let nextDir = bLen > 1e-4 ? (blended / bLen) : Self.defaultDirection
            self.smoothedDirection = nextDir

            let movedSignificantly = simd_distance(nextDir, self.publishedDirection) > 0.014
            if movedSignificantly {
                self.publishedDirection = nextDir
            }
            self.lock.unlock()

            if movedSignificantly {
                Task { @MainActor in
                    LiquidGlassScheduler.shared.wake(minimumDuration: 0.15)
                }
            }
        }
    }
}
