import UIKit

/// Defines the geometric silhouette of a Liquid Glass surface.
public enum LiquidGlassShape: Equatable, Sendable {
    /// Pill / stadium shape whose corner radius equals half the shorter dimension.
    case capsule
    /// Circular lens centered in the view's bounds.
    case circle
    /// Rounded rectangle, optionally using Apple's continuous squircle curvature.
    case roundedRect(cornerRadius: CGFloat, continuous: Bool = true)
}

/// Controls how frequently a Liquid Glass surface re-captures its underlying backdrop.
public enum LiquidGlassBackdropUpdateMode: Equatable, Sendable {
    /// Default high-performance mode: caches the shared backdrop and pre-blurred mip pyramid,
    /// re-capturing automatically only when the scroll band, bounds, or appearance change.
    case automatic
    /// Re-captures once per frame across all views sharing the same backdrop (for live video/animated backdrops).
    case continuous
    /// Caps backdrop re-capture updates to the given frames per second.
    case throttled(fps: Int)
    /// Only captures on layout, parameter changes, or explicit invalidation.
    case onDemand
}

/// Strategy used to capture the underlying UIKit/GPU backdrop into Metal.
public enum LiquidGlassCaptureMethod: Equatable, Sendable {
    /// Fast `CALayer.render(in:)` snapshot (recommended for standard UIKit views and scroll views).
    case layerRender
    /// Uses `UIView.drawHierarchy(in:afterScreenUpdates:)` so `AVPlayerLayer`, `MKMapView`,
    /// `WKWebView`, `MTKView`, and `UIVisualEffectView` render cleanly.
    case drawHierarchy
}

/// Full optical, physical, and interactive configuration for a Liquid Glass surface.
public struct LiquidGlassConfiguration: Equatable, Sendable {
    /// Optical frost radius in points (0...24).
    public var blurRadius: CGFloat
    /// Physical index of refraction (glass ~1.50).
    public var refractionIndex: CGFloat
    /// Multiplier for optical lens thickness and Snell's Law ray bending.
    public var refractionStrength: CGFloat
    /// Width of the curved meniscus bevel around the edge in points.
    public var bevelWidth: CGFloat
    /// Subtle gentle lens magnification across the interior (0.0...0.15).
    public var interiorMagnification: CGFloat
    /// Spectral RGB chromatic dispersion along the curved rim.
    public var chromaticDispersion: CGFloat
    /// Dual-lobe directional specular highlight intensity.
    public var specularIntensity: CGFloat
    /// Grazing-angle Fresnel rim reflectance intensity.
    public var fresnelIntensity: CGFloat
    /// Backdrop color vibrancy boost (1.0 = neutral).
    public var vibrancySaturation: CGFloat
    /// Optional optical absorption tint color.
    public var tintColor: UIColor?
    /// Optical tint absorption opacity (0.0...1.0).
    public var tintOpacity: CGFloat
    /// Automatically adapts translucent veil and rim contrast to bright vs dark backdrops.
    public var adaptiveLuminance: Bool
    /// Tilts the specular rim light subtly with device gyroscope motion.
    public var motionResponsiveLight: Bool
    /// Outer ambient drop shadow opacity.
    public var shadowOpacity: CGFloat
    /// Outer ambient drop shadow softness radius in points.
    public var shadowRadius: CGFloat
    /// Outer ambient drop shadow offset in points.
    public var shadowOffset: CGSize
    /// Enables spring press scale and radial touch shimmer on interaction.
    public var isInteractive: Bool
    /// Automatically adapts to iOS Reduce Transparency and Reduce Motion accessibility settings.
    public var respectsAccessibilitySettings: Bool

    public init(
        blurRadius: CGFloat = 8.5,
        refractionIndex: CGFloat = 1.50,
        refractionStrength: CGFloat = 1.0,
        bevelWidth: CGFloat = 18.0,
        interiorMagnification: CGFloat = 0.025,
        chromaticDispersion: CGFloat = 0.45,
        specularIntensity: CGFloat = 1.0,
        fresnelIntensity: CGFloat = 0.75,
        vibrancySaturation: CGFloat = 1.24,
        tintColor: UIColor? = nil,
        tintOpacity: CGFloat = 0.0,
        adaptiveLuminance: Bool = true,
        motionResponsiveLight: Bool = true,
        shadowOpacity: CGFloat = 0.18,
        shadowRadius: CGFloat = 14.0,
        shadowOffset: CGSize = CGSize(width: 0, height: 6),
        isInteractive: Bool = false,
        respectsAccessibilitySettings: Bool = true
    ) {
        self.blurRadius = blurRadius
        self.refractionIndex = refractionIndex
        self.refractionStrength = refractionStrength
        self.bevelWidth = bevelWidth
        self.interiorMagnification = interiorMagnification
        self.chromaticDispersion = chromaticDispersion
        self.specularIntensity = specularIntensity
        self.fresnelIntensity = fresnelIntensity
        self.vibrancySaturation = vibrancySaturation
        self.tintColor = tintColor
        self.tintOpacity = tintOpacity
        self.adaptiveLuminance = adaptiveLuminance
        self.motionResponsiveLight = motionResponsiveLight
        self.shadowOpacity = shadowOpacity
        self.shadowRadius = shadowRadius
        self.shadowOffset = shadowOffset
        self.isInteractive = isInteractive
        self.respectsAccessibilitySettings = respectsAccessibilitySettings
    }

    public static func == (lhs: LiquidGlassConfiguration, rhs: LiquidGlassConfiguration) -> Bool {
        lhs.blurRadius == rhs.blurRadius &&
        lhs.refractionIndex == rhs.refractionIndex &&
        lhs.refractionStrength == rhs.refractionStrength &&
        lhs.bevelWidth == rhs.bevelWidth &&
        lhs.interiorMagnification == rhs.interiorMagnification &&
        lhs.chromaticDispersion == rhs.chromaticDispersion &&
        lhs.specularIntensity == rhs.specularIntensity &&
        lhs.fresnelIntensity == rhs.fresnelIntensity &&
        lhs.vibrancySaturation == rhs.vibrancySaturation &&
        colorsEqual(lhs.tintColor, rhs.tintColor) &&
        lhs.tintOpacity == rhs.tintOpacity &&
        lhs.adaptiveLuminance == rhs.adaptiveLuminance &&
        lhs.motionResponsiveLight == rhs.motionResponsiveLight &&
        lhs.shadowOpacity == rhs.shadowOpacity &&
        lhs.shadowRadius == rhs.shadowRadius &&
        lhs.shadowOffset == rhs.shadowOffset &&
        lhs.isInteractive == rhs.isInteractive &&
        lhs.respectsAccessibilitySettings == rhs.respectsAccessibilitySettings
    }

    private static func colorsEqual(_ a: UIColor?, _ b: UIColor?) -> Bool {
        switch (a, b) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
            var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
            lhs.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
            rhs.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
            return abs(r1 - r2) < 0.001 && abs(g1 - g2) < 0.001 && abs(b1 - b2) < 0.001 && abs(a1 - a2) < 0.001
        default:
            return false
        }
    }
}

/// High-level Liquid Glass material presets matching Apple's iOS 26 Liquid Glass system.
public enum LiquidGlassStyle: Equatable, Sendable {
    /// Balanced optical frosting with crisp rim refraction and adaptive contrast.
    case regular
    /// Crystal-clear high-refraction lens for overlays, media controls, and active sliders.
    case clear
    /// Richer diffusion for dense text legibility over busy backgrounds.
    case prominent
    /// Optical absorption tinted glass preserving background refraction and specular glint.
    case tinted(UIColor, intensity: CGFloat = 0.28)
    /// Fully customized physical and optical configuration.
    case custom(LiquidGlassConfiguration)

    /// Resolves the preset into concrete optical parameters.
    public var resolvedConfiguration: LiquidGlassConfiguration {
        switch self {
        case .regular:
            return LiquidGlassConfiguration(
                blurRadius: 8.5,
                refractionIndex: 1.50,
                refractionStrength: 1.0,
                bevelWidth: 18.0,
                interiorMagnification: 0.025,
                chromaticDispersion: 0.45,
                specularIntensity: 1.0,
                fresnelIntensity: 0.75,
                vibrancySaturation: 1.24
            )
        case .clear:
            return LiquidGlassConfiguration(
                blurRadius: 2.0,
                refractionIndex: 1.52,
                refractionStrength: 1.15,
                bevelWidth: 20.0,
                interiorMagnification: 0.032,
                chromaticDispersion: 0.60,
                specularIntensity: 1.10,
                fresnelIntensity: 0.80,
                vibrancySaturation: 1.12
            )
        case .prominent:
            return LiquidGlassConfiguration(
                blurRadius: 14.0,
                refractionIndex: 1.48,
                refractionStrength: 0.90,
                bevelWidth: 16.0,
                interiorMagnification: 0.020,
                chromaticDispersion: 0.35,
                specularIntensity: 1.0,
                fresnelIntensity: 0.85,
                vibrancySaturation: 1.28
            )
        case let .tinted(color, intensity):
            let clampedIntensity = max(0.0, min(1.0, intensity))
            return LiquidGlassConfiguration(
                blurRadius: 9.0,
                refractionIndex: 1.50,
                refractionStrength: 1.0,
                bevelWidth: 18.0,
                interiorMagnification: 0.025,
                chromaticDispersion: 0.42,
                specularIntensity: 1.0,
                fresnelIntensity: 0.78,
                vibrancySaturation: 1.18,
                tintColor: color,
                tintOpacity: clampedIntensity
            )
        case let .custom(config):
            return config
        }
    }
}
