import CFFmpeg
import Foundation

/// Timestamped filters; the sink provides output PTS including latency compensation.
final class PCMProcessor {
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var source: UnsafeMutablePointer<AVFilterContext>?
    private var sink: UnsafeMutablePointer<AVFilterContext>?
    private var key = ""
    private var channels = 2
    deinit { reset() }
    func reset() { avfilter_graph_free(&graph); source = nil; sink = nil; key = "" }

    func process(_ data: Data, rate: Int, channels: Int, pts: Double, settings: AudioProcessingSettings, layoutName overrideLayout: String? = nil) throws -> [(Data, Double)] {
        self.channels = channels
        var layout = AVChannelLayout()
        if let overrideLayout, !overrideLayout.isEmpty, av_channel_layout_from_string(&layout, overrideLayout) >= 0 {
            // keep native layout (e.g. 5.1(back) vs 5.1(side))
        } else {
            av_channel_layout_default(&layout, Int32(channels))
        }
        defer { av_channel_layout_uninit(&layout) }
        var description = [CChar](repeating: 0, count: 128)
        av_channel_layout_describe(&layout, &description, description.count)
        let layoutName = String(cString: description)
        var filters = ["volume=\(settings.gain)"]
        let centerIndex = av_channel_layout_index_from_channel(&layout, AV_CHAN_FRONT_CENTER)
        if settings.centerBoostDB != 0, centerIndex >= 0 {
            let boost = pow(10, settings.centerBoostDB / 20)
            filters.append("pan=\(layoutName)|" + (0..<channels).map { "c\($0)=\($0 == centerIndex ? boost : 1)*c\($0)" }.joined(separator: "|"))
        }
        if settings.nightMode {
            filters.append("acompressor=threshold=-20dB:ratio=4:attack=15:release=250:makeup=2")
        }
        if !settings.equalizer.isFlat {
            let posix = Locale(identifier: "en_US_POSIX")
            for (freq, db) in zip(AudioEqualizer.frequencies, settings.equalizer.normalizedBands) where abs(db) >= 0.05 {
                let fStr = String(format: "%.2f", locale: posix, freq)
                let gStr = String(format: "%.2f", locale: posix, db)
                filters.append("equalizer=f=\(fStr):t=q:w=1.41:g=\(gStr)")
            }
        }
        if settings.normalize { filters.append("loudnorm=I=-16:TP=-1.5:LRA=11:linear=false") }
        if settings.limiter || settings.nightMode || !settings.equalizer.isFlat { filters.append("alimiter=limit=0.98:level=false:latency=true") }
        filters.append("aformat=sample_fmts=flt:sample_rates=\(rate):channel_layouts=\(layoutName)")
        let chain = filters.joined(separator: ",")
        let next = "\(rate)/\(channels)/\(chain)"
        if next != key {
            reset(); graph = avfilter_graph_alloc()
            try check(avfilter_graph_create_filter(&source, avfilter_get_by_name("abuffer"), "in",
                "time_base=1/\(rate):sample_rate=\(rate):sample_fmt=flt:channel_layout=\(layoutName)", nil, graph), "audio filter input")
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
        av_channel_layout_copy(&frame.ptr.pointee.ch_layout, &layout)
        try check(av_frame_get_buffer(frame.ptr, 0), "audio filter frame")
        data.withUnsafeBytes { if let base = $0.baseAddress { memcpy(frame.ptr.pointee.data.0, base, data.count) } }
        try check(av_buffersrc_add_frame_flags(source, frame.ptr, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)), "audio filter push")
        return pull()
    }
    func finish() -> [(Data, Double)] { if source != nil { av_buffersrc_add_frame_flags(source, nil, 0) }; return pull() }
    private func pull() -> [(Data, Double)] {
        guard sink != nil else { return [] }
        var output: [(Data, Double)] = []
        while true {
            let frame = Frame()
            if av_buffersink_get_frame(sink, frame.ptr) < 0 { break }
            let value = frame.ptr.pointee
            if let data = value.data.0 {
                output.append((Data(bytes: data, count: Int(value.nb_samples) * channels * 4), seconds(value.pts, av_buffersink_get_time_base(sink)) ?? 0))
            }
        }
        return output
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
    public var centerMixLevel: Double = 0.7071
    public var lfeMixLevel: Double = 0
    public var centerBoostDB: Double = 0
    public var normalize = false
    public var nightMode = false
    public var equalizer = AudioEqualizer()
    public var limiter = true
    public init() {}
    var requiresPCM: Bool { gain > 1 || normalize || nightMode || !equalizer.isFlat || centerBoostDB != 0 || centerMixLevel != 0.7071 || lfeMixLevel != 0 }
}
