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

public struct AudioReplayGainInfo: Sendable, Equatable {
    public var trackGainDB: Double?
    public var albumGainDB: Double?
    public var trackPeak: Double?
    public var albumPeak: Double?

    /// Returns `(gainDB, peak)` for `mode`, capping positive ReplayGain against known peak to avoid clipping.
    public func resolved(for mode: ReplayGainMode) -> (gainDB: Double, peak: Double?) {
        let rawGain: Double?
        let peak: Double?
        switch mode {
        case .off: return (0, nil)
        case .track:
            if let g = trackGainDB { rawGain = g; peak = trackPeak }
            else { rawGain = albumGainDB; peak = albumPeak }
        case .album:
            if let g = albumGainDB { rawGain = g; peak = albumPeak }
            else { rawGain = trackGainDB; peak = trackPeak }
        }
        guard var gain = rawGain, gain.isFinite else { return (0, nil) }
        gain = min(12.0, max(-24.0, gain))
        if let p = peak, p.isFinite, p > 0 {
            let maxSafeDB = -20.0 * log10(p)
            if gain > maxSafeDB { gain = maxSafeDB }
        }
        return (gain, peak)
    }

    public func effectiveGainDB(for mode: ReplayGainMode) -> Double { resolved(for: mode).gainDB }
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
    public private(set) var replayGain = AudioReplayGainInfo()
    private let processor = PCMProcessor()
    private let errorLock = NSLock()
    private var storedFailure: Error?
    public private(set) var failure: Error? {
        get { errorLock.lock(); defer { errorLock.unlock() }; return storedFailure }
        set { errorLock.lock(); storedFailure = newValue; errorLock.unlock() }
    }
    private var swrSettings = ""
    private var isDownmixing = false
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
        var opts: OpaquePointer?
        defer { av_dict_free(&opts) }
        // Disable FFmpeg's hidden default Dolby DRC (drc_scale=1.0) on AC-3/E-AC-3 so PCM decode preserves
        // full studio dynamic range matching Infuse, mpv (ad-lavc-ac3drc=0), Kodi, and passthrough.
        if par.pointee.codec_id == AV_CODEC_ID_AC3 || par.pointee.codec_id == AV_CODEC_ID_EAC3 {
            av_dict_set(&opts, "drc_scale", "0", 0)
        }
        try check(avcodec_open2(ctx, codec, &opts), "audio open")
        replayGain = Self.parseReplayGain(stream: st, containerMeta: demuxer.ctx?.pointee.metadata)
        let srcCh = Int(par.pointee.ch_layout.nb_channels)
        let rawRate = Int(par.pointee.sample_rate)
        let safeRate = Self.clampOutputSampleRate(rawRate > 0 ? rawRate : 48000)
        outFormat = AudioOutputFormat(sampleRate: safeRate, channels: max(1, min(srcCh, maxChannels)))
        if outFormat.channels == 1 && maxChannels >= 2 { outFormat.channels = 2 }
        input.onFlush = { [weak self] s in self?.output.flush(serial: s) }
    }

    /// Ensures ultra-high sample rates (e.g. DSD256 705.6 kHz / 768 kHz) are cleanly integer-decimated
    /// to CoreAudio's 384 kHz ceiling instead of failing buffer validation.
    static func clampOutputSampleRate(_ rate: Int) -> Int {
        guard rate > 0 else { return 48000 }
        var r = rate
        while r > 384000 { r /= 2 }
        return max(8000, r)
    }

    static func parseReplayGain(stream: UnsafeMutablePointer<AVStream>, containerMeta: OpaquePointer?) -> AudioReplayGainInfo {
        var info = AudioReplayGainInfo()
        let par = stream.pointee.codecpar!
        if let sd = av_packet_side_data_get(par.pointee.coded_side_data, par.pointee.nb_coded_side_data, AV_PKT_DATA_REPLAYGAIN),
           sd.pointee.size >= MemoryLayout<AVReplayGain>.size,
           let raw = sd.pointee.data {
            let rg = UnsafeRawPointer(raw).assumingMemoryBound(to: AVReplayGain.self).pointee
            if rg.track_gain != Int32.min { info.trackGainDB = Double(rg.track_gain) / 100_000.0 }
            if rg.album_gain != Int32.min { info.albumGainDB = Double(rg.album_gain) / 100_000.0 }
            if rg.track_peak > 0 { info.trackPeak = Double(rg.track_peak) / 100_000.0 }
            if rg.album_peak > 0 { info.albumPeak = Double(rg.album_peak) / 100_000.0 }
        }
        func parseDB(_ text: String?) -> Double? {
            guard let text else { return nil }
            let cleaned = text.lowercased().replacingOccurrences(of: "db", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let v = Double(cleaned), v.isFinite else { return nil }
            return v
        }
        func parsePeak(_ text: String?) -> Double? {
            guard let text, let v = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite, v > 0 else { return nil }
            return v
        }
        func parseOpusR128(_ text: String?) -> Double? {
            // RFC 7845 §5.2: R128_*_GAIN is a signed 16-bit integer in Q7.8 dB relative to -23 LUFS;
            // +5 dB aligns to ReplayGain -18 LUFS reference (valid only on Opus streams).
            guard par.pointee.codec_id == AV_CODEC_ID_OPUS,
                  let text,
                  let q78 = Int16(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            return Double(q78) / 256.0 + 5.0
        }
        func tag(_ dict: OpaquePointer?, _ key: String) -> String? {
            guard let dict, let e = av_dict_get(dict, key, nil, 0), let v = e.pointee.value else { return nil }
            return String(cString: v)
        }
        let sMeta = stream.pointee.metadata
        if info.trackGainDB == nil {
            info.trackGainDB = parseDB(tag(sMeta, "REPLAYGAIN_TRACK_GAIN"))
                ?? parseDB(tag(containerMeta, "REPLAYGAIN_TRACK_GAIN"))
                ?? parseOpusR128(tag(sMeta, "R128_TRACK_GAIN"))
                ?? parseOpusR128(tag(containerMeta, "R128_TRACK_GAIN"))
        }
        if info.albumGainDB == nil {
            info.albumGainDB = parseDB(tag(sMeta, "REPLAYGAIN_ALBUM_GAIN"))
                ?? parseDB(tag(containerMeta, "REPLAYGAIN_ALBUM_GAIN"))
                ?? parseOpusR128(tag(sMeta, "R128_ALBUM_GAIN"))
                ?? parseOpusR128(tag(containerMeta, "R128_ALBUM_GAIN"))
        }
        if info.trackPeak == nil {
            info.trackPeak = parsePeak(tag(sMeta, "REPLAYGAIN_TRACK_PEAK"))
                ?? parsePeak(tag(containerMeta, "REPLAYGAIN_TRACK_PEAK"))
        }
        if info.albumPeak == nil {
            info.albumPeak = parsePeak(tag(sMeta, "REPLAYGAIN_ALBUM_PEAK"))
                ?? parsePeak(tag(containerMeta, "REPLAYGAIN_ALBUM_PEAK"))
        }
        return info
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
                do { try flushResampler() } catch { failure = error; return }
                for block in processor.finishBlocks() {
                    emit(block.data, pts: block.pts, channels: block.channels, channelLabels: block.channelLabels)
                }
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
        guard settings.centerMixLevel.isFinite, settings.surroundMixLevel.isFinite, settings.lfeMixLevel.isFinite,
              settings.gain.isFinite, settings.centerBoostDB.isFinite else {
            throw FFError(code: -1, context: "non-finite audio processing setting")
        }
        let settingsKey = "\(settings.centerMixLevel)/\(settings.surroundMixLevel)/\(settings.lfeMixLevel)/\(settings.normalizeDownmix)"
        if settingsKey == swrSettings, let s = swrIn, s.fmt == fp.format, s.rate == fp.sample_rate,
           withUnsafePointer(to: s.layout, { a in withUnsafePointer(to: fp.ch_layout) { b in av_channel_layout_compare(a, b) == 0 } }) { return }
        swr_free(&swr)
        swrSettings = settingsKey
        if var previous = swrIn { av_channel_layout_uninit(&previous.layout) }; swrIn = nil
        var inLayout = fp.ch_layout
        var outLayout = AVChannelLayout()
        if Int(inLayout.nb_channels) == outFormat.channels && inLayout.order != AV_CHANNEL_ORDER_UNSPEC {
            av_channel_layout_copy(&outLayout, &inLayout)
        } else {
            av_channel_layout_default(&outLayout, Int32(outFormat.channels))
        }
        defer { av_channel_layout_uninit(&outLayout) }
        isDownmixing = inLayout.nb_channels > outLayout.nb_channels
        var layoutBuf = [CChar](repeating: 0, count: 128)
        av_channel_layout_describe(&outLayout, &layoutBuf, layoutBuf.count)
        outLayoutName = String(cString: layoutBuf)
        channelLabels = AudioChannelMapping.labels(for: outLayout)
        try check(swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, Int32(outFormat.sampleRate),
                            &inLayout, AVSampleFormat(fp.format), fp.sample_rate, 0, nil), "audio resampler allocation")
        // ITU-R BS.775 downmix coefficients; normalize matrix peak when requested to prevent digital clipping.
        try check(av_opt_set_double(UnsafeMutableRawPointer(swr), "center_mix_level", settings.centerMixLevel, 0), "audio center mix")
        try check(av_opt_set_double(UnsafeMutableRawPointer(swr), "surround_mix_level", settings.surroundMixLevel, 0), "audio surround mix")
        try check(av_opt_set_double(UnsafeMutableRawPointer(swr), "lfe_mix_level", settings.lfeMixLevel, 0), "audio LFE mix")
        if isDownmixing && settings.normalizeDownmix {
            try check(av_opt_set_double(UnsafeMutableRawPointer(swr), "rematrix_maxval", 1.0, 0), "audio downmix normalize")
        }
        if Int(fp.sample_rate) != outFormat.sampleRate {
            // High-precision Kaiser-windowed sinc resampling when sample rates differ.
            _ = av_opt_set_int(UnsafeMutableRawPointer(swr), "filter_size", 32, 0)
            _ = av_opt_set_int(UnsafeMutableRawPointer(swr), "phase_shift", 10, 0)
            _ = av_opt_set_double(UnsafeMutableRawPointer(swr), "cutoff", 0.97, 0)
        }
        try check(swr_init(swr), "audio resampler initialization")
        var copy = AVChannelLayout(); try check(av_channel_layout_copy(&copy, &inLayout), "audio channel layout")
        swrIn = (fp.format, fp.sample_rate, copy)
    }

    private func flushResampler() throws {
        guard let swr else { return }
        let delayed = swr_get_out_samples(swr, 0)
        guard delayed > 0 else { return }
        let maxOut = min(Int(delayed) + 64, 384000 * 2)
        var data = Data(count: maxOut * outFormat.channels * 4)
        let got: Int32 = data.withUnsafeMutableBytes { raw in
            var outPtr: UnsafeMutablePointer<UInt8>? = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            return withUnsafeMutablePointer(to: &outPtr) { op in
                swr_convert(swr, op, Int32(maxOut), nil, 0)
            }
        }
        guard got > 0 else { return }
        data.count = Int(got) * outFormat.channels * 4
        let pts = nextPts ?? 0
        nextPts = pts + Double(got) / Double(outFormat.sampleRate)
        let settings = filters.settings
        let (rgDB, rgPeak) = replayGain.resolved(for: settings.replayGainMode)
        let needsDownmixLimiter = isDownmixing && !settings.normalizeDownmix && settings.limiter
        let rgNeedsLimiter = rgDB > 0.05 && rgPeak == nil && settings.limiter
        if settings.requiresPCM || abs(rgDB) >= 0.05 || needsDownmixLimiter {
            for block in try processor.processBlocks(data, rate: outFormat.sampleRate, channels: outFormat.channels,
                                                     pts: pts, settings: settings, layoutName: outLayoutName,
                                                     replayGainDB: rgDB, forceLimiter: needsDownmixLimiter || rgNeedsLimiter) {
                emit(block.data, pts: block.pts, channels: block.channels, channelLabels: block.channelLabels)
            }
        } else {
            processor.reset()
            emit(data, pts: pts)
        }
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
        let (rgDB, rgPeak) = replayGain.resolved(for: settings.replayGainMode)
        let needsDownmixLimiter = isDownmixing && !settings.normalizeDownmix && settings.limiter
        let rgNeedsLimiter = rgDB > 0.05 && rgPeak == nil && settings.limiter
        if settings.requiresPCM || abs(rgDB) >= 0.05 || needsDownmixLimiter {
            for block in try processor.processBlocks(data, rate: outFormat.sampleRate, channels: outFormat.channels,
                                                     pts: pts, settings: settings, layoutName: outLayoutName,
                                                     replayGainDB: rgDB, forceLimiter: needsDownmixLimiter || rgNeedsLimiter) {
                emit(block.data, pts: block.pts, channels: block.channels, channelLabels: block.channelLabels)
            }
        } else {
            processor.reset()
            emit(data, pts: pts)
        }
    }

    private func emit(
        _ source: Data,
        pts time: Double,
        channels overrideChannels: Int? = nil,
        channelLabels overrideLabels: [AudioChannelLabel]? = nil
    ) {
        var data = source; var pts = time
        let outCh = max(1, overrideChannels ?? outFormat.channels)
        let outLabels = overrideLabels ?? channelLabels
        let dur = Double(data.count / (4 * outCh)) / Double(outFormat.sampleRate)
        lock.lock(); let target = dropBefore; lock.unlock()
        if let target {
            if pts + dur <= target { return }
            lock.lock(); dropBefore = nil; lock.unlock()
            if pts < target {  // trim leading samples for sample-accurate seek
                let skip = Int((target - pts) * Double(outFormat.sampleRate)) * outCh * 4
                if skip < data.count { data.removeFirst(skip); pts = target }
            }
        }
        output.put(AudioFrame(data: data, sampleRate: outFormat.sampleRate, channels: outCh, pts: pts, serial: serial, channelLabels: outLabels), serial: serial)
    }
}

enum AudioChannelMapping {
    static func labels(for layout: AVChannelLayout) -> [AudioChannelLabel] {
        // Distinguish back surround (Rls/Rrs) vs side surround (Ls/Rs) based on actual side-channel presence
        // rather than total channel count (so 5.1.2 with height channels still maps BL/BR to Ls/Rs).
        let hasSideSurround = withUnsafePointer(to: layout) { ptr in
            av_channel_layout_index_from_channel(ptr, AV_CHAN_SIDE_LEFT) >= 0
                || av_channel_layout_index_from_channel(ptr, AV_CHAN_SIDE_RIGHT) >= 0
        }
        let labels: [AVChannel: AudioChannelLabel] = [
            AV_CHAN_FRONT_LEFT: kAudioChannelLabel_Left,
            AV_CHAN_FRONT_RIGHT: kAudioChannelLabel_Right,
            AV_CHAN_FRONT_CENTER: kAudioChannelLabel_Center,
            AV_CHAN_LOW_FREQUENCY: kAudioChannelLabel_LFEScreen,
            AV_CHAN_BACK_LEFT: hasSideSurround ? kAudioChannelLabel_RearSurroundLeft : kAudioChannelLabel_LeftSurround,
            AV_CHAN_BACK_RIGHT: hasSideSurround ? kAudioChannelLabel_RearSurroundRight : kAudioChannelLabel_RightSurround,
            AV_CHAN_FRONT_LEFT_OF_CENTER: kAudioChannelLabel_LeftCenter,
            AV_CHAN_FRONT_RIGHT_OF_CENTER: kAudioChannelLabel_RightCenter,
            AV_CHAN_BACK_CENTER: kAudioChannelLabel_CenterSurround,
            AV_CHAN_SIDE_LEFT: kAudioChannelLabel_LeftSurround,
            AV_CHAN_SIDE_RIGHT: kAudioChannelLabel_RightSurround,
            AV_CHAN_TOP_CENTER: kAudioChannelLabel_TopCenterSurround,
            AV_CHAN_TOP_FRONT_LEFT: kAudioChannelLabel_VerticalHeightLeft,
            AV_CHAN_TOP_FRONT_CENTER: kAudioChannelLabel_VerticalHeightCenter,
            AV_CHAN_TOP_FRONT_RIGHT: kAudioChannelLabel_VerticalHeightRight,
            AV_CHAN_TOP_BACK_LEFT: kAudioChannelLabel_TopBackLeft,
            AV_CHAN_TOP_BACK_CENTER: kAudioChannelLabel_TopBackCenter,
            AV_CHAN_TOP_BACK_RIGHT: kAudioChannelLabel_TopBackRight,
            AV_CHAN_WIDE_LEFT: kAudioChannelLabel_LeftWide,
            AV_CHAN_WIDE_RIGHT: kAudioChannelLabel_RightWide,
            AV_CHAN_LOW_FREQUENCY_2: kAudioChannelLabel_LFE2,
            AV_CHAN_TOP_SIDE_LEFT: kAudioChannelLabel_LeftTopMiddle,
            AV_CHAN_TOP_SIDE_RIGHT: kAudioChannelLabel_RightTopMiddle,
        ]
        return (0..<Int(layout.nb_channels)).map { index in
            withUnsafePointer(to: layout) { labels[av_channel_layout_channel_from_index($0, UInt32(index))] ?? kAudioChannelLabel_Discrete_0 + UInt32(index) }
        }
    }
}
