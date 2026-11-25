import Foundation
import GRDB
import MediaLibrary
import MediaSources

extension FreeFuseBackend {
    /// Group membership is replaced only after all pages have been fetched successfully.
    func synchronizeGroups(connectionID: UUID, server: any ServerLibrary) async throws {
        guard let config = await registry.configuration(id: connectionID) else { throw BackendError.notFound }
        for kind in [ServerGroup.Kind.collection, .playlist] {
            let groups: [ServerGroup]
            do { groups = try await server.groups(kind: kind) }
            catch MediaSourceError.unsupported { continue }
            for group in groups {
                var members: [ServerItem] = []; var offset = 0; var seen = Set<String>()
                while true {
                    try Task.checkCancellation()
                    let page = try await server.items(in: group, offset: offset, limit: 200)
                    let fresh = page.filter { seen.insert($0.id).inserted }
                    if !page.isEmpty && fresh.isEmpty { throw BackendError.invalidResource }
                    members += fresh
                    if page.count < 200 { break }; offset += page.count
                }
                let snapshot = members
                let posterURL = Self.indexedArtwork(group.posterURL, id: group.id, asset: .collection, config: config)
                try await database.writer.write { db in
                    let old = try Row.fetchOne(db, sql: "SELECT * FROM server_group WHERE connectionID = ? AND groupID = ? AND kind = ?",
                        arguments: [connectionID.uuidString, group.id, kind.rawValue])
                    var collectionID: Int64? = old?["collectionID"], playlistID: Int64? = old?["playlistID"]
                    if kind == .collection {
                        if collectionID == nil { collectionID = try MediaLibrary.Collection(name: group.title, posterURL: posterURL).insertAndFetch(db).id }
                        try db.execute(sql: "UPDATE collection SET name = ?, posterURL = ? WHERE id = ?", arguments: [group.title, posterURL, collectionID])
                        try db.execute(sql: "DELETE FROM collection_item WHERE collectionID = ?", arguments: [collectionID])
                    } else {
                        if playlistID == nil { playlistID = try Playlist(profileID: LibraryProfile.defaultID, name: group.title).insertAndFetch(db).id }
                        try db.execute(sql: "UPDATE playlist SET name = ? WHERE id = ?", arguments: [group.title, playlistID])
                        try db.execute(sql: "DELETE FROM playlist_item WHERE playlistID = ?", arguments: [playlistID])
                    }
                    try db.execute(sql: "INSERT OR REPLACE INTO server_group (connectionID, groupID, kind, collectionID, playlistID) VALUES (?, ?, ?, ?, ?)",
                        arguments: [connectionID.uuidString, group.id, kind.rawValue, collectionID, playlistID])
                    for (position, item) in snapshot.enumerated() {
                        guard let binding = try Row.fetchOne(db, sql: "SELECT movieID, seriesID, episodeID FROM server_binding WHERE connectionID = ? AND itemID = ? LIMIT 1", arguments: [connectionID.uuidString, item.id]) else { continue }
                        let movie: Int64? = binding["movieID"], series: Int64? = binding["seriesID"], episode: Int64? = binding["episodeID"]
                        if let collectionID, movie != nil || series != nil {
                            try CollectionItem(collectionID: collectionID, movieID: movie, seriesID: series, position: position).insert(db)
                        } else if let playlistID {
                            if let series {
                                let episodes = try Episode.filter(Column("seriesID") == series).order(Column("seasonNumber"), Column("episodeNumber")).fetchAll(db)
                                for (offset, episode) in episodes.enumerated() { try PlaylistItem(playlistID: playlistID, episodeID: episode.id, position: position * 100000 + offset).insert(db) }
                            } else { try PlaylistItem(playlistID: playlistID, movieID: movie, episodeID: episode, position: position * 100000).insert(db) }
                        }
                    }
                }
            }
        }
    }
}
