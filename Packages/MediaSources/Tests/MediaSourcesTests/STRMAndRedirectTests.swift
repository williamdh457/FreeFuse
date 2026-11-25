import Foundation
import Network
import Testing
@testable import MediaSources

private final class RedirectAndSTRMStub: URLProtocol, @unchecked Sendable {
    static let handler = Locked<(@Sendable (URLRequest) throws -> StubReply)?>(nil)
    static let requests = Locked<[URLRequest]>([])

    enum StubReply: Sendable {
        case data(Int, [String: String], Data)
        case redirect(Int, URL)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests.update { $0.append(request) }
        do {
            let handler = try #require(Self.handler.get())
            switch try handler(request) {
            case .data(let status, let headers, let data):
                let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
                client?.urlProtocolDidFinishLoading(self)
            case .redirect(let status, let location):
                var next = URLRequest(url: location)
                next.allHTTPHeaderFields = request.allHTTPHeaderFields
                let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": location.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
            }
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func configuration(_ handler: @escaping @Sendable (URLRequest) throws -> StubReply) -> URLSessionConfiguration {
        Self.handler.set(handler)
        Self.requests.set([])
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [RedirectAndSTRMStub.self]
        return cfg
    }

    static func recordedRequests() -> [URLRequest] {
        requests.get()
    }
}

@Suite("STRM parser and 302 cross-origin security", .serialized)
struct STRMAndRedirectTests {
    @Test func strmParserFormatsAndEncoding() throws {
        // Basic single-line + BOM + CRLF + comments
        let basic = "\u{FEFF}\r\n#EXTM3U\r\n# comment\r\n\r\nhttps://cdn.example/video.mkv\r\nhttps://ignored.example/second.mkv"
        let t1 = try STRMParser.parse(data: Data(basic.utf8))
        #expect(t1.url.absoluteString == "https://cdn.example/video.mkv")
        #expect(t1.headers.isEmpty)
        #expect(t1.allowsCrossOriginRedirects)

        // #EXTVLCOPT + Kodi pipe headers (pipe overrides EXTVLCOPT, '+' preserved)
        let combined = """
        #EXTVLCOPT:http-user-agent=OldUA/1.0
        #EXTVLCOPT:http-referrer=https://old-ref.example/
        #EXTVLCOPT:http-cookie=sid=vlc
        https://cdn.example/v.mkv?sign=a%2Bb|User-Agent=Custom%20UA&Referer=https%3A%2F%2Fpan.example%2F&X-Custom=foo+bar
        """
        let t2 = try STRMParser.parse(text: combined)
        #expect(t2.url.absoluteString == "https://cdn.example/v.mkv?sign=a%2Bb")
        #expect(t2.headers["User-Agent"] == "Custom UA")
        #expect(t2.headers["Referer"] == "https://pan.example/")
        #expect(t2.headers["Cookie"] == "sid=vlc")
        #expect(t2.headers["X-Custom"] == "foo+bar")

        // Unencoded Chinese & spaces in URL
        let chinese = try STRMParser.parse(text: "http://127.0.0.1:5244/d/电影/阿凡达 2009.mkv?token=a%2Bb")
        #expect(chinese.url.host == "127.0.0.1")
        #expect(chinese.url.port == 5244)
        #expect(chinese.url.path == "/d/电影/阿凡达 2009.mkv")
        #expect(chinese.url.query == "token=a%2Bb")

        // UTF-16 BOM support
        let utf16Data = "https://cdn.example/utf16.mp4".data(using: .utf16)!
        let t3 = try STRMParser.parse(data: utf16Data)
        #expect(t3.url.absoluteString == "https://cdn.example/utf16.mp4")
    }

    @Test func strmParserSecurityRejections() throws {
        #expect(throws: STRMError.empty) { try STRMParser.parse(text: "\n# only comment\n  \n") }
        #expect(throws: STRMError.disallowedScheme("file")) { try STRMParser.parse(text: "file:///etc/passwd") }
        #expect(throws: STRMError.disallowedScheme("smb")) { try STRMParser.parse(text: "smb://nas/share/a.mkv") }
        #expect(throws: STRMError.disallowedScheme("javascript")) { try STRMParser.parse(text: "javascript:alert(1)") }
        #expect(throws: STRMError.relativePathNotSupported("/d/a.mkv")) { try STRMParser.parse(text: "/d/a.mkv") }
        #expect(throws: STRMError.relativePathNotSupported("../a.mkv")) { try STRMParser.parse(text: "../a.mkv") }
        #expect(throws: STRMError.relativePathNotSupported("C:\\video\\a.mkv")) { try STRMParser.parse(text: "C:\\video\\a.mkv") }
        #expect(throws: STRMError.embeddedCredentialsNotAllowed) { try STRMParser.parse(text: "https://user:pass@cdn.example/a.mkv") }
        #expect(throws: STRMError.invalidHeader("User-Agent")) { try STRMParser.parse(text: "https://cdn.example/a.mkv|User-Agent=ok%0D%0AX-Evil:%201") }
        #expect(throws: STRMError.invalidHeader("User-Agent")) { try STRMParser.parse(text: "https://cdn.example/a.mkv|User-Agent=bad%0Bval") }
        #expect(throws: STRMError.invalidHeader("User-Agent")) { try STRMParser.parse(text: "https://cdn.example/a.mkv|User-Agent=bad%7Fval") }
        #expect(throws: STRMError.invalidHeader("User-Agent")) { try STRMParser.parse(text: "https://cdn.example/a.mkv|User-Agent=bad%00val") }
        let htabTarget = try STRMParser.parse(text: "https://cdn.example/a.mkv|X-Custom=a%09b")
        #expect(htabTarget.headers["X-Custom"] == "a\tb")
        #expect(throws: STRMError.invalidEncoding) { try STRMParser.parse(data: Data([0xFF, 0xFE, 0x00])) }
        #expect(throws: STRMError.invalidEncoding) { try STRMParser.parse(data: Data([0x80, 0xFF])) }

        let oversized = Data(repeating: 0x41, count: STRMParser.maxFileSize + 1)
        #expect(throws: STRMError.fileTooLarge) { try STRMParser.parse(data: oversized) }
    }

    @Test func mediaFileTypesAndSourceIndexingOptionsBackwardCompatibility() throws {
        #expect(MediaFileTypes.video.contains("strm"))
        let entry = SourceEntry(name: "Test.STRM", isDirectory: false, path: "/Test.STRM")
        #expect(entry.isVideo)

        let legacyJSON = #"{"libraryMode":false,"autoScan":true,"preCacheDetails":true}"#
        let decoded = try JSONDecoder().decode(SourceIndexingOptions.self, from: Data(legacyJSON.utf8))
        #expect(decoded.skipRemoteProbe == false)
        #expect(decoded.showInLibrary == true)

        let opts = SourceIndexingOptions(preCacheDetails: true, skipRemoteProbe: true)
        let roundTrip = try JSONDecoder().decode(SourceIndexingOptions.self, from: JSONEncoder().encode(opts))
        #expect(roundTrip.skipRemoteProbe == true)
    }

    @Test func webdavPlayableAndSTRMSupport() async throws {
        let propfindXML = """
        <?xml version="1.0" encoding="utf-8"?>
        <D:multistatus xmlns:D="DAV:">
          <D:response>
            <D:href>/dav/</D:href>
            <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movie.strm</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>64</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movie.zh.srt</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>12</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
          </D:response>
          <D:response>
            <D:href>/dav/Movie.en.srt</D:href>
            <D:propstat><D:prop><D:resourcetype/><D:getcontentlength>12</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat>
          </D:response>
        </D:multistatus>
        """
        let cfg = RedirectAndSTRMStub.configuration { req in
            if req.httpMethod == "PROPFIND" {
                return .data(207, [:], Data(propfindXML.utf8))
            }
            if req.url?.path == "/dav/Movie.strm" {
                return .data(200, [:], Data("https://cdn.example/stream.mkv|User-Agent=WebDAVSTRM/1.0\n".utf8))
            }
            if req.url?.path == "/dav/Movie.zh.srt" {
                return .data(200, [:], Data("00:00-->01\nH".utf8))
            }
            return .data(404, [:], Data())
        }
        let session = URLSession(configuration: cfg)
        defer { session.invalidateAndCancel() }
        let webdav = WebDAVSource(baseURL: URL(string: "https://nas.example/dav/")!, username: "u", password: "p", authScheme: .basic, session: session)

        let regular = try await webdav.playable(for: SourceEntry(name: "Regular.mkv", isDirectory: false, path: "/Regular.mkv"))
        #expect(regular.allowsCrossOriginRedirects)

        let strmItem = try await webdav.playable(for: SourceEntry(name: "Movie.strm", isDirectory: false, path: "/Movie.strm"))
        #expect(strmItem.url.absoluteString == "https://cdn.example/stream.mkv")
        #expect(strmItem.headers["User-Agent"] == "WebDAVSTRM/1.0")
        #expect(strmItem.allowsCrossOriginRedirects)
        #expect(strmItem.externalSubtitles.count == 1)
        #expect(strmItem.externalSubtitles.first?.isFileURL == true)
        if let subURL = strmItem.externalSubtitles.first {
            try? FileManager.default.removeItem(at: subURL)
        }
    }

    @Test func jellyfinAndEmbyCrossOriginDirectStreamAndTranscodeBoundary() async throws {
        let base = URL(string: "https://media.example/emby")!
        let version = ServerMediaVersion(id: "v1", container: "mkv", bitrate: 10_000_000, height: 1080, videoCodec: "h264", audioCodec: "aac")
        let movie = ServerItem(id: "m1", kind: .movie, title: "Test", versions: [version])

        // 1) Cross-origin HTTPS DirectStreamUrl allowed and strips auth headers
        let cfg1 = RedirectAndSTRMStub.configuration { req in
            if req.url!.path.hasSuffix("PlaybackInfo") {
                return .data(200, [:], Data(#"{"PlaySessionId":"ps1","MediaSources":[{"Id":"v1","SupportsDirectPlay":true,"SupportsDirectStream":true,"DirectStreamUrl":"https://cdn.example/video.mkv?sign=1&api_key=secret"}]}"#.utf8))
            }
            return .data(204, [:], Data())
        }
        let s1 = URLSession(configuration: cfg1)
        defer { s1.invalidateAndCancel() }
        let emby = JellyfinSource(serverURL: base, username: "u", flavor: .emby, accessToken: "secret-tok", userID: "uid", session: s1)
        let playable = try await emby.playable(for: movie, version: version)
        #expect(playable.allowsCrossOriginRedirects)
        let direct = try await emby.negotiatePlayback(for: movie, version: version, options: .init(mode: .automatic))
        #expect(direct.playable.url.absoluteString == "https://cdn.example/video.mkv?sign=1")
        #expect(direct.playable.allowsCrossOriginRedirects)
        #expect(direct.playable.headers.isEmpty)

        // 2) HTTPS -> HTTP downgrade on DirectStreamUrl must be rejected
        let cfg2 = RedirectAndSTRMStub.configuration { _ in
            .data(200, [:], Data(#"{"PlaySessionId":"ps2","MediaSources":[{"Id":"v1","SupportsDirectPlay":true,"DirectStreamUrl":"http://cdn.example/video.mkv"}]}"#.utf8))
        }
        let s2 = URLSession(configuration: cfg2)
        defer { s2.invalidateAndCancel() }
        let emby2 = JellyfinSource(serverURL: base, username: "u", flavor: .emby, accessToken: "secret-tok", userID: "uid", session: s2)
        await #expect(throws: MediaSourceError.self) {
            try await emby2.negotiatePlayback(for: movie, version: version, options: .init(mode: .automatic))
        }
    }

    @Test func downloadManagerRedirectStripsAllAuthHeadersAndAllowsHTTPToHTTPS() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dl-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let cfg = RedirectAndSTRMStub.configuration { req in
            let url = req.url!
            if url.host == "emby.example" {
                return .redirect(302, URL(string: "https://cdn.example/file.mkv")!)
            }
            if url.host == "lan-nas.local" && url.scheme == "http" {
                return .redirect(302, URL(string: "https://cdn-https.example/file.mkv")!)
            }
            if url.host == "downgrade.example" {
                return .redirect(302, URL(string: "http://cdn-plain.example/file.mkv")!)
            }
            return .data(200, ["Content-Length": "4"], Data("data".utf8))
        }
        let mgr = DownloadManager(directory: dir, maxConcurrent: 1, configuration: cfg)

        // Case 1: HTTPS -> HTTPS cross-origin strips all 12 sensitive auth headers, keeps Referer & User-Agent
        let item1 = PlayableItem(
            url: URL(string: "https://emby.example/Videos/1/stream")!,
            headers: [
                "Authorization": "Bearer secret",
                "Proxy-Authorization": "Basic secret",
                "Cookie": "sid=1",
                "Cookie2": "sid2=2",
                "x-emby-token": "t1",
                "X-Emby-Authorization": "t2",
                "X-MediaBrowser-Token": "t3",
                "X-Plex-Token": "t4",
                "X-ZSpace-Token": "t5",
                "X-Api-Key": "t6",
                "Api-Key": "t7",
                "X-Auth-Token": "t8",
                "Referer": "https://emby.example/web",
                "User-Agent": "FreeFuseTest/1.0",
            ],
            allowsCrossOriginRedirects: true
        )
        let id1 = await mgr.enqueue(item1, fileName: "one.mkv")
        let res1 = await mgr.waitUntilFinished(id: id1)
        #expect(res1?.state == .completed)
        let cdnReq = try #require(RedirectAndSTRMStub.recordedRequests().first { $0.url?.host == "cdn.example" })
        for key in (cdnReq.allHTTPHeaderFields ?? [:]).keys {
            #expect(!HTTPHeaderSanitizer.sensitiveAuthHeaderNames.contains(key.lowercased()), "Leaked header: \(key)")
        }
        #expect(cdnReq.value(forHTTPHeaderField: "Referer") == "https://emby.example/web")
        #expect(cdnReq.value(forHTTPHeaderField: "User-Agent") == "FreeFuseTest/1.0")

        // Case 2: HTTP -> HTTPS upgrade cross-origin succeeds
        let item2 = PlayableItem(
            url: URL(string: "http://lan-nas.local:8081/file.mkv")!,
            headers: ["Authorization": "Basic abc"],
            allowsCrossOriginRedirects: true
        )
        let id2 = await mgr.enqueue(item2, fileName: "two.mkv")
        let res2 = await mgr.waitUntilFinished(id: id2)
        #expect(res2?.state == .completed)

        // Case 3: HTTPS -> HTTP downgrade rejected
        let item3 = PlayableItem(
            url: URL(string: "https://downgrade.example/file.mkv")!,
            allowsCrossOriginRedirects: true
        )
        let id3 = await mgr.enqueue(item3, fileName: "three.mkv")
        let res3 = await mgr.waitUntilFinished(id: id3)
        if case .failed = res3?.state {} else {
            Issue.record("Expected HTTPS->HTTP downgrade to fail, got \(String(describing: res3?.state))")
        }
        #expect(RedirectAndSTRMStub.recordedRequests().allSatisfy { $0.url?.host != "cdn-plain.example" })
    }

    @Test func serverStreamURLResolveOmitsTrailingQuestionMarkWhenAllQueriesStripped() throws {
        let base = URL(string: "https://emby.example")!
        let resolved = try ServerStreamURL.resolve("https://cdn.example/video.mkv?api_key=secret&token=tok", base: base, allowCrossOrigin: true)
        #expect(resolved.absoluteString == "https://cdn.example/video.mkv")
    }

    @Test func downloadManagerDualPortSetCookieCrossOriginDoesNotLeakCookie() async throws {
        final class MiniLoopback: @unchecked Sendable {
            let listener: NWListener
            let queue = DispatchQueue(label: "mediasources.test.cookie")
            let lock = NSLock()
            var requests: [[String: String]] = []
            var port: UInt16 = 0
            let handler: @Sendable ([String: String]) -> (Int, [String: String], Data)

            init(handler: @escaping @Sendable ([String: String]) -> (Int, [String: String], Data)) throws {
                self.handler = handler
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let l = try NWListener(using: params, on: .any)
                self.listener = l
                let ready = DispatchSemaphore(value: 0)
                let box = Locked<UInt16>(0)
                l.stateUpdateHandler = { st in
                    if case .ready = st { box.set(l.port?.rawValue ?? 0); ready.signal() }
                    else if case .failed = st { ready.signal() }
                }
                l.newConnectionHandler = { [weak self] conn in self?.serve(conn) }
                l.start(queue: queue)
                _ = ready.wait(timeout: .now() + 5)
                self.port = box.get()
                if self.port == 0 { l.cancel(); throw MediaSourceError.unsupported("bind failed") }
            }
            deinit { listener.cancel() }

            func serve(_ conn: NWConnection) {
                conn.start(queue: queue)
                readLoop(conn, buf: Data())
            }
            func readLoop(_ conn: NWConnection, buf: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, err in
                    guard let self else { conn.cancel(); return }
                    var b = buf; if let data { b.append(data) }
                    if let sep = b.range(of: Data("\r\n\r\n".utf8)) {
                        let text = String(decoding: b[..<sep.lowerBound], as: UTF8.self)
                        var headers: [String: String] = [:]
                        for line in text.components(separatedBy: "\r\n").dropFirst() {
                            if let c = line.firstIndex(of: ":") {
                                headers[line[..<c].trimmingCharacters(in: .whitespaces)] = line[line.index(after: c)...].trimmingCharacters(in: .whitespaces)
                            }
                        }
                        self.lock.withLock { self.requests.append(headers) }
                        let (status, respHeaders, body) = self.handler(headers)
                        var raw = "HTTP/1.1 \(status) \(status == 302 ? "Found" : "OK")\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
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

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dl-cookie-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let p2 = try MiniLoopback { _ in
            (200, ["Content-Type": "application/octet-stream"], Data("payload".utf8))
        }
        let p2Port = p2.port
        let p1 = try MiniLoopback { _ in
            (302, [
                "Location": "http://127.0.0.1:\(p2Port)/file.mkv",
                "Set-Cookie": "leaked_session=TOPSECRET123; Path=/",
            ], Data())
        }

        let mgr = DownloadManager(directory: dir, maxConcurrent: 1)
        let item = PlayableItem(url: URL(string: "http://127.0.0.1:\(p1.port)/start")!, allowsCrossOriginRedirects: true)
        let id = await mgr.enqueue(item, fileName: "cookie-test.mkv")
        let result = await mgr.waitUntilFinished(id: id)
        #expect(result?.state == .completed)

        let p2Reqs = p2.lock.withLock { p2.requests }
        #expect(!p2Reqs.isEmpty)
        for reqHeaders in p2Reqs {
            let cookie = reqHeaders.first { $0.key.lowercased() == "cookie" }?.value
            #expect(cookie == nil, "Set-Cookie from P1 leaked to cross-port P2: \(String(describing: cookie))")
        }
    }

    @Test func webdavSTRMAbortsOversizedBodyAndUsesBoundedL3SubtitleCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-wdav-strm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let largePayload = Data(repeating: 0x41, count: STRMParser.maxFileSize + 8192)
        let subBytes = Data("1\n00:00:01,000 --> 00:00:02,000\nWebDAV STRM Sub\n".utf8)
        let cfg = RedirectAndSTRMStub.configuration { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("big.strm") {
                return .data(200, ["Content-Length": "\(largePayload.count)"], largePayload)
            }
            if path.hasSuffix("good.strm") {
                return .data(200, [:], Data("https://cdn.example/stream/movie.mkv".utf8))
            }
            if path.hasSuffix("good.srt") {
                return .data(200, ["Content-Length": "\(subBytes.count)"], subBytes)
            }
            if req.httpMethod == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/media/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/media/good.strm</D:href><D:propstat><D:prop><D:getcontentlength>36</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/media/good.srt</D:href><D:propstat><D:prop><D:getcontentlength>\(subBytes.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
                return .data(207, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            return .data(404, [:], Data())
        }

        let source = WebDAVSource(
            id: UUID(),
            baseURL: URL(string: "http://127.0.0.1:18080")!,
            session: URLSession(configuration: cfg)
        )
        await #expect(throws: Error.self) {
            _ = try await source.playable(for: SourceEntry(name: "big.strm", isDirectory: false, path: "/media/big.strm"))
        }

        let item = try await source.playable(for: SourceEntry(name: "good.strm", isDirectory: false, path: "/media/good.strm"))
        #expect(item.url.absoluteString == "https://cdn.example/stream/movie.mkv")
        let cachedSub = try #require(item.externalSubtitles.first)
        #expect(cachedSub.path.contains("/FreeFuse/TempCache/subtitles/webdav-strm/"))
        #expect(try Data(contentsOf: cachedSub) == subBytes)
    }
}
