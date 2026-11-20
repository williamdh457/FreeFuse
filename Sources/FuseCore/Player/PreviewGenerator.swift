import CFFmpeg
import CoreGraphics
import Metal
import Foundation

/// Scrubbing thumbnails from an independent demux/decode instance (Infuse: FCFFmpegLivePreviewGenerator).
/// Keyframe-only seeks, tone-mapped to SDR, cached per time bucket; the newest request wins.
public final class PreviewGenerator: @unchecked Sendable {
    private let url: String
    private let options: OpenOptions
    private var demuxer: Demuxer?
    private var codec: UnsafeMutablePointer<AVCodecContext>?
    private var hwDevice: UnsafeMutablePointer<AVBufferRef>?
    private var stream = -1
    private var streamColor = ColorInfo()
    private var startTime: Double = 0
    private let queue = DispatchQueue(label: "fusecore.preview", qos: .userInitiated)
    private let lock = NSLock()
    private var cache: [Int: CGImage] = [:]
    private var latest = 0
    private let offscreen = OffscreenRenderer()
    public var bucket: Double = 2          // seconds per cached thumbnail
    public var width: CGFloat = 320

    public init(url: String, options: OpenOptions = OpenOptions()) {
        self.url = url; self.options = options
    }

    deinit { avcodec_free_context(&codec); av_buffer_unref(&hwDevice) }

    public func cached(at t: Double) -> CGImage? { lock.lock(); defer { lock.unlock() }; return cache[Int(t / bucket)] }

    /// Asynchronously produces a thumbnail near `t`; `completion` runs on the main queue.
    public func request(at t: Double, completion: @escaping @Sendable (CGImage?, Double) -> Void) {
        let key = Int(t / bucket)
        if let img = cached(at: t) { completion(img, Double(key) * bucket); return }
        lock.lock(); latest += 1; let ticket = latest; lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock(); let stale = ticket != self.latest; self.lock.unlock()
            if stale { return }
            let img = try? self.generate(at: Double(key) * self.bucket + self.bucket / 2)
            if let img { self.lock.lock(); self.cache[key] = img; if self.cache.count > 600 { self.cache.removeAll() }; self.lock.unlock() }
            DispatchQueue.main.async { completion(img, Double(key) * self.bucket) }
        }
    }

    /// Backend extraction without main-queue callbacks or latest-request cancellation semantics.
    public func image(at time: Double) async throws -> CGImage {
        let token = CancellationToken()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    do {
                        guard let image = try generate(at: time, cancellation: token) else { throw FFError(code: -1, context: "preview has no frame") }
                        continuation.resume(returning: image)
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { token.cancel() }
    }

    private func generate(at t: Double, cancellation: CancellationToken? = nil) throws -> CGImage? {
        let engine = PlayerEngine()
        defer { engine.close() }
        engine.audioPassthrough = false
        var request = PlayerEngine.OpenRequest(url: url)
        request.options = options; request.options.cacheMB = 8; request.options.cancellationToken = cancellation ?? options.cancellationToken
        request.autoplay = false; request.startTime = max(0, t)
        try engine.open(request)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused, Date() < deadline {
            if cancellation?.isCancelled == true { throw URLError(.cancelled) }
            if case .failed(let message) = engine.state { throw FFError(code: -1, context: message) }
            usleep(2000)
        }
        guard let frame = engine.presenter.current else { throw FFError(code: -1, context: "preview timed out") }
        let height = (width / frame.displaySize.width * frame.displaySize.height).rounded()
        return try offscreen.renderSDR(frame, size: CGSize(width: width, height: height))
    }

}

extension OffscreenRenderer {
    /// SDR (tone-mapped if needed) 8-bit render, for thumbnails / posters.
    public func renderSDR(_ frame: VideoFrame, size: CGSize) throws -> CGImage {
        let cfg = renderer.outputConfig(for: frame.color, display: DisplayCapabilities(headroom: 1, edrAllowed: false), forceSDR: true)
        let w = Int(size.width), h = Int(size.height)
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: cfg.pixelFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        let tex = ctx.device.makeTexture(descriptor: d)!
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = tex; rp.colorAttachments[0].loadAction = .clear; rp.colorAttachments[0].storeAction = .store
        let cb = ctx.queue.makeCommandBuffer()!
        let enc = cb.makeRenderCommandEncoder(descriptor: rp)!
        let keep = try renderer.encode(frame, encoder: enc, target: cfg, display: DisplayCapabilities(headroom: 1, edrAllowed: false), rect: SIMD4(-1, -1, 1, 1))
        enc.endEncoding(); cb.commit(); cb.waitUntilCompleted(); _ = keep
        return try Self.image(from: tex, config: OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: cfg.colorSpaceName, wantsEDR: false))
    }
}
