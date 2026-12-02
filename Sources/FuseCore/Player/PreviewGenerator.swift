import CFFmpeg
import CoreGraphics
import Metal
import Foundation

/// Scrubbing thumbnails from a persistent lightweight demux/keyframe-decode instance (Infuse: FCFFmpegLivePreviewGenerator).
/// Keyframe-only seeks, tone-mapped to SDR, cached per time bucket; the newest request wins.
public final class PreviewGenerator: @unchecked Sendable {
    private let url: String
    private let options: OpenOptions
    private var demuxer: Demuxer?
    private var demuxerToken: CancellationToken?
    private var codec: UnsafeMutablePointer<AVCodecContext>?
    private var stream = -1
    private var streamColor = ColorInfo()
    private var streamRotation = 0
    private var sampleAspect: Double = 1
    private var timeBase = AVRational(num: 1, den: 1000)
    private var startTime: Double = 0
    private var mediaDurationSec: Double? = nil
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

    deinit {
        cancelActiveDemuxer()
        avcodec_free_context(&codec)
        demuxer?.stop()
        demuxer = nil
    }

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
            let img = try? self.decodeKeyframe(at: Double(key) * self.bucket + self.bucket / 2)
            if let img { self.lock.lock(); self.cache[key] = img; if self.cache.count > 600 { self.cache.removeAll() }; self.lock.unlock() }
            DispatchQueue.main.async { completion(img, Double(key) * self.bucket) }
        }
    }

    /// Container duration discovered via lightweight demuxer open (propagates cancellation & open errors).
    public func probeDuration() async throws -> Double? {
        let token = CancellationToken()
        if let external = options.cancellationToken {
            external.onCancel { token.cancel() }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    do {
                        if isCancelled(token) { throw CancellationError() }
                        if let cached = mediaDurationSec {
                            continuation.resume(returning: cached)
                            return
                        }
                        try openLightweightIfNeeded(cancellation: token)
                        if isCancelled(token) {
                            resetLightweight()
                            throw CancellationError()
                        }
                        continuation.resume(returning: mediaDurationSec)
                    } catch {
                        if isCancelled(token) {
                            resetLightweight()
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            token.cancel()
            self.cancelActiveDemuxer()
        }
    }

    /// Non-throwing convenience wrapper kept for backwards compatibility.
    public func mediaDuration() async -> Double? {
        try? await probeDuration()
    }

    /// Backend extraction without main-queue callbacks or latest-request cancellation semantics.
    /// Uses lightweight keyframe decode first (reusing the demuxer across probes) and falls back
    /// to a full `PlayerEngine` open only if keyframe decode cleanly yields no frame.
    public func image(at time: Double) async throws -> CGImage {
        let token = CancellationToken()
        if let external = options.cancellationToken {
            external.onCancel { token.cancel() }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    do {
                        if isCancelled(token) { throw CancellationError() }
                        if let fast = try decodeKeyframe(at: time, cancellation: token) {
                            continuation.resume(returning: fast)
                            return
                        }
                        // Release the lightweight demuxer before opening a full PlayerEngine so we
                        // never hold two simultaneous connections to single-stream servers.
                        resetLightweight()
                        if isCancelled(token) { throw CancellationError() }
                        guard let image = try generateWithEngine(at: time, cancellation: token) else {
                            throw FFError(code: -1, context: "preview has no frame")
                        }
                        continuation.resume(returning: image)
                    } catch {
                        if isCancelled(token) {
                            resetLightweight()
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            token.cancel()
            self.cancelActiveDemuxer()
        }
    }

    private func isCancelled(_ token: CancellationToken?) -> Bool {
        token?.isCancelled == true || options.cancellationToken?.isCancelled == true
    }

    private func cancelActiveDemuxer() {
        lock.lock()
        let token = demuxerToken
        lock.unlock()
        token?.cancel()
    }

    private func makeDemuxerToken(linkedTo cancellation: CancellationToken?) -> CancellationToken {
        let token = CancellationToken()
        if let external = options.cancellationToken {
            external.onCancel { token.cancel() }
        }
        cancellation?.onCancel { token.cancel() }
        lock.lock()
        demuxerToken = token
        lock.unlock()
        return token
    }

    private func resetLightweight() {
        avcodec_free_context(&codec)
        demuxer?.stop()
        demuxer = nil
        stream = -1
        lock.lock()
        let old = demuxerToken
        demuxerToken = nil
        lock.unlock()
        old?.cancel()
    }

    private func openLightweightIfNeeded(cancellation: CancellationToken? = nil) throws {
        if isCancelled(cancellation) { throw CancellationError() }
        lock.lock()
        let activeDemuxerToken = demuxerToken
        lock.unlock()
        if demuxer != nil && codec != nil && stream >= 0, activeDemuxerToken?.isCancelled != true {
            if let activeDemuxerToken {
                cancellation?.onCancel { activeDemuxerToken.cancel() }
            }
            return
        }
        resetLightweight()
        if isCancelled(cancellation) { throw CancellationError() }
        let activeToken = makeDemuxerToken(linkedTo: cancellation)
        var opts = options
        opts.cacheMB = 4
        // Never inherit the main player's 512MB/multi-worker disk cache for scrub thumbnails.
        opts.streamingCache = StreamingCacheConfiguration(
            mode: .legacy,
            memoryMB: 4,
            diskMB: 0,
            prefetchConcurrency: 1,
            coalescedRunChunks: 1,
            forwardSeekAbsorptionBytes: 0
        )
        opts.cancellationToken = activeToken
        let d = try Demuxer(url: url, options: opts)
        guard let fmt = d.ctx else { throw FFError(code: -1, context: "preview demuxer missing context") }
        let idx = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard idx >= 0, let stInfo = d.info.streams[safe: Int(idx)], !stInfo.isAttachedPic else {
            throw FFError(code: -1, context: "preview has no video stream")
        }
        let avStream = d.stream(Int(idx)).pointee
        let par = avStream.codecpar!
        guard let decoder = avcodec_find_decoder(par.pointee.codec_id) else {
            throw FFError(code: ff_averror(ENOSYS), context: "no preview decoder")
        }
        var c = avcodec_alloc_context3(decoder)
        guard c != nil else { throw FFError(code: ff_averror(ENOMEM), context: "preview codec alloc") }
        do {
            try check(avcodec_parameters_to_context(c, par), "preview params")
            c!.pointee.pkt_timebase = avStream.time_base
            c!.pointee.thread_count = 2
            c!.pointee.skip_frame = AVDISCARD_NONKEY
            try check(avcodec_open2(c, decoder, nil), "preview codec open")
        } catch {
            avcodec_free_context(&c)
            throw error
        }
        demuxer = d
        codec = c
        stream = Int(idx)
        streamColor = stInfo.color
        streamRotation = stInfo.clockwiseRotation
        sampleAspect = stInfo.sampleAspect > 0 ? stInfo.sampleAspect : 1
        timeBase = avStream.time_base
        let fs = fmt.pointee.start_time
        startTime = fs == AV_NOPTS ? 0 : Double(fs) / Double(AV_TIME_BASE)
        let dur = fmt.pointee.duration
        if dur != AV_NOPTS && dur > 0 {
            mediaDurationSec = Double(dur) / Double(AV_TIME_BASE)
        }
    }

    private func decodeKeyframe(at t: Double, cancellation: CancellationToken? = nil) throws -> CGImage? {
        do {
            try openLightweightIfNeeded(cancellation: cancellation)
            if let img = try attemptDecode(at: t, skipMode: AVDISCARD_NONKEY, maxPackets: 120, cancellation: cancellation) {
                return img
            }
            if isCancelled(cancellation) { throw CancellationError() }
            // Some streams lack keyframe packet flags; retry once without discarding non-keys.
            return try attemptDecode(at: t, skipMode: AVDISCARD_DEFAULT, maxPackets: 160, cancellation: cancellation)
        } catch {
            resetLightweight()
            throw error
        }
    }

    private func attemptDecode(at t: Double, skipMode: AVDiscard, maxPackets: Int, cancellation: CancellationToken? = nil) throws -> CGImage? {
        guard let d = demuxer, let fmt = d.ctx, let c = codec, stream >= 0 else { return nil }
        if isCancelled(cancellation) { throw CancellationError() }
        c.pointee.skip_frame = skipMode
        let target = max(0, t)
        let seekSec = startTime + target
        let tb = timeBase.num > 0 && timeBase.den > 0 ? Double(timeBase.num) / Double(timeBase.den) : 1.0 / 1000.0
        let ts = Int64((seekSec / tb).rounded())
        if av_seek_frame(fmt, Int32(stream), ts, AVSEEK_FLAG_BACKWARD) < 0 {
            if isCancelled(cancellation) { throw CancellationError() }
            if let pbErr = fmt.pointee.pb?.pointee.error, pbErr < 0 {
                throw FFError(code: pbErr, context: "preview seek io error")
            }
            let globalTS = Int64(seekSec * Double(AV_TIME_BASE))
            _ = av_seek_frame(fmt, -1, globalTS, AVSEEK_FLAG_BACKWARD)
            if isCancelled(cancellation) { throw CancellationError() }
            if let pbErr = fmt.pointee.pb?.pointee.error, pbErr < 0 {
                throw FFError(code: pbErr, context: "preview seek io error")
            }
        }
        if isCancelled(cancellation) { throw CancellationError() }
        avcodec_flush_buffers(c)

        let pkt = Packet()
        let frame = Frame()
        var seenVideoPackets = 0
        for _ in 0..<maxPackets {
            if isCancelled(cancellation) { throw CancellationError() }
            av_packet_unref(pkt.ptr)
            let r = av_read_frame(fmt, pkt.ptr)
            if r < 0 {
                if isCancelled(cancellation) { throw CancellationError() }
                if let pbErr = fmt.pointee.pb?.pointee.error, pbErr < 0 {
                    throw FFError(code: pbErr, context: "preview read io error")
                }
                if r == FFError.eof { break }
                throw FFError(code: r, context: "preview av_read_frame")
            }
            guard Int(pkt.ptr.pointee.stream_index) == stream else { continue }
            seenVideoPackets += 1
            if skipMode == AVDISCARD_NONKEY && seenVideoPackets > 40 { break }
            var send = avcodec_send_packet(c, pkt.ptr)
            if send == FFError.eagain {
                if avcodec_receive_frame(c, frame.ptr) == 0 {
                    return try renderThumbnail(frame)
                }
                send = avcodec_send_packet(c, pkt.ptr)
            }
            if send < 0 { continue }
            if avcodec_receive_frame(c, frame.ptr) == 0 {
                return try renderThumbnail(frame)
            }
        }
        if isCancelled(cancellation) { throw CancellationError() }
        // Drain one delayed frame on EOF
        _ = avcodec_send_packet(c, nil)
        if avcodec_receive_frame(c, frame.ptr) == 0 {
            if isCancelled(cancellation) { throw CancellationError() }
            return try renderThumbnail(frame)
        }
        return nil
    }

    private func renderThumbnail(_ frame: Frame) throws -> CGImage {
        let fp = frame.ptr.pointee
        var ts = fp.best_effort_timestamp
        if ts == AV_NOPTS { ts = fp.pts }
        let pts = (seconds(ts, timeBase) ?? 0) - startTime
        let vf = VideoFrame(frame: frame, pts: pts, duration: 1.0 / 24, serial: 0, streamColor: streamColor, rotation: streamRotation)
        let ds = vf.displaySize
        let h = max(1, (width / max(1, ds.width) * ds.height).rounded())
        return try offscreen.renderSDR(vf, size: CGSize(width: width, height: h))
    }

    private func generateWithEngine(at t: Double, cancellation: CancellationToken? = nil) throws -> CGImage? {
        let engine = PlayerEngine()
        defer { engine.close() }
        engine.audioPassthrough = false
        let engineToken = CancellationToken()
        cancellation?.onCancel { engineToken.cancel() }
        options.cancellationToken?.onCancel { engineToken.cancel() }
        var request = PlayerEngine.OpenRequest(url: url)
        request.options = options; request.options.cacheMB = 8; request.options.cancellationToken = engineToken
        request.autoplay = false; request.startTime = max(0, t)
        try engine.open(request)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused, Date() < deadline {
            if engineToken.isCancelled { throw CancellationError() }
            if case .failed(let message) = engine.state { throw FFError(code: -1, context: message) }
            usleep(2000)
        }
        if engineToken.isCancelled { throw CancellationError() }
        guard let frame = engine.presenter.current else { throw FFError(code: -1, context: "preview timed out") }
        let height = max(1, (width / max(1, frame.displaySize.width) * frame.displaySize.height).rounded())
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
