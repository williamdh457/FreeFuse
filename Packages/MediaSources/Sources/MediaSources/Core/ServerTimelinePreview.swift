import CryptoKit
import Foundation
import CoreGraphics
import ImageIO

/// Roku BIF v0 timestamp table, as served by Plex and Emby.
public struct PlexBIFIndex: Sendable {
    private let data: Data
    var rawData: Data { data }
    private let timestamps: [UInt32]
    private let offsets: [Int]
    private let millisecondsPerTick: UInt32

    public init(data: Data) throws {
        guard data.count >= 80, data.prefix(8).elementsEqual([0x89, 0x42, 0x49, 0x46, 13, 10, 26, 10]) else {
            throw MediaSourceError.decoding("Invalid BIF signature or header")
        }
        func u32(_ offset: Int) -> UInt32 {
            data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        let count = Int(u32(12))
        let headerEnd = 64 + (count + 1) * 8
        guard u32(8) == 0, (1...1_000_000).contains(count), headerEnd < data.count else {
            throw MediaSourceError.decoding("Invalid BIF version or index length")
        }
        var timestamps: [UInt32] = []
        var offsets: [Int] = []
        for i in 0...count {
            let timestamp = u32(64 + i * 8)
            let offset = Int(u32(68 + i * 8))
            guard offset >= headerEnd, offset <= data.count, offsets.last.map({ $0 < offset }) ?? true else {
                throw MediaSourceError.decoding("Invalid BIF image boundary")
            }
            if i == count {
                guard timestamp == .max else { throw MediaSourceError.decoding("Missing BIF index terminator") }
            } else {
                guard timestamp != .max, timestamps.last.map({ $0 < timestamp }) ?? true else {
                    throw MediaSourceError.decoding("Invalid BIF timestamp sequence")
                }
                timestamps.append(timestamp)
            }
            offsets.append(offset)
        }
        let multiplier = u32(16)
        self.data = data
        self.timestamps = timestamps
        self.offsets = offsets
        self.millisecondsPerTick = multiplier == 0 ? 1000 : multiplier
    }

    public func image(atSeconds seconds: Double) -> Data? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let ticks = seconds * 1000 / Double(millisecondsPerTick)
        var low = 0
        var high = timestamps.count
        while low < high {
            let mid = (low + high) / 2
            if Double(timestamps[mid]) <= ticks { low = mid + 1 }
            else { high = mid }
        }
        let index = max(0, low - 1)
        let range = (data.startIndex + offsets[index])..<(data.startIndex + offsets[index + 1])
        guard range.count <= 8 << 20 else { return nil }
        return data.subdata(in: range)
    }
}

/// Bounded L2 disk cache for BIF archives and Jellyfin Trickplay layouts/tiles (14-day TTL + LRU).
public actor TimelinePreviewDiskCache {
    public nonisolated let directory: URL
    public private(set) var maximumBytes: Int64
    public let ttl: TimeInterval
    private var onWrite: (@Sendable () async -> Void)?

    public static func defaultDirectory() -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("WarmCache", isDirectory: true)
            .appendingPathComponent("timeline-preview", isDirectory: true)
    }

    public init(directory: URL = TimelinePreviewDiskCache.defaultDirectory(),
                maximumBytes: Int64 = 256 << 20,
                ttl: TimeInterval = 14 * 86_400) {
        self.directory = directory
        self.maximumBytes = max(1, maximumBytes)
        self.ttl = max(1, ttl)
    }

    public func setOnWrite(_ handler: (@Sendable () async -> Void)?) {
        self.onWrite = handler
    }

    public func setMaximumBytes(_ bytes: Int64) {
        maximumBytes = max(1, bytes)
        try? prune()
    }

    public nonisolated func fileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".cache")
    }

    public func read(key: String, now: Date = Date()) -> Data? {
        let file = fileURL(forKey: key)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attrs[.modificationDate] as? Date else { return nil }
        if now.timeIntervalSince(modified) > ttl {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        guard let data = try? Data(contentsOf: file) else { return nil }
        if now.timeIntervalSince(modified) > 3600 {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        return data
    }

    public func write(_ data: Data, forKey key: String, now: Date = Date()) throws {
        guard Int64(data.count) <= maximumBytes else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let dest = fileURL(forKey: key)
        try data.write(to: dest, options: .atomic)
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: dest.path)
        try prune(protecting: dest, now: now)
        if let onWrite {
            Task { await onWrite() }
        }
    }

    public func prune(protecting: URL? = nil, now: Date = Date()) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return }
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        var kept: [(url: URL, size: Int64, modified: Date)] = []
        for file in files {
            guard let vals = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            let mod = vals.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(mod) > ttl && file != protecting {
                try? fm.removeItem(at: file)
                continue
            }
            kept.append((file, Int64(vals.fileSize ?? 0), mod))
        }
        var total = kept.reduce(Int64(0)) { $0 + $1.size }
        guard total > maximumBytes else { return }
        kept.sort { $0.modified < $1.modified }
        for entry in kept where total > maximumBytes && entry.url != protecting {
            try fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    public func diskUsage() -> Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    public func removeAll() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }
}

/// Session-local + optional bounded L2 disk cache. BIF archives stay encoded; Jellyfin sprites are decoded at most once per sheet.
public actor ServerTimelinePreview {
    private enum Source: Sendable {
        case bif(key: String, fetch: @Sendable () async throws -> PlexBIFIndex)
        case jellyfin(JellyfinSource, String, String?)
    }

    private let source: Source
    private let diskCache: TimelinePreviewDiskCache?
    private let cacheKeyPrefix: String
    private var bif: PlexBIFIndex?
    private var layout: JellyfinSource.TrickplayLayout?
    private var sheet: (index: Int, image: CGImage)?
    private var retryAfter: ContinuousClock.Instant?

    public init(plex: PlexSource, partID: String, diskCache: TimelinePreviewDiskCache? = nil) {
        self.diskCache = diskCache
        let prefix = "plex-\(plex.id.uuidString)-\(partID)"
        self.cacheKeyPrefix = prefix
        source = .bif(key: "\(prefix).bif") {
            try await plex.fetchBIFIndex(partID: partID)
        }
    }

    public init(server: JellyfinSource, itemID: String, mediaSourceID: String?, diskCache: TimelinePreviewDiskCache? = nil) {
        self.diskCache = diskCache
        let prefix = "jf-\(server.id.uuidString)-\(itemID)-\(mediaSourceID ?? "default")"
        self.cacheKeyPrefix = prefix
        switch server.kind {
        case .emby:
            source = .bif(key: "\(prefix).bif") {
                try await server.fetchEmbyBIF(itemID: itemID)
            }
        default:
            source = .jellyfin(server, itemID, mediaSourceID)
        }
    }

    public func image(atSeconds seconds: Double) async -> CGImage? {
        guard seconds.isFinite, seconds >= 0, !Task.isCancelled,
              retryAfter.map({ $0 <= .now }) ?? true else { return nil }
        do {
            switch source {
            case .bif(let key, let fetch):
                if bif == nil {
                    if let diskCache,
                       let cached = await diskCache.read(key: key),
                       let parsed = try? PlexBIFIndex(data: cached) {
                        bif = parsed
                    } else {
                        let loaded = try await fetch()
                        bif = loaded
                        if let diskCache {
                            try? await diskCache.write(loaded.rawData, forKey: key)
                        }
                    }
                }
                guard let data = bif?.image(atSeconds: seconds) else { return nil }
                return Self.image(data, pixelLimit: 2048, thumbnail: true)
            case let .jellyfin(server, id, mediaSourceID):
                if layout == nil {
                    if let diskCache,
                       let data = await diskCache.read(key: "\(cacheKeyPrefix)-layout.json"),
                       let cachedLayout = try? JSONDecoder().decode(JellyfinSource.TrickplayLayout.self, from: data) {
                        layout = cachedLayout
                    } else {
                        let fetched = try await server.trickplayLayout(itemID: id, mediaSourceID: mediaSourceID)
                        layout = fetched
                        if let diskCache, let encoded = try? JSONEncoder().encode(fetched) {
                            try? await diskCache.write(encoded, forKey: "\(cacheKeyPrefix)-layout.json")
                        }
                    }
                }
                guard let layout else { throw MediaSourceError.notFound("Trickplay") }
                let rawFrame = seconds * 1000 / Double(layout.Interval)
                guard rawFrame < Double(layout.ThumbnailCount) else { return nil }
                let perSheet = layout.TileWidth * layout.TileHeight
                let index = Int(rawFrame) / perSheet
                let slot = Int(rawFrame) % perSheet
                if sheet?.index != index {
                    try Task.checkCancellation()
                    let tileKey = "\(cacheKeyPrefix)-tile-\(layout.Width)-\(index).img"
                    let data: Data
                    if let diskCache, let cachedTile = await diskCache.read(key: tileKey) {
                        data = cachedTile
                    } else {
                        data = try await server.trickplayTile(itemID: id, width: layout.Width, index: index, mediaSourceID: mediaSourceID)
                        if let diskCache {
                            try? await diskCache.write(data, forKey: tileKey)
                        }
                    }
                    guard let image = Self.image(data, pixelLimit: 8192, thumbnail: false),
                          image.width <= 24_000_000 / max(1, image.height) else {
                        throw MediaSourceError.decoding("Invalid Trickplay image")
                    }
                    sheet = (index, image)
                }
                guard let image = sheet?.image else { return nil }
                let rect = CGRect(x: (slot % layout.TileWidth) * layout.Width,
                                  y: (slot / layout.TileWidth) * layout.Height,
                                  width: layout.Width, height: layout.Height)
                guard CGRect(x: 0, y: 0, width: image.width, height: image.height).contains(rect) else { return nil }
                return image.cropping(to: rect)
            }
        } catch {
            if !Task.isCancelled { retryAfter = .now + .seconds(10) }
            return nil
        }
    }

    private static func image(_ data: Data, pixelLimit: Int, thumbnail: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= pixelLimit, height <= pixelLimit,
              width <= 24_000_000 / height else { return nil }
        if thumbnail {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 400
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
}
