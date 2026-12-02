import Foundation
import MediaLibrary
import MediaSources

public struct PreparedSourceDownload: Sendable {
    public let playable: PlayableItem
    public let origin: DownloadOrigin
    public let sourceFileID: Int64?

    public init(playable: PlayableItem, origin: DownloadOrigin, sourceFileID: Int64? = nil) {
        self.playable = playable
        self.origin = origin
        self.sourceFileID = sourceFileID
    }
}

public struct PreparedFolderDownloads: Sendable {
    public let items: [PreparedSourceDownload]
    public let discoveredVideoCount: Int
    public let skippedExistingCount: Int
    public let truncatedByLimit: Bool
    public let truncatedByDepth: Bool

    public init(items: [PreparedSourceDownload], discoveredVideoCount: Int,
                skippedExistingCount: Int = 0, truncatedByLimit: Bool, truncatedByDepth: Bool) {
        self.items = items
        self.discoveredVideoCount = discoveredVideoCount
        self.skippedExistingCount = skippedExistingCount
        self.truncatedByLimit = truncatedByLimit
        self.truncatedByDepth = truncatedByDepth
    }
}

public struct SmartDownloadsPolicy: Sendable, Codable, Equatable {
    public var enabled: Bool
    public var prefetchNextEpisodes: Int
    public var deleteWatchedAfterCompletion: Bool

    public init(enabled: Bool = false, prefetchNextEpisodes: Int = 3, deleteWatchedAfterCompletion: Bool = false) {
        self.enabled = enabled
        self.prefetchNextEpisodes = min(20, max(1, prefetchNextEpisodes))
        self.deleteWatchedAfterCompletion = deleteWatchedAfterCompletion
    }
}

/// Coordinates automatic prefetching of upcoming TV episodes and optional cleanup of watched downloads.
public actor SmartDownloadsCoordinator {
    private weak var backend: FreeFuseBackend?
    private let downloads: DownloadManager
    private var policy: SmartDownloadsPolicy

    public init(backend: FreeFuseBackend, downloads: DownloadManager, policy: SmartDownloadsPolicy = SmartDownloadsPolicy()) {
        self.backend = backend
        self.downloads = downloads
        self.policy = policy
    }

    public func currentPolicy() -> SmartDownloadsPolicy { policy }

    public func updatePolicy(_ newPolicy: SmartDownloadsPolicy) {
        self.policy = SmartDownloadsPolicy(
            enabled: newPolicy.enabled,
            prefetchNextEpisodes: newPolicy.prefetchNextEpisodes,
            deleteWatchedAfterCompletion: newPolicy.deleteWatchedAfterCompletion
        )
    }

    /// Evaluates post-playback smart download actions for a watched episode (`isWatched == true`):
    /// 1) Optionally deletes the completed offline copy of `episodeID` once watched.
    /// 2) When enabled, queues up to `prefetchNextEpisodes` subsequent unwatched episodes for `profileID`.
    @discardableResult
    public func evaluateAfterPlayback(episodeID: Int64, isWatched: Bool,
                                      profileID: Int64 = LibraryProfile.defaultID) async throws -> [UUID] {
        guard isWatched, let backend else { return [] }
        if policy.deleteWatchedAfterCompletion {
            if let existing = await downloads.offlineItem(for: .episode(episodeID)) {
                await downloads.deleteDownload(id: existing.id)
            }
        }
        guard policy.enabled else { return [] }
        guard let ep = try await backend.database.reader.read({ try Episode.fetchOne($0, key: episodeID) }) else {
            return []
        }

        let seasons = try await backend.store.seasons(seriesID: ep.seriesID)
            .sorted { ($0.season.seasonNumber == 0 ? Int.max : $0.season.seasonNumber) < ($1.season.seasonNumber == 0 ? Int.max : $1.season.seasonNumber) }

        var orderedEpisodes: [EpisodeListItem] = []
        for s in seasons {
            let eps = try await backend.store.episodes(seriesID: ep.seriesID, season: s.season.seasonNumber)
                .sorted { $0.episode.episodeNumber < $1.episode.episodeNumber }
            orderedEpisodes.append(contentsOf: eps)
        }
        guard let currentIndex = orderedEpisodes.firstIndex(where: { $0.id == episodeID }) else {
            return []
        }

        let existingItems = await downloads.items
        var activeOrCompletedRefs = Set(existingItems.compactMap { item -> DownloadOrigin.LibraryRef? in
            switch item.state {
            case .queued, .downloading, .paused, .completed:
                return item.libraryRef
            case .failed:
                return nil
            }
        })

        var enqueued: [UUID] = []
        for candidate in orderedEpisodes[(currentIndex + 1)...] {
            guard enqueued.count < policy.prefetchNextEpisodes else { break }
            let candidateWatched: Bool
            if let state = try? await backend.store.playbackState(for: .episode(candidate.id), profileID: profileID) {
                candidateWatched = state.isWatched
            } else {
                candidateWatched = profileID == LibraryProfile.defaultID ? candidate.isWatched : false
            }
            if candidateWatched { continue }
            let ref = DownloadOrigin.LibraryRef.episode(candidate.id)
            guard activeOrCompletedRefs.insert(ref).inserted else { continue }
            guard let prepared = try? await backend.prepareEpisodeDownload(episodeID: candidate.id) else { continue }
            let id = await downloads.enqueue(
                prepared.playable,
                fileName: prepared.origin.entry.name,
                origin: prepared.origin,
                libraryRef: ref,
                sourceFileID: prepared.sourceFileID
            )
            enqueued.append(id)
        }
        return enqueued
    }
}

extension FreeFuseBackend {
    public func prepareServerDownload(connectionID: UUID, itemID: String, versionID: String? = nil,
                                      libraryRef: DownloadOrigin.LibraryRef? = nil) async throws -> PreparedSourceDownload {
        let source = try await server(connectionID: connectionID)
        let item = try await source.item(id: itemID)
        let version = try Self.downloadVersion(item, id: versionID)
        let playable = try Self.downloadable(await source.playable(for: item, version: version))
        let entry = SourceEntry(name: Self.downloadFileName(item, version: version, playable: playable), isDirectory: false,
                                size: version.size, path: "/" + itemID, identity: itemID)
        let resolvedRef: DownloadOrigin.LibraryRef?
        if let libraryRef {
            resolvedRef = libraryRef
        } else if let lib = try? await libraryItem(connectionID: connectionID, serverItemID: itemID) {
            resolvedRef = Self.downloadLibraryRef(from: lib)
        } else {
            resolvedRef = nil
        }
        let origin = DownloadOrigin(connectionID: connectionID, entry: entry,
                                    serverItemID: itemID, serverVersionID: version.id,
                                    libraryRef: resolvedRef)
        return PreparedSourceDownload(playable: playable, origin: origin)
    }

    public func prepareFileDownload(connectionID: UUID, entry: SourceEntry,
                                    libraryRef: DownloadOrigin.LibraryRef? = nil) async throws -> PreparedSourceDownload {
        let source = try await registry.source(id: connectionID)
        guard source.kind != .local else { throw BackendError.unsupported }
        let playable = try Self.downloadable(await source.playable(for: entry))
        let resolvedRef: DownloadOrigin.LibraryRef?
        if let libraryRef {
            resolvedRef = libraryRef
        } else if let lib = await libraryItem(connectionID: connectionID, entry: entry) {
            resolvedRef = Self.downloadLibraryRef(from: lib)
        } else {
            resolvedRef = nil
        }
        let origin = DownloadOrigin(connectionID: connectionID, entry: entry, libraryRef: resolvedRef)
        return PreparedSourceDownload(playable: playable, origin: origin)
    }

    public func prepareEpisodeDownload(episodeID: Int64) async throws -> PreparedSourceDownload {
        let priority = await orderedSourceIDs()
        let versions = try await store.versions(of: .episode(episodeID), sourcePriority: priority)
        guard let version = versions.first(where: { $0.isPlayable && $0.sourceKind != .local }),
              let fileID = version.file.id else {
            throw BackendError.unsupported
        }
        let ref = DownloadOrigin.LibraryRef.episode(episodeID)
        if let binding = try await serverBinding(fileID: fileID) {
            var prep = try await prepareServerDownload(
                connectionID: binding.connectionID,
                itemID: binding.itemID,
                versionID: binding.versionID.isEmpty ? nil : binding.versionID,
                libraryRef: ref
            )
            prep = PreparedSourceDownload(playable: prep.playable, origin: prep.origin, sourceFileID: fileID)
            return prep
        }
        guard let url = URL(string: version.file.url),
              url.scheme == "freefuse",
              let host = url.host,
              let connectionID = UUID(uuidString: host) else {
            throw BackendError.invalidResource
        }
        let entry = SourceEntry(
            name: version.file.fileName,
            isDirectory: false,
            size: version.file.size,
            modified: version.file.modifiedAt,
            path: SourcePath.normalize(url.path)
        )
        let prep = try await prepareFileDownload(connectionID: connectionID, entry: entry, libraryRef: ref)
        return PreparedSourceDownload(playable: prep.playable, origin: prep.origin, sourceFileID: fileID)
    }

    private static func isActiveOrIntactDownload(_ item: DownloadItem) -> Bool {
        switch item.state {
        case .queued, .downloading, .paused:
            return true
        case .completed:
            guard let localURL = item.localURL else { return false }
            return FileManager.default.fileExists(atPath: localURL.path)
        case .failed:
            return false
        }
    }

    /// Prepares offline downloads for every non-local episode in a library season, skipping episodes already queued/downloading/downloaded.
    public func prepareSeasonDownloads(seriesID: Int64, season: Int,
                                       downloads manager: DownloadManager? = nil) async throws -> [PreparedSourceDownload] {
        let downloadIndex = manager ?? attachedDownloads
        let activeRefs: Set<DownloadOrigin.LibraryRef>
        if let downloadIndex {
            let items = await downloadIndex.items
            activeRefs = Set(items.compactMap { item -> DownloadOrigin.LibraryRef? in
                guard Self.isActiveOrIntactDownload(item) else { return nil }
                return item.libraryRef
            })
        } else {
            activeRefs = []
        }
        let episodes = try await store.episodes(seriesID: seriesID, season: season)
            .sorted { $0.episode.episodeNumber < $1.episode.episodeNumber }
        var prepared: [PreparedSourceDownload] = []
        for ep in episodes {
            try Task.checkCancellation()
            let ref = DownloadOrigin.LibraryRef.episode(ep.id)
            if activeRefs.contains(ref) { continue }
            if let item = try? await prepareEpisodeDownload(episodeID: ep.id) {
                prepared.append(item)
            }
        }
        return prepared
    }

    /// Prepares offline downloads for all episodes in a media server season, skipping already queued/downloading/downloaded items.
    public func prepareServerSeasonDownloads(connectionID: UUID, showID: String, seasonID: String?,
                                             downloads manager: DownloadManager? = nil) async throws -> [PreparedSourceDownload] {
        let downloadIndex = manager ?? attachedDownloads
        let activeKeys: Set<String>
        if let downloadIndex {
            let items = await downloadIndex.items
            activeKeys = Set(items.compactMap { item -> String? in
                guard Self.isActiveOrIntactDownload(item) else { return nil }
                return item.serverItemKey
            })
        } else {
            activeKeys = []
        }
        let srv = try await server(connectionID: connectionID)
        let episodes = try await srv.episodes(ofShow: showID, season: seasonID)
        var prepared: [PreparedSourceDownload] = []
        for ep in episodes {
            try Task.checkCancellation()
            let prefix = "\(connectionID.uuidString)|\(ep.id)|"
            if activeKeys.contains(where: { $0.hasPrefix(prefix) }) {
                continue
            }
            if let item = try? await prepareServerDownload(connectionID: connectionID, itemID: ep.id) {
                prepared.append(item)
            }
        }
        return prepared
    }

    /// Prepares offline downloads for every video file inside a non-local folder (recursively bounded),
    /// skipping files already queued/downloading/downloaded.
    public func prepareFolderDownloads(connectionID: UUID, path: String,
                                       downloads manager: DownloadManager? = nil,
                                       maxDepth: Int = 6, maxFiles: Int = 200) async throws -> [PreparedSourceDownload] {
        try await prepareFolderDownloadsReport(
            connectionID: connectionID,
            path: path,
            downloads: manager,
            maxDepth: maxDepth,
            maxFiles: maxFiles
        ).items
    }

    public func prepareFolderDownloadsReport(connectionID: UUID, path: String,
                                             downloads manager: DownloadManager? = nil,
                                             maxDepth: Int = 6, maxFiles: Int = 200) async throws -> PreparedFolderDownloads {
        let source = try await registry.source(id: connectionID)
        guard source.kind != .local else { throw BackendError.unsupported }
        let downloadIndex = manager ?? attachedDownloads
        let activeHashes: Set<String>
        if let downloadIndex {
            let items = await downloadIndex.items
            activeHashes = Set(items.compactMap { item -> String? in
                guard Self.isActiveOrIntactDownload(item) else { return nil }
                return item.sourcePathHash
            })
        } else {
            activeHashes = []
        }
        let root = SourcePath.normalize(path)
        var visited = Set<String>()
        var queue: [(path: String, depth: Int)] = [(root, 0)]
        var collected: [SourceEntry] = []
        var discoveredVideoCount = 0
        var truncatedByLimit = false
        var truncatedByDepth = false

        while !queue.isEmpty, collected.count < maxFiles {
            try Task.checkCancellation()
            let (current, depth) = queue.removeFirst()
            guard visited.insert(current).inserted else { continue }
            let entries = try await source.list(path: current).sorted { $0.path < $1.path }
            for entry in entries {
                if entry.isDirectory {
                    if depth < maxDepth {
                        queue.append((SourcePath.normalize(entry.path), depth + 1))
                    } else {
                        truncatedByDepth = true
                    }
                } else if entry.isVideo {
                    discoveredVideoCount += 1
                    if collected.count < maxFiles {
                        collected.append(entry)
                    } else {
                        truncatedByLimit = true
                    }
                }
            }
        }
        if !queue.isEmpty, collected.count >= maxFiles {
            truncatedByLimit = true
        }

        var prepared: [PreparedSourceDownload] = []
        var skippedExistingCount = 0
        for entry in collected {
            try Task.checkCancellation()
            let normalized = SourcePath.normalize(entry.path)
            let hash = DownloadManager.pathHash(connectionID: connectionID, path: normalized)
            if activeHashes.contains(hash) {
                skippedExistingCount += 1
                continue
            }
            if let item = try? await prepareFileDownload(connectionID: connectionID, entry: entry) {
                prepared.append(item)
            }
        }
        return PreparedFolderDownloads(
            items: prepared,
            discoveredVideoCount: discoveredVideoCount,
            skippedExistingCount: skippedExistingCount,
            truncatedByLimit: truncatedByLimit,
            truncatedByDepth: truncatedByDepth
        )
    }

    public func resolveDownloadOrigin(_ origin: DownloadOrigin) async throws -> PlayableItem {
        let entry = origin.entry
        if let selection = origin.serverVersion {
            let source = try await server(connectionID: origin.connectionID)
            let item = try await source.item(id: selection.itemID)
            let version = try Self.downloadVersion(item, id: selection.versionID)
            guard entry.size == nil || version.size == entry.size else { throw MediaSourceError.notFound(entry.name) }
            return try Self.downloadable(await source.playable(for: item, version: version))
        }
        let source = try await registry.source(id: origin.connectionID)
        let siblings = try await source.list(path: SourcePath.parent(entry.path))
        guard let current = siblings.first(where: { $0.path == entry.path }),
              (entry.identity == nil || current.identity == entry.identity),
              (entry.size == nil || current.size == entry.size),
              (entry.modified == nil || current.modified == entry.modified) else {
            throw MediaSourceError.notFound(entry.name)
        }
        return try Self.downloadable(await source.playable(for: current))
    }

    private static func downloadLibraryRef(from ref: MediaItemRef) -> DownloadOrigin.LibraryRef? {
        switch ref {
        case .movie(let id): .movie(id)
        case .episode(let id): .episode(id)
        case .series: nil
        }
    }

    private static func downloadVersion(_ item: ServerItem, id: String?) throws -> ServerMediaVersion {
        let selection = if let id { item.versions.first { $0.id == id } } else { item.versions.first }
        guard item.isPlayable, let selection else { throw MediaSourceError.notFound("服务器原始媒体版本") }
        return selection
    }

    private static func downloadable(_ playable: PlayableItem) throws -> PlayableItem {
        guard playable.url.pathExtension.lowercased() != "m3u8" else {
            throw MediaSourceError.unsupported("离线下载需要原始媒体文件")
        }
        return playable
    }

    private static func downloadFileName(_ item: ServerItem, version: ServerMediaVersion, playable: PlayableItem) -> String {
        var title = item.title
        if let series = item.seriesTitle, let season = item.seasonNumber, let episode = item.episodeNumber {
            title = series + String(format: " S%02dE%02d", season, episode) + " - " + title
        }
        let mediaExtension = version.path.map { ($0 as NSString).pathExtension.lowercased() }
        let container = version.container?.lowercased()
        let normalized = switch container {
        case "matroska": "mkv"
        case "mpegts": "ts"
        default: container
        }
        let ext = [mediaExtension, playable.url.pathExtension.lowercased(), normalized]
            .compactMap { $0 }
            .first(where: MediaFileTypes.video.contains)
        return ext.map { title + "." + $0 } ?? title
    }
}
