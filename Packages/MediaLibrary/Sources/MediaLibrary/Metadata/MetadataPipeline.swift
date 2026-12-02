import Foundation

/// Last-resort provider: whatever the file name said.
public struct FilenameMetadataProvider: MetadataProvider {
    public let id = "filename"

    public init() {}

    public func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? {
        MovieMetadata(title: query.title.nilIfBlank, year: query.year, tmdbID: query.tmdbID, imdbID: query.imdbID,
                      sources: [id])
    }

    public func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        SeriesMetadata(title: query.title.nilIfBlank, year: query.year, tmdbID: query.tmdbID,
                       tvmazeID: query.tvmazeID, imdbID: query.imdbID, sources: [id])
    }
}

/// Shared shape of movie/series results for precedence-aware merging.
public protocol PipelineMetadata: Sendable {
    var title: String? { get }
    var year: Int? { get }
    var lockData: Bool? { get }
    var bangumiID: Int? { get }
    var tmdbID: Int? { get }
    var imdbID: String? { get }
    var posterURL: URL? { get set }
    var backdropURL: URL? { get set }
    var isComplete: Bool { get }
    mutating func merge(_ other: Self)
}
extension MovieMetadata: PipelineMetadata {}
extension SeriesMetadata: PipelineMetadata {}

/// Runs providers in order, merging their results.
///
/// Standard order: NFO → TMDB (only with a key) → TVmaze (series only) →
/// file name. Each provider fills the fields that are still empty; IDs found
/// by earlier providers (e.g. a `<uniqueid type="tmdb">` in an NFO) are
/// passed on to later ones. Remaining providers are skipped once the result
/// is complete (title, overview, poster — and episode titles for series).
/// Provider errors (offline, HTTP 401 …) are collected, never fatal.
public struct MetadataPipeline: Sendable {
    public var providers: [any MetadataProvider]
    /// NFO text wins over online text (Infuse "Prefer Local Metadata"). Default keeps the historical behaviour.
    public var preferLocalMetadata = true
    /// Poster/fanart next to the file win over online artwork (Infuse "Prefer Local Artwork").
    public var preferLocalArtwork = true

    public init(providers: [any MetadataProvider], preferLocalMetadata: Bool = true, preferLocalArtwork: Bool = true) {
        self.providers = providers; self.preferLocalMetadata = preferLocalMetadata; self.preferLocalArtwork = preferLocalArtwork
    }

    /// NFO → TMDB (when `tmdb` is given) → TVmaze → file name.
    public static func standard(tmdb: TMDBCredential? = nil, language: String = "zh-CN", imageLanguage: String? = nil,
                                http: any HTTPClient = URLSessionHTTPClient(), localizer: (any MetadataLocalizer)? = nil,
                                bangumiBaseURL: URL = BangumiProvider.defaultBaseURL) -> MetadataPipeline {
        var providers: [any MetadataProvider] = [NFOProvider(localizer: localizer)]
        if let tmdb { providers.append(TMDBProvider(credential: tmdb, language: language, imageLanguage: imageLanguage, http: http)) }
        providers.append(BangumiProvider(baseURL: bangumiBaseURL, http: http))
        providers.append(TVmazeProvider(http: http))
        providers.append(FilenameMetadataProvider())
        return MetadataPipeline(providers: providers)
    }

    /// Only local sources (NFO + file name). Never touches the network.
    public static var offline: MetadataPipeline {
        MetadataPipeline(providers: [NFOProvider(), FilenameMetadataProvider()])
    }

    public struct Outcome<T: Sendable>: Sendable {
        public var metadata: T
        public var errors: [String]
        public var wasCancelled: Bool = false
    }

    public func movieMetadata(for query: MetadataQuery) async -> Outcome<MovieMetadata> {
        await run(query, MovieMetadata()) { provider, query in try await provider.movieMetadata(for: query) }
    }

    public func seriesMetadata(for query: MetadataQuery) async -> Outcome<SeriesMetadata> {
        await run(query, SeriesMetadata()) { provider, query in try await provider.seriesMetadata(for: query) }
    }

    /// Local (NFO) results are collected separately from online ones so the user's precedence choice decides
    /// conflicts; NFO still runs first because its IDs make the online match exact.
    private func run<T: PipelineMetadata>(_ query: MetadataQuery, _ empty: T,
                                          fetch: (any MetadataProvider, MetadataQuery) async throws -> T?) async -> Outcome<T> {
        var query = query
        var local = empty, online = empty, fallback = empty
        var errors: [String] = []
        var wasCancelled = false
        let localWinsEverything = preferLocalMetadata && preferLocalArtwork
        for provider in providers {
            if Task.isCancelled { wasCancelled = true; break }
            if local.lockData == true, provider.id != "filename" { continue }
            let combined = Self.combine(local, online, fallback, metadata: preferLocalMetadata, artwork: preferLocalArtwork)
            if combined.isComplete, localWinsEverything || online.title != nil { break }
            if provider.id == "filename", combined.title != nil { continue }
            do {
                guard let md = try await fetch(provider, query) else { continue }
                if provider.id == "nfo" { local.merge(md) }
                else if provider.id == "filename" { fallback.merge(md) }
                else { online.merge(md) }
                let now = Self.combine(local, online, fallback, metadata: preferLocalMetadata, artwork: preferLocalArtwork)
                query.tmdbID = query.tmdbID ?? now.tmdbID
                query.imdbID = query.imdbID ?? now.imdbID
                query.bangumiID = query.bangumiID ?? now.bangumiID
                if let series = now as? SeriesMetadata { query.tvmazeID = query.tvmazeID ?? series.tvmazeID }
                if query.year == nil, T.self == MovieMetadata.self { query.year = now.year }
            } catch is CancellationError {
                wasCancelled = true
                break
            } catch let urlError as URLError where urlError.code == .cancelled {
                wasCancelled = true
                break
            } catch {
                if Task.isCancelled {
                    wasCancelled = true
                    break
                }
                errors.append("\(provider.id): \(error)")
            }
        }
        return Outcome(metadata: Self.combine(local, online, fallback, metadata: preferLocalMetadata, artwork: preferLocalArtwork),
                       errors: errors, wasCancelled: wasCancelled || Task.isCancelled)
    }

    static func combine<T: PipelineMetadata>(_ local: T, _ online: T, _ fallback: T, metadata localFirst: Bool, artwork localArt: Bool) -> T {
        let localFirst = localFirst || local.lockData == true
        let localArt = localArt || local.lockData == true
        var result = localFirst ? local : online
        result.merge(localFirst ? online : local)
        result.merge(fallback)
        let (art, other) = localArt ? (local, online) : (online, local)
        result.posterURL = art.posterURL ?? other.posterURL ?? fallback.posterURL
        result.backdropURL = art.backdropURL ?? other.backdropURL ?? fallback.backdropURL
        return result
    }

    /// Candidates for manual re-matching, from every provider that can search.
    public func search(_ text: String, kind: MetadataKind, year: Int? = nil) async -> Outcome<[MetadataCandidate]> {
        var all: [MetadataCandidate] = []
        var errors: [String] = []
        var wasCancelled = false
        for provider in providers {
            if Task.isCancelled { wasCancelled = true; break }
            do {
                all += try await provider.search(text, kind: kind, year: year)
            } catch is CancellationError {
                wasCancelled = true
                break
            } catch let urlError as URLError where urlError.code == .cancelled {
                wasCancelled = true
                break
            } catch {
                if Task.isCancelled { wasCancelled = true; break }
                errors.append("\(provider.id): \(error)")
            }
        }
        return Outcome(metadata: all, errors: errors, wasCancelled: wasCancelled || Task.isCancelled)
    }

    /// Full metadata for a chosen candidate, from its provider, with the
    /// remaining providers filling gaps (NFO artwork is ignored: the user
    /// explicitly chose a different match).
    public func movieMetadata(for candidate: MetadataCandidate) async throws -> MovieMetadata {
        guard let provider = providers.first(where: { $0.id == candidate.provider }) else {
            throw MetadataError.providerNotFound(candidate.provider)
        }
        var query = MetadataQuery(kind: .movie, title: candidate.title, year: candidate.year,
                                  tmdbID: candidate.tmdbID, imdbID: candidate.imdbID, tvmazeID: candidate.tvmazeID)
        query.providerItemID = candidate.providerID
        guard var md = try await provider.movieMetadata(for: query) else { throw MetadataError.itemNotFound }
        md.merge(MovieMetadata(title: candidate.title, year: candidate.year, overview: candidate.overview,
                               posterURL: candidate.posterURL))
        return md
    }

    public func seriesMetadata(for candidate: MetadataCandidate, seasonNumbers: [Int]) async throws -> SeriesMetadata {
        guard let provider = providers.first(where: { $0.id == candidate.provider }) else {
            throw MetadataError.providerNotFound(candidate.provider)
        }
        var query = MetadataQuery(kind: .series, title: candidate.title, year: candidate.year,
                                  tmdbID: candidate.tmdbID, imdbID: candidate.imdbID, tvmazeID: candidate.tvmazeID,
                                  seasonNumbers: seasonNumbers)
        if candidate.provider == "bangumi" { query.bangumiID = Int(candidate.providerID) }
        query.providerItemID = candidate.providerID
        guard var md = try await provider.seriesMetadata(for: query) else { throw MetadataError.itemNotFound }
        md.merge(SeriesMetadata(title: candidate.title, year: candidate.year, overview: candidate.overview,
                                posterURL: candidate.posterURL))
        return md
    }
}
