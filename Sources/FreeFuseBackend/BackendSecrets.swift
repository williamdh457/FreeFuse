import Foundation
import MediaLibrary
import MediaSources

/// Separate Keychain namespace; never written to sources.json or SQLite.
public struct BackendSecrets: Sendable {
    private let keychain: KeychainStore
    private static let account = UUID(uuidString: "41A878C5-ADEA-4A7B-915C-6668225B5A41")!
    public init(service: String = "dev.freefuse.backend") { keychain = KeychainStore(service: service) }
    public func tmdbCredential() throws -> TMDBCredential? {
        try keychain.string(.password, for: Self.account).map(TMDBCredential.init)
    }
    public func setTMDBCredential(_ value: String?) throws {
        if let value, !value.isEmpty { try keychain.setString(value, .password, for: Self.account) }
        else { try keychain.delete(.password, for: Self.account) }
    }
    func keychainString(_ account: UUID) throws -> String? { try keychain.string(.password, for: account) }
    func setKeychainString(_ value: String?, _ account: UUID) throws {
        if let value, !value.isEmpty { try keychain.setString(value, .password, for: account) } else { try keychain.delete(.password, for: account) }
    }
}
