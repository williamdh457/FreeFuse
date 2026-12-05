import Foundation
import MediaLibrary

// Lazy PrePlay enrichment: logo / trailer / landscape backdrop, person bios and third-party ratings.
// Triggered by the App when a detail page opens; results are persisted so later visits are offline.

extension BackendSecrets {
    private static let omdbKey = UUID(uuidString: "6F1C0D2E-3B57-4E0B-9C11-2B5C3A1F0E10")!
    public func omdbAPIKey() -> String? { (try? keychainString(Self.omdbKey))?.nilIfEmpty }
    public func setOMDbAPIKey(_ value: String?) throws { try setKeychainString(value, Self.omdbKey) }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

/// Process-wide memo so a page opened twice in one session does not hit the network twice.
actor PresentationMemo {
    static let shared = PresentationMemo()
    private var attempted: [String: Date] = [:]
    func shouldTry(_ key: String, every interval: TimeInterval) -> Bool {
        if let t = attempted[key], Date().timeIntervalSince(t) < interval { return false }
        attempted[key] = Date(); return true
    }
}

public struct RatingQuery: Sendable, Hashable {
    public var imdbID: String?
    public var titles: [String]
    public var year: Int?
    public var isSeries: Bool
    public var season: Int?
    public var subject: String
    public init(imdbID: String?, titles: [String], year: Int?, isSeries: Bool, season: Int? = nil, subject: String) {
        self.imdbID = imdbID; self.titles = titles; self.year = year; self.isSeries = isSeries; self.season = season; self.subject = subject
    }
}

/// Persists which TVmaze items have already been checked for textless/TMDB backdrop upgrades.
private enum TVmazeBackdropChecks {
    private static let lock = NSLock()
    private static let defaultsKey = "FreeFuseBackend.tvmazeBackdropChecked"

    static func contains(_ key: String) -> Bool {
        lock.withLock {
            Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? []).contains(key)
        }
    }

    static func insert(_ key: String) {
        lock.withLock {
            var set = Set(UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [])
            if set.insert(key).inserted {
                UserDefaults.standard.set(Array(set), forKey: defaultsKey)
            }
        }
    }
}

extension FreeFuseBackend {
    nonisolated var presentation: PresentationProvider {
        let settings = metadataSettings
        let tmdb = settings.onlineMetadata ? (try? BackendSecrets().tmdbCredential()).flatMap { $0 }
            .map { TMDBProvider(credential: $0, language: settings.language, imageLanguage: settings.artworkLanguage) } : nil
        return PresentationProvider(tmdb: tmdb)
    }

    /// Fetches missing logo / trailer / backdrop for a movie or series, and upgrades legacy TVmaze backdrops once.
    @discardableResult
    public func enrichPresentation(_ ref: MediaItemRef) async -> Bool {
        guard metadataSettings.onlineMetadata else { return false }
        let p = presentation
        let hasTMDB = p.tmdb != nil
        var extras = PresentationExtras()
        var needsUpgrade = false
        var checkKey: String?
        switch ref {
        case .movie(let id):
            guard let m = try? await store.movieDetail(id: id)?.movie else { return false }
            let noBackdrop = m.backdropURL == nil && m.backdropPath == nil
            let key = "movie-\(id)-\(hasTMDB ? "tmdb" : "tvmaze")-v1"
            let upgrade = hasTMDB && m.backdropPath == nil
                && (m.backdropURL ?? "").contains("static.tvmaze.com")
                && !TVmazeBackdropChecks.contains(key)
            guard m.logoURL == nil || m.trailerURL == nil || noBackdrop || upgrade,
                  await PresentationMemo.shared.shouldTry("pres-\(ref)", every: 6 * 3600) else { return false }
            needsUpgrade = upgrade
            if upgrade { checkKey = key }
            extras = await p.extras(tmdbMovieID: m.tmdbID)
        case .series(let id):
            guard let s = try? await store.seriesDetail(id: id)?.series else { return false }
            let noBackdrop = s.backdropURL == nil && s.backdropPath == nil
            let key = "series-\(id)-\(hasTMDB ? "tmdb" : "tvmaze")-v1"
            let upgrade = s.backdropPath == nil
                && (s.backdropURL ?? "").contains("static.tvmaze.com")
                && !TVmazeBackdropChecks.contains(key)
            guard s.logoURL == nil || s.trailerURL == nil || noBackdrop || upgrade,
                  await PresentationMemo.shared.shouldTry("pres-\(ref)", every: 6 * 3600) else { return false }
            needsUpgrade = upgrade
            if upgrade { checkKey = key }
            extras = await p.extras(tmdbSeriesID: s.tmdbID, tvmazeID: s.tvmazeID)
        case .episode: return false
        }
        if let checkKey { TVmazeBackdropChecks.insert(checkKey) }
        guard extras != PresentationExtras() else { return false }
        return (try? await store.updatePresentation(
            ref,
            logoURL: extras.logoURL?.absoluteString,
            trailerURL: extras.trailerURL?.absoluteString,
            backdropURL: extras.backdropURL?.absoluteString,
            replaceTVmazeBackdrop: needsUpgrade
        )) ?? false
    }

    /// Person sheet data; refreshes the bio online at most every 30 days.
    public func personDetail(id: Int64) async -> PersonDetail? {
        guard var detail = try? await store.personDetail(id: id) else { return nil }
        let stale = detail.person.detailFetchedAt.map { Date().timeIntervalSince($0) > 30 * 86400 } ?? true
        if stale, metadataSettings.onlineMetadata, await PresentationMemo.shared.shouldTry("person-\(id)", every: 3600),
           let info = await presentation.person(tmdbID: detail.person.tmdbID, tvmazeID: detail.person.tvmazeID, name: detail.person.name) {
            try? await store.updatePersonDetail(id: id, biography: info.biography, birthday: info.birthday, deathday: info.deathday,
                                                birthplace: info.birthplace, profileURL: info.profileURL?.absoluteString, works: info.works)
            detail = (try? await store.personDetail(id: id)) ?? detail
        }
        return detail
    }

    /// Rating query for a library item (series ratings follow the requested season on Douban).
    public func ratingQuery(for ref: MediaItemRef, season: Int? = nil) async -> RatingQuery? {
        switch ref {
        case .movie(let id):
            guard let m = try? await store.movieDetail(id: id)?.movie else { return nil }
            return RatingQuery(imdbID: m.imdbID, titles: [m.title, m.originalTitle].compactMap { $0 }, year: m.year, isSeries: false,
                               subject: m.imdbID.map { "imdb:\($0)" } ?? "movie:\(id)")
        case .series(let id):
            guard let s = try? await store.seriesDetail(id: id)?.series else { return nil }
            return RatingQuery(imdbID: s.imdbID, titles: [s.title, s.originalTitle].compactMap { $0 }, year: s.year, isSeries: true,
                               season: season, subject: (s.imdbID.map { "imdb:\($0)" } ?? "series:\(id)") + (season.map { "#s\($0)" } ?? ""))
        case .episode: return nil
        }
    }

    /// Cached third-party ratings, refreshed online when older than 7 days.
    /// `sources` limits which providers are queried (nil = all); cached values of other sources are still returned
    /// and filtered by the caller.
    public func externalRatings(_ q: RatingQuery, sources: Set<String>? = nil) async -> [ExternalRating] {
        let wantsOMDb = sources.map { !$0.isDisjoint(with: [RatingSource.imdb, RatingSource.rottenTomatoes, RatingSource.metacritic]) } ?? true
        let wantsDouban = sources?.contains(RatingSource.douban) ?? true
        let cached = (try? await store.externalRatings(subject: q.subject)) ?? []
        if !wantsOMDb && !wantsDouban { return cached.filter { $0.source != "_checked" } }
        let fresh = cached.contains { Date().timeIntervalSince($0.fetchedAt) < 7 * 86400 }
        guard !fresh, metadataSettings.onlineMetadata, await PresentationMemo.shared.shouldTry("rating-\(q.subject)", every: 3600) else {
            return cached.filter { $0.source != "_checked" }
        }
        var found: [ExternalRating] = []
        var attempted: [String] = []
        if wantsOMDb, let key = BackendSecrets().omdbAPIKey(), let imdb = q.imdbID {
            if let r = try? await OMDbProvider(apiKey: key).ratings(imdbID: imdb, subject: q.subject) {
                found += r; attempted += [RatingSource.imdb, RatingSource.rottenTomatoes, RatingSource.metacritic]
            }
        }
        if wantsDouban { do {
            if let d = try await DoubanProvider().rating(titles: q.titles, year: q.year, isSeries: q.isSeries, season: q.season, subject: q.subject) {
                found.append(d)
            }
            attempted.append(RatingSource.douban)
        } catch {} }  // rate-limited / blocked: keep whatever was cached
        found.append(ExternalRating(subject: q.subject, source: "_checked", value: nil, display: nil))
        attempted.append("_checked")
        try? await store.saveExternalRatings(found, subject: q.subject, sources: attempted)
        let merged = ((try? await store.externalRatings(subject: q.subject)) ?? found)
        return merged.filter { $0.source != "_checked" }
    }
}
