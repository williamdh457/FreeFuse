import Darwin
import Foundation
import NetFS

/// NFS export, mounted through NetFS (`nfs://host/export`) and browsed like a local folder — the same
/// lazy mount / reuse / remount-once logic as `SMBSource`. (Infuse links libnfs and talks NFS itself;
/// mounting avoids an extra dependency and lets the system NFS client handle locking and caching.)
public actor NFSSource: MediaSource {
    public nonisolated let id: UUID
    public nonisolated let kind: SourceKind = .nfs
    public nonisolated let displayName: String
    public nonisolated let host: String
    /// Server export path, e.g. "/volume1/video".
    public nonisolated let export: String
    public nonisolated let mountPoint: URL?
    public private(set) var mountedURL: URL?
    private var ownsMount = false
    private var activeMount: Task<(URL, Bool), Error>?

    public init(id: UUID = UUID(), displayName: String? = nil, host: String, export: String, mountPoint: URL? = nil) {
        self.id = id
        self.host = host
        self.export = SourcePath.normalize(export)
        self.mountPoint = mountPoint.map { SMBSource.resolved($0) }
        self.displayName = displayName ?? "\(self.export) on \(host)"
    }

    public nonisolated var exportURL: URL {
        var c = URLComponents()
        c.scheme = "nfs"; c.host = host; c.path = export
        return c.url!
    }

    public func list(path: String) async throws -> [SourceEntry] {
        try await withMount { root in try LocalSource.listDirectory(root: root, path: path) }
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        try await withMount { root in try LocalSource.playable(root: root, entry: entry) }
    }

    public func testConnection() async throws {
        let root = try await mount()
        _ = try FileManager.default.contentsOfDirectory(atPath: root.path)
    }

    /// Checks whether an already-mounted NFS export is readable without triggering `NetFSMountURLSync`.
    /// Returns `nil` when the export is not currently mounted.
    public func probeExistingMount() -> Bool? {
        let root: URL?
        if let mountedURL, Self.isLiveMount(mountedURL) {
            root = mountedURL
        } else if let existing = Self.findExistingMount(host: host, export: export) {
            mountedURL = existing
            ownsMount = false
            root = existing
        } else {
            mountedURL = nil
            root = nil
        }
        guard let root else { return nil }
        return (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil
    }

    /// Lightweight pure-userspace reachability check for background polling only.
    public func isServerReachable() async -> Bool {
        await SMBSource.isHostReachable(host: host, port: 2049, timeout: 3)
    }

    @discardableResult
    public func mount() async throws -> URL {
        if let mountedURL, Self.isLiveMount(mountedURL) { return mountedURL }
        mountedURL = nil
        if let existing = Self.findExistingMount(host: host, export: export) { mountedURL = existing; ownsMount = false; return existing }
        if let activeMount { return try await activeMount.value.0 }
        let host = self.host, export = self.export, url = exportURL, mp = mountPoint
        let task = Task<(URL, Bool), Error> {
            if let mp { try? FileManager.default.createDirectory(at: mp, withIntermediateDirectories: true) }
            let (status, points): (Int32, [String]) = await withCheckedContinuation { cont in
                DispatchQueue.global(qos: .userInitiated).async {
                    let open = NSMutableDictionary()
                    open[kNAUIOptionKey as String] = kNAUIOptionNoUI as String
                    let opts = NSMutableDictionary()
                    opts[kNetFSSoftMountKey as String] = true
                    if mp != nil { opts[kNetFSMountAtMountDirKey as String] = true }
                    var out: Unmanaged<CFArray>?
                    let st = NetFSMountURLSync(url as CFURL, mp as CFURL?, nil, nil, open as CFMutableDictionary, opts as CFMutableDictionary, &out)
                    cont.resume(returning: (st, (out?.takeRetainedValue() as? [String]) ?? []))
                }
            }
            if status == EEXIST, let existing = Self.findExistingMount(host: host, export: export) { return (existing, false) }
            guard status == 0, let first = points.first else {
                if status == EACCES || status == EPERM || status == EAUTH { throw MediaSourceError.authenticationFailed }
                throw MediaSourceError.mountFailed(status)
            }
            return (URL(fileURLWithPath: first, isDirectory: true), true)
        }
        activeMount = task
        defer { activeMount = nil }
        let (root, owned) = try await task.value
        mountedURL = root; ownsMount = owned
        return root
    }

    public func unmount(force: Bool = false) async throws {
        guard let mountedURL else { return }
        defer { self.mountedURL = nil; ownsMount = false }
        guard ownsMount || force else { return }
        try SMBSource.unmountPath(mountedURL.path)
    }

    func withMount<T>(_ body: (URL) throws -> T) async throws -> T {
        let root = try await mount()
        do { return try body(root) } catch {
            guard SMBSource.isDisconnectError(error) || !Self.isLiveMount(root) else { throw error }
            if ownsMount { try? SMBSource.unmountPath(root.path) }
            mountedURL = nil
            return try body(try await mount())
        }
    }

    static func isLiveMount(_ url: URL) -> Bool {
        let want = url.standardizedFileURL.path
        return SMBSource.mounts(type: "nfs").contains { URL(fileURLWithPath: $0.on).standardizedFileURL.path == want }
    }

    /// nfs mounts show "host:/export" as the source.
    static func findExistingMount(host: String, export: String) -> URL? {
        for m in SMBSource.mounts(type: "nfs") {
            guard let parsed = parseMountFrom(m.from), parsed.host.caseInsensitiveCompare(host) == .orderedSame,
                  SourcePath.normalize(parsed.export) == export else { continue }
            return URL(fileURLWithPath: m.on, isDirectory: true)
        }
        return nil
    }

    static func parseMountFrom(_ s: String) -> (host: String, export: String)? {
        guard let colon = s.firstIndex(of: ":"), s[s.index(after: colon)...].hasPrefix("/") else { return nil }
        return (String(s[..<colon]), String(s[s.index(after: colon)...]))
    }
}

extension NFSSource: FileOperations {
    /// NFS exports have no Trash; deletion is permanent.
    public nonisolated var deletionIsPermanent: Bool { true }
    public func rename(_ entry: SourceEntry, to newName: String) async throws -> SourceEntry {
        try await withMount { root in try LocalSource.renameFile(root: root, entry: entry, to: newName) }
    }
    public func delete(_ entry: SourceEntry) async throws {
        try await withMount { root in try LocalSource.trashFile(root: root, entry: entry, allowPermanent: true) }
    }
}
