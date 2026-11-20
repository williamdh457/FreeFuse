import Foundation
import GRDB
import MediaSources

extension FreeFuseBackend {
    /// Persist before sending stop, so offline/failed shutdown cleanup can be retried after restart.
    /// A detached, bounded operation also survives cancellation of the playback/open caller.
    func stopNegotiatedSession(_ session: ServerPlaybackSession, server: any ServerLibrary) async throws {
        guard session.sourceID == server.id else { throw BackendError.invalidResource }
        let database = database
        let cleanup = Task.detached {
            let needsEncoder = session.streamKind == .hls
            if needsEncoder {
                let connection = session.sourceID.uuidString; let sessionID = session.playSessionID; let method = session.playMethod.rawValue
                try await database.writer.write { db in
                    try db.execute(sql: "INSERT OR IGNORE INTO pending_encoder_cleanup (connectionID, sessionID, playMethod) VALUES (?, ?, ?)",
                        arguments: [connection, sessionID, method])
                }
            }
            try await server.stopPlayback(session)
            if needsEncoder {
                let connection = session.sourceID.uuidString; let sessionID = session.playSessionID
                try await database.writer.write { db in
                    try db.execute(sql: "DELETE FROM pending_encoder_cleanup WHERE connectionID = ? AND sessionID = ?", arguments: [connection, sessionID])
                }
            }
        }
        try await cleanup.value
    }

    /// Retry encoding cleanup independently from the progress-report queue. Call explicitly at startup
    /// or through flushPlaybackReports; this method never calls report flushing recursively.
    public func flushEncoderCleanup() async throws {
        let rows = try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT connectionID, sessionID, playMethod FROM pending_encoder_cleanup ORDER BY connectionID, sessionID").map {
                EncoderCleanupRow(connection: $0["connectionID"], sessionID: $0["sessionID"], playMethod: $0["playMethod"])
            }
        }
        var blocked = Set<String>()
        for row in rows {
            guard !blocked.contains(row.connection), let connection = UUID(uuidString: row.connection),
                  let method = ServerPlayMethod(rawValue: row.playMethod), method != .directPlay else { continue }
            do {
                let server = try await server(connectionID: connection)
                // Cleanup only needs server identity + opaque session ID. This inert placeholder is never opened.
                let session = ServerPlaybackSession(sourceID: connection, playable: .init(url: URL(fileURLWithPath: "/")),
                    playSessionID: row.sessionID, playMethod: method, streamKind: .hls)
                try await server.stopPlayback(session)
                try await database.writer.write { db in
                    try db.execute(sql: "DELETE FROM pending_encoder_cleanup WHERE connectionID = ? AND sessionID = ?",
                        arguments: [row.connection, row.sessionID])
                }
            } catch { blocked.insert(row.connection) }
        }
    }
}

private struct EncoderCleanupRow: Sendable {
    let connection: String
    let sessionID: String
    let playMethod: String
}
