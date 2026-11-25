import CFFmpeg
import Foundation
import VideoToolbox

public struct DecoderStats: Sendable {
    public var decodedFrames = 0
    public var droppedFrames = 0
    public var decoderName = ""
    public var hardware = false
    /// Hardware decode errors recovered in place (session reset + resume at keyframe) without leaving hardware.
    public var recoveredErrors = 0
    public var deinterlacing = false
}

/// libavcodec video decoder with VideoToolbox hwaccel and software fallback.
public final class VideoDecoder: @unchecked Sendable {
    static let debug = ProcessInfo.processInfo.environment["FC_DEBUG"] != nil
    public let streamIndex: Int
    public let output: FrameQueue<VideoFrame>
    private let input: PacketQueue
    private var native: NativeVTDecoder?
    public var dolbyVisionFELEnabled: Bool = true {
        didSet { native?.dolbyVisionFELEnabled = dolbyVisionFELEnabled }
    }
    private let preference: DecoderPreference
    private let diagnosticsLock = NSLock()
    private var storedFailure: Error?
    public private(set) var failure: Error? {
        get { diagnosticsLock.lock(); defer { diagnosticsLock.unlock() }; return storedFailure }
        set { diagnosticsLock.lock(); storedFailure = newValue; diagnosticsLock.unlock() }
    }
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private var hwDevice: UnsafeMutablePointer<AVBufferRef>?
    private var thread: Thread?
    private let lifecycleLock = NSLock()
    private var storedRunning = false
    private var running: Bool {
        get { lifecycleLock.lock(); defer { lifecycleLock.unlock() }; return storedRunning }
        set { lifecycleLock.lock(); storedRunning = newValue; lifecycleLock.unlock() }
    }
    private let timeBase: AVRational
    private let startTime: Double
    private var streamColor: ColorInfo
    private let rotation: Int
    private let streamStereo3D: Stereo3DMode
    private let streamStereo3DPacking: Stereo3DPacking
    private let lock = NSLock()
    private var dropBefore: Double?
    private var pendingTarget: (t: Double, minSerial: Int)?
    private var captionTimeline: ClosedCaptionTimeline?
    private var serial = 0
    private var storedStats = DecoderStats()
    public private(set) var stats: DecoderStats {
        get { diagnosticsLock.lock(); defer { diagnosticsLock.unlock() }; return storedStats }
        set { diagnosticsLock.lock(); storedStats = newValue; diagnosticsLock.unlock() }
    }
    /// Skip decoding of non-reference frames (software decoding falling behind). Infuse: FCDecoderFrameSkipMode.
    private var storedSkip = false
    public var skipNonReference: Bool {
        get { lifecycleLock.lock(); defer { lifecycleLock.unlock() }; return storedSkip }
        set { lifecycleLock.lock(); storedSkip = newValue; lifecycleLock.unlock() }
    }
    public var frameFilter: ((Frame) -> [Frame])?
    private var deinterlacer: Deinterlacer?
    public let streamFPS: Double
    /// Changing the mode takes effect on the next decoded frame.
    public var deinterlaceMode: DeinterlaceMode = .bwdif {
        didSet { lock.lock(); deinterlacer = nil; lock.unlock() }
    }

    public static func prerollTargetFrames(forFPS fps: Double) -> Int {
        let safeFPS = (fps.isFinite && fps > 0) ? fps : 24.0
        let boundedFPS = min(1000.0, max(1.0, safeFPS))
        return min(16, max(4, Int((boundedFPS * 0.25).rounded(.up))))
    }

    public init(demuxer: Demuxer, streamIndex: Int, preferHardware: Bool = true, capacity: Int? = nil, preference: DecoderPreference = .automatic, deinterlaceMode: DeinterlaceMode = .bwdif) throws {
        self.streamIndex = streamIndex
        self.preference = preferHardware ? preference : .software
        let st = demuxer.stream(streamIndex)
        let streamInfo = demuxer.info.streams[streamIndex]
        let fps = (streamInfo.frameRate.isFinite && streamInfo.frameRate > 0) ? streamInfo.frameRate : 24.0
        self.streamFPS = fps
        self.deinterlaceMode = deinterlaceMode
        timeBase = st.pointee.time_base
        let fs = demuxer.ctx!.pointee.start_time
        startTime = fs == AV_NOPTS ? 0 : Double(fs) / Double(AV_TIME_BASE)
        streamColor = streamInfo.color
        rotation = streamInfo.clockwiseRotation
        streamStereo3D = streamInfo.stereo3D
        streamStereo3DPacking = streamInfo.stereo3DPacking
        input = demuxer.queue(for: streamIndex)
        let resolvedCapacity: Int
        if let capacity {
            resolvedCapacity = max(4, capacity)
        } else {
            let boundedFPS = min(1000.0, max(1.0, fps))
            let target = Int((boundedFPS * 0.5).rounded(.up))
            let maxCap = streamInfo.width > 2560 ? 24 : 32
            resolvedCapacity = min(maxCap, max(12, target))
        }
        output = FrameQueue(capacity: resolvedCapacity)
        input.onFlush = { [weak self] s in self?.output.flush(serial: s) }
        let par = st.pointee.codecpar!
        let codecID = par.pointee.codec_id
        if self.preference != .software && ProcessInfo.processInfo.environment["FC_LEGACY_VT"] != "1" {
            do {
                native = try NativeVTDecoder(demuxer: demuxer, streamIndex: streamIndex)
                stats.decoderName = "native VideoToolbox"; stats.hardware = native!.hardware
                return
            } catch {
                if self.preference == .nativeVT { throw error }
            }
        }

        var codec = avcodec_find_decoder(codecID)
        var useHW = ProcessInfo.processInfo.environment["FC_LEGACY_VT"] == "1" && preferHardware && VideoDecoder.hardwareSupported(codecID, profile: par.pointee.profile, bitDepth: streamColor.bitDepth)
        if codecID == AV_CODEC_ID_AV1 {
            // native "av1" decoder is the one that supports the VideoToolbox hwaccel; dav1d for software
            codec = useHW ? (avcodec_find_decoder_by_name("av1") ?? codec) : (avcodec_find_decoder_by_name("libdav1d") ?? codec)
        }
        guard let codec else { throw FFError(code: ff_averror(ENOSYS), context: "no decoder") }
        try open(codec: codec, par: par, hw: useHW)
        if useHW && hwDevice == nil { useHW = false }
        stats.decoderName = String(cString: codec.pointee.name) + (useHW ? " (VideoToolbox)" : "")
        stats.hardware = useHW
    }

    static func hardwareSupported(_ id: AVCodecID, profile: Int32, bitDepth: Int) -> Bool {
        switch id {
        case AV_CODEC_ID_H264: return bitDepth <= 8 && VTIsHardwareDecodeSupported(kCMVideoCodecType_H264)
        case AV_CODEC_ID_HEVC: return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        case AV_CODEC_ID_VP9: return VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9)
        case AV_CODEC_ID_AV1: return VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        case AV_CODEC_ID_PRORES: return true
        case AV_CODEC_ID_MPEG2VIDEO, AV_CODEC_ID_MPEG4: return false
        default: return false
        }
    }

    private func open(codec: UnsafePointer<AVCodec>, par: UnsafeMutablePointer<AVCodecParameters>, hw: Bool) throws {
        ctx = avcodec_alloc_context3(codec)
        try check(avcodec_parameters_to_context(ctx, par), "params_to_context")
        ctx!.pointee.pkt_timebase = timeBase
        ctx!.pointee.thread_count = 0
        ctx!.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
        if hw {
            var dev: UnsafeMutablePointer<AVBufferRef>?
            if av_hwdevice_ctx_create(&dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0 {
                hwDevice = dev
                ctx!.pointee.hw_device_ctx = av_buffer_ref(dev)
                ctx!.pointee.extra_hw_frames = 4
                ctx!.pointee.thread_count = 1
            }
        }
        var opts: OpaquePointer?
        av_dict_set(&opts, "threads", hwDevice != nil ? "1" : "auto", 0)
        let r = avcodec_open2(ctx, codec, &opts)
        av_dict_free(&opts)
        try check(r, "avcodec_open2")
    }

    deinit {
        stop()
        avcodec_free_context(&ctx)
        av_buffer_unref(&hwDevice)
    }

    public func start() {
        running = true
        let t = Thread { [weak self] in self?.loop() }
        t.name = "fusecore.vdec"; t.qualityOfService = .userInteractive
        thread = t; t.start()
    }

    public func stop() {
        running = false
        output.abort()
        while let t = thread, t !== Thread.current, t.isExecuting { usleep(1000) }
        thread = nil
    }

    /// Frames with pts before `t` are discarded after the next flush (accurate seek).
    /// Applies `t` as drop-before target once the decoder sees a flush with serial >= minSerial.
    public func setSeekTarget(_ t: Double?, minSerial: Int) {
        lock.withLock {
            pendingTarget = t.map { ($0, minSerial) }
            if t == nil { dropBefore = nil }
            captionTimeline?.reset(minimumSerial: minSerial)
        }
    }

    func setClosedCaptions(_ selection: ClosedCaptionSelection) {
        lock.withLock { captionTimeline = selection == .off ? nil : ClosedCaptionTimeline(selection: selection) }
    }

    func ingestCaptionPreroll(_ items: [(time: Double, data: Data)], serial: Int) {
        let timeline = lock.withLock { captionTimeline }
        timeline?.addPreroll(items, serial: serial)
    }

    func captionPresentation(at time: Double) -> CaptionPresentation {
        let timeline = lock.withLock { captionTimeline }
        return timeline?.presentation(at: time) ?? .empty
    }
    public var inputSerial: Int { input.serial }

    private func loop() {
        if native != nil { nativeLoop(); return }
        let frame = Frame()
        while running {
            autoreleasepool {
                guard let item = input.get(timeout: 0.1) else { return }
                switch item {
                case .flush(let s):
                    deinterlacer?.reset()
                    lock.lock(); if let p = pendingTarget, s >= p.minSerial { dropBefore = p.t; pendingTarget = nil } else { dropBefore = nil }; lock.unlock()
                    avcodec_flush_buffers(ctx)
                    serial = s
                    output.flush(serial: s)
                case .eof(let s):
                    guard s == serial else { return }
                    avcodec_send_packet(ctx, nil)
                    drain(frame)
                    lock.lock()
                    let d = deinterlacer
                    lock.unlock()
                    if let d {
                        for f in d.flush() { emit(f) }
                        d.reset()
                    }
                    output.putEOF(serial: serial)
                    avcodec_flush_buffers(ctx)
                case .packet(let p, let s):
                    guard s == serial else { return }
                    ctx?.pointee.skip_frame = skipNonReference ? AVDISCARD_NONREF : AVDISCARD_DEFAULT
                    var r = avcodec_send_packet(ctx, p.ptr)
                    if r == FFError.eagain { drain(frame); r = avcodec_send_packet(ctx, p.ptr) }
                    drain(frame)
                }
            }
        }
    }

    /// Hardware decode errors caused by damaged data (e.g. kVTVideoDecoderBadDataErr) are local: reset the session
    /// and resume at the next keyframe, as mature players do. Only repeated failures (3 within 10 s of media time)
    /// are treated as a real incompatibility and surfaced so the engine can switch to software decoding.
    private func nativeLoop() {
        var waitingForKeyframe = false
        var recentErrors: [Double] = []
        var lastPTS = 0.0
        while running {
            var shouldReturn = false
            autoreleasepool {
                guard let item = input.get(timeout: 0.05) else { return }
                do {
                    switch item {
                    case .flush(let s):
                        lock.lock(); deinterlacer?.reset(); lock.unlock()
                        try native?.reset(); serial = s; output.flush(serial: s); waitingForKeyframe = false
                        lock.lock(); if let p = pendingTarget, s >= p.minSerial { dropBefore = p.t; pendingTarget = nil } else { dropBefore = nil }; lock.unlock()
                    case .packet(let p, let s):
                        guard s == serial else { return }
                        if waitingForKeyframe {
                            guard p.ptr.pointee.flags & AV_PKT_FLAG_KEY != 0 else { return }
                            waitingForKeyframe = false
                        }
                        if p.ptr.pointee.pts != AV_NOPTS, let t = seconds(p.ptr.pointee.pts, timeBase) { lastPTS = t }
                        for frame in try native!.submit(p, serial: s) {
                            for out in processNativeFrame(frame) { emitNative(out) }
                        }
                    case .eof(let s):
                        if s == serial {
                            for frame in try native!.drain() {
                                for out in processNativeFrame(frame) { emitNative(out) }
                            }
                            lock.lock(); let d = deinterlacer; lock.unlock()
                            if let d {
                                for out in d.flushVideoFrames() { emitNative(out) }
                            }
                            output.putEOF(serial: s)
                        }
                    }
                } catch {
                    recentErrors = recentErrors.filter { lastPTS - $0 < 10 } + [lastPTS]
                    if recentErrors.count < 3, (try? native?.reset()) != nil {
                        lock.lock(); deinterlacer?.reset(); lock.unlock()
                        stats.recoveredErrors += 1
                        NSLog("FuseCore: hardware decode error near %.2fs (%@); reset, resuming at next keyframe", lastPTS, "\(error)")
                        waitingForKeyframe = true
                        return
                    }
                    failure = error; output.putEOF(serial: serial); shouldReturn = true
                }
            }
            if shouldReturn { return }
        }
        autoreleasepool {
            native?.invalidate()
        }
    }

    private func processNativeFrame(_ frame: VideoFrame) -> [VideoFrame] {
        if let captions = frame.captionTriplets {
            let timeline = lock.withLock { captionTimeline }
            timeline?.add(captions, time: frame.pts, serial: frame.serial)
        }
        lock.lock()
        let mode = deinterlaceMode
        if frame.isInterlaced && mode != .off {
            if deinterlacer == nil {
                deinterlacer = Deinterlacer(mode: mode, timeBase: AVRational(num: 1, den: 90000))
            }
            let d = deinterlacer!
            lock.unlock()
            let out = d.process(videoFrame: frame)
            if out.contains(where: { !$0.isInterlaced }) || out.isEmpty {
                stats.deinterlacing = true
            }
            return out
        }
        lock.unlock()
        return [frame]
    }

    private func emitNative(_ frame: VideoFrame) {
        lock.lock(); let target = dropBefore; lock.unlock()
        if let target {
            if frame.pts + frame.duration <= target + 0.0005 { return }
            lock.lock(); dropBefore = nil; lock.unlock()
        }
        stats.decodedFrames += 1
        output.put(frame, serial: frame.serial)
    }

    private func drain(_ frame: Frame) {
        while running {
            let r = avcodec_receive_frame(ctx, frame.ptr)
            if r < 0 { return }
            if let timeline = lock.withLock({ captionTimeline }),
               let side = av_frame_get_side_data(frame.ptr, AV_FRAME_DATA_A53_CC)?.pointee,
               (3...192).contains(Int(side.size)), let bytes = side.data {
                let info = frame.ptr.pointee
                let timestamp = info.best_effort_timestamp == AV_NOPTS ? info.pts : info.best_effort_timestamp
                if let time = seconds(timestamp, timeBase) {
                    timeline.add(Data(bytes: bytes, count: side.size), time: time - startTime, serial: serial)
                }
            }
            var outs: [Frame]
            if let ff = frameFilter { outs = ff(frame) }
            else if frame.ptr.pointee.flags & AV_FRAME_FLAG_INTERLACED != 0 && deinterlaceMode != .off {
                lock.lock()
                if deinterlacer == nil { deinterlacer = Deinterlacer(mode: deinterlaceMode, timeBase: timeBase) }
                let d = deinterlacer!
                lock.unlock()
                outs = d.process(frame)
                stats.deinterlacing = true
            } else { outs = [frame.clone()] }
            av_frame_unref(frame.ptr)
            for f in outs { emit(f) }
        }
    }

    private func emit(_ f: Frame) {
        let fp = f.ptr.pointee
        var ts = fp.best_effort_timestamp
        if ts == AV_NOPTS { ts = fp.pts }
        let pts = (seconds(ts, timeBase) ?? 0) - startTime
        var dur = seconds(fp.duration, timeBase) ?? 0
        if dur <= 0 { dur = ctx!.pointee.framerate.num > 0 ? 1 / ctx!.pointee.framerate.double : 1.0 / 24 }
        lock.lock(); let target = dropBefore; lock.unlock()
        if let target {
            if pts + dur <= target + 0.0005 { return }   // keep the frame whose interval contains target
            lock.lock(); dropBefore = nil; lock.unlock()
        }
        stats.decodedFrames += 1
        if VideoDecoder.debug && stats.decodedFrames < 16 { NSLog("vdec pts=%.4f dur=%.4f ts=%lld", pts, dur, ts) }
        let vf = VideoFrame(frame: f, pts: pts, duration: dur, serial: serial, streamColor: streamColor, rotation: rotation, streamStereo3D: streamStereo3D, streamStereo3DPacking: streamStereo3DPacking)
        output.put(vf, serial: serial)
    }
}
