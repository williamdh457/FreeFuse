import CFFmpeg
import Foundation

/// Remuxes a source into fragmented-MP4 HLS on disk for AVPlayer / AirPlay (Infuse: TransmuxerDefault +
/// airPlayTransmuxingConfig). Video is copied (H.264 / HEVC only); AAC / AC-3 / E-AC-3 audio is copied,
/// anything else is transcoded to stereo AAC. Output starts at the keyframe at or before `start`; its t=0
/// maps to `startTime` on the source timeline. Production is throttled to stay `maxLeadSeconds` ahead of the
/// reported playback position, and segments far behind it are deleted, so disk use stays bounded.
public final class HLSTransmuxer: @unchecked Sendable {
    public struct Configuration: Sendable {
        public var segmentSeconds = 4
        public var maxLeadSeconds: Double = 90
        public var keepBehindSeconds: Double = 90
        public var audioBitRate: Int64 = 256_000
        public init() {}
    }

    public enum TransmuxError: Error, Equatable, CustomStringConvertible {
        case noVideo, unsupportedVideoCodec(String)
        public var description: String {
            switch self {
            case .noVideo: "没有视频轨"
            case .unsupportedVideoCodec(let c): "AirPlay 只能转发 H.264 / HEVC 视频（此片为 \(c)）"
            }
        }
    }

    public let directory: URL
    public var playlistURL: URL { directory.appendingPathComponent("index.m3u8") }
    public let configuration: Configuration
    /// Source-timeline seconds of output time 0 (known after the first video keyframe is written).
    public var startTime: Double { lock.lock(); defer { lock.unlock() }; return storedStart }
    public var failure: Error? { lock.lock(); defer { lock.unlock() }; return storedFailure }
    public var isFinished: Bool { lock.lock(); defer { lock.unlock() }; return finished }
    /// Output seconds written so far.
    public var producedSeconds: Double { lock.lock(); defer { lock.unlock() }; return produced }
    public let audioIsTranscoded: Bool

    private let demuxer: Demuxer
    private let requestedStart: Double
    private var oc: UnsafeMutablePointer<AVFormatContext>?
    private let videoIndex: Int32
    private let audioIndex: Int32?
    private var audio: AudioTranscoder?
    private let lock = NSCondition()
    private var stopFlag = false
    private var storedStart: Double
    private var storedFailure: Error?
    private var finished = false
    private var produced: Double = 0
    private var playbackPosition: Double = 0
    private var thread: Thread?
    private var headerWritten = false

    public init(url: String, options: OpenOptions, start: Double, directory: URL, configuration: Configuration = .init()) throws {
        self.directory = directory; self.configuration = configuration; requestedStart = max(0, start); storedStart = max(0, start)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        demuxer = try Demuxer(url: url, options: options)
        let ic = demuxer.ctx!
        let v = av_find_best_stream(ic, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard v >= 0 else { throw TransmuxError.noVideo }
        let vpar = ic.pointee.streams[Int(v)]!.pointee.codecpar!
        guard vpar.pointee.codec_id == AV_CODEC_ID_H264 || vpar.pointee.codec_id == AV_CODEC_ID_HEVC else {
            throw TransmuxError.unsupportedVideoCodec(String(cString: avcodec_get_name(vpar.pointee.codec_id)))
        }
        videoIndex = v
        let a = av_find_best_stream(ic, AVMEDIA_TYPE_AUDIO, -1, v, nil, 0)
        audioIndex = a >= 0 ? a : nil
        var transcode = false
        if let a = audioIndex {
            let id = ic.pointee.streams[Int(a)]!.pointee.codecpar.pointee.codec_id
            transcode = !(id == AV_CODEC_ID_AAC || id == AV_CODEC_ID_AC3 || id == AV_CODEC_ID_EAC3)
        }
        audioIsTranscoded = transcode
        try openOutput(ic, transcodeAudio: transcode)
    }

    deinit { stop(); closeOutput() }

    private func openOutput(_ ic: UnsafeMutablePointer<AVFormatContext>, transcodeAudio: Bool) throws {
        var out: UnsafeMutablePointer<AVFormatContext>?
        try check(avformat_alloc_output_context2(&out, nil, "hls", playlistURL.path), "alloc hls muxer")
        oc = out
        let vin = ic.pointee.streams[Int(videoIndex)]!
        let vs = avformat_new_stream(out, nil)!
        try check(avcodec_parameters_copy(vs.pointee.codecpar, vin.pointee.codecpar), "copy video parameters")
        // Apple players require hvc1 sample entries for HEVC in fMP4.
        vs.pointee.codecpar.pointee.codec_tag = vin.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC ? Self.fourcc("hvc1") : 0
        vs.pointee.time_base = vin.pointee.time_base
        if let a = audioIndex {
            let ain = ic.pointee.streams[Int(a)]!
            let asOut = avformat_new_stream(out, nil)!
            if transcodeAudio {
                let t = try AudioTranscoder(input: ain.pointee.codecpar, inputTimeBase: ain.pointee.time_base, bitRate: configuration.audioBitRate)
                try check(avcodec_parameters_from_context(asOut.pointee.codecpar, t.encoder), "audio encoder parameters")
                asOut.pointee.time_base = t.encoder.pointee.time_base
                audio = t
            } else {
                try check(avcodec_parameters_copy(asOut.pointee.codecpar, ain.pointee.codecpar), "copy audio parameters")
                asOut.pointee.codecpar.pointee.codec_tag = 0
                asOut.pointee.time_base = ain.pointee.time_base
            }
        }
        var opts: OpaquePointer?
        defer { av_dict_free(&opts) }
        av_dict_set(&opts, "hls_time", "\(configuration.segmentSeconds)", 0)
        av_dict_set(&opts, "hls_segment_type", "fmp4", 0)
        av_dict_set(&opts, "hls_playlist_type", "event", 0)
        av_dict_set(&opts, "hls_flags", "independent_segments+temp_file", 0)
        av_dict_set(&opts, "hls_fmp4_init_filename", "init.mp4", 0)
        av_dict_set(&opts, "hls_segment_filename", directory.appendingPathComponent("seg%05d.m4s").path, 0)
        av_dict_set(&opts, "hls_list_size", "0", 0)
        try check(avformat_write_header(out, &opts), "write HLS header")
        headerWritten = true
    }

    private func closeOutput() {
        guard let o = oc else { return }
        avformat_free_context(o); oc = nil
    }

    private static func fourcc(_ s: String) -> UInt32 {
        let b = Array(s.utf8); return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard thread == nil else { return }
        let t = Thread { [weak self] in self?.run() }
        t.name = "FreeFuse.HLSTransmuxer"; t.qualityOfService = .userInitiated
        thread = t; t.start()
    }

    public func stop() {
        lock.lock(); stopFlag = true; lock.broadcast(); lock.unlock()
        demuxer.stop()
    }

    /// Wait off the UI thread before deleting output files; the writer may still be closing a segment.
    public func waitUntilStopped(timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        lock.lock(); defer { lock.unlock() }
        while thread != nil, !finished, Date() < deadline { _ = lock.wait(until: min(deadline, Date().addingTimeInterval(0.1))) }
        return thread == nil || finished
    }

    /// Output-timeline position the receiver is playing (drives throttling and cleanup).
    public func updatePlaybackPosition(_ seconds: Double) {
        lock.lock(); playbackPosition = max(0, seconds); lock.broadcast(); lock.unlock()
    }

    /// Blocks until at least `seconds` of output exist (or the transmuxer ends / fails / times out).
    @discardableResult
    public func waitForOutput(seconds: Double, timeout: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        lock.lock(); defer { lock.unlock() }
        while produced < seconds, !finished, storedFailure == nil, !stopFlag, Date() < until { _ = lock.wait(until: min(until, Date().addingTimeInterval(0.1))) }
        return produced >= seconds || finished
    }

    /// Blocks until the playlist lists `count` finished segments (init.mp4 is complete by then), or the
    /// transmuxer ends / fails / times out. Receivers should only be handed the playlist after this.
    @discardableResult
    public func waitForSegments(_ count: Int, timeout: TimeInterval) -> Bool {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until {
            if let text = try? String(contentsOf: playlistURL, encoding: .utf8),
               text.components(separatedBy: "#EXTINF").count - 1 >= count || text.contains("#EXT-X-ENDLIST") { return true }
            lock.lock(); let over = finished || storedFailure != nil || stopFlag; lock.unlock()
            if over { return (try? String(contentsOf: playlistURL, encoding: .utf8))?.contains("#EXTINF") == true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func run() {
        do { try loop() } catch { lock.lock(); storedFailure = error; lock.unlock() }
        lock.lock(); finished = true; lock.broadcast(); lock.unlock()
    }

    private func loop() throws {
        guard let ic = demuxer.ctx, let oc else { return }
        if requestedStart > 0 {
            let ts = Int64(requestedStart * Double(AV_TIME_BASE))
            _ = avformat_seek_file(ic, -1, Int64.min, ts, ts, 0)
        }
        let vin = ic.pointee.streams[Int(videoIndex)]!
        let vtb = vin.pointee.time_base
        var startSeconds: Double?
        let pkt = av_packet_alloc()!
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        var lastCleanup = Date.distantPast
        while true {
            lock.lock()
            while !stopFlag, produced - playbackPosition > configuration.maxLeadSeconds { _ = lock.wait(until: Date().addingTimeInterval(0.25)) }
            let stopping = stopFlag; lock.unlock()
            if stopping { return }
            let r = av_read_frame(ic, pkt)
            if r == FFError.eof { break }
            if r < 0 { throw FFError(code: r, context: "read source") }
            defer { av_packet_unref(pkt) }
            let index = pkt.pointee.stream_index
            let inStream = ic.pointee.streams[Int(index)]!
            let tb = inStream.pointee.time_base
            let ts = pkt.pointee.pts != AV_NOPTS ? pkt.pointee.pts : pkt.pointee.dts
            if index == videoIndex {
                if startSeconds == nil {
                    guard pkt.pointee.flags & AV_PKT_FLAG_KEY != 0, ts != AV_NOPTS else { continue }
                    startSeconds = Double(ts) * vtb.double
                    lock.lock(); storedStart = startSeconds!; lock.unlock()
                }
                try write(pkt, from: tb, outIndex: 0, startSeconds: startSeconds!)
                if let s = seconds(ts, tb) { lock.lock(); produced = max(produced, s - startSeconds!); lock.broadcast(); lock.unlock() }
            } else if index == audioIndex, let startSeconds {
                guard let t = seconds(ts, tb), t >= startSeconds - 0.05 else { continue }
                if let audio {
                    for out in try audio.transcode(pkt, startSeconds: startSeconds) {
                        try writeEncoded(out, outIndex: 1)
                    }
                } else {
                    try write(pkt, from: tb, outIndex: 1, startSeconds: startSeconds)
                }
            }
            if Date().timeIntervalSince(lastCleanup) > 5 { lastCleanup = Date(); cleanupOldSegments() }
        }
        if let audio, let startSeconds { for out in try audio.flush(startSeconds: startSeconds) { try writeEncoded(out, outIndex: 1) } }
        try check(av_write_trailer(oc), "finish HLS")
        lock.lock(); produced = max(produced, produced); lock.unlock()
    }

    private func write(_ pkt: UnsafeMutablePointer<AVPacket>, from tb: AVRational, outIndex: Int32, startSeconds: Double) throws {
        guard let oc else { return }
        let offset = Int64((startSeconds / tb.double).rounded())
        if pkt.pointee.pts != AV_NOPTS { pkt.pointee.pts -= offset }
        if pkt.pointee.dts != AV_NOPTS { pkt.pointee.dts -= offset }
        pkt.pointee.stream_index = outIndex
        pkt.pointee.pos = -1
        av_packet_rescale_ts(pkt, tb, oc.pointee.streams[Int(outIndex)]!.pointee.time_base)
        try check(av_interleaved_write_frame(oc, pkt), "write HLS packet")
    }

    private func writeEncoded(_ out: Packet, outIndex: Int32) throws {
        guard let oc, let audio else { return }
        out.ptr.pointee.stream_index = outIndex
        av_packet_rescale_ts(out.ptr, audio.encoder.pointee.time_base, oc.pointee.streams[Int(outIndex)]!.pointee.time_base)
        try check(av_interleaved_write_frame(oc, out.ptr), "write HLS audio")
    }

    /// Deletes segments well behind the playback position (the playlist keeps naming them; receivers do not
    /// re-request old segments unless the user seeks back that far, which restarts the transmuxer instead).
    private func cleanupOldSegments() {
        lock.lock(); let position = playbackPosition; lock.unlock()
        let keepFrom = Int((position - configuration.keepBehindSeconds) / Double(configuration.segmentSeconds))
        guard keepFrom > 0, let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        for f in files where f.hasPrefix("seg") && f.hasSuffix(".m4s") {
            if let n = Int(f.dropFirst(3).dropLast(4)), n < keepFrom { try? FileManager.default.removeItem(at: directory.appendingPathComponent(f)) }
        }
    }
}

/// Decode → resample → AAC (stereo, 48 kHz) for audio codecs HLS/AirPlay cannot carry.
final class AudioTranscoder {
    let decoder: UnsafeMutablePointer<AVCodecContext>
    let encoder: UnsafeMutablePointer<AVCodecContext>
    private var swr: OpaquePointer?
    private let fifo: OpaquePointer
    private let inputTimeBase: AVRational
    private var nextPTS: Int64?
    private let frame = av_frame_alloc()!

    init(input: UnsafeMutablePointer<AVCodecParameters>, inputTimeBase: AVRational, bitRate: Int64) throws {
        self.inputTimeBase = inputTimeBase
        guard let dec = avcodec_find_decoder(input.pointee.codec_id), let d = avcodec_alloc_context3(dec) else { throw FFError(code: -1, context: "audio decoder") }
        decoder = d
        try check(avcodec_parameters_to_context(d, input), "audio decoder parameters")
        d.pointee.pkt_timebase = inputTimeBase
        try check(avcodec_open2(d, dec, nil), "open audio decoder")
        guard let enc = avcodec_find_encoder(AV_CODEC_ID_AAC), let e = avcodec_alloc_context3(enc) else { throw FFError(code: -1, context: "AAC encoder") }
        encoder = e
        e.pointee.sample_rate = 48000
        e.pointee.sample_fmt = AV_SAMPLE_FMT_FLTP
        av_channel_layout_default(&e.pointee.ch_layout, 2)
        e.pointee.bit_rate = bitRate
        e.pointee.time_base = AVRational(num: 1, den: 48000)
        e.pointee.flags |= AV_CODEC_FLAG_GLOBAL_HEADER
        try check(avcodec_open2(e, enc, nil), "open AAC encoder")
        fifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_FLTP, 2, 48000)
    }

    deinit {
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder; avcodec_free_context(&d)
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder; avcodec_free_context(&e)
        swr_free(&swr); av_audio_fifo_free(fifo)
        var f: UnsafeMutablePointer<AVFrame>? = frame; av_frame_free(&f)
    }

    func transcode(_ pkt: UnsafeMutablePointer<AVPacket>, startSeconds: Double) throws -> [Packet] {
        if nextPTS == nil, pkt.pointee.pts != AV_NOPTS {
            nextPTS = max(0, Int64(((Double(pkt.pointee.pts) * inputTimeBase.double - startSeconds) * 48000).rounded()))
        }
        guard avcodec_send_packet(decoder, pkt) >= 0 else { return [] }   // corrupt packet: skip, keep going
        try drainDecoder()
        return try encodeAvailable(final: false)
    }

    func flush(startSeconds: Double) throws -> [Packet] {
        avcodec_send_packet(decoder, nil)
        try drainDecoder()
        return try encodeAvailable(final: true)
    }

    private func drainDecoder() throws {
        while avcodec_receive_frame(decoder, frame) >= 0 {
            defer { av_frame_unref(frame) }
            if swr == nil {
                var layout = AVChannelLayout(); av_channel_layout_default(&layout, 2); defer { av_channel_layout_uninit(&layout) }
                try check(swr_alloc_set_opts2(&swr, &layout, AV_SAMPLE_FMT_FLTP, 48000,
                                              &frame.pointee.ch_layout, AVSampleFormat(frame.pointee.format), frame.pointee.sample_rate, 0, nil), "resampler")
                try check(swr_init(swr), "init resampler")
            }
            let outCount = swr_get_out_samples(swr, frame.pointee.nb_samples)
            guard outCount > 0 else { continue }
            var planes: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
            try check(av_samples_alloc_array_and_samples(&planes, nil, 2, outCount, AV_SAMPLE_FMT_FLTP, 0), "audio buffer")
            defer { av_freep(&planes![0]); av_freep(&planes) }
            let converted = withUnsafeMutablePointer(to: &frame.pointee.extended_data) { ptr in
                ptr.withMemoryRebound(to: UnsafePointer<UnsafePointer<UInt8>?>?.self, capacity: 1) { inData in
                    swr_convert(swr, planes, outCount, inData.pointee, frame.pointee.nb_samples)
                }
            }
            if converted > 0 {
                planes!.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: 2) { raw in
                    _ = av_audio_fifo_write(fifo, raw, converted)
                }
            }
        }
    }

    private func encodeAvailable(final: Bool) throws -> [Packet] {
        var out: [Packet] = []
        let size = encoder.pointee.frame_size > 0 ? encoder.pointee.frame_size : 1024
        while av_audio_fifo_size(fifo) >= size || (final && av_audio_fifo_size(fifo) > 0) {
            let n = min(size, av_audio_fifo_size(fifo))
            let f = av_frame_alloc()!
            defer { var p: UnsafeMutablePointer<AVFrame>? = f; av_frame_free(&p) }
            f.pointee.nb_samples = n; f.pointee.format = AV_SAMPLE_FMT_FLTP.rawValue; f.pointee.sample_rate = 48000
            av_channel_layout_copy(&f.pointee.ch_layout, &encoder.pointee.ch_layout)
            try check(av_frame_get_buffer(f, 0), "audio frame")
            _ = withUnsafeMutablePointer(to: &f.pointee.data) { data in
                data.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: 8) { av_audio_fifo_read(fifo, $0, n) }
            }
            f.pointee.pts = nextPTS ?? 0; nextPTS = (nextPTS ?? 0) + Int64(n)
            try check(avcodec_send_frame(encoder, f), "encode audio")
            out += receiveEncoded()
        }
        if final { avcodec_send_frame(encoder, nil); out += receiveEncoded() }
        return out
    }

    private func receiveEncoded() -> [Packet] {
        var out: [Packet] = []
        let p = av_packet_alloc()!
        defer { var q: UnsafeMutablePointer<AVPacket>? = p; av_packet_free(&q) }
        while avcodec_receive_packet(encoder, p) >= 0 { out.append(Packet(moving: p)) }
        return out
    }
}
