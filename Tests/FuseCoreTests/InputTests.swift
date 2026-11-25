import CFFmpeg
import Foundation
import XCTest
@testable import FuseCore

private final class RangeFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let path = request.url!.path
        let bounds = request.value(forHTTPHeaderField: "Range")!.dropFirst(6).split(separator: "-").map { Int($0)! }
        let start = bounds[0], end = min(bounds[1], 7)
        var status = 206
        var headers = ["Content-Range": "bytes \(start)-\(end)/8", "Content-Length": "\(end - start + 1)"]
        var data = Data(Array("abcdefgh".utf8)[start...end])
        if path == "/ignored" { status = 200; headers = ["Content-Length": "10000000000"]; data = Data() }
        if path == "/invalid" { headers["Content-Range"] = "bytes 3-3/8" }
        if path == "/auth" { status = 403; headers = [:]; data = Data() }
        if path == "/short", start > 0 { data = Data() }
        if path == "/changed", start > 0 { headers["Content-Range"] = "bytes \(start)-\(end)/9" }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class InputTests: XCTestCase {
    func source(_ path: String) throws -> HTTPSource {
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [RangeFixture.self]
        return try HTTPSource(url: URL(string: "https://fixture.invalid\(path)")!, configuration: configuration)
    }
    func testBoundedRangesAndEOF() throws {
        let source = try source("/valid")
        XCTAssertEqual(source.size, 8)
        XCTAssertEqual(try source.read(at: 2, count: 3), Data("cde".utf8))
        XCTAssertEqual(try source.read(at: 7, count: 10), Data("h".utf8))
        XCTAssertTrue(try source.read(at: 8, count: 1).isEmpty)
        XCTAssertTrue(try source.read(at: 0, count: 0).isEmpty)
        XCTAssertThrowsError(try source.read(at: -1, count: 1))
    }
    func testIgnoredRangeRejectedBeforeBody() {
        XCTAssertThrowsError(try source("/ignored")) { XCTAssertEqual($0 as? HTTPSourceError, .rangeUnsupported) }
    }
    func testInvalidRangeAndPermanentAuthenticationFailure() {
        XCTAssertThrowsError(try source("/invalid")) { XCTAssertEqual($0 as? HTTPSourceError, .invalidRange) }
        XCTAssertThrowsError(try source("/auth")) { XCTAssertEqual($0 as? HTTPSourceError, .status(403)) }
    }
    func testChangedResourceAndTruncatedResponse() throws {
        XCTAssertThrowsError(try source("/changed").read(at: 1, count: 2)) { XCTAssertEqual($0 as? HTTPSourceError, .resourceChanged) }
        let short = try source("/short")
        XCTAssertThrowsError(try short.read(at: 1, count: 2))
        XCTAssertEqual(short.reconnects, 3)
    }
    func testCancelIsTerminal() throws {
        let source = try source("/valid"); source.cancel()
        XCTAssertThrowsError(try source.read(at: 0, count: 1)) { XCTAssertEqual($0 as? HTTPSourceError, .cancelled) }
    }
    func testCacheFailureDoesNotHangOrBecomeEOF() throws {
        final class BrokenFatal: ByteSource, @unchecked Sendable {
            let size: Int64? = 100
            func read(at offset: Int64, count: Int) throws -> Data { throw HTTPSourceError.status(403) }
            func cancel() {}
        }
        // Fatal errors (e.g. 403) fail fast (<1s) and never masquerade as EOF.
        let fatalCache = CachingInput(source: BrokenFatal(), cacheMB: 1, chunkSize: 16)
        defer { fatalCache.close() }
        var byte: UInt8 = 0
        let start = Date()
        XCTAssertLessThan(avio_read(fatalCache.avio, &byte, 1), 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertNotNil(fatalCache.lastError)

        // Transient errors with zero recovery budget also fail fast (<1s).
        final class BrokenTransient: ByteSource, @unchecked Sendable {
            let size: Int64? = 100
            func read(at offset: Int64, count: Int) throws -> Data { throw URLError(.cannotConnectToHost) }
            func cancel() {}
        }
        let zeroBudget = CachingInput(
            source: BrokenTransient(),
            configuration: .init(mode: .memoryOnly, memoryMB: 1, recoveryMaxRetries: 0, recoveryTimeout: 0),
            chunkSize: 16
        )
        defer { zeroBudget.close() }
        let start2 = Date()
        XCTAssertLessThan(avio_read(zeroBudget.avio, &byte, 1), 0)
        XCTAssertLessThan(Date().timeIntervalSince(start2), 1)
        XCTAssertNotNil(zeroBudget.lastError)
    }

    func testCrossOriginRedirectHeaderStrippingMatrixAndDowngradeRejection() throws {
        final class MatrixRedirectStub: URLProtocol {
            static let lock = NSLock()
            static var seen: [String: [String: String]] = [:]
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let key = "\(url.scheme ?? "")://\(url.host ?? "")\(url.path)"
                Self.lock.withLock { Self.seen[key] = request.allHTTPHeaderFields ?? [:] }
                func redirect(_ to: String) {
                    var next = URLRequest(url: URL(string: to)!)
                    next.allHTTPHeaderFields = request.allHTTPHeaderFields
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": to])!
                    client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
                }
                switch (url.host, url.path) {
                case ("origin.invalid", "/hop1"):
                    redirect("https://cdn1.invalid/hop2")
                case ("cdn1.invalid", "/hop2"):
                    redirect("https://cdn2.invalid/final")
                case ("origin.invalid", "/downgrade-hop2"):
                    redirect("https://cdn1.invalid/to-http")
                case ("cdn1.invalid", "/to-http"):
                    redirect("http://cdn2.invalid/plain")
                case ("cdn2.invalid", "/final"):
                    let payload = Data("0123456789".utf8)
                    let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-9"
                    let bounds = rangeHeader.dropFirst(6).split(separator: "-").map { Int($0)! }
                    let start = bounds[0], end = min(bounds[1], payload.count - 1)
                    let slice = payload.subdata(in: start..<(end + 1))
                    let resp = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: [
                        "Content-Range": "bytes \(start)-\(end)/\(payload.count)",
                        "Content-Length": "\(slice.count)",
                    ])!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: slice)
                    client?.urlProtocolDidFinishLoading(self)
                case ("cdn2.invalid", "/whole"):
                    let payload = Data("whole-body".utf8)
                    let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(payload.count)"])!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: payload)
                    client?.urlProtocolDidFinishLoading(self)
                case ("origin.invalid", "/whole-hop1"):
                    redirect("https://cdn2.invalid/whole")
                default:
                    let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                }
            }
        }

        MatrixRedirectStub.lock.withLock { MatrixRedirectStub.seen = [:] }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MatrixRedirectStub.self]
        let headers: [String: String] = [
            "Authorization": "Bearer sec",
            "Proxy-Authorization": "Basic sec",
            "Cookie": "sid=1",
            "Cookie2": "sid2=2",
            "x-emby-token": "emby1",
            "X-Emby-Authorization": "emby2",
            "X-MediaBrowser-Token": "mb1",
            "X-Plex-Token": "plex1",
            "X-ZSpace-Token": "zspace1",
            "X-Api-Key": "ak1",
            "Api-Key": "ak2",
            "X-Auth-Token": "at1",
            "Referer": "https://origin.invalid/app",
            "User-Agent": "FreeFuseAgent/2.0",
        ]

        // 1) Multi-hop HTTPSource cross-origin strips all 12 sensitive headers, keeps Referer & User-Agent
        let src = try HTTPSource(
            url: URL(string: "https://origin.invalid/hop1")!,
            headers: headers,
            configuration: cfg,
            recoveryPolicy: .init(maximumRetries: 0),
            allowCrossOriginRedirects: true
        )
        XCTAssertEqual(src.size, 10)
        let seen1 = MatrixRedirectStub.lock.withLock { MatrixRedirectStub.seen["https://cdn2.invalid/final"] } ?? [:]
        for key in seen1.keys {
            XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked header: \(key)")
        }
        XCTAssertEqual(seen1["Referer"], "https://origin.invalid/app")
        XCTAssertEqual(seen1["User-Agent"], "FreeFuseAgent/2.0")

        // 2) Hop-2 HTTPS -> HTTP downgrade is blocked
        XCTAssertThrowsError(try HTTPSource(
            url: URL(string: "https://origin.invalid/downgrade-hop2")!,
            headers: headers,
            configuration: cfg,
            recoveryPolicy: .init(maximumRetries: 0),
            allowCrossOriginRedirects: true
        ))
        XCTAssertNil(MatrixRedirectStub.lock.withLock { MatrixRedirectStub.seen["http://cdn2.invalid/plain"] })

        // 3) HTTPResourceReader with allowCrossOriginRedirects: true also strips all sensitive headers
        let whole = try HTTPResourceReader.read(
            url: URL(string: "https://origin.invalid/whole-hop1")!,
            headers: headers,
            limit: 1024,
            configuration: cfg,
            recoveryPolicy: .init(maximumRetries: 0),
            allowCrossOriginRedirects: true
        )
        XCTAssertEqual(whole, Data("whole-body".utf8))
        let seenWhole = MatrixRedirectStub.lock.withLock { MatrixRedirectStub.seen["https://cdn2.invalid/whole"] } ?? [:]
        for key in seenWhole.keys {
            XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked header in HTTPResourceReader: \(key)")
        }
        XCTAssertEqual(seenWhole["Referer"], "https://origin.invalid/app")
    }
    func testNALFraming() throws {
        let units = [Data([0x65, 1, 2]), Data([0x41, 3])]
        XCTAssertEqual(try VideoBitstream.nalUnits(VideoBitstream.lengthPrefixed(units), lengthSize: 4), units)
        XCTAssertEqual(try VideoBitstream.nalUnits(Data([0, 0, 1, 0x65, 1, 2, 0, 0, 0, 1, 0x41, 3]), lengthSize: 4), units)
        XCTAssertThrowsError(try VideoBitstream.nalUnits(Data([0, 0, 0, 20, 1]), lengthSize: 4))
        let ambiguous = Data(repeating: 0x65, count: 256)
        XCTAssertEqual(try VideoBitstream.nalUnits(VideoBitstream.lengthPrefixed([ambiguous]), lengthSize: 4, annexB: false), [ambiguous])
    }
}
