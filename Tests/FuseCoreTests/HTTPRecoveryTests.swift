import Foundation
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
}
