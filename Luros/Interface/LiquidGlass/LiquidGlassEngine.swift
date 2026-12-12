import Metal
import QuartzCore
import UIKit

/// Shared Metal device, command queue, and compiled Liquid Glass render pipelines.
@MainActor
final class LiquidGlassEngine {
    static let shared: LiquidGlassEngine? = LiquidGlassEngine()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    let downsamplePipeline: MTLRenderPipelineState
    let upsamplePipeline: MTLRenderPipelineState
    let liquidGlassPipeline: MTLRenderPipelineState
    let variableBlurPipeline: MTLRenderPipelineState

    private init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue() else {
            return nil
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: LiquidGlassShaders.source, options: nil)
        } catch {
            NSLog("[LiquidGlass] Failed to compile Metal shaders: %@", String(describing: error))
            return nil
        }

        guard let vertexFn = library.makeFunction(name: "lg_fullscreen_vertex"),
              let downsampleFn = library.makeFunction(name: "lg_kawase_downsample"),
              let upsampleFn = library.makeFunction(name: "lg_kawase_upsample"),
              let glassFn = library.makeFunction(name: "lg_liquid_glass_fragment"),
              let variableBlurFn = library.makeFunction(name: "lg_variable_blur_fragment") else {
            NSLog("[LiquidGlass] Missing shader entry point(s)")
            return nil
        }

        do {
            let blurDesc = MTLRenderPipelineDescriptor()
            blurDesc.vertexFunction = vertexFn
            blurDesc.fragmentFunction = downsampleFn
            blurDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.downsamplePipeline = try device.makeRenderPipelineState(descriptor: blurDesc)

            blurDesc.fragmentFunction = upsampleFn
            self.upsamplePipeline = try device.makeRenderPipelineState(descriptor: blurDesc)

            let glassDesc = MTLRenderPipelineDescriptor()
            glassDesc.vertexFunction = vertexFn
            glassDesc.fragmentFunction = glassFn
            glassDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.liquidGlassPipeline = try device.makeRenderPipelineState(descriptor: glassDesc)

            let varBlurDesc = MTLRenderPipelineDescriptor()
            varBlurDesc.vertexFunction = vertexFn
            varBlurDesc.fragmentFunction = variableBlurFn
            varBlurDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.variableBlurPipeline = try device.makeRenderPipelineState(descriptor: varBlurDesc)
        } catch {
            NSLog("[LiquidGlass] Failed to create render pipeline states: %@", String(describing: error))
            return nil
        }

        self.device = device
        self.commandQueue = commandQueue
    }

    /// Generates a shared 3-tier Dual Kawase blur pyramid (light / medium / heavy)
    /// into `entry` once per backdrop capture.
    func encodeSharedBlurPyramid(
        sharpTexture: MTLTexture,
        entry: LiquidGlassBackdropCache.BackdropEntry,
        commandBuffer: MTLCommandBuffer
    ) {
        let w = sharpTexture.width
        let h = sharpTexture.height
        ensureSharedPyramid(for: entry, width: w, height: h)

        guard let light = entry.blurLight,
              let ds2 = entry.ds2,
              let medium = entry.blurMedium,
              let ds3 = entry.ds3,
              let heavy = entry.blurHeavy else {
            return
        }

        // 1. Sharp -> Light (1/2 res, ~3.5 pt soft frost)
        encodeKawasePass(
            pipeline: downsamplePipeline,
            input: sharpTexture,
            output: light,
            offset: 0.75,
            commandBuffer: commandBuffer
        )
        // 2. Light -> ds2 (1/4 res) -> Medium (1/2 res, ~9.5 pt regular frost)
        encodeKawasePass(
            pipeline: downsamplePipeline,
            input: light,
            output: ds2,
            offset: 1.0,
            commandBuffer: commandBuffer
        )
        encodeKawasePass(
            pipeline: upsamplePipeline,
            input: ds2,
            output: medium,
            offset: 0.95,
            commandBuffer: commandBuffer
        )
        // 3. ds2 -> ds3 (1/8 res) -> Heavy (1/4 res, ~20 pt prominent frost)
        encodeKawasePass(
            pipeline: downsamplePipeline,
            input: ds2,
            output: ds3,
            offset: 1.2,
            commandBuffer: commandBuffer
        )
        encodeKawasePass(
            pipeline: upsamplePipeline,
            input: ds3,
            output: heavy,
            offset: 1.25,
            commandBuffer: commandBuffer
        )
    }

    /// Encodes a Liquid Glass render pass into `metalLayer`'s next drawable
    /// using the caller's batched `commandBuffer` and optional tight `scissorRect`.
    func encodeLiquidGlass(
        into metalLayer: CAMetalLayer,
        sharpBackdrop: MTLTexture,
        blurA: MTLTexture,
        blurB: MTLTexture,
        uniforms: inout LiquidGlassUniforms,
        scissorRect: MTLScissorRect? = nil,
        commandBuffer: MTLCommandBuffer
    ) {
        guard metalLayer.drawableSize.width >= 2,
              metalLayer.drawableSize.height >= 2,
              let drawable = metalLayer.nextDrawable() else {
            return
        }

        let texW = drawable.texture.width
        let texH = drawable.texture.height
        let clampedScissor: MTLScissorRect?
        if let sr = scissorRect {
            let x0 = min(sr.x, texW)
            let y0 = min(sr.y, texH)
            let w = min(sr.width, texW - x0)
            let h = min(sr.height, texH - y0)
            guard w > 0, h > 0 else { return }
            clampedScissor = MTLScissorRect(x: x0, y: y0, width: w, height: h)
        } else {
            clampedScissor = nil
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            if let clampedScissor {
                encoder.setScissorRect(clampedScissor)
            }
            encoder.setRenderPipelineState(liquidGlassPipeline)
            encoder.setFragmentTexture(sharpBackdrop, index: 0)
            encoder.setFragmentTexture(blurA, index: 1)
            encoder.setFragmentTexture(blurB, index: 2)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<LiquidGlassUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }

        commandBuffer.present(drawable)
    }

    /// Encodes a progressive vertical variable blur pass into `metalLayer`'s next drawable.
    func encodeVariableBlur(
        into metalLayer: CAMetalLayer,
        blurLight: MTLTexture,
        blurMedium: MTLTexture,
        blurHeavy: MTLTexture,
        uniforms: inout VariableBlurUniforms,
        commandBuffer: MTLCommandBuffer
    ) {
        guard metalLayer.drawableSize.width >= 2,
              metalLayer.drawableSize.height >= 2,
              let drawable = metalLayer.nextDrawable() else {
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store

        if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.setRenderPipelineState(variableBlurPipeline)
            encoder.setFragmentTexture(blurLight, index: 0)
            encoder.setFragmentTexture(blurMedium, index: 1)
            encoder.setFragmentTexture(blurHeavy, index: 2)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VariableBlurUniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }

        commandBuffer.present(drawable)
    }

    private func ensureSharedPyramid(
        for entry: LiquidGlassBackdropCache.BackdropEntry,
        width: Int,
        height: Int
    ) {
        if entry.pyramidWidth == width,
           entry.pyramidHeight == height,
           entry.blurLight != nil {
            return
        }

        entry.pyramidWidth = width
        entry.pyramidHeight = height

        let w2 = max(8, width / 2)
        let h2 = max(8, height / 2)
        let w4 = max(8, w2 / 2)
        let h4 = max(8, h2 / 2)
        let w8 = max(8, w4 / 2)
        let h8 = max(8, h4 / 2)

        entry.blurLight = makePrivateTexture(width: w2, height: h2)
        entry.ds2 = makePrivateTexture(width: w4, height: h4)
        entry.blurMedium = makePrivateTexture(width: w2, height: h2)
        entry.ds3 = makePrivateTexture(width: w8, height: h8)
        entry.blurHeavy = makePrivateTexture(width: w4, height: h4)
    }

    private func makePrivateTexture(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .private
        return device.makeTexture(descriptor: desc)
    }

    private func encodeKawasePass(
        pipeline: MTLRenderPipelineState,
        input: MTLTexture,
        output: MTLTexture,
        offset: Float,
        commandBuffer: MTLCommandBuffer
    ) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(input, index: 0)
        var uniforms = BlurUniforms(
            texelSize: SIMD2<Float>(1.0 / Float(max(input.width, 1)), 1.0 / Float(max(input.height, 1))),
            offset: offset
        )
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<BlurUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
    }
}
