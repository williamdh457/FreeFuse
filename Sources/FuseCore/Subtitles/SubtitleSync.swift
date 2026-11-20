import Accelerate
import CFFmpeg
import Foundation

/// One timed text cue from a subtitle file (only timing matters for synchronisation).
public struct SubtitleCue: Sendable, Equatable {
    public var start: Double
    public var end: Double
    public var text: String
    public init(start: Double, end: Double, text: String) { self.start = start; self.end = end; self.text = text }
}

/// Minimal timing parser for SRT / WebVTT / ASS / SSA files (styling is ignored).
public enum SubtitleFileParser {
    public static func cues(fromFile path: String) throws -> [SubtitleCue] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16)
            ?? String(decoding: data, as: UTF8.self)
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "ass" || ext == "ssa" ? ass(text) : srt(text)
    }

    /// SRT and WebVTT share "hh:mm:ss,mmm --> hh:mm:ss,mmm" timing lines.
    public static func srt(_ text: String) -> [SubtitleCue] {
        var out: [SubtitleCue] = []
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if let arrow = line.range(of: "-->") {
                let a = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                let b = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
                var body: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty { body.append(lines[i]); i += 1 }
                if let s = time(a), let e = time(b), e > s { out.append(SubtitleCue(start: s, end: e, text: body.joined(separator: "\n"))) }
            } else { i += 1 }
        }
        return out.sorted { $0.start < $1.start }
    }

    public static func ass(_ text: String) -> [SubtitleCue] {
        var out: [SubtitleCue] = []
        var startIndex = 1, endIndex = 2, textIndex = 9
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("format:") {
                let fields = line.dropFirst(7).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                startIndex = fields.firstIndex(of: "start") ?? startIndex
                endIndex = fields.firstIndex(of: "end") ?? endIndex
                textIndex = fields.firstIndex(of: "text") ?? textIndex
            } else if line.lowercased().hasPrefix("dialogue:") {
                let fields = line.dropFirst(9).split(separator: ",", maxSplits: textIndex, omittingEmptySubsequences: false).map(String.init)
                guard fields.count > max(startIndex, endIndex),
                      let s = time(fields[startIndex].trimmingCharacters(in: .whitespaces)),
                      let e = time(fields[endIndex].trimmingCharacters(in: .whitespaces)), e > s else { continue }
                out.append(SubtitleCue(start: s, end: e, text: fields.count > textIndex ? fields[textIndex] : ""))
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    /// "01:02:03,456", "01:02:03.45", "02:03.456" → seconds.
    static func time(_ s: String) -> Double? {
        let parts = s.replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard (2...3).contains(parts.count) else { return nil }
        var total = 0.0
        for p in parts { guard let v = Double(p) else { return nil }; total = total * 60 + v }
        return total
    }
}

/// Speech-activity track of a file's audio (Infuse-style "sync subtitles to audio").
/// Decodes one audio stream to 16 kHz mono and marks 10 ms frames whose energy stands out from the noise floor.
public enum SpeechActivity {
    public static let frameSeconds = 0.01

    public static func extract(url: String, options: OpenOptions = OpenOptions(), audioStream: Int? = nil,
                               maxSeconds: Double = 4 * 3600, cancellation: CancellationToken? = nil,
                               progress: ((Double) -> Void)? = nil) throws -> [Float] {
        var opts = options; opts.cancellationToken = cancellation ?? options.cancellationToken
        let demuxer = try Demuxer(url: url, options: opts)
        guard let fmt = demuxer.ctx else { throw FFError(code: -1, context: "no format context") }
        let index: Int32 = audioStream.map(Int32.init) ?? av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        guard index >= 0, Int(index) < Int(fmt.pointee.nb_streams) else { throw FFError(code: -1, context: "no audio stream") }
        for i in 0..<Int(fmt.pointee.nb_streams) where i != Int(index) { fmt.pointee.streams[i]!.pointee.discard = AVDISCARD_ALL }
        let stream = fmt.pointee.streams[Int(index)]!
        guard let codec = avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id) else { throw FFError(code: -1, context: "no audio decoder") }
        var ctx = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&ctx) }
        guard avcodec_parameters_to_context(ctx, stream.pointee.codecpar) >= 0, avcodec_open2(ctx, codec, nil) >= 0 else {
            throw FFError(code: -1, context: "audio decoder open failed")
        }
        let rate: Int32 = 16_000
        let hop = Int(Double(rate) * frameSeconds)
        var swr: OpaquePointer?
        defer { swr_free(&swr) }
        var energies: [Float] = []
        energies.reserveCapacity(Int(min(maxSeconds, demuxer.info.duration > 0 ? demuxer.info.duration : 7200) / frameSeconds))
        var pending: [Float] = []
        let duration = max(1, demuxer.info.duration)
        let tb = av_q2d(stream.pointee.time_base)
        var pkt = av_packet_alloc(); defer { av_packet_free(&pkt) }
        var frame = av_frame_alloc(); defer { av_frame_free(&frame) }
        var lastReport = 0.0

        func drain() {
            while avcodec_receive_frame(ctx, frame) >= 0 {
                if swr == nil {
                    var outLayout = AVChannelLayout(); av_channel_layout_default(&outLayout, 1)
                    var inLayout = frame!.pointee.ch_layout
                    swr_alloc_set_opts2(&swr, &outLayout, AV_SAMPLE_FMT_FLT, rate, &inLayout,
                                        AVSampleFormat(frame!.pointee.format), frame!.pointee.sample_rate, 0, nil)
                    swr_init(swr)
                }
                let inSamples = frame!.pointee.nb_samples
                let maxOut = Int(swr_get_out_samples(swr, inSamples)) + 32
                var out = [Float](repeating: 0, count: maxOut)
                let got: Int32 = out.withUnsafeMutableBufferPointer { buf in
                    var outPtr: UnsafeMutablePointer<UInt8>? = UnsafeMutableRawPointer(buf.baseAddress!).assumingMemoryBound(to: UInt8.self)
                    return withUnsafeMutablePointer(to: &outPtr) { op in
                        frame!.pointee.extended_data.withMemoryRebound(to: UnsafePointer<UInt8>?.self, capacity: 8) { inp in
                            swr_convert(swr, op, Int32(maxOut), inp, inSamples)
                        }
                    }
                }
                if got > 0 { pending.append(contentsOf: out[0..<Int(got)]) }
                var offset = 0
                while pending.count - offset >= hop {
                    var ms: Float = 0
                    pending.withUnsafeBufferPointer { vDSP_measqv($0.baseAddress! + offset, 1, &ms, vDSP_Length(hop)) }
                    energies.append(10 * log10(ms + 1e-10))
                    offset += hop
                }
                pending.removeFirst(offset)
                av_frame_unref(frame)
            }
        }

        while av_read_frame(fmt, pkt) >= 0 {
            defer { av_packet_unref(pkt) }
            if cancellation?.isCancelled == true { throw URLError(.cancelled) }
            guard pkt!.pointee.stream_index == index else { continue }
            if avcodec_send_packet(ctx, pkt) >= 0 { drain() }
            let t = Double(pkt!.pointee.pts == Int64.min ? 0 : pkt!.pointee.pts) * tb
            if t - lastReport > 30 { lastReport = t; progress?(min(1, t / duration)) }
            if Double(energies.count) * frameSeconds >= maxSeconds { break }
        }
        avcodec_send_packet(ctx, nil); drain()
        progress?(1)
        return classify(energies)
    }

    /// Adaptive threshold between the noise floor (20th pct) and loud speech (90th pct); returns 1 for voice, 0 otherwise.
    public static func classify(_ db: [Float]) -> [Float] {
        guard db.count > 10 else { return db.map { _ in 0 } }
        let sorted = db.sorted()
        let floor = sorted[sorted.count / 5], loud = sorted[sorted.count * 9 / 10]
        let threshold = floor + (loud - floor) * 0.45
        var out = db.map { $0 > threshold && $0 > -55 ? Float(1) : 0 }
        // Close 100 ms gaps between words so sentences read as continuous speech.
        var lastOn = -1000
        for i in out.indices where out[i] == 1 {
            if i - lastOn > 1 && i - lastOn <= 10 { for j in (lastOn + 1)..<i { out[j] = 1 } }
            lastOn = i
        }
        return out
    }
}

/// Finds the subtitle delay that best lines cues up with detected speech (cross-correlation, coarse then fine).
public enum SubtitleAligner {
    public struct Result: Sendable, Equatable {
        /// Seconds to add to every cue (SubtitleOverlay.delay convention: positive = later).
        public var delay: Double
        /// 0…1: speech coverage of cue time after shifting.
        public var confidence: Double
        /// Coverage before shifting, for comparison.
        public var baseline: Double
    }

    public static func align(speech: [Float], cues: [SubtitleCue], frame: Double = SpeechActivity.frameSeconds,
                             maxShift: Double = 90) -> Result? {
        guard !cues.isEmpty, speech.count > 100 else { return nil }
        let n = speech.count
        var mask = [Float](repeating: 0, count: n)
        for c in cues {
            let a = max(0, Int(c.start / frame)), b = min(n, Int(c.end / frame))
            if a < b { for i in a..<b { mask[i] = 1 } }
        }
        guard mask.contains(1) else { return nil }
        // Coarse search at 100 ms.
        let factor = 10
        let speechCoarse = downsample(speech, factor), maskCoarse = downsample(mask, factor)
        let rangeCoarse = Int(maxShift / (frame * Double(factor)))
        let coarse = correlate(speechCoarse, maskCoarse, range: rangeCoarse)
        let coarseBest = coarse.indices.max { coarse[$0] < coarse[$1] }! - rangeCoarse
        // Fine search ±300 ms at 10 ms around the coarse optimum.
        var bestShift = coarseBest * factor, bestScore = -Float.infinity
        for s in (coarseBest * factor - 30)...(coarseBest * factor + 30) {
            let score = overlap(speech, mask, shift: s)
            if score > bestScore { bestScore = score; bestShift = s }
        }
        let total = mask.reduce(0, +)
        return Result(delay: Double(bestShift) * frame, confidence: Double(bestScore / total),
                      baseline: Double(overlap(speech, mask, shift: 0) / total))
    }

    static func downsample(_ x: [Float], _ f: Int) -> [Float] {
        stride(from: 0, to: x.count, by: f).map { i in x[i..<min(x.count, i + f)].reduce(0, +) / Float(f) }
    }

    /// score[k] = Σ mask[i] · (speech[i + k - range] − mean(speech)), k ∈ 0…2·range.
    static func correlate(_ speech: [Float], _ mask: [Float], range: Int) -> [Float] {
        var mean: Float = 0
        vDSP_meanv(speech, 1, &mean, vDSP_Length(speech.count))
        let centered = speech.map { $0 - mean }
        let padded = [Float](repeating: 0, count: range) + centered + [Float](repeating: 0, count: range + mask.count)
        let outCount = 2 * range + 1
        var result = [Float](repeating: 0, count: outCount)
        vDSP_conv(padded, 1, mask, 1, &result, 1, vDSP_Length(outCount), vDSP_Length(mask.count))
        return result
    }

    /// Speech frames covered by cue time when cues are delayed by `shift` frames.
    static func overlap(_ speech: [Float], _ mask: [Float], shift: Int) -> Float {
        var sum: Float = 0
        for i in mask.indices where mask[i] > 0 {
            let j = i + shift
            if j >= 0 && j < speech.count { sum += speech[j] * mask[i] }
        }
        return sum
    }
}
