import Darwin
import Foundation
import Network

/// Per-source proxy settings. The password is stored separately in Keychain.
public struct ProxyConfiguration: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case http, socks5
    }

    public var kind: Kind
    public var host: String
    public var port: Int
    public var username: String?

    public init(kind: Kind, host: String, port: Int, username: String? = nil) {
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
    }

    func validate() throws {
        guard !host.isEmpty, host.count <= 253,
              host.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                                       (97...122).contains($0) || $0 == 46 || $0 == 45 }),
              let endpointPort = UInt16(exactly: port), endpointPort > 0 else {
            throw MediaSourceError.invalidConfiguration("代理地址或端口无效")
        }
        if let username {
            guard !username.isEmpty, username.utf8.count <= 255,
                  !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  kind != .http || !username.contains(":") else {
                throw MediaSourceError.invalidConfiguration("代理用户名无效")
            }
        }
    }

    /// RFC 1928 SOCKS5 or HTTP CONNECT, without the system proxy list or a direct fallback.
    public func urlSessionConfiguration(password: String? = nil, timeout: TimeInterval = 20) throws -> URLSessionConfiguration {
        try validateCredentials(password)
        return makeSessionConfiguration(password: password, timeout: timeout)
    }

    fileprivate func validateCredentials(_ password: String?) throws {
        try validate()
        if username != nil {
            guard let password, !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  kind != .socks5 || password.utf8.count <= 255 else {
                throw MediaSourceError.invalidConfiguration("代理密码未提供或无效")
            }
        }
    }

    fileprivate func makeSessionConfiguration(password: String?, timeout: TimeInterval) -> URLSessionConfiguration {
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: UInt16(port))!)
        var proxy: Network.ProxyConfiguration = kind == .http
            ? .init(httpCONNECTProxy: endpoint)
            : .init(socksv5Proxy: endpoint)
        if let username, let password {
            proxy.applyCredential(username: username, password: password)
        }
        proxy.allowFailover = false

        let configuration = URLSessionConfiguration.ephemeral
        configuration.proxyConfigurations = [proxy]
        configuration.protocolClasses = [ProxyBypassGuard.self]
        configuration.timeoutIntervalForRequest = timeout
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    /// CFNetwork always bypasses configured proxies for loopback. Reject those destinations instead.
    public static func allowsTarget(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https", "ws", "wss"].contains(scheme),
              let rawHost = url.host()?.lowercased(), !rawHost.isEmpty, url.user == nil, url.password == nil else {
            return false
        }
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        guard host != "localhost", !host.hasSuffix(".localhost"), !host.contains(":") else { return false }
        var ipv4 = in_addr()
        if inet_aton(host, &ipv4) == 1 {
            let address = UInt32(bigEndian: ipv4.s_addr)
            let firstOctet = address >> 24
            guard firstOctet != 0, firstOctet != 127 else { return false }
        }
        return true
    }
}

/// Runtime credentials read from Keychain when opening each configured source.
public struct SourceProxyRoute: Hashable, Sendable {
    public let configuration: ProxyConfiguration
    private let password: String?

    public init(configuration: ProxyConfiguration, password: String?) throws {
        try configuration.validateCredentials(password)
        self.configuration = configuration
        self.password = password
    }

    public func sessionConfiguration(timeout: TimeInterval = 20) -> URLSessionConfiguration {
        configuration.makeSessionConfiguration(password: password, timeout: timeout)
    }
}

private final class ProxyBypassGuard: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url.map { !ProxyConfiguration.allowsTarget($0) } ?? true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }

    override func stopLoading() {}
}
