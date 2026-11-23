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

        let fnosCfg = SourceConfiguration.fnos(URL(string: "http://192.168.1.20:5666")!, username: "alice", allowInsecureHTTP: true)
        let zspaceCfg = SourceConfiguration.zspace(URL(string: "http://192.168.1.30:5055")!, username: "bob", allowInsecureHTTP: true)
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

        let client = try FnOSClient(
            id: sourceID,
            serverURL: URL(string: "http://nas.local:5666")!,
            username: "alice",
            password: "pw",
            allowInsecureHTTP: true,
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

        let client = try ZSpaceClient(
            id: sourceID,
            serverURL: URL(string: "http://zspace.local:5055")!,
            username: "bob",
            password: "pw",
            allowInsecureHTTP: true,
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
        let fnos = try FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", accessToken: "t", allowInsecureHTTP: true, keychain: keys, session: fnosSession)
        let lib = ServerLibraryInfo(id: "lib1", name: "Movies", kind: .movies)

        var collected: [ServerItem] = []
        var offset = 0
        var lastAuthoritative = false
        while true {
            let page = try await fnos.itemsPage(in: lib, offset: offset, limit: 10)
            collected += page.items
            if page.isComplete {
                lastAuthoritative = page.authoritativeComplete
                break
            }
            offset = try #require(page.nextOffset)
        }
        fnosSession.invalidateAndCancel()
        #expect(collected.map(\.id) == ["m1", "m2", "m3", "m4", "m5"])
        #expect(lastAuthoritative == true)

        // Unknown envelope must throw decoding error instead of returning [].
        let badEnvelopeSession = ChinaServerStub.session { _ in (200, #"{"code":0,"data":{"unexpected":true}}"#) }
        let fnosBadEnv = try FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", accessToken: "t", allowInsecureHTTP: true, session: badEnvelopeSession)
        await #expect(throws: MediaSourceError.self) { _ = try await fnosBadEnv.itemsPage(in: lib, offset: 0, limit: 10) }
        badEnvelopeSession.invalidateAndCancel()

        // Non-empty array with malformed row must throw instead of silently dropping rows.
        let badRowSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"list":[{"id":"ok","title":"Valid"},{"broken":true}]}}"#)
        }
        let zspaceBadRow = try ZSpaceClient(serverURL: URL(string: "http://zspace.local:5055")!, username: "u", accessToken: "t", allowInsecureHTTP: true, session: badRowSession)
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

        let client = try FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", password: "pw", accessToken: "stale-tok", allowInsecureHTTP: true, keychain: keys, session: session)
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
        let bizClient = try FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", password: "pw", accessToken: "biz-stale", allowInsecureHTTP: true, keychain: keys, session: session)
        let libs = try await bizClient.libraries()
        #expect(libs.count == 1)
        #expect(loginCalls.get() == 2)
    }

    @Test func missingPlayURLThrowsAndM3U8RoutesToHLS() async throws {
        let missingSession = ChinaServerStub.session { _ in (200, #"{"code":0,"data":{}}"#) }
        let fnosMissing = try FnOSClient(serverURL: URL(string: "http://nas.local:5666")!, username: "u", accessToken: "t", allowInsecureHTTP: true, session: missingSession)
        let item = ServerItem(id: "m1", kind: .movie, title: "Test")
        await #expect(throws: MediaSourceError.self) { _ = try await fnosMissing.playable(for: item, version: nil) }
        missingSession.invalidateAndCancel()

        let hlsSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"url":"/zspace/api/movie/hls/master.m3u8"}}"#)
        }
        let zspace = try ZSpaceClient(serverURL: URL(string: "http://zspace.local:5055")!, username: "u", accessToken: "t", allowInsecureHTTP: true, session: hlsSession)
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

        // Plaintext HTTP rejected unless explicitly authorized AND private/loopback.
        #expect(throws: MediaSourceError.self) {
            _ = try FnOSClient(serverURL: URL(string: "http://public.example.com:5666")!, username: "alice", password: "pw", allowInsecureHTTP: true)
        }
        #expect(throws: MediaSourceError.self) {
            _ = try FnOSClient(serverURL: URL(string: "http://192.168.1.20:5666")!, username: "alice", password: "pw")
        }
        #expect(throws: MediaSourceError.self) {
            _ = try ZSpaceClient(serverURL: URL(string: "http://127.0.0.1:5055")!, username: "bob", password: "pw")
        }
        let unapprovedLocal = SourceConfiguration.fnos(URL(string: "http://192.168.1.20:5666")!, username: "alice")
        await #expect(throws: MediaSourceError.self) { try await registry.add(unapprovedLocal, password: "pw") }

        // Origin / account / password change via update or same-UUID add increments revision and clears .session.
        var cfg = SourceConfiguration.fnos(URL(string: "https://nas.local:5666")!, username: "alice")
        try await registry.add(cfg, password: "pw")
        let rev1 = try #require(await registry.configuration(id: cfg.id)?.configRevision)
        try keys.setSession(KeychainStore.ServerSession(token: "old-session", userID: "u1", origin: "https://nas.local:5666", username: "alice", configRevision: rev1), for: cfg.id)
        #expect(try keys.session(for: cfg.id)?.token == "old-session")

        cfg.url = URL(string: "https://nas.local:5667")!
        try await registry.update(cfg)
        let rev2 = try #require(await registry.configuration(id: cfg.id)?.configRevision)
        #expect(rev2 > rev1)
        #expect(try keys.session(for: cfg.id) == nil)
        // Origin change without supplying a new password must clear the old password from Keychain.
        #expect(try keys.password(for: cfg.id) == nil)

        // Same-UUID add with account change increments revision and clears .session.
        try keys.setSession(KeychainStore.ServerSession(token: "rev2-session", userID: "u1", origin: "https://nas.local:5667", username: "alice", configRevision: rev2), for: cfg.id)
        cfg.username = "bob"
        try await registry.add(cfg, password: "pw2")
        let rev3 = try #require(await registry.configuration(id: cfg.id)?.configRevision)
        #expect(rev3 > rev2)
        #expect(try keys.session(for: cfg.id) == nil)
        #expect(try keys.password(for: cfg.id) == "pw2")

        // Username change via update without new password also clears old password from Keychain.
        cfg.username = "charlie"
        try await registry.update(cfg)
        #expect(try keys.password(for: cfg.id) == nil)
    }

    @Test func sessionBindingRejectsMismatchedOriginOrAccountAndStaleWriteback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "test.freefuse.nas.binding.\(UUID())")
        defer { try? keys.deleteEverything() }

        let sourceID = UUID()
        // Stored session bound to different origin or username must NOT be loaded.
        try keys.setSession(
            KeychainStore.ServerSession(token: "wrong-origin-tok", userID: "u1", origin: "https://other.local:5666", username: "alice", configRevision: 1),
            for: sourceID
        )
        let c1 = try FnOSClient(id: sourceID, serverURL: URL(string: "https://nas.local:5666")!, username: "alice", password: "pw", configRevision: 1, keychain: keys)
        #expect(await c1.accessToken == nil)

        try keys.setSession(
            KeychainStore.ServerSession(token: "wrong-user-tok", userID: "u1", origin: "https://nas.local:5666", username: "mallory", configRevision: 1),
            for: sourceID
        )
        let c2 = try ZSpaceClient(id: sourceID, serverURL: URL(string: "https://nas.local:5666")!, username: "alice", password: "pw", configRevision: 1, keychain: keys)
        #expect(await c2.accessToken == nil)

        // Stale client async login writeback is rejected after registry advances revision.
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        var cfg = SourceConfiguration.fnos(URL(string: "https://nas.local:5666")!, username: "alice")
        try await registry.add(cfg, password: "pw1")
        let rev1 = try #require(await registry.configuration(id: cfg.id)?.configRevision)

        let session = ChinaServerStub.session { req in
            if req.url!.path == "/v/api/v1/login" {
                return (200, #"{"code":0,"data":{"token":"stale-login-tok","uid":"u1"}}"#)
            }
            return (404, "{}")
        }
        defer { session.invalidateAndCancel() }
        let staleClient = try FnOSClient(
            id: cfg.id,
            serverURL: URL(string: "https://nas.local:5666")!,
            username: "alice",
            password: "pw1",
            configRevision: rev1,
            keychain: keys,
            session: session
        )
        // Advance revision via password update before staleClient writes back.
        cfg.url = URL(string: "https://nas.local:5668")!
        try await registry.update(cfg, password: "pw2")

        await #expect(throws: MediaSourceError.self) {
            try await staleClient.login()
        }
        #expect(try keys.session(for: cfg.id) == nil)
    }

    @Test func shortPageWithoutTotalOrHasMoreIsNonAuthoritativeAndStrictSublistsThrow() async throws {
        let seenPages = Locked<[Int]>([])
        let pagingSession = ChinaServerStub.session { req in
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
            seenPages.update { $0.append(page) }
            switch page {
            case 1:
                // Short page (2 items < limit 10), NO total and NO has_more.
                return (200, #"{"code":0,"data":{"list":[{"guid":"m1","title":"M1","type":"movie"},{"guid":"m2","title":"M2","type":"movie"}]}}"#)
            case 2:
                // Even shorter page (1 item), still NO total / NO has_more.
                return (200, #"{"code":0,"data":{"list":[{"guid":"m3","title":"M3","type":"movie"}]}}"#)
            default:
                return (200, #"{"code":0,"data":{"list":[]}}"#)
            }
        }
        let fnos = try FnOSClient(serverURL: URL(string: "https://nas.local:5666")!, username: "u", accessToken: "t", session: pagingSession)
        let lib = ServerLibraryInfo(id: "lib1", name: "Movies", kind: .movies)
        let p1 = try await fnos.itemsPage(in: lib, offset: 0, limit: 10)
        #expect(!p1.isComplete && !p1.authoritativeComplete && p1.nextOffset == 1)
        let p2 = try await fnos.itemsPage(in: lib, offset: p1.nextOffset!, limit: 10)
        #expect(!p2.isComplete && !p2.authoritativeComplete && p2.nextOffset == 2)
        let p3 = try await fnos.itemsPage(in: lib, offset: p2.nextOffset!, limit: 10)
        #expect(p3.isComplete && !p3.authoritativeComplete && p3.items.isEmpty)
        #expect(seenPages.get() == [1, 2, 3])
        pagingSession.invalidateAndCancel()

        // Malformed season, episode, and version rows must throw decoding errors instead of silently dropping.
        let badSeasonSession = ChinaServerStub.session { _ in (200, #"{"code":0,"data":[{"guid":"s1","title":"S1"},{"bad":1}]}"#) }
        let fnosBadSeason = try FnOSClient(serverURL: URL(string: "https://nas.local:5666")!, username: "u", accessToken: "t", session: badSeasonSession)
        await #expect(throws: MediaSourceError.self) { _ = try await fnosBadSeason.seasons(ofShow: "show1") }
        badSeasonSession.invalidateAndCancel()

        let badEpisodeSession = ChinaServerStub.session { _ in (200, #"{"code":0,"data":[{"id":"e1","title":"E1"},{"bad":1}]}"#) }
        let zspaceBadEp = try ZSpaceClient(serverURL: URL(string: "https://zspace.local:5055")!, username: "u", accessToken: "t", session: badEpisodeSession)
        await #expect(throws: MediaSourceError.self) { _ = try await zspaceBadEp.episodes(ofShow: "show1", season: nil) }
        badEpisodeSession.invalidateAndCancel()

        let badVersionSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"guid":"m1","title":"M1","type":"movie","media_list":[{"guid":"v1"},{"no_id":true}]}}"#)
        }
        let fnosBadVer = try FnOSClient(serverURL: URL(string: "https://nas.local:5666")!, username: "u", accessToken: "t", session: badVersionSession)
        await #expect(throws: MediaSourceError.self) { _ = try await fnosBadVer.item(id: "m1") }
        badVersionSession.invalidateAndCancel()
    }

    @Test func first403RefreshesLinkRefresherReloginsAndErrorsSanitizeSecrets() async throws {
        let loginCount = Locked(0)
        let session = ChinaServerStub.session { req in
            let path = req.url!.path
            if path == "/zspace/api/login" {
                let n = loginCount.update { $0 += 1; return $0 }
                return (200, #"{"code":0,"data":{"token":"tok-\#(n)","userId":"u1"}}"#)
            }
            if path == "/zspace/api/movie/libraries" {
                if req.value(forHTTPHeaderField: "X-ZSpace-Token") == "expired-403" {
                    return (403, #"{"code":403}"#)
                }
                return (200, #"{"code":0,"data":[{"id":"l1","name":"Movies","type":"movies"}]}"#)
            }
            if path == "/zspace/api/movie/play" {
                let tok = req.value(forHTTPHeaderField: "X-ZSpace-Token") ?? ""
                return (200, #"{"code":0,"data":{"url":"/zspace/api/movie/stream/\#(tok)"}}"#)
            }
            if path == "/zspace/api/movie/detail" {
                return (500, #"{"error":"failed with Bearer super-secret-jwt and token=abc12345"}"#)
            }
            return (404, "{}")
        }
        defer { session.invalidateAndCancel() }

        let client = try ZSpaceClient(serverURL: URL(string: "https://zspace.local:5055")!, username: "bob", password: "pw", accessToken: "expired-403", session: session)
        // First 403 triggers fresh login and succeeds.
        let libs = try await client.libraries()
        #expect(libs.count == 1)
        #expect(loginCount.get() == 1)

        // linkRefresher invalidates old token, logs in again, and returns headers with new token.
        let item = ServerItem(id: "m1", kind: .movie, title: "Movie")
        let playable = try await client.playable(for: item, version: nil)
        #expect(playable.headers["X-ZSpace-Token"] == "tok-1")
        let refreshed = try await #require(playable.linkRefresher).refresh()
        #expect(loginCount.get() == 2)
        #expect(refreshed.headers["X-ZSpace-Token"] == "tok-2")
        #expect(refreshed.url.lastPathComponent == "tok-2")

        // HTTP error body must redact tokens/secrets.
        do {
            _ = try await client.item(id: "m1")
            Issue.record("Expected HTTP 500 error")
        } catch MediaSourceError.httpStatus(let code, let body) {
            #expect(code == 500)
            #expect(body?.contains("super-secret-jwt") == false)
            #expect(body?.contains("abc12345") == false)
            #expect(body?.contains("[REDACTED]") == true)
        }
    }

    @Test func removePreservesTombstoneRevisionAndRejectsStaleWriteback() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "test.freefuse.nas.tombstone.\(UUID())")
        defer { try? keys.deleteEverything() }

        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let cfg = SourceConfiguration.fnos(URL(string: "https://nas.local:5666")!, username: "alice")
        try await registry.add(cfg, password: "pw1")
        let rev1 = try #require(await registry.configuration(id: cfg.id)?.configRevision)

        let session = ChinaServerStub.session { req in
            if req.url!.path == "/v/api/v1/login" {
                return (200, #"{"code":0,"data":{"token":"stale-after-remove","uid":"u1"}}"#)
            }
            return (404, "{}")
        }
        defer { session.invalidateAndCancel() }

        let inFlightClient = try FnOSClient(
            id: cfg.id,
            serverURL: URL(string: "https://nas.local:5666")!,
            username: "alice",
            password: "pw1",
            configRevision: rev1,
            keychain: keys,
            session: session
        )

        // Remove source: secrets are deleted, configRevision tombstone advances past rev1.
        try await registry.remove(id: cfg.id)
        #expect(try keys.password(for: cfg.id) == nil)
        #expect(try keys.session(for: cfg.id) == nil)
        let tombstoneRev = try #require(try keys.configRevision(for: cfg.id))
        #expect(tombstoneRev > rev1)

        // In-flight stale client login must be rejected and must NOT write back .session.
        await #expect(throws: MediaSourceError.self) {
            try await inFlightClient.login()
        }
        #expect(try keys.session(for: cfg.id) == nil)

        // Even if configRevision was wiped externally, setSessionIfCurrent rejects expectedRevision > 0.
        try keys.delete(.configRevision, for: cfg.id)
        let accepted = try keys.setSessionIfCurrent(
            KeychainStore.ServerSession(token: "ghost", userID: "u1", origin: "https://nas.local:5666", username: "alice", configRevision: rev1),
            expectedRevision: rev1,
            for: cfg.id
        )
        #expect(accepted == false)
        #expect(try keys.session(for: cfg.id) == nil)
    }

    @Test func sublistCompletenessAndErrorSanitizationDetails() async throws {
        // 1) Missing total/count -> authoritativeComplete == false.
        let missingTotalSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":[{"guid":"ep1","title":"EP1","type":"episode","season_number":1,"episode_number":1}]}"#)
        }
        let fnos1 = try FnOSClient(serverURL: URL(string: "https://nas.local:5666")!, username: "u", accessToken: "t", session: missingTotalSession)
        let r1 = try await fnos1.episodesResult(ofShow: "show1", season: nil)
        #expect(r1.items.count == 1 && r1.authoritativeComplete == false)
        missingTotalSession.invalidateAndCancel()

        // 2) Declared total > returned rows -> authoritativeComplete == false.
        let truncatedSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"total":3,"list":[{"id":"ep1","title":"EP1","type":"episode","seasonNumber":1,"episodeNumber":1}]}}"#)
        }
        let zs1 = try ZSpaceClient(serverURL: URL(string: "https://zspace.local:5055")!, username: "u", accessToken: "t", session: truncatedSession)
        let r2 = try await zs1.episodesResult(ofShow: "show1", season: nil)
        #expect(r2.items.count == 1 && r2.authoritativeComplete == false)
        truncatedSession.invalidateAndCancel()

        // 3) Declared total == returned rows and has_more != true -> authoritativeComplete == true.
        let completeSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"total":2,"list":[{"guid":"ep1","title":"EP1","type":"episode","season_number":1,"episode_number":1},{"guid":"ep2","title":"EP2","type":"episode","season_number":1,"episode_number":2}]}}"#)
        }
        let fnos2 = try FnOSClient(serverURL: URL(string: "https://nas.local:5666")!, username: "u", accessToken: "t", session: completeSession)
        let r3 = try await fnos2.episodesResult(ofShow: "show1", season: nil)
        #expect(r3.items.count == 2 && r3.authoritativeComplete == true)
        completeSession.invalidateAndCancel()

        // 4) Error sanitization covers JSON quoted fields, URL userinfo/query, and Basic auth.
        let jsonErr = NASServerValidation.sanitizeErrorMessage(#"{"access_token":"tok_abc","cookie":"sid=1; uid=2","password":"pw 123"}"#, maxLength: 300)
        #expect(!jsonErr.contains("tok_abc"))
        #expect(!jsonErr.contains("sid=1"))
        #expect(!jsonErr.contains("pw 123"))

        let urlErr = NASServerValidation.sanitizeErrorMessage("failed https://alice:topsecret@nas.local/play?token=t999&signature=s888 Authorization: Basic dXNlcjpwYXNz", maxLength: 300)
        #expect(!urlErr.contains("topsecret"))
        #expect(!urlErr.contains("t999"))
        #expect(!urlErr.contains("s888"))
        #expect(!urlErr.contains("dXNlcjpwYXNz"))
    }

    @Test func removeDoesNotMutateMemoryOnSaveFailureAndNASUniqueCountAndVersionsAuthoritative() async throws {
        // 1) SourceRegistry.remove writes tombstone & deletes secrets, and does NOT mutate memory if save() fails.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "test.freefuse.nas.remove.fail.\(UUID())")
        defer { try? keys.deleteEverything() }

        let fileURL = dir.appendingPathComponent("sources.json")
        let registry = SourceRegistry(fileURL: fileURL, keychain: keys)
        let cfg = SourceConfiguration.fnos(URL(string: "https://nas.local:5666")!, username: "alice")
        try await registry.add(cfg, password: "pw1")
        let rev1 = try #require(await registry.configuration(id: cfg.id)?.configRevision)
        _ = try await registry.source(id: cfg.id) // populate live cache

        // Replace sources.json with a directory so save() fails on atomic write.
        try FileManager.default.removeItem(at: fileURL)
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)

        await #expect(throws: (any Error).self) {
            try await registry.remove(id: cfg.id)
        }
        // In-memory configuration must remain intact when save() failed.
        #expect(await registry.configuration(id: cfg.id)?.id == cfg.id)
        // Tombstone was already written first and secrets deleted.
        let tombstoneRev = try #require(try keys.configRevision(for: cfg.id))
        #expect(tombstoneRev > rev1)
        #expect(try keys.password(for: cfg.id) == nil)
        #expect(try keys.session(for: cfg.id) == nil)

        // 2) Duplicate episode IDs in sublist do NOT satisfy total (uniqueCount < total -> authoritativeComplete == false).
        let dupEpSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"total":2,"list":[{"guid":"ep1","title":"EP1","type":"episode","season_number":1,"episode_number":1},{"guid":"ep1","title":"EP1","type":"episode","season_number":1,"episode_number":1}]}}"#)
        }
        let fnosDup = try FnOSClient(serverURL: URL(string: "https://nas.local:5666")!, username: "u", accessToken: "t", session: dupEpSession)
        let dupEpRes = try await fnosDup.episodesResult(ofShow: "s1", season: nil)
        #expect(dupEpRes.items.count == 2 && dupEpRes.authoritativeComplete == false)
        dupEpSession.invalidateAndCancel()

        // 3) versionsAuthoritative: missing total/flag or uniqueVersionCount < totalVersions -> false; explicit match -> true.
        let versionsSession = ChinaServerStub.session { req in
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "guid" }?.value
            switch q {
            case "missing-flag":
                return (200, #"{"code":0,"data":{"guid":"m1","title":"M1","type":"movie","media_list":[{"guid":"v1"}]}}"#)
            case "truncated":
                return (200, #"{"code":0,"data":{"guid":"m2","title":"M2","type":"movie","total_versions":2,"media_list":[{"guid":"v1"}]}}"#)
            case "dup-versions":
                return (200, #"{"code":0,"data":{"guid":"m3","title":"M3","type":"movie","total_versions":2,"media_list":[{"guid":"v1"},{"guid":"v1"}]}}"#)
            case "complete-total":
                return (200, #"{"code":0,"data":{"guid":"m4","title":"M4","type":"movie","total_versions":2,"media_list":[{"guid":"v1"},{"guid":"v2"}]}}"#)
            default:
                return (200, #"{"code":0,"data":{"guid":"m5","title":"M5","type":"movie","versions_complete":true,"media_list":[{"guid":"v1"}]}}"#)
            }
        }
        let fnosVer = try FnOSClient(serverURL: URL(string: "https://nas.local:5666")!, username: "u", accessToken: "t", session: versionsSession)
        #expect(try await fnosVer.item(id: "missing-flag").versionsAuthoritative == false)
        #expect(try await fnosVer.item(id: "truncated").versionsAuthoritative == false)
        #expect(try await fnosVer.item(id: "dup-versions").versionsAuthoritative == false)
        #expect(try await fnosVer.item(id: "complete-total").versionsAuthoritative == true)
        #expect(try await fnosVer.item(id: "complete-flag").versionsAuthoritative == true)
        versionsSession.invalidateAndCancel()

        // 4) ZSpace versionsAuthoritative & Codable backwards compatibility (missing versionsAuthoritative decodes as true).
        let zsVerSession = ChinaServerStub.session { _ in
            (200, #"{"code":0,"data":{"id":"zm1","title":"ZM1","type":"movie","totalVersions":2,"files":[{"id":"zf1"}]}}"#)
        }
        let zsVer = try ZSpaceClient(serverURL: URL(string: "https://zspace.local:5055")!, username: "u", accessToken: "t", session: zsVerSession)
        #expect(try await zsVer.item(id: "zm1").versionsAuthoritative == false)
        zsVerSession.invalidateAndCancel()

        let legacyJSON = #"{"id":"old","kind":"movie","title":"Legacy","genres":[],"isPlayed":false,"playbackPosition":0,"playCount":0,"versions":[]}"#
        let decodedLegacy = try JSONDecoder().decode(ServerItem.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.versionsAuthoritative == true)
    }

    @Test func zspaceUnknownHasMoreStringsAreNonAuthoritativeAndScanIsIsolatedFromConcurrentBrowse() async throws {
        // 1) Unknown string for has_more must parse as nil (never false), so paging continues and stays non-authoritative.
        let unknownHasMorePages = Locked<[Int]>([])
        let unknownHasMoreSession = ChinaServerStub.session { req in
            let path = req.url!.path
            if path == "/zspace/api/movie/list" {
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
                unknownHasMorePages.update { $0.append(page) }
                switch page {
                case 1:
                    return (200, #"{"code":0,"data":{"has_more":"unknown","list":[{"id":"m1","title":"M1","type":"movie"}]}}"#)
                case 2:
                    return (200, #"{"code":0,"data":{"hasMore":"maybe","list":[{"id":"m2","title":"M2","type":"movie"}]}}"#)
                default:
                    return (200, #"{"code":0,"data":{"has_more":"","list":[]}}"#)
                }
            }
            if path == "/zspace/api/movie/detail" {
                let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
                switch q {
                case "unknown-ver":
                    return (200, #"{"code":0,"data":{"id":"unknown-ver","title":"U","type":"movie","versions_has_more":"maybe","files":[{"id":"f1"}]}}"#)
                case "explicit-false-ver":
                    return (200, #"{"code":0,"data":{"id":"explicit-false-ver","title":"E","type":"movie","versions_has_more":"false","files":[{"id":"f1"}]}}"#)
                default:
                    return (200, #"{"code":0,"data":{"id":"unknown-ver2","title":"U2","type":"movie","versionsHasMore":"unknown","files":[{"id":"f1"}]}}"#)
                }
            }
            return (404, "{}")
        }
        let zsUnknown = try ZSpaceClient(serverURL: URL(string: "https://zspace.local:5055")!, username: "u", accessToken: "t", session: unknownHasMoreSession)
        let lib = ServerLibraryInfo(id: "zlib1", name: "Movies", kind: .movies)
        let up1 = try await zsUnknown.itemsPage(in: lib, offset: 0, limit: 10)
        #expect(!up1.isComplete && !up1.authoritativeComplete && up1.items.map(\.id) == ["m1"])
        let up2 = try await zsUnknown.itemsPage(in: lib, offset: try #require(up1.nextOffset), limit: 10)
        #expect(!up2.isComplete && !up2.authoritativeComplete && up2.items.map(\.id) == ["m2"])
        let up3 = try await zsUnknown.itemsPage(in: lib, offset: try #require(up2.nextOffset), limit: 10)
        #expect(up3.isComplete && !up3.authoritativeComplete && up3.items.isEmpty)
        #expect(unknownHasMorePages.get() == [1, 2, 3])

        // Unknown versions_has_more string must parse as nil -> versionsAuthoritative == false.
        #expect(try await zsUnknown.item(id: "unknown-ver").versionsAuthoritative == false)
        #expect(try await zsUnknown.item(id: "unknown-ver2").versionsAuthoritative == false)
        #expect(try await zsUnknown.item(id: "explicit-false-ver").versionsAuthoritative == true)
        unknownHasMoreSession.invalidateAndCancel()

        // 2) Concurrent direct browsing (list/items) and parallel scan must not reset or pollute an in-progress scan's seen-ID accumulator.
        let isolatedSession = ChinaServerStub.session { req in
            if req.url!.path == "/zspace/api/movie/list" {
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
                let pageSize = body["pageSize"] as? Int ?? 10
                if pageSize >= 500 {
                    // Direct browse returns a different view (e.g. only 1 item or extra items).
                    return (200, #"{"code":0,"data":{"total":4,"list":[{"id":"browse-extra-1","title":"B1","type":"movie"},{"id":"browse-extra-2","title":"B2","type":"movie"},{"id":"browse-extra-3","title":"B3","type":"movie"}]}}"#)
                }
                switch page {
                case 1:
                    return (200, #"{"code":0,"data":{"total":4,"list":[{"id":"m1","title":"M1","type":"movie"},{"id":"m2","title":"M2","type":"movie"}]}}"#)
                case 2:
                    return (200, #"{"code":0,"data":{"total":4,"list":[{"id":"m3","title":"M3","type":"movie"},{"id":"m4","title":"M4","type":"movie"}]}}"#)
                default:
                    return (200, #"{"code":0,"data":{"total":4,"list":[]}}"#)
                }
            }
            return (404, "{}")
        }
        let zsIso = try ZSpaceClient(serverURL: URL(string: "https://zspace.local:5055")!, username: "u", accessToken: "t", session: isolatedSession)

        // Start scan A (page 1 -> m1, m2; total=4 -> not complete yet).
        let scanAPage1 = try await zsIso.itemsPage(in: lib, offset: 0, limit: 2)
        #expect(!scanAPage1.isComplete && scanAPage1.items.map(\.id) == ["m1", "m2"])
        let scanANext = try #require(scanAPage1.nextOffset)

        // Interleave direct browse (`list` & `items`) AND a second scan B starting at offset 0 for the SAME library.
        let browsedEntries = try await zsIso.list(path: "/zlib1")
        #expect(browsedEntries.count == 3)
        let scanBPage1 = try await zsIso.itemsPage(in: lib, offset: 0, limit: 2)
        #expect(!scanBPage1.isComplete && scanBPage1.items.map(\.id) == ["m1", "m2"])

        // Continue scan A (page 2 -> m3, m4): must still see m1, m2 from its own accumulator -> 4 == total -> authoritativeComplete!
        let scanAPage2 = try await zsIso.itemsPage(in: lib, offset: scanANext, limit: 2)
        #expect(scanAPage2.isComplete && scanAPage2.authoritativeComplete && scanAPage2.items.map(\.id) == ["m3", "m4"])

        // Continue scan B independently: also reaches 4 == total -> authoritativeComplete!
        let scanBPage2 = try await zsIso.itemsPage(in: lib, offset: try #require(scanBPage1.nextOffset), limit: 2)
        #expect(scanBPage2.isComplete && scanBPage2.authoritativeComplete && scanBPage2.items.map(\.id) == ["m3", "m4"])
        isolatedSession.invalidateAndCancel()
    }

    @Test func sourceRegistryUsesFlockAndDoesNotCommitTombstoneBeforeLock() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("sources.json")
        let lockURL = dir.appendingPathComponent(".sources.lock")
        let keys = KeychainStore(service: "test.freefuse.registry.flock.\(UUID())")
        defer { try? keys.deleteEverything() }

        // 1) Two registry instances sharing sources.json mutate concurrently without losing writes.
        let regA = SourceRegistry(fileURL: fileURL, keychain: keys)
        let regB = SourceRegistry(fileURL: fileURL, keychain: keys)
        let cfgA = SourceConfiguration.fnos(URL(string: "https://nas-a.local:5666")!, username: "alice")
        let cfgB = SourceConfiguration.zspace(URL(string: "https://nas-b.local:5055")!, username: "bob")

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await regA.add(cfgA, password: "pwA") }
            group.addTask { try await regB.add(cfgB, password: "pwB") }
            try await group.waitForAll()
        }
        #expect(FileManager.default.fileExists(atPath: lockURL.path))
        try await regA.reload()
        #expect(await regA.configuration(id: cfgA.id) != nil)
        #expect(await regA.configuration(id: cfgB.id) != nil)

        // 2) If acquiring .sources.lock fails, remove() must NOT write tombstone or delete Keychain secrets.
        let revBefore = try #require(try keys.configRevision(for: cfgA.id))
        try keys.setSession(
            KeychainStore.ServerSession(token: "keep-me", userID: "u1", origin: "https://nas-a.local:5666", username: "alice", configRevision: revBefore),
            for: cfgA.id
        )
        try FileManager.default.removeItem(at: lockURL)
        try FileManager.default.createDirectory(at: lockURL, withIntermediateDirectories: true)

        await #expect(throws: (any Error).self) {
            try await regA.remove(id: cfgA.id)
        }
        #expect(try keys.configRevision(for: cfgA.id) == revBefore)
        #expect(try keys.password(for: cfgA.id) == "pwA")
        #expect(try keys.session(for: cfgA.id)?.token == "keep-me")
        #expect(await regA.configuration(id: cfgA.id) != nil)
    }
}
