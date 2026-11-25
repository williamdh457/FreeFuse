import Foundation

/// The protocol family a source speaks.
public enum SourceKind: String, Codable, Sendable, CaseIterable {
    case local, smb, webdav, jellyfin, emby, plex, ftp, sftp, alist, upnp, nfs, cloud, fnos, zspace

    /// Media servers (Direct Mode capable) as opposed to plain file shares.
    public var isMediaServer: Bool {
        switch self {
        case .jellyfin, .emby, .plex, .fnos, .zspace: true
        default: false
        }
    }

    public var supportsExplicitHTTPProxy: Bool {
        switch self {
        case .webdav, .alist, .jellyfin, .emby, .plex, .fnos, .zspace: true
        default: false
        }
    }
}

/// One row of a directory listing.
public struct SourceEntry: Hashable, Sendable, Codable {
    /// Display name (last path component, or the server-side title for media servers).
    public var name: String
    public var isDirectory: Bool
    /// File size in bytes, when known.
    public var size: Int64?
    public var modified: Date?
    /// Source-relative path, always starting with "/". Pass it back into `list(path:)` / `playable(for:)`.
    public var path: String
    /// Server object identity when one file can appear under several paths (UPnP virtual folders).
    /// Scanners index each identity once.
    public var identity: String?

    public init(name: String, isDirectory: Bool, size: Int64? = nil, modified: Date? = nil, path: String, identity: String? = nil) {
        self.identity = identity
        self.name = name
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.path = path
    }

    public var fileExtension: String { (name as NSString).pathExtension.lowercased() }
    public var isVideo: Bool { !isDirectory && MediaFileTypes.video.contains(fileExtension) }
    public var isSubtitle: Bool { !isDirectory && MediaFileTypes.subtitle.contains(fileExtension) }
}

/// Credentials the player must use to answer an HTTP auth challenge itself
/// (Digest cannot be pre-computed because the nonce comes from the server).
public enum PlaybackAuthentication: Sendable, Hashable {
    case basic(user: String, password: String)
    case digest(user: String, password: String)
}

/// Everything the player (FuseCore) needs to open a stream.
public struct PlayableItem: Sendable, Hashable {
    /// `file://` for local / mounted SMB, `http(s)://` for WebDAV and media servers.
    public var url: URL
    /// Extra HTTP headers to send with every (Range) request. Empty for file URLs.
    public var headers: [String: String]
    /// Sidecar subtitles found next to the file (same base name), or delivered by the server.
    public var externalSubtitles: [URL]
    /// Set when the server needs a challenge/response (Digest). `headers` may still carry a
    /// pre-computed Authorization that is valid until the nonce goes stale.
    public var authentication: PlaybackAuthentication?
    /// Display title, if known.
    public var title: String?
    /// Media-server item id (for progress reporting); nil for file sources.
    public var itemID: String?
    /// Media-server media-source/version id; nil for file sources.
    public var mediaSourceID: String?
    /// Resume position in seconds, if the server knows one.
    public var resumePosition: Double?
    /// Protocols the player cannot open by URL (FTP, MEGA, ...) hand over a random-access reader instead.
    /// `url` then only names the resource (no credentials) and must not be opened directly.
    public var reader: ReaderProvider?
    /// Temporary download links (cloud drives) can be re-resolved when they expire or are rejected.
    public var linkRefresher: LinkRefresher?
    /// Cloud CDNs redirect to other hosts; credentials headers are dropped on such redirects.
    public var allowsCrossOriginRedirects = false
    /// Explicit per-source proxy policy for HTTP playback and related assets.
    public var proxyRoute: SourceProxyRoute?

    public init(url: URL, headers: [String: String] = [:], externalSubtitles: [URL] = [],
                authentication: PlaybackAuthentication? = nil, title: String? = nil,
                itemID: String? = nil, mediaSourceID: String? = nil, resumePosition: Double? = nil,
                reader: ReaderProvider? = nil, linkRefresher: LinkRefresher? = nil,
                allowsCrossOriginRedirects: Bool = false, proxyRoute: SourceProxyRoute? = nil) {
        self.reader = reader
        self.linkRefresher = linkRefresher
        self.url = url
        self.headers = headers
        self.externalSubtitles = externalSubtitles
        self.authentication = authentication
        self.title = title
        self.itemID = itemID
        self.mediaSourceID = mediaSourceID
        self.resumePosition = resumePosition
        self.allowsCrossOriginRedirects = allowsCrossOriginRedirects
        self.proxyRoute = proxyRoute
    }
}

/// Blocking random-access reader (mirrors FuseCore's `ByteSource`; MediaSources does not depend on FuseCore).
public protocol RandomAccessReader: AnyObject, Sendable {
    var size: Int64? { get }
    var modifiedAt: Date? { get }
    /// Up to `count` bytes at `offset`; empty at end of stream. May block; never call on the main thread.
    func read(at offset: Int64, count: Int) throws -> Data
    func cancel()
    /// Re-verifies remote file identity/size/mtime before committing an offline copy.
    func reverify(expectedSize: Int64?, expectedModified: Date?) throws
}

public extension RandomAccessReader {
    var modifiedAt: Date? { nil }
    func reverify(expectedSize: Int64?, expectedModified: Date?) throws {}
}

/// Creates a fresh reader per open (player, prober and sidecar reads each get their own).
public struct ReaderProvider: Sendable, Hashable {
    public let id: UUID
    public let make: @Sendable () throws -> any RandomAccessReader
    public init(id: UUID = UUID(), make: @escaping @Sendable () throws -> any RandomAccessReader) { self.id = id; self.make = make }
    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// A freshly resolved temporary link.
public struct ResolvedLink: Sendable, Hashable {
    public var url: URL
    public var headers: [String: String]
    /// When the provider says the link stops working; refreshed shortly before.
    public var expires: Date?
    public init(url: URL, headers: [String: String] = [:], expires: Date? = nil) { self.url = url; self.headers = headers; self.expires = expires }
}

public struct LinkRefresher: Sendable, Hashable {
    public let id: UUID
    /// Initial link expiry (nil = unknown; refresh only on rejection).
    public var expires: Date?
    public let refresh: @Sendable () async throws -> ResolvedLink
    public init(id: UUID = UUID(), expires: Date? = nil, refresh: @escaping @Sendable () async throws -> ResolvedLink) { self.id = id; self.expires = expires; self.refresh = refresh }
    public static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// A browsable place media lives: local folder, SMB share, WebDAV, or a media server.
public protocol MediaSource: AnyObject, Sendable {
    var id: UUID { get }
    var kind: SourceKind { get }
    var displayName: String { get }
    /// True for servers that also implement `ServerLibrary` (Direct Mode with metadata).
    var supportsLibraryMode: Bool { get }

    /// List the children of `path` ("/" is the root).
    func list(path: String) async throws -> [SourceEntry]
    /// Resolve an entry to a URL + headers the player can open.
    func playable(for entry: SourceEntry) async throws -> PlayableItem
    /// Verify host reachability and credentials. Throws a `MediaSourceError` on failure.
    func testConnection() async throws
}

public extension MediaSource {
    var supportsLibraryMode: Bool { false }
}

public enum MediaSourceError: Error, Sendable, Equatable, LocalizedError {
    case invalidConfiguration(String)
    case authenticationFailed
    case notFound(String)
    case httpStatus(Int, String?)
    case mountFailed(Int32)
    case notMounted
    case decoding(String)
    case unsupported(String)
    case cancelled
    case keychain(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let s): "Invalid configuration: \(s)"
        case .authenticationFailed: "Authentication failed"
        case .notFound(let p): "Not found: \(p)"
        case .httpStatus(let c, let body): "HTTP \(c)\(body.map { ": \($0.prefix(200))" } ?? "")"
        case .mountFailed(let e): "Mount failed (\(e))"
        case .notMounted: "Share is not mounted"
        case .decoding(let s): "Could not decode response: \(s)"
        case .unsupported(let s): "Unsupported: \(s)"
        case .cancelled: "Cancelled"
        case .keychain(let s): "Keychain error \(s)"
        }
    }
}

public enum MediaFileTypes {
    public static let video: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "wmv", "ts", "m2ts", "mts", "webm", "flv",
        "mpg", "mpeg", "vob", "iso", "rmvb", "3gp", "ogv", "divx", "strm",
    ]
    public static let subtitle: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "idx", "sup", "smi"]
    public static let audio: Set<String> = ["mp3", "flac", "m4a", "aac", "wav", "ogg", "opus", "alac", "ape", "dts", "ac3"]
}

/// Source-relative path helpers. Paths are "/"-rooted, "/"-separated, never percent-encoded.
public enum SourcePath {
    public static func normalize(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
            .filter { $0 != "." }
        var out: [Substring] = []
        for p in parts {
            if p == ".." { _ = out.popLast() } else { out.append(p) }
        }
        return "/" + out.joined(separator: "/")
    }

    public static func join(_ base: String, _ name: String) -> String {
        normalize(base + "/" + name)
    }

    public static func parent(_ path: String) -> String {
        let n = normalize(path)
        guard n != "/" else { return "/" }
        return normalize((n as NSString).deletingLastPathComponent)
    }

    public static func components(_ path: String) -> [String] {
        normalize(path).split(separator: "/").map(String.init)
    }

    /// Sidecar subtitles for `video` among `siblings`: same base name, optionally followed by
    /// ".lang" / ".forced" etc. ("Movie.mkv" → "Movie.srt", "Movie.en.srt", "Movie.zh-Hans.forced.ass").
    public static func sidecarSubtitles(for video: SourceEntry, in siblings: [SourceEntry]) -> [SourceEntry] {
        let base = (video.name as NSString).deletingPathExtension.lowercased()
        return siblings.filter { s in
            guard s.isSubtitle else { return false }
            let sb = (s.name as NSString).deletingPathExtension.lowercased()
            return sb == base || sb.hasPrefix(base + ".")
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

public extension Array where Element == SourceEntry {
    /// Folders first, then Finder-style natural name order.
    func sortedForBrowsing() -> [SourceEntry] {
        sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}
