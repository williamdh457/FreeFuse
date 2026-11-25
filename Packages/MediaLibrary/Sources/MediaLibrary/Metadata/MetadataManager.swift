import Foundation
import GRDB

/// Fetches metadata for library items and writes it to the database.
/// Also implements manual re-matching:
///
/// ```swift
/// let candidates = try await manager.searchCandidates("Inception", kind: .movie, year: 2010)
/// try await manager.apply(candidates[0], to: .movie(movieID))
/// ```
public actor MetadataManager {
    public let database: LibraryDatabase
    public var pipeline: MetadataPipeline
    public let artworkCache: ArtworkCache?

    public init(database: LibraryDatabase, pipeline: MetadataPipeline = .offline, artworkCache: ArtworkCache? = nil) {
        self.database = database
        self.pipeline = pipeline
        self.artworkCache = artworkCache
    }

    /// Swaps providers (e.g. after the user entered a TMDB key).
    public func setPipeline(_ pipeline: MetadataPipeline) { self.pipeline = pipeline }

    // MARK: Refresh

    /// Re-fetches metadata for a movie. Returns provider errors (non-fatal).
    @discardableResult
    public func refreshMovie(id: Int64) async throws -> [String] {
        let query = try await movieQuery(id: id)
        let outcome = await pipeline.movieMetadata(for: query)
        try await write(outcome.metadata, toMovie: id, replaceIDs: false)
        return outcome.errors
    }

    @discardableResult
    public func refreshSeries(id: Int64) async throws -> [String] {
        let query = try await seriesQuery(id: id)
        let outcome = await pipeline.seriesMetadata(for: query)
        try await write(outcome.metadata, toSeries: id, replaceIDs: false)
        return outcome.errors
    }

    /// Infuse "Refresh Metadata": re-fetches every unlocked movie and series (episodes included).
    public func refreshAll() async -> [String] {
        let ids = (try? await database.reader.read { db in
            (try Int64.fetchAll(db, sql: "SELECT id FROM movie WHERE isLocked = 0"),
             try Int64.fetchAll(db, sql: "SELECT id FROM series WHERE isLocked = 0"))
        }) ?? ([], [])
        var errors: [String] = []
        for id in ids.0 {
            if Task.isCancelled { break }
            do { errors += try await refreshMovie(id: id) } catch { errors.append("movie \(id): \(error)") }
        }
        for id in ids.1 {
            if Task.isCancelled { break }
            do { errors += try await refreshSeries(id: id) } catch { errors.append("series \(id): \(error)") }
        }
        return errors
    }

    /// Fetches metadata for every movie / series never matched yet.
    public func refreshUnmatched() async -> [String] {
        let ids = (try? await database.reader.read { db in
            (try Int64.fetchAll(db, sql: "SELECT id FROM movie WHERE metadataUpdatedAt IS NULL"),
             try Int64.fetchAll(db, sql: "SELECT id FROM series WHERE metadataUpdatedAt IS NULL"))
        }) ?? ([], [])
        var errors: [String] = []
        for id in ids.0 {
            do { errors += try await refreshMovie(id: id) } catch { errors.append("movie \(id): \(error)") }
        }
        for id in ids.1 {
            do { errors += try await refreshSeries(id: id) } catch { errors.append("series \(id): \(error)") }
        }
        return errors
    }

    // MARK: Re-match

    /// Step 1 of re-matching: search with the user's words.
    public func searchCandidates(_ text: String, kind: MetadataKind, year: Int? = nil) async -> [MetadataCandidate] {
        await pipeline.search(text, kind: kind, year: year).metadata
    }

    /// Step 2: apply the chosen candidate. The item is locked to the new IDs.
    public func apply(_ candidate: MetadataCandidate, to item: MediaItemRef) async throws {
        switch item {
        case .movie(let id):
            let md = try await pipeline.movieMetadata(for: candidate)
            try await write(md, toMovie: id, replaceIDs: true)
        case .series(let id):
            let seasons = try await database.reader.read { db in
                try Int.fetchAll(db, sql: "SELECT seasonNumber FROM season WHERE seriesID = ?", arguments: [id])
            }
            let md = try await pipeline.seriesMetadata(for: candidate, seasonNumbers: seasons)
            try await write(md, toSeries: id, replaceIDs: true)
        case .episode:
            throw MetadataError.itemNotFound
        }
    }

    // MARK: Queries

    func movieQuery(id: Int64) async throws -> MetadataQuery {
        try await database.reader.read { db in
            guard let movie = try Movie.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            let urls = try String.fetchAll(db, sql: """
                SELECT f.url FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                WHERE l.movieID = ? ORDER BY l.isPrimary DESC, f.size DESC
                """, arguments: [id]).compactMap(URL.init(string:))
            // Search with the parsed title, not a localized one written by a provider.
            let parsed = try Self.parsedTitle(movieID: id, db: db)
            return MetadataQuery(kind: .movie, title: parsed?.title ?? movie.title, year: movie.year,
                                 tmdbID: movie.tmdbID, imdbID: movie.imdbID, fileURLs: urls,
                                 folderURL: urls.first?.deletingLastPathComponent())
        }
    }

    func seriesQuery(id: Int64) async throws -> MetadataQuery {
        try await database.reader.read { db in
            guard let series = try Series.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            let rows = try Row.fetchAll(db, sql: """
                SELECT e.seasonNumber, e.episodeNumber, f.url, f.path FROM episode e
                JOIN file_link l ON l.episodeID = e.id JOIN media_file f ON f.id = l.mediaFileID
                WHERE e.seriesID = ? ORDER BY e.seasonNumber, e.episodeNumber
                """, arguments: [id])
            var refs: [EpisodeFileRef] = []
            var parsedTitle: String?
            for row in rows {
                guard let url = URL(string: row["url"]) else { continue }
                refs.append(EpisodeFileRef(seasonNumber: row["seasonNumber"], episodeNumber: row["episodeNumber"], url: url))
                if parsedTitle == nil { parsedTitle = FilenameParser.parse(path: row["path"]).title.nilIfBlank }
            }
            let seasons = try Int.fetchAll(db, sql: "SELECT seasonNumber FROM season WHERE seriesID = ? ORDER BY 1",
                                           arguments: [id])
            var query = MetadataQuery(kind: .series, title: parsedTitle ?? series.title, year: series.year,
                                 tmdbID: series.tmdbID, imdbID: series.imdbID, tvmazeID: series.tvmazeID,
                                 fileURLs: refs.map(\.url), folderURL: refs.first.map { Self.seriesFolder(for: $0.url) },
                                 seasonNumbers: seasons, episodeFiles: refs)
            query.bangumiID = series.nfoDetails?.ids["bangumi"].flatMap(Int.init)
            return query
        }
    }

    private static func parsedTitle(movieID: Int64, db: Database) throws -> ParsedMedia? {
        let path = try String.fetchOne(db, sql: """
            SELECT f.path FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
            WHERE l.movieID = ? ORDER BY l.isPrimary DESC LIMIT 1
            """, arguments: [movieID])
        return path.map { FilenameParser.parse(path: $0) }
    }

    /// "…/Show/Season 01/file.mkv" → "…/Show"; "…/Show/file.mkv" → "…/Show".
    static func seriesFolder(for file: URL) -> URL {
        let parent = file.deletingLastPathComponent()
        if FilenameParser.seasonFolderInfo(parent.lastPathComponent).map({ $0.seriesName == nil }) == true {
            return parent.deletingLastPathComponent()
        }
        return parent
    }

    // MARK: Writing

    private func cache(_ url: URL?) async -> String? {
        guard let url, let artworkCache else { return url?.isFileURL == true ? url?.path : nil }
        return try? await artworkCache.localURL(for: url).path
    }

    func write(_ md: MovieMetadata, toMovie id: Int64, replaceIDs: Bool) async throws {
        let posterPath = await cache(md.posterURL)
        let backdropPath = await cache(md.backdropURL)
        try await database.writer.write { db in
            guard var movie = try Movie.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            let now = Date()
            if let title = md.title, title != movie.title {
                movie.title = title
                if md.sources.contains("nfo") || md.sortTitle != nil || replaceIDs || movie.nfoDetails == nil {
                    movie.sortTitle = TitleNormalizer.sortTitle(title)
                }
            }
            movie.sortTitle = md.sortTitle ?? movie.sortTitle
            if let details = md.nfoDetails { movie.nfoDetails = details }
            if md.lockData == true { movie.isLocked = true }
            movie.originalTitle = md.originalTitle ?? (replaceIDs ? nil : movie.originalTitle)
            if let year = md.year { movie.year = year }
            movie.releaseDate = md.releaseDate ?? movie.releaseDate
            movie.overview = md.overview ?? movie.overview
            movie.tagline = md.tagline ?? movie.tagline
            movie.rating = md.rating ?? movie.rating
            movie.runtime = md.runtime ?? movie.runtime
            if let url = md.posterURL { movie.posterURL = url.absoluteString; movie.posterPath = posterPath }
            if let url = md.backdropURL { movie.backdropURL = url.absoluteString; movie.backdropPath = backdropPath }
            if replaceIDs {
                movie.tmdbID = md.tmdbID
                movie.imdbID = md.imdbID
                movie.isLocked = true
            } else {
                movie.tmdbID = movie.tmdbID ?? md.tmdbID
                movie.imdbID = movie.imdbID ?? md.imdbID
            }
            if !md.sources.isEmpty {
                movie.metadataSource = md.sources.joined(separator: ",")
            } else if movie.metadataSource?.isEmpty != false {
                movie.metadataSource = "filename"
            }
            movie.metadataUpdatedAt = now
            movie.updatedAt = now

            // Another entry already has this TMDB / IMDb id → it is the same
            // movie under a different file name: merge versions into it.
            if let target = try Self.duplicateMovie(of: movie, db: db) {
                try Self.mergeMovie(id, into: target.id!, db: db)
                try SearchIndex.update(movieID: target.id!, in: db)
                return
            }
            try movie.update(db)
            try Self.writeGenres(md.genres, movieID: id, seriesID: nil, db: db)
            try Self.writeCredits(md.credits, movieID: id, seriesID: nil, db: db)
            if let info = md.collection {
                try Self.addToAutomaticCollection(info, movieID: id, db: db)
            }
            try SearchIndex.update(movieID: id, in: db)
        }
    }

    func write(_ md: SeriesMetadata, toSeries id: Int64, replaceIDs: Bool) async throws {
        let posterPath = await cache(md.posterURL)
        let backdropPath = await cache(md.backdropURL)
        try await database.writer.write { db in
            guard var series = try Series.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            let now = Date()
            if let title = md.title, title != series.title {
                series.title = title
                if md.sources.contains("nfo") || md.sortTitle != nil || replaceIDs || series.nfoDetails == nil {
                    series.sortTitle = TitleNormalizer.sortTitle(title)
                }
            }
            series.sortTitle = md.sortTitle ?? series.sortTitle
            if let details = md.nfoDetails { series.nfoDetails = details }
            if md.lockData == true { series.isLocked = true }
            series.originalTitle = md.originalTitle ?? (replaceIDs ? nil : series.originalTitle)
            if let year = md.year { series.year = year }
            series.firstAirDate = md.firstAirDate ?? series.firstAirDate
            series.overview = md.overview ?? series.overview
            series.rating = md.rating ?? series.rating
            series.status = md.status ?? series.status
            if let url = md.posterURL { series.posterURL = url.absoluteString; series.posterPath = posterPath }
            if let url = md.backdropURL { series.backdropURL = url.absoluteString; series.backdropPath = backdropPath }
            if replaceIDs {
                series.tmdbID = md.tmdbID
                series.tvmazeID = md.tvmazeID
                series.imdbID = md.imdbID
                series.isLocked = true
            } else {
                series.tmdbID = series.tmdbID ?? md.tmdbID
                series.tvmazeID = series.tvmazeID ?? md.tvmazeID
                series.imdbID = series.imdbID ?? md.imdbID
            }
            if !md.sources.isEmpty {
                series.metadataSource = md.sources.joined(separator: ",")
            } else if series.metadataSource?.isEmpty != false {
                series.metadataSource = "filename"
            }
            series.metadataUpdatedAt = now
            series.updatedAt = now

            var targetID = id
            if let target = try Self.duplicateSeries(of: series, db: db) {
                try Self.mergeSeries(id, into: target.id!, db: db)
                targetID = target.id!
            } else {
                try series.update(db)
                try Self.writeGenres(md.genres, movieID: nil, seriesID: id, db: db)
                try Self.writeCredits(md.credits, movieID: nil, seriesID: id, db: db)
            }

            for seasonMD in md.seasons {
                if var season = try Season.filter(Column("seriesID") == targetID && Column("seasonNumber") == seasonMD.seasonNumber)
                    .fetchOne(db) {
                    season.title = seasonMD.title ?? season.title
                    season.overview = seasonMD.overview ?? season.overview
                    season.posterURL = seasonMD.posterURL?.absoluteString ?? season.posterURL
                    season.airDate = seasonMD.airDate ?? season.airDate
                    try season.update(db)
                }
                for epMD in seasonMD.episodes {
                    guard var ep = try Episode.filter(Column("seriesID") == targetID
                                                      && Column("seasonNumber") == epMD.seasonNumber
                                                      && Column("episodeNumber") == epMD.episodeNumber).fetchOne(db)
                    else { continue }
                    ep.title = epMD.title ?? ep.title
                    ep.overview = epMD.overview ?? ep.overview
                    ep.airDate = epMD.airDate ?? ep.airDate
                    ep.stillURL = epMD.stillURL?.absoluteString ?? ep.stillURL
                    ep.runtime = epMD.runtime ?? ep.runtime
                    ep.rating = epMD.rating ?? ep.rating
                    ep.updatedAt = now
                    try ep.update(db)
                }
            }
            try SearchIndex.update(seriesID: targetID, in: db)
        }
    }

    // MARK: Helpers (run inside a write transaction)

    static func writeGenres(_ names: [String], movieID: Int64?, seriesID: Int64?, db: Database) throws {
        guard !names.isEmpty else { return }
        if let movieID { try db.execute(sql: "DELETE FROM movie_genre WHERE movieID = ?", arguments: [movieID]) }
        if let seriesID { try db.execute(sql: "DELETE FROM series_genre WHERE seriesID = ?", arguments: [seriesID]) }
        for name in Set(names.compactMap(\.nilIfBlank)) {
            try db.execute(sql: "INSERT OR IGNORE INTO genre (name) VALUES (?)", arguments: [name])
            guard let genreID = try Int64.fetchOne(db, sql: "SELECT id FROM genre WHERE name = ?", arguments: [name]) else {
                continue
            }
            if let movieID { try MovieGenre(movieID: movieID, genreID: genreID).insert(db) }
            if let seriesID { try SeriesGenre(seriesID: seriesID, genreID: genreID).insert(db) }
        }
    }

    static func writeCredits(_ credits: [PersonCredit], movieID: Int64?, seriesID: Int64?, db: Database) throws {
        guard !credits.isEmpty else { return }
        if let movieID { try Credit.filter(Column("movieID") == movieID).deleteAll(db) }
        if let seriesID { try Credit.filter(Column("seriesID") == seriesID).deleteAll(db) }
        for credit in credits {
            let person = try findOrCreatePerson(credit, db: db)
            try Credit(personID: person.id!, movieID: movieID, seriesID: seriesID, role: credit.role,
                       character: credit.character, sortOrder: credit.order).insert(db)
        }
    }

    static func findOrCreatePerson(_ credit: PersonCredit, db: Database) throws -> Person {
        var existing: Person?
        if let id = credit.tmdbID { existing = try Person.filter(Column("tmdbID") == id).fetchOne(db) }
        if existing == nil, let id = credit.tvmazeID { existing = try Person.filter(Column("tvmazeID") == id).fetchOne(db) }
        if existing == nil {
            // Same name without conflicting ids → same person.
            existing = try Person.filter(Column("name") == credit.name).fetchAll(db).first {
                ($0.tmdbID == nil || credit.tmdbID == nil) && ($0.tvmazeID == nil || credit.tvmazeID == nil)
            }
        }
        if var person = existing {
            var changed = false
            if person.tmdbID == nil, let id = credit.tmdbID { person.tmdbID = id; changed = true }
            if person.tvmazeID == nil, let id = credit.tvmazeID { person.tvmazeID = id; changed = true }
            if person.profileURL == nil, let url = credit.profileURL { person.profileURL = url.absoluteString; changed = true }
            if changed { try person.update(db) }
            return person
        }
        return try Person(name: credit.name, tmdbID: credit.tmdbID, tvmazeID: credit.tvmazeID,
                          profileURL: credit.profileURL?.absoluteString).insertAndFetch(db)
    }

    static func addToAutomaticCollection(_ info: CollectionInfo, movieID: Int64, db: Database) throws {
        var collection: Collection?
        if let tmdbID = info.tmdbID {
            collection = try Collection.filter(Column("tmdbCollectionID") == tmdbID).fetchOne(db)
        } else {
            collection = try Collection.filter(Column("name") == info.name && Column("tmdbCollectionID") == nil)
                .order(Column("id")).fetchOne(db)
        }
        if collection == nil {
            collection = try Collection(name: info.name, posterURL: info.posterURL?.absoluteString,
                                        tmdbCollectionID: info.tmdbID,
                                        sortOrder: CollectionSortOrder.releaseDate.rawValue).insertAndFetch(db)
        }
        guard let collectionID = collection?.id else { return }
        let exists = try CollectionItem.filter(Column("collectionID") == collectionID && Column("movieID") == movieID)
            .fetchCount(db) > 0
        if !exists {
            let position = try Int.fetchOne(db, sql: "SELECT IFNULL(MAX(position) + 1, 0) FROM collection_item WHERE collectionID = ?",
                                            arguments: [collectionID]) ?? 0
            try CollectionItem(collectionID: collectionID, movieID: movieID, position: position).insert(db)
        }
        guard collection?.sortOrder == CollectionSortOrder.releaseDate.rawValue else { return }
        let orderedIDs = try Int64.fetchAll(db, sql: """
            SELECT ci.id FROM collection_item ci
            LEFT JOIN movie m ON m.id = ci.movieID
            LEFT JOIN series s ON s.id = ci.seriesID
            WHERE ci.collectionID = ?
            ORDER BY
              CASE WHEN COALESCE(NULLIF(TRIM(m.releaseDate), ''),
                                 CASE WHEN m.year IS NOT NULL THEN printf('%04d-12-31', m.year) END,
                                 NULLIF(TRIM(s.firstAirDate), ''),
                                 CASE WHEN s.year IS NOT NULL THEN printf('%04d-12-31', s.year) END) IS NULL
                   THEN 1 ELSE 0 END ASC,
              COALESCE(NULLIF(TRIM(m.releaseDate), ''),
                       CASE WHEN m.year IS NOT NULL THEN printf('%04d-12-31', m.year) END,
                       NULLIF(TRIM(s.firstAirDate), ''),
                       CASE WHEN s.year IS NOT NULL THEN printf('%04d-12-31', s.year) END) ASC,
              COALESCE(m.sortTitle, s.sortTitle, '') ASC,
              ci.id ASC
            """, arguments: [collectionID])
        for (index, itemID) in orderedIDs.enumerated() {
            try db.execute(sql: "UPDATE collection_item SET position = ? WHERE id = ? AND position != ?",
                           arguments: [index, itemID, index])
        }
    }

    static func duplicateMovie(of movie: Movie, db: Database) throws -> Movie? {
        guard let id = movie.id else { return nil }
        if let tmdb = movie.tmdbID,
           let m = try Movie.filter(Column("tmdbID") == tmdb && Column("id") != id).fetchOne(db) { return m }
        if let imdb = movie.imdbID,
           let m = try Movie.filter(Column("imdbID") == imdb && Column("id") != id).fetchOne(db) { return m }
        return nil
    }

    static func duplicateSeries(of series: Series, db: Database) throws -> Series? {
        guard let id = series.id else { return nil }
        if let tmdb = series.tmdbID,
           let s = try Series.filter(Column("tmdbID") == tmdb && Column("id") != id).fetchOne(db) { return s }
        if let tvmaze = series.tvmazeID,
           let s = try Series.filter(Column("tvmazeID") == tvmaze && Column("id") != id).fetchOne(db) { return s }
        return nil
    }

    /// Moves versions, extras and user data of movie `source` into `target`, then deletes `source`.
    static func mergeMovie(_ source: Int64, into target: Int64, db: Database) throws {
        try db.execute(sql: "UPDATE file_link SET movieID = ?, isPrimary = 0 WHERE movieID = ?", arguments: [target, source])
        try db.execute(sql: "UPDATE extra SET movieID = ? WHERE movieID = ?", arguments: [target, source])
        try db.execute(sql: "UPDATE OR IGNORE playback_state SET movieID = ? WHERE movieID = ?", arguments: [target, source])
        try db.execute(sql: "UPDATE OR IGNORE favorite SET movieID = ? WHERE movieID = ?", arguments: [target, source])
        try db.execute(sql: "UPDATE OR IGNORE collection_item SET movieID = ? WHERE movieID = ?", arguments: [target, source])
        try db.execute(sql: "UPDATE playlist_item SET movieID = ? WHERE movieID = ?", arguments: [target, source])
        try db.execute(sql: "DELETE FROM search_index WHERE kind = 'movie' AND itemID = ?", arguments: [source])
        _ = try Movie.deleteOne(db, key: source)
    }

    /// Moves seasons / episodes (and their files) of series `source` into `target`, then deletes `source`.
    static func mergeSeries(_ source: Int64, into target: Int64, db: Database) throws {
        for episode in try Episode.filter(Column("seriesID") == source).fetchAll(db) {
            let season = try LibraryLinker.findOrCreateSeason(seriesID: target, number: episode.seasonNumber, in: db)
            let dest = try LibraryLinker.findOrCreateEpisode(seriesID: target, season: season,
                                                             number: episode.episodeNumber, title: episode.title, in: db)
            try db.execute(sql: "UPDATE file_link SET episodeID = ?, isPrimary = 0 WHERE episodeID = ?",
                           arguments: [dest.id, episode.id])
            try db.execute(sql: "UPDATE OR IGNORE playback_state SET episodeID = ? WHERE episodeID = ?",
                           arguments: [dest.id, episode.id])
            try db.execute(sql: "UPDATE OR IGNORE favorite SET episodeID = ? WHERE episodeID = ?",
                           arguments: [dest.id, episode.id])
            try db.execute(sql: "UPDATE playlist_item SET episodeID = ? WHERE episodeID = ?",
                           arguments: [dest.id, episode.id])
        }
        try db.execute(sql: "UPDATE extra SET seriesID = ? WHERE seriesID = ?", arguments: [target, source])
        try db.execute(sql: "UPDATE OR IGNORE favorite SET seriesID = ? WHERE seriesID = ?", arguments: [target, source])
        try db.execute(sql: "UPDATE OR IGNORE collection_item SET seriesID = ? WHERE seriesID = ?", arguments: [target, source])
        try db.execute(sql: "DELETE FROM search_index WHERE kind = 'series' AND itemID = ?", arguments: [source])
        _ = try Series.deleteOne(db, key: source)
    }
}
