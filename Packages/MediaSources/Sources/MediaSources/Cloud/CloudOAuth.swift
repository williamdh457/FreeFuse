import CryptoKit
import Foundation

/// Authorization endpoints per provider (public developer documentation). The App opens `authorizationRequest`
/// in ASWebAuthenticationSession and passes the callback URL (or a pasted code) back to `exchange`.
public enum CloudOAuth {
    public static func cookieToken(_ cookie: String) throws -> OAuthToken {
        let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw MediaSourceError.invalidConfiguration("请填写 Cookie") }
        guard trimmed.utf8.count <= 16_384 else {
            throw MediaSourceError.invalidConfiguration("Cookie 长度超出限制")
        }
        guard trimmed.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw MediaSourceError.invalidConfiguration("Cookie 必须为单行且不能包含控制字符")
        }
        guard trimmed.contains("=") else {
            throw MediaSourceError.invalidConfiguration("Cookie 格式无效")
        }
        return OAuthToken(accessToken: trimmed)
    }

    public static func clientToken(_ provider: CloudProvider, credential: CloudAppCredential, session: URLSession = CloudNetworking.session) async throws -> OAuthToken {
        try credential.validate(for: provider)
        guard provider == .pan123 else { throw MediaSourceError.unsupported("client credentials") }
        return try await Pan123API.clientToken(credential: credential, session: session)
    }
    struct Config: Sendable {
        var authorize: URL
        var token: URL
        var scopes: [String] = []
        var scopeSeparator = " "
        var pkce = true
        var extraAuthorize: [String: String] = [:]
        enum TokenStyle: Sendable { case form, json, query }
        var tokenStyle: TokenStyle = .form
    }

    static func config(_ p: CloudProvider) -> Config? {
        let u = { (s: String) in URL(string: s)! }
        switch p {
        case .googleDrive:
            return Config(authorize: u("https://accounts.google.com/o/oauth2/v2/auth"), token: u("https://oauth2.googleapis.com/token"),
                          scopes: ["https://www.googleapis.com/auth/drive"], extraAuthorize: ["access_type": "offline", "prompt": "consent"])
        case .dropbox:
            return Config(authorize: u("https://www.dropbox.com/oauth2/authorize"), token: u("https://api.dropboxapi.com/oauth2/token"),
                          extraAuthorize: ["token_access_type": "offline"])
        case .oneDrive:
            return Config(authorize: u("https://login.microsoftonline.com/common/oauth2/v2.0/authorize"),
                          token: u("https://login.microsoftonline.com/common/oauth2/v2.0/token"),
                          scopes: ["offline_access", "Files.ReadWrite.All", "User.Read"])
        case .box:
            return Config(authorize: u("https://account.box.com/api/oauth2/authorize"), token: u("https://api.box.com/oauth2/token"), pkce: false)
        case .pCloud:
            // Token host comes back in the redirect (`hostname`: api.pcloud.com / eapi.pcloud.com).
            return Config(authorize: u("https://my.pcloud.com/oauth2/authorize"), token: u("https://api.pcloud.com/oauth2_token"), pkce: false, tokenStyle: .query)
        case .yandex:
            return Config(authorize: u("https://oauth.yandex.com/authorize"), token: u("https://oauth.yandex.com/token"),
                          extraAuthorize: ["force_confirm": "yes"])
        case .aliyun:
            return Config(authorize: u("https://openapi.alipan.com/oauth/authorize"), token: u("https://openapi.alipan.com/oauth/access_token"),
                          scopes: ["user:base", "file:all:read", "file:all:write"], scopeSeparator: ",", tokenStyle: .json)
        case .baidu:
            return Config(authorize: u("https://openapi.baidu.com/oauth/2.0/authorize"), token: u("https://openapi.baidu.com/oauth/2.0/token"),
                          scopes: ["basic", "netdisk"], scopeSeparator: ",", pkce: false, tokenStyle: .query)
        case .pan115, .pan123, .guangya, .quark, .tianyi189:
            return nil
        }
    }

    public struct Request: Sendable {
        public let url: URL
        public let state: String
        public let verifier: String?
        public let redirectURI: String
        /// For ASWebAuthenticationSession's callbackURLScheme.
        public var callbackScheme: String? { URL(string: redirectURI)?.scheme }
    }

    public static func authorizationRequest(_ provider: CloudProvider, credential: CloudAppCredential) throws -> Request {
        try credential.validate(for: provider)
        guard let cfg = config(provider) else { throw MediaSourceError.unsupported("\(provider.displayName) 不使用浏览器授权") }
        let redirect = credential.redirectURI ?? provider.defaultRedirectURI
        let state = UUID().uuidString
        let pkce = cfg.pkce ? PKCE() : nil
        var c = URLComponents(url: cfg.authorize, resolvingAgainstBaseURL: false)!
        var q = ["response_type": "code", "client_id": credential.clientID, "redirect_uri": redirect, "state": state]
        if !cfg.scopes.isEmpty { q["scope"] = cfg.scopes.joined(separator: cfg.scopeSeparator) }
        if let pkce { q["code_challenge"] = pkce.challenge; q["code_challenge_method"] = "S256" }
        q.merge(cfg.extraAuthorize) { $1 }
        c.queryItems = q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        return Request(url: c.url!, state: state, verifier: pkce?.verifier, redirectURI: redirect)
    }

    /// Callback URL → token. Verifies `state`; reads pCloud's API host from the redirect.
    public static func exchange(_ provider: CloudProvider, credential: CloudAppCredential, request: Request, callback: URL,
                                session: URLSession = CloudNetworking.session) async throws -> OAuthToken {
        guard let expected = URLComponents(string: request.redirectURI),
              let actual = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              expected.scheme?.lowercased() == actual.scheme?.lowercased(),
              expected.host?.lowercased() == actual.host?.lowercased(), expected.port == actual.port,
              expected.path == actual.path, actual.user == nil, actual.password == nil else {
            throw MediaSourceError.authenticationFailedWith("回调地址不匹配")
        }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard Set(items.map(\.name)).count == items.count else { throw MediaSourceError.authenticationFailedWith("回调参数重复") }
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        if value("error") != nil { throw MediaSourceError.authenticationFailed }
        guard value("state") == request.state else { throw MediaSourceError.authenticationFailedWith("state 不匹配") }
        guard let code = value("code") else { throw MediaSourceError.authenticationFailedWith("回调中没有授权码") }
        var extra: [String: String] = [:]
        if provider == .pCloud, let host = value("hostname") {
            guard ["api.pcloud.com", "eapi.pcloud.com"].contains(host) else { throw MediaSourceError.authenticationFailed }
            extra["apiHost"] = host
        }
        return try await exchange(provider, credential: credential, request: request, code: code, extra: extra, session: session)
    }

    /// Manually pasted authorization code (providers whose console rejects custom URL schemes).
    public static func exchange(_ provider: CloudProvider, credential: CloudAppCredential, request: Request, code: String,
                                extra: [String: String] = [:], session: URLSession = CloudNetworking.session) async throws -> OAuthToken {
        var fields = ["grant_type": "authorization_code", "code": code.trimmingCharacters(in: .whitespacesAndNewlines),
                      "redirect_uri": request.redirectURI, "client_id": credential.clientID]
        if let s = credential.clientSecret, !s.isEmpty { fields["client_secret"] = s }
        if let v = request.verifier { fields["code_verifier"] = v }
        var token = try await tokenRequest(provider, fields: fields, apiHost: extra["apiHost"], session: session)
        token.extra.merge(extra) { $1 }
        return token
    }

    /// Standard refresh-token grant; 123 re-requests its client-credentials token; pCloud tokens don't expire.
    public static func refresh(_ provider: CloudProvider, token: OAuthToken, credential: CloudAppCredential,
                               session: URLSession = CloudNetworking.session) async throws -> OAuthToken {
        switch provider {
        case .pan123: return try await Pan123API.clientToken(credential: credential, session: session)
        case .pan115: return try await Pan115Auth.refresh(token, session: session)
        case .pCloud, .quark, .tianyi189: throw MediaSourceError.authenticationFailed
        default: break
        }
        guard let refresh = token.refreshToken else { throw MediaSourceError.authenticationFailed }
        var fields = ["grant_type": "refresh_token", "refresh_token": refresh, "client_id": credential.clientID]
        if let s = credential.clientSecret, !s.isEmpty { fields["client_secret"] = s }
        var fresh = try await tokenRequest(provider, fields: fields, apiHost: token.extra["apiHost"], session: session, previous: token)
        fresh.extra = token.extra
        return fresh
    }

    static func tokenRequest(_ provider: CloudProvider, fields: [String: String], apiHost: String?, session: URLSession,
                             previous: OAuthToken? = nil) async throws -> OAuthToken {
        guard let cfg = config(provider) else { throw MediaSourceError.unsupported("token") }
        var url = cfg.token
        if provider == .pCloud, let apiHost {
            guard ["api.pcloud.com", "eapi.pcloud.com"].contains(apiHost) else { throw MediaSourceError.authenticationFailed }
            url = URL(string: "https://\(apiHost)/oauth2_token")!
        }
        let http = CloudHTTP(session: session, auth: nil, placement: .none)
        let json: [String: Any]
        switch cfg.tokenStyle {
        case .form: json = try await http.json("POST", url, body: .form(fields))
        case .json: json = try await http.json("POST", url, body: .json(fields))
        case .query: json = try await http.json(provider == .pCloud ? "GET" : "POST", url, query: fields)
        }
        if provider == .pCloud, CloudJSON.number(json["result"]).map({ $0 != 0 }) == true {
            throw MediaSourceError.authenticationFailedWith(CloudJSON.string(json["error"]) ?? "pCloud error")
        }
        return try OAuthToken.from(json, previous: previous)
    }

    /// Builds the session a source uses, wired to the provider's refresh grant.
    public static func session(_ provider: CloudProvider, sourceID: UUID, credential: CloudAppCredential, token: OAuthToken,
                               keychain: KeychainStore?, urlSession: URLSession = CloudNetworking.session) -> OAuthSession {
        OAuthSession(provider: provider, sourceID: sourceID, credential: credential, token: token, keychain: keychain) { t, c in
            try await refresh(provider, token: t, credential: c, session: urlSession)
        }
    }
}

/// 115 open platform device-code (QR) sign-in: show `qrcode` as a QR image, poll until scanned and confirmed.
public enum Pan115Auth {
    public struct Pending: Sendable {
        public let qrPayload: String
        let uid: String, time: String, sign: String, verifier: String
    }

    public static func start(credential: CloudAppCredential, session: URLSession = CloudNetworking.session) async throws -> Pending {
        let pkce = PKCE()
        // Public 115 PKCE contract: URL-safe base64 of the binary SHA-256 digest.
        let challenge = pkce.challenge
        let http = CloudHTTP(session: session, auth: nil, placement: .none)
        let json = try await http.json("POST", URL(string: "https://passportapi.115.com/open/authDeviceCode")!,
                                       body: .form(["client_id": credential.clientID, "code_challenge": challenge, "code_challenge_method": "sha256"]))
        let d = CloudJSON.dict(json["data"])
        guard let uid = CloudJSON.string(d["uid"]), let qr = CloudJSON.string(d["qrcode"]), let time = CloudJSON.string(d["time"]),
              let sign = CloudJSON.string(d["sign"]) else { throw MediaSourceError.authenticationFailedWith(CloudJSON.string(json["message"]) ?? "115 设备码失败") }
        return Pending(qrPayload: qr, uid: uid, time: time, sign: sign, verifier: pkce.verifier)
    }

    /// Polls the QR status (long-poll endpoint) until confirmed, then trades it for a token.
    public static func wait(_ p: Pending, timeout: Duration = .seconds(300), session: URLSession = CloudNetworking.session) async throws -> OAuthToken {
        let http = CloudHTTP(session: session, auth: nil, placement: .none)
        let deadline = ContinuousClock.now + timeout
        var confirmed = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let status: [String: Any]
            do {
                status = try await http.json("GET", URL(string: "https://qrcodeapi.115.com/get/status/")!,
                                             query: ["uid": p.uid, "time": p.time, "sign": p.sign])
            } catch let error as URLError where error.code == .timedOut { continue }
            let state = CloudJSON.number(CloudJSON.dict(status["data"])["status"])
            if CloudJSON.bool(status["state"]) == false { throw MediaSourceError.authenticationFailedWith("二维码已失效") }
            if state == 2 { confirmed = true; break }
            if state == -1 || state == -2 { throw MediaSourceError.authenticationFailedWith("二维码已过期或已取消") }
            try await Task.sleep(for: .seconds(1))
        }
        try Task.checkCancellation()
        guard confirmed else { throw MediaSourceError.authenticationFailedWith("二维码等待超时，请重试") }
        let json = try await http.json("POST", URL(string: "https://passportapi.115.com/open/deviceCodeToToken")!,
                                       body: .form(["uid": p.uid, "code_verifier": p.verifier]))
        return try OAuthToken.from(json)
    }

    static func refresh(_ token: OAuthToken, session: URLSession) async throws -> OAuthToken {
        guard let r = token.refreshToken else { throw MediaSourceError.authenticationFailed }
        let http = CloudHTTP(session: session, auth: nil, placement: .none)
        let json = try await http.json("POST", URL(string: "https://passportapi.115.com/open/refreshToken")!, body: .form(["refresh_token": r]))
        return try OAuthToken.from(json, previous: token)
    }
}
