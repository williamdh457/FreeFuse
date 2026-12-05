import Foundation
import GRDB

/// SQL behind `LibraryStore`. All functions run inside a read.
enum Queries {
    private static let profile = LibraryStore.activeProfileSQL
    static func availableMovie(_ scope: SourceScope = .all, requireOnline: Bool? = nil) -> String {
        """
        EXISTS (SELECT 1 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                WHERE l.movieID = m.id AND \(scope.usable("f", requireOnline: requireOnline)))
        """
    }
    static func availableSeries(_ scope: SourceScope = .all, requireOnline: Bool? = nil) -> String {
        """
        EXISTS (SELECT 1 FROM episode e JOIN file_link l ON l.episodeID = e.id
                JOIN media_file f ON f.id = l.mediaFileID WHERE e.seriesID = s.id AND \(scope.usable("f", requireOnline: requireOnline)))
        """
    }

    // MARK: Movies

    static func movies(_ db: Database, filter: MovieFilter, sort: MovieSort, ascending: Bool,
                       limit: Int?) throws -> [MovieListItem] {
        var clauses: [String] = []
        var args: [any DatabaseValueConvertible] = []
        if !filter.includeUnavailable { clauses.append(availableMovie(filter.scope)) }
        else if !filter.scope.isAll { clauses.append("(\(availableMovie(filter.scope, requireOnline: false)) OR NOT EXISTS (SELECT 1 FROM file_link l WHERE l.movieID = m.id))") }
        if let genre = filter.genre {
            clauses.append("""
                EXISTS (SELECT 1 FROM movie_genre mg JOIN genre g ON g.id = mg.genreID
                        WHERE mg.movieID = m.id AND g.name = ?)
                """)
            args.append(genre)
        }
        if let decade = filter.decade {
            if let lower = decade.lowerBound { clauses.append("m.year >= ?"); args.append(lower) }
            if let upper = decade.upperBound { clauses.append("m.year <= ?"); args.append(upper) }
        }
        if let band = filter.rating {
            clauses.append("m.rating >= ? AND m.rating < ?")
            args.append(band.range.0); args.append(band.range.1)
        }
        if let resolution = filter.resolution {
            clauses.append("""
                (SELECT MAX(\(ResolutionClass.sqlCase(width: "f.width", height: "f.height")))
                 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                 WHERE l.movieID = m.id AND \(filter.scope.usable("f"))) = ?
                """)
            args.append(resolution.rawValue)
        }
        switch filter.watched {
        case .all: break
        case .watched: clauses.append("IFNULL((SELECT isWatched FROM playback_state WHERE profileID = \(profile) AND movieID = m.id), 0) = 1")
        case .unwatched: clauses.append("IFNULL((SELECT isWatched FROM playback_state WHERE profileID = \(profile) AND movieID = m.id), 0) = 0")
        }
        let direction = ascending ? "ASC" : "DESC"
        let order = switch sort {
        case .title: "m.sortTitle \(direction), m.year \(direction)"
        case .dateAdded: "m.addedAt \(direction), m.id \(direction)"
        case .releaseDate: "IFNULL(m.releaseDate, printf('%04d-12-31', m.year)) \(direction) NULLS LAST, m.sortTitle"
        }
        var sql = "SELECT m.* FROM movie m"
        if !clauses.isEmpty { sql += " WHERE " + clauses.joined(separator: " AND ") }
        sql += " ORDER BY \(order)"
        if let limit { sql += " LIMIT \(limit)" }
        let movies = try Movie.fetchAll(db, sql: sql, arguments: StatementArguments(args))
        return try decorate(movies, db, scope: filter.scope)
    }

    /// Adds playback / technical / favorite info to movies (3 queries total).
    static func decorate(_ movies: [Movie], _ db: Database, scope: SourceScope = .all) throws -> [MovieListItem] {
        guard !movies.isEmpty else { return [] }
        let ids = movies.compactMap(\.id)
        let idList = ids.map(String.init).joined(separator: ",")
        let tech = try Row.fetchAll(db, sql: """
            SELECT l.movieID AS id, COUNT(*) AS versions,
                   MAX(\(ResolutionClass.sqlCase(width: "f.width", height: "f.height"))) AS res,
                   MAX(CASE f.hdrType WHEN 'dolbyvision' THEN 4 WHEN 'hdr10plus' THEN 3 WHEN 'hdr10' THEN 2
                                      WHEN 'hlg' THEN 1 ELSE 0 END) AS hdr,
                   MAX(src.isOnline) AS online
            FROM file_link l JOIN media_file f ON f.id = l.mediaFileID JOIN source src ON src.id = f.sourceID
            WHERE l.movieID IN (\(idList)) AND \(scope.usable("f", requireOnline: false)) GROUP BY l.movieID
            """)
        var techByID: [Int64: (Int, Int, Int, Bool)] = [:]
        for row in tech { techByID[row["id"]] = (row["versions"], row["res"], row["hdr"], row["online"] ?? true) }
        let states = try PlaybackState.fetchAll(db, sql: "SELECT * FROM playback_state WHERE profileID = \(profile) AND movieID IN (\(idList))")
        let stateByID = Dictionary(states.map { ($0.movieID!, $0) }, uniquingKeysWith: { a, _ in a })
        let favorites = Set(try Int64.fetchAll(db, sql: "SELECT movieID FROM favorite WHERE profileID = \(profile) AND movieID IN (\(idList))"))
        let hdrByRank: [HDRType] = [.sdr, .hlg, .hdr10, .hdr10Plus, .dolbyVision]
        return movies.map { movie in
            let id = movie.id ?? -1
            let t = techByID[id] ?? (0, 0, 0, true)
            return MovieListItem(movie: movie, playback: stateByID[id],
                                 resolution: ResolutionClass(rawValue: t.1) ?? .sd,
                                 hdrType: hdrByRank[min(max(t.2, 0), 4)], versionCount: t.0,
                                 isFavorite: favorites.contains(id), isOffline: t.0 > 0 && !t.3)
        }
    }

    static func movieDetail(_ db: Database, id: Int64, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) throws -> MovieDetail? {
        guard let movie = try Movie.fetchOne(db, key: id) else { return nil }
        let people = try credits(db, column: "movieID", id: id)
        return MovieDetail(
            movie: movie,
            versions: try versions(db, of: .movie(id), prefer: prefer, sourcePriority: sourcePriority),
            extras: try Extra.filter(Column("movieID") == id).order(Column("title")).fetchAll(db),
            genres: try String.fetchAll(db, sql: """
                SELECT g.name FROM genre g JOIN movie_genre mg ON mg.genreID = g.id WHERE mg.movieID = ? ORDER BY g.name
                """, arguments: [id]),
            cast: people.filter { $0.role == .cast },
            crew: people.filter { $0.role != .cast },
            playback: try PlaybackState.filter(LibraryStore.activeProfileFilter).filter(Column("movieID") == id).fetchOne(db),
            isFavorite: try Favorite.filter(LibraryStore.activeProfileFilter).filter(Column("movieID") == id).fetchCount(db) > 0,
            collections: try Collection.fetchAll(db, sql: """
                SELECT c.* FROM collection c JOIN collection_item ci ON ci.collectionID = c.id
                WHERE ci.movieID = ? ORDER BY c.name
                """, arguments: [id]),
            isWatchlisted: try WatchlistEntry.filter(LibraryStore.activeProfileFilter).filter(Column("movieID") == id).fetchCount(db) > 0)
    }

    static func credits(_ db: Database, column: String, id: Int64) throws -> [CastEntry] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.*, c.role AS creditRole, c.character AS creditCharacter FROM credit c
            JOIN person p ON p.id = c.personID WHERE c.\(column) = ? ORDER BY c.sortOrder
            """, arguments: [id])
        return try rows.map { row in
            CastEntry(person: try Person(row: row),
                      role: CreditRole(rawValue: row["creditRole"]) ?? .cast,
                      character: row["creditCharacter"])
        }
    }

    /// Every copy of a movie / episode across all sources, best first:
    /// playable (present + online) → the file played last → the browsed scope → global source priority → local copies → quality.
    static func versions(_ db: Database, of item: MediaItemRef, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) throws -> [MediaVersion] {
        let column: String
        switch item {
        case .movie: column = "movieID"
        case .episode: column = "episodeID"
        case .series: return []
        }
        let links = try FileLink.filter(Column(column) == item.id).fetchAll(db)
        let files = try MediaFile.filter(keys: links.map(\.mediaFileID)).fetchAll(db)
        let fileByID = Dictionary(files.map { ($0.id!, $0) }, uniquingKeysWith: { a, _ in a })
        let sources = try Source.filter(keys: Set(files.map(\.sourceID))).fetchAll(db)
        let sourceByID = Dictionary(sources.map { ($0.id!, $0) }, uniquingKeysWith: { a, _ in a })
        let lastFile = try Int64.fetchOne(db, sql: "SELECT mediaFileID FROM playback_state WHERE profileID = \(profile) AND \(column) = ? AND mediaFileID IS NOT NULL", arguments: [item.id])
        let serverKinds: Set<SourceKind> = [.jellyfin, .emby, .plex]
        var priorityRank: [Int64: Int] = [:]
        priorityRank.reserveCapacity(sourcePriority.count)
        for (idx, sid) in sourcePriority.enumerated() where priorityRank[sid] == nil {
            priorityRank[sid] = idx
        }
        return links.compactMap { link in
            fileByID[link.mediaFileID].map { file in
                let source = sourceByID[file.sourceID]
                return MediaVersion(link: link, file: file, sourceName: source?.name ?? "", sourceKind: source?.kind ?? .other,
                                    isOnline: source?.isOnline ?? true, isSourceEnabled: source?.isEnabled ?? true)
            }
        }
            .sorted { a, b in
                if a.isPlayable != b.isPlayable { return a.isPlayable }
                if a.file.isMissing != b.file.isMissing { return !a.file.isMissing }
                // 1) Explicit single-source browsing (`prefer`) always wins.
                if let prefer, prefer.contains(a.file.sourceID) != prefer.contains(b.file.sourceID) { return prefer.contains(a.file.sourceID) }
                // 2) Global user-defined source priority governs multi-source aggregation.
                if !priorityRank.isEmpty {
                    let ra = priorityRank[a.file.sourceID] ?? Int.max
                    let rb = priorityRank[b.file.sourceID] ?? Int.max
                    if ra != rb { return ra < rb }
                }
                // 3) Within the same source priority (or when unranked), stick to the last played copy.
                if let lastFile, (a.file.id == lastFile) != (b.file.id == lastFile) { return a.file.id == lastFile }
                let aLocal = !serverKinds.contains(a.sourceKind), bLocal = !serverKinds.contains(b.sourceKind)
                if aLocal != bLocal { return aLocal }
                if a.file.resolutionClass != b.file.resolutionClass { return a.file.resolutionClass > b.file.resolutionClass }
                if a.link.isPrimary != b.link.isPrimary { return a.link.isPrimary }
                return a.file.size > b.file.size
            }
    }

    // MARK: Series

    enum SeriesOrder { case title, recentlyAdded }

    static func series(_ db: Database, order: SeriesOrder, unwatchedOnly: Bool = false, ids: [Int64]? = nil,
                       includeUnavailable: Bool = false, scope: SourceScope = .all, limit: Int?) throws -> [SeriesListItem] {
        var clauses: [String] = []
        if !includeUnavailable { clauses.append(availableSeries(scope)) }
        if let ids { clauses.append("s.id IN (\(ids.map(String.init).joined(separator: ",")))") }
        if unwatchedOnly {
            clauses.append("""
                NOT EXISTS (SELECT 1 FROM episode e JOIN playback_state ps ON ps.episodeID = e.id
                            WHERE ps.profileID = \(profile) AND e.seriesID = s.id AND (ps.isWatched = 1 OR ps.position > 0))
                """)
        }
        var sql = """
            SELECT s.*,
              (SELECT COUNT(*) FROM episode e WHERE e.seriesID = s.id) AS ffEpisodeCount,
              (SELECT COUNT(*) FROM episode e JOIN playback_state ps ON ps.episodeID = e.id
                WHERE ps.profileID = \(profile) AND e.seriesID = s.id AND ps.isWatched = 1) AS ffWatchedCount,
              (SELECT MAX(e.addedAt) FROM episode e WHERE e.seriesID = s.id) AS ffLastAdded,
              EXISTS (SELECT 1 FROM favorite WHERE profileID = \(profile) AND seriesID = s.id) AS ffFavorite,
              \(availableSeries(scope, requireOnline: false)) AS ffAvailable,
              \(availableSeries(scope, requireOnline: true)) AS ffOnline
            FROM series s
            """
        if !clauses.isEmpty { sql += " WHERE " + clauses.joined(separator: " AND ") }
        switch order {
        case .title: sql += " ORDER BY s.sortTitle"
        case .recentlyAdded: sql += " ORDER BY ffLastAdded DESC, s.id DESC"
        }
        if let limit { sql += " LIMIT \(limit)" }
        return try Row.fetchAll(db, sql: sql).map { row in
            SeriesListItem(series: try Series(row: row), episodeCount: row["ffEpisodeCount"],
                           watchedEpisodeCount: row["ffWatchedCount"], lastEpisodeAddedAt: row["ffLastAdded"],
                           isFavorite: row["ffFavorite"], isOffline: row["ffAvailable"] && !row["ffOnline"])
        }
    }

    static func seriesDetail(_ db: Database, id: Int64) throws -> SeriesDetail? {
        guard let item = try series(db, order: .title, ids: [id], includeUnavailable: true, limit: 1).first else {
            return nil
        }
        return SeriesDetail(
            series: item.series,
            seasons: try seasons(db, seriesID: id),
            extras: try Extra.filter(Column("seriesID") == id).order(Column("title")).fetchAll(db),
            genres: try String.fetchAll(db, sql: """
                SELECT g.name FROM genre g JOIN series_genre sg ON sg.genreID = g.id WHERE sg.seriesID = ? ORDER BY g.name
                """, arguments: [id]),
            cast: try credits(db, column: "seriesID", id: id).filter { $0.role == .cast },
            isFavorite: item.isFavorite,
            isWatchlisted: try WatchlistEntry.filter(LibraryStore.activeProfileFilter).filter(Column("seriesID") == id).fetchCount(db) > 0)
    }

    static func episodeDetail(_ db: Database, id: Int64, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) throws -> EpisodeDetail? {
        guard let ep = try Episode.fetchOne(db, key: id), let series = try Series.fetchOne(db, key: ep.seriesID),
              let item = try decorate([ep], db, prefer: prefer, sourcePriority: sourcePriority).first else { return nil }
        var cast = try credits(db, column: "episodeID", id: id)
        if cast.isEmpty { cast = try credits(db, column: "seriesID", id: ep.seriesID).filter { $0.role == .cast } }
        return EpisodeDetail(item: item, series: series, cast: cast,
                             isFavorite: try Favorite.filter(LibraryStore.activeProfileFilter).filter(Column("episodeID") == id).fetchCount(db) > 0,
                             isWatchlisted: try WatchlistEntry.filter(LibraryStore.activeProfileFilter).filter(Column("episodeID") == id).fetchCount(db) > 0)
    }

    static func personDetail(_ db: Database, id: Int64) throws -> PersonDetail? {
        guard let person = try Person.fetchOne(db, key: id) else { return nil }
        let rows = try Row.fetchAll(db, sql: """
            SELECT DISTINCT movieID, seriesID FROM credit WHERE personID = ? AND (movieID IS NOT NULL OR seriesID IS NOT NULL)
            """, arguments: [id])
        let refs: [MediaItemRef] = rows.compactMap { r in
            if let m: Int64 = r["movieID"] { return .movie(m) }
            if let s: Int64 = r["seriesID"] { return .series(s) }
            return nil
        }
        let works = person.knownFor.flatMap { $0.data(using: .utf8) }.flatMap { try? JSONDecoder().decode([PersonWork].self, from: $0) } ?? []
        return PersonDetail(person: person, libraryWorks: try items(db, refs: refs), onlineWorks: works)
    }

    static func watchlist(_ db: Database, scope: SourceScope = .all) throws -> [LibraryItem] {
        let rows = try WatchlistEntry.filter(LibraryStore.activeProfileFilter).filter(Column("episodeID") == nil).order(Column("createdAt").desc).fetchAll(db)
        return try items(db, refs: rows.compactMap(\.item), scope: scope)
    }

    static func seasons(_ db: Database, seriesID: Int64) throws -> [SeasonListItem] {
        try Row.fetchAll(db, sql: """
            SELECT se.*,
              (SELECT COUNT(*) FROM episode e WHERE e.seasonID = se.id) AS ffEpisodeCount,
              (SELECT COUNT(*) FROM episode e JOIN playback_state ps ON ps.episodeID = e.id
                WHERE ps.profileID = \(profile) AND e.seasonID = se.id AND ps.isWatched = 1) AS ffWatchedCount
            FROM season se WHERE se.seriesID = ?
            ORDER BY CASE WHEN se.seasonNumber = 0 THEN 1 ELSE 0 END, se.seasonNumber
            """, arguments: [seriesID]).map { row in
            SeasonListItem(season: try Season(row: row), episodeCount: row["ffEpisodeCount"],
                           watchedEpisodeCount: row["ffWatchedCount"])
        }
    }

    static func episodes(_ db: Database, seriesID: Int64, season: Int, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) throws -> [EpisodeListItem] {
        let episodes = try Episode.filter(Column("seriesID") == seriesID && Column("seasonNumber") == season)
            .order(Column("episodeNumber")).fetchAll(db)
        return try decorate(episodes, db, prefer: prefer, sourcePriority: sourcePriority)
    }

    static func decorate(_ episodes: [Episode], _ db: Database, prefer: Set<Int64>? = nil, sourcePriority: [Int64] = []) throws -> [EpisodeListItem] {
        guard !episodes.isEmpty else { return [] }
        let idList = episodes.compactMap(\.id).map(String.init).joined(separator: ",")
        let states = try PlaybackState.fetchAll(db, sql: "SELECT * FROM playback_state WHERE profileID = \(profile) AND episodeID IN (\(idList))")
        let stateByID = Dictionary(states.map { ($0.episodeID!, $0) }, uniquingKeysWith: { a, _ in a })
        return try episodes.map { ep in
            EpisodeListItem(episode: ep, playback: stateByID[ep.id ?? -1],
                            versions: try versions(db, of: .episode(ep.id ?? -1), prefer: prefer, sourcePriority: sourcePriority))
        }
    }

    // MARK: Continue watching

    static func continueWatching(_ db: Database, limit: Int, scope: SourceScope = .all) throws -> [ContinueWatchingItem] {
        guard limit > 0 else { return [] }
        var items: [ContinueWatchingItem] = []

        // In-progress movies and episodes (position > 0, not finished, not hidden).
        // `scope.usable("f")` already filters offline rows when `scope.hideOffline` is true.
        // Deduplicate episodes per series (keeping only the most recently played episode) so a single
        // show with multiple half-watched episodes never floods Continue Watching. Do not apply `LIMIT`
        // before deduplication, or one show's many episodes could crowd out other shows.
        let inProgress = try PlaybackState.fetchAll(db, sql: """
            SELECT ps.* FROM playback_state ps
            WHERE ps.profileID = \(profile) AND ps.position > 0 AND ps.lastPlayedAt IS NOT NULL
              AND ps.hiddenFromContinueWatching = 0
              AND (ps.duration IS NULL OR ps.position < ps.duration * 0.9)
              AND EXISTS (SELECT 1 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                          WHERE \(scope.usable("f")) AND (l.movieID = ps.movieID OR l.episodeID = ps.episodeID))
            ORDER BY ps.lastPlayedAt DESC, ps.updatedAt DESC, ps.id DESC
            """)
        // Latest playback timestamp per series (including watched / hidden rows) within the active scope,
        // so an older half-watched episode never overrides a newer finished episode ("Up Next") or a
        // newer hidden-from-continue-watching action.
        let latestSeriesRows = try Row.fetchAll(db, sql: """
            SELECT e.seriesID, MAX(ps.lastPlayedAt) AS latestAt
            FROM playback_state ps JOIN episode e ON e.id = ps.episodeID
            WHERE ps.profileID = \(profile) AND ps.lastPlayedAt IS NOT NULL
              AND EXISTS (SELECT 1 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                          WHERE l.episodeID = e.id AND \(scope.usable("f", requireOnline: false)))
            GROUP BY e.seriesID
            """)
        var latestSeriesPlayAt: [Int64: Date] = [:]
        for row in latestSeriesRows {
            let sid: Int64 = row["seriesID"]
            if let dt: Date = row["latestAt"] { latestSeriesPlayAt[sid] = dt }
        }
        var seriesWithProgress = Set<Int64>()
        var inProgressAdded = 0
        for state in inProgress {
            if let movieID = state.movieID, let movie = try Movie.fetchOne(db, key: movieID) {
                items.append(ContinueWatchingItem(content: .movie(movie), playback: state, isUpNext: false,
                                                  sortDate: state.lastPlayedAt ?? .distantPast))
                inProgressAdded += 1
            } else if let episodeID = state.episodeID, let ep = try Episode.fetchOne(db, key: episodeID),
                      let series = try Series.fetchOne(db, key: ep.seriesID) {
                guard !seriesWithProgress.contains(ep.seriesID) else { continue }
                if let latest = latestSeriesPlayAt[ep.seriesID],
                   let playedAt = state.lastPlayedAt,
                   latest > playedAt {
                    // A newer episode of this series was finished or hidden; defer to Up Next / stay hidden.
                    continue
                }
                seriesWithProgress.insert(ep.seriesID)
                items.append(ContinueWatchingItem(content: .episode(ep, series), playback: state, isUpNext: false,
                                                  sortDate: state.lastPlayedAt ?? .distantPast))
                inProgressAdded += 1
            }
            if inProgressAdded >= limit { break }
        }

        // Up next: for each series whose most recently played episode is finished,
        // find the true next unwatched episode across all copies in scope (never skipping an offline
        // episode to recommend a later one). The MAX(lastPlayedAt) subquery intentionally ignores
        // `hiddenFromContinueWatching` and `isWatched` so hiding an item never falls back to an older
        // episode; outer filtering excludes hidden/in-progress rows before capping at `limit`.
        let lastPlayedSQL = """
            SELECT e.seriesID, e.seasonNumber, e.episodeNumber, ps.isWatched, ps.lastPlayedAt
            FROM playback_state ps JOIN episode e ON e.id = ps.episodeID
            WHERE ps.profileID = \(profile) AND ps.lastPlayedAt IS NOT NULL
              AND ps.hiddenFromContinueWatching = 0
              AND ps.isWatched = 1
              AND NOT (ps.position > 0 AND (ps.duration IS NULL OR ps.position < ps.duration * 0.9))
              AND EXISTS (SELECT 1 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                          WHERE l.episodeID = e.id AND \(scope.usable("f", requireOnline: false)))
              AND ps.lastPlayedAt = (SELECT MAX(ps2.lastPlayedAt) FROM playback_state ps2
                                     JOIN episode e2 ON e2.id = ps2.episodeID
                                     WHERE ps2.profileID = ps.profileID AND e2.seriesID = e.seriesID
                                       AND EXISTS (SELECT 1 FROM file_link l2 JOIN media_file f2 ON f2.id = l2.mediaFileID
                                                   WHERE l2.episodeID = e2.id AND \(scope.usable("f2", requireOnline: false))))
            ORDER BY ps.lastPlayedAt DESC, e.seasonNumber DESC, e.episodeNumber DESC
            """
        let lastPlayed = try Row.fetchAll(db, sql: lastPlayedSQL)
        var seenSeries = seriesWithProgress
        var upNextAdded = 0
        for row in lastPlayed {
            let seriesID: Int64 = row["seriesID"]
            guard seenSeries.insert(seriesID).inserted, row["isWatched"] as Bool else { continue }
            let season: Int = row["seasonNumber"], number: Int = row["episodeNumber"]
            guard let next = try Episode.fetchOne(db, sql: """
                SELECT e.* FROM episode e
                WHERE e.seriesID = ? AND e.seasonNumber > 0
                  AND (e.seasonNumber > ? OR (e.seasonNumber = ? AND e.episodeNumber > ?))
                  AND IFNULL((SELECT isWatched FROM playback_state WHERE profileID = \(profile) AND episodeID = e.id), 0) = 0
                  AND EXISTS (SELECT 1 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                              WHERE l.episodeID = e.id AND \(scope.usable("f", requireOnline: false)))
                ORDER BY e.seasonNumber, e.episodeNumber LIMIT 1
                """, arguments: [seriesID, season, season, number]),
                let nextID = next.id,
                let series = try Series.fetchOne(db, key: seriesID) else { continue }
            let online = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID WHERE l.episodeID = ? AND \(scope.usable("f", requireOnline: true)))", arguments: [nextID]) ?? true
            if scope.hideOffline && !online { continue }
            let state = try PlaybackState.filter(LibraryStore.activeProfileFilter).filter(Column("episodeID") == nextID).fetchOne(db)
            items.append(ContinueWatchingItem(content: .episode(next, series), playback: state, isUpNext: true,
                                              sortDate: row["lastPlayedAt"] ?? .distantPast, isOffline: !online))
            upNextAdded += 1
            if upNextAdded >= limit { break }
        }
        var result: [ContinueWatchingItem] = []
        for var item in items.sorted(by: { $0.sortDate > $1.sortDate }) {
            if !item.isUpNext {
                let ref = item.ref, column = ref.movieID != nil ? "movieID" : "episodeID"
                let online = try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM file_link l JOIN media_file f ON f.id = l.mediaFileID WHERE l.\(column) = ? AND \(scope.usable("f", requireOnline: true)))", arguments: [ref.id]) ?? true
                item.isOffline = !online
                if scope.hideOffline && item.isOffline { continue }
            }
            result.append(item)
            if result.count >= limit { break }
        }
        return result
    }

    // MARK: Daily picks

    static func dailyPicks(_ db: Database, count: Int, date: Date, scope: SourceScope = .all,
                           kind: DailyPicksKind = .all, excludeWatched: Bool = true, seedOffset: Int = 0) throws -> [LibraryItem] {
        guard count > 0 else { return [] }
        var scrapedPool: [MediaItemRef] = []
        var unscrapedPool: [MediaItemRef] = []

        if kind == .all || kind == .movies {
            let watchedClause = excludeWatched
                ? "AND NOT EXISTS (SELECT 1 FROM playback_state ps WHERE ps.profileID = \(profile) AND ps.movieID = m.id AND ps.isWatched = 1)"
                : ""
            let rows = try Row.fetchAll(db, sql: """
                SELECT m.id,
                       (m.tmdbID IS NOT NULL OR m.posterURL IS NOT NULL OR m.posterPath IS NOT NULL) AS scraped
                FROM movie m
                WHERE \(availableMovie(scope)) \(watchedClause)
                ORDER BY m.id
                """)
            for row in rows {
                let ref = MediaItemRef.movie(row["id"])
                if (row["scraped"] as Bool? ?? false) { scrapedPool.append(ref) } else { unscrapedPool.append(ref) }
            }
        }

        if kind == .all || kind == .shows {
            let watchedClause = excludeWatched
                ? """
                  AND EXISTS (
                      SELECT 1 FROM episode e
                      JOIN file_link l ON l.episodeID = e.id
                      JOIN media_file f ON f.id = l.mediaFileID
                      LEFT JOIN playback_state ps ON ps.episodeID = e.id AND ps.profileID = \(profile)
                      WHERE e.seriesID = s.id AND \(scope.usable("f")) AND IFNULL(ps.isWatched, 0) = 0
                  )
                  """
                : ""
            let rows = try Row.fetchAll(db, sql: """
                SELECT s.id,
                       (s.tmdbID IS NOT NULL OR s.tvmazeID IS NOT NULL OR s.posterURL IS NOT NULL OR s.posterPath IS NOT NULL) AS scraped
                FROM series s
                WHERE \(availableSeries(scope)) \(watchedClause)
                ORDER BY s.id
                """)
            for row in rows {
                let ref = MediaItemRef.series(row["id"])
                if (row["scraped"] as Bool? ?? false) { scrapedPool.append(ref) } else { unscrapedPool.append(ref) }
            }
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let y = c.year ?? 0
        let m = c.month ?? 0
        let d = c.day ?? 0
        let baseSeed = UInt64(y * 10_000 + m * 100 + d)
        let seed = seedOffset == 0 ? baseSeed : (baseSeed &+ UInt64(bitPattern: Int64(seedOffset)) &* 0x9E37_79B9_7F4A_7C15)
        var rng = SeededGenerator(seed: seed)
        scrapedPool.shuffle(using: &rng)
        unscrapedPool.shuffle(using: &rng)
        let picked = Array((scrapedPool + unscrapedPool).prefix(count))
        guard !picked.isEmpty else { return [] }

        let movies = try decorate(try Movie.filter(keys: picked.compactMap(\.movieID)).fetchAll(db), db, scope: scope)
        let series = try Self.series(db, order: .title, ids: picked.compactMap(\.seriesID), scope: scope, limit: nil)
        let movieByID = Dictionary(movies.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let seriesByID = Dictionary(series.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return picked.compactMap { ref in
            switch ref {
            case .movie(let id): movieByID[id].map(LibraryItem.movie)
            case .series(let id): seriesByID[id].map(LibraryItem.series)
            case .episode: nil
            }
        }
    }

    // MARK: Search

    static func search(_ db: Database, text: String, limit: Int, scope: SourceScope = .all) throws -> [SearchResult] {
        guard let match = SearchIndex.matchExpression(for: text) else { return [] }
        let needsFilter = !scope.isAll || scope.hideOffline
        let fetchLimit = needsFilter ? max(limit * 4, 200) : limit
        let rows = try Row.fetchAll(db, sql: """
            SELECT kind, itemID FROM search_index WHERE search_index MATCH ?
            ORDER BY bm25(search_index, 0, 0, 10.0, 5.0, 1.0) LIMIT ?
            """, arguments: [match, fetchLimit])
        var results: [SearchResult] = []
        for row in rows {
            if results.count >= limit { break }
            let kind: String = row["kind"]
            let id: Int64 = row["itemID"]
            if needsFilter {
                let sql = kind == "movie" ? "SELECT \(availableMovie(scope)) FROM movie m WHERE m.id = ?" : "SELECT \(availableSeries(scope)) FROM series s WHERE s.id = ?"
                guard try Bool.fetchOne(db, sql: sql, arguments: [id]) == true else { continue }
            }
            if kind == "movie", let m = try Movie.fetchOne(db, key: id) {
                results.append(SearchResult(kind: .movie, itemID: id, title: m.title, originalTitle: m.originalTitle,
                                            year: m.year, posterURL: m.posterURL, posterPath: m.posterPath))
            } else if kind == "series", let s = try Series.fetchOne(db, key: id) {
                results.append(SearchResult(kind: .series, itemID: id, title: s.title, originalTitle: s.originalTitle,
                                            year: s.year, posterURL: s.posterURL, posterPath: s.posterPath))
            }
        }
        return results
    }

    // MARK: Favorites / collections / playlists

    /// Favorites / collections / watchlist keep unavailable items in "全部"; a narrowed scope shows only its own.
    static func items(_ db: Database, refs: [MediaItemRef], scope: SourceScope = .all) throws -> [LibraryItem] {
        var movieQuery = "SELECT m.* FROM movie m WHERE m.id IN (\(refs.compactMap(\.movieID).map(String.init).joined(separator: ",")))"
        if !scope.isAll || scope.hideOffline { movieQuery += " AND \(availableMovie(scope))" }
        let movies = try decorate(try Movie.fetchAll(db, sql: movieQuery), db, scope: scope)
        let series = try Self.series(db, order: .title, ids: refs.compactMap(\.seriesID),
                                     includeUnavailable: scope.isAll && !scope.hideOffline, scope: scope, limit: nil)
        let movieByID = Dictionary(movies.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let seriesByID = Dictionary(series.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return refs.compactMap { ref in
            switch ref {
            case .movie(let id): movieByID[id].map(LibraryItem.movie)
            case .series(let id): seriesByID[id].map(LibraryItem.series)
            case .episode: nil
            }
        }
    }

    static func favorites(_ db: Database, scope: SourceScope = .all) throws -> [LibraryItem] {
        let favs = try Favorite.filter(LibraryStore.activeProfileFilter).filter(Column("episodeID") == nil).order(Column("createdAt").desc).fetchAll(db)
        return try items(db, refs: favs.compactMap(\.item), scope: scope)
    }

    static func collectionItems(_ db: Database, collectionID: Int64, sortOrder: CollectionSortOrder? = nil,
                                ascending: Bool = true, scope: SourceScope = .all) throws -> [LibraryItem] {
        let collection = try Collection.fetchOne(db, key: collectionID)
        let effectiveOrder = sortOrder ?? collection?.effectiveSortOrder ?? .manual
        let rows = try CollectionItem.filter(Column("collectionID") == collectionID)
            .order(Column("position"), Column("id")).fetchAll(db)
        let loaded = try items(db, refs: rows.compactMap(\.item), scope: scope)
        switch effectiveOrder {
        case .manual:
            return ascending ? loaded : loaded.reversed()
        case .releaseDate:
            return loaded.sorted { lhs, rhs in
                let lKey = releaseDateSortKey(for: lhs)
                let rKey = releaseDateSortKey(for: rhs)
                switch (lKey, rKey) {
                case let (l?, r?):
                    if l != r { return ascending ? (l < r) : (l > r) }
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                case (.none, .none):
                    break
                }
                let cmp = sortTitle(for: lhs).localizedCaseInsensitiveCompare(sortTitle(for: rhs))
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.id < rhs.id
            }
        case .title:
            return loaded.sorted { lhs, rhs in
                let cmp = sortTitle(for: lhs).localizedCaseInsensitiveCompare(sortTitle(for: rhs))
                if cmp != .orderedSame {
                    return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
                }
                return lhs.id < rhs.id
            }
        }
    }

    private static func releaseDateSortKey(for item: LibraryItem) -> String? {
        switch item {
        case .movie(let m):
            if let d = m.movie.releaseDate?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                return d
            }
            if let y = m.movie.year { return String(format: "%04d-12-31", y) }
            return nil
        case .series(let s):
            if let d = s.series.firstAirDate?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                return d
            }
            if let y = s.series.year { return String(format: "%04d-12-31", y) }
            return nil
        }
    }

    private static func sortTitle(for item: LibraryItem) -> String {
        switch item {
        case .movie(let m): m.movie.sortTitle
        case .series(let s): s.series.sortTitle
        }
    }

    static func playlistEntries(_ db: Database, playlistID: Int64) throws -> [PlaylistEntry] {
        guard try Playlist.filter(LibraryStore.activeProfileFilter).filter(key: playlistID).fetchCount(db) > 0 else { return [] }
        let items = try PlaylistItem.filter(Column("playlistID") == playlistID)
            .order(Column("position"), Column("id")).fetchAll(db)
        return try playlistEntries(db, items: items)
    }

    /// Batch version for the playlist index and detail page: one fetch each for movies, episodes,
    /// series, playback states, file tech and favourites, no matter how many entries there are.
    static func playlistEntries(_ db: Database, items: [PlaylistItem]) throws -> [PlaylistEntry] {
        guard !items.isEmpty else { return [] }
        let movieIDs = items.compactMap(\.movieID)
        let episodeIDs = items.compactMap(\.episodeID)

        var movies: [Int64: Movie] = [:]
        if !movieIDs.isEmpty {
            movies = Dictionary(try Movie.filter(keys: movieIDs).fetchAll(db).map { ($0.id!, $0) },
                                uniquingKeysWith: { a, _ in a })
        }
        var episodes: [Int64: Episode] = [:]
        if !episodeIDs.isEmpty {
            episodes = Dictionary(try Episode.filter(keys: episodeIDs).fetchAll(db).map { ($0.id!, $0) },
                                  uniquingKeysWith: { a, _ in a })
        }
        var series: [Int64: Series] = [:]
        let seriesIDs = Set(episodes.values.map(\.seriesID))
        if !seriesIDs.isEmpty {
            series = Dictionary(try Series.filter(keys: Array(seriesIDs)).fetchAll(db).map { ($0.id!, $0) },
                                uniquingKeysWith: { a, _ in a })
        }

        let movieIDList = movieIDs.map(String.init).joined(separator: ",")
        let episodeIDList = episodeIDs.map(String.init).joined(separator: ",")

        // Playback progress / watched state / last played time.
        var stateClauses: [String] = []
        if !movieIDs.isEmpty { stateClauses.append("movieID IN (\(movieIDList))") }
        if !episodeIDs.isEmpty { stateClauses.append("episodeID IN (\(episodeIDList))") }
        var stateByRef: [MediaItemRef: PlaybackState] = [:]
        if !stateClauses.isEmpty {
            let states = try PlaybackState.fetchAll(db, sql: "SELECT * FROM playback_state WHERE profileID = \(profile) AND "
                + "(" + stateClauses.joined(separator: " OR ") + ")")
            for state in states {
                if let movieID = state.movieID { stateByRef[.movie(movieID)] = state }
                if let episodeID = state.episodeID { stateByRef[.episode(episodeID)] = state }
            }
        }

        // Best file across enabled sources: present / online / duration / dimensions / HDR.
        var fileClauses: [String] = []
        if !movieIDs.isEmpty { fileClauses.append("l.movieID IN (\(movieIDList))") }
        if !episodeIDs.isEmpty { fileClauses.append("l.episodeID IN (\(episodeIDList))") }
        var techByRef: [MediaItemRef: PlaylistFileTech] = [:]
        if !fileClauses.isEmpty {
            let rows = try Row.fetchAll(db, sql: """
                SELECT l.movieID AS movieID, l.episodeID AS episodeID,
                       SUM(CASE WHEN f.isMissing = 0 AND src.isEnabled = 1 THEN 1 ELSE 0 END) AS present,
                       MAX(CASE WHEN f.isMissing = 0 AND src.isEnabled = 1 AND src.isOnline = 1 THEN 1 ELSE 0 END) AS online,
                       MAX(f.duration) AS duration, MAX(f.width) AS width, MAX(f.height) AS height,
                       MAX(CASE f.hdrType WHEN 'dolbyvision' THEN 4 WHEN 'hdr10plus' THEN 3 WHEN 'hdr10' THEN 2
                                          WHEN 'hlg' THEN 1 ELSE 0 END) AS hdr
                FROM file_link l JOIN media_file f ON f.id = l.mediaFileID
                JOIN source src ON src.id = f.sourceID
                WHERE \(fileClauses.joined(separator: " OR "))
                GROUP BY l.movieID, l.episodeID
                """)
            for row in rows {
                let present: Int64 = row["present"] ?? 0
                let online: Int64 = row["online"] ?? 0
                let hdr: Int64 = row["hdr"] ?? 0
                let tech = PlaylistFileTech(present: present > 0, online: online > 0,
                                            duration: row["duration"] as Double?,
                                            width: row["width"] as Int?, height: row["height"] as Int?,
                                            hdrRank: Int(hdr))
                if let movieID: Int64 = row["movieID"] { techByRef[.movie(movieID)] = tech }
                if let episodeID: Int64 = row["episodeID"] { techByRef[.episode(episodeID)] = tech }
            }
        }

        // Favourite state, for the context menu's star toggle.
        var favoriteClauses: [String] = []
        if !movieIDs.isEmpty { favoriteClauses.append("movieID IN (\(movieIDList))") }
        if !episodeIDs.isEmpty { favoriteClauses.append("episodeID IN (\(episodeIDList))") }
        var favoriteRefs = Set<MediaItemRef>()
        if !favoriteClauses.isEmpty {
            let rows = try Favorite.fetchAll(db, sql: "SELECT * FROM favorite WHERE profileID = \(profile) AND "
                + "(" + favoriteClauses.joined(separator: " OR ") + ")")
            favoriteRefs = Set(rows.compactMap(\.item))
        }

        let hdrByRank: [HDRType] = [.sdr, .hlg, .hdr10, .hdr10Plus, .dolbyVision]
        return items.compactMap { item in
            let ref: MediaItemRef
            let title: String
            let subtitle: String?
            let posterURL: String?
            let posterPath: String?
            let stillURL: String?
            let backdropURL: String?
            let backdropPath: String?
            let overview: String?
            let runtime: Int?
            let seriesID: Int64?
            let seriesTitle: String?
            let episodeCode: String?

            if let movieID = item.movieID, let movie = movies[movieID] {
                ref = .movie(movieID)
                title = movie.title
                subtitle = movie.year.map(String.init)
                posterURL = movie.posterURL
                posterPath = movie.posterPath
                stillURL = nil
                backdropURL = movie.backdropURL
                backdropPath = movie.backdropPath
                overview = movie.overview
                runtime = movie.runtime
                seriesID = nil
                seriesTitle = nil
                episodeCode = nil
            } else if let episodeID = item.episodeID, let episode = episodes[episodeID],
                      let show = series[episode.seriesID] {
                ref = .episode(episodeID)
                title = episode.title ?? episode.code
                subtitle = "\(show.title) · \(episode.code)"
                posterURL = show.posterURL
                posterPath = show.posterPath
                stillURL = episode.stillURL
                backdropURL = show.backdropURL
                backdropPath = show.backdropPath
                overview = episode.overview
                runtime = episode.runtime
                seriesID = show.id
                seriesTitle = show.title
                episodeCode = episode.code
            } else {
                return nil
            }

            let state = stateByRef[ref]
            let tech = techByRef[ref]
            return PlaylistEntry(
                item: item, ref: ref, title: title, subtitle: subtitle,
                posterURL: posterURL, posterPath: posterPath, stillURL: stillURL,
                backdropURL: backdropURL, backdropPath: backdropPath,
                overview: overview, runtime: runtime, seriesID: seriesID,
                seriesTitle: seriesTitle, episodeCode: episodeCode,
                position: state?.position ?? 0,
                duration: state?.duration ?? tech?.duration,
                isWatched: state?.isWatched ?? false,
                isAvailable: tech?.present ?? false,
                isOffline: (tech?.present ?? false) && !(tech?.online ?? false),
                isFavorite: favoriteRefs.contains(ref),
                lastPlayedAt: state?.lastPlayedAt,
                width: tech?.width, height: tech?.height,
                hdrRaw: tech.map { hdrByRank[min(max($0.hdrRank, 0), 4)].rawValue })
        }
    }

    /// Index page: every playlist with counts, total duration and up to three artwork previews.
    static func playlistSummaries(_ db: Database) throws -> [PlaylistSummary] {
        let playlists = try Playlist.filter(LibraryStore.activeProfileFilter).order(Column("name").collating(.localizedCaseInsensitiveCompare)).fetchAll(db)
        guard !playlists.isEmpty else { return [] }
        let items = try PlaylistItem.order(Column("playlistID"), Column("position"), Column("id")).fetchAll(db)
        var grouped: [Int64: [PlaylistItem]] = [:]
        for item in items { grouped[item.playlistID, default: []].append(item) }

        return try playlists.map { playlist in
            let list = try playlistEntries(db, items: grouped[playlist.id ?? -1] ?? [])
            let inProgress = list.filter(\.isInProgress).sorted {
                let a = $0.lastPlayedAt ?? .distantPast
                let b = $1.lastPlayedAt ?? .distantPast
                return a == b ? $0.item.position < $1.item.position : a > b
            }
            let rest = list.filter { !$0.isInProgress }
            let durations = list.compactMap(\.duration)
            let total = durations.isEmpty ? nil : durations.reduce(0, +)
            return PlaylistSummary(playlist: playlist, entryCount: list.count,
                                   inProgressCount: inProgress.count,
                                   totalDuration: total,
                                   previews: Array((inProgress + rest).prefix(3)))
        }
    }

    private struct PlaylistFileTech {
        var present: Bool
        var online: Bool
        var duration: Double?
        var width: Int?
        var height: Int?
        var hdrRank: Int
    }

    private static func unidentifiedFilesWhereSQL(scope: SourceScope) -> String {
        """
        \(scope.usable("f"))
        AND (
            (l.movieID IS NOT NULL
             AND (m.metadataSource IS NULL OR m.metadataSource = '' OR m.metadataSource = 'filename')
             AND m.isLocked = 0 AND m.posterURL IS NULL AND m.overview IS NULL
             AND NOT EXISTS (SELECT 1 FROM server_binding sb WHERE sb.movieID = m.id))
            OR
            (l.episodeID IS NOT NULL
             AND (s.metadataSource IS NULL OR s.metadataSource = '' OR s.metadataSource = 'filename')
             AND s.isLocked = 0 AND s.posterURL IS NULL AND s.overview IS NULL
             AND NOT EXISTS (SELECT 1 FROM server_binding sb WHERE sb.seriesID = s.id))
            OR
            (l.id IS NULL
             AND NOT EXISTS (SELECT 1 FROM extra x WHERE x.mediaFileID = f.id)
             AND NOT EXISTS (SELECT 1 FROM server_binding sb WHERE sb.mediaFileID = f.id))
        )
        """
    }

    static func unidentifiedFiles(_ db: Database, scope: SourceScope = .all) throws -> [UnidentifiedFileItem] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT f.*,
                   src.name AS ffSourceName, src.kind AS ffSourceKind, src.isOnline AS ffSourceOnline,
                   l.movieID AS ffMovieID, m.title AS ffMovieTitle,
                   e.id AS ffEpisodeID, e.seriesID AS ffSeriesID, s.title AS ffSeriesTitle,
                   e.seasonNumber AS ffSeasonNumber, e.episodeNumber AS ffEpisodeNumber
            FROM media_file f
            JOIN source src ON src.id = f.sourceID
            LEFT JOIN file_link l ON l.mediaFileID = f.id
            LEFT JOIN movie m ON m.id = l.movieID
            LEFT JOIN episode e ON e.id = l.episodeID
            LEFT JOIN series s ON s.id = e.seriesID
            WHERE \(unidentifiedFilesWhereSQL(scope: scope))
            ORDER BY src.name, f.path, l.isPrimary DESC, e.seasonNumber ASC, e.episodeNumber ASC, l.id ASC
            """)
        var seen = Set<Int64>()
        var out: [UnidentifiedFileItem] = []
        for row in rows {
            let file = try MediaFile(row: row)
            guard let fid = file.id, seen.insert(fid).inserted else { continue }
            let sourceName: String = row["ffSourceName"] ?? ""
            let sourceKind = (row["ffSourceKind"] as String?).flatMap(SourceKind.init(rawValue:)) ?? .other
            let isOnline: Bool = row["ffSourceOnline"] ?? true
            let movieID: Int64? = row["ffMovieID"]
            let episodeID: Int64? = row["ffEpisodeID"]
            let seriesID: Int64? = row["ffSeriesID"]
            let targetRef: MediaItemRef? = movieID.map(MediaItemRef.movie) ?? seriesID.map(MediaItemRef.series)
            let itemRef: MediaItemRef? = movieID.map(MediaItemRef.movie) ?? episodeID.map(MediaItemRef.episode)
            let linkedTitle: String? = (row["ffMovieTitle"] as String?) ?? (row["ffSeriesTitle"] as String?)
            out.append(UnidentifiedFileItem(
                file: file,
                sourceName: sourceName,
                sourceKind: sourceKind,
                isOffline: !isOnline,
                targetRef: targetRef,
                itemRef: itemRef,
                linkedTitle: linkedTitle,
                seasonNumber: row["ffSeasonNumber"],
                episodeNumber: row["ffEpisodeNumber"]
            ))
        }
        return out
    }

    static func counts(_ db: Database) throws -> LibraryCounts {
        let unidentified = try Int.fetchOne(db, sql: """
            SELECT COUNT(DISTINCT f.id)
            FROM media_file f
            JOIN source src ON src.id = f.sourceID
            LEFT JOIN file_link l ON l.mediaFileID = f.id
            LEFT JOIN movie m ON m.id = l.movieID
            LEFT JOIN episode e ON e.id = l.episodeID
            LEFT JOIN series s ON s.id = e.seriesID
            WHERE \(unidentifiedFilesWhereSQL(scope: .all))
            """) ?? 0
        return LibraryCounts(
            movies: try Movie.fetchCount(db),
            series: try Series.fetchCount(db),
            episodes: try Episode.fetchCount(db),
            extras: try Extra.fetchCount(db),
            files: try MediaFile.fetchCount(db),
            missingFiles: try MediaFile.filter(Column("isMissing") == true).fetchCount(db),
            unidentifiedFiles: unidentified)
    }
}

/// SplitMix64: deterministic, seedable.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
