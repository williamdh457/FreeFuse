import Foundation

/// What changed on a media server, as far as a push channel can tell.
public struct ServerChange: Sendable, Hashable {
    /// Server item ids that were added / updated / deleted / played elsewhere.
    public var itemIDs: Set<String> = []
    /// Libraries (sections) known to have changed.
    public var libraryIDs: Set<String> = []
    public init(itemIDs: Set<String> = [], libraryIDs: Set<String> = []) { self.itemIDs = itemIDs; self.libraryIDs = libraryIDs }
    public var isEmpty: Bool { itemIDs.isEmpty && libraryIDs.isEmpty }
    public mutating func formUnion(_ other: ServerChange) { itemIDs.formUnion(other.itemIDs); libraryIDs.formUnion(other.libraryIDs) }
}

/// Servers that push library changes (Plex `/:/websockets/notifications`; Infuse: FCPlexNotificationService).
public protocol ServerChangeNotifying: Sendable {
    /// One connection's worth of changes; the stream finishes or throws when the socket closes.
    func changeNotifications() async throws -> AsyncThrowingStream<ServerChange, Error>
}

extension PlexSource: ServerChangeNotifying {
    public func changeNotifications() async throws -> AsyncThrowingStream<ServerChange, Error> {
        try ensureActiveHTTPConnection()
        guard let token else { throw MediaSourceError.invalidConfiguration("Plex token missing") }
        var c = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "https" ? "wss" : "ws"
        var base = c.percentEncodedPath
        if base.hasSuffix("/") { base.removeLast() }
        c.percentEncodedPath = base + "/:/websockets/notifications"
        var req = URLRequest(url: c.url!)
        // Token in a header, never in the URL.
        for (k, v) in client.headers(token: token) { req.setValue(v, forHTTPHeaderField: k) }
        guard let url = req.url, proxyRoute == nil || ProxyConfiguration.allowsTarget(url) else {
            throw MediaSourceError.invalidConfiguration("此 WebSocket 地址不支持代理")
        }
        let config = proxyRoute?.sessionConfiguration() ?? .ephemeral
        let session = URLSession(configuration: config, delegate: NotificationRedirectPolicy(), delegateQueue: nil)
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 4 << 20
        task.resume()
        return AsyncThrowingStream { continuation in
            let reader = Task {
                do {
                    while !Task.isCancelled {
                        let message = try await task.receive()
                        let data: Data
                        switch message {
                        case .data(let d): data = d
                        case .string(let s): data = Data(s.utf8)
                        @unknown default: continue
                        }
                        let change = PlexNotificationParser.parse(data)
                        if !change.isEmpty { continuation.yield(change) }
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in
                reader.cancel()
                task.cancel(with: .goingAway, reason: nil)
                session.finishTasksAndInvalidate()
            }
        }
    }
}

/// Parses Plex notification JSON (`NotificationContainer`) into library changes.
public enum PlexNotificationParser {
    /// Timeline states worth a resync: 5 = processing finished, 9 = deleted. (0–4/6 are intermediate.)
    static let finalStates: Set<Int> = [5, 9]
    /// Metadata types: 1 movie, 2 show, 3 season, 4 episode.
    static let videoTypes: Set<Int> = [1, 2, 3, 4]

    public static func parse(_ data: Data) -> ServerChange {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = root["NotificationContainer"] as? [String: Any] else { return ServerChange() }
        func int(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue ?? (v as? String).flatMap { Int($0) } }
        func string(_ v: Any?) -> String? { (v as? String) ?? (v as? NSNumber)?.stringValue }
        var change = ServerChange()
        switch container["type"] as? String {
        case "timeline":
            for e in container["TimelineEntry"] as? [[String: Any]] ?? [] {
                guard let state = int(e["state"]), finalStates.contains(state), let type = int(e["type"]), videoTypes.contains(type) else { continue }
                if let id = string(e["itemID"]) { change.itemIDs.insert(id) }
                if let section = string(e["sectionID"]), section != "-1" { change.libraryIDs.insert(section) }
            }
        case "playing":
            // Another client paused / stopped: its progress is now on the server.
            for e in container["PlaySessionStateNotification"] as? [[String: Any]] ?? [] {
                guard let state = e["state"] as? String, state == "stopped" || state == "paused", let id = string(e["ratingKey"]) else { continue }
                change.itemIDs.insert(id)
            }
        case "activity":
            for e in container["ActivityNotification"] as? [[String: Any]] ?? [] {
                guard e["event"] as? String == "ended", let activity = e["Activity"] as? [String: Any],
                      let type = activity["type"] as? String, type.hasPrefix("library.") else { continue }
                let context = activity["Context"] as? [String: Any]
                if let section = string(context?["librarySectionID"]) { change.libraryIDs.insert(section) }
            }
        default: break
        }
        return change
    }
}
