import CryptoKit
import Foundation
import IOKit
import Security

/// Secret store, one item per (source id, secret kind).
///
/// By default (`useDataProtectionKeychain == false`), secrets are stored in an app-private
/// AES-256-GCM encrypted vault file (`0600`) under `Application Support/FreeFuse/Secrets/`
/// instead of the legacy file-based macOS `login` Keychain. This prevents macOS from showing
/// repeated Keychain password prompts on ad-hoc signed / rebuilt / updated builds while
/// keeping every secret out of `sources.json` and SQLite.
///
/// When `useDataProtectionKeychain == true` (for Developer ID / App Store builds with a
/// `keychain-access-group` entitlement), items are stored in the Data Protection Keychain.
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
    private static let vaultLock = NSLock()
    private static let vaultMagic = Data("FFV1".utf8)
    private static let cachedMachineID: String = {
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if entry != 0 {
            defer { IOObjectRelease(entry) }
            if let uuid = IORegistryEntryCreateCFProperty(
                entry,
                kIOPlatformUUIDKey as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String, !uuid.isEmpty {
                return uuid
            }
        }
        return "\(NSUserName()):\(NSHomeDirectory())"
    }()

    public static let defaultService = "com.freefuse.sources"

    public let service: String
    /// Use the data-protection (iOS-style) keychain. Needs a signed app with a keychain-access-group
    /// entitlement; when false (default), uses an app-private AES-256-GCM encrypted file vault
    /// so ad-hoc signed / rebuilt apps never trigger legacy login-Keychain password prompts.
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

    // MARK: Local encrypted vault (zero Keychain prompts)

    private var isEphemeralTestService: Bool {
        let lower = service.lowercased()
        return lower.hasPrefix("test.")
            || lower.contains(".test.")
            || lower.contains(".tests.")
            || lower.contains(".dl.r2.")
    }

    private var vaultDirectoryURL: URL {
        if isEphemeralTestService {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("FreeFuseSecrets", isDirectory: true)
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("Secrets", isDirectory: true)
    }

    private var vaultFileName: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let sanitized = String(service.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
        let digest = SHA256.hash(data: Data(service.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        if sanitized.count > 64 || sanitized != service {
            return "\(sanitized.prefix(48))_\(digest)"
        }
        return sanitized.isEmpty ? digest : sanitized
    }

    private var vaultFileURL: URL {
        vaultDirectoryURL.appendingPathComponent("\(vaultFileName).vault")
    }

    private var vaultLockURL: URL {
        vaultDirectoryURL.appendingPathComponent(".\(vaultFileName).lock")
    }

    private func vaultKey() -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(Self.cachedMachineID.utf8)),
            salt: Data("FreeFuse.LocalVault.v1".utf8),
            info: Data(service.utf8),
            outputByteCount: 32
        )
    }

    private func ensureVaultDirectory() throws {
        let dir = vaultDirectoryURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }

    private func withVaultLock<T>(_ body: () throws -> T) throws -> T {
        try Self.vaultLock.withLock {
            try ensureVaultDirectory()
            let fd = open(vaultLockURL.path, O_CREAT | O_RDWR, 0o600)
            if fd >= 0 {
                _ = flock(fd, LOCK_EX)
                defer {
                    _ = flock(fd, LOCK_UN)
                    close(fd)
                }
                return try body()
            }
            return try body()
        }
    }

    private func loadVaultMapUnlocked() throws -> [String: Data] {
        let url = vaultFileURL
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let raw = try Data(contentsOf: url)
        guard raw.count > Self.vaultMagic.count, raw.prefix(Self.vaultMagic.count) == Self.vaultMagic else {
            return [:]
        }
        let combined = raw.dropFirst(Self.vaultMagic.count)
        let box = try AES.GCM.SealedBox(combined: combined)
        let plain = try AES.GCM.open(box, using: vaultKey())
        return try JSONDecoder().decode([String: Data].self, from: plain)
    }

    private func saveVaultMapUnlocked(_ map: [String: Data]) throws {
        let fm = FileManager.default
        let url = vaultFileURL
        if map.isEmpty {
            if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
            return
        }
        let plain = try JSONEncoder().encode(map)
        let sealed = try AES.GCM.seal(plain, using: vaultKey())
        guard let combined = sealed.combined else {
            throw MediaSourceError.keychain(errSecInternalComponent)
        }
        var payload = Data(capacity: Self.vaultMagic.count + combined.count)
        payload.append(Self.vaultMagic)
        payload.append(combined)

        let tmp = vaultDirectoryURL.appendingPathComponent(".\(vaultFileName).tmp.\(UUID().uuidString)")
        try payload.write(to: tmp, options: [])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        if rename(tmp.path, url.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Raw account helpers (also used by app-level secrets)

    public func setRawData(_ data: Data, forAccount accountName: String, label: String? = nil) throws {
        if !useDataProtectionKeychain {
            try withVaultLock {
                var map = (try? loadVaultMapUnlocked()) ?? [:]
                map[accountName] = data
                try saveVaultMapUnlocked(map)
            }
            return
        }
        var q = baseQuery()
        q[kSecAttrAccount as String] = accountName
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(q as CFDictionary, update as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw MediaSourceError.keychain(status) }
        q[kSecValueData as String] = data
        q[kSecAttrLabel as String] = label ?? "FreeFuse"
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let add = SecItemAdd(q as CFDictionary, nil)
        guard add == errSecSuccess else { throw MediaSourceError.keychain(add) }
    }

    public func rawData(forAccount accountName: String) throws -> Data? {
        if !useDataProtectionKeychain {
            return try withVaultLock {
                let map = (try? loadVaultMapUnlocked()) ?? [:]
                return map[accountName]
            }
        }
        var q = baseQuery()
        q[kSecAttrAccount as String] = accountName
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

    public func deleteRaw(forAccount accountName: String) throws {
        if !useDataProtectionKeychain {
            try withVaultLock {
                var map = (try? loadVaultMapUnlocked()) ?? [:]
                if map.removeValue(forKey: accountName) != nil {
                    try saveVaultMapUnlocked(map)
                }
            }
            return
        }
        var q = baseQuery()
        q[kSecAttrAccount as String] = accountName
        let status = SecItemDelete(q as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw MediaSourceError.keychain(status) }
    }

    // MARK: Data

    public func setData(_ data: Data, _ key: Key, for source: UUID, label: String? = nil) throws {
        try setRawData(data, forAccount: account(key, source), label: label ?? "FreeFuse \(key.rawValue)")
    }

    public func data(_ key: Key, for source: UUID) throws -> Data? {
        try rawData(forAccount: account(key, source))
    }

    public func delete(_ key: Key, for source: UUID) throws {
        try deleteRaw(forAccount: account(key, source))
    }

    /// Remove every secret of one source.
    public func deleteAll(for source: UUID) throws {
        if !useDataProtectionKeychain {
            try withVaultLock {
                var map = (try? loadVaultMapUnlocked()) ?? [:]
                var changed = false
                for k in Key.allCases {
                    if map.removeValue(forKey: account(k, source)) != nil { changed = true }
                }
                if changed { try saveVaultMapUnlocked(map) }
            }
            return
        }
        for k in Key.allCases { try delete(k, for: source) }
    }

    /// Remove every item of this service (used by tests with a throwaway service name).
    public func deleteEverything() throws {
        if !useDataProtectionKeychain {
            Self.vaultLock.withLock {
                let fm = FileManager.default
                try? fm.removeItem(at: vaultFileURL)
                try? fm.removeItem(at: vaultLockURL)
            }
            return
        }
        // The file-based macOS keychain may delete only one match per call; loop until empty.
        for _ in 0..<1000 {
            let status = SecItemDelete(baseQuery() as CFDictionary)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw MediaSourceError.keychain(status) }
        }
    }

    /// Accounts currently stored under this service.
    public func allAccounts() throws -> [String] {
        if !useDataProtectionKeychain {
            return try withVaultLock {
                let map = (try? loadVaultMapUnlocked()) ?? [:]
                return map.keys.sorted()
            }
        }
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
