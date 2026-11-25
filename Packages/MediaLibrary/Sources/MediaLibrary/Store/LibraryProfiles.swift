import Foundation
import GRDB

public struct LibraryProfile: Codable, Sendable, Equatable, Identifiable, FetchableRecord, PersistableRecord {
    public static let defaultID: Int64 = 1
    public static let databaseTableName = "library_profile"
    public var id: Int64?
    public var name: String
    public var isDefault: Bool { id == Self.defaultID }
}

extension LibraryStore {
    static let activeProfileSQL = "(SELECT profileID FROM library_profile_selection WHERE id = 1)"
    static var activeProfileFilter: SQLExpression { Column("profileID") == SQL(sql: activeProfileSQL).sqlExpression }

    static func activeProfileID(_ db: Database) throws -> Int64 {
        try Int64.fetchOne(db, sql: "SELECT profileID FROM library_profile_selection WHERE id = 1") ?? LibraryProfile.defaultID
    }

    public func profiles() async throws -> [LibraryProfile] {
        try await database.reader.read { try LibraryProfile.order(Column("id")).fetchAll($0) }
    }

    public func activeProfile() async throws -> LibraryProfile? {
        try await database.reader.read { db in
            try LibraryProfile.fetchOne(db, key: Self.activeProfileID(db))
        }
    }

    public func activeProfileID() async throws -> Int64 {
        try await database.reader.read { try Self.activeProfileID($0) }
    }

    public func activeProfileAtStartup() throws -> Int64 {
        try database.reader.read { try Self.activeProfileID($0) }
    }

    public func createProfile(name: String) async throws -> LibraryProfile {
        let name = try Self.profileName(name)
        return try await database.writer.write { try LibraryProfile(id: nil, name: name).insertAndFetch($0) }
    }

    public func renameProfile(id: Int64, name: String) async throws {
        let name = try Self.profileName(name)
        try await database.writer.write { db in
            guard var profile = try LibraryProfile.fetchOne(db, key: id) else { throw MetadataError.itemNotFound }
            profile.name = name
            try profile.update(db)
        }
    }

    public func switchProfile(id: Int64) async throws {
        try await database.writer.write { db in
            guard try LibraryProfile.fetchOne(db, key: id) != nil else { throw MetadataError.itemNotFound }
            try db.execute(sql: "UPDATE library_profile_selection SET profileID = ? WHERE id = 1", arguments: [id])
        }
    }

    public func deleteProfile(id: Int64) async throws {
        guard id != LibraryProfile.defaultID else { throw ProfileError.defaultCannotBeDeleted }
        try await database.writer.write { db in
            if try Self.activeProfileID(db) == id {
                try db.execute(sql: "UPDATE library_profile_selection SET profileID = ? WHERE id = 1",
                               arguments: [LibraryProfile.defaultID])
            }
            _ = try LibraryProfile.deleteOne(db, key: id)
        }
    }

    private static func profileName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 60, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw ProfileError.invalidName
        }
        return name
    }

    private enum ProfileError: LocalizedError {
        case invalidName, defaultCannotBeDeleted

        var errorDescription: String? {
            switch self {
            case .invalidName: "用户名称须为 1–60 个字符"
            case .defaultCannotBeDeleted: "默认用户不能删除"
            }
        }
    }
}

extension LibraryDatabase {
    static func migrateProfiles(_ db: Database) throws {
        try db.create(table: "library_profile") { table in
            table.autoIncrementedPrimaryKey("id")
            table.column("name", .text).notNull().collate(.nocase).unique()
        }
        try db.execute(sql: "INSERT INTO library_profile (id, name) VALUES (?, ?)", arguments: [LibraryProfile.defaultID, "默认用户"])
        try db.create(table: "library_profile_selection") { table in
            table.primaryKey("id", .integer)
            table.column("profileID", .integer).notNull().references("library_profile", onDelete: .restrict)
            table.check(sql: "id = 1")
        }
        try db.execute(sql: "INSERT INTO library_profile_selection (id, profileID) VALUES (1, ?)", arguments: [LibraryProfile.defaultID])

        try db.execute(sql: """
            ALTER TABLE playback_state RENAME TO legacy_playback_state;
            CREATE TABLE playback_state (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                profileID INTEGER NOT NULL REFERENCES library_profile(id) ON DELETE CASCADE,
                movieID INTEGER REFERENCES movie(id) ON DELETE CASCADE,
                episodeID INTEGER REFERENCES episode(id) ON DELETE CASCADE,
                mediaFileID INTEGER REFERENCES media_file(id) ON DELETE SET NULL,
                position DOUBLE NOT NULL DEFAULT 0, duration DOUBLE, isWatched BOOLEAN NOT NULL DEFAULT 0,
                playCount INTEGER NOT NULL DEFAULT 0, lastPlayedAt DATETIME, updatedAt DATETIME NOT NULL,
                hiddenFromContinueWatching BOOLEAN NOT NULL DEFAULT 0,
                CHECK ((movieID IS NULL) <> (episodeID IS NULL)), UNIQUE (profileID, movieID), UNIQUE (profileID, episodeID)
            );
            INSERT INTO playback_state (id, profileID, movieID, episodeID, mediaFileID, position, duration, isWatched,
                playCount, lastPlayedAt, updatedAt, hiddenFromContinueWatching)
            SELECT id, 1, movieID, episodeID, mediaFileID, position, duration, isWatched,
                playCount, lastPlayedAt, updatedAt, hiddenFromContinueWatching FROM legacy_playback_state;
            DROP TABLE legacy_playback_state;
            CREATE INDEX playback_state_profile_recent ON playback_state(profileID, lastPlayedAt);
            """)
        for table in ["favorite", "watchlist", "user_rating"] {
            let fields = table == "user_rating" ? "value, updatedAt" : "createdAt"
            try db.execute(sql: """
                ALTER TABLE \(table) RENAME TO legacy_\(table);
                CREATE TABLE \(table) (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    profileID INTEGER NOT NULL REFERENCES library_profile(id) ON DELETE CASCADE,
                    movieID INTEGER REFERENCES movie(id) ON DELETE CASCADE,
                    seriesID INTEGER REFERENCES series(id) ON DELETE CASCADE,
                    episodeID INTEGER REFERENCES episode(id) ON DELETE CASCADE,
                    \(table == "user_rating" ? "value DOUBLE, updatedAt DATETIME NOT NULL," : "createdAt DATETIME NOT NULL," )
                    UNIQUE (profileID, movieID), UNIQUE (profileID, seriesID), UNIQUE (profileID, episodeID)
                    \(table == "user_rating" ? ", CHECK ((movieID IS NOT NULL) + (seriesID IS NOT NULL) + (episodeID IS NOT NULL) = 1)" : "")
                );
                INSERT INTO \(table) (id, profileID, movieID, seriesID, episodeID, \(fields))
                SELECT id, 1, movieID, seriesID, episodeID, \(fields) FROM legacy_\(table);
                DROP TABLE legacy_\(table);
                """)
        }
        try db.alter(table: "playlist") { $0.add(column: "profileID", .integer).indexed().references("library_profile", onDelete: .cascade) }
        try db.execute(sql: "UPDATE playlist SET profileID = ?", arguments: [LibraryProfile.defaultID])
    }
}
