import Darwin
import Foundation
import Network

/// Minimal HTTP/1.1 file server for transmuxed HLS (Infuse: FCHLSService on CocoaHTTPServer).
/// Serves only files directly inside `directory`, under an unguessable path token, GET/HEAD with Range.
/// Listens on IPv4 only (AirPlay receivers fetch from the Mac's LAN address); IPv6 is never enabled.
public final class LocalHLSServer: @unchecked Sendable {
    public let directory: URL
    public let token = UUID().uuidString.lowercased()
    private let listener: NWListener
    private let queue = DispatchQueue(label: "FreeFuse.LocalHLSServer")
    private let ready = DispatchSemaphore(value: 0)
    private var startError: Error?
    private let connectionLock = NSLock()
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var stopped = false
    /// Called for each request (relative file name) — the transmuxer uses it as a liveness hint.
    public var onRequest: (@Sendable (String) -> Void)?

    public init(directory: URL, loopbackOnly: Bool = false) throws {
        self.directory = directory
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        if loopbackOnly { params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        params.allowLocalEndpointReuse = true
        listener = try NWListener(using: params, on: .any)
    }

    public var port: UInt16? { listener.port?.rawValue }

    public func start(timeout: TimeInterval = 5) throws {
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready: self?.ready.signal()
            case .failed(let e): self?.startError = e; self?.ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] c in self?.accept(c) }
        listener.start(queue: queue)
        if ready.wait(timeout: .now() + timeout) == .timedOut { throw URLError(.timedOut) }
        if let startError { throw startError }
    }

    public func stop() {
        connectionLock.lock(); stopped = true; let current = Array(connections.values); connections.removeAll(); connectionLock.unlock()
        listener.cancel(); current.forEach { $0.cancel() }
    }
    deinit { stop() }

    private func finish(_ connection: NWConnection) {
        connectionLock.lock(); connections[ObjectIdentifier(connection)] = nil; connectionLock.unlock()
        connection.cancel()
    }

    /// URL for `file` using `host` (LAN IPv4 for AirPlay, 127.0.0.1 for local playback).
    public func url(for file: String, host: String) -> URL? {
        guard let port else { return nil }
        return URL(string: "http://\(host):\(port)/\(token)/\(file)")
    }

    /// First non-loopback IPv4 address of an active interface (en0 / en1 preferred).
    public static func lanIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var candidates: [(String, String)] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(p.pointee.ifa_flags)
            guard let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            candidates.append((String(cString: p.pointee.ifa_name), String(cString: host)))
        }
        return (candidates.first { $0.0 == "en0" } ?? candidates.first { $0.0.hasPrefix("en") } ?? candidates.first)?.1
    }

    // MARK: Connections

    private func accept(_ c: NWConnection) {
        connectionLock.lock()
        let allowed = !stopped && connections.count < 32
        if allowed { connections[ObjectIdentifier(c)] = c }
        connectionLock.unlock()
        guard allowed else { c.cancel(); return }
        c.start(queue: queue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self else { c.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
                self.respond(c, head: head) { keepAlive in
                    if keepAlive { self.receive(c, buffer: Data(buf[end.upperBound...])) } else { self.finish(c) }
                }
            } else if complete || error != nil || buf.count > 64 * 1024 {
                self.finish(c)
            } else {
                self.receive(c, buffer: buf)
            }
        }
    }

    private func respond(_ c: NWConnection, head: String, done: @escaping (Bool) -> Void) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        var headers: [String: String] = [:]
        for l in lines.dropFirst() { if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
        let keepAlive = headers["connection"]?.lowercased() != "close"
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else { return send(c, status: 405, done: done, keepAlive: false) }
        let target = parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let comps = target.split(separator: "/")
        guard comps.count == 2, comps[0] == token, let name = String(comps[1]).removingPercentEncoding,
              !name.contains("/"), !name.hasPrefix("."), name.hasSuffix(".m3u8") || name.hasSuffix(".m4s") || name.hasSuffix(".mp4") else {
            return send(c, status: 404, done: done, keepAlive: keepAlive)
        }
        onRequest?(name)
        let file = directory.appendingPathComponent(name)
        guard let handle = try? FileHandle(forReadingFrom: file), let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value else {
            return send(c, status: 404, done: done, keepAlive: keepAlive)
        }
        var start: Int64 = 0, end = size - 1, status = 200
        if let range = headers["range"] {
            let parts = range.hasPrefix("bytes=") ? range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false) : []
            var valid = parts.count == 2
            if valid, parts[0].isEmpty, let suffix = Int64(parts[1]), suffix > 0 { start = max(0, size - suffix) }
            else if valid, let first = Int64(parts[0]), first >= 0 {
                start = first
                if !parts[1].isEmpty { if let last = Int64(parts[1]), last >= first { end = min(last, size - 1) } else { valid = false } }
            } else { valid = false }
            guard valid, start <= end, start < size else {
                try? handle.close()
                return send(c, status: 416, extra: ["Content-Range": "bytes */\(size)"], done: done, keepAlive: keepAlive)
            }
            status = 206
        }
        let type = name.hasSuffix(".m3u8") ? "application/vnd.apple.mpegurl" : "video/mp4"
        let length = max(0, end - start + 1)
        var extra = ["Content-Type": type, "Accept-Ranges": "bytes", "Cache-Control": name.hasSuffix(".m3u8") ? "no-cache" : "max-age=3600", "Content-Length": "\(length)"]
        if status == 206 { extra["Content-Range"] = "bytes \(start)-\(end)/\(size)" }
        if parts[0] == "HEAD" { try? handle.close(); return send(c, status: status, extra: extra, done: done, keepAlive: keepAlive) }
        do { try handle.seek(toOffset: UInt64(start)) }
        catch { try? handle.close(); return send(c, status: 500, done: done, keepAlive: false) }
        // Headers and file chunks are sent in sequence; memory stays bounded for very large segments.
        c.send(content: responseHeader(status: status, headers: extra, keepAlive: keepAlive), completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { try? handle.close(); done(false); return }
            self.sendFile(c, handle: handle, remaining: length, keepAlive: keepAlive, done: done)
        })
    }

    private func sendFile(_ connection: NWConnection, handle: FileHandle, remaining: Int64, keepAlive: Bool, done: @escaping (Bool) -> Void) {
        guard remaining > 0 else { try? handle.close(); done(keepAlive); return }
        guard let data = try? handle.read(upToCount: Int(min(remaining, 256 << 10))), !data.isEmpty else {
            try? handle.close(); done(false); return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else { try? handle.close(); done(false); return }
            self.sendFile(connection, handle: handle, remaining: remaining - Int64(data.count), keepAlive: keepAlive, done: done)
        })
    }

    private func responseHeader(status: Int, headers: [String: String], keepAlive: Bool) -> Data {
        let reason = [200: "OK", 206: "Partial Content", 404: "Not Found", 405: "Method Not Allowed", 416: "Range Not Satisfiable", 500: "Internal Server Error"][status] ?? "OK"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        for (key, value) in headers { head += "\(key): \(value)\r\n" }
        head += "Connection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        return Data(head.utf8)
    }

    private func send(_ c: NWConnection, status: Int, extra: [String: String] = [:], body: Data = Data(), done: @escaping (Bool) -> Void, keepAlive: Bool) {
        var headers = extra
        if headers["Content-Length"] == nil { headers["Content-Length"] = "\(body.count)" }
        var output = responseHeader(status: status, headers: headers, keepAlive: keepAlive); output.append(body)
        c.send(content: output, completion: .contentProcessed { error in done(error == nil && keepAlive) })
    }
}
