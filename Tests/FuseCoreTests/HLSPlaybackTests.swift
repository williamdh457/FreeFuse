import CFFmpeg
import Foundation
import XCTest
@testable import FuseCore

private final class HLSFixture: URLProtocol {
    static let lock = NSLock()
    static var files: [String: Data] = [:]
    static var requests: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "stream.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Self.lock.lock()
        let file = Self.files[request.url!.lastPathComponent]
        Self.requests.append(request.url!.lastPathComponent)
        Self.lock.unlock()
        let allowed = request.value(forHTTPHeaderField: "X-Test-Auth") == "fixture-only"
        let data = allowed ? file ?? Data() : Data()
        let response = HTTPURLResponse(url: request.url!, statusCode: allowed && file != nil ? 200 : 403,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(data.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
}

final class HLSPlaybackTests: XCTestCase {
    func testGeneratedHLSOpensAndDecodesThroughAuthenticatedNestedIO() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-hls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        process.arguments = ["-nostdin", "-loglevel", "error", "-y", "-i", root.appendingPathComponent("Samples/Engine/avsync.mp4").path,
            "-t", "2", "-c", "copy", "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod", directory.appendingPathComponent("index.m3u8").path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        HLSFixture.lock.lock(); HLSFixture.files = try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        HLSFixture.requests = []; HLSFixture.lock.unlock()
        defer { HLSFixture.lock.lock(); HLSFixture.files = [:]; HLSFixture.lock.unlock() }
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [HLSFixture.self]
        var options = OpenOptions(); options.nestedHTTP = true; options.formatHint = "hls"
        options.nestedHTTPConfiguration = configuration; options.headers = ["X-Test-Auth": "fixture-only"]
        let demuxer = try Demuxer(url: "https://stream.invalid/index.m3u8", options: options)
        defer { demuxer.stop() }
        XCTAssertEqual(demuxer.info.videoStreams.first?.codec, "h264")
        XCTAssertGreaterThan(demuxer.info.duration, 1)
        let index = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
        let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preferHardware: false)
        decoder.start(); defer { decoder.stop() }; demuxer.start()
        let deadline = Date().addingTimeInterval(3)
        while decoder.output.peek() == nil, Date() < deadline { usleep(1000) }
        XCTAssertNotNil(decoder.output.peek())
        HLSFixture.lock.lock(); let requests = HLSFixture.requests; HLSFixture.lock.unlock()
        XCTAssertTrue(requests.contains("index.m3u8")); XCTAssertTrue(requests.contains { $0.hasSuffix(".ts") })
    }
}
