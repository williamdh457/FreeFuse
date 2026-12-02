import Darwin
import Foundation

/// Streaming policy matching the public Auto / Limited / Memory Only / Legacy cache choices.
/// Disk data is private to one playback and is deleted on close; this is not an offline download store.
public struct StreamingCacheConfiguration: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable { case automatic, limited, memoryOnly, legacy }
    public var mode: Mode
    public var memoryMB: Int
    public var diskMB: Int
    public var directory: URL?
    public var prefetchConcurrency: Int
    public var recoveryMaxRetries: Int
    public var recoveryTimeout: TimeInterval
    public var recoveryInitialBackoff: TimeInterval
    public var recoveryMaxBackoff: TimeInterval
    /// Max contiguous chunks coalesced into a single sequential streaming Range request (e.g. 8 × 8 MiB = 64 MiB).
    public var coalescedRunChunks: Int
    /// Small forward seeks within this byte distance of an in-flight sequential stream avoid cancelling/reconnecting.
    public var forwardSeekAbsorptionBytes: Int64

    public init(
        mode: Mode = .automatic,
        memoryMB: Int = 128,
        diskMB: Int = 2048,
        directory: URL? = nil,
        prefetchConcurrency: Int = 3,
        recoveryMaxRetries: Int = 8,
        recoveryTimeout: TimeInterval = 15.0,
        recoveryInitialBackoff: TimeInterval = 0.25,
        recoveryMaxBackoff: TimeInterval = 4.0,
        coalescedRunChunks: Int = 8,
        forwardSeekAbsorptionBytes: Int64 = 2 << 20
    ) {
        self.mode = mode
        self.memoryMB = memoryMB
        self.diskMB = diskMB
        self.directory = directory
        self.prefetchConcurrency = min(8, max(1, prefetchConcurrency))
        self.recoveryMaxRetries = max(0, recoveryMaxRetries)
        self.recoveryTimeout = max(0, recoveryTimeout)
        self.recoveryInitialBackoff = max(0, recoveryInitialBackoff)
        self.recoveryMaxBackoff = max(self.recoveryInitialBackoff, recoveryMaxBackoff)
        self.coalescedRunChunks = min(16, max(1, coalescedRunChunks))
        self.forwardSeekAbsorptionBytes = max(0, forwardSeekAbsorptionBytes)
    }

    private enum CodingKeys: String, CodingKey {
        case mode, memoryMB, diskMB, directory, prefetchConcurrency, recoveryMaxRetries, recoveryTimeout, recoveryInitialBackoff, recoveryMaxBackoff, coalescedRunChunks, forwardSeekAbsorptionBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .automatic
        memoryMB = try c.decodeIfPresent(Int.self, forKey: .memoryMB) ?? 128
        diskMB = try c.decodeIfPresent(Int.self, forKey: .diskMB) ?? 2048
        directory = try c.decodeIfPresent(URL.self, forKey: .directory)
        prefetchConcurrency = min(8, max(1, try c.decodeIfPresent(Int.self, forKey: .prefetchConcurrency) ?? 3))
        recoveryMaxRetries = max(0, try c.decodeIfPresent(Int.self, forKey: .recoveryMaxRetries) ?? 8)
        recoveryTimeout = max(0, try c.decodeIfPresent(TimeInterval.self, forKey: .recoveryTimeout) ?? 15.0)
        recoveryInitialBackoff = max(0, try c.decodeIfPresent(TimeInterval.self, forKey: .recoveryInitialBackoff) ?? 0.25)
        recoveryMaxBackoff = max(recoveryInitialBackoff, try c.decodeIfPresent(TimeInterval.self, forKey: .recoveryMaxBackoff) ?? 4.0)
        coalescedRunChunks = min(16, max(1, try c.decodeIfPresent(Int.self, forKey: .coalescedRunChunks) ?? 8))
        forwardSeekAbsorptionBytes = max(0, try c.decodeIfPresent(Int64.self, forKey: .forwardSeekAbsorptionBytes) ?? (2 << 20))
    }

    public static let automatic = Self()
    public static let limited = Self(mode: .limited, diskMB: 128)
    public static let memoryOnly = Self(mode: .memoryOnly)
    public static let legacy = Self(mode: .legacy, prefetchConcurrency: 1, coalescedRunChunks: 1, forwardSeekAbsorptionBytes: 0)
}

public struct StreamingCacheSnapshot: Sendable {
    public let mode: StreamingCacheConfiguration.Mode
    public let memoryBytes: Int64
    public let diskBytes: Int64
    public let memoryLimit: Int64
    public let diskLimit: Int64
    public let bytesFetched: Int64
    public let diskHits: Int64
    public let stalls: Int64
    public let throughput: Double
    public let bufferedAhead: Int64
    /// Disk failure falls back to bounded memory, rather than failing playback.
    public let diskAvailable: Bool
    public let diskEvictions: Int64
    public let reFetches: Int64

    public init(
        mode: StreamingCacheConfiguration.Mode,
        memoryBytes: Int64,
        diskBytes: Int64,
        memoryLimit: Int64,
        diskLimit: Int64,
        bytesFetched: Int64,
        diskHits: Int64,
        stalls: Int64,
        throughput: Double,
        bufferedAhead: Int64,
        diskAvailable: Bool,
        diskEvictions: Int64 = 0,
        reFetches: Int64 = 0
    ) {
        self.mode = mode
        self.memoryBytes = memoryBytes
        self.diskBytes = diskBytes
        self.memoryLimit = memoryLimit
        self.diskLimit = diskLimit
        self.bytesFetched = bytesFetched
        self.diskHits = diskHits
        self.stalls = stalls
        self.throughput = throughput
        self.bufferedAhead = bufferedAhead
        self.diskAvailable = diskAvailable
        self.diskEvictions = diskEvictions
        self.reFetches = reFetches
    }
}

/// One session directory, protected from stale-session cleanup with a process lock.
/// Thread-safe via internal lock; file I/O executes outside the lock with atomic rename.
/// Filenames contain chunk numbers only, never URLs or credentials.
final class StreamingDiskCache: @unchecked Sendable {
    let directory: URL
    private(set) var limit: Int64
    private let lock = NSLock()
    private var storedBytes: Int64 = 0
    private var evictionCount: Int64 = 0
    var bytes: Int64 { lock.lock(); defer { lock.unlock() }; return storedBytes }
    var evictions: Int64 { lock.lock(); defer { lock.unlock() }; return evictionCount }
    private var entries: [Int64: Int] = [:]
    private var access: [Int64: UInt64] = [:]
    private var tick: UInt64 = 0
    private var lease: Int32 = -1
    private var closed = false

    init?(root: URL?, limit: Int64) {
        guard limit > 0 else { return nil }
        let fm = FileManager.default
        let base = root ?? fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FreeFuse/Streaming", isDirectory: true)
        directory = base.appendingPathComponent("session-\(UUID().uuidString)", isDirectory: true)
        self.limit = limit
        var staging: URL?
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            if let free = (try? fm.attributesOfFileSystem(forPath: base.path)[.systemFreeSize]) as? NSNumber {
                // Never reserve more than a tenth of currently free space for one playback session.
                self.limit = min(limit, free.int64Value / 10)
            }
            guard self.limit > 0 else { return nil }
            Self.removeAbandoned(in: base)
            // Create & flock `.lease` inside a non-`session-*` staging dir before atomically publishing `session-*`,
            // so CacheGovernance never observes an unlocked `session-*` directory.
            let stageDir = base.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: stageDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            staging = stageDir
            var resource = URLResourceValues(); resource.isExcludedFromBackup = true
            var mutableStage = stageDir; try mutableStage.setResourceValues(resource)
            lease = open(stageDir.appendingPathComponent(".lease").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard lease >= 0, flock(lease, LOCK_EX | LOCK_NB) == 0 else {
                close()
                try? fm.removeItem(at: stageDir)
                return nil
            }
            guard Darwin.rename(stageDir.path, directory.path) == 0 else {
                close()
                try? fm.removeItem(at: stageDir)
                return nil
            }
            staging = nil
        } catch {
            close()
            if let staging { try? fm.removeItem(at: staging) }
            return nil
        }
    }
    deinit { close() }
    func contains(_ index: Int64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !closed && entries[index] != nil
    }
    func length(_ index: Int64) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return closed ? nil : entries[index]
    }
    func read(_ index: Int64) -> Data? {
        lock.lock()
        guard !closed, let expected = entries[index] else { lock.unlock(); return nil }
        let target = file(index)
        lock.unlock()

        let data = try? Data(contentsOf: target)

        lock.lock()
        defer { lock.unlock() }
        guard !closed, entries[index] == expected else { return nil }
        guard let data, data.count == expected else {
            removeLocked(index)
            return nil
        }
        tick &+= 1; access[index] = tick
        return data
    }
    @discardableResult
    func store(
        _ data: Data,
        at index: Int64,
        protecting current: Int64,
        windowLast: Int64? = nil,
        behindChunks: Int64 = 0,
        pinned: Set<Int64> = []
    ) throws -> Bool {
        lock.lock()
        let isClosed = closed
        let maxLimit = limit
        let dir = directory
        lock.unlock()
        guard !isClosed, Int64(data.count) <= maxLimit else { return false }

        let tempFile = dir.appendingPathComponent("\(index).\(UUID().uuidString).tmp")
        try data.write(to: tempFile, options: [])
        _ = chmod(tempFile.path, 0o600)

        lock.lock()
        defer { lock.unlock() }
        guard !closed else {
            try? FileManager.default.removeItem(at: tempFile)
            return false
        }
        // Evict before moving the temp file into place so the configured disk bound is never exceeded.
        if entries[index] != nil { removeLocked(index) }
        while storedBytes + Int64(data.count) > limit {
            guard let victim = selectVictimLocked(
                inserting: index,
                current: current,
                windowLast: windowLast,
                behindChunks: behindChunks,
                pinned: pinned
            ) else {
                try? FileManager.default.removeItem(at: tempFile)
                return false
            }
            removeLocked(victim)
            evictionCount += 1
        }
        let destination = file(index)
        if Darwin.rename(tempFile.path, destination.path) != 0 {
            let err = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            try? FileManager.default.removeItem(at: tempFile)
            throw err
        }
        entries[index] = data.count; storedBytes += Int64(data.count); tick &+= 1; access[index] = tick
        return true
    }

    /// Window-aware eviction (Infuse-style): never evict closer upcoming chunks to store a farther-ahead
    /// prefetch chunk, and keep container header/footer indices pinned when capacity permits.
    private func selectVictimLocked(
        inserting index: Int64,
        current: Int64,
        windowLast: Int64?,
        behindChunks: Int64,
        pinned: Set<Int64>
    ) -> Int64? {
        guard let windowLast else {
            // Legacy/HLS opaque-ID mode: pure LRU while protecting `current`, `index`, and `pinned`.
            return entries.keys
                .filter { $0 != current && $0 != index && !pinned.contains($0) }
                .min { access[$0, default: 0] < access[$1, default: 0] }
        }
        let behindFloor = max(0, current - max(0, behindChunks))
        let unpinned = entries.keys.filter { $0 != current && $0 != index && !pinned.contains($0) }

        // Tier 1: played chunks older than the backward-seek retention window (farthest behind first).
        if let victim = unpinned.filter({ $0 < behindFloor }).min(by: {
            if $0 != $1 { return $0 < $1 }
            return access[$0, default: 0] < access[$1, default: 0]
        }) {
            return victim
        }
        // Tier 2: stale future chunks outside the active forward window (farthest ahead first).
        if let victim = unpinned.filter({ $0 > windowLast }).max() {
            return victim
        }
        // Tier 3: played chunks inside the backward-seek window (oldest/farthest behind first).
        if let victim = unpinned.filter({ $0 < current }).min() {
            return victim
        }
        // Tier 4: future chunks strictly farther from playhead than `index` (farthest ahead first).
        if let victim = unpinned.filter({ $0 > index }).max() {
            return victim
        }
        // Last resort only when storing the hot demand chunk itself (`index <= current`):
        // allow evicting a non-current pinned entry if necessary rather than failing the demand chunk.
        if index <= current {
            return entries.keys
                .filter { $0 != current && $0 != index }
                .max { abs($0 - current) < abs($1 - current) }
        }
        // Refuse to evict closer upcoming chunks (`current <= k < index`) or pinned metadata for a far prefetch.
        return nil
    }
    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        let dir = directory
        let fd = lease
        lease = -1
        entries.removeAll(); access.removeAll(); storedBytes = 0
        lock.unlock()

        try? FileManager.default.removeItem(at: dir)
        if fd >= 0 { _ = flock(fd, LOCK_UN); Darwin.close(fd) }
    }
    private func file(_ index: Int64) -> URL { directory.appendingPathComponent("\(index).chunk") }
    private func removeLocked(_ index: Int64) {
        if let count = entries.removeValue(forKey: index) { storedBytes -= Int64(count) }
        access[index] = nil
        try? FileManager.default.removeItem(at: file(index))
    }
    private static func removeAbandoned(in root: URL) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { return }
        for child in children where child.lastPathComponent.hasPrefix("session-") {
            guard let values = try? child.resourceValues(forKeys: [.contentModificationDateKey, .isSymbolicLinkKey]),
                  values.isSymbolicLink == false, let modified = values.contentModificationDate,
                  modified < Date().addingTimeInterval(-86400) else { continue }
            let fd = open(child.appendingPathComponent(".lease").path, O_RDWR | O_NOFOLLOW)
            guard fd >= 0 else { continue }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { try? fm.removeItem(at: child); _ = flock(fd, LOCK_UN) }
            Darwin.close(fd)
        }
    }
}
