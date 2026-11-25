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

extension BackendSecrets {
    private static let subtitleProxyID = UUID(uuidString: "2773E986-ACED-4B57-A0F6-D76FC723B050")!

    private struct SubtitleProxy: Codable {
        let configuration: ProxyConfiguration
        let password: String?
    }

    public func subtitleProxyConfiguration() throws -> ProxyConfiguration? {
        try savedSubtitleProxy()?.configuration
    }

    public func setSubtitleProxy(_ configuration: ProxyConfiguration?, password: String? = nil) throws {
        guard let configuration else {
            try setKeychainString(nil, Self.subtitleProxyID)
            return
        }
        let secret = configuration.username == nil ? nil : password
        _ = try SourceProxyRoute(configuration: configuration, password: secret)
        let data = try JSONEncoder().encode(SubtitleProxy(configuration: configuration, password: secret))
        try setKeychainString(String(decoding: data, as: UTF8.self), Self.subtitleProxyID)
    }

    private func savedSubtitleProxy() throws -> SubtitleProxy? {
        guard let value = try keychainString(Self.subtitleProxyID) else { return nil }
        return try JSONDecoder().decode(SubtitleProxy.self, from: Data(value.utf8))
    }

    func subtitleSessionConfiguration() throws -> URLSessionConfiguration {
        if let proxy = try savedSubtitleProxy() {
            return try proxy.configuration.urlSessionConfiguration(password: proxy.password, timeout: 15)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        return configuration
    }

    public func makeOpenSubtitlesClient(cacheDirectory: URL) -> OpenSubtitlesClient? {
        guard let credentials = openSubtitles(),
              let configuration = try? subtitleSessionConfiguration() else { return nil }
        return OpenSubtitlesClient(apiKey: credentials.apiKey, username: credentials.username,
                                   password: credentials.password, cacheDirectory: cacheDirectory,
                                   session: URLSession(configuration: configuration))
    }
}
