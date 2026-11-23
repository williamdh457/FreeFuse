import Foundation

/// A top-level library on a media server ("Movies", "TV Shows", ...).
public struct ServerLibraryInfo: Hashable, Sendable, Identifiable, Codable {
    public enum Kind: String, Sendable, Codable { case movies, shows, music, mixed, other }
    public var id: String
    public var name: String
    public var kind: Kind
    public var imageURL: URL?

    public init(id: String, name: String, kind: Kind, imageURL: URL? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.imageURL = imageURL
    }
}

/// A movie / show / season / episode as returned by a media server.
public struct ServerItem: Hashable, Sendable, Identifiable, Codable {
    public enum Kind: String, Sendable, Codable { case movie, show, season, episode, folder, video, other }

    public var id: String
    public var kind: Kind
    public var title: String
    public var sortTitle: String?
    public var overview: String?
    public var year: Int?
    /// Community / critic rating on a 0–10 scale, when the server has one.
    public var rating: Double?
    public var officialRating: String?
    public var posterURL: URL?
    public var backdropURL: URL?
    /// Runtime in seconds.
    public var duration: Double?
    /// For episodes/seasons: the series they belong to.
    public var seriesID: String?
    public var seriesTitle: String?
    public var seasonID: String?
    /// Season number for seasons/episodes.
    public var seasonNumber: Int?
    /// Episode number for episodes.
    public var episodeNumber: Int?
    public var premiereDate: Date?
    public var genres: [String]
    /// Watch state.
    public var isPlayed: Bool
    /// Resume position in seconds (0 when unwatched / finished).
    public var playbackPosition: Double
    public var playCount: Int
    /// When the user last played this item on the server (Jellyfin/Emby LastPlayedDate, Plex lastViewedAt).
    public var lastPlayedAt: Date?
    /// For shows/seasons: number of unwatched children, if reported.
    public var unplayedCount: Int?
    /// Playable versions (empty for containers such as shows/seasons, or when not fetched).
    public var versions: [ServerMediaVersion]
    /// True when `versions` is known to be complete (not truncated). Callers must not confirm missing/deleted versions when false.
    public var versionsAuthoritative: Bool = true
    public var tmdbID: Int?
    public var imdbID: String?

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, sortTitle, overview, year, rating, officialRating, posterURL, backdropURL
        case duration, seriesID, seriesTitle, seasonID, seasonNumber, episodeNumber, premiereDate, genres
        case isPlayed, playbackPosition, playCount, lastPlayedAt, unplayedCount, versions, versionsAuthoritative
        case tmdbID, imdbID
    }

    public init(id: String, kind: Kind, title: String, sortTitle: String? = nil, overview: String? = nil,
                year: Int? = nil, rating: Double? = nil, officialRating: String? = nil,
                posterURL: URL? = nil, backdropURL: URL? = nil, duration: Double? = nil,
                seriesID: String? = nil, seriesTitle: String? = nil, seasonID: String? = nil,
                seasonNumber: Int? = nil, episodeNumber: Int? = nil, premiereDate: Date? = nil,
                genres: [String] = [], isPlayed: Bool = false, playbackPosition: Double = 0,
                playCount: Int = 0, unplayedCount: Int? = nil, versions: [ServerMediaVersion] = [], tmdbID: Int? = nil, imdbID: String? = nil, lastPlayedAt: Date? = nil, versionsAuthoritative: Bool = true) {
        self.id = id; self.kind = kind; self.title = title; self.sortTitle = sortTitle
        self.overview = overview; self.year = year; self.rating = rating; self.officialRating = officialRating
        self.posterURL = posterURL; self.backdropURL = backdropURL; self.duration = duration
        self.seriesID = seriesID; self.seriesTitle = seriesTitle; self.seasonID = seasonID
        self.seasonNumber = seasonNumber; self.episodeNumber = episodeNumber; self.premiereDate = premiereDate
        self.genres = genres; self.isPlayed = isPlayed; self.playbackPosition = playbackPosition
        self.playCount = playCount; self.unplayedCount = unplayedCount; self.versions = versions; self.versionsAuthoritative = versionsAuthoritative
        self.tmdbID = tmdbID; self.imdbID = imdbID
        self.lastPlayedAt = lastPlayedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(Kind.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        sortTitle = try c.decodeIfPresent(String.self, forKey: .sortTitle)
        overview = try c.decodeIfPresent(String.self, forKey: .overview)
        year = try c.decodeIfPresent(Int.self, forKey: .year)
        rating = try c.decodeIfPresent(Double.self, forKey: .rating)
        officialRating = try c.decodeIfPresent(String.self, forKey: .officialRating)
        posterURL = try c.decodeIfPresent(URL.self, forKey: .posterURL)
        backdropURL = try c.decodeIfPresent(URL.self, forKey: .backdropURL)
        duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        seriesID = try c.decodeIfPresent(String.self, forKey: .seriesID)
        seriesTitle = try c.decodeIfPresent(String.self, forKey: .seriesTitle)
        seasonID = try c.decodeIfPresent(String.self, forKey: .seasonID)
        seasonNumber = try c.decodeIfPresent(Int.self, forKey: .seasonNumber)
        episodeNumber = try c.decodeIfPresent(Int.self, forKey: .episodeNumber)
        premiereDate = try c.decodeIfPresent(Date.self, forKey: .premiereDate)
        genres = try c.decode([String].self, forKey: .genres)
        isPlayed = try c.decode(Bool.self, forKey: .isPlayed)
        playbackPosition = try c.decode(Double.self, forKey: .playbackPosition)
        playCount = try c.decode(Int.self, forKey: .playCount)
        lastPlayedAt = try c.decodeIfPresent(Date.self, forKey: .lastPlayedAt)
        unplayedCount = try c.decodeIfPresent(Int.self, forKey: .unplayedCount)
        versions = try c.decode([ServerMediaVersion].self, forKey: .versions)
        versionsAuthoritative = try c.decodeIfPresent(Bool.self, forKey: .versionsAuthoritative) ?? true
        tmdbID = try c.decodeIfPresent(Int.self, forKey: .tmdbID)
        imdbID = try c.decodeIfPresent(String.self, forKey: .imdbID)
    }

    public var isPlayable: Bool { kind == .movie || kind == .episode || kind == .video }
}

/// One playable version of an item (Jellyfin "MediaSource", Plex "Media"/"Part").
public struct ServerMediaVersion: Hashable, Sendable, Identifiable, Codable {
    public var id: String
    public var name: String?
    public var container: String?
    public var size: Int64?
    public var bitrate: Int?
    public var width: Int?
    public var height: Int?
    public var videoCodec: String?
    public var audioCodec: String?
    /// Server-side file path, informational only.
    public var path: String?
    /// Plex part key ("/library/parts/…/file.mkv"); nil for Jellyfin.
    public var partKey: String?
    /// Original PMS Media/Part array indices, before incomplete entries are filtered.
    public var serverMediaIndex: Int?
    public var serverPartIndex: Int?
    /// Plex stream array index → PMS stream ID (these identifiers are not interchangeable).
    public var serverAudioStreamIDs: [Int: String]?
    /// Server-provided external subtitle streams.
    public var subtitleStreams: [ServerSubtitleStream]

    public init(id: String, name: String? = nil, container: String? = nil, size: Int64? = nil,
                bitrate: Int? = nil, width: Int? = nil, height: Int? = nil, videoCodec: String? = nil,
                audioCodec: String? = nil, path: String? = nil, partKey: String? = nil,
                serverMediaIndex: Int? = nil, serverPartIndex: Int? = nil, serverAudioStreamIDs: [Int: String]? = nil,
                subtitleStreams: [ServerSubtitleStream] = []) {
        self.id = id; self.name = name; self.container = container; self.size = size
        self.bitrate = bitrate; self.width = width; self.height = height; self.videoCodec = videoCodec
        self.audioCodec = audioCodec; self.path = path; self.partKey = partKey
        self.serverMediaIndex = serverMediaIndex; self.serverPartIndex = serverPartIndex; self.serverAudioStreamIDs = serverAudioStreamIDs
        self.subtitleStreams = subtitleStreams
    }

    /// Human readable label for a version picker, e.g. "2160p HEVC MKV".
    public var label: String {
        if let name, !name.isEmpty { return name }
        var parts: [String] = []
        if let height { parts.append("\(height)p") }
        if let videoCodec { parts.append(videoCodec.uppercased()) }
        if let container { parts.append(container.uppercased()) }
        return parts.isEmpty ? id : parts.joined(separator: " ")
    }
}

public struct ServerSubtitleStream: Hashable, Sendable, Codable {
    public var index: Int
    public var serverStreamID: String?
    public var language: String?
    public var title: String?
    public var codec: String?
    public var isExternal: Bool
    public var isForced: Bool
    /// Direct download URL for external subtitles (no auth header needed; token in the query).
    public var url: URL?

    public init(index: Int, language: String? = nil, title: String? = nil, codec: String? = nil,
                isExternal: Bool, isForced: Bool = false, url: URL? = nil, serverStreamID: String? = nil) {
        self.index = index; self.serverStreamID = serverStreamID; self.language = language; self.title = title; self.codec = codec
        self.isExternal = isExternal; self.isForced = isForced; self.url = url
    }
}

/// Playback lifecycle event sent back to the server.
public enum PlaybackEvent: String, Sendable, Codable { case start, progress, stop }

public struct PlaybackReport: Sendable, Hashable {
    public var itemID: String
    public var mediaSourceID: String?
    /// Current position in seconds.
    public var position: Double
    /// Total duration in seconds (Plex wants it on every timeline call).
    public var duration: Double?
    public var isPaused: Bool
    /// Stable id for this playback session (Jellyfin PlaySessionId / Plex X-Plex-Session-Identifier).
    public var playSessionID: String
    public var playMethod: ServerPlayMethod

    public init(itemID: String, mediaSourceID: String? = nil, position: Double, duration: Double? = nil,
                isPaused: Bool = false, playSessionID: String = UUID().uuidString, playMethod: ServerPlayMethod = .directPlay) {
        self.itemID = itemID; self.mediaSourceID = mediaSourceID; self.position = position
        self.duration = duration; self.isPaused = isPaused; self.playSessionID = playSessionID; self.playMethod = playMethod
    }
}

public struct ServerItemPage: Sendable {
    public let items: [ServerItem]
    public let isComplete: Bool
    public let nextOffset: Int?
    /// True only when the server authoritatively confirmed the listing is complete
    /// (e.g. explicit total reached or explicit has_more == false).
    /// When false, callers may merge seen items but must never mark unseen items missing or delete them.
    public let authoritativeComplete: Bool
    public init(items: [ServerItem], isComplete: Bool, nextOffset: Int? = nil, authoritativeComplete: Bool? = nil) {
        self.items = items
        self.isComplete = isComplete
        self.nextOffset = nextOffset
        self.authoritativeComplete = authoritativeComplete ?? isComplete
    }
}

public struct ServerSublistResult: Sendable {
    public let items: [ServerItem]
    /// True only when the server explicitly proved the child listing is complete
    /// (e.g. declared total reached and has_more != true).
    public let authoritativeComplete: Bool
    public init(items: [ServerItem], authoritativeComplete: Bool) {
        self.items = items
        self.authoritativeComplete = authoritativeComplete
    }
}

/// Direct Mode: browse a media server by its own metadata instead of folders.
public protocol ServerLibrary: MediaSource {
    /// Sign in (if needed) and cache the session token. Called implicitly by the other methods.
    func authenticate() async throws
    func libraries() async throws -> [ServerLibraryInfo]
    /// Top-level items of a library (movies, or shows for TV libraries).
    func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem]
    func itemsPage(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> ServerItemPage
    func seasons(ofShow showID: String) async throws -> [ServerItem]
    func seasonsResult(ofShow showID: String) async throws -> ServerSublistResult
    /// Episodes of a season (pass the show id too, Jellyfin needs it).
    func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem]
    func episodesResult(ofShow showID: String, season seasonID: String?) async throws -> ServerSublistResult
    /// Full item, including all playable versions.
    func item(id: String) async throws -> ServerItem
    func continueWatching(limit: Int) async throws -> [ServerItem]
    func search(_ query: String, limit: Int) async throws -> [ServerItem]
    /// Stream URL for a specific version (nil = first/default).
    func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem
    func negotiatePlayback(for item: ServerItem, version: ServerMediaVersion?, options: ServerPlaybackOptions) async throws -> ServerPlaybackSession
    func stopPlayback(_ session: ServerPlaybackSession) async throws
    func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws
    func setPlayed(_ played: Bool, itemID: String) async throws
    func groups(kind: ServerGroup.Kind) async throws -> [ServerGroup]
    func items(in group: ServerGroup, offset: Int, limit: Int) async throws -> [ServerItem]
    func extras(of itemID: String) async throws -> [ServerItem]
    /// Intro / credits markers for an item (empty when the server has none).
    func segments(itemID: String) async throws -> [MediaSegment]
    /// Personal rating writeback (0–10, nil clears). Servers without numeric user ratings throw `.unsupported`.
    func setUserRating(_ value: Double?, itemID: String) async throws
    var supportsUserRating: Bool { get }
}

public extension ServerLibrary {
    var supportsLibraryMode: Bool { true }
    func groups(kind: ServerGroup.Kind) async throws -> [ServerGroup] { throw MediaSourceError.unsupported("server groups") }
    func items(in group: ServerGroup, offset: Int, limit: Int) async throws -> [ServerItem] { throw MediaSourceError.unsupported("server groups") }
    func extras(of itemID: String) async throws -> [ServerItem] { throw MediaSourceError.unsupported("server extras") }
    func setUserRating(_ value: Double?, itemID: String) async throws { throw MediaSourceError.unsupported("user rating") }
    var supportsUserRating: Bool { false }

    func items(in library: ServerLibraryInfo) async throws -> [ServerItem] {
        try await items(in: library, offset: 0, limit: 500)
    }

    func itemsPage(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> ServerItemPage {
        let page = try await items(in: library, offset: offset, limit: limit)
        let isComplete = page.count < max(1, limit)
        return ServerItemPage(items: page, isComplete: isComplete, nextOffset: isComplete ? nil : offset + page.count)
    }

    func seasonsResult(ofShow showID: String) async throws -> ServerSublistResult {
        ServerSublistResult(items: try await seasons(ofShow: showID), authoritativeComplete: true)
    }

    func episodesResult(ofShow showID: String, season seasonID: String?) async throws -> ServerSublistResult {
        ServerSublistResult(items: try await episodes(ofShow: showID, season: seasonID), authoritativeComplete: true)
    }
}

enum NASServerValidation {
    static func canonicalOrigin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    static func validateURL(_ url: URL, allowInsecureHTTP: Bool = false) throws {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty else {
            throw MediaSourceError.invalidConfiguration("服务器地址无效")
        }
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw MediaSourceError.invalidConfiguration("服务器地址不能包含凭据、查询参数或片段")
        }
        if scheme == "http" {
            guard isPrivateOrLoopbackHost(host) else {
                throw MediaSourceError.invalidConfiguration("公网地址禁止使用明文 HTTP，请改用 HTTPS")
            }
            guard allowInsecureHTTP else {
                throw MediaSourceError.invalidConfiguration("使用明文 HTTP 连接局域网或回环地址前必须显式授权")
            }
        }
    }

    static func isPrivateOrLoopbackHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".local") { return true }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let addr = UInt32(bigEndian: ipv4.s_addr)
            let b0 = (addr >> 24) & 0xff
            let b1 = (addr >> 16) & 0xff
            if b0 == 127 { return true } // 127.0.0.0/8 loopback
            if b0 == 10 { return true } // 10.0.0.0/8 private
            if b0 == 172 && (16...31).contains(b1) { return true } // 172.16.0.0/12 private
            if b0 == 192 && b1 == 168 { return true } // 192.168.0.0/16 private
            if b0 == 169 && b1 == 254 { return true } // 169.254.0.0/16 link-local
            return false
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            if bytes.prefix(15).allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true } // ::1
            if (bytes[0] & 0xfe) == 0xfc { return true } // fc00::/7 ULA
            if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return true } // fe80::/10 link-local
            return false
        }
        return false
    }

    static func sanitizeErrorMessage(_ raw: String?, maxLength: Int = 160) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        let scalars = raw.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        var text = scalars.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let keyGroup = #"(?:access_?token|refresh_?token|id_?token|auth_?token|session_?token|session_?id|session_?key|client_?secret|private_?key|api_?key|x-plex-token|x-zspace-token|set-cookie|authorization|password|passwd|pwd|secret|cookie|token|signature|sig|credential)"#
        let patterns: [(String, String)] = [
            (#"(?i)(https?://)[^/\s@]+@"#, "$1[REDACTED]@"),
            (#"(?i)\b(bearer|basic)(\s+)[^\s,;\"'&}]+"#, "$1$2[REDACTED]"),
            (#"(?i)(\"?"# + keyGroup + #"\"?\s*[:=]\s*\")[^\"]*(\")"#, "$1[REDACTED]$2"),
            (#"(?i)('?"# + keyGroup + #"'?\s*[:=]\s*')[^']*(')"#, "$1[REDACTED]$2"),
            (#"(?i)(\"?"# + keyGroup + #"\"?\s*[:=]\s*)[^\s,;\"'&}#\]]+"#, "$1[REDACTED]"),
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
            }
        }
        if text.count <= maxLength { return text }
        return String(text.prefix(maxLength)) + "…"
    }
}

public struct ServerGroup: Sendable, Hashable, Codable, Identifiable {
    public enum Kind: String, Sendable, Codable { case collection, playlist }
    public let id: String
    public let title: String
    public let kind: Kind
    public let posterURL: URL?
    public init(id: String, title: String, kind: Kind, posterURL: URL? = nil) {
        self.id = id; self.title = title; self.kind = kind; self.posterURL = posterURL
    }
}

public extension ServerMediaVersion {
    /// Pick the version closest to `preferredHeight` (e.g. 1080), else the highest resolution / bitrate.
    static func preferred(_ versions: [ServerMediaVersion], preferredHeight: Int? = nil) -> ServerMediaVersion? {
        guard !versions.isEmpty else { return nil }
        if let preferredHeight {
            return versions.min { abs(($0.height ?? 0) - preferredHeight) < abs(($1.height ?? 0) - preferredHeight) }
        }
        return versions.max { ($0.height ?? 0, $0.bitrate ?? 0) < ($1.height ?? 0, $1.bitrate ?? 0) }
    }
}
