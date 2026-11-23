import CFFmpeg
import Foundation

/// Bounded streaming cache and AVIO bridge. Memory-only and legacy never write video bytes to disk.
/// Auto/Limited add a session-private disk tier and retain useful data across seeks.
public final class CachingInput: @unchecked Sendable {
    public let source: ByteSource
    public let chunkSize: Int
    public let configuration: StreamingCacheConfiguration
    private let memoryLimit: Int64
    private var disk: StreamingDiskCache?
    private var chunks: [Int64: Data] = [:]
    private var position: Int64 = 0
    private let cond = NSCondition()
    private var thread: Thread?
    private var stopped = false
    private var eofOffset: Int64?
    private var failure: Error?
    private var ahead: Int64
    private var behind: Int64 = 16 << 20
    private var fetched: Int64 = 0
    private var stallCount: Int64 = 0
    private var diskHitCount: Int64 = 0
    private var rateWindow: (start: Date, bytes: Int64) = (Date(), 0)
    private var rate: Double = 0
    public private(set) var avio: UnsafeMutablePointer<AVIOContext>?
    public var lastError: Error? { cond.lock(); defer { cond.unlock() }; return failure }
    public var aheadBytes: Int64 {
        get { cond.lock(); defer { cond.unlock() }; return ahead }
        set { cond.lock(); ahead = max(0, newValue); cond.broadcast(); cond.unlock() }
    }
    public var behindBytes: Int64 {
        get { cond.lock(); defer { cond.unlock() }; return behind }
        set { cond.lock(); behind = max(0, newValue); cond.broadcast(); cond.unlock() }
    }
    public var bytesFetched: Int64 { cond.lock(); defer { cond.unlock() }; return fetched }
    public var stalls: Int { cond.lock(); defer { cond.unlock() }; return Int(stallCount) }
    public var throughput: Double { cond.lock(); defer { cond.unlock() }; return rate }
    public var bufferedAhead: Int64 { cond.lock(); defer { cond.unlock() }; return contiguousAhead() }
    public var snapshot: StreamingCacheSnapshot {
        cond.lock(); defer { cond.unlock() }
        return StreamingCacheSnapshot(mode: configuration.mode, memoryBytes: chunks.values.reduce(0) { $0 + Int64($1.count) },
            diskBytes: disk?.bytes ?? 0, memoryLimit: memoryLimit, diskLimit: disk?.limit ?? 0,
            bytesFetched: fetched, diskHits: diskHitCount, stalls: stallCount, throughput: rate,
            bufferedAhead: contiguousAhead(), diskAvailable: disk != nil)
    }

    public convenience init(source: ByteSource, cacheMB: Int = 64, chunkSize: Int = 2 << 20) {
        self.init(source: source, configuration: .init(mode: .memoryOnly, memoryMB: cacheMB), chunkSize: chunkSize)
    }
    public init(source: ByteSource, configuration: StreamingCacheConfiguration, chunkSize: Int = 2 << 20) {
        self.source = source; self.configuration = configuration
        eofOffset = source.isInteractiveStream ? nil : source.size
        // Configured limits are hard bounds. Clamp pathological public input before shifting/allocating.
        let memory = Int64(min(2048, max(1, configuration.memoryMB))) << 20
        self.chunkSize = min(max(1, chunkSize), Int(memory))
        memoryLimit = memory
        if configuration.mode == .automatic || configuration.mode == .limited {
            let requested = Int64(min(65536, max(0, configuration.diskMB))) << 20
            disk = StreamingDiskCache(root: configuration.directory, limit: requested)
            if let disk, disk.limit < Int64(self.chunkSize) { disk.close(); self.disk = nil }
        }
        ahead = configuration.mode == .legacy ? 0 : (disk?.limit ?? memory)
        let bufSize: Int32 = 256 * 1024
        let buf = av_malloc(Int(bufSize))!.assumingMemoryBound(to: UInt8.self)
        avio = avio_alloc_context(buf, bufSize, 0, Unmanaged.passUnretained(self).toOpaque(), { opaque, buf, size in
            Unmanaged<CachingInput>.fromOpaque(opaque!).takeUnretainedValue().avRead(buf!, Int(size))
        }, nil, { opaque, offset, whence in
            Unmanaged<CachingInput>.fromOpaque(opaque!).takeUnretainedValue().avSeek(offset, whence)
        })
        avio?.pointee.seekable = AVIO_SEEKABLE_NORMAL
        let t = Thread { [weak self] in self?.prefetchLoop() }
        t.name = "fusecore.prefetch"; t.qualityOfService = .userInitiated
        thread = t; t.start()
    }

    deinit {
        close()
        if avio != nil { av_freep(&avio!.pointee.buffer); avio_context_free(&avio) }
    }
    public func close() {
        cond.lock(); stopped = true; cond.broadcast(); cond.unlock()
        source.cancel()
        while let t = thread, t !== Thread.current, t.isExecuting { usleep(1000) }
        cond.lock(); thread = nil; chunks.removeAll(); disk?.close(); disk = nil; cond.unlock()
    }

    /// Condition must be held. Only count contiguous cached bytes, including a short EOF chunk.
    private func contiguousAhead() -> Int64 {
        var index = position / Int64(chunkSize), count: Int64 = 0
        while let length = chunks[index]?.count ?? disk?.length(index) {
            if length == 0 { break }
            count += Int64(length)
            if length < chunkSize { break }; index += 1
        }
        return max(0, count - position % Int64(chunkSize))
    }
    private func prefetchLoop() {
        while true {
            cond.lock()
            var next: Int64?
            while !stopped {
                let first = position / Int64(chunkSize)
                let capacity = disk?.limit ?? memoryLimit
                // At most capacity/chunk chunks; no +1 chunk above the configured bound.
                let capacityChunks = max(1, capacity / Int64(chunkSize))
                let reservedBehind = disk == nil ? min(behind / Int64(chunkSize), capacityChunks / 4) : 0
                let count = max(1, min(capacityChunks - reservedBehind, 1 + min(ahead, capacity) / Int64(chunkSize)))
                let last = first + min(count - 1, Int64.max / Int64(chunkSize) - first)
                for index in first...last {
                    if let end = eofOffset, index * Int64(chunkSize) >= end { break }
                    if chunks[index] == nil && disk?.contains(index) != true { next = index; break }
                }
                if next != nil { break }; cond.wait()
            }
            if stopped { cond.unlock(); return }
            let index = next!; cond.unlock()
            do {
                var data = Data()
                while data.count < chunkSize {
                    cond.lock(); let active = !stopped; cond.unlock()
                    if !active { return }
                    let offset = index * Int64(chunkSize) + Int64(data.count)
                    let remaining = min(Int64(chunkSize - data.count), Int64.max - offset)
                    if remaining == 0 { break }
                    let part = try source.read(at: offset, count: Int(remaining))
                    if part.isEmpty { break }
                    guard part.count <= chunkSize - data.count else { throw HTTPSourceError.invalidRange }
                    data.append(part)
                }
                cond.lock()
                if stopped { cond.unlock(); return }
                if !source.isInteractiveStream, data.count < chunkSize { eofOffset = index * Int64(chunkSize) + Int64(data.count) }
                fetched += Int64(data.count)
                let elapsed = Date().timeIntervalSince(rateWindow.start)
                if elapsed > 1 { rate = Double(fetched - rateWindow.bytes) / elapsed; rateWindow = (Date(), fetched) }
                let current = position / Int64(chunkSize)
                if let disk {
                    do { try disk.store(data, at: index, protecting: current) }
                    catch { disk.close(); self.disk = nil } // memory fallback on disk full/permission errors
                }
                // Keep the current demand chunk even when a seek raced the network fetch.
                chunks[index] = data; evictMemory(protecting: current)
                cond.broadcast(); cond.unlock()
            } catch {
                cond.lock()
                if !stopped {
                    failure = error
                    if error as? HTTPSourceError == .resourceChanged {
                        chunks.removeAll(); disk?.close(); disk = nil; eofOffset = nil
                    }
                }
                cond.broadcast(); cond.unlock(); return
            }
        }
    }
    private func evictMemory(protecting current: Int64) {
        var total = chunks.values.reduce(0) { $0 + Int64($1.count) }
        let behindChunks = min(behind / Int64(chunkSize), max(1, memoryLimit / Int64(chunkSize)) / 4)
        // Prefer nearby/current chunks. A disk-tier fetch need not occupy RAM once the memory limit is reached.
        let candidates = chunks.keys.filter { $0 != current }.sorted {
            let l = $0 < current - behindChunks ? Int64.max : abs($0 - current)
            let r = $1 < current - behindChunks ? Int64.max : abs($1 - current)
            return l > r
        }
        for index in candidates where total > memoryLimit {
            if let data = chunks.removeValue(forKey: index) { total -= Int64(data.count) }
        }
    }
    private func avRead(_ buffer: UnsafeMutablePointer<UInt8>, _ size: Int) -> Int32 {
        guard size > 0 else { return 0 }
        cond.lock(); defer { cond.unlock() }
        var waited = false
        while !stopped {
            if let end = eofOffset, position >= end { return ff_averror_eof() }
            let index = position / Int64(chunkSize)
            var chunk = chunks[index]
            if chunk == nil, let value = disk?.read(index) {
                chunk = value; chunks[index] = value; diskHitCount += 1; evictMemory(protecting: index)
            }
            if let chunk {
                let offset = Int(position % Int64(chunkSize))
                if offset >= chunk.count { return ff_averror_eof() }
                let count = min(size, chunk.count - offset)
                chunk.withUnsafeBytes { buffer.update(from: $0.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: count) }
                position += Int64(count); cond.broadcast(); return Int32(count)
            }
            if failure != nil { return ff_averror(EIO) }
            if !waited { stallCount += 1; waited = true }
            cond.broadcast(); cond.wait(until: Date().addingTimeInterval(0.1))
        }
        return ff_averror(ECANCELED)
    }
    private func avSeek(_ offset: Int64, _ whence: Int32) -> Int64 {
        if whence & AVSEEK_SIZE != 0 { return source.size ?? -1 }
        cond.lock(); defer { cond.unlock() }
        guard !stopped else { return -1 }
        let origin: Int64
        switch whence & ~AVSEEK_FORCE {
        case SEEK_SET: origin = 0
        case SEEK_CUR: origin = position
        case SEEK_END: guard let size = source.size else { return -1 }; origin = size
        default: return -1
        }
        let (target, overflow) = origin.addingReportingOverflow(offset)
        guard !overflow, target >= 0 else { return -1 }
        position = target; cond.broadcast(); return target
    }
}
