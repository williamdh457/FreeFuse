import Foundation
import GRDB

extension LibraryStore {
    /// Fraction of the duration after which an item counts as watched.
    public static let watchedThreshold = 0.9

    // MARK: Watched state

    /// Marks a movie, an episode, or every episode of a series.
    public func setWatched(_ item: MediaItemRef, watched: Bool) async throws {
        try await database.writer.write { db in
            for target in try Self.playableTargets(of: item, db: db) {
                try Self.setWatched(target, watched: watched, db: db)
            }
        }
    }

    /// Marks every episode of a season.
    public func setSeasonWatched(seriesID: Int64, season: Int, watched: Bool) async throws {
        try await database.writer.write { db in
            let ids = try Int64.fetchAll(db, sql: "SELECT id FROM episode WHERE seriesID = ? AND seasonNumber = ?",
                                         arguments: [seriesID, season])
            for id in ids { try Self.setWatched(.episode(id), watched: watched, db: db) }
        }
    }

    /// Records the playback position (seconds). Reaching
    /// `watchedThreshold` of the duration marks the item watched and resets
    /// the position so it leaves "Continue Watching".
    @discardableResult
    public func updatePlaybackProgress(_ item: MediaItemRef, position: Double, duration: Double?,
                                       mediaFileID: Int64? = nil, at date: Date = Date()) async throws -> PlaybackState {
        try await database.writer.write { db in
            guard item.movieID != nil || item.episodeID != nil else { throw MetadataError.itemNotFound }
            var state = try Self.playbackState(for: item, db: db)
            let duration = duration.flatMap { $0 > 0 ? $0 : nil } ?? state.duration
            state.duration = duration
            state.mediaFileID = mediaFileID ?? state.mediaFileID
            state.lastPlayedAt = date
            state.updatedAt = date
            if let duration, position >= duration * Self.watchedThreshold {
                if !state.isWatched || state.position > 0 { state.playCount += 1 }
                state.isWatched = true
                state.position = 0
            } else {
                state.position = max(0, position)
            }
            try state.save(db)
            return try Self.playbackState(for: item, db: db)
        }
    }

    public func playbackState(for item: MediaItemRef) async throws -> PlaybackState? {
        try await database.reader.read { db in
            switch item {
            case .movie(let id): try PlaybackState.filter(Column("movieID") == id).fetchOne(db)
            case .episode(let id): try PlaybackState.filter(Column("episodeID") == id).fetchOne(db)
            case .series: nil
            }
        }
    }

    static func playableTargets(of item: MediaItemRef, db: Database) throws -> [MediaItemRef] {
        switch item {
        case .movie, .episode: [item]
        case .series(let id):
            try Int64.fetchAll(db, sql: "SELECT id FROM episode WHERE seriesID = ?", arguments: [id]).map { .episode($0) }
        }
    }

    static func playbackState(for item: MediaItemRef, db: Database) throws -> PlaybackState {
        if let movieID = item.movieID {
            return try PlaybackState.filter(Column("movieID") == movieID).fetchOne(db) ?? PlaybackState(movieID: movieID)
        }
        let episodeID = item.episodeID!
        return try PlaybackState.filter(Column("episodeID") == episodeID).fetchOne(db) ?? PlaybackState(episodeID: episodeID)
    }

    static func setWatched(_ item: MediaItemRef, watched: Bool, db: Database) throws {
        var state = try playbackState(for: item, db: db)
        let now = Date()
        if watched && !state.isWatched {
            state.playCount += 1
            state.lastPlayedAt = now
        }
        state.isWatched = watched
        state.position = 0
        state.updatedAt = now
        try state.save(db)
    }

    // MARK: Favorites

    public func setFavorite(_ item: MediaItemRef, _ isFavorite: Bool) async throws {
        try await database.writer.write { db in
            let column = Self.column(for: item)
            let existing = try Favorite.filter(Column(column) == item.id).fetchOne(db)
            if isFavorite, existing == nil {
                try Favorite(movieID: item.movieID, seriesID: item.seriesID, episodeID: item.episodeID).insert(db)
            } else if !isFavorite, let existing {
                _ = try existing.delete(db)
            }
        }
    }

    public func isFavorite(_ item: MediaItemRef) async throws -> Bool {
        try await database.reader.read { db in
            try Favorite.filter(Column(Self.column(for: item)) == item.id).fetchCount(db) > 0
        }
    }

    // MARK: Personal rating

    /// Sets (0–10, clamped) or clears (nil) the personal rating. Clearing keeps a tombstone row for sync.
    public func setUserRating(_ item: MediaItemRef, _ value: Double?) async throws {
        try await database.writer.write { db in
            let v = value.map { min(10, max(0, ($0 * 2).rounded() / 2)) }
            if var existing = try UserRating.filter(Column(Self.column(for: item)) == item.id).fetchOne(db) {
                existing.value = v; existing.updatedAt = Date(); try existing.update(db)
            } else if v != nil {
                try UserRating(movieID: item.movieID, seriesID: item.seriesID, episodeID: item.episodeID, value: v).insert(db)
            }
        }
    }

    public func userRating(_ item: MediaItemRef) async throws -> Double? {
        try await database.reader.read { try UserRating.filter(Column(Self.column(for: item)) == item.id).fetchOne($0)?.value }
    }

    // MARK: Watchlist (Infuse bookmark button)

    public func setWatchlisted(_ item: MediaItemRef, _ on: Bool) async throws {
        try await database.writer.write { db in
            let existing = try WatchlistEntry.filter(Column(Self.column(for: item)) == item.id).fetchOne(db)
            if on, existing == nil {
                try WatchlistEntry(movieID: item.movieID, seriesID: item.seriesID, episodeID: item.episodeID).insert(db)
            } else if !on, let existing {
                _ = try existing.delete(db)
            }
        }
    }

    /// Every watchlisted movie / series / episode (for "添加到…" menus' check marks).
    public func watchlistRefs() async throws -> Set<MediaItemRef> {
        try await database.reader.read { db in Set(try WatchlistEntry.fetchAll(db).compactMap(\.item)) }
    }

    /// Members of every collection, keyed by collection id (for "添加到合集" check marks).
    public func collectionMemberships() async throws -> [Int64: Set<MediaItemRef>] {
        try await database.reader.read { db in
            var out: [Int64: Set<MediaItemRef>] = [:]
            for row in try CollectionItem.fetchAll(db) {
                if let ref = MediaItemRef(movieID: row.movieID, seriesID: row.seriesID, episodeID: nil) { out[row.collectionID, default: []].insert(ref) }
            }
            return out
        }
    }

    // MARK: Presentation metadata (logo / trailer / person bio / ratings)

    /// Fills logo/trailer/backdrop only where empty (or when `force`).
    public func updatePresentation(_ item: MediaItemRef, logoURL: String?, trailerURL: String?, backdropURL: String?) async throws {
        try await database.writer.write { db in
            switch item {
            case .movie(let id):
                guard var m = try Movie.fetchOne(db, key: id) else { return }
                if m.logoURL == nil { m.logoURL = logoURL }
                if m.trailerURL == nil { m.trailerURL = trailerURL }
                if m.backdropURL == nil && m.backdropPath == nil { m.backdropURL = backdropURL }
                try m.update(db)
            case .series(let id):
                guard var s = try Series.fetchOne(db, key: id) else { return }
                if s.logoURL == nil { s.logoURL = logoURL }
                if s.trailerURL == nil { s.trailerURL = trailerURL }
                if s.backdropURL == nil && s.backdropPath == nil { s.backdropURL = backdropURL }
                try s.update(db)
            case .episode: break
            }
        }
    }

    public func updatePersonDetail(id: Int64, biography: String?, birthday: String?, deathday: String?,
                                   birthplace: String?, profileURL: String?, works: [PersonWork]) async throws {
        try await database.writer.write { db in
            guard var p = try Person.fetchOne(db, key: id) else { return }
            p.biography = biography ?? p.biography
            p.birthday = birthday ?? p.birthday
            p.deathday = deathday ?? p.deathday
            p.birthplace = birthplace ?? p.birthplace
            if p.profileURL == nil { p.profileURL = profileURL }
            if !works.isEmpty, let data = try? JSONEncoder().encode(works) { p.knownFor = String(data: data, encoding: .utf8) }
            p.detailFetchedAt = Date()
            try p.update(db)
        }
    }

    public func externalRatings(subject: String) async throws -> [ExternalRating] {
        try await database.reader.read { db in
            try ExternalRating.filter(Column("subject") == subject).fetchAll(db)
        }
    }

    public func saveExternalRatings(_ ratings: [ExternalRating], subject: String, sources: [String]) async throws {
        try await database.writer.write { db in
            // Replace only the sources that were attempted, keeping others intact.
            for src in sources { try ExternalRating.filter(Column("subject") == subject && Column("source") == src).deleteAll(db) }
            for r in ratings { try r.save(db) }
        }
    }

    static func column(for item: MediaItemRef) -> String {
        switch item {
        case .movie: "movieID"
        case .series: "seriesID"
        case .episode: "episodeID"
        }
    }

    // MARK: Collections

    @discardableResult
    public func createCollection(name: String, overview: String? = nil) async throws -> Collection {
        try await database.writer.write { db in try Collection(name: name, overview: overview).insertAndFetch(db) }
    }

    public func updateCollection(id: Int64, name: String? = nil, overview: String? = nil) async throws {
        try await database.writer.write { db in
            try Self.requireEditable(db, collectionID: id)
            guard var c = try Collection.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            if let name { c.name = name }
            if let overview { c.overview = overview }
            c.updatedAt = Date()
            try c.update(db)
        }
    }

    public func deleteCollection(id: Int64) async throws {
        _ = try await database.writer.write { db in try Self.requireEditable(db, collectionID: id); return try Collection.deleteOne(db, key: id) }
    }

    /// Adds a movie or series (episodes are not allowed in collections).
    public func addToCollection(_ item: MediaItemRef, collectionID: Int64) async throws {
        guard item.episodeID == nil else { throw MetadataError.itemNotFound }
        try await database.writer.write { db in
            try Self.requireEditable(db, collectionID: collectionID)
            let exists = try CollectionItem.filter(Column("collectionID") == collectionID
                                                   && Column(Self.column(for: item)) == item.id).fetchCount(db) > 0
            guard !exists else { return }
            let position = try Int.fetchOne(db, sql: """
                SELECT IFNULL(MAX(position) + 1, 0) FROM collection_item WHERE collectionID = ?
                """, arguments: [collectionID]) ?? 0
            try CollectionItem(collectionID: collectionID, movieID: item.movieID, seriesID: item.seriesID,
                               position: position).insert(db)
            try db.execute(sql: "UPDATE collection SET updatedAt = ? WHERE id = ?", arguments: [Date(), collectionID])
        }
    }

    public func removeFromCollection(_ item: MediaItemRef, collectionID: Int64) async throws {
        try await database.writer.write { db in
            try Self.requireEditable(db, collectionID: collectionID)
            _ = try CollectionItem.filter(Column("collectionID") == collectionID
                                          && Column(Self.column(for: item)) == item.id).deleteAll(db)
        }
    }

    // MARK: Playlists

    @discardableResult
    public func createPlaylist(name: String) async throws -> Playlist {
        try await database.writer.write { db in try Playlist(name: name).insertAndFetch(db) }
    }

    public func renamePlaylist(id: Int64, name: String) async throws {
        try await database.writer.write { db in
            try Self.requireEditable(db, playlistID: id)
            guard var p = try Playlist.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            p.name = name
            p.updatedAt = Date()
            try p.update(db)
        }
    }

    public func deletePlaylist(id: Int64) async throws {
        _ = try await database.writer.write { db in try Self.requireEditable(db, playlistID: id); return try Playlist.deleteOne(db, key: id) }
    }

    /// Appends a movie, an episode, or every episode of a series (in order).
    public func addToPlaylist(_ item: MediaItemRef, playlistID: Int64) async throws {
        try await database.writer.write { db in
            try Self.requireEditable(db, playlistID: playlistID)
            var position = try Int.fetchOne(db, sql: """
                SELECT IFNULL(MAX(position) + 1, 0) FROM playlist_item WHERE playlistID = ?
                """, arguments: [playlistID]) ?? 0
            let targets: [MediaItemRef]
            if case .series(let id) = item {
                targets = try Int64.fetchAll(db, sql: """
                    SELECT id FROM episode WHERE seriesID = ?
                    ORDER BY CASE WHEN seasonNumber = 0 THEN 1 ELSE 0 END, seasonNumber, episodeNumber
                    """, arguments: [id]).map { .episode($0) }
            } else {
                targets = [item]
            }
            for target in targets {
                try PlaylistItem(playlistID: playlistID, movieID: target.movieID, episodeID: target.episodeID,
                                 position: position).insert(db)
                position += 1
            }
            try db.execute(sql: "UPDATE playlist SET updatedAt = ? WHERE id = ?", arguments: [Date(), playlistID])
        }
    }

    /// Removes one entry (by `PlaylistEntry.id`).
    public func removePlaylistEntry(id: Int64) async throws {
        try await database.writer.write { db in
            guard let item = try PlaylistItem.fetchOne(db, key: id) else { return }
            try Self.requireEditable(db, playlistID: item.playlistID)
            _ = try item.delete(db)
            try Self.renumber(playlistID: item.playlistID, db: db)
        }
    }

    /// Moves the entry at `from` to index `to` (0-based, like `Array.move`).
    public func movePlaylistEntry(playlistID: Int64, from: Int, to: Int) async throws {
        try await database.writer.write { db in
            try Self.requireEditable(db, playlistID: playlistID)
            var items = try PlaylistItem.filter(Column("playlistID") == playlistID)
                .order(Column("position"), Column("id")).fetchAll(db)
            guard items.indices.contains(from) else { return }
            let moved = items.remove(at: from)
            items.insert(moved, at: min(max(to, 0), items.count))
            for (index, var item) in items.enumerated() where item.position != index {
                item.position = index
                try item.update(db)
            }
        }
    }

    static func renumber(playlistID: Int64, db: Database) throws {
        let items = try PlaylistItem.filter(Column("playlistID") == playlistID)
            .order(Column("position"), Column("id")).fetchAll(db)
        for (index, var item) in items.enumerated() where item.position != index {
            item.position = index
            try item.update(db)
        }
    }

    // MARK: Maintenance

    /// Deletes files flagged missing, then works left without any file.
    /// Returns the number of deleted files.
    @discardableResult
    public func purgeMissingFiles() async throws -> Int {
        try await database.writer.write { db in
            let count = try MediaFile.filter(Column("isMissing") == true).deleteAll(db)
            try db.execute(sql: "DELETE FROM movie WHERE id NOT IN (SELECT movieID FROM file_link WHERE movieID IS NOT NULL)")
            try db.execute(sql: "DELETE FROM episode WHERE id NOT IN (SELECT episodeID FROM file_link WHERE episodeID IS NOT NULL)")
            try db.execute(sql: "DELETE FROM season WHERE id NOT IN (SELECT seasonID FROM episode)")
            try db.execute(sql: """
                DELETE FROM series WHERE id NOT IN (SELECT seriesID FROM episode)
                  AND id NOT IN (SELECT seriesID FROM extra WHERE seriesID IS NOT NULL)
                """)
            try db.execute(sql: "DELETE FROM search_index WHERE kind = 'movie' AND itemID NOT IN (SELECT id FROM movie)")
            try db.execute(sql: "DELETE FROM search_index WHERE kind = 'series' AND itemID NOT IN (SELECT id FROM series)")
            return count
        }
    }

    /// After a file/folder was deleted on its source: drop its rows (folders: everything below) and orphaned works.
    @discardableResult
    public func removeFiles(url: String) async throws -> Int {
        try await database.writer.write { db in
            let prefix = url.hasSuffix("/") ? url : url + "/"
            let count = try MediaFile.filter(Column("url") == url || Column("url").like(Self.likeEscaped(prefix) + "%", escape: "\\")).deleteAll(db)
            try db.execute(sql: "DELETE FROM movie WHERE id NOT IN (SELECT movieID FROM file_link WHERE movieID IS NOT NULL)")
            try db.execute(sql: "DELETE FROM episode WHERE id NOT IN (SELECT episodeID FROM file_link WHERE episodeID IS NOT NULL)")
            try db.execute(sql: "DELETE FROM season WHERE id NOT IN (SELECT seasonID FROM episode)")
            try db.execute(sql: """
                DELETE FROM series WHERE id NOT IN (SELECT seriesID FROM episode)
                  AND id NOT IN (SELECT seriesID FROM extra WHERE seriesID IS NOT NULL)
                """)
            try db.execute(sql: "DELETE FROM search_index WHERE kind = 'movie' AND itemID NOT IN (SELECT id FROM movie)")
            try db.execute(sql: "DELETE FROM search_index WHERE kind = 'series' AND itemID NOT IN (SELECT id FROM series)")
            return count
        }
    }

    /// After a rename on the source: keep identity, metadata and watch state; only the location changes.
    public func renameFiles(from oldURL: String, to newURL: String, oldPath: String, newPath: String) async throws {
        try await database.writer.write { db in
            let files = try MediaFile.filter(Column("url") == oldURL || Column("url").like(Self.likeEscaped(oldURL + "/") + "%", escape: "\\")).fetchAll(db)
            for var f in files {
                f.url = newURL + f.url.dropFirst(oldURL.count)
                if f.path == oldPath || f.path.hasPrefix(oldPath + "/") { f.path = newPath + f.path.dropFirst(oldPath.count) }
                f.fileName = (f.path as NSString).lastPathComponent
                f.updatedAt = Date()
                try f.update(db)
            }
        }
    }

    static func likeEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    /// Removes a source and everything only it provided.
    public func removeSource(id: Int64) async throws {
        try await database.writer.write { db in
            _ = try Source.deleteOne(db, key: id)
        }
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM movie WHERE id NOT IN (SELECT movieID FROM file_link WHERE movieID IS NOT NULL)")
            try db.execute(sql: "DELETE FROM episode WHERE id NOT IN (SELECT episodeID FROM file_link WHERE episodeID IS NOT NULL)")
            try db.execute(sql: "DELETE FROM season WHERE id NOT IN (SELECT seasonID FROM episode)")
            try db.execute(sql: "DELETE FROM series WHERE id NOT IN (SELECT seriesID FROM episode)")
            try db.execute(sql: "DELETE FROM search_index WHERE kind = 'movie' AND itemID NOT IN (SELECT id FROM movie)")
            try db.execute(sql: "DELETE FROM search_index WHERE kind = 'series' AND itemID NOT IN (SELECT id FROM series)")
        }
    }
}
