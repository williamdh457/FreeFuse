import Foundation

/// Bounded in-memory API/sidecar responses. Download redirects may cross hosts only over HTTPS,
/// with authentication and cookies removed. API redirects stay on their original origin.
enum CloudTransfer {
    static func read(_ request: URLRequest, session: URLSession, limit: Int = 16 << 20,
                     allowCrossOrigin: Bool = false) async throws -> (Data, HTTPURLResponse) {
        guard let origin = request.url, origin.scheme?.lowercased() == "https", origin.user == nil, origin.password == nil else {
            throw MediaSourceError.invalidConfiguration("云盘接口必须使用 HTTPS")
        }
        let delegate = Redirects(origin: origin, allowCrossOrigin: allowCrossOrigin)
        let activeSession: URLSession
        let ephemeralSession: URLSession?
        if session.configuration.httpShouldSetCookies || session.configuration.httpCookieStorage != nil {
            let cfg = (session.configuration.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            cfg.httpCookieStorage = nil
            let s = URLSession(configuration: cfg)
            activeSession = s
            ephemeralSession = s
        } else {
            activeSession = session
            ephemeralSession = nil
        }
        defer { ephemeralSession?.invalidateAndCancel() }
        let (bytes, response) = try await activeSession.bytes(for: request, delegate: delegate)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw MediaSourceError.decoding("non-HTTP response") }
        guard response.expectedContentLength <= limit else { throw MediaSourceError.unsupported("云盘响应超过大小限制") }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw MediaSourceError.unsupported("云盘响应超过大小限制") }
            data.append(byte)
        }
        return (data, http)
    }

    private final class Redirects: NSObject, URLSessionTaskDelegate, Sendable {
        let origin: URL
        let allowCrossOrigin: Bool
        init(origin: URL, allowCrossOrigin: Bool) { self.origin = origin; self.allowCrossOrigin = allowCrossOrigin }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let target = request.url, target.scheme?.lowercased() == "https" else {
                completionHandler(nil); return
            }
            completionHandler(HTTPHeaderSanitizer.validatedRedirect(
                origin: origin,
                previousHop: response.url,
                newRequest: request,
                allowCrossOrigin: allowCrossOrigin
            ))
        }
    }
}
