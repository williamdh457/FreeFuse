import Foundation

/// A folder on a local (or already-mounted) volume.
public final class LocalSource: MediaSource {
    public let id: UUID
    public let kind: SourceKind
    public let displayName: String
    public let rootURL: URL

    public init(id: UUID = UUID(), displayName: String? = nil, rootURL: URL, kind: SourceKind = .local) {
        self.id = id
        self.rootURL = rootURL.standardizedFileURL
        self.displayName = displayName ?? FileManager.default.displayName(atPath: rootURL.path)
        self.kind = kind
    }

    public func fileURL(for path: String) -> URL {
        var url = rootURL
        for c in SourcePath.components(path) { url.appendPathComponent(c) }
        return url
    }

    public func list(path: String) async throws -> [SourceEntry] {
        try Self.listDirectory(root: rootURL, path: path)
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        try Self.playable(root: rootURL, entry: entry)
    }

    public func testConnection() async throws {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw MediaSourceError.notFound(rootURL.path)
        }
        _ = try FileManager.default.contentsOfDirectory(atPath: rootURL.path)
    }

    // Shared with SMBSource (which lists its mount point the same way).
    static func listDirectory(root: URL, path: String) throws -> [SourceEntry] {
        let dir = SourcePath.normalize(path)
        var url = root
        for c in SourcePath.components(dir) { url.appendPathComponent(c, isDirectory: true) }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey,
                                      .isPackageKey]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys,
                                                               options: [])
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            throw MediaSourceError.notFound(dir)
        }
        return urls.compactMap { u -> SourceEntry? in
            let v = try? u.resourceValues(forKeys: Set(keys))
            let name = u.lastPathComponent
            if (name.hasPrefix(".") && ![".ignore", ".nomedia", ".plexignore"].contains(name)) || name.hasPrefix("@eaDir") || name == "#recycle" { return nil }
            let isDiscDir = (v?.isDirectory ?? false) && ["BDMV", "VIDEO_TS"].contains(name.uppercased())
            let isDir = (v?.isDirectory ?? false) && (!(v?.isPackage ?? false) || isDiscDir)
            return SourceEntry(name: name, isDirectory: isDir, size: isDir ? nil : v?.fileSize.map(Int64.init),
                               modified: v?.contentModificationDate, path: SourcePath.join(dir, name))
        }
        .sortedForBrowsing()
    }

    static func playable(root: URL, entry: SourceEntry) throws -> PlayableItem {
        var url = root
        for c in SourcePath.components(entry.path) { url.appendPathComponent(c) }
        guard FileManager.default.fileExists(atPath: url.path) else { throw MediaSourceError.notFound(entry.path) }
        let siblings = (try? listDirectory(root: root, path: SourcePath.parent(entry.path))) ?? []
        let subs = SourcePath.sidecarSubtitles(for: entry, in: siblings).map { s -> URL in
            var u = root
            for c in SourcePath.components(s.path) { u.appendPathComponent(c) }
            return u
        }
        if entry.fileExtension == "strm" || url.pathExtension.lowercased() == "strm" {
            let target = try STRMParser.parse(fileURL: url)
            return PlayableItem(url: target.url, headers: target.headers, externalSubtitles: subs,
                                title: entry.name, allowsCrossOriginRedirects: true)
        }
        return PlayableItem(url: url, externalSubtitles: subs, title: entry.name)
    }
}
