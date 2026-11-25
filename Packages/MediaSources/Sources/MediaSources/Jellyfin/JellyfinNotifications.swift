import Foundation

// Keep one connection per backend listener. The backend handles backoff and reconnect.
extension JellyfinSource: ServerChangeNotifying {
    public func changeNotifications() async throws -> AsyncThrowingStream<ServerChange, Error> {
        try await authenticate()
        try ensureActiveHTTPConnection()
        guard let token = accessToken else { throw MediaSourceError.authenticationFailed }
        let endpoint = serverURL.appendingSourcePath(kind == .emby ? "/embywebsocket" : "/socket")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              components.user == nil, components.password == nil else {
            throw MediaSourceError.invalidConfiguration("Invalid media server WebSocket URL")
        }
        components.scheme = scheme == "https" ? "wss" : "ws"
        components.queryItems = [
            URLQueryItem(name: kind == .emby ? "api_key" : "ApiKey", value: token),
            URLQueryItem(name: "deviceId", value: deviceID)
        ]
        components.fragment = nil
        guard let url = components.url else { throw MediaSourceError.invalidConfiguration("Invalid media server WebSocket URL") }
        var request = URLRequest(url: url, timeoutInterval: 30)
        for (key, value) in authHeaders() { request.setValue(value, forHTTPHeaderField: key) }

        // The upgrade URL contains the protocol's session token. Never follow redirects.
        guard proxyRoute == nil || ProxyConfiguration.allowsTarget(url) else {
            throw MediaSourceError.invalidConfiguration("此 WebSocket 地址不支持代理")
        }
        let config = proxyRoute?.sessionConfiguration() ?? .ephemeral
        let session = URLSession(configuration: config, delegate: NotificationRedirectPolicy(), delegateQueue: nil)
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 4 << 20
        let expectedUser = userID

        let connection = JellyfinNotificationConnection(session: session, socket: socket, user: expectedUser)
        socket.resume()
        return AsyncThrowingStream(unfolding: { try await connection.nextChange() })
    }
}

private final class JellyfinNotificationConnection: Sendable {
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private let user: String?

    init(session: URLSession, socket: URLSessionWebSocketTask, user: String?) {
        self.session = session
        self.socket = socket
        self.user = user
    }

    deinit {
        socket.cancel(with: .goingAway, reason: nil)
        session.finishTasksAndInvalidate()
    }

    func nextChange() async throws -> ServerChange? {
        try await withTaskCancellationHandler {
            do {
                while !Task.isCancelled {
                    let data: Data
                    switch try await socket.receive() {
                    case .data(let bytes): data = bytes
                    case .string(let string): data = Data(string.utf8)
                    @unknown default: continue
                    }
                    guard let event = try? JSONDecoder().decode(JellyfinNotification.self, from: data) else { continue }
                    if event.MessageType == "ForceKeepAlive" {
                        try await socket.send(.string(#"{"MessageType":"KeepAlive"}"#))
                        continue
                    }
                    let change = event.change(for: user)
                    if !change.isEmpty { return change }
                }
                return nil
            } catch {
                // Foundation errors can embed the full authenticated WebSocket URL.
                if Task.isCancelled { return nil }
                throw URLError(.networkConnectionLost)
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }
}

final class NotificationRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct JellyfinNotification: Decodable {
    struct Details: Decodable {
        struct UserData: Decodable { var ItemId: String? }
        var ItemsAdded: [String]?
        var ItemsUpdated: [String]?
        var ItemsRemoved: [String]?
        var FoldersAddedTo: [String]?
        var FoldersRemovedFrom: [String]?
        var UserId: String?
        var UserDataList: [UserData]?
    }

    var MessageType: String
    var data: Details?

    enum CodingKeys: String, CodingKey { case MessageType, data = "Data" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        MessageType = try container.decode(String.self, forKey: .MessageType)
        data = try? container.decode(Details.self, forKey: .data)
    }

    func change(for user: String?) -> ServerChange {
        guard let data else { return ServerChange() }
        switch MessageType {
        case "LibraryChanged":
            // Parent folders can be seasons or arbitrary directories. Resolve them as item IDs
            // so an unknown parent triggers the backend's library discovery fallback.
            var ids = Set(data.ItemsAdded ?? [])
            ids.formUnion(data.ItemsUpdated ?? [])
            ids.formUnion(data.ItemsRemoved ?? [])
            ids.formUnion(data.FoldersAddedTo ?? [])
            ids.formUnion(data.FoldersRemovedFrom ?? [])
            ids.remove("")
            return ServerChange(itemIDs: ids)
        case "UserDataChanged":
            if let owner = data.UserId, let user, owner.caseInsensitiveCompare(user) != .orderedSame {
                return ServerChange()
            }
            return ServerChange(itemIDs: Set((data.UserDataList ?? []).compactMap(\.ItemId).filter { !$0.isEmpty }))
        default:
            return ServerChange()
        }
    }
}
