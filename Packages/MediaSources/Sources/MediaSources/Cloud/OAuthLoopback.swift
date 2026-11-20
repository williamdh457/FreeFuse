import Foundation
@preconcurrency import Network

/// Installed-app OAuth redirect receiver. Listens only on IPv4 loopback; never exposes a LAN port.
/// The listener lasts for a single, state-checked callback and is cancelled on timeout/cancellation.
public actor OAuthLoopback {
    private let listener: NWListener
    private let path: String
    private var expectedState: String?
    private var readyContinuation: CheckedContinuation<String, Error>?
    private var callbackContinuation: CheckedContinuation<URL, Error>?
    private var result: Result<URL, Error>?
    private var redirect: String?
    private var timeoutTask: Task<Void, Never>?
    private var connections: [UUID: NWConnection] = [:]
    private let queue = DispatchQueue(label: "FreeFuse.OAuthLoopback")

    private init(listener: NWListener, path: String) { self.listener = listener; self.path = path }

    public static func listen(port: UInt16 = 0, path: String = "/callback") async throws -> OAuthLoopback {
        guard path.hasPrefix("/"), !path.contains("?"), !path.contains("#"), !path.contains("\r"), !path.contains("\n") else {
            throw MediaSourceError.invalidConfiguration("OAuth callback path")
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(IPv4Address("127.0.0.1")!), port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: parameters)
        let server = OAuthLoopback(listener: listener, path: path)
        _ = try await server.start()
        return server
    }

    public var redirectURI: String { redirect! } // returned only after listen() reaches .ready

    public func expect(state: String) { expectedState = state }

    private func start() async throws -> String {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                readyContinuation = continuation
                listener.stateUpdateHandler = { [weak self] state in Task { await self?.stateChanged(state) } }
                listener.newConnectionHandler = { [weak self] connection in Task { await self?.accept(connection) } }
                listener.start(queue: queue)
                timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(10)); await self?.fail(URLError(.timedOut)) } catch {}
                }
            }
        } onCancel: { Task { await self.cancel() } }
    }

    private func stateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener.port, let continuation = readyContinuation else { return }
            redirect = "http://127.0.0.1:\(port.rawValue)\(path)"
            readyContinuation = nil
            timeoutTask?.cancel(); timeoutTask = nil
            continuation.resume(returning: redirect!)
        case .failed(let error): fail(error)
        default: break
        }
    }

    public func wait(timeout: Duration = .seconds(300)) async throws -> URL {
        try await withTaskCancellationHandler {
            if let result { return try result.get() }
            return try await withCheckedThrowingContinuation { continuation in
                callbackContinuation = continuation
                timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(for: timeout); await self?.fail(URLError(.timedOut)) } catch {}
                }
            }
        } onCancel: { Task { await self.cancel() } }
    }

    public func cancel() { fail(CancellationError()) }

    private func fail(_ error: Error) {
        guard result == nil else { return }
        result = .failure(error)
        timeoutTask?.cancel(); timeoutTask = nil; listener.cancel()
        let ready = readyContinuation; readyContinuation = nil; ready?.resume(throwing: error)
        let callback = callbackContinuation; callbackContinuation = nil; callback?.resume(throwing: error)
        for connection in connections.values { connection.cancel() }; connections.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        guard result == nil, connections.count < 8 else { connection.cancel(); return }
        let id = UUID(); connections[id] = connection
        connection.start(queue: queue)
        receive(connection, id: id, accumulated: Data())
    }

    private func receive(_ connection: NWConnection, id: UUID, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192 - accumulated.count) { [weak self] data, _, done, error in
            Task { await self?.received(connection, id: id, accumulated: accumulated, data: data, done: done, error: error) }
        }
    }

    private func received(_ connection: NWConnection, id: UUID, accumulated: Data, data: Data?, done: Bool, error: NWError?) {
        guard result == nil else { connection.cancel(); connections[id] = nil; return }
        var bytes = accumulated; if let data { bytes.append(data) }
        guard bytes.count <= 8192, error == nil else { connection.cancel(); connections[id] = nil; return }
        guard let text = String(data: bytes, encoding: .utf8), text.contains("\r\n\r\n") else {
            if done || bytes.count >= 8192 { connection.cancel(); connections[id] = nil }
            else { receive(connection, id: id, accumulated: bytes) }
            return
        }
        let line = text.components(separatedBy: "\r\n")[0].split(separator: " ")
        guard line.count == 3, line[0] == "GET", line[1].hasPrefix(path + "?"), let redirect,
              let base = URLComponents(string: redirect),
              let target = URLComponents(string: String(line[1])), target.path == path,
              target.scheme == nil, target.host == nil,
              let expectedState, target.queryItems?.filter({ $0.name == "state" }).count == 1,
              target.queryItems?.first(where: { $0.name == "state" })?.value == expectedState else {
            respond(connection, id: id, status: "400 Bad Request", body: "Invalid OAuth callback.")
            return
        }
        var callback = base; callback.percentEncodedQuery = target.percentEncodedQuery
        guard let url = callback.url else { connection.cancel(); connections[id] = nil; return }
        result = .success(url)
        timeoutTask?.cancel(); timeoutTask = nil; listener.cancel()
        respond(connection, id: id, status: "200 OK", body: "Authorization received. Return to FreeFuse.")
        for (otherID, other) in connections where otherID != id { other.cancel() }
        let continuation = callbackContinuation; callbackContinuation = nil
        continuation?.resume(returning: url)
    }

    private func respond(_ connection: NWConnection, id: UUID, status: String, body: String) {
        let data = Data("HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n\(body)".utf8)
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            connection.cancel(); Task { await self?.removeConnection(id) }
        })
    }

    private func removeConnection(_ id: UUID) { connections[id] = nil }

    deinit { listener.cancel(); timeoutTask?.cancel(); connections.values.forEach { $0.cancel() } }
}
