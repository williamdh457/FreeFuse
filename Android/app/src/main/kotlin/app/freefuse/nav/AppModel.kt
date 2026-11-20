package app.freefuse.nav

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import androidx.lifecycle.viewModelScope
import app.freefuse.FreeFuseApplication
import app.freefuse.design.Appearance
import app.freefuse.design.DisplayPrefs
import app.freefuse.library.LibraryRepository
import app.freefuse.model.MediaRef
import app.freefuse.model.PlayRequest
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.collect

/** Sidebar destinations, same set as the Mac `Route` (Infuse: 主页 ▸ 精选/最近添加/类型/未观看/高分，资料库，文件). */
enum class Route(val title: String) {
    SEARCH("搜索"), HOME("主页"), PICKS("每日精选"), RECENTLY_ADDED("最近添加"), GENRES("类型"),
    UNWATCHED("未观看"), TOP_RATED("高分电影"),
    MOVIES("电影"), TV_SHOWS("电视节目"), COLLECTIONS("合集"), PLAYLISTS("播放列表"),
    FAVORITES("收藏"), WATCHLIST("稍后观看"), LIBRARY_STATUS("资料库"),
    FILES("文件"), DOWNLOADS("下载"), SETTINGS("设置"),
}

/** Pushed pages inside a destination (Mac `Page`). */
sealed interface Page {
    data class Movie(val id: Long) : Page
    data class Series(val id: Long) : Page
    data class Episode(val id: Long) : Page
    data class Genre(val name: String) : Page
    data class Folder(val sourceId: String, val path: String, val title: String) : Page
}

/** User preferences that the Mac keeps in Preferences.swift (subset needed by the UI shells). */
data class Prefs(
    val appearance: Appearance = Appearance.SYSTEM,
    val display: DisplayPrefs = DisplayPrefs(),
    /** "继续播放" vs "从头播放" default (TV 设置页的续播方式). */
    val resumeAutomatically: Boolean = true,
)

/**
 * Shared app state for phone, tablet and TV — the AppModel of the Mac app: current route, page stack,
 * refresh token, the player request and preferences.
 */
class AppModel : ViewModel() {
    val repo: LibraryRepository = FreeFuseApplication.instance.repository

    var route by mutableStateOf(Route.HOME)
        private set
    val stack = mutableStateListOf<Page>()
    var player by mutableStateOf<PlayRequest?>(null)
        private set
    var prefs by mutableStateOf(Prefs())
    var message by mutableStateOf<String?>(null)

    private val settings = FreeFuseApplication.instance.getSharedPreferences("freefuse", 0)
    var sourceScope by mutableStateOf(settings.getString("library.source", null)); private set
    var hideOffline by mutableStateOf(settings.getBoolean("library.hideOffline", false)); private set

    init {
        applyScope()
        viewModelScope.launch {
            repo.revision.collect {
                val selected = sourceScope
                if (selected != null && repo.sources().none { it.id == selected }) selectScope(null)
            }
        }
    }
    private fun applyScope() {
        FreeFuseApplication.instance.store?.filter = app.freefuse.data.Scope(sourceScope?.let { listOf(it) }, hideOffline)
    }
    fun selectScope(id: String?) {
        sourceScope = id
        settings.edit().apply { if (id == null) remove("library.source") else putString("library.source", id) }.apply()
        applyScope()
    }
    fun changeHideOffline(on: Boolean) { hideOffline = on; settings.edit().putBoolean("library.hideOffline", on).apply(); applyScope() }

    fun select(r: Route) { route = r; stack.clear() }
    fun push(p: Page) { stack.add(p) }
    fun pop(): Boolean = if (stack.isNotEmpty()) { stack.removeAt(stack.lastIndex); true } else false

    fun play(ref: MediaRef, fromStart: Boolean = false) = viewModelScope.launch {
        val req = runCatching { repo.playRequest(ref, fromStart || !prefs.resumeAutomatically) }
            .onFailure { message = it.message ?: "无法播放" }.getOrNull() ?: run {
                if (message == null) message = "所有来源都离线，暂时无法播放"; return@launch
            }
        player = req
    }

    fun playFile(sourceId: String, path: String) = viewModelScope.launch {
        runCatching { repo.playFile(sourceId, path) }.onSuccess { player = it }.onFailure { message = it.message ?: "无法播放" }
    }

    fun closePlayer() { player = null }
    /** Survives disposal of the player composition; closing must not cancel its last progress write. */
    fun finishPlayback(request: PlayRequest, position: Double, duration: Double, paused: Boolean) {
        viewModelScope.launch {
            runCatching {
                request.ref?.let { if (duration > 0) repo.saveProgress(it, position, duration) }
                repo.playbackEvent(request, app.freefuse.library.PlayerEvent.STOP, position, paused)
            }.onFailure { message = "播放记录保存失败" }
        }
        player = null
    }

    fun toggleWatched(ref: MediaRef, current: Boolean) = viewModelScope.launch { repo.setWatched(ref, !current) }
    fun toggleFavorite(ref: MediaRef, current: Boolean) = viewModelScope.launch { repo.setFavorite(ref, !current) }
    fun toggleWatchlist(ref: MediaRef, current: Boolean) = viewModelScope.launch { repo.setWatchlisted(ref, !current) }
}
