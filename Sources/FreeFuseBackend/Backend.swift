import CryptoKit
import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources

public struct BackendConfiguration: Sendable {
    public var dataDirectory: URL
    public var cacheDirectory: URL
    public var downloadsDirectory: URL?
    public var onlineMetadata: Bool
    public var metadataSettings: MetadataSettings?
    public var streamingCache: StreamingCacheConfiguration
    public var diskProfileDetector: DiskProfileDetector
    public init(dataDirectory: URL = LibraryDatabase.defaultURL().deletingLastPathComponent(),
                cacheDirectory: URL = ArtworkCache.defaultDirectory().deletingLastPathComponent(), onlineMetadata: Bool = true,
                streamingCache: StreamingCacheConfiguration = .automatic,
                downloadsDirectory: URL? = nil,
                diskProfileDetector: DiskProfileDetector = .shared) {
        self.dataDirectory = dataDirectory; self.cacheDirectory = cacheDirectory; self.onlineMetadata = onlineMetadata
        self.streamingCache = streamingCache
        self.downloadsDirectory = downloadsDirectory
        self.diskProfileDetector = diskProfileDetector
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
    public nonisolated let cacheGovernance: CacheGovernance
    public nonisolated let diskProfileDetector: DiskProfileDetector
    private var scans: [UUID: Task<ScanSummary, Error>] = [:]
    /// Push listeners (Plex websocket) per connection, while the scheduler runs.
    var notificationListeners: [UUID: Task<Void, Never>] = [:]
    var notificationsEnabled = false
    var changingSourceProxies: Set<UUID> = []
    var routedArtworkReads: [UUID: [UUID: Task<Data, Error>]] = [:]
    private var scheduler: Task<Void, Never>?
    var activePlayback = 0
    var availabilityState: [UUID: SourceAvailability] = [:]
    var availabilityContinuations: [UUID: AsyncStream<SourceAvailabilityEvent>.Continuation] = [:]
    var availabilityTask: Task<Void, Never>?
    var availabilityObservers: AvailabilityObservers?
    var nextProbe: [UUID: Date] = [:]
    var probeBackoff: [UUID: Double] = [:]
    /// In-memory timestamp of the last completed scan (including zero-change fast-path scans that skip DB writes),
    /// used by `lastScanDate(connectionID:)` for the 10-minute auto-scan cooldown without incurring SQLite writes.
    var lastCompletedScanAt: [UUID: Date] = [:]
    /// SMB/NFS shares whose last real mount/read failed (deleted share / bad credentials) so passive TCP checks
    /// never flip them back to `.online` until an explicit re-check or mount succeeds.
    var shareMountRejected: Set<UUID> = []
    private var webhook: WebhookDispatcher?
    var attachedDownloads: DownloadManager?
    public private(set) var smartDownloads: SmartDownloadsCoordinator?
    nonisolated let streamingCacheBox: LockedValue<StreamingCacheConfiguration>
    nonisolated let preferOfflinePlaybackBox = LockedValue<Bool>(false)

    public func configureWebhook(_ endpoint: URL?) async {
        let old = webhook
        webhook = endpoint.map { WebhookDispatcher(endpoints: [$0]) }
        await old?.stop()
    }

    func emitWebhook(_ event: WebhookDispatcher.Event, title: String, sourceURL: URL, position: Double) async {
        await webhook?.emit(event: event, title: title, sourceURL: sourceURL, positionSeconds: position)
    }

    var flushingReports = false
    var artworkTasks: [String: Task<PreparedArtwork, Error>] = [:]
    var artworkTaskWaiters: [String: Set<UUID>] = [:]
    var episodeMetadataCooldownUntil: [Int64: Date] = [:]
    var episodeMetadataTasks: [Int64: Task<Bool, Error>] = [:]
    var episodeMetadataTaskWaiters: [Int64: Set<UUID>] = [:]
    var detailProbeTasks: [Int64: Task<ProbeResult, Error>] = [:]
    var detailProbeWaiters: [Int64: Set<UUID>] = [:]
    var detailProbeExecutionCount = 0
    var detailProbeOverride: (@Sendable (Int64) async throws -> ProbeResult)?
    var artworkBuildOverride: (@Sendable (MediaItemRef) async throws -> PreparedArtwork)?
    var frameExtractionInFlight: [String: Int] = [:]
    var frameExtractionWaiters: [String: [(id: UUID, cont: CheckedContinuation<Void, any Error>)]] = [:]
    var pendingFrameExtractionWaiters: Set<UUID> = []
    var lastNetworkSatisfied: Bool?
    nonisolated let metadataSettingsBox: LockedValue<MetadataSettings>
    nonisolated let localizer: SourceLocalizer
    nonisolated let explicitTMDB: TMDBCredential?
    /// Current metadata settings (online switch, languages, local precedence).
    public nonisolated var metadataSettings: MetadataSettings { metadataSettingsBox.value }

    public init(configuration: BackendConfiguration = BackendConfiguration(), registry: SourceRegistry? = nil,
                tmdb: TMDBCredential? = nil) throws {
        self.configuration = configuration
        self.diskProfileDetector = configuration.diskProfileDetector
        database = try LibraryDatabase(url: configuration.dataDirectory.appendingPathComponent("Library.sqlite"))
        store = LibraryStore(database: database)
        let sources = registry ?? SourceRegistry(fileURL: configuration.dataDirectory.appendingPathComponent("sources.json"))
        self.registry = sources
        let governance = CacheGovernance(
            dataDirectory: configuration.dataDirectory,
            cacheDirectory: configuration.cacheDirectory,
            database: database,
            downloadsDirectory: configuration.downloadsDirectory
        )
        self.cacheGovernance = governance
        self.streamingCacheBox = LockedValue(configuration.streamingCache)
        let localizer = SourceLocalizer(registry: sources, directory: governance.l3SidecarsDirectory, cacheGovernance: governance)
        self.localizer = localizer; explicitTMDB = tmdb
        var settings = configuration.metadataSettings ?? MetadataSettings()
        settings.onlineMetadata = configuration.onlineMetadata && settings.onlineMetadata
        metadataSettingsBox = LockedValue(settings)
        let pipeline = Self.pipeline(settings, tmdb: tmdb, localizer: localizer)
        metadata = MetadataManager(database: database, pipeline: pipeline, artworkCache: governance.artworkCache)
    }

    // MARK: Cache Governance & Runtime Configuration

    public func updateStreamingCache(_ config: StreamingCacheConfiguration) async {
        streamingCacheBox.value = config
        try? await cacheGovernance.enforceL2Bounds()
    }

    public func currentStreamingCacheConfiguration() async -> StreamingCacheConfiguration {
        await cacheGovernance.streamingCacheConfiguration(basedOn: streamingCacheBox.value)
    }

    public func cacheUsageReport() async -> CacheUsageReport {
        await cacheGovernance.usageReport()
    }

    public func setCacheQuotas(l1MaxBytes: Int64? = nil, l2MaxBytes: Int64? = nil) async {
        await cacheGovernance.setQuotas(l1MaxBytes: l1MaxBytes, l2MaxBytes: l2MaxBytes)
    }

    public func l1ThumbsBudgetBytes() async -> Int64 {
        await cacheGovernance.l1ThumbsBudgetBytes()
    }

    public func recordL1ThumbnailWrite() async {
        await cacheGovernance.recordL1Write()
    }

    public func trimL3Subtitles() async {
        try? await cacheGovernance.enforceL3Bounds()
    }

    @discardableResult
    public func clearCache(_ category: CacheCategory) async throws -> CacheClearResult {
        try await cacheGovernance.clear(category)
    }

    public func enforceCacheBounds() async throws {
        try await cacheGovernance.enforceAllBounds()
    }

    public func attachDownloadManager(_ manager: DownloadManager, smartPolicy: SmartDownloadsPolicy? = nil) async {
        attachedDownloads = manager
        await cacheGovernance.setDownloadsDirectory(manager.directory)
        if let smartPolicy {
            smartDownloads = SmartDownloadsCoordinator(backend: self, downloads: manager, policy: smartPolicy)
        } else if smartDownloads == nil {
            smartDownloads = SmartDownloadsCoordinator(backend: self, downloads: manager)
        }
    }

    public func setPreferOfflinePlayback(_ enabled: Bool) {
        preferOfflinePlaybackBox.value = enabled
    }

    public nonisolated var preferOfflinePlayback: Bool {
        preferOfflinePlaybackBox.value
    }

    // MARK: Disk Protection

    /// Local disks and NAS file shares (SMB/NFS/WebDAV/FTP/SFTP) participate in unified disk protection.
    public nonisolated static func supportsDiskProtection(_ kind: MediaSources.SourceKind) -> Bool {
        switch kind {
        case .local, .smb, .nfs, .webdav, .ftp, .sftp:
            return true
        default:
            return false
        }
    }

    public nonisolated func diskProfile(for config: SourceConfiguration) -> DiskProfile? {
        if config.kind == .local {
            guard let url = config.url else { return nil }
            if FileManager.default.fileExists(atPath: url.path) {
                return diskProfileDetector.detect(url: url)
            }
            if let raw = config.indexing?.detectedDiskProfileRaw, let cached = DiskProfile(rawValue: raw) {
                return cached
            }
            return diskProfileDetector.detect(url: url)
        }
        if Self.supportsDiskProtection(config.kind) {
            return .networkMount
        }
        return nil
    }

    public func diskProfile(for connectionID: UUID) async -> DiskProfile? {
        guard let config = await registry.configuration(id: connectionID) else { return nil }
        return diskProfile(for: config)
    }

    public nonisolated func isDiskProtected(_ config: SourceConfiguration) -> Bool {
        guard Self.supportsDiskProtection(config.kind) else { return false }
        if let explicit = config.indexing?.diskProtection { return explicit }
        return diskProfile(for: config)?.isProtectedByDefault ?? false
    }

    public func isDiskProtected(connectionID: UUID) async -> Bool {
        guard let config = await registry.configuration(id: connectionID) else { return false }
        return isDiskProtected(config)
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
    public func apply(metadataSettings settings: MetadataSettings, additionalProviders: [any MetadataProvider] = []) async {
        metadataSettingsBox.value = settings
        var pipeline = Self.pipeline(settings, tmdb: explicitTMDB, localizer: localizer)
        if settings.onlineMetadata {
            pipeline.providers.insert(contentsOf: additionalProviders, at: max(0, pipeline.providers.count - 1))
        }
        await metadata.setPipeline(pipeline)
    }

    @discardableResult
    public func addSource(_ config: SourceConfiguration, password: String? = nil, token: String? = nil,
                          proxyPassword: String? = nil) async throws -> UUID {
        var normalized = config
        if Self.supportsDiskProtection(normalized.kind), let profile = diskProfile(for: normalized) {
            var indexing = normalized.indexing ?? SourceIndexingOptions(autoScan: false)
            indexing.detectedDiskProfileRaw = profile.rawValue
            if profile.isProtectedByDefault, indexing.diskProtection == nil {
                indexing.diskProtection = true
                if indexing.preCacheDetailsExplicit != true {
                    indexing.preCacheDetails = false
                }
            }
            normalized.indexing = indexing
        }
        try await registry.add(normalized, password: password, token: token, proxyPassword: proxyPassword)
        await check(normalized) // records the local volume identity right away
        await refreshServerNotifications()
        return normalized.id
    }

    public func removeSource(connectionID: UUID) async throws {
        cancelScan(connectionID: connectionID)
        notificationListeners.removeValue(forKey: connectionID)?.cancel()
        if let task = scans[connectionID] { _ = try? await task.value }
        let ids = try await database.reader.read { try Int64.fetchAll($0, sql: "SELECT sourceID FROM backend_source WHERE connectionID = ?", arguments: [connectionID.uuidString]) }
        try await registry.remove(id: connectionID)
        availabilityState[connectionID] = nil; nextProbe[connectionID] = nil; probeBackoff[connectionID] = nil; lastCompletedScanAt[connectionID] = nil; shareMountRejected.remove(connectionID)
        for id in ids { try await store.removeSource(id: id) }
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM server_binding WHERE connectionID = ?", arguments: [connectionID.uuidString])
            try db.execute(sql: "DELETE FROM pending_playback WHERE connectionID = ?", arguments: [connectionID.uuidString])
            try db.execute(sql: "DELETE FROM pending_encoder_cleanup WHERE connectionID = ?", arguments: [connectionID.uuidString])
        }
    }

    public func setSourceProxy(connectionID: UUID, proxy: ProxyConfiguration?, password: String? = nil) async throws {
        guard changingSourceProxies.insert(connectionID).inserted else {
            throw MediaSourceError.invalidConfiguration("此来源的代理正在更新")
        }
        let notification = notificationListeners.removeValue(forKey: connectionID)
        notification?.cancel()
        await notification?.value
        let artworkReads = routedArtworkReads.removeValue(forKey: connectionID) ?? [:]
        for task in artworkReads.values { task.cancel() }
        for task in artworkReads.values { _ = try? await task.value }
        cancelScan(connectionID: connectionID)
        if let scan = scans[connectionID] { _ = try? await scan.value }
        do {
            try await registry.setProxy(for: connectionID, configuration: proxy, password: password)
        } catch {
            changingSourceProxies.remove(connectionID)
            await refreshServerNotifications()
            throw error
        }
        changingSourceProxies.remove(connectionID)
        _ = await refreshAvailability(connectionID: connectionID)
        await refreshServerNotifications()
    }

    public func setIndexing(connectionID: UUID, options: SourceIndexingOptions) async throws {
        guard var config = await registry.configuration(id: connectionID) else { throw BackendError.notFound }
        var preserved = options
        if preserved.detectedDiskProfileRaw == nil {
            preserved.detectedDiskProfileRaw = config.indexing?.detectedDiskProfileRaw ?? diskProfile(for: config)?.rawValue
        }
        config.indexing = preserved
        try await registry.update(config)
        let enabled = config.includedInLibrary
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE source SET isEnabled = ? WHERE id IN (SELECT sourceID FROM backend_source WHERE connectionID = ?)", arguments: [enabled, connectionID.uuidString])
        }
        // Immediately synchronize availability polling schedule when disk protection toggles.
        if isDiskProtected(config) {
            probeBackoff[connectionID] = nil
            nextProbe[connectionID] = .distantFuture
        } else if nextProbe[connectionID] == .distantFuture {
            let isOnline = availabilityState[connectionID]?.isOnline ?? true
            let interval: Double = config.kind == .local ? (isOnline ? 60 : 20) : (isOnline ? 120 : 30)
            nextProbe[connectionID] = Date().addingTimeInterval(interval)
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
        guard !changingSourceProxies.contains(connectionID) else { throw BackendError.cancelled }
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
                let protected = isDiskProtected(config)
                let throttled = protected && (diskProfile(for: config)?.requiresIOThrottling ?? true)
                let scanner = LibraryScanner(
                    database: database,
                    prober: FuseCoreProber(lowImpact: throttled),
                    metadata: metadata,
                    probeConcurrency: throttled ? 1 : 2,
                    diskProfileDetector: diskProfileDetector
                )
                // 仅外接/机械/网络盘强制单并发 + 80ms 间隔；内置 SSD 不施加人为 I/O 限速。
                if throttled { await scanner.setProbeSpacing(.milliseconds(80)) }
                else if config.kind == .local { await scanner.setProbeSpacing(.milliseconds(15)) }
                summary = try await scanner.scanAndWait(
                    sourceID: sourceID,
                    access: SourceScanAdapter(
                        source: source,
                        options: config.indexing ?? SourceIndexingOptions(),
                        isDiskProtected: protected,
                        requiresIOThrottling: throttled
                    ),
                    progress: progress
                )
                // 封面预缓存限流：每次扫描最多 24 个（电影 + 剧集合计），每个之间停 250 毫秒。
                // 护盘开启时跳过中段视频抽帧（仅允许本地 poster.jpg 或网络海报）。
                let skipFrames = protected && config.indexing?.skipFrameExtractionOnProtectedDisk != false
                if config.indexing?.preCacheArtwork != false, config.indexing?.skipRemoteProbe != true,
                   configuration.onlineMetadata, metadataSettings.onlineMetadata,
                   availabilityState[connectionID]?.isOffline != true {
                    var budget = 24
                    for id in summary.newMovieIDs where budget > 0 {
                        try Task.checkCancellation()
                        if await shouldSkipArtworkProbe(for: .movie(id)) { continue }
                        budget -= 1
                        _ = try? await prepareArtwork(for: .movie(id), allowFrameExtraction: skipFrames ? false : nil)
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                    for id in summary.newSeriesIDs where budget > 0 {
                        try Task.checkCancellation()
                        if await shouldSkipArtworkProbe(for: .series(id)) { continue }
                        budget -= 1
                        _ = try? await prepareArtwork(for: .series(id), allowFrameExtraction: skipFrames ? false : nil)
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
            }
            try await finishJob(jobID, state: "finished", message: nil)
            lastCompletedScanAt[connectionID] = Date()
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
        await initializeAvailabilityOnStartup()
        startAvailabilityMonitor()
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
    func scanEnabledSources() async {
        guard activePlayback == 0 else { return }
        let now = Date()
        for config in await registry.configurations {
            if Task.isCancelled { return }
            guard config.indexing?.autoScan == true else { continue }
            if isDiskProtected(config) {
                guard config.indexing?.backgroundScanOnProtectedDisk == true else { continue }
            }
            guard config.includedInLibrary, !(availabilityState[config.id]?.isOffline ?? false) else { continue }
            if let last = await lastScanDate(connectionID: config.id), now.timeIntervalSince(last) < 600 { continue }
            _ = try? await scan(connectionID: config.id)
        }
        try? await flushPlaybackReports()
        try? await flushPendingRatings()
    }

    /// 这个连接最后一次扫描完成的时间（媒体服务器的多个库取最新的一次，含内存中记录的零变更扫描）。
    func lastScanDate(connectionID: UUID) async -> Date? {
        let rows = (try? await database.reader.read { db in
            try Source.fetchAll(db, sql: "SELECT s.* FROM source s JOIN backend_source b ON b.sourceID = s.id WHERE b.connectionID = ?",
                                arguments: [connectionID.uuidString])
        }) ?? []
        let dbMax = rows.compactMap(\.lastScannedAt).max()
        let mem = lastCompletedScanAt[connectionID]
        switch (dbMax, mem) {
        case (let a?, let b?): return max(a, b)
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (nil, nil): return nil
        }
    }

    public func resolve(fileID: Int64) async throws -> PlayableItem {
        try await resolvePlayableFile(fileID: fileID)
    }

    /// Internal artwork-only resolver: blocks `.strm`, remote folded discs, and `skipRemoteProbe`
    /// sources without ever interfering with concurrent playback or external `resolve(fileID:)` calls.
    func resolvePlayableForArtwork(fileID: Int64) async throws -> PlayableItem {
        let info: (url: String, path: String, connectionID: String?)? = try? await database.reader.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT f.url, f.path, b.connectionID
                FROM media_file f
                LEFT JOIN backend_source b ON b.sourceID = f.sourceID
                WHERE f.id = ?
                """, arguments: [fileID]) else { return nil }
            return (url: row["url"], path: row["path"], connectionID: row["connectionID"])
        }
        if let info, await shouldSkipProbe(url: info.url, path: info.path, connectionID: info.connectionID) {
            throw BackendError.imageUnavailable
        }
        return try await resolvePlayableFile(fileID: fileID)
    }

    private func resolvePlayableFile(fileID: Int64) async throws -> PlayableItem {
        guard let file = try await database.reader.read({ try MediaFile.fetchOne($0, key: fileID) }), !file.isMissing,
              let url = URL(string: file.url) else { throw BackendError.notFound }
        if let binding = try await serverBinding(fileID: fileID) {
            let server = try await server(connectionID: binding.connectionID)
            let item = try await server.item(id: binding.itemID)
            if !binding.versionID.isEmpty, !item.versions.contains(where: { $0.id == binding.versionID }) { throw BackendError.notFound }
            return try await server.playable(for: item, version: item.versions.first { $0.id == binding.versionID })
        }
        if url.isFileURL {
            if url.pathExtension.lowercased() == "strm" {
                return try Self.resolveLocalSTRM(url: url, title: file.fileName)
            }
            return PlayableItem(url: url)
        }
        guard url.scheme == "freefuse", let host = url.host, let connection = UUID(uuidString: host) else { throw BackendError.invalidResource }
        let source = try await registry.source(id: connection)
        let isFoldedDisc = SourceScanAdapter.isFoldedDiscPath(url.path) || SourceScanAdapter.isFoldedDiscPath(file.path)
        var playable = try await source.playable(for: SourceEntry(name: file.fileName, isDirectory: isFoldedDisc, path: url.path))
        if isFoldedDisc && !playable.url.isFileURL && playable.reader == nil {
            throw BackendError.unsupported
        }
        if playable.url.pathExtension.lowercased() == "strm" && playable.reader == nil {
            playable = try await Self.resolveSTRMFallback(playable)
        }
        return playable
    }

    private func shouldSkipProbe(url: String, path: String, connectionID: String?) async -> Bool {
        let lowerURL = url.lowercased()
        let lowerPath = path.lowercased()
        let urlExt = URL(string: url)?.pathExtension.lowercased()
        if lowerURL.hasSuffix(".strm") || lowerPath.hasSuffix(".strm") || urlExt == "strm" {
            return true
        }
        let isRemoteDisc = !lowerURL.hasPrefix("file://")
            && (SourceScanAdapter.isFoldedDiscPath(path) || SourceScanAdapter.isFoldedDiscPath(URL(string: url)?.path ?? ""))
        if isRemoteDisc {
            return true
        }
        if let cid = connectionID.flatMap(UUID.init(uuidString:)),
           await registry.configuration(id: cid)?.indexing?.skipRemoteProbe == true {
            return true
        }
        return false
    }

    private func shouldSkipArtworkProbe(for item: MediaItemRef) async -> Bool {
        let rows: [(url: String, path: String, connectionID: String?)] = (try? await database.reader.read { db in
            let sql: String
            let arg: Int64
            switch item {
            case .movie(let id):
                sql = """
                    SELECT f.url, f.path, b.connectionID FROM file_link l
                    JOIN media_file f ON f.id = l.mediaFileID
                    LEFT JOIN backend_source b ON b.sourceID = f.sourceID
                    WHERE l.movieID = ? AND f.isMissing = 0
                    """
                arg = id
            case .series(let id):
                sql = """
                    SELECT f.url, f.path, b.connectionID FROM file_link l
                    JOIN episode e ON e.id = l.episodeID
                    JOIN media_file f ON f.id = l.mediaFileID
                    LEFT JOIN backend_source b ON b.sourceID = f.sourceID
                    WHERE e.seriesID = ? AND f.isMissing = 0
                    """
                arg = id
            case .episode(let id):
                sql = """
                    SELECT f.url, f.path, b.connectionID FROM file_link l
                    JOIN media_file f ON f.id = l.mediaFileID
                    LEFT JOIN backend_source b ON b.sourceID = f.sourceID
                    WHERE l.episodeID = ? AND f.isMissing = 0
                    """
                arg = id
            }
            return try Row.fetchAll(db, sql: sql, arguments: [arg]).map {
                (url: $0["url"], path: $0["path"], connectionID: $0["connectionID"])
            }
        }) ?? []
        guard !rows.isEmpty else { return false }
        for row in rows {
            if await shouldSkipProbe(url: row.url, path: row.path, connectionID: row.connectionID) {
                continue
            }
            return false
        }
        return true
    }

    private static func resolveLocalSTRM(url: URL, title: String?) throws -> PlayableItem {
        let target = try STRMParser.parse(fileURL: url)
        let dir = url.deletingLastPathComponent()
        let entry = SourceEntry(name: url.lastPathComponent, isDirectory: false, path: "/" + url.lastPathComponent)
        let siblings: [SourceEntry] = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []).map { u in
            let isDir = (try? u.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return SourceEntry(name: u.lastPathComponent, isDirectory: isDir, path: "/" + u.lastPathComponent)
        }
        let subs = SourcePath.sidecarSubtitles(for: entry, in: siblings).map { dir.appendingPathComponent($0.name) }
        return PlayableItem(url: target.url, headers: target.headers, externalSubtitles: subs,
                            title: title ?? url.lastPathComponent, allowsCrossOriginRedirects: true)
    }

    private static func resolveSTRMFallback(_ playable: PlayableItem) async throws -> PlayableItem {
        let target: STRMTarget
        if playable.url.isFileURL {
            target = try STRMParser.parse(fileURL: playable.url)
        } else {
            let data = try await ResourceReader.read(playable, limit: STRMParser.maxFileSize)
            target = try STRMParser.parse(data: data)
        }
        return PlayableItem(
            url: target.url,
            headers: target.headers,
            externalSubtitles: playable.externalSubtitles,
            title: playable.title,
            itemID: playable.itemID,
            mediaSourceID: playable.mediaSourceID,
            resumePosition: playable.resumePosition,
            allowsCrossOriginRedirects: true,
            proxyRoute: playable.proxyRoute
        )
    }

    private func releaseDetailProbeWaiter(fileID: Int64, task: Task<ProbeResult, Error>, waiterID: UUID) {
        guard detailProbeTasks[fileID] == task else { return }
        guard var waiters = detailProbeWaiters[fileID], waiters.remove(waiterID) != nil else { return }
        if waiters.isEmpty {
            detailProbeWaiters[fileID] = nil
            detailProbeTasks[fileID] = nil
            task.cancel()
        } else {
            detailProbeWaiters[fileID] = waiters
        }
    }

    private func finishDetailProbeTask(fileID: Int64, task: Task<ProbeResult, Error>) {
        if detailProbeTasks[fileID] == task {
            detailProbeTasks[fileID] = nil
            detailProbeWaiters[fileID] = nil
        }
    }

    @discardableResult
    public func prepareDetails(fileID: Int64) async throws -> ProbeResult {
        try Task.checkCancellation()
        let task: Task<ProbeResult, Error>
        if let existing = detailProbeTasks[fileID], !existing.isCancelled {
            task = existing
        } else {
            let override = detailProbeOverride
            let created = Task<ProbeResult, Error> {
                self.detailProbeExecutionCount += 1
                let result: ProbeResult
                if let override {
                    result = try await override(fileID)
                } else {
                    let connID = try? await self.connectionID(forFileID: fileID)
                    let throttled: Bool
                    if let connID, let cfg = await self.registry.configuration(id: connID) {
                        throttled = self.isDiskProtected(cfg) && (self.diskProfile(for: cfg)?.requiresIOThrottling ?? true)
                    } else {
                        throttled = false
                    }
                    let playable = try await self.resolvePlayableFile(fileID: fileID)
                    try Task.checkCancellation()
                    result = try await FuseCoreProber(lowImpact: throttled).probe(playable)
                }
                try await self.persistProbeResult(result, fileID: fileID)
                return result
            }
            detailProbeTasks[fileID] = created
            task = created
            Task { [weak self] in
                _ = try? await created.value
                await self?.finishDetailProbeTask(fileID: fileID, task: created)
            }
        }
        let waiterID = UUID()
        detailProbeWaiters[fileID, default: []].insert(waiterID)
        return try await withTaskCancellationHandler {
            defer { releaseDetailProbeWaiter(fileID: fileID, task: task, waiterID: waiterID) }
            return try await task.value
        } onCancel: {
            Task { await self.releaseDetailProbeWaiter(fileID: fileID, task: task, waiterID: waiterID) }
        }
    }

    /// Lazily probes and persists technical details only when `probeState` is not `"ready"`,
    /// the owning source is online, and probing is allowed.
    @discardableResult
    public func ensureTechnicalDetails(fileID: Int64) async throws -> ProbeResult? {
        let fetched: (file: MediaFile, isOnline: Bool)? = try await database.reader.read { db in
            guard let file = try MediaFile.fetchOne(db, key: fileID) else { return nil }
            let online = try Bool.fetchOne(db, sql: "SELECT isOnline FROM source WHERE id = ?", arguments: [file.sourceID]) ?? true
            return (file, online)
        }
        guard let fetched, !fetched.file.isMissing else { throw BackendError.notFound }
        let file = fetched.file
        if file.probeState == "ready" {
            return ProbeResult(
                duration: file.duration, width: file.width, height: file.height,
                videoCodec: file.videoCodec, audioCodec: file.audioCodec, audioChannels: file.audioChannels,
                container: file.container, bitRate: file.bitRate, hdrType: file.hdrType ?? .sdr
            )
        }
        let connID = try? await connectionID(forFileID: fileID)
        if !fetched.isOnline || (connID.flatMap { availabilityState[$0]?.isOffline } == true) {
            return nil
        }
        if await shouldSkipProbe(url: file.url, path: file.path, connectionID: connID?.uuidString) {
            return nil
        }
        return try await prepareDetails(fileID: fileID)
    }

    func backfillTechnicalDetails(fileID: Int64, info: MediaInfo) async {
        let video = info.videoStreams.first(where: { !$0.isAttachedPic }) ?? info.videoStreams.first
        let audio = info.audioStreams.first
        let hdr: HDRType = video?.color.dolbyVision != nil
            ? .dolbyVision
            : (video?.color.transfer == .pq ? .hdr10 : (video?.color.transfer == .hlg ? .hlg : .sdr))
        let result = ProbeResult(
            duration: info.duration,
            width: video?.width,
            height: video?.height,
            videoCodec: video?.codec,
            audioCodec: audio?.codec,
            audioChannels: audio?.channels,
            container: info.formatName,
            bitRate: info.bitRate,
            colorTransfer: video?.color.transfer.rawValue,
            hdrType: hdr
        )
        try? await persistProbeResult(result, fileID: fileID, onlyIfNotReady: true)
    }

    private func persistProbeResult(_ result: ProbeResult, fileID: Int64, onlyIfNotReady: Bool = false) async throws {
        try await database.writer.write { db in
            guard var file = try MediaFile.fetchOne(db, key: fileID) else { throw BackendError.notFound }
            if onlyIfNotReady, file.probeState == "ready" { return }
            file.duration = result.duration; file.width = result.width; file.height = result.height
            file.videoCodec = result.videoCodec; file.audioCodec = result.audioCodec; file.audioChannels = result.audioChannels
            file.container = result.container; file.bitRate = result.bitRate; file.hdrType = result.hdrType
            file.probeState = "ready"; file.probedAt = Date(); try file.update(db)
        }
    }

    /// `startOverride` replaces the stored resume point (0 = play from the beginning).
    /// `fileID` picks a version explicitly (any source); nil picks the best playable copy, preferring `prefer` sources.
    public func playback(for item: MediaItemRef, fileID: Int64? = nil, prefer: Set<Int64>? = nil,
                         options: ServerPlaybackOptions? = nil, startOverride: Double? = nil,
                         profileID owner: Int64? = nil, preferOfflineCopy: Bool? = nil) async throws -> BackendPlaybackSession {
        let profileID: Int64
        if let owner { profileID = owner } else { profileID = try await store.activeProfileID() }
        let wantsOfflineFirst = preferOfflineCopy ?? preferOfflinePlaybackBox.value
        let libRef: DownloadOrigin.LibraryRef? = switch item {
        case .movie(let id): .movie(id)
        case .episode(let id): .episode(id)
        case .series: nil
        }

        if wantsOfflineFirst, let localSession = try await offlinePlaybackSession(
            item: item, libRef: libRef, fileID: fileID, startOverride: startOverride, profileID: profileID
        ) {
            return localSession
        }

        let version: MediaVersion
        let session: BackendPlaybackSession
        do {
            version = try await playableVersion(of: item, fileID: fileID, prefer: prefer)
            guard let id = version.file.id else { throw BackendError.notFound }
            if let binding = try await serverBinding(fileID: id) {
                let server = try await server(connectionID: binding.connectionID)
                let remote = try await server.item(id: binding.itemID)
                let selected = remote.versions.first { $0.id == binding.versionID }
                if !binding.versionID.isEmpty && selected == nil { throw BackendError.notFound }
                var policy = options ?? ServerPlaybackOptions()
                if let startOverride { policy.startTime = max(0, startOverride) }
                else if policy.startTime == 0, let state = try await store.playbackState(for: item, profileID: profileID), !state.isWatched { policy.startTime = state.position }
                let negotiated = try await server.negotiatePlayback(for: remote, version: selected, options: policy)
                session = BackendPlaybackSession(backend: self, item: item, fileID: id, playable: negotiated.playable,
                    profileID: profileID, directBinding: binding, negotiated: negotiated,
                    serverContext: .init(server: server, item: remote, version: selected, options: policy))
            } else {
                let isSTRM = version.file.url.lowercased().hasSuffix(".strm") || version.file.path.lowercased().hasSuffix(".strm")
                let connID = try? await connectionID(forFileID: id)
                let connSkipProbe = if let connID { await registry.configuration(id: connID)?.indexing?.skipRemoteProbe == true } else { false }
                let isProtectedLocal = if let connID { await isDiskProtected(connectionID: connID) } else { false }
                let isRemoteFoldedDisc = !version.file.url.hasPrefix("file://")
                    && (SourceScanAdapter.isFoldedDiscPath(version.file.path) || SourceScanAdapter.isFoldedDiscPath(URL(string: version.file.url)?.path ?? ""))
                if !isSTRM && !connSkipProbe && !isProtectedLocal && !isRemoteFoldedDisc && version.file.probeState != "ready" {
                    _ = try await prepareDetails(fileID: id)
                }
                var playable = try await resolvePlayableFile(fileID: id)
                if let startOverride { playable.resumePosition = max(0, startOverride) }
                else if let state = try await store.playbackState(for: item, profileID: profileID) { playable.resumePosition = state.isWatched ? 0 : state.position }
                session = BackendPlaybackSession(backend: self, item: item, fileID: id, playable: playable, profileID: profileID)
            }
        } catch {
            switch error {
            case is CancellationError, BackendError.cancelled, BackendError.notFound:
                throw error
            default:
                break
            }
            if let localSession = try await offlinePlaybackSession(
                item: item, libRef: libRef, fileID: fileID, startOverride: startOverride, profileID: profileID
            ) {
                return localSession
            }
            throw error
        }
        return session
    }

    private func offlinePlaybackSession(item: MediaItemRef, libRef: DownloadOrigin.LibraryRef?,
                                        fileID: Int64?, startOverride: Double?, profileID: Int64) async throws -> BackendPlaybackSession? {
        guard let downloads = attachedDownloads else { return nil }
        let downloaded: DownloadItem?
        if let fileID {
            // When an explicit version `fileID` was chosen, never fall back to a different version's offline file.
            downloaded = await downloads.offlineItem(forFileID: fileID)
        } else if let libRef {
            downloaded = await downloads.offlineItem(for: libRef)
        } else {
            downloaded = nil
        }
        guard let downloaded, let localURL = downloaded.localURL,
              FileManager.default.fileExists(atPath: localURL.path) else { return nil }

        // Only bind to an explicit version or the download's own sourceFileID; never borrow primaryFileID when sourceFileID == nil.
        let resolvedFileID = fileID ?? downloaded.sourceFileID
        let binding = await resolveBinding(for: downloaded, fileID: resolvedFileID)
        var playable = PlayableItem(url: localURL, externalSubtitles: downloaded.downloadedSubtitles, title: downloaded.fileName)
        if let startOverride {
            playable.resumePosition = max(0, startOverride)
        } else if let state = try await store.playbackState(for: item, profileID: profileID) {
            playable.resumePosition = state.isWatched ? 0 : state.position
        }
        return BackendPlaybackSession(backend: self, item: item, fileID: resolvedFileID, playable: playable,
                                      profileID: profileID, directBinding: binding)
    }

    func offlinePlayableFallback(
        item: MediaItemRef?,
        fileID: Int64?,
        directBinding: ServerBinding?,
        sourceLocation: (connectionID: UUID, path: String)?,
        currentPlayable: PlayableItem
    ) async -> PlayableItem? {
        guard let downloads = attachedDownloads else { return nil }
        let downloaded: DownloadItem?
        if let fileID {
            downloaded = await downloads.offlineItem(forFileID: fileID)
        } else if let directBinding {
            downloaded = await downloads.offlineItem(
                serverItemID: directBinding.itemID,
                versionID: directBinding.versionID.isEmpty ? nil : directBinding.versionID,
                connectionID: directBinding.connectionID
            )
        } else if let sourceLocation {
            downloaded = await downloads.offlineItem(connectionID: sourceLocation.connectionID, path: sourceLocation.path)
        } else if let item {
            let libRef: DownloadOrigin.LibraryRef? = switch item {
            case .movie(let id): .movie(id)
            case .episode(let id): .episode(id)
            case .series: nil
            }
            if let libRef {
                downloaded = await downloads.offlineItem(for: libRef)
            } else {
                downloaded = nil
            }
        } else {
            downloaded = nil
        }
        guard let downloaded, let localURL = downloaded.localURL,
              currentPlayable.url.standardizedFileURL != localURL.standardizedFileURL,
              FileManager.default.fileExists(atPath: localURL.path) else { return nil }
        return PlayableItem(
            url: localURL,
            externalSubtitles: downloaded.downloadedSubtitles,
            title: downloaded.fileName,
            resumePosition: currentPlayable.resumePosition
        )
    }

    private func resolveBinding(for downloaded: DownloadItem, fileID: Int64?) async -> ServerBinding? {
        if let fileID, let binding = try? await serverBinding(fileID: fileID) {
            return binding
        }
        guard let key = downloaded.serverItemKey else { return nil }
        let parts = key.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3, let connID = UUID(uuidString: String(parts[0])) else { return nil }
        return ServerBinding(connectionID: connID, itemID: String(parts[1]), versionID: String(parts[2]))
    }

    private static func mediaItemRef(from libRef: DownloadOrigin.LibraryRef?) -> MediaItemRef? {
        switch libRef {
        case .movie(let id): return .movie(id)
        case .episode(let id): return .episode(id)
        case nil: return nil
        }
    }

    /// Chooses the copy to play. A chosen version on an offline source is re-checked once (the disk may be back)
    /// and otherwise reported as `sourceOffline` — never silently swapped for another source.
    public func playableVersion(of item: MediaItemRef, fileID: Int64? = nil, prefer: Set<Int64>? = nil) async throws -> MediaVersion {
        let priority = await orderedSourceIDs()
        var versions = try await store.versions(of: item, prefer: prefer, sourcePriority: priority)
        let present = versions.filter { !$0.file.isMissing && $0.isSourceEnabled }
        if let fileID {
            guard var chosen = present.first(where: { $0.file.id == fileID }) else { throw BackendError.notFound }
            if !chosen.isOnline {
                await reportFailure(fileID: fileID)
                versions = try await store.versions(of: item, prefer: prefer, sourcePriority: priority)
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
        versions = try await store.versions(of: item, prefer: prefer, sourcePriority: priority)
        if let best = versions.first(where: \.isPlayable) { return best }
        throw BackendError.sourceOffline(first.sourceName)
    }

    /// Plays a completed offline `DownloadItem` while preserving library progress, watched state, and server binding.
    public func playback(downloadedItem item: DownloadItem, startOverride: Double? = nil,
                         profileID owner: Int64? = nil) async throws -> BackendPlaybackSession {
        guard let localURL = item.localURL,
              FileManager.default.fileExists(atPath: localURL.path) else {
            throw BackendError.notFound
        }
        let profileID: Int64
        if let owner { profileID = owner } else { profileID = try await store.activeProfileID() }
        let mediaRef = Self.mediaItemRef(from: item.libraryRef)
        let binding = await resolveBinding(for: item, fileID: item.sourceFileID)
        var playable = PlayableItem(url: localURL, externalSubtitles: item.downloadedSubtitles, title: item.fileName)
        if let startOverride {
            playable.resumePosition = max(0, startOverride)
        } else if let mediaRef, let state = try await store.playbackState(for: mediaRef, profileID: profileID) {
            playable.resumePosition = state.isWatched ? 0 : state.position
        }
        return BackendPlaybackSession(backend: self, item: mediaRef, fileID: item.sourceFileID,
                                      playable: playable, profileID: profileID, directBinding: binding)
    }

    /// Plays a file from a source browser, automatically using a matching offline copy when preferred or offline.
    public func playback(connectionID: UUID, entry: SourceEntry, startTime: Double = 0,
                         preferOfflineCopy: Bool? = nil) async throws -> BackendPlaybackSession {
        let wantsOfflineFirst = preferOfflineCopy ?? preferOfflinePlaybackBox.value
        let normalizedPath = SourcePath.normalize(entry.path)
        let offline = await attachedDownloads?.offlineItem(connectionID: connectionID, path: normalizedPath)
        if wantsOfflineFirst, let offline,
           let localURL = offline.localURL,
           FileManager.default.fileExists(atPath: localURL.path) {
            return try await playback(downloadedItem: offline, startOverride: startTime > 0 ? startTime : nil)
        }

        do {
            let source = try await registry.source(id: connectionID)
            var playable = try await source.playable(for: entry)
            let isFoldedDisc = SourceScanAdapter.isFoldedDiscPath(entry.path) || SourceScanAdapter.isFoldedDiscPath(entry.name)
            if isFoldedDisc && !playable.url.isFileURL && playable.reader == nil {
                throw BackendError.unsupported
            }
            if playable.url.pathExtension.lowercased() == "strm" && playable.reader == nil {
                playable = try await Self.resolveSTRMFallback(playable)
            }
            if playable.externalSubtitles.isEmpty, let siblings = try? await source.list(path: SourcePath.parent(entry.path)) {
                let subs = SourcePath.sidecarSubtitles(for: entry, in: siblings)
                for sub in subs { if let p = try? await source.playable(for: sub), let url = try? await subtitleURL(for: p, name: sub.name) { playable.externalSubtitles.append(url) } }
            }
            playable.resumePosition = startTime
            return BackendPlaybackSession(
                backend: self,
                item: nil,
                fileID: nil,
                playable: playable,
                sourceLocation: (connectionID: connectionID, path: normalizedPath)
            )
        } catch {
            if let offline, let localURL = offline.localURL,
               FileManager.default.fileExists(atPath: localURL.path) {
                return try await playback(downloadedItem: offline, startOverride: startTime > 0 ? startTime : nil)
            }
            throw error
        }
    }

    /// Plays an arbitrary local file or http(s) URL (Infuse "via Direct URL" / Open File).
    public func playback(url: URL, headers: [String: String] = [:], startTime: Double = 0,
                         subtitle: URL? = nil) -> BackendPlaybackSession {
        var playable = PlayableItem(url: url, headers: headers)
        if url.isFileURL, url.pathExtension.lowercased() == "strm",
           let resolved = try? Self.resolveLocalSTRM(url: url, title: url.lastPathComponent) {
            playable = resolved
            if !headers.isEmpty {
                playable.headers.merge(headers) { existing, _ in existing }
            }
        }
        if let subtitle { playable.externalSubtitles.insert(subtitle, at: 0) }
        playable.resumePosition = startTime
        return BackendPlaybackSession(backend: self, item: nil, fileID: nil, playable: playable)
    }

    public func playback(resource: PlayableItem, startTime: Double = 0) -> BackendPlaybackSession {
        var resource = resource
        resource.resumePosition = startTime
        return BackendPlaybackSession(backend: self, item: nil, fileID: nil, playable: resource)
    }

    /// Creates a `DownloadManager` wired to this backend via a weak reference to avoid strong retain cycles.
    public nonisolated func makeDownloadManager(
        directory: URL? = nil,
        maxConcurrent: Int = 2,
        speedLimitBytesPerSecond: Int64? = nil,
        configuration sessionConfiguration: URLSessionConfiguration = .default,
        keychain: KeychainStore? = nil
    ) -> DownloadManager {
        let dir = directory ?? self.configuration.downloadsDirectory ?? DownloadManager.defaultDirectory
        return DownloadManager(
            directory: dir,
            maxConcurrent: maxConcurrent,
            speedLimitBytesPerSecond: speedLimitBytesPerSecond,
            configuration: sessionConfiguration,
            keychain: keychain,
            resolveOrigin: { [weak self] origin in
                guard let self else { throw BackendError.cancelled }
                return try await self.resolveDownloadOrigin(origin)
            }
        )
    }

    /// Sidecar subtitles must be openable by URL; reader-only protocols (FTP, SFTP, ...) are cached inside L3 governance.
    func subtitleURL(for item: PlayableItem, name: String) async throws -> URL {
        guard item.reader != nil else { return item.url }
        let dir = cacheGovernance.l3SubtitlesDirectory.appendingPathComponent("reader-sidecars", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        let key = SHA256.hash(data: Data("\(item.url.absoluteString)|\(name)".utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let file = ext.isEmpty
            ? dir.appendingPathComponent(key)
            : dir.appendingPathComponent(key).appendingPathExtension(ext)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
           let size = attrs[.size] as? Int64, size > 0 {
            cacheGovernance.touchFile(at: file)
            return file
        }
        let data = try await ResourceReader.read(item, limit: 16 << 20)
        try data.write(to: file, options: .atomic)
        try? await cacheGovernance.enforceL3Bounds()
        return file
    }

    func playbackStarted() { activePlayback += 1 }
    func playbackFinished() { activePlayback = max(0, activePlayback - 1) }
}
