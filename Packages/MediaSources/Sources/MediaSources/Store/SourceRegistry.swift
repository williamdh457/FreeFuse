import Darwin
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
    public var sftpHostKeyFingerprint: String?
    public var proxy: ProxyConfiguration?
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

    public static func pikPakWebDAV(_ url: URL, username: String, name: String? = nil) throws -> SourceConfiguration {
        let account = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard url.scheme?.lowercased() == "https", let host = url.host(), !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw MediaSourceError.invalidConfiguration("请填写 PikPak 提供的 HTTPS WebDAV 地址")
        }
        guard !account.isEmpty else { throw MediaSourceError.invalidConfiguration("请填写 PikPak 提供的 WebDAV 用户名") }
        return webdav(url, username: account, name: name ?? "PikPak")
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

    public static func sftp(_ url: URL, username: String, hostKeyFingerprint: String,
                            name: String? = nil) -> SourceConfiguration {
        var c = SourceConfiguration(kind: .sftp, displayName: name ?? url.host() ?? "SFTP", url: url, username: username)
        c.sftpHostKeyFingerprint = hostKeyFingerprint
        return c
    }

    public static func alist(_ url: URL, username: String, allowInsecureHTTP: Bool = false,
                             name: String? = nil) -> SourceConfiguration {
        var c = SourceConfiguration(kind: .alist, displayName: name ?? url.host() ?? "AList / OpenList", url: url, username: username)
        c.allowInsecureHTTP = allowInsecureHTTP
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
        let loaded = (try? Self.readSanitized(fileURL, writeBackIfChanged: true)) ?? []
        self.configurations = loaded
    }

    private static func read(_ url: URL) throws -> [SourceConfiguration] {
        try readSanitized(url, writeBackIfChanged: false)
    }

    private static func readSanitized(_ url: URL, writeBackIfChanged: Bool) throws -> [SourceConfiguration] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        var sources = try dec.decode(FileFormat.self, from: data).sources
        var changed = false
        for idx in sources.indices {
            guard let itemURL = sources[idx].url else { continue }
            if sources[idx].kind.isMediaServer {
                var parts = URLComponents(url: itemURL, resolvingAgainstBaseURL: false)
                if parts?.user != nil || parts?.password != nil || parts?.query != nil || parts?.fragment != nil {
                    parts?.user = nil; parts?.password = nil; parts?.query = nil; parts?.fragment = nil
                    if let clean = parts?.url {
                        sources[idx].url = clean
                        changed = true
                    }
                }
            } else if containsSensitiveURLCredentials(itemURL),
                      let clean = strippingSensitiveQueryParameters(from: itemURL) {
                sources[idx].url = clean
                changed = true
            }
        }
        if changed && writeBackIfChanged {
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            enc.dateEncodingStrategy = .iso8601
            if let cleanedData = try? enc.encode(FileFormat(version: 1, sources: sources)) {
                try? cleanedData.write(to: url, options: [.atomic])
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        return sources
    }

    private var lockFileURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent(".sources.lock")
    }

    private func withFileLock<T>(exclusive: Bool = true, _ body: () throws -> T) throws -> T {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        let operation = exclusive ? LOCK_EX : LOCK_SH
        while flock(fd, operation) != 0 {
            if errno == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    /// Re-read from disk (e.g. after another process changed it).
    public func reload() throws {
        try withFileLock(exclusive: false) {
            configurations = try Self.read(fileURL)
            live.removeAll()
        }
    }

    private func save(_ list: [SourceConfiguration]? = nil) throws {
        let items = list ?? configurations
        for item in items {
            if let url = item.url { try Self.validateURLHasNoSecrets(url, isMediaServer: item.kind.isMediaServer) }
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(FileFormat(version: 1, sources: items))
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    public func configuration(id: UUID) -> SourceConfiguration? { configurations.first { $0.id == id } }

    private static func credentialBindingChanged(_ existing: SourceConfiguration, _ updated: SourceConfiguration) -> Bool {
        if existing.username != updated.username { return true }
        if existing.kind == .sftp {
            return existing.url?.host()?.lowercased() != updated.url?.host()?.lowercased()
                || (existing.url?.port ?? 22) != (updated.url?.port ?? 22)
                || existing.sftpHostKeyFingerprint.flatMap(SFTPSource.hostKeyDigest)
                    != updated.sftpHostKeyFingerprint.flatMap(SFTPSource.hostKeyDigest)
        }
        if existing.kind == .alist && existing.url?.path != updated.url?.path { return true }
        return existing.url.flatMap(NASServerValidation.canonicalOrigin) != updated.url.flatMap(NASServerValidation.canonicalOrigin)
    }

    /// Add a source. `password` (SMB/WebDAV/Jellyfin) or `token` (Plex) goes to the Keychain.
    public func add(_ config: SourceConfiguration, password: String? = nil, token: String? = nil,
                    proxyPassword: String? = nil) throws {
        try validate(config, against: [])
        try withFileLock {
            var current = try Self.readSanitized(fileURL, writeBackIfChanged: true)
            try validate(config, against: current)
            var stored = config
            if let existing = current.first(where: { $0.id == config.id }) {
                let bindingChanged = Self.credentialBindingChanged(existing, config)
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
                if existing.proxy != config.proxy, proxyPassword == nil {
                    try keychain.delete(.proxyPassword, for: config.id)
                }
            } else {
                let storedRev = (try? keychain.configRevision(for: config.id)) ?? 0
                let initialRev = max(1, config.configRevision ?? 1, storedRev > 0 ? storedRev + 1 : 1)
                stored.configRevision = initialRev
                try keychain.setConfigRevision(initialRev, for: config.id)
            }
            if let password { try keychain.setPassword(password, for: config.id) }
            if let token { try keychain.setString(token, .plexToken, for: config.id) }
            if let proxyPassword, config.proxy?.username != nil {
                try keychain.setString(proxyPassword, .proxyPassword, for: config.id)
            }
            current.removeAll { $0.id == config.id }
            current.append(stored)
            try save(current)
            configurations = current
            live[config.id] = nil
        }
    }

    /// Update the stored config; pass a password/token only to change it.
    public func update(_ config: SourceConfiguration, password: String? = nil, token: String? = nil,
                       proxyPassword: String? = nil) throws {
        try validate(config, against: [])
        try withFileLock {
            var current = try Self.readSanitized(fileURL, writeBackIfChanged: true)
            guard let i = current.firstIndex(where: { $0.id == config.id }) else {
                throw MediaSourceError.notFound(config.id.uuidString)
            }
            try validate(config, against: current)
            var stored = config
            let existing = current[i]
            let bindingChanged = Self.credentialBindingChanged(existing, config)
            let changed = password != nil || token != nil || bindingChanged || existing.proxy != config.proxy || proxyPassword != nil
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
            if let proxyPassword, config.proxy?.username != nil {
                try keychain.setString(proxyPassword, .proxyPassword, for: config.id)
            } else if existing.proxy != config.proxy {
                try keychain.delete(.proxyPassword, for: config.id)
            }
            current[i] = stored
            try save(current)
            configurations = current
            live[config.id] = nil
        }
    }

    /// Changes only the transport and drops the old source's HTTP session before any caller can reopen it.
    public func setProxy(for id: UUID, configuration: ProxyConfiguration?, password: String? = nil) throws {
        guard var config = self.configuration(id: id), config.kind.supportsExplicitHTTPProxy else {
            throw MediaSourceError.invalidConfiguration("此来源不支持应用代理")
        }
        let unchanged = config.proxy == configuration
        if let configuration {
            let saved = unchanged && password == nil && configuration.username != nil
                ? try keychain.string(.proxyPassword, for: id) : nil
            _ = try SourceProxyRoute(configuration: configuration, password: password ?? saved)
        }
        guard !unchanged || password != nil else { return }
        config.proxy = configuration
        let previous = live[id]
        try update(config, proxyPassword: password)
        (previous as? any InvalidatableHTTPSource)?.invalidateHTTPConnections()
    }

    /// Remove the config and every secret Keychain item for it, while preserving an incremented
    /// `configRevision` tombstone so any in-flight login cannot write back a stale `.session`.
    public func remove(id: UUID) async throws {
        if let smb = live[id] as? SMBSource { try? await smb.unmount() }
        try withFileLock {
            let diskConfigs = (try? Self.read(fileURL)) ?? configurations
            let existingRev = diskConfigs.first(where: { $0.id == id })?.configRevision
                ?? configurations.first(where: { $0.id == id })?.configRevision ?? 0
            let storedRev = try keychain.configRevision(for: id) ?? 0
            let tombstoneRev = max(existingRev, storedRev) + 1
            // 1) Write incremented configRevision tombstone first (under file lock) to close any concurrent login writeback window.
            try keychain.setConfigRevision(tombstoneRev, for: id)
            // 2) Delete all secret Keychain items (.session, .password, .plexToken, .oauthToken, .cloudCredential).
            for key in KeychainStore.Key.allCases where key != .configRevision {
                try keychain.delete(key, for: id)
            }
            // 3) Persist updated configurations before mutating in-memory state so a save failure leaves memory intact.
            let updated = diskConfigs.filter { $0.id != id }
            try save(updated)
            configurations = updated
            live[id] = nil
        }
    }

    public func move(fromOffsets: IndexSet, toOffset: Int) throws {
        try withFileLock {
            let valid = IndexSet(fromOffsets.filter { configurations.indices.contains($0) })
            guard !valid.isEmpty else { return }
            let moving = valid.map { configurations[$0] }
            var rest = configurations.enumerated().filter { !valid.contains($0.offset) }.map(\.element)
            let clampedTo = max(0, min(toOffset, configurations.count))
            let insertAt = clampedTo - valid.filter { $0 < clampedTo }.count
            rest.insert(contentsOf: moving, at: max(0, min(insertAt, rest.count)))
            try save(rest)
            configurations = rest
        }
    }

    /// Atomically moves a source by UUID delta inside the registry lock (safe under rapid remote presses).
    public func move(id: UUID, delta: Int) throws {
        try withFileLock {
            guard delta != 0, let idx = configurations.firstIndex(where: { $0.id == id }) else { return }
            let target = max(0, min(configurations.count - 1, idx + delta))
            guard target != idx else { return }
            var updated = configurations
            let item = updated.remove(at: idx)
            updated.insert(item, at: target)
            try save(updated)
            configurations = updated
        }
    }

    /// Atomically pins a source to index 0 (highest priority) inside the registry lock.
    public func pinToTop(id: UUID) throws {
        try withFileLock {
            guard let idx = configurations.firstIndex(where: { $0.id == id }), idx > 0 else { return }
            var updated = configurations
            let item = updated.remove(at: idx)
            updated.insert(item, at: 0)
            try save(updated)
            configurations = updated
        }
    }

    private func validate(_ config: SourceConfiguration, against list: [SourceConfiguration]) throws {
        if let existing = list.first(where: { $0.id == config.id }),
           existing.kind != config.kind || existing.cloudProvider != config.cloudProvider {
            throw MediaSourceError.invalidConfiguration("A different source type/provider requires a new source id")
        }
        if config.kind == .cloud, config.cloudProvider == nil {
            throw MediaSourceError.invalidConfiguration("cloud source needs provider")
        }
        if let proxy = config.proxy {
            try Self.validateProxySource(config)
            try proxy.validate()
        }
        if let url = config.url {
            try Self.validateURLHasNoSecrets(url, isMediaServer: config.kind.isMediaServer)
        }
        if [.fnos, .zspace, .alist].contains(config.kind), let url = config.url {
            try NASServerValidation.validateURL(url, allowInsecureHTTP: config.allowInsecureHTTP ?? false)
        }
        if config.kind == .sftp {
            guard let url = config.url, url.scheme?.lowercased() == "sftp", let host = url.host(),
                  !host.isEmpty, !host.contains(":"), (1...65535).contains(url.port ?? 22),
                  url.query == nil, url.fragment == nil, config.username?.isEmpty == false,
                  let fingerprint = config.sftpHostKeyFingerprint, SFTPSource.hostKeyDigest(fingerprint) != nil else {
                throw MediaSourceError.invalidConfiguration("请检查 SFTP 地址、用户名和 SHA256 主机指纹")
            }
        }
    }

    private static let sensitiveQueryKeys: Set<String> = [
        "token", "access_token", "refresh_token", "id_token", "auth", "authorization",
        "apikey", "api_key", "x-plex-token", "sig", "sign", "signature", "key", "secret",
        "jwt", "session", "sessionid", "sid", "cookie", "password", "passwd", "pwd",
        "credential", "credentials"
    ]
    private static let sensitiveQueryPrefixes = ["x-amz-", "x-oss-", "x-cos-", "x-goog-"]

    public static func strippingSensitiveQueryParameters(from url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.user = nil
        parts.password = nil
        if let items = parts.queryItems {
            let kept = items.filter { item in
                let name = item.name.lowercased()
                return !sensitiveQueryKeys.contains(name) && !sensitiveQueryPrefixes.contains(where: { name.hasPrefix($0) })
            }
            parts.queryItems = kept.isEmpty ? nil : kept
        }
        if let fragment = parts.fragment?.lowercased(),
           sensitiveQueryKeys.contains(where: { fragment.contains("\($0)=") })
            || sensitiveQueryPrefixes.contains(where: { fragment.contains($0) }) {
            parts.fragment = nil
        }
        return parts.url
    }

    public static func containsSensitiveURLCredentials(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        if parts.user != nil || parts.password != nil { return true }
        if let items = parts.queryItems {
            for item in items {
                let name = item.name.lowercased()
                if sensitiveQueryKeys.contains(name) || sensitiveQueryPrefixes.contains(where: { name.hasPrefix($0) }) {
                    return true
                }
            }
        }
        if let fragment = parts.fragment?.lowercased(),
           sensitiveQueryKeys.contains(where: { fragment.contains("\($0)=") })
            || sensitiveQueryPrefixes.contains(where: { fragment.contains($0) }) {
            return true
        }
        return false
    }

    private static func validateURLHasNoSecrets(_ url: URL, isMediaServer: Bool) throws {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw MediaSourceError.invalidConfiguration("无效的来源地址")
        }
        if isMediaServer {
            if parts.user != nil || parts.password != nil || parts.query != nil || parts.fragment != nil {
                throw MediaSourceError.invalidConfiguration("Media server URLs must not contain credentials, query parameters, or fragments")
            }
            return
        }
        if containsSensitiveURLCredentials(url) {
            throw MediaSourceError.invalidConfiguration("Pass credentials separately; source URLs must not contain secrets")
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

    /// Fetch a runtime proxy without instantiating the source or falling back to direct on Keychain failure.
    public func proxyRoute(for connectionID: UUID) throws -> SourceProxyRoute? {
        guard let config = configuration(id: connectionID) else { throw MediaSourceError.notFound(connectionID.uuidString) }
        return try Self.proxyRoute(config, keychain: keychain)
    }

    /// Some older library records store an artwork URL without its source ID. Preserve a configured
    /// origin's proxy policy and reject ambiguity when more than one connection owns that origin.
    public func proxyRoute(forUnboundArtwork url: URL) throws -> SourceProxyRoute? {
        let matches = configurations.filter { $0.url.map { HTTPHeaderSanitizer.sameOrigin($0, url) } == true }
        guard let proxied = matches.first(where: { $0.proxy != nil }) else { return nil }
        guard matches.count == 1 else { throw MediaSourceError.invalidConfiguration("无法判定远程图片属于哪个来源") }
        return try Self.proxyRoute(proxied, keychain: keychain)
    }

    private static func validateProxySource(_ config: SourceConfiguration) throws {
        guard config.kind.supportsExplicitHTTPProxy, let url = config.url,
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              ProxyConfiguration.allowsTarget(url) else {
            throw MediaSourceError.invalidConfiguration("此代理仅可用于支持代理的 HTTP 来源，并要求非回环的来源地址")
        }
    }

    private static func proxyRoute(_ config: SourceConfiguration, keychain: KeychainStore) throws -> SourceProxyRoute? {
        guard let proxy = config.proxy else { return nil }
        try validateProxySource(config)
        let password = proxy.username == nil ? nil : try keychain.string(.proxyPassword, for: config.id)
        return try SourceProxyRoute(configuration: proxy, password: password)
    }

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
        let route = try proxyRoute(c, keychain: keychain)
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
                                password: password, authScheme: c.webDAVAuth ?? .automatic, proxyRoute: route)
        case .jellyfin, .emby:
            guard let url = c.url, let user = c.username else {
                throw MediaSourceError.invalidConfiguration("jellyfin source needs url and username")
            }
            return JellyfinSource(id: c.id, displayName: c.displayName, serverURL: url, username: user,
                                  password: password, flavor: c.kind, userID: c.serverUserID, keychain: keychain, proxyRoute: route,
                                  configRevision: c.configRevision ?? 0)
        case .ftp:
            guard let url = c.url, let host = url.host() else { throw MediaSourceError.invalidConfiguration("ftp source needs url") }
            return FTPSource(id: c.id, displayName: c.displayName, host: host, port: url.port, basePath: url.path.isEmpty ? "/" : url.path,
                             username: c.username, password: password, security: c.ftpSecurity ?? .none,
                             allowInvalidCertificates: c.allowInvalidCertificates ?? false)
        case .sftp:
            guard let url = c.url, let host = url.host(), let user = c.username,
                  let fingerprint = c.sftpHostKeyFingerprint, let password,
                  let auth = try? JSONDecoder().decode(SFTPSource.Authentication.self, from: Data(password.utf8)) else {
                throw MediaSourceError.invalidConfiguration("SFTP 需要地址、账号、认证凭据和服务器主机指纹")
            }
            return SFTPSource(id: c.id, displayName: c.displayName, host: host, port: url.port ?? 22,
                              basePath: url.path, username: user, hostKeyFingerprint: fingerprint, authentication: auth)
        case .alist:
            guard let url = c.url, let user = c.username, let password else {
                throw MediaSourceError.invalidConfiguration("AList 需要地址、用户名和密码")
            }
            return AListSource(id: c.id, displayName: c.displayName, baseURL: url, username: user, password: password,
                               allowInsecureHTTP: c.allowInsecureHTTP ?? false, proxyRoute: route)
        case .nfs:
            guard let host = c.host, let export = c.share else { throw MediaSourceError.invalidConfiguration("nfs source needs host and export") }
            return NFSSource(id: c.id, displayName: c.displayName, host: host, export: export, mountPoint: c.mountPoint)
        case .upnp:
            guard let url = c.url else { throw MediaSourceError.invalidConfiguration("upnp source needs url") }
            return UPnPSource(id: c.id, displayName: c.displayName, descriptionURL: url)
        case .plex:
            guard let url = c.url else { throw MediaSourceError.invalidConfiguration("plex source needs url") }
            return PlexSource(id: c.id, displayName: c.displayName, serverURL: url, keychain: keychain, proxyRoute: route)
        case .fnos:
            guard let url = c.url, let user = c.username else {
                throw MediaSourceError.invalidConfiguration("fnos source needs url and username")
            }
            return try FnOSClient(id: c.id, displayName: c.displayName, serverURL: url, username: user,
                                  password: password, userID: c.serverUserID,
                                  allowInsecureHTTP: c.allowInsecureHTTP ?? false,
                                  configRevision: c.configRevision ?? 0, keychain: keychain, proxyRoute: route)
        case .zspace:
            guard let url = c.url, let user = c.username else {
                throw MediaSourceError.invalidConfiguration("zspace source needs url and username")
            }
            return try ZSpaceClient(id: c.id, displayName: c.displayName, serverURL: url, username: user,
                                    password: password, userID: c.serverUserID,
                                    allowInsecureHTTP: c.allowInsecureHTTP ?? false,
                                    configRevision: c.configRevision ?? 0, keychain: keychain, proxyRoute: route)
        case .cloud:
            guard let provider = c.cloudProvider else { throw MediaSourceError.invalidConfiguration("cloud source needs provider") }
            return CloudDriveSource(id: c.id, displayName: c.displayName,
                                    api: try CloudDrives.make(provider, sourceID: c.id, keychain: keychain))
        }
    }
}
