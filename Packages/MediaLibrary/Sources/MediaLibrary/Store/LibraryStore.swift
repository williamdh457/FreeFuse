import Foundation
import GRDB

/// Read / write API for the UI.
///
/// Every list exists in three flavours:
/// - `observeX(…)` → a GRDB `ValueObservation` (use with GRDBQuery /
///   `observation.values(in: store.database.reader)`),
/// - `xStream(…)` style via `stream(_:)` → an `AsyncStream` of values,
/// - `x(…) async throws` → a one-shot fetch.
public final class LibraryStore: Sendable {
    public let database: LibraryDatabase

    public init(database: LibraryDatabase) {
        self.database = database
    }

    /// Turns any observation into an `AsyncStream` that yields on every
    /// change. Errors end the stream.
    public func stream<T: Sendable>(_ observation: LibraryObservation<T>) -> AsyncStream<T> {
        let reader = database.reader
        return AsyncStream { continuation in
            let task = Task {
                do {
                    for try await value in observation.values(in: reader) {
                        continuation.yield(value)
                    }
                } catch {}
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func observe<T: Sendable>(_ fetch: @escaping @Sendable (Database) throws -> T) -> LibraryObservation<T> {
        ValueObservation.tracking(fetch)
    }

    private func read<T: Sendable>(_ fetch: @escaping @Sendable (Database) throws -> T) async throws -> T {
        try await database.reader.read(fetch)
    }

    // MARK: Home rows

    public func observeContinueWatching(limit: Int = 20) -> LibraryObservation<[ContinueWatchingItem]> {
        observe { try Queries.continueWatching($0, limit: limit) }
    }
    public func continueWatching(limit: Int = 20, scope: SourceScope = .all) async throws -> [ContinueWatchingItem] {
        try await read { try Queries.continueWatching($0, limit: limit, scope: scope) }
    }

    public func observeRecentlyAddedMovies(limit: Int = 20) -> LibraryObservation<[MovieListItem]> {
        observe { try Queries.movies($0, filter: MovieFilter(), sort: .dateAdded, ascending: false, limit: limit) }
    }
    public func recentlyAddedMovies(limit: Int = 20, scope: SourceScope = .all) async throws -> [MovieListItem] {
        try await read { try Queries.movies($0, filter: MovieFilter(scope: scope), sort: .dateAdded, ascending: false, limit: limit) }
    }

    public func observeRecentlyAddedSeries(limit: Int = 20) -> LibraryObservation<[SeriesListItem]> {
        observe { try Queries.series($0, order: .recentlyAdded, limit: limit) }
    }
    public func recentlyAddedSeries(limit: Int = 20, scope: SourceScope = .all) async throws -> [SeriesListItem] {
        try await read { try Queries.series($0, order: .recentlyAdded, scope: scope, limit: limit) }
    }

    public func observeUnwatchedMovies(limit: Int = 20) -> LibraryObservation<[MovieListItem]> {
        observe { try Queries.movies($0, filter: MovieFilter(watched: .unwatched), sort: .dateAdded, ascending: false, limit: limit) }
    }
    public func unwatchedMovies(limit: Int = 20, scope: SourceScope = .all) async throws -> [MovieListItem] {
        try await read { try Queries.movies($0, filter: MovieFilter(watched: .unwatched, scope: scope), sort: .dateAdded, ascending: false, limit: limit) }
    }

    /// Series with no watched episode yet.
    public func observeUnwatchedSeries(limit: Int = 20) -> LibraryObservation<[SeriesListItem]> {
        observe { try Queries.series($0, order: .recentlyAdded, unwatchedOnly: true, limit: limit) }
    }
    public func unwatchedSeries(limit: Int = 20, scope: SourceScope = .all) async throws -> [SeriesListItem] {
        try await read { try Queries.series($0, order: .recentlyAdded, unwatchedOnly: true, scope: scope, limit: limit) }
    }

    /// "Daily picks": a stable random selection that changes once per day (Infuse: up to 20 items,
    /// drawing from scraped unwatched items first, with an optional manual shuffle offset).
    public func observeDailyPicks(count: Int = 20, date: Date = Date(), kind: DailyPicksKind = .all,
                                  excludeWatched: Bool = true, seedOffset: Int = 0) -> LibraryObservation<[LibraryItem]> {
        observe { try Queries.dailyPicks($0, count: count, date: date, kind: kind, excludeWatched: excludeWatched, seedOffset: seedOffset) }
    }
    public func dailyPicks(count: Int = 20, date: Date = Date(), scope: SourceScope = .all,
                           kind: DailyPicksKind = .all, excludeWatched: Bool = true, seedOffset: Int = 0) async throws -> [LibraryItem] {
        try await read { try Queries.dailyPicks($0, count: count, date: date, scope: scope, kind: kind, excludeWatched: excludeWatched, seedOffset: seedOffset) }
    }

    // MARK: Movies

    public func observeMovies(filter: MovieFilter = MovieFilter(), sort: MovieSort = .title,
                              ascending: Bool = true) -> LibraryObservation<[MovieListItem]> {
        observe { try Queries.movies($0, filter: filter, sort: sort, ascending: ascending, limit: nil) }
    }
    public func movies(filter: MovieFilter = MovieFilter(), sort: MovieSort = .title,
                       ascending: Bool = true) async throws -> [MovieListItem] {
        try await read { try Queries.movies($0, filter: filter, sort: sort, ascending: ascending, limit: nil) }
    }

    /// Genres used by at least one movie (for the filter menu).
    public func movieGenres() async throws -> [String] {
        try await read {
            try String.fetchAll($0, sql: """
                SELECT DISTINCT g.name FROM genre g JOIN movie_genre mg ON mg.genreID = g.id ORDER BY g.name
                """)
        }
    }

    public func observeMovieDetail(id: Int64) -> LibraryObservation<MovieDetail?> {
        observe { try Queries.movieDetail($0, id: id) }
    }
    public func movieDetail(id: Int64, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) async throws -> MovieDetail? {
        try await read { try Queries.movieDetail($0, id: id, prefer: prefer, sourcePriority: sourcePriority) }
    }

    public func movieID(tmdbID: Int) async throws -> Int64? {
        try await read { db in
            try Movie.filter(Column("tmdbID") == tmdbID).order(Column("id")).fetchOne(db)?.id
        }
    }

    // MARK: Series

    public func observeAllSeries() -> LibraryObservation<[SeriesListItem]> {
        observe { try Queries.series($0, order: .title, limit: nil) }
    }
    public func allSeries(scope: SourceScope = .all) async throws -> [SeriesListItem] {
        try await read { try Queries.series($0, order: .title, scope: scope, limit: nil) }
    }

    public func observeSeriesDetail(id: Int64) -> LibraryObservation<SeriesDetail?> {
        observe { try Queries.seriesDetail($0, id: id) }
    }
    public func seriesDetail(id: Int64) async throws -> SeriesDetail? {
        try await read { try Queries.seriesDetail($0, id: id) }
    }

    public func seriesID(tmdbID: Int) async throws -> Int64? {
        try await read { db in
            try Series.filter(Column("tmdbID") == tmdbID).order(Column("id")).fetchOne(db)?.id
        }
    }

    public func observeSeasons(seriesID: Int64) -> LibraryObservation<[SeasonListItem]> {
        observe { try Queries.seasons($0, seriesID: seriesID) }
    }
    public func seasons(seriesID: Int64) async throws -> [SeasonListItem] {
        try await read { try Queries.seasons($0, seriesID: seriesID) }
    }

    public func observeEpisodes(seriesID: Int64, season: Int) -> LibraryObservation<[EpisodeListItem]> {
        observe { try Queries.episodes($0, seriesID: seriesID, season: season) }
    }
    public func episodes(seriesID: Int64, season: Int, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) async throws -> [EpisodeListItem] {
        try await read { try Queries.episodes($0, seriesID: seriesID, season: season, prefer: prefer, sourcePriority: sourcePriority) }
    }

    /// Playable versions of a movie or episode, best first.
    public func versions(of item: MediaItemRef, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) async throws -> [MediaVersion] {
        try await read { try Queries.versions($0, of: item, prefer: prefer, sourcePriority: sourcePriority) }
    }

    // MARK: Search

    public func search(_ text: String, limit: Int = 50, scope: SourceScope = .all) async throws -> [SearchResult] {
        try await read { try Queries.search($0, text: text, limit: limit, scope: scope) }
    }
    public func observeSearch(_ text: String, limit: Int = 50) -> LibraryObservation<[SearchResult]> {
        observe { try Queries.search($0, text: text, limit: limit) }
    }

    // MARK: Favorites / collections / playlists (reads)

    public func observeFavorites() -> LibraryObservation<[LibraryItem]> {
        observe { try Queries.favorites($0) }
    }
    public func favorites(scope: SourceScope = .all) async throws -> [LibraryItem] {
        try await read { try Queries.favorites($0, scope: scope) }
    }

    public func watchlist(scope: SourceScope = .all) async throws -> [LibraryItem] {
        try await read { try Queries.watchlist($0, scope: scope) }
    }
    public func episodeDetail(id: Int64, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) async throws -> EpisodeDetail? {
        try await read { try Queries.episodeDetail($0, id: id, prefer: prefer, sourcePriority: sourcePriority) }
    }
    public func personDetail(id: Int64) async throws -> PersonDetail? {
        try await read { try Queries.personDetail($0, id: id) }
    }

    public func observeCollections() -> LibraryObservation<[Collection]> {
        observe { try Collection.order(Column("name").collating(.localizedCaseInsensitiveCompare)).fetchAll($0) }
    }
    /// movieID → automatic (TMDB) collection, for collections holding at least `minimumMembers` of the given movies.
    public func automaticCollections(for movieIDs: [Int64], minimumMembers: Int = 2) async throws -> [Int64: Collection] {
        guard !movieIDs.isEmpty else { return [:] }
        return try await read { db in
            let ids = Set(movieIDs)
            let rows = try Row.fetchAll(db, sql: """
                SELECT ci.movieID AS movieID, c.* FROM collection_item ci JOIN collection c ON c.id = ci.collectionID
                WHERE c.tmdbCollectionID IS NOT NULL AND ci.movieID IS NOT NULL
                """)
            var members: [Int64: [Int64]] = [:]; var byID: [Int64: Collection] = [:]
            for row in rows {
                let movieID: Int64 = row["movieID"]
                guard ids.contains(movieID) else { continue }
                let c = try Collection(row: row); members[c.id!, default: []].append(movieID); byID[c.id!] = c
            }
            var out: [Int64: Collection] = [:]
            for (cid, list) in members where list.count >= minimumMembers { for m in list where out[m] == nil { out[m] = byID[cid] } }
            return out
        }
    }

    public func collections() async throws -> [Collection] {
        try await read { try Collection.order(Column("name").collating(.localizedCaseInsensitiveCompare)).fetchAll($0) }
    }

    public func collection(id: Int64) async throws -> Collection? {
        try await read { try Collection.fetchOne($0, key: id) }
    }
    public func isServerManagedCollection(id: Int64) async throws -> Bool {
        try await read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM server_group WHERE collectionID = ?", arguments: [id]) ?? 0 > 0
        }
    }
    public func observeCollectionItems(collectionID: Int64, sortOrder: CollectionSortOrder? = nil, ascending: Bool = true) -> LibraryObservation<[LibraryItem]> {
        observe { try Queries.collectionItems($0, collectionID: collectionID, sortOrder: sortOrder, ascending: ascending) }
    }
    public func collectionItems(collectionID: Int64, sortOrder: CollectionSortOrder? = nil, ascending: Bool = true, scope: SourceScope = .all) async throws -> [LibraryItem] {
        try await read { try Queries.collectionItems($0, collectionID: collectionID, sortOrder: sortOrder, ascending: ascending, scope: scope) }
    }

    public func observePlaylists() -> LibraryObservation<[Playlist]> {
        observe { try Playlist.filter(Self.activeProfileFilter).order(Column("name").collating(.localizedCaseInsensitiveCompare)).fetchAll($0) }
    }
    public func playlists() async throws -> [Playlist] {
        try await read { try Playlist.filter(Self.activeProfileFilter).order(Column("name").collating(.localizedCaseInsensitiveCompare)).fetchAll($0) }
    }

    /// Playlists plus entry counts, in-progress counts, total duration and artwork previews.
    public func playlistSummaries() async throws -> [PlaylistSummary] {
        try await read { try Queries.playlistSummaries($0) }
    }

    public func observePlaylistEntries(playlistID: Int64) -> LibraryObservation<[PlaylistEntry]> {
        observe { try Queries.playlistEntries($0, playlistID: playlistID) }
    }
    public func playlistEntries(playlistID: Int64) async throws -> [PlaylistEntry] {
        try await read { try Queries.playlistEntries($0, playlistID: playlistID) }
    }

    public func counts() async throws -> LibraryCounts {
        try await read { try Queries.counts($0) }
    }
    public func observeCounts() -> LibraryObservation<LibraryCounts> {
        observe { try Queries.counts($0) }
    }

    public func unidentifiedFiles(scope: SourceScope = .all) async throws -> [UnidentifiedFileItem] {
        try await read { try Queries.unidentifiedFiles($0, scope: scope) }
    }
    public func observeUnidentifiedFiles(scope: SourceScope = .all) -> LibraryObservation<[UnidentifiedFileItem]> {
        observe { try Queries.unidentifiedFiles($0, scope: scope) }
    }

    public func sources() async throws -> [Source] {
        try await read { try Source.order(Column("name")).fetchAll($0) }
    }

    /// Records reachability for library source rows (unplugged disk, server down). Files stay non-missing.
    public func setOnline(_ online: Bool, sourceIDs: [Int64]) async throws {
        guard !sourceIDs.isEmpty else { return }
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE source SET isOnline = ? WHERE id IN (\(sourceIDs.map(String.init).joined(separator: ",")))", arguments: [online])
        }
    }
}
