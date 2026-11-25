import Foundation
import Synchronization

protocol InvalidatableHTTPSource: MediaSource {
    nonisolated func invalidateHTTPConnections()
}

/// Thin URLSession wrapper shared by the HTTP-based sources.
struct HTTPClient: Sendable {
    private let session: URLSession
    private let lifetime = HTTPClientLifetime()

    init(session: URLSession? = nil, timeout: TimeInterval = 20) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = timeout
            cfg.httpShouldSetCookies = false
            cfg.httpCookieStorage = nil
            cfg.urlCredentialStorage = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
    }

    /// Send and return body + response. Does not throw on non-2xx.
    func raw(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await withActiveSession { session in
                let (data, resp) = try await session.data(for: request, delegate: OriginBoundRedirectDelegate(origin: request.url))
                guard let http = resp as? HTTPURLResponse else { throw MediaSourceError.decoding("non-HTTP response") }
                return (data, http)
            }
        } catch is CancellationError {
            throw MediaSourceError.cancelled
        } catch let e as URLError where e.code == .cancelled {
            throw MediaSourceError.cancelled
        }
    }

    /// Streams response body while enforcing `maxBytes` incrementally so oversized payloads abort immediately.
    func raw(_ request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await withActiveSession { session in
                let delegate = OriginBoundRedirectDelegate(origin: request.url)
                let (bytes, resp) = try await session.bytes(for: request, delegate: delegate)
                defer { bytes.task.cancel() }
                guard let http = resp as? HTTPURLResponse else { throw MediaSourceError.decoding("non-HTTP response") }
                if http.expectedContentLength > Int64(maxBytes) {
                    throw MediaSourceError.decoding("Oversized HTTP response")
                }
                var data = Data()
                if http.expectedContentLength > 0 {
                    data.reserveCapacity(min(maxBytes, Int(http.expectedContentLength)))
                }
                for try await byte in bytes {
                    if data.count >= maxBytes {
                        throw MediaSourceError.decoding("Oversized HTTP response")
                    }
                    data.append(byte)
                }
                return (data, http)
            }
        } catch let err as MediaSourceError {
            throw err
        } catch is CancellationError {
            throw MediaSourceError.cancelled
        } catch let e as URLError where e.code == .cancelled {
            throw MediaSourceError.cancelled
        }
    }

    /// Send and throw on non-2xx (401/403 become `.authenticationFailed`, 404 `.notFound`).
    @discardableResult
    func send(_ request: URLRequest) async throws -> Data {
        let (data, http) = try await raw(request)
        try Self.check(http, data: data, url: request.url)
        return data
    }

    /// Bounds small-resource responses before collecting their bytes, including chunked responses.
    func boundedData(_ request: URLRequest, byteLimit: Int, allowCrossOrigin: Bool = false) async throws -> Data {
        try await withActiveSession { session in
            let delegate = OriginBoundRedirectDelegate(origin: request.url, allowCrossOrigin: allowCrossOrigin)
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.expectedContentLength <= byteLimit else {
                throw MediaSourceError.decoding("Invalid or oversized HTTP response")
            }
            try Self.check(http, data: Data(), url: request.url)
            var data = Data()
            if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
            for try await byte in bytes {
                guard data.count < byteLimit else { throw MediaSourceError.decoding("Oversized HTTP response") }
                data.append(byte)
            }
            return data
        }
    }

    func checkActive() throws {
        guard !lifetime.state.withLock({ $0.retired }) else { throw MediaSourceError.cancelled }
    }

    func retire() {
        let requests = lifetime.state.withLock { state -> [@Sendable () -> Void]? in
            guard !state.retired else { return nil }
            state.retired = true
            return Array(state.requests.values)
        }
        guard let requests else { return }
        for cancel in requests { cancel() }
        if requests.isEmpty { session.invalidateAndCancel() }
    }

    private func withActiveSession<T: Sendable>(_ work: @escaping @Sendable (URLSession) async throws -> T) async throws -> T {
        let id = UUID()
        let task: Task<T, Error> = try lifetime.state.withLock { state in
            guard !state.retired else { throw MediaSourceError.cancelled }
            let task = Task { [session] in
                try Task.checkCancellation()
                return try await work(session)
            }
            state.requests[id] = { task.cancel() }
            return task
        }
        defer {
            let finished = lifetime.state.withLock { state in
                state.requests[id] = nil
                return state.retired && state.requests.isEmpty
            }
            // Foundation raises if an async URLSession task starts after the session is invalidated.
            if finished { session.invalidateAndCancel() }
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func json<T: Decodable>(_ type: T.Type, _ request: URLRequest, decoder: JSONDecoder = JSONDecoder()) async throws -> T {
        let data = try await send(request)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw MediaSourceError.decoding("\(T.self): \(error)")
        }
    }

    static func check(_ http: HTTPURLResponse, data: Data, url: URL?) throws {
        switch http.statusCode {
        case 200..<300: return
        case 401, 403: throw MediaSourceError.authenticationFailed
        case 404: throw MediaSourceError.notFound(url?.path ?? "")
        default:
            let snippet = NASServerValidation.sanitizeErrorMessage(String(data: data.prefix(500), encoding: .utf8))
            throw MediaSourceError.httpStatus(http.statusCode, snippet.isEmpty ? nil : snippet)
        }
    }
}

private final class HTTPClientLifetime: Sendable {
    struct State {
        var retired = false
        var requests: [UUID: @Sendable () -> Void] = [:]
    }

    let state = Mutex(State())
}

extension URL {
    /// Append a source-relative path ("/Movies/A b.mkv") to a base URL, percent-encoding each component.
    func appendingSourcePath(_ path: String, directory: Bool = false) -> URL {
        var comps = URLComponents(url: self, resolvingAgainstBaseURL: false)!
        var base = comps.percentEncodedPath
        if base.hasSuffix("/") { base.removeLast() }
        let encoded = SourcePath.components(path).map(URL.encodePathComponent).joined(separator: "/")
        var full = base + "/" + encoded
        if directory, !full.hasSuffix("/") { full += "/" }
        comps.percentEncodedPath = full
        return comps.url!
    }

    static func encodePathComponent(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/;?#[]@!$&'()*+,=")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// Request-target (path + query) as sent on the wire; used for Digest `uri=`.
    var requestTarget: String {
        let comps = URLComponents(url: self, resolvingAgainstBaseURL: false)
        var t = comps?.percentEncodedPath ?? path
        if t.isEmpty { t = "/" }
        if let q = comps?.percentEncodedQuery { t += "?" + q }
        return t
    }
}

extension URLComponents {
    mutating func addQuery(_ items: [String: String?]) {
        var q = queryItems ?? []
        for (k, v) in items.sorted(by: { $0.key < $1.key }) {
            if let v { q.append(URLQueryItem(name: k, value: v)) }
        }
        queryItems = q.isEmpty ? nil : q
    }
}

/// API credentials (including custom X-Emby/X-Plex headers) must not follow a cross-origin redirect.
/// URLSession only strips standard Authorization automatically; custom token headers need this guard.
private final class OriginBoundRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let origin: URL?
    let allowCrossOrigin: Bool
    init(origin: URL?, allowCrossOrigin: Bool = false) {
        self.origin = origin
        self.allowCrossOrigin = allowCrossOrigin
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let origin else { completionHandler(nil); return }
        completionHandler(HTTPHeaderSanitizer.validatedRedirect(origin: origin, previousHop: response.url, newRequest: request, allowCrossOrigin: allowCrossOrigin))
    }
}

/// Shared cross-origin redirect validation and case-insensitive sensitive header stripping.
public enum HTTPHeaderSanitizer {
    public static let sensitiveAuthHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "cookie2",
        "x-emby-token",
        "x-emby-authorization",
        "x-mediabrowser-token",
        "x-plex-token",
        "x-zspace-token",
        "x-api-key",
        "api-key",
        "x-auth-token",
    ]

    public static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        ServerStreamURL.sameOrigin(a, b)
    }

    public static func strippingAuthHeaders(from headers: [String: String]) -> [String: String] {
        headers.filter { !sensitiveAuthHeaderNames.contains($0.key.lowercased()) }
    }

    public static func strippingAuthHeaders(from request: URLRequest) -> URLRequest {
        var copy = request
        if let fields = copy.allHTTPHeaderFields, !fields.isEmpty {
            for key in fields.keys where sensitiveAuthHeaderNames.contains(key.lowercased()) {
                copy.setValue(nil, forHTTPHeaderField: key)
            }
        }
        return copy
    }

    /// Validates a redirect hop: blocks HTTPS->HTTP downgrades (across initial origin and previous hop),
    /// rejects embedded URL credentials or non-HTTP(S) schemes, and strips sensitive auth headers when crossing origins.
    public static func validatedRedirect(
        origin: URL,
        previousHop: URL?,
        newRequest: URLRequest,
        allowCrossOrigin: Bool
    ) -> URLRequest? {
        guard let target = newRequest.url,
              target.user == nil, target.password == nil,
              let targetScheme = target.scheme?.lowercased(),
              ["http", "https"].contains(targetScheme) else {
            return nil
        }
        let originScheme = origin.scheme?.lowercased() ?? ""
        let prevScheme = previousHop?.scheme?.lowercased() ?? originScheme
        if (originScheme == "https" || prevScheme == "https"), targetScheme != "https" {
            return nil
        }
        if ServerStreamURL.sameOrigin(origin, target) && (previousHop.map { ServerStreamURL.sameOrigin($0, target) } ?? true) {
            return newRequest
        }
        guard allowCrossOrigin else { return nil }
        return strippingAuthHeaders(from: newRequest)
    }
}
