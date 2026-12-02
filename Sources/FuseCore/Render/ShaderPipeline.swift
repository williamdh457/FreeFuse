import CoreGraphics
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
        case .fast: return "二次元线条增强（快速）"
        case .hq: return "二次元线条增强（高画质）"
        }
    }
}

/// Lightweight edge-preserving spatial denoise strength level.
public enum DenoiseLevel: String, Codable, Sendable, CaseIterable {
    case off
    case low
    case medium
    case high

    public var title: String {
        switch self {
        case .off: "关"
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        }
    }

    public var strength: Float {
        switch self {
        case .off: 0
        case .low: 0.35
        case .medium: 0.65
        case .high: 0.95
        }
    }
}

/// User-configurable video post-processing settings.
public struct PostProcessSettings: Equatable, Sendable, Codable {
    public var denoiseLevel: DenoiseLevel = .off
    public var animeMode: AnimeEnhancementMode = .off
    public var deband: Bool = false
    public var debandStrength: Float = 0.5
    public var sharpenCAS: Bool = false
    public var casStrength: Float = 0.4
    public var customShaderPath: String?
    public var colorLUT: CubeLUTSelection?
    public var colorLUTAmount: Float = 1

    public var isActive: Bool {
        hasGeneralPasses || (colorLUT != nil && colorLUTAmount > 0)
    }

    public var hasGeneralPasses: Bool {
        denoiseLevel != .off || animeMode != .off || deband || sharpenCAS || (customShaderPath?.isEmpty == false)
    }

    public init(
        denoiseLevel: DenoiseLevel = .off,
        animeMode: AnimeEnhancementMode = .off,
        deband: Bool = false,
        debandStrength: Float = 0.5,
        sharpenCAS: Bool = false,
        casStrength: Float = 0.4,
        customShaderPath: String? = nil,
        colorLUT: CubeLUTSelection? = nil,
        colorLUTAmount: Float = 1
    ) {
        self.denoiseLevel = denoiseLevel
        self.animeMode = animeMode
        self.deband = deband
        self.debandStrength = debandStrength
        self.sharpenCAS = sharpenCAS
        self.casStrength = casStrength
        self.customShaderPath = customShaderPath
        self.colorLUT = colorLUT
        self.colorLUTAmount = colorLUTAmount
    }

    enum CodingKeys: String, CodingKey {
        case denoiseLevel
        case animeMode
        case deband
        case debandStrength
        case sharpenCAS
        case casStrength
        case customShaderPath
        case colorLUT
        case colorLUTAmount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.denoiseLevel = try c.decodeIfPresent(DenoiseLevel.self, forKey: .denoiseLevel) ?? .off
        self.animeMode = try c.decodeIfPresent(AnimeEnhancementMode.self, forKey: .animeMode) ?? .off
        self.deband = try c.decodeIfPresent(Bool.self, forKey: .deband) ?? false
        self.debandStrength = try c.decodeIfPresent(Float.self, forKey: .debandStrength) ?? 0.5
        self.sharpenCAS = try c.decodeIfPresent(Bool.self, forKey: .sharpenCAS) ?? false
        self.casStrength = try c.decodeIfPresent(Float.self, forKey: .casStrength) ?? 0.4
        self.customShaderPath = try c.decodeIfPresent(String.self, forKey: .customShaderPath)
        self.colorLUT = try c.decodeIfPresent(CubeLUTSelection.self, forKey: .colorLUT)
        self.colorLUTAmount = try c.decodeIfPresent(Float.self, forKey: .colorLUTAmount) ?? 1
    }
}

/// Working color space & dynamic range parameters passed into Metal post-processing passes.
public struct PostWorkingSpace: Equatable, Sendable {
    public var lumaScale: Float
    public var isLinear: Bool
    /// `0.0` = BT.709 / sRGB primaries, `1.0` = Display P3 primaries, `2.0` = BT.2020 primaries.
    public var gamutMode: Float

    public init(lumaScale: Float = 1.0, isLinear: Bool = false, gamutMode: Float = 0.0) {
        self.lumaScale = max(1.0, lumaScale.isFinite ? lumaScale : 1.0)
        self.isLinear = isLinear
        self.gamutMode = gamutMode
    }

    /// Derives exact post-processing working space from `OutputConfig` and current display headroom.
    public static func from(outputConfig cfg: OutputConfig, displayHeadroom: Double = 1.0) -> PostWorkingSpace {
        let headroom = displayHeadroom.isFinite ? max(1.0, displayHeadroom) : 1.0
        let lumaScale: Float
        if let meta = cfg.edrMetadata {
            // Anchor post-processing perceptual thresholds to a stable diffuse-white reference (independent of 1000 vs 4000 nit mastering metadata).
            switch meta {
            case .hlg: lumaScale = 3.1796
            case .hdr10: lumaScale = 10.0
            }
        } else {
            lumaScale = Float(cfg.wantsEDR ? headroom : 1.0)
        }
        let isBT2020 = cfg.colorSpaceName == (CGColorSpace.itur_2020 as String)
            || cfg.colorSpaceName == (CGColorSpace.itur_2020_sRGBGamma as String)
            || cfg.colorSpaceName == (CGColorSpace.extendedLinearITUR_2020 as String)
            || cfg.colorSpaceName == (CGColorSpace.extendedITUR_2020 as String)
        let isP3 = cfg.colorSpaceName == (CGColorSpace.extendedLinearDisplayP3 as String)
            || cfg.colorSpaceName == (CGColorSpace.displayP3 as String)
            || cfg.colorSpaceName == (CGColorSpace.extendedDisplayP3 as String)
        let gamutMode: Float = isBT2020 ? 2.0 : (isP3 ? 1.0 : 0.0)
        switch cfg.pixelFormat {
        case .rgba16Float:
            return PostWorkingSpace(lumaScale: lumaScale, isLinear: true, gamutMode: gamutMode)
        case .bgra8Unorm_srgb:
            // Metal decodes sRGB -> linear on texture read and encodes linear -> sRGB on render target write.
            return PostWorkingSpace(lumaScale: 1.0, isLinear: true, gamutMode: gamutMode)
        default:
            // .bgra8Unorm: gamma-encoded working space (BT.709 / sRGB, Display P3, or BT.2020).
            return PostWorkingSpace(lumaScale: 1.0, isLinear: false, gamutMode: gamutMode)
        }
    }

    public static func defaultFor(format: MTLPixelFormat, lumaScale: Float = 1.0) -> PostWorkingSpace {
        switch format {
        case .rgba16Float:
            return PostWorkingSpace(lumaScale: lumaScale, isLinear: true, gamutMode: 0.0)
        case .bgra8Unorm_srgb:
            return PostWorkingSpace(lumaScale: 1.0, isLinear: true, gamutMode: 0.0)
        default:
            return PostWorkingSpace(lumaScale: 1.0, isLinear: false, gamutMode: 0.0)
        }
    }
}

private struct PostUniforms {
    var strength: Float
    var passIndex: Float
    var lumaScale: Float = 1.0
    var isLinear: Float = 0.0
    var gamutMode: Float = 0.0
    var _pad0: Float = 0.0
    var _pad1: Float = 0.0
    var _pad2: Float = 0.0
}

private struct ColorLUTUniforms {
    var toSRGB: simd_float3x3
    var fromSRGB: simd_float3x3
    var domainMinimum: SIMD4<Float>
    var domainMaximum: SIMD4<Float>
    var control: SIMD4<Float> // size, strength, linear surface flag, reserved
}

public final class MetalCubeLUT: @unchecked Sendable {
    let texture: MTLTexture
    let minimum: SIMD3<Float>
    let maximum: SIMD3<Float>

    public init(_ cube: CubeLUT, device: MTLDevice) throws {
        let descriptor = MTLTextureDescriptor()
        descriptor.textureType = .type3D
        descriptor.pixelFormat = .rgba16Float
        descriptor.width = cube.size
        descriptor.height = cube.size
        descriptor.depth = cube.size
        descriptor.storageMode = .shared
        descriptor.usage = .shaderRead
        guard let texture = device.makeTexture(descriptor: descriptor) else {
            throw FFError(code: -1, context: "Metal 无法分配 3D LUT")
        }
        let texels = cube.values.map { SIMD4<Float16>(Float16($0.x), Float16($0.y), Float16($0.z), 1) }
        let row = cube.size * MemoryLayout<SIMD4<Float16>>.stride
        texels.withUnsafeBytes { bytes in
            texture.replace(region: MTLRegionMake3D(0, 0, 0, cube.size, cube.size, cube.size),
                            mipmapLevel: 0, slice: 0, withBytes: bytes.baseAddress!,
                            bytesPerRow: row, bytesPerImage: row * cube.size)
        }
        self.texture = texture
        minimum = cube.domainMinimum
        maximum = cube.domainMaximum
    }
}

/// Multi-pass Metal post-processing pipeline with ping-pong render targets and custom `.metal` hot-reload.
public final class ShaderPipeline: @unchecked Sendable {
    private static let maxCustomShaderBytes = 512 * 1024
    private static let maxIntermediateDimension = 4096

    public private(set) var lastCustomShaderError: String?
    public var onCustomShaderStateChange: ((String?) -> Void)?
    public private(set) var lastPostProcessError: String?
    public var onPostProcessErrorChange: ((String?) -> Void)?

    private let context: MetalContext
    private let sampler: MTLSamplerState?
    private let lock = NSLock()
    private let customShaderQueue = DispatchQueue(label: "fusecore.shaderpipeline.custom", qos: .utility)

    private var pingTex: MTLTexture?
    private var pongTex: MTLTexture?
    private var cachedWidth: Int = 0
    private var cachedHeight: Int = 0
    private var cachedFormat: MTLPixelFormat = .invalid

    private var cachedCustomPath: String?
    private var cachedCustomFormat: MTLPixelFormat = .invalid
    private var cachedCustomPipeline: MTLRenderPipelineState?
    private var watchedPath: String?
    private var watchedFormat: MTLPixelFormat = .invalid
    private var compileGeneration: UInt64 = 0

    private var fileSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    private var pendingCompileWork: DispatchWorkItem?

    internal var hasActiveCustomShaderWatcher: Bool {
        customShaderQueue.sync {
            fileSource != nil || dirSource != nil || pendingCompileWork != nil
        }
    }

    internal var currentCompileGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return compileGeneration
    }

    public init(context: MetalContext = .shared) {
        self.context = context
        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.sAddressMode = .clampToEdge
        desc.tAddressMode = .clampToEdge
        self.sampler = context.device.makeSamplerState(descriptor: desc)
    }

    deinit {
        pendingCompileWork?.cancel()
        fileSource?.cancel()
        dirSource?.cancel()
    }

    /// Immediately stops any custom shader file watchers, increments the compile generation
    /// to discard in-flight compilations, and clears cached custom pipeline/error state.
    public func clearCustomShader() {
        lock.lock()
        compileGeneration &+= 1
        let generation = compileGeneration
        let hadError = lastCustomShaderError != nil
        cachedCustomPath = nil
        cachedCustomFormat = .invalid
        cachedCustomPipeline = nil
        watchedPath = nil
        watchedFormat = .invalid
        lastCustomShaderError = nil
        let cb = hadError ? onCustomShaderStateChange : nil
        lock.unlock()

        customShaderQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let shouldTeardown = (self.compileGeneration == generation)
            self.lock.unlock()
            if shouldTeardown {
                self.teardownWatcher()
            }
        }
        cb?(nil)
    }

    public func clearPostProcessErrorIfNeeded() {
        reportPostProcessError(nil)
    }

    /// Executes enabled post-processing passes in order and returns the resulting texture.
    public func process(
        sourceTexture: MTLTexture,
        targetFormat: MTLPixelFormat,
        settings: PostProcessSettings,
        workingSpace: PostWorkingSpace? = nil,
        colorLUT: MetalCubeLUT? = nil,
        commandBuffer cb: MTLCommandBuffer
    ) -> MTLTexture {
        let width = sourceTexture.width
        let height = sourceTexture.height
        guard width > 0, height > 0, settings.isActive else {
            clearCustomShaderIfNeeded()
            reportPostProcessError(nil)
            return sourceTexture
        }

        let space = workingSpace ?? PostWorkingSpace.defaultFor(format: targetFormat)
        let safeLumaScale = max(1.0, space.lumaScale.isFinite ? space.lumaScale : 1.0)
        let isLinearVal: Float = space.isLinear ? 1.0 : 0.0
        let gamutVal: Float = space.gamutMode
        let texW = max(1, min(width, Self.maxIntermediateDimension))
        let texH = max(1, min(height, Self.maxIntermediateDimension))

        var passes: [(pipeline: MTLRenderPipelineState, uniforms: PostUniforms)] = []
        var runtimeErrors: [String] = []

        func resolvePostPipeline(_ fragment: String, label: String) -> MTLRenderPipelineState? {
            do {
                return try context.postPipeline(fragment: fragment, format: targetFormat)
            } catch {
                runtimeErrors.append("\(label) 着色器管线不可用：\(error.localizedDescription)")
                return nil
            }
        }

        if settings.denoiseLevel != .off,
           let p = resolvePostPipeline("denoiseFragment", label: "空间降噪") {
            passes.append((p, PostUniforms(strength: settings.denoiseLevel.strength, passIndex: 0, lumaScale: safeLumaScale, isLinear: isLinearVal, gamutMode: gamutVal)))
        }

        if settings.deband,
           let p = resolvePostPipeline("debandFragment", label: "去色带") {
            passes.append((p, PostUniforms(strength: settings.debandStrength, passIndex: 0, lumaScale: safeLumaScale, isLinear: isLinearVal, gamutMode: gamutVal)))
        }

        switch settings.animeMode {
        case .off:
            break
        case .fast:
            if let p = resolvePostPipeline("anime4kFastFragment", label: "Anime4K") {
                passes.append((p, PostUniforms(strength: 0.65, passIndex: 0, lumaScale: safeLumaScale, isLinear: isLinearVal, gamutMode: gamutVal)))
            }
        case .hq:
            if let p1 = resolvePostPipeline("anime4kFastFragment", label: "Anime4K") {
                passes.append((p1, PostUniforms(strength: 0.75, passIndex: 0, lumaScale: safeLumaScale, isLinear: isLinearVal, gamutMode: gamutVal)))
            }
            if let p2 = resolvePostPipeline("anime4kRefineFragment", label: "Anime4K 精修") {
                passes.append((p2, PostUniforms(strength: 0.70, passIndex: 1, lumaScale: safeLumaScale, isLinear: isLinearVal, gamutMode: gamutVal)))
            }
        }

        if settings.sharpenCAS,
           let p = resolvePostPipeline("casFragment", label: "CAS 锐化") {
            passes.append((p, PostUniforms(strength: settings.casStrength, passIndex: 0, lumaScale: safeLumaScale, isLinear: isLinearVal, gamutMode: gamutVal)))
        }

        if let path = settings.customShaderPath, !path.isEmpty {
            if let customPipeline = customPipelineSnapshotAndEnsureWatch(path: path, format: targetFormat) {
                passes.append((customPipeline, PostUniforms(strength: 1.0, passIndex: 0, lumaScale: safeLumaScale, isLinear: isLinearVal, gamutMode: gamutVal)))
            }
        } else {
            clearCustomShaderIfNeeded()
        }

        var lutUniforms: ColorLUTUniforms?
        if let colorLUT, settings.colorLUTAmount.isFinite, settings.colorLUTAmount > 0,
           let lutPipeline = resolvePostPipeline("colorCubeFragment", label: "3D LUT") {
            let gamut: ColorPrimaries = gamutVal > 1.5 ? .bt2020 : (gamutVal > 0.5 ? .p3 : .bt709)
            func matrix(_ input: ColorPrimaries, _ output: ColorPrimaries) -> simd_float3x3 {
                let columns = ColorMath.gamut(from: input, to: output).columns
                return simd_float3x3(SIMD3<Float>(columns.0), SIMD3<Float>(columns.1), SIMD3<Float>(columns.2))
            }
            lutUniforms = ColorLUTUniforms(toSRGB: matrix(gamut, .bt709), fromSRGB: matrix(.bt709, gamut),
                                           domainMinimum: SIMD4(colorLUT.minimum, 0), domainMaximum: SIMD4(colorLUT.maximum, 0),
                                           control: SIMD4(Float(colorLUT.texture.width), min(1, settings.colorLUTAmount), isLinearVal, 0))
            passes.append((lutPipeline, PostUniforms(strength: 1, passIndex: 0)))
        }

        guard !passes.isEmpty else {
            reportPostProcessError(runtimeErrors.first)
            return sourceTexture
        }

        ensurePingPongTextures(width: texW, height: texH, format: targetFormat)
        guard let ping = pingTex, let pong = pongTex else {
            reportPostProcessError("后处理中间纹理分配失败（\(texW)×\(texH)）")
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
                reportPostProcessError("后处理渲染编码器创建失败")
                return currentInput
            }
            enc.setViewport(MTLViewport(
                originX: 0, originY: 0,
                width: Double(texW), height: Double(texH),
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
            if index == passes.count - 1, let colorLUT, var lutUniforms {
                enc.setFragmentTexture(colorLUT.texture, index: 1)
                enc.setFragmentBytes(&lutUniforms, length: MemoryLayout<ColorLUTUniforms>.stride, index: 1)
            }
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            enc.endEncoding()
            currentInput = dst
        }

        reportPostProcessError(runtimeErrors.first)
        return currentInput
    }

    /// Draws the processed texture into an existing render command encoder (e.g. drawable pass).
    /// Returns `false` if the blit pipeline could not be obtained so the caller can fall back.
    @discardableResult
    public func renderToDrawable(
        texture: MTLTexture,
        encoder: MTLRenderCommandEncoder,
        format: MTLPixelFormat,
        rect: SIMD4<Float>
    ) -> Bool {
        guard let pipeline = try? context.postPipeline(fragment: "postBlitFragment", format: format) else {
            return false
        }
        encoder.setRenderPipelineState(pipeline)
        var r = rect
        encoder.setVertexBytes(&r, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentTexture(texture, index: 0)
        if let sampler {
            encoder.setFragmentSamplerState(sampler, index: 0)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        return true
    }

    internal func reportPostProcessError(_ error: String?) {
        let callback: ((String?) -> Void)?
        let changed: Bool
        lock.lock()
        changed = lastPostProcessError != error
        if changed {
            lastPostProcessError = error
            callback = onPostProcessErrorChange
        } else {
            callback = nil
        }
        lock.unlock()
        if changed { callback?(error) }
    }

    // MARK: - Private

    private func ensurePingPongTextures(width: Int, height: Int, format: MTLPixelFormat) {
        let clampedW = max(1, min(width, Self.maxIntermediateDimension))
        let clampedH = max(1, min(height, Self.maxIntermediateDimension))
        if cachedWidth == clampedW, cachedHeight == clampedH, cachedFormat == format,
           pingTex != nil, pongTex != nil {
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: clampedW,
            height: clampedH,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        pingTex = context.device.makeTexture(descriptor: desc)
        pongTex = context.device.makeTexture(descriptor: desc)
        cachedWidth = clampedW
        cachedHeight = clampedH
        cachedFormat = format
    }

    private func clearCustomShaderIfNeeded() {
        lock.lock()
        let hasState = watchedPath != nil || cachedCustomPath != nil || lastCustomShaderError != nil
        lock.unlock()
        if hasState {
            clearCustomShader()
        }
    }

    private func customPipelineSnapshotAndEnsureWatch(path: String, format: MTLPixelFormat) -> MTLRenderPipelineState? {
        lock.lock()
        let pipeline = (cachedCustomPath == path && cachedCustomFormat == format) ? cachedCustomPipeline : nil
        let needsWatchUpdate = (watchedPath != path || watchedFormat != format)
        var generation = compileGeneration
        if needsWatchUpdate {
            compileGeneration &+= 1
            generation = compileGeneration
            watchedPath = path
            watchedFormat = format
        }
        lock.unlock()

        if needsWatchUpdate {
            customShaderQueue.async { [weak self] in
                self?.configureCustomWatcher(path: path, format: format, generation: generation)
            }
        }
        return pipeline
    }

    private func teardownWatcher() {
        pendingCompileWork?.cancel()
        pendingCompileWork = nil
        fileSource?.cancel()
        fileSource = nil
        dirSource?.cancel()
        dirSource = nil
    }

    private func configureCustomWatcher(path: String, format: MTLPixelFormat, generation: UInt64) {
        teardownWatcher()

        lock.lock()
        let stillTarget = (compileGeneration == generation && watchedPath == path && watchedFormat == format)
        lock.unlock()
        guard stillTarget else { return }

        compileCustomShader(path: path, format: format, generation: generation)

        lock.lock()
        let stillTargetAfterCompile = (compileGeneration == generation && watchedPath == path && watchedFormat == format)
        lock.unlock()
        guard stillTargetAfterCompile else { return }

        let parentDir = (path as NSString).deletingLastPathComponent
        if !parentDir.isEmpty {
            let dirFD = open(parentDir, O_EVTONLY)
            if dirFD >= 0 {
                let ds = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: dirFD,
                    eventMask: [.write, .rename, .delete],
                    queue: customShaderQueue
                )
                ds.setEventHandler { [weak self] in
                    self?.scheduleCustomShaderCompile(path: path, format: format, generation: generation)
                }
                ds.setCancelHandler {
                    close(dirFD)
                }
                ds.resume()
                dirSource = ds
            }
        }

        installFileSource(path: path, format: format, generation: generation)
    }

    private func installFileSource(path: String, format: MTLPixelFormat, generation: UInt64) {
        fileSource?.cancel()
        fileSource = nil

        lock.lock()
        let stillTarget = (compileGeneration == generation && watchedPath == path && watchedFormat == format)
        lock.unlock()
        guard stillTarget else { return }

        let fileFD = open(path, O_EVTONLY)
        guard fileFD >= 0 else { return }

        let fs = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileFD,
            eventMask: [.write, .delete, .rename, .attrib],
            queue: customShaderQueue
        )
        fs.setEventHandler { [weak self] in
            self?.scheduleCustomShaderCompile(path: path, format: format, generation: generation)
        }
        fs.setCancelHandler {
            close(fileFD)
        }
        fs.resume()
        fileSource = fs
    }

    private func scheduleCustomShaderCompile(path: String, format: MTLPixelFormat, generation: UInt64) {
        pendingCompileWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let matches = (self.compileGeneration == generation && self.watchedPath == path && self.watchedFormat == format)
            self.lock.unlock()
            guard matches else { return }
            self.installFileSource(path: path, format: format, generation: generation)
            self.compileCustomShader(path: path, format: format, generation: generation)
        }
        pendingCompileWork = work
        customShaderQueue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
    }

    private func compileCustomShader(path: String, format: MTLPixelFormat, generation: UInt64) {
        lock.lock()
        let validBeforeCompile = (compileGeneration == generation && watchedPath == path && watchedFormat == format)
        lock.unlock()
        guard validBeforeCompile else { return }

        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: path)
            if let fileSize = (attrs[.size] as? NSNumber)?.intValue, fileSize > Self.maxCustomShaderBytes {
                throw NSError(
                    domain: "FuseCore.ShaderPipeline",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "自定义着色器文件超过 512 KB 上限"]
                )
            }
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
            let stillTarget = (compileGeneration == generation && watchedPath == path && watchedFormat == format)
            var cb: ((String?) -> Void)?
            if stillTarget {
                cachedCustomPath = path
                cachedCustomFormat = format
                cachedCustomPipeline = pipeline
                lastCustomShaderError = nil
                cb = onCustomShaderStateChange
            }
            lock.unlock()
            cb?(nil)
        } catch {
            let errMsg = error.localizedDescription
            lock.lock()
            let stillTarget = (compileGeneration == generation && watchedPath == path && watchedFormat == format)
            var cb: ((String?) -> Void)?
            if stillTarget {
                // Preserve last valid cachedCustomPipeline for the same path & format on compile error.
                if cachedCustomPath != path || cachedCustomFormat != format {
                    cachedCustomPath = path
                    cachedCustomFormat = format
                    cachedCustomPipeline = nil
                }
                lastCustomShaderError = errMsg
                cb = onCustomShaderStateChange
            }
            lock.unlock()
            cb?(errMsg)
        }
    }
}
