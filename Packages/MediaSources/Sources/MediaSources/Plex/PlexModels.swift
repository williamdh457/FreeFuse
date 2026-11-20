import Foundation

/// Wire models for the Plex Media Server API. Decodes both the JSON flavour (`Accept: application/json`)
/// and – via `PlexXML.jsonData(from:)` – the default XML flavour, where every attribute is a string.
public enum PlexDTO {
    public struct Response: Decodable, Sendable {
        public var MediaContainer: Container
    }

    public struct Container: Decodable, Sendable {
        public var size: Int?
        public var totalSize: Int?
        public var offset: Int?
        public var title1: String?
        public var librarySectionID: String?
        public var Directory: [Directory]?
        public var Metadata: [Metadata]?
        public var Hub: [Hub]?

        enum CodingKeys: String, CodingKey { case size, totalSize, offset, title1, librarySectionID, Directory, Metadata, Hub }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            size = c.flexInt(.size); totalSize = c.flexInt(.totalSize); offset = c.flexInt(.offset)
            title1 = c.flexString(.title1); librarySectionID = c.flexString(.librarySectionID)
            Directory = try c.decodeIfPresent([PlexDTO.Directory].self, forKey: .Directory)
            Metadata = try c.decodeIfPresent([PlexDTO.Metadata].self, forKey: .Metadata)
            Hub = try c.decodeIfPresent([PlexDTO.Hub].self, forKey: .Hub)
        }
    }

    /// Library section (from `/library/sections`).
    public struct Directory: Decodable, Sendable {
        public var key: String
        public var title: String?
        public var type: String?
        public var thumb: String?
        public var art: String?
        public var uuid: String?

        enum CodingKeys: String, CodingKey { case key, title, type, thumb, art, uuid }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = c.flexString(.key) ?? ""
            title = c.flexString(.title); type = c.flexString(.type); thumb = c.flexString(.thumb)
            art = c.flexString(.art); uuid = c.flexString(.uuid)
        }
    }

    public struct Hub: Decodable, Sendable {
        public var type: String?
        public var hubIdentifier: String?
        public var title: String?
        public var Metadata: [Metadata]?

        enum CodingKeys: String, CodingKey { case type, hubIdentifier, title, Metadata }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            type = c.flexString(.type); hubIdentifier = c.flexString(.hubIdentifier); title = c.flexString(.title)
            Metadata = try c.decodeIfPresent([PlexDTO.Metadata].self, forKey: .Metadata)
        }
    }

    public struct Tag: Decodable, Sendable {
        public var tag: String
        enum CodingKeys: String, CodingKey { case tag }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            tag = c.flexString(.tag) ?? ""
        }
    }

    public struct ExternalGuid: Decodable, Sendable { public let id: String }

    public struct Metadata: Decodable, Sendable {
        public var ratingKey: String
        public var key: String?
        public var type: String?
        public var title: String?
        public var titleSort: String?
        public var summary: String?
        public var year: Int?
        public var rating: Double?
        public var audienceRating: Double?
        public var contentRating: String?
        public var thumb: String?
        public var art: String?
        public var parentThumb: String?
        public var grandparentThumb: String?
        public var grandparentArt: String?
        public var duration: Int?
        public var viewOffset: Int?
        public var viewCount: Int?
        public var lastViewedAt: Int?
        public var leafCount: Int?
        public var viewedLeafCount: Int?
        public var index: Int?
        public var parentIndex: Int?
        public var parentRatingKey: String?
        public var parentTitle: String?
        public var grandparentRatingKey: String?
        public var grandparentTitle: String?
        public var originallyAvailableAt: String?
        public var librarySectionID: String?
        public var guid: String?
        public var Guid: [ExternalGuid]?
        public var Extras: Container?
        public var Genre: [Tag]?
        public var Media: [Media]?

        enum CodingKeys: String, CodingKey {
            case ratingKey, key, type, title, titleSort, summary, year, rating, audienceRating, contentRating, thumb, art,
                 parentThumb, grandparentThumb, grandparentArt, duration, viewOffset, viewCount, lastViewedAt, leafCount,
                 viewedLeafCount, index, parentIndex, parentRatingKey, parentTitle, grandparentRatingKey,
                 grandparentTitle, originallyAvailableAt, librarySectionID, guid, Guid, Extras, Genre, Media
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ratingKey = c.flexString(.ratingKey) ?? ""
            key = c.flexString(.key); type = c.flexString(.type); title = c.flexString(.title)
            titleSort = c.flexString(.titleSort); summary = c.flexString(.summary); year = c.flexInt(.year)
            rating = c.flexDouble(.rating); audienceRating = c.flexDouble(.audienceRating)
            contentRating = c.flexString(.contentRating); thumb = c.flexString(.thumb); art = c.flexString(.art)
            parentThumb = c.flexString(.parentThumb); grandparentThumb = c.flexString(.grandparentThumb)
            grandparentArt = c.flexString(.grandparentArt)
            duration = c.flexInt(.duration); viewOffset = c.flexInt(.viewOffset); viewCount = c.flexInt(.viewCount)
            lastViewedAt = c.flexInt(.lastViewedAt)
            leafCount = c.flexInt(.leafCount); viewedLeafCount = c.flexInt(.viewedLeafCount)
            index = c.flexInt(.index); parentIndex = c.flexInt(.parentIndex)
            parentRatingKey = c.flexString(.parentRatingKey); parentTitle = c.flexString(.parentTitle)
            grandparentRatingKey = c.flexString(.grandparentRatingKey); grandparentTitle = c.flexString(.grandparentTitle)
            originallyAvailableAt = c.flexString(.originallyAvailableAt)
            librarySectionID = c.flexString(.librarySectionID)
            guid = c.flexString(.guid)
            Guid = try c.decodeIfPresent([ExternalGuid].self, forKey: .Guid)
            Extras = try c.decodeIfPresent(Container.self, forKey: .Extras)
            Genre = try c.decodeIfPresent([Tag].self, forKey: .Genre)
            Media = try c.decodeIfPresent([PlexDTO.Media].self, forKey: .Media)
        }
    }

    public struct Media: Decodable, Sendable {
        public var id: String
        public var duration: Int?
        public var bitrate: Int?
        public var width: Int?
        public var height: Int?
        public var container: String?
        public var videoCodec: String?
        public var audioCodec: String?
        public var videoResolution: String?
        public var title: String?
        public var Part: [Part]?

        enum CodingKeys: String, CodingKey {
            case id, duration, bitrate, width, height, container, videoCodec, audioCodec, videoResolution, title, Part
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexString(.id) ?? ""
            duration = c.flexInt(.duration); bitrate = c.flexInt(.bitrate); width = c.flexInt(.width)
            height = c.flexInt(.height); container = c.flexString(.container); videoCodec = c.flexString(.videoCodec)
            audioCodec = c.flexString(.audioCodec); videoResolution = c.flexString(.videoResolution)
            title = c.flexString(.title)
            Part = try c.decodeIfPresent([PlexDTO.Part].self, forKey: .Part)
        }
    }

    public struct Part: Decodable, Sendable {
        public var id: String
        public var key: String?
        public var file: String?
        public var size: Int64?
        public var container: String?
        public var duration: Int?
        public var Stream: [Stream]?

        enum CodingKeys: String, CodingKey { case id, key, file, size, container, duration, Stream }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexString(.id) ?? ""
            key = c.flexString(.key); file = c.flexString(.file); size = c.flexInt64(.size)
            container = c.flexString(.container); duration = c.flexInt(.duration)
            Stream = try c.decodeIfPresent([PlexDTO.Stream].self, forKey: .Stream)
        }
    }

    public struct Stream: Decodable, Sendable {
        public var id: String
        /// 1 video, 2 audio, 3 subtitle.
        public var streamType: Int?
        public var index: Int?
        public var codec: String?
        public var language: String?
        public var languageCode: String?
        public var languageTag: String?
        public var title: String?
        public var displayTitle: String?
        public var key: String?
        public var forced: Bool?
        public var width: Int?
        public var height: Int?

        enum CodingKeys: String, CodingKey {
            case id, streamType, index, codec, language, languageCode, languageTag, title, displayTitle, key, forced,
                 width, height
        }
        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = c.flexString(.id) ?? ""
            streamType = c.flexInt(.streamType); index = c.flexInt(.index); codec = c.flexString(.codec)
            language = c.flexString(.language); languageCode = c.flexString(.languageCode)
            languageTag = c.flexString(.languageTag); title = c.flexString(.title)
            displayTitle = c.flexString(.displayTitle); key = c.flexString(.key); forced = c.flexBool(.forced)
            width = c.flexInt(.width); height = c.flexInt(.height)
        }
    }

    /// plex.tv `/api/v2/pins` (JSON).
    public struct Pin: Decodable, Sendable {
        public var id: Int
        public var code: String
        public var authToken: String?
        public var expiresIn: Int?
        public var expiresAt: String?
        public var clientIdentifier: String?
    }

    /// plex.tv `/api/v2/resources` (JSON).
    public struct Resource: Decodable, Sendable {
        public var name: String
        public var product: String?
        public var clientIdentifier: String
        public var provides: String?
        public var owned: Bool?
        public var accessToken: String?
        public var connections: [Connection]?

        public struct Connection: Decodable, Sendable {
            public var `protocol`: String?
            public var address: String?
            public var port: Int?
            public var uri: String
            public var local: Bool?
            public var relay: Bool?
        }

        public var isServer: Bool { provides?.split(separator: ",").contains("server") ?? false }
    }
}

// MARK: - Lenient decoding (Plex XML attributes are strings; JSON sometimes mixes)

extension KeyedDecodingContainer {
    func flexString(_ key: Key) -> String? {
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s }
        if let i = try? decodeIfPresent(Int64.self, forKey: key) { return String(i) }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return String(d) }
        if let b = try? decodeIfPresent(Bool.self, forKey: key) { return b ? "1" : "0" }
        return nil
    }

    func flexInt64(_ key: Key) -> Int64? {
        if let i = try? decodeIfPresent(Int64.self, forKey: key) { return i }
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return Int64(d) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int64(s) ?? Double(s).map { Int64($0) } }
        return nil
    }

    func flexInt(_ key: Key) -> Int? { flexInt64(key).map { Int($0) } }

    func flexDouble(_ key: Key) -> Double? {
        if let d = try? decodeIfPresent(Double.self, forKey: key) { return d }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Double(s) }
        return nil
    }

    func flexBool(_ key: Key) -> Bool? {
        if let b = try? decodeIfPresent(Bool.self, forKey: key) { return b }
        if let i = try? decodeIfPresent(Int.self, forKey: key) { return i != 0 }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return s == "1" || s.lowercased() == "true" }
        return nil
    }
}

// MARK: - XML → JSON bridge

/// Converts a Plex XML `MediaContainer` into the JSON shape the JSON API returns, so one set of
/// models handles both. Attributes become string fields; child elements become arrays named as in JSON
/// (`Video`/`Track`/`Photo`/item `Directory` → `Metadata`).
public enum PlexXML {
    public static func jsonData(from xml: Data) throws -> Data {
        let b = Builder()
        let p = XMLParser(data: xml)
        p.delegate = b
        guard p.parse(), let root = b.root else {
            throw MediaSourceError.decoding(p.parserError.map { "\($0)" } ?? "invalid Plex XML")
        }
        let obj: [String: Any] = [root.name: root.json(isContainer: true)]
        return try JSONSerialization.data(withJSONObject: obj)
    }

    /// Accept either format.
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let trimmed = data.prefix(64).drop { $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 || $0 == 0xEF || $0 == 0xBB || $0 == 0xBF }
        let json = trimmed.first == UInt8(ascii: "<") ? try jsonData(from: data) : data
        do { return try JSONDecoder().decode(T.self, from: json) } catch {
            throw MediaSourceError.decoding("\(T.self): \(error)")
        }
    }

    final class Node {
        let name: String
        let attrs: [String: String]
        var children: [Node] = []
        init(name: String, attrs: [String: String]) { self.name = name; self.attrs = attrs }

        static let metadataElements: Set<String> = ["Video", "Track", "Photo", "Episode", "Movie"]

        func jsonKey(inContainer: Bool) -> String {
            if inContainer {
                if Self.metadataElements.contains(name) { return "Metadata" }
                if name == "Directory", attrs["ratingKey"] != nil { return "Metadata" }
            }
            return name
        }

        func json(isContainer: Bool = false) -> [String: Any] {
            var out: [String: Any] = attrs
            var groups: [String: [[String: Any]]] = [:]
            var order: [String] = []
            for c in children {
                let k = c.jsonKey(inContainer: isContainer || name == "Hub")
                if groups[k] == nil { order.append(k) }
                groups[k, default: []].append(c.json(isContainer: c.name == "Extras"))
            }
            for k in order { out[k] = k == "Extras" ? groups[k]?.first as Any : groups[k] as Any }
            return out
        }
    }

    final class Builder: NSObject, XMLParserDelegate {
        var root: Node?
        var stack: [Node] = []
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let n = Node(name: elementName, attrs: attributeDict)
            if let parent = stack.last { parent.children.append(n) } else { root = n }
            stack.append(n)
        }
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            stack.removeLast()
        }
    }
}

enum PlexMapper {
    static func kind(_ type: String?) -> ServerItem.Kind {
        switch type {
        case "movie": .movie
        case "show": .show
        case "season": .season
        case "episode": .episode
        case "clip": .video
        default: .other
        }
    }

    static func libraryKind(_ type: String?) -> ServerLibraryInfo.Kind {
        switch type {
        case "movie": .movies
        case "show": .shows
        case "artist": .music
        default: .other
        }
    }

    static func url(_ base: URL, _ path: String?, token: String?) -> URL? {
        guard let path, !path.isEmpty else { return nil }
        if path.hasPrefix("http://") || path.hasPrefix("https://") { return URL(string: path) }
        let (p, q) = path.split(separator: "?", maxSplits: 1).map(String.init).splitPair()
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        var basePath = c.percentEncodedPath
        if basePath.hasSuffix("/") { basePath.removeLast() }
        c.percentEncodedPath = basePath + (p.hasPrefix("/") ? p : "/" + p)
        if let q { c.percentEncodedQuery = q }
        if let token { c.addQuery(["X-Plex-Token": token]) }
        return c.url
    }

    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f.date(from: String(s.prefix(10)))
    }

    static func item(_ m: PlexDTO.Metadata, base: URL, token: String?) -> ServerItem {
        let kind = kind(m.type)
        let versions: [ServerMediaVersion] = (m.Media ?? []).enumerated().compactMap { mediaIndex, media in
            guard let part = media.Part?.first else { return nil }
            let streams = part.Stream ?? []
            let subs = streams.filter { $0.streamType == 3 }.map { s in
                ServerSubtitleStream(index: s.index ?? 0, language: s.languageTag ?? s.languageCode ?? s.language,
                                     title: s.displayTitle ?? s.title, codec: s.codec,
                                     isExternal: s.key != nil, isForced: s.forced ?? false,
                                     url: s.key.flatMap { url(base, $0, token: token) }, serverStreamID: s.id)
            }
            let height = media.height ?? Int(media.videoResolution ?? "")
            return ServerMediaVersion(id: media.id, name: media.title, container: media.container ?? part.container,
                                      size: part.size, bitrate: media.bitrate.map { $0 * 1000 },
                                      width: media.width, height: height, videoCodec: media.videoCodec,
                                      audioCodec: media.audioCodec, path: part.file, partKey: part.key, serverMediaIndex: mediaIndex, serverPartIndex: 0,
                                      serverAudioStreamIDs: Dictionary(streams.filter { $0.streamType == 2 && $0.index != nil }.map { ($0.index!, $0.id) }, uniquingKeysWith: { first, _ in first }),
                                      subtitleStreams: subs)
        }
        let posterPath: String? = switch kind {
        case .episode: m.grandparentThumb ?? m.parentThumb ?? m.thumb
        default: m.thumb
        }
        let seasonNumber: Int? = switch kind {
        case .season: m.index
        case .episode: m.parentIndex
        default: nil
        }
        return ServerItem(
            id: m.ratingKey, kind: kind, title: m.title ?? "", sortTitle: m.titleSort, overview: m.summary,
            year: m.year, rating: m.audienceRating ?? m.rating, officialRating: m.contentRating,
            posterURL: url(base, posterPath, token: token), backdropURL: url(base, m.art ?? m.grandparentArt, token: token),
            duration: m.duration.map { Double($0) / 1000 },
            seriesID: kind == .episode ? m.grandparentRatingKey : (kind == .season ? m.parentRatingKey : nil),
            seriesTitle: kind == .episode ? m.grandparentTitle : (kind == .season ? m.parentTitle : nil),
            seasonID: kind == .episode ? m.parentRatingKey : nil,
            seasonNumber: seasonNumber, episodeNumber: kind == .episode ? m.index : nil,
            premiereDate: date(m.originallyAvailableAt), genres: (m.Genre ?? []).map(\.tag),
            isPlayed: kind.isContainer ? (m.leafCount != nil && m.leafCount == m.viewedLeafCount) : (m.viewCount ?? 0) > 0,
            playbackPosition: Double(m.viewOffset ?? 0) / 1000, playCount: m.viewCount ?? 0,
            unplayedCount: m.leafCount.map { $0 - (m.viewedLeafCount ?? 0) }, versions: versions,
            tmdbID: (m.Guid?.compactMap { $0.id.hasPrefix("tmdb://") ? Int($0.id.dropFirst(7)) : nil }.first)
                ?? (m.guid?.hasPrefix("tmdb://") == true ? Int(m.guid!.dropFirst(7)) : nil),
            imdbID: m.Guid?.first(where: { $0.id.hasPrefix("imdb://") })?.id.dropFirst(7).description
                ?? (m.guid?.hasPrefix("imdb://") == true ? String(m.guid!.dropFirst(7)) : nil),
            lastPlayedAt: m.lastViewedAt.map { Date(timeIntervalSince1970: TimeInterval($0)) })
    }
}

extension ServerItem.Kind {
    var isContainer: Bool { self == .show || self == .season || self == .folder }
}

private extension Array where Element == String {
    func splitPair() -> (String, String?) { (first ?? "", count > 1 ? self[1] : nil) }
}
