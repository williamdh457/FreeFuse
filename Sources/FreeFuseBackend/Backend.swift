import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources

public struct BackendConfiguration: Sendable {
    public var dataDirectory: URL
    public var cacheDirectory: URL
    public var onlineMetadata: Bool
    public var metadataSettings: MetadataSettings?
    public var streamingCache: StreamingCacheConfiguration
    public init(dataDirectory: URL = LibraryDatabase.defaultURL().deletingLastPathComponent(),
                cacheDirectory: URL = ArtworkCache.defaultDirectory().deletingLastPathComponent(), onlineMetadata: Bool = true,
                streamingCache: StreamingCacheConfiguration = .automatic) {
        self.dataDirectory = dataDirectory; self.cacheDirectory = cacheDirectory; self.onlineMetadata = onlineMetadata
        self.streamingCache = streamingCache
    }
}

/// Metadata behaviour the user can change while the app runs (Infuse 设置 › 元数据).
public struct MetadataSettings: Sendable, Equatable {
    public var onlineMetadata: Bool
    /// TMDB text language, e.g. "zh-CN".
    public var language: String
    /// "auto" (follow `language`), "none" (textless) or an ISO 639-1 code.
    public var artworkLanguage: String
    public var preferLocalMetadata: Bool
    public var preferLocalArtwork: Bool
    public init(onlineMetadata: Bool = true, language: String = "zh-CN", artworkLanguage: String = "auto",
                preferLocalMetadata: Bool = true, preferLocalArtwork: Bool = true) {
        self.onlineMetadata = onlineMetadata; self.language = language; self.artworkLanguage = artworkLanguage
        self.preferLocalMetadata = preferLocalMetadata; self.preferLocalArtwork = preferLocalArtwork
    }
}

/// Lock-protected value readable from nonisolated contexts.
final class LockedValue<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: T
    init(_ v: T) { stored = v }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return stored } set { lock.lock(); stored = newValue; lock.unlock() } }
}

public struct ScanJob: Sendable, Codable {
    public let id: String
    public let connectionID: UUID
    public let state: String
    public let message: String?
}

/// Application-independent composition root. All source secrets stay in SourceRegistry/Keychain.
public actor FreeFuseBackend {
    public nonisolated let database: LibraryDatabase
    public nonisolated let store: LibraryStore
    public nonisolated let registry: SourceRegistry
    public nonisolated let metadata: MetadataManager
    public nonisolated let configuration: BackendConfiguration
    private var scans: [UUID: Task<ScanSummary, Error>] = [:]
    /// Push listeners (Plex websocket) per connection, while the scheduler runs.
    var notificationListeners: [UUID: Task<Void, Never>] = [:]
    var notificationsEnabled = false
    private var scheduler: Task<Void, Never>?
    var activePlayback = 0
    var availabilityState: [UUID: SourceAvailability] = [:]
    var availabilityContinuations: [UUID: AsyncStream<SourceAvailabilityEvent>.Continuation] = [:]
    var availabilityTask: Task<Void, Never>?
    var availabilityObservers: AvailabilityObservers?
    var nextProbe: [UUID: Date] = [:]
    var probeBackoff: [UUID: Double] = [:]
    var flushingReports = false
    var artworkTasks: [String: Task<PreparedArtwork, Error>] = [:]
    nonisolated let metadataSettingsBox: LockedValue<MetadataSettings>
    nonisolated let localizer: SourceLocalizer
    nonisolated let explicitTMDB: TMDBCredential?
    /// Current metadata settings (online switch, languages, local precedence).
    public nonisolated var metadataSettings: MetadataSettings { metadataSettingsBox.value }

    public init(configuration: BackendConfiguration = BackendConfiguration(), registry: SourceRegistry? = nil,
                tmdb: TMDBCredential? = nil) throws {
        self.configuration = configuration
        database = try LibraryDatabase(url: configuration.dataDirectory.appendingPathComponent("Library.sqlite"))
        store = LibraryStore(database: database)
        let sources = registry ?? SourceRegistry(fileURL: configuration.dataDirectory.appendingPathComponent("sources.json"))
        self.registry = sources
        let localizer = SourceLocalizer(registry: sources, directory: configuration.cacheDirectory.appendingPathComponent("sidecars"))
        self.localizer = localizer; explicitTMDB = tmdb
        var settings = configuration.metadataSettings ?? MetadataSettings()
        settings.onlineMetadata = configuration.onlineMetadata && settings.onlineMetadata
        metadataSettingsBox = LockedValue(settings)
        let pipeline = Self.pipeline(settings, tmdb: tmdb, localizer: localizer)
        metadata = MetadataManager(database: database, pipeline: pipeline,
            artworkCache: ArtworkCache(directory: configuration.cacheDirectory.appendingPathComponent("artwork")))
    }

    static func pipeline(_ settings: MetadataSettings, tmdb: TMDBCredential?, localizer: SourceLocalizer) -> MetadataPipeline {
        var pipeline: MetadataPipeline
        if settings.onlineMetadata {
            let credential = tmdb ?? (try? BackendSecrets().tmdbCredential()).flatMap { $0 }
            pipeline = .standard(tmdb: credential, language: settings.language, imageLanguage: settings.artworkLanguage, localizer: localizer)
        } else {
            pipeline = MetadataPipeline(providers: [NFOProvider(localizer: localizer), FilenameMetadataProvider()])
        }
        pipeline.preferLocalMetadata = settings.preferLocalMetadata
        pipeline.preferLocalArtwork = settings.preferLocalArtwork
        return pipeline
    }

    /// Applies changed metadata settings (or a newly entered TMDB key) without restarting.
    /// Existing items keep their metadata until refreshed/rescanned; new lookups use the new settings.
    public func apply(metadataSettings settings: MetadataSettings) async {
        metadataSettingsBox.value = settings
        await metadata.setPipeline(Self.pipeline(settings, tmdb: explicitTMDB, localizer: localizer))
    }

    @discardableResult
    public func addSource(_ config: SourceConfiguration, password: String? = nil, token: String? = nil) async throws -> UUID {
        try await registry.add(config, password: password, token: token)
        await check(config) // records the local volume identity right away
        await refreshServerNotifications()
        return config.id
    }

    public func removeSource(connectionID: UUID) async throws {
        cancelScan(connectionID: connectionID)
        notificationListeners.removeValue(forKey: connectionID)?.cancel()
        if let task = scans[connectionID] { _ = try? await task.value }
        let ids = try await database.reader.read { try Int64.fetchAll($0, sql: "SELECT sourceID FROM backend_source WHERE connectionID = ?", arguments: [connectionID.uuidString]) }
        try await registry.remove(id: connectionID)
        availabilityState[connectionID] = nil; nextProbe[connectionID] = nil; probeBackoff[connectionID] = nil
        for id in ids { try await store.removeSource(id: id) }
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM server_binding WHERE connectionID = ?", arguments: [connectionID.uuidString])
            try db.execute(sql: "DELETE FROM pending_playback WHERE connectionID = ?", arguments: [connectionID.uuidString])
            try db.execute(sql: "DELETE FROM pending_encoder_cleanup WHERE connectionID = ?", arguments: [connectionID.uuidString])
        }
    }

    public func setIndexing(connectionID: UUID, options: SourceIndexingOptions) async throws {
        guard var config = await registry.configuration(id: connectionID) else { throw BackendError.notFound }
        config.indexing = options; try await registry.update(config)
        let enabled = config.includedInLibrary
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE source SET isEnabled = ? WHERE id IN (SELECT sourceID FROM backend_source WHERE connectionID = ?)", arguments: [enabled, connectionID.uuidString])
        }
    }

    public func browse(connectionID: UUID, path: String = "/") async throws -> [SourceEntry] {
        try await registry.source(id: connectionID).list(path: path)
    }

    /// The library movie / episode a browsed file was linked to during the scan.
    /// 文件 uses it to open the item's page (episode intro) instead of starting playback on the first click.
    /// A file which was never scanned, or which the parser filed as an extra, has no link and returns nil.
    public func libraryItem(connectionID: UUID, entry: SourceEntry) async -> MediaItemRef? {
        var stripped = entry.path
        while stripped.hasPrefix("/") { stripped.removeFirst() }
        let relative = stripped
        let name = entry.name
        let size = entry.size
        return try? await database.reader.read { db in
            func item(_ row: Row) -> MediaItemRef? {
                if let movie: Int64 = row["movieID"] { return .movie(movie) }
                if let episode: Int64 = row["episodeID"] { return .episode(episode) }
                return nil
            }
            if !relative.isEmpty,
               let row = try Row.fetchOne(db, sql: """
                   SELECT l.movieID, l.episodeID FROM media_file f
                   JOIN backend_source b ON b.sourceID = f.sourceID
                   LEFT JOIN file_link l ON l.mediaFileID = f.id
                   WHERE b.connectionID = ? AND f.path = ? AND f.isMissing = 0
                   ORDER BY l.id LIMIT 1
                   """, arguments: [connectionID.uuidString, relative]),
               let ref = item(row) { return ref }
            // The scan may have stored a slightly different path (symlinks, case). Same source, same name and
            // size is still the same file; a remote source that reports no size cannot use this fallback.
            guard let size, size > 0 else { return nil }
            guard let row = try Row.fetchOne(db, sql: """
                SELECT l.movieID, l.episodeID FROM media_file f
                JOIN backend_source b ON b.sourceID = f.sourceID
                LEFT JOIN file_link l ON l.mediaFileID = f.id
                WHERE b.connectionID = ? AND f.fileName = ? AND f.size = ? AND f.isMissing = 0
                ORDER BY l.id LIMIT 1
                """, arguments: [connectionID.uuidString, name, size]) else { return nil }
            return item(row)
        }
    }

    public func server(connectionID: UUID) async throws -> any ServerLibrary {
        guard let server = try await registry.source(id: connectionID) as? any ServerLibrary else { throw BackendError.unsupported }
        return server
    }

    /// `libraryIDs` limits a media-server sync to those libraries (push notifications); nil = everything.
    public func scan(connectionID: UUID, progress: (@Sendable (ScanProgress) -> Void)? = nil, libraryIDs: Set<String>? = nil) async throws -> ScanSummary {
        if let task = scans[connectionID] {
            // A full scan already covers a targeted refresh; a targeted one must still run after the current
            // scan, which may have read the library before the change.
            guard libraryIDs != nil else { return try await task.value }
            _ = try? await task.value
            if let again = scans[connectionID] { _ = try? await again.value }
        }
        let task = Task { try await performScan(connectionID: connectionID, progress: progress, libraryIDs: libraryIDs) }
        scans[connectionID] = task
        defer { scans[connectionID] = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    public func cancelScan(connectionID: UUID) { scans[connectionID]?.cancel() }

    private func performScan(connectionID: UUID, progress: (@Sendable (ScanProgress) -> Void)?, libraryIDs: Set<String>? = nil) async throws -> ScanSummary {
        guard let config = await registry.configuration(id: connectionID) else { throw BackendError.notFound }
        let lease = try ScanLease(directory: configuration.dataDirectory.appendingPathComponent("scan-locks"), connection: connectionID)
        defer { withExtendedLifetime(lease) {} }
        let jobID = UUID().uuidString
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO backend_job (id, connectionID, state, startedAt) VALUES (?, ?, 'running', ?)",
                arguments: [jobID, connectionID.uuidString, Date().timeIntervalSince1970])
        }
        do {
            let summary: ScanSummary
            guard config.includedInLibrary else { throw BackendError.unsupported }
            // Never scan an unplugged disk / unreachable server: an empty or failing root must not mark files missing.
            if case .offline(let reason) = await check(config) { throw BackendError.sourceOffline(reason) }
            let config = await registry.configuration(id: connectionID) ?? config // local root may have been relocated
            if config.kind.isMediaServer {
                summary = try await synchronizeServer(config, onlyLibraryIDs: libraryIDs)
            } else {
                let source = try await registry.source(id: connectionID)
                let sourceID = try await librarySource(config: config)
                let scanner = LibraryScanner(database: database, prober: FuseCoreProber(), metadata: metadata,
                    probeConcurrency: 2)
                // 本地盘也只用 2 并发，并让每个 probe 之间隔 15 毫秒：机械盘/外置盘少一些随机读。
                if config.kind == .local { await scanner.setProbeSpacing(.milliseconds(15)) }
                summary = try await scanner.scanAndWait(sourceID: sourceID, access: SourceScanAdapter(source: source, options: config.indexing ?? SourceIndexingOptions()), progress: progress)
                // 封面预缓存限流：每次扫描最多 24 个（电影 + 剧集合计），每个之间停 250 毫秒。
                // 少读盘、少下载：剩下的封面等界面真正用到时再按需生成。
                if config.indexing?.preCacheArtwork != false, configuration.onlineMetadata, metadataSettings.onlineMetadata,
                   availabilityState[connectionID]?.isOffline != true {
                    var budget = 24
                    for id in summary.newMovieIDs where budget > 0 {
                        try Task.checkCancellation(); budget -= 1
                        _ = try? await prepareArtwork(for: .movie(id))
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    for id in summary.newSeriesIDs where budget > 0 {
                        try Task.checkCancellation(); budget -= 1
                        _ = try? await prepareArtwork(for: .series(id))
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
            }
            try await finishJob(jobID, state: "finished", message: nil)
            return summary
        } catch {
            // Errors may contain server URLs; persist a category rather than credentials or raw response text.
            try? await finishJob(jobID, state: Task.isCancelled ? "cancelled" : "failed", message: String(describing: type(of: error)))
            throw error
        }
    }

    private func finishJob(_ id: String, state: String, message: String?) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE backend_job SET state = ?, message = ?, finishedAt = ? WHERE id = ?",
                arguments: [state, message, Date().timeIntervalSince1970, id])
        }
    }

    func librarySource(config: SourceConfiguration, libraryID: String = "", name: String? = nil) async throws -> Int64 {
        try await database.writer.write { db in
            if let id = try Int64.fetchOne(db, sql: "SELECT sourceID FROM backend_source WHERE connectionID = ? AND libraryID = ?",
                arguments: [config.id.uuidString, libraryID]) { return id }
            let root = "freefuse-source://\(config.id.uuidString)/\(libraryID)"
            let source = try Source(name: name ?? config.displayName,
                kind: MediaLibrary.SourceKind(rawValue: config.kind.rawValue) ?? .other, rootPath: root).insertAndFetch(db)
            try db.execute(sql: "INSERT INTO backend_source (connectionID, libraryID, sourceID) VALUES (?, ?, ?)",
                arguments: [config.id.uuidString, libraryID, source.id!])
            return source.id!
        }
    }

    public func jobs() async throws -> [ScanJob] {
        try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM backend_job ORDER BY startedAt DESC").compactMap { row in
                guard let connection = UUID(uuidString: row["connectionID"]) else { return nil }
                return ScanJob(id: row["id"], connectionID: connection, state: row["state"], message: row["message"])
            }
        }
    }

    /// Explicit lifecycle: CLI users run scans themselves; a future host calls start/stop.
    public func start() async throws {
        guard scheduler == nil else { return }
        try? await flushEncoderCleanup()
        for job in try await jobs() where job.state == "running" {
            if let lease = try? ScanLease(directory: configuration.dataDirectory.appendingPathComponent("scan-locks"), connection: job.connectionID) {
                try await finishJob(job.id, state: "interrupted", message: nil)
                withExtendedLifetime(lease) {}
            }
        }
        startAvailabilityMonitor()
        await refreshAvailability()
        notificationsEnabled = true
        await refreshServerNotifications()
        scheduler = Task { [weak self] in
            // 启动后先等 45 秒再扫：避免一打开 App 就全盘遍历（外置盘会响，首帧也被拖慢）。
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            while !Task.isCancelled {
                await self?.scanEnabledSources()
                do { try await Task.sleep(for: .seconds(1800)) } catch { return }
            }
        }
    }
    public func stop() {
        scheduler?.cancel(); scheduler = nil; scans.values.forEach { $0.cancel() }; stopAvailabilityMonitor()
        notificationsEnabled = false
        notificationListeners.values.forEach { $0.cancel() }; notificationListeners.removeAll()
    }
    /// 定时扫描。10 分钟内刚扫过的来源跳过：启动后的第一次调度常与用户刚做完的手动扫描重叠。
    /// 用户手动点“扫描”走的 `scan(connectionID:)` 不受影响，仍然立刻扫。
    private func scanEnabledSources() async {
        guard activePlayback == 0 else { return }
        let now = Date()
        for config in await registry.configurations where config.indexing?.autoScan != false {
            if Task.isCancelled { return }
            guard config.includedInLibrary, !(availabilityState[config.id]?.isOffline ?? false) else { continue }
            if let last = await lastScanDate(connectionID: config.id), now.timeIntervalSince(last) < 600 { continue }
            _ = try? await scan(connectionID: config.id)
        }
        try? await flushPlaybackReports()
        try? await flushPendingRatings()
    }

    /// 这个连接最后一次扫描完成的时间（媒体服务器的多个库取最新的一次）。
    private func lastScanDate(connectionID: UUID) async -> Date? {
        let rows = (try? await database.reader.read { db in
            try Source.fetchAll(db, sql: "SELECT s.* FROM source s JOIN backend_source b ON b.sourceID = s.id WHERE b.connectionID = ?",
                                arguments: [connectionID.uuidString])
        }) ?? []
        return rows.compactMap(\.lastScannedAt).max()
    }

    public func resolve(fileID: Int64) async throws -> PlayableItem {
        guard let file = try await database.reader.read({ try MediaFile.fetchOne($0, key: fileID) }), !file.isMissing,
              let url = URL(string: file.url) else { throw BackendError.notFound }
        if let binding = try await serverBinding(fileID: fileID) {
            let server = try await server(connectionID: binding.connectionID)
            let item = try await server.item(id: binding.itemID)
            if !binding.versionID.isEmpty, !item.versions.contains(where: { $0.id == binding.versionID }) { throw BackendError.notFound }
            return try await server.playable(for: item, version: item.versions.first { $0.id == binding.versionID })
        }
        if url.isFileURL { return PlayableItem(url: url) }
        guard url.scheme == "freefuse", let host = url.host, let connection = UUID(uuidString: host) else { throw BackendError.invalidResource }
        let source = try await registry.source(id: connection)
        return try await source.playable(for: SourceEntry(name: file.fileName, isDirectory: false, path: url.path))
    }

    @discardableResult
    public func prepareDetails(fileID: Int64) async throws -> ProbeResult {
        let result = try await FuseCoreProber().probe(resolve(fileID: fileID))
        try await database.writer.write { db in
            guard var file = try MediaFile.fetchOne(db, key: fileID) else { throw BackendError.notFound }
            file.duration = result.duration; file.width = result.width; file.height = result.height
            file.videoCodec = result.videoCodec; file.audioCodec = result.audioCodec; file.audioChannels = result.audioChannels
            file.container = result.container; file.bitRate = result.bitRate; file.hdrType = result.hdrType
            file.probeState = "ready"; file.probedAt = Date(); try file.update(db)
        }
        return result
    }

    /// `startOverride` replaces the stored resume point (0 = play from the beginning).
    /// `fileID` picks a version explicitly (any source); nil picks the best playable copy, preferring `prefer` sources.
    public func playback(for item: MediaItemRef, fileID: Int64? = nil, prefer: Set<Int64>? = nil,
                         options: ServerPlaybackOptions? = nil, startOverride: Double? = nil) async throws -> BackendPlaybackSession {
        let version = try await playableVersion(of: item, fileID: fileID, prefer: prefer)
        guard let id = version.file.id else { throw BackendError.notFound }
        if let binding = try await serverBinding(fileID: id) {
            let server = try await server(connectionID: binding.connectionID)
            let remote = try await server.item(id: binding.itemID)
            let selected = remote.versions.first { $0.id == binding.versionID }
            if !binding.versionID.isEmpty && selected == nil { throw BackendError.notFound }
            var policy = options ?? ServerPlaybackOptions()
            if let startOverride { policy.startTime = max(0, startOverride) }
            else if policy.startTime == 0, let state = try await store.playbackState(for: item), !state.isWatched { policy.startTime = state.position }
            let negotiated = try await server.negotiatePlayback(for: remote, version: selected, options: policy)
            return BackendPlaybackSession(backend: self, item: item, fileID: id, playable: negotiated.playable,
                directBinding: binding, negotiated: negotiated, serverContext: .init(server: server, item: remote, version: selected, options: policy))
        }
        if version.file.probeState != "ready" { _ = try await prepareDetails(fileID: id) }
        var playable = try await resolve(fileID: id)
        if let startOverride { playable.resumePosition = max(0, startOverride) }
        else if let state = try await store.playbackState(for: item) { playable.resumePosition = state.isWatched ? 0 : state.position }
        let session = BackendPlaybackSession(backend: self, item: item, fileID: id, playable: playable)
        return session
    }
    /// Chooses the copy to play. A chosen version on an offline source is re-checked once (the disk may be back)
    /// and otherwise reported as `sourceOffline` — never silently swapped for another source.
    public func playableVersion(of item: MediaItemRef, fileID: Int64? = nil, prefer: Set<Int64>? = nil) async throws -> MediaVersion {
        var versions = try await store.versions(of: item, prefer: prefer)
        let present = versions.filter { !$0.file.isMissing && $0.isSourceEnabled }
        if let fileID {
            guard var chosen = present.first(where: { $0.file.id == fileID }) else { throw BackendError.notFound }
            if !chosen.isOnline {
                await reportFailure(fileID: fileID)
                versions = try await store.versions(of: item, prefer: prefer)
                guard let again = versions.first(where: { $0.file.id == fileID }), again.isPlayable else {
                    throw BackendError.sourceOffline(chosen.sourceName)
                }
                chosen = again
            }
            return chosen
        }
        if let best = versions.first(where: \.isPlayable) { return best }
        guard let first = present.first else { throw BackendError.notFound }
        // Everything present is offline as far as we know: re-check those connections once.
        var connections = Set<UUID>()
        for fileID in present.compactMap(\.file.id) { if let c = try? await connectionID(forFileID: fileID) { connections.insert(c) } }
        for connection in connections { await refreshAvailability(connectionID: connection) }
        versions = try await store.versions(of: item, prefer: prefer)
        if let best = versions.first(where: \.isPlayable) { return best }
        throw BackendError.sourceOffline(first.sourceName)
    }

    /// Plays a file straight from a source browser (no library item; nothing is persisted).
    public func playback(connectionID: UUID, entry: SourceEntry, startTime: Double = 0) async throws -> BackendPlaybackSession {
        let source = try await registry.source(id: connectionID)
        var playable = try await source.playable(for: entry)
        if playable.externalSubtitles.isEmpty, let siblings = try? await source.list(path: SourcePath.parent(entry.path)) {
            let subs = SourcePath.sidecarSubtitles(for: entry, in: siblings)
            for sub in subs { if let p = try? await source.playable(for: sub), let url = try? await Self.subtitleURL(for: p, name: sub.name) { playable.externalSubtitles.append(url) } }
        }
        playable.resumePosition = startTime
        return BackendPlaybackSession(backend: self, item: nil, fileID: nil, playable: playable)
    }

    /// Plays an arbitrary local file or http(s) URL (Infuse "via Direct URL" / Open File).
    public func playback(url: URL, headers: [String: String] = [:], startTime: Double = 0) -> BackendPlaybackSession {
        var playable = PlayableItem(url: url, headers: headers)
        playable.resumePosition = startTime
        return BackendPlaybackSession(backend: self, item: nil, fileID: nil, playable: playable)
    }

    /// Sidecar subtitles must be openable by URL; reader-only protocols (FTP, ...) are copied to a bounded temp file.
    static func subtitleURL(for item: PlayableItem, name: String) async throws -> URL {
        guard item.reader != nil else { return item.url }
        let data = try await ResourceReader.read(item, limit: 16 << 20)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuseSubtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(UUID().uuidString + "-" + name.replacingOccurrences(of: "/", with: "_"))
        try data.write(to: file, options: .atomic)
        return file
    }

    func playbackStarted() { activePlayback += 1 }
    func playbackFinished() { activePlayback = max(0, activePlayback - 1) }
}
