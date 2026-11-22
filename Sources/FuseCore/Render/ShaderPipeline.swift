import Foundation
import Metal
import simd

/// Anime4K-style post-processing quality mode.
public enum AnimeEnhancementMode: String, Codable, Sendable, CaseIterable {
    case off
    case fast
    case hq

    public var title: String {
        switch self {
        case .off: return "关"
        case .fast: return "Anime4K 快速"
        case .hq: return "Anime4K 高画质"
        }
    }
}

/// User-configurable video post-processing settings.
public struct PostProcessSettings: Equatable, Sendable, Codable {
    public var animeMode: AnimeEnhancementMode = .off
    public var deband: Bool = false
    public var debandStrength: Float = 0.5
    public var sharpenCAS: Bool = false
    public var casStrength: Float = 0.4
    public var customShaderPath: String?

    public var isActive: Bool {
        animeMode != .off || deband || sharpenCAS || (customShaderPath?.isEmpty == false)
    }

    public init(
        animeMode: AnimeEnhancementMode = .off,
        deband: Bool = false,
        debandStrength: Float = 0.5,
        sharpenCAS: Bool = false,
        casStrength: Float = 0.4,
        customShaderPath: String? = nil
    ) {
        self.animeMode = animeMode
        self.deband = deband
        self.debandStrength = debandStrength
        self.sharpenCAS = sharpenCAS
        self.casStrength = casStrength
        self.customShaderPath = customShaderPath
    }

    enum CodingKeys: String, CodingKey {
        case animeMode
        case deband
        case debandStrength
        case sharpenCAS
        case casStrength
        case customShaderPath
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.animeMode = try c.decodeIfPresent(AnimeEnhancementMode.self, forKey: .animeMode) ?? .off
        self.deband = try c.decodeIfPresent(Bool.self, forKey: .deband) ?? false
        self.debandStrength = try c.decodeIfPresent(Float.self, forKey: .debandStrength) ?? 0.5
        self.sharpenCAS = try c.decodeIfPresent(Bool.self, forKey: .sharpenCAS) ?? false
        self.casStrength = try c.decodeIfPresent(Float.self, forKey: .casStrength) ?? 0.4
        self.customShaderPath = try c.decodeIfPresent(String.self, forKey: .customShaderPath)
    }
}

private struct PostUniforms {
    var strength: Float
    var passIndex: Float
    var reserved0: Float = 0
    var reserved1: Float = 0
}

/// Multi-pass Metal post-processing pipeline with ping-pong render targets and custom `.metal` hot-reload.
public final class ShaderPipeline: @unchecked Sendable {
    public private(set) var lastCustomShaderError: String?

    private let context: MetalContext
    private let sampler: MTLSamplerState?
    private let lock = NSLock()

    private var pingTex: MTLTexture?
    private var pongTex: MTLTexture?
    private var cachedWidth: Int = 0
    private var cachedHeight: Int = 0
    private var cachedFormat: MTLPixelFormat = .invalid

    private var cachedCustomPath: String?
    private var cachedCustomMTime: Date?
    private var cachedCustomFormat: MTLPixelFormat = .invalid
    private var cachedCustomPipeline: MTLRenderPipelineState?

    public init(context: MetalContext = .shared) {
        self.context = context
        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.sAddressMode = .clampToEdge
        desc.tAddressMode = .clampToEdge
        self.sampler = context.device.makeSamplerState(descriptor: desc)
    }

    /// Executes enabled post-processing passes in order and returns the resulting texture.
    public func process(
        sourceTexture: MTLTexture,
        targetFormat: MTLPixelFormat,
        settings: PostProcessSettings,
        commandBuffer cb: MTLCommandBuffer
    ) -> MTLTexture {
        let width = sourceTexture.width
        let height = sourceTexture.height
        guard width > 0, height > 0, settings.isActive else {
            if settings.customShaderPath?.isEmpty != false {
                lock.lock()
                lastCustomShaderError = nil
                lock.unlock()
            }
            return sourceTexture
        }

        var passes: [(pipeline: MTLRenderPipelineState, uniforms: PostUniforms)] = []

        if settings.deband,
           let p = try? context.postPipeline(fragment: "debandFragment", format: targetFormat) {
            passes.append((p, PostUniforms(strength: settings.debandStrength, passIndex: 0)))
        }

        switch settings.animeMode {
        case .off:
            break
        case .fast:
            if let p = try? context.postPipeline(fragment: "anime4kFastFragment", format: targetFormat) {
                passes.append((p, PostUniforms(strength: 0.65, passIndex: 0)))
            }
        case .hq:
            if let p1 = try? context.postPipeline(fragment: "anime4kFastFragment", format: targetFormat) {
                passes.append((p1, PostUniforms(strength: 0.75, passIndex: 0)))
            }
            if let p2 = try? context.postPipeline(fragment: "anime4kRefineFragment", format: targetFormat) {
                passes.append((p2, PostUniforms(strength: 0.70, passIndex: 1)))
            }
        }

        if settings.sharpenCAS,
           let p = try? context.postPipeline(fragment: "casFragment", format: targetFormat) {
            passes.append((p, PostUniforms(strength: settings.casStrength, passIndex: 0)))
        }

        if let path = settings.customShaderPath, !path.isEmpty {
            if let customPipeline = resolveCustomPipeline(path: path, format: targetFormat) {
                passes.append((customPipeline, PostUniforms(strength: 1.0, passIndex: 0)))
            }
        } else {
            clearCustomCache()
        }

        guard !passes.isEmpty else {
            return sourceTexture
        }

        ensurePingPongTextures(width: width, height: height, format: targetFormat)
        guard let ping = pingTex, let pong = pongTex else {
            return sourceTexture
        }

        var currentInput: MTLTexture = sourceTexture
        for (index, pass) in passes.enumerated() {
            let dst = (index % 2 == 0) ? ping : pong
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = dst
            rpd.colorAttachments[0].loadAction = .dontCare
            rpd.colorAttachments[0].storeAction = .store

            guard let enc = cb.makeRenderCommandEncoder(descriptor: rpd) else {
                return currentInput
            }
            enc.setViewport(MTLViewport(
                originX: 0, originY: 0,
                width: Double(width), height: Double(height),
                znear: 0, zfar: 1
            ))
            enc.setRenderPipelineState(pass.pipeline)
            var rect = SIMD4<Float>(-1, -1, 1, 1)
            enc.setVertexBytes(&rect, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
            enc.setFragmentTexture(currentInput, index: 0)
            if let sampler {
                enc.setFragmentSamplerState(sampler, index: 0)
            }
            var uniforms = pass.uniforms
            enc.setFragmentBytes(&uniforms, length: MemoryLayout<PostUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            currentInput = dst
        }

        return currentInput
    }

    /// Draws the processed texture into an existing render command encoder (e.g. drawable pass).
    public func renderToDrawable(
        texture: MTLTexture,
        encoder: MTLRenderCommandEncoder,
        format: MTLPixelFormat,
        rect: SIMD4<Float>
    ) {
        guard let pipeline = try? context.postPipeline(fragment: "postBlitFragment", format: format) else {
            return
        }
        encoder.setRenderPipelineState(pipeline)
        var r = rect
        encoder.setVertexBytes(&r, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        if let sampler {
            encoder.setFragmentSamplerState(sampler, index: 0)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    // MARK: - Private

    private func ensurePingPongTextures(width: Int, height: Int, format: MTLPixelFormat) {
        if cachedWidth == width, cachedHeight == height, cachedFormat == format,
           pingTex != nil, pongTex != nil {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        pingTex = context.device.makeTexture(descriptor: desc)
        pongTex = context.device.makeTexture(descriptor: desc)
        cachedWidth = width
        cachedHeight = height
        cachedFormat = format
    }

    private func clearCustomCache() {
        lock.lock()
        cachedCustomPath = nil
        cachedCustomMTime = nil
        cachedCustomFormat = .invalid
        cachedCustomPipeline = nil
        lastCustomShaderError = nil
        lock.unlock()
    }

    private func resolveCustomPipeline(path: String, format: MTLPixelFormat) -> MTLRenderPipelineState? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let mtime = attrs?[.modificationDate] as? Date

        lock.lock()
        if cachedCustomPath == path,
           cachedCustomMTime == mtime,
           cachedCustomFormat == format,
           let pipeline = cachedCustomPipeline {
            lock.unlock()
            return pipeline
        }
        lock.unlock()

        do {
            let source = try String(contentsOfFile: path, encoding: .utf8)
            let opts = MTLCompileOptions()
            opts.mathMode = .safe
            let lib = try context.device.makeLibrary(source: source, options: opts)
            let pipeline = try context.postPipeline(
                fragment: "customPostFragment",
                format: format,
                library: lib
            )
            lock.lock()
            cachedCustomPath = path
            cachedCustomMTime = mtime
            cachedCustomFormat = format
            cachedCustomPipeline = pipeline
            lastCustomShaderError = nil
            lock.unlock()
            return pipeline
        } catch {
            lock.lock()
            cachedCustomPath = path
            cachedCustomMTime = mtime
            cachedCustomFormat = format
            cachedCustomPipeline = nil
            lastCustomShaderError = error.localizedDescription
            lock.unlock()
            return nil
        }
    }
}
