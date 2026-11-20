import Darwin
import Foundation
import Network
import Synchronization

/// Something found on the local network.
public struct DiscoveredService: Sendable, Hashable, Identifiable {
    public var kind: SourceKind
    public var name: String
    /// Bonjour type ("_smb._tcp") or "jellyfin-udp".
    public var serviceType: String
    public var domain: String?
    /// Filled for Jellyfin replies, or after `Discovery.resolve(_:)` for Bonjour results.
    public var host: String?
    public var port: Int?
    /// Server URL when known (Jellyfin reply / resolved WebDAV).
    public var url: URL?
    /// Server id (Jellyfin).
    public var serverID: String?
    /// The Network.framework endpoint for Bonjour results (to resolve or connect).
    public var endpoint: NWEndpoint?

    public var id: String { "\(serviceType)|\(name)|\(domain ?? "")|\(serverID ?? "")" }

    public static func == (a: Self, b: Self) -> Bool { a.id == b.id && a.host == b.host && a.port == b.port }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

public enum Discovery {
    public static let bonjourTypes: [(String, SourceKind)] = [("_smb._tcp", .smb), ("_webdav._tcp", .webdav), ("_webdavs._tcp", .webdav)]

    // MARK: Bonjour

    /// Continuous Bonjour browse for SMB and WebDAV shares. Each element is the full current list.
    /// Cancel the consuming task to stop browsing.
    public static func bonjour(types: [(String, SourceKind)] = bonjourTypes) -> AsyncStream<[DiscoveredService]> {
        AsyncStream { continuation in
            let queue = DispatchQueue(label: "freefuse.discovery.bonjour")
            let found = Locked([String: [DiscoveredService]]())
            var browsers: [NWBrowser] = []
            for (type, kind) in types {
                let params = NWParameters()
                params.includePeerToPeer = true
                let b = NWBrowser(for: .bonjour(type: type, domain: nil), using: params)
                b.browseResultsChangedHandler = { results, _ in
                    let list: [DiscoveredService] = results.compactMap { r in
                        guard case let .service(name, t, domain, _) = r.endpoint else { return nil }
                        return DiscoveredService(kind: kind, name: name, serviceType: t, domain: domain, endpoint: r.endpoint)
                    }
                    let all = found.update { f -> [DiscoveredService] in
                        f[type] = list
                        return f.values.flatMap { $0 }.sorted { $0.name < $1.name }
                    }
                    continuation.yield(all)
                }
                b.stateUpdateHandler = { state in
                    if case .failed = state { b.cancel() }
                }
                b.start(queue: queue)
                browsers.append(b)
            }
            let toCancel = browsers
            continuation.onTermination = { _ in toCancel.forEach { $0.cancel() } }
        }
    }

    /// Browse for `duration` and return what was seen.
    public static func browseOnce(types: [(String, SourceKind)] = bonjourTypes, duration: Duration = .seconds(3)) async -> [DiscoveredService] {
        let holder = Locked<[DiscoveredService]>([])
        let task = Task { for await list in bonjour(types: types) { holder.set(list) } }
        try? await Task.sleep(for: duration)
        task.cancel()
        return holder.get()
    }

    /// Resolve a Bonjour service to host + port by opening (and immediately closing) a TCP connection.
    public static func resolve(_ service: DiscoveredService, timeout: Duration = .seconds(5)) async throws -> DiscoveredService {
        guard let endpoint = service.endpoint else { return service }
        let conn = NWConnection(to: endpoint, using: .tcp)
        let once = Locked(false)
        let result: (String, Int)? = await withCheckedContinuation { cont in
            @Sendable func finish(_ v: (String, Int)?) {
                let first = once.update { done -> Bool in defer { done = true }; return !done }
                if first { conn.cancel(); cont.resume(returning: v) }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if case let .hostPort(host, port)? = conn.currentPath?.remoteEndpoint {
                        var h: String
                        switch host {
                        case .name(let n, _): h = n
                        case .ipv4(let a): h = "\(a)"
                        case .ipv6(let a): h = "[\(a)]"
                        @unknown default: h = "\(host)"
                        }
                        if let pct = h.firstIndex(of: "%") { h = String(h[..<pct]) + (h.hasPrefix("[") ? "]" : "") }
                        finish((h, Int(port.rawValue)))
                    } else { finish(nil) }
                case .failed, .cancelled: finish(nil)
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + Double(timeout.components.seconds)) { finish(nil) }
        }
        guard let (host, port) = result else { throw MediaSourceError.notFound("could not resolve \(service.name)") }
        var s = service
        s.host = host
        s.port = port
        if s.kind == .webdav {
            let scheme = service.serviceType.hasPrefix("_webdavs") ? "https" : "http"
            s.url = URL(string: "\(scheme)://\(host):\(port)/")
        }
        return s
    }

    // MARK: Jellyfin UDP

    /// Broadcast "Who is JellyfinServer?" to UDP 7359 and collect replies.
    /// Pass `address` to probe one host directly (also works across subnets / into Docker).
    public static func jellyfin(address: String = "255.255.255.255", port: UInt16 = 7359,
                                timeout: TimeInterval = 2) async -> [DiscoveredService] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: jellyfinSync(address: address, port: port, timeout: timeout))
            }
        }
    }

    static func jellyfinSync(address: String, port: UInt16, timeout: TimeInterval) -> [DiscoveredService] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { return [] }
        let msg = Array("Who is JellyfinServer?".utf8)
        let sent = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, msg, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent == msg.count else { return [] }

        var out: [String: DiscoveredService] = [:]
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { continue }
            if let s = parseJellyfinReply(Data(buf[0..<n])) { out[s.serverID ?? s.name] = s }
        }
        return out.values.sorted { $0.name < $1.name }
    }

    public static func parseJellyfinReply(_ data: Data) -> DiscoveredService? {
        guard let r = try? JSONDecoder().decode(JellyfinDTO.DiscoveryReply.self, from: data) else { return nil }
        let url = URL(string: r.Address)
        return DiscoveredService(kind: .jellyfin, name: r.Name, serviceType: "jellyfin-udp", host: url?.host(),
                                 port: url?.port, url: url, serverID: r.Id)
    }

    // MARK: UPnP / DLNA (SSDP)

    /// M-SEARCH for MediaServer devices on 239.255.255.250:1900 (IPv4 only), then read each description.
    /// Pass `address` for a unicast probe of one host.
    public static func upnp(address: String = "239.255.255.250", timeout: TimeInterval = 2) async -> [DiscoveredService] {
        let locations = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { cont.resume(returning: ssdpSearch(address: address, timeout: timeout)) }
        }
        return await withTaskGroup(of: DiscoveredService?.self) { group in
            for location in locations {
                group.addTask {
                    let source = UPnPSource(descriptionURL: location)
                    guard let info = try? await source.deviceInfo() else { return nil }
                    return DiscoveredService(kind: .upnp, name: info.name, serviceType: "ssdp", host: location.host(), port: location.port,
                                             url: location, serverID: info.manufacturer)
                }
            }
            var out: [DiscoveredService] = []
            for await s in group { if let s { out.append(s) } }
            return out.sorted { $0.name < $1.name }
        }
    }

    static func ssdpSearch(address: String, timeout: TimeInterval) -> [URL] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1900).bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { return [] }
        let mx = max(1, min(5, Int(timeout)))
        let targets = ["urn:schemas-upnp-org:device:MediaServer:1", "urn:schemas-upnp-org:service:ContentDirectory:1"]
        for st in targets {
            let msg = Array("M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: \(mx)\r\nST: \(st)\r\nUSER-AGENT: macOS/1 UPnP/1.1 FreeFuse/1\r\n\r\n".utf8)
            _ = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, msg, msg.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        var out: [URL] = []
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0, let url = parseSSDPLocation(String(decoding: buf[0..<n], as: UTF8.self)), !out.contains(url) else { continue }
            out.append(url)
        }
        return out
    }

    /// LOCATION header of an SSDP response (only http URLs).
    public static func parseSSDPLocation(_ response: String) -> URL? {
        for line in response.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":"), line[..<colon].trimmingCharacters(in: .whitespaces).lowercased() == "location" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let u = URL(string: value), u.scheme == "http" || u.scheme == "https" { return u }
        }
        return nil
    }
}
