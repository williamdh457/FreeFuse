import CFFmpeg
import Foundation

/// Reads compressed-video bytes from a remote disc image via its block addressing API.
final class RemoteDiscImageSource: ByteSource, @unchecked Sendable {
    private let reader: any ByteSource
    let formatHint: String
    let chapters: [Chapter]
    var size: Int64? { reader.size }
    var blurayReader: BluraySource? { reader as? BluraySource }

    init(image: any ByteSource, cancellation: CancellationToken?) throws {
        let blocks = try OpticalImageBlocks(source: image)
        if cancellation?.isCancelled == true { throw HTTPSourceError.cancelled }

        if let bluray = try? BluraySource(image: blocks) {
            reader = bluray
            chapters = bluray.mainChapters
            formatHint = "mpegts"
        } else {
            if cancellation?.isCancelled == true { throw HTTPSourceError.cancelled }
            let volume = try RemoteUDFVolume(blocks: blocks)
            let dvd = try volume.openDVD()
            reader = dvd
            chapters = dvd.chapters
            formatHint = "mpeg"
        }
    }

    func read(at offset: Int64, count: Int) throws -> Data { try reader.read(at: offset, count: count) }
    func cancel() { reader.cancel() }
}

final class OpticalImageBlocks: @unchecked Sendable {
    let blockCount: UInt32
    private let source: any ByteSource
    private let lock = NSLock()
    private let blocksPerPage: UInt32 = 128
    private var pages: [UInt32: Data] = [:]
    private var recent: [UInt32] = []
    private var cachedContentEpoch: UInt64

    init(source: any ByteSource) throws {
        guard let size = source.size, size % 2048 == 0,
              let count = UInt32(exactly: size / 2048), count > 16 else {
            throw FFError(code: -1, context: "Remote ISO requires a sized, sector-aligned random access resource")
        }
        self.blockCount = count
        self.source = source
        self.cachedContentEpoch = (source as? HTTPSource)?.contentEpoch ?? 0
    }

    func cancel() { source.cancel() }

    func copyBlocks(lba: UInt32, count: UInt32, to destination: UnsafeMutableRawPointer) -> Int32 {
        guard lba < blockCount else { return 0 }
        guard count <= 8192 else { return -1 }
        return lock.withLock {
            let limit = min(count, blockCount - lba)
            var copied: UInt32 = 0
            do {
                while copied < limit {
                    let block = lba + copied
                    let start = (block / blocksPerPage) * blocksPerPage
                    let inPage = block - start
                    let page = try page(startingAt: start)
                    let available = UInt32(page.count / 2048)
                    guard inPage < available else { return -1 }
                    let blocks = min(limit - copied, available - inPage)
                    let offset = Int(inPage) * 2048
                    let length = Int(blocks) * 2048
                    guard blocks > 0 else { return -1 }
                    page.withUnsafeBytes { raw in
                        destination.advanced(by: Int(copied) * 2048)
                            .copyMemory(from: raw.baseAddress!.advanced(by: offset), byteCount: length)
                    }
                    copied += blocks
                }
                return Int32(copied)
            } catch { return -1 }
        }
    }

    private func page(startingAt block: UInt32) throws -> Data {
        if let http = source as? HTTPSource, http.contentEpoch != cachedContentEpoch {
            cachedContentEpoch = http.contentEpoch
            pages.removeAll(keepingCapacity: true)
            recent.removeAll(keepingCapacity: true)
        }
        if let cached = pages[block] {
            recent.removeAll { $0 == block }
            recent.append(block)
            return cached
        }
        let bytes = Int(min(blocksPerPage, blockCount - block)) * 2048
        let offset = Int64(block) * 2048
        var epochRetried = false
        while true {
            let startEpoch = (source as? HTTPSource)?.contentEpoch ?? cachedContentEpoch
            var data = Data()
            var restarted = false
            while data.count < bytes {
                let part = try source.read(at: offset + Int64(data.count), count: bytes - data.count)
                if let http = source as? HTTPSource, http.contentEpoch != startEpoch {
                    cachedContentEpoch = http.contentEpoch
                    pages.removeAll(keepingCapacity: true)
                    recent.removeAll(keepingCapacity: true)
                    guard !epochRetried else { throw HTTPSourceError.resourceChanged }
                    epochRetried = true
                    restarted = true
                    break
                }
                guard !part.isEmpty, part.count <= bytes - data.count else { throw HTTPSourceError.invalidRange }
                data.append(part)
            }
            if restarted { continue }
            if let http = source as? HTTPSource, http.contentEpoch != startEpoch {
                cachedContentEpoch = http.contentEpoch
                pages.removeAll(keepingCapacity: true)
                recent.removeAll(keepingCapacity: true)
                guard !epochRetried else { throw HTTPSourceError.resourceChanged }
                epochRetried = true
                continue
            }
            if recent.count >= 32 { pages.removeValue(forKey: recent.removeFirst()) }
            pages[block] = data
            recent.append(block)
            return data
        }
    }
}

private final class RemoteUDFVolume: @unchecked Sendable {
    let blocks: OpticalImageBlocks
    private let udf: OpaquePointer
    private let input: UnsafeMutablePointer<FFUdfBlockInput>

    init(blocks: OpticalImageBlocks) throws {
        guard let udf = udfread_init() else { throw FFError(code: -1, context: "UDF reader allocation failed") }
        let adapter = UnsafeMutablePointer<FFUdfBlockInput>.allocate(capacity: 1)
        adapter.initialize(to: FFUdfBlockInput())
        adapter.pointee.opaque = Unmanaged.passUnretained(blocks).toOpaque()
        adapter.pointee.callbacks.size = { callbacks in
            guard let callbacks, let opaque = RemoteUDFVolume.context(callbacks) else { return 0 }
            return Unmanaged<OpticalImageBlocks>.fromOpaque(opaque).takeUnretainedValue().blockCount
        }
        adapter.pointee.callbacks.read = { callbacks, lba, buffer, count, _ in
            guard let callbacks, let buffer, let opaque = RemoteUDFVolume.context(callbacks) else { return -1 }
            return Unmanaged<OpticalImageBlocks>.fromOpaque(opaque).takeUnretainedValue()
                .copyBlocks(lba: lba, count: count, to: buffer)
        }
        // The callbacks are the first member of the C struct and stay alive until udfread_close.
        let callbacks = UnsafeMutableRawPointer(adapter).assumingMemoryBound(to: udfread_block_input.self)
        guard udfread_open_input(udf, callbacks) == 0 else {
            udfread_close(udf)
            adapter.deinitialize(count: 1)
            adapter.deallocate()
            throw FFError(code: -1, context: "Remote ISO has no readable UDF filesystem")
        }
        self.blocks = blocks
        self.udf = udf
        self.input = adapter
    }

    deinit {
        udfread_close(udf)
        input.deinitialize(count: 1)
        input.deallocate()
    }

    private static func context(_ callbacks: UnsafeMutablePointer<udfread_block_input>) -> UnsafeMutableRawPointer? {
        UnsafeMutableRawPointer(callbacks).assumingMemoryBound(to: FFUdfBlockInput.self).pointee.opaque
    }

    func openDVD() throws -> DVDSource {
        let directoryName = ["/VIDEO_TS", "/video_ts"].first { path in
            guard let dir = udfread_opendir(udf, path) else { return false }
            udfread_closedir(dir)
            return true
        }
        guard let directoryName, let dir = udfread_opendir(udf, directoryName) else {
            throw FFError(code: -1, context: "Remote ISO has no VIDEO_TS directory")
        }
        defer { udfread_closedir(dir) }
        var titleSets: [Int: [Int: String]] = [:]
        var ifos: [Int: String] = [:]
        var entry = udfread_dirent()
        let pattern = try NSRegularExpression(pattern: #"^VTS_(\d{2})_([0-9])\.(VOB|IFO)$"#)
        var scanned = 0
        while udfread_readdir(dir, &entry) != nil {
            scanned += 1
            guard scanned <= 4096 else { throw FFError(code: -1, context: "Oversized VIDEO_TS directory") }
            guard entry.d_type == UInt32(UDF_DT_REG), let raw = entry.d_name,
                  let name = String(validatingUTF8: raw), name.utf8.count <= 32 else { continue }
            let normalized = name.uppercased()
            guard let match = pattern.firstMatch(in: normalized, range: NSRange(normalized.startIndex..., in: normalized)),
                  let setRange = Range(match.range(at: 1), in: normalized),
                  let partRange = Range(match.range(at: 2), in: normalized),
                  let set = Int(normalized[setRange]), let part = Int(normalized[partRange]), set > 0 else { continue }
            if part == 0, normalized.hasSuffix(".IFO") { ifos[set] = name }
            if part > 0, normalized.hasSuffix(".VOB") { titleSets[set, default: [:]][part] = name }
        }
        var best: (source: DVDSource, duration: Double, size: Int64)?
        for (set, segments) in titleSets.sorted(by: { $0.key < $1.key }) {
            let parts = segments.keys.sorted()
            guard parts.enumerated().allSatisfy({ $0.element == $0.offset + 1 }) else { continue }
            let paths = parts.compactMap { segments[$0] }.map { directoryName + "/" + $0 }
            let metadata: Data?
            do {
                if let ifo = ifos[set] { metadata = try readMetadata(path: directoryName + "/" + ifo) }
                else { metadata = nil }
                let concat = try UDFTitleFiles(volume: self, paths: paths)
                let candidate = try DVDSource(input: concat, metadata: metadata)
                let duration = candidate.chapters.last?.end ?? 0
                let size = candidate.size ?? 0
                if best.map({ (duration, size) > ($0.duration, $0.size) }) ?? true {
                    best = (candidate, duration, size)
                }
            } catch { continue }
        }
        guard let best else { throw FFError(code: -1, context: "Remote ISO has no supported DVD program chain") }
        return best.source
    }

    func open(_ path: String) throws -> OpaquePointer {
        guard let file = udfread_file_open(udf, path) else {
            throw FFError(code: -1, context: "Unable to open UDF title file")
        }
        return file
    }

    private func readMetadata(path: String) throws -> Data {
        let file = try open(path)
        defer { udfread_file_close(file) }
        let size = udfread_file_size(file)
        guard size > 0, size <= 16 << 20 else { throw FFError(code: -1, context: "Invalid UDF IFO size") }
        var data = Data(count: Int(size))
        let n = data.withUnsafeMutableBytes { udfread_file_read(file, $0.baseAddress, Int(size)) }
        guard n == size else { throw FFError(code: -1, context: "Truncated UDF IFO") }
        return data
    }
}

private final class UDFTitleFiles: ByteSource, @unchecked Sendable {
    private let volume: RemoteUDFVolume
    private let parts: [(file: OpaquePointer, offset: Int64, size: Int64)]
    private let lock = NSLock()
    let size: Int64?

    init(volume: RemoteUDFVolume, paths: [String]) throws {
        var opened: [(OpaquePointer, Int64, Int64)] = []
        var length: Int64 = 0
        do {
            for path in paths {
                let file = try volume.open(path)
                let bytes = udfread_file_size(file)
                guard bytes > 0, bytes <= Int64.max - length else {
                    udfread_file_close(file)
                    throw FFError(code: -1, context: "Invalid UDF file size")
                }
                opened.append((file, length, bytes))
                length += bytes
            }
        } catch {
            for (file, _, _) in opened { udfread_file_close(file) }
            throw error
        }
        self.volume = volume
        self.parts = opened
        self.size = length
    }

    deinit { for part in parts { udfread_file_close(part.file) } }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { throw HTTPSourceError.invalidRange }
        guard count > 0, offset < (size ?? 0), let part = parts.last(where: { $0.offset <= offset }) else { return Data() }
        return try lock.withLock {
            let relative = offset - part.offset
            let length = min(count, Int(part.size - relative))
            guard udfread_file_seek(part.file, relative, Int32(UDF_SEEK_SET)) == relative else {
                throw FFError(code: -1, context: "UDF seek failed")
            }
            var result = Data(count: length)
            let n = result.withUnsafeMutableBytes { udfread_file_read(part.file, $0.baseAddress, length) }
            guard n > 0, n <= length else { throw FFError(code: -1, context: "UDF read failed") }
            result.count = n
            return result
        }
    }

    func cancel() { volume.blocks.cancel() }
}
