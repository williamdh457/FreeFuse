import CFFmpeg
import Foundation

public enum SubtitleSource: Equatable, Sendable {
    case embedded(Int)
    case external(String)
}

public enum SubtitleTextEncoding: String, CaseIterable, Sendable {
    case auto = "自动"
    case utf8 = "UTF-8"
    case utf16 = "UTF-16"
    case gb18030 = "GB18030"
    case big5 = "Big5"
    case shiftJIS = "Shift_JIS"
    case eucKR = "EUC-KR"
    case windows1252 = "Windows-1252"

    var foundationEncoding: String.Encoding {
        func mapped(_ value: CFStringEncodings) -> String.Encoding {
            String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(value.rawValue)))
        }
        switch self {
        case .auto, .utf8: return .utf8
        case .utf16: return .utf16
        case .gb18030: return mapped(.GB_18030_2000)
        case .big5: return mapped(.big5_HKSCS_1999)
        case .shiftJIS: return mapped(.shiftJIS)
        case .eucKR: return mapped(.EUC_KR)
        case .windows1252: return .windowsCP1252
        }
    }
}

/// Owns one active subtitle track: decodes packets (embedded) or whole files (external) into libass / bitmaps.
public final class SubtitleTrack: @unchecked Sendable {
    public let source: SubtitleSource
    public let ass = AssEngine()
    public private(set) var isBitmap = false
    private var bitmaps = BitmapCueStore()
    private var storedFailure: Error?
    public var failure: Error? { lock.lock(); defer { lock.unlock() }; return storedFailure }
    private let lock = NSLock()
    private var ctx: UnsafeMutablePointer<AVCodecContext>?
    private var thread: Thread?
    private let lifecycleLock = NSLock()
    private var storedRunning = false
    private var running: Bool {
        get { lifecycleLock.lock(); defer { lifecycleLock.unlock() }; return storedRunning }
        set { lifecycleLock.lock(); storedRunning = newValue; lifecycleLock.unlock() }
    }
    private var input: PacketQueue?
    private weak var attachedDemuxer: Demuxer?
    private var attachedStreamIndex: Int?
    private var timeBase = AVRational(num: 1, den: 1000)
    private var startTime: Double = 0
    public private(set) var codecName = ""
    private var readOrder = 0
    private var serial = 0

    /// Embedded track from the playing demuxer; also loads cached MKV font attachments.
    /// Pass `attachImmediately: false` when preparing off-lock, then call `attach(to:streamIndex:)` once committed.
    public init(demuxer: Demuxer, streamIndex: Int, attachImmediately: Bool = true) throws {
        source = .embedded(streamIndex)
        let snapshot = try demuxer.subtitleStreamSnapshot(for: streamIndex)
        timeBase = snapshot.timeBase
        startTime = snapshot.startTime
        ass.addFonts(demuxer.cachedSubtitleFonts())
        try openCodec(par: snapshot.codecpar)
        if attachImmediately {
            attach(to: demuxer, streamIndex: streamIndex)
        }
    }

    public func attach(to demuxer: Demuxer, streamIndex: Int) {
        lifecycleLock.lock()
        guard input == nil else {
            lifecycleLock.unlock()
            return
        }
        let q = demuxer.attachSubtitleQueue(for: streamIndex)
        input = q
        attachedDemuxer = demuxer
        attachedStreamIndex = streamIndex
        storedRunning = true
        let t = Thread { [weak self] in self?.loop(queue: q) }
        t.name = "fusecore.subdec"
        thread = t
        lifecycleLock.unlock()
        t.start()
    }

    /// External subtitle file (srt/ass/ssa/vtt/sub/smi...), charset auto-detected.
    public init(externalURL: String, encoding: SubtitleTextEncoding = .auto, videoURL: String? = nil) throws {
        source = .external(externalURL)
        let path = externalURL.hasPrefix("file:") ? URL(string: externalURL)?.path : externalURL
        let resolved: String
        if let path, URL(fileURLWithPath: path).pathExtension.lowercased() == "sub" {
            let url = URL(fileURLWithPath: path), expected = url.deletingPathExtension().lastPathComponent + ".idx"
            let index = (try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil))?
                .first { $0.lastPathComponent.caseInsensitiveCompare(expected) == .orderedSame }
            resolved = index?.path ?? externalURL
        } else { resolved = externalURL }
        if let path, let size = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 128 << 20 {
            throw FFError(code: -1, context: "subtitle file exceeds size limit")
        }
        // Text subtitles are converted to UTF-8 up front: FFmpeg's per-event recoding cannot handle UTF-16 (the SRT
        // reader splits lines on bytes) and its charset option needs a correct guess anyway.
        let isBinary = ["idx", "sup"].contains(URL(fileURLWithPath: resolved).pathExtension.lowercased())
        if isBinary && encoding != .auto {
            throw FFError(code: -1, context: "位图字幕不支持字符编码")
        }
        let transcoded = isBinary ? nil : try Self.transcodeToUTF8(path: resolved, encoding: encoding)
        defer { if let transcoded { try? FileManager.default.removeItem(at: transcoded) } }
        let openPath = transcoded?.path ?? resolved
        var opts = OpenOptions(); opts.probeSize = 5_000_000
        let d = try Demuxer(url: openPath, options: opts)
        guard let si = d.info.streams.first(where: { $0.type == .subtitle }) else { throw FFError(code: -1, context: "no subtitle stream") }
        let st = d.stream(si.index)
        timeBase = st.pointee.time_base
        // VobSub / PGS are binary; charset probing is only meaningful for text files.
        let charset = isBinary || transcoded != nil ? nil : SubtitleTrack.detectCharset(path: resolved)
        loadFonts(near: [externalURL, videoURL].compactMap { $0 })
        try openCodec(par: st.pointee.codecpar, charset: charset)
        let pkt = av_packet_alloc()!
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        var result: Int32 = 0
        while result >= 0 {
            result = av_read_frame(d.ctx, pkt)
            if result < 0 { break }
            if Int(pkt.pointee.stream_index) == si.index { decode(pkt) }
            av_packet_unref(pkt)
            if let failure { throw failure }
        }
        if result != FFError.eof { throw FFError(code: result, context: "read external subtitles") }
    }

    /// In-memory ASS script track (used for converted local XML danmaku).
    public init(assScriptData: Data, label: String) {
        source = .external(label)
        codecName = "ass"
        isBitmap = false
        ass.loadScript(assScriptData)
    }

    deinit {
        detachAndStop()
        avcodec_free_context(&ctx)
    }

    public func close() {
        detachAndStop()
    }

    private func detachAndStop() {
        lifecycleLock.lock()
        storedRunning = false
        let q = input
        let d = attachedDemuxer
        let idx = attachedStreamIndex
        let t = thread
        input = nil
        attachedDemuxer = nil
        attachedStreamIndex = nil
        thread = nil
        lifecycleLock.unlock()
        if let q, let d, let idx {
            d.detachSubtitleQueue(q, for: idx)
        } else {
            q?.abort()
        }
        while let t, t !== Thread.current, t.isExecuting { usleep(1000) }
    }

    private func loadAttachments(_ d: Demuxer) {
        for s in d.info.attachments {
            let par = d.stream(s.index).pointee.codecpar!.pointee
            guard par.extradata_size > 0, let ext = par.extradata else { continue }
            let mime = s.mimeType ?? "", name = s.filename ?? "font"
            let lower = name.lowercased()
            guard mime.contains("font") || mime.contains("truetype") || mime.contains("opentype") || lower.hasSuffix(".ttf") || lower.hasSuffix(".otf") || lower.hasSuffix(".ttc") else { continue }
            ass.addFont(name: name, data: Data(bytes: ext, count: Int(par.extradata_size)))
        }
    }

    private func loadFonts(near paths: [String]) {
        var fonts: [(name: String, data: Data)] = []
        for url in Self.sidecarFonts(near: paths) {
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            fonts.append((name: url.lastPathComponent, data: data))
        }
        ass.addFonts(fonts)
    }

    static func sidecarFonts(near paths: [String]) -> [URL] {
        let manager = FileManager.default
        let directoryKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let fontKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let fontExtensions: Set<String> = ["ttf", "otf", "ttc", "otc"]
        var seen = Set<URL>()
        var remaining = 48 << 20
        var result: [URL] = []
        for path in paths {
            let url: URL
            if path.hasPrefix("/") { url = URL(fileURLWithPath: path) }
            else if let parsed = URL(string: path), parsed.isFileURL { url = parsed }
            else { continue }
            let neighbor = url.deletingLastPathComponent()
            guard let directories = try? manager.contentsOfDirectory(at: neighbor, includingPropertiesForKeys: Array(directoryKeys),
                                                                        options: .skipsHiddenFiles) else { continue }
            for directory in directories.sorted(by: { $0.path < $1.path }) where directory.lastPathComponent.lowercased() == "fonts" {
                guard let attributes = try? directory.resourceValues(forKeys: directoryKeys),
                      attributes.isDirectory == true, attributes.isSymbolicLink != true,
                      seen.insert(directory.resolvingSymlinksInPath()).inserted,
                      let fonts = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(fontKeys),
                                                                   options: .skipsHiddenFiles) else { continue }
                for font in fonts.sorted(by: { $0.path < $1.path }) where fontExtensions.contains(font.pathExtension.lowercased()) {
                    guard result.count < 64, let attributes = try? font.resourceValues(forKeys: fontKeys),
                          attributes.isRegularFile == true, attributes.isSymbolicLink != true,
                          let size = attributes.fileSize, size > 0, size <= min(remaining, 12 << 20) else { continue }
                    remaining -= size
                    result.append(font)
                }
            }
        }
        return result
    }

    private func openCodec(par: UnsafeMutablePointer<AVCodecParameters>, charset: String? = nil) throws {
        let id = par.pointee.codec_id
        guard let codec = avcodec_find_decoder(id) else { throw FFError(code: -1, context: "no subtitle decoder") }
        codecName = String(cString: codec.pointee.name)
        isBitmap = avcodec_descriptor_get(id).map { $0.pointee.props & AV_CODEC_PROP_BITMAP_SUB != 0 } ?? false
        guard let allocated = avcodec_alloc_context3(codec) else { throw FFError(code: -1, context: "subtitle allocation failed") }
        ctx = allocated
        try check(avcodec_parameters_to_context(ctx, par), "subtitle parameters")
        ctx!.pointee.pkt_timebase = timeBase
        var opts: OpaquePointer?
        if let charset { av_dict_set(&opts, "sub_charenc", charset, 0) }
        let r = avcodec_open2(ctx, codec, &opts)
        av_dict_free(&opts)
        try check(r, "subtitle open")
        if !isBitmap {
            let native = id == AV_CODEC_ID_ASS || id == AV_CODEC_ID_SSA
            if let h = ctx!.pointee.subtitle_header, ctx!.pointee.subtitle_header_size > 0 {
                ass.loadHeader(Data(bytes: h, count: Int(ctx!.pointee.subtitle_header_size)), nativeASS: native)
            }
        }
    }

    private func loop(queue: PacketQueue) {
        while running {
            guard let item = queue.get() else { return }
            switch item {
            case .flush(let s):
                serial = s; avcodec_flush_buffers(ctx); ass.flushEvents(); readOrder = 0
                lock.lock(); bitmaps.clear(); storedFailure = nil; lock.unlock()
            case .packet(let p, let s): if s == serial { decode(p.ptr) }
            case .eof: break
            }
        }
    }

    private func decode(_ pkt: UnsafeMutablePointer<AVPacket>) {
        var sub = AVSubtitle(); sub.pts = AV_NOPTS
        defer { avsubtitle_free(&sub) }
        var got: Int32 = 0
        let result = avcodec_decode_subtitle2(ctx, &sub, &got, pkt)
        guard result >= 0 else {
            lock.lock(); storedFailure = FFError(code: result, context: "subtitle decode"); lock.unlock(); return
        }
        guard got != 0 else { return }
        // PGS may emit an assembled display set on an END packet. The decoder's
        // presentation timestamp belongs to that display set, not necessarily the END packet.
        let pts = (sub.pts != AV_NOPTS ? Double(sub.pts) / Double(AV_TIME_BASE) : seconds(pkt.pointee.pts, timeBase) ?? 0) - startTime
        let start = pts + Double(sub.start_display_time) / 1000
        var dur = seconds(pkt.pointee.duration, timeBase) ?? 0
        if sub.end_display_time > sub.start_display_time && sub.end_display_time != UInt32.max {
            dur = Double(sub.end_display_time - sub.start_display_time) / 1000
        }
        if isBitmap { addBitmap(sub, start: start, duration: dur); return }
        for i in 0..<Int(sub.num_rects) {
            guard let r = sub.rects[i], let a = r.pointee.ass else { continue }
            var line = String(cString: a)
            // ffmpeg emits "ReadOrder,Layer,Style,..." already; ensure unique ReadOrder for libass dedup
            if let comma = line.firstIndex(of: ",") { line = "\(readOrder)" + line[comma...] }
            readOrder += 1
            let ms = Int64(start * 1000), dms = Int64(max(dur, 0.001) * 1000)
            ass.addChunk(Data(line.utf8), startMs: ms, durationMs: dur > 0 ? dms : 5000)
        }
    }

    private func addBitmap(_ sub: AVSubtitle, start: Double, duration: Double) {
        var rects: [BitmapSubtitle.Rect] = []
        for i in 0..<Int(sub.num_rects) {
            guard let r = sub.rects[i]?.pointee, r.type == SUBTITLE_BITMAP, r.w > 0, r.h > 0,
                  let idx = r.data.0, let pal = r.data.1 else { continue }
            let w = Int(r.w), h = Int(r.h), ls = Int(r.linesize.0)
            guard w <= 16384, h <= 16384, w * h <= 16_777_216, abs(ls) >= w, (1...256).contains(Int(r.nb_colors)) else { continue }
            var rgba = Data(count: w * h * 4)
            rgba.withUnsafeMutableBytes { out in
                let o = out.baseAddress!.assumingMemoryBound(to: UInt8.self)
                let palette = UnsafeRawPointer(pal).assumingMemoryBound(to: UInt32.self)
                for y in 0..<h { for x in 0..<w {
                    let paletteIndex = Int(idx[y * ls + x])
                    let c = paletteIndex < Int(r.nb_colors) ? palette[paletteIndex] : 0  // 0xAARRGGBB
                    let a = (c >> 24) & 0xFF, rr = (c >> 16) & 0xFF, g = (c >> 8) & 0xFF, b = c & 0xFF
                    let k = (y * w + x) * 4
                    o[k] = UInt8(rr * a / 255); o[k + 1] = UInt8(g * a / 255); o[k + 2] = UInt8(b * a / 255); o[k + 3] = UInt8(a)
                } }
            }
            rects.append(.init(x: Int(r.x), y: Int(r.y), w: w, h: h, rgba: rgba, forced: r.flags & 1 != 0))
        }
        let cw = Int(ctx!.pointee.width > 0 ? ctx!.pointee.width : 1920), ch = Int(ctx!.pointee.height > 0 ? ctx!.pointee.height : 1080)
        lock.lock(); defer { lock.unlock() }
        do { try bitmaps.insert(start: start, duration: duration, rects: rects, width: cw, height: ch) }
        catch { storedFailure = error }
    }

    public func bitmap(at t: Double) -> BitmapSubtitle? {
        lock.lock(); defer { lock.unlock() }
        if case .embedded = source { bitmaps.discard(before: t - 120) }
        return bitmaps.at(t)
    }

    // MARK: charset

    /// Decodes a text subtitle in any common encoding and writes a UTF-8 copy to a private temp file.
    /// Returns nil when the file already is UTF-8 (or cannot be read), so the original is used as-is.
    static func transcodeToUTF8(path: String, encoding: SubtitleTextEncoding = .auto) throws -> URL? {
        let localPath = path.hasPrefix("file:") ? URL(string: path)?.path : path
        let input = localPath.map { URL(fileURLWithPath: $0) }
        guard let input, let size = try? input.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 32 << 20,
              let data = try? Data(contentsOf: input, options: .mappedIfSafe), data.count <= 32 << 20 else {
            if encoding == .auto { return nil }
            throw FFError(code: -1, context: "无法读取外部字幕或文件过大")
        }
        let text: String
        if encoding == .auto {
            guard let decoded = decodeText(data) else { return nil }
            text = decoded
        } else {
            text = try decodeText(data, encoding: encoding)
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuseSubtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ext = input.pathExtension
        let out = dir.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext.isEmpty ? "srt" : ext)
        try Data(text.utf8).write(to: out, options: .atomic)
        return out
    }

    public static func decodeText(_ data: Data, encoding: SubtitleTextEncoding) throws -> String {
        let result = encoding == .auto
            ? (decodeText(data) ?? String(data: data, encoding: .utf8))
            : String(data: data, encoding: encoding.foundationEncoding)
        guard let result, !result.contains("\u{FFFD}"), !result.contains("\0") else {
            throw FFError(code: -1, context: "字幕无法按 \(encoding.rawValue) 解码")
        }
        return result
    }

    static let commonHangul = Set("이다의는에하고가을지서기로사니자리도어대한요나해수게시구들인보주정일우제라상전부있아되면러르그여오원장비만세국마무성경소공모와거유동문식적신중연습실학생계조위번째막입안녕테스트두것내저말없네을를은요까죠데까지했어서는다고".map { $0 })

    /// nil = already UTF-8. Otherwise the decoded text (BOM-marked UTF-16/32, then statistical detection among
    /// CJK legacy encodings with a kana/hangul tie-break, then Windows-1252).
    static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) || String(data: data, encoding: .utf8) != nil { return nil }
        if data.starts(with: [0xFF, 0xFE, 0, 0]) || data.starts(with: [0, 0, 0xFE, 0xFF]) { return String(data: data, encoding: .utf32) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        // UTF-16 without BOM: ASCII text leaves every other byte zero.
        let sample = data.prefix(4096)
        let evenZero = stride(from: 0, to: sample.count, by: 2).filter { sample[sample.startIndex + $0] == 0 }.count
        let oddZero = stride(from: 1, to: sample.count, by: 2).filter { sample[sample.startIndex + $0] == 0 }.count
        if oddZero > sample.count / 6, evenZero < sample.count / 50 { return String(data: data, encoding: .utf16LittleEndian) }
        if evenZero > sample.count / 6, oddZero < sample.count / 50 { return String(data: data, encoding: .utf16BigEndian) }
        func encoding(_ e: CFStringEncodings) -> String.Encoding { String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(e.rawValue))) }
        let gb = encoding(.GB_18030_2000), big5 = encoding(.big5_HKSCS_1999), sjis = encoding(.shiftJIS), euckr = encoding(.EUC_KR)
        func clean(_ e: String.Encoding) -> String? { String(data: data, encoding: e).flatMap { $0.contains("\u{FFFD}") ? nil : $0 } }
        func share(_ s: String, _ ranges: [ClosedRange<UInt32>]) -> Double {
            let scalars = s.unicodeScalars.filter { $0.value > 0x7F }
            guard !scalars.isEmpty else { return 0 }
            return Double(scalars.filter { u in ranges.contains { $0.contains(u.value) } }.count) / Double(scalars.count)
        }
        // A GB18030 reading of Japanese/Korean text rarely produces kana/hangul, so a strong share settles it.
        if let s = clean(sjis), share(s, [0x3040...0x30FF]) > 0.15 { return s }
        // GB18030 text also decodes "cleanly" as EUC-KR (into random syllables), so require common Korean syllables.
        if let s = clean(euckr), share(s, [0xAC00...0xD7AF]) > 0.5 {
            let hangul = s.unicodeScalars.filter { (0xAC00...0xD7AF).contains($0.value) }
            let common = hangul.filter { SubtitleTrack.commonHangul.contains(Character($0)) }.count
            if !hangul.isEmpty, Double(common) / Double(hangul.count) > 0.3 { return s }
        }
        var converted: NSString?
        var lossy = ObjCBool(false)
        let suggested = [gb, big5, sjis, euckr].map { NSNumber(value: $0.rawValue) }
        let found = NSString.stringEncoding(for: data, encodingOptions: [.suggestedEncodingsKey: suggested, .useOnlySuggestedEncodingsKey: true,
                                                                       .allowLossyKey: false], convertedString: &converted, usedLossyConversion: &lossy)
        if found != 0, let converted { return converted as String }
        return clean(gb) ?? String(data: data, encoding: .windowsCP1252)
    }

    static func detectCharset(path: String) -> String? {
        let localPath = path.hasPrefix("file:") ? URL(string: path)?.path : path
        guard let localPath, let file = try? FileHandle(forReadingFrom: URL(fileURLWithPath: localPath)) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 256 << 10) else { return nil }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) || String(data: data, encoding: .utf8) != nil { return nil }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return "UTF-16" }
        // Common legacy encodings for Chinese/Japanese/Korean subtitles; pick the first that decodes cleanly.
        let candidates: [(String, CFStringEncodings)] = [("GB18030", .GB_18030_2000), ("BIG5", .big5_HKSCS_1999), ("SHIFT_JIS", .shiftJIS), ("EUC-KR", .EUC_KR)]
        for (name, enc) in candidates {
            let ns = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(enc.rawValue))
            if let s = String(data: data, encoding: String.Encoding(rawValue: ns)), !s.contains("\u{FFFD}") { return name }
        }
        return "WINDOWS-1252"
    }

    /// Finds sidecar subtitles next to a local video: same basename, optional language/flags suffix.
    public static func sidecars(for videoPath: String) -> [(path: String, language: String?, forced: Bool)] {
        let url = URL(fileURLWithPath: videoPath)
        let dir = url.deletingLastPathComponent(), base = url.deletingPathExtension().lastPathComponent
        let exts: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "smi", "sup", "idx"]
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return files.compactMap { f in
            let u = URL(fileURLWithPath: f)
            let ext = u.pathExtension.lowercased()
            guard exts.contains(ext), f == base + "." + u.pathExtension || f.hasPrefix(base + ".") else { return nil }
            if ext == "sub", files.contains(where: { $0.caseInsensitiveCompare(u.deletingPathExtension().lastPathComponent + ".idx") == .orderedSame }) { return nil }
            let mid = String(f.dropFirst(base.count).dropLast(u.pathExtension.count + 1))
            let tags = mid.split(separator: ".").map { $0.lowercased() }
            let lang = tags.first(where: { $0.count >= 2 && $0.count <= 7 && $0 != "forced" && $0 != "default" && $0 != "sdh" })
            return (dir.appendingPathComponent(f).path, lang, tags.contains("forced"))
        }.sorted { $0.path < $1.path }
    }
}
