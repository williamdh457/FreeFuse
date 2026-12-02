import CFFmpeg
import Foundation
import Network
import XCTest
@testable import FuseCore

private final class RecoveryFixture: URLProtocol {
    private static let lock = NSLock()
    private static var counts: [String: Int] = [:]
    private static var requests: [String: URLRequest] = [:]
    static func last(_ url: URL) -> URLRequest? { lock.lock(); defer { lock.unlock() }; return requests[url.absoluteString] }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "recovery.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!, path = url.path
        let range = request.value(forHTTPHeaderField: "Range")
        Self.lock.lock()
        let key = url.absoluteString + (range ?? "whole")
        Self.counts[key, default: 0] += 1
        let attempt = Self.counts[key]!
        Self.requests[url.absoluteString] = request
        Self.lock.unlock()
        if path.hasPrefix("/retry-start"), attempt == 1 {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return
        }
        var status = 206
        var headers: [String: String]
        var data: Data
        if let range {
            let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
            let start = bounds[0], end = min(bounds[1], 7)
            headers = ["Content-Range": "bytes \(start)-\(end)/8", "Content-Length": "\(end - start + 1)", "ETag": "\"one\""]
            data = Data(Array("abcdefgh".utf8)[start...end])
            if path.hasPrefix("/etag"), start > 0 { headers["ETag"] = "\"two\"" }
            if path.hasPrefix("/weak") { headers["ETag"] = "W/\"one\"" }
            if path.hasPrefix("/expired"), start > 0 { status = 403; headers = [:]; data = Data() }
            if path.hasPrefix("/412"), start > 0 { status = 412; headers = [:]; data = Data() }
            if path.hasPrefix("/cancel"), start > 0 { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)); return }
            if path.hasPrefix("/partial"), start > 0, attempt <= 2 { data = data.prefix(1) }
        } else {
            status = 200; data = Data("#EXTM3U\nsegment.ts\n".utf8)
            headers = path.hasPrefix("/chunked") ? [:] : ["Content-Length": "\(data.count)"]
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class HTTPRecoveryTests: XCTestCase {
    private func fixture(_ path: String) -> (URL, URLSessionConfiguration) {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [RecoveryFixture.self]
        return (URL(string: "https://recovery.invalid/\(path)/\(UUID())")!, config)
    }
    private func source(_ path: String) throws -> HTTPSource {
        let (url, config) = fixture(path)
        return try HTTPSource(url: url, configuration: config, recoveryPolicy: .init(initialBackoff: 0))
    }
    func testStartupReconnectAndPartialBodyRetryAreBounded() throws {
        let start = try source("retry-start")
        XCTAssertEqual(start.size, 8); XCTAssertEqual(start.reconnects, 1)
        let partial = try source("partial")
        XCTAssertEqual(try partial.read(at: 1, count: 4), Data("bcde".utf8))
        XCTAssertEqual(partial.reconnects, 2)
    }
    func testSameSizeResourceMutationAndPreconditionFailureDoNotRetry() throws {
        for path in ["etag", "412"] {
            let value = try source(path)
            XCTAssertThrowsError(try value.read(at: 1, count: 2)) { XCTAssertEqual($0 as? HTTPSourceError, .resourceChanged) }
            XCTAssertEqual(value.reconnects, 0)
        }
    }
    func testExpiredTemporaryLinkIsRefreshedBoundedAndKeepsSizePin() throws {
        let (url, config) = fixture("expired")
        let fresh = URL(string: "https://recovery.invalid/fresh/\(UUID())")!
        let value = try HTTPSource(url: url, configuration: config, recoveryPolicy: .init(initialBackoff: 0),
                                   refresher: { (fresh, ["X-Fresh": "1"], nil) })
        XCTAssertEqual(try value.read(at: 2, count: 3), Data("cde".utf8))
        XCTAssertEqual(value.refreshes, 1); XCTAssertEqual(value.url, fresh)
        XCTAssertEqual(RecoveryFixture.last(fresh)?.value(forHTTPHeaderField: "X-Fresh"), "1")
        // A refresher that keeps returning a rejected link gives up after two refreshes.
        let (stuck, stuckConfig) = fixture("expired")
        let looping = try HTTPSource(url: stuck, configuration: stuckConfig, recoveryPolicy: .init(initialBackoff: 0),
                                     refresher: { (stuck, [:], nil) })
        XCTAssertThrowsError(try looping.read(at: 1, count: 1)) { XCTAssertEqual($0 as? HTTPSourceError, .status(403)) }
        XCTAssertEqual(looping.refreshes, 2)
        // Due-soon links are refreshed before the request goes out.
        let (soon, soonConfig) = fixture("weak")
        let early = try HTTPSource(url: soon, configuration: soonConfig, refresher: { (fresh, [:], Date().addingTimeInterval(3600)) },
                                   expires: Date().addingTimeInterval(5))
        XCTAssertEqual(early.refreshes, 1)
    }
    func testWeakETagNotSentAsIfRangeAndCustomUserAgentPreserved() throws {
        let (url, config) = fixture("weak")
        let value = try HTTPSource(url: url, headers: ["User-Agent": "FixtureAgent"], configuration: config)
        XCTAssertEqual(try value.read(at: 1, count: 2), Data("bc".utf8))
        let last = try XCTUnwrap(RecoveryFixture.last(url))
        XCTAssertNil(last.value(forHTTPHeaderField: "If-Range"))
        XCTAssertNil(last.value(forHTTPHeaderField: "If-Match"))
        XCTAssertEqual(last.value(forHTTPHeaderField: "User-Agent"), "FixtureAgent")
    }
    func testCancellationInterruptsReconnectBackoff() throws {
        let (url, config) = fixture("cancel")
        let value = try HTTPSource(url: url, configuration: config, recoveryPolicy: .init(initialBackoff: 2))
        let finished = expectation(description: "read cancelled")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            do { _ = try value.read(at: 1, count: 2); XCTFail("expected cancellation") }
            catch { XCTAssertEqual(error as? HTTPSourceError, .cancelled) }
        }
        let until = Date().addingTimeInterval(1)
        while value.reconnects == 0, Date() < until { Thread.sleep(forTimeInterval: 0.01) }
        let before = Date(); value.cancel()
        wait(for: [finished], timeout: 0.5)
        XCTAssertLessThan(Date().timeIntervalSince(before), 0.5)
    }
    func testConcurrentReadsCoalesceLinkRefreshSingleFlight() throws {
        final class ConcurrentRefreshStub: URLProtocol {
            static let lock = NSLock()
            static var freshURL: URL!
            override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "singleflight.invalid" }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let range = request.value(forHTTPHeaderField: "Range")!
                let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                let start = bounds[0], end = min(bounds[1], 7)
                if url.path.hasPrefix("/expired"), start > 0 {
                    // Slight delay so all 4 concurrent workers observe 403 before refresh completes.
                    Thread.sleep(forTimeInterval: 0.03)
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let data = Data(Array("abcdefgh".utf8)[start...end])
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/8",
                    "Content-Length": "\(data.count)",
                    "ETag": url.path.hasPrefix("/fresh") ? "\"two\"" : "\"one\"",
                ])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ConcurrentRefreshStub.self]
        let oldURL = URL(string: "https://singleflight.invalid/expired/\(UUID())")!
        let freshURL = URL(string: "https://singleflight.invalid/fresh/\(UUID())")!
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func inc() { lock.lock(); count += 1; lock.unlock() }
            func get() -> Int { lock.lock(); defer { lock.unlock() }; return count }
        }
        let refreshCalls = Counter()
        let source = try HTTPSource(
            url: oldURL,
            configuration: cfg,
            recoveryPolicy: .init(initialBackoff: 0),
            refresher: {
                Thread.sleep(forTimeInterval: 0.05)
                refreshCalls.inc()
                return (freshURL, ["X-Refreshed": "1"], nil)
            }
        )

        let group = DispatchGroup()
        let resultsLock = NSLock()
        var results: [Int: Data] = [:]
        var errors: [Error] = []
        for offset in [1, 2, 3, 4] {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                do {
                    let d = try source.read(at: Int64(offset), count: 2)
                    resultsLock.withLock { results[offset] = d }
                } catch {
                    resultsLock.withLock { errors.append(error) }
                }
            }
        }
        group.wait()
        XCTAssertTrue(errors.isEmpty, "Unexpected concurrent errors: \(errors)")
        XCTAssertEqual(refreshCalls.get(), 1)
        XCTAssertEqual(source.refreshes, 1)
        XCTAssertEqual(results[1], Data("bc".utf8))
        XCTAssertEqual(results[2], Data("cd".utf8))
        XCTAssertEqual(results[3], Data("de".utf8))
        XCTAssertEqual(results[4], Data("ef".utf8))
    }
    func testWholeResourcesEnforceDeclaredAndChunkedBoundsAndCancellation() throws {
        for path in ["whole", "chunked"] {
            let (url, config) = fixture(path)
            XCTAssertEqual(try HTTPResourceReader.read(url: url, limit: 100, configuration: config), Data("#EXTM3U\nsegment.ts\n".utf8))
            XCTAssertThrowsError(try HTTPResourceReader.read(url: url, limit: 4, configuration: config)) { XCTAssertEqual($0 as? HTTPSourceError, .invalidRange) }
        }
        let (url, config) = fixture("whole")
        let token = CancellationToken(); token.cancel()
        XCTAssertThrowsError(try HTTPResourceReader.read(url: url, cancellationToken: token, limit: 100, configuration: config)) { XCTAssertEqual($0 as? HTTPSourceError, .cancelled) }
    }

    func testCrossPortRedirectDoesNotLeakSetCookieInHTTPSourceAndResourceReader() throws {
        final class MiniCookieLoopback: @unchecked Sendable {
            let listener: NWListener
            let queue = DispatchQueue(label: "fusecore.test.cookie")
            let lock = NSLock()
            var requests: [(path: String, headers: [String: String])] = []
            var port: UInt16 = 0
            let handler: @Sendable (String, [String: String]) -> (Int, [String: String], Data)

            init(handler: @escaping @Sendable (String, [String: String]) -> (Int, [String: String], Data)) throws {
                self.handler = handler
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let l = try NWListener(using: params, on: .any)
                self.listener = l
                let ready = DispatchSemaphore(value: 0)
                let portLock = NSLock()
                var boundPort: UInt16 = 0
                l.stateUpdateHandler = { st in
                    if case .ready = st {
                        portLock.withLock { boundPort = l.port?.rawValue ?? 0 }
                        ready.signal()
                    } else if case .failed = st {
                        ready.signal()
                    }
                }
                l.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
                l.start(queue: queue)
                _ = ready.wait(timeout: .now() + 5)
                self.port = portLock.withLock { boundPort }
                if self.port == 0 { l.cancel(); throw HTTPSourceError.cancelled }
            }
            deinit { listener.cancel() }

            private func serve(_ conn: NWConnection) {
                conn.start(queue: queue)
                readLoop(conn, buf: Data())
            }
            private func readLoop(_ conn: NWConnection, buf: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
                    guard let self else { conn.cancel(); return }
                    var b = buf; if let data { b.append(data) }
                    if let sep = b.range(of: Data("\r\n\r\n".utf8)) {
                        let text = String(decoding: b[..<sep.lowerBound], as: UTF8.self)
                        let lines = text.components(separatedBy: "\r\n")
                        let reqLine = lines.first?.split(separator: " ") ?? []
                        let path = reqLine.count > 1 ? String(reqLine[1]) : "/"
                        var headers: [String: String] = [:]
                        for line in lines.dropFirst() {
                            if let c = line.firstIndex(of: ":") {
                                headers[line[..<c].trimmingCharacters(in: .whitespaces)] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
                            }
                        }
                        self.lock.withLock { self.requests.append((path, headers)) }
                        let (status, respHeaders, body) = self.handler(path, headers)
                        var raw = "HTTP/1.1 \(status) \(status == 302 ? "Found" : (status == 206 ? "Partial Content" : "OK"))\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
                        for (k, v) in respHeaders { raw += "\(k): \(v)\r\n" }
                        raw += "\r\n"
                        var payload = Data(raw.utf8); payload.append(body)
                        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
                        return
                    }
                    if done || err != nil { conn.cancel(); return }
                    self.readLoop(conn, buf: b)
                }
            }
        }

        let payload = Data("abcdefgh".utf8)
        let p2 = try MiniCookieLoopback { path, headers in
            if path == "/whole" {
                return (200, ["Content-Type": "application/octet-stream"], payload)
            }
            if let range = headers.first(where: { $0.key.lowercased() == "range" })?.value, range.hasPrefix("bytes=") {
                let parts = range.dropFirst(6).split(separator: "-")
                let start = Int(parts.first ?? "0") ?? 0
                let end = min(parts.count > 1 ? (Int(parts[1]) ?? (payload.count - 1)) : (payload.count - 1), payload.count - 1)
                let slice = payload.subdata(in: start..<(end + 1))
                return (206, ["Content-Range": "bytes \(start)-\(end)/\(payload.count)"], slice)
            }
            return (200, [:], payload)
        }
        let p2Port = p2.port
        let p1 = try MiniCookieLoopback { path, _ in
            let targetPath = path == "/whole" ? "/whole" : "/range"
            return (302, [
                "Location": "http://127.0.0.1:\(p2Port)\(targetPath)",
                "Set-Cookie": "leaked_session=TOPSECRET123; Path=/",
            ], Data())
        }

        // 1) HTTPSource does not store Set-Cookie from P1 or send it to cross-port P2
        let src = try HTTPSource(
            url: URL(string: "http://127.0.0.1:\(p1.port)/range")!,
            headers: ["Cookie": "explicit_origin=1"],
            recoveryPolicy: .init(maximumRetries: 0),
            allowCrossOriginRedirects: true
        )
        XCTAssertEqual(try src.read(at: 0, count: 8), payload)
        let p1Req = try XCTUnwrap(p1.lock.withLock { p1.requests.first })
        XCTAssertEqual(p1Req.headers.first { $0.key.lowercased() == "cookie" }?.value, "explicit_origin=1")

        let p2RangeReqs = p2.lock.withLock { p2.requests.filter { $0.path == "/range" } }
        XCTAssertFalse(p2RangeReqs.isEmpty)
        for req in p2RangeReqs {
            XCTAssertNil(req.headers.first { $0.key.lowercased() == "cookie" }?.value, "HTTPSource leaked Cookie to cross-port P2")
        }

        // 2) HTTPResourceReader does not store Set-Cookie from P1 or send it to cross-port P2
        p2.lock.withLock { p2.requests.removeAll() }
        let whole = try HTTPResourceReader.read(
            url: URL(string: "http://127.0.0.1:\(p1.port)/whole")!,
            headers: ["Cookie": "explicit_origin=1"],
            limit: 1024,
            recoveryPolicy: .init(maximumRetries: 0),
            allowCrossOriginRedirects: true
        )
        XCTAssertEqual(whole, payload)
        let p2WholeReqs = p2.lock.withLock { p2.requests.filter { $0.path == "/whole" } }
        XCTAssertFalse(p2WholeReqs.isEmpty)
        for req in p2WholeReqs {
            XCTAssertNil(req.headers.first { $0.key.lowercased() == "cookie" }?.value, "HTTPResourceReader leaked Cookie to cross-port P2")
        }
    }

    func testSamePathSignatureRefreshRejectsEqualLengthMutationAndDifferentPathBumpsCacheEpoch() throws {
        final class RefreshMutationStub: URLProtocol {
            static let lock = NSLock()
            static var cdn2Changed = false
            override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "refresh-mutation.invalid" }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let range = request.value(forHTTPHeaderField: "Range")!
                let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                let start = bounds[0], end = min(bounds[1], 7)
                let query = url.query ?? ""
                if url.path == "/same-path" && query == "sig=old" && start > 0 {
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                if url.path == "/cdn1" && start > 0 {
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let mutated = url.path == "/cdn2" && Self.lock.withLock { Self.cdn2Changed }
                let payloadStr: String
                let etag: String
                if url.path == "/same-path" && query == "sig=new" {
                    payloadStr = "ZZZZZZZZ"
                    etag = "\"v2\""
                } else if url.path == "/cdn2" {
                    payloadStr = mutated ? "33333333" : "22222222"
                    etag = mutated ? "\"c3\"" : "\"c2\""
                } else {
                    payloadStr = "11111111"
                    etag = "\"v1\""
                }
                let data = Data(Array(payloadStr.utf8)[start...end])
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/8",
                    "Content-Length": "\(data.count)",
                    "ETag": etag,
                ])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RefreshMutationStub.self]

        // 1) Same resource path with refreshed query signature rejects equal-length ETag mutation.
        let sameOld = URL(string: "https://refresh-mutation.invalid/same-path?sig=old")!
        let sameNew = URL(string: "https://refresh-mutation.invalid/same-path?sig=new")!
        let sameSource = try HTTPSource(url: sameOld, configuration: cfg, recoveryPolicy: .init(maximumRetries: 0),
                                        refresher: { (sameNew, [:], nil) })
        XCTAssertThrowsError(try sameSource.read(at: 1, count: 2)) {
            XCTAssertEqual($0 as? HTTPSourceError, .resourceChanged)
        }

        // 2) Different CDN path increments contentEpoch AND re-pins the new validator ("c2"), catching later changes.
        RefreshMutationStub.lock.withLock { RefreshMutationStub.cdn2Changed = false }
        let cdn1 = URL(string: "https://refresh-mutation.invalid/cdn1?sig=1")!
        let cdn2 = URL(string: "https://refresh-mutation.invalid/cdn2?sig=2")!
        let cdnSource = try HTTPSource(url: cdn1, configuration: cfg, recoveryPolicy: .init(maximumRetries: 0),
                                       refresher: { (cdn2, [:], nil) })
        let initialEpoch = cdnSource.contentEpoch
        XCTAssertEqual(try cdnSource.read(at: 1, count: 2), Data("22".utf8))
        XCTAssertGreaterThan(cdnSource.contentEpoch, initialEpoch)
        RefreshMutationStub.lock.withLock { RefreshMutationStub.cdn2Changed = true }
        XCTAssertThrowsError(try cdnSource.read(at: 2, count: 2)) {
            XCTAssertEqual($0 as? HTTPSourceError, .resourceChanged)
        }

        // 3) CachingInput & OpticalImageBlocks evict cached data across contentEpoch bumps (even without validators)
        final class EpochBlockProtocol: URLProtocol {
            static let lock = NSLock()
            static var expireNonZero = false
            static let totalSize = 2048 * 256
            override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "epoch-blocks.invalid" }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let range = request.value(forHTTPHeaderField: "Range")!
                let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                let start = bounds[0], end = min(bounds[1], Self.totalSize - 1)
                let shouldExpire = Self.lock.withLock { Self.expireNonZero }
                if url.path == "/old" && shouldExpire && start > 0 {
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let fill: UInt8 = url.path == "/new" ? 0x42 : 0x41
                let data = Data(repeating: fill, count: end - start + 1)
                // Intentionally omit ETag and Last-Modified to verify unvalidated refresh epoch isolation.
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/\(Self.totalSize)",
                    "Content-Length": "\(data.count)",
                ])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let blockCfg = URLSessionConfiguration.ephemeral
        blockCfg.protocolClasses = [EpochBlockProtocol.self]
        let oldBlockURL = URL(string: "https://epoch-blocks.invalid/old")!
        let newBlockURL = URL(string: "https://epoch-blocks.invalid/new")!

        EpochBlockProtocol.lock.withLock { EpochBlockProtocol.expireNonZero = false }
        let blockHTTP = try HTTPSource(url: oldBlockURL, configuration: blockCfg, recoveryPolicy: .init(maximumRetries: 0),
                                       refresher: { (newBlockURL, [:], nil) })
        let blocks = try OpticalImageBlocks(source: blockHTTP)
        var page0 = [UInt8](repeating: 0, count: 2048)
        let copied0 = page0.withUnsafeMutableBytes { blocks.copyBlocks(lba: 0, count: 1, to: $0.baseAddress!) }
        XCTAssertEqual(copied0, 1)
        XCTAssertEqual(page0.first, 0x41)

        // Trigger unvalidated link refresh on page 1 (lba 128) -> must bump contentEpoch and purge OpticalImageBlocks page 0 cache.
        EpochBlockProtocol.lock.withLock { EpochBlockProtocol.expireNonZero = true }
        var page1 = [UInt8](repeating: 0, count: 2048)
        let copied1 = page1.withUnsafeMutableBytes { blocks.copyBlocks(lba: 128, count: 1, to: $0.baseAddress!) }
        XCTAssertEqual(copied1, 1)
        XCTAssertEqual(page1.first, 0x42)
        var refreshedPage0 = [UInt8](repeating: 0, count: 2048)
        let recopied0 = refreshedPage0.withUnsafeMutableBytes { blocks.copyBlocks(lba: 0, count: 1, to: $0.baseAddress!) }
        XCTAssertEqual(recopied0, 1)
        XCTAssertEqual(refreshedPage0.first, 0x42)

        // CachingInput must also discard cached chunk 0 after unvalidated refresh epoch bump.
        EpochBlockProtocol.lock.withLock { EpochBlockProtocol.expireNonZero = false }
        let cacheHTTP = try HTTPSource(url: oldBlockURL, configuration: blockCfg, recoveryPolicy: .init(maximumRetries: 0),
                                       refresher: { (newBlockURL, [:], nil) })
        let cache = CachingInput(source: cacheHTTP, configuration: .init(mode: .memoryOnly, memoryMB: 1, prefetchConcurrency: 1), chunkSize: 2048)
        defer { cache.close() }
        let avio = try XCTUnwrap(cache.avio)
        var outByte: UInt8 = 0
        XCTAssertEqual(avio_read(avio, &outByte, 1), 1)
        XCTAssertEqual(outByte, 0x41)
        EpochBlockProtocol.lock.withLock { EpochBlockProtocol.expireNonZero = true }
        let farOffset = Int64(2048 * 128)
        XCTAssertEqual(avio_seek(avio, farOffset, SEEK_SET), farOffset)
        XCTAssertEqual(avio_read(avio, &outByte, 1), 1)
        XCTAssertEqual(outByte, 0x42)
        XCTAssertEqual(avio_seek(avio, 0, SEEK_SET), 0)
        XCTAssertEqual(avio_read(avio, &outByte, 1), 1)
        XCTAssertEqual(outByte, 0x42)
    }

    func testWeakETagAndUnvalidatedToValidatedRefreshBumpContentEpoch() throws {
        final class ValidatorEpochProtocol: URLProtocol {
            static let lock = NSLock()
            nonisolated(unsafe) static var scenario: Int = 0
            nonisolated(unsafe) static var refreshed: Bool = false

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                guard let url = request.url else { return }
                let (scen, isRefreshed) = Self.lock.withLock { (Self.scenario, Self.refreshed) }
                if url.path == "/old", !isRefreshed, request.httpMethod == "GET", request.value(forHTTPHeaderField: "Range") == "bytes=4096-4097" {
                    let resp = HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: [:])!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let rangeVal = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-1"
                let parts = rangeVal.replacingOccurrences(of: "bytes=", with: "").split(separator: "-")
                let start = Int(parts.first ?? "0") ?? 0
                let end = parts.count > 1 ? (Int(parts[1]) ?? start + 1) : start + 1
                let count = max(1, end - start + 1)
                let data = Data(repeating: isRefreshed ? 0x22 : 0x11, count: count)
                var headers: [String: String] = [
                    "Content-Range": "bytes \(start)-\(end)/8192",
                    "Content-Length": "\(count)",
                ]
                switch scen {
                case 0:
                    // Weak ETag change on same path must reject with resourceChanged & bump epoch.
                    headers["ETag"] = isRefreshed ? #"W/"2""# : #"W/"1""#
                case 1:
                    // Identical weak ETag across refreshed URL still bumps epoch because weak validators cannot prove byte identity.
                    headers["ETag"] = #"W/"1""#
                default:
                    // Initial response unvalidated, refreshed response gains a validator -> must still bump epoch.
                    if isRefreshed {
                        headers["ETag"] = #""v2""#
                    }
                }
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            }

            override func stopLoading() {}
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ValidatorEpochProtocol.self]
        let oldURL = URL(string: "https://weak-validator.invalid/old")!
        let newURL = URL(string: "https://weak-validator.invalid/new")!

        // 1. Weak ETag mutation on same path -> resourceChanged + epoch bump
        ValidatorEpochProtocol.lock.withLock {
            ValidatorEpochProtocol.scenario = 0
            ValidatorEpochProtocol.refreshed = false
        }
        let samePathHTTP = try HTTPSource(url: oldURL, configuration: cfg, recoveryPolicy: .init(maximumRetries: 0),
                                          refresher: {
                                              ValidatorEpochProtocol.lock.withLock { ValidatorEpochProtocol.refreshed = true }
                                              return (oldURL, [:], nil)
                                          })
        let epoch0 = samePathHTTP.contentEpoch
        XCTAssertThrowsError(try samePathHTTP.read(at: 4096, count: 2)) { error in
            XCTAssertEqual(error as? HTTPSourceError, .resourceChanged)
        }
        XCTAssertGreaterThan(samePathHTTP.contentEpoch, epoch0)

        // 2. Weak ETag matching across refreshed CDN URL -> epoch bump
        ValidatorEpochProtocol.lock.withLock {
            ValidatorEpochProtocol.scenario = 1
            ValidatorEpochProtocol.refreshed = false
        }
        let weakCDNHTTP = try HTTPSource(url: oldURL, configuration: cfg, recoveryPolicy: .init(maximumRetries: 0),
                                         refresher: {
                                             ValidatorEpochProtocol.lock.withLock { ValidatorEpochProtocol.refreshed = true }
                                             return (newURL, [:], nil)
                                         })
        let epoch1 = weakCDNHTTP.contentEpoch
        let d1 = try weakCDNHTTP.read(at: 4096, count: 2)
        XCTAssertEqual(d1.count, 2)
        XCTAssertGreaterThan(weakCDNHTTP.contentEpoch, epoch1)

        // 3. Unvalidated -> validated refresh -> epoch still bumps
        ValidatorEpochProtocol.lock.withLock {
            ValidatorEpochProtocol.scenario = 2
            ValidatorEpochProtocol.refreshed = false
        }
        let unvalHTTP = try HTTPSource(url: oldURL, configuration: cfg, recoveryPolicy: .init(maximumRetries: 0),
                                       refresher: {
                                           ValidatorEpochProtocol.lock.withLock { ValidatorEpochProtocol.refreshed = true }
                                           return (newURL, [:], nil)
                                       })
        let epoch2 = unvalHTTP.contentEpoch
        let d2 = try unvalHTTP.read(at: 4096, count: 2)
        XCTAssertEqual(d2.count, 2)
        XCTAssertGreaterThan(unvalHTTP.contentEpoch, epoch2)
    }

    func testStreamingRangeResumesAfterMidStreamDisconnectWithoutDuplicateBytes() throws {
        final class MidStreamDropStub: URLProtocol {
            static let lock = NSLock()
            nonisolated(unsafe) static var requestedRanges: [String] = []
            nonisolated(unsafe) static var droppedOnce = false
            static let payload = Data((0..<16384).map { UInt8($0 % 251) })

            override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stream-resume.invalid" }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-0"
                let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                let start = bounds[0], end = min(bounds[1], Self.payload.count - 1)
                let slice = Self.payload.subdata(in: start..<(end + 1))
                let shouldDrop: Bool = Self.lock.withLock {
                    Self.requestedRanges.append(range)
                    if slice.count > 1 && !Self.droppedOnce {
                        Self.droppedOnce = true
                        return true
                    }
                    return false
                }
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/\(Self.payload.count)",
                    "Content-Length": "\(slice.count)",
                    "ETag": "\"stream-v1\"",
                ])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if shouldDrop {
                    client?.urlProtocol(self, didLoad: slice.prefix(4096))
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.03) {
                        self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                    }
                    return
                }
                client?.urlProtocol(self, didLoad: slice)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        MidStreamDropStub.lock.withLock {
            MidStreamDropStub.requestedRanges = []
            MidStreamDropStub.droppedOnce = false
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MidStreamDropStub.self]
        let src = try HTTPSource(
            url: URL(string: "https://stream-resume.invalid/file")!,
            configuration: cfg,
            recoveryPolicy: .init(maximumRetries: 3, initialBackoff: 0)
        )

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            var data = Data()
            var chunks = 0
            func append(_ d: Data) { lock.lock(); data.append(d); chunks += 1; lock.unlock() }
        }
        let collector = Collector()
        let total = try src.readStreaming(at: 0, count: MidStreamDropStub.payload.count) { chunk in
            collector.append(chunk)
            return true
        }
        XCTAssertEqual(total, MidStreamDropStub.payload.count)
        XCTAssertEqual(collector.data, MidStreamDropStub.payload)
        XCTAssertGreaterThanOrEqual(collector.chunks, 2)
        XCTAssertEqual(src.reconnects, 1)
        let ranges = MidStreamDropStub.lock.withLock { MidStreamDropStub.requestedRanges }
        XCTAssertTrue(ranges.contains("bytes=0-16383"))
        XCTAssertTrue(ranges.contains("bytes=4096-16383"))
    }

    func testStreamingRangeRejectsMutatedValidatorBeforeDeliveringAnyBytes() throws {
        final class MutatedStreamStub: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stream-mutate.invalid" }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-0"
                let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                let start = bounds[0], end = min(bounds[1], 4095)
                let slice = Data(repeating: start == 0 ? 0x11 : 0x22, count: end - start + 1)
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/4096",
                    "Content-Length": "\(slice.count)",
                    "ETag": start == 0 ? "\"v1\"" : "\"v2\"",
                ])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: slice)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MutatedStreamStub.self]
        let src = try HTTPSource(url: URL(string: "https://stream-mutate.invalid/file")!, configuration: cfg, recoveryPolicy: .init(maximumRetries: 0))

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var calls = 0
            func inc() { lock.lock(); calls += 1; lock.unlock() }
            var value: Int { lock.lock(); defer { lock.unlock() }; return calls }
        }
        let callbackCalls = Counter()
        XCTAssertThrowsError(try src.readStreaming(at: 1024, count: 1024) { _ in
            callbackCalls.inc()
            return true
        }) { error in
            XCTAssertEqual(error as? HTTPSourceError, .resourceChanged)
        }
        XCTAssertEqual(callbackCalls.value, 0, "Mutated response must be rejected at headers before any body bytes reach onChunk")
    }

    func testStreamingRangePerRequestCancellationLeavesSourceUsable() throws {
        final class SlowCancelStub: URLProtocol {
            static let lock = NSLock()
            nonisolated(unsafe) static var stoppedCount = 0
            static let startedSlow = DispatchSemaphore(value: 0)
            private var cancelled = false

            override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stream-cancel.invalid" }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {
                cancelled = true
                Self.lock.withLock { Self.stoppedCount += 1 }
            }
            override func startLoading() {
                let url = request.url!
                let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-0"
                let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                let start = bounds[0], end = min(bounds[1], 8191)
                let slice = Data((start...end).map { UInt8($0 % 251) })
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/8192",
                    "Content-Length": "\(slice.count)",
                    "ETag": "\"cancel-v1\"",
                ])!
                if start == 1024 {
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    Self.startedSlow.signal()
                    // Hold open without delivering until cancelled.
                    return
                }
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: slice)
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        SlowCancelStub.lock.withLock { SlowCancelStub.stoppedCount = 0 }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [SlowCancelStub.self]
        let src = try HTTPSource(url: URL(string: "https://stream-cancel.invalid/file")!, configuration: cfg, recoveryPolicy: .init(maximumRetries: 0, requestTimeout: 5))

        let reqToken = CancellationToken()
        let done = expectation(description: "per-request cancel completed")
        let errBox = NSLock()
        nonisolated(unsafe) var caught: Error?
        let t0 = Date()
        DispatchQueue.global().async {
            defer { done.fulfill() }
            do {
                _ = try src.readStreaming(at: 1024, count: 4096, cancellationToken: reqToken) { _ in true }
            } catch {
                errBox.withLock { caught = error }
            }
        }
        XCTAssertEqual(SlowCancelStub.startedSlow.wait(timeout: .now() + 2), .success)
        reqToken.cancel()
        wait(for: [done], timeout: 1.0)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.5)
        XCTAssertEqual(errBox.withLock { caught } as? HTTPSourceError, .cancelled)
        XCTAssertGreaterThanOrEqual(SlowCancelStub.lock.withLock { SlowCancelStub.stoppedCount }, 1)

        // Source itself remains healthy for subsequent reads.
        let followUp = try src.read(at: 4096, count: 16)
        XCTAssertEqual(followUp, Data((4096..<4112).map { UInt8($0 % 251) }))
    }

    func testHTTP429RetryAfterHeaderHonoredAndTracked() throws {
        final class RateLimitStub: URLProtocol {
            static let lock = NSLock()
            nonisolated(unsafe) static var dataAttempt = 0
            static let payload = Data((0..<4096).map { UInt8($0 % 251) })
            override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "rate-limit-429.invalid" }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let range = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-0"
                let bounds = range.dropFirst(6).split(separator: "-").map { Int($0)! }
                let start = bounds[0], end = min(bounds[1], Self.payload.count - 1)
                let length = end - start + 1
                if length > 1 {
                    let attempt = Self.lock.withLock { () -> Int in Self.dataAttempt += 1; return Self.dataAttempt }
                    if attempt == 1 {
                        let resp = HTTPURLResponse(url: url, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: [
                            "Retry-After": "1",
                            "Content-Length": "0",
                        ])!
                        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocolDidFinishLoading(self)
                        return
                    }
                }
                let slice = Self.payload[start...end]
                let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                    "Content-Range": "bytes \(start)-\(end)/\(Self.payload.count)",
                    "Content-Length": "\(slice.count)",
                    "ETag": "\"rl-v1\"",
                ])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(slice))
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        RateLimitStub.lock.withLock { RateLimitStub.dataAttempt = 0 }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RateLimitStub.self]
        let src = try HTTPSource(
            url: URL(string: "https://rate-limit-429.invalid/media.mkv")!,
            configuration: cfg,
            recoveryPolicy: .init(maximumRetries: 2, requestTimeout: 5, initialBackoff: 0.05)
        )
        let t0 = Date()
        let receivedLock = NSLock()
        nonisolated(unsafe) var received = Data()
        let count = try src.readStreaming(at: 0, count: 2048) { chunk in
            receivedLock.withLock { received.append(chunk) }
            return true
        }
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertEqual(count, 2048)
        XCTAssertEqual(receivedLock.withLock { received }, RateLimitStub.payload.prefix(2048))
        XCTAssertGreaterThanOrEqual(elapsed, 0.85, "429 Retry-After: 1 must override tiny 0.05s exponential backoff (elapsed=\(elapsed)s)")
        XCTAssertEqual(src.rateLimitCount, 1)
        XCTAssertEqual(src.reconnects, 1)
        XCTAssertEqual(src.requestCount, 3)
    }
}
