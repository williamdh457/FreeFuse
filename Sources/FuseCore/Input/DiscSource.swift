import CFFmpeg
import Foundation

/// Blu-ray (BDMV folder or ISO) via libbluray: picks the main (longest) title and exposes it as an MPEG-TS byte stream.
/// Infuse: FCBlurayDemuxingStream / FCBlurayDemuxingIO. Menus are not supported (title playback only).
public final class BluraySource: ByteSource, @unchecked Sendable {
    private var bd: OpaquePointer?
    private let imageBlocks: OpticalImageBlocks?
    public let titles: [(index: UInt32, duration: Double, chapters: [Chapter])]
    private var selectedIndex = 0
    private var byteCount: Int64?
    private var timeline: BlurayBranchTimeline?
    private var cancelled = false
    private let lock = NSLock()
    public var selected: Int { lock.lock(); defer { lock.unlock() }; return selectedIndex }
    public var size: Int64? { lock.lock(); defer { lock.unlock() }; return byteCount }
    var branchTimeline: BlurayBranchTimeline? { lock.withLock { timeline } }

    public convenience init(path: String, title: Int? = nil) throws {
        guard let bd = bd_open(path, nil) else { throw FFError(code: -1, context: "bd_open \(path)") }
        try self.init(disc: bd, blocks: nil, title: title)
    }

    convenience init(image: OpticalImageBlocks) throws {
        guard let disc = bd_init() else { throw FFError(code: -1, context: "Blu-ray image reader allocation failed") }
        let opaque = Unmanaged.passUnretained(image).toOpaque()
        guard bd_open_stream(disc, opaque, { context, buffer, lba, count in
            guard let context, let buffer, lba >= 0, count >= 0 else { return -1 }
            let reader = Unmanaged<OpticalImageBlocks>.fromOpaque(context).takeUnretainedValue()
            return reader.copyBlocks(lba: UInt32(lba), count: UInt32(count), to: buffer)
        }) != 0 else {
            bd_close(disc)
            throw FFError(code: -1, context: "No Blu-ray volume in remote image")
        }
        try self.init(disc: disc, blocks: image, title: nil)
    }

    private init(disc bd: OpaquePointer, blocks: OpticalImageBlocks?, title: Int?) throws {
        self.bd = bd
        self.imageBlocks = blocks
        var n = bd_get_titles(bd, 0x03 /* TITLES_RELEVANT */, 60)
        if n == 0 { n = bd_get_titles(bd, 0x03, 0) }
        var list: [(UInt32, Double, [Chapter])] = []
        for i in 0..<n {
            guard let ti = bd_get_title_info(bd, i, 0) else { continue }
            let t = ti.pointee
            var chapters: [Chapter] = []
            for c in 0..<Int(t.chapter_count) {
                guard let chapterTable = t.chapters else { break }
                let ch = chapterTable[c]
                let start = Double(ch.start) / 90000, dur = Double(ch.duration) / 90000
                chapters.append(Chapter(id: c, start: start, end: start + dur, title: ch.chapter_name.map { String(cString: $0) } ?? "Chapter \(c + 1)"))
            }
            list.append((i, Double(t.duration) / 90000, chapters))
            bd_free_title_info(ti)
        }
        guard !list.isEmpty else { bd_close(bd); self.bd = nil; throw FFError(code: -1, context: "no titles on disc") }
        titles = list.map { (index: $0.0, duration: $0.1, chapters: $0.2) }
        let main = title ?? titles.indices.max(by: { titles[$0].duration < titles[$1].duration })!
        do { try select(main) } catch { bd_close(bd); self.bd = nil; throw error }
    }

    deinit { if let bd { bd_close(bd) } }

    public func select(_ i: Int) throws {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw FFError(code: ff_averror(ECANCELED), context: "disc cancelled") }
        guard titles.indices.contains(i) else { throw FFError(code: -1, context: "invalid Blu-ray title index") }
        guard bd_select_title(bd, titles[i].index) != 0 else { throw FFError(code: -1, context: "bd_select_title") }
        selectedIndex = i
        byteCount = Int64(bd_get_title_size(bd))
        timeline = nil
        if let details = bd_get_title_info(bd, titles[i].index, bd_get_current_angle(bd)) {
            defer { bd_free_title_info(details) }
            let info = details.pointee
            if (2...4096).contains(info.clip_count), let clips = info.clips {
                timeline = BlurayBranchTimeline(items: (0..<Int(info.clip_count)).map { index in
                    let clip = clips[index]
                    return .init(packets: clip.pkt_count, start90k: clip.start_time, in90k: clip.in_time, out90k: clip.out_time)
                }, titleSize: byteCount ?? 0)
            }
        }
    }

    func byteOffset(at seconds: Double) -> Int64? {
        lock.withLock {
            guard !cancelled, let timeline, seconds.isFinite else { return nil }
            let tick = UInt64(min(max(0, seconds), max(0, timeline.duration - 0.001)) * 90_000)
            let offset = bd_seek_time(bd, tick)
            return offset >= 0 && offset < (byteCount ?? 0) ? offset : nil
        }
    }

    public var mainChapters: [Chapter] { lock.lock(); defer { lock.unlock() }; return titles[selectedIndex].chapters }

    public func read(at offset: Int64, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw FFError(code: ff_averror(ECANCELED), context: "disc cancelled") }
        guard offset >= 0, count >= 0, count <= Int(Int32.max) else { throw FFError(code: -1, context: "invalid disc read") }
        guard count > 0, offset < (byteCount ?? Int64.max) else { return Data() }
        if Int64(bd_tell(bd)) != offset {
            guard bd_seek(bd, UInt64(offset)) >= 0 else { throw FFError(code: -1, context: "disc seek failed") }
        }
        var d = Data(count: count)
        let n = d.withUnsafeMutableBytes { bd_read(bd, $0.baseAddress!.assumingMemoryBound(to: UInt8.self), Int32(count)) }
        guard n >= 0 else { throw FFError(code: -1, context: "bd_read") }
        d.count = Int(n)
        return d
    }
    public func cancel() { imageBlocks?.cancel(); lock.lock(); cancelled = true; lock.unlock() }
}

public enum DiscDetector {
    public enum Kind { case bluray(String), dvd([String]), image(String) }

    /// Recognises BDMV folders / Blu-ray ISOs and VIDEO_TS folders.
    public static func detect(_ path: String) -> Kind? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            let ext = (path as NSString).pathExtension.lowercased()
            if ext == "iso" || ext == "img" { return .image(path) }
            return nil
        }
        let root = URL(fileURLWithPath: path)
        func child(_ directory: URL, _ name: String) -> URL? {
            (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?.first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame }
        }
        let bdmv = root.lastPathComponent.uppercased() == "BDMV" ? root : child(root, "BDMV")
        if let bdmv, child(bdmv, "index.bdmv") != nil { return .bluray(bdmv.deletingLastPathComponent().path) }
        let vts = root.lastPathComponent.uppercased() == "VIDEO_TS" ? root : child(root, "VIDEO_TS")
        if let vts, let files = try? fm.contentsOfDirectory(atPath: vts.path) {
            var sets: [String: [(path: String, part: Int, size: Int64)]] = [:]
            let pattern = try! NSRegularExpression(pattern: "^VTS_([0-9]{2})_([1-9][0-9]*)\\.VOB$", options: .caseInsensitive)
            for file in files {
                let range = NSRange(file.startIndex..., in: file)
                guard let m = pattern.firstMatch(in: file, range: range), let setRange = Range(m.range(at: 1), in: file),
                      let partRange = Range(m.range(at: 2), in: file), let part = Int(file[partRange]) else { continue }
                let path = vts.appendingPathComponent(file).path
                guard let values = try? fm.attributesOfItem(atPath: path), values[.type] as? FileAttributeType == .typeRegular,
                      let size = (values[.size] as? NSNumber)?.int64Value, size > 0 else { continue }
                sets[String(file[setRange]), default: []].append((path, part, size))
            }
            // Prefer IFO running time to file size: menus, angles and padding inflate VOB size.
            let ranked = sets.compactMap { key, parts -> (String, Double, Int64, [String])? in
                let sorted = parts.sorted { $0.part < $1.part }
                guard sorted.enumerated().allSatisfy({ $0.element.part == $0.offset + 1 }) else { return nil }
                let ifo = child(vts, "VTS_\(key)_0.IFO")
                let duration = ifo.flatMap { url -> Data? in
                    guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 << 20 else { return nil }
                    return try? Data(contentsOf: url)
                }
                    .flatMap { try? DVDProgramChain.parse($0) }.flatMap { $0.map(\.duration).max() } ?? 0
                return (key, duration, sorted.reduce(0) { $0 + $1.size }, sorted.map(\.path))
            }.sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                if a.2 != b.2 { return a.2 > b.2 }
                return a.0 < b.0
            }
            if let best = ranked.first { return .dvd(best.3) }
        }
        return nil
    }
}

/// A sequential DVD program chain from VTS IFO. This reads navigation metadata only;
/// it does not execute DVD VM commands, decrypt discs, or select interleaved angles.
public struct DVDProgramChain: Sendable {
    public struct Cell: Sendable {
        public let firstSector: Int64, lastSector: Int64
        public let duration: Double
    }
    public let index: Int
    public let duration: Double
    public let cells: [Cell]
    public let chapters: [Chapter]

    /// On-disc big-endian fields documented by libdvdread's ifo_types.h.
    /// All table-relative offsets are checked before reading; malformed IFOs never index unchecked memory.
    static func parse(_ data: Data) throws -> [DVDProgramChain] {
        guard data.count >= 0xD0, data.count <= 16 << 20 else { throw FFError(code: -1, context: "DVD IFO exceeds bounds") }
        let bytes = [UInt8](data)
        func fail() -> FFError { FFError(code: -1, context: "invalid or unsupported DVD program chain") }
        func u8(_ offset: Int) throws -> UInt8 { guard bytes.indices.contains(offset) else { throw fail() }; return bytes[offset] }
        func u16(_ offset: Int) throws -> Int { Int(try u8(offset)) << 8 | Int(try u8(offset + 1)) }
        func u32(_ offset: Int) throws -> Int { (try u16(offset)) << 16 | (try u16(offset + 2)) }
        func seconds(_ offset: Int) throws -> Double {
            func bcd(_ n: UInt8) throws -> Int { guard n & 15 < 10, n >> 4 < 10 else { throw fail() }; return Int(n >> 4) * 10 + Int(n & 15) }
            let h = try bcd(u8(offset)), m = try bcd(u8(offset + 1)), s = try bcd(u8(offset + 2))
            let frame = try u8(offset + 3), fps = frame >> 6
            guard m < 60, s < 60 else { throw fail() }
            let f = try bcd(frame & 0x3f)
            return Double(h * 3600 + m * 60 + s) + (fps == 1 ? Double(f) / 25 : fps == 3 ? Double(f) * 1001 / 30000 : 0)
        }
        guard bytes.count >= 0xD0, bytes.count <= 16 << 20, String(bytes: bytes.prefix(12), encoding: .ascii) == "DVDVIDEO-VTS" else { throw fail() }
        let table = try u32(0xCC) * 2048
        guard table >= 2048, table <= bytes.count - 8 else { throw fail() }
        let count = try u16(table), last = try u32(table + 4)
        guard count > 0, count <= 4096, last >= 7 + count * 8, last < bytes.count - table else { throw fail() }
        let limit = table + last + 1
        var chains: [DVDProgramChain] = []
        for i in 0..<count {
            let pgc = try table + u32(table + 8 + i * 8 + 4)
            guard pgc >= table + 8 + count * 8, pgc <= limit - 236 else { throw fail() }
            let programs = Int(try u8(pgc + 2)), cellCount = Int(try u8(pgc + 3))
            let playbackMode = try u8(pgc + 163)
            guard programs > 0, cellCount >= programs, playbackMode == 0 else { continue }
            let map = try pgc + u16(pgc + 230), cellBase = try pgc + u16(pgc + 232)
            guard map >= pgc + 236, map <= limit - programs, cellBase >= pgc + 236, cellBase <= limit - cellCount * 24 else { throw fail() }
            var cells: [Cell] = [], unsupported = false
            for c in 0..<cellCount {
                let entry = cellBase + c * 24
                // Angle/interleaved cells require NAV-pack traversal, not byte concatenation.
                if try u8(entry) & 0xF4 != 0 { unsupported = true; break }
                let first = try u32(entry + 8), last = try u32(entry + 20)
                guard first <= last else { throw fail() }
                cells.append(Cell(firstSector: Int64(first), lastSector: Int64(last), duration: try seconds(entry + 4)))
            }
            guard !unsupported else { continue }
            var chapters: [Chapter] = []
            var previousCell = 0
            for p in 0..<programs {
                let startCell = Int(try u8(map + p))
                guard startCell > previousCell, startCell <= cellCount else { throw fail() }
                previousCell = startCell
                let start = cells.prefix(startCell - 1).reduce(0) { $0 + $1.duration }
                chapters.append(Chapter(id: p, start: start, end: start, title: "Chapter \(p + 1)"))
            }
            let duration = cells.reduce(0) { $0 + $1.duration }
            for c in chapters.indices { chapters[c].end = c + 1 < chapters.count ? chapters[c + 1].start : duration }
            chains.append(.init(index: i, duration: duration, cells: cells, chapters: chapters))
        }
        guard !chains.isEmpty else { throw fail() }
        return chains
    }
}

/// Exposes the selected sequential PGC's cells as one byte source across VOB boundaries.
/// A missing IFO falls back to the complete VOB set. An existing invalid/unsupported IFO
/// is reported instead of silently playing a different title or every camera angle.
public final class DVDSource: ByteSource, @unchecked Sendable {
    private let input: any ByteSource
    private let ranges: [(logical: Int64, physical: Int64, length: Int64)]
    private let lock = NSLock()
    private var cancelled = false
    public let size: Int64?
    public let chapters: [Chapter]
    public let programChains: [DVDProgramChain]
    public let selectedProgramChain: Int?

    public convenience init(paths: [String], programChain: Int? = nil) throws {
        guard let first = paths.first, !paths.isEmpty else { throw FFError(code: -1, context: "empty DVD title set") }
        let input = try ConcatSource(paths: paths)
        let directory = URL(fileURLWithPath: first).deletingLastPathComponent()
        let prefix = String(URL(fileURLWithPath: first).lastPathComponent.prefix(6))
        let ifo = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent.caseInsensitiveCompare(prefix + "_0.IFO") == .orderedSame }
        let metadata = try ifo.map { url in
            let metadataSize = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard metadataSize <= 16 << 20 else { throw FFError(code: -1, context: "DVD IFO exceeds size limit") }
            return try Data(contentsOf: url)
        }
        try self.init(input: input, metadata: metadata, programChain: programChain)
    }

    init(input: any ByteSource, metadata: Data?, programChain: Int? = nil) throws {
        self.input = input
        if let metadata {
            programChains = try DVDProgramChain.parse(metadata)
            let selected: DVDProgramChain
            if let programChain {
                guard let requested = programChains.first(where: { $0.index == programChain }) else { throw FFError(code: -1, context: "invalid DVD program chain index") }
                selected = requested
            } else { selected = programChains.max { $0.duration < $1.duration }! }
            chapters = selected.chapters; selectedProgramChain = selected.index
            var offset: Int64 = 0, list: [(Int64, Int64, Int64)] = []
            for cell in selected.cells {
                let physical = cell.firstSector * 2048, length = (cell.lastSector - cell.firstSector + 1) * 2048
                guard physical <= (input.size ?? 0), length <= (input.size ?? 0) - physical else { throw FFError(code: -1, context: "DVD cell extends beyond VOB title set") }
                list.append((offset, physical, length)); offset += length
            }
            ranges = list; size = offset
        } else {
            guard programChain == nil else { throw FFError(code: -1, context: "DVD program selection requires IFO") }
            programChains = []; selectedProgramChain = nil; chapters = []
            size = input.size; ranges = [(0, 0, input.size ?? 0)]
        }
    }

    public func read(at offset: Int64, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        guard !cancelled else { throw FFError(code: ff_averror(ECANCELED), context: "disc cancelled") }
        guard offset >= 0, count >= 0 else { throw FFError(code: -1, context: "invalid DVD read") }
        guard count > 0, offset < (size ?? 0) else { return Data() }
        var position = offset, result = Data()
        while result.count < count, let range = ranges.last(where: { $0.logical <= position }), position < range.logical + range.length {
            let within = position - range.logical
            let requested = Int(min(Int64(count - result.count), range.length - within))
            let part = try input.read(at: range.physical + within, count: requested)
            guard !part.isEmpty else { throw FFError(code: -1, context: "truncated DVD title set") }
            result.append(part); position += Int64(part.count)
        }
        return result
    }
    public func cancel() { input.cancel(); lock.lock(); cancelled = true; lock.unlock() }
}
