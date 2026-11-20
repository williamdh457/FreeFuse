import Foundation
import MediaLibrary
import MediaSources

/// Rename / delete on file shares (Infuse 文件管理). The library follows the change without a rescan.
extension FreeFuseBackend {
    public struct FileCapabilities: Sendable, Equatable {
        public var canRename: Bool
        public var canDelete: Bool
        /// No Trash on this protocol: the UI must warn before deleting.
        public var deletionIsPermanent: Bool
    }

    public func fileCapabilities(connectionID: UUID) async -> FileCapabilities? {
        guard let source = try? await registry.source(id: connectionID), let ops = source as? any FileOperations, ops.fileOperationsAvailable else { return nil }
        return FileCapabilities(canRename: true, canDelete: true, deletionIsPermanent: ops.deletionIsPermanent)
    }

    @discardableResult
    public func renameFile(connectionID: UUID, entry: SourceEntry, to newName: String) async throws -> SourceEntry {
        guard let ops = try await registry.source(id: connectionID) as? any FileOperations else { throw BackendError.unsupported }
        let renamed = try await ops.rename(entry, to: newName)
        try await store.renameFiles(from: resourceURL(connection: connectionID, path: entry.path).absoluteString,
                                    to: resourceURL(connection: connectionID, path: renamed.path).absoluteString,
                                    oldPath: entry.path, newPath: renamed.path)
        return renamed
    }

    public func deleteFile(connectionID: UUID, entry: SourceEntry) async throws {
        guard let ops = try await registry.source(id: connectionID) as? any FileOperations else { throw BackendError.unsupported }
        try await ops.delete(entry)
        try await store.removeFiles(url: resourceURL(connection: connectionID, path: entry.path).absoluteString)
    }

    /// Library item → its file on a share (for 详情页 › 文件管理).
    public func fileLocation(fileID: Int64) async throws -> (connectionID: UUID, entry: SourceEntry)? {
        guard let file = try await database.reader.read({ try MediaFile.fetchOne($0, key: fileID) }),
              let url = URL(string: file.url), url.scheme == "freefuse", let host = url.host, let id = UUID(uuidString: host) else { return nil }
        return (id, SourceEntry(name: file.fileName, isDirectory: false, size: file.size, modified: file.modifiedAt, path: url.path))
    }
}
