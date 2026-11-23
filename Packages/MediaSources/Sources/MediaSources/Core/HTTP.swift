import Foundation

/// Thin URLSession wrapper shared by the HTTP-based sources.
struct HTTPClient: Sendable {
    let session: URLSession

    init(session: URLSession? = nil, timeout: TimeInterval = 20) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = timeout
            cfg.httpShouldSetCookies = false
            cfg.urlCredentialStorage = nil
            cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: cfg)
        }
    }

    /// Send and return body + response. Does not throw on non-2xx.
    func raw(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, resp) = try await session.data(for: request, delegate: OriginBoundRedirectDelegate(origin: request.url))
            guard let http = resp as? HTTPURLResponse else {
                throw MediaSourceError.decoding("non-HTTP response")
            }
            return (data, http)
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
    init(origin: URL?) { self.origin = origin }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let origin, let target = request.url, ServerStreamURL.sameOrigin(origin, target),
              target.user == nil, target.password == nil else { completionHandler(nil); return }
        completionHandler(request)
    }
}
