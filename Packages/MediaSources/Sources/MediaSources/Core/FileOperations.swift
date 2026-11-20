import Foundation

/// Optional rename / delete support (Infuse 设置 › 通用 › 文件管理). Media servers never implement it.
public protocol FileOperations: MediaSource {
    /// Renames the entry in place (same folder). Returns the updated entry.
    func rename(_ entry: SourceEntry, to newName: String) async throws -> SourceEntry
    /// Deletes the entry. Local/SMB move it to the Trash when the volume has one; remote protocols delete for good.
    func delete(_ entry: SourceEntry) async throws
    /// True when `delete` cannot be undone (no Trash on that protocol).
    var deletionIsPermanent: Bool { get }
    /// False when this particular source can't (e.g. a cloud provider without rename/delete endpoints).
    var fileOperationsAvailable: Bool { get }
}

public extension FileOperations {
    var fileOperationsAvailable: Bool { true }
}

public enum FileOperationNames {
    /// Rejects separators, empty names, "." / ".." and names that would hide the file.
    public static func validate(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", !trimmed.hasPrefix("."),
              !trimmed.contains("/"), !trimmed.contains("\0"), !trimmed.contains(":") else {
            throw MediaSourceError.invalidConfiguration("文件名无效")
        }
        return trimmed
    }
}

extension LocalSource: FileOperations {
    public var deletionIsPermanent: Bool { false }
    public func rename(_ entry: SourceEntry, to newName: String) async throws -> SourceEntry {
        try Self.renameFile(root: rootURL, entry: entry, to: newName)
    }
    public func delete(_ entry: SourceEntry) async throws { try Self.trashFile(root: rootURL, entry: entry, allowPermanent: false) }

    static func url(root: URL, path: String) -> URL {
        var url = root
        for c in SourcePath.components(path) { url.appendPathComponent(c) }
        return url
    }
    static func renameFile(root: URL, entry: SourceEntry, to newName: String) throws -> SourceEntry {
        let name = try FileOperationNames.validate(newName)
        let from = url(root: root, path: entry.path)
        let toPath = SourcePath.join(SourcePath.parent(entry.path), name)
        let to = url(root: root, path: toPath)
        guard !FileManager.default.fileExists(atPath: to.path) else { throw MediaSourceError.invalidConfiguration("已存在同名文件") }
        try FileManager.default.moveItem(at: from, to: to)
        var e = entry; e.name = name; e.path = toPath; return e
    }
    /// Moves to the Trash. Without a Trash (most SMB mounts) the file is removed only when `allowPermanent`
    /// (the UI then warned that deletion is permanent); local volumes never fall back silently.
    static func trashFile(root: URL, entry: SourceEntry, allowPermanent: Bool) throws {
        let target = url(root: root, path: entry.path)
        guard FileManager.default.fileExists(atPath: target.path) else { throw MediaSourceError.notFound(entry.path) }
        do { try FileManager.default.trashItem(at: target, resultingItemURL: nil) }
        catch {
            guard allowPermanent else { throw MediaSourceError.unsupported("该卷不支持废纸篓，未删除") }
            try FileManager.default.removeItem(at: target)
        }
    }
}

extension SMBSource: FileOperations {
    /// SMB mounts usually have no Trash; `trashItem` falls back to deletion.
    public nonisolated var deletionIsPermanent: Bool { true }
    public func rename(_ entry: SourceEntry, to newName: String) async throws -> SourceEntry {
        try await withMount { root in try LocalSource.renameFile(root: root, entry: entry, to: newName) }
    }
    public func delete(_ entry: SourceEntry) async throws {
        try await withMount { root in try LocalSource.trashFile(root: root, entry: entry, allowPermanent: true) }
    }
}

extension WebDAVSource: FileOperations {
    public var deletionIsPermanent: Bool { true }
    public func rename(_ entry: SourceEntry, to newName: String) async throws -> SourceEntry {
        let name = try FileOperationNames.validate(newName)
        let toPath = SourcePath.join(SourcePath.parent(entry.path), name)
        var req = URLRequest(url: baseURL.appendingSourcePath(entry.path, directory: entry.isDirectory))
        req.httpMethod = "MOVE"
        req.setValue(baseURL.appendingSourcePath(toPath, directory: entry.isDirectory).absoluteString, forHTTPHeaderField: "Destination")
        req.setValue("F", forHTTPHeaderField: "Overwrite")
        _ = try await send(req)
        var e = entry; e.name = name; e.path = toPath; return e
    }
    public func delete(_ entry: SourceEntry) async throws {
        var req = URLRequest(url: baseURL.appendingSourcePath(entry.path, directory: entry.isDirectory))
        req.httpMethod = "DELETE"
        _ = try await send(req)
    }
}
