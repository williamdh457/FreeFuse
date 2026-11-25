import Foundation
import GRDB
import MediaLibrary
import MediaSources

/// Personal ratings: stored locally, written back to servers that support numeric user ratings (Plex),
/// through a durable outbox so offline changes reach the server later.
extension FreeFuseBackend {
    public func setUserRating(_ ref: MediaItemRef, _ value: Double?, profileID: Int64? = nil) async throws {
        let owner: Int64
        if let profileID { owner = profileID } else { owner = try await store.activeProfileID() }
        try await store.setUserRating(ref, value, profileID: owner)
        guard owner == LibraryProfile.defaultID else { return }
        let targets = try await serverTargets(for: ref)
        guard !targets.isEmpty else { return }
        try await database.writer.write { db in
            for t in targets {
                try db.execute(sql: "INSERT OR REPLACE INTO pending_rating (connectionID, itemID, value, updatedAt) VALUES (?, ?, ?, ?)",
                               arguments: [t.connectionID.uuidString, t.itemID, value, Date()])
            }
        }
        try? await flushPendingRatings()
    }

    /// Direct Mode (server browse without a library item): straight to the server.
    public func setServerUserRating(connectionID: UUID, itemID: String, _ value: Double?) async throws {
        guard try await store.activeProfileID() == LibraryProfile.defaultID else { throw BackendError.unsupported }
        try await server(connectionID: connectionID).setUserRating(value, itemID: itemID)
    }

    public func userRating(_ ref: MediaItemRef) async -> Double? { try? await store.userRating(ref) }

    /// Distinct server items bound to a library movie/episode on servers that accept user ratings.
    func serverTargets(for ref: MediaItemRef) async throws -> [(connectionID: UUID, itemID: String)] {
        let column: String
        switch ref { case .movie: column = "movieID"; case .episode: column = "episodeID"; case .series: return [] }
        let rows: [(String, String)] = try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT DISTINCT connectionID, itemID FROM server_binding WHERE \(column) = ?", arguments: [ref.id])
                .map { ($0["connectionID"], $0["itemID"]) }
        }
        var out: [(UUID, String)] = []
        for (connection, itemID) in rows {
            guard let id = UUID(uuidString: connection), let server = try? await server(connectionID: id), server.supportsUserRating else { continue }
            out.append((id, itemID))
        }
        return out
    }

    /// Sends queued ratings; failures stay queued (latest value per item wins).
    public func flushPendingRatings() async throws {
        let rows: [(String, String, Double?, Date)] = try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM pending_rating").map { ($0["connectionID"], $0["itemID"], $0["value"], $0["updatedAt"]) }
        }
        for (connection, itemID, value, stamp) in rows {
            guard let id = UUID(uuidString: connection) else { continue }
            do {
                try await server(connectionID: id).setUserRating(value, itemID: itemID)
                try await database.writer.write { db in
                    try db.execute(sql: "DELETE FROM pending_rating WHERE connectionID = ? AND itemID = ? AND updatedAt = ?", arguments: [connection, itemID, stamp])
                }
            } catch MediaSourceError.unsupported {
                try await database.writer.write { db in try db.execute(sql: "DELETE FROM pending_rating WHERE connectionID = ? AND itemID = ?", arguments: [connection, itemID]) }
            } catch { continue }
        }
    }
}
