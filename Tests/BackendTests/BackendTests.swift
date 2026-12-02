import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources
import Network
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
        source.indexing = SourceIndexingOptions(preCacheArtwork: false, skipFrameExtractionOnProtectedDisk: false)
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
        source.indexing = SourceIndexingOptions(preCacheArtwork: false, skipFrameExtractionOnProtectedDisk: false)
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
        source.indexing = SourceIndexingOptions(preCacheArtwork: false, skipFrameExtractionOnProtectedDisk: false)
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

    // MARK: - Sub-M2A Integration Tests (302 Cross-Origin, STRM, SkipProbe, Disc Folding)

    private final class LoopbackHTTPServer: @unchecked Sendable {
        struct RecordedRequest: Sendable {
            let method: String
            let path: String
            let headers: [String: String]
        }

        private let listener: NWListener
        private let queue = DispatchQueue(label: "freefuse.test.loopback")
        private let lock = NSLock()
        private var recorded: [RecordedRequest] = []
        private let handler: @Sendable (RecordedRequest, Data) -> (status: Int, headers: [String: String], body: Data)
        private(set) var port: UInt16 = 0

        init(handler: @escaping @Sendable (RecordedRequest, Data) -> (status: Int, headers: [String: String], body: Data)) throws {
            self.handler = handler
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: .any)
            self.listener = l
            let ready = DispatchSemaphore(value: 0)
            let portBox = LockedValue<UInt16>(0)
            l.stateUpdateHandler = { state in
                if case .ready = state {
                    portBox.value = l.port?.rawValue ?? 0
                    ready.signal()
                } else if case .failed = state {
                    ready.signal()
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.start(queue: queue)
            _ = ready.wait(timeout: .now() + 5)
            port = portBox.value
            if port == 0 {
                l.cancel()
                throw BackendError.invalidResource
            }
        }

        deinit {
            listener.cancel()
        }

        var requests: [RecordedRequest] {
            lock.withLock { recorded }
        }

        func clearRequests() {
            lock.withLock { recorded.removeAll() }
        }

        private func handle(_ conn: NWConnection) {
            conn.start(queue: queue)
            receiveHeaders(conn, buffer: Data())
        }

        private func receiveHeaders(_ conn: NWConnection, buffer: Data) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                var buf = buffer
                if let data { buf.append(data) }
                let sep = Data("\r\n\r\n".utf8)
                if let range = buf.range(of: sep) {
                    let headerData = buf[..<range.lowerBound]
                    let remainder = Data(buf[range.upperBound...])
                    let headerText = String(decoding: headerData, as: UTF8.self)
                    let lines = headerText.components(separatedBy: "\r\n")
                    let requestLine = lines.first?.split(separator: " ") ?? []
                    let method = requestLine.count > 0 ? String(requestLine[0]) : "GET"
                    let rawTarget = requestLine.count > 1 ? String(requestLine[1]) : "/"
                    let target = rawTarget.removingPercentEncoding ?? rawTarget
                    var headers: [String: String] = [:]
                    for line in lines.dropFirst() {
                        if let colon = line.firstIndex(of: ":") {
                            let k = line[..<colon].trimmingCharacters(in: .whitespaces)
                            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                            headers[k] = v
                        }
                    }
                    let contentLength = headers.first { $0.key.lowercased() == "content-length" }.flatMap { Int($0.value) } ?? 0
                    let rec = RecordedRequest(method: method, path: target, headers: headers)
                    if remainder.count >= contentLength {
                        self.respond(conn, request: rec, body: Data(remainder.prefix(contentLength)))
                    } else {
                        self.receiveBody(conn, request: rec, buffer: remainder, contentLength: contentLength)
                    }
                    return
                }
                if isComplete || error != nil { conn.cancel(); return }
                self.receiveHeaders(conn, buffer: buf)
            }
        }

        private func receiveBody(_ conn: NWConnection, request: RecordedRequest, buffer: Data, contentLength: Int) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                var buf = buffer
                if let data { buf.append(data) }
                if buf.count >= contentLength || isComplete || error != nil {
                    self.respond(conn, request: request, body: Data(buf.prefix(contentLength)))
                    return
                }
                self.receiveBody(conn, request: request, buffer: buf, contentLength: contentLength)
            }
        }

        private func respond(_ conn: NWConnection, request: RecordedRequest, body: Data) {
            lock.withLock { recorded.append(request) }
            let reply = handler(request, body)
            let reason = switch reply.status {
            case 200: "OK"
            case 204: "No Content"
            case 206: "Partial Content"
            case 207: "Multi-Status"
            case 302: "Found"
            case 401: "Unauthorized"
            case 404: "Not Found"
            default: "Status"
            }
            var raw = "HTTP/1.1 \(reply.status) \(reason)\r\n"
            raw += "Content-Length: \(reply.body.count)\r\n"
            raw += "Connection: close\r\n"
            for (k, v) in reply.headers {
                raw += "\(k): \(v)\r\n"
            }
            raw += "\r\n"
            var payload = Data(raw.utf8)
            payload.append(reply.body)
            conn.send(content: payload, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    private static func serveRange(_ fileData: Data, request: LoopbackHTTPServer.RecordedRequest) -> (status: Int, headers: [String: String], body: Data) {
        let rangeVal = request.headers.first { $0.key.lowercased() == "range" }?.value
        if let rangeVal, rangeVal.hasPrefix("bytes=") {
            let parts = rangeVal.dropFirst(6).split(separator: "-")
            let start = Int(parts.first ?? "0") ?? 0
            let requestedEnd = parts.count > 1 ? (Int(parts[1]) ?? (fileData.count - 1)) : (fileData.count - 1)
            let end = min(requestedEnd, fileData.count - 1)
            guard start >= 0, start <= end, end < fileData.count else {
                return (416, ["Content-Range": "bytes */\(fileData.count)"], Data())
            }
            let slice = fileData.subdata(in: start..<(end + 1))
            return (206, [
                "Accept-Ranges": "bytes",
                "Content-Range": "bytes \(start)-\(end)/\(fileData.count)",
                "Content-Type": "video/mp4",
            ], slice)
        }
        return (200, ["Accept-Ranges": "bytes", "Content-Type": "video/mp4"], fileData)
    }

    func testDualPortMock302CrossOriginWebDAVAndEmbyPlaybackZeroHeaderLeak() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let sampleData = try Data(contentsOf: root.appendingPathComponent("Samples/Engine/avsync.mp4"))
        let subtitleData = Data("1\n00:00:00,000 --> 00:00:01,500\nCrossOriginSub\n".utf8)

        let serverB = try LoopbackHTTPServer { req, _ in
            if req.path == "/cdn/avsync.mp4" {
                return Self.serveRange(sampleData, request: req)
            }
            if req.path == "/cdn/sub.srt" {
                return (200, ["Content-Type": "text/plain"], subtitleData)
            }
            return (404, [:], Data())
        }
        let portB = serverB.port

        let serverA = try LoopbackHTTPServer { req, _ in
            if req.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Inception%20(2010).mp4</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(sampleData.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Inception%20(2010).zh.srt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(subtitleData.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
                return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            if req.path == "/dav/Inception%20(2010).mp4" || req.path == "/dav/Inception (2010).mp4" {
                return (302, ["Location": "http://127.0.0.1:\(portB)/cdn/avsync.mp4"], Data())
            }
            if req.path == "/dav/Inception%20(2010).zh.srt" || req.path == "/dav/Inception (2010).zh.srt" {
                return (302, ["Location": "http://127.0.0.1:\(portB)/cdn/sub.srt"], Data())
            }
            if req.path == "/Items/m1/PlaybackInfo" {
                let json = #"{"PlaySessionId":"emby-ps1","MediaSources":[{"Id":"v1","SupportsDirectPlay":true,"SupportsDirectStream":true,"DirectStreamUrl":"http://127.0.0.1:\#(portB)/cdn/avsync.mp4"}]}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            if req.path.hasPrefix("/Users/uid/Items/m1") || req.path.hasPrefix("/Items/m1") {
                let json = #"{"Id":"m1","Name":"Emby Redirect Movie","Type":"Movie","MediaSources":[{"Id":"v1","Container":"mp4","Size":\#(sampleData.count),"MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264","Width":320,"Height":240},{"Index":1,"Type":"Audio","Codec":"aac"}]}]}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            if req.path.hasPrefix("/Sessions/Playing") {
                return (204, [:], Data())
            }
            return (404, [:], Data())
        }

        let keys = KeychainStore(service: "dev.freefuse.backend.302." + UUID().uuidString)
        defer { try? keys.deleteEverything() }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )

        // 1) WebDAV 302 cross-origin video + subtitle playback
        var webdav = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(serverA.port)/dav/")!, username: "alice", auth: .basic)
        webdav.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)
        try await backend.addSource(webdav, password: "secret-password")
        let scan = try await backend.scan(connectionID: webdav.id)
        XCTAssertEqual(scan.added, 1)

        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first)
        let session = try await backend.playback(for: .movie(movie.id))
        try await session.start(muted: true)
        let deadline = Date().addingTimeInterval(5)
        var snap = await session.snapshot()
        while snap.position <= 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            snap = await session.snapshot()
        }
        XCTAssertGreaterThan(snap.position, 0)
        try await session.close()

        let cdnRequests1 = serverB.requests
        XCTAssertTrue(cdnRequests1.contains { $0.path == "/cdn/avsync.mp4" })
        XCTAssertTrue(cdnRequests1.contains { $0.path == "/cdn/sub.srt" })
        let sensitive = HTTPHeaderSanitizer.sensitiveAuthHeaderNames
        for req in cdnRequests1 {
            for k in req.headers.keys {
                XCTAssertFalse(sensitive.contains(k.lowercased()), "WebDAV 302 leaked sensitive header \(k) to Server B on \(req.path)")
            }
        }

        // 2) Emby cross-origin DirectStreamUrl playback
        serverB.clearRequests()
        let embyID = UUID()
        let emby = JellyfinSource(
            id: embyID,
            displayName: "Emby Mock",
            serverURL: URL(string: "http://127.0.0.1:\(serverA.port)")!,
            username: "alice",
            flavor: .emby,
            accessToken: "emby-secret-token",
            userID: "uid"
        )
        let embyReg = SourceRegistry(fileURL: dir.appendingPathComponent("emby-sources.json"), keychain: keys, factory: { _, _ in emby })
        let embyBackend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir.appendingPathComponent("emby-db"), cacheDirectory: dir.appendingPathComponent("emby-cache"), onlineMetadata: false),
            registry: embyReg
        )
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("emby-db"), withIntermediateDirectories: true)
        try await embyBackend.addSource(SourceConfiguration(id: embyID, kind: .emby, displayName: "Emby Mock", url: URL(string: "http://127.0.0.1:\(serverA.port)")!, username: "alice"))
        let embySession = try await embyBackend.playbackServer(connectionID: embyID, itemID: "m1", options: .init(mode: .automatic))
        try await embySession.start(muted: true)
        let embyDeadline = Date().addingTimeInterval(5)
        var embySnap = await embySession.snapshot()
        while embySnap.position <= 0, Date() < embyDeadline {
            try await Task.sleep(for: .milliseconds(20))
            embySnap = await embySession.snapshot()
        }
        XCTAssertGreaterThan(embySnap.position, 0)
        try await embySession.close()

        let cdnRequests2 = serverB.requests
        XCTAssertTrue(cdnRequests2.contains { $0.path == "/cdn/avsync.mp4" })
        for req in cdnRequests2 {
            for k in req.headers.keys {
                XCTAssertFalse(sensitive.contains(k.lowercased()), "Emby 302 leaked sensitive header \(k) to Server B")
            }
        }

        // 3) ResourceReader rejects HTTPS -> HTTP downgrade and cross-origin when disabled
        final class ResourceRedirectStub: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                let target = URL(string: "http://cdn.example/sub.srt")!
                var next = URLRequest(url: target)
                next.allHTTPHeaderFields = request.allHTTPHeaderFields
                let resp = HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: resp)
            }
        }
        let stubCfg = URLSessionConfiguration.ephemeral
        stubCfg.protocolClasses = [ResourceRedirectStub.self]
        do {
            _ = try await ResourceReader.read(
                PlayableItem(url: URL(string: "https://origin.example/sub.srt")!, allowsCrossOriginRedirects: true),
                limit: 1024,
                configuration: stubCfg
            )
            XCTFail("Expected HTTPS->HTTP downgrade to be rejected by ResourceReader")
        } catch {}
    }

    func testSTRMScanAndAntiRiskControlZeroProbePlayback() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let sampleData = try Data(contentsOf: root.appendingPathComponent("Samples/Engine/avsync.mp4"))

        let serverB = try LoopbackHTTPServer { req, _ in
            if req.path == "/cdn/avsync.mp4" {
                return Self.serveRange(sampleData, request: req)
            }
            return (404, [:], Data())
        }
        let portB = serverB.port

        let serverA = try LoopbackHTTPServer { req, _ in
            if req.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?>
                <D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Movie%20(2024).strm</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>80</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Direct%20(2024).mkv</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(sampleData.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
                return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            if req.path == "/dav/Movie%20(2024).strm" || req.path == "/dav/Movie (2024).strm" {
                let strm = "http://127.0.0.1:\(portB)/cdn/avsync.mp4|User-Agent=STRMClient/1.0\n"
                return (200, ["Content-Type": "text/plain"], Data(strm.utf8))
            }
            if req.path == "/dav/Direct%20(2024).mkv" || req.path == "/dav/Direct (2024).mkv" {
                return Self.serveRange(sampleData, request: req)
            }
            return (404, [:], Data())
        }

        let keys = KeychainStore(service: "dev.freefuse.backend.strm." + UUID().uuidString)
        defer { try? keys.deleteEverything() }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )

        // Case 1: WebDAV .strm auto-skips probe even when preCacheDetails = true & skipRemoteProbe = false
        var strmSource = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(serverA.port)/dav/")!, username: "u", auth: .basic)
        strmSource.indexing = SourceIndexingOptions(preCacheDetails: true, preCacheArtwork: true, excludedPaths: ["/Direct (2024).mkv"], skipRemoteProbe: false)
        try await backend.addSource(strmSource, password: "p")

        let scan1 = try await backend.scan(connectionID: strmSource.id)
        XCTAssertEqual(scan1.added, 1)
        XCTAssertEqual(serverB.requests.count, 0, "scan() must never probe .strm target URL")

        let movies = try await backend.store.movies()
        let strmMovie = try XCTUnwrap(movies.first { $0.movie.title == "Movie" })
        let strmSession = try await backend.playback(for: .movie(strmMovie.id))
        XCTAssertEqual(serverB.requests.count, 0, "playback(for:) must skip prepareDetails probe for .strm")

        try await strmSession.start(muted: true)
        let deadline = Date().addingTimeInterval(5)
        var snap = await strmSession.snapshot()
        while snap.position <= 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            snap = await strmSession.snapshot()
        }
        XCTAssertGreaterThan(snap.position, 0)
        try await strmSession.close()
        XCTAssertTrue(serverB.requests.contains { $0.headers["User-Agent"] == "STRMClient/1.0" })

        // Case 2: Source-level skipRemoteProbe = true skips probing regular .mkv on scan & playback
        serverA.clearRequests()
        var skipSource = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(serverA.port)/dav/")!, username: "u", auth: .basic)
        skipSource.indexing = SourceIndexingOptions(preCacheDetails: true, preCacheArtwork: true, excludedPaths: ["/Movie (2024).strm"], skipRemoteProbe: true)
        try await backend.addSource(skipSource, password: "p")

        let scan2 = try await backend.scan(connectionID: skipSource.id)
        XCTAssertEqual(scan2.added, 1)
        XCTAssertFalse(serverA.requests.contains { $0.path.contains("Direct") }, "skipRemoteProbe must prevent scan probe")

        let allMovies2 = try await backend.store.movies()
        let directMovie = try XCTUnwrap(allMovies2.first { $0.movie.title == "Direct" })
        let versions = try await backend.store.versions(of: .movie(directMovie.id))
        XCTAssertEqual(versions.first?.file.probeState, "deferred")

        // Incremental rescan preserves deferred without re-probing
        let rescan = try await backend.scan(connectionID: skipSource.id)
        XCTAssertEqual(rescan.unchanged, 1)
        XCTAssertEqual(rescan.updated, 0)

        let directSession = try await backend.playback(for: .movie(directMovie.id))
        XCTAssertFalse(serverA.requests.contains { $0.path.contains("Direct") }, "skipRemoteProbe must skip prepareDetails before playback")
        try await directSession.start(muted: true)
        try await directSession.close()

        // Case 3: Local .strm & HLS .strm & disallowed file:// rejection
        let localDir = dir.appendingPathComponent("local-strm", isDirectory: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        let validSTRM = localDir.appendingPathComponent("Local (2024).strm")
        try "http://127.0.0.1:\(portB)/cdn/avsync.mp4\n".write(to: validSTRM, atomically: true, encoding: .utf8)
        let badSTRM = localDir.appendingPathComponent("Evil (2024).strm")
        try "file:///etc/passwd\n".write(to: badSTRM, atomically: true, encoding: .utf8)

        let directURLSession = await backend.playback(url: validSTRM)
        try await directURLSession.start(muted: true)
        let directSnap = await directURLSession.snapshot()
        XCTAssertGreaterThanOrEqual(directSnap.duration, 1)
        try await directURLSession.close()

        let hlsSTRM = localDir.appendingPathComponent("Stream (2024).strm")
        try "https://cdn.example/live/index.m3u8\n".write(to: hlsSTRM, atomically: true, encoding: .utf8)
        let hlsItem = try STRMParser.parse(fileURL: hlsSTRM)
        XCTAssertEqual(hlsItem.url.pathExtension.lowercased(), "m3u8")

        XCTAssertThrowsError(try STRMParser.parse(fileURL: badSTRM)) { err in
            XCTAssertEqual(err as? STRMError, .disallowedScheme("file"))
        }
    }

    func testSourceScanAdapterDiscFoldingBDMVAndVideoTS() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let mediaRoot = dir.appendingPathComponent("Media", isDirectory: true)

        // 1) Local BDMV structure
        let bdmvDir = mediaRoot.appendingPathComponent("Movies/Avatar (2009)/BDMV", isDirectory: true)
        let bdmvStream = bdmvDir.appendingPathComponent("STREAM", isDirectory: true)
        let bdmvBackup = bdmvDir.appendingPathComponent("BACKUP", isDirectory: true)
        let certDir = mediaRoot.appendingPathComponent("Movies/Avatar (2009)/CERTIFICATE", isDirectory: true)
        try FileManager.default.createDirectory(at: bdmvStream, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bdmvBackup, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: certDir, withIntermediateDirectories: true)
        try Data("INDX0200".utf8).write(to: bdmvDir.appendingPathComponent("index.bdmv"))
        try Data("MOBJ0200".utf8).write(to: bdmvDir.appendingPathComponent("MovieObject.bdmv"))
        try Data(repeating: 0x47, count: 192).write(to: bdmvStream.appendingPathComponent("00000.m2ts"))
        try Data(repeating: 0x47, count: 192).write(to: bdmvStream.appendingPathComponent("00001.m2ts"))
        try Data("INDX0200".utf8).write(to: bdmvBackup.appendingPathComponent("index.bdmv"))
        try Data("CERT".utf8).write(to: certDir.appendingPathComponent("id.bdmv"))

        // 2) Local VIDEO_TS structure with real small VOB from ffmpeg
        let vtsDir = mediaRoot.appendingPathComponent("Movies/Concert (2020)/VIDEO_TS", isDirectory: true)
        let audioTS = mediaRoot.appendingPathComponent("Movies/Concert (2020)/AUDIO_TS", isDirectory: true)
        try FileManager.default.createDirectory(at: vtsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: audioTS, withIntermediateDirectories: true)
        try Data("DVDVIDEO-VMG".utf8).write(to: vtsDir.appendingPathComponent("VIDEO_TS.IFO"))
        let vob1 = vtsDir.appendingPathComponent("VTS_01_1.VOB")
        let ffmpeg = Process(); ffmpeg.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        ffmpeg.arguments = [
            "-nostdin", "-loglevel", "error", "-y",
            "-i", root.appendingPathComponent("Samples/Engine/avsync.mp4").path,
            "-t", "1.5", "-target", "ntsc-dvd", vob1.path,
        ]
        ffmpeg.standardOutput = FileHandle.nullDevice; ffmpeg.standardError = FileHandle.nullDevice
        try ffmpeg.run(); ffmpeg.waitUntilExit()
        XCTAssertEqual(ffmpeg.terminationStatus, 0)
        try Data(repeating: 0x00, count: 512).write(to: vtsDir.appendingPathComponent("VTS_01_0.VOB"))

        let localSource = LocalSource(rootURL: mediaRoot)
        let adapter = SourceScanAdapter(source: localSource, options: SourceIndexingOptions(preCacheDetails: false))
        let inv = try await adapter.inventory()
        XCTAssertEqual(inv.files.map(\.relativePath).sorted(), [
            "Movies/Avatar (2009)/BDMV",
            "Movies/Concert (2020)/VIDEO_TS",
        ])

        // Scan into FreeFuseBackend & verify DVD folded entry plays through DiscDetector/DVDSource
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir.appendingPathComponent("db"), cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false)
        )
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("db"), withIntermediateDirectories: true)
        var localCfg = SourceConfiguration.local(mediaRoot)
        localCfg.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)
        try await backend.addSource(localCfg)
        let summary = try await backend.scan(connectionID: localCfg.id)
        XCTAssertEqual(summary.added, 2)

        let movies = try await backend.store.movies()
        let titles = Set(movies.map(\.movie.title))
        XCTAssertEqual(titles, ["Avatar", "Concert"])

        let concert = try XCTUnwrap(movies.first { $0.movie.title == "Concert" })
        let dvdSession = try await backend.playback(for: .movie(concert.id))
        try await dvdSession.start(muted: true)
        let dvdDeadline = Date().addingTimeInterval(5)
        var dvdSnap = await dvdSession.snapshot()
        while dvdSnap.position <= 0, Date() < dvdDeadline {
            try await Task.sleep(for: .milliseconds(20))
            dvdSnap = await dvdSession.snapshot()
        }
        XCTAssertGreaterThan(dvdSnap.position, 0)
        try await dvdSession.close()

        // 3) Remote WebDAV BDMV & VIDEO_TS folding skips directory Range probe and returns controlled unsupported error on resolve
        let davServer = try LoopbackHTTPServer { req, _ in
            guard req.method == "PROPFIND" else {
                return (404, [:], Data())
            }
            let xml: String
            switch req.path {
            case "/dav/":
                xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Avatar%20(2009)/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Concert%20(2020)/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
            case "/dav/Avatar%20(2009)/", "/dav/Avatar (2009)/":
                xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/Avatar%20(2009)/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Avatar%20(2009)/BDMV/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
            case "/dav/Avatar%20(2009)/BDMV/", "/dav/Avatar (2009)/BDMV/":
                xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/Avatar%20(2009)/BDMV/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Avatar%20(2009)/BDMV/index.bdmv</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>16</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Avatar%20(2009)/BDMV/STREAM/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
            case "/dav/Concert%20(2020)/", "/dav/Concert (2020)/":
                xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/Concert%20(2020)/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Concert%20(2020)/VIDEO_TS/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
            case "/dav/Concert%20(2020)/VIDEO_TS/", "/dav/Concert (2020)/VIDEO_TS/":
                xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/Concert%20(2020)/VIDEO_TS/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Concert%20(2020)/VIDEO_TS/VIDEO_TS.IFO</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>32</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/Concert%20(2020)/VIDEO_TS/VTS_01_1.VOB</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>4096</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
            default:
                return (404, [:], Data())
            }
            return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
        }

        let davKeys = KeychainStore(service: "dev.freefuse.backend.davdisc." + UUID().uuidString)
        defer { try? davKeys.deleteEverything() }
        let davRegistry = SourceRegistry(fileURL: dir.appendingPathComponent("dav-sources.json"), keychain: davKeys)
        let davBackend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir.appendingPathComponent("dav-db"), cacheDirectory: dir.appendingPathComponent("dav-cache"), onlineMetadata: false),
            registry: davRegistry
        )
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("dav-db"), withIntermediateDirectories: true)
        var davCfg = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(davServer.port)/dav/")!, username: "u", auth: .none)
        davCfg.indexing = SourceIndexingOptions(preCacheDetails: true, preCacheArtwork: false)
        try await davBackend.addSource(davCfg)
        let davSummary = try await davBackend.scan(connectionID: davCfg.id)
        XCTAssertEqual(davSummary.added, 2)
        XCTAssertEqual(davSummary.probeFailures, 0)
        XCTAssertTrue(davServer.requests.allSatisfy { $0.method == "PROPFIND" }, "Remote folded disc must not receive GET Range probes")

        let davFileIDRaw = try await davBackend.database.reader.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM media_file WHERE path LIKE '%BDMV' LIMIT 1")
        }
        let davFileID = try XCTUnwrap(davFileIDRaw)
        do {
            _ = try await davBackend.resolve(fileID: davFileID)
            XCTFail("Expected BackendError.unsupported for remote non-mounted BDMV directory")
        } catch BackendError.unsupported {
            // expected
        }
    }

    func testRemoteWebDAVRootIsBDMVSkipsProbeAndRejectsPlayback() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let rootServer = try LoopbackHTTPServer { req, _ in
            guard req.method == "PROPFIND" else {
                return (404, [:], Data())
            }
            let xml: String
            switch req.path {
            case "/bdmv_root/":
                xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/bdmv_root/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/bdmv_root/index.bdmv</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>16</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/bdmv_root/MovieObject.bdmv</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>16</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/bdmv_root/STREAM/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
            default:
                return (404, [:], Data())
            }
            return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
        }

        let keys = KeychainStore(service: "dev.freefuse.backend.davrootbdmv." + UUID().uuidString)
        defer { try? keys.deleteEverything() }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )
        var cfg = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(rootServer.port)/bdmv_root/")!, username: "u", auth: .none)
        cfg.displayName = "DiscRootMovie (2022)"
        cfg.indexing = SourceIndexingOptions(preCacheDetails: true, preCacheArtwork: false)
        try await backend.addSource(cfg)

        let summary = try await backend.scan(connectionID: cfg.id)
        XCTAssertEqual(summary.added, 1)
        XCTAssertEqual(summary.probeFailures, 0)
        XCTAssertTrue(rootServer.requests.allSatisfy { $0.method == "PROPFIND" }, "Remote root-is-BDMV must not trigger GET probe")

        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first)
        do {
            _ = try await backend.playback(for: .movie(movie.id))
            XCTFail("Expected BackendError.unsupported for remote root-is-BDMV playback")
        } catch BackendError.unsupported {
            // expected
        }
        XCTAssertTrue(rootServer.requests.allSatisfy { $0.method == "PROPFIND" })
    }

    func testAuthenticatedWebDAVSTRMSidecarSubtitlesLoadWithZeroCDNLeak() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let sampleData = try Data(contentsOf: root.appendingPathComponent("Samples/Engine/avsync.mp4"))
        let subtitleText = "1\n00:00:00,000 --> 00:00:02,000\nAuthenticated WebDAV STRM Subtitle\n"
        let subtitleData = Data(subtitleText.utf8)

        let cdnServer = try LoopbackHTTPServer { req, _ in
            if req.path == "/cdn/avsync.mp4" {
                return Self.serveRange(sampleData, request: req)
            }
            return (404, [:], Data())
        }
        let cdnPort = cdnServer.port

        let expectedCred = Data("alice:secret-pw".utf8).base64EncodedString()
        let expectedAuth = "Basic \(expectedCred)"
        let davServer = try LoopbackHTTPServer { req, _ in
            let authHeader = req.headers.first { $0.key.lowercased() == "authorization" }?.value
            guard authHeader == expectedAuth else {
                return (401, ["WWW-Authenticate": "Basic realm=\"authdav\""], Data())
            }
            if req.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/authdav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/authdav/Inception%20(2010).strm</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>96</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/authdav/Inception%20(2010).srt</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(subtitleData.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
                return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            if req.path == "/authdav/Inception%20(2010).strm" || req.path == "/authdav/Inception (2010).strm" {
                return (200, ["Content-Type": "text/plain"], Data("http://127.0.0.1:\(cdnPort)/cdn/avsync.mp4|User-Agent=STRMSubAgent/1.0\n".utf8))
            }
            if req.path == "/authdav/Inception%20(2010).srt" || req.path == "/authdav/Inception (2010).srt" {
                return (200, ["Content-Type": "application/x-subrip"], subtitleData)
            }
            return (404, [:], Data())
        }

        let keys = KeychainStore(service: "dev.freefuse.backend.authdavstrm." + UUID().uuidString)
        defer { try? keys.deleteEverything() }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )
        var cfg = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(davServer.port)/authdav/")!, username: "alice", auth: .basic)
        cfg.indexing = SourceIndexingOptions(preCacheDetails: true, preCacheArtwork: false)
        try await backend.addSource(cfg, password: "secret-pw")

        let scan = try await backend.scan(connectionID: cfg.id)
        XCTAssertEqual(scan.added, 1)
        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first)

        let session = try await backend.playback(for: .movie(movie.id))
        let stagedSubs = await session.currentPlayable.externalSubtitles
        XCTAssertEqual(stagedSubs.count, 1)
        XCTAssertEqual(stagedSubs.first?.isFileURL, true)

        try await session.start(muted: true)
        XCTAssertNotNil(session.engine.subtitleSource)
        XCTAssertNotNil(session.engine.subtitles.track)
        XCTAssertNil(session.engine.lastSubtitleError)

        let deadline = Date().addingTimeInterval(5)
        var snap = await session.snapshot()
        while snap.position <= 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            snap = await session.snapshot()
        }
        XCTAssertGreaterThan(snap.position, 0)
        try await session.close()

        let srtReqs = davServer.requests.filter { $0.method == "GET" && $0.path.hasSuffix(".srt") }
        XCTAssertTrue(srtReqs.contains { req in
            req.headers.first { $0.key.lowercased() == "authorization" }?.value == expectedAuth
        })
        let sensitive = HTTPHeaderSanitizer.sensitiveAuthHeaderNames
        XCTAssertFalse(cdnServer.requests.isEmpty)
        for req in cdnServer.requests {
            for k in req.headers.keys {
                XCTAssertFalse(sensitive.contains(k.lowercased()), "Leaked sensitive header \(k) to CDN")
            }
            XCTAssertEqual(req.headers["User-Agent"], "STRMSubAgent/1.0")
        }
    }

    // MARK: - M2 Integration Gate Regression Tests

    func testIncompleteDiscFoldersDoNotCollapseInSourceScanAdapterAndPreservePlayableFiles() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let mediaRoot = dir.appendingPathComponent("Media", isDirectory: true)

        func writeFile(_ rel: String, data: Data) throws {
            let url = mediaRoot.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }

        // 1) Partial BDMV: MovieObject.bdmv only (no index.bdmv) + playable .m2ts must NOT collapse.
        try writeFile("MovieObjectOnly (2024)/BDMV/MovieObject.bdmv", data: Data("MOBJ0200".utf8))
        try writeFile("MovieObjectOnly (2024)/BDMV/STREAM/00001.m2ts", data: Data(repeating: 0x47, count: 192))

        // 2) Partial DVD: VIDEO_TS.IFO only (no VOB) must NOT collapse.
        try writeFile("IFOOnlyDVD (2024)/VIDEO_TS/VIDEO_TS.IFO", data: Data("DVDVIDEO-VMG".utf8))

        // 3) Partial DVD: zero-byte VTS_01_1.VOB must NOT collapse.
        try writeFile("ZeroVOBDVD (2024)/VIDEO_TS/VIDEO_TS.IFO", data: Data("DVDVIDEO-VMG".utf8))
        try writeFile("ZeroVOBDVD (2024)/VIDEO_TS/VTS_01_1.VOB", data: Data())

        // 4) Partial DVD: non-contiguous VTS_01_2.VOB (missing VTS_01_1.VOB) must NOT collapse.
        try writeFile("MissingPart1DVD (2024)/VIDEO_TS/VIDEO_TS.IFO", data: Data("DVDVIDEO-VMG".utf8))
        try writeFile("MissingPart1DVD (2024)/VIDEO_TS/VTS_01_2.VOB", data: Data(repeating: 0x01, count: 512))

        // 5) Partial DVD: menu VTS_01_0.VOB only must NOT collapse.
        try writeFile("MenuOnlyDVD (2024)/VIDEO_TS/VTS_01_0.VOB", data: Data(repeating: 0x02, count: 512))

        // 6) Valid BDMV & valid DVD DO collapse.
        try writeFile("ValidBDMV (2024)/BDMV/index.bdmv", data: Data("INDX0200".utf8))
        try writeFile("ValidBDMV (2024)/BDMV/STREAM/00000.m2ts", data: Data(repeating: 0x47, count: 192))
        try writeFile("ValidDVD (2024)/VIDEO_TS/VTS_01_1.VOB", data: Data(repeating: 0x03, count: 512))
        try writeFile("ValidDVD (2024)/VIDEO_TS/VTS_01_2.VOB", data: Data(repeating: 0x04, count: 512))

        let localSource = LocalSource(rootURL: mediaRoot)
        let adapter = SourceScanAdapter(source: localSource, options: SourceIndexingOptions(preCacheDetails: false))
        let inv = try await adapter.inventory()
        let relPaths = Set(inv.files.map(\.relativePath))

        XCTAssertTrue(relPaths.contains("ValidBDMV (2024)/BDMV"))
        XCTAssertTrue(relPaths.contains("ValidDVD (2024)/VIDEO_TS"))
        XCTAssertFalse(relPaths.contains("ValidBDMV (2024)/BDMV/STREAM/00000.m2ts"))
        XCTAssertFalse(relPaths.contains("ValidDVD (2024)/VIDEO_TS/VTS_01_1.VOB"))

        XCTAssertFalse(relPaths.contains("MovieObjectOnly (2024)/BDMV"))
        XCTAssertTrue(relPaths.contains("MovieObjectOnly (2024)/BDMV/STREAM/00001.m2ts"))
        XCTAssertFalse(relPaths.contains("IFOOnlyDVD (2024)/VIDEO_TS"))
        XCTAssertFalse(relPaths.contains("ZeroVOBDVD (2024)/VIDEO_TS"))
        XCTAssertFalse(relPaths.contains("MissingPart1DVD (2024)/VIDEO_TS"))
        XCTAssertTrue(relPaths.contains("MissingPart1DVD (2024)/VIDEO_TS/VTS_01_2.VOB"))
        XCTAssertFalse(relPaths.contains("MenuOnlyDVD (2024)/VIDEO_TS"))
        XCTAssertTrue(relPaths.contains("MenuOnlyDVD (2024)/VIDEO_TS/VTS_01_0.VOB"))

        // Also verify unit-level predicates for nil-size remote entries vs zero-size entries.
        XCTAssertFalse(SourceScanAdapter.isBDMVEntries([
            SourceEntry(name: "MovieObject.bdmv", isDirectory: false, size: 16, path: "/BDMV/MovieObject.bdmv"),
        ]))
        XCTAssertTrue(SourceScanAdapter.isBDMVEntries([
            SourceEntry(name: "INDEX.BDMV", isDirectory: false, size: 16, path: "/BDMV/INDEX.BDMV"),
        ]))
        XCTAssertFalse(SourceScanAdapter.isDVDEntries([
            SourceEntry(name: "VIDEO_TS.IFO", isDirectory: false, size: 32, path: "/VIDEO_TS/VIDEO_TS.IFO"),
            SourceEntry(name: "VTS_01_0.VOB", isDirectory: false, size: 512, path: "/VIDEO_TS/VTS_01_0.VOB"),
            SourceEntry(name: "VTS_01_2.VOB", isDirectory: false, size: 512, path: "/VIDEO_TS/VTS_01_2.VOB"),
        ]))
        XCTAssertFalse(SourceScanAdapter.isDVDEntries([
            SourceEntry(name: "VTS_01_1.VOB", isDirectory: false, size: 0, path: "/VIDEO_TS/VTS_01_1.VOB"),
        ]))
        XCTAssertTrue(SourceScanAdapter.isDVDEntries([
            SourceEntry(name: "VTS_01_1.VOB", isDirectory: false, size: nil, path: "/VIDEO_TS/VTS_01_1.VOB"),
        ]))

        // Verify FreeFuseBackend.scan preserves loose playable files instead of collapsing incomplete discs.
        let dbDir = dir.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dbDir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false)
        )
        var cfg = SourceConfiguration.local(mediaRoot)
        cfg.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)
        try await backend.addSource(cfg)
        _ = try await backend.scan(connectionID: cfg.id)

        let storedPaths = try await backend.database.reader.read { db in
            try String.fetchAll(db, sql: "SELECT path FROM media_file WHERE isMissing = 0")
        }
        XCTAssertTrue(storedPaths.contains("MovieObjectOnly (2024)/BDMV/STREAM/00001.m2ts"))
        XCTAssertTrue(storedPaths.contains("MissingPart1DVD (2024)/VIDEO_TS/VTS_01_2.VOB"))
        XCTAssertFalse(storedPaths.contains("MovieObjectOnly (2024)/BDMV"))
        XCTAssertFalse(storedPaths.contains("IFOOnlyDVD (2024)/VIDEO_TS"))
        XCTAssertFalse(storedPaths.contains("ZeroVOBDVD (2024)/VIDEO_TS"))
        XCTAssertFalse(storedPaths.contains("MissingPart1DVD (2024)/VIDEO_TS"))
    }

    func testPrepareArtworkSkipsDemuxerAndFrameGrabForSTRMAndSkipRemoteProbe() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let sampleData = try Data(contentsOf: root.appendingPathComponent("Samples/Engine/avsync.mp4"))
        let tinyPNG = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))

        let targetVideoServer = try LoopbackHTTPServer { req, _ in
            if req.path == "/cdn/strm-video.mp4" {
                return Self.serveRange(sampleData, request: req)
            }
            return (404, [:], Data())
        }
        let targetPort = targetVideoServer.port

        let davServer = try LoopbackHTTPServer { req, _ in
            if req.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/NoPosterSTRM%20(2024).strm</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>80</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/WithPosterSTRM%20(2024).strm</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>80</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/SkipProbeDirect%20(2024).mkv</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>\(sampleData.count)</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
                return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            if req.path == "/dav/NoPosterSTRM%20(2024).strm" || req.path == "/dav/NoPosterSTRM (2024).strm"
                || req.path == "/dav/WithPosterSTRM%20(2024).strm" || req.path == "/dav/WithPosterSTRM (2024).strm" {
                return (200, ["Content-Type": "text/plain"], Data("http://127.0.0.1:\(targetPort)/cdn/strm-video.mp4\n".utf8))
            }
            if req.path == "/dav/SkipProbeDirect%20(2024).mkv" || req.path == "/dav/SkipProbeDirect (2024).mkv" {
                return Self.serveRange(sampleData, request: req)
            }
            if req.path == "/posters/strm-poster.png" {
                return (200, ["Content-Type": "image/png"], tinyPNG)
            }
            return (404, [:], Data())
        }

        let keys = KeychainStore(service: "dev.freefuse.backend.artprobe." + UUID().uuidString)
        defer { try? keys.deleteEverything() }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )

        // 1) WebDAV source containing .strm files (preCacheDetails/preCacheArtwork enabled, skipRemoteProbe = false)
        var strmCfg = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(davServer.port)/dav/")!, username: "u", auth: .none)
        strmCfg.indexing = SourceIndexingOptions(preCacheDetails: true, preCacheArtwork: true, excludedPaths: ["/SkipProbeDirect (2024).mkv"], skipRemoteProbe: false)
        try await backend.addSource(strmCfg)
        let strmScan = try await backend.scan(connectionID: strmCfg.id)
        XCTAssertEqual(strmScan.added, 2)
        XCTAssertEqual(targetVideoServer.requests.count, 0, "scan() must not probe .strm target URL")

        let moviesAfterStrm = try await backend.store.movies()
        let noPosterStrm = try XCTUnwrap(moviesAfterStrm.first { $0.movie.title == "NoPosterSTRM" })
        let withPosterStrm = try XCTUnwrap(moviesAfterStrm.first { $0.movie.title == "WithPosterSTRM" })

        // Simulate UI ArtworkLoader on-demand fallback (both preferEmbedded = false and true) with no posterURL.
        for preferEmbedded in [false, true] {
            do {
                _ = try await backend.prepareArtwork(for: .movie(noPosterStrm.id), preferEmbedded: preferEmbedded)
                XCTFail("Expected BackendError.imageUnavailable for .strm without poster/cache")
            } catch BackendError.imageUnavailable {
                // expected
            }
        }
        XCTAssertEqual(targetVideoServer.requests.count, 0, "prepareArtwork UI fallback must issue 0 requests to .strm target video URL")

        // When online posterURL IS present on .strm movie, poster download still works without probing video stream.
        let posterURLString = "http://127.0.0.1:\(davServer.port)/posters/strm-poster.png"
        try await backend.database.writer.write { db in
            try db.execute(sql: "UPDATE movie SET posterURL = ? WHERE id = ?", arguments: [posterURLString, withPosterStrm.id])
        }
        let downloadedPoster = try await backend.prepareArtwork(for: .movie(withPosterStrm.id), preferEmbedded: true)
        XCTAssertEqual(downloadedPoster.origin, "metadata")
        XCTAssertEqual(targetVideoServer.requests.count, 0, "prepareArtwork with posterURL must still issue 0 requests to .strm target video URL")

        // Direct resolve(fileID:) outside prepareArtwork still resolves the .strm target normally.
        let strmVersions = try await backend.store.versions(of: .movie(noPosterStrm.id))
        let strmFileID = try XCTUnwrap(strmVersions.first?.file.id)
        let resolvedSTRM = try await backend.resolve(fileID: strmFileID)
        XCTAssertEqual(resolvedSTRM.url.absoluteString, "http://127.0.0.1:\(targetPort)/cdn/strm-video.mp4")

        // 2) WebDAV source with skipRemoteProbe = true and regular .mkv (no posterURL)
        davServer.clearRequests()
        var skipCfg = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(davServer.port)/dav/")!, username: "u", auth: .none)
        skipCfg.indexing = SourceIndexingOptions(
            preCacheDetails: true,
            preCacheArtwork: true,
            excludedPaths: ["/NoPosterSTRM (2024).strm", "/WithPosterSTRM (2024).strm"],
            skipRemoteProbe: true
        )
        try await backend.addSource(skipCfg)
        let skipScan = try await backend.scan(connectionID: skipCfg.id)
        XCTAssertEqual(skipScan.added, 1)
        XCTAssertFalse(davServer.requests.contains { $0.path.contains("SkipProbeDirect") }, "scan() must not GET skipRemoteProbe file")

        let allMovies = try await backend.store.movies()
        let skipMovie = try XCTUnwrap(allMovies.first { $0.movie.title == "SkipProbeDirect" })
        for preferEmbedded in [false, true] {
            do {
                _ = try await backend.prepareArtwork(for: .movie(skipMovie.id), preferEmbedded: preferEmbedded)
                XCTFail("Expected BackendError.imageUnavailable for skipRemoteProbe without poster/cache")
            } catch BackendError.imageUnavailable {
                // expected
            }
        }
        XCTAssertFalse(davServer.requests.contains { $0.path.contains("SkipProbeDirect") }, "prepareArtwork UI fallback must issue 0 requests to skipRemoteProbe file")
    }

    func testLocalSourceRootIsDiscFolderExtractsOuterMovieTitle() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }

        // 1) LocalSource(rootURL: .../Inception (2010)/BDMV) with default displayName ("BDMV")
        let inceptionBDMV = dir.appendingPathComponent("Inception (2010)/BDMV", isDirectory: true)
        try FileManager.default.createDirectory(at: inceptionBDMV.appendingPathComponent("STREAM", isDirectory: true), withIntermediateDirectories: true)
        try Data("INDX0200".utf8).write(to: inceptionBDMV.appendingPathComponent("index.bdmv"))

        // 2) LocalSource(rootURL: .../Avatar (2009)/Disc 1/BDMV) with default displayName ("BDMV")
        let avatarBDMV = dir.appendingPathComponent("Avatar (2009)/Disc 1/BDMV", isDirectory: true)
        try FileManager.default.createDirectory(at: avatarBDMV, withIntermediateDirectories: true)
        try Data("INDX0200".utf8).write(to: avatarBDMV.appendingPathComponent("index.bdmv"))

        // 3) LocalSource(rootURL: .../Concert (2020)/VIDEO_TS) with default displayName ("VIDEO_TS")
        let concertVTS = dir.appendingPathComponent("Concert (2020)/VIDEO_TS", isDirectory: true)
        try FileManager.default.createDirectory(at: concertVTS, withIntermediateDirectories: true)
        try Data("DVDVIDEO-VMG".utf8).write(to: concertVTS.appendingPathComponent("VIDEO_TS.IFO"))
        try Data(repeating: 0x05, count: 512).write(to: concertVTS.appendingPathComponent("VTS_01_1.VOB"))

        let inv1 = try await SourceScanAdapter(source: LocalSource(rootURL: inceptionBDMV)).inventory()
        XCTAssertEqual(inv1.files.map(\.relativePath), ["Inception (2010)/BDMV"])

        let inv2 = try await SourceScanAdapter(source: LocalSource(rootURL: avatarBDMV)).inventory()
        XCTAssertEqual(inv2.files.map(\.relativePath), ["Avatar (2009)/Disc 1/BDMV"])

        let inv3 = try await SourceScanAdapter(source: LocalSource(rootURL: concertVTS)).inventory()
        XCTAssertEqual(inv3.files.map(\.relativePath), ["Concert (2020)/VIDEO_TS"])

        let dbDir = dir.appendingPathComponent("db", isDirectory: true)
        try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dbDir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false)
        )

        var cfg1 = SourceConfiguration.local(inceptionBDMV)
        cfg1.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)
        var cfg2 = SourceConfiguration.local(avatarBDMV)
        cfg2.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)
        var cfg3 = SourceConfiguration.local(concertVTS)
        cfg3.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)

        try await backend.addSource(cfg1)
        try await backend.addSource(cfg2)
        try await backend.addSource(cfg3)
        _ = try await backend.scan(connectionID: cfg1.id)
        _ = try await backend.scan(connectionID: cfg2.id)
        _ = try await backend.scan(connectionID: cfg3.id)

        let movies = try await backend.store.movies()
        let byTitle = Dictionary(uniqueKeysWithValues: movies.map { ($0.movie.title, $0) })
        XCTAssertNil(byTitle["BDMV"])
        XCTAssertNil(byTitle["VIDEO_TS"])
        XCTAssertEqual(byTitle["Inception"]?.movie.year, 2010)
        XCTAssertEqual(byTitle["Avatar"]?.movie.year, 2009)
        XCTAssertEqual(byTitle["Concert"]?.movie.year, 2020)

        // Verify resolved playable paths still point to the local disc directories and are accepted by DiscDetector.
        let inceptionMovie = try XCTUnwrap(byTitle["Inception"])
        let inceptionVersions = try await backend.store.versions(of: .movie(inceptionMovie.id))
        let inceptionFileID = try XCTUnwrap(inceptionVersions.first?.file.id)
        let resolvedInception = try await backend.resolve(fileID: inceptionFileID)
        XCTAssertEqual(resolvedInception.url.standardizedFileURL.path, inceptionBDMV.standardizedFileURL.path)
        if case .bluray? = DiscDetector.detect(resolvedInception.url.path) {} else {
            XCTFail("Expected DiscDetector to recognize resolved local root BDMV")
        }

        let concertMovie = try XCTUnwrap(byTitle["Concert"])
        let concertVersions = try await backend.store.versions(of: .movie(concertMovie.id))
        let concertFileID = try XCTUnwrap(concertVersions.first?.file.id)
        let resolvedConcert = try await backend.resolve(fileID: concertFileID)
        XCTAssertEqual(resolvedConcert.url.standardizedFileURL.path, concertVTS.standardizedFileURL.path)
        if case .dvd? = DiscDetector.detect(resolvedConcert.url.path) {} else {
            XCTFail("Expected DiscDetector to recognize resolved local root VIDEO_TS")
        }
    }

    func testFrameExtractionSlotHandoffSurvivesCancelledWakeupWithoutDeadlockOrLeak() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false)
        )
        let bucket = "test-bucket"
        let gateA = AsyncGate()
        let enteredA = AsyncGate()
        let enteredC = AsyncGate()

        let taskA = Task {
            try await backend.withFrameExtractionSlot(bucket: bucket, maxConcurrent: 1) {
                await enteredA.open()
                await gateA.wait()
                return "A"
            }
        }
        await enteredA.wait()

        // Queue B and C behind A.
        let taskB = Task {
            try await backend.withFrameExtractionSlot(bucket: bucket, maxConcurrent: 1) {
                return "B"
            }
        }
        let taskC = Task {
            try await backend.withFrameExtractionSlot(bucket: bucket, maxConcurrent: 1) {
                await enteredC.open()
                return "C"
            }
        }
        // Let B and C enqueue in order.
        for _ in 0..<40 {
            let count = await backend.frameExtractionWaiters[bucket]?.count ?? 0
            if count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let queued = await backend.frameExtractionWaiters[bucket]?.count ?? 0
        XCTAssertEqual(queued, 2)

        // Release A and cancel B simultaneously so B may wake cancelled; C must still receive the slot.
        await gateA.open()
        taskB.cancel()
        let resA = try await taskA.value
        XCTAssertEqual(resA, "A")
        _ = try? await taskB.value
        let resC = try await taskC.value
        XCTAssertEqual(resC, "C")

        // Give any async onCancel tasks a moment to drain, then assert zero leaked state.
        try await Task.sleep(for: .milliseconds(30))
        let inFlight = await backend.frameExtractionInFlight
        let waiters = await backend.frameExtractionWaiters
        let pending = await backend.pendingFrameExtractionWaiters
        XCTAssertTrue(inFlight.isEmpty)
        XCTAssertTrue(waiters.isEmpty)
        XCTAssertTrue(pending.isEmpty)
    }

    func testResolveNotBlockedByConcurrentArtworkPreparationOnSTRM() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let targetVideoServer = try LoopbackHTTPServer { _, _ in (200, ["Content-Type": "video/mp4"], Data([0, 0, 0, 1])) }
        let targetPort = targetVideoServer.port
        let posterGate = DispatchSemaphore(value: 0)
        let posterRequested = AsyncGate()
        let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        let posterServer = try LoopbackHTTPServer { req, _ in
            if req.path == "/posters/slow.png" {
                Task { await posterRequested.open() }
                _ = posterGate.wait(timeout: .now() + 10)
                return (200, ["Content-Type": "image/png"], tinyPNG)
            }
            return (404, [:], Data())
        }
        defer { posterGate.signal() }
        let davServer = try LoopbackHTTPServer { req, _ in
            if req.method == "PROPFIND" {
                let xml = """
                <?xml version="1.0" encoding="utf-8"?><D:multistatus xmlns:D="DAV:">
                  <D:response><D:href>/dav/</D:href><D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                  <D:response><D:href>/dav/ConcurrentSTRM%20(2024).strm</D:href><D:propstat><D:prop><D:resourcetype/><D:getcontentlength>80</D:getcontentlength></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response>
                </D:multistatus>
                """
                return (207, ["Content-Type": "application/xml"], Data(xml.utf8))
            }
            if req.path.contains("ConcurrentSTRM") {
                return (200, ["Content-Type": "text/plain"], Data("http://127.0.0.1:\(targetPort)/cdn/video.mp4\n".utf8))
            }
            return (404, [:], Data())
        }

        let keys = KeychainStore(service: "dev.freefuse.backend.concurrent." + UUID().uuidString)
        defer { try? keys.deleteEverything() }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keys)
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false),
            registry: registry
        )
        var cfg = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(davServer.port)/dav/")!, username: "u", auth: .none)
        cfg.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false, skipRemoteProbe: false)
        try await backend.addSource(cfg)
        _ = try await backend.scan(connectionID: cfg.id)
        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first)
        let versions = try await backend.store.versions(of: .movie(movie.id))
        let fileID = try XCTUnwrap(versions.first?.file.id)
        try await backend.database.writer.write { db in
            try db.execute(sql: "UPDATE movie SET posterURL = ? WHERE id = ?",
                           arguments: ["http://127.0.0.1:\(posterServer.port)/posters/slow.png", movie.id])
        }

        // Start prepareArtwork (blocks inside slow poster download on posterServer).
        let artTask = Task { try await backend.prepareArtwork(for: .movie(movie.id)) }
        await posterRequested.wait()

        // Concurrent resolve(fileID:) on davServer must succeed instead of being blocked by active artwork preparation.
        let resolved = try await backend.resolve(fileID: fileID)
        XCTAssertEqual(resolved.url.absoluteString, "http://127.0.0.1:\(targetPort)/cdn/video.mp4")

        posterGate.signal()
        let art = try await artTask.value
        XCTAssertEqual(art.origin, "metadata")
        XCTAssertEqual(targetVideoServer.requests.count, 0)
    }

    func testEnsureSeriesEpisodeMetadataDeduplicatesAndDoesNotCooldownOnCancel() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let mediaDir = dir.appendingPathComponent("media/Show/Season 1", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: mediaDir.appendingPathComponent("Show.S01E01.mkv"))

        let provider = CountingSlowSeriesProvider()
        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir.appendingPathComponent("data"),
                                                cacheDirectory: dir.appendingPathComponent("cache"),
                                                onlineMetadata: true)
        )
        await backend.metadata.setPipeline(MetadataPipeline(providers: [provider, FilenameMetadataProvider()]))
        var cfg = SourceConfiguration.local(dir.appendingPathComponent("media"))
        cfg.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)
        try await backend.addSource(cfg)
        _ = try await backend.scan(connectionID: cfg.id)
        let allSeries = try await backend.store.allSeries()
        let series = try XCTUnwrap(allSeries.first)

        // Reset series to unmatched so ensureSeriesEpisodeMetadataIfNeeded runs.
        try await backend.database.writer.write { db in
            try db.execute(sql: "UPDATE series SET metadataUpdatedAt = NULL WHERE id = ?", arguments: [series.id])
        }
        await provider.reset(hold: true)

        // 1) Start and cancel the sole caller: must NOT write cooldown.
        let cancelledTask = Task { await backend.ensureSeriesEpisodeMetadataIfNeeded(seriesID: series.id) }
        await provider.waitForCall(1)
        cancelledTask.cancel()
        let cancelledResult = await cancelledTask.value
        XCTAssertFalse(cancelledResult)
        let cooldownAfterCancel = await backend.episodeMetadataCooldownUntil[series.id]
        XCTAssertNil(cooldownAfterCancel)

        // 2) Two concurrent callers after cancel coalesce to ONE provider invocation and succeed.
        await provider.reset(hold: true)
        let t1 = Task { await backend.ensureSeriesEpisodeMetadataIfNeeded(seriesID: series.id) }
        await provider.waitForCall(1)
        let t2 = Task { await backend.ensureSeriesEpisodeMetadataIfNeeded(seriesID: series.id) }
        try await Task.sleep(for: .milliseconds(25))
        await provider.release()
        let (r1, r2) = await (t1.value, t2.value)
        XCTAssertTrue(r1)
        XCTAssertTrue(r2)
        let calls = await provider.callCount
        XCTAssertEqual(calls, 1)
    }

    func testPrepareArtworkCancellationClearsTaskImmediatelySoRetryCreatesFreshTask() async throws {
        let dir = try temp(); defer { try? FileManager.default.removeItem(at: dir) }
        let posterGate = DispatchSemaphore(value: 0)
        let firstRequested = AsyncGate()
        let tinyPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
        let slowServer = try LoopbackHTTPServer { req, _ in
            if req.path == "/posters/slow.png" {
                Task { await firstRequested.open() }
                _ = posterGate.wait(timeout: .now() + 10)
                return (500, [:], Data())
            }
            return (404, [:], Data())
        }
        defer { posterGate.signal() }
        let fastServer = try LoopbackHTTPServer { req, _ in
            if req.path == "/posters/fast.png" {
                return (200, ["Content-Type": "image/png"], tinyPNG)
            }
            return (404, [:], Data())
        }
        let mediaDir = dir.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: mediaDir.appendingPathComponent("RetryMovie (2024).mkv"))

        let backend = try FreeFuseBackend(
            configuration: BackendConfiguration(dataDirectory: dir.appendingPathComponent("data"),
                                                cacheDirectory: dir.appendingPathComponent("cache"),
                                                onlineMetadata: false)
        )
        var cfg = SourceConfiguration.local(mediaDir)
        cfg.indexing = SourceIndexingOptions(preCacheDetails: false, preCacheArtwork: false)
        try await backend.addSource(cfg)
        _ = try await backend.scan(connectionID: cfg.id)
        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first)
        try await backend.database.writer.write { db in
            try db.execute(sql: "UPDATE movie SET posterURL = ? WHERE id = ?",
                           arguments: ["http://127.0.0.1:\(slowServer.port)/posters/slow.png", movie.id])
        }

        // Start task 1 (blocked on slowServer), then cancel its sole waiter.
        let t1 = Task { try await backend.prepareArtwork(for: .movie(movie.id), allowFrameExtraction: false) }
        await firstRequested.wait()
        try await backend.database.writer.write { db in
            try db.execute(sql: "UPDATE movie SET posterURL = ? WHERE id = ?",
                           arguments: ["http://127.0.0.1:\(fastServer.port)/posters/fast.png", movie.id])
        }
        t1.cancel()
        do {
            _ = try await t1.value
            XCTFail("Expected cancelled prepareArtwork to fail")
        } catch {}

        // While slowServer is still blocked, a new caller must immediately create a fresh task (hitting fastServer)
        // instead of reusing the cancelled task.
        let art = try await backend.prepareArtwork(for: .movie(movie.id), allowFrameExtraction: false)
        XCTAssertEqual(art.origin, "metadata")
        posterGate.signal()
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func open() {
        guard !isOpen else { return }
        isOpen = true
        let list = waiters
        waiters.removeAll()
        list.forEach { $0.resume() }
    }
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}

private actor CountingSlowSeriesProvider: MetadataProvider {
    nonisolated let id = "counting-slow"
    private(set) var callCount = 0
    private var shouldHold = false
    private var callWaiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []

    func reset(hold: Bool) {
        callCount = 0
        shouldHold = hold
    }

    func waitForCall(_ n: Int) async {
        if callCount >= n { return }
        await withCheckedContinuation { callWaiters.append((n, $0)) }
    }

    func release() {
        shouldHold = false
        let list = releaseWaiters
        releaseWaiters.removeAll()
        list.forEach { $0.cont.resume(returning: ()) }
    }

    private func cancelWaiter(_ id: UUID) {
        if let idx = releaseWaiters.firstIndex(where: { $0.id == id }) {
            let removed = releaseWaiters.remove(at: idx)
            removed.cont.resume(throwing: CancellationError())
        }
    }

    nonisolated func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? { nil }

    nonisolated func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        try await runSeries()
    }

    private func runSeries() async throws -> SeriesMetadata? {
        callCount += 1
        var remaining: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
        for w in callWaiters {
            if callCount >= w.target { w.cont.resume() } else { remaining.append(w) }
        }
        callWaiters = remaining
        if shouldHold {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled || !shouldHold {
                        if Task.isCancelled { cont.resume(throwing: CancellationError()) }
                        else { cont.resume(returning: ()) }
                        return
                    }
                    releaseWaiters.append((waiterID, cont))
                }
            } onCancel: {
                Task { await self.cancelWaiter(waiterID) }
            }
        }
        try Task.checkCancellation()
        return SeriesMetadata(
            title: "Show",
            seasons: [SeasonMetadata(seasonNumber: 1, episodes: [
                EpisodeMetadata(seasonNumber: 1, episodeNumber: 1, title: "Pilot", stillURL: URL(string: "https://img.example/s1e1.jpg"))
            ])],
            sources: [id]
        )
    }
}
