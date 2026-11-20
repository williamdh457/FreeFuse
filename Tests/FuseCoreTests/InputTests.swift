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
        final class Broken: ByteSource, @unchecked Sendable {
            let size: Int64? = 100
            func read(at offset: Int64, count: Int) throws -> Data { throw URLError(.cannotConnectToHost) }
            func cancel() {}
        }
        let cache = CachingInput(source: Broken(), cacheMB: 1, chunkSize: 16)
        defer { cache.close() }
        var byte: UInt8 = 0
        let start = Date()
        XCTAssertLessThan(avio_read(cache.avio, &byte, 1), 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertNotNil(cache.lastError)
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
