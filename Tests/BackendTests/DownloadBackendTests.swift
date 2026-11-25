import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources
import XCTest
@testable import FreeFuseBackend

private actor MockDownloadServer: ServerLibrary {
    nonisolated let id: UUID
    nonisolated let kind: MediaSources.SourceKind = .jellyfin
    nonisolated let displayName = "Mock Server"
    private let fileURL: URL
    var online = true
    var failNegotiation = false
    private(set) var reportedEvents: [(PlaybackEvent, Double)] = []

    init(id: UUID = UUID(), fileURL: URL) {
        self.id = id
        self.fileURL = fileURL
    }

    func setOnline(_ value: Bool) { online = value }
    func setFailNegotiation(_ value: Bool) { failNegotiation = value }
    func authenticate() async throws {}
    func testConnection() async throws {
        guard online else { throw URLError(.notConnectedToInternet) }
    }
    func list(path: String) async throws -> [SourceEntry] {
        guard online else { throw URLError(.notConnectedToInternet) }
        return [
            SourceEntry(name: "Episode1.mp4", isDirectory: false, size: 100, path: "/Season 1/Episode1.mp4"),
            SourceEntry(name: "Episode2.mp4", isDirectory: false, size: 100, path: "/Season 1/Episode2.mp4"),
        ]
    }
    func playable(for entry: SourceEntry) async throws -> PlayableItem {
        guard online else { throw URLError(.notConnectedToInternet) }
        return PlayableItem(url: fileURL, title: entry.name)
    }
    func libraries() async throws -> [ServerLibraryInfo] { [ServerLibraryInfo(id: "tv", name: "TV", kind: .shows)] }
    func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem] { [] }
    func seasons(ofShow showID: String) async throws -> [ServerItem] { [] }
    func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem] { [] }
    func item(id: String) async throws -> ServerItem {
        guard online else { throw URLError(.notConnectedToInternet) }
        return ServerItem(id: id, kind: .episode, title: "Ep \(id)", versions: [ServerMediaVersion(id: "v1", size: nil)])
    }
    func continueWatching(limit: Int) async throws -> [ServerItem] { [] }
    func search(_ query: String, limit: Int) async throws -> [ServerItem] { [] }
    func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem {
        guard online else { throw URLError(.notConnectedToInternet) }
        return PlayableItem(url: fileURL, title: item.title)
    }
    func negotiatePlayback(for item: ServerItem, version: ServerMediaVersion?, options: ServerPlaybackOptions) async throws -> ServerPlaybackSession {
        guard !failNegotiation else { throw URLError(.cannotConnectToHost) }
        return ServerPlaybackSession(sourceID: id, playable: PlayableItem(url: fileURL, title: item.title), playSessionID: UUID().uuidString, playMethod: .directPlay)
    }
    func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws {
        guard online else { throw URLError(.notConnectedToInternet) }
        reportedEvents.append((event, report.position))
    }
    func groups(kind: ServerGroup.Kind) async throws -> [ServerGroup] { [] }
    func items(in group: ServerGroup, offset: Int, limit: Int) async throws -> [ServerItem] { [] }
    func extras(of itemID: String) async throws -> [ServerItem] { [] }
    func setPlayed(_ played: Bool, itemID: String) async throws {}
}

final class DownloadBackendTests: XCTestCase {
    private var temp: URL!

    private var sampleVideo: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Samples/Engine/avsync.mp4")
    }

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-backend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testSeasonFolderSmartDownloadsAndOfflinePlaybackWithProgressSync() async throws {
        let serverID = UUID()
        let mockServer = MockDownloadServer(id: serverID, fileURL: sampleVideo)
        let registry = SourceRegistry(fileURL: temp.appendingPathComponent("sources.json")) { _, _ in mockServer }
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data"),
            cacheDirectory: temp.appendingPathComponent("cache"),
            onlineMetadata: false
        ), registry: registry)

        let downloadsDir = temp.appendingPathComponent("downloads", isDirectory: true)
        let downloads = DownloadManager(directory: downloadsDir, maxConcurrent: 2)
        await backend.attachDownloadManager(
            downloads,
            smartPolicy: SmartDownloadsPolicy(enabled: true, prefetchNextEpisodes: 2, deleteWatchedAfterCompletion: true)
        )

        var cfg = SourceConfiguration.jellyfin(URL(string: "https://mock.local")!, username: "u", name: "MockJF")
        cfg.id = serverID
        cfg.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        try await registry.add(cfg, password: "pw")

        let epIDs: [Int64] = try await backend.database.writer.write { db in
            let src = try Source(name: "MockJF", kind: .jellyfin, rootPath: "freefuse-source://\(serverID.uuidString)/tv").insertAndFetch(db)
            try db.execute(sql: "INSERT INTO backend_source (connectionID, libraryID, sourceID) VALUES (?, 'tv', ?)", arguments: [serverID.uuidString, src.id!])
            let series = try Series(title: "Test Show").insertAndFetch(db)
            let season = try Season(seriesID: series.id!, seasonNumber: 1).insertAndFetch(db)
            var ids: [Int64] = []
            for idx in 1...4 {
                let file = try MediaFile(
                    sourceID: src.id!,
                    path: "/Season 1/Ep\(idx).mp4",
                    url: "freefuse://\(serverID.uuidString)/Season%201/Ep\(idx).mp4",
                    fileName: "Ep\(idx).mp4",
                    size: 1024,
                    modifiedAt: Date()
                ).insertAndFetch(db)
                let ep = try Episode(seriesID: series.id!, seasonID: season.id!, seasonNumber: 1, episodeNumber: idx, title: "Ep \(idx)").insertAndFetch(db)
                _ = try FileLink(mediaFileID: file.id!, episodeID: ep.id!, isPrimary: true).insertAndFetch(db)
                try db.execute(
                    sql: "INSERT INTO server_binding (connectionID, libraryID, itemID, versionID, mediaFileID, seriesID, episodeID) VALUES (?, 'tv', ?, 'v1', ?, ?, ?)",
                    arguments: [serverID.uuidString, "ep-\(idx)", file.id!, series.id!, ep.id!]
                )
                ids.append(ep.id!)
            }
            return ids
        }

        // Download episode 1 offline and mark source offline.
        let prep1 = try await backend.prepareEpisodeDownload(episodeID: epIDs[0])
        let dl1 = await downloads.enqueue(prep1.playable, fileName: "Ep1.mp4", origin: prep1.origin, libraryRef: .episode(epIDs[0]), sourceFileID: prep1.sourceFileID)
        let done1 = await downloads.waitUntilFinished(id: dl1)
        XCTAssertEqual(done1?.state, .completed)

        // prepareSeasonDownloads skips already-downloaded ep1 and returns ep2..ep4 (3 items).
        let ep1ID = epIDs[0]
        let seriesID = try await backend.database.reader.read { try Episode.fetchOne($0, key: ep1ID)!.seriesID }
        let seasonPreps = try await backend.prepareSeasonDownloads(seriesID: seriesID, season: 1)
        XCTAssertEqual(seasonPreps.count, 3)

        let folderReport = try await backend.prepareFolderDownloadsReport(connectionID: serverID, path: "/Season 1", maxFiles: 1)
        XCTAssertEqual(folderReport.items.count, 1)
        XCTAssertTrue(folderReport.truncatedByLimit)

        let folderPreps = try await backend.prepareFolderDownloads(connectionID: serverID, path: "/Season 1")
        XCTAssertEqual(folderPreps.count, 2)

        // Add a second non-downloaded file version linked to ep1 to verify explicit fileID never crosses versions.
        let ep1AltFileID: Int64 = try await backend.database.writer.write { db in
            let srcID = try Int64.fetchOne(db, sql: "SELECT sourceID FROM backend_source WHERE connectionID = ?", arguments: [serverID.uuidString])!
            let alt = try MediaFile(
                sourceID: srcID,
                path: "/Season 1/Ep1-1080p.mp4",
                url: "freefuse://\(serverID.uuidString)/Season%201/Ep1-1080p.mp4",
                fileName: "Ep1-1080p.mp4",
                size: 2048,
                modifiedAt: Date()
            ).insertAndFetch(db)
            _ = try FileLink(mediaFileID: alt.id!, episodeID: ep1ID, isPrimary: false).insertAndFetch(db)
            return alt.id!
        }

        // Offline playback works when source/server is offline, and syncs progress back to store + server!
        await mockServer.setOnline(false)
        let sourceIDs = try await backend.store.sources().compactMap(\.id)
        try await backend.store.setOnline(false, sourceIDs: sourceIDs)
        do {
            _ = try await backend.playback(for: .episode(ep1ID), fileID: ep1AltFileID)
            XCTFail("Expected sourceOffline when explicit version B is not downloaded")
        } catch BackendError.sourceOffline {}

        // File browser playback(connectionID:entry:) & playback(downloadedItem:) both work offline via local copy.
        let browserOffline = try await backend.playback(
            connectionID: serverID,
            entry: prep1.origin.entry,
            preferOfflineCopy: true
        )
        let browserURL = await browserOffline.currentPlayable.url
        XCTAssertTrue(browserURL.isFileURL)
        try await browserOffline.close()

        let dlItem = await downloads.item(id: dl1)
        let downloadedItemSession = try await backend.playback(downloadedItem: try XCTUnwrap(dlItem))
        let dlPlayableURL = await downloadedItemSession.currentPlayable.url
        XCTAssertTrue(dlPlayableURL.isFileURL)
        try await downloadedItemSession.close()

        let offlineSession = try await backend.playback(for: .episode(ep1ID))
        let currentURL = await offlineSession.currentPlayable.url
        XCTAssertTrue(currentURL.isFileURL)
        XCTAssertTrue(currentURL.path.hasPrefix(downloadsDir.standardizedFileURL.path))
        try await offlineSession.start(muted: true)
        try await Task.sleep(for: .milliseconds(300))
        try await offlineSession.close()

        let savedState = try await backend.store.playbackState(for: .episode(ep1ID))
        XCTAssertGreaterThan(savedState?.position ?? 0, 0)

        // When server comes back online, pending_playback flushes progress back to the server.
        await mockServer.setOnline(true)
        try await backend.store.setOnline(true, sourceIDs: sourceIDs)
        try await backend.flushPlaybackReports()
        let events = await mockServer.reportedEvents
        XCTAssertTrue(events.contains { $0.0 == .stop })

        // SmartDownloadsCoordinator: unwatched stop must NEVER prefetch; watched stop deletes ep1 and prefetches ep2 & ep3.
        let smartOpt = await backend.smartDownloads
        let coordinator = try XCTUnwrap(smartOpt)
        let unwatchedResult = try await coordinator.evaluateAfterPlayback(episodeID: ep1ID, isWatched: false)
        XCTAssertTrue(unwatchedResult.isEmpty)
        let stillDownloaded = await downloads.isDownloaded(libraryRef: .episode(epIDs[0]))
        XCTAssertTrue(stillDownloaded)

        let prefetched = try await coordinator.evaluateAfterPlayback(episodeID: ep1ID, isWatched: true)
        XCTAssertEqual(prefetched.count, 2)
        for id in prefetched { _ = await downloads.waitUntilFinished(id: id) }
        let hasEp0 = await downloads.isDownloaded(libraryRef: .episode(epIDs[0]))
        let hasEp1 = await downloads.isDownloaded(libraryRef: .episode(epIDs[1]))
        let hasEp2 = await downloads.isDownloaded(libraryRef: .episode(epIDs[2]))
        XCTAssertFalse(hasEp0)
        XCTAssertTrue(hasEp1)
        XCTAssertTrue(hasEp2)

        // P2-05: Deleting a completed local file allows prepareFolderDownloadsReport to re-prepare it,
        // while intact completed files increment skippedExistingCount.
        for prep in folderPreps {
            let fID = await downloads.enqueue(prep.playable, origin: prep.origin)
            _ = await downloads.waitUntilFinished(id: fID)
        }
        if let ep1Browser = await downloads.offlineItem(connectionID: serverID, path: "/Season 1/Episode1.mp4"),
           let ep1Path = ep1Browser.localURL {
            try FileManager.default.removeItem(at: ep1Path)
        }
        let reportAfterDelete = try await backend.prepareFolderDownloadsReport(connectionID: serverID, path: "/Season 1", downloads: downloads)
        XCTAssertEqual(reportAfterDelete.skippedExistingCount, 1) // Episode2.mp4 still exists on disk
        XCTAssertEqual(reportAfterDelete.items.count, 1) // Episode1.mp4 missing -> re-prepared!

        // P2-06: backend.makeDownloadManager creates a manager without retain cycles.
        let factoryMgr = backend.makeDownloadManager(directory: temp.appendingPathComponent("dl-factory", isDirectory: true))
        let factoryID = await factoryMgr.enqueueIfNew(prep1.playable, origin: prep1.origin, sourceFileID: prep1.sourceFileID)
        XCTAssertTrue(factoryID.inserted)
        _ = await factoryMgr.waitUntilFinished(id: factoryID.id)
    }

    func testRound2NegotiateFailureOfflineFallbackAndRewatchNoDelete() async throws {
        let serverID = UUID()
        let mockServer = MockDownloadServer(id: serverID, fileURL: sampleVideo)
        let registry = SourceRegistry(fileURL: temp.appendingPathComponent("sources-r2.json")) { _, _ in mockServer }
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data-r2"),
            cacheDirectory: temp.appendingPathComponent("cache-r2"),
            onlineMetadata: false
        ), registry: registry)
        let dlDir = temp.appendingPathComponent("dl-r2", isDirectory: true)
        let downloads = backend.makeDownloadManager(directory: dlDir, maxConcurrent: 2)
        await backend.attachDownloadManager(
            downloads,
            smartPolicy: SmartDownloadsPolicy(enabled: true, prefetchNextEpisodes: 1, deleteWatchedAfterCompletion: true)
        )
        var cfg = SourceConfiguration.jellyfin(URL(string: "https://mock.local")!, username: "u", name: "MockJF")
        cfg.id = serverID
        cfg.indexing = SourceIndexingOptions(libraryMode: true, preCacheArtwork: false)
        try await registry.add(cfg, password: "pw")

        let srvSrcID: Int64 = try await backend.database.writer.write { db in
            let s = try Source(name: "Mock Server", kind: .jellyfin, rootPath: "freefuse-source://\(serverID.uuidString)/tv", isEnabled: true).insertAndFetch(db)
            try db.execute(sql: "INSERT INTO backend_source (connectionID, libraryID, sourceID) VALUES (?, 'tv', ?)", arguments: [serverID.uuidString, s.id!])
            return s.id!
        }
        let epID: Int64 = try await backend.database.writer.write { db in
            let show = try Series(title: "Show R2", overview: "", matchKey: "show_r2").insertAndFetch(db)
            let season = try Season(seriesID: show.id!, seasonNumber: 1).insertAndFetch(db)
            let ep = try Episode(seriesID: show.id!, seasonID: season.id!, seasonNumber: 1, episodeNumber: 1, title: "Ep1").insertAndFetch(db)
            let f = try MediaFile(
                sourceID: srvSrcID,
                path: "/S1/Ep1.mp4",
                url: "freefuse://\(serverID.uuidString)/S1/Ep1.mp4",
                fileName: "Ep1.mp4",
                size: 1024,
                modifiedAt: Date()
            ).insertAndFetch(db)
            _ = try FileLink(mediaFileID: f.id!, episodeID: ep.id!, isPrimary: true).insertAndFetch(db)
            try db.execute(
                sql: "INSERT INTO server_binding (connectionID, libraryID, itemID, versionID, mediaFileID, seriesID, episodeID) VALUES (?, 'tv', ?, ?, ?, ?, ?)",
                arguments: [serverID.uuidString, "srv-ep-1", "v1", f.id!, show.id!, ep.id!]
            )
            return ep.id!
        }

        let prep = try await backend.prepareServerDownload(connectionID: serverID, itemID: "srv-ep-1", versionID: "v1", libraryRef: .episode(epID))
        let dlID = await downloads.enqueue(prep.playable, origin: prep.origin, libraryRef: .episode(epID))
        let done = await downloads.waitUntilFinished(id: dlID)
        XCTAssertEqual(done?.state, .completed)

        // P1-03: negotiatePlayback throws -> playbackServer falls back to offline local copy cleanly.
        await mockServer.setFailNegotiation(true)
        let fallbackSession = try await backend.playbackServer(connectionID: serverID, itemID: "srv-ep-1", versionID: "v1")
        let fallbackURL = await fallbackSession.currentPlayable.url
        XCTAssertTrue(fallbackURL.isFileURL)
        XCTAssertTrue(fallbackURL.path.hasPrefix(dlDir.standardizedFileURL.path))
        try await fallbackSession.close()

        // P1-10: Mark epID watched, then replay briefly (<90% threshold) and stop -> offline copy must NOT be deleted!
        try await backend.store.setWatched(.episode(epID), watched: true)
        let rewatchSession = try await backend.playback(for: .episode(epID), preferOfflineCopy: true)
        try await rewatchSession.start(muted: true)
        try await Task.sleep(for: .milliseconds(250))
        try await rewatchSession.close()
        try await Task.sleep(for: .milliseconds(100))
        let stillHasOffline = await downloads.isDownloaded(libraryRef: .episode(epID))
        XCTAssertTrue(stillHasOffline, "Re-watching an already-watched episode below threshold must not delete its offline copy")

        // Round 3 P1-02: Backend.setIndexing preserves detectedDiskProfileRaw on local sources.
        let hddDir = temp.appendingPathComponent("local-hdd", isDirectory: true)
        try FileManager.default.createDirectory(at: hddDir, withIntermediateDirectories: true)
        let hddBackend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data-hdd"),
            cacheDirectory: temp.appendingPathComponent("cache-hdd"),
            onlineMetadata: false,
            diskProfileDetector: DiskProfileDetector { _ in .rotationalHDD }
        ))
        let hddID = try await hddBackend.addSource(SourceConfiguration.local(hddDir, name: "HDD"))
        try await hddBackend.setIndexing(connectionID: hddID, options: SourceIndexingOptions(autoScan: false, preCacheDetails: false))
        let afterIndexing = await hddBackend.registry.configuration(id: hddID)
        XCTAssertEqual(afterIndexing?.indexing?.detectedDiskProfileRaw, DiskProfile.rotationalHDD.rawValue)

        // Round 3 P1-07: offlinePlayableFallback does not reject mounted file:// URLs that differ from localURL.
        let mountedGhost = temp.appendingPathComponent("Volumes/FakeSMB/Ep1.mp4")
        let fallbackPlayable = await backend.offlinePlayableFallback(
            item: .episode(epID),
            fileID: nil,
            directBinding: nil,
            sourceLocation: nil,
            currentPlayable: PlayableItem(url: mountedGhost, resumePosition: 42)
        )
        XCTAssertNotNil(fallbackPlayable)
        XCTAssertEqual(fallbackPlayable?.resumePosition, 42)
        XCTAssertTrue(fallbackPlayable?.url.path.hasPrefix(dlDir.standardizedFileURL.path) == true)
    }
}
