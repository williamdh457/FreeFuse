import CryptoKit
import Foundation
import GRDB
import Testing
@testable import MediaLibrary

@Suite("TMDB")
struct TMDBTests {
    func makeStub() throws -> StubHTTPClient {
        let http = StubHTTPClient()
        try http.route("/3/search/movie", fixture: "tmdb_search_movie_inception.json")
        try http.route("/3/movie/27205", fixture: "tmdb_movie_27205.json")
        try http.route("/3/movie/603", fixture: "tmdb_movie_603.json")
        try http.route("/3/search/tv", fixture: "tmdb_search_tv_breaking_bad.json")
        try http.route("/3/tv/1396", fixture: "tmdb_tv_1396.json")
        try http.route("/3/tv/1396/season/1", fixture: "tmdb_tv_1396_season_1.json")
        return http
    }

    @Test func movieSearchAndDetails() async throws {
        let http = try makeStub()
        let tmdb = TMDBProvider(credential: .apiKey("test-key"), language: "zh-CN", http: http)
        let md = try #require(try await tmdb.movieMetadata(for: MetadataQuery(kind: .movie, title: "Inception", year: 2010)))
        #expect(md.title == "盗梦空间")
        #expect(md.originalTitle == "Inception")
        #expect(md.year == 2010)
        #expect(md.tmdbID == 27205)
        #expect(md.imdbID == "tt1375666")
        #expect(md.runtime == 148)
        #expect(md.genres == ["动作", "科幻", "冒险"])
        #expect(md.posterURL?.absoluteString == "https://image.tmdb.org/t/p/w780/lQEjWasu07JbQHdfFI5VnEUfId2.jpg")
        #expect(md.credits.first { $0.role == .cast }?.name == "Leonardo DiCaprio")
        #expect(md.credits.first { $0.role == .cast }?.character == "Dom Cobb")
        #expect(md.credits.contains { $0.role == .director && $0.name == "Christopher Nolan" })
        #expect(md.credits.contains { $0.role == .writer && $0.name == "Christopher Nolan" })
        #expect(!md.credits.contains { $0.name == "Hans Zimmer" })
        #expect(md.collection == nil)

        // v3 key goes in the query string, language is passed through.
        let search = try #require(http.requests.first { $0.url?.path == "/3/search/movie" })
        let items = URLComponents(url: search.url!, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(items.contains(URLQueryItem(name: "api_key", value: "test-key")))
        #expect(items.contains(URLQueryItem(name: "query", value: "Inception")))
        #expect(items.contains(URLQueryItem(name: "year", value: "2010")))
        #expect(items.contains(URLQueryItem(name: "language", value: "zh-CN")))
        let details = try #require(http.requests.first { $0.url?.path == "/3/movie/27205" })
        #expect(details.url!.query!.contains("append_to_response=credits,images"))
        #expect(search.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func bearerTokenUsesAuthorizationHeader() async throws {
        let http = try makeStub()
        let token = "eyJhbGciOiJIUzI1NiJ9.e30.signature"
        #expect(TMDBCredential(token) == .bearerToken(token))
        #expect(TMDBCredential("0123456789abcdef0123456789abcdef") == .apiKey("0123456789abcdef0123456789abcdef"))
        let tmdb = TMDBProvider(credential: TMDBCredential(token), language: "en-US", http: http)
        _ = try await tmdb.movieMetadata(for: MetadataQuery(kind: .movie, title: "", tmdbID: 603))
        let request = try #require(http.requests.first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(token)")
        #expect(!(request.url!.query ?? "").contains("api_key"))
    }

    @Test func movieCollection() async throws {
        let tmdb = TMDBProvider(credential: .apiKey("k"), http: try makeStub())
        let md = try #require(try await tmdb.movieMetadata(for: MetadataQuery(kind: .movie, title: "", tmdbID: 603)))
        #expect(md.collection == CollectionInfo(tmdbID: 2344, name: "黑客帝国（系列）",
                                                posterURL: URL(string: "https://image.tmdb.org/t/p/w780/bV9qTVHTVf0gkW0j7p7M0ILD4pG.jpg")))
        #expect(md.tagline == nil)   // empty string → nil
    }

    @Test func tvAndSeason() async throws {
        let http = try makeStub()
        let tmdb = TMDBProvider(credential: .apiKey("k"), http: http)
        let md = try #require(try await tmdb.seriesMetadata(for: MetadataQuery(kind: .series, title: "Breaking Bad",
                                                                                seasonNumbers: [1])))
        #expect(md.title == "绝命毒师")
        #expect(md.originalTitle == "Breaking Bad")
        #expect(md.tmdbID == 1396)
        #expect(md.imdbID == "tt0903747")
        #expect(md.year == 2008)
        #expect(md.credits.contains { $0.role == .creator && $0.name == "Vince Gilligan" })
        #expect(md.episode(season: 1, number: 1)?.title == "试播集")
        #expect(md.episode(season: 1, number: 3)?.runtime == 48)
        #expect(md.seasons.first?.posterURL != nil)
        #expect(http.requestedPaths.contains("/3/tv/1396/season/1"))
    }

    @Test func searchCandidates() async throws {
        let tmdb = TMDBProvider(credential: .apiKey("k"), http: try makeStub())
        let candidates = try await tmdb.search("Inception", kind: .movie, year: nil)
        #expect(candidates.count == 2)
        #expect(candidates[0].tmdbID == 27205)
        #expect(candidates[0].year == 2010)
        #expect(candidates[1].overview == nil)
    }

    @Test func bestMatchPrefersExactTitleAndYear() {
        struct R { var title: String; var year: Int }
        let results = [R(title: "Dune", year: 1984), R(title: "Dune", year: 2021), R(title: "Dune: Part Two", year: 2024)]
        let pick = TMDBProvider.bestMatch(results, title: "dune", year: 2021, titles: { [$0.title] }, year: { $0.year })
        #expect(pick?.year == 2021)
        let pick2 = TMDBProvider.bestMatch(results, title: "Dune Part Two", year: 2024, titles: { [$0.title] }, year: { $0.year })
        #expect(pick2?.year == 2024)
    }
}

@Suite("TVmaze")
struct TVmazeTests {
    @Test func decodesFixtures() async throws {
        let http = StubHTTPClient()
        try http.route("/search/shows", fixture: "tvmaze_search_shows.json")
        try http.route("/shows/169", fixture: "tvmaze_show_169.json")
        let tvmaze = TVmazeProvider(http: http)
        let md = try #require(try await tvmaze.seriesMetadata(for: MetadataQuery(kind: .series, title: "Breaking Bad",
                                                                                  seasonNumbers: [1])))
        #expect(md.title == "Breaking Bad")
        #expect(md.tvmazeID == 169)
        #expect(md.imdbID == "tt0903747")
        #expect(md.year == 2008)
        #expect(md.genres.contains("Drama"))
        #expect(md.overview?.contains("<") == false)   // HTML stripped
        #expect(md.posterURL != nil)
        #expect(md.seasons.map(\.seasonNumber) == [1])
        #expect(md.seasons[0].episodes.count == 7)
        #expect(md.episode(season: 1, number: 1)?.title == "Pilot")
        #expect(md.credits.first?.name == "Bryan Cranston")
        #expect(md.credits.first?.character == "Walter White")
        #expect(try await tvmaze.search("x", kind: .movie, year: nil).isEmpty)
        #expect(try await tvmaze.movieMetadata(for: MetadataQuery(kind: .movie, title: "Breaking Bad")) == nil)
    }

    /// Live smoke test against api.tvmaze.com. Skipped (passes trivially) when offline.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FREEFUSE_OFFLINE"] == nil))
    func liveSmokeTest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        let tvmaze = TVmazeProvider(http: URLSessionHTTPClient(session: URLSession(configuration: config)))
        let md: SeriesMetadata?
        do {
            md = try await tvmaze.seriesMetadata(for: MetadataQuery(kind: .series, title: "Breaking Bad", seasonNumbers: [1]))
        } catch let error as URLError {
            print("TVmaze smoke test skipped (offline): \(error.code)")
            return
        }
        #expect(md?.tvmazeID == 169)
        #expect(md?.episode(season: 1, number: 1)?.title == "Pilot")
    }
}

@Suite("NFO")
struct NFOTests {
    @Test func movieNFOAndArtwork() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        let video = try tmp.file("Heat (1995)/Heat (1995).mkv")
        try tmp.file("Heat (1995)/movie.nfo", contents: """
            <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
            <movie>
              <title>盗火线</title>
              <originaltitle>Heat</originaltitle>
              <year>1995</year>
              <plot>A group of professional bank robbers…</plot>
              <runtime>170</runtime>
              <ratings><rating name="imdb"><value>7.0</value></rating>
                       <rating name="themoviedb" default="true"><value>7.9</value></rating></ratings>
              <genre>Crime</genre><genre>Drama</genre>
              <director>Michael Mann</director>
              <uniqueid type="tmdb">949</uniqueid>
              <uniqueid type="imdb" default="true">tt0113277</uniqueid>
              <actor><name>Al Pacino</name><role>Vincent Hanna</role><order>0</order></actor>
              <actor><name>Robert De Niro</name><role>Neil McCauley</role><order>1</order></actor>
            </movie>
            https://www.themoviedb.org/movie/949
            """)
        try tmp.file("Heat (1995)/poster.jpg")
        try tmp.file("Heat (1995)/fanart.jpg")
        let md = try #require(try await NFOProvider().movieMetadata(for: MetadataQuery(kind: .movie, title: "Heat",
                                                                                         fileURLs: [video])))
        #expect(md.title == "盗火线")
        #expect(md.originalTitle == "Heat")
        #expect(md.year == 1995)
        #expect(md.rating == 7.9)
        #expect(md.runtime == 170)
        #expect(md.tmdbID == 949)
        #expect(md.imdbID == "tt0113277")
        #expect(md.genres == ["Crime", "Drama"])
        #expect(md.credits.filter { $0.role == .cast }.map(\.name) == ["Al Pacino", "Robert De Niro"])
        #expect(md.credits.contains { $0.role == .director && $0.name == "Michael Mann" })
        #expect(md.posterURL?.lastPathComponent == "poster.jpg")
        #expect(md.backdropURL?.lastPathComponent == "fanart.jpg")
    }

    @Test func genericArtworkIgnoredInSharedFolder() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        let a = try tmp.file("Movies/Heat (1995).mkv")
        try tmp.file("Movies/Alien (1979).mkv")
        try tmp.file("Movies/poster.jpg")
        try tmp.file("Movies/Heat (1995)-poster.jpg")
        let md = try await NFOProvider().movieMetadata(for: MetadataQuery(kind: .movie, title: "Heat", fileURLs: [a]))
        #expect(md?.posterURL?.lastPathComponent == "Heat (1995)-poster.jpg")
    }

    @Test func urlOnlyNFO() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        let video = try tmp.file("Heat (1995).mkv")
        try tmp.file("Heat (1995).nfo", contents: "https://www.imdb.com/title/tt0113277/")
        let md = try await NFOProvider().movieMetadata(for: MetadataQuery(kind: .movie, title: "Heat", fileURLs: [video]))
        #expect(md?.imdbID == "tt0113277")
        #expect(md?.title == nil)
    }

    @Test func tvShowNFOWithEpisodes() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("黑镜/tvshow.nfo", contents: """
            <tvshow><title>黑镜</title><originaltitle>Black Mirror</originaltitle><premiered>2011-12-04</premiered>
            <plot>科技与人性。</plot><uniqueid type="tmdb">42009</uniqueid><genre>科幻</genre></tvshow>
            """)
        try tmp.file("黑镜/folder.jpg")
        try tmp.file("黑镜/season01-poster.jpg")
        let ep = try tmp.file("黑镜/第1季/黑镜 第1季 第1集.mp4")
        try tmp.file("黑镜/第1季/黑镜 第1季 第1集.nfo", contents: """
            <episodedetails><title>国歌</title><season>1</season><episode>1</episode><aired>2011-12-04</aired></episodedetails>
            """)
        try tmp.file("黑镜/第1季/黑镜 第1季 第1集-thumb.jpg")
        let query = MetadataQuery(kind: .series, title: "黑镜", fileURLs: [ep],
                                  folderURL: MetadataManager.seriesFolder(for: ep), seasonNumbers: [1],
                                  episodeFiles: [EpisodeFileRef(seasonNumber: 1, episodeNumber: 1, url: ep)])
        #expect(query.folderURL?.lastPathComponent == "黑镜")
        let md = try #require(try await NFOProvider().seriesMetadata(for: query))
        #expect(md.title == "黑镜")
        #expect(md.originalTitle == "Black Mirror")
        #expect(md.year == 2011)
        #expect(md.tmdbID == 42009)
        #expect(md.posterURL?.lastPathComponent == "folder.jpg")
        #expect(md.seasons.first?.posterURL?.lastPathComponent == "season01-poster.jpg")
        #expect(md.episode(season: 1, number: 1)?.title == "国歌")
        #expect(md.episode(season: 1, number: 1)?.stillURL?.lastPathComponent == "黑镜 第1季 第1集-thumb.jpg")
    }
}

/// Records which providers were asked.
struct SpyProvider: MetadataProvider {
    let id: String
    let movie: MovieMetadata?
    let series: SeriesMetadata?
    let log: Log

    final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []
        func add(_ s: String) { lock.withLock { entries.append(s) } }
        var all: [String] { lock.withLock { entries } }
    }

    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? {
        log.add("\(id):movie:\(query.tmdbID.map(String.init) ?? "-")")
        return movie
    }

    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        log.add("\(id):series")
        return series
    }
}

@Suite("MetadataPipeline")
struct PipelineTests {
    @Test func standardOrder() {
        #expect(MetadataPipeline.standard().providers.map(\.id) == ["nfo", "bangumi", "tvmaze", "filename"])
        #expect(MetadataPipeline.standard(tmdb: .apiKey("k")).providers.map(\.id) == ["nfo", "tmdb", "bangumi", "tvmaze", "filename"])
        #expect(MetadataPipeline.offline.providers.map(\.id) == ["nfo", "filename"])
    }

    @Test func idsFlowToLaterProvidersAndFieldsMerge() async {
        let log = SpyProvider.Log()
        let pipeline = MetadataPipeline(providers: [
            SpyProvider(id: "nfo", movie: MovieMetadata(title: "本地标题", tmdbID: 42, sources: ["nfo"]), series: nil, log: log),
            SpyProvider(id: "tmdb", movie: MovieMetadata(title: "Remote", overview: "Plot",
                                                         posterURL: URL(string: "https://x/p.jpg"), sources: ["tmdb"]),
                        series: nil, log: log),
            SpyProvider(id: "late", movie: MovieMetadata(tagline: "never"), series: nil, log: log),
            FilenameMetadataProvider(),
        ])
        let outcome = await pipeline.movieMetadata(for: MetadataQuery(kind: .movie, title: "file title"))
        #expect(log.all == ["nfo:movie:-", "tmdb:movie:42"])   // complete after tmdb → stop
        #expect(outcome.metadata.title == "本地标题")            // earlier provider wins
        #expect(outcome.metadata.overview == "Plot")
        #expect(outcome.metadata.sources == ["nfo", "tmdb"])
    }

    @Test func onlinePrecedenceStillUsesNFOIDsAndSeparateArtworkChoice() async {
        let log = SpyProvider.Log()
        let local = MovieMetadata(title: "本地标题", overview: "本地简介", posterURL: URL(fileURLWithPath: "/m/poster.jpg"), tmdbID: 42, sources: ["nfo"])
        let remote = MovieMetadata(title: "Remote", overview: "Plot", tagline: "Tag", posterURL: URL(string: "https://x/p.jpg"), sources: ["tmdb"])
        var pipeline = MetadataPipeline(providers: [SpyProvider(id: "nfo", movie: local, series: nil, log: log),
                                                    SpyProvider(id: "tmdb", movie: remote, series: nil, log: log), FilenameMetadataProvider()],
                                        preferLocalMetadata: false, preferLocalArtwork: true)
        var md = await pipeline.movieMetadata(for: MetadataQuery(kind: .movie, title: "file")).metadata
        #expect(log.all == ["nfo:movie:-", "tmdb:movie:42"])   // NFO complete, but online still consulted with its ID
        #expect(md.title == "Remote"); #expect(md.overview == "Plot"); #expect(md.tagline == "Tag")
        #expect(md.posterURL?.isFileURL == true)                // local artwork kept
        pipeline.preferLocalMetadata = true; pipeline.preferLocalArtwork = false
        md = await pipeline.movieMetadata(for: MetadataQuery(kind: .movie, title: "file")).metadata
        #expect(md.title == "本地标题"); #expect(md.tagline == "Tag")
        #expect(md.posterURL?.host == "x")
    }

    @Test func filenameFallbackWhenNothingFound() async {
        let pipeline = MetadataPipeline(providers: [NFOProvider(), FilenameMetadataProvider()])
        let outcome = await pipeline.movieMetadata(for: MetadataQuery(kind: .movie, title: "Heat", year: 1995))
        #expect(outcome.metadata.title == "Heat")
        #expect(outcome.metadata.year == 1995)
        #expect(outcome.metadata.sources == ["filename"])
    }

    @Test func providerErrorsAreCollected() async throws {
        let http = StubHTTPClient()   // every request → 404
        http.route("/3/search/movie", data: Data("{\"status_code\":7}".utf8), status: 401)
        let pipeline = MetadataPipeline(providers: [TMDBProvider(credential: .apiKey("bad"), http: http),
                                                    FilenameMetadataProvider()])
        let outcome = await pipeline.movieMetadata(for: MetadataQuery(kind: .movie, title: "Heat"))
        #expect(outcome.metadata.title == "Heat")
        #expect(outcome.errors.count == 1)
        #expect(outcome.errors[0].contains("401"))
    }
}

@Suite("ArtworkCache")
struct ArtworkCacheTests {
    @Test func downloadsOnceAndNamesByHash() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        let http = StubHTTPClient()
        http.route("/t/p/w780/poster.jpg", data: Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jq1kAAAAASUVORK5CYII=")!)
        let cache = ArtworkCache(directory: tmp.url.appendingPathComponent("artwork"), http: http)
        let remote = URL(string: "https://image.tmdb.org/t/p/w780/poster.jpg")!
        async let a = cache.localURL(for: remote)
        async let b = cache.localURL(for: remote)
        let (first, second) = try await (a, b)
        #expect(first == second)
        let hash = SHA256.hash(data: Data(remote.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        #expect(first.lastPathComponent == "\(hash).jpg")
        #expect(try Data(contentsOf: first) == Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jq1kAAAAASUVORK5CYII=")!)
        _ = try await cache.localURL(for: remote)
        #expect(http.requests.count == 1)
        #expect(await cache.diskUsage() == Int64(try Data(contentsOf: first).count))

        let local = URL(fileURLWithPath: "/tmp/poster.jpg")
        #expect(try await cache.localURL(for: local) == local)
        #expect(ArtworkCache.defaultDirectory().path.hasSuffix("Library/Caches/FreeFuse/artwork"))
    }
}

@Suite("MetadataManager")
struct MetadataManagerTests {
    func tmdbPipeline() throws -> (MetadataPipeline, StubHTTPClient) {
        let http = try TMDBTests().makeStub()
        return (MetadataPipeline(providers: [NFOProvider(), TMDBProvider(credential: .apiKey("k"), http: http),
                                             FilenameMetadataProvider()]), http)
    }

    @Test func scanWithTMDBWritesMetadata() async throws {
        let (pipeline, _) = try tmdbPipeline()
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Inception (2010).mkv")
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: pipeline)
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(summary.newMovieIDs.count == 1)
        let store = LibraryStore(database: db)
        let detail = try #require(try await store.movieDetail(id: summary.newMovieIDs[0]))
        #expect(detail.movie.title == "盗梦空间")
        #expect(detail.movie.tmdbID == 27205)
        #expect(detail.movie.metadataSource == "tmdb")
        #expect(detail.genres.sorted() == ["冒险", "动作", "科幻"].sorted())
        #expect(detail.cast.first?.person.name == "Leonardo DiCaprio")
        #expect(detail.crew.contains { $0.role == .director && $0.person.name == "Christopher Nolan" })
        // FTS: localized title, original title and actor names are searchable.
        #expect(try await store.search("盗梦").map(\.title) == ["盗梦空间"])
        #expect(try await store.search("incep").map(\.title) == ["盗梦空间"])
        #expect(try await store.search("dicaprio").map(\.title) == ["盗梦空间"])
        #expect(try await store.search("nolan").count == 1)
        #expect(try await store.genresUsed() == ["冒险", "动作", "科幻"].sorted())
    }

    @Test func automaticCollectionAndDuplicateMerge() async throws {
        let (pipeline, _) = try tmdbPipeline()
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        // Two differently named files of the same movie, one tagged with its TMDB id.
        try tmp.file("The Matrix (1999) {tmdb-603}.mkv")
        try tmp.file("黑客帝国.1999.4K.mkv")
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: pipeline)
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        try await scanner.scanAndWait(sourceID: source.id!)
        let store = LibraryStore(database: db)
        #expect(try await store.counts().movies == 2)

        let ids = try await db.reader.read { try Int64.fetchAll($0, sql: "SELECT id FROM movie ORDER BY id") }
        try await manager.refreshMovie(id: ids[0])
        // Re-match the Chinese-named one to the same TMDB movie → merged.
        let candidate = MetadataCandidate(provider: "tmdb", kind: .movie, providerID: "603", title: "黑客帝国", tmdbID: 603)
        try await manager.apply(candidate, to: .movie(ids[1]))
        let movies = try await store.movies()
        #expect(movies.count == 1)
        #expect(movies[0].versionCount == 2)
        #expect(movies[0].movie.title == "黑客帝国")
        let collections = try await store.collections()
        #expect(collections.map(\.name) == ["黑客帝国（系列）"])
        #expect(try await store.collectionItems(collectionID: collections[0].id!).map(\.title) == ["黑客帝国"])
    }

    @Test func rematchLocksItem() async throws {
        let (pipeline, _) = try tmdbPipeline()
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Some Wrong Name (2010).mkv")
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: pipeline)
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        try await scanner.scanAndWait(sourceID: source.id!)
        let id = try #require(try await LibraryStore(database: db).movies().first?.id)

        let candidates = await manager.searchCandidates("Inception", kind: .movie)
        #expect(candidates.map(\.tmdbID) == [27205, 64956])
        try await manager.apply(candidates[0], to: .movie(id))
        let movie = try #require(try await db.reader.read { try Movie.fetchOne($0, key: id) })
        #expect(movie.title == "盗梦空间")
        #expect(movie.tmdbID == 27205)
        #expect(movie.isLocked)
        #expect(movie.overview != nil)
    }

    @Test func seriesMetadataUpdatesEpisodes() async throws {
        let (pipeline, _) = try tmdbPipeline()
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        for i in 1...3 { try tmp.file("Breaking Bad/Season 01/Breaking.Bad.S01E0\(i).mkv") }
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: pipeline)
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        try await scanner.scanAndWait(sourceID: source.id!)
        let store = LibraryStore(database: db)
        let series = try #require(try await store.allSeries().first)
        #expect(series.series.title == "绝命毒师")
        #expect(series.series.originalTitle == "Breaking Bad")
        let episodes = try await store.episodes(seriesID: series.id, season: 1)
        #expect(episodes.map { $0.episode.title ?? "" } == ["试播集", "猫在袋子里…", "…袋子里的猫"])
        #expect(try await store.search("breaking").map(\.title) == ["绝命毒师"])
        #expect(try await store.search("cranston").count == 1)
        let detail = try #require(try await store.seriesDetail(id: series.id))
        #expect(detail.genres.count == 2)
        #expect(detail.seasons.first?.season.posterURL != nil)
    }

    @Test func automaticCollectionSortsChronologicallyRegardlessOfScanOrder() async throws {
        let db = try LibraryDatabase.inMemory()
        let collectionInfo = CollectionInfo(tmdbID: 9999, name: "Trilogy")
        let p2 = StubMovieProvider(id: "stub", moviesByTitle: [
            "Part Three": MovieMetadata(title: "Part Three", year: 2021, releaseDate: "2021-12-22", tmdbID: 303, collection: collectionInfo, sources: ["tmdb"]),
            "Part Two": MovieMetadata(title: "Part Two", year: 2003, releaseDate: "2003-05-15", tmdbID: 302, collection: collectionInfo, sources: ["tmdb"]),
            "Part One": MovieMetadata(title: "Part One", year: 1999, releaseDate: "1999-03-31", tmdbID: 301, collection: collectionInfo, sources: ["tmdb"]),
        ])
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Part Three (2021).mkv")
        try tmp.file("Part Two (2003).mkv")
        try tmp.file("Part One (1999).mkv")

        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [p2, FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        _ = try await scanner.scanAndWait(sourceID: source.id!)

        let store = LibraryStore(database: db)
        let movies = try await store.movies()
        let m3 = try #require(movies.first { $0.movie.title == "Part Three" })
        let m2 = try #require(movies.first { $0.movie.title == "Part Two" })
        let m1 = try #require(movies.first { $0.movie.title == "Part One" })
        // Refresh in reverse chronological order.
        try await manager.refreshMovie(id: m3.id)
        try await manager.refreshMovie(id: m2.id)
        try await manager.refreshMovie(id: m1.id)

        let collections = try await store.collections()
        let col = try #require(collections.first)
        #expect(col.effectiveSortOrder == .releaseDate)
        let items = try await store.collectionItems(collectionID: col.id!)
        #expect(items.map(\.title) == ["Part One", "Part Two", "Part Three"])
        let positions = try await db.reader.read { db in
            try CollectionItem.filter(Column("collectionID") == col.id!).order(Column("position")).fetchAll(db).map(\.movieID)
        }
        #expect(positions == [m1.id, m2.id, m3.id])
    }

    @Test func foldedDiscDirectoryLoadsMovieNamedNFOAndArtwork() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("MovieA (2021)/BDMV/index.bdmv")
        try tmp.file("MovieA (2021)/MovieA (2021).nfo", contents: """
            <movie><title>电影甲</title><year>2021</year><plot>蓝光目录同名NFO</plot></movie>
            """)
        try tmp.file("MovieA (2021)/MovieA (2021)-poster.jpg")

        try tmp.file("Avatar (2009)/Disc 1/BDMV/index.bdmv")
        try tmp.file("Avatar (2009)/Disc 2/BDMV/index.bdmv")
        try tmp.file("Avatar (2009)/Avatar (2009).nfo", contents: """
            <movie><title>阿凡达</title><year>2009</year><plot>多碟外层目录NFO</plot></movie>
            """)
        try tmp.file("Avatar (2009)/poster.jpg")

        try tmp.file("MovieB (2022)/VIDEO_TS/VTS_01_1.VOB", contents: "vob1")
        try tmp.file("MovieB (2022)/MovieB (2022).nfo", contents: """
            <movie><title>电影乙</title><year>2022</year><plot>DVD目录同名NFO</plot></movie>
            """)

        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: .offline)
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        _ = try await scanner.scanAndWait(sourceID: source.id!)

        let store = LibraryStore(database: db)
        let movies = try await store.movies(sort: .title)
        #expect(movies.count == 3)

        let movieA = try #require(movies.first { $0.movie.title == "电影甲" })
        #expect(movieA.movie.overview == "蓝光目录同名NFO")
        #expect(movieA.movie.metadataSource == "nfo")
        #expect(movieA.movie.posterURL?.hasSuffix("MovieA%20(2021)-poster.jpg") == true)

        let avatar = try #require(movies.first { $0.movie.title == "阿凡达" })
        #expect(avatar.movie.overview == "多碟外层目录NFO")
        #expect(avatar.movie.metadataSource == "nfo")
        #expect(avatar.movie.posterURL?.hasSuffix("poster.jpg") == true)

        let movieB = try #require(movies.first { $0.movie.title == "电影乙" })
        #expect(movieB.movie.overview == "DVD目录同名NFO")
        #expect(movieB.movie.metadataSource == "nfo")
    }

    @Test func scannerRefreshesMetadataWhenNewEpisodesAddedToExistingSeries() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Shameless/Season 1/Shameless.S01E01.mkv")
        let provider = StubSeriesProvider(id: "stub-tv", series: SeriesMetadata(
            title: "Shameless",
            overview: "Show overview",
            seasons: [
                SeasonMetadata(seasonNumber: 1, episodes: [
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 1, title: "Pilot", overview: "Ep1 plot",
                                    airDate: "2011-01-09", stillURL: URL(string: "https://img.example/s1e1.jpg")),
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 5, title: "Three Boys", overview: "Ep5 plot",
                                    airDate: "2011-02-06", stillURL: URL(string: "https://img.example/s1e5.jpg")),
                ]),
            ],
            sources: ["stub-tv"]
        ))
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [provider, FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)

        let first = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(first.newSeriesIDs.count == 1)
        #expect(first.updatedSeriesIDs.isEmpty)

        // Add episode 5 to the already-matched series and scan again.
        try tmp.file("Shameless/Season 1/Shameless.S01E05.mkv")
        let second = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(second.newSeriesIDs.isEmpty)
        #expect(second.updatedSeriesIDs == first.newSeriesIDs)

        let store = LibraryStore(database: db)
        let eps = try await store.episodes(seriesID: first.newSeriesIDs[0], season: 1)
        #expect(eps.count == 2)
        let ep5 = try #require(eps.first { $0.episode.episodeNumber == 5 })
        #expect(ep5.episode.title == "Three Boys")
        #expect(ep5.episode.overview == "Ep5 plot")
        #expect(ep5.episode.stillURL == "https://img.example/s1e5.jpg")
    }

    @Test func refreshSeriesIfEpisodesIncompleteClearsDeadLocalStillAndFillsMetadata() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Shameless/Season 1/Shameless.S01E01.mkv")
        try tmp.file("Shameless/Season 1/Shameless.S01E05.mkv")
        try tmp.file("Shameless/Season 1/Shameless.S01E06.mkv")
        let provider = StubSeriesProvider(id: "stub-tv", series: SeriesMetadata(
            title: "Shameless",
            overview: "Show overview",
            seasons: [
                SeasonMetadata(seasonNumber: 1, episodes: [
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 1, title: "Pilot", overview: "Ep1 plot",
                                    airDate: "2011-01-09", stillURL: URL(string: "https://img.example/s1e1.jpg")),
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 5, title: "Three Boys", overview: "Ep5 plot",
                                    airDate: "2011-02-06", stillURL: URL(string: "https://img.example/s1e5.jpg")),
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 6, title: "Killer Carl", overview: "Ep6 plot",
                                    airDate: "2011-02-13", stillURL: nil),
                ]),
            ],
            sources: ["stub-tv"]
        ))
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [provider, FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let scan = try await scanner.scanAndWait(sourceID: source.id!)
        let seriesID = try #require(scan.newSeriesIDs.first)

        // Simulate an already-matched series whose E5/E6 carry dead generated still paths and no metadata.
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE series SET metadataUpdatedAt = ? WHERE id = ?", arguments: [Date(), seriesID])
            try db.execute(sql: """
                UPDATE episode SET overview = 'Ep1 plot', airDate = '2011-01-09',
                    stillURL = 'https://img.example/s1e1.jpg'
                WHERE seriesID = ? AND episodeNumber = 1
                """, arguments: [seriesID])
            try db.execute(sql: """
                UPDATE episode SET stillURL = 'file:///nonexistent/PersistentCache/generated/dead.png'
                WHERE seriesID = ? AND episodeNumber IN (5, 6)
                """, arguments: [seriesID])
        }

        let refreshed = try await manager.refreshSeriesIfEpisodesIncomplete(id: seriesID)
        #expect(refreshed == true)

        let store = LibraryStore(database: db)
        let eps = try await store.episodes(seriesID: seriesID, season: 1)
        let ep5 = try #require(eps.first { $0.episode.episodeNumber == 5 })
        let ep6 = try #require(eps.first { $0.episode.episodeNumber == 6 })
        #expect(ep5.episode.stillURL == "https://img.example/s1e5.jpg")
        #expect(ep5.episode.overview == "Ep5 plot")
        // E6 had no online still, so its dead generated path must be cleared to nil for frame fallback.
        #expect(ep6.episode.stillURL == nil)
        #expect(ep6.episode.overview == "Ep6 plot")

        // An existing on-disk generated still (e.g. a show whose provider has no episode stills)
        // must NOT trigger endless metadata refreshes on subsequent visits.
        let liveGenerated = tmp.url.appendingPathComponent("generated/ep6.png")
        try FileManager.default.createDirectory(at: liveGenerated.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: liveGenerated)
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE episode SET stillURL = ? WHERE id = ?", arguments: [liveGenerated.absoluteString, ep6.id])
        }
        let refreshedAgain = try await manager.refreshSeriesIfEpisodesIncomplete(id: seriesID)
        #expect(refreshedAgain == false)

        // Even if a provider omits a season/episode entirely, dead local file:// still paths
        // on omitted episodes must still be swept to nil during refresh.
        try await db.writer.write { db in
            try db.execute(sql: """
                INSERT INTO episode (seriesID, seasonID, seasonNumber, episodeNumber, title, stillURL, addedAt, updatedAt)
                SELECT seriesID, seasonID, seasonNumber, 99, 'Omitted Special',
                       'file:///nonexistent/PersistentCache/generated/omitted.png', ?, ?
                FROM episode WHERE id = ?
                """, arguments: [Date(), Date(), ep6.id])
        }
        let refreshedOmitted = try await manager.refreshSeriesIfEpisodesIncomplete(id: seriesID)
        #expect(refreshedOmitted == true)
        let omittedStill = try await db.reader.read { db in
            try String.fetchOne(db, sql: "SELECT stillURL FROM episode WHERE seriesID = ? AND episodeNumber = 99", arguments: [seriesID])
        }
        #expect(omittedStill == nil)
    }

    @Test func offlineProviderErrorPreservesMetadataSourceAndAllowsRecoveryBackfill() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Shameless/Season 1/Shameless.S01E01.mkv")
        let onlineProvider = StubSeriesProvider(id: "tmdb", series: SeriesMetadata(
            title: "Shameless",
            overview: "Show overview",
            seasons: [
                SeasonMetadata(seasonNumber: 1, episodes: [
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 1, title: "Pilot", overview: "Ep1 plot",
                                    airDate: "2011-01-09", stillURL: URL(string: "https://img.example/s1e1.jpg")),
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 5, title: "Three Boys", overview: "Ep5 plot",
                                    airDate: "2011-02-06", stillURL: URL(string: "https://img.example/s1e5.jpg")),
                ]),
            ],
            sources: ["tmdb"]
        ))
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [onlineProvider, FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let first = try await scanner.scanAndWait(sourceID: source.id!)
        let seriesID = try #require(first.newSeriesIDs.first)

        // Backdate series.metadataUpdatedAt so newly added E5 is strictly newer, then simulate offline.
        let t0 = Date(timeIntervalSinceNow: -3600)
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE series SET metadataUpdatedAt = ? WHERE id = ?", arguments: [t0, seriesID])
        }
        try tmp.file("Shameless/Season 1/Shameless.S01E05.mkv")
        let offlineScanner = LibraryScanner(database: db, prober: CountingProber())
        _ = try await offlineScanner.scanAndWait(sourceID: source.id!)

        await manager.setPipeline(MetadataPipeline(providers: [FailingSeriesProvider(), FilenameMetadataProvider()]))
        let offlineOutcome = try await manager.refreshSeriesIfEpisodesIncompleteWithOutcome(id: seriesID)
        #expect(offlineOutcome.refreshed == true)
        #expect(offlineOutcome.updated == false)
        #expect(!offlineOutcome.errors.isEmpty)

        // Metadata source & metadataUpdatedAt must NOT be degraded/bumped during offline failure.
        let afterOffline = try #require(try await db.reader.read { try Series.fetchOne($0, key: seriesID) })
        #expect(afterOffline.metadataSource == "tmdb")
        #expect(abs((afterOffline.metadataUpdatedAt?.timeIntervalSince(t0) ?? 999)) < 1)

        // Once network recovers, backfill automatically runs and populates E5 stillURL & overview.
        await manager.setPipeline(MetadataPipeline(providers: [onlineProvider, FilenameMetadataProvider()]))
        let recoveredOutcome = try await manager.refreshSeriesIfEpisodesIncompleteWithOutcome(id: seriesID)
        #expect(recoveredOutcome.refreshed == true)
        #expect(recoveredOutcome.updated == true)
        #expect(recoveredOutcome.errors.isEmpty)
        let ep5 = try #require(try await LibraryStore(database: db).episodes(seriesID: seriesID, season: 1).first { $0.episode.episodeNumber == 5 })
        #expect(ep5.episode.stillURL == "https://img.example/s1e5.jpg")
        #expect(ep5.episode.overview == "Ep5 plot")
    }

    @Test func offlineProviderErrorWithLocalNFOPreservesOnlineSourceAndAllowsRecoveryBackfill() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Shameless/Season 1/Shameless.S01E01.mkv")
        let nfoXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tvshow>
          <title>Shameless Local NFO</title>
          <plot>Local show plot</plot>
          <uniqueid type="tmdb">34307</uniqueid>
        </tvshow>
        """
        try Data(nfoXML.utf8).write(to: tmp.url.appendingPathComponent("Shameless/tvshow.nfo"))

        let onlineProvider = StubSeriesProvider(id: "tmdb", series: SeriesMetadata(
            title: "Shameless",
            overview: "Online show plot",
            tmdbID: 34307,
            seasons: [
                SeasonMetadata(seasonNumber: 1, episodes: [
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 1, title: "Pilot", overview: "Ep1 plot",
                                    airDate: "2011-01-09", stillURL: URL(string: "https://img.example/s1e1.jpg")),
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 5, title: "Three Boys", overview: "Ep5 plot",
                                    airDate: "2011-02-06", stillURL: URL(string: "https://img.example/s1e5.jpg")),
                ]),
            ],
            sources: ["tmdb"]
        ))
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [NFOProvider(), onlineProvider, FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let first = try await scanner.scanAndWait(sourceID: source.id!)
        let seriesID = try #require(first.newSeriesIDs.first)

        let initial = try #require(try await db.reader.read { try Series.fetchOne($0, key: seriesID) })
        #expect(initial.metadataSource == "nfo,tmdb")

        let t0 = Date(timeIntervalSinceNow: -3600)
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE series SET metadataUpdatedAt = ? WHERE id = ?", arguments: [t0, seriesID])
        }
        try tmp.file("Shameless/Season 1/Shameless.S01E05.mkv")
        let offlineScanner = LibraryScanner(database: db, prober: CountingProber())
        _ = try await offlineScanner.scanAndWait(sourceID: source.id!)

        // Offline with local tvshow.nfo present: must NOT downgrade "nfo,tmdb" to "nfo" or bump metadataUpdatedAt.
        await manager.setPipeline(MetadataPipeline(providers: [NFOProvider(), FailingSeriesProvider(), FilenameMetadataProvider()]))
        let offlineOutcome = try await manager.refreshSeriesIfEpisodesIncompleteWithOutcome(id: seriesID)
        #expect(offlineOutcome.refreshed == true)
        #expect(offlineOutcome.updated == false)
        #expect(!offlineOutcome.errors.isEmpty)

        let afterOffline = try #require(try await db.reader.read { try Series.fetchOne($0, key: seriesID) })
        #expect(afterOffline.metadataSource == "nfo,tmdb")
        #expect(abs((afterOffline.metadataUpdatedAt?.timeIntervalSince(t0) ?? 999)) < 1)

        // Network recovery still sees E5 as needing backfill and fills online stillURL & overview.
        await manager.setPipeline(MetadataPipeline(providers: [NFOProvider(), onlineProvider, FilenameMetadataProvider()]))
        let recoveredOutcome = try await manager.refreshSeriesIfEpisodesIncompleteWithOutcome(id: seriesID)
        #expect(recoveredOutcome.refreshed == true)
        #expect(recoveredOutcome.updated == true)
        #expect(recoveredOutcome.errors.isEmpty)
        let ep5 = try #require(try await LibraryStore(database: db).episodes(seriesID: seriesID, season: 1).first { $0.episode.episodeNumber == 5 })
        #expect(ep5.episode.stillURL == "https://img.example/s1e5.jpg")
        #expect(ep5.episode.overview == "Ep5 plot")
    }

    @Test func cancelledSeriesBackfillThrowsCancellationWithoutWritingMetadata() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Shameless/Season 1/Shameless.S01E01.mkv")
        let db = try LibraryDatabase.inMemory()
        let cancellingProvider = CancellingSeriesProvider()
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [cancellingProvider, FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber())
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let first = try await scanner.scanAndWait(sourceID: source.id!)
        let seriesID = try #require(first.newSeriesIDs.first)

        do {
            _ = try await manager.refreshSeriesIfEpisodesIncompleteWithOutcome(id: seriesID)
            Issue.record("Expected CancellationError when provider reports cancellation")
        } catch is CancellationError {
            // expected
        }
        let series = try #require(try await db.reader.read { try Series.fetchOne($0, key: seriesID) })
        #expect(series.metadataUpdatedAt == nil)
    }

    @Test func lockedSeriesPreservesSeriesFieldsWhileBackfillingNewEpisodesOnScan() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Shameless/Season 1/Shameless.S01E01.mkv")
        let provider = StubSeriesProvider(id: "tmdb", series: SeriesMetadata(
            title: "Provider Overwrite Title",
            overview: "Provider Overwrite Overview",
            genres: ["ProviderGenre"],
            posterURL: URL(string: "https://img.example/provider-poster.jpg"),
            seasons: [
                SeasonMetadata(seasonNumber: 1, episodes: [
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 1, title: "Pilot", overview: "Ep1 plot",
                                    stillURL: URL(string: "https://img.example/s1e1.jpg")),
                    EpisodeMetadata(seasonNumber: 1, episodeNumber: 2, title: "Frank the Plank", overview: "Ep2 plot",
                                    stillURL: URL(string: "https://img.example/s1e2.jpg")),
                ]),
            ],
            sources: ["tmdb"]
        ))
        let db = try LibraryDatabase.inMemory()
        let manager = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [provider, FilenameMetadataProvider()]))
        let scanner = LibraryScanner(database: db, prober: CountingProber(), metadata: manager)
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let first = try await scanner.scanAndWait(sourceID: source.id!)
        let seriesID = try #require(first.newSeriesIDs.first)

        // Lock the series with custom user/manual-match series-level fields.
        try await db.writer.write { db in
            try db.execute(sql: """
                UPDATE series SET title = 'My Custom Locked Show', overview = 'Locked overview',
                    posterURL = 'https://img.example/locked-poster.jpg', isLocked = 1
                WHERE id = ?
                """, arguments: [seriesID])
        }

        // Adding a new episode triggers scanner backfill for updatedSeriesIDs.
        try tmp.file("Shameless/Season 1/Shameless.S01E02.mkv")
        let second = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(second.updatedSeriesIDs == [seriesID])

        // Series-level locked fields must remain intact while E2 gets populated.
        let series = try #require(try await db.reader.read { try Series.fetchOne($0, key: seriesID) })
        #expect(series.title == "My Custom Locked Show")
        #expect(series.overview == "Locked overview")
        #expect(series.posterURL == "https://img.example/locked-poster.jpg")
        #expect(series.isLocked == true)

        let ep2 = try #require(try await LibraryStore(database: db).episodes(seriesID: seriesID, season: 1).first { $0.episode.episodeNumber == 2 })
        #expect(ep2.episode.title == "Frank the Plank")
        #expect(ep2.episode.overview == "Ep2 plot")
        #expect(ep2.episode.stillURL == "https://img.example/s1e2.jpg")
    }
}

private struct CancellingSeriesProvider: MetadataProvider {
    let id = "cancelling-tmdb"
    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? { throw URLError(.cancelled) }
    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? { throw URLError(.cancelled) }
}

private struct FailingSeriesProvider: MetadataProvider {
    let id = "offline-tmdb"
    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? { throw URLError(.notConnectedToInternet) }
    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? { throw URLError(.notConnectedToInternet) }
}

private struct StubSeriesProvider: MetadataProvider {
    let id: String
    let series: SeriesMetadata
    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? { nil }
    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? { series }
}

private struct StubMovieProvider: MetadataProvider {
    let id: String
    let moviesByTitle: [String: MovieMetadata]
    func movieMetadata(for query: MetadataQuery) async throws -> MovieMetadata? { moviesByTitle[query.title] }
    func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? { nil }
}

extension LibraryStore {
    func genresUsed() async throws -> [String] { try await movieGenres() }
}
