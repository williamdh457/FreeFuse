package app.freefuse.demo

import app.freefuse.library.LibraryRepository
import app.freefuse.library.MovieQuery
import app.freefuse.library.parsing.TitleNormalizer
import app.freefuse.model.CastEntry
import app.freefuse.model.ContinueItem
import app.freefuse.model.EpisodeItem
import app.freefuse.model.FileEntry
import app.freefuse.model.HomeData
import app.freefuse.model.MediaRef
import app.freefuse.model.MovieDetail
import app.freefuse.model.MovieItem
import app.freefuse.model.PlayRequest
import app.freefuse.model.Rating
import app.freefuse.model.SearchHit
import app.freefuse.model.SeasonItem
import app.freefuse.model.SeriesDetail
import app.freefuse.model.SeriesItem
import app.freefuse.model.SourceInfo
import app.freefuse.model.SourceKind
import app.freefuse.model.VersionInfo
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

/**
 * In-memory library used until the Room-backed store lands, so all three UIs can be laid out and
 * driven (watched / favourite / watchlist / progress all mutate and bump [revision]).
 */
class DemoLibrary : LibraryRepository {
    private val _revision = MutableStateFlow(0)
    override val revision: StateFlow<Int> = _revision

    private val movies = mutableListOf(
        MovieItem(1, "盗梦空间", 2010, "道姆·柯布是一名经验老到的窃贼，他擅长在人们精神最脆弱的梦境中潜入潜意识，盗取有价值的秘密。如今他接到一个反其道而行之的任务：不是窃取，而是植入一个想法。",
            runtimeMinutes = 148, genres = listOf("科幻", "动作", "悬疑"), resolution = "4K", hdr = "HDR10",
            ratings = listOf(Rating("tmdb", "8.4"), Rating("imdb", "8.8"), Rating("douban", "9.4")), progress = 0.32, positionSeconds = 2840.0),
        MovieItem(2, "星际穿越", 2014, "在不远的未来，地球气候恶化，农作物大面积枯萎。前 NASA 宇航员库珀接到神秘任务，与科学家们穿越虫洞，为人类寻找新的家园。",
            runtimeMinutes = 169, genres = listOf("科幻", "冒险", "剧情"), resolution = "4K", hdr = "Dolby Vision",
            ratings = listOf(Rating("tmdb", "8.5"), Rating("douban", "9.4"))),
        MovieItem(3, "让子弹飞", 2010, "民国年间，花钱捐得县长的马邦德携妻赴任，途中遭劫匪张麻子伏击。张麻子摇身一变冒充县长来到鹅城，与当地恶霸黄四郎展开较量。",
            runtimeMinutes = 132, genres = listOf("剧情", "喜剧", "动作"), resolution = "1080p", ratings = listOf(Rating("douban", "9.0")), watched = true),
        MovieItem(4, "霸王别姬", 1993, "段小楼与程蝶衣自幼在京剧科班结为师兄弟，一生在戏里戏外纠缠，历经半个世纪的时代变迁。",
            runtimeMinutes = 171, genres = listOf("剧情", "爱情"), resolution = "1080p", ratings = listOf(Rating("douban", "9.6")), favorite = true),
        MovieItem(5, "沙丘：第二部", 2024, "保罗·厄崔迪与契妮和弗雷曼人联手，踏上为家族复仇的旅程，同时必须在挚爱与宇宙命运之间作出抉择。",
            runtimeMinutes = 166, genres = listOf("科幻", "冒险"), resolution = "4K", hdr = "Dolby Vision", ratings = listOf(Rating("tmdb", "8.2"))),
        MovieItem(6, "流浪地球2", 2023, "太阳即将毁灭，人类在地球表面建造巨大的推进器，寻找新的家园。然而宇宙之路危机四伏。",
            runtimeMinutes = 173, genres = listOf("科幻", "灾难"), resolution = "4K", hdr = "HDR10", ratings = listOf(Rating("douban", "8.3")), watchlisted = true),
        MovieItem(7, "无间道", 2002, "警方卧底陈永仁与黑帮安插在警队的刘建明，在各自的身份中挣扎，双方都在寻找对方的身份。",
            runtimeMinutes = 101, genres = listOf("犯罪", "剧情"), resolution = "1080p", ratings = listOf(Rating("douban", "9.3")), versionCount = 2),
        MovieItem(8, "银翼杀手", 1982, "2019 年的洛杉矶，退休的银翼杀手戴克被召回，追捕四名逃到地球的复制人。",
            runtimeMinutes = 117, genres = listOf("科幻", "惊悚"), resolution = "4K", ratings = listOf(Rating("imdb", "8.1")), offline = true),
        MovieItem(9, "大话西游之大圣娶亲", 1995, "至尊宝为救白晶晶穿越回五百年前，遇到紫霞仙子，一段注定的爱情由此展开。",
            runtimeMinutes = 95, genres = listOf("喜剧", "爱情", "奇幻"), resolution = "1080p", ratings = listOf(Rating("douban", "9.2"))),
        MovieItem(10, "千与千寻", 2001, "千寻和爸爸妈妈误入神灵的世界，父母变成了猪，千寻必须在汤屋工作，找回自己的名字。",
            runtimeMinutes = 125, genres = listOf("动画", "奇幻"), resolution = "1080p", ratings = listOf(Rating("douban", "9.4"))),
    )

    private val series = mutableListOf(
        SeriesItem(101, "三体", 2023, "纳米科学家汪淼被卷入一系列离奇事件，逐步揭开地外文明三体与人类之间的惊天秘密。",
            genres = listOf("科幻", "悬疑"), episodeCount = 30, watchedEpisodeCount = 12, ratings = listOf(Rating("douban", "8.7")), network = "腾讯视频"),
        SeriesItem(102, "漫长的季节", 2023, "东北小城的出租车司机王响，在一次意外中重新面对十八年前的碎尸案。",
            genres = listOf("悬疑", "剧情"), episodeCount = 12, watchedEpisodeCount = 12, ratings = listOf(Rating("douban", "9.4"))),
        SeriesItem(103, "绝命毒师", 2008, "高中化学老师沃尔特·怀特被确诊肺癌晚期，为了家人他开始制毒，一步步走向深渊。",
            genres = listOf("犯罪", "剧情"), episodeCount = 62, watchedEpisodeCount = 20, ratings = listOf(Rating("tvmaze", "9.3"), Rating("imdb", "9.5"))),
        SeriesItem(104, "黑镜", 2011, "一部关于科技与人性阴暗面的单元剧。", genres = listOf("科幻", "惊悚"), episodeCount = 27, watchedEpisodeCount = 0),
        SeriesItem(105, "繁花", 2023, "九十年代的上海，阿宝在时代浪潮中闯荡黄河路，成为宝总。", genres = listOf("剧情"), episodeCount = 30, watchedEpisodeCount = 3, favorite = true),
    )

    private val episodes: MutableList<EpisodeItem> = series.flatMap { s ->
        val perSeason = if (s.episodeCount > 15) s.episodeCount / 2 else s.episodeCount
        val seasons = (s.episodeCount + perSeason - 1) / perSeason
        (1..seasons).flatMap { season ->
            (1..perSeason).mapNotNull { n ->
                val index = (season - 1) * perSeason + n
                if (index > s.episodeCount) return@mapNotNull null
                EpisodeItem(
                    id = s.id * 1000 + index, seriesId = s.id, seriesTitle = s.title, season = season, number = n,
                    title = "第 $n 集", overview = "${s.title} 第 $season 季第 $n 集。", runtimeMinutes = 45,
                    watched = index <= s.watchedEpisodeCount,
                    progress = if (index == s.watchedEpisodeCount + 1 && s.watchedEpisodeCount > 0) 0.4 else null,
                    positionSeconds = if (index == s.watchedEpisodeCount + 1 && s.watchedEpisodeCount > 0) 1080.0 else null,
                )
            }
        }
    }.toMutableList()

    private val cast = listOf(
        CastEntry("莱昂纳多·迪卡普里奥", "actor", "柯布"), CastEntry("约瑟夫·高登-莱维特", "actor", "亚瑟"),
        CastEntry("艾利奥特·佩吉", "actor", "阿里阿德涅"), CastEntry("汤姆·哈迪", "actor", "伊姆斯"),
        CastEntry("克里斯托弗·诺兰", "director"),
    )

    private val sources = listOf(
        SourceInfo("local", "本机视频", SourceKind.LOCAL, "/storage/emulated/0/Movies"),
        SourceInfo("smb", "NAS（SMB）", SourceKind.SMB, "smb://10.0.2.2:4450/media"),
        SourceInfo("webdav", "WebDAV", SourceKind.WEBDAV, "http://10.0.2.2:8081"),
        SourceInfo("jellyfin", "Jellyfin", SourceKind.JELLYFIN, "http://10.0.2.2:8096", inLibrary = false),
        SourceInfo("emby", "Emby", SourceKind.EMBY, "http://10.0.2.2:8097"),
        SourceInfo("usb", "移动硬盘", SourceKind.LOCAL, "/mnt/media_rw/USB", online = false),
    )

    private fun bump() { _revision.value++ }

    override suspend fun home(): HomeData {
        val cont = buildList {
            movies.filter { (it.progress ?: 0.0) in 0.01..0.99 }.forEach {
                add(ContinueItem(it.ref, it.title, formatLeft(it.positionSeconds, it.progress, it.runtimeMinutes), it.backdropUrl,
                    it.backdropUrl, it.logoUrl, it.overview, it.progress, it.positionSeconds, offline = it.offline))
            }
            series.filter { it.watchedEpisodeCount in 1 until it.episodeCount }.forEach { s ->
                val next = episodes.first { it.seriesId == s.id && !it.watched }
                add(ContinueItem(next.ref, s.title, "${next.code} · ${next.displayTitle}", next.stillUrl, s.backdropUrl, s.logoUrl,
                    next.overview, next.progress, next.positionSeconds, isUpNext = next.progress == null))
            }
        }
        return HomeData(
            continueWatching = cont,
            recentMovies = movies.sortedByDescending { it.id },
            recentSeries = series.toList(),
            picks = movies.filter { !it.watched }.shuffled(java.util.Random(java.time.LocalDate.now().toEpochDay())).take(6),
            unwatched = movies.filter { !it.watched },
            favorites = movies.filter { it.favorite },
            watchlist = movies.filter { it.watchlisted },
        )
    }

    private fun formatLeft(pos: Double?, p: Double?, runtime: Int?): String? {
        val r = runtime ?: return null
        val left = r - ((pos ?: 0.0) / 60).toInt()
        return if (p != null && left > 0) "剩余 $left 分钟" else null
    }

    override suspend fun movies(query: MovieQuery): List<MovieItem> = when (query) {
        MovieQuery.All -> movies.sortedBy { TitleNormalizer.sortTitle(it.title) }
        MovieQuery.RecentlyAdded -> movies.sortedByDescending { it.id }
        MovieQuery.Unwatched -> movies.filter { !it.watched }
        MovieQuery.TopRated -> movies.sortedByDescending { m -> m.ratings.maxOfOrNull { it.value.toDoubleOrNull() ?: 0.0 } ?: 0.0 }
        MovieQuery.Favorites -> movies.filter { it.favorite }
        MovieQuery.Watchlist -> movies.filter { it.watchlisted }
        is MovieQuery.Genre -> movies.filter { query.name in it.genres }
    }

    override suspend fun series(): List<SeriesItem> = series.toList()
    override suspend fun genres(): List<String> = movies.flatMap { it.genres }.distinct()

    override suspend fun movie(id: Long): MovieDetail? {
        val m = movies.firstOrNull { it.id == id } ?: return null
        val versions = (1..m.versionCount).map { v ->
            VersionInfo(v.toLong(), if (v == 1) (m.resolution ?: "1080p") else "导演剪辑版", if (v == 1) "NAS（SMB）" else "WebDAV",
                if (v == 1) SourceKind.SMB else SourceKind.WEBDAV, "${m.title}.${m.year}.mkv", 18_400_000_000,
                "HEVC", "TrueHD Atmos 7.1", m.resolution, m.hdr, online = !m.offline)
        }
        return MovieDetail(m, cast, versions, similar = movies.filter { it.id != id && it.genres.intersect(m.genres.toSet()).isNotEmpty() })
    }

    override suspend fun seriesDetail(id: Long): SeriesDetail? {
        val s = series.firstOrNull { it.id == id } ?: return null
        val eps = episodes.filter { it.seriesId == id }
        val seasons = eps.groupBy { it.season }.map { (n, list) ->
            SeasonItem(id * 100 + n, id, n, episodeCount = list.size, watchedEpisodeCount = list.count { it.watched })
        }
        val next = eps.firstOrNull { it.progress != null } ?: eps.firstOrNull { !it.watched } ?: eps.firstOrNull()
        return SeriesDetail(s, seasons, cast.take(3), next)
    }

    override suspend fun episodes(seriesId: Long, season: Int) = episodes.filter { it.seriesId == seriesId && it.season == season }
    override suspend fun episode(id: Long) = episodes.firstOrNull { it.id == id }

    override suspend fun search(query: String): List<SearchHit> {
        val q = query.trim().lowercase()
        if (q.isEmpty()) return emptyList()
        return movies.filter { it.title.lowercase().contains(q) }.map { SearchHit.Movie(it) } +
            series.filter { it.title.lowercase().contains(q) }.map { SearchHit.Series(it) }
    }

    override suspend fun setWatched(ref: MediaRef, watched: Boolean) {
        when (ref) {
            is MediaRef.Movie -> update(ref.id) { it.copy(watched = watched, progress = null, positionSeconds = null) }
            is MediaRef.Episode -> episodes.replaceAll { if (it.id == ref.id) it.copy(watched = watched, progress = null) else it }
            is MediaRef.Series -> episodes.replaceAll { if (it.seriesId == ref.id) it.copy(watched = watched, progress = null) else it }
        }
        recountSeries(); bump()
    }

    override suspend fun setFavorite(ref: MediaRef, favorite: Boolean) {
        when (ref) {
            is MediaRef.Movie -> update(ref.id) { it.copy(favorite = favorite) }
            is MediaRef.Series -> series.replaceAll { if (it.id == ref.id) it.copy(favorite = favorite) else it }
            is MediaRef.Episode -> Unit
        }
        bump()
    }

    override suspend fun setWatchlisted(ref: MediaRef, on: Boolean) {
        when (ref) {
            is MediaRef.Movie -> update(ref.id) { it.copy(watchlisted = on) }
            is MediaRef.Series -> series.replaceAll { if (it.id == ref.id) it.copy(watchlisted = on) else it }
            is MediaRef.Episode -> Unit
        }
        bump()
    }

    override suspend fun saveProgress(ref: MediaRef, positionSeconds: Double, durationSeconds: Double) {
        if (durationSeconds <= 0) return
        val p = positionSeconds / durationSeconds
        // Same thresholds as the Mac: ≥ 95% counts as watched, < 1% is not a resume point.
        val watched = p >= 0.95
        val progress = if (watched || p < 0.01) null else p
        when (ref) {
            is MediaRef.Movie -> update(ref.id) { it.copy(progress = progress, positionSeconds = progress?.let { positionSeconds }, watched = it.watched || watched) }
            is MediaRef.Episode -> episodes.replaceAll {
                if (it.id == ref.id) it.copy(progress = progress, positionSeconds = progress?.let { positionSeconds }, watched = it.watched || watched) else it
            }
            is MediaRef.Series -> Unit
        }
        recountSeries(); bump()
    }

    override suspend fun sources() = sources

    override suspend fun browse(sourceId: String, path: String): List<FileEntry> {
        val base = path.trimEnd('/')
        return if (base.isEmpty()) listOf(
            FileEntry("电影", "/电影", true), FileEntry("剧集", "/剧集", true), FileEntry("纪录片", "/纪录片", true),
        ) else movies.take(6).map { FileEntry("${it.title}.${it.year}.mkv", "$base/${it.title}.mkv", false, 8_200_000_000) } +
            FileEntry("花絮", "$base/花絮", true)
    }

    override suspend fun playFile(sourceId: String, path: String) = PlayRequest(path.substringAfterLast('/'), SAMPLE)

    override suspend fun playRequest(ref: MediaRef, fromStart: Boolean): PlayRequest? {
        // Public Media3 test stream so the player can be exercised before sources are wired.
        val url = SAMPLE
        return when (ref) {
            is MediaRef.Movie -> movies.firstOrNull { it.id == ref.id }?.takeIf { !it.offline }?.let {
                PlayRequest(it.title, url, it.year?.toString(), if (fromStart) 0.0 else it.positionSeconds ?: 0.0, ref = ref)
            }
            is MediaRef.Episode -> episodes.firstOrNull { it.id == ref.id }?.let {
                PlayRequest(it.seriesTitle, url, "${it.code} · ${it.displayTitle}", if (fromStart) 0.0 else it.positionSeconds ?: 0.0, ref = ref)
            }
            is MediaRef.Series -> seriesDetail(ref.id)?.nextUp?.let { playRequest(it.ref, fromStart) }
        }
    }

    private fun update(id: Long, f: (MovieItem) -> MovieItem) = movies.replaceAll { if (it.id == id) f(it) else it }

    private fun recountSeries() = series.replaceAll { s ->
        s.copy(watchedEpisodeCount = episodes.count { it.seriesId == s.id && it.watched })
    }
}

private const val SAMPLE = "https://storage.googleapis.com/exoplayer-test-media-1/mkv/android-screens-lavf-56.36.100-aac-avc-main-1280x720.mkv"
