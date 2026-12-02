import CFFmpeg
import Foundation
import Network

/// Bounded streaming cache and AVIO bridge. Memory-only and legacy never write video bytes to disk.
/// Auto/Limited add a session-private disk tier and retain useful data across seeks.
/// Supports Infuse-style coalesced sequential streaming runs, window-aware + header/footer-pinned
/// disk eviction, forward-seek absorption, progressive partial-chunk wakeups, seek preemption,
/// and exponential-backoff recovery across transient network disruptions.
public final class CachingInput: @unchecked Sendable {
    public static let defaultChunkSize = 2 << 20
    public static let defaultStreamingChunkSize = 8 << 20
    public static let defaultLegacyChunkSize = 1 << 20

    public let source: ByteSource
    public let chunkSize: Int
    public let configuration: StreamingCacheConfiguration
    private let memoryLimit: Int64
    private var disk: StreamingDiskCache?
    private let diskWriteQueue = DispatchQueue(label: "fusecore.cache.diskwrite", qos: .utility)
    private var pendingDisk: [Int64: (data: Data, epoch: UInt64)] = [:]
    private var pendingDiskTasks = 0
    private var chunks: [Int64: Data] = [:]
    private var partialChunks: [Int64: Data] = [:]
    private var inFlight: Set<Int64> = []
    private var inFlightCancels: [Int64: CancellationToken] = [:]
    private var activeRuns: [UUID: ActiveStreamRun] = [:]
    private var completedChunksInEpoch: Set<Int64> = []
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
    private var reFetchCount: Int64 = 0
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
    public var reFetches: Int64 { cond.lock(); defer { cond.unlock() }; return reFetchCount }
    public var throughput: Double { cond.lock(); defer { cond.unlock() }; return rate }
    public var bufferedAhead: Int64 { cond.lock(); defer { cond.unlock() }; return contiguousAhead() }
    public var snapshot: StreamingCacheSnapshot {
        cond.lock(); defer { cond.unlock() }
        return StreamingCacheSnapshot(
            mode: configuration.mode,
            memoryBytes: chunks.values.reduce(0) { $0 + Int64($1.count) },
            diskBytes: disk?.bytes ?? 0,
            memoryLimit: memoryLimit,
            diskLimit: disk?.limit ?? 0,
            bytesFetched: fetched,
            diskHits: diskHitCount,
            stalls: stallCount,
            throughput: rate,
            bufferedAhead: contiguousAhead(),
            diskAvailable: disk != nil,
            diskEvictions: disk?.evictions ?? 0,
            reFetches: reFetchCount
        )
    }

    public convenience init(source: ByteSource, cacheMB: Int = 64, chunkSize: Int? = nil, cancellationToken: CancellationToken? = nil) {
        self.init(source: source, configuration: .init(mode: .memoryOnly, memoryMB: cacheMB), chunkSize: chunkSize, cancellationToken: cancellationToken)
    }

    public init(source: ByteSource, configuration: StreamingCacheConfiguration, chunkSize: Int? = nil, cancellationToken: CancellationToken? = nil) {
        self.source = source; self.configuration = configuration
        self.sourceContentEpoch = (source as? HTTPSource)?.contentEpoch ?? 0
        eofOffset = source.isInteractiveStream ? nil : source.size
        // Configured limits are hard bounds. Clamp pathological public input before shifting/allocating.
        let memory = Int64(min(2048, max(1, configuration.memoryMB))) << 20
        let resolvedChunkSize: Int
        if let chunkSize {
            resolvedChunkSize = chunkSize
        } else if configuration.mode == .legacy {
            resolvedChunkSize = Self.defaultLegacyChunkSize
        } else if source is StreamingByteSource {
            // Keep at least 4 chunks fitting in RAM so memory-only mode always has prefetch headroom,
            // while scaling up to 8 MiB on default (>=64 MiB) budgets (coalesced runs further amortize TTFB).
            resolvedChunkSize = min(Self.defaultStreamingChunkSize, max(Self.defaultChunkSize, Int(memory / 4)))
        } else {
            resolvedChunkSize = Self.defaultChunkSize
        }
        self.chunkSize = min(max(1, resolvedChunkSize), Int(memory))
        memoryLimit = memory
        if configuration.mode == .automatic || configuration.mode == .limited {
            let requested = Int64(min(65536, max(0, configuration.diskMB))) << 20
            disk = StreamingDiskCache(root: configuration.directory, limit: requested)
            if let disk, disk.limit < Int64(self.chunkSize) { disk.close(); self.disk = nil }
        }
        if let disk {
            // Reserve up to 64 MiB (capped at 1/8 of disk budget) behind playhead so 10-15s rewind seeks hit disk cleanly.
            behind = max(16 << 20, min(64 << 20, disk.limit / 8))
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

    /// Whether sequential multi-chunk coalesced streaming Range requests are enabled for this session.
    private var coalescedStreamingEnabled: Bool {
        guard source is StreamingByteSource,
              configuration.mode != .legacy,
              configuration.coalescedRunChunks > 1 else { return false }
        // Only coalesce on real playback budgets (>= 64 MiB RAM or active disk tier) so small-memory
        // unit tests keep strict 1-chunk-per-request granularity.
        return disk != nil || memoryLimit >= (64 << 20)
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
        let cancels = collectAllInFlightCancelsLocked()
        cond.broadcast()
        cond.unlock()
        cancels.forEach { $0.cancel() }
        pathMonitor?.cancel()
        pathMonitor = nil
        source.cancel()
    }

    /// Condition must be held.
    private func collectAllInFlightCancelsLocked() -> [CancellationToken] {
        var cancels = Array(inFlightCancels.values)
        inFlightCancels.removeAll()
        for run in activeRuns.values { cancels.append(run.token) }
        activeRuns.removeAll()
        return cancels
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
        let cancels = collectAllInFlightCancelsLocked()
        cond.broadcast()
        cond.unlock()

        cancels.forEach { $0.cancel() }
        pathMonitor?.cancel()
        pathMonitor = nil
        source.cancel()

        cond.lock()
        if !isWorkerThread {
            while activeWorkers > 0 || pendingDiskTasks > 0 {
                cond.wait(until: Date().addingTimeInterval(0.02))
            }
            workers.removeAll()
        }
        chunks.removeAll()
        partialChunks.removeAll()
        pendingDisk.removeAll()
        inFlight.removeAll()
        inFlightCancels.removeAll()
        activeRuns.removeAll()
        completedChunksInEpoch.removeAll()
        let activeDisk = disk
        disk = nil
        cond.unlock()
        activeDisk?.close()
    }

    /// Condition must be held. Only count contiguous cached bytes, including a short EOF chunk
    /// and any leading partial chunk streaming immediately after the last complete chunk.
    private func contiguousAhead() -> Int64 {
        var index = position / Int64(chunkSize), count: Int64 = 0
        while let length = chunks[index]?.count ?? pendingDisk[index]?.data.count ?? disk?.length(index) {
            if length == 0 { break }
            count += Int64(length)
            if length < chunkSize { break }; index += 1
        }
        if chunks[index] == nil, pendingDisk[index] == nil, disk?.length(index) == nil,
           let partial = partialChunks[index], !partial.isEmpty {
            count += Int64(partial.count)
        }
        return max(0, count - position % Int64(chunkSize))
    }

    /// Condition must be held.
    private func isCachedLocked(_ index: Int64) -> Bool {
        chunks[index] != nil || pendingDisk[index] != nil || disk?.contains(index) == true
    }

    /// Condition must be held. Container header & footer chunks pinned in disk cache (MKV Header/Cues, MP4 moov).
    private func pinnedChunkIndicesLocked() -> Set<Int64> {
        guard let disk else { return [] }
        let capacityChunks = disk.limit / Int64(chunkSize)
        guard capacityChunks >= 8, let end = eofOffset, end > Int64(chunkSize) * 4 else { return [] }
        let lastChunk = (end - 1) / Int64(chunkSize)
        var pins: Set<Int64> = [0, lastChunk]
        if lastChunk > 1 && disk.contains(1) { pins.insert(1) }
        return pins
    }

    /// Condition must be held.
    private func windowRangeLocked() -> (first: Int64, last: Int64, behindChunks: Int64, capacityChunks: Int64) {
        let first = position / Int64(chunkSize)
        let capacity = disk?.limit ?? memoryLimit
        let capacityChunks = max(1, capacity / Int64(chunkSize))
        let maxBehindChunks: Int64
        if disk == nil {
            maxBehindChunks = min(behind / Int64(chunkSize), capacityChunks / 4)
        } else if capacityChunks >= 12 {
            maxBehindChunks = min(behind / Int64(chunkSize), max(2, capacityChunks / 8))
        } else {
            maxBehindChunks = 0
        }
        // Only reserve slots for behind/pinned chunks that actually exist outside the forward window so
        // starting at offset 0 still fills the full configured disk/memory cache capacity.
        let actualBehind = min(first, maxBehindChunks)
        let pins = pinnedChunkIndicesLocked()
        let externalPinnedOnDisk: Int64
        if let disk, !pins.isEmpty {
            externalPinnedOnDisk = Int64(pins.filter { $0 < first && disk.contains($0) }.count
                + (pins.filter { $0 >= first && disk.contains($0) && $0 > first + max(0, capacityChunks - actualBehind - 1) }.count))
        } else {
            externalPinnedOnDisk = 0
        }
        let usableForward = max(1, capacityChunks - actualBehind - externalPinnedOnDisk)
        let count = max(1, min(usableForward, 1 + min(ahead, capacity) / Int64(chunkSize)))
        let last = first + min(count - 1, Int64.max / Int64(chunkSize) - first)
        return (first, last, maxBehindChunks, capacityChunks)
    }

    /// Condition must be held. Claims either a single chunk (legacy / non-coalesced) or a contiguous
    /// coalesced run of uncached chunks for sequential streaming.
    private func claimNextWorkLocked() -> ClosedRange<Int64>? {
        if stopped || failure != nil { return nil }
        if Date() < recoveryResumeAt { return nil }
        let window = windowRangeLocked()
        let first = window.first

        // In coalesced HTTPSource streaming mode, avoid launching competing background HTTP/2 streams on
        // the same connection when a sequential run is already advancing the frontier; immediately allow
        // another worker only if the hot demand chunk `first` is uncached and not covered by any active run.
        let coalesce = coalescedStreamingEnabled
        if coalesce && source is HTTPSource && !activeRuns.isEmpty {
            let hotCovered = isCachedLocked(first) || inFlight.contains(first)
            if hotCovered { return nil }
        }

        // Only restrict far-ahead background workers when the hot chunk itself isn't cached or in-flight yet.
        let hotMissing = !isCachedLocked(first) && !inFlight.contains(first)
        let last = (hotMissing && !coalesce) ? min(window.last, first + 1) : window.last

        var startIndex: Int64?
        for index in first...last {
            if let end = eofOffset, index * Int64(chunkSize) >= end { break }
            if !isCachedLocked(index) && !inFlight.contains(index) {
                if index > first + 1 && disk == nil && Int64(chunks.count + inFlight.count) >= window.capacityChunks {
                    return nil
                }
                startIndex = index
                break
            }
        }
        guard let start = startIndex else { return nil }

        let maxRun = coalesce ? Int64(configuration.coalescedRunChunks) : 1
        var end = start
        if maxRun > 1 {
            let maxCandidate = min(window.last, start + maxRun - 1)
            if start < maxCandidate {
                for idx in (start + 1)...maxCandidate {
                    if let eof = eofOffset, idx * Int64(chunkSize) >= eof { break }
                    if isCachedLocked(idx) || inFlight.contains(idx) { break }
                    if disk == nil && Int64(chunks.count + inFlight.count) + (idx - start + 1) > window.capacityChunks { break }
                    end = idx
                }
            }
        }
        for idx in start...end {
            inFlight.insert(idx)
            if completedChunksInEpoch.contains(idx) {
                reFetchCount += 1
            }
        }
        return start...end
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
            var claimedRange: ClosedRange<Int64>?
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
                if let range = claimNextWorkLocked() {
                    claimedRange = range
                    capturedGen = windowGeneration
                    initialPartial = partialChunks[range.lowerBound] ?? Data()
                    readWaveID = recoveryWaveID
                    break
                }
                cond.wait(until: Date().addingTimeInterval(0.25))
            }
            if stopped { cond.unlock(); return }
            let range = claimedRange!
            let startIndex = range.lowerBound
            let endIndex = range.upperBound
            let streamState = StreamRunState(
                startIndex: startIndex,
                endIndex: endIndex,
                initialData: initialPartial,
                currentGen: capturedGen,
                chunkEpoch: sourceContentEpoch
            )
            cond.unlock()

            var activeRequestToken: CancellationToken?
            var activeRunID: UUID?
            do {
                if let streaming = source as? StreamingByteSource {
                    while true {
                        cond.lock()
                        if stopped {
                            releaseUnfinishedRunLocked(streamState, runID: activeRunID)
                            cond.broadcast()
                            cond.unlock()
                            return
                        }
                        if streamState.currentIndex > streamState.endIndex {
                            cond.unlock()
                            break
                        }
                        if let http = source as? HTTPSource {
                            let latestEpoch = http.contentEpoch
                            if latestEpoch != sourceContentEpoch {
                                sourceContentEpoch = latestEpoch
                                let oldDisk = invalidateCachedDataLocked()
                                releaseUnfinishedRunLocked(streamState, runID: activeRunID)
                                streamState.preempted = true
                                cond.broadcast()
                                cond.unlock()
                                closeDiskSerialized(oldDisk)
                                break
                            }
                            streamState.chunkEpoch = latestEpoch
                        }
                        if windowGeneration != streamState.currentGen {
                            if shouldPreemptRunLocked(streamState) {
                                releaseUnfinishedRunLocked(streamState, runID: activeRunID, dropPartial: true)
                                streamState.preempted = true
                                cond.broadcast()
                                cond.unlock()
                                break
                            }
                            streamState.currentGen = windowGeneration
                        }
                        let curIdx = streamState.currentIndex
                        let curPartialCount = streamState.data.count
                        let startOffset = curIdx * Int64(chunkSize) + Int64(curPartialCount)
                        let rawEndExclusive = (streamState.endIndex + 1) * Int64(chunkSize)
                        let boundedEnd = eofOffset.map { min($0, rawEndExclusive) } ?? rawEndExclusive
                        let remaining = max(0, min(boundedEnd - startOffset, Int64(Int.max)))
                        if remaining <= 0 {
                            // Flush any non-empty trailing chunk at exact EOF.
                            if !streamState.data.isEmpty {
                                let finishedData = streamState.data
                                streamState.data = Data()
                                streamState.reservedCapacity = false
                                commitChunkLocked(index: curIdx, data: finishedData, chunkEpoch: streamState.chunkEpoch, asyncDisk: streamState.isMultiChunk)
                                streamState.currentIndex += 1
                            }
                            releaseUnfinishedRunLocked(streamState, runID: activeRunID)
                            cond.broadcast()
                            cond.unlock()
                            break
                        }
                        readWaveID = recoveryWaveID
                        let requestToken = CancellationToken()
                        let runID = UUID()
                        activeRequestToken = requestToken
                        activeRunID = runID
                        let activeRun = ActiveStreamRun(
                            id: runID,
                            startIndex: curIdx,
                            endIndex: streamState.endIndex,
                            startOffset: startOffset,
                            token: requestToken
                        )
                        activeRuns[runID] = activeRun
                        for idx in curIdx...streamState.endIndex {
                            inFlightCancels[idx] = requestToken
                        }
                        cond.unlock()

                        let received = try streaming.readStreaming(
                            at: startOffset,
                            count: Int(remaining),
                            cancellationToken: requestToken
                        ) { [weak self] part in
                            guard let self else { return false }
                            var diskToClose: StreamingDiskCache?
                            self.cond.lock()
                            if self.stopped || requestToken.isCancelled {
                                streamState.preempted = true
                                self.cond.unlock()
                                return false
                            }
                            if let http = self.source as? HTTPSource {
                                let latestEpoch = http.contentEpoch
                                if latestEpoch != streamState.chunkEpoch {
                                    if latestEpoch != self.sourceContentEpoch {
                                        self.sourceContentEpoch = latestEpoch
                                        diskToClose = self.invalidateCachedDataLocked()
                                    }
                                    if streamState.data.isEmpty && streamState.currentIndex == streamState.startIndex {
                                        streamState.chunkEpoch = latestEpoch
                                    } else {
                                        self.partialChunks.removeValue(forKey: streamState.currentIndex)
                                        streamState.preempted = true
                                        self.cond.broadcast()
                                        self.cond.unlock()
                                        self.closeDiskSerialized(diskToClose)
                                        return false
                                    }
                                }
                            }
                            if self.windowGeneration != streamState.currentGen {
                                if self.shouldPreemptRunLocked(streamState) {
                                    self.partialChunks.removeValue(forKey: streamState.currentIndex)
                                    streamState.preempted = true
                                    self.cond.broadcast()
                                    self.cond.unlock()
                                    self.closeDiskSerialized(diskToClose)
                                    return false
                                }
                                streamState.currentGen = self.windowGeneration
                            }

                            var cursor = part.startIndex
                            while cursor < part.endIndex {
                                let idx = streamState.currentIndex
                                guard idx <= streamState.endIndex else {
                                    streamState.invalidRange = true
                                    self.cond.unlock()
                                    self.closeDiskSerialized(diskToClose)
                                    return false
                                }
                                let spaceInChunk = self.chunkSize - streamState.data.count
                                let take = min(spaceInChunk, part.distance(from: cursor, to: part.endIndex))
                                guard take > 0 else {
                                    streamState.invalidRange = true
                                    self.cond.unlock()
                                    self.closeDiskSerialized(diskToClose)
                                    return false
                                }
                                let sliceEnd = part.index(cursor, offsetBy: take)
                                // Drop dictionary's shared reference before mutating so Data appends in-place (O(1) COW).
                                self.partialChunks.removeValue(forKey: idx)
                                if !streamState.reservedCapacity {
                                    streamState.data.reserveCapacity(self.chunkSize)
                                    streamState.reservedCapacity = true
                                }
                                streamState.data.append(contentsOf: part[cursor..<sliceEnd])
                                cursor = sliceEnd

                                self.recordFetchedBytesLocked(Int64(take))
                                self.clearTransientFailureLocked()
                                self.activeRuns[runID]?.bytesDelivered += Int64(take)

                                let chunkEndOffset = idx * Int64(self.chunkSize) + Int64(streamState.data.count)
                                let hitEOF = self.eofOffset.map { chunkEndOffset >= $0 } ?? false
                                if streamState.data.count >= self.chunkSize || hitEOF {
                                    let completedData = streamState.data
                                    streamState.data = Data()
                                    streamState.reservedCapacity = false
                                    if streamState.isMultiChunk {
                                        // Coalesced run: commit each completed chunk immediately to RAM + async disk
                                        // so avRead & subsequent chunks don't stall waiting for the full 64 MiB range.
                                        self.commitChunkLocked(
                                            index: idx,
                                            data: completedData,
                                            chunkEpoch: streamState.chunkEpoch,
                                            asyncDisk: true
                                        )
                                        self.inFlightCancels.removeValue(forKey: idx)
                                        self.activeRuns[runID]?.startIndex = idx + 1
                                        streamState.currentIndex += 1
                                    } else {
                                        // Single-chunk streaming: hand data back to worker loop for synchronous disk store.
                                        streamState.completedSingleChunk = completedData
                                        streamState.currentIndex += 1
                                    }
                                    self.cond.broadcast()
                                } else if !self.stopped {
                                    self.partialChunks[idx] = streamState.data
                                    self.cond.broadcast()
                                }
                            }
                            self.cond.unlock()
                            self.closeDiskSerialized(diskToClose)
                            return true
                        }

                        cond.lock()
                        if let runID = activeRunID {
                            activeRuns.removeValue(forKey: runID)
                            activeRunID = nil
                        }
                        if streamState.currentIndex <= streamState.endIndex {
                            for idx in streamState.currentIndex...streamState.endIndex {
                                inFlightCancels.removeValue(forKey: idx)
                            }
                        }
                        let wasInvalidRange = streamState.invalidRange
                        let wasPreempted = streamState.preempted
                        let afterIdx = streamState.currentIndex
                        let afterPartialCount = streamState.data.count
                        if wasPreempted && !wasInvalidRange {
                            releaseUnfinishedRunLocked(streamState, runID: nil, dropPartial: true)
                            cond.broadcast()
                        }
                        cond.unlock()

                        if wasInvalidRange { throw HTTPSourceError.invalidRange }
                        if wasPreempted { break }
                        if afterIdx > streamState.endIndex { break }
                        if received == 0 {
                            if let expectedSize = source.size, startOffset < expectedSize {
                                throw HTTPSourceError.truncatedResponse
                            }
                            // Unknown-size stream reached clean EOF inside current chunk.
                            cond.lock()
                            if !streamState.data.isEmpty {
                                let tail = streamState.data
                                streamState.data = Data()
                                if streamState.isMultiChunk {
                                    commitChunkLocked(index: afterIdx, data: tail, chunkEpoch: streamState.chunkEpoch, asyncDisk: true)
                                } else {
                                    streamState.completedSingleChunk = tail
                                }
                                streamState.currentIndex += 1
                            }
                            releaseUnfinishedRunLocked(streamState, runID: nil)
                            cond.broadcast()
                            cond.unlock()
                            break
                        }
                        if received < Int(remaining) {
                            let newOffset = afterIdx * Int64(chunkSize) + Int64(afterPartialCount)
                            if let expectedSize = source.size, newOffset < expectedSize {
                                throw HTTPSourceError.truncatedResponse
                            }
                            cond.lock()
                            if !streamState.data.isEmpty {
                                let tail = streamState.data
                                streamState.data = Data()
                                if streamState.isMultiChunk {
                                    commitChunkLocked(index: afterIdx, data: tail, chunkEpoch: streamState.chunkEpoch, asyncDisk: true)
                                } else {
                                    streamState.completedSingleChunk = tail
                                }
                                streamState.currentIndex += 1
                            }
                            releaseUnfinishedRunLocked(streamState, runID: nil)
                            cond.broadcast()
                            cond.unlock()
                            break
                        }
                    }

                    // For single-chunk streaming mode, preserve synchronous disk write before finalizing inFlight.
                    if !streamState.isMultiChunk {
                        cond.lock()
                        let wasPreempted = streamState.preempted
                        let singleData = streamState.completedSingleChunk ?? streamState.data
                        let chunkEpoch = streamState.chunkEpoch
                        cond.unlock()
                        if !wasPreempted {
                            finalizeSingleChunk(index: startIndex, data: singleData, chunkEpoch: chunkEpoch)
                        }
                    } else {
                        cond.lock()
                        releaseUnfinishedRunLocked(streamState, runID: activeRunID)
                        cond.broadcast()
                        cond.unlock()
                    }
                    continue
                } else {
                    let index = startIndex
                    while streamState.data.count < chunkSize {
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
                                closeDiskSerialized(oldDisk)
                                streamState.preempted = true
                                break
                            }
                            streamState.chunkEpoch = latestEpoch
                        }
                        if windowGeneration != streamState.currentGen {
                            let w = windowRangeLocked()
                            let minKeep = max(0, w.first - w.behindChunks)
                            if index != w.first && (index < minKeep || index > w.last) {
                                partialChunks.removeValue(forKey: index)
                                inFlight.remove(index)
                                cond.broadcast()
                                cond.unlock()
                                streamState.preempted = true
                                break
                            }
                            streamState.currentGen = windowGeneration
                        }
                        readWaveID = recoveryWaveID
                        let isHot = (index == position / Int64(chunkSize))
                        let subStep = (isHot && streamState.data.isEmpty) ? min(chunkSize, 256 << 10) : chunkSize
                        cond.unlock()

                        let offset = index * Int64(chunkSize) + Int64(streamState.data.count)
                        let remaining = min(Int64(chunkSize - streamState.data.count), Int64(subStep), Int64.max - offset)
                        if remaining <= 0 { break }
                        let part = try source.read(at: offset, count: Int(remaining))
                        if let http = source as? HTTPSource {
                            let latestEpoch = http.contentEpoch
                            if latestEpoch != streamState.chunkEpoch {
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
                                closeDiskSerialized(oldDisk)
                                streamState.preempted = true
                                break
                            }
                        }
                        if part.isEmpty {
                            if let expectedSize = source.size, offset < expectedSize {
                                throw HTTPSourceError.truncatedResponse
                            }
                            break
                        }
                        guard part.count <= chunkSize - streamState.data.count else { throw HTTPSourceError.invalidRange }
                        streamState.data.append(part)

                        cond.lock()
                        recordFetchedBytesLocked(Int64(part.count))
                        clearTransientFailureLocked()
                        if !stopped && streamState.data.count < chunkSize {
                            partialChunks[index] = streamState.data
                            cond.broadcast()
                        }
                        cond.unlock()
                    }
                    cond.lock()
                    let wasPreempted = streamState.preempted
                    let data = streamState.data
                    let chunkEpoch = streamState.chunkEpoch
                    cond.unlock()
                    if wasPreempted { continue }
                    finalizeSingleChunk(index: index, data: data, chunkEpoch: chunkEpoch)
                }
            } catch {
                cond.lock()
                releaseUnfinishedRunLocked(streamState, runID: activeRunID, dropPartial: false)
                if stopped {
                    partialChunks.removeValue(forKey: streamState.currentIndex)
                    cond.broadcast()
                    cond.unlock()
                    return
                }
                // Seek or epoch preemption cancelled only this in-flight request; immediately re-schedule.
                if (activeRequestToken?.isCancelled == true || streamState.preempted),
                   error as? HTTPSourceError == .cancelled {
                    partialChunks.removeValue(forKey: streamState.currentIndex)
                    cond.broadcast()
                    cond.unlock()
                    continue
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
                partialChunks.removeValue(forKey: streamState.currentIndex)
                failure = error
                failureIsTransient = false
                if error as? HTTPSourceError == .resourceChanged {
                    let oldDisk = invalidateCachedDataLocked()
                    cond.broadcast()
                    cond.unlock()
                    closeDiskSerialized(oldDisk)
                    continue
                }
                cond.broadcast()
                cond.unlock()
            }
        }
    }

    /// Condition must be held. Releases `inFlight` and `inFlightCancels` for all chunks in a run that have not finished.
    private func releaseUnfinishedRunLocked(_ state: StreamRunState, runID: UUID?, dropPartial: Bool = false) {
        if let runID { activeRuns.removeValue(forKey: runID) }
        if state.currentIndex <= state.endIndex {
            for idx in state.currentIndex...state.endIndex {
                inFlight.remove(idx)
                inFlightCancels.removeValue(forKey: idx)
            }
        }
        if dropPartial {
            partialChunks.removeValue(forKey: state.currentIndex)
        }
    }

    /// Condition must be held. Checks if a seek has moved playback far enough away that this run should stop.
    private func shouldPreemptRunLocked(_ state: StreamRunState) -> Bool {
        let w = windowRangeLocked()
        let minKeep = max(0, w.first - w.behindChunks)
        // If playback moved into (or slightly ahead of) this run within absorption distance, keep streaming!
        if w.first >= state.currentIndex && w.first <= state.endIndex {
            let frontierOffset = state.currentIndex * Int64(chunkSize) + Int64(state.data.count)
            if position <= frontierOffset || (position - frontierOffset) <= configuration.forwardSeekAbsorptionBytes {
                return false
            }
            // Target is further ahead inside the same run beyond absorption threshold: cancel & jump directly.
            return true
        }
        // If the new demand chunk is already cached locally and this run stays within the new window, keep it!
        if isCachedLocked(w.first), state.currentIndex >= minKeep && state.currentIndex <= w.last {
            return false
        }
        // If a multi-chunk HTTP run is prefetching far ahead while playback jumped to an uncached chunk, yield immediately.
        if state.isMultiChunk && source is HTTPSource && !isCachedLocked(w.first) {
            return true
        }
        // Keep single-chunk fetches that remain inside the active keep window.
        return state.currentIndex != w.first && (state.currentIndex < minKeep || state.currentIndex > w.last)
    }

    /// Condition must be held. Commits a completed chunk to RAM, updates EOF/epoch state, and optionally
    /// schedules an asynchronous window-aware disk write.
    private func commitChunkLocked(index: Int64, data: Data, chunkEpoch: UInt64, asyncDisk: Bool) {
        inFlight.remove(index)
        inFlightCancels.removeValue(forKey: index)
        partialChunks.removeValue(forKey: index)
        guard !stopped else { return }
        if !source.isInteractiveStream, source.size == nil, data.count < chunkSize {
            let candidateEOF = index * Int64(chunkSize) + Int64(data.count)
            eofOffset = eofOffset.map { min($0, candidateEOF) } ?? candidateEOF
        }
        clearTransientFailureLocked()
        completedChunksInEpoch.insert(index)
        let current = position / Int64(chunkSize)
        chunks[index] = data
        evictMemory(protecting: current)
        if asyncDisk, let currentDisk = disk, !data.isEmpty {
            let w = windowRangeLocked()
            let pins = pinnedChunkIndicesLocked()
            pendingDisk[index] = (data, chunkEpoch)
            pendingDiskTasks += 1
            diskWriteQueue.async { [weak self] in
                guard let self else { return }
                var diskFailed = false
                do {
                    _ = try currentDisk.store(
                        data,
                        at: index,
                        protecting: w.first,
                        windowLast: w.last,
                        behindChunks: w.behindChunks,
                        pinned: pins
                    )
                } catch {
                    diskFailed = true
                    currentDisk.close()
                }
                self.cond.lock()
                if diskFailed, self.disk === currentDisk {
                    self.disk = nil
                }
                if self.pendingDisk[index]?.epoch == chunkEpoch {
                    self.pendingDisk.removeValue(forKey: index)
                }
                self.pendingDiskTasks -= 1
                self.cond.broadcast()
                self.cond.unlock()
            }
        }
    }

    /// Synchronous single-chunk completion path (keeps disk writes ordered before `inFlight` release).
    private func finalizeSingleChunk(index: Int64, data: Data, chunkEpoch: UInt64) {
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
            inFlightCancels.removeValue(forKey: index)
            cond.broadcast()
            cond.unlock()
            closeDiskSerialized(oldDisk)
            return
        }

        // Store to disk outside CachingInput.cond so RAM reads & seeks are never blocked by disk I/O.
        cond.lock()
        let currentDisk = stopped ? nil : disk
        let w = windowRangeLocked()
        let pins = pinnedChunkIndicesLocked()
        cond.unlock()
        if let currentDisk, !data.isEmpty {
            do {
                _ = try currentDisk.store(
                    data,
                    at: index,
                    protecting: w.first,
                    windowLast: w.last,
                    behindChunks: w.behindChunks,
                    pinned: pins
                )
            } catch {
                currentDisk.close()
                cond.lock()
                if self.disk === currentDisk { self.disk = nil }
                cond.unlock()
            }
        }

        cond.lock()
        inFlight.remove(index)
        inFlightCancels.removeValue(forKey: index)
        partialChunks.removeValue(forKey: index)
        if stopped { cond.unlock(); return }
        if let http = source as? HTTPSource, http.contentEpoch != chunkEpoch || sourceContentEpoch != chunkEpoch {
            if http.contentEpoch != sourceContentEpoch {
                sourceContentEpoch = http.contentEpoch
                let oldDisk = invalidateCachedDataLocked()
                cond.broadcast()
                cond.unlock()
                closeDiskSerialized(oldDisk)
            } else {
                cond.broadcast()
                cond.unlock()
            }
            return
        }
        if !source.isInteractiveStream, source.size == nil, data.count < chunkSize {
            let candidateEOF = index * Int64(chunkSize) + Int64(data.count)
            eofOffset = eofOffset.map { min($0, candidateEOF) } ?? candidateEOF
        }
        clearTransientFailureLocked()
        completedChunksInEpoch.insert(index)
        let current = position / Int64(chunkSize)
        chunks[index] = data
        evictMemory(protecting: current)
        cond.broadcast()
        cond.unlock()
    }

    private func closeDiskSerialized(_ oldDisk: StreamingDiskCache?) {
        guard let oldDisk else { return }
        diskWriteQueue.async { oldDisk.close() }
    }

    /// Condition must be held.
    private func recordFetchedBytesLocked(_ count: Int64) {
        guard count > 0 else { return }
        fetched += count
        let now = Date()
        let elapsed = now.timeIntervalSince(rateWindow.start)
        if elapsed > 0.5 {
            rate = Double(fetched - rateWindow.bytes) / elapsed
            rateWindow = (now, fetched)
        }
    }

    /// Condition must be held.
    private func clearTransientFailureLocked() {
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
        pendingDisk.removeAll()
        completedChunksInEpoch.removeAll()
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
                closeDiskSerialized(oldDisk)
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
                    closeDiskSerialized(oldDisk)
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
            if let pending = pendingDisk[index], pending.epoch == sourceContentEpoch {
                let chunk = pending.data
                if offset >= chunk.count { return ff_averror_eof() }
                let count = min(size, chunk.count - offset)
                chunk.withUnsafeBytes { buffer.update(from: $0.baseAddress!.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: count) }
                position += Int64(count); cond.broadcast(); return Int32(count)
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
        cond.lock()
        guard !stopped else { cond.unlock(); return -1 }
        let origin: Int64
        switch whence & ~AVSEEK_FORCE {
        case SEEK_SET: origin = 0
        case SEEK_CUR: origin = position
        case SEEK_END: guard let size = source.size ?? eofOffset else { cond.unlock(); return -1 }; origin = size
        default: cond.unlock(); return -1
        }
        let (target, overflow) = origin.addingReportingOverflow(offset)
        guard !overflow, target >= 0 else { cond.unlock(); return -1 }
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
        let w = windowRangeLocked()
        let minKeep = max(0, w.first - w.behindChunks)
        let absorption = configuration.forwardSeekAbsorptionBytes
        var staleCancels: [CancellationToken] = []
        var keptRunTokens = Set<ObjectIdentifier>()

        for (runID, run) in activeRuns {
            let frontierOffset = run.startOffset + run.bytesDelivered
            let runEndOffset = (run.endIndex + 1) * Int64(chunkSize)
            let insideAbsorbableRun = target >= run.startOffset && target < runEndOffset
                && (target <= frontierOffset || (target - frontierOffset) <= absorption)
            let reusableCachedSeek = isCachedLocked(w.first) && run.startIndex >= minKeep && run.startIndex <= w.last
            if insideAbsorbableRun || reusableCachedSeek {
                keptRunTokens.insert(ObjectIdentifier(run.token))
            } else {
                staleCancels.append(run.token)
                activeRuns.removeValue(forKey: runID)
                for idx in run.startIndex...run.endIndex {
                    inFlightCancels.removeValue(forKey: idx)
                    partialChunks.removeValue(forKey: idx)
                }
            }
        }

        for (idx, token) in inFlightCancels {
            if keptRunTokens.contains(ObjectIdentifier(token)) { continue }
            if idx != w.first && (idx < minKeep || idx > w.last) {
                staleCancels.append(token)
                inFlightCancels.removeValue(forKey: idx)
                partialChunks.removeValue(forKey: idx)
            }
        }
        cond.broadcast()
        cond.unlock()
        staleCancels.forEach { $0.cancel() }
        return target
    }
}

private final class ActiveStreamRun: @unchecked Sendable {
    let id: UUID
    var startIndex: Int64
    let endIndex: Int64
    let startOffset: Int64
    var bytesDelivered: Int64 = 0
    let token: CancellationToken
    init(id: UUID, startIndex: Int64, endIndex: Int64, startOffset: Int64, token: CancellationToken) {
        self.id = id
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.startOffset = startOffset
        self.token = token
    }
}

private final class StreamRunState: @unchecked Sendable {
    let startIndex: Int64
    let endIndex: Int64
    var currentIndex: Int64
    var data: Data
    var completedSingleChunk: Data?
    var currentGen: UInt64
    var chunkEpoch: UInt64
    var preempted = false
    var invalidRange = false
    var reservedCapacity = false
    var isMultiChunk: Bool { endIndex > startIndex }
    init(startIndex: Int64, endIndex: Int64, initialData: Data, currentGen: UInt64, chunkEpoch: UInt64) {
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.currentIndex = startIndex
        self.data = initialData
        self.currentGen = currentGen
        self.chunkEpoch = chunkEpoch
    }
}
