import Darwin
import Foundation
import FuseCore
import MediaLibrary
import MediaSources

public extension PlayableItem {
    func openRequest() -> PlayerEngine.OpenRequest {
        var request = PlayerEngine.OpenRequest(url: url.isFileURL ? url.path : url.absoluteString)
        request.options.headers = headers
        request.options.httpConfiguration = proxyRoute?.sessionConfiguration()
        switch authentication {
        case .basic(let user, let password), .digest(let user, let password): request.options.credential = (user, password)
        case nil: break
        }
        request.startTime = resumePosition ?? 0
        if let reader { request.options.source = ReaderLazyByteSource(provider: reader) }
        if let linkRefresher {
            request.options.linkExpires = linkRefresher.expires
            request.options.linkRefresher = { try blockingRefresh(linkRefresher) }
        }
        request.options.allowCrossOriginRedirects = allowsCrossOriginRedirects
        if !url.isFileURL, let title {
            request.options.remoteOpticalImage = ["iso", "img"].contains((title as NSString).pathExtension.lowercased())
        }
        return request
    }
}

/// HTTPSource runs on IO threads; bridge the async provider call with a bounded wait.
private func blockingRefresh(_ refresher: LinkRefresher) throws -> (url: URL, headers: [String: String], expires: Date?) {
    final class Box: @unchecked Sendable { var result: Result<ResolvedLink, Error> = .failure(BackendError.cancelled) }
    let box = Box(); let done = DispatchSemaphore(value: 0)
    let task = Task.detached { do { box.result = .success(try await refresher.refresh()) } catch { box.result = .failure(error) }; done.signal() }
    if done.wait(timeout: .now() + 30) == .timedOut { task.cancel(); throw URLError(.timedOut) }
    let link = try box.result.get()
    return (link.url, link.headers, link.expires)
}

/// Adapts a MediaSources reader to FuseCore's ByteSource; opened on first use so a failed open surfaces as an IO error.
final class ReaderLazyByteSource: ByteSource, @unchecked Sendable {
    private let reader: any RandomAccessReader
    init(provider: ReaderProvider) { reader = LazyReader(provider) }
    var size: Int64? { reader.size }
    func read(at offset: Int64, count: Int) throws -> Data { try reader.read(at: offset, count: count) }
    func cancel() { reader.cancel() }
}

private final class LazyReader: RandomAccessReader, @unchecked Sendable {
    private let provider: ReaderProvider
    private let lock = NSLock()
    private var opened: (any RandomAccessReader)?
    private var cancelled = false
    init(_ provider: ReaderProvider) { self.provider = provider }
    private func get() throws -> any RandomAccessReader {
        lock.lock(); defer { lock.unlock() }
        if cancelled { throw BackendError.cancelled }
        if let opened { return opened }
        let r = try provider.make(); opened = r; return r
    }
    var size: Int64? { try? get().size }
    func read(at offset: Int64, count: Int) throws -> Data { try get().read(at: offset, count: count) }
    func cancel() { lock.lock(); cancelled = true; let r = opened; lock.unlock(); r?.cancel() }
}

public enum BackendError: Error { case notFound, invalidResource, unsupported, cancelled, imageUnavailable, alreadyScanning
    /// The source is unplugged / unmounted / unreachable; nothing was marked missing.
    case sourceOffline(String) }

/// Only the aggregate layer translates source credentials into core IO options.
public struct FuseCoreProber: MediaProber {
    public let lowImpact: Bool
    public init(lowImpact: Bool = false) { self.lowImpact = lowImpact }
    public func probe(url: URL) async throws -> ProbeResult {
        try await probe(PlayableItem(url: url))
    }
    public func probe(_ item: PlayableItem) async throws -> ProbeResult {
        try Task.checkCancellation()
        let token = CancellationToken()
        let lowImpact = self.lowImpact
        let task = Task.detached(priority: .utility) {
            let prevPolicy: Int32
            if lowImpact {
                prevPolicy = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
                _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
            } else {
                prevPolicy = -1
            }
            defer {
                if lowImpact, prevPolicy >= 0 {
                    _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, prevPolicy)
                }
            }
            var request = item.openRequest()
            request.options.cancellationToken = token
            if lowImpact {
                request.options.probeSize = 1_048_576
                request.options.analyzeDuration = 1_000_000
            }
            let demuxer = try Demuxer(url: request.url, options: request.options)
            defer { demuxer.stop() }
            let info = demuxer.info!
            let video = info.videoStreams.first; let audio = info.audioStreams.first
            let hdr: HDRType = video?.color.dolbyVision != nil ? .dolbyVision : (video?.color.transfer == .pq ? .hdr10 : (video?.color.transfer == .hlg ? .hlg : .sdr))
            return ProbeResult(duration: info.duration, width: video?.width, height: video?.height, videoCodec: video?.codec,
                audioCodec: audio?.codec, audioChannels: audio?.channels, container: info.formatName, bitRate: info.bitRate,
                colorTransfer: video?.color.transfer.rawValue, hdrType: hdr)
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { token.cancel(); task.cancel() }
    }
}

/// No token-bearing URL is used as a library file identity.
func resourceURL(connection: UUID, path: String) -> URL {
    var components = URLComponents(); components.scheme = "freefuse"; components.host = connection.uuidString.lowercased()
    components.path = SourcePath.normalize(path)
    return components.url!
}

final class SourceScanAdapter: LibraryScanAccess, @unchecked Sendable {
    let source: any MediaSource
    let root: String
    let configuredPreCacheDetails: Bool
    let skipRemoteProbe: Bool
    let isDiskProtected: Bool
    let requiresIOThrottling: Bool
    var preCacheDetails: Bool { configuredPreCacheDetails && !skipRemoteProbe }
    let excludedPaths: [String]
    let prober: FuseCoreProber

    init(source: any MediaSource, root: String = "/", options: SourceIndexingOptions = SourceIndexingOptions(),
         isDiskProtected: Bool = false, requiresIOThrottling: Bool? = nil) {
        self.source = source
        self.root = SourcePath.normalize(root)
        self.isDiskProtected = isDiskProtected
        let throttled = requiresIOThrottling ?? isDiskProtected
        self.requiresIOThrottling = throttled
        if isDiskProtected {
            // Protected local/rotational/network disks default preCacheDetails to false unless explicitly turned on.
            self.configuredPreCacheDetails = options.preCacheDetailsExplicit == true ? options.preCacheDetails : false
        } else {
            self.configuredPreCacheDetails = options.preCacheDetails
        }
        self.skipRemoteProbe = options.skipRemoteProbe
        self.excludedPaths = options.excludedPaths.map(SourcePath.normalize)
        self.prober = FuseCoreProber(lowImpact: throttled)
    }

    static func isFoldedDiscPath(_ path: String) -> Bool {
        let last = (SourcePath.normalize(path) as NSString).lastPathComponent.uppercased()
        return last == "BDMV" || last == "VIDEO_TS"
    }

    static func isBDMVEntries(_ entries: [SourceEntry]) -> Bool {
        entries.contains {
            !$0.isDirectory && $0.name.caseInsensitiveCompare("index.bdmv") == .orderedSame
        }
    }

    private static let dvdTitleVOBPattern = try! NSRegularExpression(
        pattern: "^VTS_([0-9]{2})_([1-9][0-9]*)\\.VOB$", options: .caseInsensitive)

    private static let discNumberFolderPattern = try! NSRegularExpression(
        pattern: "^(?:disc|disk|cd|bd|dvd)[ ._-]*(\\d{1,2}|[ivx]+)$|^(?:第[一二三四五六七八九十\\d]+[碟盘卷])$",
        options: .caseInsensitive)

    static func isDVDEntries(_ entries: [SourceEntry]) -> Bool {
        var sets: [String: Set<Int>] = [:]
        for entry in entries {
            guard !entry.isDirectory, (entry.size ?? 1) > 0 else { continue }
            let name = entry.name
            let range = NSRange(name.startIndex..., in: name)
            guard let match = dvdTitleVOBPattern.firstMatch(in: name, range: range),
                  let setRange = Range(match.range(at: 1), in: name),
                  let partRange = Range(match.range(at: 2), in: name),
                  let part = Int(name[partRange]) else { continue }
            sets[String(name[setRange]), default: []].insert(part)
        }
        return sets.values.contains { parts in
            let sorted = parts.sorted()
            return !sorted.isEmpty && sorted.enumerated().allSatisfy { $0.element == $0.offset + 1 }
        }
    }

    private static func isDiscNumberFolder(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        return discNumberFolderPattern.firstMatch(in: trimmed, range: range) != nil
    }

    private func rootDiscRelativePath(discFolder: String) -> String {
        if let local = source as? LocalSource {
            var diskURL = local.rootURL
            if root != "/" {
                for component in SourcePath.components(root) {
                    diskURL.appendPathComponent(component, isDirectory: true)
                }
            }
            if diskURL.lastPathComponent.uppercased() == discFolder,
               root != "/" || source.displayName.isEmpty || Self.isFoldedDiscPath(source.displayName) {
                let parent = diskURL.deletingLastPathComponent()
                let parentName = parent.lastPathComponent
                if !parentName.isEmpty, parentName != "/" {
                    if Self.isDiscNumberFolder(parentName) {
                        let grandParentName = parent.deletingLastPathComponent().lastPathComponent
                        if !grandParentName.isEmpty, grandParentName != "/" {
                            return "\(grandParentName)/\(parentName)/\(discFolder)"
                        }
                    }
                    return "\(parentName)/\(discFolder)"
                }
                return discFolder
            }
        }
        if root == "/" {
            if source.displayName.isEmpty || Self.isFoldedDiscPath(source.displayName) {
                return discFolder
            }
            return "\(source.displayName)/\(discFolder)"
        }
        let last = (root as NSString).lastPathComponent
        if last.uppercased() == discFolder {
            let parent = ((root as NSString).deletingLastPathComponent as NSString).lastPathComponent
            if !parent.isEmpty, parent != "/" {
                return "\(parent)/\(discFolder)"
            }
            return discFolder
        }
        return "\(last)/\(discFolder)"
    }

    private func bdmvSummary(path: String, entries: [SourceEntry], fallbackModified: Date?, fallbackSize: Int64?) async -> (size: Int64, modifiedAt: Date) {
        let indexEntry = entries.first { !$0.isDirectory && $0.name.caseInsensitiveCompare("index.bdmv") == .orderedSame }
        let movieObjEntry = entries.first { !$0.isDirectory && $0.name.caseInsensitiveCompare("MovieObject.bdmv") == .orderedSame }
        let modifiedAt = indexEntry?.modified ?? movieObjEntry?.modified ?? fallbackModified ?? Date(timeIntervalSince1970: 0)
        var size = indexEntry?.size ?? fallbackSize ?? 0
        if [.local, .smb, .nfs].contains(source.kind),
           let streamDir = entries.first(where: { $0.isDirectory && $0.name.caseInsensitiveCompare("STREAM") == .orderedSame }),
           let streamFiles = try? await source.list(path: SourcePath.normalize(streamDir.path)) {
            let m2tsSum = streamFiles
                .filter { !$0.isDirectory && $0.fileExtension == "m2ts" }
                .reduce(Int64(0)) { $0 + ($1.size ?? 0) }
            if m2tsSum > 0 { size = m2tsSum }
        }
        return (size, modifiedAt)
    }

    private func dvdSummary(entries: [SourceEntry], fallbackModified: Date?) -> (size: Int64, modifiedAt: Date) {
        let ifoEntry = entries.first { !$0.isDirectory && $0.name.caseInsensitiveCompare("VIDEO_TS.IFO") == .orderedSame }
        let vobEntries = entries.filter { !$0.isDirectory && $0.fileExtension == "vob" }
        let vobSum = vobEntries.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        let modifiedAt = ifoEntry?.modified ?? vobEntries.first?.modified ?? fallbackModified ?? Date(timeIntervalSince1970: 0)
        return (vobSum, modifiedAt)
    }

    func inventory() async throws -> ScanInventory {
        var files: [ScannedFile] = []; var unavailable: [String] = []; var visited = Set<String>(); var identities = Set<String>()
        var directoryIdentities = Set<String>()
        let source = self.source
        // Use the supported 115 listing endpoint. Fetch a few sibling pages while walking
        // the current branch, with CloudRateLimiter retaining control of request starts.
        let prefetch115 = (source as? CloudDriveSource)?.api.provider == .pan115
        var prefetched: [String: Task<[SourceEntry], Error>] = [:]
        defer { for task in prefetched.values { task.cancel() } }

        func list(_ path: String) async throws -> [SourceEntry] {
            if let task = prefetched.removeValue(forKey: path) {
                return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            }
            return try await source.list(path: path)
        }

        func included(_ entry: SourceEntry, in parent: String) -> Bool {
            let path = SourcePath.normalize(entry.path)
            return path != parent && path.hasPrefix(parent == "/" ? "/" : parent + "/")
                && !excludedPaths.contains { path == $0 || path.hasPrefix($0 + "/") }
                && !entry.name.hasPrefix(".") && !["@eadir", "#recycle", "$recycle.bin"].contains(entry.name.lowercased())
        }

        func relative(_ path: String) -> String { root == "/" ? String(path.dropFirst()) : String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        func visit(_ path: String) async throws {
            try Task.checkCancellation()
            guard visited.insert(path).inserted else { return }
            if excludedPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return }
            let entries: [SourceEntry]
            do { entries = try await list(path) }
            catch { if path == root { throw error }; unavailable.append(relative(path)); return }
            if entries.contains(where: { [".ignore", ".nomedia", ".plexignore"].contains($0.name) }) { return }

            // Handle the case where the configured source root itself is a BDMV or VIDEO_TS folder.
            if path == root {
                if Self.isBDMVEntries(entries) {
                    let summary = await bdmvSummary(path: path, entries: entries, fallbackModified: nil, fallbackSize: nil)
                    let rel = rootDiscRelativePath(discFolder: "BDMV")
                    files.append(ScannedFile(relativePath: rel, url: resourceURL(connection: source.id, path: root),
                        size: summary.size, modifiedAt: summary.modifiedAt))
                    return
                }
                if Self.isDVDEntries(entries) {
                    let summary = dvdSummary(entries: entries, fallbackModified: nil)
                    let rel = rootDiscRelativePath(discFolder: "VIDEO_TS")
                    files.append(ScannedFile(relativePath: rel, url: resourceURL(connection: source.id, path: root),
                        size: summary.size, modifiedAt: summary.modifiedAt))
                    return
                }
            }

            let hasSiblingBDMV = entries.contains { $0.isDirectory && $0.name.uppercased() == "BDMV" }
            let hasSiblingDVD = entries.contains { $0.isDirectory && $0.name.uppercased() == "VIDEO_TS" }

            let children = entries.filter { included($0, in: path) }.sorted { $0.path < $1.path }
            var ahead = children.lazy.filter(\.isDirectory).makeIterator()
            func prefetchNext() {
                guard prefetch115 else { return }
                while prefetched.count < 4, let entry = ahead.next() {
                    let directory = SourcePath.normalize(entry.path)
                    let upper = entry.name.uppercased()
                    guard prefetched[directory] == nil, !visited.contains(directory),
                          !(upper == "CERTIFICATE" && hasSiblingBDMV),
                          !(upper == "AUDIO_TS" && hasSiblingDVD) else { continue }
                    prefetched[directory] = Task { try await source.list(path: directory) }
                }
            }
            prefetchNext()
            for entry in children {
                try Task.checkCancellation()
                let normalized = SourcePath.normalize(entry.path)
                if entry.isDirectory {
                    if let identity = entry.identity, !directoryIdentities.insert(identity).inserted {
                        prefetched.removeValue(forKey: normalized)?.cancel()
                        prefetchNext()
                        continue
                    }
                    let upper = entry.name.uppercased()
                    if (upper == "CERTIFICATE" && hasSiblingBDMV) || (upper == "AUDIO_TS" && hasSiblingDVD) {
                        visited.insert(normalized)
                        continue
                    }
                    if upper == "BDMV", let children = try? await list(normalized), Self.isBDMVEntries(children) {
                        visited.insert(normalized)
                        let summary = await bdmvSummary(path: normalized, entries: children, fallbackModified: entry.modified, fallbackSize: entry.size)
                        files.append(ScannedFile(relativePath: relative(normalized), url: resourceURL(connection: source.id, path: normalized),
                            size: summary.size, modifiedAt: summary.modifiedAt))
                        prefetchNext()
                        continue
                    }
                    if upper == "VIDEO_TS", let children = try? await list(normalized), Self.isDVDEntries(children) {
                        visited.insert(normalized)
                        let summary = dvdSummary(entries: children, fallbackModified: entry.modified)
                        files.append(ScannedFile(relativePath: relative(normalized), url: resourceURL(connection: source.id, path: normalized),
                            size: summary.size, modifiedAt: summary.modifiedAt))
                        prefetchNext()
                        continue
                    }
                    try await visit(normalized)
                    prefetchNext()
                }
                else if entry.isVideo {
                    if let identity = entry.identity, !identities.insert(identity).inserted { continue }
                    let stem = (entry.name as NSString).deletingPathExtension.lowercased()
                    guard stem != "sample", !stem.hasSuffix("-sample"), !stem.hasSuffix(".sample") else { continue }
                    // Missing remote validators must force a fresh probe, not masquerade as unchanged.
                    files.append(ScannedFile(relativePath: relative(normalized), url: resourceURL(connection: source.id, path: normalized),
                        size: entry.size ?? -1, modifiedAt: entry.modified ?? Date()))
                }
            }
        }
        try await visit(root)
        return ScanInventory(files: files, unavailable: unavailable)
    }
    func probe(_ file: ScannedFile) async throws -> ProbeResult {
        if skipRemoteProbe || !configuredPreCacheDetails { return ProbeResult() }
        if file.relativePath.lowercased().hasSuffix(".strm") || file.url.pathExtension.lowercased() == "strm" {
            return ProbeResult()
        }
        let foldedDisc = Self.isFoldedDiscPath(file.url.path) || Self.isFoldedDiscPath(file.relativePath)
        if foldedDisc && ![SourceKind.local, .smb, .nfs].contains(source.kind) {
            return ProbeResult()
        }
        let entryName = file.url.lastPathComponent == "/" ? (file.relativePath as NSString).lastPathComponent : file.url.lastPathComponent
        let item = try await source.playable(for: SourceEntry(name: entryName, isDirectory: foldedDisc, path: file.url.path))
        if foldedDisc && !item.url.isFileURL {
            return ProbeResult()
        }
        return try await prober.probe(item)
    }
}

/// Bounded sidecar staging preserves the directory structure expected by the existing NFO provider.
actor SourceLocalizer: MetadataLocalizer {
    let registry: SourceRegistry
    let directory: URL
    let cacheGovernance: CacheGovernance?
    init(registry: SourceRegistry, directory: URL, cacheGovernance: CacheGovernance? = nil) {
        self.registry = registry; self.directory = directory; self.cacheGovernance = cacheGovernance
    }
    func localize(_ query: MetadataQuery) async throws -> MetadataQuery {
        guard let first = query.fileURLs.first, first.scheme == "freefuse", let host = first.host, let id = UUID(uuidString: host) else { return query }
        let source = try await registry.source(id: id)
        let base = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        func local(_ url: URL) -> URL { base.appendingPathComponent(SourcePath.normalize(url.path).dropFirst().description) }
        var directories = Set(query.fileURLs.map { $0.deletingLastPathComponent().path })
        if let folder = query.folderURL { directories.insert(folder.path) }
        var wroteSidecar = false
        for path in directories.sorted() {
            try Task.checkCancellation()
            let entries = try await source.list(path: path)
            let target = local(resourceURL(connection: id, path: path))
            let presentNames = Set(entries.map(\.name))
            if let cached = try? FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil) {
                for file in cached where !presentNames.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
            }
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let allowed: Set<String> = ["nfo", "xml", "jpg", "jpeg", "png", "webp"]
            for entry in entries where !entry.isDirectory {
                let destination = target.appendingPathComponent(entry.name)
                guard entry.name == (entry.name as NSString).lastPathComponent else { continue }
                if entry.isVideo {
                    if !FileManager.default.fileExists(atPath: destination.path) { try Data().write(to: destination, options: .atomic) }
                } else if allowed.contains(entry.fileExtension) {
                    if Self.isLocalSidecarUpToDate(at: destination, remoteSize: entry.size, remoteModified: entry.modified) {
                        cacheGovernance?.touchFile(at: destination)
                        continue
                    }
                    let item = try await source.playable(for: entry)
                    let data = try await ResourceReader.read(item, limit: entry.fileExtension == "nfo" ? 2 << 20 : 16 << 20)
                    try data.write(to: destination, options: .atomic)
                    wroteSidecar = true
                    // Store remote validator in an xattr instead of overwriting `modificationDate`, so
                    // CacheGovernance L3 30-day TTL and 60s write-protection always track local write time.
                    if let remoteMod = entry.modified {
                        Self.writeRemoteFingerprint(at: destination, remoteSize: Int64(data.count), remoteModified: remoteMod)
                    }
                }
            }
        }
        var result = query
        result.fileURLs = query.fileURLs.map(local); result.folderURL = query.folderURL.map(local)
        result.episodeFiles = query.episodeFiles.map { EpisodeFileRef(seasonNumber: $0.seasonNumber, episodeNumber: $0.episodeNumber, url: local($0.url)) }
        if wroteSidecar, let cacheGovernance {
            Task { try? await cacheGovernance.enforceL3Bounds() }
        }
        return result
    }

    private static let remoteFingerprintAttr = "dev.freefuse.remote-sidecar"

    static func remoteFingerprint(size: Int64, modified: Date) -> String {
        let millisDouble = (modified.timeIntervalSince1970 * 1000.0).rounded()
        let millis: Int64
        if !millisDouble.isFinite {
            millis = 0
        } else if millisDouble >= Double(Int64.max) {
            millis = Int64.max
        } else if millisDouble <= Double(Int64.min) {
            millis = Int64.min
        } else {
            millis = Int64(millisDouble)
        }
        return "\(size)|\(millis)"
    }

    static func writeRemoteFingerprint(at url: URL, remoteSize: Int64, remoteModified: Date) {
        let value = remoteFingerprint(size: remoteSize, modified: remoteModified)
        _ = value.withCString { cstr in
            setxattr(url.path, remoteFingerprintAttr, cstr, strlen(cstr), 0, XATTR_NOFOLLOW)
        }
    }

    static func readRemoteFingerprint(at url: URL) -> String? {
        let length = getxattr(url.path, remoteFingerprintAttr, nil, 0, 0, XATTR_NOFOLLOW)
        guard length > 0, length < 256 else { return nil }
        var buffer = [UInt8](repeating: 0, count: length)
        let read = getxattr(url.path, remoteFingerprintAttr, &buffer, length, 0, XATTR_NOFOLLOW)
        guard read == length else { return nil }
        return String(bytes: buffer, encoding: .utf8)
    }

    static func isLocalSidecarUpToDate(at url: URL, remoteSize: Int64?, remoteModified: Date?) -> Bool {
        guard let remoteSize, remoteSize >= 0, let remoteModified else {
            return false
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let localSize = (attrs[.size] as? NSNumber)?.int64Value,
              localSize == remoteSize else {
            return false
        }
        return readRemoteFingerprint(at: url) == remoteFingerprint(size: remoteSize, modified: remoteModified)
    }
}

enum ResourceReader {
    static func subtitleItem(_ url: URL, for media: PlayableItem) -> PlayableItem {
        let usesMediaCredentials = HTTPHeaderSanitizer.sameOrigin(url, media.url)
        return PlayableItem(
            url: url,
            headers: usesMediaCredentials ? media.headers : [:],
            authentication: usesMediaCredentials ? media.authentication : nil,
            allowsCrossOriginRedirects: media.allowsCrossOriginRedirects,
            proxyRoute: media.proxyRoute
        )
    }

    static func read(_ item: PlayableItem, limit: Int, configuration: URLSessionConfiguration = .ephemeral) async throws -> Data {
        if let provider = item.reader {
            return try await Task.detached(priority: .utility) {
                let reader = try provider.make(); defer { reader.cancel() }
                if let size = reader.size, size > Int64(limit) { throw BackendError.invalidResource }
                var data = Data(); var offset: Int64 = 0
                while true {
                    try Task.checkCancellation()
                    let chunk = try reader.read(at: offset, count: min(1 << 20, limit + 1 - data.count))
                    if chunk.isEmpty { break }
                    data.append(chunk); offset += Int64(chunk.count)
                    guard data.count <= limit else { throw BackendError.invalidResource }
                }
                return data
            }.value
        }
        if item.url.isFileURL {
            let handle = try FileHandle(forReadingFrom: item.url); defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw BackendError.invalidResource }; return data
        }
        var request = URLRequest(url: item.url)
        item.headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        var credential: URLCredential?
        switch item.authentication {
        case .basic(let u, let p), .digest(let u, let p): credential = URLCredential(user: u, password: p, persistence: .forSession)
        case nil: break
        }
        let sessionConfig = item.proxyRoute?.sessionConfiguration()
            ?? (configuration.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        sessionConfig.httpShouldSetCookies = false
        sessionConfig.httpCookieStorage = nil
        let session = URLSession(
            configuration: sessionConfig,
            delegate: ResourceAuth(credential: credential, origin: item.url, allowCrossOrigin: item.allowsCrossOriginRedirects),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), response.expectedContentLength <= limit else { throw BackendError.invalidResource }
        var data = Data()
        for try await byte in bytes { guard data.count < limit else { throw BackendError.invalidResource }; data.append(byte) }
        return data
    }
}

private final class ResourceAuth: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let credential: URLCredential?
    let origin: URL
    let allowCrossOrigin: Bool
    init(credential: URLCredential?, origin: URL, allowCrossOrigin: Bool) {
        self.credential = credential
        self.origin = origin
        self.allowCrossOrigin = allowCrossOrigin
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let method = space.authenticationMethod
        let originScheme = origin.scheme?.lowercased() ?? ""
        let expectedPort = origin.port ?? (originScheme == "https" ? 443 : 80)
        let expectedProto = originScheme == "https" ? NSURLProtectionSpaceHTTPS : NSURLProtectionSpaceHTTP
        if space.host.lowercased() == origin.host?.lowercased(), space.port == expectedPort, space.protocol == expectedProto,
           !space.isProxy(), challenge.previousFailureCount < 2,
           [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(method), let credential {
            completionHandler(.useCredential, credential)
        } else { completionHandler(.performDefaultHandling, nil) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let validated = HTTPHeaderSanitizer.validatedRedirect(
            origin: origin,
            previousHop: response.url,
            newRequest: request,
            allowCrossOrigin: allowCrossOrigin
        ) else {
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(validated)
    }
}
