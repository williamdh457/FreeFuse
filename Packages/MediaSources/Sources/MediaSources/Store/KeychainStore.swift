import Foundation
import Security

/// Generic-password Keychain items, one per (source id, secret kind).
///
/// Items are stored with `kSecAttrService = service` and `kSecAttrAccount = "<source-uuid>/<key>"`,
/// so everything belonging to a source can be found and wiped together.
public struct KeychainStore: Sendable {
    public enum Key: String, Sendable, CaseIterable {
        /// Login password (SMB, WebDAV, Jellyfin/Emby).
        case password
        /// Password for an explicitly configured application-level proxy.
        case proxyPassword
        /// Server session token (+ user id) as JSON, see `ServerSession`.
        case session
        /// Plex account / server token.
        case plexToken
        /// Cloud drive OAuth token JSON (`OAuthToken`), per source.
        case oauthToken
        /// Cloud drive developer app credentials (`CloudAppCredential`), stored under `CloudProvider.credentialID`.
        case cloudCredential
        /// Monotonic configuration revision for a source, preventing stale clients from overwriting sessions.
        case configRevision
        /// Authorization-bearing URLSession resume state for one download.
        case downloadResume
        /// Original source and item so an expiring URL or reader can be rebuilt.
        case downloadOrigin
        /// HMAC key protecting persisted historical download root directories (`roots.json`).
        case downloadRoots
        /// User-supplied playback webhook URL, which can contain a secret path or query.
        case webhookEndpoint
    }

    public struct ServerSession: Codable, Sendable, Equatable {
        public var token: String
        public var userID: String?
        public var origin: String?
        public var username: String?
        public var configRevision: Int?
        public init(token: String, userID: String? = nil, origin: String? = nil, username: String? = nil, configRevision: Int? = nil) {
            self.token = token
            self.userID = userID
            self.origin = origin
            self.username = username
            self.configRevision = configRevision
        }
    }

    private static let sessionLock = NSLock()

    public static let defaultService = "com.freefuse.sources"

    public let service: String
    /// Use the data-protection (iOS-style) keychain. Needs a signed app with a keychain-access-group
    /// entitlement; leave false for unsigned / command-line builds (falls back to the login keychain).
    public let useDataProtectionKeychain: Bool

    public init(service: String = KeychainStore.defaultService, useDataProtectionKeychain: Bool = false) {
        self.service = service
        self.useDataProtectionKeychain = useDataProtectionKeychain
    }

    private func account(_ key: Key, _ source: UUID) -> String { "\(source.uuidString)/\(key.rawValue)" }

    private func baseQuery() -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        if useDataProtectionKeychain { q[kSecUseDataProtectionKeychain as String] = true }
        return q
    }

    // MARK: Data

    public func setData(_ data: Data, _ key: Key, for source: UUID, label: String? = nil) throws {
        var q = baseQuery()
        q[kSecAttrAccount as String] = account(key, source)
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(q as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw MediaSourceError.keychain(status) }
        q[kSecValueData as String] = data
        q[kSecAttrLabel as String] = label ?? "FreeFuse \(key.rawValue)"
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let add = SecItemAdd(q as CFDictionary, nil)
        guard add == errSecSuccess else { throw MediaSourceError.keychain(add) }
    }

    public func data(_ key: Key, for source: UUID) throws -> Data? {
        var q = baseQuery()
        q[kSecAttrAccount as String] = account(key, source)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        switch status {
        case errSecSuccess: return out as? Data
        case errSecItemNotFound: return nil
        default: throw MediaSourceError.keychain(status)
        }
    }

    public func delete(_ key: Key, for source: UUID) throws {
        var q = baseQuery()
        q[kSecAttrAccount as String] = account(key, source)
        let status = SecItemDelete(q as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw MediaSourceError.keychain(status) }
    }

    /// Remove every secret of one source.
    public func deleteAll(for source: UUID) throws {
        for k in Key.allCases { try delete(k, for: source) }
    }

    /// Remove every item of this service (used by tests with a throwaway service name).
    public func deleteEverything() throws {
        // The file-based macOS keychain may delete only one match per call; loop until empty.
        for _ in 0..<1000 {
            let status = SecItemDelete(baseQuery() as CFDictionary)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw MediaSourceError.keychain(status) }
        }
    }

    /// Accounts currently stored under this service.
    public func allAccounts() throws -> [String] {
        var q = baseQuery()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw MediaSourceError.keychain(status) }
        let items = out as? [[String: Any]] ?? []
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    // MARK: Typed helpers

    public func setString(_ value: String, _ key: Key, for source: UUID) throws {
        try setData(Data(value.utf8), key, for: source)
    }

    public func string(_ key: Key, for source: UUID) throws -> String? {
        try data(key, for: source).map { String(decoding: $0, as: UTF8.self) }
    }

    public func setPassword(_ password: String, for source: UUID) throws { try setString(password, .password, for: source) }
    public func password(for source: UUID) throws -> String? { try string(.password, for: source) }

    public func setSession(_ session: ServerSession, for source: UUID) throws {
        try setData(JSONEncoder().encode(session), .session, for: source)
    }

    public func session(for source: UUID) throws -> ServerSession? {
        guard let d = try data(.session, for: source) else { return nil }
        return try? JSONDecoder().decode(ServerSession.self, from: d)
    }

    public func setConfigRevision(_ revision: Int, for source: UUID) throws {
        try Self.sessionLock.withLock {
            try setString(String(revision), .configRevision, for: source)
        }
    }

    public func configRevision(for source: UUID) throws -> Int? {
        try string(.configRevision, for: source).flatMap(Int.init)
    }

    /// Atomically persists `session` only if the source's stored revision exists (when `expectedRevision > 0`),
    /// has not advanced past `expectedRevision`, and no newer/different-binding session is already stored.
    /// Returns `false` if rejected as stale or invalidated.
    @discardableResult
    public func setSessionIfCurrent(_ session: ServerSession, expectedRevision: Int, for source: UUID) throws -> Bool {
        try Self.sessionLock.withLock {
            if let currentRev = try configRevision(for: source) {
                if currentRev > expectedRevision {
                    return false
                }
            } else if expectedRevision > 0 {
                return false
            }
            if let existing = try self.session(for: source) {
                if let existingRev = existing.configRevision, existingRev > expectedRevision {
                    return false
                }
                if let existingRev = existing.configRevision, existingRev == expectedRevision,
                   (existing.origin != nil && existing.origin != session.origin || existing.username != nil && existing.username != session.username) {
                    return false
                }
            }
            try setSession(session, for: source)
            return true
        }
    }
}
