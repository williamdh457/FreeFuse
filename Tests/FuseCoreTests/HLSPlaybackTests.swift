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

    func testMultiDomainCDNHLSWithRedirectAndSegmentRetryDecodesCleanly() throws {
        final class MultiCDNStub: URLProtocol {
            static let lock = NSLock()
            static var files: [String: Data] = [:]
            static var requestsByHost: [String: [[String: String]]] = [:]
            static var seg1Attempts = 0

            override class func canInit(with request: URLRequest) -> Bool {
                let h = request.url?.host ?? ""
                return ["origin.invalid", "cdn-list.invalid", "cdn-list-edge.invalid", "cdn-a.invalid", "cdn-b.invalid"].contains(h)
            }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let host = url.host ?? ""
                Self.lock.withLock {
                    Self.requestsByHost[host, default: []].append(request.allHTTPHeaderFields ?? [:])
                }

                if host == "cdn-list.invalid" {
                    let target = URL(string: "https://cdn-list-edge.invalid/sub.m3u8")!
                    var next = URLRequest(url: target)
                    next.allHTTPHeaderFields = request.allHTTPHeaderFields
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
                    return
                }

                if host == "cdn-b.invalid" && url.lastPathComponent == "index1.ts" {
                    let attempt = Self.lock.withLock {
                        Self.seg1Attempts += 1
                        return Self.seg1Attempts
                    }
                    if attempt == 1 {
                        let resp = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: nil)!
                        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                        client?.urlProtocolDidFinishLoading(self)
                        return
                    }
                }

                let body = Self.lock.withLock { Self.files[url.lastPathComponent] }
                let status = body != nil ? 200 : 404
                let data = body ?? Data()
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(data.count)"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-multicdn-hls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(); process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        process.arguments = ["-nostdin", "-loglevel", "error", "-y", "-i", root.appendingPathComponent("Samples/Engine/avsync.mp4").path,
            "-t", "2.5", "-c", "copy", "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod", directory.appendingPathComponent("index.m3u8").path]
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run(); process.waitUntilExit(); XCTAssertEqual(process.terminationStatus, 0)

        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        var fileMap = try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        let subPlaylistText = String(decoding: try XCTUnwrap(fileMap["index.m3u8"]), as: UTF8.self)
        let rewrittenSub = subPlaylistText
            .replacingOccurrences(of: "index0.ts", with: "https://cdn-a.invalid/index0.ts")
            .replacingOccurrences(of: "index1.ts", with: "https://cdn-b.invalid/index1.ts")
            .replacingOccurrences(of: "index2.ts", with: "https://cdn-a.invalid/index2.ts")
        let masterPlaylist = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000
        https://cdn-list.invalid/sub.m3u8
        """
        fileMap["master.m3u8"] = Data(masterPlaylist.utf8)
        fileMap["sub.m3u8"] = Data(rewrittenSub.utf8)

        MultiCDNStub.lock.withLock {
            MultiCDNStub.files = fileMap
            MultiCDNStub.requestsByHost = [:]
            MultiCDNStub.seg1Attempts = 0
        }
        defer { MultiCDNStub.lock.withLock { MultiCDNStub.files = [:]; MultiCDNStub.requestsByHost = [:] } }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MultiCDNStub.self]
        var options = OpenOptions()
        options.nestedHTTP = true
        options.formatHint = "hls"
        options.allowCrossOriginHLS = true
        options.nestedHTTPConfiguration = configuration
        options.recoveryPolicy = HTTPRecoveryPolicy(maximumRetries: 3, requestTimeout: 10, initialBackoff: 0.02)
        options.headers = [
            "Authorization": "Bearer origin-secret",
            "X-Emby-Token": "emby-secret",
            "Cookie": "sid=secret",
            "Referer": "https://origin.invalid/web",
        ]

        let demuxer = try Demuxer(url: "https://origin.invalid/master.m3u8", options: options)
        defer { demuxer.stop() }
        XCTAssertEqual(demuxer.info.videoStreams.first?.codec, "h264")
        let index = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
        let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preferHardware: false)
        decoder.start(); defer { decoder.stop() }
        demuxer.start()

        let deadline = Date().addingTimeInterval(5)
        while decoder.output.peek() == nil, Date() < deadline { usleep(1000) }
        XCTAssertNotNil(decoder.output.peek())

        let recorded = MultiCDNStub.lock.withLock { MultiCDNStub.requestsByHost }
        XCTAssertFalse((recorded["origin.invalid"] ?? []).isEmpty)
        XCTAssertFalse((recorded["cdn-list-edge.invalid"] ?? []).isEmpty)
        XCTAssertFalse((recorded["cdn-a.invalid"] ?? []).isEmpty)
        for cdnHost in ["cdn-list.invalid", "cdn-list-edge.invalid", "cdn-a.invalid", "cdn-b.invalid"] {
            for headerDict in recorded[cdnHost] ?? [] {
                for key in headerDict.keys {
                    XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked \(key) to \(cdnHost)")
                }
                XCTAssertEqual(headerDict["Referer"], "https://origin.invalid/web")
            }
        }
    }

    func testEncryptedAES128MultiDomainHLSWithNonKeyNamedKeyURIDecodesAndNeverCachesKey() throws {
        final class EncryptedMultiCDNStub: URLProtocol {
            static let lock = NSLock()
            static var files: [String: Data] = [:]
            static var requestsByHost: [String: [(path: String, headers: [String: String])]] = [:]

            override class func canInit(with request: URLRequest) -> Bool {
                let h = request.url?.host ?? ""
                return ["origin.invalid", "cdn-list.invalid", "drm.invalid", "cdn-a.invalid", "cdn-b.invalid"].contains(h)
            }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                let host = url.host ?? ""
                Self.lock.withLock {
                    Self.requestsByHost[host, default: []].append((url.path, request.allHTTPHeaderFields ?? [:]))
                }
                let body = Self.lock.withLock { Self.files[url.path] }
                let status = body != nil ? 200 : 404
                let data = body ?? Data()
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(data.count)"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-aes-hls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        ffmpeg.arguments = [
            "-nostdin", "-loglevel", "error", "-y",
            "-i", root.appendingPathComponent("Samples/Engine/avsync.mp4").path,
            "-t", "2.5", "-c", "copy", "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
            directory.appendingPathComponent("index.m3u8").path,
        ]
        ffmpeg.standardOutput = FileHandle.nullDevice
        ffmpeg.standardError = FileHandle.nullDevice
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        XCTAssertEqual(ffmpeg.terminationStatus, 0)

        let keyHex = "00112233445566778899aabbccddeeff"
        let ivHex = "0102030405060708090a0b0c0d0e0f10"
        let keyData = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])

        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let tsFiles = urls.filter { $0.pathExtension == "ts" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertGreaterThanOrEqual(tsFiles.count, 2)

        var fileMap: [String: Data] = [:]
        for ts in tsFiles {
            let encURL = directory.appendingPathComponent("enc-\(ts.lastPathComponent)")
            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            openssl.arguments = ["aes-128-cbc", "-e", "-in", ts.path, "-out", encURL.path, "-K", keyHex, "-iv", ivHex]
            openssl.standardOutput = FileHandle.nullDevice
            openssl.standardError = FileHandle.nullDevice
            try openssl.run()
            openssl.waitUntilExit()
            XCTAssertEqual(openssl.terminationStatus, 0)
            fileMap["/hls_enc/\(ts.lastPathComponent)"] = try Data(contentsOf: encURL)
        }

        let rawPlaylist = try String(contentsOf: directory.appendingPathComponent("index.m3u8"), encoding: .utf8)
        var rewrittenLines: [String] = []
        var insertedKey = false
        for line in rawPlaylist.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) {
            if !insertedKey && line.hasPrefix("#EXT-X-TARGETDURATION") {
                rewrittenLines.append(line)
                rewrittenLines.append("#EXT-X-KEY:METHOD=AES-128,URI=\"https://drm.invalid/drm/12345.dat\",IV=0x\(ivHex)")
                insertedKey = true
                continue
            }
            if line == "index0.ts" {
                rewrittenLines.append("https://cdn-a.invalid/hls_enc/index0.ts")
            } else if line.hasSuffix(".ts") {
                rewrittenLines.append("https://cdn-b.invalid/hls_enc/\(line)")
            } else {
                rewrittenLines.append(line)
            }
        }
        let subPlaylist = rewrittenLines.joined(separator: "\n")
        let masterPlaylist = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000
        https://cdn-list.invalid/hls_enc/sub.m3u8
        """
        fileMap["/master.m3u8"] = Data(masterPlaylist.utf8)
        fileMap["/hls_enc/sub.m3u8"] = Data(subPlaylist.utf8)
        fileMap["/drm/12345.dat"] = keyData

        EncryptedMultiCDNStub.lock.withLock {
            EncryptedMultiCDNStub.files = fileMap
            EncryptedMultiCDNStub.requestsByHost = [:]
        }
        defer {
            EncryptedMultiCDNStub.lock.withLock {
                EncryptedMultiCDNStub.files = [:]
                EncryptedMultiCDNStub.requestsByHost = [:]
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EncryptedMultiCDNStub.self]

        // 1) Verify NestedHTTPInput refuses to cache /drm/12345.dat even after fetching it
        let directNested = NestedHTTPInput(
            url: URL(string: "https://origin.invalid/master.m3u8")!,
            headers: [:],
            credential: nil,
            cancellation: CancellationToken(),
            configuration: configuration,
            allowCrossOrigin: true
        )
        var subIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(directNested.open("https://cdn-list.invalid/hls_enc/sub.m3u8", output: &subIO, flags: AVIO_FLAG_READ), 0)
        directNested.close(try XCTUnwrap(subIO))
        var keyIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(directNested.open("https://drm.invalid/drm/12345.dat", output: &keyIO, flags: AVIO_FLAG_READ), 0)
        directNested.close(try XCTUnwrap(keyIO))
        XCTAssertEqual(directNested.cacheEntryCount, 0, "AES-128 key /drm/12345.dat must never enter HLSSegmentCache")

        EncryptedMultiCDNStub.lock.withLock { EncryptedMultiCDNStub.requestsByHost = [:] }

        // 2) Full Demuxer(nestedHTTP: true) + VideoDecoder playback of encrypted multi-domain HLS
        var options = OpenOptions()
        options.nestedHTTP = true
        options.formatHint = "hls"
        options.allowCrossOriginHLS = true
        options.nestedHTTPConfiguration = configuration
        options.headers = [
            "Authorization": "Bearer origin-secret",
            "X-Emby-Token": "emby-secret",
            "Cookie": "sid=secret",
            "Referer": "https://origin.invalid/web",
        ]

        let demuxer = try Demuxer(url: "https://origin.invalid/master.m3u8", options: options)
        defer { demuxer.stop() }
        XCTAssertEqual(demuxer.info.videoStreams.first?.codec, "h264")
        let index = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
        let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preferHardware: false)
        decoder.start(); defer { decoder.stop() }
        demuxer.start()

        let deadline = Date().addingTimeInterval(5)
        while decoder.output.peek() == nil, Date() < deadline { usleep(1000) }
        XCTAssertNotNil(decoder.output.peek(), "Encrypted AES-128 HLS must decode frames through Demuxer(nestedHTTP: true)")

        let recorded = EncryptedMultiCDNStub.lock.withLock { EncryptedMultiCDNStub.requestsByHost }
        XCTAssertFalse((recorded["origin.invalid"] ?? []).isEmpty)
        XCTAssertFalse((recorded["drm.invalid"] ?? []).isEmpty)
        XCTAssertFalse((recorded["cdn-a.invalid"] ?? []).isEmpty)
        for crossHost in ["cdn-list.invalid", "drm.invalid", "cdn-a.invalid", "cdn-b.invalid"] {
            for req in recorded[crossHost] ?? [] {
                for key in req.headers.keys {
                    XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked \(key) to \(crossHost)")
                }
                XCTAssertEqual(req.headers["Referer"], "https://origin.invalid/web")
            }
        }
    }

    func testRedirectedSubPlaylistWithRelativeKeyAndSegmentsDecodesEndToEndWithoutCachingKey() throws {
        final class RedirectedHLSStub: URLProtocol {
            static let lock = NSLock()
            static var files: [String: Data] = [:]
            static var redirects: [String: URL] = [:]
            static var requests: [(url: URL, headers: [String: String])] = []

            override class func canInit(with request: URLRequest) -> Bool {
                let h = request.url?.host ?? ""
                return ["origin.invalid", "cdn-list.invalid", "cdn-a.invalid"].contains(h)
            }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                Self.lock.withLock {
                    Self.requests.append((url, request.allHTTPHeaderFields ?? [:]))
                }
                if let target = Self.lock.withLock({ Self.redirects[url.absoluteString] }) {
                    var next = URLRequest(url: target)
                    next.allHTTPHeaderFields = request.allHTTPHeaderFields
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
                    return
                }
                let body = Self.lock.withLock { Self.files[url.absoluteString] }
                let status = body != nil ? 200 : 404
                let data = body ?? Data()
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(data.count)"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-redir-hls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        ffmpeg.arguments = [
            "-nostdin", "-loglevel", "error", "-y",
            "-i", root.appendingPathComponent("Samples/Engine/avsync.mp4").path,
            "-t", "2.5", "-c", "copy", "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
            directory.appendingPathComponent("index.m3u8").path,
        ]
        ffmpeg.standardOutput = FileHandle.nullDevice
        ffmpeg.standardError = FileHandle.nullDevice
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        XCTAssertEqual(ffmpeg.terminationStatus, 0)

        let keyHex = "00112233445566778899aabbccddeeff"
        let ivHex = "0102030405060708090a0b0c0d0e0f10"
        let keyData = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])

        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let tsFiles = urls.filter { $0.pathExtension == "ts" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertGreaterThanOrEqual(tsFiles.count, 2)

        let originBase = "https://origin.invalid:4441"
        let listEntryURL = "https://cdn-list.invalid:4442/entry/sub.m3u8"
        let edgeBase = "https://cdn-a.invalid:4443/edge/v2"

        var fileMap: [String: Data] = [:]
        var segmentIndexMap: [String: String] = [:]
        for (idx, ts) in tsFiles.enumerated() {
            let encURL = directory.appendingPathComponent("enc-seg\(idx).ts")
            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            openssl.arguments = ["aes-128-cbc", "-e", "-in", ts.path, "-out", encURL.path, "-K", keyHex, "-iv", ivHex]
            openssl.standardOutput = FileHandle.nullDevice
            openssl.standardError = FileHandle.nullDevice
            try openssl.run()
            openssl.waitUntilExit()
            XCTAssertEqual(openssl.terminationStatus, 0)
            let relName = "seg\(idx).ts"
            segmentIndexMap[ts.lastPathComponent] = relName
            fileMap["\(edgeBase)/\(relName)"] = try Data(contentsOf: encURL)
        }

        let rawPlaylist = try String(contentsOf: directory.appendingPathComponent("index.m3u8"), encoding: .utf8)
        var rewrittenLines: [String] = []
        var insertedKey = false
        for line in rawPlaylist.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) {
            if !insertedKey && line.hasPrefix("#EXT-X-TARGETDURATION") {
                rewrittenLines.append(line)
                rewrittenLines.append("#EXT-X-KEY:METHOD=AES-128,URI=\"relkey.dat\",IV=0x\(ivHex)")
                insertedKey = true
                continue
            }
            if let mapped = segmentIndexMap[line] {
                rewrittenLines.append(mapped)
            } else {
                rewrittenLines.append(line)
            }
        }

        fileMap["\(originBase)/master.m3u8"] = Data("""
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000
        \(listEntryURL)
        """.utf8)
        fileMap["\(edgeBase)/sub.m3u8"] = Data(rewrittenLines.joined(separator: "\n").utf8)
        fileMap["\(edgeBase)/relkey.dat"] = keyData

        RedirectedHLSStub.lock.withLock {
            RedirectedHLSStub.files = fileMap
            RedirectedHLSStub.redirects = [listEntryURL: URL(string: "\(edgeBase)/sub.m3u8")!]
            RedirectedHLSStub.requests = []
        }
        defer {
            RedirectedHLSStub.lock.withLock {
                RedirectedHLSStub.files = [:]
                RedirectedHLSStub.redirects = [:]
                RedirectedHLSStub.requests = []
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectedHLSStub.self]

        // 1) Verify NestedHTTPInput resolves relkey.dat against finalURL and never caches it
        let directNested = NestedHTTPInput(
            url: URL(string: "\(originBase)/master.m3u8")!,
            headers: [:],
            credential: nil,
            cancellation: CancellationToken(),
            configuration: configuration,
            allowCrossOrigin: true
        )
        var subIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(directNested.open(listEntryURL, output: &subIO, flags: AVIO_FLAG_READ), 0)
        directNested.close(try XCTUnwrap(subIO))
        var keyIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(directNested.open("\(edgeBase)/relkey.dat", output: &keyIO, flags: AVIO_FLAG_READ), 0)
        directNested.close(try XCTUnwrap(keyIO))
        XCTAssertEqual(directNested.cacheEntryCount, 0, "Redirected relative key relkey.dat must never enter HLSSegmentCache")

        RedirectedHLSStub.lock.withLock { RedirectedHLSStub.requests = [] }

        // 2) Full Demuxer(nestedHTTP: true) + VideoDecoder playback across 302 cross-port/cross-dir sub-playlist
        var options = OpenOptions()
        options.nestedHTTP = true
        options.formatHint = "hls"
        options.allowCrossOriginHLS = true
        options.nestedHTTPConfiguration = configuration
        options.headers = [
            "Authorization": "Bearer origin-secret",
            "X-Emby-Token": "emby-secret",
            "Cookie": "sid=secret",
            "Referer": "\(originBase)/web",
        ]

        let demuxer = try Demuxer(url: "\(originBase)/master.m3u8", options: options)
        defer { demuxer.stop() }
        XCTAssertEqual(demuxer.info.videoStreams.first?.codec, "h264")
        let index = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
        let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preferHardware: false)
        decoder.start(); defer { decoder.stop() }
        demuxer.start()

        let deadline = Date().addingTimeInterval(5)
        while decoder.output.peek() == nil, Date() < deadline { usleep(1000) }
        XCTAssertNotNil(decoder.output.peek(), "Demuxer(nestedHTTP: true) must decode frames from 302-redirected sub-playlist with relative key and segments")

        let recorded = RedirectedHLSStub.lock.withLock { RedirectedHLSStub.requests }
        let listPaths = recorded.filter { $0.url.host == "cdn-list.invalid" }.map { $0.url.path }
        let edgePaths = recorded.filter { $0.url.host == "cdn-a.invalid" }.map { $0.url.path }
        XCTAssertEqual(Set(listPaths), ["/entry/sub.m3u8"], "Relative URIs must not be requested against pre-redirect /entry/ path")
        XCTAssertTrue(edgePaths.contains("/edge/v2/sub.m3u8"))
        XCTAssertTrue(edgePaths.contains("/edge/v2/relkey.dat"))
        XCTAssertTrue(edgePaths.contains("/edge/v2/seg0.ts"))

        for req in recorded where req.url.host != "origin.invalid" {
            for key in req.headers.keys {
                XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked \(key) to \(req.url)")
            }
            XCTAssertEqual(req.headers["Referer"], "\(originBase)/web")
        }
    }

    func testRedirectedExtensionlessBOMPlaylistWithRelativeKeyDecodesEndToEndWithoutCachingKey() throws {
        final class RedirectedBOMHLSStub: URLProtocol {
            static let lock = NSLock()
            static var files: [String: Data] = [:]
            static var redirects: [String: URL] = [:]
            static var requests: [(url: URL, headers: [String: String])] = []

            override class func canInit(with request: URLRequest) -> Bool {
                let h = request.url?.host ?? ""
                return ["origin.invalid", "cdn-list.invalid", "cdn-a.invalid"].contains(h)
            }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let url = request.url!
                Self.lock.withLock {
                    Self.requests.append((url, request.allHTTPHeaderFields ?? [:]))
                }
                if let target = Self.lock.withLock({ Self.redirects[url.absoluteString] }) {
                    var next = URLRequest(url: target)
                    next.allHTTPHeaderFields = request.allHTTPHeaderFields
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
                    return
                }
                let body = Self.lock.withLock { Self.files[url.absoluteString] }
                let status = body != nil ? 200 : 404
                let data = body ?? Data()
                let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(data.count)"])!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-bom-hls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        ffmpeg.arguments = [
            "-nostdin", "-loglevel", "error", "-y",
            "-i", root.appendingPathComponent("Samples/Engine/avsync.mp4").path,
            "-t", "2.5", "-c", "copy", "-f", "hls", "-hls_time", "1", "-hls_playlist_type", "vod",
            directory.appendingPathComponent("index.m3u8").path,
        ]
        ffmpeg.standardOutput = FileHandle.nullDevice
        ffmpeg.standardError = FileHandle.nullDevice
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        XCTAssertEqual(ffmpeg.terminationStatus, 0)

        let keyHex = "00112233445566778899aabbccddeeff"
        let ivHex = "0102030405060708090a0b0c0d0e0f10"
        let keyData = Data([0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff])

        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let tsFiles = urls.filter { $0.pathExtension == "ts" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertGreaterThanOrEqual(tsFiles.count, 2)

        let originBase = "https://origin.invalid:4441"
        let listEntryURL = "https://cdn-list.invalid:4442/entry/playlist?id=1"
        let edgeBase = "https://cdn-a.invalid:4443/edge/v2"
        let edgePlaylistURL = "\(edgeBase)/playlist?id=1"

        var fileMap: [String: Data] = [:]
        var segmentIndexMap: [String: String] = [:]
        for (idx, ts) in tsFiles.enumerated() {
            let encURL = directory.appendingPathComponent("enc-seg\(idx).ts")
            let openssl = Process()
            openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
            openssl.arguments = ["aes-128-cbc", "-e", "-in", ts.path, "-out", encURL.path, "-K", keyHex, "-iv", ivHex]
            openssl.standardOutput = FileHandle.nullDevice
            openssl.standardError = FileHandle.nullDevice
            try openssl.run()
            openssl.waitUntilExit()
            XCTAssertEqual(openssl.terminationStatus, 0)
            let relName = "seg\(idx).ts"
            segmentIndexMap[ts.lastPathComponent] = relName
            fileMap["\(edgeBase)/\(relName)"] = try Data(contentsOf: encURL)
        }

        let rawPlaylist = try String(contentsOf: directory.appendingPathComponent("index.m3u8"), encoding: .utf8)
        var rewrittenLines: [String] = []
        var insertedKey = false
        for line in rawPlaylist.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init) {
            if !insertedKey && line.hasPrefix("#EXT-X-TARGETDURATION") {
                rewrittenLines.append(line)
                rewrittenLines.append("#EXT-X-KEY:METHOD=AES-128,URI=\"relkey.dat\",IV=0x\(ivHex)")
                insertedKey = true
                continue
            }
            if let mapped = segmentIndexMap[line] {
                rewrittenLines.append(mapped)
            } else {
                rewrittenLines.append(line)
            }
        }
        let subPlaylistWithBOM = "\u{FEFF}\n  " + rewrittenLines.joined(separator: "\n")

        fileMap["\(originBase)/master.m3u8"] = Data("""
        \u{FEFF}
          #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000
        \(listEntryURL)
        """.utf8)
        fileMap[edgePlaylistURL] = Data(subPlaylistWithBOM.utf8)
        fileMap["\(edgeBase)/relkey.dat"] = keyData

        RedirectedBOMHLSStub.lock.withLock {
            RedirectedBOMHLSStub.files = fileMap
            RedirectedBOMHLSStub.redirects = [listEntryURL: URL(string: edgePlaylistURL)!]
            RedirectedBOMHLSStub.requests = []
        }
        defer {
            RedirectedBOMHLSStub.lock.withLock {
                RedirectedBOMHLSStub.files = [:]
                RedirectedBOMHLSStub.redirects = [:]
                RedirectedBOMHLSStub.requests = []
            }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RedirectedBOMHLSStub.self]

        // 1) Verify NestedHTTPInput strips BOM/leading whitespace and never caches redirected extensionless playlist or relkey.dat
        let directNested = NestedHTTPInput(
            url: URL(string: "\(originBase)/master.m3u8")!,
            headers: [:],
            credential: nil,
            cancellation: CancellationToken(),
            configuration: configuration,
            allowCrossOrigin: true
        )
        var subIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(directNested.open(listEntryURL, output: &subIO, flags: AVIO_FLAG_READ), 0)
        let unwrappedSubIO = try XCTUnwrap(subIO)
        var subBuf = [UInt8](repeating: 0, count: 4096)
        let subRead = unwrappedSubIO.pointee.read_packet!(unwrappedSubIO.pointee.opaque, &subBuf, 4096)
        XCTAssertGreaterThan(subRead, 0)
        let subReturned = String(decoding: Data(subBuf.prefix(Int(subRead))), as: UTF8.self)
        XCTAssertTrue(subReturned.hasPrefix("#EXTM3U"))
        XCTAssertFalse(subReturned.contains("\u{FEFF}"))
        directNested.close(unwrappedSubIO)

        var keyIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(directNested.open("\(edgeBase)/relkey.dat", output: &keyIO, flags: AVIO_FLAG_READ), 0)
        directNested.close(try XCTUnwrap(keyIO))
        XCTAssertEqual(directNested.cacheEntryCount, 0, "Redirected extensionless BOM playlist and relkey.dat must never enter HLSSegmentCache")

        RedirectedBOMHLSStub.lock.withLock { RedirectedBOMHLSStub.requests = [] }

        // 2) Full Demuxer(nestedHTTP: true) + VideoDecoder playback of BOM + leading-whitespace extensionless 302 playlist
        var options = OpenOptions()
        options.nestedHTTP = true
        options.formatHint = "hls"
        options.allowCrossOriginHLS = true
        options.nestedHTTPConfiguration = configuration
        options.headers = [
            "Authorization": "Bearer origin-secret",
            "X-Emby-Token": "emby-secret",
            "Cookie": "sid=secret",
            "Referer": "\(originBase)/web",
        ]

        let demuxer = try Demuxer(url: "\(originBase)/master.m3u8", options: options)
        defer { demuxer.stop() }
        XCTAssertEqual(demuxer.info.videoStreams.first?.codec, "h264")
        let index = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
        let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preferHardware: false)
        decoder.start(); defer { decoder.stop() }
        demuxer.start()

        let deadline = Date().addingTimeInterval(5)
        while decoder.output.peek() == nil, Date() < deadline { usleep(1000) }
        XCTAssertNotNil(decoder.output.peek(), "Demuxer(nestedHTTP: true) must decode frames from 302-redirected BOM extensionless /playlist?id=1")

        let recorded = RedirectedBOMHLSStub.lock.withLock { RedirectedBOMHLSStub.requests }
        let listTargets = recorded.filter { $0.url.host == "cdn-list.invalid" }.map { $0.url.absoluteString }
        let edgePaths = recorded.filter { $0.url.host == "cdn-a.invalid" }.map { $0.url.path }
        XCTAssertEqual(Set(listTargets), [listEntryURL])
        XCTAssertTrue(edgePaths.contains("/edge/v2/playlist"))
        XCTAssertTrue(edgePaths.contains("/edge/v2/relkey.dat"))
        XCTAssertTrue(edgePaths.contains("/edge/v2/seg0.ts"))

        for req in recorded where req.url.host != "origin.invalid" {
            for key in req.headers.keys {
                XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked \(key) to \(req.url)")
            }
            XCTAssertEqual(req.headers["Referer"], "\(originBase)/web")
        }
    }
}
