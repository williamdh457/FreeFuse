import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Metal

/// Picture-in-Picture via AVSampleBufferDisplayLayer (Infuse: FCAVDisplayLayerDecoder + AVPictureInPictureController).
/// Each presented frame is composited (video + subtitles, tone-mapped to SDR) into an IOSurface-backed pixel buffer
/// and enqueued on the display layer, which is driven by the engine's synchronizer clock.
@MainActor
public final class PiPController: NSObject, AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    public let displayLayer = AVSampleBufferDisplayLayer()
    private var pip: AVPictureInPictureController?
    private weak var engine: PlayerEngine?
    private let renderer = VideoRenderer()
    private var pool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private var cache: CVMetalTextureCache?
    private var formatDesc: CMVideoFormatDescription?
    private var possibleObservation: NSKeyValueObservation?
    private var startRequested = false
    private var lastWarmupPTS: Double?
    public private(set) var isActive = false
    public var onActiveChange: ((Bool) -> Void)?
    public var onFailure: ((String) -> Void)?

    public init(engine: PlayerEngine) {
        self.engine = engine
        super.init()
        CVMetalTextureCacheCreate(nil, nil, MetalContext.shared.device, nil, &cache)
        displayLayer.videoGravity = .resizeAspect
        engine.clock.synchronizer.addRenderer(displayLayer.sampleBufferRenderer)
        let src = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer, playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: src)
        c.delegate = self
        pip = c
        possibleObservation = c.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.startRequested, self.isPossible else { return }
                self.pip?.startPictureInPicture()
            }
        }
    }

    public static var isSupported: Bool {
        #if os(macOS)
        // Native macOS supports AVPlayerLayer PiP, not this sample-buffer content source.
        return false
        #else
        return AVPictureInPictureController.isPictureInPictureSupported()
        #endif
    }
    public var isPossible: Bool { pip?.isPictureInPicturePossible ?? false }

    public func toggle() { if isActive || startRequested { stop() } else { start() } }
    public func start() { startRequested = true; lastWarmupPTS = nil; if isPossible { pip?.startPictureInPicture() } }
    public func stop() { startRequested = false; pip?.stopPictureInPicture() }
    public func invalidatePlaybackState() { pip?.invalidatePlaybackState() }

    /// Called for every newly presented frame (also while inactive so PiP opens with a picture).
    public func push(_ frame: VideoFrame, subtitles: SubtitleOverlay?) {
        guard let engine else { return }
        // Keep a current preview for the first PiP transition without running a second synchronous
        // Metal render for every frame of normal playback. Active/requested PiP still receives all frames.
        if !isActive, !startRequested, let previous = lastWarmupPTS, frame.pts >= previous, frame.pts - previous < 1 { return }
        lastWarmupPTS = frame.pts
        let size = CGSize(width: min(1920, frame.displaySize.width.rounded()), height: (min(1920, frame.displaySize.width.rounded()) / frame.displaySize.width * frame.displaySize.height).rounded())
        guard let pb = makeBuffer(size), let cache else { return }
        let cfg = renderer.outputConfig(for: frame.color, display: DisplayCapabilities(headroom: 1, edrAllowed: false), forceSDR: true)
        var cvt: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, cfg.pixelFormat, Int(size.width), Int(size.height), 0, &cvt) == kCVReturnSuccess,
              let cvt, let tex = CVMetalTextureGetTexture(cvt) else { return }
        let ctx = MetalContext.shared
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = tex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rp.colorAttachments[0].storeAction = .store
        guard let cb = ctx.queue.makeCommandBuffer(), let enc = cb.makeRenderCommandEncoder(descriptor: rp) else { return }
        renderer.settings = engine.renderSettings
        let keep = (try? renderer.encode(frame, encoder: enc, target: cfg, display: DisplayCapabilities(headroom: 1, edrAllowed: false), rect: SIMD4(-1, -1, 1, 1))) ?? []
        subtitles?.encodeOverlay(encoder: enc, target: cfg, viewport: size, videoRect: CGRect(origin: .zero, size: size), time: frame.pts)
        enc.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        _ = keep; _ = cvt
        let colorSpace = cfg.pixelFormat == .bgra8Unorm_srgb ? CGColorSpace(name: CGColorSpace.sRGB)! : cfg.colorSpace   // same tag as the on-screen layer
        CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        enqueue(pb, pts: frame.pts, duration: frame.duration)
    }

    private func makeBuffer(_ size: CGSize) -> CVPixelBuffer? {
        if pool == nil || poolSize != size {
            let attrs: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                        kCVPixelBufferWidthKey as String: Int(size.width), kCVPixelBufferHeightKey as String: Int(size.height),
                                        kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attrs as CFDictionary, &pool)
            poolSize = size; formatDesc = nil
        }
        var pb: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess else { return nil }
        return pb
    }

    private func enqueue(_ pb: CVPixelBuffer, pts: Double, duration: Double) {
        if formatDesc == nil { CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &formatDesc) }
        guard let fd = formatDesc else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: duration, preferredTimescale: 90000),
                                        presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 90000), decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sb)
        guard let sb else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary], let d = att.first {
            d[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        let r = displayLayer.sampleBufferRenderer
        if r.status == .failed { r.flush() }
        r.enqueue(sb)
    }

    public func flush() { lastWarmupPTS = nil; displayLayer.sampleBufferRenderer.flush() }

    deinit {
        possibleObservation?.invalidate()
        let layer = displayLayer; let synchronizer = engine?.clock.synchronizer
        Task { @MainActor in synchronizer?.removeRenderer(layer.sampleBufferRenderer, at: .invalid) { _ in } }
    }

    // MARK: AVPictureInPictureSampleBufferPlaybackDelegate
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor in playing ? self.engine?.play() : self.engine?.pause() }
    }
    nonisolated public func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        let d = MainActor.assumeIsolated { engine?.duration ?? 0 }
        return CMTimeRange(start: .zero, duration: CMTime(seconds: max(d, 0.1), preferredTimescale: 600))
    }
    nonisolated public func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool {
        MainActor.assumeIsolated { !(engine?.isPlaying ?? false) }
    }
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion: @escaping () -> Void) {
        Task { @MainActor in self.engine?.seek(by: skipInterval.seconds); completion() }
    }

    // MARK: AVPictureInPictureControllerDelegate
    nonisolated public func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.startRequested = false; self.isActive = true; self.onActiveChange?(true) }
    }
    nonisolated public func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in self.startRequested = false; self.isActive = false; self.onActiveChange?(false) }
    }
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        NSLog("PiP failed: \(error)")
        Task { @MainActor in self.startRequested = false; self.onFailure?(error.localizedDescription) }
    }
}
