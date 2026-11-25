import Foundation

public enum MetadataKind: String, Sendable, Codable, Hashable {
    case movie, series
}

/// A person credited on a work.
public struct PersonCredit: Sendable, Codable, Hashable {
    public var name: String
    public var role: CreditRole
    public var character: String?
    public var order: Int
    public var tmdbID: Int?
    public var tvmazeID: Int?
    public var profileURL: URL?

    public init(name: String, role: CreditRole, character: String? = nil, order: Int = 0, tmdbID: Int? = nil,
                tvmazeID: Int? = nil, profileURL: URL? = nil) {
        self.name = name; self.role = role; self.character = character; self.order = order
        self.tmdbID = tmdbID; self.tvmazeID = tvmazeID; self.profileURL = profileURL
    }
}

public struct CollectionInfo: Sendable, Codable, Hashable {
    public var tmdbID: Int?
    public var name: String
    public var posterURL: URL?

    public init(tmdbID: Int? = nil, name: String, posterURL: URL? = nil) {
        self.tmdbID = tmdbID; self.name = name; self.posterURL = posterURL
    }
}

/// Sidecar fields that have no equivalent in the normal library columns.
public struct NFODetails: Sendable, Codable, Hashable {
    public var mpaa: String?
    public var studios: [String]
    public var countries: [String]
    public var tags: [String]
    public var ids: [String: String]
    public var lockData: Bool?

    mutating func merge(_ other: Self) {
        mpaa = mpaa ?? other.mpaa
        if studios.isEmpty { studios = other.studios }
        if countries.isEmpty { countries = other.countries }
        if tags.isEmpty { tags = other.tags }
        ids.merge(other.ids) { first, _ in first }
        lockData = lockData ?? other.lockData
    }

    public init(mpaa: String? = nil, studios: [String] = [], countries: [String] = [],
                tags: [String] = [], ids: [String: String] = [:], lockData: Bool? = nil) {
        self.mpaa = mpaa; self.studios = studios; self.countries = countries
        self.tags = tags; self.ids = ids; self.lockData = lockData
    }
}

public struct MovieMetadata: Sendable, Codable, Equatable {
    public var title: String?
    public var originalTitle: String?
    public var sortTitle: String?
    public var nfoDetails: NFODetails?
    public var mpaa: String? { nfoDetails?.mpaa }
    public var studios: [String] { nfoDetails?.studios ?? [] }
    public var countries: [String] { nfoDetails?.countries ?? [] }
    public var tags: [String] { nfoDetails?.tags ?? [] }
    public var tvdbID: Int? { nfoDetails?.ids["tvdb"].flatMap(Int.init) }
    public var lockData: Bool? { nfoDetails?.lockData }
    public var bangumiID: Int? { nfoDetails?.ids["bangumi"].flatMap(Int.init) }
    public var year: Int?
    public var releaseDate: String?
    public var overview: String?
    public var tagline: String?
    public var rating: Double?
    public var runtime: Int?
    public var genres: [String] = []
    public var credits: [PersonCredit] = []
    public var posterURL: URL?
    public var backdropURL: URL?
    public var tmdbID: Int?
    public var imdbID: String?
    public var collection: CollectionInfo?
    /// Providers that contributed, in order ("nfo", "tmdb", "filename").
    public var sources: [String] = []

    public init(title: String? = nil, originalTitle: String? = nil, year: Int? = nil, releaseDate: String? = nil,
                overview: String? = nil, tagline: String? = nil, rating: Double? = nil, runtime: Int? = nil,
                genres: [String] = [], credits: [PersonCredit] = [], posterURL: URL? = nil,
                backdropURL: URL? = nil, tmdbID: Int? = nil, imdbID: String? = nil,
                collection: CollectionInfo? = nil, sources: [String] = []) {
        self.title = title; self.originalTitle = originalTitle; self.year = year; self.releaseDate = releaseDate
        self.overview = overview; self.tagline = tagline; self.rating = rating; self.runtime = runtime
        self.genres = genres; self.credits = credits; self.posterURL = posterURL; self.backdropURL = backdropURL
        self.tmdbID = tmdbID; self.imdbID = imdbID; self.collection = collection; self.sources = sources
    }

    /// Enough to skip the remaining providers.
    public var isComplete: Bool { title != nil && overview != nil && posterURL != nil }

    /// Fills fields that are still empty with `other`'s values.
    public mutating func merge(_ other: MovieMetadata) {
        title = title ?? other.title
        originalTitle = originalTitle ?? other.originalTitle
        sortTitle = sortTitle ?? other.sortTitle
        if let details = other.nfoDetails {
            if nfoDetails == nil { nfoDetails = details }
            else { nfoDetails?.merge(details) }
        }
        year = year ?? other.year
        releaseDate = releaseDate ?? other.releaseDate
        overview = overview ?? other.overview
        tagline = tagline ?? other.tagline
        rating = rating ?? other.rating
        runtime = runtime ?? other.runtime
        if genres.isEmpty { genres = other.genres }
        if credits.isEmpty { credits = other.credits }
        posterURL = posterURL ?? other.posterURL
        backdropURL = backdropURL ?? other.backdropURL
        tmdbID = tmdbID ?? other.tmdbID
        imdbID = imdbID ?? other.imdbID
        collection = collection ?? other.collection
        sources += other.sources.filter { !sources.contains($0) }
    }
}

public struct EpisodeMetadata: Sendable, Codable, Equatable {
    public var seasonNumber: Int
    public var episodeNumber: Int
    public var title: String?
    public var overview: String?
    public var airDate: String?
    public var stillURL: URL?
    public var runtime: Int?
    public var rating: Double?

    public init(seasonNumber: Int, episodeNumber: Int, title: String? = nil, overview: String? = nil,
                airDate: String? = nil, stillURL: URL? = nil, runtime: Int? = nil, rating: Double? = nil) {
        self.seasonNumber = seasonNumber; self.episodeNumber = episodeNumber; self.title = title
        self.overview = overview; self.airDate = airDate; self.stillURL = stillURL; self.runtime = runtime
        self.rating = rating
    }

    mutating func merge(_ other: EpisodeMetadata) {
        title = title ?? other.title
        overview = overview ?? other.overview
        airDate = airDate ?? other.airDate
        stillURL = stillURL ?? other.stillURL
        runtime = runtime ?? other.runtime
        rating = rating ?? other.rating
    }
}

public struct SeasonMetadata: Sendable, Codable, Equatable {
    public var seasonNumber: Int
    public var title: String?
    public var overview: String?
    public var posterURL: URL?
    public var airDate: String?
    public var episodes: [EpisodeMetadata] = []

    public init(seasonNumber: Int, title: String? = nil, overview: String? = nil, posterURL: URL? = nil,
                airDate: String? = nil, episodes: [EpisodeMetadata] = []) {
        self.seasonNumber = seasonNumber; self.title = title; self.overview = overview
        self.posterURL = posterURL; self.airDate = airDate; self.episodes = episodes
    }

    mutating func merge(_ other: SeasonMetadata) {
        title = title ?? other.title
        overview = overview ?? other.overview
        posterURL = posterURL ?? other.posterURL
        airDate = airDate ?? other.airDate
        for ep in other.episodes {
            if let i = episodes.firstIndex(where: { $0.episodeNumber == ep.episodeNumber }) {
                episodes[i].merge(ep)
            } else {
                episodes.append(ep)
            }
        }
    }
}

public struct SeriesMetadata: Sendable, Codable, Equatable {
    public var title: String?
    public var originalTitle: String?
    public var sortTitle: String?
    public var nfoDetails: NFODetails?
    public var lockData: Bool? { nfoDetails?.lockData }
    public var bangumiID: Int? { nfoDetails?.ids["bangumi"].flatMap(Int.init) }
    public var year: Int?
    public var firstAirDate: String?
    public var overview: String?
    public var rating: Double?
    public var status: String?
    public var genres: [String] = []
    public var credits: [PersonCredit] = []
    public var posterURL: URL?
    public var backdropURL: URL?
    public var tmdbID: Int?
    public var tvmazeID: Int?
    public var imdbID: String?
    public var seasons: [SeasonMetadata] = []
    public var sources: [String] = []

    public init(title: String? = nil, originalTitle: String? = nil, year: Int? = nil, firstAirDate: String? = nil,
                overview: String? = nil, rating: Double? = nil, status: String? = nil, genres: [String] = [],
                credits: [PersonCredit] = [], posterURL: URL? = nil, backdropURL: URL? = nil, tmdbID: Int? = nil,
                tvmazeID: Int? = nil, imdbID: String? = nil, seasons: [SeasonMetadata] = [], sources: [String] = []) {
        self.title = title; self.originalTitle = originalTitle; self.year = year; self.firstAirDate = firstAirDate
        self.overview = overview; self.rating = rating; self.status = status; self.genres = genres
        self.credits = credits; self.posterURL = posterURL; self.backdropURL = backdropURL; self.tmdbID = tmdbID
        self.tvmazeID = tvmazeID; self.imdbID = imdbID; self.seasons = seasons; self.sources = sources
    }

    public var isComplete: Bool {
        title != nil && overview != nil && posterURL != nil
            && seasons.contains { !$0.episodes.isEmpty } && seasons.allSatisfy { $0.episodes.allSatisfy { $0.title != nil } }
    }

    public mutating func merge(_ other: SeriesMetadata) {
        title = title ?? other.title
        originalTitle = originalTitle ?? other.originalTitle
        sortTitle = sortTitle ?? other.sortTitle
        if let details = other.nfoDetails {
            if nfoDetails == nil { nfoDetails = details }
            else { nfoDetails?.merge(details) }
        }
        year = year ?? other.year
        firstAirDate = firstAirDate ?? other.firstAirDate
        overview = overview ?? other.overview
        rating = rating ?? other.rating
        status = status ?? other.status
        if genres.isEmpty { genres = other.genres }
        if credits.isEmpty { credits = other.credits }
        posterURL = posterURL ?? other.posterURL
        backdropURL = backdropURL ?? other.backdropURL
        tmdbID = tmdbID ?? other.tmdbID
        tvmazeID = tvmazeID ?? other.tvmazeID
        imdbID = imdbID ?? other.imdbID
        for season in other.seasons {
            if let i = seasons.firstIndex(where: { $0.seasonNumber == season.seasonNumber }) {
                seasons[i].merge(season)
            } else {
                seasons.append(season)
            }
        }
        sources += other.sources.filter { !sources.contains($0) }
    }

    public func episode(season: Int, number: Int) -> EpisodeMetadata? {
        seasons.first { $0.seasonNumber == season }?.episodes.first { $0.episodeNumber == number }
    }
}

/// A search result offered to the user when re-matching an item.
public struct MetadataCandidate: Sendable, Codable, Hashable, Identifiable {
    public var id: String { "\(provider):\(kind.rawValue):\(providerID)" }
    public var provider: String
    public var kind: MetadataKind
    /// The provider's own identifier (TMDB id, TVmaze id).
    public var providerID: String
    public var title: String
    public var originalTitle: String?
    public var year: Int?
    public var overview: String?
    public var posterURL: URL?
    public var tmdbID: Int?
    public var tvmazeID: Int?
    public var imdbID: String?

    public init(provider: String, kind: MetadataKind, providerID: String, title: String, originalTitle: String? = nil,
                year: Int? = nil, overview: String? = nil, posterURL: URL? = nil, tmdbID: Int? = nil,
                tvmazeID: Int? = nil, imdbID: String? = nil) {
        self.provider = provider; self.kind = kind; self.providerID = providerID; self.title = title
        self.originalTitle = originalTitle; self.year = year; self.overview = overview; self.posterURL = posterURL
        self.tmdbID = tmdbID; self.tvmazeID = tvmazeID; self.imdbID = imdbID
    }
}

/// A file of a series, for providers that read per-episode sidecar files.
public struct EpisodeFileRef: Sendable, Hashable {
    public var seasonNumber: Int
    public var episodeNumber: Int
    public var url: URL

    public init(seasonNumber: Int, episodeNumber: Int, url: URL) {
        self.seasonNumber = seasonNumber; self.episodeNumber = episodeNumber; self.url = url
    }
}

/// What to look up.
public struct MetadataQuery: Sendable, Hashable {
    public var kind: MetadataKind
    public var title: String
    public var year: Int?
    public var tmdbID: Int?
    public var imdbID: String?
    public var tvmazeID: Int?
    public var bangumiID: Int?
    /// Provider-local identity for an explicitly selected candidate.
    public var providerItemID: String?
    /// Files of the work (movie versions, or every episode file).
    public var fileURLs: [URL]
    /// Movie folder, or series root folder.
    public var folderURL: URL?
    /// Seasons present in the library (series only).
    public var seasonNumbers: [Int]
    public var episodeFiles: [EpisodeFileRef]

    public init(kind: MetadataKind, title: String, year: Int? = nil, tmdbID: Int? = nil, imdbID: String? = nil,
                tvmazeID: Int? = nil, fileURLs: [URL] = [], folderURL: URL? = nil, seasonNumbers: [Int] = [],
                episodeFiles: [EpisodeFileRef] = []) {
        self.kind = kind; self.title = title; self.year = year; self.tmdbID = tmdbID; self.imdbID = imdbID
        self.tvmazeID = tvmazeID; self.fileURLs = fileURLs; self.folderURL = folderURL
        self.seasonNumbers = seasonNumbers; self.episodeFiles = episodeFiles
    }
}

/// A source of metadata. All methods have "not supported" defaults.
public protocol MetadataProvider: Sendable {
    /// Stable identifier ("nfo", "tmdb", "tvmaze", "filename").
    var id: String { get }
    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata?
    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata?
    func search(_ text: String, kind: MetadataKind, year: Int?) async throws -> [MetadataCandidate]
}

extension MetadataProvider {
    public func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? { nil }
    public func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? { nil }
    public func search(_ text: String, kind: MetadataKind, year: Int?) async throws -> [MetadataCandidate] { [] }
}

public enum MetadataError: Error, Sendable, Equatable, CustomStringConvertible {
    case http(status: Int, url: String)
    case invalidResponse
    case decoding(String)
    case providerNotFound(String)
    case itemNotFound

    private static func redacted(_ url: String) -> String {
        guard var value = URLComponents(string: url) else { return "resource" }
        value.query = nil; value.user = nil; value.password = nil; return value.string ?? "resource"
    }
    public var description: String {
        switch self {
        case .http(let status, let url): "HTTP \(status) for \(Self.redacted(url))"
        case .invalidResponse: "Invalid response"
        case .decoding(let message): "Decoding failed: \(message)"
        case .providerNotFound(let id): "No metadata provider '\(id)'"
        case .itemNotFound: "Library item not found"
        }
    }
}

// MARK: - HTTP

/// Minimal HTTP abstraction so providers can be tested with fixtures.
public protocol HTTPClient: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionHTTPClient: HTTPClient {
    public let session: URLSession

    public init(session: URLSession = .shared) { self.session = session }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var bounded = request; bounded.timeoutInterval = min(request.timeoutInterval, 20)
        let (bytes, response) = try await session.bytes(for: bounded)
        guard response.expectedContentLength <= 32 << 20 else { throw MetadataError.invalidResponse }
        var data = Data()
        for try await byte in bytes { guard data.count < 32 << 20 else { throw MetadataError.invalidResponse }; data.append(byte) }
        guard let http = response as? HTTPURLResponse else { throw MetadataError.invalidResponse }
        return (data, http)
    }
}

extension HTTPClient {
    func getJSON<T: Decodable>(_ type: T.Type, _ request: URLRequest) async throws -> T {
        let (data, response) = try await data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            throw MetadataError.http(status: response.statusCode, url: request.url?.absoluteString ?? "")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw MetadataError.decoding(String(describing: error))
        }
    }
}

extension String {
    /// nil for empty / whitespace-only strings.
    var nilIfBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    /// Year from "2010-07-15".
    var leadingYear: Int? {
        guard count >= 4, let y = Int(prefix(4)), (1800...2200).contains(y) else { return nil }
        return y
    }

    /// Removes HTML tags and decodes the common entities (TVmaze summaries).
    var strippingHTML: String {
        var s = replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "</p>\\s*<p>", with: "\n\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, char) in ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&nbsp;": " ",
                               "&apos;": "'"] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
