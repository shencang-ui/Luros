import Foundation
import simd

/// Uniform buffer passed to Dual Kawase downsample and upsample passes.
/// Byte layout must match `BlurUniforms` in `LiquidGlassShaders.swift` (16 bytes).
struct BlurUniforms {
    var texelSize: SIMD2<Float>
    var offset: Float
    var padding: Float

    init(texelSize: SIMD2<Float>, offset: Float) {
        self.texelSize = texelSize
        self.offset = offset
        self.padding = 0
    }
}

/// GPU representation of a single glass element for SDF & metaball evaluation.
/// Byte layout must match `GlassShapeGPU` in `LiquidGlassShaders.swift` (32 bytes, 16-byte aligned).
struct GlassShapeGPU {
    /// `xy` = center in canvas-centered points; `zw` = halfWidth, halfHeight in points.
    var centerAndHalfSize: SIMD4<Float>
    /// `x` = cornerRadius, `y` = cornerExponent (2.0 Euclidean, ~2.35 continuous squircle),
    /// `z` = pressScale, `w` = enabled (1.0 or 0.0).
    var cornerAndStyle: SIMD4<Float>

    init(
        center: SIMD2<Float> = .zero,
        halfSize: SIMD2<Float> = .zero,
        cornerRadius: Float = 0,
        cornerExponent: Float = 2.0,
        pressScale: Float = 1.0,
        enabled: Float = 0.0
    ) {
        self.centerAndHalfSize = SIMD4<Float>(center.x, center.y, halfSize.x, halfSize.y)
        self.cornerAndStyle = SIMD4<Float>(cornerRadius, cornerExponent, pressScale, enabled)
    }
}

/// Maximum number of merged glass shapes supported in a single Metal pass.
let kLiquidGlassMaxShapes = 16

/// Uniform buffer passed to `lg_liquid_glass_fragment`.
/// Uses strictly `SIMD2<Float>` and `SIMD4<Float>` (never `SIMD3<Float>`) to guarantee
/// identical C-struct packing between Swift and Metal Shading Language.
struct LiquidGlassUniforms {
    /// Drawable canvas dimensions in points.
    var canvasSize: SIMD2<Float>
    /// Total dimensions in points of the shared captured backdrop texture.
    var captureSize: SIMD2<Float>
    /// `xy` = canvas center inside the shared capture rect (points); `zw` = canvas-to-source scale.
    var captureMapping: SIMD4<Float>
    /// `x` = ior, `y` = refractionStrength, `z` = bevelWidth, `w` = interiorMagnification.
    var optics0: SIMD4<Float>
    /// `x` = chromaticDispersion, `y` = blurMix (0..1 between blurA and blurB), `z` = vibrancySaturation, `w` = edgeClarity.
    var optics1: SIMD4<Float>
    /// `x` = lightDir.x, `y` = lightDir.y, `z` = specularIntensity, `w` = fresnelIntensity.
    var lighting0: SIMD4<Float>
    /// `x` = shadowOpacity, `y` = shadowRadius, `z` = shadowOffsetX, `w` = shadowOffsetY.
    var shadowAndMerge: SIMD4<Float>
    /// `rgb` = sRGB tint components, `a` = tintOpacity.
    var tintColor: SIMD4<Float>
    /// `xy` = touch position in canvas-centered points, `z` = touchIntensity (0..1), `w` = adaptiveLuminanceFlag.
    var touchState: SIMD4<Float>
    /// `x` = shapeCount, `y` = mergeSmoothingK (points), `z` = time, `w` = darkModeHint (0 or 1).
    var metaInfo: SIMD4<Float>
    /// Fixed 16-element array of `GlassShapeGPU` (16 * 32 = 512 bytes).
    var shapes: (
        GlassShapeGPU, GlassShapeGPU, GlassShapeGPU, GlassShapeGPU,
        GlassShapeGPU, GlassShapeGPU, GlassShapeGPU, GlassShapeGPU,
        GlassShapeGPU, GlassShapeGPU, GlassShapeGPU, GlassShapeGPU,
        GlassShapeGPU, GlassShapeGPU, GlassShapeGPU, GlassShapeGPU
    )

    init() {
        self.canvasSize = .zero
        self.captureSize = .zero
        self.captureMapping = SIMD4<Float>(0, 0, 1, 1)
        self.optics0 = SIMD4<Float>(1.50, 1.0, 18.0, 0.025)
        self.optics1 = SIMD4<Float>(0.45, 0.65, 1.24, 0.28)
        self.lighting0 = SIMD4<Float>(-0.62, -0.78, 1.0, 0.75)
        self.shadowAndMerge = SIMD4<Float>(0.18, 14.0, 0.0, 6.0)
        self.tintColor = .zero
        self.touchState = SIMD4<Float>(0, 0, 0, 1)
        self.metaInfo = SIMD4<Float>(0, 0, 0, 0)
        let empty = GlassShapeGPU()
        self.shapes = (
            empty, empty, empty, empty,
            empty, empty, empty, empty,
            empty, empty, empty, empty,
            empty, empty, empty, empty
        )
    }

    mutating func setShape(_ shape: GlassShapeGPU, at index: Int) {
        guard index >= 0 && index < kLiquidGlassMaxShapes else { return }
        withUnsafeMutablePointer(to: &shapes) { tuplePtr in
            tuplePtr.withMemoryRebound(to: GlassShapeGPU.self, capacity: kLiquidGlassMaxShapes) { base in
                base[index] = shape
            }
        }
    }
}

/// Uniform buffer passed to `lg_variable_blur_fragment` (48 bytes matching MSL).
struct VariableBlurUniforms {
    /// `xy` = origin UV inside shared backdrop texture, `zw` = UV size of the top blur strip.
    var uvRect: SIMD4<Float>
    /// `rgb` = sRGB tint color, `a` = max tint weight (0.0...1.0).
    var tintColor: SIMD4<Float>
    /// `x` = normalized y where alpha feather begins (0...1), `y` = darkModeHint (0 or 1), `z` = imageMode (0 or 1), `w` = reserved.
    var params: SIMD4<Float>
}
