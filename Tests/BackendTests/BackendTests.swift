import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources
import XCTest
@testable import FreeFuseBackend

private actor FixtureServer: ServerLibrary {
    nonisolated let id: UUID
    nonisolated let kind: MediaSources.SourceKind = .jellyfin
    nonisolated let displayName = "Fixture server"
    private var count = 201
    private var failedPage = false
    private var online = false
    private(set) var reports: [PlaybackEvent] = []
    init(id: UUID) { self.id = id }
    func setFailure(_ value: Bool) { failedPage = value }
    func setOnline(_ value: Bool) { online = value }
    func setCount(_ value: Int) { count = value }
    func authenticate() async throws {}
    func testConnection() async throws {}
    func list(path: String) async throws -> [SourceEntry] { [] }
    func playable(for entry: SourceEntry) async throws -> PlayableItem { throw BackendError.unsupported }
    func libraries() async throws -> [ServerLibraryInfo] { [ServerLibraryInfo(id: "movies", name: "Movies", kind: .movies)] }
    func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem] {
        if failedPage && offset > 0 { throw URLError(.notConnectedToInternet) }
        guard offset < count else { return [] }
        return (offset..<min(count, offset + limit)).map { index in
            ServerItem(id: "\(index)", kind: .movie, title: "Server movie \(index)",
                posterURL: URL(string: "https://fixture.invalid/\(index).jpg?ApiKey=secret"),
                versions: [ServerMediaVersion(id: "v1", width: 1920, height: 1080)], tmdbID: index + 100000)
        }
    }
    func seasons(ofShow showID: String) async throws -> [ServerItem] { [] }
    func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem] { [] }
    func item(id: String) async throws -> ServerItem { ServerItem(id: id, kind: .movie, title: "Server \(id)") }
    func continueWatching(limit: Int) async throws -> [ServerItem] { [] }
    func search(_ query: String, limit: Int) async throws -> [ServerItem] { [] }
    func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem { throw BackendError.unsupported }
    func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws {
        guard online else { throw URLError(.notConnectedToInternet) }
        reports.append(event)
    }
    func groups(kind: ServerGroup.Kind) async throws -> [ServerGroup] {
        [ServerGroup(id: "group", title: "Server group", kind: kind)]
    }
    func items(in group: ServerGroup, offset: Int, limit: Int) async throws -> [ServerItem] {
        if offset > 0 { return [] }
        return [ServerItem(id: "0", kind: .movie, title: "Server movie 0")]
    }
    func extras(of itemID: String) async throws -> [ServerItem] { [] }
    func setPlayed(_ played: Bool, itemID: String) async throws {}
}

private actor ScanFixture: LibraryScanAccess {
    var inventoryValue: ScanInventory
    var failProbe = false
    var probes = 0
    init(_ value: ScanInventory) { inventoryValue = value }
    func update(_ value: ScanInventory) { inventoryValue = value }
    func setFailure(_ value: Bool) { failProbe = value }
    func inventory() async throws -> ScanInventory { inventoryValue }
    func probe(_ file: ScannedFile) async throws -> ProbeResult {
        probes += 1
        if failProbe { throw URLError(.timedOut) }
        return ProbeResult(duration: 20, width: 1920, height: 1080)
    }
}

final class BackendTests: XCTestCase {
    var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    func temp() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true); return url
    }

    func testAudioFailureRemainsInSnapshotAfterSessionCloses() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: dir,
            cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false))
        let session = await backend.playback(url: root.appendingPathComponent("Samples/Engine/avsync.mp4"))
        var processing = session.engine.audioFilters.settings
        processing.centerMixLevel = Double.greatestFiniteMagnitude // out-of-range resampler option must become a visible terminal error
        session.engine.setAudioProcessing(processing)
        try await session.start(muted: true)
        let deadline = Date().addingTimeInterval(5)
        while !(await session.isClosed), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let closed = await session.isClosed
        XCTAssertTrue(closed)
        let snapshot = await session.snapshot()
        XCTAssertNotNil(snapshot.failureMessage)
        XCTAssertTrue(snapshot.state.hasPrefix("failed"))
        XCTAssertEqual(session.engine.state, .idle, "cleanup still releases the failed engine")
        let roundTrip = try JSONDecoder().decode(BackendPlaybackSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(roundTrip.failureMessage, snapshot.failureMessage)
        try await session.close()
    }

    func testLocalScanArtworkPlaybackAndRestart() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let configuration = BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false)
        let backend = try FreeFuseBackend(configuration: configuration)
        var source = SourceConfiguration.local(root.appendingPathComponent("Samples/Movies"))
        source.indexing = SourceIndexingOptions(preCacheArtwork: false)
        try await backend.addSource(source)
        let first = try await backend.scan(connectionID: source.id)
        XCTAssertEqual(first.added, 6); XCTAssertEqual(first.probeFailures, 0)
        let movies = try await backend.store.movies()
        XCTAssertEqual(movies.count, 4)
        XCTAssertEqual(movies.first { $0.movie.title == "The Matrix" }?.versionCount, 2)
        let second = try await backend.scan(connectionID: source.id)
        XCTAssertEqual(second.unchanged, 6); XCTAssertEqual(second.added, 0)
        let movie = try XCTUnwrap(movies.first { $0.movie.title == "Inception" })
        let art = try await backend.prepareArtwork(for: .movie(movie.id))
        XCTAssertGreaterThan(art.width, 0); XCTAssertGreaterThan(art.height, 0)
        let again = try await backend.prepareArtwork(for: .movie(movie.id))
        XCTAssertEqual(art.url, again.url)
        let session = try await backend.playback(for: .movie(movie.id))
        try await session.start(muted: true)
        // Startup takes ~0.2–0.6 s in debug builds under load; poll instead of a fixed sleep so the test checks
        // that playback advances, not how fast this machine happens to be.
        var snapshot = await session.snapshot()
        let deadline = Date().addingTimeInterval(5)
        while snapshot.position <= 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)); snapshot = await session.snapshot() }
        XCTAssertEqual(snapshot.decoder, "native VideoToolbox")
        XCTAssertGreaterThan(snapshot.position, 0)
        try await session.close()
        let reopened = try FreeFuseBackend(configuration: configuration)
        let progress = try await reopened.store.playbackState(for: .movie(movie.id))
        XCTAssertGreaterThan(progress?.position ?? 0, 0)
        let jobs = try await reopened.jobs(); XCTAssertEqual(jobs.filter { $0.state == "finished" }.count, 2)
    }

    /// 文件 › a click on a video opens its page instead of playing: the browsed entry must resolve to the
    /// movie / episode the scan linked it to, including for files in subfolders.
    func testBrowsedFileResolvesToItsLibraryItem() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: dir,
            cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false))
        var source = SourceConfiguration.local(root.appendingPathComponent("Samples/Movies"))
        source.indexing = SourceIndexingOptions(preCacheArtwork: false)
        try await backend.addSource(source)
        _ = try await backend.scan(connectionID: source.id)

        let rootEntries = try await backend.browse(connectionID: source.id)
        let inception = try XCTUnwrap(rootEntries.first { $0.name.hasPrefix("Inception (2010).") && $0.isVideo })
        let inceptionRef = await backend.libraryItem(connectionID: source.id, entry: inception)
        guard case .movie(let inceptionID)? = inceptionRef else {
            return XCTFail("browsed movie file did not resolve to a library item")
        }
        let inceptionDetail = try await backend.store.movieDetail(id: inceptionID)
        XCTAssertEqual(inceptionDetail?.movie.title, "Inception")

        let folder = try XCTUnwrap(rootEntries.first { $0.name == "The Matrix (1999)" && $0.isDirectory })
        let nested = try await backend.browse(connectionID: source.id, path: folder.path)
        let matrix = try XCTUnwrap(nested.first { $0.name.contains("1080p") && $0.isVideo })
        let matrixRef = await backend.libraryItem(connectionID: source.id, entry: matrix)
        guard case .movie(let matrixID)? = matrixRef else {
            return XCTFail("a video in a subfolder did not resolve")
        }
        let matrixDetail = try await backend.store.movieDetail(id: matrixID)
        XCTAssertEqual(matrixDetail?.movie.title, "The Matrix")

        // A path the scan stored differently (symlinks, case) still resolves by name + size.
        var moved = matrix
        moved.path = "/somewhere/else/" + matrix.name
        let movedRef = await backend.libraryItem(connectionID: source.id, entry: moved)
        guard case .movie? = movedRef else { return XCTFail("name + size fallback did not resolve") }

        let unknown = SourceEntry(name: "Nothing Here.mkv", isDirectory: false, size: 1234, path: "/Nothing Here.mkv")
        let missing = await backend.libraryItem(connectionID: source.id, entry: unknown)
        XCTAssertNil(missing)

        // An episode file resolves to the episode page, not to the show.
        let shows = dir.appendingPathComponent("Shows", isDirectory: true)
        let season = shows.appendingPathComponent("Fixture Show/Season 01", isDirectory: true)
        try FileManager.default.createDirectory(at: season, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: root.appendingPathComponent("Samples/Engine/avsync.mp4"),
                                         to: season.appendingPathComponent("Fixture.Show.S01E01.mp4"))
        var showsSource = SourceConfiguration.local(shows)
        showsSource.indexing = SourceIndexingOptions(preCacheArtwork: false)
        try await backend.addSource(showsSource)
        _ = try await backend.scan(connectionID: showsSource.id)
        let showRoot = try await backend.browse(connectionID: showsSource.id)
        let showFolder = try XCTUnwrap(showRoot.first { $0.name == "Fixture Show" && $0.isDirectory })
        let seasonEntries = try await backend.browse(connectionID: showsSource.id, path: showFolder.path)
        let seasonFolder = try XCTUnwrap(seasonEntries.first { $0.isDirectory })
        let seasonFiles = try await backend.browse(connectionID: showsSource.id, path: seasonFolder.path)
        let episodeFile = try XCTUnwrap(seasonFiles.first(where: \.isVideo))
        let episodeRef = await backend.libraryItem(connectionID: showsSource.id, entry: episodeFile)
        guard case .episode(let episodeID)? = episodeRef else { return XCTFail("episode file did not resolve") }
        let episode = try await backend.store.episodeDetail(id: episodeID)
        XCTAssertEqual(episode?.item.episode.seasonNumber, 1)
        XCTAssertEqual(episode?.item.episode.episodeNumber, 1)
    }

    func testExternalPlaybackProgressSurvivesCloseAndLocalHandoffCanRemainPaused() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let configuration = BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false)
        let backend = try FreeFuseBackend(configuration: configuration)
        var source = SourceConfiguration.local(root.appendingPathComponent("Samples/Movies"))
        source.indexing = SourceIndexingOptions(preCacheArtwork: false)
        try await backend.addSource(source); _ = try await backend.scan(connectionID: source.id)
        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first { $0.movie.title == "Inception" })
        let session = try await backend.playback(for: .movie(movie.id))
        try await session.start(muted: true)
        let externalID = try await session.beginExternalPlayback(position: 8, duration: 20, paused: true)
        try await session.updateExternalPlayback(id: externalID, position: 8, duration: 20, paused: true)
        try await Task.sleep(for: .milliseconds(150))
        let external = await session.snapshot()
        XCTAssertEqual(external.position, 8); XCTAssertEqual(external.state, "paused"); XCTAssertEqual(external.decoder, "external")
        XCTAssertEqual(external.hdrOutputStatus, "system-output-unverified")
        XCTAssertEqual(external.atmosStatus, "system-output-unverified")
        try await session.resumeLocalPlayback(at: 8, autoplay: false)
        XCTAssertFalse(session.engine.playbackRequested)
        do { try await session.updateExternalPlayback(id: externalID, position: 1, duration: 20, paused: false); XCTFail("stale relay changed local playback") } catch {}
        let nextID = try await session.beginExternalPlayback(position: 12, duration: 20, paused: false)
        try await session.updateExternalPlayback(id: nextID, position: 12, duration: 20, paused: false)
        try await session.close()
        let restored = try FreeFuseBackend(configuration: configuration)
        let progress = try await restored.store.playbackState(for: .movie(movie.id))
        XCTAssertEqual(progress?.position, 12)
        let stopped = await session.snapshot(); XCTAssertEqual(stopped.position, 12)
    }

    func testLiveWebDAVAndJellyfinBackend() async throws {
        guard ProcessInfo.processInfo.environment["FREEFUSE_IT"] == "1" else { throw XCTSkip("Set FREEFUSE_IT=1 for existing local servers") }
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: KeychainStore(service: "dev.freefuse.backend.test." + UUID().uuidString))
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var webdav = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:8082/")!, username: "ffuser", auth: .digest)
        webdav.indexing = SourceIndexingOptions(preCacheArtwork: false, excludedPaths: ["/Engine", "/DolbyVision", "/TV Shows"])
        var jellyfin = SourceConfiguration.jellyfin(URL(string: "http://127.0.0.1:8096")!, username: "ffuser")
        jellyfin.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        var stage = "webdav registration"
        do {
            try await backend.addSource(webdav, password: "ffpass")
            stage = "webdav scan"
            let scan = try await backend.scan(connectionID: webdav.id)
            XCTAssertEqual(scan.filesFound, 6); XCTAssertEqual(scan.probeFailures, 0)
            let movies = try await backend.store.movies()
            let movie = try XCTUnwrap(movies.first(where: { $0.movie.title == "Interstellar" }))
            stage = "webdav playback"
            let session = try await backend.playback(for: .movie(movie.id))
            try await session.start(muted: true)
            try await Task.sleep(for: .milliseconds(800))
            let snapshot = await session.snapshot(); XCTAssertEqual(snapshot.state, "playing")
            try await session.close()
            try await backend.addSource(jellyfin, password: "ffpass")
            stage = "jellyfin scan"
            let imported = try await backend.scan(connectionID: jellyfin.id)
            XCTAssertGreaterThanOrEqual(imported.filesFound, 9)
            let versions = try await backend.database.reader.read { try Int64.fetchAll($0, sql: "SELECT mediaFileID FROM server_binding WHERE mediaFileID IS NOT NULL") }
            XCTAssertFalse(versions.isEmpty)
            stage = "jellyfin resolve"
            if let file = versions.first { let playable = try await backend.resolve(fileID: file); XCTAssertEqual(playable.url.host, "127.0.0.1") }
        } catch {
            print("Live backend stage:", stage, "error category:", String(describing: error))
            try? await backend.removeSource(connectionID: webdav.id); try? await backend.removeSource(connectionID: jellyfin.id)
            throw error
        }
        try await backend.removeSource(connectionID: webdav.id); try await backend.removeSource(connectionID: jellyfin.id)
    }

    func testPartialInventoryPreservesUnavailableFilesAndProbeRetries() async throws {
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db)
        let source = try await scanner.addLocalSource(path: "/unused-test-source")
        func file(_ path: String) -> ScannedFile { ScannedFile(relativePath: path, url: URL(fileURLWithPath: "/fixture/" + path), size: 10, modifiedAt: Date(timeIntervalSince1970: 1)) }
        let a = file("Private/A (2000).mkv"), b = file("B (2001).mkv")
        let access = ScanFixture(ScanInventory(files: [a, b]))
        await access.setFailure(true)
        let failed = try await scanner.scanAndWait(sourceID: source.id!, access: access)
        XCTAssertEqual(failed.probeFailures, 2)
        await access.setFailure(false)
        let retry = try await scanner.scanAndWait(sourceID: source.id!, access: access)
        XCTAssertEqual(retry.updated, 2)
        await access.update(ScanInventory(files: [b], unavailable: ["Private"]))
        let partial = try await scanner.scanAndWait(sourceID: source.id!, access: access)
        XCTAssertEqual(partial.missing, 0)
        await access.update(ScanInventory(files: [b]))
        let complete = try await scanner.scanAndWait(sourceID: source.id!, access: access)
        XCTAssertEqual(complete.missing, 1)
    }

    func testServerModesPaginationFailureAndDurableReports() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID(); let fake = FixtureServer(id: id)
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), factory: { _, _ in fake })
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var source = SourceConfiguration(id: id, kind: .jellyfin, displayName: "Fixture", url: URL(string: "https://fixture.invalid"), username: "test")
        source.indexing = SourceIndexingOptions(libraryMode: false, preCacheArtwork: false, showInLibrary: false)
        try await backend.addSource(source)
        do { _ = try await backend.scan(connectionID: id); XCTFail("browse-only server must not index") } catch {}
        let directMovies = try await backend.store.movies(); XCTAssertTrue(directMovies.isEmpty)
        // Direct Mode shown in "全部": light sync of titles/versions so it merges with the aggregated library.
        source.indexing = SourceIndexingOptions(libraryMode: false, preCacheArtwork: false)
        try await registry.update(source)
        let light = try await backend.scan(connectionID: id)
        XCTAssertEqual(light.added, 201)
        source.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        try await registry.update(source)
        let summary = try await backend.scan(connectionID: id)
        XCTAssertEqual(summary.added + summary.updated, 201)
        let count = try await backend.store.movies().count; XCTAssertEqual(count, 201)
        let indexed = try await backend.store.movies(); let movie = try XCTUnwrap(indexed.first)
        XCTAssertFalse(movie.movie.posterURL?.contains("secret") ?? true)
        let collectionID = try await backend.database.reader.read { try Int64.fetchOne($0, sql: "SELECT collectionID FROM server_group WHERE kind = 'collection'")! }
        do { try await backend.store.updateCollection(id: collectionID, name: "changed"); XCTFail("server collection is read-only") } catch LibraryActionError.serverManagedGroup {}
        try await backend.setIndexing(connectionID: id, options: SourceIndexingOptions(libraryMode: false, showInLibrary: false))
        let hidden = try await backend.store.movies(); XCTAssertTrue(hidden.isEmpty)
        try await backend.setIndexing(connectionID: id, options: SourceIndexingOptions(libraryMode: true, preCacheArtwork: false))

        await fake.setFailure(true)
        do { _ = try await backend.scan(connectionID: id); XCTFail("partial page failure must fail scan") } catch {}
        let afterFailure = try await backend.store.movies().count; XCTAssertEqual(afterFailure, 201)
        let report = PlaybackReport(itemID: "0", position: 5, duration: 20, isPaused: false, playSessionID: "stable-session")
        try await backend.enqueueReport(connection: id, event: .start, report: report)
        try await backend.enqueueReport(connection: id, event: .progress, report: report)
        try await backend.enqueueReport(connection: id, event: .stop, report: report)
        try await backend.flushPlaybackReports()
        let pending = try await backend.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_playback") }; XCTAssertEqual(pending, 3)
        await fake.setOnline(true)
        try await backend.flushPlaybackReports()
        let reports = await fake.reports; XCTAssertEqual(reports, [.start, .progress, .stop])
        let remaining = try await backend.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_playback") }; XCTAssertEqual(remaining, 0)
    }

    func testHTTPSourceBlocksHTTPSDowngradeAndStripsCrossOriginHeaders() throws {
        final class RedirectRangeStub: URLProtocol, @unchecked Sendable {
            static let lock = NSLock()
            static var seenHeaders: [String: [String: String]] = [:]
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let key = "\(url.scheme ?? "")://\(url.host ?? ""):\(url.port ?? (url.scheme == "https" ? 443 : 80))\(url.path)"
                Self.lock.withLock { Self.seenHeaders[key] = request.allHTTPHeaderFields ?? [:] }

                func redirect(to target: URL) {
                    var nextReq = URLRequest(url: target)
                    nextReq.allHTTPHeaderFields = request.allHTTPHeaderFields
                    let resp = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
                    client?.urlProtocol(self, wasRedirectedTo: nextReq, redirectResponse: resp)
                }

                if url.host == "dl-pc.quark.cn", url.path == "/cross-host.mkv" {
                    redirect(to: URL(string: "https://cdn-other.example/cross-host.mkv")!)
                    return
                }
                if url.host == "dl-pc.quark.cn", url.port == nil, url.path == "/cross-port.mkv" {
                    redirect(to: URL(string: "https://dl-pc.quark.cn:8443/cross-port.mkv")!)
                    return
                }
                if url.host == "dl-pc.quark.cn", url.path == "/downgrade.mkv" {
                    redirect(to: URL(string: "http://cdn-other.example/downgrade.mkv")!)
                    return
                }
                if (url.host == "cdn-other.example" && url.scheme == "https")
                    || (url.host == "dl-pc.quark.cn" && url.port == 8443 && url.scheme == "https") {
                    let payload = Data("0123456789".utf8)
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 206,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Range": "bytes 0-0/\(payload.count)",
                            "Content-Length": "1",
                        ]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: Data([payload[0]]))
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        RedirectRangeStub.lock.withLock { RedirectRangeStub.seenHeaders = [:] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RedirectRangeStub.self]
        let authHeaders = [
            "Cookie": "sid=quark-secret",
            "Authorization": "Bearer bearer-secret",
            "Referer": "https://pan.quark.cn/",
        ]

        // 1) Cross-host HTTPS redirect strips Cookie & Authorization while keeping Referer.
        let srcHost = try HTTPSource(
            url: URL(string: "https://dl-pc.quark.cn/cross-host.mkv")!,
            headers: authHeaders,
            configuration: config,
            recoveryPolicy: HTTPRecoveryPolicy(maximumRetries: 0),
            allowCrossOriginRedirects: true
        )
        XCTAssertEqual(srcHost.size, 10)
        let seen1 = RedirectRangeStub.lock.withLock { RedirectRangeStub.seenHeaders }
        XCTAssertEqual(seen1["https://dl-pc.quark.cn:443/cross-host.mkv"]?["Cookie"], "sid=quark-secret")
        XCTAssertEqual(seen1["https://dl-pc.quark.cn:443/cross-host.mkv"]?["Authorization"], "Bearer bearer-secret")
        XCTAssertNil(seen1["https://cdn-other.example:443/cross-host.mkv"]?["Cookie"])
        XCTAssertNil(seen1["https://cdn-other.example:443/cross-host.mkv"]?["Authorization"])
        XCTAssertEqual(seen1["https://cdn-other.example:443/cross-host.mkv"]?["Referer"], "https://pan.quark.cn/")

        // 2) Cross-port HTTPS redirect on same host also strips Cookie & Authorization.
        let srcPort = try HTTPSource(
            url: URL(string: "https://dl-pc.quark.cn/cross-port.mkv")!,
            headers: authHeaders,
            configuration: config,
            recoveryPolicy: HTTPRecoveryPolicy(maximumRetries: 0),
            allowCrossOriginRedirects: true
        )
        XCTAssertEqual(srcPort.size, 10)
        let seen2 = RedirectRangeStub.lock.withLock { RedirectRangeStub.seenHeaders }
        XCTAssertNil(seen2["https://dl-pc.quark.cn:8443/cross-port.mkv"]?["Cookie"])
        XCTAssertNil(seen2["https://dl-pc.quark.cn:8443/cross-port.mkv"]?["Authorization"])

        // 3) HTTPS -> HTTP downgrade redirect is rejected and fails without issuing plaintext request.
        XCTAssertThrowsError(
            try HTTPSource(
                url: URL(string: "https://dl-pc.quark.cn/downgrade.mkv")!,
                headers: authHeaders,
                configuration: config,
                recoveryPolicy: HTTPRecoveryPolicy(maximumRetries: 0),
                allowCrossOriginRedirects: true
            )
        )
        let seen3 = RedirectRangeStub.lock.withLock { RedirectRangeStub.seenHeaders }
        XCTAssertNil(seen3["http://cdn-other.example:80/downgrade.mkv"])
    }

    func testNASAntiDeletionEndToEndWithRealGRDB() async throws {
        enum SyncMode: Sendable {
            case initialComplete
            case shortPageNoTotalNoHasMore
            case partialDuplicatePage
            case malformedEpisodeRow
        }
        final class NASStub: URLProtocol, @unchecked Sendable {
            static let lock = NSLock()
            static var mode: SyncMode = .initialComplete
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let mode = Self.lock.withLock { Self.mode }
                let bodyData: Data? = request.httpBody ?? request.httpBodyStream.map { stream in
                    stream.open(); defer { stream.close() }
                    var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: buf.count)
                        if n <= 0 { break }
                        data.append(buf, count: n)
                    }
                    return data
                }
                let bodyObj = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                let page = bodyObj["page"] as? Int ?? 1
                let json: String
                switch url.path {
                case "/v/api/v1/mediadb/list":
                    json = #"{"code":0,"data":[{"guid":"lib-main","name":"NAS影库","type":"mixed"}]}"#
                case "/v/api/v1/item/list":
                    switch mode {
                    case .initialComplete:
                        json = #"{"code":0,"data":{"total":3,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"media_list":[{"guid":"v1","width":1920,"height":1080}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"media_list":[{"guid":"v2","width":3840,"height":2160}]},{"guid":"s1","title":"Three Body","type":"tv","year":2023}]}}"#
                    case .shortPageNoTotalNoHasMore:
                        if page == 1 {
                            // Short page with NO total and NO has_more: only returns m1, omitting m2 and s1.
                            json = #"{"code":0,"data":{"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"media_list":[{"guid":"v1","width":1920,"height":1080}]}]}}"#
                        } else {
                            json = #"{"code":0,"data":{"list":[]}}"#
                        }
                    case .partialDuplicatePage:
                        if page == 1 {
                            json = #"{"code":0,"data":{"has_more":true,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"media_list":[{"guid":"v1","width":1920,"height":1080}]}]}}"#
                        } else {
                            // Partial duplicate page (m1 repeated alongside m2), omits s1.
                            json = #"{"code":0,"data":{"has_more":false,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"media_list":[{"guid":"v1","width":1920,"height":1080}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"media_list":[{"guid":"v2","width":3840,"height":2160}]}]}}"#
                        }
                    case .malformedEpisodeRow:
                        json = #"{"code":0,"data":{"total":3,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"media_list":[{"guid":"v1","width":1920,"height":1080}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"media_list":[{"guid":"v2","width":3840,"height":2160}]},{"guid":"s1","title":"Three Body","type":"tv","year":2023}]}}"#
                    }
                case "/v/api/v1/season/list":
                    json = #"{"code":0,"data":[{"guid":"sea1","title":"Season 1","type":"season","season_number":1}]}"#
                case "/v/api/v1/episode/list":
                    if mode == .malformedEpisodeRow {
                        json = #"{"code":0,"data":[{"guid":"ep1","title":"Episode 1","type":"episode","season_number":1,"episode_number":1,"media_list":[{"guid":"ev1"}]},{"corrupted":true}]}"#
                    } else {
                        json = #"{"code":0,"data":[{"guid":"ep1","title":"Episode 1","type":"episode","season_number":1,"episode_number":1,"media_list":[{"guid":"ev1"}]},{"guid":"ep2","title":"Episode 2","type":"episode","season_number":1,"episode_number":2,"media_list":[{"guid":"ev2"}]}]}"#
                    }
                default:
                    let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(json.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "dev.freefuse.backend.nas.antidelete." + UUID().uuidString)
        defer { try? keys.deleteEverything() }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [NASStub.self]
        let urlSession = URLSession(configuration: sessionCfg)
        defer { urlSession.invalidateAndCancel() }

        let sourceID = UUID()
        let fnosClient = try FnOSClient(
            id: sourceID,
            displayName: "飞牛 NAS",
            serverURL: URL(string: "https://nas.local:5666")!,
            username: "alice",
            accessToken: "valid-token",
            keychain: keys,
            session: urlSession
        )
        let registry = SourceRegistry(
            fileURL: dir.appendingPathComponent("sources.json"),
            keychain: keys,
            factory: { _, _ in fnosClient }
        )
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )

        var config = SourceConfiguration(id: sourceID, kind: .fnos, displayName: "飞牛 NAS", url: URL(string: "https://nas.local:5666")!, username: "alice")
        config.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        try await backend.addSource(config)

        // Initial authoritative sync populates 2 movies + 1 series (2 episodes) = 4 media_file rows.
        NASStub.lock.withLock { NASStub.mode = .initialComplete }
        let initial = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(initial.added, 4)
        XCTAssertEqual(initial.missing, 0)

        func snapshotDB() async throws -> (movies: Int, series: Int, episodes: Int, missingFiles: Int, totalFiles: Int) {
            try await backend.database.reader.read { db in
                let movies = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM movie") ?? 0
                let series = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM series") ?? 0
                let episodes = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM episode") ?? 0
                let missingFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file WHERE isMissing = 1") ?? 0
                let totalFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file") ?? 0
                return (movies, series, episodes, missingFiles, totalFiles)
            }
        }

        let baseline = try await snapshotDB()
        XCTAssertEqual(baseline.movies, 2)
        XCTAssertEqual(baseline.series, 1)
        XCTAssertEqual(baseline.episodes, 2)
        XCTAssertEqual(baseline.missingFiles, 0)
        XCTAssertEqual(baseline.totalFiles, 4)

        // Scenario A: Short page with NO total and NO has_more -> merges seen item, 0 deletions, 0 missing.
        NASStub.lock.withLock { NASStub.mode = .shortPageNoTotalNoHasMore }
        let shortSync = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(shortSync.missing, 0)
        let afterShort = try await snapshotDB()
        XCTAssertEqual(afterShort.movies, 2)
        XCTAssertEqual(afterShort.series, 1)
        XCTAssertEqual(afterShort.episodes, 2)
        XCTAssertEqual(afterShort.missingFiles, 0)
        XCTAssertEqual(afterShort.totalFiles, 4)

        // Scenario B: Partial duplicate page -> merges seen items, 0 deletions, 0 missing.
        NASStub.lock.withLock { NASStub.mode = .partialDuplicatePage }
        let dupSync = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(dupSync.missing, 0)
        let afterDup = try await snapshotDB()
        XCTAssertEqual(afterDup.movies, 2)
        XCTAssertEqual(afterDup.series, 1)
        XCTAssertEqual(afterDup.episodes, 2)
        XCTAssertEqual(afterDup.missingFiles, 0)
        XCTAssertEqual(afterDup.totalFiles, 4)

        // Scenario C: Malformed episode row -> throws decoding error, 0 deletions, 0 missing.
        NASStub.lock.withLock { NASStub.mode = .malformedEpisodeRow }
        do {
            _ = try await backend.scan(connectionID: sourceID)
            XCTFail("Expected malformed episode row to fail synchronizeServer")
        } catch {
            // expected
        }
        let afterBadEpisode = try await snapshotDB()
        XCTAssertEqual(afterBadEpisode.movies, 2)
        XCTAssertEqual(afterBadEpisode.series, 1)
        XCTAssertEqual(afterBadEpisode.episodes, 2)
        XCTAssertEqual(afterBadEpisode.missingFiles, 0)
        XCTAssertEqual(afterBadEpisode.totalFiles, 4)
    }

    func testNASTruncatedSublistAntiDeletionEndToEndWithRealGRDB() async throws {
        enum SublistMode: Sendable {
            case initialComplete
            case truncatedDeclaredTotal
            case truncatedMissingTotal
        }
        final class TruncatedSublistStub: URLProtocol, @unchecked Sendable {
            static let lock = NSLock()
            static var mode: SublistMode = .initialComplete
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let mode = Self.lock.withLock { Self.mode }
                let json: String
                switch url.path {
                case "/v/api/v1/mediadb/list":
                    json = #"{"code":0,"data":[{"guid":"lib-main","name":"NAS影库","type":"mixed"}]}"#
                case "/v/api/v1/item/list":
                    // Top-level listing is always complete and authoritative (total == 3).
                    json = #"{"code":0,"data":{"total":3,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"media_list":[{"guid":"v1","width":1920,"height":1080}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"media_list":[{"guid":"v2","width":3840,"height":2160}]},{"guid":"s1","title":"Three Body","type":"tv","year":2023}]}}"#
                case "/v/api/v1/season/list":
                    json = #"{"code":0,"data":{"total":1,"list":[{"guid":"sea1","title":"Season 1","type":"season","season_number":1}]}}"#
                case "/v/api/v1/episode/list":
                    switch mode {
                    case .initialComplete:
                        json = #"{"code":0,"data":{"total":2,"list":[{"guid":"ep1","title":"Episode 1","type":"episode","season_number":1,"episode_number":1,"media_list":[{"guid":"ev1"}]},{"guid":"ep2","title":"Episode 2","type":"episode","season_number":1,"episode_number":2,"media_list":[{"guid":"ev2"}]}]}}"#
                    case .truncatedDeclaredTotal:
                        // Valid format, but truncated: declares total=2 while only returning ep1.
                        json = #"{"code":0,"data":{"total":2,"list":[{"guid":"ep1","title":"Episode 1","type":"episode","season_number":1,"episode_number":1,"media_list":[{"guid":"ev1"}]}]}}"#
                    case .truncatedMissingTotal:
                        // Valid format, omits total/count and silently drops ep2.
                        json = #"{"code":0,"data":[{"guid":"ep1","title":"Episode 1","type":"episode","season_number":1,"episode_number":1,"media_list":[{"guid":"ev1"}]}]}"#
                    }
                default:
                    let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(json.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "dev.freefuse.backend.nas.sublist." + UUID().uuidString)
        defer { try? keys.deleteEverything() }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [TruncatedSublistStub.self]
        let urlSession = URLSession(configuration: sessionCfg)
        defer { urlSession.invalidateAndCancel() }

        let sourceID = UUID()
        let fnosClient = try FnOSClient(
            id: sourceID,
            displayName: "飞牛 NAS",
            serverURL: URL(string: "https://nas.local:5666")!,
            username: "alice",
            accessToken: "valid-token",
            keychain: keys,
            session: urlSession
        )
        let registry = SourceRegistry(
            fileURL: dir.appendingPathComponent("sources.json"),
            keychain: keys,
            factory: { _, _ in fnosClient }
        )
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )

        var config = SourceConfiguration(id: sourceID, kind: .fnos, displayName: "飞牛 NAS", url: URL(string: "https://nas.local:5666")!, username: "alice")
        config.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        try await backend.addSource(config)

        func snapshotDB() async throws -> (movies: Int, series: Int, episodes: Int, missingFiles: Int, totalFiles: Int) {
            try await backend.database.reader.read { db in
                let movies = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM movie") ?? 0
                let series = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM series") ?? 0
                let episodes = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM episode") ?? 0
                let missingFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file WHERE isMissing = 1") ?? 0
                let totalFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file") ?? 0
                return (movies, series, episodes, missingFiles, totalFiles)
            }
        }

        // Initial complete sync: 2 movies + 1 series (2 episodes) = 4 files.
        TruncatedSublistStub.lock.withLock { TruncatedSublistStub.mode = .initialComplete }
        let initial = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(initial.added, 4)
        XCTAssertEqual(initial.missing, 0)

        // Scenario 1: Top-level complete, episode sublist valid JSON but truncated (1 of declared 2).
        TruncatedSublistStub.lock.withLock { TruncatedSublistStub.mode = .truncatedDeclaredTotal }
        let sync1 = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(sync1.missing, 0)
        let after1 = try await snapshotDB()
        XCTAssertEqual(after1.movies, 2)
        XCTAssertEqual(after1.series, 1)
        XCTAssertEqual(after1.episodes, 2)
        XCTAssertEqual(after1.missingFiles, 0)
        XCTAssertEqual(after1.totalFiles, 4)

        // Scenario 2: Top-level complete, episode sublist valid JSON but missing total/count and missing ep2.
        TruncatedSublistStub.lock.withLock { TruncatedSublistStub.mode = .truncatedMissingTotal }
        let sync2 = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(sync2.missing, 0)
        let after2 = try await snapshotDB()
        XCTAssertEqual(after2.movies, 2)
        XCTAssertEqual(after2.series, 1)
        XCTAssertEqual(after2.episodes, 2)
        XCTAssertEqual(after2.missingFiles, 0)
        XCTAssertEqual(after2.totalFiles, 4)
    }

    func testNASMovieTruncatedVersionsAntiDeletionWithRealGRDB() async throws {
        enum VersionMode: Sendable {
            case initialComplete
            case truncatedDeclaredTotal
            case truncatedMissingFlag
            case authoritativeRemoval
        }
        final class MovieVersionsStub: URLProtocol, @unchecked Sendable {
            static let lock = NSLock()
            static var mode: VersionMode = .initialComplete
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let url = request.url!
                let mode = Self.lock.withLock { Self.mode }
                let json: String
                switch url.path {
                case "/v/api/v1/mediadb/list":
                    json = #"{"code":0,"data":[{"guid":"lib-movies","name":"电影库","type":"movies"}]}"#
                case "/v/api/v1/item/list":
                    switch mode {
                    case .initialComplete:
                        // Top-level complete (total == 2), m1 has 2 versions, m2 has 1 version.
                        json = #"{"code":0,"data":{"total":2,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"total_versions":2,"media_list":[{"guid":"v1","width":1920,"height":1080},{"guid":"v2","width":3840,"height":2160}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"total_versions":1,"media_list":[{"guid":"v3","width":3840,"height":2160}]}]}}"#
                    case .truncatedDeclaredTotal:
                        // Top-level complete (total == 2), but m1 versions truncated: declares total_versions=2 while only returning v1.
                        json = #"{"code":0,"data":{"total":2,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"total_versions":2,"media_list":[{"guid":"v1","width":1920,"height":1080}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"total_versions":1,"media_list":[{"guid":"v3","width":3840,"height":2160}]}]}}"#
                    case .truncatedMissingFlag:
                        // Top-level complete (total == 2), m1 omits total_versions / completeness flags and returns only v1.
                        json = #"{"code":0,"data":{"total":2,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"media_list":[{"guid":"v1","width":1920,"height":1080}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"total_versions":1,"media_list":[{"guid":"v3","width":3840,"height":2160}]}]}}"#
                    case .authoritativeRemoval:
                        // Top-level complete (total == 2), m1 authoritatively declares total_versions=1 (v2 truly removed).
                        json = #"{"code":0,"data":{"total":2,"list":[{"guid":"m1","title":"Inception","type":"movie","year":2010,"total_versions":1,"media_list":[{"guid":"v1","width":1920,"height":1080}]},{"guid":"m2","title":"Interstellar","type":"movie","year":2014,"total_versions":1,"media_list":[{"guid":"v3","width":3840,"height":2160}]}]}}"#
                    }
                default:
                    let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocolDidFinishLoading(self)
                    return
                }
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(json.utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }

        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let keys = KeychainStore(service: "dev.freefuse.backend.nas.versions." + UUID().uuidString)
        defer { try? keys.deleteEverything() }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.protocolClasses = [MovieVersionsStub.self]
        let urlSession = URLSession(configuration: sessionCfg)
        defer { urlSession.invalidateAndCancel() }

        let sourceID = UUID()
        let fnosClient = try FnOSClient(
            id: sourceID,
            displayName: "飞牛 NAS",
            serverURL: URL(string: "https://nas.local:5666")!,
            username: "alice",
            accessToken: "valid-token",
            keychain: keys,
            session: urlSession
        )
        let registry = SourceRegistry(
            fileURL: dir.appendingPathComponent("sources.json"),
            keychain: keys,
            factory: { _, _ in fnosClient }
        )
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )

        var config = SourceConfiguration(id: sourceID, kind: .fnos, displayName: "飞牛 NAS", url: URL(string: "https://nas.local:5666")!, username: "alice")
        config.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        try await backend.addSource(config)

        func snapshotDB() async throws -> (movies: Int, missingFiles: Int, totalFiles: Int) {
            try await backend.database.reader.read { db in
                let movies = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM movie") ?? 0
                let missingFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file WHERE isMissing = 1") ?? 0
                let totalFiles = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM media_file") ?? 0
                return (movies, missingFiles, totalFiles)
            }
        }

        // Initial complete sync: 2 movies, 3 version files (v1, v2, v3).
        MovieVersionsStub.lock.withLock { MovieVersionsStub.mode = .initialComplete }
        let initial = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(initial.added, 3)
        XCTAssertEqual(initial.missing, 0)
        let baseline = try await snapshotDB()
        XCTAssertEqual(baseline.movies, 2)
        XCTAssertEqual(baseline.totalFiles, 3)
        XCTAssertEqual(baseline.missingFiles, 0)

        // Scenario 1: Top-level complete, m1 versions truncated (total_versions=2, only v1 returned) -> 0 deleted, 0 missing.
        MovieVersionsStub.lock.withLock { MovieVersionsStub.mode = .truncatedDeclaredTotal }
        let sync1 = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(sync1.missing, 0)
        let after1 = try await snapshotDB()
        XCTAssertEqual(after1.movies, 2)
        XCTAssertEqual(after1.totalFiles, 3)
        XCTAssertEqual(after1.missingFiles, 0)

        // Scenario 2: Top-level complete, m1 omits total_versions / completeness flags and returns only v1 -> 0 deleted, 0 missing.
        MovieVersionsStub.lock.withLock { MovieVersionsStub.mode = .truncatedMissingFlag }
        let sync2 = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(sync2.missing, 0)
        let after2 = try await snapshotDB()
        XCTAssertEqual(after2.movies, 2)
        XCTAssertEqual(after2.totalFiles, 3)
        XCTAssertEqual(after2.missingFiles, 0)

        // Scenario 3: Top-level complete AND m1 authoritatively confirms total_versions=1 -> v2 marked missing.
        MovieVersionsStub.lock.withLock { MovieVersionsStub.mode = .authoritativeRemoval }
        let sync3 = try await backend.scan(connectionID: sourceID)
        XCTAssertEqual(sync3.missing, 1)
        let after3 = try await snapshotDB()
        XCTAssertEqual(after3.movies, 2)
        XCTAssertEqual(after3.totalFiles, 3)
        XCTAssertEqual(after3.missingFiles, 1)
    }
}
