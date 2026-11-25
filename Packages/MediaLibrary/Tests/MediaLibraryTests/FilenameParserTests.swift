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
        #expect(FilenameParser.isVideoFile("Movie (2024).strm"))
        #expect(FilenameParser.isVideoFile("Episode.01.STRM"))
        #expect(!FilenameParser.isVideoFile("a.srt"))
        #expect(!FilenameParser.isVideoFile("movie.nfo"))
    }

    @Test func strmPathsParseLikeNormalMedia() {
        let m = FilenameParser.parse(path: "Movies/Inception (2010).strm")
        #expect(m.kind == .movie)
        #expect(m.title == "Inception")
        #expect(m.year == 2010)

        let e = FilenameParser.parse(path: "Shows/Frieren/Frieren - 07.strm")
        #expect(e.kind == .episode)
        #expect(e.title == "Frieren")
        #expect(e.season == 1)
        #expect(e.episode == 7)
    }

    @Test func animeMultiBracketsAndFlatEpisodes() {
        let p1 = FilenameParser.parse(path: "[SubGroup][Show Name][01][1080P][HEVC].mkv")
        #expect(p1.kind == .episode)
        #expect(p1.title == "Show Name")
        #expect(p1.season == 1)
        #expect(p1.episode == 1)
        #expect(p1.episodeTitle == nil)

        let p2 = FilenameParser.parse(path: "[SubsPlease] Sousou no Frieren - 28 (1080p) [ABCDEF12].mkv")
        #expect(p2.kind == .episode)
        #expect(p2.title == "Sousou no Frieren")
        #expect(p2.season == 1)
        #expect(p2.episode == 28)
        #expect(p2.resolution == "1080p")
        #expect(p2.episodeTitle == nil)

        let p3 = FilenameParser.parse(path: "【幻樱字幕组】【4月新番】作品名 [01][1080P][简日内嵌].mp4")
        #expect(p3.kind == .episode)
        #expect(p3.title == "作品名")
        #expect(p3.season == 1)
        #expect(p3.episode == 1)
        #expect(p3.episodeTitle == nil)

        let p4 = FilenameParser.parse(path: "[SubGroup][4月新番][Show Name][01][1080p].mkv")
        #expect(p4.kind == .episode)
        #expect(p4.title == "Show Name")
        #expect(p4.episode == 1)

        let p5 = FilenameParser.parse(path: "[SubGroup][UnknownTag] 作品名 [01].mkv")
        #expect(p5.kind == .episode)
        #expect(p5.title == "作品名")
        #expect(p5.episode == 1)

        let p6 = FilenameParser.parse(path: "[Show Name] [01] [1080p].mkv")
        #expect(p6.kind == .episode)
        #expect(p6.title == "Show Name")
        #expect(p6.episode == 1)

        let frierenExisting = FilenameParser.parse(path: "Anime/Frieren/Season 1/[SubsPlease] Frieren - 07 [1080p].mkv")
        #expect(frierenExisting.episode == 7)
        #expect(frierenExisting.episodeTitle == nil)

        let flatDash = FilenameParser.parse(path: "Show Name - 01.mkv")
        #expect(flatDash.kind == .episode)
        #expect(flatDash.title == "Show Name")
        #expect(flatDash.season == 1)
        #expect(flatDash.episode == 1)

        let flatBracket = FilenameParser.parse(path: "[Sub] Show [12].mkv")
        #expect(flatBracket.kind == .episode)
        #expect(flatBracket.title == "Show")
        #expect(flatBracket.episode == 12)

        let flatEP = FilenameParser.parse(path: "Show EP05.mkv")
        #expect(flatEP.kind == .episode)
        #expect(flatEP.title == "Show")
        #expect(flatEP.episode == 5)

        let bracketedShowDash = FilenameParser.parse(path: "[SubGroup] [Show Name] - 01 [1080p].mkv")
        #expect(bracketedShowDash.kind == .episode)
        #expect(bracketedShowDash.title == "Show Name")
        #expect(bracketedShowDash.season == 1)
        #expect(bracketedShowDash.episode == 1)

        let tripleBracketDash = FilenameParser.parse(path: "【幻樱字幕组】【4月新番】【作品名】 - 01 [1080p].mkv")
        #expect(tripleBracketDash.kind == .episode)
        #expect(tripleBracketDash.title == "作品名")
        #expect(tripleBracketDash.season == 1)
        #expect(tripleBracketDash.episode == 1)

        let compactBracketDash = FilenameParser.parse(path: "[SubGroup][Show Name] - 01 [1080p].mkv")
        #expect(compactBracketDash.kind == .episode)
        #expect(compactBracketDash.title == "Show Name")
        #expect(compactBracketDash.season == 1)
        #expect(compactBracketDash.episode == 1)

        let bracketSxxExx = FilenameParser.parse(path: "[SubGroup][Show Name] S01E01.mkv")
        #expect(bracketSxxExx.kind == .episode)
        #expect(bracketSxxExx.title == "Show Name")
        #expect(bracketSxxExx.season == 1)
        #expect(bracketSxxExx.episode == 1)

        let jointCn = FilenameParser.parse(path: "【喵萌奶茶屋】&【LoliHouse】间谍过家家 - 25 [1080p].mkv")
        #expect(jointCn.kind == .episode)
        #expect(jointCn.title == "间谍过家家")
        #expect(jointCn.season == 1)
        #expect(jointCn.episode == 25)

        let jointEn = FilenameParser.parse(path: "【DMG】&【SumiSora】Show Name - 01 [1080p].mkv")
        #expect(jointEn.kind == .episode)
        #expect(jointEn.title == "Show Name")
        #expect(jointEn.season == 1)
        #expect(jointEn.episode == 1)

        let jointPlus = FilenameParser.parse(path: "【组A】+【组B】作品名 - 02 [1080p].mkv")
        #expect(jointPlus.kind == .episode)
        #expect(jointPlus.title == "作品名")
        #expect(jointPlus.season == 1)
        #expect(jointPlus.episode == 2)

        let tvTwoLevel = FilenameParser.parse(path: "TV/Show Name/01.mkv")
        #expect(tvTwoLevel.kind == .episode)
        #expect(tvTwoLevel.title == "Show Name")
        #expect(tvTwoLevel.season == 1)
        #expect(tvTwoLevel.episode == 1)

        let animeTwoLevel = FilenameParser.parse(path: "Anime/Show Name/02 - Episode Title.mkv")
        #expect(animeTwoLevel.kind == .episode)
        #expect(animeTwoLevel.title == "Show Name")
        #expect(animeTwoLevel.season == 1)
        #expect(animeTwoLevel.episode == 2)
        #expect(animeTwoLevel.episodeTitle == "Episode Title")
    }

    @Test func animeAbsoluteEpisodeNumbers() {
        let op1 = FilenameParser.parse(path: "One Piece 1085.mkv")
        #expect(op1.kind == .episode)
        #expect(op1.title == "One Piece")
        #expect(op1.season == 1)
        #expect(op1.episode == 1085)

        let op2 = FilenameParser.parse(path: "[SubsPlease] One Piece - 1085 (1080p).mkv")
        #expect(op2.kind == .episode)
        #expect(op2.title == "One Piece")
        #expect(op2.episode == 1085)

        let op3 = FilenameParser.parse(path: "[SubsPlease] One Piece - 1080 (1080p).mkv")
        #expect(op3.kind == .episode)
        #expect(op3.title == "One Piece")
        #expect(op3.episode == 1080)

        let conan = FilenameParser.parse(path: "Detective Conan - 1120.mkv")
        #expect(conan.kind == .episode)
        #expect(conan.title == "Detective Conan")
        #expect(conan.episode == 1120)

        let opWithParentYear = FilenameParser.parse(path: "One Piece (1999)/One Piece 1085.mkv")
        #expect(opWithParentYear.kind == .episode)
        #expect(opWithParentYear.title == "One Piece")
        #expect(opWithParentYear.year == 1999)
        #expect(opWithParentYear.episode == 1085)

        let naruto = FilenameParser.parse(path: "Naruto 220 [1080p].mkv")
        #expect(naruto.kind == .episode)
        #expect(naruto.title == "Naruto")
        #expect(naruto.episode == 220)

        let seasonAbs = FilenameParser.parse(path: "One Piece/Season 1/1085.mkv")
        #expect(seasonAbs.kind == .episode)
        #expect(seasonAbs.title == "One Piece")
        #expect(seasonAbs.season == 1)
        #expect(seasonAbs.episode == 1085)

        let opWithYearAndTech = FilenameParser.parse(path: "One Piece 1085 (2023) [1080p].mkv")
        #expect(opWithYearAndTech.kind == .episode)
        #expect(opWithYearAndTech.title == "One Piece")
        #expect(opWithYearAndTech.season == 1)
        #expect(opWithYearAndTech.episode == 1085)
        #expect(opWithYearAndTech.episodeTitle == nil)

        let opGroupYear = FilenameParser.parse(path: "[SubGroup] One Piece 1085 (2023).mkv")
        #expect(opGroupYear.kind == .episode)
        #expect(opGroupYear.title == "One Piece")
        #expect(opGroupYear.season == 1)
        #expect(opGroupYear.episode == 1085)

        let opAnimeDirYear = FilenameParser.parse(path: "Anime/One Piece 1085 (2023).mkv")
        #expect(opAnimeDirYear.kind == .episode)
        #expect(opAnimeDirYear.title == "One Piece")
        #expect(opAnimeDirYear.season == 1)
        #expect(opAnimeDirYear.episode == 1085)
    }

    @Test func animeFalsePositiveGuards() {
        let br = FilenameParser.parse(path: "Blade Runner 2049 (2017).mkv")
        #expect(br.kind == .movie)
        #expect(br.title == "Blade Runner 2049")
        #expect(br.year == 2017)

        let dune = FilenameParser.parse(path: "Dune Part 2 (2024).mkv")
        #expect(dune.kind == .movie)
        #expect(dune.title == "Dune Part 2")
        #expect(dune.year == 2024)

        let f451 = FilenameParser.parse(path: "Movies/Fahrenheit 451 (2018)/Fahrenheit 451.mkv")
        #expect(f451.kind == .movie)
        #expect(f451.title == "Fahrenheit 451")
        #expect(f451.year == 2018)

        let m300 = FilenameParser.parse(path: "[300] (2006).mkv")
        #expect(m300.kind == .movie)
        #expect(m300.title == "300")
        #expect(m300.year == 2006)

        let bracketMovie = FilenameParser.parse(path: "[Movie Name][2024].mkv")
        #expect(bracketMovie.kind == .movie)
        #expect(bracketMovie.title == "Movie Name")
        #expect(bracketMovie.year == 2024)

        #expect(FilenameParser.parse(path: "Movies/Movie [1080].mkv").kind == .movie)
        #expect(FilenameParser.parse(path: "Movies/Movie - 2.mkv").kind == .movie)

        let codec51 = FilenameParser.parse(path: "Movies/Some.Film.2024.1080p.x264.5.1.mkv")
        #expect(codec51.kind == .movie)
        #expect(codec51.title == "Some Film")
        #expect(codec51.year == 2024)

        let pelham = FilenameParser.parse(path: "The Taking of Pelham 123 (2009).mkv")
        #expect(pelham.kind == .movie)
        #expect(pelham.title == "The Taking of Pelham 123")
        #expect(pelham.year == 2009)

        let pelhamTech = FilenameParser.parse(path: "The Taking of Pelham 123 (2009) [1080p].mkv")
        #expect(pelhamTech.kind == .movie)
        #expect(pelhamTech.title == "The Taking of Pelham 123")
        #expect(pelhamTech.year == 2009)

        let thx = FilenameParser.parse(path: "THX 1138.1971.mkv")
        #expect(thx.kind == .movie)
        #expect(thx.title == "THX 1138")
        #expect(thx.year == 1971)

        let thxParen = FilenameParser.parse(path: "THX 1138 (1971).mkv")
        #expect(thxParen.kind == .movie)
        #expect(thxParen.title == "THX 1138")
        #expect(thxParen.year == 1971)

        let movie200 = FilenameParser.parse(path: "Movies/Title (1999)/Title 200.mkv")
        #expect(movie200.kind == .movie)
        #expect(movie200.title == "Title 200")
        #expect(movie200.year == nil)

        let flat200WithYearFolder = FilenameParser.parse(path: "Title (1999)/Title 200.mkv")
        #expect(flat200WithYearFolder.kind == .movie)
        #expect(flat200WithYearFolder.title == "Title 200")
        #expect(flat200WithYearFolder.year == nil)

        let matched200WithYearFolder = FilenameParser.parse(path: "Movies/Title 200 (1999)/Title 200.mkv")
        #expect(matched200WithYearFolder.kind == .movie)
        #expect(matched200WithYearFolder.title == "Title 200")
        #expect(matched200WithYearFolder.year == 1999)

        let moviesF451 = FilenameParser.parse(path: "Movies/Fahrenheit 451.mkv")
        #expect(moviesF451.kind == .movie)
        #expect(moviesF451.title == "Fahrenheit 451")

        let flatF451 = FilenameParser.parse(path: "Fahrenheit 451.mkv")
        #expect(flatF451.kind == .movie)
        #expect(flatF451.title == "Fahrenheit 451")

        let f451Year = FilenameParser.parse(path: "Fahrenheit 451 (2018).mkv")
        #expect(f451Year.kind == .movie)
        #expect(f451Year.title == "Fahrenheit 451")
        #expect(f451Year.year == 2018)

        let mob100 = FilenameParser.parse(path: "Mob Psycho 100.mkv")
        #expect(mob100.kind == .movie)
        #expect(mob100.title == "Mob Psycho 100")

        let movies300 = FilenameParser.parse(path: "Movies/300 (2006)/300.mkv")
        #expect(movies300.kind == .movie)
        #expect(movies300.title == "300")
        #expect(movies300.year == 2006)

        let tvMovies300 = FilenameParser.parse(path: "TV/Movies/300.mkv")
        #expect(tvMovies300.kind == .movie)
        #expect(tvMovies300.title == "300")
    }

    @Test func airDateEpisodesAndGuards() {
        let p1 = FilenameParser.parse(path: "Show.2024-03-15.1080p.mkv")
        #expect(p1.kind == .episode)
        #expect(p1.title == "Show")
        #expect(p1.season == 2024)
        #expect(p1.episode == 315)
        #expect(p1.airDate == "2024-03-15")

        let p2 = FilenameParser.parse(path: "The.Daily.Show.2024.03.16.720p.mkv")
        #expect(p2.kind == .episode)
        #expect(p2.title == "The Daily Show")
        #expect(p2.season == 2024)
        #expect(p2.episode == 316)
        #expect(p2.airDate == "2024-03-16")

        let movieWithDate = FilenameParser.parse(path: "Title (1999) 2024-03-15.mkv")
        #expect(movieWithDate.kind == .movie)
        #expect(movieWithDate.title == "Title")
        #expect(movieWithDate.year == 1999)
        #expect(movieWithDate.airDate == nil)

        let movieFolderDate = FilenameParser.parse(path: "Movies/Film.2024-03-15.1080p.mkv")
        #expect(movieFolderDate.kind == .movie)
    }

    @Test func discFolderPaths() {
        let bdmv = FilenameParser.parse(path: "Movies/Avatar (2009)/BDMV")
        #expect(bdmv.kind == .movie)
        #expect(bdmv.title == "Avatar")
        #expect(bdmv.year == 2009)

        let dvd = FilenameParser.parse(path: "Movies/The.Matrix.1999/VIDEO_TS")
        #expect(dvd.kind == .movie)
        #expect(dvd.title == "The Matrix")
        #expect(dvd.year == 1999)

        let multiDisc = FilenameParser.parse(path: "Movies/Avatar (2009)/Disc 1/BDMV")
        #expect(multiDisc.kind == .movie)
        #expect(multiDisc.title == "Avatar")
        #expect(multiDisc.year == 2009)
        #expect(multiDisc.versionLabel == "Disc 1")
    }
}
