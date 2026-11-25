import CFFmpeg
import Foundation
import Network

/// Bounded streaming cache and AVIO bridge. Memory-only and legacy never write video bytes to disk.
/// Auto/Limited add a session-private disk tier and retain useful data across seeks.
/// Supports multi-worker concurrent chunk prefetching, progressive partial-chunk wakeups,
/// seek preemption, and exponential-backoff recovery across transient network disruptions.
public final class CachingInput: @unchecked Sendable {
    public let source: ByteSource
    public let chunkSize: Int
    public let configuration: StreamingCacheConfiguration
    private let memoryLimit: Int64
    private var disk: StreamingDiskCache?
    private var chunks: [Int64: Data] = [:]
    private var partialChunks: [Int64: Data] = [:]
    private var inFlight: Set<Int64> = []
    private var position: Int64 = 0
    private var windowGeneration: UInt64 = 0
    private let cond = NSCondition()
    private var workers: [Thread] = []
    private var activeWorkers = 0
    private var stopped = false
    private var eofOffset: Int64?
    private var failure: Error?
    private var failureIsTransient = false
    private var consecutiveTransientFailures = 0
    private var transientRecoveryStartedAt: Date?
    private var recoveryResumeAt: Date = .distantPast
    private var recoveryWaveID: UInt64 = 0
    private var ahead: Int64
    private var behind: Int64 = 16 << 20
    private var fetched: Int64 = 0
    private var stallCount: Int64 = 0
    private var diskHitCount: Int64 = 0
    private var rateWindow: (start: Date, bytes: Int64) = (Date(), 0)
    private var rate: Double = 0
    private var sourceContentEpoch: UInt64 = 0
    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?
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

    public convenience init(source: ByteSource, cacheMB: Int = 64, chunkSize: Int = 2 << 20, cancellationToken: CancellationToken? = nil) {
        self.init(source: source, configuration: .init(mode: .memoryOnly, memoryMB: cacheMB), chunkSize: chunkSize, cancellationToken: cancellationToken)
    }
    public init(source: ByteSource, configuration: StreamingCacheConfiguration, chunkSize: Int = 2 << 20, cancellationToken: CancellationToken? = nil) {
        self.source = source; self.configuration = configuration
        self.sourceContentEpoch = (source as? HTTPSource)?.contentEpoch ?? 0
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

        if let cancellationToken {
            cancellationToken.onCancel { [weak self] in self?.cancelFromToken() }
            if cancellationToken.isCancelled {
                stopped = true
                source.cancel()
            }
        }

        if configuration.recoveryMaxRetries > 0 && configuration.recoveryTimeout > 0 {
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                self?.handleNetworkPathUpdate(path.status == .satisfied)
            }
            self.pathMonitor = monitor
            monitor.start(queue: DispatchQueue(label: "fusecore.cache.netmon", qos: .utility))
        }

        let isSingleStreamReader = String(reflecting: type(of: source)).contains("ReaderLazyByteSource")
        let workerCount = (configuration.mode == .legacy || eofOffset == nil || isSingleStreamReader) ? 1 : min(8, max(1, configuration.prefetchConcurrency))
        cond.lock()
        let alreadyStopped = stopped
        if !alreadyStopped {
            activeWorkers = workerCount
            for i in 0..<workerCount {
                let t = Thread { [weak self] in self?.prefetchLoop() }
                t.name = workerCount == 1 ? "fusecore.prefetch" : "fusecore.prefetch.\(i)"
                t.qualityOfService = .userInitiated
                workers.append(t)
                t.start()
            }
        }
        cond.unlock()
    }

    deinit {
        close()
        if avio != nil { av_freep(&avio!.pointee.buffer); avio_context_free(&avio) }
    }

    private func handleNetworkPathUpdate(_ satisfied: Bool) {
        cond.lock()
        let wasUnsatisfied = lastPathSatisfied == false
        lastPathSatisfied = satisfied
        if satisfied && wasUnsatisfied && !stopped {
            recoveryResumeAt = .distantPast
            recoveryWaveID &+= 1
            cond.broadcast()
        }
        cond.unlock()
    }

    private func cancelFromToken() {
        cond.lock()
        stopped = true
        recoveryResumeAt = .distantPast
        cond.broadcast()
        cond.unlock()
        pathMonitor?.cancel()
        pathMonitor = nil
        source.cancel()
    }

    /// Clears a transient recovery exhaustion failure and wakes prefetch workers.
    public func retry() {
        cond.lock()
        if !stopped && failure != nil && failureIsTransient {
            failure = nil
            failureIsTransient = false
            consecutiveTransientFailures = 0
            transientRecoveryStartedAt = nil
            recoveryResumeAt = .distantPast
            recoveryWaveID &+= 1
            cond.broadcast()
        }
        cond.unlock()
    }

    public func close() {
        cond.lock()
        let isWorkerThread = workers.contains { $0 === Thread.current }
        stopped = true
        recoveryResumeAt = .distantPast
        cond.broadcast()
        cond.unlock()

        pathMonitor?.cancel()
        pathMonitor = nil
        source.cancel()

        cond.lock()
        if !isWorkerThread {
            while activeWorkers > 0 {
                cond.wait(until: Date().addingTimeInterval(0.02))
            }
            workers.removeAll()
        }
        chunks.removeAll()
        partialChunks.removeAll()
        inFlight.removeAll()
        let activeDisk = disk
        disk = nil
        cond.unlock()
        activeDisk?.close()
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

    /// Condition must be held.
    private func windowRangeLocked() -> (first: Int64, last: Int64, behindChunks: Int64, capacityChunks: Int64) {
        let first = position / Int64(chunkSize)
        let capacity = disk?.limit ?? memoryLimit
        let capacityChunks = max(1, capacity / Int64(chunkSize))
        let reservedBehind = disk == nil ? min(behind / Int64(chunkSize), capacityChunks / 4) : 0
        let count = max(1, min(capacityChunks - reservedBehind, 1 + min(ahead, capacity) / Int64(chunkSize)))
        let last = first + min(count - 1, Int64.max / Int64(chunkSize) - first)
        return (first, last, reservedBehind, capacityChunks)
    }

    /// Condition must be held.
    private func nextChunkIndexLocked() -> Int64? {
        if stopped || failure != nil { return nil }
        if Date() < recoveryResumeAt { return nil }
        let window = windowRangeLocked()
        let first = window.first
        let last = window.last
        for index in first...last {
            if let end = eofOffset, index * Int64(chunkSize) >= end { break }
            if chunks[index] == nil && disk?.contains(index) != true && !inFlight.contains(index) {
                if index > first + 1 && disk == nil && Int64(chunks.count + inFlight.count) >= window.capacityChunks {
                    return nil
                }
                return index
            }
        }
        return nil
    }

    private func prefetchLoop() {
        defer {
            cond.lock()
            activeWorkers -= 1
            cond.broadcast()
            cond.unlock()
        }
        while true {
            cond.lock()
            var next: Int64?
            var capturedGen: UInt64 = 0
            var initialPartial = Data()
            var readWaveID: UInt64 = 0
            while !stopped {
                if failure != nil {
                    cond.wait()
                    continue
                }
                let now = Date()
                if now < recoveryResumeAt {
                    cond.wait(until: recoveryResumeAt)
                    continue
                }
                if let idx = nextChunkIndexLocked() {
                    next = idx
                    inFlight.insert(idx)
                    capturedGen = windowGeneration
                    initialPartial = partialChunks[idx] ?? Data()
                    readWaveID = recoveryWaveID
                    break
                }
                cond.wait(until: Date().addingTimeInterval(0.25))
            }
            if stopped { cond.unlock(); return }
            let index = next!
            var data = initialPartial
            var currentGen = capturedGen
            var chunkEpoch = sourceContentEpoch
            cond.unlock()

            var preempted = false
            do {
                while data.count < chunkSize {
                    cond.lock()
                    if stopped {
                        inFlight.remove(index)
                        cond.broadcast()
                        cond.unlock()
                        return
                    }
                    if let http = source as? HTTPSource {
                        let latestEpoch = http.contentEpoch
                        if latestEpoch != sourceContentEpoch {
                            sourceContentEpoch = latestEpoch
                            let oldDisk = invalidateCachedDataLocked()
                            inFlight.remove(index)
                            cond.broadcast()
                            cond.unlock()
                            oldDisk?.close()
                            preempted = true
                            break
                        }
                        chunkEpoch = latestEpoch
                    }
                    if windowGeneration != currentGen {
                        let w = windowRangeLocked()
                        let minKeep = max(0, w.first - w.behindChunks)
                        if index != w.first && (index < minKeep || index > w.last) {
                            partialChunks.removeValue(forKey: index)
                            inFlight.remove(index)
                            cond.broadcast()
                            cond.unlock()
                            preempted = true
                            break
                        }
                        currentGen = windowGeneration
                    }
                    readWaveID = recoveryWaveID
                    let isHot = (index == position / Int64(chunkSize))
                    let subStep: Int
                    if isHot || fetched < (2 << 20) {
                        subStep = min(chunkSize, 256 << 10)
                    } else if rate > Double(8 << 20) {
                        subStep = chunkSize
                    } else if rate > Double(2 << 20) {
                        subStep = min(chunkSize, 1 << 20)
                    } else {
                        subStep = min(chunkSize, 512 << 10)
                    }
                    cond.unlock()

                    let offset = index * Int64(chunkSize) + Int64(data.count)
                    let remaining = min(Int64(chunkSize - data.count), Int64(subStep), Int64.max - offset)
                    if remaining <= 0 { break }
                    let part = try source.read(at: offset, count: Int(remaining))
                    if let http = source as? HTTPSource {
                        let latestEpoch = http.contentEpoch
                        if latestEpoch != chunkEpoch {
                            cond.lock()
                            let oldDisk: StreamingDiskCache?
                            if latestEpoch != sourceContentEpoch {
                                sourceContentEpoch = latestEpoch
                                oldDisk = invalidateCachedDataLocked()
                            } else {
                                oldDisk = nil
                            }
                            partialChunks.removeValue(forKey: index)
                            inFlight.remove(index)
                            cond.broadcast()
                            cond.unlock()
                            oldDisk?.close()
                            preempted = true
                            break
                        }
                    }
                    if part.isEmpty {
                        if let expectedSize = source.size, offset < expectedSize {
                            throw HTTPSourceError.truncatedResponse
                        }
                        break
                    }
                    guard part.count <= chunkSize - data.count else { throw HTTPSourceError.invalidRange }
                    data.append(part)

                    cond.lock()
                    if consecutiveTransientFailures > 0 || recoveryResumeAt > .distantPast {
                        recoveryWaveID &+= 1
                    }
                    consecutiveTransientFailures = 0
                    transientRecoveryStartedAt = nil
                    recoveryResumeAt = .distantPast
                    if failure != nil && failureIsTransient {
                        failure = nil
                        failureIsTransient = false
                    }
                    if !stopped && data.count < chunkSize {
                        partialChunks[index] = data
                        cond.broadcast()
                    }
                    cond.unlock()
                }
                if preempted { continue }

                if let http = source as? HTTPSource, http.contentEpoch != chunkEpoch {
                    cond.lock()
                    let oldDisk: StreamingDiskCache?
                    if http.contentEpoch != sourceContentEpoch {
                        sourceContentEpoch = http.contentEpoch
                        oldDisk = invalidateCachedDataLocked()
                    } else {
                        oldDisk = nil
                    }
                    partialChunks.removeValue(forKey: index)
                    inFlight.remove(index)
                    cond.broadcast()
                    cond.unlock()
                    oldDisk?.close()
                    continue
                }

                // Store to disk outside CachingInput.cond so RAM reads & seeks are never blocked by disk I/O.
                cond.lock()
                let currentDisk = stopped ? nil : disk
                let currentPos = position / Int64(chunkSize)
                cond.unlock()
                if let currentDisk, !data.isEmpty {
                    do {
                        try currentDisk.store(data, at: index, protecting: currentPos)
                    } catch {
                        currentDisk.close()
                        cond.lock()
                        if self.disk === currentDisk { self.disk = nil }
                        cond.unlock()
                    }
                }

                cond.lock()
                inFlight.remove(index)
                partialChunks.removeValue(forKey: index)
                if stopped { cond.unlock(); return }
                if let http = source as? HTTPSource, http.contentEpoch != chunkEpoch || sourceContentEpoch != chunkEpoch {
                    if http.contentEpoch != sourceContentEpoch {
                        sourceContentEpoch = http.contentEpoch
                        let oldDisk = invalidateCachedDataLocked()
                        cond.broadcast()
                        cond.unlock()
                        oldDisk?.close()
                    } else {
                        cond.broadcast()
                        cond.unlock()
                    }
                    continue
                }
                if !source.isInteractiveStream, source.size == nil, data.count < chunkSize {
                    let candidateEOF = index * Int64(chunkSize) + Int64(data.count)
                    eofOffset = eofOffset.map { min($0, candidateEOF) } ?? candidateEOF
                }
                fetched += Int64(data.count)
                let elapsed = Date().timeIntervalSince(rateWindow.start)
                if elapsed > 1 { rate = Double(fetched - rateWindow.bytes) / elapsed; rateWindow = (Date(), fetched) }
                if consecutiveTransientFailures > 0 || recoveryResumeAt > .distantPast {
                    recoveryWaveID &+= 1
                }
                consecutiveTransientFailures = 0
                transientRecoveryStartedAt = nil
                recoveryResumeAt = .distantPast
                if failure != nil && failureIsTransient {
                    failure = nil
                    failureIsTransient = false
                }
                let current = position / Int64(chunkSize)
                // Keep the current demand chunk even when a seek raced the network fetch.
                chunks[index] = data
                evictMemory(protecting: current)
                cond.broadcast()
                cond.unlock()
            } catch {
                cond.lock()
                inFlight.remove(index)
                if stopped {
                    partialChunks.removeValue(forKey: index)
                    cond.broadcast()
                    cond.unlock()
                    return
                }
                if Self.isTransientError(error) {
                    let now = Date()
                    if failure == nil && readWaveID == recoveryWaveID && now >= recoveryResumeAt {
                        recoveryWaveID &+= 1
                        consecutiveTransientFailures += 1
                        if transientRecoveryStartedAt == nil { transientRecoveryStartedAt = now }
                        let elapsed = now.timeIntervalSince(transientRecoveryStartedAt!)
                        let withinBudget = configuration.recoveryMaxRetries > 0
                            && configuration.recoveryTimeout > 0
                            && consecutiveTransientFailures <= configuration.recoveryMaxRetries
                            && elapsed < configuration.recoveryTimeout
                        if withinBudget {
                            let base = configuration.recoveryInitialBackoff * pow(2.0, Double(min(6, consecutiveTransientFailures - 1)))
                            let delay = min(configuration.recoveryMaxBackoff, base)
                            let jitter = delay * Double.random(in: -0.1...0.1)
                            let resumeAt = now.addingTimeInterval(max(0.01, delay + jitter))
                            recoveryResumeAt = max(recoveryResumeAt, resumeAt)
                        } else {
                            failure = error
                            failureIsTransient = true
                        }
                    }
                    cond.broadcast()
                    cond.unlock()
                    continue
                }
                partialChunks.removeValue(forKey: index)
                failure = error
                failureIsTransient = false
                if error as? HTTPSourceError == .resourceChanged {
                    let oldDisk = invalidateCachedDataLocked()
                    cond.broadcast()
                    cond.unlock()
                    oldDisk?.close()
                    continue
                }
                cond.broadcast()
                cond.unlock()
            }
        }
    }

    static func isTransientError(_ error: Error) -> Bool {
        if let httpErr = error as? HTTPSourceError {
            switch httpErr {
            case .truncatedResponse:
                return true
            case .status(let code):
                return code == 408 || code == 429 || (500...599).contains(code)
            case .cancelled, .rangeUnsupported, .invalidRange, .resourceChanged:
                return false
            }
        }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .dataNotAllowed, .internationalRoamingOff:
                return true
            default:
                return false
            }
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            let transientPOSIX: Set<Int> = [
                Int(ECONNRESET), Int(ETIMEDOUT), Int(EPIPE),
                Int(ENETDOWN), Int(ENETUNREACH), Int(EHOSTUNREACH), Int(ECONNREFUSED)
            ]
            return transientPOSIX.contains(ns.code)
        }
        return false
    }

    private func invalidateCachedDataLocked() -> StreamingDiskCache? {
        chunks.removeAll()
        partialChunks.removeAll()
        let oldDisk = disk
        disk = nil
        eofOffset = source.isInteractiveStream ? nil : source.size
        windowGeneration &+= 1
        return oldDisk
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
            if let http = source as? HTTPSource, http.contentEpoch != sourceContentEpoch {
                sourceContentEpoch = http.contentEpoch
                let oldDisk = invalidateCachedDataLocked()
                cond.unlock()
                oldDisk?.close()
                cond.lock()
                continue
            }
            if let end = eofOffset, position >= end { return ff_averror_eof() }
            let index = position / Int64(chunkSize)
            let offset = Int(position % Int64(chunkSize))
            if let chunk = chunks[index] {
                if offset >= chunk.count { return ff_averror_eof() }
                let count = min(size, chunk.count - offset)
                chunk.withUnsafeBytes { buffer.update(from: $0.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: count) }
                position += Int64(count); cond.broadcast(); return Int32(count)
            }
            if let d = disk, d.contains(index) {
                let readEpoch = sourceContentEpoch
                cond.unlock()
                let diskValue = d.read(index)
                cond.lock()
                if stopped { return ff_averror(ECANCELED) }
                if let http = source as? HTTPSource, http.contentEpoch != sourceContentEpoch {
                    sourceContentEpoch = http.contentEpoch
                    let oldDisk = invalidateCachedDataLocked()
                    cond.unlock()
                    oldDisk?.close()
                    cond.lock()
                    continue
                }
                if self.disk !== d || readEpoch != sourceContentEpoch { continue }
                if let value = diskValue {
                    if chunks[index] == nil {
                        chunks[index] = value
                        diskHitCount += 1
                        evictMemory(protecting: position / Int64(chunkSize))
                    }
                    continue
                }
            }
            if let partial = partialChunks[index], offset < partial.count {
                let count = min(size, partial.count - offset)
                partial.withUnsafeBytes { buffer.update(from: $0.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: count) }
                position += Int64(count); cond.broadcast(); return Int32(count)
            }
            if failure != nil { return ff_averror(EIO) }
            if !waited { stallCount += 1; waited = true }
            cond.broadcast(); cond.wait(until: Date().addingTimeInterval(0.05))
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
        case SEEK_END: guard let size = source.size ?? eofOffset else { return -1 }; origin = size
        default: return -1
        }
        let (target, overflow) = origin.addingReportingOverflow(offset)
        guard !overflow, target >= 0 else { return -1 }
        let shouldRefreshWave = target != position || (failure != nil && failureIsTransient)
        position = target
        windowGeneration &+= 1
        if shouldRefreshWave {
            if failure != nil && failureIsTransient {
                failure = nil
                failureIsTransient = false
            }
            consecutiveTransientFailures = 0
            transientRecoveryStartedAt = nil
            recoveryResumeAt = .distantPast
            recoveryWaveID &+= 1
        }
        cond.broadcast()
        return target
    }
}
