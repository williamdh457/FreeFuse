import Foundation

/// Delivers playback state transitions without putting network I/O on playback's critical path.
public actor WebhookDispatcher {
    public enum Event: String, Codable, Sendable {
        case playbackStarted, playbackPaused, playbackResumed, playbackStopped
    }

    private struct Body: Encodable, Sendable {
        var event: Event
        var title: String
        var positionSeconds: Double
        var occurredAt: Date
    }

    private let endpoints: [URL]
    private let session: URLSession
    private var pending: [Body] = []
    private var worker: Task<Void, Never>?
    private var stopped = false

    public init(endpoints: [URL]) {
        self.endpoints = Array(endpoints.filter(Self.isValidEndpoint).prefix(8))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 5
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        self.session = URLSession(configuration: config, delegate: NoWebhookRedirects(), delegateQueue: nil)
    }

    public static func isValidEndpoint(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty, url.fragment == nil,
              url.user == nil, url.password == nil else { return false }
        if url.scheme == "https" { return true }
        return url.scheme == "http" && (host == "127.0.0.1" || host == "localhost")
    }

    public func emit(event: Event, title: String, sourceURL: URL? = nil, positionSeconds: Double) {
        guard !stopped, !endpoints.isEmpty else { return }
        var safeTitle = title
        if URLComponents(string: safeTitle)?.scheme != nil { safeTitle = "" }
        if let sourceURL, !safeTitle.isEmpty {
            let sensitiveValues = [sourceURL.absoluteString, sourceURL.user, sourceURL.password]
                + (URLComponents(url: sourceURL, resolvingAgainstBaseURL: false)?.queryItems ?? []).map(\.value)
            for value in sensitiveValues.compactMap({ $0 }).filter({ !$0.isEmpty }) where safeTitle.contains(value) {
                safeTitle = safeTitle.replacingOccurrences(of: value, with: "")
            }
        }
        if pending.count == 128 { pending.removeFirst() }
        pending.append(Body(event: event, title: String(safeTitle.prefix(512)),
                            positionSeconds: positionSeconds.isFinite ? max(0, positionSeconds) : 0, occurredAt: Date()))
        if worker == nil { worker = Task { [weak self] in await self?.deliver() } }
    }

    public func stop() {
        stopped = true
        worker?.cancel()
        pending.removeAll()
        session.invalidateAndCancel()
    }

    private func deliver() async {
        defer { worker = nil }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        while !pending.isEmpty, !Task.isCancelled {
            let event = pending.removeFirst()
            guard let data = try? encoder.encode(event) else { continue }
            for endpoint in endpoints {
                if Task.isCancelled { break }
                var req = URLRequest(url: endpoint)
                req.httpMethod = "POST"
                req.httpBody = data
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                // No response body is needed and a remote endpoint cannot hold playback.
                if let (bytes, _) = try? await session.bytes(for: req) { bytes.task.cancel() }
            }
        }
    }
}

private final class NoWebhookRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
