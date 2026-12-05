import Foundation

// Infuse PrePlay "presentation" data that the scan pipeline does not need:
// title logos, online trailers, landscape backdrops for TVmaze shows, person bios and
// third-party ratings (Douban / IMDb / Rotten Tomatoes / Metacritic). Everything here is
// fetched lazily when a detail page is opened and cached by the caller.

public struct PresentationExtras: Sendable, Equatable {
    public var logoURL: URL?
    public var trailerURL: URL?
    public var backdropURL: URL?
    public init(logoURL: URL? = nil, trailerURL: URL? = nil, backdropURL: URL? = nil) {
        self.logoURL = logoURL; self.trailerURL = trailerURL; self.backdropURL = backdropURL
    }
}

public struct PersonInfo: Sendable, Equatable {
    public var biography: String?
    public var birthday: String?
    public var deathday: String?
    public var birthplace: String?
    public var profileURL: URL?
    public var works: [PersonWork]
}

public struct PresentationProvider: Sendable {
    let http: any HTTPClient
    public var tmdb: TMDBProvider?
    var tvmazeBase = URL(string: "https://api.tvmaze.com")!
    var wikipediaHost = "wikipedia.org"
    var textDetector: @Sendable (Data) -> Bool = BackdropTextDetector.hasText

    public init(tmdb: TMDBProvider?, http: any HTTPClient = URLSessionHTTPClient()) {
        self.tmdb = tmdb; self.http = http
    }

    // MARK: Logo / trailer / backdrop

    public func extras(tmdbMovieID: Int? = nil, tmdbSeriesID: Int? = nil, tvmazeID: Int? = nil) async -> PresentationExtras {
        var out = PresentationExtras()
        if let tmdb, let (path, id) = tmdbMovieID.map({ ("movie", $0) }) ?? tmdbSeriesID.map({ ("tv", $0) }) {
            let art = tmdb.artworkLanguage
            let langs = art.map { $0 == "en" ? "en,null" : "\($0),en,null" } ?? "null,en"
            if let images = try? await http.getJSON(TMDB.ImageSet.self, tmdb.request("\(path)/\(id)/images", ["include_image_language": langs])) {
                out.logoURL = Self.pickLogo(images.logos ?? [], language: art).flatMap { tmdb.imageURL($0.file_path, size: "original") }
                out.backdropURL = Self.pickBackdrop(images.backdrops ?? []).flatMap { tmdb.imageURL($0.file_path, size: "original") }
            }
            for lang in Array(NSOrderedSet(array: [tmdb.language, "en-US"])) as! [String] where out.trailerURL == nil {
                if let v = try? await http.getJSON(TMDB.Videos.self, tmdb.request("\(path)/\(id)/videos", ["language": lang])) {
                    out.trailerURL = Self.pickTrailer(v.results)
                }
            }
        }
        if out.backdropURL == nil, let tvmazeID {
            out.backdropURL = try? await tvmazeBackground(showID: tvmazeID)
        }
        return out
    }

    func tvmazeBackground(showID: Int) async throws -> URL? {
        var req = URLRequest(url: tvmazeBase.appendingPathComponent("shows/\(showID)/images"))
        req.setValue("FreeFuse-MediaLibrary/1.0", forHTTPHeaderField: "User-Agent")
        let candidates = Self.rankTVmazeBackgrounds(try await http.getJSON([TVmaze.ShowImage].self, req))
        for url in candidates.prefix(4) {
            var imgReq = URLRequest(url: url)
            imgReq.setValue("FreeFuse-MediaLibrary/1.0", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await http.data(for: imgReq),
               (200..<300).contains(resp.statusCode),
               !textDetector(data) {
                return url
            }
        }
        return candidates.first
    }

    /// Ranks landscape background candidates: ~16:9 first, HD (width >= 1280) first, `main` first, then widest.
    public static func rankTVmazeBackgrounds(_ images: [TVmaze.ShowImage]) -> [URL] {
        let rankKey: (TVmaze.ShowImage) -> (Int, Int, Int, Int) = { img in
            let w = img.resolutions.original?.width ?? 0
            let h = img.resolutions.original?.height ?? 0
            let aspectOK = (w > 0 && h > 0) ? abs(Double(w) / Double(h) - 16.0 / 9.0) <= 0.15 : false
            let hdOK = w >= 1280
            let isMain = img.main ?? false
            return (aspectOK ? 0 : 1, hdOK ? 0 : 1, isMain ? 0 : 1, -w)
        }
        return images
            .filter { $0.type == "background" && $0.resolutions.original?.url != nil }
            .sorted { rankKey($0) < rankKey($1) }
            .compactMap { ($0.resolutions.original?.url).flatMap(URL.init(string:)) }
    }

    /// Best ranked TVmaze background URL.
    public static func pickTVmazeBackground(_ images: [TVmaze.ShowImage]) -> URL? {
        rankTVmazeBackgrounds(images).first
    }

    static func pickLogo(_ logos: [TMDB.Image], language: String? = "zh") -> TMDB.Image? {
        let rank: (String?) -> Int = { $0 == language ? 0 : $0 == "en" ? 1 : $0 == nil ? 2 : 3 }
        return logos.filter { !$0.file_path.lowercased().hasSuffix(".svg") }
            .sorted { (rank($0.iso_639_1), -($0.vote_average ?? 0)) < (rank($1.iso_639_1), -($1.vote_average ?? 0)) }.first
    }

    /// Textless backdrops (iso_639_1 == nil) look like Infuse's hero; fall back to any.
    static func pickBackdrop(_ images: [TMDB.Image]) -> TMDB.Image? {
        images.sorted { (($0.iso_639_1 == nil) ? 0 : 1, -($0.vote_average ?? 0)) < (($1.iso_639_1 == nil) ? 0 : 1, -($1.vote_average ?? 0)) }.first
    }

    static func pickTrailer(_ videos: [TMDB.Video]) -> URL? {
        let yt = videos.filter { $0.site == "YouTube" && ($0.type == "Trailer" || $0.type == "Teaser") }
        let best = yt.sorted { (($0.type == "Trailer") ? 0 : 1, ($0.official ?? false) ? 0 : 1) < (($1.type == "Trailer") ? 0 : 1, ($1.official ?? false) ? 0 : 1) }.first
        return best.flatMap { URL(string: "https://www.youtube.com/watch?v=\($0.key)") }
    }

    // MARK: People

    public func person(tmdbID: Int?, tvmazeID: Int?, name: String) async -> PersonInfo? {
        if let tmdb, let tmdbID, let p = try? await tmdbPerson(tmdb, id: tmdbID) { return p }
        var info: PersonInfo?
        if let tvmazeID { info = try? await tvmazePerson(id: tvmazeID) }
        var result = info ?? PersonInfo(biography: nil, birthday: nil, deathday: nil, birthplace: nil, profileURL: nil, works: [])
        if result.biography == nil { result.biography = await wikipediaSummary(name) }
        return result.biography == nil && info == nil ? nil : result
    }

    func tmdbPerson(_ tmdb: TMDBProvider, id: Int) async throws -> PersonInfo {
        var p = try await http.getJSON(TMDB.PersonDetails.self, tmdb.request("person/\(id)", ["language": tmdb.language, "append_to_response": "combined_credits"]))
        if p.biography?.nilIfBlank == nil, !tmdb.language.hasPrefix("en"),
           let en = try? await http.getJSON(TMDB.PersonDetails.self, tmdb.request("person/\(id)", ["language": "en-US"])) {
            p.biography = en.biography
        }
        let works = (p.combined_credits?.cast ?? [])
            .sorted { ($0.vote_count ?? 0) > ($1.vote_count ?? 0) }
            .prefix(24)
            .map { c in
                PersonWork(title: c.title ?? c.name ?? "", year: (c.release_date ?? c.first_air_date)?.leadingYear,
                           character: c.character?.nilIfBlank, posterURL: tmdb.imageURL(c.poster_path, size: "w185")?.absoluteString,
                           isSeries: c.media_type == "tv")
            }
        return PersonInfo(biography: p.biography?.nilIfBlank, birthday: p.birthday?.nilIfBlank, deathday: p.deathday?.nilIfBlank,
                          birthplace: p.place_of_birth?.nilIfBlank, profileURL: tmdb.imageURL(p.profile_path, size: "h632"),
                          works: Array(works))
    }

    func tvmazePerson(id: Int) async throws -> PersonInfo {
        var req = URLRequest(url: tvmazeBase.appendingPathComponent("people/\(id)"))
        req.setValue("FreeFuse-MediaLibrary/1.0", forHTTPHeaderField: "User-Agent")
        let p = try await http.getJSON(TVmaze.PersonDetails.self, req)
        var comps = URLComponents(url: tvmazeBase.appendingPathComponent("people/\(id)/castcredits"), resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "embed", value: "show")]
        var creditsReq = URLRequest(url: comps.url!)
        creditsReq.setValue("FreeFuse-MediaLibrary/1.0", forHTTPHeaderField: "User-Agent")
        let credits = (try? await http.getJSON([TVmaze.CastCredit].self, creditsReq)) ?? []
        var seen = Set<Int>()
        let works = credits.compactMap { c -> PersonWork? in
            guard let show = c.embedded?.show, seen.insert(show.id).inserted else { return nil }
            return PersonWork(title: show.name, year: show.premiered?.leadingYear, character: c.links?.character?.name,
                              posterURL: show.image?.medium, isSeries: true)
        }
        return PersonInfo(biography: nil, birthday: p.birthday, deathday: p.deathday, birthplace: p.country?.name,
                          profileURL: (p.image?.original ?? p.image?.medium).flatMap(URL.init(string:)), works: works)
    }

    /// Chinese Wikipedia summary (via the English article's zh langlink), else the English one.
    func wikipediaSummary(_ name: String) async -> String? {
        guard let enc = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
        var zhTitle: String?
        if let url = URL(string: "https://en.\(wikipediaHost)/w/api.php?action=query&titles=\(enc)&prop=langlinks&lllang=zh&redirects=1&format=json"),
           let ll = try? await http.getJSON(Wikipedia.LangLinks.self, wikiRequest(url)) {
            zhTitle = ll.query?.pages?.values.first?.langlinks?.first?.title
        }
        if let zh = zhTitle, let s = await wikiSummary(lang: "zh", title: zh) { return s }
        return await wikiSummary(lang: "en", title: name)
    }

    private func wikiSummary(lang: String, title: String) async -> String? {
        let path = title.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? title
        guard let url = URL(string: "https://\(lang).\(wikipediaHost)/api/rest_v1/page/summary/\(path)"),
              let s = try? await http.getJSON(Wikipedia.Summary.self, wikiRequest(url)),
              s.type != "disambiguation", let text = s.extract?.nilIfBlank else { return nil }
        // Only accept articles about people in film/TV, never a random namesake.
        let hay = (s.description ?? "") + text.prefix(300)
        let words = ["actor", "actress", "director", "演员", "演員", "导演", "導演", "comedian", "presenter", "singer", "歌手", "主持"]
        return words.contains { hay.localizedCaseInsensitiveContains($0) } ? text : nil
    }

    private func wikiRequest(_ url: URL) -> URLRequest {
        var r = URLRequest(url: url)
        r.setValue("FreeFuse/1.0 (media library)", forHTTPHeaderField: "User-Agent")
        r.setValue("zh-CN,zh-Hans;q=0.9,en;q=0.5", forHTTPHeaderField: "Accept-Language")
        r.timeoutInterval = 15
        return r
    }
}

// MARK: - Ratings

public enum RatingSource {
    public static let douban = "douban", imdb = "imdb", rottenTomatoes = "rottentomatoes", metacritic = "metacritic"
}

/// OMDb (https://www.omdbapi.com): IMDb rating, Rotten Tomatoes and Metacritic. Needs a free key.
public struct OMDbProvider: Sendable {
    let http: any HTTPClient
    let apiKey: String
    public init(apiKey: String, http: any HTTPClient = URLSessionHTTPClient()) { self.apiKey = apiKey; self.http = http }

    public func ratings(imdbID: String, subject: String) async throws -> [ExternalRating] {
        var c = URLComponents(string: "https://www.omdbapi.com/")!
        c.queryItems = [URLQueryItem(name: "i", value: imdbID), URLQueryItem(name: "apikey", value: apiKey)]
        let r = try await http.getJSON(OMDbResponse.self, URLRequest(url: c.url!))
        return Self.map(r, imdbID: imdbID, subject: subject)
    }

    public static func map(_ r: OMDbResponse, imdbID: String, subject: String) -> [ExternalRating] {
        guard r.Response != "False" else { return [] }
        var out: [ExternalRating] = []
        if let v = r.imdbRating.flatMap(Double.init) {
            out.append(ExternalRating(subject: subject, source: RatingSource.imdb, value: v, display: String(format: "%.1f", v),
                                      votes: r.imdbVotes.flatMap { Int($0.replacingOccurrences(of: ",", with: "")) },
                                      url: "https://www.imdb.com/title/\(imdbID)/"))
        }
        for item in r.Ratings ?? [] {
            if item.Source == "Rotten Tomatoes", let p = Double(item.Value.replacingOccurrences(of: "%", with: "")) {
                out.append(ExternalRating(subject: subject, source: RatingSource.rottenTomatoes, value: p, display: "\(Int(p))%"))
            } else if item.Source == "Metacritic", let p = item.Value.split(separator: "/").first.flatMap({ Double($0) }) {
                out.append(ExternalRating(subject: subject, source: RatingSource.metacritic, value: p, display: "\(Int(p))"))
            }
        }
        return out
    }

    public struct OMDbResponse: Decodable, Sendable {
        public struct Rating: Decodable, Sendable { public var Source: String; public var Value: String }
        public var Response: String?
        public var imdbRating: String?
        public var imdbVotes: String?
        public var Ratings: [Rating]?
    }
}

/// Douban via its public web JSON endpoints (no official API): `subject_suggest` to find the
/// subject, `subject_abstract` for the score. Strictly rate-limited; a 403/418 pauses it for an hour.
public struct DoubanProvider: Sendable {
    let http: any HTTPClient
    let gate: DoubanGate
    public init(http: any HTTPClient = URLSessionHTTPClient(), gate: DoubanGate = .shared) { self.http = http; self.gate = gate }

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    /// - Parameters:
    ///   - titles: candidate search strings (localized title, original title).
    ///   - season: for series, the season whose page should be rated (Douban rates seasons separately).
    public func rating(titles: [String], year: Int?, isSeries: Bool, season: Int?, subject: String) async throws -> ExternalRating? {
        for title in titles where !title.isEmpty {
            let hits = try await suggest(title)
            guard let first = Self.match(hits, year: year, isSeries: isSeries) else { continue }
            var target = first
            if isSeries, let season, season > 1, let base = Self.baseTitle(first.title) {
                let seasonHits = try await suggest("\(base) \(Self.seasonName(season))")
                if let s = seasonHits.first(where: { Self.baseTitle($0.title) == base && $0.title.contains(Self.seasonName(season)) }) { target = s }
            }
            guard let abs = try await abstract(id: target.id), let v = Double(abs.rate ?? "") , v > 0 else { return nil }
            return ExternalRating(subject: subject, source: RatingSource.douban, value: v, display: String(format: "%.1f", v),
                                  url: "https://movie.douban.com/subject/\(target.id)/")
        }
        return nil
    }

    /// A hit is only accepted when the year agrees (±1); a wrong score is worse than none.
    public static func match(_ hits: [Suggest], year: Int?, isSeries: Bool) -> Suggest? {
        let typed = hits.filter { $0.type == "movie" && ((($0.episode ?? "").isEmpty) != isSeries) }
        guard let year else { return typed.first }
        if isSeries {
            // Season 1 carries the series premiere year.
            return typed.first { h in Int(h.year ?? "").map { abs($0 - year) <= 1 } ?? false }
        }
        return typed.first { h in Int(h.year ?? "").map { abs($0 - year) <= 1 } ?? false }
    }

    /// "权力的游戏 第一季" → "权力的游戏"
    public static func baseTitle(_ t: String) -> String? {
        let parts = t.split(separator: " ")
        guard let first = parts.first else { return nil }
        return String(first)
    }

    public static func seasonName(_ n: Int) -> String {
        let digits = ["零", "一", "二", "三", "四", "五", "六", "七", "八", "九"]
        func cn(_ n: Int) -> String {
            if n < 10 { return digits[n] }
            if n < 20 { return "十" + (n % 10 == 0 ? "" : digits[n % 10]) }
            return digits[n / 10] + "十" + (n % 10 == 0 ? "" : digits[n % 10])
        }
        return "第\(cn(n))季"
    }

    func suggest(_ q: String) async throws -> [Suggest] {
        var c = URLComponents(string: "https://movie.douban.com/j/subject_suggest")!
        c.queryItems = [URLQueryItem(name: "q", value: q)]
        return try await get([Suggest].self, c.url!)
    }

    func abstract(id: String) async throws -> Abstract.Subject? {
        var c = URLComponents(string: "https://movie.douban.com/j/subject_abstract")!
        c.queryItems = [URLQueryItem(name: "subject_id", value: id)]
        return try await get(Abstract.self, c.url!).subject
    }

    private func get<T: Decodable>(_ t: T.Type, _ url: URL) async throws -> T {
        try await gate.waitTurn()
        var r = URLRequest(url: url)
        r.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        r.timeoutInterval = 15
        let (data, resp) = try await http.data(for: r)
        if [403, 418, 429].contains(resp.statusCode) { await gate.block(); throw MetadataError.http(status: resp.statusCode, url: url.absoluteString) }
        guard (200..<300).contains(resp.statusCode) else { throw MetadataError.http(status: resp.statusCode, url: url.absoluteString) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public struct Suggest: Decodable, Sendable, Equatable {
        public var id: String
        public var title: String
        public var sub_title: String?
        public var year: String?
        public var type: String?
        public var episode: String?
    }
    public struct Abstract: Decodable, Sendable {
        public struct Subject: Decodable, Sendable { public var rate: String?; public var title: String? }
        public var subject: Subject?
    }
}

/// ≥1.2 s between Douban requests; one hour off after an anti-bot response.
public actor DoubanGate {
    public static let shared = DoubanGate()
    private var last = Date.distantPast
    private var blockedUntil = Date.distantPast
    public func waitTurn() async throws {
        if Date() < blockedUntil { throw MetadataError.http(status: 429, url: "douban") }
        let wait = last.addingTimeInterval(1.2).timeIntervalSinceNow
        last = max(Date(), last.addingTimeInterval(1.2))
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
    }
    public func block() { blockedUntil = Date().addingTimeInterval(3600) }
}

// MARK: - Response models

extension TMDB {
    public struct ImageSet: Decodable, Sendable {
        public var logos: [Image]?
        public var backdrops: [Image]?
    }
    public struct Video: Decodable, Sendable {
        public var key: String
        public var site: String?
        public var type: String?
        public var official: Bool?
    }
    public struct Videos: Decodable, Sendable { public var results: [Video] }
    public struct PersonCredit: Decodable, Sendable {
        public var title: String?
        public var name: String?
        public var release_date: String?
        public var first_air_date: String?
        public var character: String?
        public var poster_path: String?
        public var media_type: String?
        public var vote_count: Int?
    }
    public struct CombinedCredits: Decodable, Sendable { public var cast: [PersonCredit]? }
    public struct PersonDetails: Decodable, Sendable {
        public var biography: String?
        public var birthday: String?
        public var deathday: String?
        public var place_of_birth: String?
        public var profile_path: String?
        public var combined_credits: CombinedCredits?
    }
}

extension TVmaze {
    public struct ShowImage: Decodable, Sendable {
        public struct Resolution: Decodable, Sendable { public var url: String; public var width: Int?; public var height: Int? }
        public struct Resolutions: Decodable, Sendable { public var original: Resolution?; public var medium: Resolution? }
        public var type: String?
        public var main: Bool?
        public var resolutions: Resolutions
    }
    public struct PersonDetails: Decodable, Sendable {
        public struct Country: Decodable, Sendable { public var name: String? }
        public var id: Int
        public var name: String
        public var birthday: String?
        public var deathday: String?
        public var country: Country?
        public var image: Image?
    }
    public struct CastCredit: Decodable, Sendable {
        public struct Link: Decodable, Sendable { public var name: String? }
        public struct Links: Decodable, Sendable { public var character: Link? }
        public struct Embedded: Decodable, Sendable { public var show: Show? }
        public var links: Links?
        public var embedded: Embedded?
        enum CodingKeys: String, CodingKey { case links = "_links", embedded = "_embedded" }
    }
}

enum Wikipedia {
    struct LangLinks: Decodable {
        struct Page: Decodable { struct Link: Decodable { var title: String; enum CodingKeys: String, CodingKey { case title = "*" } }; var langlinks: [Link]? }
        struct Query: Decodable { var pages: [String: Page]? }
        var query: Query?
    }
    struct Summary: Decodable { var type: String?; var extract: String?; var description: String? }
}
