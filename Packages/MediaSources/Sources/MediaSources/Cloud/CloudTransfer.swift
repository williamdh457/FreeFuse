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
        let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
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
            guard let target = request.url, target.scheme?.lowercased() == "https", target.user == nil, target.password == nil else {
                completionHandler(nil); return
            }
            guard ServerStreamURL.sameOrigin(origin, target) else {
                guard allowCrossOrigin else { completionHandler(nil); return }
                var clean = request
                clean.setValue(nil, forHTTPHeaderField: "Authorization")
                clean.setValue(nil, forHTTPHeaderField: "Cookie")
                completionHandler(clean); return
            }
            completionHandler(request)
        }
    }
}
