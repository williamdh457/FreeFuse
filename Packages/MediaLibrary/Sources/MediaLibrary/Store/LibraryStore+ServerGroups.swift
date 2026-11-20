import GRDB

public enum LibraryActionError: Error, Sendable { case serverManagedGroup }

extension LibraryStore {
    static func requireEditable(_ db: Database, collectionID: Int64? = nil, playlistID: Int64? = nil) throws {
        let column = collectionID != nil ? "collectionID" : "playlistID"
        let id = collectionID ?? playlistID!
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM server_group WHERE \(column) = ?", arguments: [id]) ?? 0
        if count > 0 { throw LibraryActionError.serverManagedGroup }
    }
}
