import Foundation
import GRDB

/// Turns parsed files into movie / series / episode / extra rows.
enum LibraryLinker {
    struct Result {
        var movieIDs: Set<Int64> = []
        var seriesIDs: Set<Int64> = []
        var createdEpisodeSeriesIDs: Set<Int64> = []
    }

    /// Links a file that has no link yet. Returns the works it touched.
    @discardableResult
    static func link(file: MediaFile, parsed: ParsedMedia, in db: Database) throws -> Result {
        guard let fileID = file.id else { return Result() }
        var result = Result()
        switch parsed.kind {
        case .movie:
            let movie = try findOrCreateMovie(parsed, in: db)
            guard let movieID = movie.id else { break }
            let hasPrimary = try FileLink.filter(Column("movieID") == movieID).fetchCount(db) > 0
            try FileLink(mediaFileID: fileID, movieID: movieID,
                             versionLabel: parsed.versionLabel ?? file.derivedVersionLabel,
                             isPrimary: !hasPrimary).insert(db, onConflict: .ignore)
            result.movieIDs.insert(movieID)

        case .episode:
            let series = try findOrCreateSeries(title: parsed.title, year: parsed.year, tmdbID: parsed.tmdbID,
                                                imdbID: parsed.imdbID, in: db)
            guard let seriesID = series.id else { break }
            let seasonNumber = parsed.season ?? 1
            let season = try findOrCreateSeason(seriesID: seriesID, number: seasonNumber, in: db)
            for number in parsed.episodes {
                let (episode, created) = try findOrCreateEpisode(seriesID: seriesID, season: season, number: number,
                                                                 title: parsed.episodes.count == 1 ? parsed.episodeTitle : nil,
                                                                 airDate: parsed.episodes.count == 1 ? parsed.airDate : nil,
                                                                 in: db)
                if created { result.createdEpisodeSeriesIDs.insert(seriesID) }
                guard let episodeID = episode.id else { continue }
                let hasPrimary = try FileLink.filter(Column("episodeID") == episodeID).fetchCount(db) > 0
                try FileLink(mediaFileID: fileID, episodeID: episodeID,
                                 versionLabel: parsed.versionLabel ?? file.derivedVersionLabel,
                                 isPrimary: !hasPrimary).insert(db, onConflict: .ignore)
            }
            result.seriesIDs.insert(seriesID)

        case .extra:
            var movieID: Int64?
            var seriesID: Int64?
            if let owner = parsed.ownerTitle, !owner.isEmpty {
                if parsed.ownerIsSeries {
                    seriesID = try findSeries(title: owner, year: parsed.ownerYear, tmdbID: nil, imdbID: nil, in: db)?.id
                } else if let movie = try findMovie(title: owner, year: parsed.ownerYear, tmdbID: parsed.tmdbID,
                                                     imdbID: parsed.imdbID, in: db) {
                    movieID = movie.id
                } else {
                    seriesID = try findSeries(title: owner, year: parsed.ownerYear, tmdbID: nil, imdbID: nil, in: db)?.id
                }
            }
            try Extra(mediaFileID: fileID, movieID: movieID, seriesID: seriesID,
                          title: parsed.title.isEmpty ? file.fileName : parsed.title,
                          kind: parsed.extraKind ?? .other).insert(db, onConflict: .ignore)
        }
        return result
    }

    // MARK: Movies

    static func findMovie(title: String, year: Int?, tmdbID: Int?, imdbID: String?, in db: Database) throws -> Movie? {
        if let tmdbID, let m = try Movie.filter(Column("tmdbID") == tmdbID).fetchOne(db) { return m }
        if let imdbID, let m = try Movie.filter(Column("imdbID") == imdbID).fetchOne(db) { return m }
        let bare = TitleNormalizer.matchKey(title: title, year: nil)
        guard !bare.isEmpty else { return nil }
        if let year {
            if let m = try Movie.filter(Column("matchKey") == TitleNormalizer.matchKey(title: title, year: year)).fetchOne(db) {
                return m
            }
            // A year-less entry with the same title adopts the year.
            if let m = try Movie.filter(Column("matchKey") == bare).fetchOne(db) { return m }
            return try serverOwned(Movie.self, table: "movie", bare: bare, year: year, in: db) { $0.title }
        }
        if let m = try Movie.filter(Column("matchKey") == bare).fetchOne(db) { return m }
        let candidates = try Movie.filter(Column("matchKey").like("\(bare)|%")).limit(2).fetchAll(db)
        return candidates.count == 1 ? candidates[0] : try serverOwned(Movie.self, table: "movie", bare: bare, year: year, in: db) { $0.title }
    }

    /// Items a media server synced first carry `server:<conn>:<item>` keys; match them by normalized title(+year)
    /// so a later local scan adds a version instead of a duplicate. Ambiguous titles stay separate.
    static func serverOwned<T: FetchableRecord>(_ type: T.Type, table: String, bare: String, year: Int?, in db: Database,
                                                title: (T) -> String) throws -> T? {
        let rows = try T.fetchAll(db, sql: "SELECT * FROM \(table) WHERE matchKey LIKE 'server:%' AND (? IS NULL OR year IS NULL OR year = ?)",
                                  arguments: [year, year])
        let hits = rows.filter { TitleNormalizer.matchKey(title: title($0), year: nil) == bare }
        return hits.count == 1 ? hits[0] : nil
    }

    static func findOrCreateMovie(_ parsed: ParsedMedia, in db: Database) throws -> Movie {
        if var existing = try findMovie(title: parsed.title, year: parsed.year, tmdbID: parsed.tmdbID,
                                        imdbID: parsed.imdbID, in: db) {
            var changed = false
            if existing.year == nil, let year = parsed.year {
                existing.year = year
                // Server-owned items keep their server: key (and metadata ownership).
                if !existing.matchKey.hasPrefix("server:") { existing.matchKey = TitleNormalizer.matchKey(title: existing.title, year: year) }
                changed = true
            }
            if existing.tmdbID == nil, let id = parsed.tmdbID { existing.tmdbID = id; changed = true }
            if existing.imdbID == nil, let id = parsed.imdbID { existing.imdbID = id; changed = true }
            if changed { existing.updatedAt = Date(); try existing.update(db) }
            return existing
        }
        let title = parsed.title.isEmpty ? "Unknown" : parsed.title
        return try Movie(title: title, originalTitle: parsed.alternateTitle, year: parsed.year,
                         tmdbID: parsed.tmdbID, imdbID: parsed.imdbID, metadataSource: "filename")
            .insertAndFetch(db)
    }

    // MARK: Series

    static func findSeries(title: String, year: Int?, tmdbID: Int?, imdbID: String?, in db: Database) throws -> Series? {
        if let tmdbID, let s = try Series.filter(Column("tmdbID") == tmdbID).fetchOne(db) { return s }
        if let imdbID, let s = try Series.filter(Column("imdbID") == imdbID).fetchOne(db) { return s }
        let bare = TitleNormalizer.matchKey(title: title, year: nil)
        guard !bare.isEmpty else { return nil }
        if let year, let s = try Series.filter(Column("matchKey") == TitleNormalizer.matchKey(title: title, year: year)).fetchOne(db) {
            return s
        }
        if let s = try Series.filter(Column("matchKey") == bare).fetchOne(db) { return s }
        if year == nil {
            let candidates = try Series.filter(Column("matchKey").like("\(bare)|%")).limit(2).fetchAll(db)
            if candidates.count == 1 { return candidates[0] }
        }
        return try serverOwned(Series.self, table: "series", bare: bare, year: year, in: db) { $0.title }
    }

    static func findOrCreateSeries(title: String, year: Int?, tmdbID: Int?, imdbID: String?, in db: Database) throws -> Series {
        if let existing = try findSeries(title: title, year: year, tmdbID: tmdbID, imdbID: imdbID, in: db) {
            return existing
        }
        let title = title.isEmpty ? "Unknown" : title
        return try Series(title: title, year: year, tmdbID: tmdbID, imdbID: imdbID,
                          matchKey: TitleNormalizer.matchKey(title: title, year: year), metadataSource: "filename")
            .insertAndFetch(db)
    }

    static func findOrCreateSeason(seriesID: Int64, number: Int, in db: Database) throws -> Season {
        if let s = try Season.filter(Column("seriesID") == seriesID && Column("seasonNumber") == number).fetchOne(db) {
            return s
        }
        return try Season(seriesID: seriesID, seasonNumber: number).insertAndFetch(db)
    }

    static func findOrCreateEpisode(seriesID: Int64, season: Season, number: Int, title: String?,
                                    airDate: String? = nil, in db: Database) throws -> (episode: Episode, created: Bool) {
        if var e = try Episode.filter(Column("seriesID") == seriesID && Column("seasonNumber") == season.seasonNumber
                                      && Column("episodeNumber") == number).fetchOne(db) {
            if e.airDate == nil, let airDate {
                e.airDate = airDate
                e.updatedAt = Date()
                try e.update(db)
            }
            return (e, false)
        }
        let created = try Episode(seriesID: seriesID, seasonID: season.id!, seasonNumber: season.seasonNumber,
                                  episodeNumber: number, title: title, airDate: airDate).insertAndFetch(db)
        return (created, true)
    }
}

extension MediaFile {
    /// Version label derived from technical info ("2160p HDR10", "1080p").
    public var derivedVersionLabel: String? {
        guard width != nil || height != nil else { return nil }
        let res: String
        switch resolutionClass {
        case .uhd4K: res = "2160p"
        case .fullHD: res = "1080p"
        case .hd: res = "720p"
        case .sd: res = "SD"
        }
        if let hdrType, hdrType != .sdr { return "\(res) \(hdrType.displayName)" }
        return res
    }
}
