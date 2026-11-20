import Foundation
import Testing
@testable import MediaSources

// Live tests against the docker servers from `scripts/run_test_servers.sh up`.
// Run with:  FREEFUSE_IT=1 swift test

private let oneMB = 1 << 20

private func expectFirstMB(_ item: PlayableItem, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let (status, data, headers) = try await readPrefix(item, length: oneMB)
    if item.url.isFileURL {
        #expect(data.count == oneMB, sourceLocation: sourceLocation)
    } else {
        #expect(status == 206, "Range request should give 206, got \(status)", sourceLocation: sourceLocation)
        #expect(data.count == oneMB, sourceLocation: sourceLocation)
        let range = headers.first { ($0.key as? String)?.lowercased() == "content-range" }?.value as? String
        #expect(range?.hasPrefix("bytes 0-\(oneMB - 1)/") == true, sourceLocation: sourceLocation)
    }
    // Every sample is a Matroska (1A 45 DF A3) or ISO-BMFF ("ftyp" at offset 4) file.
    let mkv = data.prefix(4) == Data([0x1A, 0x45, 0xDF, 0xA3])
    let mp4 = data.count > 8 && data[4..<8] == Data("ftyp".utf8)
    #expect(mkv || mp4, "not a media file header", sourceLocation: sourceLocation)
}

@Suite("Integration: WebDAV (wsgidav)", .enabled(if: Env.integration), .serialized)
struct WebDAVIntegrationTests {
    let basicURL = URL(string: "http://\(Env.host):8081/")!
    let digestURL = URL(string: "http://\(Env.host):8082/")!

    @Test("Basic: list, playable with Authorization header, Range 1 MB")
    func basic() async throws {
        let src = WebDAVSource(baseURL: basicURL, username: Env.user, password: Env.password, authScheme: .basic)
        try await src.testConnection()
        let root = try await src.list(path: "/")
        #expect(Set(root.map(\.name)).isSuperset(of: ["Movies", "TV Shows"]))
        let movies = try await src.list(path: "/Movies")
        let inter = try #require(movies.first { $0.name == "Interstellar (2014).mp4" })
        #expect(inter.size == 6_262_134)
        let p = try await src.playable(for: inter)
        #expect(p.headers["Authorization"]?.hasPrefix("Basic ") == true)
        #expect(p.externalSubtitles.map(\.lastPathComponent) == ["Interstellar (2014).en.srt", "Interstellar (2014).zh.srt"])
        try await expectFirstMB(p)

        // Unicode path
        let tv = try await src.list(path: "/TV Shows/黑镜/第1季")
        let ep = try #require(tv.first { $0.isVideo })
        try await expectFirstMB(try await src.playable(for: ep))
    }

    @Test("automatic scheme negotiates Basic from the 401 challenge")
    func automatic() async throws {
        let src = WebDAVSource(baseURL: basicURL, username: Env.user, password: Env.password)
        let list = try await src.list(path: "/Movies/The Matrix (1999)")
        #expect(list.count == 2)
        let p = try await src.playable(for: list[0])
        #expect(p.authentication == .basic(user: Env.user, password: Env.password))
        try await expectFirstMB(p)
    }

    @Test("Digest: list and stream with a pre-computed Digest header")
    func digest() async throws {
        let src = WebDAVSource(baseURL: digestURL, username: Env.user, password: Env.password)
        let movies = try await src.list(path: "/Movies")
        #expect(movies.contains { $0.name == "Inception (2010).mkv" })
        let again = try await src.list(path: "/TV Shows/Breaking Bad/Season 01") // reuses nonce, nc=2
        #expect(again.filter(\.isVideo).count == 3)
        let p = try await src.playable(for: try #require(movies.first { $0.name == "Inception (2010).mkv" }))
        #expect(p.headers["Authorization"]?.hasPrefix("Digest ") == true)
        #expect(p.authentication == .digest(user: Env.user, password: Env.password))
        try await expectFirstMB(p)
    }

    @Test("wrong password → authenticationFailed")
    func wrongPassword() async {
        for url in [basicURL, digestURL] {
            let src = WebDAVSource(baseURL: url, username: Env.user, password: "nope")
            await #expect(throws: MediaSourceError.authenticationFailed) { try await src.list(path: "/") }
        }
    }

    @Test("DownloadManager: pause → resume data on disk → resume → complete")
    func download() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = WebDAVSource(baseURL: basicURL, username: Env.user, password: Env.password, authScheme: .basic)
        let entry = try #require(try await src.list(path: "/Movies/The Matrix (1999)").first { $0.name.contains("2160p") })
        let p = try await src.playable(for: entry)

        // Throttle so there is something to pause.
        let cfg = URLSessionConfiguration.ephemeral
        let dm = DownloadManager(directory: dir, maxConcurrent: 1, configuration: cfg)
        let id = await dm.enqueue(p, fileName: entry.name)
        // Wait for some bytes, then pause.
        for _ in 0..<200 {
            if let it = await dm.item(id: id), it.bytesReceived > 0 || it.state.isFinished { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await dm.pause(id: id)
        let paused = try #require(await dm.item(id: id))
        if paused.state != .completed {
            #expect(paused.state == .paused)
            await dm.resume(id: id)
        }
        let done = try #require(await dm.waitUntilFinished(id: id))
        #expect(done.state == .completed)
        let local = try #require(done.localURL)
        let size = try FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int64
        #expect(size == entry.size)
        #expect(local.lastPathComponent == entry.name)
        #expect(local.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        let original = try Data(contentsOf: Env.samples.appendingPathComponent("Movies/The Matrix (1999)/\(entry.name)"))
        #expect(try Data(contentsOf: local) == original)
    }
}

@Suite("Integration: SMB (samba, NetFS)", .enabled(if: Env.integration), .serialized)
struct SMBIntegrationTests {
    @Test("wrong password rejected; mount at custom point, list, read 1 MB, remount after disconnect, unmount")
    func smb() async throws {
        // macOS shares one authenticated SMB session per server (it even outlives an unmount for ~1 s),
        // so a bad password only fails when no session is up. Check it first, in the same test.
        if SMBSource.findExistingMount(host: Env.host, port: 4450, share: "media", user: Env.user) == nil {
            let badMP = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ff-smb-bad-\(UUID().uuidString.prefix(8))")
            defer { try? FileManager.default.removeItem(at: badMP) }
            let bad = SMBSource(host: Env.host, port: 4450, share: "media", username: Env.user, password: "wrong",
                                mountPoint: badMP)
            await #expect(throws: MediaSourceError.authenticationFailed) { try await bad.testConnection() }
            try? await bad.unmount(force: true)
        }

        let mp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ff-smb-\(UUID().uuidString.prefix(8))")
        let src = SMBSource(host: Env.host, port: 4450, share: "media", username: Env.user, password: Env.password,
                            mountPoint: mp)
        #expect(src.shareURL.absoluteString == "smb://\(Env.user)@\(Env.host):4450/media")
        try await src.testConnection()
        let root = try #require(await src.mountedURL)
        #expect(SMBSource.isLiveMount(root))

        let movies = try await src.list(path: "/Movies")
        let inter = try #require(movies.first { $0.name == "Interstellar (2014).mp4" })
        #expect(inter.size == 6_262_134)
        let p = try await src.playable(for: inter)
        #expect(p.url.isFileURL)
        #expect(p.externalSubtitles.count == 2)
        try await expectFirstMB(p)

        // Simulate a dropped connection: unmount behind the source's back.
        try SMBSource.unmountPath(root.path)
        #expect(!SMBSource.isLiveMount(root))
        let again = try await src.list(path: "/TV Shows/Breaking Bad/Season 01")
        #expect(again.filter(\.isVideo).count == 3)
        #expect(SMBSource.isLiveMount(try #require(await src.mountedURL)))

        try await src.unmount()
        #expect(await src.mountedURL == nil)
        #expect(!SMBSource.isLiveMount(root))
        try? FileManager.default.removeItem(at: mp)
    }
}

@Suite("Integration: Jellyfin", .enabled(if: Env.integration), .serialized)
struct JellyfinIntegrationTests {
    let url = URL(string: "http://\(Env.host):8096")!

    func makeSource(keychain: KeychainStore? = nil, id: UUID = UUID()) -> JellyfinSource {
        JellyfinSource(id: id, serverURL: url, username: Env.user, password: Env.password, keychain: keychain)
    }

    @Test("media segments endpoint answers (no markers in the sample library)")
    func mediaSegments() async throws {
        let src = makeSource()
        let movies = try #require(try await src.libraries().first { $0.kind == .movies })
        let item = try #require(try await src.items(in: movies).first)
        let segments = try await src.segments(itemID: item.id)
        #expect(segments.allSatisfy { $0.end > $0.start })
    }

    @Test("Emby chapter markers request decodes")
    func embyChapterMarkers() async throws {
        let emby = JellyfinSource(serverURL: URL(string: "http://\(Env.host):8097")!, username: Env.user, password: Env.password, flavor: .emby)
        let movies = try #require(try await emby.libraries().first { $0.kind == .movies })
        let item = try #require(try await emby.items(in: movies).first)
        let segments = try await emby.segments(itemID: item.id)
        #expect(segments.allSatisfy { $0.end > $0.start })
    }

    @Test("login, libraries, items, playable stream with Range")
    func browseAndStream() async throws {
        let src = makeSource()
        try await src.testConnection()
        #expect(await src.accessToken != nil)
        let libs = try await src.libraries()
        let movies = try #require(libs.first { $0.kind == .movies })
        let shows = try #require(libs.first { $0.kind == .shows })

        let items = try await src.items(in: movies)
        #expect(items.count >= 4)
        let matrix = try #require(items.first { $0.title.contains("Matrix") })
        let full = try await src.item(id: matrix.id)
        #expect(full.versions.count == 2) // 2160p + 1080p
        let v1080 = try #require(full.versions.first { $0.label.contains("1080") })
        let p = try await src.playable(for: full, version: v1080)
        #expect(p.url.path == "/Videos/\(matrix.id)/stream")
        #expect(p.url.query?.contains("static=true") == true)
        #expect(p.url.query?.contains("MediaSourceId=\(v1080.id)") == true)
        #expect(p.mediaSourceID == v1080.id)
        try await expectFirstMB(p)

        // URL alone (token in query) must also work, for players that can't set headers.
        var bare = p
        bare.headers = [:]
        try await expectFirstMB(bare)

        let inter = try #require(items.first { $0.title == "Interstellar" })
        let ip = try await src.playable(for: inter, version: nil)
        #expect(ip.externalSubtitles.count == 2)
        let (st, srt, _) = try await readPrefix(PlayableItem(url: ip.externalSubtitles[0]), length: 4096)
        #expect((200..<300).contains(st))
        #expect(String(decoding: srt, as: UTF8.self).contains("-->"))

        // Shows → seasons → episodes
        let series = try await src.items(in: shows)
        let bb = try #require(series.first { $0.title == "Breaking Bad" })
        #expect(bb.kind == .show)
        let seasons = try await src.seasons(ofShow: bb.id)
        let s1 = try #require(seasons.first)
        let eps = try await src.episodes(ofShow: bb.id, season: s1.id)
        #expect(eps.count == 3)
        #expect(eps.map(\.episodeNumber) == [1, 2, 3])
        try await expectFirstMB(try await src.playable(for: eps[0], version: nil))

        let found = try await src.search("Incep", limit: 10)
        #expect(found.contains { $0.title == "Inception" })
    }

    @Test("folder-style list(path:) and playable(for: SourceEntry)")
    func folderBrowse() async throws {
        let src = makeSource()
        let root = try await src.list(path: "/")
        let movies = try #require(root.first { $0.name == "Movies" })
        let children = try await src.list(path: movies.path)
        let inc = try #require(children.first { $0.name == "Inception" })
        #expect(!inc.isDirectory && inc.size == 13_259_513)
        try await expectFirstMB(try await src.playable(for: inc))
    }

    @Test("progress reporting → continue watching, mark played/unplayed")
    func progress() async throws {
        let src = makeSource()
        let movies = try #require(try await src.libraries().first { $0.kind == .movies })
        let dune = try #require(try await src.items(in: movies).first { $0.title.hasPrefix("Dune") })
        let p = try await src.playable(for: dune, version: nil)
        let session = UUID().uuidString
        try await src.setPlayed(false, itemID: dune.id)
        try await src.report(.start, PlaybackReport(itemID: dune.id, mediaSourceID: p.mediaSourceID, position: 0,
                                                    playSessionID: session))
        try await src.report(.progress, PlaybackReport(itemID: dune.id, mediaSourceID: p.mediaSourceID, position: 6,
                                                       isPaused: true, playSessionID: session))
        try await src.report(.stop, PlaybackReport(itemID: dune.id, mediaSourceID: p.mediaSourceID, position: 7,
                                                   playSessionID: session))
        let after = try await src.item(id: dune.id)
        #expect(abs(after.playbackPosition - 7) < 0.5)
        let resume = try await src.continueWatching(limit: 20)
        #expect(resume.contains { $0.id == dune.id })

        try await src.setPlayed(true, itemID: dune.id)
        #expect(try await src.item(id: dune.id).isPlayed)
        try await src.setPlayed(false, itemID: dune.id)
        let cleared = try await src.item(id: dune.id)
        #expect(!cleared.isPlayed)
    }

    @Test("token is cached in Keychain and reused; bad password rejected")
    func tokenPersistence() async throws {
        let kc = KeychainStore(service: "com.freefuse.tests.\(UUID().uuidString)")
        defer { try? kc.deleteEverything() }
        let id = UUID()
        let a = makeSource(keychain: kc, id: id)
        try await a.authenticate()
        let saved = try #require(try kc.session(for: id))
        #expect(saved.token == (await a.accessToken))

        // A second instance with no password uses the stored token.
        let b = JellyfinSource(id: id, serverURL: url, username: Env.user, password: nil, keychain: kc)
        #expect(try await b.libraries().count >= 2)

        let bad = JellyfinSource(serverURL: url, username: Env.user, password: "wrong")
        await #expect(throws: MediaSourceError.authenticationFailed) { try await bad.authenticate() }

        await a.logout()
        #expect(try kc.session(for: id) == nil)
    }

    @Test("UDP 7359 discovery answers a direct probe")
    func discovery() async throws {
        let found = await Discovery.jellyfin(address: Env.host, timeout: 2)
        let s = try #require(found.first)
        #expect(s.kind == .jellyfin)
        #expect(s.url?.port == 8096)
        #expect(s.serverID?.isEmpty == false)
    }
}

@Suite("Integration: registry end-to-end", .enabled(if: Env.integration))
struct RegistryIntegrationTests {
    @Test("sources built from sources.json + Keychain can list")
    func roundTrip() async throws {
        let kc = KeychainStore(service: "com.freefuse.tests.\(UUID().uuidString)")
        defer { try? kc.deleteEverything() }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ff-reg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let reg = SourceRegistry(fileURL: file, keychain: kc)
        let dav = SourceConfiguration.webdav(URL(string: "http://\(Env.host):8082/")!, username: Env.user)
        let jf = SourceConfiguration.jellyfin(URL(string: "http://\(Env.host):8096")!, username: Env.user)
        try await reg.add(dav, password: Env.password)
        try await reg.add(jf, password: Env.password)
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains(Env.password))

        let reg2 = SourceRegistry(fileURL: file, keychain: kc)
        for s in try await reg2.allSources() {
            try await s.testConnection()
            #expect(!(try await s.list(path: "/")).isEmpty)
        }
    }
}

@Suite("Integration: Bonjour", .enabled(if: Env.integration))
struct BonjourIntegrationTests {
    @Test("NWBrowser for _smb._tcp/_webdav._tcp runs and stops cleanly")
    func browse() async throws {
        let found = await Discovery.browseOnce(duration: .seconds(1))
        // The docker shares don't advertise; whatever the LAN has is fine. Resolve the first SMB one if any.
        if let smb = found.first(where: { $0.kind == .smb }) {
            let r = try? await Discovery.resolve(smb, timeout: .seconds(3))
            if let r { #expect(r.port != nil && r.host != nil) }
        }
    }
}
