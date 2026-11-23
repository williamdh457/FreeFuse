import Foundation
import Testing
@testable import MediaSources

private final class ChinaServerStub: URLProtocol, @unchecked Sendable {
    static let handler = Locked<(@Sendable (URLRequest) throws -> (Int, String))?>(nil)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let handler = try #require(Self.handler.get())
            let (code, body) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    override func stopLoading() {}

    static func session(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, String)) -> URLSession {
        Self.handler.set(handler)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [Self.self]
        return URLSession(configuration: cfg)
    }
}

@Suite("China NAS servers (FnOS & ZSpace)", .serialized)
struct ChinaServerTests {
    @Test func sourceRegistryResolvesFnOSAndZSpace() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "test.freefuse.china.server.\(UUID())")
        defer { try? keys.deleteEverything() }

        let fnosCfg = SourceConfiguration.fnos(URL(string: "http://192.168.1.20:5666")!, username: "alice")
        let zspaceCfg = SourceConfiguration.zspace(URL(string: "http://192.168.1.30:5055")!, username: "bob")
        #expect(fnosCfg.kind == .fnos && fnosCfg.kind.isMediaServer)
        #expect(zspaceCfg.kind == .zspace && zspaceCfg.kind.isMediaServer)

        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        try await registry.add(fnosCfg, password: "fnos-secret-password")
        try await registry.add(zspaceCfg, password: "zspace-secret-password")

        let jsonText = try String(contentsOf: dir.appendingPathComponent("sources.json"), encoding: .utf8)
        #expect(!jsonText.contains("secret-password"))

        let fnosServer = try await registry.server(for: fnosCfg.id)
        let zspaceServer = try await registry.server(for: zspaceCfg.id)
        #expect(fnosServer is FnOSClient)
        #expect(zspaceServer is ZSpaceClient)
    }

    @Test func fnosClientFlow() async throws {
        let keys = KeychainStore(service: "test.freefuse.fnos.\(UUID())")
        defer { try? keys.deleteEverything() }
        let sourceID = UUID()
        let events = Locked<[String]>([])

        let session = ChinaServerStub.session { req in
            let path = req.url!.path
            switch path {
            case "/v/api/v1/login":
                events.update { $0.append("login") }
                return (200, #"{"code":0,"data":{"token":"fnos-tok-123","uid":"u1"}}"#)
            case "/v/api/v1/mediadb/list":
                #expect(req.value(forHTTPHeaderField: "Authorization") == "fnos-tok-123")
                return (200, #"{"code":0,"data":[{"guid":"lib1","name":"剧集","type":"tv"}]}"#)
            case "/v/api/v1/item/list":
                #expect(req.value(forHTTPHeaderField: "Authorization") == "fnos-tok-123")
                return (200, #"{"code":0,"data":{"list":[{"guid":"show1","title":"三体","type":"tv","year":2023}]}}"#)
            case "/v/api/v1/episode/list":
                return (200, #"{"code":0,"data":[{"guid":"ep1","title":"第1集","type":"episode","episode_number":1,"season_number":1,"duration":2700}]}"#)
            case "/v/api/v1/item/detail":
                return (200, #"{"code":0,"data":{"guid":"ep1","title":"第1集","type":"episode","ts":120,"intro_start":10,"intro_end":90,"duration":2700,"media_list":[{"guid":"m1","name":"4K HEVC","container":"mkv","height":2160,"video_codec":"hevc"}]}}"#)
            case "/v/api/v1/play/info":
                return (200, #"{"code":0,"data":{"direct_url":"/v/api/v1/stream/m1"}}"#)
            case "/v/api/v1/play/record":
                events.update { $0.append("progress") }
                return (200, #"{"code":0}"#)
            case "/v/api/v1/item/watched":
                events.update { $0.append("watched") }
                return (200, #"{"code":0}"#)
            default:
                return (404, "{}")
            }
        }
        defer { session.invalidateAndCancel() }

        let client = FnOSClient(
            id: sourceID,
            serverURL: URL(string: "http://nas.local:5666")!,
            username: "alice",
            password: "pw",
            keychain: keys,
            session: session
        )
        let libs = try await client.libraries()
        #expect(libs.count == 1 && libs[0].name == "剧集" && libs[0].kind == .shows)
        let items = try await client.items(libraryID: "lib1", page: 1)
        #expect(items.first?.id == "show1" && items.first?.kind == .show)
        let eps = try await client.episodes(seriesID: "show1", season: 1)
        #expect(eps.first?.id == "ep1" && eps.first?.episodeNumber == 1)

        let playbackSession = try await client.playback(itemID: "ep1")
        #expect(playbackSession.playable.url.absoluteString == "http://nas.local:5666/v/api/v1/stream/m1")
        #expect(playbackSession.playable.headers["Authorization"] == "fnos-tok-123")
        #expect(playbackSession.playable.resumePosition == 120)

        let segs = try await client.segments(itemID: "ep1")
        #expect(segs.count == 1 && segs[0].kind == .intro && segs[0].end == 90)

        try await client.reportProgress(itemID: "ep1", position: 300, duration: 2700, paused: false)
        try await client.markWatched(itemID: "ep1", watched: true)

        #expect(try keys.session(for: sourceID)?.token == "fnos-tok-123")
        #expect(events.get() == ["login", "progress", "watched"])
    }

    @Test func zspaceClientFlow() async throws {
        let keys = KeychainStore(service: "test.freefuse.zspace.\(UUID())")
        defer { try? keys.deleteEverything() }
        let sourceID = UUID()
        let events = Locked<[String]>([])

        let session = ChinaServerStub.session { req in
            let path = req.url!.path
            switch path {
            case "/zspace/api/login":
                events.update { $0.append("login") }
                return (200, #"{"code":0,"data":{"token":"zs-tok-456","userId":"z1"}}"#)
            case "/zspace/api/movie/libraries":
                #expect(req.value(forHTTPHeaderField: "X-ZSpace-Token") == "zs-tok-456")
                return (200, #"{"code":0,"data":[{"id":"zlib1","name":"电影","type":"movies"}]}"#)
            case "/zspace/api/movie/list":
                return (200, #"{"code":0,"data":{"list":[{"id":"mov1","title":"流浪地球","type":"movie","year":2019}]}}"#)
            case "/zspace/api/movie/episodes":
                return (200, #"{"code":0,"data":[{"id":"zep1","title":"EP1","type":"episode","episodeNumber":1,"seasonNumber":1}]}"#)
            case "/zspace/api/movie/detail":
                return (200, #"{"code":0,"data":{"id":"mov1","title":"流浪地球","type":"movie","position":45,"files":[{"id":"zf1","name":"1080p","container":"mp4","height":1080,"videoCodec":"h264"}]}}"#)
            case "/zspace/api/movie/play":
                return (200, #"{"code":0,"data":{"url":"/zspace/api/movie/stream/zf1"}}"#)
            case "/zspace/api/movie/progress":
                events.update { $0.append("progress") }
                return (200, #"{"code":0}"#)
            case "/zspace/api/movie/watched":
                events.update { $0.append("watched") }
                return (200, #"{"code":0}"#)
            default:
                return (404, "{}")
            }
        }
        defer { session.invalidateAndCancel() }

        let client = ZSpaceClient(
            id: sourceID,
            serverURL: URL(string: "http://zspace.local:5055")!,
            username: "bob",
            password: "pw",
            keychain: keys,
            session: session
        )
        let libs = try await client.libraries()
        #expect(libs.count == 1 && libs[0].name == "电影" && libs[0].kind == .movies)
        let items = try await client.items(libraryID: "zlib1", page: 1)
        #expect(items.first?.id == "mov1" && items.first?.year == 2019)
        let eps = try await client.episodes(seriesID: "show1", season: 1)
        #expect(eps.first?.id == "zep1")

        let playbackSession = try await client.playback(itemID: "mov1")
        #expect(playbackSession.playable.url.absoluteString == "http://zspace.local:5055/zspace/api/movie/stream/zf1")
        #expect(playbackSession.playable.headers["X-ZSpace-Token"] == "zs-tok-456")
        #expect(playbackSession.playable.resumePosition == 45)

        try await client.reportProgress(itemID: "mov1", position: 600, duration: 7500, paused: true)
        try await client.markWatched(itemID: "mov1", watched: true)

        #expect(try keys.session(for: sourceID)?.token == "zs-tok-456")
        #expect(events.get() == ["login", "progress", "watched"])
    }

    @Test func shortPageContinuationAndMalformedRejection() async throws {
        let keys = KeychainStore(service: "test.freefuse.nas.paging.\(UUID())")
        defer { try? keys.deleteEverything() }

        let fnosSession = ChinaServerStub.session { req in
            let path = req.url!.path
            if path == "/v/api/v1/item/list" {
                let bodyData: Data? = req.httpBody ?? req.httpBodyStream.map { stream in
                    stream.open(); defer { stream.close() }
                    var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: buf.count)
                        if n <= 0 { break }
                        data.append(buf, count: n)
                    }
                    return data
                }
                let body = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                let page = body["page"] as? Int ?? 1
                switch page {
                case 1:
                    // Server caps page size to 2 even when limit=10; total=5 means more remain.
                    return (200, #"{"code":0,"data":{"total":5,"list":[{"guid":"m1","title":"Movie 1","type":"movie"},{"guid":"m2","title":"Movie 2","type":"movie"}]}}"#)
                case 2:
                    return (200, #"{"code":0,"data":{"total":5,"list":[{"guid":"m3","title":"Movie 3","type":"movie"},{"guid":"m4","title":"Movie 4","type":"movie"}]}}"#)
                default:
                    return (200, #"{"code":0,"data":{"total":5,"list":[{"guid":"m5","title":"Movie 5","type":"movie"}]}}"#)
                }
            }
            return (404, "{}")
        }
        let fnos = FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", accessToken: "t", keychain: keys, session: fnosSession)
        let lib = ServerLibraryInfo(id: "lib1", name: "Movies", kind: .movies)

        var collected: [ServerItem] = []
        var offset = 0
        while true {
            let page = try await fnos.itemsPage(in: lib, offset: offset, limit: 10)
            collected += page.items
            if page.isComplete { break }
            offset = try #require(page.nextOffset)
        }
        fnosSession.invalidateAndCancel()
        #expect(collected.map(\.id) == ["m1", "m2", "m3", "m4", "m5"])

        // Unknown envelope must throw decoding error instead of returning [].
        let badEnvelopeSession = ChinaServerStub.session { _ in (200, #"{"code":0,"data":{"unexpected":true}}"#) }
        let fnosBadEnv = FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", accessToken: "t", session: badEnvelopeSession)
        await #expect(throws: MediaSourceError.self) { _ = try await fnosBadEnv.itemsPage(in: lib, offset: 0, limit: 10) }
        badEnvelopeSession.invalidateAndCancel()

        // Non-empty array with malformed row must throw instead of silently dropping rows.
        let badRowSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"list":[{"id":"ok","title":"Valid"},{"broken":true}]}}"#)
        }
        let zspaceBadRow = ZSpaceClient(serverURL: URL(string: "http://zspace.local:5055")!, username: "u", accessToken: "t", session: badRowSession)
        await #expect(throws: MediaSourceError.self) { _ = try await zspaceBadRow.itemsPage(in: lib, offset: 0, limit: 10) }
        badRowSession.invalidateAndCancel()
    }

    @Test func concurrent401AndBusinessAuthCoalescesLogin() async throws {
        let keys = KeychainStore(service: "test.freefuse.nas.coalesce.\(UUID())")
        defer { try? keys.deleteEverything() }
        let loginCalls = Locked(0)

        let session = ChinaServerStub.session { req in
            let path = req.url!.path
            if path == "/v/api/v1/login" {
                let n = loginCalls.update { $0 += 1; return $0 }
                return (200, #"{"code":0,"data":{"token":"fresh-tok-\#(n)","uid":"u1"}}"#)
            }
            if path == "/v/api/v1/mediadb/list" {
                let auth = req.value(forHTTPHeaderField: "Authorization")
                if auth == "stale-tok" {
                    return (401, #"{"code":401}"#)
                }
                if auth == "biz-stale" {
                    // HTTP 200 with business auth error code 401.
                    return (200, #"{"code":401,"msg":"token expired"}"#)
                }
                return (200, #"{"code":0,"data":[{"guid":"lib1","name":"Movies","type":"movies"}]}"#)
            }
            return (404, "{}")
        }
        defer { session.invalidateAndCancel() }

        let client = FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", password: "pw", accessToken: "stale-tok", keychain: keys, session: session)
        try await withThrowingTaskGroup(of: [ServerLibraryInfo].self) { group in
            for _ in 0..<5 {
                group.addTask { try await client.libraries() }
            }
            for try await libs in group {
                #expect(libs.count == 1)
            }
        }
        #expect(loginCalls.get() == 1)

        // HTTP 200 business-auth error code also retries once and succeeds.
        let bizClient = FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", password: "pw", accessToken: "biz-stale", keychain: keys, session: session)
        let libs = try await bizClient.libraries()
        #expect(libs.count == 1)
        #expect(loginCalls.get() == 2)
    }

    @Test func missingPlayURLThrowsAndM3U8RoutesToHLS() async throws {
        let missingSession = ChinaServerStub.session { _ in (200, #"{"code":0,"data":{}}"#) }
        let fnosMissing = FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", accessToken: "t", session: missingSession)
        let item = ServerItem(id: "m1", kind: .movie, title: "Test")
        await #expect(throws: MediaSourceError.self) { _ = try await fnosMissing.playable(for: item, version: nil) }
        missingSession.invalidateAndCancel()

        let hlsSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"url":"/zspace/api/movie/hls/master.m3u8"}}"#)
        }
        let zspace = ZSpaceClient(serverURL: URL(string: "http://zspace.local:5055")!, username: "u", accessToken: "t", session: hlsSession)
        let playbackSession = try await zspace.negotiatePlayback(for: item, version: nil, options: .init())
        hlsSession.invalidateAndCancel()
        #expect(playbackSession.streamKind == .hls)
        #expect(playbackSession.requiresReopenForSeek)
        #expect(playbackSession.playable.linkRefresher != nil)
    }

    @Test func sourceRegistrySanitizesURLsAndClearsSessionOnOriginChange() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "test.freefuse.nas.reg.\(UUID())")
        defer { try? keys.deleteEverything() }

        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let badQuery = SourceConfiguration.fnos(URL(string: "https://nas.local:5666/?foo=bar")!, username: "alice")
        await #expect(throws: MediaSourceError.self) { try await registry.add(badQuery, password: "pw") }
        let badFrag = SourceConfiguration.zspace(URL(string: "https://zspace.local:5055/#frag")!, username: "bob")
        await #expect(throws: MediaSourceError.self) { try await registry.add(badFrag, password: "pw") }

        // Public plaintext HTTP rejected by client validation.
        let publicHTTP = FnOSClient(serverURL: URL(string: "http://public.example.com:5666")!, username: "alice", password: "pw")
        await #expect(throws: MediaSourceError.self) { try await publicHTTP.authenticate() }

        // Origin change clears old Keychain .session.
        var cfg = SourceConfiguration.fnos(URL(string: "https://nas.local:5666")!, username: "alice")
        try await registry.add(cfg, password: "pw")
        try keys.setSession(KeychainStore.ServerSession(token: "old-session", userID: "u1"), for: cfg.id)
        #expect(try keys.session(for: cfg.id)?.token == "old-session")

        cfg.url = URL(string: "https://nas.local:5667")!
        try await registry.update(cfg)
        #expect(try keys.session(for: cfg.id) == nil)
    }
}
