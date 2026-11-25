import CryptoKit
import Foundation

/// Adapts a `CloudDriveAPI` to `MediaSource`: readable title paths ↔ provider ids (cached, resolved by
/// walking from the root on a miss), paged listings, temporary links with automatic refresh.
public final class CloudDriveSource: MediaSource, @unchecked Sendable {
    public let id: UUID
    public let kind: SourceKind = .cloud
    public let displayName: String
    public let api: any CloudDriveAPI
    private let lock = NSLock()
    private var folders: [String: CloudItem] = [:]
    private var files: [String: CloudItem] = [:]
    private var listings: [String: [SourceEntry]] = [:]
    private let session: URLSession
    private let stagingDirectory: URL
    static let maxPages = 200

    public init(id: UUID, displayName: String? = nil, api: any CloudDriveAPI, session: URLSession = CloudNetworking.session) {
        self.id = id
        self.api = api
        self.displayName = displayName ?? api.provider.displayName
        self.session = session
        self.stagingDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuseCloud-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        if FileManager.default.fileExists(atPath: stagingDirectory.path) { try? FileManager.default.removeItem(at: stagingDirectory) }
    }

    public func testConnection() async throws { _ = try await api.accountName() }

    public func list(path: String) async throws -> [SourceEntry] {
        let dir = SourcePath.normalize(path)
        let folder = try await folderItem(dir)
        var items: [CloudItem] = []
        var marker: String?
        var seenMarkers = Set<String>()
        var expectedTotal: Int?
        for pageIndex in 0..<Self.maxPages {
            try Task.checkCancellation()
            let page = try await api.list(folder: folder, marker: marker)
            if let total = page.expectedTotal {
                guard expectedTotal == nil || expectedTotal == total else {
                    throw MediaSourceError.decoding("云盘目录在分页期间发生变化，请重试")
                }
                expectedTotal = total
            }
            items += page.items
            guard items.count <= 100_000 else { throw MediaSourceError.unsupported("云盘目录超过条目限制") }
            guard let next = page.next, !next.isEmpty else { break }
            guard seenMarkers.insert(next).inserted, pageIndex + 1 < Self.maxPages else {
                throw MediaSourceError.decoding("云盘分页未完成，请缩小扫描目录")
            }
            marker = next
        }
        var used = Set<String>(), entries: [SourceEntry] = []
        var newFolders: [String: CloudItem] = [:], newFiles: [String: CloudItem] = [:]
        var identities = Set<String>()
        for item in items.sorted(by: { ($0.name, $0.isFolder ? 0 : 1, $0.id) < ($1.name, $1.isFolder ? 0 : 1, $1.id) }) {
            let typedID = "\(item.isFolder ? "d" : "f"):\(item.id)"
            let drive = item.extra["drive"] ?? item.extra["driveID"] ?? ""
            let identity = "\(api.provider.rawValue):\(drive):\(typedID)"
            if !identities.insert(identity).inserted {
                if expectedTotal != nil { throw MediaSourceError.decoding("云盘目录分页返回了重复项目，请重试") }
                continue
            }
            let name = UPnPSource.unique(UPnPSource.sanitize(item.name), &used)
            let p = SourcePath.join(dir, name)
            if item.isFolder { newFolders[p] = item } else { newFiles[p] = item }
            entries.append(SourceEntry(name: name, isDirectory: item.isFolder, size: item.size, modified: item.modified, path: p, identity: identity))
        }
        if let expectedTotal, entries.count != expectedTotal {
            throw MediaSourceError.decoding("云盘目录分页返回了不完整的项目")
        }
        lock.withLock {
            // Commit only a complete listing; clear old descendants when a folder disappears/changes id.
            for old in listings[dir] ?? [] {
                let replacement = newFolders[old.path] ?? newFiles[old.path]
                let previous = folders[old.path] ?? files[old.path]
                if replacement?.id != previous?.id || replacement?.isFolder != previous?.isFolder || replacement?.extra != previous?.extra { invalidate(old.path) }
            }
            folders.merge(newFolders) { $1 }; files.merge(newFiles) { $1 }
            listings[dir] = entries
        }
        return entries.sortedForBrowsing()
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        let path = SourcePath.normalize(entry.path)
        let item = try await fileItem(path)
        let api = api
        let link = try Self.validatedLink(try await api.link(for: item))
        let siblings = lock.withLock { listings[SourcePath.parent(path)] } ?? []
        var externalSubtitles: [URL] = []
        for sub in SourcePath.sidecarSubtitles(for: entry, in: siblings).prefix(16) where (sub.size ?? 0) <= 4 << 20 {
            if let url = try? await downloadSmall(sub) { externalSubtitles.append(url) }
        }
        if entry.fileExtension == "strm" {
            let data: Data
            if link.url.isFileURL {
                data = try Data(contentsOf: link.url)
            } else {
                var req = URLRequest(url: link.url)
                for (k, v) in link.headers { req.setValue(v, forHTTPHeaderField: k) }
                let (downloaded, response) = try await CloudTransfer.read(req, session: session, limit: STRMParser.maxFileSize, allowCrossOrigin: api.linksRedirectCrossOrigin)
                guard (200..<300).contains(response.statusCode) else {
                    throw MediaSourceError.httpStatus(response.statusCode, nil)
                }
                data = downloaded
            }
            let target = try STRMParser.parse(data: data)
            return PlayableItem(url: target.url, headers: target.headers, externalSubtitles: externalSubtitles,
                                title: entry.name, allowsCrossOriginRedirects: true)
        }
        var playable = PlayableItem(url: link.url, headers: link.headers, externalSubtitles: externalSubtitles,
                                    title: entry.name,
                                    linkRefresher: LinkRefresher(expires: link.expires) {
                                        try Self.validatedLink(try await api.refreshLink(for: item))
                                    })
        playable.allowsCrossOriginRedirects = api.linksRedirectCrossOrigin
        return playable
    }

    /// Small sidecar → temp file (the player opens subtitles as files).
    private func downloadSmall(_ entry: SourceEntry) async throws -> URL {
        let item = try await fileItem(entry.path)
        let link = try Self.validatedLink(try await api.link(for: item))
        var req = URLRequest(url: link.url)
        for (k, v) in link.headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, response) = try await CloudTransfer.read(req, session: session, limit: 4 << 20, allowCrossOrigin: api.linksRedirectCrossOrigin)
        guard (200..<300).contains(response.statusCode) else {
            throw MediaSourceError.notFound(entry.path)
        }
        let dir = stagingDirectory
        let key = SHA256.hash(data: Data(entry.path.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = dir.appendingPathComponent(key + "." + entry.fileExtension)
        try lock.withLock {
            let fm = FileManager.default
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let cached = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
                .filter { $0 != file }.sorted {
                    ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) <
                    ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                }
            var total = cached.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            var count = cached.count
            for old in cached where total + data.count > 64 << 20 || count >= 512 {
                let size = (try? old.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                try fm.removeItem(at: old); total -= size; count -= 1
            }
            try data.write(to: file, options: .atomic)
        }
        return file
    }

    private static func validatedLink(_ link: ResolvedLink) throws -> ResolvedLink {
        let url = link.url
        if url.isFileURL { return link }
        let scheme = url.scheme?.lowercased()
        let host = url.host?.lowercased() ?? ""
        let isLoopbackHTTP = scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1")
        guard (scheme == "https" || isLoopbackHTTP), !host.isEmpty, url.user == nil, url.password == nil else {
            throw MediaSourceError.invalidConfiguration("云盘接口必须使用 HTTPS")
        }
        return link
    }

    /// Caller holds lock. Never reuse stale child ids after a folder rename/delete.
    private func invalidate(_ path: String) {
        let path = SourcePath.normalize(path)
        func below(_ key: String) -> Bool { key == path || key.hasPrefix(path + "/") }
        folders = folders.filter { !below($0.key) }; files = files.filter { !below($0.key) }
        listings = listings.filter { !below($0.key) }
    }

    // MARK: Path resolution

    /// nil = provider root.
    func folderItem(_ path: String) async throws -> CloudItem? {
        if path == "/" { return nil }
        if let f = lock.withLock({ folders[path] }) { return f }
        _ = try await list(path: SourcePath.parent(path))
        guard let f = lock.withLock({ folders[path] }) else { throw MediaSourceError.notFound(path) }
        return f
    }

    func fileItem(_ path: String) async throws -> CloudItem {
        let path = SourcePath.normalize(path)
        if let f = lock.withLock({ files[path] }) { return f }
        _ = try await list(path: SourcePath.parent(path))
        guard let f = lock.withLock({ files[path] }) else { throw MediaSourceError.notFound(path) }
        return f
    }
}

extension CloudDriveSource: FileOperations {
    public var deletionIsPermanent: Bool { api.deletionIsPermanent }
    public var fileOperationsAvailable: Bool { api.supportsFileOperations }

    public func rename(_ entry: SourceEntry, to newName: String) async throws -> SourceEntry {
        let name = try FileOperationNames.validate(newName)
        let parent = SourcePath.parent(entry.path)
        let item = entry.isDirectory ? try await folderItem(SourcePath.normalize(entry.path)) : try await fileItem(entry.path)
        guard let item else { throw MediaSourceError.unsupported("root") }
        guard item.extra["virtualRoot"] != "1" else { throw MediaSourceError.unsupported("不能重命名驱动器或共享入口") }
        if try await list(path: parent).contains(where: { $0.name == name }) { throw MediaSourceError.invalidConfiguration("“\(name)” already exists") }
        try await api.rename(item, in: try await folderItem(parent), to: name)
        lock.withLock { listings[parent] = nil; invalidate(entry.path) }
        var e = entry; e.name = name; e.path = SourcePath.join(parent, name); return e
    }

    public func delete(_ entry: SourceEntry) async throws {
        let item = entry.isDirectory ? try await folderItem(SourcePath.normalize(entry.path)) : try await fileItem(entry.path)
        guard let item else { throw MediaSourceError.unsupported("root") }
        guard item.extra["virtualRoot"] != "1" else { throw MediaSourceError.unsupported("不能删除驱动器或共享入口") }
        try await api.delete(item)
        lock.withLock { listings[SourcePath.parent(entry.path)] = nil; invalidate(entry.path) }
    }
}
