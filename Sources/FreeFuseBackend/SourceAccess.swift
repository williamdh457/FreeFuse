import Foundation
import FuseCore
import MediaLibrary
import MediaSources

public extension PlayableItem {
    func openRequest() -> PlayerEngine.OpenRequest {
        var request = PlayerEngine.OpenRequest(url: url.isFileURL ? url.path : url.absoluteString)
        request.options.headers = headers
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
    public init() {}
    public func probe(url: URL) async throws -> ProbeResult {
        try await probe(PlayableItem(url: url))
    }
    public func probe(_ item: PlayableItem) async throws -> ProbeResult {
        try Task.checkCancellation()
        let token = CancellationToken()
        let task = Task.detached(priority: .utility) {
            var request = item.openRequest(); request.options.cancellationToken = token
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
    let preCacheDetails: Bool
    let excludedPaths: [String]
    let prober = FuseCoreProber()
    init(source: any MediaSource, root: String = "/", options: SourceIndexingOptions = SourceIndexingOptions()) { self.source = source; self.root = SourcePath.normalize(root); preCacheDetails = options.preCacheDetails; excludedPaths = options.excludedPaths.map(SourcePath.normalize) }
    func inventory() async throws -> ScanInventory {
        var files: [ScannedFile] = []; var unavailable: [String] = []; var visited = Set<String>(); var identities = Set<String>()
        var directoryIdentities = Set<String>()
        func relative(_ path: String) -> String { root == "/" ? String(path.dropFirst()) : String(path.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        func visit(_ path: String) async throws {
            try Task.checkCancellation()
            guard visited.insert(path).inserted else { return }
            if excludedPaths.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return }
            let entries: [SourceEntry]
            do { entries = try await source.list(path: path) }
            catch { if path == root { throw error }; unavailable.append(relative(path)); return }
            if entries.contains(where: { [".ignore", ".nomedia", ".plexignore"].contains($0.name) }) { return }
            for entry in entries.sorted(by: { $0.path < $1.path }) {
                try Task.checkCancellation()
                let normalized = SourcePath.normalize(entry.path)
                guard normalized != path, normalized.hasPrefix(path == "/" ? "/" : path + "/"),
                      !entry.name.hasPrefix("."), !["@eadir", "#recycle", "$recycle.bin"].contains(entry.name.lowercased()) else { continue }
                if entry.isDirectory {
                    if let identity = entry.identity, !directoryIdentities.insert(identity).inserted { continue }
                    try await visit(normalized)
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
        if !preCacheDetails { return ProbeResult() }
        let item = try await source.playable(for: SourceEntry(name: file.url.lastPathComponent, isDirectory: false, path: file.url.path))
        return try await prober.probe(item)
    }
}

/// Bounded sidecar staging preserves the directory structure expected by the existing NFO provider.
actor SourceLocalizer: MetadataLocalizer {
    let registry: SourceRegistry
    let directory: URL
    init(registry: SourceRegistry, directory: URL) { self.registry = registry; self.directory = directory }
    func localize(_ query: MetadataQuery) async throws -> MetadataQuery {
        guard let first = query.fileURLs.first, first.scheme == "freefuse", let host = first.host, let id = UUID(uuidString: host) else { return query }
        let source = try await registry.source(id: id)
        let base = directory.appendingPathComponent(id.uuidString, isDirectory: true)
        func local(_ url: URL) -> URL { base.appendingPathComponent(SourcePath.normalize(url.path).dropFirst().description) }
        var directories = Set(query.fileURLs.map { $0.deletingLastPathComponent().path })
        if let folder = query.folderURL { directories.insert(folder.path) }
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
                    let item = try await source.playable(for: entry)
                    let data = try await ResourceReader.read(item, limit: entry.fileExtension == "nfo" ? 2 << 20 : 16 << 20)
                    try data.write(to: destination, options: .atomic)
                }
            }
        }
        var result = query
        result.fileURLs = query.fileURLs.map(local); result.folderURL = query.folderURL.map(local)
        result.episodeFiles = query.episodeFiles.map { EpisodeFileRef(seasonNumber: $0.seasonNumber, episodeNumber: $0.episodeNumber, url: local($0.url)) }
        return result
    }
}

enum ResourceReader {
    static func read(_ item: PlayableItem, limit: Int) async throws -> Data {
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
        let session = URLSession(configuration: .ephemeral, delegate: ResourceAuth(credential: credential, host: item.url.host), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), response.expectedContentLength <= limit else { throw BackendError.invalidResource }
        var data = Data()
        for try await byte in bytes { guard data.count < limit else { throw BackendError.invalidResource }; data.append(byte) }
        return data
    }
}

private final class ResourceAuth: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let credential: URLCredential?; let host: String?
    init(credential: URLCredential?, host: String?) { self.credential = credential; self.host = host }
    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        if challenge.protectionSpace.host == host, challenge.previousFailureCount < 2,
           [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest].contains(method), let credential {
            completionHandler(.useCredential, credential)
        } else { completionHandler(.performDefaultHandling, nil) }
    }
}
