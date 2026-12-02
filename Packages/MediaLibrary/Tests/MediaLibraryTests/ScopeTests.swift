import Foundation
import GRDB
import Testing
@testable import MediaLibrary

@Suite("Source scope / offline / cross-source versions")
struct ScopeTests {
    func sourceID(_ store: LibraryStore, _ name: String) async throws -> Int64 {
        try #require(try await store.sources().first { $0.name == name }?.id)
    }

    @Test func scopeFiltersListsAndHomeRows() async throws {
        let (_, store, _) = try await scanSamples()
        let movies = try await sourceID(store, "Movies"), tv = try await sourceID(store, "TV Shows")
        let movieScope = SourceScope(sourceIDs: [movies]), tvScope = SourceScope(sourceIDs: [tv])
        let all = try await store.movies()
        #expect(try await store.movies(filter: MovieFilter(scope: movieScope)).count == all.count)
        #expect(try await store.movies(filter: MovieFilter(scope: tvScope)).isEmpty)
        #expect(try await store.allSeries(scope: movieScope).isEmpty)
        let allSeries = try await store.allSeries()
        #expect(try await store.allSeries(scope: tvScope).count == allSeries.count)
        #expect(try await store.recentlyAddedMovies(scope: tvScope).isEmpty)
        let picks = try await store.dailyPicks(count: 50, scope: tvScope)
        #expect(picks.allSatisfy { if case .series = $0 { true } else { false } })
        #expect(try await store.search("Inception", scope: tvScope).isEmpty)
        #expect(try await store.search("Inception", scope: movieScope).count == 1)
        #expect(try await store.movies(filter: MovieFilter(scope: SourceScope(sourceIDs: []))).isEmpty)
    }

    @Test func offlineSourceKeepsItemsGrayedNotMissing() async throws {
        let (_, store, _) = try await scanSamples()
        let movies = try await sourceID(store, "Movies"), tv = try await sourceID(store, "TV Shows")
        let before = try await store.movies().count
        try await store.setOnline(false, sourceIDs: [movies, tv])
        let offline = try await store.movies()
        #expect(offline.count == before)
        #expect(offline.allSatisfy { $0.isOffline })
        let series = try await store.allSeries()
        #expect(series.allSatisfy { $0.isOffline })
        #expect(try await store.movies(filter: MovieFilter(scope: SourceScope(hideOffline: true))).isEmpty)
        let matrix = try #require(offline.first { $0.movie.title == "The Matrix" })
        let versions = try await store.versions(of: .movie(matrix.id))
        #expect(!versions.isEmpty && versions.allSatisfy { !$0.isPlayable && !$0.file.isMissing })
        #expect(try await store.counts().missingFiles == 0)
        try await store.setOnline(true, sourceIDs: [movies])
        let back = try await store.movies()
        #expect(back.allSatisfy { !$0.isOffline })
    }

    @Test func versionsSpanSourcesAndPreferPlayable() async throws {
        let (db, store, _) = try await scanSamples()
        let local = try await sourceID(store, "Movies")
        let inception = try #require(try await store.movies().first { $0.movie.title == "Inception" })
        let serverFile = try await db.writer.write { db -> Int64 in
            let source = try Source(name: "Emby 电影", kind: .emby, rootPath: "freefuse-source://emby/lib").insertAndFetch(db)
            let file = try MediaFile(sourceID: source.id!, path: "item/v", url: "freefuse://emby/item/v", fileName: "Inception",
                                     size: 1, modifiedAt: Date(), width: 1280, height: 720).insertAndFetch(db)
            try FileLink(mediaFileID: file.id!, movieID: inception.id, versionLabel: "720p").insert(db)
            return file.id!
        }
        var versions = try await store.versions(of: .movie(inception.id))
        #expect(versions.count == 2)
        #expect(versions.first?.sourceKind == .local)
        #expect(versions.last?.sourceName == "Emby 电影")
        // Preferred (browsed) source wins over local.
        let emby = try #require(versions.last?.file.sourceID)
        versions = try await store.versions(of: .movie(inception.id), prefer: [emby])
        #expect(versions.first?.file.id == serverFile)
        // Local disk unplugged → the server copy is the playable default; the item is not offline.
        try await store.setOnline(false, sourceIDs: [local])
        versions = try await store.versions(of: .movie(inception.id))
        #expect(versions.first?.file.id == serverFile && versions.first?.isPlayable == true)
        let listed = try await store.movies()
        #expect(listed.first { $0.id == inception.id }?.isOffline == false)
        // Scoped to the unplugged disk, it is offline.
        let scoped = try await store.movies(filter: MovieFilter(scope: SourceScope(sourceIDs: [local])))
        #expect(scoped.first { $0.id == inception.id }?.isOffline == true)
    }

    @Test func localScanMergesIntoServerOwnedItem() async throws {
        let db = try LibraryDatabase.inMemory()
        try await db.writer.write { db in
            _ = try Movie(title: "Inception", year: 2010, matchKey: "server:conn:1", metadataSource: "server").insertAndFetch(db)
        }
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: nil)
        let source = try await scanner.addLocalSource(name: "Movies", path: Fixtures.samplesURL.appendingPathComponent("Movies").path)
        _ = try await scanner.scanAndWait(sourceID: source.id!)
        let store = LibraryStore(database: db)
        let hits = try await store.movies().filter { $0.movie.title == "Inception" }
        #expect(hits.count == 1)
        #expect(hits.first?.movie.matchKey.hasPrefix("server:") == true)
    }

    @Test func upNextNeverSkipsOfflineEpisodeAcrossSources() async throws {
        let db = try LibraryDatabase.inMemory()
        let store = LibraryStore(database: db)
        let ids = try await db.writer.write { db -> (Int64, Int64, Int64, Int64, Int64) in
            let srcA = try Source(name: "Emby", kind: .emby, rootPath: "freefuse-source://emby/tv", isOnline: false).insertAndFetch(db)
            let srcB = try Source(name: "NAS", kind: .smb, rootPath: "smb://nas/tv", isOnline: true).insertAndFetch(db)
            let series = try Series(title: "Test Show", sortTitle: "test show", matchKey: "test:show").insertAndFetch(db)
            let season = try Season(seriesID: series.id!, seasonNumber: 1).insertAndFetch(db)
            let e1 = try Episode(seriesID: series.id!, seasonID: season.id!, seasonNumber: 1, episodeNumber: 1, title: "Ep 1").insertAndFetch(db)
            let e2 = try Episode(seriesID: series.id!, seasonID: season.id!, seasonNumber: 1, episodeNumber: 2, title: "Ep 2").insertAndFetch(db)
            let e3 = try Episode(seriesID: series.id!, seasonID: season.id!, seasonNumber: 1, episodeNumber: 3, title: "Ep 3").insertAndFetch(db)
            // Source A (offline) has E1, E2, E3. Source B (online) has E1 and E3 only (missing E2).
            for (ep, idx) in [(e1, 1), (e2, 2), (e3, 3)] {
                let fa = try MediaFile(sourceID: srcA.id!, path: "a/\(idx).mkv", url: "freefuse://emby/a/\(idx)", fileName: "\(idx).mkv", size: 100, modifiedAt: Date()).insertAndFetch(db)
                try FileLink(mediaFileID: fa.id!, episodeID: ep.id!).insert(db)
            }
            for (ep, idx) in [(e1, 1), (e3, 3)] {
                let fb = try MediaFile(sourceID: srcB.id!, path: "b/\(idx).mkv", url: "file:///nas/b/\(idx).mkv", fileName: "\(idx).mkv", size: 100, modifiedAt: Date()).insertAndFetch(db)
                try FileLink(mediaFileID: fb.id!, episodeID: ep.id!).insert(db)
            }
            return (srcA.id!, srcB.id!, e1.id!, e2.id!, e3.id!)
        }
        try await store.updatePlaybackProgress(.episode(ids.2), position: 1190, duration: 1200, at: Date())

        // With hideOffline = true (Home), E2 is offline: must NOT skip E2 and recommend E3.
        let hidden = try await store.continueWatching(scope: SourceScope(hideOffline: true))
        #expect(hidden.isEmpty)
        #expect(try await store.continueWatching(limit: 0, scope: SourceScope(hideOffline: true)).isEmpty)

        // With hideOffline = false, E2 is returned and marked offline.
        let shown = try await store.continueWatching(scope: SourceScope(hideOffline: false))
        #expect(shown.count == 1)
        #expect(shown.first?.ref == .episode(ids.3))
        #expect(shown.first?.isOffline == true)

        // Once Source B also has E2 (overlapping online copy), E2 appears online even with hideOffline = true.
        try await db.writer.write { db in
            let fb2 = try MediaFile(sourceID: ids.1, path: "b/2.mkv", url: "file:///nas/b/2.mkv", fileName: "2.mkv", size: 100, modifiedAt: Date()).insertAndFetch(db)
            try FileLink(mediaFileID: fb2.id!, episodeID: ids.3).insert(db)
        }
        let overlapped = try await store.continueWatching(scope: SourceScope(hideOffline: true))
        #expect(overlapped.count == 1)
        #expect(overlapped.first?.ref == .episode(ids.3))
        #expect(overlapped.first?.isOffline == false)
    }

    @Test func versionsRespectGlobalSourcePriorityAndPreferOverride() async throws {
        let (db, store, _) = try await scanSamples()
        let local = try await sourceID(store, "Movies")
        let inception = try #require(try await store.movies().first { $0.movie.title == "Inception" })
        let (embySource, embyFile, jellyfinSource, jellyfinFile) = try await db.writer.write { db -> (Int64, Int64, Int64, Int64) in
            let s1 = try Source(name: "Emby", kind: .emby, rootPath: "freefuse-source://emby/lib").insertAndFetch(db)
            let f1 = try MediaFile(sourceID: s1.id!, path: "emby/v", url: "freefuse://emby/v", fileName: "Inception.mkv",
                                   size: 100, modifiedAt: Date(), width: 1920, height: 1080).insertAndFetch(db)
            try FileLink(mediaFileID: f1.id!, movieID: inception.id, versionLabel: "1080p").insert(db)

            let s2 = try Source(name: "Jellyfin", kind: .jellyfin, rootPath: "freefuse-source://jf/lib").insertAndFetch(db)
            let f2 = try MediaFile(sourceID: s2.id!, path: "jf/v", url: "freefuse://jf/v", fileName: "Inception.mkv",
                                   size: 200, modifiedAt: Date(), width: 3840, height: 2160).insertAndFetch(db)
            try FileLink(mediaFileID: f2.id!, movieID: inception.id, versionLabel: "4K").insert(db)
            return (s1.id!, f1.id!, s2.id!, f2.id!)
        }

        // Global priority puts Emby first, even ahead of local & 4K Jellyfin.
        let embyFirst = try await store.versions(of: .movie(inception.id), sourcePriority: [embySource, jellyfinSource, local])
        #expect(embyFirst.first?.file.id == embyFile)

        // Switching priority to Jellyfin first updates the default copy.
        let jfFirst = try await store.versions(of: .movie(inception.id), sourcePriority: [jellyfinSource, local, embySource])
        #expect(jfFirst.first?.file.id == jellyfinFile)

        // Explicit single-source browsing (`prefer`) still wins over global priority.
        let preferLocal = try await store.versions(of: .movie(inception.id), prefer: [local], sourcePriority: [embySource, jellyfinSource, local])
        #expect(preferLocal.first?.file.sourceID == local)

        // Offline top-priority source falls back cleanly to the next online source in priority order.
        try await store.setOnline(false, sourceIDs: [embySource])
        let fallback = try await store.versions(of: .movie(inception.id), sourcePriority: [embySource, jellyfinSource, local])
        #expect(fallback.first?.file.id == jellyfinFile)
    }
}
