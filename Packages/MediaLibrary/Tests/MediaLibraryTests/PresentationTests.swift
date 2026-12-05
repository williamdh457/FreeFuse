import CoreGraphics
import CoreText
import Foundation
import GRDB
import ImageIO
import Testing
@testable import MediaLibrary

@Suite("Presentation (logo / backdrop / ratings / person)")
struct PresentationTests {
    @Test func tvmazeBackgroundPrefersMainThenWidest() throws {
        let json = """
        [{"type":"poster","main":true,"resolutions":{"original":{"url":"https://x/poster.jpg","width":680,"height":1000}}},
         {"type":"background","main":false,"resolutions":{"original":{"url":"https://x/wide.jpg","width":3840,"height":2160}}},
         {"type":"background","main":true,"resolutions":{"original":{"url":"https://x/main.jpg","width":1920,"height":1080}}}]
        """
        let images = try JSONDecoder().decode([TVmaze.ShowImage].self, from: Data(json.utf8))
        #expect(PresentationProvider.pickTVmazeBackground(images)?.absoluteString == "https://x/main.jpg")
        #expect(PresentationProvider.pickTVmazeBackground(Array(images.prefix(2)))?.absoluteString == "https://x/wide.jpg")
        #expect(PresentationProvider.pickTVmazeBackground([images[0]]) == nil)   // never a portrait poster
    }

    @Test func extrasFromTVmazeOnly() async throws {
        let http = StubHTTPClient()
        http.route("/shows/82/images", data: Data("""
        [{"type":"background","main":true,"resolutions":{"original":{"url":"https://x/got.jpg","width":1920,"height":1080}}}]
        """.utf8))
        let p = PresentationProvider(tmdb: nil, http: http)
        let e = await p.extras(tvmazeID: 82)
        #expect(e.backdropURL?.absoluteString == "https://x/got.jpg")
        #expect(e.logoURL == nil && e.trailerURL == nil)
    }

    @Test func tmdbLogoTrailerSelection() {
        let logos = [TMDB.Image(file_path: "/b.svg", iso_639_1: "zh", vote_average: 9),
                     TMDB.Image(file_path: "/en.png", iso_639_1: "en", vote_average: 5),
                     TMDB.Image(file_path: "/zh.png", iso_639_1: "zh", vote_average: 3)]
        #expect(PresentationProvider.pickLogo(logos)?.file_path == "/zh.png")
        let videos = [TMDB.Video(key: "teaser", site: "YouTube", type: "Teaser", official: true),
                      TMDB.Video(key: "fan", site: "YouTube", type: "Trailer", official: false),
                      TMDB.Video(key: "off", site: "YouTube", type: "Trailer", official: true),
                      TMDB.Video(key: "vimeo", site: "Vimeo", type: "Trailer", official: true)]
        #expect(PresentationProvider.pickTrailer(videos)?.absoluteString == "https://www.youtube.com/watch?v=off")
    }

    @Test func doubanMatchRequiresYear() {
        let hits = [DoubanProvider.Suggest(id: "1474087", title: "无耻之徒 第一季", sub_title: "Shameless", year: "2004", type: "movie", episode: "7"),
                    DoubanProvider.Suggest(id: "5", title: "无耻之徒", sub_title: "Shameless", year: "2011", type: "movie", episode: "")]
        // US Shameless (2011) must not take the UK show's score.
        #expect(DoubanProvider.match(hits, year: 2011, isSeries: true) == nil)
        #expect(DoubanProvider.match(hits, year: 2004, isSeries: true)?.id == "1474087")
        #expect(DoubanProvider.match(hits, year: 2011, isSeries: false)?.id == "5")
        #expect(DoubanProvider.seasonName(4) == "第四季")
        #expect(DoubanProvider.seasonName(11) == "第十一季")
        #expect(DoubanProvider.seasonName(20) == "第二十季")
        #expect(DoubanProvider.baseTitle("权力的游戏 第一季") == "权力的游戏")
    }

    @Test func doubanSeasonRating() async throws {
        let http = StubHTTPClient()
        // Stub routes by path only; both suggest calls hit the same path, so serve a list containing both seasons.
        http.route("/j/subject_suggest", data: Data("""
        [{"id":"3016187","title":"权力的游戏 第一季","year":"2011","type":"movie","episode":"10"},
         {"id":"25826612","title":"权力的游戏 第四季","year":"2014","type":"movie","episode":"10"}]
        """.utf8))
        http.route("/j/subject_abstract", data: Data(#"{"r":0,"subject":{"rate":"9.6","title":"x"}}"#.utf8))
        let r = try await DoubanProvider(http: http, gate: DoubanGate()).rating(titles: ["Game of Thrones"], year: 2011, isSeries: true, season: 4, subject: "s")
        #expect(r?.display == "9.6")
        #expect(r?.url == "https://movie.douban.com/subject/25826612/")
    }

    @Test func omdbMapping() throws {
        let json = """
        {"Response":"True","imdbRating":"9.2","imdbVotes":"2,301,000",
         "Ratings":[{"Source":"Internet Movie Database","Value":"9.2/10"},{"Source":"Rotten Tomatoes","Value":"89%"},{"Source":"Metacritic","Value":"74/100"}]}
        """
        let r = try JSONDecoder().decode(OMDbProvider.OMDbResponse.self, from: Data(json.utf8))
        let out = OMDbProvider.map(r, imdbID: "tt0944947", subject: "imdb:tt0944947")
        #expect(out.map(\.source) == ["imdb", "rottentomatoes", "metacritic"])
        #expect(out[0].votes == 2_301_000)
        #expect(out.map(\.display) == ["9.2", "89%", "74"])
    }

    @Test func migrationWatchlistRatingsAndPerson() async throws {
        let (db, store, _) = try await scanSamples()
        let movie = try #require(try await store.movies().first)
        try await store.setWatchlisted(.movie(movie.id), true)
        #expect(try await store.movieDetail(id: movie.id)?.isWatchlisted == true)
        #expect(try await store.watchlist().count == 1)
        try await store.setWatchlisted(.movie(movie.id), false)
        #expect(try await store.watchlist().isEmpty)

        try await store.updatePresentation(.movie(movie.id), logoURL: "https://x/logo.png", trailerURL: nil, backdropURL: "https://x/bd.jpg")
        let m = try #require(try await store.movieDetail(id: movie.id)?.movie)
        #expect(m.logoURL == "https://x/logo.png")

        let rating = ExternalRating(subject: "imdb:tt1", source: "douban", value: 9.1, display: "9.1")
        try await store.saveExternalRatings([rating], subject: "imdb:tt1", sources: ["douban"])
        #expect(try await store.externalRatings(subject: "imdb:tt1").first?.display == "9.1")
        try await store.saveExternalRatings([], subject: "imdb:tt1", sources: ["imdb"])   // other sources untouched
        #expect(try await store.externalRatings(subject: "imdb:tt1").count == 1)

        let personID = try await db.writer.write { db -> Int64 in
            try Person(name: "Emilia Clarke", tvmazeID: 1).insert(db)
            let pid = db.lastInsertedRowID
            try Credit(personID: pid, movieID: movie.id, role: .cast, character: "Daenerys").insert(db)
            return pid
        }
        try await store.updatePersonDetail(id: personID, biography: "演员", birthday: "1986-10-23", deathday: nil, birthplace: "London",
                                           profileURL: nil, works: [PersonWork(title: "Game of Thrones", year: 2011, character: "Daenerys", posterURL: nil, isSeries: true)])
        let pd = try #require(try await store.personDetail(id: personID))
        #expect(pd.person.biography == "演员")
        #expect(pd.libraryWorks.count == 1)
        #expect(pd.onlineWorks.first?.title == "Game of Thrones")
    }

    @Test func rankTVmazeBackgroundsMatchesBCSRanking() throws {
        let json = """
        [{"type":"background","main":false,"resolutions":{"original":{"url":"https://x/banner20.jpg","width":1914,"height":957}}},
         {"type":"background","main":false,"resolutions":{"original":{"url":"https://x/small820.jpg","width":820,"height":420}}},
         {"type":"background","main":false,"resolutions":{"original":{"url":"https://x/small590.jpg","width":590,"height":319}}},
         {"type":"background","main":false,"resolutions":{"original":{"url":"https://x/hd.jpg","width":1920,"height":1080}}},
         {"type":"background","main":false,"resolutions":{"original":{"url":"https://x/4k1.jpg","width":3840,"height":2160}}},
         {"type":"background","main":false,"resolutions":{"original":{"url":"https://x/4k2.jpg","width":3840,"height":2160}}}]
        """
        let images = try JSONDecoder().decode([TVmaze.ShowImage].self, from: Data(json.utf8))
        let ranked = PresentationProvider.rankTVmazeBackgrounds(images).map(\.absoluteString)
        #expect(ranked.count == 6)
        #expect(Array(ranked.prefix(2)) == ["https://x/4k1.jpg", "https://x/4k2.jpg"])
        #expect(ranked[2] == "https://x/hd.jpg")
        #expect(ranked[3] == "https://x/small590.jpg")
        #expect(Set(ranked.suffix(2)) == ["https://x/banner20.jpg", "https://x/small820.jpg"])
    }

    @Test func tvmazeBackgroundSkipsTextedAndTMDBUsesOriginal() async throws {
        let tmdb = TMDBProvider(credential: .apiKey("k"))
        #expect(tmdb.backdropSize == "original")

        let http = StubHTTPClient()
        http.route("/shows/618/images", data: Data("""
        [{"type":"background","main":false,"resolutions":{"original":{"url":"https://static.tvmaze.com/4k_text.jpg","width":3840,"height":2160}}},
         {"type":"background","main":false,"resolutions":{"original":{"url":"https://static.tvmaze.com/4k_clean.jpg","width":3840,"height":2160}}}]
        """.utf8))
        http.route("/4k_text.jpg", data: Data("WITH_TEXT".utf8))
        http.route("/4k_clean.jpg", data: Data("CLEAN".utf8))

        var p = PresentationProvider(tmdb: nil, http: http)
        p.textDetector = { data in String(data: data, encoding: .utf8) == "WITH_TEXT" }
        let e = await p.extras(tvmazeID: 618)
        #expect(e.backdropURL?.absoluteString == "https://static.tvmaze.com/4k_clean.jpg")
    }

    @Test func backdropTextDetectorDetectsTitleText() throws {
        let withText = try makeTestPNG(width: 1280, height: 720, text: "BETTER CALL SAUL")
        let blank = try makeTestPNG(width: 1280, height: 720, text: nil)
        #expect(BackdropTextDetector.hasText(withText) == true)
        #expect(BackdropTextDetector.hasText(blank) == false)
    }

    @Test func updatePresentationUpgradesTVmazeOnly() async throws {
        let (_, store, _) = try await scanSamples()
        let movie = try #require(try await store.movies().first)
        let first = try await store.updatePresentation(
            .movie(movie.id), logoURL: nil, trailerURL: nil,
            backdropURL: "https://static.tvmaze.com/old.jpg"
        )
        #expect(first == true)

        let ignoredWithoutFlag = try await store.updatePresentation(
            .movie(movie.id), logoURL: nil, trailerURL: nil,
            backdropURL: "https://static.tvmaze.com/clean.jpg", replaceTVmazeBackdrop: false
        )
        #expect(ignoredWithoutFlag == false)

        let upgraded = try await store.updatePresentation(
            .movie(movie.id), logoURL: nil, trailerURL: nil,
            backdropURL: "https://static.tvmaze.com/clean.jpg", replaceTVmazeBackdrop: true
        )
        #expect(upgraded == true)
        let m = try #require(try await store.movieDetail(id: movie.id)?.movie)
        #expect(m.backdropURL == "https://static.tvmaze.com/clean.jpg")
    }

    private func makeTestPNG(width: Int, height: Int, text: String?) throws -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let text {
            let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 84, nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(rawValue: kCTFontAttributeName as String): font,
                NSAttributedString.Key(rawValue: kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            ctx.textPosition = CGPoint(x: 120, y: 200)
            CTLineDraw(line, ctx)
        }
        let image = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }
}
