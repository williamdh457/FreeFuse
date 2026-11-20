package app.freefuse.tv

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import app.freefuse.design.formatRuntime
import app.freefuse.design.formatTime
import app.freefuse.library.MovieQuery
import app.freefuse.model.CastEntry
import app.freefuse.model.ContinueItem
import app.freefuse.model.MediaRef
import app.freefuse.model.MovieItem
import app.freefuse.model.Rating
import app.freefuse.model.SearchHit
import app.freefuse.model.SeriesItem
import app.freefuse.nav.AppModel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch

// Port of TVMode.swift / TVContent.swift: an explicit focus engine (row × column) rather than
// Compose's geometric focus search, so remote behaviour matches the Mac TV mode exactly.

enum class TvTab(val title: String) {
    SEARCH("搜索"), HOME("主页"), MOVIES("电影"), SHOWS("电视节目"), WATCHLIST("稍后观看"), FAVORITES("收藏"), FILES("文件"), SETTINGS("设置");
    val iconOnly get() = this == SEARCH || this == SETTINGS
}

sealed interface TvScreen {
    data class Tab(val tab: TvTab) : TvScreen
    data class Folder(val sourceId: String, val path: String, val title: String) : TvScreen
    data class Movie(val id: Long) : TvScreen
    data class Series(val id: Long) : TvScreen
}

sealed interface TvAction {
    data class Folder(val sourceId: String, val path: String, val title: String) : TvAction
    data class File(val sourceId: String, val path: String) : TvAction
    data class ManageSource(val source: app.freefuse.model.SourceInfo) : TvAction
    data object AddSource : TvAction
    data object Scope : TvAction
    data object Metadata : TvAction
    data class OpenMovie(val id: Long) : TvAction
    data class OpenSeries(val id: Long) : TvAction
    data class Play(val ref: MediaRef, val fromStart: Boolean = false) : TvAction
    data class Season(val seriesId: Long, val number: Int) : TvAction
    data class Watched(val ref: MediaRef, val on: Boolean) : TvAction
    data class Watchlist(val ref: MediaRef, val on: Boolean) : TvAction
    data class Favorite(val ref: MediaRef, val on: Boolean) : TvAction
    data class Key(val text: String) : TvAction
    data object Backspace : TvAction
    data object ClearQuery : TvAction
    data object Voice : TvAction
    data class Setting(val id: String) : TvAction
    data object Exit : TvAction
    data object None : TvAction
}

enum class TvRowStyle { LANDSCAPE, POSTER, BUTTONS, PILLS, KEYS, SETTING }

enum class TvIcon { PLAY, RESTART, WATCHED, BOOKMARK, BOOKMARK_ON, STAR, STAR_ON, TRAILER, MIC, SPACE, DELETE, CLEAR }

data class TvItem(
    val id: String,
    val title: String,
    val subtitle: String? = null,
    val image: String? = null,
    /** Full-screen background while focused. */
    val backdrop: String? = null,
    val logo: String? = null,
    val overview: String? = null,
    val meta: String? = null,
    val progress: Double? = null,
    val icon: TvIcon? = null,
    val selected: Boolean = false,
    val dimmed: Boolean = false,
    val action: TvAction = TvAction.None,
)

data class TvRow(val id: String, val title: String?, val style: TvRowStyle, val items: List<TvItem>)

data class TvHeader(
    val title: String,
    val logo: String? = null,
    val backdrop: String? = null,
    val heading: String? = null,
    val meta: String? = null,
    val overview: String? = null,
    val ratings: List<Rating> = emptyList(),
)

enum class RemoteKey { UP, DOWN, LEFT, RIGHT, SELECT, BACK, MENU, PLAY_PAUSE, VOICE }

class TvState(private val model: AppModel, private val scope: CoroutineScope) {
    var tab by mutableStateOf(TvTab.HOME); private set
    val stack = mutableStateListOf<TvScreen>(TvScreen.Tab(TvTab.HOME))
    var rows by mutableStateOf<List<TvRow>>(emptyList()); private set
    var header by mutableStateOf<TvHeader?>(null); private set
    /** -1 = tab bar. */
    var focusRow by mutableIntStateOf(-1); private set
    var focusCol by mutableIntStateOf(0); private set
    var loading by mutableStateOf(false); private set
    var query by mutableStateOf(""); private set
    var voiceRequested by mutableIntStateOf(0); private set

    var addingSource by mutableStateOf(false)
    var managingSource by mutableStateOf<app.freefuse.model.SourceInfo?>(null)
    var choosingScope by mutableStateOf(false)
    var editingMetadata by mutableStateOf(false)
    val modal get() = addingSource || managingSource != null || choosingScope || editingMetadata

    private val columnMemory = mutableMapOf<String, Int>()
    private val savedFocus = mutableMapOf<Int, Pair<Int, Int>>()
    private val seasonOverride = mutableMapOf<Long, Int>()
    private var loadJob: Job? = null
    private var queryJob: Job? = null

    val screen get() = stack.last()
    val isTabScreen get() = screen is TvScreen.Tab
    val isSearch get() = screen == TvScreen.Tab(TvTab.SEARCH)
    val focusedItem: TvItem? get() = rows.getOrNull(focusRow)?.items?.getOrNull(focusCol)

    init { reload(keepTabFocus = true) }

    /** Returns false when Back should leave the app (same place the Mac hides TV mode). */
    fun handle(key: RemoteKey): Boolean {
        when (key) {
            RemoteKey.UP -> move(dRow = -1)
            RemoteKey.DOWN -> move(dRow = 1)
            RemoteKey.LEFT -> move(dCol = -1)
            RemoteKey.RIGHT -> move(dCol = 1)
            RemoteKey.SELECT, RemoteKey.PLAY_PAUSE -> activate()
            RemoteKey.BACK, RemoteKey.MENU -> return back()
            RemoteKey.VOICE -> { if (!isSearch) select(TvTab.SEARCH); voiceRequested++ }
        }
        return true
    }

    /** Pointer hover / touch: focus follows the mouse like the Mac `hover(row:col:)`. */
    fun hover(row: Int, col: Int) {
        if (row == focusRow && col == focusCol) return
        remember(); focusRow = row; focusCol = col
    }

    fun click(row: Int, col: Int) { hover(row, col); activate() }

    private fun move(dRow: Int = 0, dCol: Int = 0) {
        if (focusRow == -1) {
            if (dRow > 0 && rows.isNotEmpty()) { focusRow = 0; focusCol = memory(0) }
            else if (dCol != 0) {
                val i = tab.ordinal
                val n = (i + dCol).coerceIn(0, TvTab.entries.lastIndex)
                if (n != i) select(TvTab.entries[n])
            }
            return
        }
        if (dRow != 0) {
            val target = focusRow + dRow
            if (target < 0) { if (isTabScreen) { remember(); focusRow = -1 }; return }
            if (target !in rows.indices) return
            remember()
            focusRow = target
            focusCol = memory(target).coerceAtMost(rows[target].items.lastIndex).coerceAtLeast(0)
        } else if (dCol != 0 && focusRow in rows.indices) {
            focusCol = (focusCol + dCol).coerceIn(0, rows[focusRow].items.lastIndex)
        }
        // Season pills switch as soon as they are focused (tvOS behaviour).
        val item = focusedItem
        if (item != null && item.action is TvAction.Season && rows[focusRow].style == TvRowStyle.PILLS && !item.selected) perform(item.action)
    }

    private fun remember() { rows.getOrNull(focusRow)?.let { columnMemory[it.id] = focusCol } }
    private fun memory(row: Int) = rows.getOrNull(row)?.let { columnMemory[it.id] } ?: 0

    private fun activate() {
        if (focusRow == -1) { if (rows.isNotEmpty()) { focusRow = 0; focusCol = memory(0) }; return }
        focusedItem?.let { perform(it.action) }
    }

    private fun back(): Boolean {
        if (focusRow == -1 || (isTabScreen && stack.size == 1 && focusRow == 0 && focusCol == 0 && tab == TvTab.HOME)) return false
        if (stack.size > 1) {
            stack.removeAt(stack.lastIndex)
            reload(restoreFocus = true)
        } else {
            remember(); focusRow = -1
        }
        return true
    }

    fun select(t: TvTab) {
        tab = t
        stack.clear(); stack.add(TvScreen.Tab(t))
        columnMemory.clear()
        reload(keepTabFocus = true)
    }

    fun perform(action: TvAction) {
        when (action) {
            is TvAction.Folder -> push(TvScreen.Folder(action.sourceId, action.path, action.title))
            is TvAction.File -> model.playFile(action.sourceId, action.path)
            is TvAction.ManageSource -> managingSource = action.source
            TvAction.AddSource -> addingSource = true
            TvAction.Scope -> choosingScope = true
            TvAction.Metadata -> editingMetadata = true
            is TvAction.OpenMovie -> push(TvScreen.Movie(action.id))
            is TvAction.OpenSeries -> push(TvScreen.Series(action.id))
            is TvAction.Play -> model.play(action.ref, action.fromStart)
            is TvAction.Season -> { seasonOverride[action.seriesId] = action.number; reload(restoreFocus = true) }
            is TvAction.Watched -> scope.launch { model.repo.setWatched(action.ref, action.on); reload(restoreFocus = true) }
            is TvAction.Watchlist -> scope.launch { model.repo.setWatchlisted(action.ref, action.on); reload(restoreFocus = true) }
            is TvAction.Favorite -> scope.launch { model.repo.setFavorite(action.ref, action.on); reload(restoreFocus = true) }
            is TvAction.Key -> updateQuery(query + action.text)
            TvAction.Backspace -> if (query.isNotEmpty()) updateQuery(query.dropLast(1))
            TvAction.ClearQuery -> updateQuery("")
            TvAction.Voice -> voiceRequested++
            is TvAction.Setting -> { applySetting(action.id); reload(restoreFocus = true) }
            TvAction.Exit, TvAction.None -> Unit
        }
    }

    /** Typed text (physical keyboard / voice result), debounced 0.25 s like the Mac. */
    fun updateQuery(q: String) {
        query = q
        queryJob?.cancel()
        queryJob = scope.launch { delay(250); reload(restoreFocus = true) }
    }

    private fun push(s: TvScreen) {
        savedFocus[stack.size - 1] = focusRow to focusCol
        stack.add(s)
        reload()
    }

    fun reload(restoreFocus: Boolean = false, keepTabFocus: Boolean = false) {
        loadJob?.cancel()
        loadJob = scope.launch {
            loading = true
            val built = try { build(screen) }
                catch (e: kotlinx.coroutines.CancellationException) { throw e }
                catch (e: Exception) { model.message = e.message ?: "无法加载内容"; Built(listOf(TvRow("error", null, TvRowStyle.SETTING,
                    listOf(TvItem("error", "无法加载内容，请检查来源后重试", action = TvAction.None))))) }
            rows = built.rows
            header = built.header
            built.columnHints.forEach { (k, v) -> columnMemory.putIfAbsent(k, v) }
            loading = false
            val saved = savedFocus.remove(stack.size - 1)
            when {
                restoreFocus && saved != null -> {
                    focusRow = saved.first.coerceAtMost(rows.lastIndex)
                    focusCol = saved.second.coerceIn(0, ((rows.getOrNull(focusRow)?.items?.size ?: 1) - 1).coerceAtLeast(0))
                }
                restoreFocus && focusRow == -1 && isTabScreen -> { focusCol = 0 }
                restoreFocus -> {
                    focusRow = focusRow.coerceAtLeast(if (rows.isEmpty()) -1 else 0).coerceAtMost(rows.lastIndex)
                    focusCol = focusCol.coerceIn(0, ((rows.getOrNull(focusRow)?.items?.size ?: 1) - 1).coerceAtLeast(0))
                }
                keepTabFocus -> { focusRow = -1; focusCol = 0 }
                else -> { focusRow = if (rows.isEmpty()) -1 else 0; focusCol = 0 }
            }
        }
    }

    // ---- Content (TVContent.swift)

    private class Built(val rows: List<TvRow>, val header: TvHeader? = null, val columnHints: Map<String, Int> = emptyMap())

    private suspend fun build(s: TvScreen): Built {
        val repo = model.repo
        return when (s) {
            TvScreen.Tab(TvTab.SEARCH) -> {
                val r = mutableListOf(keyboardRow())
                if (query.isNotBlank()) r += grid(repo.search(query).map {
                    when (it) {
                        is SearchHit.Movie -> movieItem(it.item)
                        is SearchHit.Series -> seriesItem(it.item)
                    }
                }, "q")
                Built(r)
            }
            TvScreen.Tab(TvTab.FILES) -> {
                val sources = repo.sources()
                Built(listOf(TvRow("source-add", null, TvRowStyle.SETTING, listOf(TvItem("add", "添加来源", action = TvAction.AddSource)))) +
                    sources.flatMap { source -> listOf(
                        TvRow("source-${source.id}", null, TvRowStyle.SETTING, listOf(TvItem(source.id, source.name,
                            when {
                                source.id in (app.freefuse.FreeFuseApplication.instance.store?.scanning?.value ?: emptySet()) -> "正在更新资料库…"
                                !source.online -> "离线"
                                app.freefuse.FreeFuseApplication.instance.store?.lastError?.value?.containsKey(source.id) == true -> "更新失败，可重新扫描"
                                else -> source.kind.name
                            }, action = TvAction.Folder(source.id, "/", source.name)))),
                        TvRow("manage-${source.id}", null, TvRowStyle.SETTING, listOf(TvItem("manage-${source.id}", "管理 ${source.name}", "重新扫描 / 移除", action = TvAction.ManageSource(source))))
                    ) })
            }
            is TvScreen.Folder -> {
                val entries = repo.browse(s.sourceId, s.path).filter { it.isDirectory || it.playable || app.freefuse.library.parsing.FilenameParser.isVideoFile(it.name) }
                Built(entries.map { e -> TvRow(e.path, null, TvRowStyle.SETTING, listOf(TvItem(e.path, e.name,
                    if (e.isDirectory) "文件夹" else e.sizeBytes?.let { app.freefuse.design.formatBytes(it) } ?: "视频",
                    action = if (e.isDirectory) TvAction.Folder(s.sourceId, e.path, e.name) else TvAction.File(s.sourceId, e.path)))) }, TvHeader(s.title, meta = s.path))
            }
            TvScreen.Tab(TvTab.SETTINGS) -> Built(settingsRows())
            TvScreen.Tab(TvTab.HOME) -> {
                val h = repo.home()
                Built(buildList {
                    if (h.continueWatching.isNotEmpty()) add(TvRow("cw", "继续观看", TvRowStyle.LANDSCAPE, h.continueWatching.map(::continueItem)))
                    if (h.watchlist.isNotEmpty()) add(TvRow("wl", "稍后观看", TvRowStyle.POSTER, h.watchlist.map(::movieItem)))
                    if (h.recentMovies.isNotEmpty()) add(TvRow("rm", "最近添加的电影", TvRowStyle.POSTER, h.recentMovies.map(::movieItem)))
                    if (h.recentSeries.isNotEmpty()) add(TvRow("rs", "最近更新的剧集", TvRowStyle.POSTER, h.recentSeries.map(::seriesItem)))
                    if (h.favorites.isNotEmpty()) add(TvRow("fav", "收藏", TvRowStyle.POSTER, h.favorites.map(::movieItem)))
                })
            }
            TvScreen.Tab(TvTab.MOVIES) -> Built(grid(repo.movies().map(::movieItem), "mv"))
            TvScreen.Tab(TvTab.SHOWS) -> Built(grid(repo.series().map(::seriesItem), "tv"))
            TvScreen.Tab(TvTab.WATCHLIST) -> Built(grid(repo.movies(MovieQuery.Watchlist).map(::movieItem), "wl"))
            TvScreen.Tab(TvTab.FAVORITES) -> Built(grid(repo.movies(MovieQuery.Favorites).map(::movieItem), "fav"))
            is TvScreen.Tab -> Built(emptyList())
            is TvScreen.Movie -> movie(s.id)
            is TvScreen.Series -> series(s.id)
        }
    }

    private fun keyboardRow(): TvRow {
        val keys = mutableListOf(TvItem("k-voice", "语音", icon = TvIcon.MIC, action = TvAction.Voice))
        "abcdefghijklmnopqrstuvwxyz0123456789".forEach { c -> keys += TvItem("k-$c", c.toString(), action = TvAction.Key(c.toString())) }
        keys += TvItem("k-space", "空格", icon = TvIcon.SPACE, action = TvAction.Key(" "))
        keys += TvItem("k-del", "删除", icon = TvIcon.DELETE, action = TvAction.Backspace)
        keys += TvItem("k-clear", "清空", icon = TvIcon.CLEAR, action = TvAction.ClearQuery)
        return TvRow("keys", null, TvRowStyle.KEYS, keys)
    }

    private fun settingsRows(): List<TvRow> {
        val p = model.prefs
        fun row(id: String, title: String, value: String, action: TvAction) =
            TvRow("set-$id", null, TvRowStyle.SETTING, listOf(TvItem(id, title, value, action = action)))
        return listOf(
            row("scope", "资料库范围", if (model.sourceScope == null) "全部来源" else "已选择来源", TvAction.Scope),
            row("metadata", "元数据与插图", "NFO / TVmaze / TMDB", TvAction.Metadata),
            row("ratings", "显示外部评分", if (p.display.showRatings) "开" else "关", TvAction.Setting("ratings")),
            row("spoilers", "防剧透（隐藏未看剧集简介）", if (p.display.spoilerProtection) "开" else "关", TvAction.Setting("spoilers")),
            row("watched", "显示已观看标记", if (p.display.watchedIndicators) "开" else "关", TvAction.Setting("watched")),
            row("resume", "打开看过一半的视频", if (p.resumeAutomatically) "自动继续" else "从头播放", TvAction.Setting("resume")),
            row("remote", "遥控器", "方向键 / OK / 返回 / 菜单 / 语音键", TvAction.None),
        )
    }

    private fun applySetting(id: String) {
        val p = model.prefs
        val d = p.display
        model.prefs = when (id) {
            "ratings" -> p.copy(display = d.copy(showRatings = !d.showRatings))
            "spoilers" -> p.copy(display = d.copy(spoilerProtection = !d.spoilerProtection))
            "watched" -> p.copy(display = d.copy(watchedIndicators = !d.watchedIndicators))
            "resume" -> p.copy(resumeAutomatically = !p.resumeAutomatically)
            else -> p
        }
    }

    private fun continueItem(c: ContinueItem) = TvItem(
        id = "cw-${c.ref}", title = c.title, subtitle = c.subtitle, image = c.imageUrl ?: c.backdropUrl, backdrop = c.backdropUrl,
        logo = c.logoUrl, overview = c.overview, meta = if (c.isUpNext) "下一集" else c.subtitle,
        progress = if (c.isUpNext) null else c.progress, action = TvAction.Play(c.ref),
    )

    private fun movieItem(m: MovieItem) = TvItem(
        id = "m${m.id}", title = m.title, subtitle = m.year?.toString(), image = m.posterUrl, backdrop = m.backdropUrl, logo = m.logoUrl,
        overview = m.overview, meta = listOfNotNull(m.year?.toString(), formatRuntime(m.runtimeMinutes)).joinToString(" · "),
        progress = m.progress, dimmed = m.offline, action = TvAction.OpenMovie(m.id),
    )

    private fun seriesItem(s: SeriesItem) = TvItem(
        id = "s${s.id}", title = s.title, subtitle = "${s.episodeCount} 集", image = s.posterUrl, backdrop = s.backdropUrl, logo = s.logoUrl,
        overview = s.overview, meta = listOfNotNull(s.year?.toString(), "${s.episodeCount} 集").joinToString(" · "),
        action = TvAction.OpenSeries(s.id),
    )

    private fun grid(items: List<TvItem>, id: String, columns: Int = 6): List<TvRow> =
        items.chunked(columns).mapIndexed { i, chunk -> TvRow("$id-$i", null, TvRowStyle.POSTER, chunk) }

    private suspend fun movie(id: Long): Built {
        val d = model.repo.movie(id) ?: return Built(emptyList())
        val m = d.movie
        val resume = m.positionSeconds?.takeIf { !m.watched && it > 5 }
        val buttons = mutableListOf(TvItem("play", resume?.let { "继续播放 ${formatTime(it)}" } ?: "播放", icon = TvIcon.PLAY, action = TvAction.Play(m.ref)))
        if (resume != null) buttons += TvItem("restart", "从头播放", icon = TvIcon.RESTART, action = TvAction.Play(m.ref, fromStart = true))
        buttons += toggles(m.ref, m.watched, m.watchlisted, m.favorite, m.trailerUrl != null)
        val rows = mutableListOf(TvRow("buttons", null, TvRowStyle.BUTTONS, buttons))
        if (d.cast.isNotEmpty()) rows += castRow(d.cast)
        if (d.similar.isNotEmpty()) rows += TvRow("similar", "更多类似影片", TvRowStyle.POSTER, d.similar.map(::movieItem))
        val header = TvHeader(
            m.title, m.logoUrl, m.backdropUrl, null,
            listOfNotNull(m.year?.toString(), formatRuntime(m.runtimeMinutes), m.genres.take(3).joinToString("、").ifEmpty { null },
                m.resolution, m.hdr).joinToString("  ·  "),
            m.overview, if (model.prefs.display.showRatings) m.ratings else emptyList(),
        )
        return Built(rows, header)
    }

    private suspend fun series(id: Long): Built {
        val d = model.repo.seriesDetail(id) ?: return Built(emptyList())
        val s = d.series
        val next = d.nextUp
        val season = seasonOverride[id] ?: next?.season ?: d.seasons.firstOrNull()?.number ?: 1
        val resume = next?.positionSeconds?.takeIf { it > 5 && !next.watched }
        val buttons = mutableListOf<TvItem>()
        if (next != null) {
            buttons += TvItem("play", resume?.let { "继续播放 ${next.code} · ${formatTime(it)}" } ?: "播放 ${next.code}", icon = TvIcon.PLAY, action = TvAction.Play(next.ref))
            if (resume != null) buttons += TvItem("restart", "从头播放", icon = TvIcon.RESTART, action = TvAction.Play(next.ref, fromStart = true))
        }
        buttons += toggles(s.ref, s.watched, s.watchlisted, s.favorite, false)
        val rows = mutableListOf(TvRow("buttons", null, TvRowStyle.BUTTONS, buttons))
        rows += TvRow("seasons", null, TvRowStyle.PILLS, d.seasons.map {
            TvItem("season-${it.number}", it.displayName, selected = it.number == season, action = TvAction.Season(id, it.number))
        })
        val episodes = model.repo.episodes(id, season)
        val spoil = model.prefs.display.spoilerProtection
        rows += TvRow("episodes-$season", null, TvRowStyle.LANDSCAPE, episodes.map { e ->
            TvItem(
                "e${e.id}", "${e.number}. ${e.displayTitle}", formatRuntime(e.runtimeMinutes), e.stillUrl, s.backdropUrl,
                overview = if (spoil && !e.watched) "简介已隐藏（防剧透）" else e.overview, progress = e.progress,
                dimmed = e.offline, action = if (e.offline) TvAction.None else TvAction.Play(e.ref),
            )
        })
        if (d.cast.isNotEmpty()) rows += castRow(d.cast)
        val header = TvHeader(
            s.title, s.logoUrl, s.backdropUrl, next?.let { "S${it.season} • E${it.number} - ${it.displayTitle}" },
            listOfNotNull(s.year?.toString(), "${d.seasons.size} 季", s.genres.take(2).joinToString("、").ifEmpty { null }).joinToString("  ·  "),
            if (spoil && next != null && !next.watched && resume == null) s.overview else next?.overview ?: s.overview,
            if (model.prefs.display.showRatings) s.ratings else emptyList(),
        )
        val hint = episodes.indexOfFirst { it.id == next?.id }
        return Built(rows, header, if (hint >= 0) mapOf("episodes-$season" to hint) else emptyMap())
    }

    private fun toggles(ref: MediaRef, watched: Boolean, watchlisted: Boolean, favorite: Boolean, trailer: Boolean) = buildList {
        add(TvItem("watched", if (watched) "已观看" else "标为已观看", icon = TvIcon.WATCHED, selected = watched, action = TvAction.Watched(ref, !watched)))
        add(TvItem("watchlist", if (watchlisted) "已在稍后观看" else "稍后观看", icon = if (watchlisted) TvIcon.BOOKMARK_ON else TvIcon.BOOKMARK,
            selected = watchlisted, action = TvAction.Watchlist(ref, !watchlisted)))
        if (trailer) add(TvItem("trailer", "预告片", icon = TvIcon.TRAILER))
        add(TvItem("favorite", if (favorite) "已收藏" else "收藏", icon = if (favorite) TvIcon.STAR_ON else TvIcon.STAR, selected = favorite,
            action = TvAction.Favorite(ref, !favorite)))
    }

    private fun castRow(cast: List<CastEntry>) = TvRow("cast", "演职人员", TvRowStyle.POSTER, cast.take(20).map {
        TvItem("p-${it.name}-${it.role}", it.name, if (it.role == "director") "导演" else it.character, it.photoUrl)
    })
}
