import CFFmpeg
import Foundation
import XCTest
@testable import FuseCore

private final class NestedFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "hls.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let data = Data("0123456789".utf8)
        let length = request.url!.path.contains("oversized") ? 5 << 20 : data.count
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(length)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class NestedHTTPInputTests: XCTestCase {
    private func input(_ token: CancellationToken = .init()) -> NestedHTTPInput {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NestedFixture.self]
        return NestedHTTPInput(url: URL(string: "https://hls.invalid/root.m3u8")!, headers: ["Authorization": "Bearer fixture"], credential: nil, cancellation: token, configuration: config)
    }
    func testOriginGuardNormalizesPortsAndRejectsCredentialInjection() {
        let root = URL(string: "https://hls.invalid/root.m3u8")!
        XCTAssertTrue(NestedHTTPInput.sameOrigin(root, URL(string: "https://HLS.invalid:443/segment.ts")!))
        for candidate in ["http://hls.invalid/segment.ts", "https://hls.invalid:444/segment.ts", "https://other.invalid/a", "https://user:pass@hls.invalid/a", "file:///tmp/a", "crypto+https://hls.invalid/a"] {
            XCTAssertFalse(NestedHTTPInput.sameOrigin(root, URL(string: candidate)!))
        }
        let reader = input(); var io: UnsafeMutablePointer<AVIOContext>?
        XCTAssertLessThan(reader.open("https://other.invalid/segment.ts", output: &io, flags: AVIO_FLAG_READ), 0)
        XCTAssertNil(io)
    }
    func testBoundedResourceReadSeekCloseAndCancellation() throws {
        let token = CancellationToken(); let reader = input(token)
        var pointer: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(reader.open("https://hls.invalid/segment.ts", output: &pointer, flags: AVIO_FLAG_READ), 0)
        let io = try XCTUnwrap(pointer)
        defer { reader.close(io) }
        var bytes = [UInt8](repeating: 0, count: 3)
        XCTAssertEqual(io.pointee.read_packet!(io.pointee.opaque, &bytes, 3), 3)
        XCTAssertEqual(bytes, Array("012".utf8))
        XCTAssertEqual(io.pointee.seek!(io.pointee.opaque, -2, SEEK_END), 8)
        XCTAssertEqual(io.pointee.read_packet!(io.pointee.opaque, &bytes, 3), 2)
        XCTAssertEqual(Array(bytes.prefix(2)), Array("89".utf8))
        XCTAssertEqual(io.pointee.seek!(io.pointee.opaque, Int64.max, SEEK_CUR), -1)
        token.cancel()
        XCTAssertLessThan(io.pointee.read_packet!(io.pointee.opaque, &bytes, 3), 0)
        XCTAssertEqual(io.pointee.seek!(io.pointee.opaque, 0, SEEK_SET), -1)
    }
    func testOversizedManifestAndResourceCountAreBounded() throws {
        let reader = input(); var io: UnsafeMutablePointer<AVIOContext>?
        XCTAssertLessThan(reader.open("https://hls.invalid/oversized.m3u8", output: &io, flags: AVIO_FLAG_READ), 0)
        XCTAssertNil(io)
        var resources: [UnsafeMutablePointer<AVIOContext>] = []
        defer { resources.forEach { reader.close($0) } }
        for _ in 0..<16 {
            XCTAssertEqual(reader.open("https://hls.invalid/segment.ts", output: &io, flags: AVIO_FLAG_READ), 0)
            resources.append(try XCTUnwrap(io))
        }
        XCTAssertLessThan(reader.open("https://hls.invalid/segment.ts", output: &io, flags: AVIO_FLAG_READ), 0)
        XCTAssertNil(io)
        reader.close(resources.removeLast())
        XCTAssertEqual(reader.open("https://hls.invalid/segment.ts", output: &io, flags: AVIO_FLAG_READ), 0)
        resources.append(try XCTUnwrap(io))
    }
}
