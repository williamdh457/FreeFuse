import Metal
import MetalFX

public enum UpscaleMode: String, Sendable, CaseIterable { case off, auto, on }
public enum AmbientMode: String, Sendable, CaseIterable {
    case off, subtle, balanced, vivid, extreme
    var intensity: Float {
        switch self { case .off: return 0; case .subtle: return 0.25; case .balanced: return 0.4; case .vivid: return 0.6; case .extreme: return 0.85 }
    }
}

/// MetalFX spatial upscaling ("AI 画质增强") and letterbox ambient glow, both fed by an intermediate render of the frame.
final class VideoEnhancer {
    let ctx = MetalContext.shared
    private var scaler: MTLFXSpatialScaler?
    private var scalerKey = ""
    private var srcTex: MTLTexture?
    private var dstTex: MTLTexture?
    private var ambientTex: MTLTexture?
    var overlayPipelineProvider: ((MTLPixelFormat) throws -> MTLRenderPipelineState)?
    static let supported = MTLFXSpatialScalerDescriptor.supportsDevice(MetalContext.shared.device)

    func shouldUpscale(_ mode: UpscaleMode, source: CGSize, target: CGSize) -> Bool {
        guard Self.supported else { return false }
        switch mode {
        case .off: return false
        case .on: return target.width > source.width * 1.05
        case .auto: return target.width > source.width * 1.3 && source.height <= 1440   // SD/HD on big screens
        }
    }

    private func texture(_ existing: MTLTexture?, w: Int, h: Int, format: MTLPixelFormat, usage: MTLTextureUsage, storage: MTLStorageMode = .private) -> MTLTexture {
        if let t = existing, t.width == w, t.height == h, t.pixelFormat == format { return t }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: w, height: h, mipmapped: false)
        d.usage = usage; d.storageMode = storage
        return ctx.device.makeTexture(descriptor: d)!
    }

    /// Renders the frame at source size, then MetalFX-upscales to the target size. Returns the upscaled texture.
    func upscale(_ frame: VideoFrame, renderer: VideoRenderer, cfg: OutputConfig, caps: DisplayCapabilities,
                 target: CGSize, cb: MTLCommandBuffer, keep: inout [Any]) -> MTLTexture? {
        let eff = renderer.effectiveDisplaySize(for: frame)
        let sw = Int(eff.width.rounded()), sh = Int(eff.height.rounded())
        let tw = Int(target.width.rounded()), th = Int(target.height.rounded())
        guard sw > 0, sh > 0, tw > 0, th > 0 else { return nil }
        srcTex = texture(srcTex, w: sw, h: sh, format: cfg.pixelFormat, usage: [.renderTarget, .shaderRead])
        dstTex = texture(dstTex, w: tw, h: th, format: cfg.pixelFormat, usage: [.renderTarget, .shaderRead, .shaderWrite])
        let key = "\(sw)x\(sh)>\(tw)x\(th)-\(cfg.pixelFormat.rawValue)"
        if key != scalerKey {
            let d = MTLFXSpatialScalerDescriptor()
            d.inputWidth = sw; d.inputHeight = sh; d.outputWidth = tw; d.outputHeight = th
            d.colorTextureFormat = cfg.pixelFormat; d.outputTextureFormat = cfg.pixelFormat
            d.colorProcessingMode = cfg.pixelFormat == .rgba16Float ? .hdr : .perceptual
            scaler = d.makeSpatialScaler(device: ctx.device)
            scalerKey = key
        }
        guard let scaler, let src = srcTex, let dst = dstTex else { return nil }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = src
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        let encResult = try? renderer.encodeStatus(frame, encoder: enc, target: cfg, display: caps, rect: SIMD4(-1, -1, 1, 1))
        enc.endEncoding()
        guard let encResult, encResult.didEncode else { return nil }
        keep += encResult.keep
        scaler.colorTexture = src
        scaler.outputTexture = dst
        scaler.inputContentWidth = sw; scaler.inputContentHeight = sh
        scaler.encode(commandBuffer: cb)
        return dst
    }

    /// Tiny render of the frame used, magnified and dimmed, as the ambient background.
    func ambientSource(_ frame: VideoFrame, renderer: VideoRenderer, cfg: OutputConfig, caps: DisplayCapabilities,
                       cb: MTLCommandBuffer, keep: inout [Any]) -> MTLTexture? {
        ambientTex = texture(ambientTex, w: 24, h: 14, format: cfg.pixelFormat, usage: [.renderTarget, .shaderRead])
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = ambientTex
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        guard let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        var ambientCfg = cfg
        ambientCfg.wantsEDR = false
        ambientCfg.edrMetadata = nil
        let encResult = try? renderer.encodeStatus(frame, encoder: enc, target: ambientCfg, display: DisplayCapabilities(headroom: 1, edrAllowed: false), rect: SIMD4(-1, -1, 1, 1), allowDynamicPeakUpdate: false)
        enc.endEncoding()
        guard let encResult, encResult.didEncode else { return nil }
        keep += encResult.keep
        return ambientTex
    }

    /// Draws `tex` into `rect` (NDC) with a gain, used for upscaled output and ambient background.
    @discardableResult
    func drawTexture(_ tex: MTLTexture, encoder: MTLRenderCommandEncoder, format: MTLPixelFormat, rect: SIMD4<Float>, gain: Float) -> Bool {
        guard format != .invalid else { return false }
        let pipe: MTLRenderPipelineState?
        if let provider = overlayPipelineProvider {
            pipe = try? provider(format)
        } else {
            pipe = try? ctx.overlayPipeline(format: format)
        }
        guard let pipe else { return false }
        encoder.setRenderPipelineState(pipe)
        var r = rect, g = gain
        encoder.setVertexBytes(&r, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.setFragmentTexture(tex, index: 0)
        encoder.setFragmentBytes(&g, length: 4, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        return true
    }
}
