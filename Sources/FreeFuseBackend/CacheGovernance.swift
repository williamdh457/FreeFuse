import CryptoKit
import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources

/// Usage metrics for one cache tier.
public struct CacheLayerUsage: Sendable, Codable, Equatable {
    public let usedBytes: Int64
    public let maxBytes: Int64
    public let fileCount: Int
    public let subcategories: [String: Int64]

    public init(usedBytes: Int64, maxBytes: Int64, fileCount: Int, subcategories: [String: Int64] = [:]) {
        self.usedBytes = usedBytes
        self.maxBytes = maxBytes
        self.fileCount = fileCount
        self.subcategories = subcategories
    }
}

/// Breakdown of all three cache layers plus offline downloads.
public struct CacheUsageReport: Sendable, Codable, Equatable {
    public let l1: CacheLayerUsage
    public let l2: CacheLayerUsage
    public let l3: CacheLayerUsage
    public let downloadsBytes: Int64
    public var totalCacheBytes: Int64 { l1.usedBytes + l2.usedBytes + l3.usedBytes }
    public var totalBytes: Int64 { totalCacheBytes + downloadsBytes }

    public init(l1: CacheLayerUsage, l2: CacheLayerUsage, l3: CacheLayerUsage, downloadsBytes: Int64) {
        self.l1 = l1
        self.l2 = l2
        self.l3 = l3
        self.downloadsBytes = downloadsBytes
    }
}

/// Selectable cache buckets for targeted cleanup.
public enum CacheCategory: String, CaseIterable, Sendable, Codable {
    case l1All
    case l1Thumbs
    case l1Artwork
    case l1Generated
    case l2All
    case l2Streaming
    case l2TimelinePreview
    case l3All
    case l3Sidecars
    case l3Subtitles
    case all
}

/// Outcome of clearing a cache category, reporting any active playback sessions protected by `.lease`.
public struct CacheClearResult: Sendable, Codable, Equatable {
    public let skippedActiveStreamingSessions: Int
    public let remainingBytes: Int64

    public init(skippedActiveStreamingSessions: Int = 0, remainingBytes: Int64 = 0) {
        self.skippedActiveStreamingSessions = skippedActiveStreamingSessions
        self.remainingBytes = remainingBytes
    }
}

/// Persisted non-secret cache policy (stored in `dataDirectory/cache-policy.json`).
public struct CachePolicySettings: Codable, Sendable, Equatable {
    public static let l1MinBytes: Int64 = 256 << 20
    public static let l1DefaultBytes: Int64 = 1 << 30
    public static let l1MaxBytesLimit: Int64 = 4 << 30

    public static let l2MinBytes: Int64 = 128 << 20
    public static let l2DefaultBytes: Int64 = 2 << 30
    public static let l2MaxBytesLimit: Int64 = 4 << 30

    public static let l3MaxBytesFixed: Int64 = 128 << 20

    public var l1MaxBytes: Int64
    public var l2MaxBytes: Int64
    public var l3MaxBytes: Int64

    public init(
        l1MaxBytes: Int64 = CachePolicySettings.l1DefaultBytes,
        l2MaxBytes: Int64 = CachePolicySettings.l2DefaultBytes,
        l3MaxBytes: Int64 = CachePolicySettings.l3MaxBytesFixed
    ) {
        self.l1MaxBytes = min(Self.l1MaxBytesLimit, max(Self.l1MinBytes, l1MaxBytes))
        self.l2MaxBytes = min(Self.l2MaxBytesLimit, max(Self.l2MinBytes, l2MaxBytes))
        self.l3MaxBytes = min(Self.l3MaxBytesFixed, max(1 << 20, l3MaxBytes))
    }
}

/// Three-tier bounded persistent cache governance:
/// - L1 (`~/Library/Application Support/FreeFuse/PersistentCache/`): `thumbs/`, `artwork/`, `generated/`
///   with `isExcludedFromBackup = true`, hotspot protection (Home / Continue Watching / Favorites), and LRU trim to 80%.
/// - L2 (`~/Library/Caches/FreeFuse/WarmCache/`): `streaming/`, `timeline-preview/`
///   bounded by configured quota and `<= 10%` of free disk space, with 14-day TTL + LRU for timeline previews.
/// - L3 (`~/Library/Caches/FreeFuse/TempCache/`): `sidecars/`, `subtitles/`
///   capped at 128 MB with 30-day TTL + LRU.
public actor CacheGovernance {
    public nonisolated let dataDirectory: URL
    public nonisolated let legacyCacheDirectory: URL

    public nonisolated let l1Directory: URL
    public nonisolated let l1ThumbsDirectory: URL
    public nonisolated let l1ArtworkDirectory: URL
    public nonisolated let l1GeneratedDirectory: URL

    public nonisolated let l2Directory: URL
    public nonisolated let l2StreamingDirectory: URL
    public nonisolated let l2TimelinePreviewDirectory: URL

    public nonisolated let l3Directory: URL
    public nonisolated let l3SidecarsDirectory: URL
    public nonisolated let l3SubtitlesDirectory: URL

    public nonisolated let timelinePreviewCache: TimelinePreviewDiskCache
    public nonisolated let artworkCache: ArtworkCache

    private let database: LibraryDatabase
    private var policy: CachePolicySettings
    private var downloadsDirectory: URL
    private let policyURL: URL
    private var l1WritesSinceTrim: Int = 0
    private var lastL1TrimAt: Date = .distantPast
    private static let l1TrimWriteThreshold: Int = 24
    private static let l1TrimMinInterval: TimeInterval = 300

    public static var defaultL1Directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse/PersistentCache", isDirectory: true)
    }

    public static var defaultL1ThumbsDirectory: URL {
        defaultL1Directory.appendingPathComponent("thumbs", isDirectory: true)
    }

    public static var defaultL2Directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse/WarmCache", isDirectory: true)
    }

    public static var defaultL3Directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse/TempCache", isDirectory: true)
    }

    public static var defaultL3SubtitlesDirectory: URL {
        defaultL3Directory.appendingPathComponent("subtitles", isDirectory: true)
    }

    public init(
        dataDirectory: URL,
        cacheDirectory: URL,
        database: LibraryDatabase,
        downloadsDirectory: URL? = nil,
        initialPolicy: CachePolicySettings? = nil
    ) {
        self.dataDirectory = dataDirectory
        self.legacyCacheDirectory = cacheDirectory
        self.database = database
        self.downloadsDirectory = downloadsDirectory ?? dataDirectory.appendingPathComponent("Downloads", isDirectory: true)
        self.policyURL = dataDirectory.appendingPathComponent("cache-policy.json")

        let l1 = dataDirectory.appendingPathComponent("PersistentCache", isDirectory: true)
        let l2 = cacheDirectory.appendingPathComponent("WarmCache", isDirectory: true)
        let l3 = cacheDirectory.appendingPathComponent("TempCache", isDirectory: true)

        self.l1Directory = l1
        self.l1ThumbsDirectory = l1.appendingPathComponent("thumbs", isDirectory: true)
        self.l1ArtworkDirectory = l1.appendingPathComponent("artwork", isDirectory: true)
        self.l1GeneratedDirectory = l1.appendingPathComponent("generated", isDirectory: true)

        self.l2Directory = l2
        self.l2StreamingDirectory = l2.appendingPathComponent("streaming", isDirectory: true)
        self.l2TimelinePreviewDirectory = l2.appendingPathComponent("timeline-preview", isDirectory: true)

        self.l3Directory = l3
        self.l3SidecarsDirectory = l3.appendingPathComponent("sidecars", isDirectory: true)
        self.l3SubtitlesDirectory = l3.appendingPathComponent("subtitles", isDirectory: true)

        let loaded: CachePolicySettings
        if let initialPolicy {
            loaded = initialPolicy
        } else if let data = try? Data(contentsOf: policyURL),
                  let decoded = try? JSONDecoder().decode(CachePolicySettings.self, from: data) {
            loaded = CachePolicySettings(l1MaxBytes: decoded.l1MaxBytes, l2MaxBytes: decoded.l2MaxBytes, l3MaxBytes: decoded.l3MaxBytes)
        } else {
            loaded = CachePolicySettings()
        }
        self.policy = loaded

        Self.prepareDirectories(
            l1: [l1, l1ThumbsDirectory, l1ArtworkDirectory, l1GeneratedDirectory],
            other: [l2, l2StreamingDirectory, l2TimelinePreviewDirectory, l3, l3SidecarsDirectory, l3SubtitlesDirectory]
        )

        self.artworkCache = ArtworkCache(directory: l1ArtworkDirectory, maximumBytes: max(32 << 20, loaded.l1MaxBytes / 2))
        let effectiveL2 = Self.clampedL2Budget(configured: loaded.l2MaxBytes, volumeURL: l2)
        self.timelinePreviewCache = TimelinePreviewDiskCache(
            directory: l2TimelinePreviewDirectory,
            maximumBytes: max(1 << 20, effectiveL2 / 2),
            ttl: 14 * 86_400
        )

        Self.migrateLegacyIfNeeded(
            legacyCacheDirectory: cacheDirectory,
            l1Directory: l1,
            l1Thumbs: l1ThumbsDirectory,
            l1Artwork: l1ArtworkDirectory,
            l1Generated: l1GeneratedDirectory,
            database: database
        )
        Task { [weak self] in
            guard let self else { return }
            await self.artworkCache.setOnWrite { [weak self] in
                await self?.recordL1Write()
            }
            await self.timelinePreviewCache.setOnWrite { [weak self] in
                try? await self?.enforceL2Bounds()
            }
        }
    }

    public func setDownloadsDirectory(_ url: URL) {
        downloadsDirectory = url
    }

    public func currentPolicy() -> CachePolicySettings { policy }

    public func effectiveL2MaxBytes() -> Int64 {
        Self.clampedL2Budget(configured: policy.l2MaxBytes, volumeURL: l2Directory)
    }

    public func quotas() -> (l1MaxBytes: Int64, l2MaxBytes: Int64, l2EffectiveMaxBytes: Int64, l3MaxBytes: Int64) {
        (policy.l1MaxBytes, policy.l2MaxBytes, effectiveL2MaxBytes(), policy.l3MaxBytes)
    }

    /// Returns the coordinated L1 budget available for thumbnails (`ArtworkDiskCache`) alongside artwork & generated posters.
    public func l1ThumbsBudgetBytes() -> Int64 {
        let other = Self.directoryUsage(l1ArtworkDirectory).bytes + Self.directoryUsage(l1GeneratedDirectory).bytes
        return max(32 << 20, policy.l1MaxBytes - other)
    }

    public func recordL1Write(force: Bool = false) async {
        l1WritesSinceTrim += 1
        let now = Date()
        guard force || l1WritesSinceTrim >= Self.l1TrimWriteThreshold || now.timeIntervalSince(lastL1TrimAt) >= Self.l1TrimMinInterval else {
            return
        }
        try? enforceL1Bounds()
    }

    public func setQuotas(l1MaxBytes: Int64? = nil, l2MaxBytes: Int64? = nil, l3MaxBytes: Int64? = nil) async {
        policy = CachePolicySettings(
            l1MaxBytes: l1MaxBytes ?? policy.l1MaxBytes,
            l2MaxBytes: l2MaxBytes ?? policy.l2MaxBytes,
            l3MaxBytes: l3MaxBytes ?? policy.l3MaxBytes
        )
        savePolicy()
        await artworkCache.setMaximumBytes(max(32 << 20, policy.l1MaxBytes / 2))
        try? await enforceAllBounds()
    }

    /// Returns a `StreamingCacheConfiguration` backed by L2 `WarmCache/streaming/` and bounded to remaining L2 quota,
    /// reserving fair capacity across concurrently leased playback sessions.
    public func streamingCacheConfiguration(basedOn base: StreamingCacheConfiguration) -> StreamingCacheConfiguration {
        var copy = base
        copy.directory = l2StreamingDirectory
        let timelineUsed = Self.directoryUsage(l2TimelinePreviewDirectory).bytes
        let leasedSessions = Self.activeLeasedStreamingSessionCount(in: l2StreamingDirectory)
        let sessionSlots = max(1, leasedSessions + 1)
        let available = max(16 << 20, effectiveL2MaxBytes() - timelineUsed)
        let perSessionBudget = max(16 << 20, available / Int64(sessionSlots))
        let effectiveMB = max(16, Int(perSessionBudget / (1 << 20)))
        if copy.mode == .automatic {
            copy.diskMB = effectiveMB
        } else if copy.mode == .limited {
            // Honour the user's configured L2 quota when using default preset sizes (128 / 512 MB),
            // while still allowing callers to pass a tighter explicit bound if desired.
            let isDefaultPreset = copy.diskMB == StreamingCacheConfiguration.limited.diskMB
                || copy.diskMB == StreamingCacheConfiguration.automatic.diskMB
                || copy.diskMB == 512
            copy.diskMB = isDefaultPreset ? effectiveMB : min(copy.diskMB, effectiveMB)
        }
        return copy
    }

    public func usageReport() async -> CacheUsageReport {
        let thumbs = Self.directoryUsage(l1ThumbsDirectory)
        let artwork = Self.directoryUsage(l1ArtworkDirectory)
        let generated = Self.directoryUsage(l1GeneratedDirectory)
        let l1Used = thumbs.bytes + artwork.bytes + generated.bytes
        let l1Files = thumbs.files + artwork.files + generated.files
        let l1 = CacheLayerUsage(
            usedBytes: l1Used,
            maxBytes: policy.l1MaxBytes,
            fileCount: l1Files,
            subcategories: [
                "thumbs": thumbs.bytes,
                "artwork": artwork.bytes,
                "generated": generated.bytes,
            ]
        )

        let streaming = Self.directoryUsage(l2StreamingDirectory)
        let timeline = Self.directoryUsage(l2TimelinePreviewDirectory)
        let l2Cap = effectiveL2MaxBytes()
        let l2 = CacheLayerUsage(
            usedBytes: streaming.bytes + timeline.bytes,
            maxBytes: l2Cap,
            fileCount: streaming.files + timeline.files,
            subcategories: [
                "streaming": streaming.bytes,
                "timelinePreview": timeline.bytes,
            ]
        )

        let sidecars = Self.directoryUsage(l3SidecarsDirectory)
        let subtitles = Self.directoryUsage(l3SubtitlesDirectory)
        let l3 = CacheLayerUsage(
            usedBytes: sidecars.bytes + subtitles.bytes,
            maxBytes: policy.l3MaxBytes,
            fileCount: sidecars.files + subtitles.files,
            subcategories: [
                "sidecars": sidecars.bytes,
                "subtitles": subtitles.bytes,
            ]
        )

        let dl = Self.directoryUsage(downloadsDirectory, skipHiddenSubdirs: true).bytes
        return CacheUsageReport(l1: l1, l2: l2, l3: l3, downloadsBytes: dl)
    }

    @discardableResult
    public func clear(_ category: CacheCategory) async throws -> CacheClearResult {
        switch category {
        case .l1All:
            _ = try await clear(.l1Thumbs)
            _ = try await clear(.l1Artwork)
            _ = try await clear(.l1Generated)
            let remaining = Self.directoryUsage(l1ThumbsDirectory).bytes
                + Self.directoryUsage(l1ArtworkDirectory).bytes
                + Self.directoryUsage(l1GeneratedDirectory).bytes
            return CacheClearResult(skippedActiveStreamingSessions: 0, remainingBytes: remaining)
        case .l1Thumbs:
            Self.wipeContents(of: l1ThumbsDirectory)
            return CacheClearResult(remainingBytes: Self.directoryUsage(l1ThumbsDirectory).bytes)
        case .l1Artwork:
            try await artworkCache.removeAll()
            Self.ensureDirectory(l1ArtworkDirectory, excludeFromBackup: true)
            return CacheClearResult(remainingBytes: Self.directoryUsage(l1ArtworkDirectory).bytes)
        case .l1Generated:
            Self.wipeContents(of: l1GeneratedDirectory)
            try? await database.writer.write { db in
                try db.execute(sql: "UPDATE movie SET posterPath = NULL WHERE posterPath LIKE '%/generated/%'")
                try db.execute(sql: "UPDATE series SET posterPath = NULL WHERE posterPath LIKE '%/generated/%'")
                try db.execute(sql: "UPDATE episode SET stillURL = NULL WHERE stillURL LIKE '%/generated/%'")
            }
            return CacheClearResult(remainingBytes: Self.directoryUsage(l1GeneratedDirectory).bytes)
        case .l2All:
            let s = try await clear(.l2Streaming)
            _ = try await clear(.l2TimelinePreview)
            let remaining = Self.directoryUsage(l2StreamingDirectory).bytes + Self.directoryUsage(l2TimelinePreviewDirectory).bytes
            return CacheClearResult(skippedActiveStreamingSessions: s.skippedActiveStreamingSessions, remainingBytes: remaining)
        case .l2Streaming:
            let skipped = Self.clearStreamingDirectory(l2StreamingDirectory)
            return CacheClearResult(
                skippedActiveStreamingSessions: skipped,
                remainingBytes: Self.directoryUsage(l2StreamingDirectory).bytes
            )
        case .l2TimelinePreview:
            try await timelinePreviewCache.removeAll()
            Self.ensureDirectory(l2TimelinePreviewDirectory, excludeFromBackup: false)
            return CacheClearResult(remainingBytes: Self.directoryUsage(l2TimelinePreviewDirectory).bytes)
        case .l3All:
            _ = try await clear(.l3Sidecars)
            _ = try await clear(.l3Subtitles)
            let remaining = Self.directoryUsage(l3SidecarsDirectory).bytes + Self.directoryUsage(l3SubtitlesDirectory).bytes
            return CacheClearResult(remainingBytes: remaining)
        case .l3Sidecars:
            Self.wipeContents(of: l3SidecarsDirectory)
            return CacheClearResult(remainingBytes: Self.directoryUsage(l3SidecarsDirectory).bytes)
        case .l3Subtitles:
            Self.wipeContents(of: l3SubtitlesDirectory)
            return CacheClearResult(remainingBytes: Self.directoryUsage(l3SubtitlesDirectory).bytes)
        case .all:
            let l1Res = try await clear(.l1All)
            let l2Res = try await clear(.l2All)
            let l3Res = try await clear(.l3All)
            return CacheClearResult(
                skippedActiveStreamingSessions: l2Res.skippedActiveStreamingSessions,
                remainingBytes: l1Res.remainingBytes + l2Res.remainingBytes + l3Res.remainingBytes
            )
        }
    }

    public nonisolated func touchFile(at url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = attrs[.modificationDate] as? Date else { return }
        let now = Date()
        if now.timeIntervalSince(modified) > 3600 {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        }
    }

    /// Enforces quotas and TTLs across L1, L2, and L3.
    public func enforceAllBounds(now: Date = Date()) async throws {
        try enforceL1Bounds()
        try await enforceL2Bounds(now: now)
        try enforceL3Bounds(now: now)
    }

    public func enforceL1Bounds() throws {
        l1WritesSinceTrim = 0
        lastL1TrimAt = Date()
        let fm = FileManager.default
        let dirs = [l1ThumbsDirectory, l1ArtworkDirectory, l1GeneratedDirectory]
        var files: [(url: URL, size: Int64, modified: Date)] = []
        for dir in dirs {
            guard fm.fileExists(atPath: dir.path),
                  let enumerator = fm.enumerator(
                    at: dir,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }
            for case let entry as URL in enumerator {
                guard let vals = try? entry.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      vals.isRegularFile == true else { continue }
                files.append((entry, Int64(vals.fileSize ?? 0), vals.contentModificationDate ?? .distantPast))
            }
        }
        var total = files.reduce(Int64(0)) { $0 + $1.size }
        guard total > policy.l1MaxBytes else { return }

        let target = max(1, (policy.l1MaxBytes * 80) / 100)
        let hotspot = hotspotFileIdentities()
        files.sort { $0.modified < $1.modified }

        // First evict non-hotspot items down to 80%.
        for entry in files where total > target {
            if isHotspot(entry.url, hotspot: hotspot) { continue }
            if (try? fm.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
        // Only if hotspot items alone exceed the hard ceiling, trim oldest hotspot items down to l1MaxBytes.
        if total > policy.l1MaxBytes {
            for entry in files where total > policy.l1MaxBytes {
                guard fm.fileExists(atPath: entry.url.path) else { continue }
                if (try? fm.removeItem(at: entry.url)) != nil {
                    total -= entry.size
                }
            }
        }
    }

    public func enforceL2Bounds(now: Date = Date()) async throws {
        let effective = effectiveL2MaxBytes()
        let fm = FileManager.default
        var activeStreamingBytes: Int64 = 0
        var unleasedSessions: [(url: URL, bytes: Int64, modified: Date)] = []
        if let children = try? fm.contentsOfDirectory(
            at: l2StreamingDirectory,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for child in children {
                let vals = try? child.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey, .isSymbolicLinkKey])
                let modified = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
                let age = now.timeIntervalSince(modified)
                let bytes = Self.directoryUsage(child).bytes
                if Self.isStreamingSessionLeased(child) || age < 60 {
                    // Preserve active `.lease` sessions and freshly-created (<60s) session dirs.
                    activeStreamingBytes += bytes
                } else if age > 86_400 {
                    guard !Self.isStreamingSessionLeased(child) else {
                        activeStreamingBytes += bytes
                        continue
                    }
                    try? fm.removeItem(at: child)
                } else {
                    unleasedSessions.append((child, bytes, modified))
                }
            }
        }

        var unleasedBytes = unleasedSessions.reduce(Int64(0)) { $0 + $1.bytes }
        // First evict expired 14-day timeline entries under a generous cap, then enforce combined L2 ceiling.
        try await timelinePreviewCache.prune(now: now)
        var timelineBytes = await timelinePreviewCache.diskUsage()

        if activeStreamingBytes + unleasedBytes + timelineBytes > effective {
            unleasedSessions.sort { $0.modified < $1.modified }
            for entry in unleasedSessions where activeStreamingBytes + unleasedBytes + timelineBytes > effective {
                if Self.isStreamingSessionLeased(entry.url) {
                    activeStreamingBytes += entry.bytes
                    unleasedBytes -= entry.bytes
                    continue
                }
                if (try? fm.removeItem(at: entry.url)) != nil {
                    unleasedBytes -= entry.bytes
                }
            }
        }

        let streamingBytes = activeStreamingBytes + unleasedBytes
        let remainingForTimeline = max(0, effective - streamingBytes)
        await timelinePreviewCache.setMaximumBytes(remainingForTimeline)
        if timelineBytes > remainingForTimeline {
            try await timelinePreviewCache.prune(now: now)
            timelineBytes = await timelinePreviewCache.diskUsage()
        }
    }

    public func enforceL3Bounds(now: Date = Date(), ttl: TimeInterval = 30 * 86_400) throws {
        try Self.enforceL3DirectoryBounds(l3Root: l3Directory, maxBytes: policy.l3MaxBytes, ttl: ttl, now: now)
    }

    public nonisolated static func enforceL3DirectoryBounds(
        l3Root: URL,
        maxBytes: Int64 = CachePolicySettings.l3MaxBytesFixed,
        ttl: TimeInterval = 30 * 86_400,
        now: Date = Date()
    ) throws {
        let fm = FileManager.default
        let sidecars = l3Root.appendingPathComponent("sidecars", isDirectory: true)
        let subtitles = l3Root.appendingPathComponent("subtitles", isDirectory: true)
        let scanDirs: [(url: URL, isSidecar: Bool)]
        if fm.fileExists(atPath: sidecars.path) || fm.fileExists(atPath: subtitles.path) {
            scanDirs = [(sidecars, true), (subtitles, false)]
        } else {
            scanDirs = [(l3Root, false)]
        }
        var entries: [(url: URL, size: Int64, modified: Date, isSidecar: Bool)] = []
        for dir in scanDirs {
            guard fm.fileExists(atPath: dir.url.path),
                  let enumerator = fm.enumerator(
                    at: dir.url,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                  ) else { continue }
            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      vals.isRegularFile == true else { continue }
                let mod = vals.contentModificationDate ?? .distantPast
                if now.timeIntervalSince(mod) > ttl {
                    try? fm.removeItem(at: fileURL)
                    continue
                }
                entries.append((fileURL, Int64(vals.fileSize ?? 0), mod, dir.isSidecar))
            }
        }
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        guard total > maxBytes else { return }
        entries.sort { $0.modified < $1.modified }
        // Protect sidecars written in the last 60s during normal LRU trim so active scans don't lose metadata mid-pipeline.
        for entry in entries where total > maxBytes {
            if entry.isSidecar && now.timeIntervalSince(entry.modified) < 60 { continue }
            if (try? fm.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
        if total > maxBytes {
            for entry in entries where total > maxBytes {
                guard fm.fileExists(atPath: entry.url.path) else { continue }
                if (try? fm.removeItem(at: entry.url)) != nil {
                    total -= entry.size
                }
            }
        }
    }

    // MARK: Hotspot protection

    private struct HotspotIdentities {
        var paths: Set<String> = []
        var hashes: Set<String> = []
    }

    private func hotspotFileIdentities() -> HotspotIdentities {
        var result = HotspotIdentities()
        let rows: [(path: String?, url: String?)] = (try? database.reader.syncRead { db in
            var pairs: [(String?, String?)] = []
            // 1. Continue watching & recently played
            let cwMovies = try Row.fetchAll(db, sql: """
                SELECT m.posterPath, m.backdropPath, m.posterURL, m.backdropURL
                FROM playback_state p JOIN movie m ON m.id = p.movieID
                WHERE p.hiddenFromContinueWatching = 0
                ORDER BY p.lastPlayedAt DESC LIMIT 40
                """)
            for r in cwMovies {
                pairs.append((r["posterPath"], r["posterURL"]))
                pairs.append((r["backdropPath"], r["backdropURL"]))
            }
            let cwSeries = try Row.fetchAll(db, sql: """
                SELECT s.posterPath, s.backdropPath, s.posterURL, s.backdropURL, e.stillURL
                FROM playback_state p
                JOIN episode e ON e.id = p.episodeID
                JOIN series s ON s.id = e.seriesID
                WHERE p.hiddenFromContinueWatching = 0
                ORDER BY p.lastPlayedAt DESC LIMIT 40
                """)
            for r in cwSeries {
                pairs.append((r["posterPath"], r["posterURL"]))
                pairs.append((r["backdropPath"], r["backdropURL"]))
                pairs.append((nil, r["stillURL"]))
            }
            // 2. Favorites
            let favMovies = try Row.fetchAll(db, sql: """
                SELECT m.posterPath, m.backdropPath, m.posterURL, m.backdropURL
                FROM favorite f JOIN movie m ON m.id = f.movieID
                """)
            for r in favMovies {
                pairs.append((r["posterPath"], r["posterURL"]))
                pairs.append((r["backdropPath"], r["backdropURL"]))
            }
            let favSeries = try Row.fetchAll(db, sql: """
                SELECT s.posterPath, s.backdropPath, s.posterURL, s.backdropURL
                FROM favorite f JOIN series s ON s.id = f.seriesID
                """)
            for r in favSeries {
                pairs.append((r["posterPath"], r["posterURL"]))
                pairs.append((r["backdropPath"], r["backdropURL"]))
            }
            // 3. Home recent items
            let recentMovies = try Row.fetchAll(db, sql: """
                SELECT posterPath, backdropPath, posterURL, backdropURL FROM movie ORDER BY addedAt DESC LIMIT 30
                """)
            for r in recentMovies {
                pairs.append((r["posterPath"], r["posterURL"]))
                pairs.append((r["backdropPath"], r["backdropURL"]))
            }
            let recentSeries = try Row.fetchAll(db, sql: """
                SELECT posterPath, backdropPath, posterURL, backdropURL FROM series ORDER BY addedAt DESC LIMIT 30
                """)
            for r in recentSeries {
                pairs.append((r["posterPath"], r["posterURL"]))
                pairs.append((r["backdropPath"], r["backdropURL"]))
            }
            return pairs
        }) ?? []

        let sensitiveQuery: Set<String> = ["x-plex-token", "api_key", "apikey", "token", "access_token", "x-emby-token"]
        for (path, rawURL) in rows {
            if let path, !path.isEmpty {
                result.paths.insert(URL(fileURLWithPath: path).standardizedFileURL.path)
            }
            if let rawURL, !rawURL.isEmpty {
                if rawURL.hasPrefix("file://"), let u = URL(string: rawURL) {
                    result.paths.insert(u.standardizedFileURL.path)
                }
                let rawDigest = SHA256.hash(data: Data(rawURL.utf8)).map { String(format: "%02x", $0) }.joined()
                result.hashes.insert(rawDigest)
                if let url = URL(string: rawURL) {
                    var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                    if let items = comps?.queryItems {
                        let kept = items.filter { !sensitiveQuery.contains($0.name.lowercased()) }
                        comps?.queryItems = kept.isEmpty ? nil : kept
                    }
                    let normalized = comps?.string ?? url.absoluteString
                    let normDigest = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
                    result.hashes.insert(normDigest)
                }
            }
        }
        return result
    }

    private func isHotspot(_ url: URL, hotspot: HotspotIdentities) -> Bool {
        if hotspot.paths.contains(url.standardizedFileURL.path) { return true }
        let name = url.deletingPathExtension().lastPathComponent
        return hotspot.hashes.contains(name)
    }

    // MARK: Helpers & Migration

    private func savePolicy() {
        guard let data = try? JSONEncoder().encode(policy) else { return }
        try? FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try? data.write(to: policyURL, options: .atomic)
    }

    private static func clampedL2Budget(configured: Int64, volumeURL: URL) -> Int64 {
        let fm = FileManager.default
        let probePath = fm.fileExists(atPath: volumeURL.path) ? volumeURL.path : volumeURL.deletingLastPathComponent().path
        if let free = (try? fm.attributesOfFileSystem(forPath: probePath)[.systemFreeSize]) as? NSNumber {
            let tenPercent = max(1 << 20, free.int64Value / 10)
            return min(configured, tenPercent)
        }
        return configured
    }

    private static func prepareDirectories(l1: [URL], other: [URL]) {
        for dir in l1 { ensureDirectory(dir, excludeFromBackup: true) }
        for dir in other { ensureDirectory(dir, excludeFromBackup: false) }
    }

    private static func ensureDirectory(_ dir: URL, excludeFromBackup: Bool) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if excludeFromBackup {
            var mutable = dir
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? mutable.setResourceValues(values)
        }
    }

    private static func migrateLegacyIfNeeded(
        legacyCacheDirectory: URL,
        l1Directory: URL,
        l1Thumbs: URL,
        l1Artwork: URL,
        l1Generated: URL,
        database: LibraryDatabase
    ) {
        let marker = l1Directory.appendingPathComponent(".migrated-v1")
        let fm = FileManager.default
        guard !fm.fileExists(atPath: marker.path) else { return }

        let pairs: [(old: URL, new: URL)] = [
            (legacyCacheDirectory.appendingPathComponent("thumbs", isDirectory: true), l1Thumbs),
            (legacyCacheDirectory.appendingPathComponent("artwork", isDirectory: true), l1Artwork),
            (legacyCacheDirectory.appendingPathComponent("generated", isDirectory: true), l1Generated),
        ]
        for (oldDir, newDir) in pairs where oldDir.standardizedFileURL != newDir.standardizedFileURL && fm.fileExists(atPath: oldDir.path) {
            ensureDirectory(newDir, excludeFromBackup: true)
            let children = (try? fm.contentsOfDirectory(at: oldDir, includingPropertiesForKeys: nil)) ?? []
            for item in children {
                let dest = newDir.appendingPathComponent(item.lastPathComponent)
                if !fm.fileExists(atPath: dest.path) {
                    try? fm.moveItem(at: item, to: dest)
                } else {
                    try? fm.removeItem(at: item)
                }
            }
            if ((try? fm.contentsOfDirectory(atPath: oldDir.path)) ?? []).isEmpty {
                try? fm.removeItem(at: oldDir)
            }
        }

        let oldGeneratedPrefix = legacyCacheDirectory.appendingPathComponent("generated", isDirectory: true).path
        let newGeneratedPrefix = l1Generated.path
        if oldGeneratedPrefix != newGeneratedPrefix {
            try? database.writer.syncWrite { db in
                let movies = try Row.fetchAll(db, sql: "SELECT id, posterPath FROM movie WHERE posterPath LIKE ?", arguments: [oldGeneratedPrefix + "/%"])
                for r in movies {
                    if let id: Int64 = r["id"], let p: String = r["posterPath"] {
                        let updated = newGeneratedPrefix + p.dropFirst(oldGeneratedPrefix.count)
                        try db.execute(sql: "UPDATE movie SET posterPath = ? WHERE id = ?", arguments: [updated, id])
                    }
                }
                let series = try Row.fetchAll(db, sql: "SELECT id, posterPath FROM series WHERE posterPath LIKE ?", arguments: [oldGeneratedPrefix + "/%"])
                for r in series {
                    if let id: Int64 = r["id"], let p: String = r["posterPath"] {
                        let updated = newGeneratedPrefix + p.dropFirst(oldGeneratedPrefix.count)
                        try db.execute(sql: "UPDATE series SET posterPath = ? WHERE id = ?", arguments: [updated, id])
                    }
                }
                let episodes = try Row.fetchAll(db, sql: "SELECT id, stillURL FROM episode WHERE stillURL LIKE ?", arguments: ["file://" + oldGeneratedPrefix + "/%"])
                for r in episodes {
                    if let id: Int64 = r["id"], let s: String = r["stillURL"], let u = URL(string: s), u.isFileURL {
                        let updated = URL(fileURLWithPath: newGeneratedPrefix + u.path.dropFirst(oldGeneratedPrefix.count)).absoluteString
                        try db.execute(sql: "UPDATE episode SET stillURL = ? WHERE id = ?", arguments: [updated, id])
                    }
                }
            }
        }
        try? Data("v1\n".utf8).write(to: marker, options: .atomic)
    }

    private static func directoryUsage(_ dir: URL, skipHiddenSubdirs: Bool = false) -> (bytes: Int64, files: Int) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return (0, 0) }
        var options: FileManager.DirectoryEnumerationOptions = []
        if skipHiddenSubdirs { options.insert(.skipsHiddenFiles) }
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: options
        ) else { return (0, 0) }
        var bytes: Int64 = 0
        var count = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true else { continue }
            bytes += Int64(vals.fileSize ?? 0)
            count += 1
        }
        return (bytes, count)
    }

    private static func isStreamingSessionLeased(_ sessionDir: URL) -> Bool {
        let leaseURL = sessionDir.appendingPathComponent(".lease")
        let fd = open(leaseURL.path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return true
    }

    private static func activeLeasedStreamingSessionCount(in root: URL) -> Int {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return children.reduce(into: 0) { count, child in
            if child.lastPathComponent.hasPrefix("session-"), isStreamingSessionLeased(child) {
                count += 1
            }
        }
    }

    private static func clearStreamingDirectory(_ root: URL, now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey]
        ) else { return 0 }
        var skippedActive = 0
        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix(".staging-") {
                let vals = try? child.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                let created = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
                if now.timeIntervalSince(created) < 60 || isStreamingSessionLeased(child) {
                    continue
                }
            }
            if name.hasPrefix("session-"), isStreamingSessionLeased(child) {
                skippedActive += 1
                continue
            }
            try? fm.removeItem(at: child)
        }
        return skippedActive
    }

    private static func wipeContents(of dir: URL) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for child in children { try? fm.removeItem(at: child) }
    }
}

private extension DatabaseWriter {
    func syncWrite<T>(_ block: (Database) throws -> T) throws -> T {
        try write(block)
    }
}

private extension DatabaseReader {
    func syncRead<T>(_ block: (Database) throws -> T) throws -> T {
        try read(block)
    }
}
