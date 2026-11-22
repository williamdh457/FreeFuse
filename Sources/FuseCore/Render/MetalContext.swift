import Foundation
import Metal

/// Shared device, queue and runtime-compiled shader library with a specialised-pipeline cache.
public final class MetalContext: @unchecked Sendable {
    public static let shared = try! MetalContext()
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let library: MTLLibrary
    private var pipelines: [String: MTLRenderPipelineState] = [:]
    private let lock = NSLock()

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
    }

    /// Compiles the common pipeline variants in the background so the first frame doesn't stall vsync.
    public func prewarm() {
        DispatchQueue.global(qos: .utility).async { [self] in
            for fmt in [MTLPixelFormat.bgra8Unorm, .rgba16Float, .bgra8Unorm_srgb] {
                for planar in [false, true] {
                    let modes: [Int32]
                    switch fmt {
                    case .bgra8Unorm: modes = [0]
                    case .rgba16Float: modes = [1, 2, 3, 4]
                    default: modes = [1, 2, 4]
                    }
                    for mode in modes {
                        _ = try? videoPipeline(.init(planar: planar, mode: mode, tonemap: ToneMapping.bt2390.rawValue, ambient: false, format: fmt))
                    }
                }
                _ = try? overlayPipeline(format: fmt)
                _ = try? overlayPipeline(format: fmt, vertex: "subVertex", fragment: "subAlphaFragment")
                _ = try? overlayPipeline(format: fmt, vertex: "subVertex", fragment: "subRGBAFragment")
            }
        }
    }

    struct VideoKey: Hashable {
        var planar: Bool, mode: Int32, tonemap: Int32, ambient: Bool, format: MTLPixelFormat
    }

    func videoPipeline(_ k: VideoKey) throws -> MTLRenderPipelineState {
        let key = "v\(k.planar)\(k.mode)\(k.tonemap)\(k.ambient)\(k.format.rawValue)"
        lock.lock(); defer { lock.unlock() }
        if let p = pipelines[key] { return p }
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
        pipelines[key] = p
        return p
    }

    func overlayPipeline(format: MTLPixelFormat, vertex: String = "quadVertex", fragment: String = "overlayFragment") throws -> MTLRenderPipelineState {
        let key = "o\(format.rawValue)\(vertex)\(fragment)"
        lock.lock(); defer { lock.unlock() }
        if let p = pipelines[key] { return p }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: fragment)
        let a = d.colorAttachments[0]!
        a.pixelFormat = format
        a.isBlendingEnabled = true
        a.sourceRGBBlendFactor = .one; a.destinationRGBBlendFactor = .oneMinusSourceAlpha
        a.sourceAlphaBlendFactor = .one; a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let p = try device.makeRenderPipelineState(descriptor: d)
        pipelines[key] = p
        return p
    }
}
