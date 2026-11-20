import Testing
@testable import MediaLibrary

/// Expected parse output. `nil` fields are not checked unless listed in `strictNil`.
struct ParserCase: CustomTestStringConvertible, Sendable {
    let path: String
    var kind: MediaKind
    var title: String
    var year: Int?
    var season: Int?
    var episode: Int?
    var episodeEnd: Int?
    var version: String?
    var edition: String?
    var tmdb: Int?
    var imdb: String?
    var extraKind: ExtraKind?
    var owner: String?
    var ownerYear: Int?
    var alternate: String?
    var episodeTitle: String?

    var testDescription: String { path }
}

private func movie(_ path: String, _ title: String, _ year: Int? = nil, version: String? = nil,
                   edition: String? = nil, tmdb: Int? = nil, imdb: String? = nil,
                   alternate: String? = nil) -> ParserCase {
    ParserCase(path: path, kind: .movie, title: title, year: year, version: version, edition: edition,
               tmdb: tmdb, imdb: imdb, alternate: alternate)
}

private func episode(_ path: String, _ title: String, s: Int, e: Int, end: Int? = nil, year: Int? = nil,
                     version: String? = nil, tmdb: Int? = nil, episodeTitle: String? = nil) -> ParserCase {
    ParserCase(path: path, kind: .episode, title: title, year: year, season: s, episode: e, episodeEnd: end,
               version: version, tmdb: tmdb, episodeTitle: episodeTitle)
}

private func extra(_ path: String, _ title: String, kind: ExtraKind, owner: String?, ownerYear: Int? = nil) -> ParserCase {
    ParserCase(path: path, kind: .extra, title: title, extraKind: kind, owner: owner, ownerYear: ownerYear)
}

let parserCases: [ParserCase] = [
    // Movies — "Title (Year)"
    movie("Movies/Inception (2010).mkv", "Inception", 2010),
    movie("Movies/Interstellar (2014).mp4", "Interstellar", 2014),
    movie("Movies/2001 A Space Odyssey (1968).mkv", "2001 A Space Odyssey", 1968),
    movie("Movies/Dr. Strangelove (1964).avi", "Dr. Strangelove", 1964),
    movie("Movies/Amélie [2001].mkv", "Amélie", 2001),
    // Scene style
    movie("Movies/The.Matrix.1999.1080p.BluRay.x264.mkv", "The Matrix", 1999, version: "1080p"),
    movie("Movies/Dune.Part.Two.2024.2160p.HDR10.mkv", "Dune Part Two", 2024, version: "2160p"),
    movie("1917.2019.1080p.WEB-DL.DDP5.1.H.264-GRP.mkv", "1917", 2019, version: "1080p"),
    movie("2001.A.Space.Odyssey.1968.REMASTERED.2160p.UHD.BluRay.mkv", "2001 A Space Odyssey", 1968,
          version: "Remastered", edition: "Remastered"),
    movie("Blade.Runner.1982.Directors.Cut.1080p.BluRay.mkv", "Blade Runner", 1982,
          version: "Director's Cut", edition: "Director's Cut"),
    movie("Aliens.1986.Extended.Edition.720p.mkv", "Aliens", 1986, version: "Extended", edition: "Extended"),
    movie("Movie.Name.Theatrical.Cut.2010.mkv", "Movie Name", 2010, edition: "Theatrical"),
    movie("Some_Movie_2015_720p.mp4", "Some Movie", 2015, version: "720p"),
    // Versions " - Label"
    movie("Movies/The Matrix (1999)/The Matrix (1999) - 2160p.mkv", "The Matrix", 1999, version: "2160p"),
    movie("Movies/The Matrix (1999)/The Matrix (1999) - 1080p.mp4", "The Matrix", 1999, version: "1080p"),
    movie("Blade Runner (1982) - Director's Cut.mkv", "Blade Runner", 1982,
          version: "Director's Cut", edition: "Director's Cut"),
    movie("Blade Runner (1982) {edition-Final Cut}.mkv", "Blade Runner", 1982, version: "Final Cut", edition: "Final Cut"),
    // IDs
    movie("Movies/The Matrix (1999) {tmdb-603}/The Matrix (1999).mkv", "The Matrix", 1999, tmdb: 603),
    movie("The Matrix (1999) [imdbid-tt0133093].mkv", "The Matrix", 1999, imdb: "tt0133093"),
    movie("Heat (1995) [tmdbid-949] - 4K.mkv", "Heat", 1995, version: "4K", tmdb: 949),
    movie("Arrival {tmdb-329865} (2016).mkv", "Arrival", 2016, tmdb: 329865),
    // Folder fallbacks
    movie("Movies/Alien (1979)/movie.mkv", "Alien", 1979),
    movie("Movies/Gattaca (1997)/Gattaca.mkv", "Gattaca", 1997),
    // Chinese movies
    movie("电影/让子弹飞.2010.1080p.BluRay.x264.mkv", "让子弹飞", 2010, version: "1080p"),
    movie("电影/流浪地球2 (2023).mkv", "流浪地球2", 2023),
    movie("[阳光电影www.ygdy8.com]霸王别姬.1993.BD1080p.中英双字.mkv", "霸王别姬", 1993),
    movie("霸王别姬.Farewell.My.Concubine.1993.1080p.mkv", "霸王别姬", 1993, alternate: "Farewell My Concubine"),
    movie("【高清】大话西游之大圣娶亲.1995.国粤双语.mkv", "大话西游之大圣娶亲", 1995),
    movie("电影/无间道 (2002) - 导演剪辑版.mkv", "无间道", 2002, version: "导演剪辑版", edition: "Director's Cut"),

    // Episodes
    episode("TV Shows/Breaking Bad/Season 01/Breaking.Bad.S01E02.1080p.BluRay.x264.mkv", "Breaking Bad", s: 1, e: 2,
            version: "1080p"),
    episode("Breaking.Bad.s1e2.mkv", "Breaking Bad", s: 1, e: 2),
    episode("Breaking Bad 1x02.mkv", "Breaking Bad", s: 1, e: 2),
    episode("Breaking Bad/Breaking Bad S01E01-E03.mkv", "Breaking Bad", s: 1, e: 1, end: 3),
    episode("Friends.S02E01E02.720p.mkv", "Friends", s: 2, e: 1, end: 2),
    episode("The Office (US) - 2x01-02.mkv", "The Office (US)", s: 2, e: 1, end: 2),
    episode("Lost/Season 2/Lost - S02E05 - Orientation.mkv", "Lost", s: 2, e: 5, episodeTitle: "Orientation"),
    episode("Doctor Who (2005)/Season 1/S01E01.mkv", "Doctor Who", s: 1, e: 1, year: 2005),
    episode("Shows/Mr. Robot/Season 3/03.mkv", "Mr. Robot", s: 3, e: 3),
    episode("Shows/Firefly/Specials/S00E01 - Serenity.mkv", "Firefly", s: 0, e: 1),
    episode("Shows/Westworld {tmdb-63247}/Season 1/Westworld.S01E01.mkv", "Westworld", s: 1, e: 1, tmdb: 63247),
    episode("Breaking.Bad.S01.1080p.BluRay/Breaking.Bad.S01E04.1080p.mkv", "Breaking Bad", s: 1, e: 4, version: "1080p"),
    episode("Some Show/S02/Some Show EP05.mkv", "Some Show", s: 2, e: 5),
    episode("Anime/Frieren/Season 1/[SubsPlease] Frieren - 07 [1080p].mkv", "Frieren", s: 1, e: 7, version: "1080p"),
    // Chinese episodes
    episode("TV Shows/黑镜/第1季/黑镜 第1季 第2集.mp4", "黑镜", s: 1, e: 2),
    episode("剧集/三体/第1季/第02集.mp4", "三体", s: 1, e: 2),
    episode("剧集/漫长的季节/第一季/漫长的季节 第十二集.mkv", "漫长的季节", s: 1, e: 12),
    episode("繁花 第1季 第3-4集.mkv", "繁花", s: 1, e: 3, end: 4),
    episode("剧集/狂飙/狂飙 EP02.mp4", "狂飙", s: 1, e: 2),
    episode("剧集/庆余年 第二季/庆余年2 第05集 4K.mkv", "庆余年", s: 2, e: 5, version: "2160p"),
    episode("隐秘的角落.S01E03.2020.1080p.WEB-DL.mkv", "隐秘的角落", s: 1, e: 3, version: "1080p"),

    // Extras
    extra("Movies/Inception (2010) Extras/Featurettes/Making Of.mp4", "Making Of", kind: .featurette,
          owner: "Inception", ownerYear: 2010),
    extra("Movies/Inception (2010)/Extras/Deleted Scene 1.mkv", "Deleted Scene 1", kind: .other,
          owner: "Inception", ownerYear: 2010),
    extra("Movies/Inception (2010)/Trailers/Trailer.mkv", "Trailer", kind: .trailer, owner: "Inception", ownerYear: 2010),
    extra("Movies/Alien (1979)/Behind The Scenes/Designing the Alien.mkv", "Designing the Alien",
          kind: .behindTheScenes, owner: "Alien", ownerYear: 1979),
    extra("Movies/Arrival (2016)/Arrival (2016)-trailer.mp4", "Trailer", kind: .trailer, owner: "Arrival", ownerYear: 2016),
    extra("TV Shows/Breaking Bad/Season 01/Featurettes/Inside.mkv", "Inside", kind: .featurette, owner: "Breaking Bad"),
    extra("电影/让子弹飞 (2010)/花絮/拍摄花絮.mp4", "拍摄花絮", kind: .featurette, owner: "让子弹飞", ownerYear: 2010),
]

@Suite("FilenameParser")
struct FilenameParserTests {
    @Test("Parses sample paths", arguments: parserCases)
    func parses(_ c: ParserCase) {
        let p = FilenameParser.parse(path: c.path)
        #expect(p.kind == c.kind, "kind")
        #expect(p.title == c.title, "title")
        if c.kind != .extra { #expect(p.year == c.year, "year") }
        if c.kind == .episode {
            #expect(p.season == c.season, "season")
            #expect(p.episode == c.episode, "episode")
            #expect(p.episodeEnd == c.episodeEnd, "episodeEnd")
        } else {
            #expect(p.season == nil && p.episode == nil)
        }
        if let v = c.version { #expect(p.versionLabel == v, "version") }
        if let e = c.edition { #expect(p.edition == e, "edition") }
        if let t = c.tmdb { #expect(p.tmdbID == t, "tmdb") }
        if let i = c.imdb { #expect(p.imdbID == i, "imdb") }
        if let k = c.extraKind { #expect(p.extraKind == k, "extraKind") }
        if let o = c.owner { #expect(p.ownerTitle == o, "owner") }
        if let y = c.ownerYear { #expect(p.ownerYear == y, "ownerYear") }
        if let a = c.alternate { #expect(p.alternateTitle == a, "alternate") }
        if let t = c.episodeTitle { #expect(p.episodeTitle == t, "episodeTitle") }
    }

    @Test func hasEnoughCases() {
        #expect(parserCases.count >= 40)
        #expect(parserCases.filter { TitleNormalizer.containsCJK($0.path) }.count >= 10)
    }

    @Test func episodesRange() {
        let p = FilenameParser.parse(path: "Show S01E01-E03.mkv")
        #expect(p.episodes == [1, 2, 3])
    }

    @Test func resolutionNotMistakenForEpisodeRange() {
        let p = FilenameParser.parse(path: "Show/Season 1/Show S01E01 - 720p.mkv")
        #expect(p.episode == 1)
        #expect(p.episodeEnd == nil)
        #expect(p.versionLabel == "720p")
    }

    @Test func frameSizeIsNotNxNN() {
        let p = FilenameParser.parse(path: "Some.Movie.2012.1920x1080.mkv")
        #expect(p.kind == .movie)
        #expect(p.title == "Some Movie")
        #expect(p.year == 2012)
    }

    @Test func chineseNumerals() {
        #expect(ChineseNumber.parse("十二") == 12)
        #expect(ChineseNumber.parse("二十三") == 23)
        #expect(ChineseNumber.parse("一百零一") == 101)
        #expect(ChineseNumber.parse("１２") == 12)
        #expect(ChineseNumber.parse("两") == 2)
        #expect(ChineseNumber.parse("abc") == nil)
    }

    @Test func matchKeyMergesVariants() {
        #expect(TitleNormalizer.matchKey(title: "The Matrix", year: 1999)
                == TitleNormalizer.matchKey(title: "the  matrix", year: 1999))
        #expect(TitleNormalizer.matchKey(title: "Amélie", year: nil) == TitleNormalizer.matchKey(title: "Amelie", year: nil))
        #expect(TitleNormalizer.matchKey(title: "Ocean's Eleven", year: nil) == "oceans eleven")
    }

    @Test func videoExtensions() {
        #expect(FilenameParser.isVideoFile("a.MKV"))
        #expect(!FilenameParser.isVideoFile("a.srt"))
        #expect(!FilenameParser.isVideoFile("movie.nfo"))
    }
}
