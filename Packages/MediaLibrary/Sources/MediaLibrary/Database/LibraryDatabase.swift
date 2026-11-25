import Foundation
import GRDB

/// Owns the SQLite database and its schema migrations.
///
/// ```swift
/// let db = try LibraryDatabase(url: LibraryDatabase.defaultURL())
/// let store = LibraryStore(database: db)
/// ```
public final class LibraryDatabase: Sendable {
    /// The underlying GRDB writer (a `DatabasePool` for files, a
    /// `DatabaseQueue` for in-memory databases).
    public let writer: any DatabaseWriter

    public var reader: any DatabaseReader { writer }

    /// Opens (creating if needed) a database file and migrates it.
    public convenience init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path, configuration: Self.makeConfiguration())
        try self.init(writer: pool)
    }

    /// Wraps an existing writer and migrates it.
    public init(writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// An empty, migrated, in-memory database (tests, previews).
    public static func inMemory() throws -> LibraryDatabase {
        try LibraryDatabase(writer: DatabaseQueue(configuration: makeConfiguration()))
    }

    /// `~/Library/Application Support/FreeFuse/Library.sqlite`
    public static func defaultURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("Library.sqlite")
    }

    static func makeConfiguration() -> Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.label = "FreeFuse.MediaLibrary"
        return config
    }

    // MARK: Migrations

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.create(table: "source") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull().defaults(to: SourceKind.local.rawValue)
                t.column("rootPath", .text).notNull().unique()
                t.column("isEnabled", .boolean).notNull().defaults(to: true)
                t.column("createdAt", .datetime).notNull()
                t.column("lastScannedAt", .datetime)
            }

            try db.create(table: "media_file") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("sourceID", .integer).notNull().indexed()
                    .references("source", onDelete: .cascade)
                t.column("path", .text).notNull()
                t.column("url", .text).notNull()
                t.column("fileName", .text).notNull()
                t.column("size", .integer).notNull()
                t.column("modifiedAt", .datetime).notNull()
                t.column("duration", .double)
                t.column("width", .integer)
                t.column("height", .integer)
                t.column("hdrType", .text)
                t.column("videoCodec", .text)
                t.column("audioCodec", .text)
                t.column("container", .text)
                t.column("bitRate", .integer)
                t.column("audioChannels", .integer)
                t.column("kind", .text)
                t.column("isMissing", .boolean).notNull().defaults(to: false)
                t.column("addedAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("probedAt", .datetime)
                t.uniqueKey(["sourceID", "path"])
            }

            try db.create(table: "movie") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("title", .text).notNull()
                t.column("originalTitle", .text)
                t.column("sortTitle", .text).notNull().collate(.localizedCaseInsensitiveCompare)
                t.column("year", .integer).indexed()
                t.column("releaseDate", .text)
                t.column("overview", .text)
                t.column("tagline", .text)
                t.column("rating", .double)
                t.column("runtime", .integer)
                t.column("posterURL", .text)
                t.column("backdropURL", .text)
                t.column("posterPath", .text)
                t.column("backdropPath", .text)
                t.column("tmdbID", .integer).indexed()
                t.column("imdbID", .text).indexed()
                t.column("matchKey", .text).notNull().indexed()
                t.column("metadataSource", .text)
                t.column("metadataUpdatedAt", .datetime)
                t.column("isLocked", .boolean).notNull().defaults(to: false)
                t.column("addedAt", .datetime).notNull().indexed()
                t.column("updatedAt", .datetime).notNull()
            }

            try db.create(table: "series") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("title", .text).notNull()
                t.column("originalTitle", .text)
                t.column("sortTitle", .text).notNull().collate(.localizedCaseInsensitiveCompare)
                t.column("year", .integer)
                t.column("firstAirDate", .text)
                t.column("overview", .text)
                t.column("rating", .double)
                t.column("status", .text)
                t.column("posterURL", .text)
                t.column("backdropURL", .text)
                t.column("posterPath", .text)
                t.column("backdropPath", .text)
                t.column("tmdbID", .integer).indexed()
                t.column("tvmazeID", .integer)
                t.column("imdbID", .text)
                t.column("matchKey", .text).notNull().indexed()
                t.column("metadataSource", .text)
                t.column("metadataUpdatedAt", .datetime)
                t.column("isLocked", .boolean).notNull().defaults(to: false)
                t.column("addedAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }

            try db.create(table: "season") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("seriesID", .integer).notNull().references("series", onDelete: .cascade)
                t.column("seasonNumber", .integer).notNull()
                t.column("title", .text)
                t.column("overview", .text)
                t.column("posterURL", .text)
                t.column("airDate", .text)
                t.uniqueKey(["seriesID", "seasonNumber"])
            }

            try db.create(table: "episode") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("seriesID", .integer).notNull().references("series", onDelete: .cascade)
                t.column("seasonID", .integer).notNull().indexed().references("season", onDelete: .cascade)
                t.column("seasonNumber", .integer).notNull()
                t.column("episodeNumber", .integer).notNull()
                t.column("title", .text)
                t.column("overview", .text)
                t.column("airDate", .text)
                t.column("stillURL", .text)
                t.column("runtime", .integer)
                t.column("rating", .double)
                t.column("addedAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.uniqueKey(["seriesID", "seasonNumber", "episodeNumber"])
            }

            try db.create(table: "file_link") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("mediaFileID", .integer).notNull().indexed()
                    .references("media_file", onDelete: .cascade)
                t.column("movieID", .integer).indexed().references("movie", onDelete: .cascade)
                t.column("episodeID", .integer).indexed().references("episode", onDelete: .cascade)
                t.column("versionLabel", .text)
                t.column("isPrimary", .boolean).notNull().defaults(to: false)
                t.column("createdAt", .datetime).notNull()
                t.check(sql: "(movieID IS NULL) <> (episodeID IS NULL)")
                t.uniqueKey(["mediaFileID", "movieID", "episodeID"])
            }

            try db.create(table: "extra") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("mediaFileID", .integer).notNull().unique()
                    .references("media_file", onDelete: .cascade)
                t.column("movieID", .integer).indexed().references("movie", onDelete: .cascade)
                t.column("seriesID", .integer).indexed().references("series", onDelete: .cascade)
                t.column("title", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("addedAt", .datetime).notNull()
            }

            try db.create(table: "person") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().indexed()
                t.column("tmdbID", .integer).unique()
                t.column("tvmazeID", .integer).unique()
                t.column("profileURL", .text)
            }

            try db.create(table: "credit") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("personID", .integer).notNull().indexed().references("person", onDelete: .cascade)
                t.column("movieID", .integer).indexed().references("movie", onDelete: .cascade)
                t.column("seriesID", .integer).indexed().references("series", onDelete: .cascade)
                t.column("episodeID", .integer).indexed().references("episode", onDelete: .cascade)
                t.column("role", .text).notNull()
                t.column("character", .text)
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
            }

            try db.create(table: "genre") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull().unique(onConflict: .ignore)
                t.column("tmdbID", .integer)
            }
            try db.create(table: "movie_genre") { t in
                t.column("movieID", .integer).notNull().references("movie", onDelete: .cascade)
                t.column("genreID", .integer).notNull().indexed().references("genre", onDelete: .cascade)
                t.primaryKey(["movieID", "genreID"], onConflict: .ignore)
            }
            try db.create(table: "series_genre") { t in
                t.column("seriesID", .integer).notNull().references("series", onDelete: .cascade)
                t.column("genreID", .integer).notNull().indexed().references("genre", onDelete: .cascade)
                t.primaryKey(["seriesID", "genreID"], onConflict: .ignore)
            }

            try db.create(table: "playback_state") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("movieID", .integer).unique().references("movie", onDelete: .cascade)
                t.column("episodeID", .integer).unique().references("episode", onDelete: .cascade)
                t.column("mediaFileID", .integer).references("media_file", onDelete: .setNull)
                t.column("position", .double).notNull().defaults(to: 0)
                t.column("duration", .double)
                t.column("isWatched", .boolean).notNull().defaults(to: false)
                t.column("playCount", .integer).notNull().defaults(to: 0)
                t.column("lastPlayedAt", .datetime).indexed()
                t.column("updatedAt", .datetime).notNull()
                t.check(sql: "(movieID IS NULL) <> (episodeID IS NULL)")
            }

            try db.create(table: "favorite") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("movieID", .integer).unique().references("movie", onDelete: .cascade)
                t.column("seriesID", .integer).unique().references("series", onDelete: .cascade)
                t.column("episodeID", .integer).unique().references("episode", onDelete: .cascade)
                t.column("createdAt", .datetime).notNull()
            }

            try db.create(table: "collection") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("overview", .text)
                t.column("posterURL", .text)
                t.column("tmdbCollectionID", .integer).unique()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            try db.create(table: "collection_item") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("collectionID", .integer).notNull().indexed().references("collection", onDelete: .cascade)
                t.column("movieID", .integer).references("movie", onDelete: .cascade)
                t.column("seriesID", .integer).references("series", onDelete: .cascade)
                t.column("position", .integer).notNull().defaults(to: 0)
                t.column("addedAt", .datetime).notNull()
                t.check(sql: "(movieID IS NULL) <> (seriesID IS NULL)")
                t.uniqueKey(["collectionID", "movieID", "seriesID"])
            }

            try db.create(table: "playlist") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("name", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
            }
            try db.create(table: "playlist_item") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("playlistID", .integer).notNull().indexed().references("playlist", onDelete: .cascade)
                t.column("movieID", .integer).references("movie", onDelete: .cascade)
                t.column("episodeID", .integer).references("episode", onDelete: .cascade)
                t.column("position", .integer).notNull()
                t.column("addedAt", .datetime).notNull()
                t.check(sql: "(movieID IS NULL) <> (episodeID IS NULL)")
            }

            // Full-text index over titles, original titles and cast names.
            // Maintained by `SearchIndex` (not an external-content table,
            // because cast names come from a join). CJK text is stored with
            // one token per character so that substring search works.
            try db.execute(sql: """
                CREATE VIRTUAL TABLE search_index USING fts5(
                    kind UNINDEXED,
                    itemID UNINDEXED,
                    title,
                    originalTitle,
                    people,
                    tokenize = 'unicode61 remove_diacritics 2'
                )
                """)
        }

        migrator.registerMigration("v2_backend") { db in
            try db.create(table: "backend_source") { t in
                t.column("connectionID", .text).notNull()
                t.column("libraryID", .text).notNull().defaults(to: "")
                t.column("sourceID", .integer).notNull().references("source", onDelete: .cascade)
                t.primaryKey(["connectionID", "libraryID"])
            }
            try db.create(table: "backend_job") { t in
                t.column("id", .text).primaryKey()
                t.column("connectionID", .text).notNull()
                t.column("state", .text).notNull()
                t.column("startedAt", .double).notNull()
                t.column("finishedAt", .double)
                t.column("message", .text)
            }
            try db.create(table: "server_binding") { t in
                t.column("connectionID", .text).notNull()
                t.column("libraryID", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("versionID", .text).notNull()
                t.column("mediaFileID", .integer).references("media_file", onDelete: .cascade)
                t.column("movieID", .integer).references("movie", onDelete: .cascade)
                t.column("seriesID", .integer).references("series", onDelete: .cascade)
                t.column("episodeID", .integer).references("episode", onDelete: .cascade)
                t.primaryKey(["connectionID", "libraryID", "itemID", "versionID"])
            }
            try db.create(table: "pending_playback") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("connectionID", .text).notNull()
                t.column("sessionID", .text).notNull()
                t.column("event", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("versionID", .text)
                t.column("position", .double).notNull()
                t.column("duration", .double)
                t.column("paused", .boolean).notNull()
            }
        }
        migrator.registerMigration("v3_probe_state") { db in
            try db.alter(table: "media_file") { $0.add(column: "probeState", .text).notNull().defaults(to: "unprobed") }
            try db.execute(sql: "UPDATE media_file SET probeState = 'ready' WHERE probedAt IS NOT NULL")
        }
        migrator.registerMigration("v4_server_groups") { db in
            try db.create(table: "server_group") { t in
                t.column("connectionID", .text).notNull()
                t.column("groupID", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("collectionID", .integer).references("collection", onDelete: .cascade)
                t.column("playlistID", .integer).references("playlist", onDelete: .cascade)
                t.primaryKey(["connectionID", "groupID", "kind"])
            }
        }
        migrator.registerMigration("v5_playback_method") { db in
            try db.alter(table: "pending_playback") { $0.add(column: "playMethod", .text).notNull().defaults(to: "DirectPlay") }
        }
        migrator.registerMigration("v6_encoder_cleanup") { db in
            // Encoding cleanup is independent from playback reports. No URL or credential is persisted.
            try db.create(table: "pending_encoder_cleanup") { t in
                t.column("connectionID", .text).notNull()
                t.column("sessionID", .text).notNull()
                t.column("playMethod", .text).notNull()
                t.primaryKey(["connectionID", "sessionID"])
            }
        }
        migrator.registerMigration("v7_presentation") { db in
            // Infuse PrePlay extras: title logo, online trailer, watchlist, person bios, multi-source ratings.
            for table in ["movie", "series"] {
                try db.alter(table: table) { t in
                    t.add(column: "logoURL", .text)
                    t.add(column: "trailerURL", .text)
                }
            }
            try db.alter(table: "person") { t in
                t.add(column: "biography", .text)
                t.add(column: "birthday", .text)
                t.add(column: "deathday", .text)
                t.add(column: "birthplace", .text)
                t.add(column: "knownFor", .text)        // JSON [PersonWork]
                t.add(column: "detailFetchedAt", .datetime)
            }
            try db.create(table: "watchlist") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("movieID", .integer).unique().references("movie", onDelete: .cascade)
                t.column("seriesID", .integer).unique().references("series", onDelete: .cascade)
                t.column("episodeID", .integer).unique().references("episode", onDelete: .cascade)
                t.column("createdAt", .datetime).notNull()
            }
            try db.create(table: "external_rating") { t in
                t.column("subject", .text).notNull()     // "imdb:tt…" / "tmdb:movie:1" / "title:…|year"
                t.column("source", .text).notNull()      // douban / imdb / rottentomatoes / metacritic
                t.column("value", .double)
                t.column("display", .text)
                t.column("votes", .integer)
                t.column("url", .text)
                t.column("fetchedAt", .datetime).notNull()
                t.primaryKey(["subject", "source"])
            }
        }
        migrator.registerMigration("v8_source_online") { db in
            // Last known reachability (unplugged disk / offline server). Offline ≠ missing: files keep isMissing = 0.
            try db.alter(table: "source") { t in t.add(column: "isOnline", .boolean).notNull().defaults(to: true) }
        }
        migrator.registerMigration("v9_user_rating") { db in
            // Personal 0–10 rating (Infuse 个人评分). A NULL value is a cleared rating kept as a tombstone for sync.
            try db.create(table: "user_rating") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("movieID", .integer).unique().references("movie", onDelete: .cascade)
                t.column("seriesID", .integer).unique().references("series", onDelete: .cascade)
                t.column("episodeID", .integer).unique().references("episode", onDelete: .cascade)
                t.column("value", .double)
                t.column("updatedAt", .datetime).notNull()
                t.check(sql: "(movieID IS NOT NULL) + (seriesID IS NOT NULL) + (episodeID IS NOT NULL) = 1")
            }
            // Server rating writeback outbox (Plex /:/rate); no URLs or credentials stored.
            try db.create(table: "pending_rating") { t in
                t.column("connectionID", .text).notNull()
                t.column("itemID", .text).notNull()
                t.column("value", .double)
                t.column("updatedAt", .datetime).notNull()
                t.primaryKey(["connectionID", "itemID"])
            }
        }
        migrator.registerMigration("v10_library_gaps") { db in
            try db.alter(table: "playback_state") { t in
                t.add(column: "hiddenFromContinueWatching", .boolean).notNull().defaults(to: false)
            }
            try db.alter(table: "collection") { t in
                t.add(column: "sortOrder", .text)
            }
        }

        migrator.registerMigration("v11_nfo_metadata") { db in
            for table in ["movie", "series"] {
                try db.alter(table: table) { $0.add(column: "nfoDetails", .text) }
            }
        }
        migrator.registerMigration("v12_library_profiles", migrate: Self.migrateProfiles)

        return migrator
    }
}
