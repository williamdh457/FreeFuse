import CFFmpeg
import CommonCrypto
import Foundation
import XCTest
@testable import FuseCore

private final class NestedFixture: URLProtocol {
    static let lock = NSLock()
    static var requests: [(url: URL, headers: [String: String])] = []
    static var customBodies: [String: Data] = [:]
    static var redirects: [String: URL] = [:]

    override class func canInit(with request: URLRequest) -> Bool {
        let h = request.url?.host ?? ""
        return h == "hls.invalid" || h == "cdn1.invalid" || h == "cdn2.invalid"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.lock.withLock { Self.requests.append((url, request.allHTTPHeaderFields ?? [:])) }
        if let target = Self.lock.withLock({ Self.redirects[url.absoluteString] }) {
            var next = URLRequest(url: target)
            next.allHTTPHeaderFields = request.allHTTPHeaderFields
            let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
            return
        }
        let data = Self.lock.withLock { Self.customBodies[url.absoluteString] } ?? Data("0123456789".utf8)
        let length = url.path.contains("oversized") ? 5 << 20 : data.count
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "\(length)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class NestedHTTPInputTests: XCTestCase {
    private func input(
        _ token: CancellationToken = .init(),
        allowCrossOrigin: Bool = false,
        streamingCache: StreamingCacheConfiguration = .memoryOnly
    ) -> NestedHTTPInput {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NestedFixture.self]
        return NestedHTTPInput(
            url: URL(string: "https://hls.invalid/root.m3u8")!,
            headers: [
                "Authorization": "Bearer fixture",
                "Cookie": "sid=secret",
                "X-Emby-Token": "emby-secret",
                "X-Plex-Token": "plex-secret",
                "X-ZSpace-Token": "zspace-secret",
                "Referer": "https://hls.invalid/player",
            ],
            credential: URLCredential(user: "u", password: "p", persistence: .forSession),
            cancellation: token,
            configuration: config,
            allowCrossOrigin: allowCrossOrigin,
            streamingCache: streamingCache
        )
    }

    func testOriginGuardNormalizesPortsAndRejectsCredentialInjection() {
        let root = URL(string: "https://hls.invalid/root.m3u8")!
        XCTAssertTrue(NestedHTTPInput.sameOrigin(root, URL(string: "https://HLS.invalid:443/segment.ts")!))
        for candidate in ["http://hls.invalid/segment.ts", "https://hls.invalid:444/segment.ts", "https://other.invalid/a", "https://user:pass@hls.invalid/a", "file:///tmp/a", "crypto+https://hls.invalid/a"] {
            XCTAssertFalse(NestedHTTPInput.sameOrigin(root, URL(string: candidate)!))
        }
        let strict = input(allowCrossOrigin: false); var io: UnsafeMutablePointer<AVIOContext>?
        XCTAssertLessThan(strict.open("https://other.invalid/segment.ts", output: &io, flags: AVIO_FLAG_READ), 0)
        XCTAssertNil(io)
    }

    func testControlledCrossOriginStripsAuthHeadersAndBlocksDowngradeOrPrivilegedSchemes() throws {
        NestedFixture.lock.withLock { NestedFixture.requests = []; NestedFixture.customBodies = [:] }
        let reader = input(allowCrossOrigin: true)
        var io: UnsafeMutablePointer<AVIOContext>?

        // Allows cross-origin HTTPS CDN and strips all sensitive auth headers while preserving Referer
        XCTAssertEqual(reader.open("https://cdn1.invalid/seg0.ts", output: &io, flags: AVIO_FLAG_READ), 0)
        let unwrapped = try XCTUnwrap(io)
        reader.close(unwrapped)

        let req = try XCTUnwrap(NestedFixture.lock.withLock { NestedFixture.requests.first { $0.url.host == "cdn1.invalid" } })
        for key in req.headers.keys {
            XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked header to CDN: \(key)")
        }
        XCTAssertEqual(req.headers["Referer"], "https://hls.invalid/player")

        // Blocks HTTPS -> HTTP downgrade, file://, crypto+file://, crypto+ without key, and user:pass@
        for forbidden in [
            "http://cdn1.invalid/seg0.ts",
            "file:///etc/passwd",
            "crypto+file:///etc/passwd",
            "crypto+https://cdn1.invalid/seg0.ts",
            "https://u:p@cdn1.invalid/seg0.ts",
        ] {
            var badIO: UnsafeMutablePointer<AVIOContext>?
            XCTAssertLessThan(reader.open(forbidden, output: &badIO, flags: AVIO_FLAG_READ), 0, "Should reject \(forbidden)")
            XCTAssertNil(badIO)
        }

        // Blocks crypto+ downgrade & crypto+ cross-origin when allowCrossOrigin is false even with valid key
        let keyHex = "00112233445566778899aabbccddeeff"
        let ivHex = "0102030405060708090a0b0c0d0e0f10"
        var validDict: OpaquePointer?
        av_dict_set(&validDict, "key", keyHex, 0)
        av_dict_set(&validDict, "iv", ivHex, 0)
        defer { av_dict_free(&validDict) }

        var downgradeCryptoIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertLessThan(reader.open("crypto+http://cdn1.invalid/seg0.ts", output: &downgradeCryptoIO, flags: AVIO_FLAG_READ, options: validDict), 0)
        XCTAssertNil(downgradeCryptoIO)

        let strict = input(allowCrossOrigin: false)
        var strictCryptoIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertLessThan(strict.open("crypto+https://cdn1.invalid/seg0.ts", output: &strictCryptoIO, flags: AVIO_FLAG_READ, options: validDict), 0)
        XCTAssertNil(strictCryptoIO)

        // Allows valid AES-128 crypto+https:// same-origin and cross-origin (with auth stripping & zero-IV fallback)
        func encryptAES128CBC(_ plain: Data, keyHex: String, ivBytes: [UInt8]) -> Data {
            let keyBytes = stride(from: 0, to: 32, by: 2).map {
                let s = keyHex.index(keyHex.startIndex, offsetBy: $0)
                let e = keyHex.index(s, offsetBy: 2)
                return UInt8(keyHex[s..<e], radix: 16)!
            }
            var out = Data(count: plain.count + kCCBlockSizeAES128)
            var outLen = 0
            let cap = out.count
            let st = out.withUnsafeMutableBytes { ob in
                plain.withUnsafeBytes { ib in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                            keyBytes, 16, ivBytes, ib.baseAddress, plain.count, ob.baseAddress, cap, &outLen)
                }
            }
            XCTAssertEqual(st, CCCryptorStatus(kCCSuccess))
            out.removeSubrange(outLen..<out.count)
            return out
        }

        let plainSame = Data("same-origin-aes128-segment-payload".utf8)
        let plainCross = Data("cross-origin-aes128-segment-payload".utf8)
        let ivBytes: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]
        let zeroIV = [UInt8](repeating: 0, count: 16)
        NestedFixture.lock.withLock {
            NestedFixture.requests = []
            NestedFixture.customBodies["https://hls.invalid/enc-same.ts"] = encryptAES128CBC(plainSame, keyHex: keyHex, ivBytes: zeroIV)
            NestedFixture.customBodies["https://cdn1.invalid/enc-cross.ts"] = encryptAES128CBC(plainCross, keyHex: keyHex, ivBytes: ivBytes)
        }

        var keyOnlyDict: OpaquePointer?
        av_dict_set(&keyOnlyDict, "key", keyHex, 0)
        defer { av_dict_free(&keyOnlyDict) }

        var sameCryptoIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(reader.open("crypto+https://hls.invalid/enc-same.ts", output: &sameCryptoIO, flags: AVIO_FLAG_READ, options: keyOnlyDict), 0)
        let unwrappedSame = try XCTUnwrap(sameCryptoIO)
        var bufSame = [UInt8](repeating: 0, count: 64)
        let nSame = unwrappedSame.pointee.read_packet!(unwrappedSame.pointee.opaque, &bufSame, 64)
        XCTAssertEqual(Data(bufSame.prefix(Int(nSame))), plainSame)
        reader.close(unwrappedSame)

        var crossCryptoIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(reader.open("crypto+https://cdn1.invalid/enc-cross.ts", output: &crossCryptoIO, flags: AVIO_FLAG_READ, options: validDict), 0)
        let unwrappedCross = try XCTUnwrap(crossCryptoIO)
        var bufCross = [UInt8](repeating: 0, count: 64)
        let nCross = unwrappedCross.pointee.read_packet!(unwrappedCross.pointee.opaque, &bufCross, 64)
        XCTAssertEqual(Data(bufCross.prefix(Int(nCross))), plainCross)
        reader.close(unwrappedCross)

        let crossReq = try XCTUnwrap(NestedFixture.lock.withLock { NestedFixture.requests.first { $0.url.path == "/enc-cross.ts" } })
        for key in crossReq.headers.keys {
            XCTAssertFalse(HTTPHeaderSanitizer.sensitiveHeaderNames.contains(key.lowercased()), "Leaked header on crypto+ CDN: \(key)")
        }
        XCTAssertEqual(crossReq.headers["Referer"], "https://hls.invalid/player")
    }

    func testHLSSegmentCacheLRUAndNeverCachesManifestOrKey() throws {
        let segSize = 400 << 10
        let s1 = "https://cdn1.invalid/s1.ts"
        let s2 = "https://cdn1.invalid/s2.ts"
        let s3 = "https://cdn2.invalid/s3.ts"
        let m3u8 = "https://hls.invalid/sub.m3u8"
        let keyURL = "https://hls.invalid/enc.key"
        let nonKeyNamedKeyURL = "https://hls.invalid/drm/12345.dat"

        NestedFixture.lock.withLock {
            NestedFixture.requests = []
            NestedFixture.customBodies = [
                s1: Data(repeating: 0x11, count: segSize),
                s2: Data(repeating: 0x22, count: segSize),
                s3: Data(repeating: 0x33, count: segSize),
                m3u8: Data("#EXTM3U\n#EXTINF:1.0,\ns1.ts\n".utf8),
                keyURL: Data(repeating: 0xAA, count: 16),
                nonKeyNamedKeyURL: Data(repeating: 0xBB, count: 16),
            ]
        }

        let reader = input(allowCrossOrigin: true, streamingCache: .init(mode: .memoryOnly, memoryMB: 1))
        func openAndClose(_ url: String) throws {
            var io: UnsafeMutablePointer<AVIOContext>?
            XCTAssertEqual(reader.open(url, output: &io, flags: AVIO_FLAG_READ), 0)
            reader.close(try XCTUnwrap(io))
        }

        try openAndClose(s1)
        try openAndClose(s2)
        try openAndClose(s3) // 3 * 400 KiB > 1 MiB -> evicts s1
        XCTAssertLessThanOrEqual(reader.cacheMemoryBytes, 1 << 20)
        XCTAssertEqual(reader.cacheEntryCount, 2)

        // s3 hits cache (no extra network request)
        let beforeHit = NestedFixture.lock.withLock { NestedFixture.requests.count }
        try openAndClose(s3)
        let afterHit = NestedFixture.lock.withLock { NestedFixture.requests.count }
        XCTAssertEqual(afterHit, beforeHit)

        // Manifest and keys (both .key and arbitrary-extension small keys like /drm/12345.dat) must never be cached
        try openAndClose(m3u8)
        try openAndClose(m3u8)
        try openAndClose(keyURL)
        try openAndClose(keyURL)
        try openAndClose(nonKeyNamedKeyURL)
        try openAndClose(nonKeyNamedKeyURL)
        let m3u8Reqs = NestedFixture.lock.withLock { NestedFixture.requests.filter { $0.url.absoluteString == m3u8 }.count }
        let keyReqs = NestedFixture.lock.withLock { NestedFixture.requests.filter { $0.url.absoluteString == keyURL }.count }
        let datKeyReqs = NestedFixture.lock.withLock { NestedFixture.requests.filter { $0.url.absoluteString == nonKeyNamedKeyURL }.count }
        XCTAssertEqual(m3u8Reqs, 2)
        XCTAssertEqual(keyReqs, 2)
        XCTAssertEqual(datKeyReqs, 2)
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

    func testExtensionlessManifestDetectsEXTM3UAndNeverCachesKey() throws {
        let playlistURL = "https://hls.invalid/playlist?id=1"
        let keyURL = "https://cdn1.invalid/drm/token/999.dat"
        let key300B = Data(repeating: 0x5A, count: 300)
        let playlistBody = "\u{FEFF}\n  #EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-KEY:METHOD=AES-128,URI=\"\(keyURL)\"\n#EXTINF:1.0,\nhttps://cdn1.invalid/seg0.ts\n"

        NestedFixture.lock.withLock {
            NestedFixture.requests = []
            NestedFixture.redirects = [:]
            NestedFixture.customBodies = [
                playlistURL: Data(playlistBody.utf8),
                keyURL: key300B,
            ]
        }
        defer { NestedFixture.lock.withLock { NestedFixture.requests = []; NestedFixture.customBodies = [:]; NestedFixture.redirects = [:] } }

        let reader = input(allowCrossOrigin: true, streamingCache: .init(mode: .memoryOnly, memoryMB: 1))
        func openReadAllAndClose(_ url: String) throws -> Data {
            var io: UnsafeMutablePointer<AVIOContext>?
            XCTAssertEqual(reader.open(url, output: &io, flags: AVIO_FLAG_READ), 0)
            let unwrapped = try XCTUnwrap(io)
            defer { reader.close(unwrapped) }
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = unwrapped.pointee.read_packet!(unwrapped.pointee.opaque, &buf, 4096)
                if n <= 0 { break }
                out.append(contentsOf: buf.prefix(Int(n)))
            }
            return out
        }

        let firstManifestData = try openReadAllAndClose(playlistURL)
        let firstManifestText = String(decoding: firstManifestData, as: UTF8.self)
        XCTAssertTrue(firstManifestText.hasPrefix("#EXTM3U"), "Extensionless manifest must strip BOM and leading whitespace before FFmpeg sees it")
        XCTAssertFalse(firstManifestText.hasPrefix("\u{FEFF}"))
        _ = try openReadAllAndClose(playlistURL)
        _ = try openReadAllAndClose(keyURL)
        _ = try openReadAllAndClose(keyURL)

        XCTAssertEqual(reader.cacheEntryCount, 0, "Neither extensionless #EXTM3U manifest nor 300B non-.key key URI may enter HLSSegmentCache")
        let playlistReqs = NestedFixture.lock.withLock { NestedFixture.requests.filter { $0.url.absoluteString == playlistURL }.count }
        let keyReqs = NestedFixture.lock.withLock { NestedFixture.requests.filter { $0.url.absoluteString == keyURL }.count }
        XCTAssertEqual(playlistReqs, 2)
        XCTAssertEqual(keyReqs, 2)
    }

    func testRedirectedManifestCapturesFinalURLAndRewritesRelativeURIs() throws {
        let entryURL = URL(string: "https://hls.invalid/entry/sub.m3u8")!
        let finalURL = URL(string: "https://cdn1.invalid/edge/v2/sub.m3u8")!
        let resolvedKeyURL = "https://cdn1.invalid/edge/v2/relkey.dat"
        let subPlaylist = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="g",NAME="en",URI="audio/a.m3u8"
        #EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=120000,URI="iframe/index.m3u8"
        #EXT-X-MAP:URI="init.mp4"
        #EXT-X-KEY:METHOD=AES-128,URI="relkey.dat",IV=0x0102030405060708090a0b0c0d0e0f10
        #EXTINF:1.0,
        seg0.ts
        #EXTINF:1.0,
        https://cdn2.invalid/abs.ts
        #EXT-X-ENDLIST
        """

        NestedFixture.lock.withLock {
            NestedFixture.requests = []
            NestedFixture.redirects = [entryURL.absoluteString: finalURL]
            NestedFixture.customBodies = [
                finalURL.absoluteString: Data(subPlaylist.utf8),
                resolvedKeyURL: Data(repeating: 0x3C, count: 300),
            ]
        }
        defer { NestedFixture.lock.withLock { NestedFixture.requests = []; NestedFixture.customBodies = [:]; NestedFixture.redirects = [:] } }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [NestedFixture.self]
        let readerResult = try HTTPResourceReader.readWithFinalURL(
            url: entryURL,
            limit: 4 << 20,
            configuration: config,
            allowCrossOriginRedirects: true
        )
        XCTAssertEqual(readerResult.finalURL, finalURL)
        XCTAssertEqual(readerResult.data, Data(subPlaylist.utf8))

        let nested = input(allowCrossOrigin: true, streamingCache: .init(mode: .memoryOnly, memoryMB: 1))
        var io: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(nested.open(entryURL.absoluteString, output: &io, flags: AVIO_FLAG_READ), 0)
        let unwrappedIO = try XCTUnwrap(io)
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = unwrappedIO.pointee.read_packet!(unwrappedIO.pointee.opaque, &buf, 4096)
        XCTAssertGreaterThan(n, 0)
        let rewritten = String(decoding: Data(buf.prefix(Int(n))), as: UTF8.self)
        nested.close(unwrappedIO)

        XCTAssertTrue(rewritten.hasPrefix("#EXTM3U"))
        XCTAssertTrue(rewritten.contains("URI=\"https://cdn1.invalid/edge/v2/audio/a.m3u8\""))
        XCTAssertTrue(rewritten.contains("URI=\"https://cdn1.invalid/edge/v2/iframe/index.m3u8\""))
        XCTAssertTrue(rewritten.contains("URI=\"https://cdn1.invalid/edge/v2/init.mp4\""))
        XCTAssertTrue(rewritten.contains("URI=\"https://cdn1.invalid/edge/v2/relkey.dat\""))
        XCTAssertTrue(rewritten.contains("\nhttps://cdn1.invalid/edge/v2/seg0.ts\n"))
        XCTAssertTrue(rewritten.contains("\nhttps://cdn2.invalid/abs.ts\n"))

        // Opening the resolved 300B key must not enter HLSSegmentCache
        var keyIO: UnsafeMutablePointer<AVIOContext>?
        XCTAssertEqual(nested.open(resolvedKeyURL, output: &keyIO, flags: AVIO_FLAG_READ), 0)
        nested.close(try XCTUnwrap(keyIO))
        XCTAssertEqual(nested.cacheEntryCount, 0)
    }

    func testStripsUTF8BOMAndLeadingWhitespaceAcrossRedirectModes() throws {
        let plainM3U8 = "https://hls.invalid/bom.m3u8"
        let redirRelEntry = "https://hls.invalid/entry/bom-rel.m3u8"
        let redirRelFinal = URL(string: "https://cdn1.invalid/edge/bom-rel.m3u8")!
        let redirAbsEntry = "https://hls.invalid/entry/playlist?id=abs"
        let redirAbsFinal = URL(string: "https://cdn1.invalid/edge/playlist?id=abs")!

        let plainBody = "\u{FEFF}\r\n \t#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1.0,\nseg0.ts\n#EXT-X-ENDLIST\n"
        let redirRelBody = "\u{FEFF}\n  #EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-KEY:METHOD=AES-128,URI=\"relkey.dat\"\n#EXTINF:1.0,\nseg0.ts\n#EXT-X-ENDLIST\n"
        let redirAbsBody = "\u{FEFF}\n  #EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:1.0,\nhttps://cdn2.invalid/seg0.ts\n#EXT-X-ENDLIST\n"

        NestedFixture.lock.withLock {
            NestedFixture.requests = []
            NestedFixture.redirects = [
                redirRelEntry: redirRelFinal,
                redirAbsEntry: redirAbsFinal,
            ]
            NestedFixture.customBodies = [
                plainM3U8: Data(plainBody.utf8),
                redirRelFinal.absoluteString: Data(redirRelBody.utf8),
                redirAbsFinal.absoluteString: Data(redirAbsBody.utf8),
            ]
        }
        defer { NestedFixture.lock.withLock { NestedFixture.requests = []; NestedFixture.customBodies = [:]; NestedFixture.redirects = [:] } }

        let nested = input(allowCrossOrigin: true, streamingCache: .init(mode: .memoryOnly, memoryMB: 1))
        func readText(_ url: String) throws -> String {
            var io: UnsafeMutablePointer<AVIOContext>?
            XCTAssertEqual(nested.open(url, output: &io, flags: AVIO_FLAG_READ), 0)
            let unwrapped = try XCTUnwrap(io)
            defer { nested.close(unwrapped) }
            var out = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = unwrapped.pointee.read_packet!(unwrapped.pointee.opaque, &buf, 4096)
                if n <= 0 { break }
                out.append(contentsOf: buf.prefix(Int(n)))
            }
            return String(decoding: out, as: UTF8.self)
        }

        let plainText = try readText(plainM3U8)
        XCTAssertTrue(plainText.hasPrefix("#EXTM3U"))
        XCTAssertFalse(plainText.contains("\u{FEFF}"))

        let redirRelText = try readText(redirRelEntry)
        XCTAssertTrue(redirRelText.hasPrefix("#EXTM3U"))
        XCTAssertFalse(redirRelText.contains("\u{FEFF}"))
        XCTAssertTrue(redirRelText.contains("URI=\"https://cdn1.invalid/edge/relkey.dat\""))
        XCTAssertTrue(redirRelText.contains("\nhttps://cdn1.invalid/edge/seg0.ts\n"))

        let redirAbsText = try readText(redirAbsEntry)
        XCTAssertTrue(redirAbsText.hasPrefix("#EXTM3U"))
        XCTAssertFalse(redirAbsText.contains("\u{FEFF}"))
        XCTAssertEqual(nested.cacheEntryCount, 0)
    }
}
