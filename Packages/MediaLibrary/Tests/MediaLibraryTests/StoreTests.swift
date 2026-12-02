import Foundation
import GRDB
import Testing
@testable import MediaLibrary

@Suite("LibraryStore")
struct StoreTests {
    @Test func profilesMigrateAndIsolatePersonalStateAndLateWrites() async throws {
        let queue = try DatabaseQueue(configuration: LibraryDatabase.makeConfiguration())
        try LibraryDatabase.migrator.migrate(queue, upTo: "v11_nfo_metadata")
        let movieID = try await queue.write { db in
            let source = try Source(name: "Profile fixture", rootPath: "/profile-fixture").insertAndFetch(db)
            let movie = try Movie(title: "Shared fixture").insertAndFetch(db)
            let file = try MediaFile(sourceID: source.id!, path: "fixture.mkv", url: "file:///profile-fixture/fixture.mkv",
                                     fileName: "fixture.mkv", size: 123, modifiedAt: .distantPast).insertAndFetch(db)
            try FileLink(mediaFileID: file.id!, movieID: movie.id).insert(db)
            try db.execute(sql: "INSERT INTO playback_state (movieID, position, duration, lastPlayedAt, updatedAt) VALUES (?, 90, 600, ?, ?)",
                           arguments: [movie.id, Date(), Date()])
            try db.execute(sql: "INSERT INTO favorite (movieID, createdAt) VALUES (?, ?)", arguments: [movie.id, Date()])
            try db.execute(sql: "INSERT INTO playlist (id, name, createdAt, updatedAt) VALUES (1, 'Server list', ?, ?)",
                           arguments: [Date(), Date()])
            try db.execute(sql: "INSERT INTO server_group (connectionID, groupID, kind, playlistID) VALUES ('fixture', 'p1', 'playlist', 1)")
            return movie.id!
        }
        let database = try LibraryDatabase(writer: queue)
        let store = LibraryStore(database: database)
        let item = MediaItemRef.movie(movieID)
        #expect(try await store.continueWatching().first?.playback?.position == 90)
        #expect(try await store.isFavorite(item))
        #expect(try await store.playlists().map(\.name) == ["Server list"])

        let guest = try await store.createProfile(name: "Guest")
        let guestID = try #require(guest.id)
        try await store.switchProfile(id: guestID)
        #expect(try await store.continueWatching().isEmpty)
        #expect(try await store.movieDetail(id: movieID)?.isFavorite == false)
        #expect(try await store.playlists().isEmpty)
        try await store.updatePlaybackProgress(item, position: 120, duration: 600)
        try await store.setUserRating(item, 8)
        try await store.setWatchlisted(item, true)
        let playlist = try await store.createPlaylist(name: "Guest's list")
        let playlistID = try #require(playlist.id)
        try await store.addToPlaylist(item, playlistID: playlistID)
        #expect(try await store.playlistEntries(playlistID: playlistID).map(\.ref) == [item])

        // Late callbacks retain the owner captured before switching.
        try await store.switchProfile(id: LibraryProfile.defaultID)
        try await store.updatePlaybackProgress(item, position: 200, duration: 600, profileID: guestID)
        #expect(try await store.continueWatching().first?.playback?.position == 90)
        #expect(try await store.userRating(item) == nil)
        #expect(try await store.watchlistRefs().isEmpty)
        #expect(try await store.playlistEntries(playlistID: playlistID).isEmpty)
        #expect(try await store.playlists().map(\.name) == ["Server list"])
        try await store.switchProfile(id: guestID)
        #expect(try await store.continueWatching().first?.playback?.position == 200)
        #expect(try await store.userRating(item) == 8)
        #expect(try await store.watchlistRefs() == [item])
        try await store.deleteProfile(id: guestID)
        #expect(try await store.activeProfileID() == LibraryProfile.defaultID)
        #expect(try await store.playbackState(for: item, profileID: guestID) == nil)
        #expect(try await store.isFavorite(item))
    }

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

        // Kind filter runs in SQL before prefix(count) so "movies only" / "shows only" fills requested count.
        let moviesOnly = try await store.dailyPicks(count: 4, date: day, kind: .movies)
        #expect(moviesOnly.count == 4)
        #expect(moviesOnly.allSatisfy { if case .movie = $0 { true } else { false } })
        let showsOnly = try await store.dailyPicks(count: 4, date: day, kind: .shows)
        #expect(showsOnly.count == 4)
        #expect(showsOnly.allSatisfy { if case .series = $0 { true } else { false } })

        // Manual shuffle offset changes the order on the same day.
        var shiftedDiffers = false
        for offset in 1...6 where try await store.dailyPicks(count: 3, date: day, seedOffset: offset) != picks1 {
            shiftedDiffers = true
        }
        #expect(shiftedDiffers)

        // Watched movies are excluded when `excludeWatched == true`, included when `false`.
        if case .movie(let firstMovie) = moviesOnly.first {
            try await store.setWatched(.movie(firstMovie.id), watched: true)
            let unwatchedOnly = try await store.dailyPicks(count: 10, date: day, kind: .movies, excludeWatched: true)
            #expect(unwatchedOnly.count == 3)
            #expect(!unwatchedOnly.contains { $0.ref == .movie(firstMovie.id) })
            let includingWatched = try await store.dailyPicks(count: 10, date: day, kind: .movies, excludeWatched: false)
            #expect(includingWatched.count == 4)
        }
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

    // MARK: F7.1 Continue Watching Removal

    @Test func removeMovieFromContinueWatchingAndRestoreOnReplay() async throws {
        let (_, store, _) = try await scanSamples()
        let inception = try await movie(store, "Inception")
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        try await store.updatePlaybackProgress(.movie(inception.id), position: 600, duration: 8880, at: t0)
        #expect(try await store.continueWatching().map(\.ref) == [.movie(inception.id)])

        try await store.removeFromContinueWatching(.movie(inception.id))
        #expect(try await store.continueWatching().isEmpty)

        // Resume position & watched state remain intact.
        let state = try #require(try await store.playbackState(for: .movie(inception.id)))
        #expect(state.position == 600)
        #expect(state.isWatched == false)
        #expect(state.hiddenFromContinueWatching == true)

        // Replaying restores it to Continue Watching.
        try await store.updatePlaybackProgress(.movie(inception.id), position: 650, duration: 8880,
                                               at: t0.addingTimeInterval(60))
        #expect(try await store.continueWatching().map(\.ref) == [.movie(inception.id)])
    }

    @Test func removeInProgressEpisodeDoesNotFallBackToUpNext() async throws {
        let (_, store, _) = try await scanSamples()
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let eps = try await store.episodes(seriesID: bb.id, season: 1)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        try await store.updatePlaybackProgress(.episode(eps[0].id), position: 1190, duration: 1200, at: t0)
        try await store.updatePlaybackProgress(.episode(eps[1].id), position: 120, duration: 1200, at: t0.addingTimeInterval(60))
        #expect(try await store.continueWatching().map(\.ref) == [.episode(eps[1].id)])

        // Removing in-progress E2 must NOT fall back to E1 and resurrect E2 as Up Next.
        try await store.removeFromContinueWatching(.episode(eps[1].id))
        #expect(try await store.continueWatching().isEmpty)

        // Playing E2 again restores E2.
        try await store.updatePlaybackProgress(.episode(eps[1].id), position: 240, duration: 1200, at: t0.addingTimeInterval(120))
        #expect(try await store.continueWatching().map(\.ref) == [.episode(eps[1].id)])
    }

    @Test func removeUpNextSeriesAndRestoreWhenNextEpisodePlayed() async throws {
        let (_, store, _) = try await scanSamples()
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let eps = try await store.episodes(seriesID: bb.id, season: 1)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        try await store.updatePlaybackProgress(.episode(eps[0].id), position: 1190, duration: 1200, at: t0)
        var cw = try await store.continueWatching()
        #expect(cw.map(\.ref) == [.episode(eps[1].id)])
        #expect(cw[0].isUpNext == true)

        // Removing Up Next E2 must hide the series without skipping to E3.
        try await store.removeFromContinueWatching(.episode(eps[1].id))
        #expect(try await store.continueWatching().isEmpty)

        // Marking E2 watched (or playing it) restores E3 as Up Next.
        try await store.setWatched(.episode(eps[1].id), watched: true)
        cw = try await store.continueWatching()
        #expect(cw.map(\.ref) == [.episode(eps[2].id)])
        #expect(cw[0].isUpNext == true)
    }

    @Test func removeSeriesFromContinueWatchingRespectsLimit() async throws {
        let (_, store, _) = try await scanSamples()
        let allMovies = try await store.movies(sort: .title)
        let allSeries = try await store.allSeries()
        let bb = try #require(allSeries.first { $0.series.title == "Breaking Bad" })
        let heijing = try #require(allSeries.first { $0.series.title == "黑镜" })
        let bbEps = try await store.episodes(seriesID: bb.id, season: 1)
        let hjEps = try await store.episodes(seriesID: heijing.id, season: 1)
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        try await store.updatePlaybackProgress(.movie(allMovies[0].id), position: 300, duration: 5000, at: t0)
        try await store.updatePlaybackProgress(.movie(allMovies[1].id), position: 300, duration: 5000, at: t0.addingTimeInterval(10))
        try await store.updatePlaybackProgress(.episode(bbEps[0].id), position: 1190, duration: 1200, at: t0.addingTimeInterval(20))
        try await store.updatePlaybackProgress(.episode(hjEps[0].id), position: 1190, duration: 1200, at: t0.addingTimeInterval(30))

        // Hide the newest movie and newest Up Next series.
        try await store.removeFromContinueWatching(.movie(allMovies[1].id))
        try await store.removeFromContinueWatching(.episode(hjEps[1].id))

        let limited = try await store.continueWatching(limit: 2)
        #expect(limited.count == 2)
        #expect(Set(limited.map(\.ref)) == [.episode(bbEps[1].id), .movie(allMovies[0].id)])
    }

    @Test func continueWatchingDeduplicatesSameTimestampWatchedEpisodes() async throws {
        let (_, store, _) = try await scanSamples()
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let eps = try await store.episodes(seriesID: bb.id, season: 1)
        let sameDate = Date(timeIntervalSince1970: 1_500_000)

        try await store.updatePlaybackProgress(.episode(eps[0].id), position: 950, duration: 1000, at: sameDate)
        try await store.updatePlaybackProgress(.episode(eps[1].id), position: 950, duration: 1000, at: sameDate)

        let cw = try await store.continueWatching(limit: 20)
        #expect(cw.count == 1)
        #expect(cw.map(\.ref) == [.episode(eps[2].id)])
        #expect(cw[0].isUpNext == true)
    }

    // MARK: F7.2 Collection Sorting & Reordering

    @Test func collectionSortOrderSwitchingAndUndatedNullsLast() async throws {
        let (db, store, _) = try await scanSamples()
        let matrix = try await movie(store, "The Matrix")
        let inception = try await movie(store, "Inception")
        let dune = try await movie(store, "Dune Part Two")
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })

        // Create an undated movie and a series with firstAirDate.
        let undatedID = try await db.writer.write { db -> Int64 in
            try db.execute(sql: "UPDATE movie SET releaseDate = '2010-07-16' WHERE id = ?", arguments: [inception.id])
            try db.execute(sql: "UPDATE series SET firstAirDate = '2008-01-20' WHERE id = ?", arguments: [bb.id])
            let m = try Movie(title: "Untitled Mystery", year: nil).insertAndFetch(db)
            return m.id!
        }

        let col = try await store.createCollection(name: "Mixed")
        try await store.addToCollection(.movie(undatedID), collectionID: col.id!)
        try await store.addToCollection(.movie(dune.id), collectionID: col.id!)
        try await store.addToCollection(.movie(matrix.id), collectionID: col.id!)
        try await store.addToCollection(.series(bb.id), collectionID: col.id!)
        try await store.addToCollection(.movie(inception.id), collectionID: col.id!)

        // Custom collection defaults to manual order.
        #expect(try await store.collectionItems(collectionID: col.id!).map(\.title)
                == ["Untitled Mystery", "Dune Part Two", "The Matrix", "Breaking Bad", "Inception"])

        // ReleaseDate ascending: undated ALWAYS last.
        let asc = try await store.collectionItems(collectionID: col.id!, sortOrder: .releaseDate, ascending: true)
        #expect(asc.map(\.title) == ["The Matrix", "Breaking Bad", "Inception", "Dune Part Two", "Untitled Mystery"])

        // ReleaseDate descending: undated STILL last.
        let desc = try await store.collectionItems(collectionID: col.id!, sortOrder: .releaseDate, ascending: false)
        #expect(desc.map(\.title) == ["Dune Part Two", "Inception", "Breaking Bad", "The Matrix", "Untitled Mystery"])

        // Title sort.
        let byTitle = try await store.collectionItems(collectionID: col.id!, sortOrder: .title, ascending: true)
        #expect(byTitle.map(\.title) == ["Breaking Bad", "Dune Part Two", "Inception", "The Matrix", "Untitled Mystery"])

        // Persist sortOrder on collection.
        try await store.setCollectionSortOrder(id: col.id!, sortOrder: .releaseDate)
        #expect(try await store.collection(id: col.id!)?.effectiveSortOrder == .releaseDate)
        #expect(try await store.collectionItems(collectionID: col.id!).map(\.title)
                == ["The Matrix", "Breaking Bad", "Inception", "Dune Part Two", "Untitled Mystery"])
    }

    @Test func collectionManualReorderAndScopeSafety() async throws {
        let (db, store, _) = try await scanSamples()
        let matrix = try await movie(store, "The Matrix")
        let inception = try await movie(store, "Inception")
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let moviesSourceID = try #require(try await store.sources().first { $0.name == "Movies" }?.id)

        let col = try await store.createCollection(name: "Custom")
        try await store.addToCollection(.movie(matrix.id), collectionID: col.id!)
        try await store.addToCollection(.series(bb.id), collectionID: col.id!)
        try await store.addToCollection(.movie(inception.id), collectionID: col.id!)

        try await store.moveCollectionItem(collectionID: col.id!, from: 2, to: 0)
        #expect(try await store.collectionItems(collectionID: col.id!).map(\.title)
                == ["Inception", "The Matrix", "Breaking Bad"])

        // Reordering within movie-only scope must keep series (out of scope) without deleting it.
        let movieScope = SourceScope(sourceIDs: [moviesSourceID])
        let scoped = try await store.collectionItems(collectionID: col.id!, scope: movieScope)
        #expect(scoped.map(\.title) == ["Inception", "The Matrix"])
        try await store.reorderCollectionItems(collectionID: col.id!, orderedRefs: [.movie(matrix.id), .movie(inception.id)])
        #expect(try await store.collectionItems(collectionID: col.id!).map(\.title)
                == ["The Matrix", "Inception", "Breaking Bad"])

        // Server-managed collections reject manual reordering.
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO server_group (connectionID, groupID, kind, collectionID)
                VALUES ('conn-1', 'grp-1', 'collection', ?)
                """, arguments: [col.id!])
        }
        #expect(try await store.isServerManagedCollection(id: col.id!) == true)
        await #expect(throws: LibraryActionError.self) {
            try await store.moveCollectionItem(collectionID: col.id!, from: 0, to: 1)
        }
        await #expect(throws: LibraryActionError.self) {
            try await store.reorderCollectionItems(collectionID: col.id!, orderedRefs: [.movie(inception.id)])
        }
    }

    // MARK: F7.3 Unidentified Files & Manual Match Helpers

    @Test func unidentifiedFilesDetectsFilenameFallbackAndExcludesMatchedOrServerItems() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Unknown Movie (2024).mkv")
        try tmp.file("Matched Movie (2010).mkv")
        try tmp.file("Anime/Mystery Show S01E01-E02.mkv")
        try tmp.file("Extras/Trailer-trailer.mkv")

        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let localSource = try await scanner.addLocalSource(name: "Local", path: tmp.url.path)
        _ = try await scanner.scanAndWait(sourceID: localSource.id!)

        let store = LibraryStore(database: db)
        let http = try TMDBTests().makeStub()
        let pipeline = MetadataPipeline(providers: [NFOProvider(), TMDBProvider(credential: .apiKey("k"), http: http), FilenameMetadataProvider()])
        let manager = MetadataManager(database: db, pipeline: pipeline)

        // Add an unlinked file and a server-owned fallback-looking item.
        try await db.writer.write { db in
            let matched = try #require(try Movie.filter(Column("title") == "Matched Movie").fetchOne(db))
            _ = try db.execute(sql: "UPDATE movie SET metadataSource = 'tmdb', posterURL = 'https://x/p.jpg' WHERE id = ?", arguments: [matched.id!])

            let unlinkedFile = try MediaFile(sourceID: localSource.id!, path: "orphan/clip.mkv", url: "file:///orphan/clip.mkv",
                                             fileName: "clip.mkv", size: 100, modifiedAt: Date()).insertAndFetch(db)
            _ = unlinkedFile

            let srv = try Source(name: "Emby", kind: .emby, rootPath: "freefuse-source://emby/1").insertAndFetch(db)
            let srvFile = try MediaFile(sourceID: srv.id!, path: "srv/item", url: "freefuse://emby/item", fileName: "Server Film.mkv",
                                        size: 100, modifiedAt: Date()).insertAndFetch(db)
            let srvMovie = try Movie(title: "Server Film", matchKey: "server:c:1", metadataSource: "filename").insertAndFetch(db)
            try FileLink(mediaFileID: srvFile.id!, movieID: srvMovie.id!).insert(db)
            try db.execute(sql: """
                INSERT INTO server_binding (connectionID, libraryID, itemID, versionID, mediaFileID, movieID)
                VALUES ('c', 'lib', 'item', 'v1', ?, ?)
                """, arguments: [srvFile.id!, srvMovie.id!])
        }

        var items = try await store.unidentifiedFiles()
        var counts = try await store.counts()
        #expect(counts.unidentifiedFiles == items.count)
        // Expected: Unknown Movie, Mystery Show S01E01-E02 (deduped to 1), orphan/clip.mkv.
        // Excluded: Matched Movie, Trailer extra, Server Film.
        #expect(Set(items.map(\.file.fileName)) == ["Unknown Movie (2024).mkv", "Mystery Show S01E01-E02.mkv", "clip.mkv"])

        let showItem = try #require(items.first { $0.file.fileName == "Mystery Show S01E01-E02.mkv" })
        if case .series = showItem.targetRef {} else { Issue.record("Expected series targetRef for episode") }
        #expect(showItem.seasonNumber == 1)
        #expect(showItem.episodeNumber == 1)

        // Offline filtering on unidentifiedFiles.
        try await store.setOnline(false, sourceIDs: [localSource.id!])
        #expect(try await store.unidentifiedFiles(scope: SourceScope(hideOffline: true)).isEmpty)
        let offlineVisible = try await store.unidentifiedFiles(scope: SourceScope(hideOffline: false))
        #expect(offlineVisible.allSatisfy { $0.isOffline })
        try await store.setOnline(true, sourceIDs: [localSource.id!])

        // Applying manual match removes Unknown Movie from unidentifiedFiles.
        let unknownItem = try #require(items.first { $0.file.fileName == "Unknown Movie (2024).mkv" })
        let target = try #require(unknownItem.targetRef)
        let candidate = MetadataCandidate(provider: "tmdb", kind: .movie, providerID: "27205", title: "盗梦空间", tmdbID: 27205)
        try await manager.apply(candidate, to: target)

        items = try await store.unidentifiedFiles()
        counts = try await store.counts()
        #expect(counts.unidentifiedFiles == items.count)
        #expect(!items.contains { $0.file.fileName == "Unknown Movie (2024).mkv" })
    }

    @Test func ensureLinkAndReclassifyWorkForUnidentifiedFiles() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Wrongly Movie (2024).mkv")
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        _ = try await scanner.scanAndWait(sourceID: source.id!)

        let store = LibraryStore(database: db)
        let movieItem = try #require(try await store.movies().first)
        #expect(movieItem.movie.title == "Wrongly Movie")

        // Reclassify movie → series, then series → movie.
        let seriesRef = try await store.reclassify(.movie(movieItem.id), to: .series)
        guard case .series(let seriesID) = seriesRef else {
            Issue.record("Expected .series ref"); return
        }
        #expect(try await store.movies().isEmpty)
        #expect(try await store.allSeries().map(\.id) == [seriesID])

        let movieRef = try await store.reclassify(seriesRef, to: .movie)
        guard case .movie(let newMovieID) = movieRef else {
            Issue.record("Expected .movie ref"); return
        }
        #expect(try await store.allSeries().isEmpty)
        #expect(try await store.movies().map(\.id) == [newMovieID])

        // EnsureLink on an unlinked media_file creates a valid rematch target.
        let orphanID = try await db.writer.write { db -> Int64 in
            try MediaFile(sourceID: source.id!, path: "orphan/Show.S01E05.mkv", url: "file:///orphan/Show.S01E05.mkv",
                          fileName: "Show.S01E05.mkv", size: 50, modifiedAt: Date()).insertAndFetch(db).id!
        }
        let linkedRef = try await store.ensureLink(forFileID: orphanID, as: .series)
        if case .series = linkedRef {} else { Issue.record("Expected .series target from ensureLink") }
    }

    @Test func unidentifiedFilesIncludesEmptyMetadataSourceAndPreservesOnEmptyRefresh() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("UnmatchedMovie (2024).mkv")
        try tmp.file("ShowEmpty/Season 1/ShowEmpty S01E01.mkv")

        let db = try LibraryDatabase.inMemory()
        // Pipeline without FilenameMetadataProvider produces empty `sources`.
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [NFOProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        _ = try await scanner.scanAndWait(sourceID: source.id!)

        let store = LibraryStore(database: db)
        let movie = try #require(try await store.movies().first)
        #expect(movie.movie.metadataSource == "filename")
        let series = try #require(try await store.allSeries().first)
        #expect(series.series.metadataSource == "filename")

        #expect(try await store.unidentifiedFiles().count == 2)
        #expect(try await store.counts().unidentifiedFiles == 2)

        // Legacy empty string `""` in database must also be surfaced.
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE movie SET metadataSource = '' WHERE id = ?", arguments: [movie.id])
            try db.execute(sql: "UPDATE series SET metadataSource = '' WHERE id = ?", arguments: [series.id])
        }
        #expect(try await store.unidentifiedFiles().count == 2)
        #expect(try await store.counts().unidentifiedFiles == 2)
    }

    @Test func reclassifyDeduplicatesCollectionItemsAndPreservesUserRating() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("DualWork (2024).mkv")
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        _ = try await scanner.scanAndWait(sourceID: source.id!)

        let store = LibraryStore(database: db)
        let movieItem = try #require(try await store.movies().first)
        try await store.setUserRating(.movie(movieItem.id), 8.5)

        // Create a pre-existing series and put both the movie and that series in the same collection.
        let existingSeriesID = try await db.writer.write { db -> Int64 in
            let s = try Series(title: "DualWork", year: 2024, metadataSource: "filename").insertAndFetch(db)
            return s.id!
        }
        let col = try await store.createCollection(name: "DedupCol")
        try await store.addToCollection(.movie(movieItem.id), collectionID: col.id!)
        try await store.addToCollection(.series(existingSeriesID), collectionID: col.id!)

        let seriesRef = try await store.reclassify(.movie(movieItem.id), to: .series)
        #expect(seriesRef == .series(existingSeriesID))
        #expect(try await store.userRating(.series(existingSeriesID)) == 8.5)
        let rowCount = try await db.reader.read { db in
            try CollectionItem.filter(Column("collectionID") == col.id!).fetchCount(db)
        }
        #expect(rowCount == 1)

        // Reverse direction: series -> movie (with user_rating + pre-existing movie in same collection).
        let existingMovieID = try await db.writer.write { db -> Int64 in
            let m = try Movie(title: "DualWork", year: 2024, metadataSource: "filename").insertAndFetch(db)
            return m.id!
        }
        try await store.addToCollection(.movie(existingMovieID), collectionID: col.id!)
        let movieRef = try await store.reclassify(.series(existingSeriesID), to: .movie)
        #expect(movieRef == .movie(existingMovieID))
        #expect(try await store.userRating(.movie(existingMovieID)) == 8.5)
        let reverseRowCount = try await db.reader.read { db in
            try CollectionItem.filter(Column("collectionID") == col.id!).fetchCount(db)
        }
        #expect(reverseRowCount == 1)
    }

    @Test func migrationV10BackwardCompatibility() async throws {
        let queue = try DatabaseQueue(configuration: LibraryDatabase.makeConfiguration())
        try LibraryDatabase.migrator.migrate(queue, upTo: "v9_user_rating")
        try await queue.write { db in
            let now = Date()
            try db.execute(sql: """
                INSERT INTO source (name, kind, rootPath, isEnabled, createdAt, isOnline)
                VALUES ('S', 'local', '/tmp/s', 1, ?, 1)
                """, arguments: [now])
            let srcID = db.lastInsertedRowID
            try db.execute(sql: """
                INSERT INTO movie (title, sortTitle, year, releaseDate, matchKey, addedAt, updatedAt)
                VALUES ('Sequel', 'Sequel', 2020, '2020-05-01', 'sequel|2020', ?, ?),
                       ('First', 'First', 2010, '2010-05-01', 'first|2010', ?, ?)
                """, arguments: [now, now, now, now])
            let m2 = try Int64.fetchOne(db, sql: "SELECT id FROM movie WHERE title = 'Sequel'")!
            let m1 = try Int64.fetchOne(db, sql: "SELECT id FROM movie WHERE title = 'First'")!
            try db.execute(sql: """
                INSERT INTO media_file (sourceID, path, url, fileName, size, modifiedAt, addedAt, updatedAt)
                VALUES (?, 'a.mkv', 'file:///a.mkv', 'a.mkv', 10, ?, ?, ?),
                       (?, 'b.mkv', 'file:///b.mkv', 'b.mkv', 10, ?, ?, ?)
                """, arguments: [srcID, now, now, now, srcID, now, now, now])
            let files = try Int64.fetchAll(db, sql: "SELECT id FROM media_file ORDER BY id")
            try db.execute(sql: "INSERT INTO file_link (mediaFileID, movieID, createdAt) VALUES (?, ?, ?), (?, ?, ?)",
                           arguments: [files[0], m2, now, files[1], m1, now])
            try db.execute(sql: "INSERT INTO playback_state (movieID, position, isWatched, playCount, lastPlayedAt, updatedAt) VALUES (?, 10, 0, 0, ?, ?)",
                           arguments: [m1, now, now])
            try db.execute(sql: "INSERT INTO collection (name, tmdbCollectionID, createdAt, updatedAt) VALUES ('TMDB Legacy', 555, ?, ?)",
                           arguments: [now, now])
            let colID = db.lastInsertedRowID
            try db.execute(sql: "INSERT INTO collection_item (collectionID, movieID, position, addedAt) VALUES (?, ?, 0, ?), (?, ?, 1, ?)",
                           arguments: [colID, m2, now, colID, m1, now])
        }

        // Migrate v9 -> v10_library_gaps
        let db = try LibraryDatabase(writer: queue)
        let store = LibraryStore(database: db)

        let ps = try #require(try await db.reader.read { try PlaybackState.fetchOne($0) })
        #expect(ps.hiddenFromContinueWatching == false)
        #expect(try await store.continueWatching().count == 1)

        let col = try #require(try await store.collections().first)
        #expect(col.sortOrder == nil)
        #expect(col.effectiveSortOrder == .releaseDate)
        #expect(try await store.collectionItems(collectionID: col.id!).map(\.title) == ["First", "Sequel"])
    }

    @Test func updatePlaybackProgressWithCompletionTriggersOnlyOnThresholdTransition() async throws {
        let (_, store, _) = try await scanSamples()
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let ep = try #require(try await store.episodes(seriesID: bb.id, season: 1).first)

        let early = try await store.updatePlaybackProgressWithCompletion(.episode(ep.id), position: 100, duration: 1000)
        #expect(early.state.isWatched == false)
        #expect(early.reachedThreshold == false)

        let threshold = try await store.updatePlaybackProgressWithCompletion(.episode(ep.id), position: 920, duration: 1000)
        #expect(threshold.state.isWatched == true)
        #expect(threshold.reachedThreshold == true)

        // Early stop while re-watching an already-watched episode stays watched,
        // without falsely reporting threshold completion for this playback.
        let rewatch = try await store.updatePlaybackProgressWithCompletion(.episode(ep.id), position: 100, duration: 1000)
        #expect(rewatch.state.isWatched == true)
        #expect(rewatch.reachedThreshold == false)
    }

    @Test func continueWatchingDeduplicatesMultipleInProgressEpisodesPerSeries() async throws {
        let (_, store, _) = try await scanSamples()
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let shameless = try #require(try await store.allSeries().first { $0.series.title == "Shameless (US)" })
        let bbEps = try await store.episodes(seriesID: bb.id, season: 1)
        let shEps = try await store.episodes(seriesID: shameless.id, season: 1)
        #expect(bbEps.count >= 3)
        #expect(shEps.count >= 1)

        let t0 = Date(timeIntervalSince1970: 2_000_000)
        // Older progress on another show, followed by 3 different in-progress episodes of Breaking Bad.
        try await store.updatePlaybackProgress(.episode(shEps[0].id), position: 120, duration: 3000, at: t0)
        try await store.updatePlaybackProgress(.episode(bbEps[0].id), position: 100, duration: 3000, at: t0.addingTimeInterval(60))
        try await store.updatePlaybackProgress(.episode(bbEps[2].id), position: 200, duration: 3000, at: t0.addingTimeInterval(120))
        try await store.updatePlaybackProgress(.episode(bbEps[1].id), position: 300, duration: 3000, at: t0.addingTimeInterval(180))

        // Limit = 2 must return BOTH shows (Breaking Bad's 3 half-watched episodes deduplicate to 1
        // before applying `limit`, keeping only the most recently played episode: E2).
        let cw = try await store.continueWatching(limit: 2)
        #expect(cw.count == 2)
        #expect(cw[0].ref == .episode(bbEps[1].id))
        #expect(cw[0].isUpNext == false)
        #expect(cw[1].ref == .episode(shEps[0].id))
        #expect(cw[1].isUpNext == false)
    }

    @Test func continueWatchingPrefersNewerFinishedEpisodeUpNextOverOlderInProgress() async throws {
        let (_, store, _) = try await scanSamples()
        let bb = try #require(try await store.allSeries().first { $0.series.title == "Breaking Bad" })
        let eps = try await store.episodes(seriesID: bb.id, season: 1)
        #expect(eps.count >= 3)

        let t0 = Date(timeIntervalSince1970: 2_100_000)
        // E1 left half-watched earlier, then user skips ahead and finishes E2 later.
        try await store.updatePlaybackProgress(.episode(eps[0].id), position: 120, duration: 3000, at: t0)
        try await store.updatePlaybackProgress(.episode(eps[1].id), position: 2900, duration: 3000, at: t0.addingTimeInterval(300))

        let cw = try await store.continueWatching(limit: 10)
        #expect(cw.map(\.ref) == [.episode(eps[2].id)])
        #expect(cw[0].isUpNext == true)

        // Removing E1/E3 from Continue Watching must not resurrect older half-watched episodes.
        try await store.removeFromContinueWatching(.episode(eps[1].id))
        let afterHide = try await store.continueWatching(limit: 10)
        #expect(afterHide.isEmpty)

        // Same-timestamp two half-watched episodes: removing the shown card hides the whole series
        // instead of resurrecting the sibling episode.
        let tSame = Date(timeIntervalSince1970: 2_200_000)
        try await store.updatePlaybackProgress(.episode(eps[0].id), position: 100, duration: 3000, at: tSame)
        try await store.updatePlaybackProgress(.episode(eps[2].id), position: 200, duration: 3000, at: tSame)
        let shownSame = try await store.continueWatching(limit: 10)
        #expect(shownSame.count == 1)
        try await store.removeFromContinueWatching(shownSame[0].ref)
        #expect(try await store.continueWatching(limit: 10).isEmpty)
    }

    @Test func continueWatchingOfflineMidRewatchDoesNotPushUpNext() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        let dir1 = tmp.url.appendingPathComponent("src1")
        let dir2 = tmp.url.appendingPathComponent("src2")
        try FileManager.default.createDirectory(at: dir1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir2, withIntermediateDirectories: true)
        try tmp.file("src1/Show/Season 1/Show.S01E01.mkv")
        try tmp.file("src2/Show/Season 1/Show.S01E02.mkv")

        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let store = LibraryStore(database: db)
        let s1 = try await scanner.addLocalSource(name: "Disk1", path: dir1.path)
        let s2 = try await scanner.addLocalSource(name: "Disk2", path: dir2.path)
        _ = try await scanner.scanAndWait(sourceID: s1.id!)
        _ = try await scanner.scanAndWait(sourceID: s2.id!)

        let show = try #require(try await store.allSeries().first)
        let eps = try await store.episodes(seriesID: show.id, season: 1)
        #expect(eps.count == 2)
        let e1 = eps[0]

        let t0 = Date(timeIntervalSince1970: 2_300_000)
        // Finish E1 (isWatched = true), then start re-watching E1 and pause halfway (isWatched remains true).
        try await store.updatePlaybackProgress(.episode(e1.id), position: 2900, duration: 3000, at: t0)
        try await store.updatePlaybackProgress(.episode(e1.id), position: 500, duration: 3000, at: t0.addingTimeInterval(120))

        // Take Disk1 (E1) offline while Disk2 (E2) stays online.
        try await store.setOnline(false, sourceIDs: [s1.id!])

        // With hideOffline = true (Home default), E1 is hidden as offline and E2 must NOT be pushed as Up Next.
        let cwHidden = try await store.continueWatching(limit: 10, scope: SourceScope(hideOffline: true))
        #expect(cwHidden.isEmpty)

        // When hideOffline = false, E1 itself appears as in-progress (offline), not E2 as Up Next.
        let cwAll = try await store.continueWatching(limit: 10, scope: SourceScope(hideOffline: false))
        #expect(cwAll.map(\.ref) == [.episode(e1.id)])
        #expect(cwAll[0].isUpNext == false)
        #expect(cwAll[0].isOffline == true)
    }
}
