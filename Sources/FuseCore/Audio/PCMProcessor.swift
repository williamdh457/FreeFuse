import CFFmpeg
import CoreAudio
import Foundation

struct PCMProcessedBlock {
    let data: Data
    let pts: Double
    let channels: Int
    let channelLabels: [AudioChannelLabel]
}

/// Timestamped filters; the sink provides output PTS including latency compensation.
final class PCMProcessor {
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var source: UnsafeMutablePointer<AVFilterContext>?
    private var sink: UnsafeMutablePointer<AVFilterContext>?
    private var key = ""
    private var channels = 2
    deinit { reset() }
    func reset() { avfilter_graph_free(&graph); source = nil; sink = nil; key = "" }

    func process(_ data: Data, rate: Int, channels: Int, pts: Double, settings: AudioProcessingSettings,
                 layoutName overrideLayout: String? = nil, replayGainDB: Double = 0, forceLimiter: Bool = false) throws -> [(Data, Double)] {
        try processBlocks(data, rate: rate, channels: channels, pts: pts, settings: settings,
                          layoutName: overrideLayout, replayGainDB: replayGainDB, forceLimiter: forceLimiter)
            .map { ($0.data, $0.pts) }
    }

    func processBlocks(_ data: Data, rate: Int, channels: Int, pts: Double, settings: AudioProcessingSettings,
                       layoutName overrideLayout: String? = nil, replayGainDB: Double = 0, forceLimiter: Bool = false) throws -> [PCMProcessedBlock] {
        var inLayout = AVChannelLayout()
        if let overrideLayout, !overrideLayout.isEmpty, av_channel_layout_from_string(&inLayout, overrideLayout) >= 0 {
            // keep native layout (e.g. 5.1(back) vs 5.1(side))
        } else {
            av_channel_layout_default(&inLayout, Int32(channels))
        }
        defer { av_channel_layout_uninit(&inLayout) }
        var inDesc = [CChar](repeating: 0, count: 128)
        av_channel_layout_describe(&inLayout, &inDesc, inDesc.count)
        let inLayoutName = String(cString: inDesc)

        let downmixToStereo = (settings.headphoneSurround != .off || settings.channelMixMode != .normal) && channels > 2
        let outChannels = downmixToStereo ? 2 : channels
        self.channels = outChannels
        var outLayout = AVChannelLayout()
        if downmixToStereo {
            av_channel_layout_default(&outLayout, 2)
        } else {
            av_channel_layout_copy(&outLayout, &inLayout)
        }
        defer { av_channel_layout_uninit(&outLayout) }
        var outDesc = [CChar](repeating: 0, count: 128)
        av_channel_layout_describe(&outLayout, &outDesc, outDesc.count)
        let outLayoutName = String(cString: outDesc)

        let clampedRG = replayGainDB.isFinite ? min(12.0, max(-24.0, replayGainDB)) : 0.0
        let totalGain = Double(settings.gain) * pow(10.0, clampedRG / 20.0)
        var filters = ["volume=\(totalGain)"]
        let centerIndex = av_channel_layout_index_from_channel(&inLayout, AV_CHAN_FRONT_CENTER)
        if settings.centerBoostDB != 0, centerIndex >= 0 {
            let boost = pow(10, settings.centerBoostDB / 20)
            filters.append("pan=\(inLayoutName)|" + (0..<channels).map { "c\($0)=\($0 == centerIndex ? boost : 1)*c\($0)" }.joined(separator: "|"))
        }
        if settings.nightMode {
            // link=maximum keeps all surround channels compressed together so explosions never shift the soundstage.
            filters.append("acompressor=threshold=-20dB:ratio=4:attack=15:release=250:makeup=2:link=maximum")
        }
        if !settings.equalizer.isFlat {
            let posix = Locale(identifier: "en_US_POSIX")
            for (freq, db) in zip(AudioEqualizer.frequencies, settings.equalizer.normalizedBands) where abs(db) >= 0.05 {
                let fStr = String(format: "%.2f", locale: posix, freq)
                let gStr = String(format: "%.2f", locale: posix, db)
                filters.append("equalizer=f=\(fStr):t=q:w=1.41:g=\(gStr)")
            }
        }
        if downmixToStereo {
            filters.append("aformat=sample_fmts=flt:sample_rates=\(rate):channel_layouts=stereo")
        }
        if settings.headphoneSurround != .off && outChannels == 2 {
            filters.append(contentsOf: Self.headphoneSurroundFilterStrings(for: settings.headphoneSurround))
        }
        if let mixFilter = Self.channelMixFilterString(for: settings.channelMixMode, channels: outChannels) {
            filters.append(mixFilter)
        }
        if settings.normalize { filters.append("loudnorm=I=-16:TP=-1.5:LRA=11:linear=false") }
        let applyLimiter = forceLimiter || settings.limiter || settings.nightMode || !settings.equalizer.isFlat
        if applyLimiter {
            filters.append("alimiter=limit=0.98:level=false:latency=true")
        }
        filters.append("aformat=sample_fmts=flt:sample_rates=\(rate):channel_layouts=\(outLayoutName)")
        let chain = filters.joined(separator: ",")
        let next = "\(rate)/\(channels)/\(inLayoutName)/\(chain)"
        if next != key {
            reset(); graph = avfilter_graph_alloc()
            try check(avfilter_graph_create_filter(&source, avfilter_get_by_name("abuffer"), "in",
                "time_base=1/\(rate):sample_rate=\(rate):sample_fmt=flt:channel_layout=\(inLayoutName)", nil, graph), "audio filter input")
            try check(avfilter_graph_create_filter(&sink, avfilter_get_by_name("abuffersink"), "out", nil, nil, graph), "audio filter output")
            var inputs = avfilter_inout_alloc(), outputs = avfilter_inout_alloc()
            defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
            outputs!.pointee.name = av_strdup("in"); outputs!.pointee.filter_ctx = source
            inputs!.pointee.name = av_strdup("out"); inputs!.pointee.filter_ctx = sink
            try check(avfilter_graph_parse_ptr(graph, chain, &inputs, &outputs, nil), "audio filter chain")
            try check(avfilter_graph_config(graph, nil), "audio filter configure")
            key = next
        }
        let frame = Frame()
        frame.ptr.pointee.format = AV_SAMPLE_FMT_FLT.rawValue
        frame.ptr.pointee.sample_rate = Int32(rate)
        frame.ptr.pointee.nb_samples = Int32(data.count / (4 * channels))
        frame.ptr.pointee.pts = Int64((pts * Double(rate)).rounded())
        av_channel_layout_copy(&frame.ptr.pointee.ch_layout, &inLayout)
        try check(av_frame_get_buffer(frame.ptr, 0), "audio filter frame")
        data.withUnsafeBytes { if let base = $0.baseAddress { memcpy(frame.ptr.pointee.data.0, base, data.count) } }
        try check(av_buffersrc_add_frame_flags(source, frame.ptr, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)), "audio filter push")
        return pullBlocks()
    }
    func finish() -> [(Data, Double)] { finishBlocks().map { ($0.data, $0.pts) } }
    func finishBlocks() -> [PCMProcessedBlock] { if source != nil { _ = av_buffersrc_add_frame_flags(source, nil, 0) }; return pullBlocks() }
    private func pullBlocks() -> [PCMProcessedBlock] {
        guard sink != nil else { return [] }
        var output: [PCMProcessedBlock] = []
        while true {
            let frame = Frame()
            if av_buffersink_get_frame(sink, frame.ptr) < 0 { break }
            let value = frame.ptr.pointee
            let frameChannels = max(1, Int(value.ch_layout.nb_channels))
            let labels: [AudioChannelLabel]
            if frameChannels == 1 {
                labels = [kAudioChannelLabel_Mono]
            } else if frameChannels == 2 {
                labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right]
            } else {
                labels = AudioChannelMapping.labels(for: value.ch_layout)
            }
            if let data = value.data.0 {
                let pts = seconds(value.pts, av_buffersink_get_time_base(sink)) ?? 0
                output.append(PCMProcessedBlock(
                    data: Data(bytes: data, count: Int(value.nb_samples) * frameChannels * 4),
                    pts: pts,
                    channels: frameChannels,
                    channelLabels: labels.count == frameChannels ? labels : []
                ))
            }
        }
        return output
    }

    static func headphoneSurroundFilterStrings(
        for mode: HeadphoneSurroundMode,
        hasBS2B: Bool = avfilter_get_by_name("bs2b") != nil,
        hasCrossfeed: Bool = avfilter_get_by_name("crossfeed") != nil,
        hasHaas: Bool = avfilter_get_by_name("haas") != nil
    ) -> [String] {
        switch mode {
        case .off:
            return []
        case .naturalCrossfeed:
            if hasCrossfeed {
                return ["crossfeed=strength=0.35:range=0.6:slope=0.5:level_in=0.9:level_out=1.0"]
            }
            return ["pan=stereo|c0=0.82*c0+0.18*c1|c1=0.82*c1+0.18*c0"]
        case .cinemaBinaural:
            if hasBS2B {
                return ["bs2b=profile=jmeier"]
            }
            if hasCrossfeed && hasHaas {
                return [
                    "crossfeed=strength=0.65:range=0.8:slope=0.35:level_in=0.85:level_out=1.0",
                    "haas=side_gain=1.15:left_delay=2.05:right_delay=2.12:level_in=0.95:level_out=1.0"
                ]
            }
            if hasCrossfeed {
                return ["crossfeed=strength=0.65:range=0.8:slope=0.35:level_in=0.85:level_out=1.0"]
            }
            return ["pan=stereo|c0=0.76*c0+0.24*c1|c1=0.76*c1+0.24*c0"]
        }
    }

    static func channelMixFilterString(for mode: AudioChannelMixMode, channels: Int) -> String? {
        guard channels == 2 else { return nil }
        switch mode {
        case .normal:
            return nil
        case .mono:
            return "pan=stereo|c0=0.5*c0+0.5*c1|c1=0.5*c0+0.5*c1"
        case .leftOnly:
            return "pan=stereo|c0=c0|c1=c0"
        case .rightOnly:
            return "pan=stereo|c0=c1|c1=c1"
        case .swapLR:
            return "pan=stereo|c0=c1|c1=c0"
        }
    }
}

public enum ReplayGainMode: String, Codable, Sendable, CaseIterable {
    case off, track, album

    public var title: String {
        switch self {
        case .off: return "关"
        case .track: return "按曲目"
        case .album: return "按专辑"
        }
    }
}

public struct AudioEqualizer: Equatable, Sendable, Codable {
    public static let frequencies: [Double] = [31.25, 62.5, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    public static let bandLabels: [String] = ["31", "62", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]

    public enum Preset: String, CaseIterable, Sendable, Codable {
        case flat, cinema, voice, bassBoost, trebleBoost, lateNight, rock, pop, classical

        public var title: String {
            switch self {
            case .flat: "平坦"
            case .cinema: "影院"
            case .voice: "人声"
            case .bassBoost: "低音增强"
            case .trebleBoost: "高音增强"
            case .lateNight: "深夜"
            case .rock: "摇滚"
            case .pop: "流行"
            case .classical: "古典"
            }
        }

        public var bands: [Double] {
            switch self {
            case .flat:        [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
            case .cinema:      [4, 3, 2, 0, -1, 0, 1, 3, 4, 3]
            case .voice:       [-3, -2, -1, 1, 3, 4, 4, 2, 0, -1]
            case .bassBoost:   [6, 5, 4, 2, 0, 0, 0, 0, 0, 0]
            case .trebleBoost: [0, 0, 0, 0, 0, 1, 2, 4, 5, 6]
            case .lateNight:   [-4, -2, 0, 2, 3, 3, 2, 1, -1, -2]
            case .rock:        [5, 4, 2, 0, -1, 0, 2, 4, 5, 5]
            case .pop:         [-1, 1, 3, 4, 2, 0, -1, 1, 2, 3]
            case .classical:   [3, 2, 1, 0, 0, 0, 1, 2, 3, 4]
            }
        }
    }

    public var bands: [Double]

    public init(bands: [Double] = Array(repeating: 0, count: 10)) {
        self.bands = Self.normalize(bands)
    }

    public init(preset: Preset) {
        self.bands = preset.bands
    }

    public var normalizedBands: [Double] { Self.normalize(bands) }

    public var isFlat: Bool { normalizedBands.allSatisfy { abs($0) < 0.05 } }

    public static func normalize(_ input: [Double]) -> [Double] {
        (0..<10).map { i in
            let v = i < input.count ? input[i] : 0
            return v.isFinite ? min(12, max(-12, v)) : 0
        }
    }
}

public struct AudioProcessingSettings: Sendable, Equatable {
    public var gain: Float = 1
    /// ITU-R BS.775 center downmix coefficient (-3 dB = 0.70710678).
    public var centerMixLevel: Double = 0.7071
    /// ITU-R BS.775 surround downmix coefficient (-3 dB = 0.70710678).
    public var surroundMixLevel: Double = 0.7071
    public var lfeMixLevel: Double = 0
    /// Peak-safe matrix normalization (`rematrix_maxval = 1.0`) when downmixing multichannel to stereo/fewer channels
    /// (matches Infuse "Downmix Volume: Normalized" and mpv `--audio-normalize-downmix=yes`).
    public var normalizeDownmix = false
    public var centerBoostDB: Double = 0
    public var normalize = false
    public var nightMode = false
    public var replayGainMode: ReplayGainMode = .off
    public var equalizer = AudioEqualizer()
    public var headphoneSurround: HeadphoneSurroundMode = .off
    public var channelMixMode: AudioChannelMixMode = .normal
    public var limiter = true
    public init() {}
    /// Whether software DSP filters are required (disables compressed passthrough).
    /// Downmix-only parameters (`centerMixLevel`/`surroundMixLevel`/`lfeMixLevel`/`normalizeDownmix`)
    /// only apply when `AudioDecoder` actually downmixes, and must not suppress multichannel Atmos passthrough.
    var requiresPCM: Bool {
        gain > 1 || normalize || nightMode || !equalizer.isFlat || centerBoostDB != 0
            || headphoneSurround != .off || channelMixMode != .normal
    }
}
