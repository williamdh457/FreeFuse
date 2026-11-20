import CFFmpeg
import Foundation

public enum DeinterlaceMode: String, Sendable, CaseIterable {
    case off, yadif, bwdif, linear
}

/// libavfilter deinterlacer (Infuse: FCFFmpegDeinterlacer). Software frames use bwdif/yadif;
/// VideoToolbox frames use yadif_videotoolbox (Metal compute) so they never leave the GPU.
/// Field rate output (send_field) doubles 50i -> 50p, like Infuse's high quality modes.
final class Deinterlacer {
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var src: UnsafeMutablePointer<AVFilterContext>?
    private var sink: UnsafeMutablePointer<AVFilterContext>?
    private var key = ""
    let mode: DeinterlaceMode
    let timeBase: AVRational

    init(mode: DeinterlaceMode, timeBase: AVRational) { self.mode = mode; self.timeBase = timeBase }
    deinit { avfilter_graph_free(&graph) }

    /// Returns deinterlaced frames (0, 1 or 2) or the input frame when it is progressive / unsupported.
    func process(_ f: Frame) -> [Frame] {
        let fp = f.ptr.pointee
        guard mode != .off, fp.flags & AV_FRAME_FLAG_INTERLACED != 0 else { return [f.clone()] }
        let hw = AVPixelFormat(fp.format) == AV_PIX_FMT_VIDEOTOOLBOX
        let k = "\(fp.width)x\(fp.height)-\(fp.format)-\(hw)"
        if k != key || graph == nil {
            guard build(f, hw: hw) else { return [f.clone()] }
            key = k
        }
        guard av_buffersrc_add_frame_flags(src, f.ptr, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)) >= 0 else { return [f.clone()] }
        var out: [Frame] = []
        while true {
            let o = Frame()
            if av_buffersink_get_frame(sink, o.ptr) < 0 { break }
            o.ptr.pointee.flags &= ~AV_FRAME_FLAG_INTERLACED
            // field-rate output uses a halved time base: map back to the stream time base
            let stb = av_buffersink_get_time_base(sink)
            if o.ptr.pointee.pts != AV_NOPTS { o.ptr.pointee.pts = av_rescale_q(o.ptr.pointee.pts, stb, timeBase) }
            o.ptr.pointee.best_effort_timestamp = o.ptr.pointee.pts
            if o.ptr.pointee.duration > 0 { o.ptr.pointee.duration = av_rescale_q(o.ptr.pointee.duration, stb, timeBase) }
            out.append(o)
        }
        return out
    }

    func reset() { avfilter_graph_free(&graph); key = "" }

    private func build(_ f: Frame, hw: Bool) -> Bool {
        avfilter_graph_free(&graph)
        graph = avfilter_graph_alloc()
        let fp = f.ptr.pointee
        let swFmt = hw ? AV_PIX_FMT_VIDEOTOOLBOX : AVPixelFormat(fp.format)
        let args = "video_size=\(fp.width)x\(fp.height):pix_fmt=\(swFmt.rawValue):time_base=\(timeBase.num)/\(timeBase.den):pixel_aspect=\(max(1, fp.sample_aspect_ratio.num))/\(max(1, fp.sample_aspect_ratio.den))"
        guard avfilter_graph_create_filter(&src, avfilter_get_by_name("buffer"), "in", args, nil, graph) >= 0 else { return false }
        if hw, let hwf = fp.hw_frames_ctx {
            let par = av_buffersrc_parameters_alloc()!
            par.pointee.hw_frames_ctx = hwf
            av_buffersrc_parameters_set(src, par)
            av_free(par)
        }
        guard avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", nil, nil, graph) >= 0 else { return false }
        let filterName: String
        switch (mode, hw) {
        case (_, true): filterName = "yadif_videotoolbox=mode=send_field:parity=auto:deint=interlaced"
        case (.bwdif, false): filterName = "bwdif=mode=send_field:parity=auto:deint=interlaced"
        case (.linear, false): filterName = "yadif=mode=send_frame:parity=auto:deint=interlaced"
        default: filterName = "yadif=mode=send_field:parity=auto:deint=interlaced"
        }
        var inputs = avfilter_inout_alloc(), outputs = avfilter_inout_alloc()
        outputs!.pointee.name = av_strdup("in"); outputs!.pointee.filter_ctx = src; outputs!.pointee.pad_idx = 0; outputs!.pointee.next = nil
        inputs!.pointee.name = av_strdup("out"); inputs!.pointee.filter_ctx = sink; inputs!.pointee.pad_idx = 0; inputs!.pointee.next = nil
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        guard avfilter_graph_parse_ptr(graph, filterName, &inputs, &outputs, nil) >= 0,
              avfilter_graph_config(graph, nil) >= 0 else { avfilter_graph_free(&graph); return false }
        return true
    }
}
