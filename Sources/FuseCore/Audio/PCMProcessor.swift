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
        if settings.normalize { filters.append("loudnorm=I=-16:TP=-1.5:LRA=11:linear=false") }
        if settings.limiter || settings.nightMode { filters.append("alimiter=limit=0.98:level=false:latency=true") }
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

public struct AudioProcessingSettings: Sendable, Equatable {
    public var gain: Float = 1
    public var centerMixLevel: Double = 0.7071
    public var lfeMixLevel: Double = 0
    public var centerBoostDB: Double = 0
    public var normalize = false
    public var nightMode = false
    public var limiter = true
    public init() {}
    var requiresPCM: Bool { gain > 1 || normalize || nightMode || centerBoostDB != 0 || centerMixLevel != 0.7071 || lfeMixLevel != 0 }
}
