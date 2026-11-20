import Foundation
import GRDB
import Testing
@testable import MediaLibrary

@Suite("LibraryStore")
struct StoreTests {
    func movie(_ store: LibraryStore, _ title: String) async throws -> MovieListItem {
        try #require(try await store.movies().first { $0.movie.title == title })
    }

    @Test func playbackProgressAndContinueWatching() async throws {
        let (_, store, _) = try await scanSamples()
        let inception = try await movie(store, "Inception")
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        try await store.updatePlaybackProgress(.movie(inception.id), position: 600, duration: 8880, at: t0)
        var cw = try await store.continueWatching()
        #expect(cw.map(\.ref) == [.movie(inception.id)])
        #expect(cw[0].playback?.progress ?? 0 > 0.06)
        #expect(cw[0].isUpNext == false)

        // ≥ 90 % → watched, leaves Continue Watching.
        let state = try await store.updatePlaybackProgress(.movie(inception.id), position: 8000, duration: 8880,
                                                           at: t0.addingTimeInterval(60))
        #expect(state.isWatched)
        #expect(state.position == 0)
        #expect(state.playCount == 1)
        cw = try await store.continueWatching()
        #expect(cw.isEmpty)
        #expect(try await store.unwatchedMovies().contains { $0.id == inception.id } == false)
        #expect(try await store.movies(filter: MovieFilter(watched: .watched)).map(\.id) == [inception.id])

        // Finishing an episode suggests the next one ("up next").
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let eps = try await store.episodes(seriesID: bb.id, season: 1)
        try await store.updatePlaybackProgress(.episode(eps[0].id), position: 1190, duration: 1200,
                                               at: t0.addingTimeInterval(120))
        cw = try await store.continueWatching()
        #expect(cw.first?.ref == .episode(eps[1].id))
        #expect(cw.first?.isUpNext == true)

        // Partially watched episode replaces the suggestion.
        try await store.updatePlaybackProgress(.episode(eps[1].id), position: 100, duration: 1200,
                                               at: t0.addingTimeInterval(180))
        cw = try await store.continueWatching()
        #expect(cw.map(\.ref) == [.episode(eps[1].id)])
        #expect(cw[0].isUpNext == false)

        // Mark watched / unwatched.
        try await store.setWatched(.series(bb.id), watched: true)
        let bbAfter = try #require(try await store.allSeries().first { $0.id == bb.id })
        #expect(bbAfter.isWatched)
        #expect(try await store.seasons(seriesID: bb.id).first?.watchedEpisodeCount == 3)
        try await store.setSeasonWatched(seriesID: bb.id, season: 1, watched: false)
        #expect(try await store.seasons(seriesID: bb.id).first?.watchedEpisodeCount == 0)
        try await store.setWatched(.movie(inception.id), watched: false)
        #expect(try await store.playbackState(for: .movie(inception.id))?.isWatched == false)
    }

    @Test func homeRows() async throws {
        let (_, store, _) = try await scanSamples()
        #expect(try await store.recentlyAddedMovies(limit: 10).count == 4)
        #expect(try await store.recentlyAddedMovies(limit: 2).count == 2)
        #expect(Set(try await store.recentlyAddedSeries().map(\.series.title)) == ["Breaking Bad", "黑镜", "Game of Thrones", "Shameless (US)"])
        #expect(try await store.unwatchedMovies().count == 4)
        #expect(try await store.unwatchedSeries().count == 4)

        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let picks1 = try await store.dailyPicks(count: 3, date: day)
        let picks2 = try await store.dailyPicks(count: 3, date: day.addingTimeInterval(60))
        #expect(picks1.count == 3)
        #expect(picks1 == picks2)   // stable within a day
        var differentSomeDay = false
        for d in 1...10 where try await store.dailyPicks(count: 3, date: day.addingTimeInterval(Double(d) * 86_400)) != picks1 {
            differentSomeDay = true
        }
        #expect(differentSomeDay)
        #expect(try await store.dailyPicks(count: 100, date: day).count == 8)   // 4 movies + 4 series
    }

    @Test func filtersAndSorting() async throws {
        let (db, store, _) = try await scanSamples()
        let titles = { (items: [MovieListItem]) in items.map(\.movie.title) }
        #expect(titles(try await store.movies(sort: .title)) == ["Dune Part Two", "Inception", "Interstellar", "The Matrix"])
        #expect(titles(try await store.movies(sort: .title, ascending: false)).first == "The Matrix")
        #expect(titles(try await store.movies(sort: .releaseDate, ascending: true)) == ["The Matrix", "Inception", "Interstellar", "Dune Part Two"])
        #expect(titles(try await store.movies(filter: MovieFilter(decade: .s2010s))) == ["Inception", "Interstellar"])
        #expect(titles(try await store.movies(filter: MovieFilter(decade: .s2020sAndLater))) == ["Dune Part Two"])
        #expect(titles(try await store.movies(filter: MovieFilter(decade: .s1990s))) == ["The Matrix"])
        #expect(try await store.movies(filter: MovieFilter(decade: .s1940s)).isEmpty)

        if FFProbeMediaProber.defaultExecutablePaths.contains(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            #expect(titles(try await store.movies(filter: MovieFilter(resolution: .uhd4K))) == ["Dune Part Two", "The Matrix"])
            #expect(titles(try await store.movies(filter: MovieFilter(resolution: .fullHD))) == ["Inception"])
            #expect(titles(try await store.movies(filter: MovieFilter(resolution: .hd))) == ["Interstellar"])
            #expect(try await store.movies(filter: MovieFilter(resolution: .sd)).isEmpty)
        }

        // Ratings and genres (set directly; normally from metadata).
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE movie SET rating = 8.8 WHERE title = 'Inception'")
            try db.execute(sql: "UPDATE movie SET rating = 6.5 WHERE title = 'Interstellar'")
            let inception = try Int64.fetchOne(db, sql: "SELECT id FROM movie WHERE title = 'Inception'")!
            try MetadataManager.writeGenres(["Science Fiction", "Action"], movieID: inception, seriesID: nil, db: db)
        }
        #expect(titles(try await store.movies(filter: MovieFilter(rating: .from8))) == ["Inception"])
        #expect(titles(try await store.movies(filter: MovieFilter(rating: .from6))) == ["Interstellar"])
        #expect(titles(try await store.movies(filter: MovieFilter(genre: "Action"))) == ["Inception"])
        #expect(titles(try await store.movies(filter: MovieFilter(genre: "Action", decade: .s2000s))).isEmpty)
        #expect(try await store.movieGenres() == ["Action", "Science Fiction"])
        #expect(RatingBand.from9.displayName == "9+")
        #expect(Decade.s2020sAndLater.displayName == "2020+")
    }

    @Test func searchFTS() async throws {
        let (_, store, _) = try await scanSamples()
        #expect(try await store.search("matrix").map(\.title) == ["The Matrix"])
        #expect(try await store.search("MAT").map(\.title) == ["The Matrix"])
        #expect(try await store.search("黑").map(\.title) == ["黑镜"])
        #expect(try await store.search("黑镜").map(\.kind) == [.series])
        #expect(try await store.search("breaking bad").map(\.title) == ["Breaking Bad"])
        #expect(try await store.search("\"; DROP TABLE movie; --").isEmpty)
        #expect(try await store.search("   ").isEmpty)
        #expect(try await store.search("zzzz").isEmpty)
    }

    @Test func userRatingClampsAndKeepsTombstone() async throws {
        let (db, store, _) = try await scanSamples()
        let matrix = try await movie(store, "The Matrix")
        try await store.setUserRating(.movie(matrix.id), 12)
        #expect(try await store.userRating(.movie(matrix.id)) == 10)
        try await store.setUserRating(.movie(matrix.id), 7.3)
        #expect(try await store.userRating(.movie(matrix.id)) == 7.5)
        try await store.setUserRating(.movie(matrix.id), nil)
        #expect(try await store.userRating(.movie(matrix.id)) == nil)
        #expect(try await db.reader.read { try UserRating.fetchCount($0) } == 1)   // cleared row kept for sync
        let dune = try await movie(store, "Dune Part Two")
        try await store.setUserRating(.movie(dune.id), nil)                          // clearing a never-rated item writes nothing
        #expect(try await db.reader.read { try UserRating.fetchCount($0) } == 1)
    }

    @Test func favoritesCollectionsPlaylists() async throws {
        let (_, store, _) = try await scanSamples()
        let matrix = try await movie(store, "The Matrix")
        let dune = try await movie(store, "Dune Part Two")
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })

        // Favorites
        try await store.setFavorite(.movie(matrix.id), true)
        try await store.setFavorite(.movie(matrix.id), true)   // idempotent
        try await store.setFavorite(.series(bb.id), true)
        #expect(try await store.isFavorite(.movie(matrix.id)))
        #expect(Set(try await store.favorites().map(\.title)) == ["The Matrix", "Breaking Bad"])
        #expect(try await movie(store, "The Matrix").isFavorite)
        try await store.setFavorite(.movie(matrix.id), false)
        #expect(try await store.favorites().map(\.title) == ["Breaking Bad"])

        // Collections
        let sci = try await store.createCollection(name: "Sci-Fi")
        try await store.addToCollection(.movie(dune.id), collectionID: sci.id!)
        try await store.addToCollection(.movie(matrix.id), collectionID: sci.id!)
        try await store.addToCollection(.movie(matrix.id), collectionID: sci.id!)   // no duplicate
        try await store.addToCollection(.series(bb.id), collectionID: sci.id!)
        #expect(try await store.collectionItems(collectionID: sci.id!).map(\.title) == ["Dune Part Two", "The Matrix", "Breaking Bad"])
        try await store.removeFromCollection(.movie(dune.id), collectionID: sci.id!)
        try await store.updateCollection(id: sci.id!, name: "科幻")
        #expect(try await store.collections().map(\.name) == ["科幻"])
        #expect(try await store.movieDetail(id: matrix.id)?.collections.map(\.name) == ["科幻"])
        try await store.deleteCollection(id: sci.id!)
        #expect(try await store.collections().isEmpty)

        // Playlists
        let list = try await store.createPlaylist(name: "周末")
        try await store.addToPlaylist(.movie(matrix.id), playlistID: list.id!)
        try await store.addToPlaylist(.series(bb.id), playlistID: list.id!)   // expands to 3 episodes
        var entries = try await store.playlistEntries(playlistID: list.id!)
        #expect(entries.count == 4)
        #expect(entries[0].title == "The Matrix")
        #expect(entries[1].subtitle == "Breaking Bad · S01E01")
        try await store.movePlaylistEntry(playlistID: list.id!, from: 0, to: 3)
        entries = try await store.playlistEntries(playlistID: list.id!)
        #expect(entries.map(\.ref).last == .movie(matrix.id))
        #expect(entries.map(\.item.position) == [0, 1, 2, 3])
        try await store.removePlaylistEntry(id: entries[0].id)
        entries = try await store.playlistEntries(playlistID: list.id!)
        #expect(entries.count == 3)
        #expect(entries.map(\.item.position) == [0, 1, 2])
        try await store.renamePlaylist(id: list.id!, name: "Weekend")
        #expect(try await store.playlists().map(\.name) == ["Weekend"])
        try await store.deletePlaylist(id: list.id!)
        #expect(try await store.playlists().isEmpty)
    }

    @Test func playlistEntriesAndSummariesExposeProgressAndArtwork() async throws {
        let (_, store, _) = try await scanSamples()
        let matrix = try await movie(store, "The Matrix")
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let list = try await store.createPlaylist(name: "正在看")
        try await store.addToPlaylist(.movie(matrix.id), playlistID: list.id!)
        try await store.addToPlaylist(.series(bb.id), playlistID: list.id!)
        try await store.setFavorite(.movie(matrix.id), true)

        // 10% progress: in progress, not watched, and the preview moves to the front.
        try await store.updatePlaybackProgress(.movie(matrix.id), position: 60, duration: 600)

        var entries = try await store.playlistEntries(playlistID: list.id!)
        let matrixEntry = try #require(entries.first { $0.ref == .movie(matrix.id) })
        #expect(matrixEntry.isInProgress)
        #expect(abs((matrixEntry.progress ?? 0) - 0.1) < 0.0001)
        #expect(matrixEntry.isWatched == false)
        #expect(matrixEntry.isFavorite)
        #expect(matrixEntry.isAvailable)
        #expect(matrixEntry.isOffline == false)
        #expect(matrixEntry.duration == 600)
        #expect(matrixEntry.position == 60)
        #expect(entries[1].episodeCode == "S01E01")
        #expect(entries[1].seriesTitle == "Breaking Bad")

        var summaries = try await store.playlistSummaries()
        let summary = try #require(summaries.first { $0.playlist.id == list.id })
        #expect(summary.entryCount == 4)
        #expect(summary.inProgressCount == 1)
        #expect(summary.previews.count == 3)
        #expect(summary.previews.first?.ref == .movie(matrix.id))
        #expect(summary.totalDuration != nil)

        // Watched: no longer in progress; previews fall back to playlist order.
        try await store.updatePlaybackProgress(.movie(matrix.id), position: 600, duration: 600)
        summaries = try await store.playlistSummaries()
        let watched = try #require(summaries.first { $0.playlist.id == list.id })
        #expect(watched.inProgressCount == 0)
        #expect(watched.previews.first?.ref == .movie(matrix.id))

        entries = try await store.playlistEntries(playlistID: list.id!)
        #expect(entries.first { $0.ref == .movie(matrix.id) }?.isWatched == true)
    }

    @Test func observationsEmitChanges() async throws {
        let (_, store, _) = try await scanSamples()
        let inception = try await movie(store, "Inception")
        #expect(try await store.continueWatching().isEmpty)

        let stream = store.stream(store.observeContinueWatching())
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first?.isEmpty == true)
        try await store.updatePlaybackProgress(.movie(inception.id), position: 60, duration: 600)
        let second = await iterator.next()
        #expect(second?.map(\.ref) == [.movie(inception.id)])

        let countsStream = store.stream(store.observeCounts())
        var countsIterator = countsStream.makeAsyncIterator()
        #expect(await countsIterator.next()?.movies == 4)
    }

    @Test func detailAndVersions() async throws {
        let (_, store, _) = try await scanSamples()
        let matrix = try await movie(store, "The Matrix")
        let detail = try #require(try await store.movieDetail(id: matrix.id))
        #expect(detail.versions.count == 2)
        #expect(detail.extras.isEmpty)
        let heijing = try #require(try await store.allSeries().first { $0.series.title == "黑镜" })
        let sd = try #require(try await store.seriesDetail(id: heijing.id))
        #expect(sd.seasons.map(\.episodeCount) == [2])
        let eps = try await store.episodes(seriesID: heijing.id, season: 1)
        #expect(eps.allSatisfy { $0.isAvailable })
        #expect(try await store.versions(of: .episode(eps[0].id)).count == 1)
        #expect(try await store.sources().map(\.name).sorted() == ["Movies", "TV Shows"])
    }

    @Test func removeSourceDeletesItsWorks() async throws {
        let (_, store, _) = try await scanSamples()
        let tv = try #require(try await store.sources().first { $0.name == "TV Shows" })
        try await store.removeSource(id: tv.id!)
        let counts = try await store.counts()
        #expect(counts.series == 0)
        #expect(counts.episodes == 0)
        #expect(counts.movies == 4)
        #expect(try await store.search("黑镜").isEmpty)
    }
}
