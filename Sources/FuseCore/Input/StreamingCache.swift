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
    public init(mode: Mode = .automatic, memoryMB: Int = 64, diskMB: Int = 512, directory: URL? = nil) {
        self.mode = mode; self.memoryMB = memoryMB; self.diskMB = diskMB; self.directory = directory
    }
    public static let automatic = Self()
    public static let limited = Self(mode: .limited, diskMB: 128)
    public static let memoryOnly = Self(mode: .memoryOnly)
    public static let legacy = Self(mode: .legacy)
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
}

/// One session directory, protected from stale-session cleanup with a process lock.
/// Caller serializes all access. Filenames contain chunk numbers only, never URLs or credentials.
final class StreamingDiskCache {
    let directory: URL
    private(set) var limit: Int64
    private(set) var bytes: Int64 = 0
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
        do {
            try fm.createDirectory(at: base, withIntermediateDirectories: true)
            if let free = (try? fm.attributesOfFileSystem(forPath: base.path)[.systemFreeSize]) as? NSNumber {
                // Never reserve more than a tenth of currently free space for one playback session.
                self.limit = min(limit, free.int64Value / 10)
            }
            guard self.limit > 0 else { return nil }
            Self.removeAbandoned(in: base)
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var resource = URLResourceValues(); resource.isExcludedFromBackup = true
            var mutableDirectory = directory; try mutableDirectory.setResourceValues(resource)
            lease = open(directory.appendingPathComponent(".lease").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard lease >= 0, flock(lease, LOCK_EX | LOCK_NB) == 0 else { close(); return nil }
        } catch { close(); return nil }
    }
    deinit { close() }
    func contains(_ index: Int64) -> Bool { entries[index] != nil }
    func length(_ index: Int64) -> Int? { entries[index] }
    func read(_ index: Int64) -> Data? {
        guard let expected = entries[index] else { return nil }
        guard let data = try? Data(contentsOf: file(index)), data.count == expected else { remove(index); return nil }
        tick &+= 1; access[index] = tick
        return data
    }
    func store(_ data: Data, at index: Int64, protecting current: Int64) throws {
        guard !closed, Int64(data.count) <= limit else { return }
        // Evict before allocating the next file so the configured disk bound is never exceeded.
        if entries[index] != nil { remove(index) }
        while bytes + Int64(data.count) > limit {
            guard let victim = entries.keys.filter({ $0 != current }).min(by: { access[$0, default: 0] < access[$1, default: 0] }) else { return }
            remove(victim)
        }
        try data.write(to: file(index), options: [.atomic])
        _ = chmod(file(index).path, 0o600)
        entries[index] = data.count; bytes += Int64(data.count); tick &+= 1; access[index] = tick
    }
    func close() {
        guard !closed else { return }; closed = true
        try? FileManager.default.removeItem(at: directory)
        if lease >= 0 { _ = flock(lease, LOCK_UN); Darwin.close(lease); lease = -1 }
        entries.removeAll(); access.removeAll(); bytes = 0
    }
    private func file(_ index: Int64) -> URL { directory.appendingPathComponent("\(index).chunk") }
    private func remove(_ index: Int64) {
        if let count = entries.removeValue(forKey: index) { bytes -= Int64(count) }
        access[index] = nil; try? FileManager.default.removeItem(at: file(index))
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
