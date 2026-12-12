import UIKit

@objc public enum LGLiquidGlassStyle: Int {
    case regular = 0
    case clear = 1
    case prominent = 2
    case tinted = 3
}

@objc public enum LGLiquidGlassShape: Int {
    case capsule = 0
    case circle = 1
    case roundedRect = 2
}

@objc public enum LGLiquidGlassUpdateMode: Int {
    case automatic = 0
    case continuous = 1
    case throttled30 = 2
    case onDemand = 3
}

@objc public enum LGLiquidGlassCaptureMethod: Int {
    case layerRender = 0
    case drawHierarchy = 1
}

/// Objective-C and tweak-friendly facade over `LiquidGlassView`.
@MainActor
@objc(LGLiquidGlassView)
public final class LGLiquidGlassView: LiquidGlassView {
    @objc public var glassStyle: LGLiquidGlassStyle = .regular {
        didSet { applyObjCStyle() }
    }

    @objc public var glassShape: LGLiquidGlassShape = .roundedRect {
        didSet { applyObjCShape() }
    }

    @objc public var cornerRadius: CGFloat = 22.0 {
        didSet {
            if glassShape == .roundedRect {
                applyObjCShape()
            }
        }
    }

    @objc public var tintColorOverride: UIColor? {
        didSet {
            configuration.tintColor = tintColorOverride
            if tintColorOverride != nil && configuration.tintOpacity <= 0.001 {
                configuration.tintOpacity = tintIntensity
            }
        }
    }

    @objc public var tintIntensity: CGFloat = 0.28 {
        didSet {
            if glassStyle == .tinted || tintColorOverride != nil {
                configuration.tintOpacity = max(0, min(1, tintIntensity))
            }
        }
    }

    @objc public var refractionStrength: CGFloat {
        get { configuration.refractionStrength }
        set { configuration.refractionStrength = newValue }
    }

    @objc public var blurRadius: CGFloat {
        get { configuration.blurRadius }
        set { configuration.blurRadius = newValue }
    }

    @objc public var interactive: Bool {
        get { isInteractive }
        set { isInteractive = newValue }
    }

    @objc public weak var backdropView: UIView? {
        get { backdropSourceView }
        set { backdropSourceView = newValue }
    }

    @objc public var glassContentView: UIView {
        contentView
    }

    @objc public var updateModeObjC: LGLiquidGlassUpdateMode = .automatic {
        didSet {
            switch updateModeObjC {
            case .automatic: updateMode = .automatic
            case .continuous: updateMode = .continuous
            case .throttled30: updateMode = .throttled(fps: 30)
            case .onDemand: updateMode = .onDemand
            }
        }
    }

    @objc public var captureMethodObjC: LGLiquidGlassCaptureMethod = .layerRender {
        didSet {
            switch captureMethodObjC {
            case .layerRender: captureMethod = .layerRender
            case .drawHierarchy: captureMethod = .drawHierarchy
            }
        }
    }

    @objc public convenience init(glassStyle: LGLiquidGlassStyle, glassShape: LGLiquidGlassShape) {
        self.init(style: .regular, shape: .roundedRect(cornerRadius: 22, continuous: true), isInteractive: false)
        self.glassStyle = glassStyle
        self.glassShape = glassShape
        applyObjCStyle()
        applyObjCShape()
    }

    @objc public func reloadBackdrop() {
        setNeedsBackdropUpdate()
    }

    @objc public static func invalidateBackdrop(for view: UIView) {
        LiquidGlass.invalidateBackdrop(for: view)
    }

    @objc public static func invalidateAllBackdrops() {
        LiquidGlass.invalidateAllBackdrops()
    }

    private func applyObjCStyle() {
        let base: LiquidGlassStyle
        switch glassStyle {
        case .regular:
            base = .regular
        case .clear:
            base = .clear
        case .prominent:
            base = .prominent
        case .tinted:
            base = .tinted(tintColorOverride ?? .systemBlue, intensity: tintIntensity)
        }
        var resolved = base.resolvedConfiguration
        resolved.isInteractive = isInteractive
        if let tintColorOverride {
            resolved.tintColor = tintColorOverride
            resolved.tintOpacity = max(0, min(1, tintIntensity))
        }
        configuration = resolved
    }

    private func applyObjCShape() {
        switch glassShape {
        case .capsule:
            shape = .capsule
        case .circle:
            shape = .circle
        case .roundedRect:
            shape = .roundedRect(cornerRadius: cornerRadius, continuous: true)
        }
    }
}
