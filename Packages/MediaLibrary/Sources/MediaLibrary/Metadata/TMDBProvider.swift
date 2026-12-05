import Foundation

/// TMDB credentials. Never hard-code them — read from the user's settings /
/// Keychain and pass them in.
public enum TMDBCredential: Sendable, Equatable {
    /// v3 API key, sent as the `api_key` query parameter.
    case apiKey(String)
    /// v4 "API Read Access Token", sent as `Authorization: Bearer …`.
    case bearerToken(String)

    /// Detects the kind from the string: v4 tokens are JWTs (`eyJ…`), v3
    /// keys are 32 hex characters.
    public init(_ string: String) {
        let s = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("eyJ") || s.count > 40 { self = .bearerToken(s) } else { self = .apiKey(s) }
    }
}

/// The Movie Database (https://www.themoviedb.org) provider.
public struct TMDBProvider: MetadataProvider {
    public let id = "tmdb"
    public let credential: TMDBCredential
    /// e.g. "zh-CN", "en-US".
    public var language: String
    /// Artwork language (ISO 639-1, e.g. "zh", "en"); nil follows `language`. "none" prefers textless art.
    public var imageLanguage: String?
    public var baseURL: URL
    public var imageBaseURL: URL
    public var posterSize = "w780"
    public var backdropSize = "original"
    public var profileSize = "w185"
    public var stillSize = "w300"
    let http: any HTTPClient

    public init(credential: TMDBCredential, language: String = "zh-CN", imageLanguage: String? = nil, http: any HTTPClient = URLSessionHTTPClient(),
                baseURL: URL = URL(string: "https://api.themoviedb.org/3")!,
                imageBaseURL: URL = URL(string: "https://image.tmdb.org/t/p")!) {
        self.credential = credential
        self.language = language
        self.imageLanguage = imageLanguage
        self.http = http
        self.baseURL = baseURL
        self.imageBaseURL = imageBaseURL
    }

    // MARK: Requests

    func request(_ path: String, _ query: [String: String] = [:]) -> URLRequest {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        var items = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        if case .apiKey(let key) = credential { items.append(URLQueryItem(name: "api_key", value: key)) }
        components.queryItems = items.isEmpty ? nil : items
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if case .bearerToken(let token) = credential {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 20
        return request
    }

    /// Primary artwork language code, or nil for textless ("none").
    var artworkLanguage: String? {
        if let imageLanguage, imageLanguage != "auto" { return imageLanguage == "none" ? nil : imageLanguage }
        return language.split(separator: "-").first.map(String.init) ?? "en"
    }
    private var imageLanguages: String {
        guard let primary = artworkLanguage else { return "null,en" }
        return primary == "en" ? "en,null" : "\(primary),en,null"
    }
    /// TMDB's default poster follows the text language; honour an explicit artwork language first.
    func pickImage(_ images: [TMDB.Image]?, fallback: String?) -> String? {
        guard imageLanguage != nil, imageLanguage != "auto", let images, !images.isEmpty else { return fallback ?? images?.first?.file_path }
        let want = artworkLanguage
        return images.first { $0.iso_639_1 == want }?.file_path ?? fallback ?? images.first?.file_path
    }

    func imageURL(_ path: String?, size: String) -> URL? {
        guard let path = path?.nilIfBlank else { return nil }
        return imageBaseURL.appendingPathComponent(size).appendingPathComponent(path.hasPrefix("/") ? String(path.dropFirst()) : path)
    }

    // MARK: Search

    public func searchMovies(_ text: String, year: Int?) async throws -> [TMDB.MovieResult] {
        var q = ["query": text, "language": language, "include_adult": "false"]
        if let year { q["year"] = String(year) }
        return try await http.getJSON(TMDB.Page<TMDB.MovieResult>.self, request("search/movie", q)).results
    }

    public func searchTV(_ text: String, year: Int?) async throws -> [TMDB.TVResult] {
        var q = ["query": text, "language": language, "include_adult": "false"]
        if let year { q["first_air_date_year"] = String(year) }
        return try await http.getJSON(TMDB.Page<TMDB.TVResult>.self, request("search/tv", q)).results
    }

    public func search(_ text: String, kind: MetadataKind, year: Int?) async throws -> [MetadataCandidate] {
        switch kind {
        case .movie:
            return try await searchMovies(text, year: year).map {
                MetadataCandidate(provider: id, kind: .movie, providerID: String($0.id), title: $0.title ?? "",
                                  originalTitle: $0.original_title, year: $0.release_date?.leadingYear,
                                  overview: $0.overview?.nilIfBlank, posterURL: imageURL($0.poster_path, size: "w342"),
                                  tmdbID: $0.id)
            }
        case .series:
            return try await searchTV(text, year: year).map {
                MetadataCandidate(provider: id, kind: .series, providerID: String($0.id), title: $0.name ?? "",
                                  originalTitle: $0.original_name, year: $0.first_air_date?.leadingYear,
                                  overview: $0.overview?.nilIfBlank, posterURL: imageURL($0.poster_path, size: "w342"),
                                  tmdbID: $0.id)
            }
        }
    }

    // MARK: Movies

    public func movieDetails(id: Int) async throws -> TMDB.MovieDetails {
        try await http.getJSON(TMDB.MovieDetails.self, request("movie/\(id)", [
            "language": language, "append_to_response": "credits,images",
            "include_image_language": imageLanguages,
        ]))
    }

    func find(imdbID: String) async throws -> TMDB.FindResult {
        try await http.getJSON(TMDB.FindResult.self, request("find/\(imdbID)", [
            "external_source": "imdb_id", "language": language,
        ]))
    }

    public func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? {
        var tmdbID = query.tmdbID
        if tmdbID == nil, let imdb = query.imdbID {
            tmdbID = try await find(imdbID: imdb).movie_results?.first?.id
        }
        if tmdbID == nil, !query.title.isEmpty {
            var results = try await searchMovies(query.title, year: query.year)
            if results.isEmpty, query.year != nil { results = try await searchMovies(query.title, year: nil) }
            tmdbID = Self.bestMatch(results, title: query.title, year: query.year,
                                    titles: { [$0.title, $0.original_title] }, year: { $0.release_date?.leadingYear })?.id
        }
        guard let tmdbID else { return nil }
        return map(try await movieDetails(id: tmdbID))
    }

    func map(_ d: TMDB.MovieDetails) -> MovieMetadata {
        var credits: [PersonCredit] = []
        for c in (d.credits?.cast ?? []).prefix(20) {
            credits.append(PersonCredit(name: c.name, role: .cast, character: c.character?.nilIfBlank,
                                        order: c.order ?? credits.count, tmdbID: c.id,
                                        profileURL: imageURL(c.profile_path, size: profileSize)))
        }
        for c in d.credits?.crew ?? [] {
            let role: CreditRole? = switch c.job {
            case "Director": .director
            case "Screenplay", "Writer": .writer
            default: nil
            }
            if let role {
                credits.append(PersonCredit(name: c.name, role: role, order: credits.count, tmdbID: c.id,
                                            profileURL: imageURL(c.profile_path, size: profileSize)))
            }
        }
        // Prefer a localized poster from `images` when the default one is missing.
        let poster = pickImage(d.images?.posters, fallback: d.poster_path)
        let backdrop = d.backdrop_path ?? d.images?.backdrops?.first?.file_path
        return MovieMetadata(
            title: d.title?.nilIfBlank, originalTitle: d.original_title?.nilIfBlank,
            year: d.release_date?.leadingYear, releaseDate: d.release_date?.nilIfBlank,
            overview: d.overview?.nilIfBlank, tagline: d.tagline?.nilIfBlank,
            rating: d.vote_average.flatMap { $0 > 0 ? $0 : nil }, runtime: d.runtime.flatMap { $0 > 0 ? $0 : nil },
            genres: d.genres?.map(\.name) ?? [], credits: credits,
            posterURL: imageURL(poster, size: posterSize), backdropURL: imageURL(backdrop, size: backdropSize),
            tmdbID: d.id, imdbID: d.imdb_id?.nilIfBlank,
            collection: d.belongs_to_collection.map {
                CollectionInfo(tmdbID: $0.id, name: $0.name, posterURL: imageURL($0.poster_path, size: posterSize))
            },
            sources: [id])
    }

    // MARK: TV

    public func tvDetails(id: Int) async throws -> TMDB.TVDetails {
        try await http.getJSON(TMDB.TVDetails.self, request("tv/\(id)", [
            "language": language, "append_to_response": "credits,images,external_ids",
            "include_image_language": imageLanguages,
        ]))
    }

    public func seasonDetails(tvID: Int, season: Int) async throws -> TMDB.SeasonDetails {
        try await http.getJSON(TMDB.SeasonDetails.self, request("tv/\(tvID)/season/\(season)", ["language": language]))
    }

    public func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        var tmdbID = query.tmdbID
        if tmdbID == nil, let imdb = query.imdbID {
            tmdbID = try await find(imdbID: imdb).tv_results?.first?.id
        }
        if tmdbID == nil, !query.title.isEmpty {
            var results = try await searchTV(query.title, year: query.year)
            if results.isEmpty, query.year != nil { results = try await searchTV(query.title, year: nil) }
            tmdbID = Self.bestMatch(results, title: query.title, year: query.year,
                                    titles: { [$0.name, $0.original_name] }, year: { $0.first_air_date?.leadingYear })?.id
        }
        guard let tmdbID else { return nil }
        let details = try await tvDetails(id: tmdbID)
        var seasons: [SeasonMetadata] = []
        for number in query.seasonNumbers.sorted() {
            do {
                seasons.append(map(try await seasonDetails(tvID: tmdbID, season: number)))
            } catch MetadataError.http(status: 404, _) {
                continue
            }
        }
        return map(details, seasons: seasons)
    }

    func map(_ s: TMDB.SeasonDetails) -> SeasonMetadata {
        SeasonMetadata(
            seasonNumber: s.season_number, title: s.name?.nilIfBlank, overview: s.overview?.nilIfBlank,
            posterURL: imageURL(s.poster_path, size: posterSize), airDate: s.air_date?.nilIfBlank,
            episodes: (s.episodes ?? []).map {
                EpisodeMetadata(seasonNumber: $0.season_number ?? s.season_number, episodeNumber: $0.episode_number,
                                title: $0.name?.nilIfBlank, overview: $0.overview?.nilIfBlank,
                                airDate: $0.air_date?.nilIfBlank, stillURL: imageURL($0.still_path, size: stillSize),
                                runtime: $0.runtime, rating: $0.vote_average.flatMap { $0 > 0 ? $0 : nil })
            })
    }

    func map(_ d: TMDB.TVDetails, seasons: [SeasonMetadata]) -> SeriesMetadata {
        var credits: [PersonCredit] = []
        for c in (d.credits?.cast ?? []).prefix(20) {
            credits.append(PersonCredit(name: c.name, role: .cast, character: c.character?.nilIfBlank,
                                        order: c.order ?? credits.count, tmdbID: c.id,
                                        profileURL: imageURL(c.profile_path, size: profileSize)))
        }
        for c in d.created_by ?? [] {
            credits.append(PersonCredit(name: c.name, role: .creator, order: credits.count, tmdbID: c.id,
                                        profileURL: imageURL(c.profile_path, size: profileSize)))
        }
        let poster = pickImage(d.images?.posters, fallback: d.poster_path)
        let backdrop = d.backdrop_path ?? d.images?.backdrops?.first?.file_path
        return SeriesMetadata(
            title: d.name?.nilIfBlank, originalTitle: d.original_name?.nilIfBlank,
            year: d.first_air_date?.leadingYear, firstAirDate: d.first_air_date?.nilIfBlank,
            overview: d.overview?.nilIfBlank, rating: d.vote_average.flatMap { $0 > 0 ? $0 : nil },
            status: d.status, genres: d.genres?.map(\.name) ?? [], credits: credits,
            posterURL: imageURL(poster, size: posterSize), backdropURL: imageURL(backdrop, size: backdropSize),
            tmdbID: d.id, imdbID: d.external_ids?.imdb_id?.nilIfBlank, seasons: seasons, sources: [id])
    }

    // MARK: Matching

    /// Exact (normalized) title + year first, then title only, then year
    /// only, then the first (most popular) result.
    static func bestMatch<T>(_ results: [T], title: String, year: Int?, titles: (T) -> [String?],
                             year resultYear: (T) -> Int?) -> T? {
        let key = TitleNormalizer.matchKey(title: title, year: nil)
        func titleMatches(_ r: T) -> Bool {
            titles(r).compactMap { $0 }.contains { TitleNormalizer.matchKey(title: $0, year: nil) == key }
        }
        if let year, let r = results.first(where: { titleMatches($0) && resultYear($0) == year }) { return r }
        if let year, let r = results.first(where: { titleMatches($0) && abs((resultYear($0) ?? 0) - year) <= 1 }) { return r }
        if year == nil, let r = results.first(where: titleMatches) { return r }
        if let year, let r = results.first(where: { resultYear($0) == year }) { return r }
        return results.first
    }
}

/// TMDB response models (only the fields FreeFuse uses).
public enum TMDB {
    public struct Page<T: Decodable & Sendable>: Decodable, Sendable {
        public var page: Int?
        public var results: [T]
        public var total_results: Int?
    }

    public struct MovieResult: Decodable, Sendable {
        public var id: Int
        public var title: String?
        public var original_title: String?
        public var release_date: String?
        public var overview: String?
        public var poster_path: String?
        public var backdrop_path: String?
        public var vote_average: Double?
        public var popularity: Double?
    }

    public struct TVResult: Decodable, Sendable {
        public var id: Int
        public var name: String?
        public var original_name: String?
        public var first_air_date: String?
        public var overview: String?
        public var poster_path: String?
        public var backdrop_path: String?
        public var vote_average: Double?
    }

    public struct NamedID: Decodable, Sendable {
        public var id: Int
        public var name: String
    }

    public struct CollectionRef: Decodable, Sendable {
        public var id: Int
        public var name: String
        public var poster_path: String?
        public var backdrop_path: String?
    }

    public struct Cast: Decodable, Sendable {
        public var id: Int?
        public var name: String
        public var character: String?
        public var order: Int?
        public var profile_path: String?
    }

    public struct Crew: Decodable, Sendable {
        public var id: Int?
        public var name: String
        public var job: String?
        public var department: String?
        public var profile_path: String?
    }

    public struct Credits: Decodable, Sendable {
        public var cast: [Cast]?
        public var crew: [Crew]?
    }

    public struct Image: Decodable, Sendable {
        public var file_path: String
        public var iso_639_1: String?
        public var vote_average: Double?
    }

    public struct Images: Decodable, Sendable {
        public var posters: [Image]?
        public var backdrops: [Image]?
    }

    public struct MovieDetails: Decodable, Sendable {
        public var id: Int
        public var imdb_id: String?
        public var title: String?
        public var original_title: String?
        public var overview: String?
        public var tagline: String?
        public var release_date: String?
        public var runtime: Int?
        public var vote_average: Double?
        public var genres: [NamedID]?
        public var poster_path: String?
        public var backdrop_path: String?
        public var belongs_to_collection: CollectionRef?
        public var credits: Credits?
        public var images: Images?
    }

    public struct ExternalIDs: Decodable, Sendable {
        public var imdb_id: String?
        public var tvdb_id: Int?
    }

    public struct Creator: Decodable, Sendable {
        public var id: Int?
        public var name: String
        public var profile_path: String?
    }

    public struct SeasonSummary: Decodable, Sendable {
        public var season_number: Int
        public var episode_count: Int?
        public var name: String?
    }

    public struct TVDetails: Decodable, Sendable {
        public var id: Int
        public var name: String?
        public var original_name: String?
        public var overview: String?
        public var first_air_date: String?
        public var status: String?
        public var vote_average: Double?
        public var genres: [NamedID]?
        public var poster_path: String?
        public var backdrop_path: String?
        public var created_by: [Creator]?
        public var seasons: [SeasonSummary]?
        public var credits: Credits?
        public var images: Images?
        public var external_ids: ExternalIDs?
    }

    public struct EpisodeDetails: Decodable, Sendable {
        public var id: Int?
        public var episode_number: Int
        public var season_number: Int?
        public var name: String?
        public var overview: String?
        public var air_date: String?
        public var still_path: String?
        public var runtime: Int?
        public var vote_average: Double?
    }

    public struct SeasonDetails: Decodable, Sendable {
        public var id: Int?
        public var season_number: Int
        public var name: String?
        public var overview: String?
        public var air_date: String?
        public var poster_path: String?
        public var episodes: [EpisodeDetails]?
    }

    public struct FindResult: Decodable, Sendable {
        public var movie_results: [MovieResult]?
        public var tv_results: [TVResult]?
    }
}
