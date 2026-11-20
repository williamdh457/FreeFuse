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
}
