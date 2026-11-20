import Foundation

/// TVmaze (https://www.tvmaze.com/api) — free, no key. Series only; used as
/// the fallback when no TMDB key is configured.
public struct TVmazeProvider: MetadataProvider {
    public let id = "tvmaze"
    public var baseURL: URL
    let http: any HTTPClient

    public init(http: any HTTPClient = URLSessionHTTPClient(), baseURL: URL = URL(string: "https://api.tvmaze.com")!) {
        self.http = http
        self.baseURL = baseURL
    }

    func request(_ path: String, _ query: [URLQueryItem] = []) -> URLRequest {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("FreeFuse-MediaLibrary/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        return request
    }

    public func searchShows(_ text: String) async throws -> [TVmaze.SearchResult] {
        try await http.getJSON([TVmaze.SearchResult].self, request("search/shows", [URLQueryItem(name: "q", value: text)]))
    }

    public func show(id: Int) async throws -> TVmaze.Show {
        try await http.getJSON(TVmaze.Show.self, request("shows/\(id)", [
            URLQueryItem(name: "embed[]", value: "episodes"), URLQueryItem(name: "embed[]", value: "cast"),
        ]))
    }

    func lookup(imdbID: String) async throws -> TVmaze.Show? {
        do {
            return try await http.getJSON(TVmaze.Show.self, request("lookup/shows", [URLQueryItem(name: "imdb", value: imdbID)]))
        } catch MetadataError.http(status: 404, _) {
            return nil
        }
    }

    public func search(_ text: String, kind: MetadataKind, year: Int?) async throws -> [MetadataCandidate] {
        guard kind == .series else { return [] }
        return try await searchShows(text).map { r in
            MetadataCandidate(provider: id, kind: .series, providerID: String(r.show.id), title: r.show.name,
                              year: r.show.premiered?.leadingYear, overview: r.show.summary?.strippingHTML.nilIfBlank,
                              posterURL: r.show.image?.medium.flatMap(URL.init(string:)), tvmazeID: r.show.id,
                              imdbID: r.show.externals?.imdb)
        }
    }

    public func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        var showID = query.tvmazeID
        if showID == nil, let imdb = query.imdbID { showID = try await lookup(imdbID: imdb)?.id }
        if showID == nil, !query.title.isEmpty {
            let results = try await searchShows(query.title)
            showID = TMDBProvider.bestMatch(results, title: query.title, year: query.year,
                                            titles: { [$0.show.name] }, year: { $0.show.premiered?.leadingYear })?.show.id
            // US remakes are usually filed as "Shameless (US)"; TVmaze names both "Shameless" and tells them apart by country.
            let (bare, country) = TVmaze.splitCountry(query.title)
            if showID == nil, let country, bare != query.title {
                let candidates = try await searchShows(bare).filter { $0.show.countryCode == country }
                showID = TMDBProvider.bestMatch(candidates, title: bare, year: query.year,
                                                titles: { [$0.show.name] }, year: { $0.show.premiered?.leadingYear })?.show.id
            }
        }
        guard let showID else { return nil }
        return map(try await show(id: showID), seasons: query.seasonNumbers)
    }

    /// Maps a show (with embedded episodes / cast). When `seasons` is empty
    /// every season is kept.
    func map(_ show: TVmaze.Show, seasons wanted: [Int]) -> SeriesMetadata {
        let episodes = (show.embedded?.episodes ?? []).filter { $0.number != nil }
        var seasons: [SeasonMetadata] = []
        for (number, eps) in Dictionary(grouping: episodes, by: \.season) where wanted.isEmpty || wanted.contains(number) {
            seasons.append(SeasonMetadata(
                seasonNumber: number, airDate: eps.compactMap(\.airdate).min(),
                episodes: eps.sorted { ($0.number ?? 0) < ($1.number ?? 0) }.map {
                    EpisodeMetadata(seasonNumber: $0.season, episodeNumber: $0.number ?? 0, title: $0.name.nilIfBlank,
                                    overview: $0.summary?.strippingHTML.nilIfBlank, airDate: $0.airdate?.nilIfBlank,
                                    stillURL: ($0.image?.original ?? $0.image?.medium).flatMap(URL.init(string:)),
                                    runtime: $0.runtime, rating: $0.rating?.average)
                }))
        }
        seasons.sort { $0.seasonNumber < $1.seasonNumber }
        let credits = (show.embedded?.cast ?? []).prefix(20).enumerated().map { i, c in
            PersonCredit(name: c.person.name, role: .cast, character: c.character?.name, order: i,
                         tvmazeID: c.person.id,
                         profileURL: (c.person.image?.medium ?? c.person.image?.original).flatMap(URL.init(string:)))
        }
        return SeriesMetadata(
            title: show.name, year: show.premiered?.leadingYear, firstAirDate: show.premiered,
            overview: show.summary?.strippingHTML.nilIfBlank, rating: show.rating?.average, status: show.status,
            genres: show.genres ?? [], credits: Array(credits),
            posterURL: (show.image?.original ?? show.image?.medium).flatMap(URL.init(string:)),
            tvmazeID: show.id, imdbID: show.externals?.imdb, seasons: seasons, sources: [id])
    }
}

/// TVmaze response models.
public enum TVmaze {
    public struct Image: Decodable, Sendable {
        public var medium: String?
        public var original: String?
    }

    public struct Rating: Decodable, Sendable {
        public var average: Double?
    }

    public struct Externals: Decodable, Sendable {
        public var imdb: String?
        public var thetvdb: Int?
        public var tvrage: Int?
    }

    public struct Episode: Decodable, Sendable {
        public var id: Int
        public var name: String
        public var season: Int
        public var number: Int?
        public var airdate: String?
        public var runtime: Int?
        public var rating: Rating?
        public var image: Image?
        public var summary: String?
    }

    public struct Person: Decodable, Sendable {
        public var id: Int
        public var name: String
        public var image: Image?
    }

    public struct Character: Decodable, Sendable {
        public var id: Int?
        public var name: String
    }

    public struct CastMember: Decodable, Sendable {
        public var person: Person
        public var character: Character?
    }

    public struct Embedded: Decodable, Sendable {
        public var episodes: [Episode]?
        public var cast: [CastMember]?
    }

    public struct Show: Decodable, Sendable {
        public var id: Int
        public var name: String
        public var language: String?
        public var genres: [String]?
        public var status: String?
        public var premiered: String?
        public var rating: Rating?
        public var image: Image?
        public var summary: String?
        public var externals: Externals?
        public var embedded: Embedded?
        public var network: Channel?
        public var webChannel: Channel?
        /// ISO country of the broadcaster ("US", "GB"…).
        public var countryCode: String? { network?.country?.code ?? webChannel?.country?.code }

        enum CodingKeys: String, CodingKey {
            case id, name, language, genres, status, premiered, rating, image, summary, externals, network, webChannel
            case embedded = "_embedded"
        }
    }

    public struct Channel: Decodable, Sendable {
        public struct Country: Decodable, Sendable { public var code: String? }
        public var name: String?
        public var country: Country?
    }

    /// "Shameless (US)", "The Office UK", "Kitchen Nightmares (2007)" → bare title + broadcaster country.
    public static func splitCountry(_ title: String) -> (title: String, country: String?) {
        let map = ["US": "US", "USA": "US", "UK": "GB", "GB": "GB", "AU": "AU", "CA": "CA", "NZ": "NZ", "IE": "IE"]
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        for (token, code) in map {
            for suffix in [" (\(token))", " [\(token)]", " \(token)"] where trimmed.uppercased().hasSuffix(suffix.uppercased()) {
                return (String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces), code)
            }
        }
        return (trimmed, nil)
    }

    public struct SearchResult: Decodable, Sendable {
        public var score: Double?
        public var show: Show
    }
}
