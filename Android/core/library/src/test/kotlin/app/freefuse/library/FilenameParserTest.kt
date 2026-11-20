package app.freefuse.library

import app.freefuse.library.parsing.ChineseNumber
import app.freefuse.library.parsing.FilenameParser
import app.freefuse.library.parsing.TitleNormalizer
import app.freefuse.model.ExtraKind
import app.freefuse.model.MediaKind
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Same inputs and expectations as the Swift FilenameParserTests, so both apps group files alike. */
class FilenameParserTest {
    data class Case(
        val path: String, val kind: MediaKind, val title: String, val year: Int? = null,
        val season: Int? = null, val episode: Int? = null, val episodeEnd: Int? = null,
        val version: String? = null, val edition: String? = null, val tmdb: Int? = null, val imdb: String? = null,
        val extraKind: ExtraKind? = null, val owner: String? = null, val ownerYear: Int? = null,
        val alternate: String? = null, val episodeTitle: String? = null,
    )

    private fun movie(path: String, title: String, year: Int? = null, version: String? = null, edition: String? = null,
                      tmdb: Int? = null, imdb: String? = null, alternate: String? = null) =
        Case(path, MediaKind.MOVIE, title, year, version = version, edition = edition, tmdb = tmdb, imdb = imdb, alternate = alternate)

    private fun episode(path: String, title: String, s: Int, e: Int, end: Int? = null, year: Int? = null,
                        version: String? = null, tmdb: Int? = null, episodeTitle: String? = null) =
        Case(path, MediaKind.EPISODE, title, year, s, e, end, version = version, tmdb = tmdb, episodeTitle = episodeTitle)

    private fun extra(path: String, title: String, kind: ExtraKind, owner: String?, ownerYear: Int? = null) =
        Case(path, MediaKind.EXTRA, title, extraKind = kind, owner = owner, ownerYear = ownerYear)

    private val cases = listOf(
    // Movies — "Title (Year)"
    movie("Movies/Inception (2010).mkv", "Inception", 2010),
    movie("Movies/Interstellar (2014).mp4", "Interstellar", 2014),
    movie("Movies/2001 A Space Odyssey (1968).mkv", "2001 A Space Odyssey", 1968),
    movie("Movies/Dr. Strangelove (1964).avi", "Dr. Strangelove", 1964),
    movie("Movies/Amélie [2001].mkv", "Amélie", 2001),
    // Scene style
    movie("Movies/The.Matrix.1999.1080p.BluRay.x264.mkv", "The Matrix", 1999, version = "1080p"),
    movie("Movies/Dune.Part.Two.2024.2160p.HDR10.mkv", "Dune Part Two", 2024, version = "2160p"),
    movie("1917.2019.1080p.WEB-DL.DDP5.1.H.264-GRP.mkv", "1917", 2019, version = "1080p"),
    movie("2001.A.Space.Odyssey.1968.REMASTERED.2160p.UHD.BluRay.mkv", "2001 A Space Odyssey", 1968,
          version = "Remastered", edition = "Remastered"),
    movie("Blade.Runner.1982.Directors.Cut.1080p.BluRay.mkv", "Blade Runner", 1982,
          version = "Director's Cut", edition = "Director's Cut"),
    movie("Aliens.1986.Extended.Edition.720p.mkv", "Aliens", 1986, version = "Extended", edition = "Extended"),
    movie("Movie.Name.Theatrical.Cut.2010.mkv", "Movie Name", 2010, edition = "Theatrical"),
    movie("Some_Movie_2015_720p.mp4", "Some Movie", 2015, version = "720p"),
    // Versions " - Label"
    movie("Movies/The Matrix (1999)/The Matrix (1999) - 2160p.mkv", "The Matrix", 1999, version = "2160p"),
    movie("Movies/The Matrix (1999)/The Matrix (1999) - 1080p.mp4", "The Matrix", 1999, version = "1080p"),
    movie("Blade Runner (1982) - Director's Cut.mkv", "Blade Runner", 1982,
          version = "Director's Cut", edition = "Director's Cut"),
    movie("Blade Runner (1982) {edition-Final Cut}.mkv", "Blade Runner", 1982, version = "Final Cut", edition = "Final Cut"),
    // IDs
    movie("Movies/The Matrix (1999) {tmdb-603}/The Matrix (1999).mkv", "The Matrix", 1999, tmdb = 603),
    movie("The Matrix (1999) [imdbid-tt0133093].mkv", "The Matrix", 1999, imdb = "tt0133093"),
    movie("Heat (1995) [tmdbid-949] - 4K.mkv", "Heat", 1995, version = "4K", tmdb = 949),
    movie("Arrival {tmdb-329865} (2016).mkv", "Arrival", 2016, tmdb = 329865),
    // Folder fallbacks
    movie("Movies/Alien (1979)/movie.mkv", "Alien", 1979),
    movie("Movies/Gattaca (1997)/Gattaca.mkv", "Gattaca", 1997),
    // Chinese movies
    movie("电影/让子弹飞.2010.1080p.BluRay.x264.mkv", "让子弹飞", 2010, version = "1080p"),
    movie("电影/流浪地球2 (2023).mkv", "流浪地球2", 2023),
    movie("[阳光电影www.ygdy8.com]霸王别姬.1993.BD1080p.中英双字.mkv", "霸王别姬", 1993),
    movie("霸王别姬.Farewell.My.Concubine.1993.1080p.mkv", "霸王别姬", 1993, alternate = "Farewell My Concubine"),
    movie("【高清】大话西游之大圣娶亲.1995.国粤双语.mkv", "大话西游之大圣娶亲", 1995),
    movie("电影/无间道 (2002) - 导演剪辑版.mkv", "无间道", 2002, version = "导演剪辑版", edition = "Director's Cut"),

    // Episodes
    episode("TV Shows/Breaking Bad/Season 01/Breaking.Bad.S01E02.1080p.BluRay.x264.mkv", "Breaking Bad", s = 1, e = 2,
            version = "1080p"),
    episode("Breaking.Bad.s1e2.mkv", "Breaking Bad", s = 1, e = 2),
    episode("Breaking Bad 1x02.mkv", "Breaking Bad", s = 1, e = 2),
    episode("Breaking Bad/Breaking Bad S01E01-E03.mkv", "Breaking Bad", s = 1, e = 1, end = 3),
    episode("Friends.S02E01E02.720p.mkv", "Friends", s = 2, e = 1, end = 2),
    episode("The Office (US) - 2x01-02.mkv", "The Office (US)", s = 2, e = 1, end = 2),
    episode("Lost/Season 2/Lost - S02E05 - Orientation.mkv", "Lost", s = 2, e = 5, episodeTitle = "Orientation"),
    episode("Doctor Who (2005)/Season 1/S01E01.mkv", "Doctor Who", s = 1, e = 1, year = 2005),
    episode("Shows/Mr. Robot/Season 3/03.mkv", "Mr. Robot", s = 3, e = 3),
    episode("Shows/Firefly/Specials/S00E01 - Serenity.mkv", "Firefly", s = 0, e = 1),
    episode("Shows/Westworld {tmdb-63247}/Season 1/Westworld.S01E01.mkv", "Westworld", s = 1, e = 1, tmdb = 63247),
    episode("Breaking.Bad.S01.1080p.BluRay/Breaking.Bad.S01E04.1080p.mkv", "Breaking Bad", s = 1, e = 4, version = "1080p"),
    episode("Some Show/S02/Some Show EP05.mkv", "Some Show", s = 2, e = 5),
    episode("Anime/Frieren/Season 1/[SubsPlease] Frieren - 07 [1080p].mkv", "Frieren", s = 1, e = 7, version = "1080p"),
    // Chinese episodes
    episode("TV Shows/黑镜/第1季/黑镜 第1季 第2集.mp4", "黑镜", s = 1, e = 2),
    episode("剧集/三体/第1季/第02集.mp4", "三体", s = 1, e = 2),
    episode("剧集/漫长的季节/第一季/漫长的季节 第十二集.mkv", "漫长的季节", s = 1, e = 12),
    episode("繁花 第1季 第3-4集.mkv", "繁花", s = 1, e = 3, end = 4),
    episode("剧集/狂飙/狂飙 EP02.mp4", "狂飙", s = 1, e = 2),
    episode("剧集/庆余年 第二季/庆余年2 第05集 4K.mkv", "庆余年", s = 2, e = 5, version = "2160p"),
    episode("隐秘的角落.S01E03.2020.1080p.WEB-DL.mkv", "隐秘的角落", s = 1, e = 3, version = "1080p"),

    // Extras
    extra("Movies/Inception (2010) Extras/Featurettes/Making Of.mp4", "Making Of", kind = ExtraKind.FEATURETTE,
          owner = "Inception", ownerYear = 2010),
    extra("Movies/Inception (2010)/Extras/Deleted Scene 1.mkv", "Deleted Scene 1", kind = ExtraKind.OTHER,
          owner = "Inception", ownerYear = 2010),
    extra("Movies/Inception (2010)/Trailers/Trailer.mkv", "Trailer", kind = ExtraKind.TRAILER, owner = "Inception", ownerYear = 2010),
    extra("Movies/Alien (1979)/Behind The Scenes/Designing the Alien.mkv", "Designing the Alien",
          kind = ExtraKind.BEHIND_THE_SCENES, owner = "Alien", ownerYear = 1979),
    extra("Movies/Arrival (2016)/Arrival (2016)-trailer.mp4", "Trailer", kind = ExtraKind.TRAILER, owner = "Arrival", ownerYear = 2016),
    extra("TV Shows/Breaking Bad/Season 01/Featurettes/Inside.mkv", "Inside", kind = ExtraKind.FEATURETTE, owner = "Breaking Bad"),
    extra("电影/让子弹飞 (2010)/花絮/拍摄花絮.mp4", "拍摄花絮", kind = ExtraKind.FEATURETTE, owner = "让子弹飞", ownerYear = 2010),
    )

    @Test fun parsesSamplePaths() {
        val failures = mutableListOf<String>()
        for (c in cases) {
            val p = FilenameParser.parse(c.path)
            fun check(ok: Boolean, what: String) { if (!ok) failures += "${c.path}: $what → $p" }
            check(p.kind == c.kind, "kind")
            check(p.title == c.title, "title")
            if (c.kind != MediaKind.EXTRA) check(p.year == c.year, "year")
            if (c.kind == MediaKind.EPISODE) {
                check(p.season == c.season, "season"); check(p.episode == c.episode, "episode")
                check(p.episodeEnd == c.episodeEnd, "episodeEnd")
            } else check(p.season == null && p.episode == null, "no episode")
            c.version?.let { check(p.versionLabel == it, "version") }
            c.edition?.let { check(p.edition == it, "edition") }
            c.tmdb?.let { check(p.tmdbID == it, "tmdb") }
            c.imdb?.let { check(p.imdbID == it, "imdb") }
            c.extraKind?.let { check(p.extraKind == it, "extraKind") }
            c.owner?.let { check(p.ownerTitle == it, "owner") }
            c.ownerYear?.let { check(p.ownerYear == it, "ownerYear") }
            c.alternate?.let { check(p.alternateTitle == it, "alternate") }
            c.episodeTitle?.let { check(p.episodeTitle == it, "episodeTitle") }
        }
        assertTrue(failures.joinToString("\n"), failures.isEmpty())
    }

    @Test fun hasEnoughCases() {
        assertTrue(cases.size >= 40)
        assertTrue(cases.count { TitleNormalizer.containsCJK(it.path) } >= 10)
    }

    @Test fun episodesRange() = assertEquals(listOf(1, 2, 3), FilenameParser.parse("Show S01E01-E03.mkv").episodes)

    @Test fun resolutionNotMistakenForEpisodeRange() {
        val p = FilenameParser.parse("Show/Season 1/Show S01E01 - 720p.mkv")
        assertEquals(1, p.episode); assertNull(p.episodeEnd); assertEquals("720p", p.versionLabel)
    }

    @Test fun frameSizeIsNotNxNN() {
        val p = FilenameParser.parse("Some.Movie.2012.1920x1080.mkv")
        assertEquals(MediaKind.MOVIE, p.kind); assertEquals("Some Movie", p.title); assertEquals(2012, p.year)
    }

    @Test fun chineseNumerals() {
        assertEquals(12, ChineseNumber.parse("十二")); assertEquals(23, ChineseNumber.parse("二十三"))
        assertEquals(101, ChineseNumber.parse("一百零一")); assertEquals(12, ChineseNumber.parse("１２"))
        assertEquals(2, ChineseNumber.parse("两")); assertNull(ChineseNumber.parse("abc"))
    }

    @Test fun matchKeyMergesVariants() {
        assertEquals(TitleNormalizer.matchKey("The Matrix", 1999), TitleNormalizer.matchKey("the  matrix", 1999))
        assertEquals(TitleNormalizer.matchKey("Amélie", null), TitleNormalizer.matchKey("Amelie", null))
        assertEquals("oceans eleven", TitleNormalizer.matchKey("Ocean's Eleven", null))
    }

    @Test fun videoExtensions() {
        assertTrue(FilenameParser.isVideoFile("a.MKV"))
        assertTrue(!FilenameParser.isVideoFile("a.srt")); assertTrue(!FilenameParser.isVideoFile("movie.nfo"))
    }
}
