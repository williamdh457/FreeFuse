import AudioToolbox
import CFFmpeg
import Foundation

public final class AudioFrame: @unchecked Sendable {
    public let data: Data          // float32 interleaved
    public let sampleRate: Int
    public let channels: Int
    public let pts: Double
    public let serial: Int
    public let channelLabels: [AudioChannelLabel]
    public var sampleCount: Int { data.count / (4 * channels) }
    public var duration: Double { Double(sampleCount) / Double(sampleRate) }
    init(data: Data, sampleRate: Int, channels: Int, pts: Double, serial: Int, channelLabels: [AudioChannelLabel] = []) {
        self.data = data; self.sampleRate = sampleRate; self.channels = channels; self.pts = pts; self.serial = serial; self.channelLabels = channelLabels
    }
}

public struct AudioOutputFormat: Equatable, Sendable {
    public var sampleRate: Int
    public var channels: Int
}

/// Decodes audio packets to float32 interleaved PCM, optionally through an avfilter graph.
public final class AudioDecoder: @unchecked Sendable {
    public let streamIndex: Int
    public let output = FrameQueue<AudioFrame>(capacity: 48)
    private let input: PacketQueue
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private var swr: OpaquePointer?
    private var swrIn: (fmt: Int32, rate: Int32, layout: AVChannelLayout)?
    private var thread: Thread?
    private let lifecycleLock = NSLock()
    private var storedRunning = false
    private var running: Bool {
        get { lifecycleLock.lock(); defer { lifecycleLock.unlock() }; return storedRunning }
        set { lifecycleLock.lock(); storedRunning = newValue; lifecycleLock.unlock() }
    }
    private let timeBase: AVRational
    private let startTime: Double
    private var serial = 0
    private let lock = NSLock()
    private var dropBefore: Double?
    private var pendingTarget: (t: Double, minSerial: Int)?
    public private(set) var outFormat: AudioOutputFormat
    public let filters: AudioFilterChain
    public private(set) var codecName = ""
    private let processor = PCMProcessor()
    private let errorLock = NSLock()
    private var storedFailure: Error?
    public private(set) var failure: Error? {
        get { errorLock.lock(); defer { errorLock.unlock() }; return storedFailure }
        set { errorLock.lock(); storedFailure = newValue; errorLock.unlock() }
    }
    private var swrSettings = ""
    private var channelLabels: [AudioChannelLabel] = []
    private var outLayoutName = ""
    private var nextPts: Double?

    public init(demuxer: Demuxer, streamIndex: Int, maxChannels: Int = 2, filters: AudioFilterChain = AudioFilterChain()) throws {
        self.streamIndex = streamIndex
        self.filters = filters
        let st = demuxer.stream(streamIndex)
        timeBase = st.pointee.time_base
        let fs = demuxer.ctx!.pointee.start_time
        startTime = fs == AV_NOPTS ? 0 : Double(fs) / Double(AV_TIME_BASE)
        input = demuxer.queue(for: streamIndex)
        let par = st.pointee.codecpar!
        guard let codec = avcodec_find_decoder(par.pointee.codec_id) else { throw FFError(code: ff_averror(ENOSYS), context: "no audio decoder") }
        codecName = String(cString: codec.pointee.name)
        ctx = avcodec_alloc_context3(codec)
        try check(avcodec_parameters_to_context(ctx, par), "audio params")
        ctx!.pointee.pkt_timebase = timeBase
        try check(avcodec_open2(ctx, codec, nil), "audio open")
        let srcCh = Int(par.pointee.ch_layout.nb_channels)
        let rate = Int(par.pointee.sample_rate)
        outFormat = AudioOutputFormat(sampleRate: rate > 0 ? rate : 48000, channels: max(1, min(srcCh, maxChannels)))
        if outFormat.channels == 1 && maxChannels >= 2 { outFormat.channels = 2 }
        input.onFlush = { [weak self] s in self?.output.flush(serial: s) }
    }

    deinit { stop(); avcodec_free_context(&ctx); swr_free(&swr); if var previous = swrIn { av_channel_layout_uninit(&previous.layout) } }

    public func start() {
        running = true
        let t = Thread { [weak self] in self?.loop() }
        t.name = "fusecore.adec"; t.qualityOfService = .userInteractive
        thread = t; t.start()
    }

    public func stop() {
        running = false; output.abort()
        while let t = thread, t !== Thread.current, t.isExecuting { usleep(1000) }
        thread = nil
    }

    /// Applies `t` as drop-before target once the decoder sees a flush with serial >= minSerial.
    public func setSeekTarget(_ t: Double?, minSerial: Int) { lock.lock(); pendingTarget = t.map { ($0, minSerial) }; if t == nil { dropBefore = nil }; lock.unlock() }
    public var inputSerial: Int { input.serial }

    private func loop() {
        let frame = Frame()
        while running && failure == nil {
            guard let item = input.get(timeout: 0.1) else { continue }
            switch item {
            case .flush(let s):
                lock.lock(); if let p = pendingTarget, s >= p.minSerial { dropBefore = p.t; pendingTarget = nil } else { dropBefore = nil }; lock.unlock()
                avcodec_flush_buffers(ctx); serial = s; nextPts = nil
                processor.reset(); swr_free(&swr); if var previous = swrIn { av_channel_layout_uninit(&previous.layout) }; swrIn = nil
                output.flush(serial: s)
            case .eof(let s):
                guard s == serial else { continue }
                let status = avcodec_send_packet(ctx, nil)
                if status < 0 && status != FFError.eof && status != FFError.eagain { failure = FFError(code: status, context: "audio drain packet"); return }
                drain(frame)
                if failure != nil { return }
                for (data, pts) in processor.finish() { emit(data, pts: pts) }
                output.putEOF(serial: serial); avcodec_flush_buffers(ctx)
            case .packet(let p, let s):
                guard s == serial else { continue }
                var status = avcodec_send_packet(ctx, p.ptr)
                if status == FFError.eagain { drain(frame); status = avcodec_send_packet(ctx, p.ptr) }
                if status < 0 { failure = FFError(code: status, context: "audio send packet"); return }
                drain(frame)
            }
        }
    }

    private func drain(_ frame: Frame) {
        while running {
            let status = avcodec_receive_frame(ctx, frame.ptr)
            if status == FFError.eagain || status == FFError.eof { return }
            if status < 0 { failure = FFError(code: status, context: "audio receive frame"); return }
            do { try process(frame) }
            catch { failure = error; av_frame_unref(frame.ptr); return }
            av_frame_unref(frame.ptr)
        }
    }

    private func ensureSwr(_ f: UnsafeMutablePointer<AVFrame>, settings: AudioProcessingSettings) throws {
        let fp = f.pointee
        guard fp.sample_rate > 0, fp.nb_samples > 0, fp.ch_layout.nb_channels > 0 else {
            throw FFError(code: -1, context: "invalid decoded audio format")
        }
        guard settings.centerMixLevel.isFinite, settings.lfeMixLevel.isFinite,
              settings.gain.isFinite, settings.centerBoostDB.isFinite else {
            throw FFError(code: -1, context: "non-finite audio processing setting")
        }
        let settingsKey = "\(settings.centerMixLevel)/\(settings.lfeMixLevel)"
        if settingsKey == swrSettings, let s = swrIn, s.fmt == fp.format, s.rate == fp.sample_rate,
           withUnsafePointer(to: s.layout, { a in withUnsafePointer(to: fp.ch_layout) { b in av_channel_layout_compare(a, b) == 0 } }) { return }
        swr_free(&swr)
        swrSettings = settingsKey
        if var previous = swrIn { av_channel_layout_uninit(&previous.layout) }; swrIn = nil
        var inLayout = fp.ch_layout
        var outLayout = AVChannelLayout()
        if Int(inLayout.nb_channels) == outFormat.channels && inLayout.order == AV_CHANNEL_ORDER_NATIVE {
            av_channel_layout_copy(&outLayout, &inLayout)
        } else {
            av_channel_layout_default(&outLayout, Int32(outFormat.channels))
        }
        defer { av_channel_layout_uninit(&outLayout) }
        var layoutBuf = [CChar](repeating: 0, count: 128)
        av_channel_layout_describe(&outLayout, &layoutBuf, layoutBuf.count)
        outLayoutName = String(cString: layoutBuf)
        channelLabels = AudioChannelMapping.labels(for: outLayout)
        try check(swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, Int32(outFormat.sampleRate),
                            &inLayout, AVSampleFormat(fp.format), fp.sample_rate, 0, nil), "audio resampler allocation")
        // dialog-friendly downmix: keep center level
        try check(av_opt_set_double(UnsafeMutableRawPointer(swr), "center_mix_level", settings.centerMixLevel, 0), "audio center mix")
        try check(av_opt_set_double(UnsafeMutableRawPointer(swr), "lfe_mix_level", settings.lfeMixLevel, 0), "audio LFE mix")
        try check(swr_init(swr), "audio resampler initialization")
        var copy = AVChannelLayout(); try check(av_channel_layout_copy(&copy, &inLayout), "audio channel layout")
        swrIn = (fp.format, fp.sample_rate, copy)
    }

    private func process(_ f: Frame) throws {
        let settings = filters.settings
        try ensureSwr(f.ptr, settings: settings)
        let inSamples = Int(f.ptr.pointee.nb_samples)
        let required = swr_get_out_samples(swr, Int32(inSamples))
        try check(required, "audio resampler output size")
        let maxOut = Int(required) + 32
        guard maxOut <= 384000 * 2, f.ptr.pointee.extended_data != nil else {
            throw FFError(code: -1, context: "invalid audio resampler buffer size")
        }
        var data = Data(count: maxOut * outFormat.channels * 4)
        let got: Int32 = data.withUnsafeMutableBytes { raw in
            var outPtr: UnsafeMutablePointer<UInt8>? = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return withUnsafeMutablePointer(to: &outPtr) { op in
                f.ptr.withMemoryRebound(to: AVFrame.self, capacity: 1) { fr in
                    let ext = fr.pointee.extended_data!
                    return ext.withMemoryRebound(to: UnsafePointer<UInt8>?.self, capacity: 8) { inp in
                        swr_convert(swr, op, Int32(maxOut), inp, Int32(inSamples))
                    }
                }
            }
        }
        try check(got, "audio resampler conversion")
        guard got > 0 else { return }
        data.count = Int(got) * outFormat.channels * 4
        var ts = f.ptr.pointee.best_effort_timestamp
        if ts == AV_NOPTS { ts = f.ptr.pointee.pts }
        var pts = seconds(ts, timeBase).map { $0 - startTime } ?? (nextPts ?? 0)
        if let np = nextPts, abs(np - pts) < 0.03 { pts = np }  // keep continuous timeline
        let dur = Double(got) / Double(outFormat.sampleRate)
        nextPts = pts + dur
        if settings.requiresPCM {
            for (processed, time) in try processor.process(data, rate: outFormat.sampleRate, channels: outFormat.channels, pts: pts, settings: settings, layoutName: outLayoutName) { emit(processed, pts: time) }
        } else { emit(data, pts: pts) }
    }

    private func emit(_ source: Data, pts time: Double) {
        var data = source; var pts = time
        let dur = Double(data.count / (4 * outFormat.channels)) / Double(outFormat.sampleRate)
        lock.lock(); let target = dropBefore; lock.unlock()
        if let target {
            if pts + dur <= target { return }
            lock.lock(); dropBefore = nil; lock.unlock()
            if pts < target {  // trim leading samples for sample-accurate seek
                let skip = Int((target - pts) * Double(outFormat.sampleRate)) * outFormat.channels * 4
                if skip < data.count { data.removeFirst(skip); pts = target }
            }
        }
        output.put(AudioFrame(data: data, sampleRate: outFormat.sampleRate, channels: outFormat.channels, pts: pts, serial: serial, channelLabels: channelLabels), serial: serial)
    }
}

enum AudioChannelMapping {
    static func labels(for layout: AVChannelLayout) -> [AudioChannelLabel] {
        let labels: [AVChannel: AudioChannelLabel] = [AV_CHAN_FRONT_LEFT: kAudioChannelLabel_Left, AV_CHAN_FRONT_RIGHT: kAudioChannelLabel_Right,
            AV_CHAN_FRONT_CENTER: kAudioChannelLabel_Center, AV_CHAN_LOW_FREQUENCY: kAudioChannelLabel_LFEScreen,
            AV_CHAN_BACK_LEFT: layout.nb_channels >= 7 ? kAudioChannelLabel_RearSurroundLeft : kAudioChannelLabel_LeftSurround,
            AV_CHAN_BACK_RIGHT: layout.nb_channels >= 7 ? kAudioChannelLabel_RearSurroundRight : kAudioChannelLabel_RightSurround,
            AV_CHAN_SIDE_LEFT: kAudioChannelLabel_LeftSurround, AV_CHAN_SIDE_RIGHT: kAudioChannelLabel_RightSurround,
            AV_CHAN_BACK_CENTER: kAudioChannelLabel_CenterSurround]
        return (0..<Int(layout.nb_channels)).map { index in
            withUnsafePointer(to: layout) { labels[av_channel_layout_channel_from_index($0, UInt32(index))] ?? kAudioChannelLabel_Discrete_0 + UInt32(index) }
        }
    }
}
