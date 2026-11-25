import Foundation
import Metal

/// Shared device, queue and runtime-compiled shader library with a specialised-pipeline cache.
public final class MetalContext: @unchecked Sendable {
    public static let shared = try! MetalContext()
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let library: MTLLibrary
    let postLibrary: MTLLibrary?
    private var pipelines: [String: MTLRenderPipelineState] = [:]
    private let lock = NSLock()
    private var prewarmStarted = false
    private let prewarmGroup = DispatchGroup()

    init() throws {
        guard let dev = MTLCreateSystemDefaultDevice() else { throw NSError(domain: "FuseCore", code: 1, userInfo: [NSLocalizedDescriptionKey: "No Metal device"]) }
        device = dev
        queue = dev.makeCommandQueue()!
        guard let url = Bundle.module.url(forResource: "video", withExtension: "metal", subdirectory: "Shaders") else {
            throw NSError(domain: "FuseCore", code: 2, userInfo: [NSLocalizedDescriptionKey: "video.metal missing"])
        }
        let src = try String(contentsOf: url, encoding: .utf8)
        let opts = MTLCompileOptions()
        opts.mathMode = .safe   // PQ/HLG math needs IEEE pow/exp semantics (fast-math produced NaN speckles)
        library = try dev.makeLibrary(source: src, options: opts)

        if let postURL = Bundle.module.url(forResource: "postprocess", withExtension: "metal", subdirectory: "Shaders"),
           let postSrc = try? String(contentsOf: postURL, encoding: .utf8) {
            let postOpts = MTLCompileOptions()
            postOpts.mathMode = .safe
            postLibrary = try? dev.makeLibrary(source: postSrc, options: postOpts)
        } else {
            postLibrary = nil
        }
    }

    /// Compiles the common pipeline variants in the background so the first frame doesn't stall vsync.
    public func prewarm() {
        lock.lock()
        let shouldStart = !prewarmStarted
        if shouldStart {
            prewarmStarted = true
            prewarmGroup.enter()
        }
        lock.unlock()
        guard shouldStart else { return }

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer { self.prewarmGroup.leave() }
            self.performPrewarm()
        }
    }

    internal func prewarmSync() {
        prewarm()
        prewarmGroup.wait()
    }

    private func performPrewarm() {
        let allTonemaps = ToneMapping.allCases.map(\.rawValue)
        // High-frequency HDR/DV & SDR paths first so initial frames hit cache immediately.
        let priorityFormats: [MTLPixelFormat] = [.rgba16Float, .bgra8Unorm, .bgra8Unorm_srgb]
        for fmt in priorityFormats {
            for planar in [false, true] {
                switch fmt {
                case .bgra8Unorm:
                    _ = try? videoPipeline(.init(planar: planar, mode: 0, tonemap: ToneMapping.bt2390.rawValue, ambient: false, format: fmt))
                case .rgba16Float:
                    for mode: Int32 in [4, 1, 2, 3] {
                        for tm in allTonemaps {
                            _ = try? videoPipeline(.init(planar: planar, mode: mode, tonemap: tm, ambient: false, format: fmt))
                        }
                    }
                default:
                    for mode: Int32 in [1, 2, 4] {
                        for tm in allTonemaps {
                            _ = try? videoPipeline(.init(planar: planar, mode: mode, tonemap: tm, ambient: false, format: fmt))
                        }
                    }
                }
            }
            _ = try? overlayPipeline(format: fmt)
            _ = try? overlayPipeline(format: fmt, vertex: "subVertex", fragment: "subAlphaFragment")
            _ = try? overlayPipeline(format: fmt, vertex: "subVertex", fragment: "subRGBAFragment")
        }
        let postFragments = ["denoiseFragment", "debandFragment", "anime4kFastFragment", "anime4kRefineFragment", "casFragment", "postBlitFragment"]
        for fmt in priorityFormats {
            for fragment in postFragments {
                _ = try? postPipeline(fragment: fragment, format: fmt)
            }
        }
    }

    struct VideoKey: Hashable {
        var planar: Bool, mode: Int32, tonemap: Int32, ambient: Bool, format: MTLPixelFormat
    }

    func videoPipeline(_ k: VideoKey) throws -> MTLRenderPipelineState {
        let key = "v\(k.planar)\(k.mode)\(k.tonemap)\(k.ambient)\(k.format.rawValue)"
        lock.lock()
        if let p = pipelines[key] { lock.unlock(); return p }
        lock.unlock()

        let fc = MTLFunctionConstantValues()
        var planar = k.planar, mode = k.mode, tm = k.tonemap, amb = k.ambient
        fc.setConstantValue(&planar, type: .bool, index: 0)
        fc.setConstantValue(&mode, type: .int, index: 1)
        fc.setConstantValue(&tm, type: .int, index: 2)
        fc.setConstantValue(&amb, type: .bool, index: 3)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "videoVertex")
        d.fragmentFunction = try library.makeFunction(name: "videoFragment", constantValues: fc)
        d.colorAttachments[0].pixelFormat = k.format
        let p = try device.makeRenderPipelineState(descriptor: d)

        lock.lock()
        if let existing = pipelines[key] { lock.unlock(); return existing }
        pipelines[key] = p
        lock.unlock()
        return p
    }

    func overlayPipeline(format: MTLPixelFormat, vertex: String = "quadVertex", fragment: String = "overlayFragment") throws -> MTLRenderPipelineState {
        let key = "o\(format.rawValue)\(vertex)\(fragment)"
        lock.lock()
        if let p = pipelines[key] { lock.unlock(); return p }
        lock.unlock()

        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: fragment)
        let a = d.colorAttachments[0]!
        a.pixelFormat = format
        a.isBlendingEnabled = true
        a.sourceRGBBlendFactor = .one; a.destinationRGBBlendFactor = .oneMinusSourceAlpha
        a.sourceAlphaBlendFactor = .one; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let p = try device.makeRenderPipelineState(descriptor: d)

        lock.lock()
        if let existing = pipelines[key] { lock.unlock(); return existing }
        pipelines[key] = p
        lock.unlock()
        return p
    }

    func postPipeline(fragment: String, format: MTLPixelFormat, library overrideLib: MTLLibrary? = nil) throws -> MTLRenderPipelineState {
        guard let builtInLib = postLibrary else {
            throw NSError(domain: "FuseCore", code: 3, userInfo: [NSLocalizedDescriptionKey: "postprocess.metal library unavailable"])
        }
        guard let vertFn = builtInLib.makeFunction(name: "postQuadVertex") else {
            throw NSError(domain: "FuseCore", code: 4, userInfo: [NSLocalizedDescriptionKey: "postQuadVertex missing"])
        }

        if let overrideLib {
            guard let fragFn = overrideLib.makeFunction(name: fragment) else {
                throw NSError(domain: "FuseCore", code: 5, userInfo: [NSLocalizedDescriptionKey: "Custom fragment '\(fragment)' missing"])
            }
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = vertFn
            d.fragmentFunction = fragFn
            d.colorAttachments[0].pixelFormat = format
            return try device.makeRenderPipelineState(descriptor: d)
        }

        let key = "post_\(format.rawValue)_\(fragment)"
        lock.lock()
        if let p = pipelines[key] { lock.unlock(); return p }
        lock.unlock()

        guard let fragFn = builtInLib.makeFunction(name: fragment) else {
            throw NSError(domain: "FuseCore", code: 6, userInfo: [NSLocalizedDescriptionKey: "Post fragment '\(fragment)' missing"])
        }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vertFn
        d.fragmentFunction = fragFn
        d.colorAttachments[0].pixelFormat = format
        let p = try device.makeRenderPipelineState(descriptor: d)

        lock.lock()
        if let existing = pipelines[key] { lock.unlock(); return existing }
        pipelines[key] = p
        lock.unlock()
        return p
    }
}
