import CryptoKit
import Foundation

fileprivate struct OwnedSubtitleRecord: Sendable, Hashable, Codable {
    let url: URL
    let size: Int64
    let modifiedAt: Date?
}

public struct DownloadItem: Sendable, Identifiable, Hashable, Codable {
    public enum State: Sendable, Hashable, Codable {
        case queued, downloading, paused, completed
        case failed(String)

        public var isFinished: Bool {
            switch self {
            case .completed, .failed: true
            default: false
            }
        }
    }

    public var id: UUID
    public var url: URL
    public var fileName: String
    public var state: State
    public var bytesReceived: Int64
    public var totalBytes: Int64?
    /// Final location once completed.
    public var localURL: URL?
    public var dateAdded: Date
    /// True when resume data is on disk (pause / interrupted).
    public var canResume: Bool
    public var subtitleWarning: String? = nil
    /// Smoothed moving average transfer speed (bytes/sec) while downloading.
    public var bytesPerSecond: Double? = nil
    /// Estimated remaining seconds while downloading.
    public var etaSeconds: Double? = nil
    /// Library entry reference (movie / episode) for offline copy lookup.
    public var libraryRef: DownloadOrigin.LibraryRef? = nil
    /// MediaFile ID in LibraryDatabase when initiated from a library item.
    public var sourceFileID: Int64? = nil
    public var connectionID: UUID? = nil
    public var sourcePathHash: String? = nil
    public var serverItemKey: String? = nil
    fileprivate var subtitleFiles: [URL]? = nil
    fileprivate var ownedSubtitleFiles: [URL]? = nil
    fileprivate var ownedSubtitleRecords: [OwnedSubtitleRecord]? = nil
    public var downloadedSubtitles: [URL] { subtitleFiles ?? [] }
    fileprivate var expectedSHA256: String? = nil
    /// Nil marks restore records written before the transport policy was recorded.
    fileprivate var requiresSourceResolution: Bool? = nil
    fileprivate var requiresProxy: Bool? = nil
    fileprivate var remoteSize: Int64? = nil
    fileprivate var remoteModified: Date? = nil
    fileprivate var remoteIdentity: String? = nil
    fileprivate var lastCanonicalURLHash: String? = nil

    fileprivate mutating func setSubtitles(_ files: [URL], ownedRecords: [OwnedSubtitleRecord]) {
        subtitleFiles = files
        ownedSubtitleRecords = ownedRecords
        ownedSubtitleFiles = ownedRecords.map(\.url)
    }

    fileprivate var resolvedOwnedSubtitleRecords: [OwnedSubtitleRecord] {
        if let ownedSubtitleRecords {
            return ownedSubtitleRecords
        }
        return (ownedSubtitleFiles ?? []).map { OwnedSubtitleRecord(url: $0, size: -1, modifiedAt: nil) }
    }


    public var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return Double(bytesReceived) / Double(totalBytes)
    }
}

public struct DownloadOrigin: Sendable, Hashable, Codable {
    public enum LibraryRef: Sendable, Hashable, Codable {
        case movie(Int64)
        case episode(Int64)
    }

    public struct ServerVersion: Sendable, Hashable, Codable {
        public let itemID: String
        public let versionID: String
    }

    public let connectionID: UUID
    public let entry: SourceEntry
    public let serverVersion: ServerVersion?
    public var libraryRef: LibraryRef?

    public init(connectionID: UUID, entry: SourceEntry, libraryRef: LibraryRef? = nil) {
        self.connectionID = connectionID
        self.entry = entry
        self.serverVersion = nil
        self.libraryRef = libraryRef
    }

    public init(connectionID: UUID, entry: SourceEntry, serverItemID: String, serverVersionID: String,
                libraryRef: LibraryRef? = nil) {
        self.connectionID = connectionID
        self.entry = entry
        self.serverVersion = ServerVersion(itemID: serverItemID, versionID: serverVersionID)
        self.libraryRef = libraryRef
    }
}

/// Thread-safe URL box so `DownloadManager.directory` remains readable synchronously while switching directories.
final class LockedURLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL
    init(_ url: URL) { stored = url }
    var value: URL {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// Thread-safe token bucket rate limiter shared between `ReaderCopyJob` and `URLSessionDownloadTask`.
final class DownloadBandwidthLimiter: @unchecked Sendable {
    private let lock = NSLock()
    private var limitBytesPerSecond: Int64?
    private var tokens: Double = 0
    private var lastRefill: ContinuousClock.Instant = .now

    var bytesPerSecond: Int64? {
        lock.withLock { limitBytesPerSecond }
    }

    func setLimit(_ bytesPerSecond: Int64?) {
        lock.withLock {
            if let bytesPerSecond, bytesPerSecond > 0 {
                limitBytesPerSecond = bytesPerSecond
                tokens = min(Double(bytesPerSecond), max(0, tokens))
                lastRefill = .now
            } else {
                limitBytesPerSecond = nil
                tokens = 0
            }
        }
    }

    func recommendedChunkSize(default defaultSize: Int = 1 << 20) -> Int {
        guard let limit = lock.withLock({ limitBytesPerSecond }) else { return defaultSize }
        // Use ~250ms chunks (min 16 KiB, max 1 MiB) so progress and throttling remain smooth.
        return min(defaultSize, max(16 << 10, Int(limit / 4)))
    }

    func consumeAndDelay(bytes: Int) -> TimeInterval {
        guard bytes > 0 else { return 0 }
        return lock.withLock {
            guard let limit = limitBytesPerSecond, limit > 0 else { return 0 }
            let now = ContinuousClock.now
            let elapsedDuration = now - lastRefill
            let elapsed = Double(elapsedDuration.components.seconds) + Double(elapsedDuration.components.attoseconds) / 1e18
            lastRefill = now
            let rate = Double(limit)
            let burst = max(65_536.0, rate)
            tokens = min(burst, tokens + max(0, elapsed) * rate)
            tokens -= Double(bytes)
            guard tokens < 0 else { return 0 }
            return min(2.0, -tokens / rate)
        }
    }

    func throttleBlocking(bytes: Int, isCancelled: () -> Bool) {
        var remaining = consumeAndDelay(bytes: bytes)
        while remaining > 0.005, !isCancelled() {
            let slice = min(0.05, remaining)
            Thread.sleep(forTimeInterval: slice)
            remaining -= slice
        }
    }
}

/// Queued URLSession downloads into `~/Movies/FreeFuse`, with pause/resume (resume data persisted to disk,
/// so interrupted downloads survive an app relaunch).
///
/// Secret headers (Authorization, tokens) are kept in memory only. After a relaunch, items come back
/// paused; resuming them uses the resume data (which embeds the original request), or – if that is gone –
/// call `resume(id:headers:)` with fresh headers.
public actor DownloadManager {
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("FreeFuse", isDirectory: true)
    }

    private let directoryBox: LockedURLBox
    public nonisolated var directory: URL { directoryBox.value }
    public private(set) var maxConcurrent: Int
    public private(set) var speedLimitBytesPerSecond: Int64?
    private let bandwidthLimiter = DownloadBandwidthLimiter()
    private var stateDirectory: URL { directory.appendingPathComponent(".freefuse-downloads", isDirectory: true) }
    private var queueFile: URL { stateDirectory.appendingPathComponent("queue.json") }
    private var rootsFile: URL { stateDirectory.appendingPathComponent("roots.json") }
    private var historicalDirectories: [URL] = []
    private var isSwitchingDirectory = false

    private var allManagedRoots: [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for root in [directory] + historicalDirectories {
            let std = root.standardizedFileURL
            if seen.insert(std.path).inserted { result.append(std) }
        }
        return result
    }

    private var order: [UUID] = []
    private var itemsByID: [UUID: DownloadItem] = [:]
    private var headersByID: [UUID: [String: String]] = [:]
    private var tasks: [UUID: URLSessionDownloadTask] = [:]
    private var throttledResumeTasks: [UUID: Task<Void, Never>] = [:]
    // Authenticated / signed cloud URLs and URLSession resume blobs embed credentials.
    // Keep private links in memory and persist resume data only in the Keychain.
    private var privateURLs = Set<UUID>()
    private var privateResume: [UUID: Data] = [:]
    private var sidecarsByID: [UUID: PlayableItem] = [:]
    private var proxyRoutesByID: [UUID: SourceProxyRoute] = [:]
    private var downloadConnectionsByID: [UUID: UUID] = [:]
    private var proxySessionsByID: [UUID: URLSession] = [:]
    private var subtitleJobs: [UUID: Task<Void, Never>] = [:]
    private var validationJobs: [UUID: Task<Void, Never>] = [:]
    private var pendingValidationStagedFiles: [UUID: URL] = [:]
    private var pausing = Set<UUID>()
    private let keychain: KeychainStore?
    private let resolveOrigin: (@Sendable (DownloadOrigin) async throws -> PlayableItem)?
    private var refreshers: [UUID: LinkRefresher] = [:]
    private var preparing: [UUID: Task<Void, Never>] = [:]
    private var prepared = Set<UUID>()
    private var refreshRetries: [UUID: Int] = [:]
    private var usedResumeData = Set<UUID>()
    private var crossOrigin = Set<UUID>()
    /// Reader-backed items (FTP, cloud drives…): copied by a background loop into `<id>.part`, resumable
    /// from the part length while the app runs. The provider is in memory only (holds credentials).
    private var readersByID: [UUID: ReaderProvider] = [:]
    private var readerJobs: [UUID: ReaderCopyJob] = [:]
    private var waiters: [UUID: [CheckedContinuation<DownloadItem, Never>]] = [:]
    private var observers: [UUID: AsyncStream<DownloadItem>.Continuation] = [:]
    private let delegate: DownloadDelegate
    private let session: URLSession

    private struct SpeedSample {
        var lastTime: ContinuousClock.Instant
        var lastBytes: Int64
        var emaBps: Double
    }
    private var speedTrackers: [UUID: SpeedSample] = [:]

    public init(directory: URL = DownloadManager.defaultDirectory, maxConcurrent: Int = 2,
                speedLimitBytesPerSecond: Int64? = nil,
                configuration: URLSessionConfiguration = .default,
                keychain: KeychainStore? = nil,
                resolveOrigin: (@Sendable (DownloadOrigin) async throws -> PlayableItem)? = nil) {
        let stdDirectory = directory.standardizedFileURL
        self.directoryBox = LockedURLBox(stdDirectory)
        self.maxConcurrent = min(4, max(1, maxConcurrent))
        if let speedLimitBytesPerSecond, speedLimitBytesPerSecond > 0 {
            self.speedLimitBytesPerSecond = speedLimitBytesPerSecond
            self.bandwidthLimiter.setLimit(speedLimitBytesPerSecond)
        }
        self.keychain = keychain; self.resolveOrigin = resolveOrigin
        let initialStateDir = stdDirectory.appendingPathComponent(".freefuse-downloads", isDirectory: true)
        let stagingBox = LockedURLBox(initialStateDir)
        let delegate = DownloadDelegate(stagingBox: stagingBox)
        self.delegate = delegate
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        let cfg = (configuration.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        self.session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: q)
        if !Self.isSymbolicLink(stdDirectory) && !Self.isSymbolicLink(initialStateDir) {
            try? FileManager.default.createDirectory(at: initialStateDir, withIntermediateDirectories: true)
        }
        let loadedRoots = Self.loadRoots(
            from: initialStateDir.appendingPathComponent("roots.json"),
            keychain: keychain
        ).filter {
            $0.standardizedFileURL != stdDirectory
                && !Self.isSymbolicLink($0)
                && !Self.isForbiddenManagedRoot($0)
        }
        self.historicalDirectories = loadedRoots
        let managedRoots = [stdDirectory] + loadedRoots

        let restored = Self.restore(from: initialStateDir.appendingPathComponent("queue.json"))
        var needsPersist = false
        var sanitizedList: [DownloadItem] = []
        for var item in restored {
            if !item.state.isFinished { item.state = .paused }
            item.bytesPerSecond = nil
            item.etaSeconds = nil
            let cleanName = Self.sanitize(item.fileName)
            let safeName = cleanName.isEmpty ? item.id.uuidString : cleanName
            if item.fileName != safeName {
                item.fileName = safeName
                needsPersist = true
            }
            if let local = item.localURL, !Self.isRegularFileInsideAnyRoot(local, roots: managedRoots) {
                item.localURL = nil
                if item.state == .completed { item.state = .failed("下载文件路径无效") }
                needsPersist = true
            }
            let safeSubs = item.downloadedSubtitles.filter { Self.isRegularFileInsideAnyRoot($0, roots: managedRoots) }
            let safeOwnedRecords = item.resolvedOwnedSubtitleRecords.filter {
                Self.isRegularFileInsideAnyRoot($0.url, roots: managedRoots)
            }
            if safeSubs.count != item.downloadedSubtitles.count
                || safeOwnedRecords.count != item.resolvedOwnedSubtitleRecords.count {
                item.setSubtitles(safeSubs, ownedRecords: safeOwnedRecords)
                needsPersist = true
            }
            if item.url.scheme == "freefuse-download" { privateURLs.insert(item.id) }
            itemsByID[item.id] = item
            order.append(item.id)
            var persistedItem = item
            if persistedItem.url.scheme == "freefuse-download" {
                persistedItem.url = URL(string: "freefuse-download://\(item.id.uuidString)")!
            }
            sanitizedList.append(persistedItem)
        }
        Self.sweepOrphanStateFiles(in: initialStateDir, knownItems: itemsByID)
        if needsPersist, !Self.isSymbolicLink(initialStateDir),
           let data = try? JSONEncoder().encode(sanitizedList) {
            try? data.write(to: initialStateDir.appendingPathComponent("queue.json"), options: .atomic)
        }
        delegate.manager = self
    }

    deinit {
        for task in throttledResumeTasks.values { task.cancel() }
        for session in proxySessionsByID.values { session.invalidateAndCancel() }
        session.invalidateAndCancel()
    }

    // MARK: Public API

    public var items: [DownloadItem] { order.compactMap { itemsByID[$0] } }
    public func item(id: UUID) -> DownloadItem? { itemsByID[id] }

    public var totalBytesPerSecond: Double {
        items.reduce(0) { sum, item in
            guard item.state == .downloading else { return sum }
            return sum + (item.bytesPerSecond ?? 0)
        }
    }

    public var totalCompletedBytes: Int64 {
        items.reduce(0) { sum, item in
            guard item.state == .completed, let url = item.localURL else { return sum }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? item.bytesReceived
            return sum + max(0, size)
        }
    }

    /// Updates maximum concurrent downloads at runtime (`1...4`).
    public func setMaxConcurrent(_ value: Int) {
        maxConcurrent = min(4, max(1, value))
        pump()
    }

    /// Updates bandwidth limit at runtime (`nil` or `<= 0` disables rate limiting).
    public func setSpeedLimitBytesPerSecond(_ bytesPerSecond: Int64?) {
        if let bytesPerSecond, bytesPerSecond > 0 {
            self.speedLimitBytesPerSecond = bytesPerSecond
            bandwidthLimiter.setLimit(bytesPerSecond)
        } else {
            self.speedLimitBytesPerSecond = nil
            bandwidthLimiter.setLimit(nil)
            for (id, task) in throttledResumeTasks {
                task.cancel()
                throttledResumeTasks[id] = nil
                tasks[id]?.resume()
            }
        }
    }

    /// Switches the active download directory transactionally, optionally moving completed files and owned sidecars.
    public func setDirectory(_ newDirectory: URL, moveCompletedFiles: Bool = false) async throws {
        guard !isSwitchingDirectory else {
            throw MediaSourceError.invalidConfiguration("正在切换下载目录")
        }
        let target = newDirectory.standardizedFileURL
        let current = directory.standardizedFileURL
        guard target != current else { return }
        guard !Self.isSymbolicLink(target) else {
            throw MediaSourceError.invalidConfiguration("下载目录不能为符号链接")
        }
        guard !Self.isForbiddenManagedRoot(target) else {
            throw MediaSourceError.invalidConfiguration("不能使用根目录、用户主目录或系统目录作为下载目录")
        }

        isSwitchingDirectory = true
        defer { isSwitchingDirectory = false }

        var toResume: [UUID] = []
        for id in order {
            if let it = itemsByID[id],
               it.state == .downloading || it.state == .queued || validationJobs[id] != nil {
                toResume.append(id)
            }
        }
        await pauseAll()

        // Drain any remaining asynchronous tasks, removing from maps BEFORE cancelling
        // so late callbacks cannot delete staged files or mark cancelled items failed.
        let pendingValidation = validationJobs
        validationJobs.removeAll()
        for (id, job) in pendingValidation {
            job.cancel()
            if !toResume.contains(id) { toResume.append(id) }
            if var it = itemsByID[id], !it.state.isFinished {
                it.state = .paused
                itemsByID[id] = it
            }
        }
        let pendingPreparing = preparing
        preparing.removeAll()
        for (_, task) in pendingPreparing { task.cancel() }
        let pendingSubtitles = subtitleJobs
        subtitleJobs.removeAll()
        for (_, task) in pendingSubtitles { task.cancel() }
        for (_, task) in pendingPreparing { await task.value }
        for (_, task) in pendingSubtitles { await task.value }
        for (_, job) in pendingValidation { await job.value }

        let fm = FileManager.default
        let newStateDir = target.appendingPathComponent(".freefuse-downloads", isDirectory: true)
        guard !Self.isSymbolicLink(newStateDir) else {
            throw MediaSourceError.invalidConfiguration("下载状态目录不能为符号链接")
        }
        var movedPairs: [(from: URL, to: URL)] = []
        var overwrittenBackups: [(original: URL, backup: URL)] = []
        var createdArtifacts: [URL] = []
        var updatedItems = itemsByID
        var updatedPendingStaged = pendingValidationStagedFiles

        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            try fm.createDirectory(at: newStateDir, withIntermediateDirectories: true)
            // Verify the target directory is writable before moving anything.
            let probe = newStateDir.appendingPathComponent(".write-probe-\(UUID().uuidString)")
            try Data().write(to: probe, options: .atomic)
            try? fm.removeItem(at: probe)

            func moveBackingUpExisting(from src: URL, to dst: URL) throws {
                guard !Self.isSymbolicLink(src), !Self.isSymbolicLink(dst) else {
                    throw MediaSourceError.invalidConfiguration("下载状态文件不能为符号链接")
                }
                if fm.fileExists(atPath: dst.path) {
                    let backup = dst.deletingLastPathComponent()
                        .appendingPathComponent(".\(dst.lastPathComponent).bak-\(UUID().uuidString)")
                    try fm.moveItem(at: dst, to: backup)
                    overwrittenBackups.append((original: dst, backup: backup))
                }
                try fm.moveItem(at: src, to: dst)
                movedPairs.append((from: src, to: dst))
            }

            func backupOrTrackArtifact(at dst: URL) throws {
                guard !Self.isSymbolicLink(dst) else {
                    throw MediaSourceError.invalidConfiguration("下载状态文件不能为符号链接")
                }
                if fm.fileExists(atPath: dst.path) {
                    let backup = dst.deletingLastPathComponent()
                        .appendingPathComponent(".\(dst.lastPathComponent).bak-\(UUID().uuidString)")
                    try fm.moveItem(at: dst, to: backup)
                    overwrittenBackups.append((original: dst, backup: backup))
                } else {
                    createdArtifacts.append(dst)
                }
            }

            for id in order {
                let oldPart = partURL(id)
                if fm.fileExists(atPath: oldPart.path) {
                    let newPart = newStateDir.appendingPathComponent("\(id.uuidString).reader.part")
                    try moveBackingUpExisting(from: oldPart, to: newPart)
                }
                let oldResume = resumeURL(id)
                if fm.fileExists(atPath: oldResume.path) {
                    let newResume = newStateDir.appendingPathComponent("\(id.uuidString).resume")
                    try moveBackingUpExisting(from: oldResume, to: newResume)
                }
                if let oldStaged = updatedPendingStaged[id], fm.fileExists(atPath: oldStaged.path) {
                    let newStaged = newStateDir.appendingPathComponent(oldStaged.lastPathComponent)
                    try moveBackingUpExisting(from: oldStaged, to: newStaged)
                    updatedPendingStaged[id] = newStaged
                }
            }

            let preMoveRoots = allManagedRoots
            if moveCompletedFiles {
                for id in order {
                    guard var item = updatedItems[id], item.state == .completed, let oldLocal = item.localURL,
                          Self.isRegularFileInsideAnyRoot(oldLocal, roots: preMoveRoots) else { continue }
                    let dest = uniqueDestination(for: oldLocal.lastPathComponent, in: target)
                    try fm.moveItem(at: oldLocal, to: dest)
                    movedPairs.append((from: oldLocal, to: dest))
                    item.localURL = dest

                    let oldSubRoot = oldLocal.deletingLastPathComponent()
                    let ownedRecordsByPath = Dictionary(
                        item.resolvedOwnedSubtitleRecords.map { ($0.url.resolvingSymlinksInPath().standardizedFileURL.path, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    var movedSubs: [URL] = []
                    var movedOwnedRecords: [OwnedSubtitleRecord] = []
                    for sub in item.downloadedSubtitles {
                        let resolvedSubPath = sub.resolvingSymlinksInPath().standardizedFileURL.path
                        if let ownedRec = ownedRecordsByPath[resolvedSubPath],
                           Self.isRegularFileInsideAnyRoot(sub, roots: preMoveRoots),
                           sub.deletingLastPathComponent().standardizedFileURL == oldSubRoot.standardizedFileURL {
                            let subDest = dest.deletingLastPathComponent().appendingPathComponent(sub.lastPathComponent)
                            if !fm.fileExists(atPath: subDest.path) && !Self.isSymbolicLink(subDest) {
                                try fm.moveItem(at: sub, to: subDest)
                                movedPairs.append((from: sub, to: subDest))
                                movedSubs.append(subDest)
                                movedOwnedRecords.append(OwnedSubtitleRecord(
                                    url: subDest,
                                    size: ownedRec.size,
                                    modifiedAt: ownedRec.modifiedAt
                                ))
                            } else {
                                movedSubs.append(sub)
                                movedOwnedRecords.append(ownedRec)
                            }
                        } else {
                            movedSubs.append(sub)
                            if let ownedRec = ownedRecordsByPath[resolvedSubPath] {
                                movedOwnedRecords.append(ownedRec)
                            }
                        }
                    }
                    item.setSubtitles(movedSubs, ownedRecords: movedOwnedRecords)
                    updatedItems[id] = item
                }
            }

            var nextHistorical = historicalDirectories.filter {
                $0.standardizedFileURL != target && !Self.isForbiddenManagedRoot($0)
            }
            if !moveCompletedFiles
                && !Self.isForbiddenManagedRoot(current)
                && !nextHistorical.contains(where: { $0.standardizedFileURL == current }) {
                nextHistorical.append(current)
            }

            let targetQueue = newStateDir.appendingPathComponent("queue.json")
            let targetRoots = newStateDir.appendingPathComponent("roots.json")
            try backupOrTrackArtifact(at: targetQueue)
            try persist(items: updatedItems, order: order, to: targetQueue)
            try backupOrTrackArtifact(at: targetRoots)
            try Self.saveRoots(nextHistorical, to: targetRoots, keychain: keychain)

            for (_, backup) in overwrittenBackups {
                try? fm.removeItem(at: backup)
            }
            directoryBox.value = target
            delegate.setStaging(newStateDir)
            itemsByID = updatedItems
            pendingValidationStagedFiles = updatedPendingStaged
            historicalDirectories = nextHistorical
            isSwitchingDirectory = false
            for id in toResume { resume(id: id) }
        } catch {
            for artifact in createdArtifacts { try? fm.removeItem(at: artifact) }
            for pair in movedPairs.reversed() {
                try? fm.moveItem(at: pair.to, to: pair.from)
            }
            for entry in overwrittenBackups.reversed() {
                try? fm.moveItem(at: entry.backup, to: entry.original)
            }
            isSwitchingDirectory = false
            for id in toResume { resume(id: id) }
            throw error
        }
    }

    // MARK: Offline Copy Index

    public func offlineItem(for ref: DownloadOrigin.LibraryRef) -> DownloadItem? {
        items.last { item in
            guard item.state == .completed, item.libraryRef == ref, let url = item.localURL else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    public func offlineFileURL(for ref: DownloadOrigin.LibraryRef) -> URL? {
        offlineItem(for: ref)?.localURL
    }

    public func offlineItem(forFileID fileID: Int64) -> DownloadItem? {
        items.last { item in
            guard item.state == .completed, item.sourceFileID == fileID, let url = item.localURL else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    public func offlineFileURL(forFileID fileID: Int64) -> URL? {
        offlineItem(forFileID: fileID)?.localURL
    }

    public func isDownloaded(libraryRef: DownloadOrigin.LibraryRef) -> Bool {
        offlineItem(for: libraryRef) != nil
    }

    public func isDownloaded(connectionID: UUID, path: String) -> Bool {
        offlineItem(connectionID: connectionID, path: path) != nil
    }

    public func offlineItem(connectionID: UUID, path: String) -> DownloadItem? {
        let hash = Self.pathHash(connectionID: connectionID, path: path)
        return items.last { item in
            guard item.state == .completed, item.sourcePathHash == hash, let url = item.localURL else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    public func isDownloaded(serverItemID: String, versionID: String? = nil, connectionID: UUID) -> Bool {
        let prefix = "\(connectionID.uuidString)|\(serverItemID)|"
        return items.contains { item in
            guard item.state == .completed, let key = item.serverItemKey, let url = item.localURL,
                  FileManager.default.fileExists(atPath: url.path) else { return false }
            if let versionID {
                return key == prefix + versionID
            }
            return key.hasPrefix(prefix)
        }
    }

    public func offlineItem(serverItemID: String, versionID: String? = nil, connectionID: UUID) -> DownloadItem? {
        let prefix = "\(connectionID.uuidString)|\(serverItemID)|"
        return items.last { item in
            guard item.state == .completed, let key = item.serverItemKey, let url = item.localURL,
                  FileManager.default.fileExists(atPath: url.path) else { return false }
            if let versionID {
                return key == prefix + versionID
            }
            return key.hasPrefix(prefix)
        }
    }

    public static func pathHash(connectionID: UUID, path: String) -> String {
        let normalized = SourcePath.normalize(path)
        let data = Data("\(connectionID.uuidString)|\(normalized)".utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public func hasUnfinishedDownloads(from connectionID: UUID) throws -> Bool {
        for item in items where item.state != .completed {
            if let source = downloadConnectionsByID[item.id] {
                if source == connectionID { return true }
            } else if let data = try keychain?.data(.downloadOrigin, for: item.id),
                      try JSONDecoder().decode(DownloadOrigin.self, from: data).connectionID == connectionID {
                return true
            }
        }
        return false
    }

    /// Stream of item changes (progress throttled to ~4 per second per item).
    public func updates() -> AsyncStream<DownloadItem> {
        let (stream, cont) = AsyncStream.makeStream(of: DownloadItem.self, bufferingPolicy: .bufferingNewest(256))
        let key = UUID()
        observers[key] = cont
        cont.onTermination = { [weak self] _ in Task { await self?.removeObserver(key) } }
        return stream
    }

    @discardableResult
    public func enqueue(_ playable: PlayableItem, fileName: String? = nil, origin: DownloadOrigin? = nil,
                        libraryRef: DownloadOrigin.LibraryRef? = nil, sourceFileID: Int64? = nil) -> UUID {
        enqueueIfNew(playable, fileName: fileName, origin: origin, libraryRef: libraryRef, sourceFileID: sourceFileID).id
    }

    public func enqueueIfNew(_ playable: PlayableItem, fileName: String? = nil, origin: DownloadOrigin? = nil,
                             libraryRef: DownloadOrigin.LibraryRef? = nil, sourceFileID: Int64? = nil) -> (id: UUID, inserted: Bool) {
        let resolvedLibRef = libraryRef ?? origin?.libraryRef
        let pathHash = origin.map { Self.pathHash(connectionID: $0.connectionID, path: $0.entry.path) }
        let serverKey = origin.flatMap { orig -> String? in
            guard let sv = orig.serverVersion else { return nil }
            return "\(orig.connectionID.uuidString)|\(sv.itemID)|\(sv.versionID)"
        }
        // Atomic deduplication across queued, downloading, paused, and completed items.
        // Never coalesce distinct source versions sharing only `libraryRef`.
        if let existing = findActiveOrCompletedMatch(
            libraryRef: resolvedLibRef,
            sourceFileID: sourceFileID,
            connectionID: origin?.connectionID,
            pathHash: pathHash,
            serverItemKey: serverKey
        ) {
            return (existing.id, false)
        }

        let id = UUID()
        configure(playable, id: id)
        var resolvedOrigin = origin
        if let libRef = resolvedLibRef, resolvedOrigin != nil {
            resolvedOrigin?.libraryRef = libRef
        }
        downloadConnectionsByID[id] = resolvedOrigin?.connectionID
        if let resolvedOrigin {
            privateURLs.insert(id)
            if let keychain, let data = try? JSONEncoder().encode(resolvedOrigin) {
                try? keychain.setData(data, .downloadOrigin, for: id)
            }
        }
        let requiresSourceResolution = resolvedOrigin != nil || playable.proxyRoute != nil || playable.reader != nil || playable.linkRefresher != nil
        var remoteSize = resolvedOrigin?.entry.size
        var remoteModified = resolvedOrigin?.entry.modified
        let remoteIdentity = resolvedOrigin?.entry.identity
        if playable.url.isFileURL, remoteSize == nil || remoteModified == nil {
            if let vals = try? playable.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                if remoteSize == nil, let s = vals.fileSize { remoteSize = Int64(s) }
                if remoteModified == nil { remoteModified = vals.contentModificationDate }
            }
        }
        let createdID = enqueue(url: playable.url, id: id, headers: playable.headers,
                                fileName: fileName ?? playable.title.map(Self.sanitize) ?? playable.url.lastPathComponent,
                                requiresSourceResolution: requiresSourceResolution, requiresProxy: playable.proxyRoute != nil,
                                libraryRef: resolvedLibRef,
                                sourceFileID: sourceFileID,
                                connectionID: resolvedOrigin?.connectionID,
                                sourcePathHash: pathHash,
                                serverItemKey: serverKey,
                                remoteSize: remoteSize,
                                remoteModified: remoteModified,
                                remoteIdentity: remoteIdentity)
        return (createdID, true)
    }

    private func findActiveOrCompletedMatch(
        libraryRef: DownloadOrigin.LibraryRef?,
        sourceFileID: Int64?,
        connectionID: UUID?,
        pathHash: String?,
        serverItemKey: String?
    ) -> DownloadItem? {
        let managedRoots = allManagedRoots
        let hasVersionKey = sourceFileID != nil || serverItemKey != nil || (connectionID != nil && pathHash != nil)
        for item in items {
            switch item.state {
            case .failed:
                continue
            case .queued, .downloading, .paused, .completed:
                if item.state == .completed,
                   let url = item.localURL,
                   !Self.isRegularFileInsideAnyRoot(url, roots: managedRoots) {
                    continue
                }
                if let sourceFileID {
                    if item.sourceFileID == sourceFileID { return item }
                    // Never merge an explicit file version with a different version file.
                    if item.sourceFileID != nil { continue }
                }
                if let serverItemKey {
                    if item.serverItemKey == serverItemKey { return item }
                    if item.serverItemKey != nil { continue }
                }
                if let connectionID, let pathHash {
                    if item.connectionID == connectionID && item.sourcePathHash == pathHash { return item }
                    if item.sourcePathHash != nil { continue }
                }
                if !hasVersionKey,
                   item.sourceFileID == nil,
                   item.serverItemKey == nil,
                   item.sourcePathHash == nil,
                   let libraryRef,
                   item.libraryRef == libraryRef {
                    return item
                }
            }
        }
        return nil
    }

    private func configure(_ playable: PlayableItem, id: UUID) {
        readersByID[id] = playable.reader
        refreshers[id] = playable.linkRefresher
        if proxyRoutesByID[id] != playable.proxyRoute {
            proxySessionsByID.removeValue(forKey: id)?.invalidateAndCancel()
            proxyRoutesByID[id] = playable.proxyRoute
        }
        if playable.reader != nil || playable.linkRefresher != nil || playable.authentication != nil || playable.proxyRoute != nil {
            privateURLs.insert(id)
        }
        if playable.allowsCrossOriginRedirects { crossOrigin.insert(id) }
        else { crossOrigin.remove(id) }
        sidecarsByID[id] = playable.externalSubtitles.isEmpty ? nil : playable
    }

    @discardableResult
    public func enqueue(url: URL, headers: [String: String] = [:], fileName: String? = nil,
                        expectedSHA256: String? = nil) -> UUID {
        enqueue(url: url, id: UUID(), headers: headers, fileName: fileName, expectedSHA256: expectedSHA256)
    }

    private func enqueue(url: URL, id: UUID, headers: [String: String] = [:], fileName: String?,
                         expectedSHA256: String? = nil, requiresSourceResolution: Bool = false,
                         requiresProxy: Bool = false,
                         libraryRef: DownloadOrigin.LibraryRef? = nil,
                         sourceFileID: Int64? = nil,
                         connectionID: UUID? = nil,
                         sourcePathHash: String? = nil,
                         serverItemKey: String? = nil,
                         remoteSize: Int64? = nil,
                         remoteModified: Date? = nil,
                         remoteIdentity: String? = nil) -> UUID {
        if !headers.isEmpty || url.query != nil || url.user != nil || url.password != nil || url.fragment != nil { privateURLs.insert(id) }
        let name = Self.sanitize(fileName ?? url.lastPathComponent)
        var item = DownloadItem(id: id, url: url, fileName: name.isEmpty ? id.uuidString : name, state: .queued,
                                bytesReceived: 0, totalBytes: nil, localURL: nil, dateAdded: Date(), canResume: false)
        item.expectedSHA256 = expectedSHA256?.lowercased()
        item.requiresSourceResolution = requiresSourceResolution
        item.requiresProxy = requiresProxy
        item.libraryRef = libraryRef
        item.sourceFileID = sourceFileID
        item.connectionID = connectionID
        item.sourcePathHash = sourcePathHash
        item.serverItemKey = serverItemKey
        item.remoteSize = remoteSize
        item.remoteModified = remoteModified
        item.remoteIdentity = remoteIdentity
        item.lastCanonicalURLHash = Self.canonicalURLHash(url)
        if let hash = item.expectedSHA256, hash.utf8.count != 64 || !hash.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }) {
            item.expectedSHA256 = nil
            item.state = .failed("SHA-256 校验值格式无效")
        }
        itemsByID[id] = item
        headersByID[id] = headers
        order.append(id)
        persist()
        emit(item)
        pump()
        return id
    }

    /// Pause, keeping resume data on disk.
    public func pause(id: UUID) async {
        throttledResumeTasks.removeValue(forKey: id)?.cancel()
        speedTrackers[id] = nil
        if let job = subtitleJobs.removeValue(forKey: id) {
            pausing.insert(id)
            job.cancel()
            await job.value
            pausing.remove(id)
            if var it = itemsByID[id] { it.state = .paused; it.bytesPerSecond = nil; it.etaSeconds = nil; set(it) }
            pump()
            return
        }
        if let preparation = preparing.removeValue(forKey: id) {
            pausing.insert(id)
            preparation.cancel()
            await preparation.value
            pausing.remove(id)
            if var it = itemsByID[id] { it.state = .paused; it.bytesPerSecond = nil; it.etaSeconds = nil; set(it) }
            pump(); return
        }
        if let job = validationJobs.removeValue(forKey: id) {
            pausing.insert(id)
            job.cancel()
            await job.value
            pausing.remove(id)
            if var it = itemsByID[id] {
                it.bytesPerSecond = nil; it.etaSeconds = nil
                if !it.state.isFinished { it.state = .paused }
                set(it)
            }
            pump(); return
        }
        if let job = readerJobs.removeValue(forKey: id) {
            pausing.insert(id)
            job.cancel()
            await job.waitUntilStopped()
            pausing.remove(id)
            if var it = itemsByID[id] { it.canResume = true; it.bytesPerSecond = nil; it.etaSeconds = nil; if !it.state.isFinished { it.state = .paused }; set(it) }
            pump(); return
        }
        guard let task = tasks[id] else {
            if var it = itemsByID[id], it.state == .queued { it.state = .paused; it.bytesPerSecond = nil; it.etaSeconds = nil; set(it) }
            return
        }
        tasks[id] = nil
        pausing.insert(id)
        let data = await task.cancelByProducingResumeData()
        pausing.remove(id)
        if var it = itemsByID[id] {
            if let data {
                saveResume(data, id: id)
                it.canResume = true
            }
            it.bytesPerSecond = nil; it.etaSeconds = nil
            if !it.state.isFinished { it.state = .paused }
            set(it)
        }
        pump()
    }

    public func pauseAll() async {
        let targets = order.filter { id in
            guard let state = itemsByID[id]?.state else { return false }
            return state == .downloading || state == .queued || validationJobs[id] != nil
        }
        for id in targets { await pause(id: id) }
    }

    public func resumeAll() {
        for id in order {
            if let state = itemsByID[id]?.state, state == .paused || isFailed(state) {
                resume(id: id)
            }
        }
    }

    public func clearFinished() {
        let targets = order.filter { itemsByID[$0]?.state.isFinished == true }
        for id in targets { remove(id: id) }
    }

    /// Cancels/removes an item AND safely deletes its completed local file and downloader-owned sidecar subtitles.
    public func deleteDownload(id: UUID) {
        let managedRoots = allManagedRoots
        let local = itemsByID[id]?.localURL
        let ownedRecords = itemsByID[id]?.resolvedOwnedSubtitleRecords ?? []
        if let it = itemsByID[id], it.state.isFinished || it.state == .paused {
            remove(id: id)
        } else {
            cancel(id: id)
        }
        if let local, Self.isRegularFileInsideAnyRoot(local, roots: managedRoots) {
            try? FileManager.default.removeItem(at: local)
        }
        for rec in ownedRecords where Self.matchesOwnedSubtitleRecord(rec, roots: managedRoots) {
            try? FileManager.default.removeItem(at: rec.url)
        }
    }

    private func isFailed(_ state: DownloadItem.State) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// Resume a paused/failed item. Pass `headers` to replace the in-memory headers (e.g. after relaunch).
    public func resume(id: UUID, headers: [String: String]? = nil) {
        guard var it = itemsByID[id], it.state != .completed, tasks[id] == nil, readerJobs[id] == nil,
              preparing[id] == nil, subtitleJobs[id] == nil, validationJobs[id] == nil, !pausing.contains(id) else { return }
        if let headers { headersByID[id] = headers }
        if let staged = pendingValidationStagedFiles.removeValue(forKey: id),
           FileManager.default.fileExists(atPath: staged.path),
           !Self.isSymbolicLink(staged) {
            if let expected = it.expectedSHA256 {
                it.state = .downloading
                set(it)
                startValidationJob(id: id, stagedFile: staged, expectedSHA256: expected)
                return
            } else {
                moveCompleted(it, stagedFile: staged)
                return
            }
        }
        it.state = .queued
        set(it)
        pump()
    }

    /// Stop and delete partial data; the item is removed from the list.
    public func cancel(id: UUID) {
        throttledResumeTasks.removeValue(forKey: id)?.cancel()
        speedTrackers[id] = nil
        downloadConnectionsByID[id] = nil
        preparing.removeValue(forKey: id)?.cancel()
        subtitleJobs.removeValue(forKey: id)?.cancel()
        validationJobs.removeValue(forKey: id)?.cancel()
        if let staged = pendingValidationStagedFiles.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: staged)
        }
        sidecarsByID[id] = nil
        proxyRoutesByID[id] = nil
        proxySessionsByID.removeValue(forKey: id)?.invalidateAndCancel()
        removePrivateRecords(id)
        privateResume[id] = nil; refreshers[id] = nil; privateURLs.remove(id); crossOrigin.remove(id); prepared.remove(id)
        readerJobs.removeValue(forKey: id)?.cancel()
        try? FileManager.default.removeItem(at: partURL(id))
        readersByID[id] = nil
        tasks[id]?.cancel()
        tasks[id] = nil
        try? FileManager.default.removeItem(at: resumeURL(id))
        if var it = itemsByID[id] {
            it.state = .failed("cancelled")
            finish(it)
        }
        itemsByID[id] = nil
        privateResume[id] = nil; refreshers[id] = nil; privateURLs.remove(id); crossOrigin.remove(id); prepared.remove(id)
        headersByID[id] = nil
        order.removeAll { $0 == id }
        persist()
        pump()
    }

    /// Forget a finished item (does not delete the downloaded file).
    public func remove(id: UUID) {
        guard let it = itemsByID[id], it.state.isFinished || it.state == .paused, tasks[id] == nil, preparing[id] == nil,
              readerJobs[id] == nil, subtitleJobs[id] == nil, validationJobs[id] == nil, !pausing.contains(id) else { return }
        downloadConnectionsByID[id] = nil
        if let staged = pendingValidationStagedFiles.removeValue(forKey: id) {
            try? FileManager.default.removeItem(at: staged)
        }
        try? FileManager.default.removeItem(at: resumeURL(id))
        try? FileManager.default.removeItem(at: partURL(id))
        sidecarsByID[id] = nil
        proxyRoutesByID[id] = nil
        proxySessionsByID.removeValue(forKey: id)?.invalidateAndCancel()
        removePrivateRecords(id)
        itemsByID[id] = nil
        privateResume[id] = nil; refreshers[id] = nil; privateURLs.remove(id); crossOrigin.remove(id); prepared.remove(id)
        headersByID[id] = nil
        order.removeAll { $0 == id }
        persist()
    }

    /// Suspend until the item completes or fails.
    public func waitUntilFinished(id: UUID) async -> DownloadItem? {
        guard let it = itemsByID[id] else { return nil }
        if it.state.isFinished { return it }
        return await withCheckedContinuation { waiters[id, default: []].append($0) }
    }

    // MARK: Scheduling

    private func pump() {
        guard !isSwitchingDirectory else { return }
        let active = tasks.count + readerJobs.count + preparing.count + subtitleJobs.count + validationJobs.count + pausing.count
        guard active < maxConcurrent else { return }
        let next = order.compactMap { itemsByID[$0] }.filter { $0.state == .queued && tasks[$0.id] == nil && readerJobs[$0.id] == nil && preparing[$0.id] == nil }
        for var it in next.prefix(maxConcurrent - active) {
            if it.url.scheme == "freefuse-download" {
                if let resolveOrigin, let keychain,
                   let data = try? keychain.data(.downloadOrigin, for: it.id),
                   let origin = try? JSONDecoder().decode(DownloadOrigin.self, from: data) {
                    let id = it.id
                    it.state = .downloading
                    set(it)
                    preparing[id] = Task { [weak self] in
                        do {
                            let playable = try await resolveOrigin(origin)
                            try Task.checkCancellation()
                            await self?.originPrepared(id: id, playable: playable, validatePartial: origin.entry.modified != nil)
                        } catch {
                            if !Task.isCancelled { await self?.originPrepared(id: id, playable: nil, validatePartial: false) }
                        }
                    }
                    continue
                }
                if it.requiresSourceResolution != false {
                    it.state = .failed("无法恢复下载来源，请从来源重新发起下载")
                    finish(it)
                    continue
                }
            }
            if let media = it.localURL {
                completeWithSubtitles(it, media: media)
                continue
            }
            if let refresher = refreshers[it.id], prepared.remove(it.id) == nil {
                let id = it.id
                it.state = .downloading; set(it)
                preparing[id] = Task { [weak self] in
                    do { let link = try await refresher.refresh(); try Task.checkCancellation(); await self?.cloudPrepared(id: id, link: link, error: nil) }
                    catch { if !Task.isCancelled { await self?.cloudPrepared(id: id, link: nil, error: "云盘链接刷新失败，请重新授权后重试") } }
                }
                continue
            }
            let mediaURL = it.url
            let localReader = mediaURL.isFileURL ? ReaderProvider { try DownloadFileReader(url: mediaURL) } : nil
            if let provider = readersByID[it.id] ?? localReader {
                let job = ReaderCopyJob(
                    id: it.id,
                    provider: provider,
                    part: partURL(it.id),
                    manager: self,
                    limiter: bandwidthLimiter,
                    expectedSize: it.remoteSize,
                    expectedModified: it.remoteModified
                )
                readerJobs[it.id] = job
                it.state = .downloading; it.canResume = false
                set(it)
                job.start()
                continue
            }
            let resume = privateResume[it.id] ?? (privateURLs.contains(it.id) ? (try? keychain?.data(.downloadResume, for: it.id)) : nil)
                ?? (try? Data(contentsOf: resumeURL(it.id)))
            if resume == nil, !["http", "https"].contains(it.url.scheme) {
                // A reader item restored after relaunch: the credentials-bearing provider is gone.
                it.state = .failed("请重新从来源开始下载"); finish(it); continue
            }
            let transferSession: URLSession
            if let route = proxyRoutesByID[it.id] {
                guard ProxyConfiguration.allowsTarget(it.url) else {
                    it.state = .failed("下载代理不支持此目标地址")
                    finish(it)
                    continue
                }
                if let existing = proxySessionsByID[it.id] {
                    transferSession = existing
                } else {
                    transferSession = URLSession(configuration: route.sessionConfiguration(), delegate: delegate, delegateQueue: nil)
                    proxySessionsByID[it.id] = transferSession
                }
            } else {
                transferSession = session
            }
            let task: URLSessionDownloadTask
            if let resume {
                task = transferSession.downloadTask(withResumeData: resume)
                privateResume[it.id] = nil
                usedResumeData.insert(it.id)
            } else {
                var req = URLRequest(url: it.url)
                for (k, v) in headersByID[it.id] ?? [:] { req.setValue(v, forHTTPHeaderField: k) }
                task = transferSession.downloadTask(with: req)
                usedResumeData.remove(it.id)
                it.bytesReceived = 0
            }
            task.taskDescription = it.id.uuidString
            tasks[it.id] = task
            it.state = .downloading
            it.canResume = false
            set(it)
            task.resume()
        }
    }

    // MARK: Delegate callbacks

    private var lastEmit: [UUID: ContinuousClock.Instant] = [:]

    private func updateSpeed(for item: inout DownloadItem, bytesReceived: Int64) {
        let now = ContinuousClock.now
        guard let sample = speedTrackers[item.id] else {
            speedTrackers[item.id] = SpeedSample(lastTime: now, lastBytes: bytesReceived, emaBps: 0)
            return
        }
        let dur = now - sample.lastTime
        let dt = Double(dur.components.seconds) + Double(dur.components.attoseconds) / 1e18
        guard dt >= 0.1 else { return }
        let delta = max(0, bytesReceived - sample.lastBytes)
        let instant = Double(delta) / dt
        let ema = sample.emaBps > 0 ? (0.3 * instant + 0.7 * sample.emaBps) : instant
        speedTrackers[item.id] = SpeedSample(lastTime: now, lastBytes: bytesReceived, emaBps: ema)
        item.bytesPerSecond = ema
        if let total = item.totalBytes, total > bytesReceived, ema >= 1 {
            item.etaSeconds = Double(total - bytesReceived) / ema
        } else {
            item.etaSeconds = nil
        }
    }

    func didWrite(id: UUID, taskIdentity: ObjectIdentifier, deltaWritten: Int64, written: Int64, expected: Int64) {
        guard var it = itemsByID[id], let task = tasks[id], ObjectIdentifier(task) == taskIdentity else { return }
        it.bytesReceived = written
        it.totalBytes = expected > 0 ? expected : it.totalBytes
        updateSpeed(for: &it, bytesReceived: written)
        itemsByID[id] = it
        if deltaWritten > 0 {
            let delay = bandwidthLimiter.consumeAndDelay(bytes: Int(min(Int64(Int.max), deltaWritten)))
            if delay > 0.01, throttledResumeTasks[id] == nil {
                task.suspend()
                throttledResumeTasks[id] = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
                    await self?.resumeThrottledTask(id: id, taskIdentity: taskIdentity)
                }
            }
        }
        let now = ContinuousClock.now
        if let last = lastEmit[id], now - last < .milliseconds(250) { return }
        lastEmit[id] = now
        emit(it)
    }

    private func resumeThrottledTask(id: UUID, taskIdentity: ObjectIdentifier) {
        throttledResumeTasks[id] = nil
        guard let task = tasks[id], ObjectIdentifier(task) == taskIdentity,
              itemsByID[id]?.state == .downloading else { return }
        task.resume()
    }

    func didFinish(id: UUID, taskIdentity: ObjectIdentifier?, stagedFile: URL, response: HTTPURLResponse?) {
        if let taskIdentity, tasks[id].map(ObjectIdentifier.init) != taskIdentity {
            try? FileManager.default.removeItem(at: stagedFile)
            return
        }
        tasks[id] = nil
        guard var it = itemsByID[id] else { try? FileManager.default.removeItem(at: stagedFile); return }
        if let statusCode = response?.statusCode, !(200..<300).contains(statusCode) {
            try? FileManager.default.removeItem(at: stagedFile)
            usedResumeData.remove(id)
            if [401, 403, 404, 410].contains(statusCode) {
                discardResume(id)
                it.canResume = false
                if refreshers[id] != nil, (refreshRetries[id] ?? 0) < 1 {
                    refreshRetries[id, default: 0] += 1
                    prepared.remove(id)
                    it.state = .queued; set(it); pump(); return
                }
            }
            it.state = .failed("HTTP \(statusCode)")
            finish(it)
            pump()
            return
        }
        if let response, let error = Self.invalidDownloadedResponse(
            response,
            stagedFile: stagedFile,
            expectedRemoteSize: it.remoteSize
        ) {
            try? FileManager.default.removeItem(at: stagedFile)
            discardResume(id)
            usedResumeData.remove(id)
            it.state = .failed(error)
            it.canResume = false
            finish(it)
            pump()
            return
        }
        usedResumeData.remove(id)
        if let expected = it.expectedSHA256 {
            startValidationJob(id: id, stagedFile: stagedFile, expectedSHA256: expected)
            return
        }
        moveCompleted(it, stagedFile: stagedFile)
    }

    private func startValidationJob(id: UUID, stagedFile: URL, expectedSHA256 expected: String) {
        let manager = self
        validationJobs[id] = Task.detached(priority: .utility) {
            do {
                let valid = (try Self.sha256(stagedFile)) == expected
                try Task.checkCancellation()
                await manager.validated(id: id, stagedFile: stagedFile, valid: valid)
            } catch is CancellationError {
                await manager.validationCancelled(id: id, stagedFile: stagedFile)
            } catch {
                await manager.validated(id: id, stagedFile: stagedFile, valid: false)
            }
        }
    }

    private func validationCancelled(id: UUID, stagedFile: URL) {
        guard itemsByID[id] != nil else {
            try? FileManager.default.removeItem(at: stagedFile)
            return
        }
        pendingValidationStagedFiles[id] = stagedFile
    }

    private static func invalidDownloadedResponse(
        _ response: HTTPURLResponse,
        stagedFile: URL,
        expectedRemoteSize: Int64? = nil
    ) -> String? {
        let headerContentType = response.value(forHTTPHeaderField: "Content-Type")?
            .split(separator: ";", maxSplits: 1)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let mimeType = headerContentType ?? response.mimeType?.lowercased() ?? ""
        if ["application/vnd.apple.mpegurl", "application/x-mpegurl", "audio/mpegurl", "audio/x-mpegurl"].contains(mimeType) {
            return "离线下载需要原始媒体文件"
        }
        let errorMimeTypes: Set<String> = [
            "text/html", "application/xhtml+xml", "application/json", "application/problem+json",
            "text/plain", "application/xml", "text/xml"
        ]
        if let headerContentType, errorMimeTypes.contains(headerContentType) {
            return "下载返回了错误页面而非媒体文件"
        }
        let stagedLength = (try? stagedFile.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        guard let stagedLength, stagedLength > 0 else {
            return "下载返回了空文件"
        }
        if Self.looksLikeTextErrorPayload(stagedFile) {
            return "下载返回了错误响应而非媒体文件"
        }
        if response.statusCode == 206 {
            let range = response.value(forHTTPHeaderField: "Content-Range")?.split(separator: " ", maxSplits: 1) ?? []
            guard range.count == 2, range[0].lowercased() == "bytes" else { return "下载未得到完整文件" }
            let parts = range[1].split(separator: "/", maxSplits: 1)
            guard parts.count == 2, let totalLength = Int64(parts[1]), totalLength > 0 else { return "下载未得到完整文件" }
            let offsets = parts[0].split(separator: "-", maxSplits: 1)
            guard offsets.count == 2, let start = Int64(offsets[0]), let end = Int64(offsets[1]),
                  start >= 0, start <= end, end == totalLength - 1 else { return "下载未得到完整文件" }
            if let expectedRemoteSize, expectedRemoteSize > 0, totalLength != expectedRemoteSize {
                return "下载未得到完整文件"
            }
            return stagedLength == totalLength ? nil : "下载未得到完整文件"
        }
        let expectedHTTP = response.expectedContentLength
        if expectedHTTP > 0, stagedLength != expectedHTTP {
            return "下载未得到完整文件"
        }
        if response.statusCode == 200, let expectedRemoteSize, expectedRemoteSize > 0,
           stagedLength != expectedRemoteSize {
            return "下载未得到完整文件"
        }
        return nil
    }

    private static func looksLikeTextErrorPayload(_ file: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 512), !head.isEmpty else { return true }
        let raw = String(decoding: head, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
            .lowercased()
        if raw.hasPrefix("#extm3u") {
            return true
        }
        if raw.hasPrefix("<!doctype") || raw.hasPrefix("<html") || raw.hasPrefix("<?xml")
            || raw.hasPrefix("<error") || raw.hasPrefix("<rss") {
            return true
        }
        if raw.hasPrefix("{\"error") || raw.hasPrefix("{\"code") || raw.hasPrefix("{\"message")
            || raw.hasPrefix("{\"status\":false") || raw.hasPrefix("{\"errno\"") {
            return true
        }
        let fileSize = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if fileSize < 65_536,
           (raw.hasPrefix("{") || raw.hasPrefix("[")),
           let fullData = try? Data(contentsOf: file),
           (try? JSONSerialization.jsonObject(with: fullData)) != nil {
            return true
        }
        return false
    }

    private func validated(id: UUID, stagedFile: URL, valid: Bool) {
        guard validationJobs.removeValue(forKey: id) != nil, var item = itemsByID[id] else {
            if itemsByID[id]?.state == .paused {
                pendingValidationStagedFiles[id] = stagedFile
            } else {
                try? FileManager.default.removeItem(at: stagedFile)
            }
            return
        }
        guard valid else {
            try? FileManager.default.removeItem(at: stagedFile)
            discardResume(id)
            item.state = .failed("SHA-256 校验失败")
            finish(item)
            pump()
            return
        }
        moveCompleted(item, stagedFile: stagedFile)
    }

    private static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func moveCompleted(_ value: DownloadItem, stagedFile: URL) {
        var it = value
        let id = it.id
        do {
            let dest = uniqueDestination(for: it.fileName, in: directory)
            try FileManager.default.moveItem(at: stagedFile, to: dest)
            let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) }
            it.localURL = dest
            it.bytesReceived = size ?? it.bytesReceived
            it.totalBytes = size ?? it.totalBytes
            discardResume(id)
            completeWithSubtitles(it, media: dest)
            return
        } catch {
            try? FileManager.default.removeItem(at: stagedFile)
            it.state = .failed("move failed: \(error.localizedDescription)")
        }
        finish(it)
        pump()
    }

    func didFail(id: UUID, taskIdentity: ObjectIdentifier, error: Error, resumeData: Data?) {
        // Cancellation by pause()/cancel() already handled there.
        guard tasks[id].map(ObjectIdentifier.init) == taskIdentity else { return }
        tasks[id] = nil
        let hadResume = usedResumeData.remove(id) != nil
        guard var it = itemsByID[id] else { return }
        let isAuthOrExpiry = Self.shouldDiscardResumeAndRefresh(error: error, hadResumeData: false)
        if refreshers[id] != nil, (refreshRetries[id] ?? 0) < 1,
           Self.shouldDiscardResumeAndRefresh(error: error, hadResumeData: hadResume) {
            refreshRetries[id, default: 0] += 1
            discardResume(id)
            prepared.remove(id)
            it.canResume = false
            it.state = .queued
            set(it)
            pump()
            return
        }
        if let resumeData, !isAuthOrExpiry, !(refreshers[id] != nil && hadResume) {
            saveResume(resumeData, id: id)
            it.canResume = true
        } else if hadResume && (refreshers[id] != nil || isAuthOrExpiry) {
            discardResume(id)
            it.canResume = false
        }
        it.state = .failed(privateURLs.contains(id) ? "下载连接失败，请从来源重试" : error.localizedDescription)
        finish(it)
        pump()
    }

    private static func shouldDiscardResumeAndRefresh(error: Error, hadResumeData: Bool) -> Bool {
        if hadResumeData { return true }
        guard let urlErr = error as? URLError else { return false }
        switch urlErr.code {
        case .userAuthenticationRequired, .noPermissionsToReadFile, .fileDoesNotExist,
             .resourceUnavailable, .badServerResponse, .cannotDecodeRawData,
             .cannotParseResponse, .zeroByteResource, .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    func updateReaderValidator(id: UUID, size: Int64?, modified: Date?) {
        guard var it = itemsByID[id] else { return }
        var changed = false
        if let size, it.remoteSize != size { it.remoteSize = size; changed = true }
        if let modified, it.remoteModified != modified { it.remoteModified = modified; changed = true }
        if changed {
            itemsByID[id] = it
            persist()
        }
    }

    func readerProgress(job: ReaderCopyJob, written: Int64, total: Int64?) {
        guard readerJobs[job.id] === job else { return }
        didWriteReader(id: job.id, written: written, total: total)
    }

    private func didWriteReader(id: UUID, written: Int64, total: Int64?) {
        guard var it = itemsByID[id], readerJobs[id] != nil else { return }
        it.bytesReceived = written; it.totalBytes = total ?? it.totalBytes
        updateSpeed(for: &it, bytesReceived: written)
        itemsByID[id] = it
        let now = ContinuousClock.now
        if let last = lastEmit[id], now - last < .milliseconds(250) { return }
        lastEmit[id] = now
        emit(it)
    }

    func readerFinished(job: ReaderCopyJob, error: String?) {
        let id = job.id
        guard readerJobs[id] === job, var it = itemsByID[id] else { return }
        readerJobs[id] = nil
        if let error {
            it.state = .failed(error); it.canResume = true
            finish(it); pump(); return
        }
        readersByID[id] = nil
        didFinish(id: id, taskIdentity: nil, stagedFile: partURL(id), response: nil)
    }

    // MARK: Helpers

    private func set(_ it: DownloadItem) {
        itemsByID[it.id] = it
        persist()
        emit(it)
    }

    private func finish(_ it: DownloadItem) {
        var finishedItem = it
        finishedItem.bytesPerSecond = nil
        finishedItem.etaSeconds = nil
        throttledResumeTasks.removeValue(forKey: it.id)?.cancel()
        speedTrackers[it.id] = nil
        proxySessionsByID.removeValue(forKey: it.id)?.finishTasksAndInvalidate()
        set(finishedItem)
        for w in waiters.removeValue(forKey: it.id) ?? [] { w.resume(returning: finishedItem) }
    }

    private func emit(_ it: DownloadItem) { for c in observers.values { c.yield(it) } }
    private func removeObserver(_ key: UUID) { observers[key] = nil }

    private func partURL(_ id: UUID) -> URL { stateDirectory.appendingPathComponent("\(id.uuidString).reader.part") }

    private func resumeURL(_ id: UUID) -> URL { stateDirectory.appendingPathComponent("\(id.uuidString).resume") }

    private func uniqueDestination(for name: String, in targetDir: URL? = nil) -> URL {
        let dir = targetDir ?? directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = Self.sanitize(name)
        let effectiveName = safe.isEmpty ? UUID().uuidString : safe
        let base = (effectiveName as NSString).deletingPathExtension
        let ext = (effectiveName as NSString).pathExtension
        var candidate = dir.appendingPathComponent(effectiveName)
        var n = 1
        while FileManager.default.fileExists(atPath: candidate.path) || Self.isSymbolicLink(candidate) {
            candidate = dir.appendingPathComponent(ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    private func cloudPrepared(id: UUID, link: ResolvedLink?, error: String?) {
        guard !Task.isCancelled, preparing.removeValue(forKey: id) != nil, var it = itemsByID[id] else { return }
        if let link {
            // A refreshed cloud URL invalidates any URLSession resumeData tied to the old expired URL.
            discardResume(id)
            it.canResume = false
            it.url = link.url
            if let hash = Self.canonicalURLHash(link.url) { it.lastCanonicalURLHash = hash }
            headersByID[id] = link.headers; prepared.insert(id); it.state = .queued; set(it)
        } else { it.state = .failed(error ?? "云盘链接刷新失败"); finish(it) }
        pump()
    }

    private func saveResume(_ data: Data, id: UUID) {
        if privateURLs.contains(id) {
            privateResume[id] = data
            try? keychain?.setData(data, .downloadResume, for: id)
        }
        else { try? data.write(to: resumeURL(id), options: .atomic) }
    }

    private func originPrepared(id: UUID, playable: PlayableItem?, validatePartial: Bool) {
        guard !Task.isCancelled, preparing.removeValue(forKey: id) != nil, var item = itemsByID[id] else { return }
        guard let playable else {
            item.state = .failed("无法从来源恢复，请检查连接或重新授权")
            finish(item)
            pump()
            return
        }
        if item.requiresProxy == true, playable.proxyRoute == nil {
            item.state = .failed("无法恢复下载代理，请检查该来源的代理设置")
            finish(item)
            pump()
            return
        }
        configure(playable, id: id)
        if playable.proxyRoute != nil { item.requiresProxy = true }
        let newSize: Int64? = playable.url.isFileURL
            ? (try? playable.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            : nil
        let newModified = playable.url.isFileURL
            ? (try? playable.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            : nil
        let sizeChanged = item.remoteSize != nil && newSize != nil && item.remoteSize != newSize
        let modChanged = item.remoteModified != nil && newModified != nil && item.remoteModified != newModified
        if playable.reader != nil || playable.url.isFileURL, (!validatePartial || sizeChanged || modChanged) {
            // Unversioned or changed remote source: discard partial bytes to prevent hybrid corruption.
            try? FileManager.default.removeItem(at: partURL(id))
        }
        let newCanonicalHash = Self.canonicalURLHash(playable.url)
        let canonicalChanged: Bool
        if let prevHash = item.lastCanonicalURLHash, let newCanonicalHash {
            canonicalChanged = (prevHash != newCanonicalHash)
        } else if item.url.scheme != "freefuse-download" {
            canonicalChanged = (playable.url != item.url)
        } else {
            canonicalChanged = false
        }
        if canonicalChanged || refreshers[id] != nil || playable.linkRefresher != nil {
            discardResume(id)
            item.canResume = false
        }
        if let newCanonicalHash { item.lastCanonicalURLHash = newCanonicalHash }
        if let newSize { item.remoteSize = newSize }
        if let newModified { item.remoteModified = newModified }
        item.url = playable.url
        headersByID[id] = playable.headers
        prepared.insert(id)
        item.state = .queued
        set(item)
        pump()
    }

    private func completeWithSubtitles(_ value: DownloadItem, media: URL) {
        var item = value
        let id = item.id
        guard let playable = sidecarsByID[id], !playable.externalSubtitles.isEmpty else {
            finishDownloaded(item)
            pump()
            return
        }
        item.state = .downloading
        set(item)
        let routedSession = playable.proxyRoute.map { URLSession(configuration: $0.sessionConfiguration()) }
        let session = routedSession ?? CloudNetworking.session
        subtitleJobs[id] = Task { [weak self] in
            defer { routedSession?.invalidateAndCancel() }
            let (files, owned, warning) = await Self.writeSubtitles(playable, beside: media, session: session) { [weak self] file, rec in
                await self?.recordMovedSubtitle(id: id, file: file, record: rec)
            }
            guard !Task.isCancelled else { return }
            await self?.subtitlesFinished(id: id, files: files, owned: owned, warning: warning)
        }
    }

    private func recordMovedSubtitle(id: UUID, file: URL, record: OwnedSubtitleRecord) {
        guard var item = itemsByID[id] else { return }
        var subs = item.downloadedSubtitles
        if !subs.contains(file) { subs.append(file) }
        var recs = item.resolvedOwnedSubtitleRecords
        if !recs.contains(where: { $0.url.standardizedFileURL == record.url.standardizedFileURL }) {
            recs.append(record)
        }
        item.setSubtitles(subs, ownedRecords: recs)
        itemsByID[id] = item
        persist()
    }

    private func subtitlesFinished(id: UUID, files: [URL], owned: [OwnedSubtitleRecord], warning: String?) {
        guard !Task.isCancelled, subtitleJobs.removeValue(forKey: id) != nil, var item = itemsByID[id] else { return }
        item.subtitleWarning = warning
        item.setSubtitles(files, ownedRecords: owned)
        finishDownloaded(item)
        pump()
    }

    private func finishDownloaded(_ value: DownloadItem) {
        var item = value
        item.state = .completed
        item.canResume = false
        removePrivateRecords(item.id)
        sidecarsByID[item.id] = nil
        proxyRoutesByID[item.id] = nil
        proxySessionsByID.removeValue(forKey: item.id)?.finishTasksAndInvalidate()
        downloadConnectionsByID[item.id] = nil
        finish(item)
    }

    private func discardResume(_ id: UUID) {
        privateResume[id] = nil
        try? keychain?.delete(.downloadResume, for: id)
        try? FileManager.default.removeItem(at: resumeURL(id))
    }

    private func removePrivateRecords(_ id: UUID) {
        discardResume(id)
        try? keychain?.delete(.downloadOrigin, for: id)
    }

    private static func writeSubtitles(
        _ playable: PlayableItem,
        beside media: URL,
        session: URLSession,
        onMoved: @escaping @Sendable (URL, OwnedSubtitleRecord) async -> Void
    ) async -> ([URL], [OwnedSubtitleRecord], String?) {
        let limit = 8 << 20
        let mediaBase = media.deletingPathExtension().lastPathComponent
        let sourceBase = playable.url.deletingPathExtension().lastPathComponent
        var usedNames = Set<String>()
        var failed = 0
        var files: [URL] = []
        var owned: [OwnedSubtitleRecord] = []
        for url in playable.externalSubtitles.prefix(16) {
            if Task.isCancelled { return (files, owned, nil) }
            let ext = url.pathExtension.lowercased()
            guard MediaFileTypes.subtitle.contains(ext) else { continue }
            let original = url.deletingPathExtension().lastPathComponent
            let suffix = !sourceBase.isEmpty && original.hasPrefix(sourceBase + ".")
                ? String(original.dropFirst(sourceBase.count)) : ""
            var name = mediaBase + Self.sanitize(suffix) + "." + ext
            var index = 2
            while !usedNames.insert(name).inserted {
                name = "\(mediaBase).\(index).\(ext)"
                index += 1
            }
            let target = media.deletingLastPathComponent().appendingPathComponent(name)
            // Leave user-provided sidecars intact and never claim ownership of pre-existing or symlink files.
            if FileManager.default.fileExists(atPath: target.path) || Self.isSymbolicLink(target) {
                if !Self.isSymbolicLink(target) { files.append(target) }
                continue
            }
            do {
                let data: Data
                if url.isFileURL {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    data = try handle.read(upToCount: limit + 1) ?? Data()
                } else {
                    guard ["http", "https"].contains(url.scheme), url.user == nil, url.password == nil else { continue }
                    var req = URLRequest(url: url)
                    if HTTPHeaderSanitizer.sameOrigin(url, playable.url) {
                        for (key, value) in playable.headers { req.setValue(value, forHTTPHeaderField: key) }
                    }
                    data = try await HTTPClient(session: session).boundedData(req, byteLimit: limit,
                                                                             allowCrossOrigin: playable.allowsCrossOriginRedirects)
                }
                guard !data.isEmpty, data.count <= limit else { throw MediaSourceError.decoding("Invalid subtitle size") }
                try Task.checkCancellation()
                // An external application may create a sidecar while the request is in flight.
                let staging = media.deletingLastPathComponent().appendingPathComponent(".subtitle-\(UUID()).tmp")
                defer { try? FileManager.default.removeItem(at: staging) }
                try data.write(to: staging, options: .withoutOverwriting)
                var createdByDownloader = false
                do {
                    try FileManager.default.moveItem(at: staging, to: target)
                    createdByDownloader = true
                } catch CocoaError.fileWriteFileExists {}
                files.append(target)
                if createdByDownloader {
                    let vals = try? target.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let record = OwnedSubtitleRecord(
                        url: target,
                        size: Int64(vals?.fileSize ?? data.count),
                        modifiedAt: vals?.contentModificationDate
                    )
                    owned.append(record)
                    await onMoved(target, record)
                }
            } catch {
                if Task.isCancelled { return (files, owned, nil) }
                failed += 1
            }
        }
        return (files, owned, failed == 0 ? nil : "\(failed) 个外挂字幕未能下载")
    }

    func redirected(id: UUID, from origin: URL, previousHop: URL?, request: URLRequest) -> URLRequest? {
        if proxyRoutesByID[id] != nil, request.url.map(ProxyConfiguration.allowsTarget) != true { return nil }
        return HTTPHeaderSanitizer.validatedRedirect(
            origin: origin,
            previousHop: previousHop,
            newRequest: request,
            allowCrossOrigin: crossOrigin.contains(id)
        )
    }

    private func persist() {
        guard !Self.isSymbolicLink(directory), !Self.isSymbolicLink(stateDirectory) else { return }
        try? persist(items: itemsByID, order: order, to: queueFile)
    }

    private func persist(items: [UUID: DownloadItem], order: [UUID], to targetQueueFile: URL) throws {
        let dir = targetQueueFile.deletingLastPathComponent()
        guard !Self.isSymbolicLink(dir) else {
            throw MediaSourceError.invalidConfiguration("下载状态目录不能为符号链接")
        }
        let list = order.compactMap { id -> DownloadItem? in
            guard var it = items[id] else { return nil }
            if privateURLs.contains(id) {
                it.url = URL(string: "freefuse-download://\(id.uuidString)")!
            }
            return it
        }
        let data = try JSONEncoder().encode(list)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: targetQueueFile, options: .atomic)
    }

    private static let rootsKeychainUUID = UUID(uuidString: "F4EE5E00-D0B1-4C5E-9A11-000000000001")!

    private struct SignedRootsPayload: Codable {
        let paths: [String]
        let signature: String
    }

    private static func rootsHMACKey(from keychain: KeychainStore, createIfMissing: Bool) -> SymmetricKey? {
        if let existing = try? keychain.data(.downloadRoots, for: rootsKeychainUUID), existing.count == 32 {
            return SymmetricKey(data: existing)
        }
        guard createIfMissing else { return nil }
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        guard (try? keychain.setData(raw, .downloadRoots, for: rootsKeychainUUID)) != nil else {
            return nil
        }
        return key
    }

    private static func hexData(_ hex: String) -> Data? {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0, !chars.isEmpty else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            let pair = String(decoding: chars[i..<(i + 2)], as: UTF8.self)
            guard let byte = UInt8(pair, radix: 16) else { return nil }
            out.append(byte)
            i += 2
        }
        return out
    }

    static func isForbiddenManagedRoot(_ root: URL) -> Bool {
        let std = root.standardizedFileURL.path
        let resolved = root.resolvingSymlinksInPath().standardizedFileURL.path
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
        let forbiddenExact: Set<String> = [
            "/", "/Users", home, "/Volumes", "/Applications", "/Library",
            "/System", "/usr", "/bin", "/sbin", "/etc", "/var",
            "/private", "/private/var", "/private/etc", "/tmp", "/private/tmp", "/dev"
        ]
        if forbiddenExact.contains(std) || forbiddenExact.contains(resolved) {
            return true
        }
        let forbiddenPrefixes = ["/System/", "/usr/", "/bin/", "/sbin/", "/etc/", "/dev/"]
        return forbiddenPrefixes.contains { std.hasPrefix($0) || resolved.hasPrefix($0) }
    }

    private static func loadRoots(from url: URL, keychain: KeychainStore?) -> [URL] {
        guard let keychain,
              !isSymbolicLink(url),
              let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(SignedRootsPayload.self, from: data),
              let sigData = hexData(payload.signature),
              let key = rootsHMACKey(from: keychain, createIfMissing: false) else {
            return []
        }
        let canonical = Data(payload.paths.joined(separator: "\n").utf8)
        guard HMAC<SHA256>.isValidAuthenticationCode(sigData, authenticating: canonical, using: key) else {
            return []
        }
        return payload.paths
            .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
            .filter { !isForbiddenManagedRoot($0) && !isSymbolicLink($0) }
    }

    private static func saveRoots(_ roots: [URL], to url: URL, keychain: KeychainStore?) throws {
        let safePaths = roots
            .map { $0.standardizedFileURL }
            .filter { !isForbiddenManagedRoot($0) && !isSymbolicLink($0) }
            .map(\.path)
        guard !safePaths.isEmpty,
              let keychain,
              let key = rootsHMACKey(from: keychain, createIfMissing: true) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let canonical = Data(safePaths.joined(separator: "\n").utf8)
        let tag = HMAC<SHA256>.authenticationCode(for: canonical, using: key)
        let signature = Data(tag).map { String(format: "%02x", $0) }.joined()
        let data = try JSONEncoder().encode(SignedRootsPayload(paths: safePaths, signature: signature))
        try data.write(to: url, options: .atomic)
    }

    private static func sweepOrphanStateFiles(in stateDir: URL, knownItems: [UUID: DownloadItem]) {
        let fm = FileManager.default
        guard !isSymbolicLink(stateDir),
              let children = try? fm.contentsOfDirectory(at: stateDir, includingPropertiesForKeys: nil) else { return }
        for child in children {
            let name = child.lastPathComponent
            if name == "queue.json" || name == "roots.json" { continue }
            if name.hasSuffix(".reader.part") {
                let idString = String(name.dropLast(".reader.part".count))
                if let uuid = UUID(uuidString: idString),
                   let item = knownItems[uuid],
                   item.state != .completed {
                    continue
                }
                try? fm.removeItem(at: child)
            } else if name.hasSuffix(".resume") {
                let idString = String(name.dropLast(".resume".count))
                if let uuid = UUID(uuidString: idString),
                   let item = knownItems[uuid],
                   item.state != .completed {
                    continue
                }
                try? fm.removeItem(at: child)
            } else if name.hasSuffix(".part") {
                try? fm.removeItem(at: child)
            }
        }
    }

    private static func restore(from url: URL) -> [DownloadItem] {
        guard !isSymbolicLink(url), let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([DownloadItem].self, from: data)) ?? []
    }

    static func sanitize(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\\0").union(.controlCharacters)
        let cleaned = name.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        if cleaned == "." || cleaned == ".." { return "" }
        return cleaned
    }

    static func canonicalURLHash(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port.map { ":\($0)" } ?? ""
        let raw = "\(scheme)://\(host)\(port)\(url.path)"
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }

    static func isRegularFileInsideAnyRoot(_ url: URL, roots: [URL]) -> Bool {
        roots.contains { isRegularFileInsideDirectory(url, root: $0) }
    }

    private static func matchesOwnedSubtitleRecord(_ record: OwnedSubtitleRecord, roots: [URL]) -> Bool {
        guard isRegularFileInsideAnyRoot(record.url, roots: roots) else { return false }
        guard record.size >= 0 else { return true }
        guard let vals = try? record.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let actualSize = vals.fileSize.map(Int64.init),
              actualSize == record.size else { return false }
        if let expectedMod = record.modifiedAt {
            guard let actualMod = vals.contentModificationDate,
                  abs(actualMod.timeIntervalSince(expectedMod)) <= 0.001 else { return false }
        }
        return true
    }

    static func isRegularFileInsideDirectory(_ url: URL, root: URL) -> Bool {
        guard url.isFileURL, !isSymbolicLink(url), !isForbiddenManagedRoot(root) else { return false }
        guard let linkCheck = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              linkCheck.isSymbolicLink == false, linkCheck.isRegularFile == true else {
            return false
        }
        let stdRoot = root.standardizedFileURL.path
        let stdFile = url.standardizedFileURL.path
        guard stdRoot != "/", stdFile.hasPrefix(stdRoot + "/") else { return false }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedFile = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard resolvedRoot != "/", resolvedFile.hasPrefix(resolvedRoot + "/") else { return false }
        let relative = String(resolvedFile.dropFirst((resolvedRoot + "/").count))
        return !relative.isEmpty && !relative.hasPrefix(".freefuse-downloads/")
    }
}

/// URLSession delegate; moves the finished file synchronously (URLSession deletes it on return),
/// then hops to the actor.
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let stagingBox: LockedURLBox
    var staging: URL { stagingBox.value }
    weak var manager: DownloadManager?

    init(stagingBox: LockedURLBox) { self.stagingBox = stagingBox }
    func setStaging(_ url: URL) { stagingBox.value = url }

    private func id(_ task: URLSessionTask) -> UUID? { task.taskDescription.flatMap(UUID.init(uuidString:)) }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let id = id(task), let origin = task.originalRequest?.url else { completionHandler(nil); return }
        let m = manager
        let prev = response.url
        Task {
            let allowed = await m?.redirected(id: id, from: origin, previousHop: prev, request: request)
            if allowed == nil {
                task.cancel()
                await m?.didFail(id: id, taskIdentity: ObjectIdentifier(task), error: MediaSourceError.invalidConfiguration("redirect rejected"), resumeData: nil)
            }
            completionHandler(allowed)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let id = id(downloadTask) else { return }
        let currentStaging = staging
        let staged = currentStaging.appendingPathComponent("\(id.uuidString)-\(UUID().uuidString).part")
        do {
            guard !DownloadManager.isSymbolicLink(currentStaging) else {
                throw MediaSourceError.invalidConfiguration("下载暂存目录不能为符号链接")
            }
            try FileManager.default.createDirectory(at: currentStaging, withIntermediateDirectories: true)
            guard !DownloadManager.isSymbolicLink(staged) else {
                throw MediaSourceError.invalidConfiguration("下载暂存文件不能为符号链接")
            }
            try? FileManager.default.removeItem(at: staged)
            try FileManager.default.moveItem(at: location, to: staged)
        } catch {
            let m = manager
            Task { await m?.didFail(id: id, taskIdentity: ObjectIdentifier(downloadTask), error: error, resumeData: nil) }
            return
        }
        let response = downloadTask.response as? HTTPURLResponse
        let m = manager
        Task { await m?.didFinish(id: id, taskIdentity: ObjectIdentifier(downloadTask), stagedFile: staged, response: response) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = id(downloadTask) else { return }
        let m = manager
        Task { await m?.didWrite(id: id, taskIdentity: ObjectIdentifier(downloadTask), deltaWritten: bytesWritten, written: totalBytesWritten, expected: totalBytesExpectedToWrite) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didResumeAtOffset fileOffset: Int64,
                    expectedTotalBytes: Int64) {
        guard let id = id(downloadTask) else { return }
        let m = manager
        Task { await m?.didWrite(id: id, taskIdentity: ObjectIdentifier(downloadTask), deltaWritten: 0, written: fileOffset, expected: expectedTotalBytes) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let id = id(task) else { return }
        if (error as? URLError)?.code == .cancelled { return }
        let resume = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let m = manager
        Task { await m?.didFail(id: id, taskIdentity: ObjectIdentifier(task), error: error, resumeData: resume) }
    }
}

/// Copies a RandomAccessReader into a part file on its own thread, appending from the current part length.
final class ReaderCopyJob: @unchecked Sendable {
    let id: UUID
    let provider: ReaderProvider
    let part: URL
    weak var manager: DownloadManager?
    let limiter: DownloadBandwidthLimiter
    let expectedSize: Int64?
    let expectedModified: Date?
    private let lock = NSLock()
    private var reader: (any RandomAccessReader)?
    private var cancelled = false
    private let stopped = DispatchGroup()

    init(id: UUID, provider: ReaderProvider, part: URL, manager: DownloadManager, limiter: DownloadBandwidthLimiter,
         expectedSize: Int64? = nil, expectedModified: Date? = nil) {
        self.id = id; self.provider = provider; self.part = part; self.manager = manager; self.limiter = limiter
        self.expectedSize = expectedSize; self.expectedModified = expectedModified
    }

    func cancel() {
        lock.lock(); cancelled = true; let r = reader; lock.unlock()
        r?.cancel()
    }

    func waitUntilStopped() async {
        await withCheckedContinuation { continuation in
            stopped.notify(queue: .global(qos: .utility)) { continuation.resume() }
        }
    }

    func start() {
        stopped.enter()
        let t = Thread { [self] in
            defer { stopped.leave() }
            run()
        }
        t.name = "FreeFuse.ReaderDownload"; t.qualityOfService = .utility
        t.start()
    }

    private func run() {
        var failure: String?
        do {
            guard !DownloadManager.isSymbolicLink(part.deletingLastPathComponent()),
                  !DownloadManager.isSymbolicLink(part) else {
                throw MediaSourceError.invalidConfiguration("下载暂存文件不能为符号链接")
            }
            let r = try provider.make()
            lock.lock(); reader = r; let stop = cancelled; lock.unlock()
            defer { r.cancel() }
            if stop { return }
            if !FileManager.default.fileExists(atPath: part.path) {
                try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: part.path, contents: nil)
            }
            let fh = try FileHandle(forWritingTo: part)
            defer { try? fh.close() }
            var offset = Int64(try fh.seekToEnd())
            let total = r.size
            let readerModified = r.modifiedAt
            let sizeMismatch = (total != nil && expectedSize != nil && total != expectedSize)
            let modifiedMismatch = (expectedModified != nil && readerModified != nil
                && abs(expectedModified!.timeIntervalSince(readerModified!)) > 0.001)
            let missingValidator = offset > 0 && (
                total == nil
                || expectedSize == nil
                || readerModified == nil
                || expectedModified == nil
            )
            if (total != nil && offset > total!) || sizeMismatch || modifiedMismatch || missingValidator {
                try fh.truncate(atOffset: 0)
                try fh.seek(toOffset: 0)
                offset = 0
            }
            if total != nil || readerModified != nil {
                let m = manager
                Task { await m?.updateReaderValidator(id: self.id, size: total, modified: readerModified) }
            }
            while true {
                lock.lock(); let stop = cancelled; lock.unlock()
                if stop { return }
                if let total, offset >= total { break }
                let chunkSize = limiter.recommendedChunkSize()
                let chunk = try r.read(at: offset, count: chunkSize)
                if chunk.isEmpty {
                    if let total, offset < total { throw URLError(.networkConnectionLost) }
                    break
                }
                try fh.write(contentsOf: chunk)
                offset += Int64(chunk.count)
                let m = manager, o = offset
                Task { await m?.readerProgress(job: self, written: o, total: total) }
                limiter.throttleBlocking(bytes: chunk.count) {
                    lock.lock(); defer { lock.unlock() }; return cancelled
                }
            }
            if let total, offset != total {
                throw URLError(.networkConnectionLost)
            }
            do {
                try r.reverify(expectedSize: total ?? expectedSize, expectedModified: readerModified ?? expectedModified)
            } catch {
                try? FileManager.default.removeItem(at: part)
                throw error
            }
        } catch {
            lock.lock(); let stop = cancelled; lock.unlock()
            if stop { return }
            failure = String(describing: error)
        }
        let m = manager, f = failure
        Task { await m?.readerFinished(job: self, error: f) }
    }
}

/// Copies an authorized file URL, including an already mounted share, without involving URLSession.
private final class DownloadFileReader: RandomAccessReader, @unchecked Sendable {
    private let url: URL
    let size: Int64?
    let modifiedAt: Date?
    private let file: FileHandle
    private let lock = NSLock()
    private var cancelled = false

    init(url: URL) throws {
        guard !DownloadManager.isSymbolicLink(url) else {
            throw MediaSourceError.invalidConfiguration("Download source symlink is not allowed")
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes >= 0 else {
            throw MediaSourceError.invalidConfiguration("Download source is not a regular file")
        }
        self.url = url
        size = Int64(bytes)
        modifiedAt = values.contentModificationDate
        file = try FileHandle(forReadingFrom: url)
    }

    func reverify(expectedSize: Int64?, expectedModified: Date?) throws {
        guard !DownloadManager.isSymbolicLink(url) else {
            throw MediaSourceError.invalidConfiguration("Download source symlink detected during copy")
        }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
        guard values.isRegularFile == true, let bytes = values.fileSize, bytes >= 0 else {
            throw MediaSourceError.invalidConfiguration("Download source is no longer a regular file")
        }
        if let expectedSize, Int64(bytes) != expectedSize {
            throw MediaSourceError.invalidConfiguration("Download source size changed during copy")
        }
        if let expectedModified {
            guard let actualMod = values.contentModificationDate,
                  abs(actualMod.timeIntervalSince(expectedModified)) <= 0.001 else {
                throw MediaSourceError.invalidConfiguration("Download source modified during copy")
            }
        }
    }

    func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0 else { throw MediaSourceError.invalidConfiguration("Invalid file range") }
        guard !lock.withLock({ cancelled }) else { throw MediaSourceError.cancelled }
        try file.seek(toOffset: UInt64(offset))
        return try file.read(upToCount: count) ?? Data()
    }

    func cancel() { lock.withLock { cancelled = true } }
}
