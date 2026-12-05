import Foundation
import GRDB

extension LibraryStore {
    /// Fraction of the duration after which an item counts as watched.
    public static let watchedThreshold = 0.9

    // MARK: Watched state

    /// Marks a movie, an episode, or every episode of a series.
    public func setWatched(_ item: MediaItemRef, watched: Bool, profileID: Int64? = nil) async throws {
        try await database.writer.write { db in
            for target in try Self.playableTargets(of: item, db: db) {
                try Self.setWatched(target, watched: watched, db: db, profileID: profileID)
            }
        }
    }

    /// Marks every episode of a season.
    public func setSeasonWatched(seriesID: Int64, season: Int, watched: Bool, profileID: Int64? = nil) async throws {
        try await database.writer.write { db in
            let ids = try Int64.fetchAll(db, sql: "SELECT id FROM episode WHERE seriesID = ? AND seasonNumber = ?",
                                         arguments: [seriesID, season])
            for id in ids { try Self.setWatched(.episode(id), watched: watched, db: db, profileID: profileID) }
        }
    }

    /// Records the playback position (seconds). Reaching
    /// `watchedThreshold` of the duration marks the item watched and resets
    /// the position so it leaves "Continue Watching".
    @discardableResult
    public func updatePlaybackProgress(_ item: MediaItemRef, position: Double, duration: Double?,
                                       mediaFileID: Int64? = nil, at date: Date = Date(),
                                       profileID: Int64? = nil) async throws -> PlaybackState {
        try await updatePlaybackProgressWithCompletion(
            item,
            position: position,
            duration: duration,
            mediaFileID: mediaFileID,
            at: date,
            profileID: profileID
        ).state
    }

    /// Records playback progress and reports whether *this* playback update reached `watchedThreshold`.
    /// Re-playing an already-watched item without reaching `watchedThreshold` returns `reachedThreshold == false`.
    public func updatePlaybackProgressWithCompletion(
        _ item: MediaItemRef,
        position: Double,
        duration: Double?,
        mediaFileID: Int64? = nil,
        at date: Date = Date(),
        profileID: Int64? = nil
    ) async throws -> (state: PlaybackState, reachedThreshold: Bool) {
        try await database.writer.write { db in
            guard item.movieID != nil || item.episodeID != nil else { throw MetadataError.itemNotFound }
            var state = try Self.playbackState(for: item, db: db, profileID: profileID)
            let duration = duration.flatMap { $0 > 0 ? $0 : nil } ?? state.duration
            state.duration = duration
            state.mediaFileID = mediaFileID ?? state.mediaFileID
            state.lastPlayedAt = date
            state.updatedAt = date
            state.hiddenFromContinueWatching = false
            let reached = duration.map { position >= $0 * Self.watchedThreshold } ?? false
            if reached {
                if !state.isWatched || state.position > 0 { state.playCount += 1 }
                state.isWatched = true
                state.position = 0
            } else {
                state.position = max(0, position)
            }
            try state.save(db)
            let updated = try Self.playbackState(for: item, db: db, profileID: profileID)
            return (updated, reached)
        }
    }

    public func playbackState(for item: MediaItemRef, profileID: Int64? = nil) async throws -> PlaybackState? {
        try await database.reader.read { db in
            let owner = try profileID ?? Self.activeProfileID(db)
            return switch item {
            case .movie(let id): try PlaybackState.filter(Column("profileID") == owner && Column("movieID") == id).fetchOne(db)
            case .episode(let id): try PlaybackState.filter(Column("profileID") == owner && Column("episodeID") == id).fetchOne(db)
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

    static func playbackState(for item: MediaItemRef, db: Database, profileID: Int64? = nil) throws -> PlaybackState {
        let owner = try profileID ?? activeProfileID(db)
        let scoped = PlaybackState.filter(Column("profileID") == owner)
        if let movieID = item.movieID {
            return try scoped.filter(Column("movieID") == movieID).fetchOne(db) ?? PlaybackState(profileID: owner, movieID: movieID)
        }
        guard let episodeID = item.episodeID else { throw MetadataError.itemNotFound }
        return try scoped.filter(Column("episodeID") == episodeID).fetchOne(db) ?? PlaybackState(profileID: owner, episodeID: episodeID)
    }

    static func setWatched(_ item: MediaItemRef, watched: Bool, db: Database, profileID: Int64?) throws {
        var state = try playbackState(for: item, db: db, profileID: profileID)
        let now = Date()
        if watched && !state.isWatched {
            state.playCount += 1
            state.lastPlayedAt = now
        }
        state.isWatched = watched
        state.position = 0
        state.hiddenFromContinueWatching = false
        state.updatedAt = now
        try state.save(db)
    }

    /// Hides or restores an item from the "Continue Watching" row without erasing watched/resume state.
    public func hideFromContinueWatching(_ item: MediaItemRef, hidden: Bool = true, profileID: Int64? = nil) async throws {
        try await database.writer.write { db in
            let owner = try profileID ?? Self.activeProfileID(db)
            let now = Date()
            switch item {
            case .movie(let id):
                if var state = try PlaybackState.filter(Column("profileID") == owner).filter(Column("movieID") == id).fetchOne(db) {
                    state.hiddenFromContinueWatching = hidden
                    state.updatedAt = now
                    try state.update(db)
                }
            case .episode(let id):
                // Continue Watching shows at most one card per series; hiding an episode card hides
                // all playback rows of that series so older half-watched episodes or same-timestamp
                // watched episodes never resurface. Replaying any episode clears the flag on it.
                if let ep = try Episode.fetchOne(db, key: id) {
                    try db.execute(sql: """
                        UPDATE playback_state
                        SET hiddenFromContinueWatching = ?, updatedAt = ?
                        WHERE profileID = ? AND episodeID IN (SELECT id FROM episode WHERE seriesID = ?)
                        """, arguments: [hidden, now, owner, ep.seriesID])
                } else if var state = try PlaybackState.filter(Column("profileID") == owner).filter(Column("episodeID") == id).fetchOne(db) {
                    state.hiddenFromContinueWatching = hidden
                    state.updatedAt = now
                    try state.update(db)
                }
            case .series(let id):
                try db.execute(sql: """
                    UPDATE playback_state
                    SET hiddenFromContinueWatching = ?, updatedAt = ?
                    WHERE profileID = ? AND episodeID IN (SELECT id FROM episode WHERE seriesID = ?)
                    """, arguments: [hidden, now, owner, id])
            }
        }
    }

    public func removeFromContinueWatching(_ item: MediaItemRef, profileID: Int64? = nil) async throws {
        try await hideFromContinueWatching(item, hidden: true, profileID: profileID)
    }

    // MARK: Favorites

    public func setFavorite(_ item: MediaItemRef, _ isFavorite: Bool, profileID: Int64? = nil) async throws {
        try await database.writer.write { db in
            let owner = try profileID ?? Self.activeProfileID(db)
            let column = Self.column(for: item)
            let existing = try Favorite.filter(Column("profileID") == owner).filter(Column(column) == item.id).fetchOne(db)
            if isFavorite, existing == nil {
                try Favorite(profileID: owner, movieID: item.movieID, seriesID: item.seriesID, episodeID: item.episodeID).insert(db)
            } else if !isFavorite, let existing {
                _ = try existing.delete(db)
            }
        }
    }

    public func isFavorite(_ item: MediaItemRef) async throws -> Bool {
        try await database.reader.read { db in
            try Favorite.filter(Self.activeProfileFilter).filter(Column(Self.column(for: item)) == item.id).fetchCount(db) > 0
        }
    }

    // MARK: Personal rating

    /// Sets (0–10, clamped) or clears (nil) the personal rating. Clearing keeps a tombstone row for sync.
    public func setUserRating(_ item: MediaItemRef, _ value: Double?, profileID: Int64? = nil) async throws {
        try await database.writer.write { db in
            let owner = try profileID ?? Self.activeProfileID(db)
            let v = value.map { min(10, max(0, ($0 * 2).rounded() / 2)) }
            if var existing = try UserRating.filter(Column("profileID") == owner && Column(Self.column(for: item)) == item.id).fetchOne(db) {
                existing.value = v; existing.updatedAt = Date(); try existing.update(db)
            } else if v != nil {
                try UserRating(profileID: owner, movieID: item.movieID, seriesID: item.seriesID, episodeID: item.episodeID, value: v).insert(db)
            }
        }
    }

    public func userRating(_ item: MediaItemRef, profileID: Int64? = nil) async throws -> Double? {
        try await database.reader.read { db in
            let owner = try profileID ?? Self.activeProfileID(db)
            return try UserRating.filter(Column("profileID") == owner && Column(Self.column(for: item)) == item.id).fetchOne(db)?.value
        }
    }

    // MARK: Watchlist (Infuse bookmark button)

    public func setWatchlisted(_ item: MediaItemRef, _ on: Bool, profileID: Int64? = nil) async throws {
        try await database.writer.write { db in
            let owner = try profileID ?? Self.activeProfileID(db)
            let existing = try WatchlistEntry.filter(Column("profileID") == owner).filter(Column(Self.column(for: item)) == item.id).fetchOne(db)
            if on, existing == nil {
                try WatchlistEntry(profileID: owner, movieID: item.movieID, seriesID: item.seriesID, episodeID: item.episodeID).insert(db)
            } else if !on, let existing {
                _ = try existing.delete(db)
            }
        }
    }

    /// Every watchlisted movie / series / episode (for "添加到…" menus' check marks).
    public func watchlistRefs() async throws -> Set<MediaItemRef> {
        try await database.reader.read { db in Set(try WatchlistEntry.filter(Self.activeProfileFilter).fetchAll(db).compactMap(\.item)) }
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

    /// Fills logo/trailer/backdrop where empty, and optionally upgrades TVmaze backdrop URLs.
    @discardableResult
    public func updatePresentation(_ item: MediaItemRef, logoURL: String?, trailerURL: String?,
                                   backdropURL: String?, replaceTVmazeBackdrop: Bool = false) async throws -> Bool {
        try await database.writer.write { db in
            switch item {
            case .movie(let id):
                guard var m = try Movie.fetchOne(db, key: id) else { return false }
                var changed = false
                if m.logoURL == nil, let logoURL { m.logoURL = logoURL; changed = true }
                if m.trailerURL == nil, let trailerURL { m.trailerURL = trailerURL; changed = true }
                if Self.shouldReplaceBackdrop(currentURL: m.backdropURL, currentPath: m.backdropPath,
                                              newURL: backdropURL, replaceTVmaze: replaceTVmazeBackdrop) {
                    m.backdropURL = backdropURL
                    changed = true
                }
                if changed { try m.update(db) }
                return changed
            case .series(let id):
                guard var s = try Series.fetchOne(db, key: id) else { return false }
                var changed = false
                if s.logoURL == nil, let logoURL { s.logoURL = logoURL; changed = true }
                if s.trailerURL == nil, let trailerURL { s.trailerURL = trailerURL; changed = true }
                if Self.shouldReplaceBackdrop(currentURL: s.backdropURL, currentPath: s.backdropPath,
                                              newURL: backdropURL, replaceTVmaze: replaceTVmazeBackdrop) {
                    s.backdropURL = backdropURL
                    changed = true
                }
                if changed { try s.update(db) }
                return changed
            case .episode:
                return false
            }
        }
    }

    private static func shouldReplaceBackdrop(currentURL: String?, currentPath: String?,
                                              newURL: String?, replaceTVmaze: Bool) -> Bool {
        guard let newURL else { return false }
        if currentURL == nil && currentPath == nil { return true }
        return replaceTVmaze && currentPath == nil
            && (currentURL ?? "").contains("static.tvmaze.com")
            && newURL != currentURL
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

    public func setCollectionSortOrder(id: Int64, sortOrder: CollectionSortOrder) async throws {
        try await database.writer.write { db in
            guard var c = try Collection.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            c.sortOrder = sortOrder.rawValue
            c.updatedAt = Date()
            try c.update(db)
        }
    }

    public func moveCollectionItem(collectionID: Int64, from: Int, to: Int) async throws {
        try await database.writer.write { db in
            try Self.requireEditable(db, collectionID: collectionID)
            var items = try CollectionItem.filter(Column("collectionID") == collectionID)
                .order(Column("position"), Column("id")).fetchAll(db)
            guard items.indices.contains(from) else { return }
            let moved = items.remove(at: from)
            items.insert(moved, at: min(max(to, 0), items.count))
            for (index, var item) in items.enumerated() where item.position != index {
                item.position = index
                try item.update(db)
            }
            if var c = try Collection.fetchOne(db, key: collectionID) {
                c.sortOrder = CollectionSortOrder.manual.rawValue
                c.updatedAt = Date()
                try c.update(db)
            }
        }
    }

    public func reorderCollectionItems(collectionID: Int64, orderedRefs: [MediaItemRef]) async throws {
        try await database.writer.write { db in
            try Self.requireEditable(db, collectionID: collectionID)
            let allItems = try CollectionItem.filter(Column("collectionID") == collectionID)
                .order(Column("position"), Column("id")).fetchAll(db)
            var byRef: [MediaItemRef: CollectionItem] = [:]
            for item in allItems {
                if let ref = item.item { byRef[ref] = item }
            }
            var reordered: [CollectionItem] = []
            var placedIDs = Set<Int64>()
            for ref in orderedRefs {
                if let item = byRef[ref], let id = item.id, placedIDs.insert(id).inserted {
                    reordered.append(item)
                }
            }
            for item in allItems {
                if let id = item.id, !placedIDs.contains(id) {
                    reordered.append(item)
                }
            }
            for (index, var item) in reordered.enumerated() where item.position != index {
                item.position = index
                try item.update(db)
            }
            if var c = try Collection.fetchOne(db, key: collectionID) {
                c.sortOrder = CollectionSortOrder.manual.rawValue
                c.updatedAt = Date()
                try c.update(db)
            }
        }
    }

    // MARK: Unidentified files / manual link & reclassify

    @discardableResult
    public func ensureLink(forFileID fileID: Int64, as kind: MetadataKind = .movie) async throws -> MediaItemRef {
        try await database.writer.write { db in
            guard var file = try MediaFile.fetchOne(db, key: fileID) else { throw MetadataError.itemNotFound }
            if let existing = try FileLink.filter(Column("mediaFileID") == fileID).fetchOne(db) {
                if let movieID = existing.movieID { return .movie(movieID) }
                if let episodeID = existing.episodeID, let ep = try Episode.fetchOne(db, key: episodeID) {
                    return .series(ep.seriesID)
                }
            }
            _ = try Extra.filter(Column("mediaFileID") == fileID).deleteAll(db)
            var parsed = FilenameParser.parse(path: file.path)
            if parsed.title.isEmpty {
                let stem = (file.fileName as NSString).deletingPathExtension
                parsed.title = stem.isEmpty ? file.fileName : stem
            }
            switch kind {
            case .movie:
                parsed.kind = .movie
                parsed.season = nil
                parsed.episode = nil
                parsed.episodeEnd = nil
            case .series:
                parsed.kind = .episode
                parsed.season = parsed.season ?? 1
                parsed.episode = parsed.episode ?? 1
            }
            file.kind = parsed.kind
            file.updatedAt = Date()
            try file.update(db)
            let result = try LibraryLinker.link(file: file, parsed: parsed, in: db)
            for id in result.movieIDs { try SearchIndex.update(movieID: id, in: db) }
            for id in result.seriesIDs { try SearchIndex.update(seriesID: id, in: db) }
            if let movieID = result.movieIDs.first { return .movie(movieID) }
            if let seriesID = result.seriesIDs.first { return .series(seriesID) }
            throw MetadataError.itemNotFound
        }
    }

    @discardableResult
    public func reclassify(_ item: MediaItemRef, to kind: MetadataKind) async throws -> MediaItemRef {
        try await database.writer.write { db in
            switch (item, kind) {
            case (.movie, .movie), (.series, .series):
                return item
            case (.episode(let episodeID), .series):
                guard let ep = try Episode.fetchOne(db, key: episodeID) else { throw MetadataError.itemNotFound }
                return .series(ep.seriesID)
            case (.movie(let movieID), .series):
                guard let movie = try Movie.fetchOne(db, key: movieID) else { throw MetadataError.itemNotFound }
                let links = try FileLink.filter(Column("movieID") == movieID).order(Column("id")).fetchAll(db)
                let files = try links.compactMap { link -> (FileLink, MediaFile)? in
                    guard let f = try MediaFile.fetchOne(db, key: link.mediaFileID) else { return nil }
                    return (link, f)
                }
                guard !files.isEmpty else { throw MetadataError.itemNotFound }
                let series = try LibraryLinker.findOrCreateSeries(
                    title: movie.title, year: movie.year, tmdbID: nil, imdbID: nil, in: db)
                guard let seriesID = series.id else { throw MetadataError.itemNotFound }
                _ = try FileLink.filter(Column("movieID") == movieID).deleteAll(db)
                var nextAutoEp = (try Int.fetchOne(db, sql: "SELECT IFNULL(MAX(episodeNumber), 0) FROM episode WHERE seriesID = ? AND seasonNumber = 1",
                                                   arguments: [seriesID]) ?? 0) + 1
                for (link, var file) in files {
                    let parsed = FilenameParser.parse(path: file.path)
                    let seasonNum = parsed.kind == .episode ? (parsed.season ?? 1) : 1
                    let epNumbers: [Int]
                    if parsed.kind == .episode, !parsed.episodes.isEmpty {
                        epNumbers = parsed.episodes
                    } else {
                        epNumbers = [nextAutoEp]
                        nextAutoEp += 1
                    }
                    let season = try LibraryLinker.findOrCreateSeason(seriesID: seriesID, number: seasonNum, in: db)
                    for num in epNumbers {
                        let ep = try LibraryLinker.findOrCreateEpisode(
                            seriesID: seriesID, season: season, number: num,
                            title: epNumbers.count == 1 ? parsed.episodeTitle : nil,
                            airDate: epNumbers.count == 1 ? parsed.airDate : nil,
                            in: db).episode
                        let hasPrimary = try FileLink.filter(Column("episodeID") == ep.id!).fetchCount(db) > 0
                        try FileLink(mediaFileID: file.id!, episodeID: ep.id!,
                                     versionLabel: link.versionLabel ?? file.derivedVersionLabel,
                                     isPrimary: !hasPrimary).insert(db, onConflict: .ignore)
                    }
                    file.kind = .episode
                    file.updatedAt = Date()
                    try file.update(db)
                }
                try db.execute(sql: "UPDATE extra SET movieID = NULL, seriesID = ? WHERE movieID = ?", arguments: [seriesID, movieID])
                try db.execute(sql: "UPDATE OR IGNORE favorite SET movieID = NULL, seriesID = ? WHERE movieID = ?", arguments: [seriesID, movieID])
                try db.execute(sql: "DELETE FROM favorite WHERE movieID = ?", arguments: [movieID])
                try db.execute(sql: "UPDATE OR IGNORE watchlist SET movieID = NULL, seriesID = ? WHERE movieID = ?", arguments: [seriesID, movieID])
                try db.execute(sql: "DELETE FROM watchlist WHERE movieID = ?", arguments: [movieID])
                try db.execute(sql: "UPDATE OR IGNORE user_rating SET movieID = NULL, seriesID = ? WHERE movieID = ?", arguments: [seriesID, movieID])
                try db.execute(sql: "DELETE FROM user_rating WHERE movieID = ?", arguments: [movieID])
                try db.execute(sql: """
                    DELETE FROM collection_item
                    WHERE movieID = ?
                      AND collectionID IN (SELECT collectionID FROM collection_item WHERE seriesID = ?)
                    """, arguments: [movieID, seriesID])
                try db.execute(sql: "UPDATE collection_item SET movieID = NULL, seriesID = ? WHERE movieID = ?", arguments: [seriesID, movieID])
                try db.execute(sql: "DELETE FROM search_index WHERE kind = 'movie' AND itemID = ?", arguments: [movieID])
                _ = try Movie.deleteOne(db, key: movieID)
                try SearchIndex.update(seriesID: seriesID, in: db)
                return .series(seriesID)

            case (.series(let id), .movie), (.episode(let id), .movie):
                let seriesID: Int64
                if case .episode(let epID) = item {
                    guard let ep = try Episode.fetchOne(db, key: epID) else { throw MetadataError.itemNotFound }
                    seriesID = ep.seriesID
                } else {
                    seriesID = id
                }
                guard let series = try Series.fetchOne(db, key: seriesID) else { throw MetadataError.itemNotFound }
                let episodes = try Episode.filter(Column("seriesID") == seriesID)
                    .order(Column("seasonNumber"), Column("episodeNumber")).fetchAll(db)
                let epIDs = episodes.compactMap(\.id)
                var files: [(FileLink, MediaFile)] = []
                if !epIDs.isEmpty {
                    let links = try FileLink.filter(epIDs.contains(Column("episodeID"))).order(Column("id")).fetchAll(db)
                    var seenFileIDs = Set<Int64>()
                    for link in links where seenFileIDs.insert(link.mediaFileID).inserted {
                        if let f = try MediaFile.fetchOne(db, key: link.mediaFileID) {
                            files.append((link, f))
                        }
                    }
                    _ = try FileLink.filter(epIDs.contains(Column("episodeID"))).deleteAll(db)
                }
                guard !files.isEmpty else { throw MetadataError.itemNotFound }
                let movie = try LibraryLinker.findOrCreateMovie(
                    ParsedMedia(kind: .movie, title: series.title, year: series.year), in: db)
                guard let movieID = movie.id else { throw MetadataError.itemNotFound }
                for (link, var file) in files {
                    let hasPrimary = try FileLink.filter(Column("movieID") == movieID).fetchCount(db) > 0
                    try FileLink(mediaFileID: file.id!, movieID: movieID,
                                 versionLabel: link.versionLabel ?? file.derivedVersionLabel,
                                 isPrimary: !hasPrimary).insert(db, onConflict: .ignore)
                    file.kind = .movie
                    file.updatedAt = Date()
                    try file.update(db)
                }
                try db.execute(sql: "UPDATE extra SET seriesID = NULL, movieID = ? WHERE seriesID = ?", arguments: [movieID, seriesID])
                try db.execute(sql: "UPDATE OR IGNORE favorite SET seriesID = NULL, movieID = ? WHERE seriesID = ?", arguments: [movieID, seriesID])
                try db.execute(sql: "DELETE FROM favorite WHERE seriesID = ?", arguments: [seriesID])
                try db.execute(sql: "UPDATE OR IGNORE watchlist SET seriesID = NULL, movieID = ? WHERE seriesID = ?", arguments: [movieID, seriesID])
                try db.execute(sql: "DELETE FROM watchlist WHERE seriesID = ?", arguments: [seriesID])
                try db.execute(sql: "UPDATE OR IGNORE user_rating SET seriesID = NULL, movieID = ? WHERE seriesID = ?", arguments: [movieID, seriesID])
                try db.execute(sql: "DELETE FROM user_rating WHERE seriesID = ?", arguments: [seriesID])
                try db.execute(sql: """
                    DELETE FROM collection_item
                    WHERE seriesID = ?
                      AND collectionID IN (SELECT collectionID FROM collection_item WHERE movieID = ?)
                    """, arguments: [seriesID, movieID])
                try db.execute(sql: "UPDATE collection_item SET seriesID = NULL, movieID = ? WHERE seriesID = ?", arguments: [movieID, seriesID])
                try db.execute(sql: "DELETE FROM search_index WHERE kind = 'series' AND itemID = ?", arguments: [seriesID])
                _ = try Series.deleteOne(db, key: seriesID)
                try SearchIndex.update(movieID: movieID, in: db)
                return .movie(movieID)
            }
        }
    }

    // MARK: Playlists

    @discardableResult
    public func createPlaylist(name: String) async throws -> Playlist {
        try await database.writer.write { db in try Playlist(profileID: Self.activeProfileID(db), name: name).insertAndFetch(db) }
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
