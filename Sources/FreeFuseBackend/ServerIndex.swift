import Foundation
import GRDB
import MediaLibrary
import MediaSources

struct ServerBinding: Sendable {
    let connectionID: UUID
    let itemID: String
    let versionID: String
}

extension FreeFuseBackend {
    func serverBinding(fileID: Int64) async throws -> ServerBinding? {
        try await database.reader.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM server_binding WHERE mediaFileID = ?", arguments: [fileID]),
                  let id = UUID(uuidString: row["connectionID"]) else { return nil }
            return ServerBinding(connectionID: id, itemID: row["itemID"], versionID: row["versionID"])
        }
    }

    /// The library movie / episode a server item was synced into (Direct Mode browse → all copies across sources).
    public func libraryItem(connectionID: UUID, serverItemID: String) async throws -> MediaItemRef? {
        try await database.reader.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT movieID, episodeID FROM server_binding WHERE connectionID = ? AND itemID = ? AND (movieID IS NOT NULL OR episodeID IS NOT NULL) LIMIT 1",
                                             arguments: [connectionID.uuidString, serverItemID]) else { return nil }
            if let m: Int64 = row["movieID"] { return .movie(m) }
            if let e: Int64 = row["episodeID"] { return .episode(e) }
            return nil
        }
    }

    func synchronizeServer(_ config: SourceConfiguration, onlyLibraryIDs: Set<String>? = nil) async throws -> ScanSummary {
        let server = try await server(connectionID: config.id)
        // Library Mode: the libraries the user picked. Direct Mode (light sync): every video library.
        // Each library confirms its own missing items, so syncing a subset is safe.
        let libraries = try await server.libraries().filter { library in
            (onlyLibraryIDs?.contains(library.id) ?? true)
                && (config.isFullLibraryMode ? config.indexing?.selectedLibraryIDs?.contains(library.id) ?? true : library.kind != .music)
        }
        var summary = ScanSummary()
        for library in libraries {
            try Task.checkCancellation()
            var items: [ServerItem] = []; var seen = Set<String>(); var offset = 0
            var isComplete = false
            var authoritativeComplete = false
            var sawPartialDuplicatePage = false
            while true {
                let page = try await server.itemsPage(in: library, offset: offset, limit: 200)
                if page.items.isEmpty {
                    guard page.isComplete else { throw BackendError.invalidResource }
                    isComplete = true
                    authoritativeComplete = page.authoritativeComplete
                    break
                }
                let fresh = page.items.filter { seen.insert($0.id).inserted }
                guard !fresh.isEmpty else { throw BackendError.invalidResource } // Server ignored pagination; don't confirm deletion.
                if fresh.count < page.items.count {
                    sawPartialDuplicatePage = true
                }
                items += fresh
                if page.isComplete {
                    isComplete = true
                    authoritativeComplete = page.authoritativeComplete
                    break
                }
                guard let next = page.nextOffset, next > offset else { throw BackendError.invalidResource }
                offset = next
            }
            guard isComplete else { throw BackendError.invalidResource }
            var sublistsAuthoritative = true
            var expanded: [ServerItem] = []
            for item in items {
                try Task.checkCancellation()
                if item.kind == .show {
                    let seasonsResult = try await server.seasonsResult(ofShow: item.id)
                    let episodesResult = try await server.episodesResult(ofShow: item.id, season: nil)
                    if !seasonsResult.authoritativeComplete || !episodesResult.authoritativeComplete {
                        sublistsAuthoritative = false
                    }
                    let seasons = seasonsResult.items
                    let episodes = episodesResult.items
                    var show = item
                    show.title = Self.recoveredShowTitle(item.title, episodePaths: episodes.flatMap { $0.versions.compactMap(\.path) })
                    if show.title != item.title { show.sortTitle = nil }
                    expanded.append(show)
                    for var season in seasons { season.seriesID = item.id; expanded.append(season) }
                    for var episode in episodes {
                        episode.seriesID = item.id
                        var full = episode.versions.isEmpty ? try await server.item(id: episode.id) : episode
                        if full.seriesID == nil { full.seriesID = item.id }
                        if !full.versionsAuthoritative { sublistsAuthoritative = false }
                        expanded.append(full)
                    }
                } else if item.isPlayable {
                    let full = item.versions.isEmpty ? try await server.item(id: item.id) : item
                    if !full.versionsAuthoritative { sublistsAuthoritative = false }
                    // Servers without online metadata list "Extras/Featurettes" clips as movies; the local scanner treats them as extras.
                    if item.kind == .movie, let path = full.versions.first?.path, FilenameParser.parse(path: path).kind == .extra { continue }
                    expanded.append(full)
                }
            }
            let canConfirmMissing = authoritativeComplete && !sawPartialDuplicatePage && sublistsAuthoritative
            try Task.checkCancellation()
            let sourceID = try await librarySource(config: config, libraryID: library.id, name: library.name)
            let snapshot = expanded
            let changed = try await database.writer.write { db -> ScanSummary in
                var result = ScanSummary()
                var present = Set<Int64>(); var shows: [String: Int64] = [:]; var ownedShows = Set<Int64>()
                for item in snapshot {
                    let posterURL = Self.indexedArtwork(item.posterURL, id: item.id, asset: .poster, config: config)
                    let backdropURL = Self.indexedArtwork(item.backdropURL, id: item.id, asset: .backdrop, config: config)
                    let old = try Row.fetchOne(db, sql: "SELECT * FROM server_binding WHERE connectionID = ? AND libraryID = ? AND itemID = ? LIMIT 1",
                        arguments: [config.id.uuidString, library.id, item.id])
                    var movieID: Int64?, seriesID: Int64?, episodeID: Int64?
                    var ownsMetadata = true
                    if item.kind == .show {
                        let existingID: Int64? = old?["seriesID"]
                        var series = try existingID.flatMap { try Series.fetchOne(db, key: $0) }
                        if series == nil, let tmdb = item.tmdbID { series = try Series.filter(Column("tmdbID") == tmdb).fetchOne(db) }
                        if series == nil, let imdb = item.imdbID { series = try Series.filter(Column("imdbID") == imdb).fetchOne(db) }
                        // Infuse-style merge: the same show from a local share / another server becomes one item with more files.
                        if series == nil || series!.matchKey.hasPrefix("server:") {
                            if let other = try Self.titleMatch(Series.self, title: item.title, year: item.year, in: db), other.id != series?.id { series = other }
                        }
                        if series == nil { series = Series(title: item.title, matchKey: "server:\(config.id):\(item.id)"); result.newSeriesIDs.append(-1) }
                        ownsMetadata = Self.serverOwnsMetadata(series!.metadataSource, isLocked: series!.isLocked, matchKey: series!.matchKey)
                        if ownsMetadata {
                            series!.sortTitle = item.sortTitle ?? TitleNormalizer.sortTitle(item.title)
                            series!.rating = item.rating
                            if series!.posterURL != posterURL { series!.posterPath = nil }
                            series!.title = item.title; series!.overview = item.overview; series!.year = item.year
                            series!.posterURL = posterURL; series!.backdropURL = backdropURL
                            series!.metadataSource = "server"; series!.metadataUpdatedAt = Date()
                        }
                        else if !series!.isLocked {
                            // Keep the local title; only fill gaps from the server.
                            series!.overview = series!.overview ?? item.overview; series!.year = series!.year ?? item.year
                            series!.rating = series!.rating ?? item.rating
                            if series!.posterURL == nil && series!.posterPath == nil { series!.posterURL = posterURL }
                            if series!.backdropURL == nil { series!.backdropURL = backdropURL }
                        }
                        series!.tmdbID = series!.tmdbID ?? item.tmdbID; series!.imdbID = series!.imdbID ?? item.imdbID
                        if series!.id == nil { series = try series!.insertAndFetch(db); result.newSeriesIDs[result.newSeriesIDs.count - 1] = series!.id! }
                        else { try series!.update(db) }
                        seriesID = series!.id!; shows[item.id] = seriesID; if ownsMetadata { ownedShows.insert(seriesID!) }
                        try SearchIndex.update(seriesID: seriesID!, in: db)
                    } else if item.kind == .season {
                        guard let show = item.seriesID.flatMap({ shows[$0] }), let number = item.seasonNumber else { continue }
                        if try Season.filter(Column("seriesID") == show && Column("seasonNumber") == number).fetchOne(db) == nil {
                            try Season(seriesID: show, seasonNumber: number, title: item.title, posterURL: posterURL).insert(db)
                        }
                        continue
                    } else if item.kind == .episode {
                        let parsed = FilenameParser.parse(path: item.versions.first?.path ?? item.title)
                        guard let show = item.seriesID.flatMap({ shows[$0] }), let seasonNumber = item.seasonNumber ?? parsed.season, let episodeNumber = item.episodeNumber ?? parsed.episode else {
                            let oldFiles = try Int64.fetchAll(db, sql: "SELECT mediaFileID FROM server_binding WHERE connectionID = ? AND itemID = ? AND mediaFileID IS NOT NULL", arguments: [config.id.uuidString, item.id])
                            present.formUnion(oldFiles)
                            result.errors.append("server item has no usable episode numbering: " + item.id)
                            continue
                        }
                        let season = try Season.filter(Column("seriesID") == show && Column("seasonNumber") == seasonNumber).fetchOne(db)
                            ?? Season(seriesID: show, seasonNumber: seasonNumber).insertAndFetch(db)
                        var episode = try Episode.filter(Column("seriesID") == show && Column("seasonNumber") == seasonNumber && Column("episodeNumber") == episodeNumber).fetchOne(db)
                            ?? Episode(seriesID: show, seasonID: season.id!, seasonNumber: seasonNumber, episodeNumber: episodeNumber)
                        // Offline servers name episodes after the file ("Show.S01E01.1080p…"); that is not a title.
                        let fileStem = ((item.versions.first?.path ?? "") as NSString).lastPathComponent
                        let usableTitle = item.title == (fileStem as NSString).deletingPathExtension || item.title == fileStem ? nil : item.title
                        if episode.id == nil || ownedShows.contains(show) {
                            episode.title = usableTitle ?? parsed.episodeTitle ?? episode.title; episode.overview = item.overview
                            episode.stillURL = posterURL
                        } else {
                            episode.title = episode.title ?? usableTitle; episode.overview = episode.overview ?? item.overview
                            episode.stillURL = episode.stillURL ?? posterURL
                        }
                        if episode.id == nil { episode = try episode.insertAndFetch(db) } else { try episode.update(db) }
                        episodeID = episode.id
                    } else if item.isPlayable {
                        let existingID: Int64? = old?["movieID"]
                        var movie = try existingID.flatMap { try Movie.fetchOne(db, key: $0) }
                        if movie == nil, let tmdb = item.tmdbID { movie = try Movie.filter(Column("tmdbID") == tmdb).fetchOne(db) }
                        if movie == nil, let imdb = item.imdbID { movie = try Movie.filter(Column("imdbID") == imdb).fetchOne(db) }
                        if movie == nil || movie!.matchKey.hasPrefix("server:") {
                            if let other = try Self.titleMatch(Movie.self, title: item.title, year: item.year, in: db), other.id != movie?.id { movie = other }
                        }
                        if movie == nil { movie = Movie(title: item.title, matchKey: "server:\(config.id):\(item.id)"); result.newMovieIDs.append(-1) }
                        ownsMetadata = Self.serverOwnsMetadata(movie!.metadataSource, isLocked: movie!.isLocked, matchKey: movie!.matchKey)
                        if ownsMetadata {
                            movie!.sortTitle = item.sortTitle ?? TitleNormalizer.sortTitle(item.title)
                            if movie!.posterURL != posterURL { movie!.posterPath = nil }
                            movie!.title = item.title; movie!.overview = item.overview; movie!.year = item.year; movie!.rating = item.rating
                            movie!.posterURL = posterURL; movie!.backdropURL = backdropURL
                            movie!.metadataSource = "server"; movie!.metadataUpdatedAt = Date()
                        }
                        else if !movie!.isLocked {
                            movie!.overview = movie!.overview ?? item.overview; movie!.year = movie!.year ?? item.year
                            movie!.rating = movie!.rating ?? item.rating
                            if movie!.posterURL == nil && movie!.posterPath == nil { movie!.posterURL = posterURL }
                            if movie!.backdropURL == nil { movie!.backdropURL = backdropURL }
                        }
                        movie!.tmdbID = movie!.tmdbID ?? item.tmdbID; movie!.imdbID = movie!.imdbID ?? item.imdbID
                        if movie!.id == nil { movie = try movie!.insertAndFetch(db); result.newMovieIDs[result.newMovieIDs.count - 1] = movie!.id! }
                        else { try movie!.update(db) }
                        movieID = movie!.id!
                        try SearchIndex.update(movieID: movieID!, in: db)
                    } else { continue }
                    if ownsMetadata, let target = movieID ?? seriesID {
                        let table = movieID != nil ? "movie_genre" : "series_genre"
                        let column = movieID != nil ? "movieID" : "seriesID"
                        try db.execute(sql: "DELETE FROM \(table) WHERE \(column) = ?", arguments: [target])
                        for name in Set(item.genres) {
                            let genre = try Genre.filter(Column("name") == name).fetchOne(db) ?? Genre(name: name).insertAndFetch(db)
                            try db.execute(sql: "INSERT OR IGNORE INTO \(table) (\(column), genreID) VALUES (?, ?)", arguments: [target, genre.id!])
                        }
                    }
                    if item.kind == .show {
                        try Self.bind(db, connection: config.id, library: library.id, item: item.id, version: "", file: nil, movie: nil, series: seriesID, episode: nil)
                        continue
                    }
                    let versions = item.versions.isEmpty ? [ServerMediaVersion(id: "")] : item.versions
                    for version in versions {
                        let path = "\(item.id)/\(version.id)"
                        var file = try MediaFile.filter(Column("sourceID") == sourceID && Column("path") == path).fetchOne(db)
                            ?? MediaFile(sourceID: sourceID, path: path, url: resourceURL(connection: config.id, path: path).absoluteString,
                                fileName: item.title, size: version.size ?? -1, modifiedAt: Date(timeIntervalSince1970: 0))
                        let added = file.id == nil
                        file.duration = item.duration; file.width = version.width; file.height = version.height
                        file.videoCodec = version.videoCodec; file.audioCodec = version.audioCodec; file.container = version.container
                        file.isMissing = false; file.probedAt = Date()
                        if added { file = try file.insertAndFetch(db); result.added += 1 } else { try file.update(db); result.updated += 1 }
                        present.insert(file.id!)
                        if var link = try FileLink.filter(Column("mediaFileID") == file.id!).fetchOne(db) {
                            // Re-point after a merge so the server copy shows up as a version of the shared item.
                            if link.movieID != movieID || link.episodeID != episodeID { link.movieID = movieID; link.episodeID = episodeID; try link.update(db) }
                        } else {
                            try FileLink(mediaFileID: file.id!, movieID: movieID, episodeID: episodeID, versionLabel: version.label).insert(db)
                        }
                        try Self.bind(db, connection: config.id, library: library.id, item: item.id, version: version.id, file: file.id, movie: movieID, series: nil, episode: episodeID)
                    }
                    let pending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM pending_playback WHERE connectionID = ? AND itemID = ?", arguments: [config.id.uuidString, item.id]) ?? 0
                    if pending == 0 {
                        let column = movieID != nil ? "movieID" : "episodeID"; let id = movieID ?? episodeID!
                        var state = try PlaybackState.filter(Column("profileID") == LibraryProfile.defaultID && Column(column) == id).fetchOne(db)
                            ?? PlaybackState(movieID: movieID, episodeID: episodeID)
                        state.position = item.isPlayed ? 0 : item.playbackPosition; state.isWatched = item.isPlayed; state.playCount = item.playCount
                        try state.save(db)
                    }
                }
                if canConfirmMissing {
                    for var file in try MediaFile.filter(Column("sourceID") == sourceID && Column("isMissing") == false).fetchAll(db) where !present.contains(file.id!) {
                        file.isMissing = true; try file.update(db); result.missing += 1
                    }
                    // Drop this server's own items left empty by a merge (no files, no episodes with files).
                    let prefix = "server:\(config.id):%"
                    try db.execute(sql: "DELETE FROM episode WHERE seriesID IN (SELECT id FROM series WHERE matchKey LIKE ?) AND id NOT IN (SELECT episodeID FROM file_link WHERE episodeID IS NOT NULL)", arguments: [prefix])
                    try db.execute(sql: "DELETE FROM series WHERE matchKey LIKE ? AND id NOT IN (SELECT seriesID FROM episode)", arguments: [prefix])
                    try db.execute(sql: "DELETE FROM movie WHERE matchKey LIKE ? AND id NOT IN (SELECT l.movieID FROM file_link l JOIN media_file f ON f.id = l.mediaFileID WHERE l.movieID IS NOT NULL AND f.isMissing = 0)", arguments: [prefix])
                }
                result.filesFound = present.count
                return result
            }
            summary.filesFound += changed.filesFound; summary.added += changed.added; summary.updated += changed.updated; summary.missing += changed.missing
            summary.errors += changed.errors
            summary.newMovieIDs += changed.newMovieIDs; summary.newSeriesIDs += changed.newSeriesIDs
        }
        do { try await synchronizeGroups(connectionID: config.id, server: server) }
        catch { summary.errors.append("server group sync: " + String(describing: type(of: error))) }
        return summary
    }

    private static func bind(_ db: Database, connection: UUID, library: String, item: String, version: String,
                             file: Int64?, movie: Int64?, series: Int64?, episode: Int64?) throws {
        try db.execute(sql: "INSERT OR REPLACE INTO server_binding (connectionID, libraryID, itemID, versionID, mediaFileID, movieID, seriesID, episodeID) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            arguments: [connection.uuidString, library, item, version, file, movie, series, episode])
    }

    /// Server metadata only replaces weaker data: never locked items or ones matched online (TVmaze/TMDB/NFO).
    static func serverOwnsMetadata(_ source: String?, isLocked: Bool, matchKey: String = "server:") -> Bool {
        guard !isLocked else { return false }
        // Items the local scanner created keep their own metadata; the server only fills gaps (see callers).
        guard matchKey.hasPrefix("server:") else { return false }
        return source == nil || source == "server"
    }

    /// Normalized title(+year) lookup, the same key the local scanner uses for its items.
    static func titleMatch<T: FetchableRecord & TableRecord>(_ type: T.Type, title: String, year: Int?, in db: Database) throws -> T? {
        if let year, let hit = try T.filter(Column("matchKey") == TitleNormalizer.matchKey(title: title, year: year)).fetchOne(db) { return hit }
        if let hit = try T.filter(Column("matchKey") == TitleNormalizer.matchKey(title: title, year: nil)).fetchOne(db) { return hit }
        // Items whose year was filled in later keep their original key; compare normalized titles directly.
        let bare = TitleNormalizer.matchKey(title: title, year: nil)
        let rows = try T.filter(sql: "year IS NULL OR year = ?", arguments: [year]).fetchAll(db)
        return rows.first { row in
            guard let r = row as? any TitledRecord else { return false }
            return TitleNormalizer.matchKey(title: r.recordTitle, year: nil) == bare
        }
    }

    /// Servers without online metadata sometimes name a show after its season folder ("第1季", "Season 1").
    /// Recover the show folder name from an episode path in that case.
    static func recoveredShowTitle(_ title: String, episodePaths: [String]) -> String {
        let seasonLike = try! Regex(#"^(?i)(season\s*\d+|s\d{1,2}|specials|第\s*[0-9一二三四五六七八九十]+\s*季)$"#)
        guard title.trimmingCharacters(in: .whitespaces).wholeMatch(of: seasonLike) != nil else { return title }
        for path in episodePaths {
            let parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init)
            guard let i = parts.lastIndex(where: { $0.trimmingCharacters(in: .whitespaces).wholeMatch(of: seasonLike) != nil }), i > 0 else { continue }
            return parts[i - 1]
        }
        return title
    }

    static func indexedArtwork(_ url: URL?, id: String, asset: ServerArtworkReference.Asset,
                               config: SourceConfiguration) -> String? {
        guard let url else { return nil }
        if config.proxy != nil {
            return ServerArtworkReference.item(id, asset: asset, connectionID: config.id)?.absoluteString
        }
        return safeURL(url)
    }

    static func safeURL(_ url: URL?) -> String? {
        guard let url else { return nil }
        return SourceRegistry.strippingSensitiveQueryParameters(from: url)?.absoluteString
    }
}

protocol TitledRecord { var recordTitle: String { get } }
extension Movie: TitledRecord { var recordTitle: String { title } }
extension Series: TitledRecord { var recordTitle: String { title } }
