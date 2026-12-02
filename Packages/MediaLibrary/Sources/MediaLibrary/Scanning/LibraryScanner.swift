import Foundation
import GRDB

/// Progress events emitted while scanning.
public struct ScanProgress: Sendable, Equatable {
    public enum Phase: String, Sendable, Equatable {
        case enumerating, probing, linking, metadata, finished, failed
    }

    public var sourceID: Int64
    public var phase: Phase
    /// Items processed in the current phase.
    public var processed: Int
    /// Total items in the current phase (0 while unknown).
    public var total: Int
    public var currentPath: String?
    /// Set on `.finished`.
    public var summary: ScanSummary?
    /// Set on `.failed`.
    public var errorMessage: String?

    public var fractionCompleted: Double {
        total > 0 ? Double(processed) / Double(total) : (phase == .finished ? 1 : 0)
    }
}

/// What a scan changed.
public struct ScanSummary: Sendable, Equatable, Codable {
    public init() {}
    public var filesFound = 0
    public var added = 0
    public var updated = 0
    public var unchanged = 0
    public var missing = 0
    public var restored = 0
    public var probeFailures = 0
    public var newMovieIDs: [Int64] = []
    public var newSeriesIDs: [Int64] = []
    /// Existing series that received newly linked episodes in this scan (need episode metadata backfill).
    public var updatedSeriesIDs: [Int64] = []
    public var errors: [String] = []
}

public enum ScanError: Error, Sendable, Equatable {
    case sourceNotFound(Int64)
    case unsupportedSource(SourceKind)
    case alreadyScanning(Int64)
    case rootNotReachable(String)
}

/// Walks a source, keeps `media_file` in sync and links files to works.
///
/// Incremental: a file whose size and modification date did not change is
/// not probed again. Files that disappeared are flagged `isMissing` (their
/// playback history is kept). Folders containing a `.ignore` (or `.nomedia`,
/// `.plexignore`) file are skipped entirely.
public actor LibraryScanner {
    public let database: LibraryDatabase
    public let prober: any MediaProber
    public let metadata: MetadataManager?
    public let probeConcurrency: Int
    public let diskProfileDetector: DiskProfileDetector
    /// 每次启动一个 probe 任务前的等待（默认 0 = 不等待）。用来错开磁盘读取与网络探测的峰值。
    public var probeSpacing: Duration = .milliseconds(0)
    /// 外接/机械盘护盘：默认跳过扫盘阶段的打开探测，并在按需探测时强制单并发 + 80ms 间隔 + IO 限速。
    public var respectsDiskProtection: Bool = true
    public var preCacheDetailsForProtectedDisks: Bool = false

    /// 设置探测间隔（跨 actor 调用入口；Backend 在本地来源上设 15 毫秒）。
    public func setProbeSpacing(_ spacing: Duration) { probeSpacing = spacing }
    public func setRespectsDiskProtection(_ enabled: Bool) { respectsDiskProtection = enabled }
    public func setPreCacheDetailsForProtectedDisks(_ enabled: Bool) { preCacheDetailsForProtectedDisks = enabled }
    private var scanning: Set<Int64> = []

    public init(database: LibraryDatabase, prober: any MediaProber = FFProbeMediaProber(),
                metadata: MetadataManager? = nil, probeConcurrency: Int = 4,
                diskProfileDetector: DiskProfileDetector = .shared) {
        self.database = database
        self.prober = prober
        self.metadata = metadata
        self.probeConcurrency = max(1, probeConcurrency)
        self.diskProfileDetector = diskProfileDetector
    }

    // MARK: Sources

    /// Registers a local folder (or returns the existing source for that path).
    @discardableResult
    public func addLocalSource(name: String? = nil, path: String) async throws -> Source {
        let root = URL(fileURLWithPath: path).standardizedFileURL.path
        return try await database.writer.write { db in
            if let existing = try Source.filter(Column("rootPath") == root).fetchOne(db) { return existing }
            return try Source(name: name ?? (root as NSString).lastPathComponent, kind: .local, rootPath: root)
                .insertAndFetch(db)
        }
    }

    // MARK: Scanning

    /// Scans a source, streaming progress. The stream ends after a
    /// `.finished` or `.failed` event. Cancelling the consuming task cancels
    /// the scan.
    public nonisolated func scan(sourceID: Int64) -> AsyncStream<ScanProgress> {
        AsyncStream { continuation in
            let task = Task {
                do {
                    _ = try await self.scanAndWait(sourceID: sourceID) { continuation.yield($0) }
                } catch {
                    continuation.yield(ScanProgress(sourceID: sourceID, phase: .failed, processed: 0, total: 0,
                                                    errorMessage: String(describing: error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Scans a source and returns the summary.
    @discardableResult
    public func scanAndWait(sourceID: Int64, access: (any LibraryScanAccess)? = nil,
                            progress: (@Sendable (ScanProgress) -> Void)? = nil) async throws -> ScanSummary {
        guard !scanning.contains(sourceID) else { throw ScanError.alreadyScanning(sourceID) }
        scanning.insert(sourceID)
        defer { scanning.remove(sourceID) }

        let emit: @Sendable (ScanProgress.Phase, Int, Int, String?) -> Void = { phase, done, total, path in
            progress?(ScanProgress(sourceID: sourceID, phase: phase, processed: done, total: total, currentPath: path))
        }

        guard let source = try await database.reader.read({ try Source.fetchOne($0, key: sourceID) }) else {
            throw ScanError.sourceNotFound(sourceID)
        }
        guard source.kind == .local || access != nil else { throw ScanError.unsupportedSource(source.kind) }
        emit(.enumerating, 0, 0, nil)
        let isDiskProtected: Bool
        let requiresIOThrottling: Bool
        let skipProbeForDiskProtection: Bool
        let inventory: ScanInventory
        if let access {
            isDiskProtected = access.isDiskProtected
            requiresIOThrottling = access.requiresIOThrottling
            skipProbeForDiskProtection = false
            inventory = try await access.inventory()
        } else {
            let root = URL(fileURLWithPath: source.rootPath)
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &directory), directory.boolValue else {
                throw ScanError.rootNotReachable(root.path)
            }
            let profile = diskProfileDetector.detect(url: root)
            isDiskProtected = respectsDiskProtection && profile.isProtectedByDefault
            requiresIOThrottling = isDiskProtected && profile.requiresIOThrottling
            skipProbeForDiskProtection = isDiskProtected && !preCacheDetailsForProtectedDisks
            let enumeration = Task.detached(priority: .utility) { try Self.enumerateInventory(root: root) }
            inventory = try await withTaskCancellationHandler { try await enumeration.value } onCancel: { enumeration.cancel() }
        }
        let found = inventory.files
        try Task.checkCancellation()

        var summary = ScanSummary()
        summary.filesFound = found.count
        let existing = try await database.reader.read { db in
            try MediaFile.filter(Column("sourceID") == sourceID).fetchAll(db)
        }
        let existingByPath = Dictionary(existing.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })

        var toProbe: [FoundFile] = []
        var restoredIDs: [Int64] = []
        for file in found {
            if let old = existingByPath[file.relativePath] {
                let isStrm = file.url.pathExtension.lowercased() == "strm"
                let isDiscDeferred = old.container == "bdmv" || old.container == "video_ts"
                let deferredAccepted = old.probeState == "deferred"
                    && (access?.preCacheDetails == false || skipProbeForDiskProtection || isStrm || isDiscDeferred)
                if old.size == file.size, abs(old.modifiedAt.timeIntervalSince(file.modifiedAt)) < 1,
                   (old.probedAt != nil || deferredAccepted) {
                    if old.isMissing, let id = old.id { restoredIDs.append(id) } else { summary.unchanged += 1 }
                } else {
                    toProbe.append(file)
                }
            } else {
                toProbe.append(file)
            }
        }
        let foundPaths = Set(found.map(\.relativePath))
        let missingIDs = existing.filter { !$0.isMissing && !foundPaths.contains($0.path) && inventory.confirmsAbsence(of: $0.path) }.compactMap(\.id)

        // 2. Probe new / changed files.
        let probes = try await probeAll(toProbe, access: access, requiresIOThrottling: requiresIOThrottling, skipProbeForDiskProtection: skipProbeForDiskProtection, emit: emit)
        try Task.checkCancellation()

        // 3. Write files and links (fast zero-write path when incremental scan sees no file changes).
        emit(.linking, 0, found.count, nil)
        let hasUnlinked: Bool
        if toProbe.isEmpty && restoredIDs.isEmpty && missingIDs.isEmpty && source.lastScannedAt != nil {
            hasUnlinked = (try? await database.reader.read { db in
                try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM media_file f
                        WHERE f.sourceID = ? AND f.isMissing = 0
                          AND NOT EXISTS (SELECT 1 FROM file_link l WHERE l.mediaFileID = f.id)
                          AND NOT EXISTS (SELECT 1 FROM extra x WHERE x.mediaFileID = f.id)
                    )
                    """, arguments: [sourceID])
            }) ?? true
        } else {
            hasUnlinked = true
        }
        if toProbe.isEmpty && restoredIDs.isEmpty && missingIDs.isEmpty && !hasUnlinked {
            emit(.linking, found.count, found.count, nil)
            let final = summary
            progress?(ScanProgress(sourceID: sourceID, phase: .finished, processed: found.count, total: found.count,
                                   summary: final))
            return final
        }

        let now = Date()
        let toWrite = toProbe
        let restored = restoredIDs
        let writeResult = try await database.writer.write { db -> ScanSummary in
            var s = ScanSummary()
            for file in toWrite {
                let probe = probes[file.relativePath]
                if probe?.result == nil { s.probeFailures += 1 }
                if var old = existingByPath[file.relativePath] {
                    old.size = file.size
                    old.modifiedAt = file.modifiedAt
                    old.isMissing = false
                    old.updatedAt = now
                    old.apply(probe?.result, at: now)
                    try old.update(db)
                    s.updated += 1
                } else {
                    var record = MediaFile(sourceID: sourceID, path: file.relativePath, url: file.url.absoluteString,
                                           fileName: file.url.lastPathComponent, size: file.size,
                                           modifiedAt: file.modifiedAt, addedAt: now, updatedAt: now)
                    record.apply(probe?.result, at: now)
                    _ = try record.insertAndFetch(db)
                    s.added += 1
                }
                if let error = probe?.error { s.errors.append("\(file.relativePath): \(error)") }
            }
            if !restored.isEmpty {
                try MediaFile.filter(keys: restored).updateAll(db, Column("isMissing").set(to: false),
                                                                  Column("updatedAt").set(to: now))
                s.restored = restored.count
            }
            if !missingIDs.isEmpty {
                try MediaFile.filter(keys: missingIDs).updateAll(db, Column("isMissing").set(to: true),
                                                                 Column("updatedAt").set(to: now))
                s.missing = missingIDs.count
            }

            // Link every present file of this source that has no link / extra row yet.
            let unlinked = try MediaFile.fetchAll(db, sql: """
                SELECT f.* FROM media_file f
                WHERE f.sourceID = ? AND f.isMissing = 0
                  AND NOT EXISTS (SELECT 1 FROM file_link l WHERE l.mediaFileID = f.id)
                  AND NOT EXISTS (SELECT 1 FROM extra x WHERE x.mediaFileID = f.id)
                ORDER BY f.path
                """, arguments: [sourceID])
            let parsed = unlinked.map { file -> (MediaFile, ParsedMedia) in
                var p = FilenameParser.parse(path: file.path)
                if p.title.isEmpty, let url = file.fileURL, url.isFileURL {
                    let nameUpper = url.lastPathComponent.uppercased()
                    if nameUpper == "BDMV" || nameUpper == "VIDEO_TS" {
                        var parentDir = url.deletingLastPathComponent()
                        if FilenameParser.isDiscNumberFolder(parentDir.lastPathComponent) {
                            if p.versionLabel == nil { p.versionLabel = parentDir.lastPathComponent }
                            parentDir = parentDir.deletingLastPathComponent()
                        }
                        let folderParsed = FilenameParser.cleanTitle(FilenameParser.stripTags(parentDir.lastPathComponent))
                        if !folderParsed.title.isEmpty, !FilenameParser.isGenericName(folderParsed.title) {
                            p.title = folderParsed.title
                            p.year = p.year ?? folderParsed.year
                        } else {
                            let sourceParsed = FilenameParser.cleanTitle(FilenameParser.stripTags(source.name))
                            if !sourceParsed.title.isEmpty, !FilenameParser.isGenericName(sourceParsed.title) {
                                p.title = sourceParsed.title
                                p.year = p.year ?? sourceParsed.year
                            }
                        }
                    }
                }
                return (file, p)
            }
            var movieIDs = Set<Int64>(), seriesIDs = Set<Int64>(), createdEpisodeSeriesIDs = Set<Int64>()
            let moviesBefore = Set(try Int64.fetchAll(db, sql: "SELECT id FROM movie"))
            let seriesBefore = Set(try Int64.fetchAll(db, sql: "SELECT id FROM series"))
            // Works first, extras last so that their owners exist.
            for (file, p) in parsed.sorted(by: { ($0.1.kind == .extra ? 1 : 0) < ($1.1.kind == .extra ? 1 : 0) }) {
                var file = file
                file.kind = p.kind
                try file.update(db)
                let r = try LibraryLinker.link(file: file, parsed: p, in: db)
                movieIDs.formUnion(r.movieIDs)
                seriesIDs.formUnion(r.seriesIDs)
                createdEpisodeSeriesIDs.formUnion(r.createdEpisodeSeriesIDs)
            }
            for id in movieIDs { try SearchIndex.update(movieID: id, in: db) }
            for id in seriesIDs { try SearchIndex.update(seriesID: id, in: db) }
            let newSeriesSet = seriesIDs.subtracting(seriesBefore)
            s.newMovieIDs = movieIDs.subtracting(moviesBefore).sorted()
            s.newSeriesIDs = newSeriesSet.sorted()
            s.updatedSeriesIDs = createdEpisodeSeriesIDs.subtracting(newSeriesSet).sorted()

            var source = source
            source.lastScannedAt = now
            try source.update(db)
            return s
        }
        summary.added = writeResult.added
        summary.updated = writeResult.updated
        summary.restored = writeResult.restored
        summary.missing = writeResult.missing
        summary.probeFailures = writeResult.probeFailures
        summary.newMovieIDs = writeResult.newMovieIDs
        summary.newSeriesIDs = writeResult.newSeriesIDs
        summary.updatedSeriesIDs = writeResult.updatedSeriesIDs
        summary.errors = writeResult.errors
        emit(.linking, found.count, found.count, nil)

        // 4. Metadata for new works and existing series that gained new episodes.
        if let metadata {
            let seriesToRefresh = summary.newSeriesIDs + summary.updatedSeriesIDs
            let total = summary.newMovieIDs.count + seriesToRefresh.count
            var done = 0
            emit(.metadata, 0, total, nil)
            for id in summary.newMovieIDs {
                try Task.checkCancellation()
                do { summary.errors += try await metadata.refreshMovie(id: id) }
                catch is CancellationError { throw CancellationError() }
                catch { summary.errors.append("movie \(id): \(error)") }
                done += 1
                emit(.metadata, done, total, nil)
                // 连续网络请求之间留一点空档，别把 TMDB 之类打到限流。
                try? await Task.sleep(for: .milliseconds(120))
            }
            for id in seriesToRefresh {
                try Task.checkCancellation()
                do { summary.errors += try await metadata.refreshSeries(id: id) }
                catch is CancellationError { throw CancellationError() }
                catch { summary.errors.append("series \(id): \(error)") }
                done += 1
                emit(.metadata, done, total, nil)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }

        let final = summary
        progress?(ScanProgress(sourceID: sourceID, phase: .finished, processed: found.count, total: found.count,
                               summary: final))
        return final
    }

    // MARK: Probing

    private struct ProbeOutcome: Sendable {
        var result: ProbeResult?
        var error: String?
    }

    private func probeAll(_ files: [FoundFile], access: (any LibraryScanAccess)?,
                          requiresIOThrottling: Bool, skipProbeForDiskProtection: Bool,
                          emit: @escaping @Sendable (ScanProgress.Phase, Int, Int, String?) -> Void) async throws
        -> [String: ProbeOutcome] {
        guard !files.isEmpty else { return [:] }
        if skipProbeForDiskProtection || access?.preCacheDetails == false {
            emit(.probing, files.count, files.count, nil)
            return Dictionary(uniqueKeysWithValues: files.map { ($0.relativePath, ProbeOutcome(result: ProbeResult(), error: nil)) })
        }
        let prober = prober
        let limit = requiresIOThrottling ? 1 : probeConcurrency
        let spacing = requiresIOThrottling ? max(probeSpacing, .milliseconds(80)) : probeSpacing
        emit(.probing, 0, files.count, nil)
        return try await withThrowingTaskGroup(of: (String, ProbeOutcome).self) { group in
            var results: [String: ProbeOutcome] = [:]
            var iterator = files.makeIterator()
            func addNext() -> Bool {
                guard let file = iterator.next() else { return false }
                group.addTask {
                    // 错开启动：间隔为 0 时直接开始；等待发生在任务内部，不会拖住已有结果的收集。
                    if spacing > .zero { try? await Task.sleep(for: spacing) }
                    do {
                        if access == nil && file.url.pathExtension.lowercased() == "strm" {
                            return (file.relativePath, ProbeOutcome(result: ProbeResult(), error: nil))
                        }
                        if let access {
                            return (file.relativePath, ProbeOutcome(result: try await access.probe(file), error: nil))
                        }
                        if requiresIOThrottling, let ff = prober as? FFProbeMediaProber {
                            return (file.relativePath, ProbeOutcome(result: try await ff.probe(url: file.url, options: .diskProtected), error: nil))
                        }
                        return (file.relativePath, ProbeOutcome(result: try await prober.probe(url: file.url), error: nil))
                    } catch {
                        return (file.relativePath, ProbeOutcome(result: nil, error: String(describing: error)))
                    }
                }
                return true
            }
            for _ in 0..<limit where !addNext() { break }
            while let (path, outcome) = try await group.next() {
                try Task.checkCancellation()
                results[path] = outcome
                emit(.probing, results.count, files.count, path)
                _ = addNext()
            }
            return results
        }
    }

    // MARK: Enumeration

    typealias FoundFile = ScannedFile

    static let ignoreMarkers = [".ignore", ".nomedia", ".plexignore"]
    static let skippedFolders: Set<String> = ["@eadir", "#recycle", "$recycle.bin", "lost+found", ".trash",
                                              "#snapshot", ".appledouble", "system volume information"]

    private static let dvdTitleVOBPattern = try! NSRegularExpression(
        pattern: "^VTS_([0-9]{2})_([1-9][0-9]*)\\.VOB$", options: .caseInsensitive)

    /// Mirrors `DiscDetector.detect` in FuseCore: requires `index.bdmv` so unplayable partial BDMV folders are not collapsed.
    static func isBDMVDirectory(_ dir: URL) -> Bool {
        guard dir.lastPathComponent.uppercased() == "BDMV" else { return false }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return false
        }
        return children.contains { child in
            guard child.lastPathComponent.caseInsensitiveCompare("index.bdmv") == .orderedSame else { return false }
            let vals = try? child.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey])
            return vals?.isRegularFile == true || vals?.isDirectory == false
        }
    }

    /// Mirrors `DiscDetector.detect` in FuseCore: requires at least one contiguous non-empty `VTS_xx_1..N.VOB` title set.
    static func isVideoTSDirectory(_ dir: URL) -> Bool {
        guard dir.lastPathComponent.uppercased() == "VIDEO_TS" else { return false }
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            return false
        }
        var sets: [String: Set<Int>] = [:]
        for child in children {
            let name = child.lastPathComponent
            let range = NSRange(name.startIndex..., in: name)
            guard let match = dvdTitleVOBPattern.firstMatch(in: name, range: range),
                  let setRange = Range(match.range(at: 1), in: name),
                  let partRange = Range(match.range(at: 2), in: name),
                  let part = Int(name[partRange]),
                  let vals = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  vals.isRegularFile == true,
                  (vals.fileSize ?? 0) > 0 else { continue }
            sets[String(name[setRange]), default: []].insert(part)
        }
        return sets.values.contains { parts in
            let sorted = parts.sorted()
            return !sorted.isEmpty && sorted.enumerated().allSatisfy { $0.element == $0.offset + 1 }
        }
    }

    static func discDirectoryStats(_ dir: URL) -> (size: Int64, modifiedAt: Date) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var totalSize: Int64 = 0
        var latest = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date(timeIntervalSince1970: 0)
        if let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator {
                guard let vals = try? fileURL.resourceValues(forKeys: Set(keys)), vals.isRegularFile == true else { continue }
                totalSize += Int64(vals.fileSize ?? 0)
                if let m = vals.contentModificationDate, m > latest { latest = m }
            }
        }
        return (totalSize, latest)
    }

    /// Recursively lists video files under `root`.
    static func enumerate(root: URL) throws -> [FoundFile] { try enumerateInventory(root: root).files }

    static func enumerateInventory(root: URL) throws -> ScanInventory {
        if isBDMVDirectory(root) || isVideoTSDirectory(root) {
            let stats = discDirectoryStats(root)
            return ScanInventory(files: [FoundFile(relativePath: "", url: root.standardizedFileURL,
                                                   size: stats.size, modifiedAt: stats.modifiedAt)],
                                 unavailable: [])
        }
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var results: [FoundFile] = []
        var unavailable: [String] = []
        var visited = Set<String>()
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path

        func visit(_ dir: URL) throws {
            try Task.checkCancellation()
            let resolved = dir.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved == rootPath || resolved.hasPrefix(rootPath + "/"), visited.insert(resolved).inserted else { return }
            if ignoreMarkers.contains(where: { fm.fileExists(atPath: dir.appendingPathComponent($0).path) }) { return }
            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants])
            } catch {
                if dir == root { throw error }
                unavailable.append(String(resolved.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
                return
            }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let values = try? child.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if skippedFolders.contains(child.lastPathComponent.lowercased()) { continue }
                    if isBDMVDirectory(child) || isVideoTSDirectory(child) {
                        let stats = discDirectoryStats(child)
                        let fullPath = child.standardizedFileURL.resolvingSymlinksInPath().path
                        var relative = fullPath.hasPrefix(rootPath) ? String(fullPath.dropFirst(rootPath.count)) : child.lastPathComponent
                        while relative.hasPrefix("/") { relative.removeFirst() }
                        results.append(FoundFile(relativePath: relative, url: child.standardizedFileURL,
                                                 size: stats.size, modifiedAt: stats.modifiedAt))
                        continue
                    }
                    try visit(child)
                } else if values?.isRegularFile == true, FilenameParser.isVideoFile(child.lastPathComponent) {
                    let stem = child.deletingPathExtension().lastPathComponent.lowercased()
                    if stem == "sample" || stem.hasSuffix("-sample") || stem.hasSuffix(".sample") { continue }
                    let fullPath = child.standardizedFileURL.resolvingSymlinksInPath().path
                    var relative = fullPath.hasPrefix(rootPath) ? String(fullPath.dropFirst(rootPath.count)) : child.lastPathComponent
                    while relative.hasPrefix("/") { relative.removeFirst() }
                    results.append(FoundFile(relativePath: relative, url: child.standardizedFileURL,
                                             size: Int64(values?.fileSize ?? 0),
                                             modifiedAt: values?.contentModificationDate ?? Date(timeIntervalSince1970: 0)))
                }
            }
        }
        try visit(root)
        return ScanInventory(files: results, unavailable: unavailable)
    }
}

extension MediaFile {
    mutating func apply(_ probe: ProbeResult?, at date: Date) {
        guard let probe else { probedAt = nil; probeState = "failed"; return }
        let isDeferred = probe.duration == nil && probe.videoCodec == nil && probe.width == nil
        duration = probe.duration
        width = probe.width
        height = probe.height
        hdrType = isDeferred ? nil : probe.hdrType
        videoCodec = probe.videoCodec
        audioCodec = probe.audioCodec
        audioChannels = probe.audioChannels
        container = probe.container
        bitRate = probe.bitRate
        probeState = isDeferred ? "deferred" : "ready"
        probedAt = isDeferred ? nil : date
    }
}
