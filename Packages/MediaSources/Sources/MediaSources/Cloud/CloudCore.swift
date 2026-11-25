import CryptoKit
import Foundation

public enum CloudNetworking {
    public static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false; c.httpCookieStorage = nil; c.urlCredentialStorage = nil; c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.timeoutIntervalForRequest = 30
        return URLSession(configuration: c)
    }()
}

/// Native cloud drives (Infuse layering: per-provider *API class → shared cloud browser → link/stream strategy).
/// FreeFuse never ships provider secrets: the user registers their own developer app and enters its
/// credentials, which live in the Keychain like every other secret.
public enum CloudProvider: String, Codable, Sendable, CaseIterable, Identifiable {
    case googleDrive, dropbox, oneDrive, box, pCloud, yandex, aliyun, baidu, pan115, pan123, guangya, quark, tianyi189
    public var id: String { rawValue }
    /// Kept visible, but unavailable until the public contract has been verified.
    public var isAvailable: Bool { self != .guangya }

    public var displayName: String {
        switch self {
        case .googleDrive: "Google Drive"; case .dropbox: "Dropbox"; case .oneDrive: "OneDrive"; case .box: "Box"
        case .pCloud: "pCloud"; case .yandex: "Yandex.Disk"; case .aliyun: "阿里云盘"; case .baidu: "百度网盘"
        case .pan115: "115 网盘"; case .pan123: "123 云盘"; case .guangya: "光鸭云盘"
        case .quark: "夸克网盘"; case .tianyi189: "天翼云盘"
        }
    }

    /// How the user signs in.
    public enum AuthStyle: Sendable { case authorizationCode, deviceQRCode, clientCredentials, cookieSession }
    public var authStyle: AuthStyle {
        switch self {
        case .pan115: .deviceQRCode
        case .pan123: .clientCredentials
        case .quark, .tianyi189: .cookieSession
        default: .authorizationCode
        }
    }

    /// Whether the token endpoint needs the client secret (PKCE-only providers don't).
    public var requiresClientSecret: Bool {
        switch self { case .box, .pCloud, .baidu, .pan123, .aliyun: true; default: false }
    }

    /// Where to register a developer app.
    public var developerPortal: URL {
        let s: String = switch self {
        case .googleDrive: "https://console.cloud.google.com/apis/credentials"
        case .dropbox: "https://www.dropbox.com/developers/apps"
        case .oneDrive: "https://entra.microsoft.com/#view/Microsoft_AAD_RegisteredApps/ApplicationsListBlade"
        case .box: "https://app.box.com/developers/console"
        case .pCloud: "https://docs.pcloud.com/my_apps/"
        case .yandex: "https://oauth.yandex.com/client/new"
        case .aliyun: "https://www.alipan.com/developer"
        case .baidu: "https://pan.baidu.com/union/console"
        case .pan115: "https://open.115.com"
        case .pan123: "https://www.123pan.com/developer"
        case .guangya: "https://www.guangyapan.com"
        case .quark: "https://pan.quark.cn"
        case .tianyi189: "https://cloud.189.cn"
        }
        return URL(string: s)!
    }

    /// Keychain slot for the provider-wide developer credentials.
    public var credentialID: UUID {
        // Stable persisted identifiers; never derive these from enum ordering.
        let n = switch self {
        case .googleDrive: 1; case .dropbox: 2; case .oneDrive: 3; case .box: 4; case .pCloud: 5; case .yandex: 6
        case .aliyun: 7; case .baidu: 8; case .pan115: 9; case .pan123: 10; case .guangya: 11
        case .quark: 12; case .tianyi189: 13
        }
        return UUID(uuidString: String(format: "C10D0000-0000-0000-0000-%012d", n))!
    }

    /// Default redirect; the same URI must be registered in the provider's developer console.
    public var defaultRedirectURI: String {
        self == .googleDrive ? "http://127.0.0.1:0/callback" : "freefuse-oauth://\(rawValue)/callback"
    }
}

/// Developer app credentials entered by the user.
public struct CloudAppCredential: Codable, Sendable, Hashable {
    public var clientID: String
    public var clientSecret: String?
    /// Override when the console only accepts its own format (e.g. Microsoft `msal<id>://auth`).
    public var redirectURI: String?
    /// Provider-specific extras (光鸭 project id).
    public var extra: [String: String]
    public init(clientID: String, clientSecret: String? = nil, redirectURI: String? = nil, extra: [String: String] = [:]) {
        self.clientID = clientID; self.clientSecret = clientSecret; self.redirectURI = redirectURI; self.extra = extra
    }

    public static func load(_ provider: CloudProvider, keychain: KeychainStore) -> CloudAppCredential? {
        (try? keychain.data(.cloudCredential, for: provider.credentialID)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
    public func save(_ provider: CloudProvider, keychain: KeychainStore) throws {
        try keychain.setData(JSONEncoder().encode(self), .cloudCredential, for: provider.credentialID, label: "FreeFuse \(provider.displayName) app")
    }
    public static func remove(_ provider: CloudProvider, keychain: KeychainStore) throws {
        try keychain.delete(.cloudCredential, for: provider.credentialID)
    }

    public func validate(for provider: CloudProvider) throws {
        guard provider.isAvailable else { throw MediaSourceError.unsupported("该提供商的公开接口尚未核实") }
        if provider.authStyle == .cookieSession { return }
        guard !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MediaSourceError.invalidConfiguration("请填写 Client ID")
        }
        if provider.requiresClientSecret, clientSecret?.isEmpty != false {
            throw MediaSourceError.invalidConfiguration("请填写 Client Secret")
        }
        if provider.authStyle == .authorizationCode {
            guard let u = URLComponents(string: redirectURI ?? provider.defaultRedirectURI), u.url != nil, u.scheme != nil,
                  u.query == nil, u.fragment == nil else { throw MediaSourceError.invalidConfiguration("回调地址无效") }
            if u.scheme == "http", u.host != "127.0.0.1" {
                throw MediaSourceError.invalidConfiguration("HTTP 回调仅支持 IPv4 本机地址 127.0.0.1")
            }
        }
    }
}

public struct OAuthToken: Codable, Sendable, Hashable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    /// Provider data that comes with the grant (pCloud API host, Aliyun drive ids, Box/115 user ids…).
    public var extra: [String: String]
    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil, extra: [String: String] = [:]) {
        self.accessToken = accessToken; self.refreshToken = refreshToken; self.expiresAt = expiresAt; self.extra = extra
    }
    var isExpiring: Bool { expiresAt.map { $0.timeIntervalSinceNow < 60 } ?? false }

    /// Standard OAuth2 token JSON (`access_token`, `refresh_token`, `expires_in`), tolerant of camelCase.
    static func from(_ json: [String: Any], previous: OAuthToken? = nil) throws -> OAuthToken {
        let data = (json["data"] as? [String: Any]) ?? json
        guard let access = (data["access_token"] ?? data["accessToken"]) as? String, !access.isEmpty else {
            let rawMsg = (json["error_description"] ?? json["error"] ?? json["message"]).map { "\($0)" }
            let msg = NASServerValidation.sanitizeErrorMessage(rawMsg)
            throw MediaSourceError.authenticationFailedWith(msg.isEmpty ? "no access_token" : msg)
        }
        var t = OAuthToken(accessToken: access, refreshToken: ((data["refresh_token"] ?? data["refreshToken"]) as? String) ?? previous?.refreshToken,
                           extra: previous?.extra ?? [:])
        if let e = CloudJSON.number(data["expires_in"] ?? data["expiresIn"]) { t.expiresAt = Date().addingTimeInterval(Double(e)) }
        else if let s = (data["expiredAt"] ?? data["expires_at"]) as? String, let d = CloudJSON.date(s) { t.expiresAt = d }
        return t
    }

    public static func load(source: UUID, keychain: KeychainStore) -> OAuthToken? {
        (try? keychain.data(.oauthToken, for: source)).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
    public func save(source: UUID, keychain: KeychainStore) throws {
        try keychain.setData(JSONEncoder().encode(self), .oauthToken, for: source, label: "FreeFuse cloud token")
    }
}

extension MediaSourceError {
    static func authenticationFailedWith(_ reason: String) -> MediaSourceError { .unsupported("授权失败：\(reason)") }
}

/// PKCE verifier / S256 challenge.
public struct PKCE: Sendable {
    public let verifier: String
    public let challenge: String
    public init() {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        verifier = Data(bytes).base64URL
        challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// Holds one source's token, refreshes it before expiry (concurrent callers share one refresh) and
/// persists every new token. A failed refresh surfaces as `authenticationFailed` (re-authorize).
public actor OAuthSession {
    private static let persistenceLock = NSLock()
    public nonisolated let provider: CloudProvider
    public let sourceID: UUID
    public nonisolated let credential: CloudAppCredential
    private let keychain: KeychainStore?
    private let refresher: @Sendable (OAuthToken, CloudAppCredential) async throws -> OAuthToken
    public private(set) var token: OAuthToken
    private var inflight: Task<OAuthToken, Error>?

    public init(provider: CloudProvider, sourceID: UUID, credential: CloudAppCredential, token: OAuthToken, keychain: KeychainStore?,
                refresher: @escaping @Sendable (OAuthToken, CloudAppCredential) async throws -> OAuthToken) {
        self.provider = provider; self.sourceID = sourceID; self.credential = credential; self.token = token
        self.keychain = keychain; self.refresher = refresher
    }

    public func accessToken() async throws -> String {
        if let keychain, let latest = OAuthToken.load(source: sourceID, keychain: keychain) { token = latest }
        if token.isExpiring { return try await refresh().accessToken }
        return token.accessToken
    }

    public var extra: [String: String] { token.extra }
    public func setExtra(_ key: String, _ value: String?) {
        try? persistExtra(key, value)
    }
    public func persistExtra(_ key: String, _ value: String?) throws {
        Self.persistenceLock.lock(); defer { Self.persistenceLock.unlock() }
        var updated = keychain.flatMap { OAuthToken.load(source: sourceID, keychain: $0) } ?? token
        updated.extra[key] = value
        if let keychain { try updated.save(source: sourceID, keychain: keychain) }
        token = updated
    }

    /// Forced refresh (after a 401). Shares an in-flight refresh.
    @discardableResult
    public func refresh() async throws -> OAuthToken {
        if let inflight { return try await inflight.value }
        let current = token, cred = credential, refresher = refresher
        // Commit the single-flight refresh once against the exact `current` snapshot passed to `refresher`;
        // if waiters called `commitRefresh` later with a newer `token` as `previous`, concurrent keychain
        // `extra` writes made before the waiter joined would look "deleted" by the refresher.
        let task = Task<OAuthToken, Error> {
            let fresh: OAuthToken
            do {
                fresh = try await refresher(current, cred)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw MediaSourceError.authenticationFailed
            }
            return try self.commitRefresh(fresh, previous: current)
        }
        inflight = task
        defer { inflight = nil }
        return try await task.value
    }

    private func commitRefresh(_ refreshed: OAuthToken, previous: OAuthToken) throws -> OAuthToken {
        Self.persistenceLock.lock(); defer { Self.persistenceLock.unlock() }
        let latest = keychain.flatMap { OAuthToken.load(source: sourceID, keychain: $0) } ?? token
        // Another source instance may have rotated/re-authorized the grant while this request ran.
        if latest.accessToken != previous.accessToken {
            token = latest; return latest
        }
        var fresh = refreshed
        var extras = latest.extra
        // Apply only provider changes made by this refresh. Unchanged stale values must not undo
        // a newly pinned/removed shared folder or namespace update from a different instance.
        for key in Set(previous.extra.keys).union(fresh.extra.keys) where previous.extra[key] != fresh.extra[key] {
            extras[key] = fresh.extra[key]
        }
        fresh.extra = extras
        if let keychain { try fresh.save(source: sourceID, keychain: keychain) }
        token = fresh; return fresh
    }
}

/// JSON-over-HTTP helper shared by the providers: auth header, one refresh-and-retry on 401,
/// bounded backoff on 429/5xx (honouring Retry-After), provider error mapping.
public struct CloudHTTP: Sendable {
    public enum AuthPlacement: Sendable { case bearer, oauthPrefix, cookie, query(String), none }
    let session: URLSession
    let auth: OAuthSession?
    let placement: AuthPlacement
    var extraHeaders: [String: String] = [:]
    /// Some providers report auth expiration inside a 200 body.
    var authError: (@Sendable ([String: Any]) -> Bool)?
    /// Some providers report errors inside a 200 body (`errno`, `code`, `state:false`).
    var bodyError: (@Sendable ([String: Any]) -> String?)?
    static let maxAttempts = 4

    public init(session: URLSession = CloudNetworking.session, auth: OAuthSession?, placement: AuthPlacement = .bearer,
                extraHeaders: [String: String] = [:], authError: (@Sendable ([String: Any]) -> Bool)? = nil,
                bodyError: (@Sendable ([String: Any]) -> String?)? = nil) {
        self.session = session; self.auth = auth; self.placement = placement; self.extraHeaders = extraHeaders
        self.authError = authError; self.bodyError = bodyError
    }

    public enum Body: Sendable { case none, json([String: any Sendable]), form([String: String]), raw(Data, String) }

    public func json(_ method: String = "GET", _ url: URL, query: [String: String] = [:], body: Body = .none,
                     headers: [String: String] = [:]) async throws -> [String: Any] {
        let data = try await send(method, url, query: query, body: body, headers: headers)
        if data.isEmpty { return [:] }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { throw MediaSourceError.decoding("not JSON") }
        let dict = (obj as? [String: Any]) ?? ["items": obj]
        if let authError, authError(dict) { throw MediaSourceError.authenticationFailed }
        if let bodyError, let message = bodyError(dict) {
            let sanitized = NASServerValidation.sanitizeErrorMessage(message)
            throw MediaSourceError.unsupported(sanitized.isEmpty ? "云盘接口错误" : sanitized)
        }
        return dict
    }

    public func send(_ method: String, _ url: URL, query: [String: String] = [:], body: Body = .none,
                     headers: [String: String] = [:], allowRefresh: Bool = true, accepting statuses: Set<Int> = []) async throws -> Data {
        var attempt = 0, refreshed = false
        while true {
            attempt += 1
            let req = try await request(method, url, query: query, body: body, headers: headers)
            if let provider = auth?.provider { try await CloudRateLimiter.shared.acquire(for: provider) }
            let (data, response) = try await CloudTransfer.read(req, session: session)
            let status = response.statusCode
            if (200..<300).contains(status) || statuses.contains(status) { return data }
            if status == 401, allowRefresh, !refreshed, let auth {
                refreshed = true
                try await auth.refresh()
                continue
            }
            let idempotent = ["GET", "HEAD", "OPTIONS", "PUT", "DELETE"].contains(method.uppercased())
            if status == 429 || (status >= 500 && idempotent && attempt < Self.maxAttempts) {
                let numeric = response.value(forHTTPHeaderField: "Retry-After").flatMap(Self.retryAfter)
                let wait = Duration.seconds(max(0.05, min(numeric ?? pow(2, Double(attempt - 1)), 30)))
                if status == 429, let provider = auth?.provider {
                    await CloudRateLimiter.shared.throttle(provider, for: wait)
                }
                if attempt < Self.maxAttempts {
                    try await Task.sleep(for: wait)
                    continue
                }
            }
            if status == 401 || status == 403 { throw MediaSourceError.authenticationFailed }
            if status == 404 { throw MediaSourceError.notFound(url.path) }
            // Responses and URLs can echo access tokens. Do not surface them to logs/UI.
            throw MediaSourceError.httpStatus(status, nil)
        }
    }

    private static func retryAfter(_ value: String) -> Double? {
        if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }

    func request(_ method: String, _ url: URL, query: [String: String], body: Body, headers: [String: String]) async throws -> URLRequest {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        var items = c.queryItems ?? []
        for (k, v) in query.sorted(by: { $0.key < $1.key }) { items.append(URLQueryItem(name: k, value: v)) }
        let token = try await auth?.accessToken()
        if case .query(let name) = placement, let token { items.append(URLQueryItem(name: name, value: token)) }
        if !items.isEmpty { c.queryItems = items }
        // "+" in query values must stay literal for form-style servers.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var req = URLRequest(url: c.url!)
        req.httpMethod = method
        req.timeoutInterval = 30
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let token {
            switch placement {
            case .bearer: req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            case .oauthPrefix: req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
            case .cookie: req.setValue(token, forHTTPHeaderField: "Cookie")
            case .query, .none: break
            }
        }
        switch body {
        case .none: break
        case .json(let obj):
            req.httpBody = try JSONSerialization.data(withJSONObject: obj)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        case .form(let fields):
            req.httpBody = Data(CloudHTTP.formEncode(fields).utf8)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        case .raw(let data, let type):
            req.httpBody = data
            req.setValue(type, forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    static func formEncode(_ fields: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        return fields.sorted { $0.key < $1.key }.map {
            "\($0.key.addingPercentEncoding(withAllowedCharacters: allowed)!)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed)!)"
        }.joined(separator: "&")
    }
}

/// Tolerant JSON field access (providers mix numbers and strings).
enum CloudJSON {
    static func downloadURL(_ value: String) -> URL? {
        guard let url = URL(string: value), url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else { return nil }
        return url
    }
    static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }
    static func number(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let objCType = String(cString: n.objCType)
            if objCType == "f" || objCType == "d" {
                let d = n.doubleValue
                guard d.isFinite, d.rounded(.towardZero) == d,
                      let exact = Int64(exactly: d) else { return nil }
                return exact
            }
            if objCType == "Q" {
                return Int64(exactly: n.uint64Value)
            }
            return n.int64Value
        }
        if let s = v as? String { return Int64(s) }
        return nil
    }
    static func integer(_ v: Any?) -> Int? {
        number(v).flatMap(Int.init(exactly:))
    }
    static func bool(_ v: Any?) -> Bool? {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.intValue != 0 }
        if let s = v as? String { return ["1", "true", "yes"].contains(s.lowercased()) }
        return nil
    }
    static func dicts(_ v: Any?) -> [[String: Any]] { v as? [[String: Any]] ?? [] }
    static func dict(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }

    static func date(_ v: Any?) -> Date? {
        if let n = v as? NSNumber { let t = n.doubleValue; return Date(timeIntervalSince1970: t > 1e12 ? t / 1000 : t) }
        guard let s = v as? String, !s.isEmpty else { return nil }
        if let t = Double(s) { return Date(timeIntervalSince1970: t > 1e12 ? t / 1000 : t) }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        for fmt in ["yyyy-MM-dd HH:mm:ss", "EEE, dd MMM yyyy HH:mm:ss Z"] { f.dateFormat = fmt; if let d = f.date(from: s) { return d } }
        return nil
    }
}

// MARK: - Provider API

public struct CloudItem: Sendable, Hashable, Codable {
    public var id: String
    public var name: String
    public var isFolder: Bool
    public var size: Int64?
    public var modified: Date?
    /// Provider handles needed later (Baidu/Yandex/Dropbox path, 115 pick_code, Aliyun drive id).
    public var extra: [String: String]
    public init(id: String, name: String, isFolder: Bool, size: Int64? = nil, modified: Date? = nil, extra: [String: String] = [:]) {
        self.id = id; self.name = name; self.isFolder = isFolder; self.size = size; self.modified = modified; self.extra = extra
    }
}

public struct CloudPage: Sendable {
    public var items: [CloudItem]
    /// Opaque continuation (cursor / page token / offset), nil at the end.
    public var next: String?
    /// Exact directory count for providers whose offset pagination guarantees one.
    var expectedTotal: Int?
    public init(items: [CloudItem], next: String?) { self.items = items; self.next = next }
}

/// One provider's REST surface. `folder == nil` is the drive root (providers may add virtual roots,
/// e.g. Google shared drives or Aliyun backup/resource drives).
public protocol CloudDriveAPI: Sendable {
    var provider: CloudProvider { get }
    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage
    /// Stream location for a file: a temporary link (with expiry) or the API URL plus auth headers.
    func link(for file: CloudItem) async throws -> ResolvedLink
    func refreshLink(for file: CloudItem) async throws -> ResolvedLink
    /// Account name for "test connection".
    func accountName() async throws -> String
    var supportsFileOperations: Bool { get }
    var deletionIsPermanent: Bool { get }
    /// Links answer with a redirect to another host (Box content, Baidu dlink): follow it, dropping Authorization.
    var linksRedirectCrossOrigin: Bool { get }
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws
    func delete(_ item: CloudItem) async throws
}

public extension CloudDriveAPI {
    func refreshLink(for file: CloudItem) async throws -> ResolvedLink { try await link(for: file) }
    var supportsFileOperations: Bool { false }
    var deletionIsPermanent: Bool { true }
    var linksRedirectCrossOrigin: Bool { false }
    func rename(_ item: CloudItem, in folder: CloudItem?, to name: String) async throws { throw MediaSourceError.unsupported("rename") }
    func delete(_ item: CloudItem) async throws { throw MediaSourceError.unsupported("delete") }
}
