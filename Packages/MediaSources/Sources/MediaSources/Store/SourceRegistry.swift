import Foundation

/// Persisted description of a source. **Never contains secrets** – passwords and tokens live in the
/// Keychain (`KeychainStore`), keyed by `id`.
public struct SourceConfiguration: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var kind: SourceKind
    public var displayName: String
    /// Local root (file URL), WebDAV base URL, or media-server URL.
    public var url: URL?
    /// SMB host / port / share.
    public var host: String?
    public var port: Int?
    public var share: String?
    /// SMB custom mount point (nil → /Volumes/<share>).
    public var mountPoint: URL?
    public var username: String?
    public var webDAVAuth: WebDAVSource.AuthScheme?
    /// FTP: TLS mode and whether self-signed certificates are accepted.
    public var ftpSecurity: FTPSource.Security?
    public var allowInvalidCertificates: Bool?
    /// Explicit user opt-in for plaintext HTTP on private LAN / loopback NAS servers (FnOS / ZSpace).
    public var allowInsecureHTTP: Bool?
    /// Monotonic configuration revision incremented on origin/account/credential changes to invalidate stale sessions.
    public var configRevision: Int?
    public var cloudProvider: CloudProvider?
    /// Jellyfin/Emby user id learned at login (not secret).
    public var serverUserID: String?
    public var indexing: SourceIndexingOptions?
    public var dateAdded: Date
    /// Local sources: the volume the root lives on, so an unplugged disk (or an empty leftover mount point)
    /// reads as offline rather than as deleted files, and a remounted/renamed volume can be found again.
    public var volumeUUID: String?
    public var volumeName: String?
    /// Root path relative to the volume's mount point.
    public var volumeRelativePath: String?

    public init(id: UUID = UUID(), kind: SourceKind, displayName: String, url: URL? = nil, host: String? = nil,
                port: Int? = nil, share: String? = nil, mountPoint: URL? = nil, username: String? = nil,
                webDAVAuth: WebDAVSource.AuthScheme? = nil, serverUserID: String? = nil, dateAdded: Date = Date()) {
        self.id = id; self.kind = kind; self.displayName = displayName; self.url = url; self.host = host
        self.port = port; self.share = share; self.mountPoint = mountPoint; self.username = username
        self.webDAVAuth = webDAVAuth; self.serverUserID = serverUserID; self.dateAdded = dateAdded
    }

    // Convenience constructors
    public static func local(_ root: URL, name: String? = nil) -> SourceConfiguration {
        SourceConfiguration(kind: .local, displayName: name ?? root.lastPathComponent, url: root)
    }

    public static func smb(host: String, port: Int? = nil, share: String, username: String?, name: String? = nil,
                           mountPoint: URL? = nil) -> SourceConfiguration {
        SourceConfiguration(kind: .smb, displayName: name ?? "\(share) on \(host)", host: host, port: port, share: share,
                            mountPoint: mountPoint, username: username)
    }

    public static func webdav(_ url: URL, username: String?, auth: WebDAVSource.AuthScheme = .automatic,
                              name: String? = nil) -> SourceConfiguration {
        SourceConfiguration(kind: .webdav, displayName: name ?? url.host() ?? "WebDAV", url: url, username: username,
                            webDAVAuth: auth)
    }

    public static func jellyfin(_ url: URL, username: String, emby: Bool = false, name: String? = nil) -> SourceConfiguration {
        SourceConfiguration(kind: emby ? .emby : .jellyfin, displayName: name ?? url.host() ?? "Jellyfin", url: url,
                            username: username)
    }

    /// `ftp://host:port/path` (or `ftps://` for implicit TLS); credentials go to the Keychain.
    public static func ftp(_ url: URL, username: String?, security: FTPSource.Security = .none, allowInvalidCertificates: Bool = false,
                           name: String? = nil) -> SourceConfiguration {
        var c = SourceConfiguration(kind: .ftp, displayName: name ?? url.host() ?? "FTP", url: url, username: username)
        c.ftpSecurity = url.scheme?.lowercased() == "ftps" ? .implicit : security
        c.allowInvalidCertificates = allowInvalidCertificates
        return c
    }

    /// NFS export (`nfs://host/export`), mounted with NetFS.
    public static func nfs(host: String, export: String, name: String? = nil) -> SourceConfiguration {
        var c = SourceConfiguration(kind: .nfs, displayName: name ?? "\(export) on \(host)", host: host)
        c.share = export
        return c
    }

    /// UPnP/DLNA media server by its device description URL (SSDP LOCATION).
    public static func upnp(_ descriptionURL: URL, name: String? = nil) -> SourceConfiguration {
        SourceConfiguration(kind: .upnp, displayName: name ?? descriptionURL.host() ?? "UPnP", url: descriptionURL)
    }

    public static func plex(_ url: URL, name: String? = nil) -> SourceConfiguration {
        SourceConfiguration(kind: .plex, displayName: name ?? url.host() ?? "Plex", url: url)
    }

    public static func fnos(_ url: URL, username: String, name: String? = nil, allowInsecureHTTP: Bool = false) -> SourceConfiguration {
        var c = SourceConfiguration(kind: .fnos, displayName: name ?? url.host() ?? "飞牛影视", url: url, username: username)
        if allowInsecureHTTP { c.allowInsecureHTTP = true }
        return c
    }

    public static func zspace(_ url: URL, username: String, name: String? = nil, allowInsecureHTTP: Bool = false) -> SourceConfiguration {
        var c = SourceConfiguration(kind: .zspace, displayName: name ?? url.host() ?? "极空间", url: url, username: username)
        if allowInsecureHTTP { c.allowInsecureHTTP = true }
        return c
    }

    public static func cloud(_ provider: CloudProvider, id: UUID = UUID(), name: String? = nil) -> SourceConfiguration {
        var c = SourceConfiguration(id: id, kind: .cloud, displayName: name ?? provider.displayName)
        c.cloudProvider = provider
        return c
    }
}

/// Saved sources, persisted as JSON at `~/Library/Application Support/FreeFuse/sources.json`.
public actor SourceRegistry {
    public static var defaultFileURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("sources.json")
    }

    private struct FileFormat: Codable {
        var version: Int
        var sources: [SourceConfiguration]
    }

    public nonisolated let fileURL: URL
    public nonisolated let keychain: KeychainStore
    public private(set) var configurations: [SourceConfiguration] = []
    private let factory: @Sendable (SourceConfiguration, KeychainStore) throws -> any MediaSource
    private var live: [UUID: any MediaSource] = [:]

    public init(fileURL: URL = SourceRegistry.defaultFileURL, keychain: KeychainStore = KeychainStore(),
                factory: @escaping @Sendable (SourceConfiguration, KeychainStore) throws -> any MediaSource = { try SourceRegistry.makeSource($0, keychain: $1) }) {
        self.factory = factory
        self.fileURL = fileURL
        self.keychain = keychain
        self.configurations = (try? Self.read(fileURL)) ?? []
    }

    private static func read(_ url: URL) throws -> [SourceConfiguration] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try dec.decode(FileFormat.self, from: data).sources
    }

    /// Re-read from disk (e.g. after another process changed it).
    public func reload() throws {
        configurations = try Self.read(fileURL)
        live.removeAll()
    }

    private func save(_ list: [SourceConfiguration]? = nil) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(FileFormat(version: 1, sources: list ?? configurations))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func configuration(id: UUID) -> SourceConfiguration? { configurations.first { $0.id == id } }

    private static func originChanged(_ a: URL?, _ b: URL?) -> Bool {
        a.flatMap(NASServerValidation.canonicalOrigin) != b.flatMap(NASServerValidation.canonicalOrigin)
    }

    /// Add a source. `password` (SMB/WebDAV/Jellyfin) or `token` (Plex) goes to the Keychain.
    public func add(_ config: SourceConfiguration, password: String? = nil, token: String? = nil) throws {
        try validate(config)
        var stored = config
        if let existing = configuration(id: config.id) {
            let bindingChanged = Self.originChanged(existing.url, config.url) || existing.username != config.username
            let changed = password != nil || token != nil || bindingChanged
            if changed {
                let nextRev = max(existing.configRevision ?? 0, config.configRevision ?? 0, (try? keychain.configRevision(for: config.id)) ?? 0) + 1
                stored.configRevision = nextRev
                try keychain.setConfigRevision(nextRev, for: config.id)
                try keychain.delete(.session, for: config.id)
            } else {
                stored.configRevision = max(existing.configRevision ?? 1, config.configRevision ?? 1)
            }
            if bindingChanged {
                if password == nil { try keychain.delete(.password, for: config.id) }
                if token == nil { try keychain.delete(.plexToken, for: config.id) }
            }
        } else {
            let storedRev = (try? keychain.configRevision(for: config.id)) ?? 0
            let initialRev = max(1, config.configRevision ?? 1, storedRev > 0 ? storedRev + 1 : 1)
            stored.configRevision = initialRev
            try keychain.setConfigRevision(initialRev, for: config.id)
        }
        if let password { try keychain.setPassword(password, for: config.id) }
        if let token { try keychain.setString(token, .plexToken, for: config.id) }
        configurations.removeAll { $0.id == config.id }
        configurations.append(stored)
        live[config.id] = nil
        try save()
    }

    /// Update the stored config; pass a password/token only to change it.
    public func update(_ config: SourceConfiguration, password: String? = nil, token: String? = nil) throws {
        try validate(config)
        guard let i = configurations.firstIndex(where: { $0.id == config.id }) else {
            throw MediaSourceError.notFound(config.id.uuidString)
        }
        var stored = config
        let existing = configurations[i]
        let bindingChanged = Self.originChanged(existing.url, config.url) || existing.username != config.username
        let changed = password != nil || token != nil || bindingChanged
        if changed {
            let nextRev = max(existing.configRevision ?? 0, config.configRevision ?? 0, (try? keychain.configRevision(for: config.id)) ?? 0) + 1
            stored.configRevision = nextRev
            try keychain.setConfigRevision(nextRev, for: config.id)
            try keychain.delete(.session, for: config.id)
        } else {
            stored.configRevision = max(existing.configRevision ?? 1, config.configRevision ?? 1)
        }
        if bindingChanged {
            if password == nil { try keychain.delete(.password, for: config.id) }
            if token == nil { try keychain.delete(.plexToken, for: config.id) }
        }
        if let password { try keychain.setPassword(password, for: config.id) }
        if let token { try keychain.setString(token, .plexToken, for: config.id) }
        configurations[i] = stored
        live[config.id] = nil
        try save()
    }

    /// Remove the config and every secret Keychain item for it, while preserving an incremented
    /// `configRevision` tombstone so any in-flight login cannot write back a stale `.session`.
    public func remove(id: UUID) async throws {
        if let smb = live[id] as? SMBSource { try? await smb.unmount() }
        let existingRev = configuration(id: id)?.configRevision ?? 0
        let storedRev = try keychain.configRevision(for: id) ?? 0
        let tombstoneRev = max(existingRev, storedRev) + 1
        // 1) Write incremented configRevision tombstone first to close any concurrent login writeback window.
        try keychain.setConfigRevision(tombstoneRev, for: id)
        // 2) Delete all secret Keychain items (.session, .password, .plexToken, .oauthToken, .cloudCredential).
        for key in KeychainStore.Key.allCases where key != .configRevision {
            try keychain.delete(key, for: id)
        }
        // 3) Persist updated configurations before mutating in-memory state so a save failure leaves memory intact.
        let updated = configurations.filter { $0.id != id }
        try save(updated)
        configurations = updated
        live[id] = nil
    }

    public func move(fromOffsets: IndexSet, toOffset: Int) throws {
        let moving = fromOffsets.map { configurations[$0] }
        var rest = configurations.enumerated().filter { !fromOffsets.contains($0.offset) }.map(\.element)
        let insertAt = toOffset - fromOffsets.filter { $0 < toOffset }.count
        rest.insert(contentsOf: moving, at: max(0, min(insertAt, rest.count)))
        configurations = rest
        try save()
    }

    private func validate(_ config: SourceConfiguration) throws {
        if let existing = configuration(id: config.id),
           existing.kind != config.kind || existing.cloudProvider != config.cloudProvider {
            throw MediaSourceError.invalidConfiguration("A different source type/provider requires a new source id")
        }
        if config.kind == .cloud, config.cloudProvider == nil {
            throw MediaSourceError.invalidConfiguration("cloud source needs provider")
        }
        if let url = config.url, let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if config.kind.isMediaServer {
                if parts.user != nil || parts.password != nil || parts.query != nil || parts.fragment != nil {
                    throw MediaSourceError.invalidConfiguration("Media server URLs must not contain credentials, query parameters, or fragments")
                }
            } else {
                let secrets: Set<String> = ["token", "apikey", "api_key", "x-plex-token", "access_token"]
                if parts.user != nil || parts.password != nil || parts.queryItems?.contains(where: { secrets.contains($0.name.lowercased()) }) == true {
                    throw MediaSourceError.invalidConfiguration("Pass credentials separately; source URLs must not contain secrets")
                }
            }
        }
        if (config.kind == .fnos || config.kind == .zspace), let url = config.url {
            try NASServerValidation.validateURL(url, allowInsecureHTTP: config.allowInsecureHTTP ?? false)
        }
    }

    /// The live source object for a config (cached, so SMB mounts / Jellyfin sessions are reused).
    public func source(id: UUID) throws -> any MediaSource {
        if let s = live[id] { return s }
        guard let config = configuration(id: id) else { throw MediaSourceError.notFound(id.uuidString) }
        let s = try factory(config, keychain)
        live[id] = s
        return s
    }

    public func allSources() throws -> [any MediaSource] { try configurations.map { try source(id: $0.id) } }

    /// Returns the live source as a `ServerLibrary` when `id` refers to a media server.
    public func server(for id: UUID) throws -> any ServerLibrary {
        guard let s = try source(id: id) as? any ServerLibrary else {
            throw MediaSourceError.unsupported("source is not a media server")
        }
        return s
    }

    /// Build a source from a config + Keychain secrets.
    public static func makeSource(_ c: SourceConfiguration, keychain: KeychainStore) throws -> any MediaSource {
        let password = try? keychain.password(for: c.id)
        switch c.kind {
        case .local:
            guard let url = c.url else { throw MediaSourceError.invalidConfiguration("local source needs url") }
            return LocalSource(id: c.id, displayName: c.displayName, rootURL: url)
        case .smb:
            guard let host = c.host, let share = c.share else {
                throw MediaSourceError.invalidConfiguration("smb source needs host and share")
            }
            return SMBSource(id: c.id, displayName: c.displayName, host: host, port: c.port, share: share,
                             username: c.username, password: password, mountPoint: c.mountPoint)
        case .webdav:
            guard let url = c.url else { throw MediaSourceError.invalidConfiguration("webdav source needs url") }
            return WebDAVSource(id: c.id, displayName: c.displayName, baseURL: url, username: c.username,
                                password: password, authScheme: c.webDAVAuth ?? .automatic)
        case .jellyfin, .emby:
            guard let url = c.url, let user = c.username else {
                throw MediaSourceError.invalidConfiguration("jellyfin source needs url and username")
            }
            return JellyfinSource(id: c.id, displayName: c.displayName, serverURL: url, username: user,
                                  password: password, flavor: c.kind, userID: c.serverUserID, keychain: keychain)
        case .ftp:
            guard let url = c.url, let host = url.host() else { throw MediaSourceError.invalidConfiguration("ftp source needs url") }
            return FTPSource(id: c.id, displayName: c.displayName, host: host, port: url.port, basePath: url.path.isEmpty ? "/" : url.path,
                             username: c.username, password: password, security: c.ftpSecurity ?? .none,
                             allowInvalidCertificates: c.allowInvalidCertificates ?? false)
        case .nfs:
            guard let host = c.host, let export = c.share else { throw MediaSourceError.invalidConfiguration("nfs source needs host and export") }
            return NFSSource(id: c.id, displayName: c.displayName, host: host, export: export, mountPoint: c.mountPoint)
        case .upnp:
            guard let url = c.url else { throw MediaSourceError.invalidConfiguration("upnp source needs url") }
            return UPnPSource(id: c.id, displayName: c.displayName, descriptionURL: url)
        case .plex:
            guard let url = c.url else { throw MediaSourceError.invalidConfiguration("plex source needs url") }
            return PlexSource(id: c.id, displayName: c.displayName, serverURL: url, keychain: keychain)
        case .fnos:
            guard let url = c.url, let user = c.username else {
                throw MediaSourceError.invalidConfiguration("fnos source needs url and username")
            }
            return try FnOSClient(id: c.id, displayName: c.displayName, serverURL: url, username: user,
                                  password: password, userID: c.serverUserID,
                                  allowInsecureHTTP: c.allowInsecureHTTP ?? false,
                                  configRevision: c.configRevision ?? 0, keychain: keychain)
        case .zspace:
            guard let url = c.url, let user = c.username else {
                throw MediaSourceError.invalidConfiguration("zspace source needs url and username")
            }
            return try ZSpaceClient(id: c.id, displayName: c.displayName, serverURL: url, username: user,
                                    password: password, userID: c.serverUserID,
                                    allowInsecureHTTP: c.allowInsecureHTTP ?? false,
                                    configRevision: c.configRevision ?? 0, keychain: keychain)
        case .cloud:
            guard let provider = c.cloudProvider else { throw MediaSourceError.invalidConfiguration("cloud source needs provider") }
            return CloudDriveSource(id: c.id, displayName: c.displayName,
                                    api: try CloudDrives.make(provider, sourceID: c.id, keychain: keychain))
        }
    }
}
