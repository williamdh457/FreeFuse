import Foundation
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
}
