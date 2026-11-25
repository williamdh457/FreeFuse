import Foundation

/// AList and OpenList share a versioned file API. Authentication is used only on the configured origin.
public actor AListSource: InvalidatableHTTPSource {
    nonisolated func invalidateHTTPConnections() { http.retire() }
    public nonisolated let id: UUID
    public nonisolated let kind: SourceKind = .alist
    public nonisolated let displayName: String
    private let baseURL: URL
    private let username: String
    private let password: String
    private let allowInsecureHTTP: Bool
    private let proxyRoute: SourceProxyRoute?
    private let http: HTTPClient
    private var token: String?
    private var loginTask: Task<String, Error>?

    public init(id: UUID = UUID(), displayName: String? = nil, baseURL: URL, username: String, password: String,
                allowInsecureHTTP: Bool = false, session: URLSession? = nil, proxyRoute: SourceProxyRoute? = nil) {
        self.id = id
        self.displayName = displayName ?? baseURL.host() ?? "AList / OpenList"
        self.baseURL = baseURL
        self.username = username
        self.password = password
        self.allowInsecureHTTP = allowInsecureHTTP
        self.proxyRoute = proxyRoute
        self.http = HTTPClient(session: proxyRoute.map { URLSession(configuration: $0.sessionConfiguration()) } ?? session)
    }

    private struct Envelope<Value: Decodable>: Decodable {
        let code: Int
        let data: Value?
    }

    private struct Login: Codable {
        let username: String
        let password: String
    }

    private struct LoginResult: Decodable {
        let token: String
    }

    private struct PathRequest: Encodable {
        let path: String
        var page: Int?
        var perPage: Int?
        enum CodingKeys: String, CodingKey {
            case path, page
            case perPage = "per_page"
        }
    }

    private struct File: Decodable {
        let name: String
        let size: Int64?
        let directory: Bool
        let modified: String?
        let rawURL: String?
        let sign: String?
        enum CodingKeys: String, CodingKey {
            case name, size, modified, sign
            case rawURL = "raw_url"
            case directory = "is_dir"
        }
    }

    private struct Page: Decodable {
        let content: [File]?
        let total: Int?
        let hasMore: Bool?
        enum CodingKeys: String, CodingKey {
            case content, total
            case hasMore = "has_more"
        }
    }

    public func testConnection() async throws {
        _ = try await request(Page.self, endpoint: "/api/fs/list", body: PathRequest(path: "/", page: 1, perPage: 1))
    }

    public func list(path: String) async throws -> [SourceEntry] {
        let path = SourcePath.normalize(path)
        let pageSize = 200
        var entries: [SourceEntry] = []
        var visited = Set<String>()
        for page in 1...1000 {
            try Task.checkCancellation()
            let result = try await request(Page.self, endpoint: "/api/fs/list",
                                           body: PathRequest(path: path, page: page, perPage: pageSize))
            let rows = result.content ?? []
            for row in rows {
                guard !row.name.isEmpty, row.name != ".", row.name != "..",
                      !row.name.contains("/"), !row.name.contains("\0") else {
                    throw MediaSourceError.decoding("AList 返回了无效文件名")
                }
                let relativePath = SourcePath.join(path, row.name)
                guard visited.insert(relativePath).inserted else {
                    throw MediaSourceError.decoding("AList 目录分页重复，请刷新后重试")
                }
                entries.append(SourceEntry(name: row.name, isDirectory: row.directory,
                                           size: row.size, modified: Self.parseDate(row.modified), path: relativePath))
            }
            let hasMore = result.hasMore ?? result.total.map { entries.count < $0 } ?? (rows.count >= pageSize)
            if !hasMore { return entries.sortedForBrowsing() }
            guard !rows.isEmpty else { throw MediaSourceError.decoding("AList 返回了不完整的目录列表") }
        }
        throw MediaSourceError.decoding("AList 目录超出分页上限")
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        guard !entry.isDirectory else { throw MediaSourceError.unsupported("目录不可直接播放") }
        let path = SourcePath.normalize(entry.path)
        let link = try await playbackLink(path: path)
        return PlayableItem(url: link.url, headers: link.headers, title: entry.name,
                            linkRefresher: LinkRefresher { try await self.playbackLink(path: path) },
                            allowsCrossOriginRedirects: true, proxyRoute: proxyRoute)
    }

    private func playbackLink(path: String) async throws -> ResolvedLink {
        let file = try await request(File.self, endpoint: "/api/fs/get", body: PathRequest(path: path))
        guard !file.directory else { throw MediaSourceError.unsupported("目录不可直接播放") }

        let url: URL
        if let rawURL = file.rawURL, !rawURL.isEmpty {
            guard let parsed = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL else {
                throw MediaSourceError.decoding("AList 播放地址无效")
            }
            url = parsed
        } else {
            let download = baseURL.appendingSourcePath("/d" + path)
            var components = URLComponents(url: download, resolvingAgainstBaseURL: false)
            if let sign = file.sign, !sign.isEmpty { components?.queryItems = [URLQueryItem(name: "sign", value: sign)] }
            guard let resolved = components?.url else { throw MediaSourceError.decoding("AList 播放地址无效") }
            url = resolved
        }

        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host(), !host.isEmpty, url.user == nil, url.password == nil, url.fragment == nil,
              baseURL.scheme?.lowercased() != "https" || scheme == "https" else {
            throw MediaSourceError.decoding("AList 返回了不受支持的播放地址")
        }
        // Signed CDN URLs carry their own credentials. Send our account token only to our server.
        let headers = try await HTTPHeaderSanitizer.sameOrigin(baseURL, url)
            ? ["Authorization": authorizationToken()] : [:]
        return ResolvedLink(url: url, headers: headers)
    }

    private func authorizationToken() async throws -> String {
        if let token { return token }
        if let loginTask { return try await loginTask.value }
        try NASServerValidation.validateURL(baseURL, allowInsecureHTTP: allowInsecureHTTP)
        guard !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MediaSourceError.invalidConfiguration("请填写 AList 用户名")
        }

        let http = self.http
        let url = baseURL.appendingSourcePath("/api/auth/login")
        let credentials = Login(username: username, password: password)
        let task = Task {
            do {
                let result = try await Self.send(LoginResult.self, client: http, url: url, body: credentials, token: nil)
                guard !result.token.isEmpty, result.token.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
                    throw MediaSourceError.authenticationFailed
                }
                return result.token
            } catch MediaSourceError.httpStatus(400, _) {
                throw MediaSourceError.authenticationFailed
            }
        }
        loginTask = task
        defer { loginTask = nil }
        let value = try await task.value
        token = value
        return value
    }

    private func request<T: Decodable & Sendable, Body: Encodable & Sendable>(
        _ type: T.Type, endpoint: String, body: Body
    ) async throws -> T {
        let initialToken = try await authorizationToken()
        let url = baseURL.appendingSourcePath(endpoint)
        do {
            return try await Self.send(type, client: http, url: url, body: body, token: initialToken)
        } catch MediaSourceError.authenticationFailed {
            if token == initialToken { token = nil }
            let refreshedToken = try await authorizationToken()
            return try await Self.send(type, client: http, url: url, body: body, token: refreshedToken)
        }
    }

    private static func send<T: Decodable & Sendable, Body: Encodable & Sendable>(
        _ type: T.Type, client: HTTPClient, url: URL, body: Body, token: String?
    ) async throws -> T {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await client.raw(request)
        switch response.statusCode {
        case 200..<300: break
        case 401, 403: throw MediaSourceError.authenticationFailed
        case 404: throw MediaSourceError.notFound(url.path)
        default: throw MediaSourceError.httpStatus(response.statusCode, nil)
        }
        guard let envelope = try? JSONDecoder().decode(Envelope<T>.self, from: data) else {
            throw MediaSourceError.decoding("AList 响应格式不受支持")
        }
        switch envelope.code {
        case 200..<300:
            guard let value = envelope.data else { throw MediaSourceError.decoding("AList 响应缺少数据") }
            return value
        case 401, 403: throw MediaSourceError.authenticationFailed
        case 404: throw MediaSourceError.notFound(url.path)
        default: throw MediaSourceError.httpStatus(envelope.code, nil)
        }
    }

    private static func parseDate(_ timestamp: String?) -> Date? {
        guard let timestamp else { return nil }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return (try? fractional.parse(timestamp)) ?? (try? Date.ISO8601FormatStyle().parse(timestamp))
    }
}
