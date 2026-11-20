import Darwin
import Foundation
import NetFS

/// SMB share, mounted through NetFS and then browsed like a local folder.
///
/// The share is mounted lazily on first use (`/Volumes/<share>` by default, or `mountPoint`).
/// If the mount disappears (server reboot, Wi-Fi change, sleep) the next call remounts once.
public actor SMBSource: MediaSource {
    public nonisolated let id: UUID
    public nonisolated let kind: SourceKind = .smb
    public nonisolated let displayName: String
    public nonisolated let host: String
    public nonisolated let port: Int?
    public nonisolated let share: String
    public nonisolated let username: String?
    private let password: String?
    /// Custom mount directory. When nil NetFS picks `/Volumes/<share>`.
    public nonisolated let mountPoint: URL?

    public private(set) var mountedURL: URL?
    /// True when this instance created the mount (and so may unmount it).
    private var ownsMount = false

    public init(id: UUID = UUID(), displayName: String? = nil, host: String, port: Int? = nil, share: String,
                username: String? = nil, password: String? = nil, mountPoint: URL? = nil) {
        self.id = id
        self.host = host
        self.port = port
        self.share = share.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.username = username
        self.password = password
        // NetFS refuses mount points reached through symlinks (/tmp, /var → /private/…) with ELOOP.
        self.mountPoint = mountPoint.map { Self.resolved($0) }
        self.displayName = displayName ?? "\(share) on \(host)"
    }

    /// `smb://user@host:port/share` (no password; NetFS gets it separately).
    public nonisolated var shareURL: URL {
        var c = URLComponents()
        c.scheme = "smb"
        c.host = host
        c.port = port
        c.user = username
        c.path = "/" + share
        return c.url!
    }

    // MARK: MediaSource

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

    // MARK: Mounting

    /// Mount (or reuse an existing mount of the same share) and return the local root.
    @discardableResult
    public func mount() async throws -> URL {
        if let mountedURL, Self.isLiveMount(mountedURL) { return mountedURL }
        mountedURL = nil
        if let existing = Self.findExistingMount(host: host, port: port, share: share, user: username) {
            mountedURL = existing
            ownsMount = false
            return existing
        }
        if let mountPoint {
            try? FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        }
        let url = shareURL
        let user = username
        let pass = password
        let mp = mountPoint
        let result: (Int32, [String]) = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: Self.mountSync(url: url, mountPoint: mp, user: user, password: pass))
            }
        }
        let (status, points) = result
        if status == EEXIST, let existing = Self.findExistingMount(host: host, port: port, share: share, user: username) {
            mountedURL = existing
            return existing
        }
        guard status == 0, let first = points.first else {
            if status == EAUTH || status == EACCES || status == EPERM || status == Int32(-6600) {
                throw MediaSourceError.authenticationFailed
            }
            throw MediaSourceError.mountFailed(status)
        }
        let root = URL(fileURLWithPath: first, isDirectory: true)
        mountedURL = root
        ownsMount = true
        return root
    }

    /// Unmount the share if this instance mounted it (or `force` to unmount regardless).
    public func unmount(force: Bool = false) async throws {
        guard let mountedURL else { return }
        defer { self.mountedURL = nil; ownsMount = false }
        guard ownsMount || force else { return }
        try Self.unmountPath(mountedURL.path)
    }

    /// Run `body` against the mount root, remounting once if the mount went stale.
    func withMount<T>(_ body: (URL) throws -> T) async throws -> T {
        let root = try await mount()
        do {
            return try body(root)
        } catch {
            guard Self.isDisconnectError(error) || !Self.isLiveMount(root) else { throw error }
            if ownsMount { try? Self.unmountPath(root.path) }
            mountedURL = nil
            let again = try await mount()
            return try body(again)
        }
    }

    // MARK: Helpers (nonisolated, blocking)

    /// Resolve symlinks in the existing part of the path (the leaf may not exist yet).
    static func resolved(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var tail: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            tail.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        // URL.resolvingSymlinksInPath() strips "/private", which brings the symlink back; use realpath(3).
        var out = existing
        if let rp = realpath(existing.path, nil) {
            out = URL(fileURLWithPath: String(cString: rp), isDirectory: true)
            free(rp)
        }
        for t in tail { out.appendPathComponent(t, isDirectory: true) }
        return out
    }

    private static func mountSync(url: URL, mountPoint: URL?, user: String?, password: String?) -> (Int32, [String]) {
        let open = NSMutableDictionary()
        open[kNAUIOptionKey as String] = kNAUIOptionNoUI as String
        if user == nil { open[kNetFSUseGuestKey as String] = true }
        // Don't piggy-back on an existing authenticated session to the same server: the credentials
        // we were given must be verified (and a stale session must not be reused after a reconnect).
        open[kNetFSForceNewSessionKey as String] = true
        let mountOpts = NSMutableDictionary()
        mountOpts[kNetFSSoftMountKey as String] = true
        if mountPoint != nil { mountOpts[kNetFSMountAtMountDirKey as String] = true }
        var points: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(url as CFURL, mountPoint as CFURL?, user as CFString?, password as CFString?,
                                       open as CFMutableDictionary, mountOpts as CFMutableDictionary, &points)
        let arr = (points?.takeRetainedValue() as? [String]) ?? []
        return (status, arr)
    }

    static func unmountPath(_ path: String) throws {
        if Darwin.unmount(path, 0) == 0 { return }
        if Darwin.unmount(path, MNT_FORCE) == 0 { return }
        // Fall back to umount(8), which goes through the same checks but handles autofs edge cases.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/umount")
        p.arguments = [path]
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 { throw MediaSourceError.mountFailed(errno) }
    }

    static func isDisconnectError(_ error: Error) -> Bool {
        let ns = error as NSError
        let codes: Set<Int> = [Int(ENOTCONN), Int(EIO), Int(ETIMEDOUT), Int(ESTALE), Int(ENXIO), Int(ENETRESET),
                               Int(ECONNRESET), Int(EPIPE)]
        if ns.domain == NSPOSIXErrorDomain, codes.contains(ns.code) { return true }
        if let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError, u.domain == NSPOSIXErrorDomain,
           codes.contains(u.code) { return true }
        return false
    }

    /// Mounted SMB filesystems: (mount-from, mount-on).
    static func smbMounts() -> [(from: String, on: String)] { mounts(type: "smbfs") }

    /// Mounted filesystems of one type ("smbfs", "nfs"): (mount-from, mount-on).
    static func mounts(type wanted: String) -> [(from: String, on: String)] {
        var buf: UnsafeMutablePointer<statfs>?
        let n = getmntinfo(&buf, MNT_NOWAIT)
        guard n > 0, let buf else { return [] }
        var out: [(String, String)] = []
        for i in 0..<Int(n) {
            var fs = buf[i]
            let type = withUnsafePointer(to: &fs.f_fstypename) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            guard type == wanted else { continue }
            let from = withUnsafePointer(to: &fs.f_mntfromname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            let on = withUnsafePointer(to: &fs.f_mntonname) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            out.append((from, on))
        }
        return out
    }

    static func isLiveMount(_ url: URL) -> Bool {
        // No realpath here: stat()ing a dead mount can block until the soft-mount timeout.
        func norm(_ p: String) -> String {
            var p = URL(fileURLWithPath: p).standardizedFileURL.path
            for pre in ["/var/", "/tmp/", "/etc/"] where p.hasPrefix(pre) { p = "/private" + p }
            if p.count > 1, p.hasSuffix("/") { p.removeLast() }
            return p
        }
        let want = norm(url.path)
        return smbMounts().contains { norm($0.on) == want }
    }

    /// Match "//user@host:port/share" (user and port optional) against an existing smbfs mount.
    static func findExistingMount(host: String, port: Int?, share: String, user: String?) -> URL? {
        for m in smbMounts() {
            guard let parsed = parseMountFrom(m.from) else { continue }
            guard parsed.host.caseInsensitiveCompare(host) == .orderedSame,
                  parsed.share.caseInsensitiveCompare(share) == .orderedSame else { continue }
            if let port, let p = parsed.port, p != port { continue }
            if port != nil, port != 445, parsed.port == nil { continue }
            if let user, let u = parsed.user, u.caseInsensitiveCompare(user) != .orderedSame { continue }
            return URL(fileURLWithPath: m.on, isDirectory: true)
        }
        return nil
    }

    static func parseMountFrom(_ s: String) -> (user: String?, host: String, port: Int?, share: String)? {
        guard s.hasPrefix("//") else { return nil }
        var rest = Substring(s.dropFirst(2))
        var user: String?
        if let at = rest.lastIndex(of: "@") {
            user = String(rest[..<at]).removingPercentEncoding
            if let semi = user?.firstIndex(of: ";") { user = String(user![user!.index(after: semi)...]) } // DOMAIN;user
            rest = rest[rest.index(after: at)...]
        }
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        var hostPart = String(rest[..<slash])
        let share = String(rest[rest.index(after: slash)...]).removingPercentEncoding ?? ""
        var port: Int?
        if let colon = hostPart.lastIndex(of: ":"), let p = Int(hostPart[hostPart.index(after: colon)...]) {
            port = p
            hostPart = String(hostPart[..<colon])
        }
        return (user, hostPart, port, share)
    }
}
