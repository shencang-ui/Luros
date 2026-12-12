import Foundation

/// Embedded Metal Shading Language (MSL) source for the Liquid Glass optical pipeline.
/// Compiled at runtime via `MTLDevice.makeLibrary(source:options:)` so no offline `metal`
/// compiler tool is required.
enum LiquidGlassShaders {
    static let source: String = #"""
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct BlurUniforms {
    float2 texelSize;
    float offset;
    float padding;
};

struct GlassShapeGPU {
    float4 centerAndHalfSize;
    float4 cornerAndStyle;
};

constant int kMaxShapes = 16;

struct LiquidGlassUniforms {
    float2 canvasSize;
    float2 captureSize;
    float4 captureMapping; // xy: canvasCenterInCapture, zw: canvasToSourceScale
    float4 optics0;        // x: ior, y: refractionStrength, z: bevelWidth, w: interiorMagnification
    float4 optics1;        // x: chromaticDispersion, y: blurMix, z: vibrancySaturation, w: edgeClarity
    float4 lighting0;      // x: lightDir.x, y: lightDir.y, z: specularIntensity, w: fresnelIntensity
    float4 shadowAndMerge; // x: shadowOpacity, y: shadowRadius, z: shadowOffsetX, w: shadowOffsetY
    float4 tintColor;      // rgb: tint sRGB, a: tintOpacity
    float4 touchState;     // xy: touchPos (centered pts), z: touchIntensity, w: adaptiveLuminanceFlag
    float4 metaInfo;       // x: shapeCount, y: mergeSmoothingK, z: time, w: darkModeHint
    GlassShapeGPU shapes[kMaxShapes];
};

struct VariableBlurUniforms {
    float4 uvRect;    // xy: originUV, zw: sizeUV
    float4 tintColor; // rgb: tint sRGB, a: tintOpacity
    float4 params;    // x: solidStop, y: darkModeHint, z: imageMode, w: reserved
};

// MARK: - Fullscreen Triangle Vertex Shader

vertex VertexOut lg_fullscreen_vertex(uint vid [[vertex_id]]) {
    float2 pos = float2(float((vid << 1) & 2), float(vid & 2));
    VertexOut out;
    out.position = float4(pos * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);
    out.uv = pos;
    return out;
}

// MARK: - Dual Kawase Blur Shaders

fragment float4 lg_kawase_downsample(
    VertexOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 halfPixel = u.texelSize * (0.5 + u.offset);

    float4 sum = srcTex.sample(s, in.uv) * 4.0;
    sum += srcTex.sample(s, in.uv - halfPixel);
    sum += srcTex.sample(s, in.uv + halfPixel);
    sum += srcTex.sample(s, in.uv + float2(halfPixel.x, -halfPixel.y));
    sum += srcTex.sample(s, in.uv - float2(halfPixel.x, -halfPixel.y));
    return sum * 0.125;
}

fragment float4 lg_kawase_upsample(
    VertexOut in [[stage_in]],
    texture2d<float> srcTex [[texture(0)]],
    constant BlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    float2 hp = u.texelSize * (0.5 + u.offset);

    float4 sum = float4(0.0);
    sum += srcTex.sample(s, in.uv + float2(-hp.x * 2.0, 0.0));
    sum += srcTex.sample(s, in.uv + float2(-hp.x, hp.y)) * 2.0;
    sum += srcTex.sample(s, in.uv + float2(0.0, hp.y * 2.0));
    sum += srcTex.sample(s, in.uv + float2(hp.x, hp.y)) * 2.0;
    sum += srcTex.sample(s, in.uv + float2(hp.x * 2.0, 0.0));
    sum += srcTex.sample(s, in.uv + float2(hp.x, -hp.y)) * 2.0;
    sum += srcTex.sample(s, in.uv + float2(0.0, -hp.y * 2.0));
    sum += srcTex.sample(s, in.uv + float2(-hp.x, -hp.y)) * 2.0;
    return sum * (1.0 / 12.0);
}

// MARK: - SDF Primitives & Liquid Metaball Blending

inline float sdContinuousRoundedBox(float2 p, float2 halfSize, float radius, float exponent) {
    float minHalf = min(halfSize.x, halfSize.y);
    float r = clamp(radius, 0.0, max(minHalf, 0.0));
    float2 q = abs(p) - (halfSize - float2(r));
    float2 outside = max(q, float2(0.0));

    float distOutside;
    if (exponent <= 2.02 || r <= 0.5) {
        distOutside = length(outside);
    } else {
        float2 normOut = outside / max(r, 1e-4);
        float pNorm = pow(pow(normOut.x, exponent) + pow(normOut.y, exponent), 1.0 / exponent);
        distOutside = pNorm * r;
    }

    float distInside = min(max(q.x, q.y), 0.0);
    return distOutside + distInside - r;
}

inline float sminCubic(float a, float b, float k) {
    if (k <= 0.001) {
        return min(a, b);
    }
    float h = max(k - abs(a - b), 0.0) / k;
    return min(a, b) - h * h * h * k * (1.0 / 6.0);
}

inline float sceneSDF(float2 p, constant LiquidGlassUniforms &u, thread float &outMinDim) {
    int count = clamp(int(u.metaInfo.x + 0.5), 0, kMaxShapes);
    if (count == 0) {
        outMinDim = 1.0;
        return 1e5;
    }

    float k = max(u.metaInfo.y, 0.0);
    float d = 1e5;
    float minDimAccum = 1e5;

    for (int i = 0; i < count; ++i) {
        GlassShapeGPU sh = u.shapes[i];
        if (sh.cornerAndStyle.w < 0.5) {
            continue;
        }
        float scale = max(sh.cornerAndStyle.z, 0.25);
        float2 center = sh.centerAndHalfSize.xy;
        float2 halfSize = sh.centerAndHalfSize.zw * scale;
        float cornerR = sh.cornerAndStyle.x * scale;
        float exponent = sh.cornerAndStyle.y;

        float shapeDist = sdContinuousRoundedBox(p - center, halfSize, cornerR, exponent);
        minDimAccum = min(minDimAccum, min(halfSize.x, halfSize.y));

        if (d > 1e4) {
            d = shapeDist;
        } else {
            d = sminCubic(d, shapeDist, k);
        }
    }

    outMinDim = max(minDimAccum, 1.0);
    return d;
}

inline float2 sceneGrad(float2 p, constant LiquidGlassUniforms &u) {
    const float eps = 0.75;
    float unusedDim = 1.0;
    float dx = sceneSDF(p + float2(eps, 0.0), u, unusedDim) - sceneSDF(p - float2(eps, 0.0), u, unusedDim);
    float dy = sceneSDF(p + float2(0.0, eps), u, unusedDim) - sceneSDF(p - float2(0.0, eps), u, unusedDim);
    float2 g = float2(dx, dy);
    float len = length(g);
    return (len > 1e-5) ? (g / len) : float2(0.0, -1.0);
}

inline half3 sampleBackdropMix(
    texture2d<half> sharpTex,
    texture2d<half> blurTexA,
    texture2d<half> blurTexB,
    float2 uv,
    half blurMix,
    half edgeSharpFactor,
    sampler s
) {
    float2 clampedUV = clamp(uv, float2(0.002), float2(0.998));
    half3 frosted;
    if (blurMix <= half(0.001)) {
        frosted = blurTexA.sample(s, clampedUV).rgb;
    } else if (blurMix >= half(0.999)) {
        frosted = blurTexB.sample(s, clampedUV).rgb;
    } else {
        half3 frostedA = blurTexA.sample(s, clampedUV).rgb;
        half3 frostedB = blurTexB.sample(s, clampedUV).rgb;
        frosted = mix(frostedA, frostedB, blurMix);
    }
    if (edgeSharpFactor > half(0.001)) {
        half3 sharp = sharpTex.sample(s, clampedUV).rgb;
        return mix(frosted, sharp, edgeSharpFactor);
    }
    return frosted;
}

// MARK: - Liquid Glass Optical Fragment Shader

fragment half4 lg_liquid_glass_fragment(
    VertexOut in [[stage_in]],
    texture2d<half> sharpBackdrop [[texture(0)]],
    texture2d<half> blurBackdropA [[texture(1)]],
    texture2d<half> blurBackdropB [[texture(2)]],
    constant LiquidGlassUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    int shapeCount = int(u.metaInfo.x + 0.5);
    if (shapeCount <= 0) {
        return half4(0.0h);
    }

    // Coordinates in canvas-centered points (+x right, +y down).
    float2 pLocal = (in.uv - 0.5) * u.canvasSize;

    float minHalfDim = 1.0;
    float d = sceneSDF(pLocal, u, minHalfDim);

    float shadowOpacity = u.shadowAndMerge.x;
    float shadowRadius = max(u.shadowAndMerge.y, 1.0);
    float2 shadowOffset = u.shadowAndMerge.zw;

    // Early out far outside both glass silhouette and ambient shadow.
    float maxShadowReach = shadowRadius * 2.6 + length(shadowOffset) + 2.0;
    if (d > maxShadowReach) {
        return half4(0.0h);
    }

    // Anti-aliased glass silhouette coverage.
    float glassAlpha = 1.0 - smoothstep(-0.75, 0.75, d);

    // Outer soft ambient shadow (skip SDF evaluation when fully occluded inside glass).
    float shadowAlpha = 0.0;
    if (shadowOpacity > 0.001 && glassAlpha < 0.999) {
        float unusedDim = 1.0;
        float dShadow = sceneSDF(pLocal - shadowOffset, u, unusedDim);
        float sDist = max(dShadow + 1.0, 0.0);
        shadowAlpha = exp(-pow(sDist / shadowRadius, 1.55)) * shadowOpacity;
    }

    if (glassAlpha <= 0.001) {
        return half4(0.0h, 0.0h, 0.0h, half(shadowAlpha));
    }

    // Unpack optical parameters.
    float ior = max(u.optics0.x, 1.01);
    float refractionStrength = max(u.optics0.y, 0.0);
    float bevelWidth = max(u.optics0.z, 2.0);
    float interiorMag = u.optics0.w;

    float dispersion = max(u.optics1.x, 0.0);
    float baseBlurMix = clamp(u.optics1.y, 0.0, 1.0);
    half vibrancy = half(u.optics1.z);
    float edgeClarity = clamp(u.optics1.w, 0.0, 1.0);

    float2 lightDir = normalize(u.lighting0.xy + float2(1e-5));
    float specularIntensity = max(u.lighting0.z, 0.0);
    float fresnelIntensity = max(u.lighting0.w, 0.0);

    float effectiveBevel = clamp(bevelWidth, 2.0, minHalfDim * 0.96);
    float distInside = max(-d, 0.0);
    float uBevel = clamp(distInside / effectiveBevel, 0.0, 1.0);
    float2 safeCaptureSize = max(u.captureSize, float2(1.0));
    bool isBevelBand = (distInside < effectiveBevel * 1.12);

    half3 glassRGB;
    float rimMask = 0.0;
    float totalSpecular = 0.0;

    if (isBevelBand) {
        float2 grad = sceneGrad(pLocal, u);

        // Physical G2-continuous superellipse dome meniscus along the bevel.
        float invU = 1.0 - uBevel;
        float domeBase = max(1.0 - invU * invU * invU, 1e-4);
        float h = pow(domeBase, 1.0 / 3.0);
        float rawSlope = (invU * invU) / max(pow(domeBase, 2.0 / 3.0), 0.09);
        float slope = min(rawSlope, 3.8);

        float radialSlope = slope * 0.56 * refractionStrength;
        float3 N = normalize(float3(grad * radialSlope, 1.0));
        float3 V = float3(0.0, 0.0, 1.0);
        float3 I = float3(0.0, 0.0, -1.0);

        half edgeSharpFactor = half(edgeClarity * (1.0 - smoothstep(0.0, 0.65, uBevel)));
        half blurMixH = half(baseBlurMix);
        float2 interiorSamplePts = pLocal * (1.0 - interiorMag * uBevel);

        // 5-tap spectral chromatic dispersion only on curved slopes where dispersion is visible.
        float dispScale = dispersion * (1.0 - uBevel) * 0.145 * refractionStrength;
        if (dispScale > 0.002 && radialSlope > 0.015) {
            const float waveOffsets[5] = { -1.0, -0.5, 0.0, 0.5, 1.0 };
            half3 c[5];

            for (int i = 0; i < 5; ++i) {
                float iorW = max(1.01, ior + waveOffsets[i] * dispScale);
                float3 R = refract(I, N, 1.0 / iorW);
                float opticalDepth = (effectiveBevel * 0.62 + effectiveBevel * 0.92 * h) * refractionStrength;
                float2 refractOffset = (R.xy / max(abs(R.z), 0.28)) * opticalDepth;
                float2 samplePts = interiorSamplePts + refractOffset;
                float2 sampleInCapture = u.captureMapping.xy + samplePts * u.captureMapping.zw;
                float2 bgUV = sampleInCapture / safeCaptureSize;
                c[i] = sampleBackdropMix(sharpBackdrop, blurBackdropA, blurBackdropB, bgUV, blurMixH, edgeSharpFactor, s);
            }

            glassRGB.r = half(0.5) * (c[0].r + c[1].r);
            glassRGB.g = half(0.25) * c[1].g + half(0.5) * c[2].g + half(0.25) * c[3].g;
            glassRGB.b = half(0.5) * (c[3].b + c[4].b);
        } else {
            float3 R = refract(I, N, 1.0 / ior);
            float opticalDepth = (effectiveBevel * 0.62 + effectiveBevel * 0.92 * h) * refractionStrength;
            float2 refractOffset = (R.xy / max(abs(R.z), 0.28)) * opticalDepth;
            float2 samplePts = interiorSamplePts + refractOffset;
            float2 sampleInCapture = u.captureMapping.xy + samplePts * u.captureMapping.zw;
            float2 bgUV = sampleInCapture / safeCaptureSize;
            glassRGB = sampleBackdropMix(sharpBackdrop, blurBackdropA, blurBackdropB, bgUV, blurMixH, edgeSharpFactor, s);
        }

        // Dual-lobe directional specular rim + Fresnel reflectance (smoothly fades to 0 by uBevel=1.0).
        float ndotv = clamp(dot(N, V), 0.0, 1.0);
        float fresnel = pow(1.0 - ndotv, 2.35) * fresnelIntensity;

        float3 L1 = normalize(float3(lightDir.x, lightDir.y, 0.55));
        float3 L2 = normalize(float3(-lightDir.x, -lightDir.y, 0.65));
        float3 H1 = normalize(L1 + V);
        float3 H2 = normalize(L2 + V);

        float spec1 = pow(max(dot(N, H1), 0.0), 26.0);
        float spec2 = pow(max(dot(N, H2), 0.0), 34.0) * 0.55;

        rimMask = exp(-distInside / max(effectiveBevel * 0.32, 2.5));
        float hairline = 1.0 - smoothstep(0.0, 2.2, distInside);
        float bevelFade = 1.0 - smoothstep(0.78, 1.0, uBevel);

        float dirPrimary = pow(max(dot(grad, lightDir), 0.0), 1.65);
        float dirCounter = pow(max(dot(grad, -lightDir), 0.0), 2.30) * 0.52;

        float rimHighlight = (dirPrimary + dirCounter) * (rimMask * 0.34 + hairline * 0.58);
        float bevelSheen = (spec1 + spec2) * (0.28 + 0.72 * rimMask) * bevelFade;
        float fresnelGlow = fresnel * (0.18 + 0.52 * rimMask);
        // Keep edge reflections visible without letting them overpower the refracted backdrop.
        totalSpecular = (rimHighlight + bevelSheen + fresnelGlow) * (specularIntensity * 0.60);
    } else {
        // Flat interior fast-path: skip sceneGrad (4x SDF), refract, dispersion, and rim pow math.
        float2 samplePts = pLocal * (1.0 - interiorMag);
        float2 bgUV = (u.captureMapping.xy + samplePts * u.captureMapping.zw) / safeCaptureSize;
        glassRGB = sampleBackdropMix(sharpBackdrop, blurBackdropA, blurBackdropB, bgUV, half(baseBlurMix), half(0.0), s);
    }

    // Apple-style backdrop vibrancy boost (half precision).
    half lum = dot(glassRGB, half3(0.2126h, 0.7152h, 0.0722h));
    glassRGB = clamp(mix(half3(lum), glassRGB, vibrancy), half3(0.0h), half3(1.2h));

    // Measure local backdrop luminance for adaptive veil & rim contrast.
    float2 centerUV = clamp((u.captureMapping.xy + pLocal * u.captureMapping.zw) / safeCaptureSize, float2(0.002), float2(0.998));
    half3 backdropLocal = blurBackdropB.sample(s, centerUV).rgb;
    half bgLum = dot(backdropLocal, half3(0.2126h, 0.7152h, 0.0722h));

    bool adaptiveOn = u.touchState.w > 0.5;
    if (adaptiveOn) {
        half darkLift = mix(half(0.11), half(0.02), smoothstep(half(0.15), half(0.75), bgLum));
        glassRGB = mix(glassRGB, half3(1.0h), darkLift);

        if (isBevelBand) {
            half brightMask = smoothstep(half(0.68), half(0.96), bgLum);
            half contourBand = half(1.0 - smoothstep(0.0, 3.5, distInside));
            glassRGB *= (half(1.0) - brightMask * contourBand * half(0.055));
        }
    } else {
        glassRGB = mix(glassRGB, half3(1.0h), half(0.05));
    }

    // Optical absorption tint (Beer-Lambert inspired).
    half tintAlpha = half(clamp(u.tintColor.a, 0.0, 1.0));
    if (tintAlpha > half(0.001)) {
        half3 tint = half3(u.tintColor.rgb);
        half3 tintedBody = glassRGB * (half(0.55) + half(0.45) * tint) + tint * half(0.36);
        glassRGB = mix(glassRGB, tintedBody, tintAlpha);
    }

    // Add specular rim highlight & crisp bright-mode micro-edge stroke.
    if (isBevelBand) {
        half specAtten = adaptiveOn ? mix(half(1.0), half(0.72), smoothstep(half(0.65), half(0.98), bgLum)) : half(1.0);
        if (adaptiveOn) {
            half outerCrisp = half(1.0 - smoothstep(0.0, 1.3, distInside));
            half brightEdgeShadow = smoothstep(half(0.76), half(0.98), bgLum) * outerCrisp * half(0.07);
            glassRGB = max(glassRGB - half3(brightEdgeShadow), half3(0.0h));
        }
        glassRGB += half3(half(totalSpecular) * specAtten);
    }

    // Interactive radial touch shimmer.
    float touchIntensity = clamp(u.touchState.z, 0.0, 1.0);
    if (touchIntensity > 0.001) {
        float2 touchPos = u.touchState.xy;
        float distTouch = length(pLocal - touchPos);
        float radius = max(minHalfDim * 1.45, 44.0);
        float radial = exp(-pow(distTouch / radius, 1.8));
        half rimBoost = half(radial) * (half(rimMask) * half(0.45) + half(0.14)) * half(touchIntensity);
        glassRGB += half3(rimBoost);
    }

    glassRGB = clamp(glassRGB, half3(0.0h), half3(1.0h));

    // Premultiplied Porter-Duff source-over compositing: glass over ambient shadow.
    half gA = half(glassAlpha);
    half sA = half(shadowAlpha);
    return half4(glassRGB * gA, gA + sA * (half(1.0) - gA));
}

// MARK: - Progressive Variable Blur Shader

fragment half4 lg_variable_blur_fragment(
    VertexOut in [[stage_in]],
    texture2d<half> blurLight [[texture(0)]],
    texture2d<half> blurMedium [[texture(1)]],
    texture2d<half> blurHeavy [[texture(2)]],
    constant VariableBlurUniforms &u [[buffer(0)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);

    float y = clamp(in.uv.y, 0.0, 1.0);
    float2 bgUV = clamp(u.uvRect.xy + in.uv * u.uvRect.zw, float2(0.002), float2(0.998));

    // Top of the bar uses heavy blur, transitioning smoothly down through medium to light.
    float tier = 1.0 - smoothstep(0.32, 1.0, y);
    half3 rgb;
    if (tier >= 0.5) {
        half3 medium = blurMedium.sample(s, bgUV).rgb;
        half3 heavy = blurHeavy.sample(s, bgUV).rgb;
        rgb = mix(medium, heavy, half((tier - 0.5) * 2.0));
    } else {
        half3 light = blurLight.sample(s, bgUV).rgb;
        half3 medium = blurMedium.sample(s, bgUV).rgb;
        rgb = mix(light, medium, half(tier * 2.0));
    }

    float solidStop = clamp(u.params.x, 0.25, 0.96);
    float alpha = 1.0 - smoothstep(solidStop, 1.0, y);
    if (alpha <= 0.001) {
        return half4(0.0h);
    }

    // Subtle vibrancy lift keeps blurred hues crisp rather than muddy.
    half lum = dot(rgb, half3(0.2126h, 0.7152h, 0.0722h));
    rgb = clamp(mix(half3(lum), rgb, half(1.12)), half3(0.0h), half3(1.0h));

    if (u.tintColor.a > 0.001) {
        float tintFade = 1.0 - smoothstep(0.18, 0.96, y);
        half weight = half(clamp(u.tintColor.a, 0.0, 1.0) * tintFade);
        rgb = mix(rgb, half3(u.tintColor.rgb), weight);
    } else if (u.params.z > 0.5) {
        // Wallpaper mode: keep true photo hues with a clean top legibility veil.
        half isDark = u.params.y > 0.5 ? half(1.0) : half(0.0);
        half3 cleanVeil = mix(half3(1.0h), half3(0.0h), isDark);
        half veilWeight = half(0.18 * (1.0 - smoothstep(0.20, 0.96, y)));
        rgb = mix(rgb, cleanVeil, veilWeight);
    }

    half a = half(alpha);
    return half4(rgb * a, a);
}
"""#
}
