package app.freefuse.mobile

import androidx.activity.compose.BackHandler
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.ArrowBack
import androidx.compose.material.icons.automirrored.outlined.ListAlt
import androidx.compose.material.icons.outlined.Bookmark
import androidx.compose.material.icons.outlined.Category
import androidx.compose.material.icons.outlined.CloudOff
import androidx.compose.material.icons.outlined.Download
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.Home
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.Menu
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material.icons.outlined.NewReleases
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.Star
import androidx.compose.material.icons.outlined.StarOutline
import androidx.compose.material.icons.outlined.Storage
import androidx.compose.material.icons.outlined.Tv
import androidx.compose.material.icons.outlined.VideoLibrary
import androidx.compose.material.icons.outlined.VisibilityOff
import androidx.compose.material.icons.outlined.ViewCarousel
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.windowsizeclass.WindowSizeClass
import androidx.compose.material3.windowsizeclass.WindowWidthSizeClass
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.freefuse.design.FF
import app.freefuse.model.SourceInfo
import app.freefuse.nav.AppModel
import app.freefuse.nav.Page
import app.freefuse.nav.Route

/**
 * Phone + tablet shell. Tablet (≥ medium width) gets the Mac sidebar: 搜索 field on top, 主页 ▸ sub-rows,
 * 资料库 ▸, 文件 ▸ sources, settings at the bottom; phones get a bottom bar with the same top-level groups.
 */
@Composable
fun MobileRoot(model: AppModel, size: WindowSizeClass) {
    val wide = size.widthSizeClass != WindowWidthSizeClass.Compact
    val snackbar = remember { SnackbarHostState() }
    LaunchedEffect(model.message) {
        model.message?.let { snackbar.showSnackbar(it); model.message = null }
    }
    BackHandler(enabled = model.stack.isNotEmpty() || model.route != Route.HOME) {
        if (!model.pop()) model.select(Route.HOME)
    }
    if (wide) {
        var sidebar by rememberSaveable { mutableStateOf(true) }
        Box(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background)) {
            Row(Modifier.fillMaxSize()) {
                AnimatedVisibility(sidebar) { Sidebar(model) }
                Box(Modifier.weight(1f).fillMaxHeight()) {
                    Content(model, wide = true)
                    Icon(
                        Icons.Outlined.Menu, "侧边栏", tint = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.statusBarsPadding().padding(10.dp).size(36.dp).clip(CircleShape)
                            .clickable { sidebar = !sidebar }.padding(7.dp).alpha(if (model.stack.isEmpty()) 1f else 0f),
                    )
                }
            }
            SnackbarHost(snackbar, Modifier.align(Alignment.BottomCenter).safeDrawingPadding())
        }
    } else {
        Scaffold(
            containerColor = MaterialTheme.colorScheme.background,
            contentWindowInsets = WindowInsets(0),
            snackbarHost = { SnackbarHost(snackbar) },
            bottomBar = { if (model.stack.isEmpty()) BottomBar(model) },
        ) { pad ->
            Box(Modifier.padding(pad)) { Content(model, wide = false) }
        }
    }
}

@Composable
private fun BottomBar(model: AppModel) {
    val tabs = listOf(
        Triple(Route.HOME, "主页", Icons.Outlined.Home),
        Triple(Route.MOVIES, "电影", Icons.Outlined.Movie),
        Triple(Route.TV_SHOWS, "电视节目", Icons.Outlined.Tv),
        Triple(Route.FILES, "文件", Icons.Outlined.Folder),
        Triple(Route.SEARCH, "搜索", Icons.Outlined.Search),
    )
    NavigationBar(containerColor = MaterialTheme.colorScheme.surfaceContainer) {
        tabs.forEach { (route, label, icon) ->
            NavigationBarItem(
                selected = model.route == route || (route == Route.HOME && model.route.isHomeChild()),
                onClick = { model.select(route) }, icon = { Icon(icon, null) }, label = { Text(label, fontSize = 11.sp) },
                colors = NavigationBarItemDefaults.colors(selectedIconColor = FF.Accent, selectedTextColor = FF.Accent, indicatorColor = FF.Accent.copy(alpha = 0.12f)),
            )
        }
    }
}

private fun Route.isHomeChild() = this in setOf(Route.PICKS, Route.RECENTLY_ADDED, Route.GENRES, Route.UNWATCHED, Route.TOP_RATED, Route.SETTINGS)

@Composable
private fun Content(model: AppModel, wide: Boolean) {
    val page = model.stack.lastOrNull()
    Column(Modifier.fillMaxSize()) {
        if (page == null) LibraryScopeBar(model)
        Box(Modifier.weight(1f)) {
            AnimatedContent(page ?: model.route, transitionSpec = { fadeIn() togetherWith fadeOut() }, label = "page") { target ->
                when (target) {
                    is Page -> PageView(model, target, wide)
                    is Route -> RouteView(model, target, wide)
                    else -> Unit
                }
            }
        }
    }
}

@Composable
private fun PageView(model: AppModel, page: Page, wide: Boolean) {
    Box(Modifier.fillMaxSize()) {
        when (page) {
            is Page.Movie -> MovieDetailScreen(model, page.id)
            is Page.Series -> SeriesDetailScreen(model, page.id)
            is Page.Episode -> EpisodeDetailScreen(model, page.id)
            is Page.Genre -> MovieGridScreen(model, page.name, app.freefuse.library.MovieQuery.Genre(page.name), wide)
            is Page.Folder -> FolderScreen(model, page)
        }
        BackButton { model.pop() }
    }
}

@Composable
fun BackButton(onClick: () -> Unit) {
    Box(
        Modifier.statusBarsPadding().padding(12.dp).size(40.dp).clip(CircleShape)
            .background(MaterialTheme.colorScheme.surface.copy(alpha = 0.7f)).clickable(onClick = onClick),
        contentAlignment = Alignment.Center,
    ) { Icon(Icons.AutoMirrored.Outlined.ArrowBack, "返回", tint = MaterialTheme.colorScheme.onSurface) }
}

@Composable
private fun RouteView(model: AppModel, route: Route, wide: Boolean) {
    when (route) {
        Route.HOME -> HomeScreen(model, wide)
        Route.SEARCH -> SearchScreen(model, wide)
        Route.PICKS -> MovieGridScreen(model, route.title, app.freefuse.library.MovieQuery.All, wide, picks = true)
        Route.RECENTLY_ADDED -> MovieGridScreen(model, route.title, app.freefuse.library.MovieQuery.RecentlyAdded, wide)
        Route.UNWATCHED -> MovieGridScreen(model, route.title, app.freefuse.library.MovieQuery.Unwatched, wide)
        Route.TOP_RATED -> MovieGridScreen(model, route.title, app.freefuse.library.MovieQuery.TopRated, wide)
        Route.MOVIES -> MovieGridScreen(model, route.title, app.freefuse.library.MovieQuery.All, wide)
        Route.FAVORITES -> MovieGridScreen(model, route.title, app.freefuse.library.MovieQuery.Favorites, wide)
        Route.WATCHLIST -> MovieGridScreen(model, route.title, app.freefuse.library.MovieQuery.Watchlist, wide)
        Route.GENRES -> GenresScreen(model, wide)
        Route.TV_SHOWS -> ShowsScreen(model, wide)
        Route.FILES -> FilesScreen(model, wide)
        Route.SETTINGS -> SettingsScreen(model)
        Route.COLLECTIONS, Route.PLAYLISTS, Route.DOWNLOADS, Route.LIBRARY_STATUS -> ComingSoon(route.title)
    }
}

// ---- Tablet sidebar (FreeFuseApp.swift sidebar)

@Composable
private fun Sidebar(model: AppModel) {
    var homeOpen by rememberSaveable { mutableStateOf(true) }
    var libraryOpen by rememberSaveable { mutableStateOf(true) }
    var filesOpen by rememberSaveable { mutableStateOf(true) }
    val sources = rememberLoad(model, emptyList<SourceInfo>()) { model.repo.sources() }
    Column(
        Modifier.width(250.dp).fillMaxHeight().background(MaterialTheme.colorScheme.surfaceContainer)
            .statusBarsPadding().padding(vertical = 8.dp),
    ) {
        Row(
            Modifier.padding(horizontal = 12.dp, vertical = 6.dp).fillMaxWidth().clip(CircleShape)
                .background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.06f)).clickable { model.select(Route.SEARCH) }
                .padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Icon(Icons.Outlined.Search, null, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(16.dp))
            Text("搜索", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 13.sp, modifier = Modifier.padding(start = 8.dp))
        }
        Column(Modifier.weight(1f).verticalScroll(rememberScrollState()).padding(horizontal = 8.dp)) {
            Parent("主页", Icons.Outlined.Home, model, Route.HOME, homeOpen) { homeOpen = !homeOpen }
            if (homeOpen) {
                Child("每日精选", Icons.Outlined.ViewCarousel, model, Route.PICKS)
                Child("最近添加", Icons.Outlined.NewReleases, model, Route.RECENTLY_ADDED)
                Child("类型", Icons.Outlined.Category, model, Route.GENRES)
                Child("未观看", Icons.Outlined.VisibilityOff, model, Route.UNWATCHED)
                Child("高分电影", Icons.Outlined.StarOutline, model, Route.TOP_RATED)
            }
            Spacer(Modifier.height(6.dp))
            Parent("资料库", Icons.Outlined.Storage, model, Route.LIBRARY_STATUS, libraryOpen) { libraryOpen = !libraryOpen }
            if (libraryOpen) {
                Child("电影", Icons.Outlined.Movie, model, Route.MOVIES)
                Child("电视节目", Icons.Outlined.Tv, model, Route.TV_SHOWS)
                Child("合集", Icons.Outlined.VideoLibrary, model, Route.COLLECTIONS)
                Child("播放列表", Icons.AutoMirrored.Outlined.ListAlt, model, Route.PLAYLISTS)
                Child("收藏", Icons.Outlined.Star, model, Route.FAVORITES)
                Child("稍后观看", Icons.Outlined.Bookmark, model, Route.WATCHLIST)
            }
            Spacer(Modifier.height(6.dp))
            Parent("文件", Icons.Outlined.Folder, model, Route.FILES, filesOpen) { filesOpen = !filesOpen }
            if (filesOpen) {
                sources.forEach { s ->
                    Row(
                        Modifier.fillMaxWidth().padding(start = 16.dp).clip(RoundedCornerShape(7.dp))
                            .clickable { model.select(Route.FILES); model.push(Page.Folder(s.id, "/", s.name)) }
                            .padding(horizontal = 10.dp, vertical = 7.dp).alpha(if (s.online) 1f else 0.5f),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Icon(sourceIcon(s), null, tint = FF.Accent, modifier = Modifier.size(16.dp))
                        Text(s.name, fontSize = 13.sp, fontWeight = FontWeight.Medium, modifier = Modifier.padding(start = 10.dp).weight(1f))
                        if (!s.online) Icon(Icons.Outlined.CloudOff, "离线", tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(12.dp))
                    }
                }
                Child("下载", Icons.Outlined.Download, model, Route.DOWNLOADS)
            }
        }
        Row(Modifier.padding(horizontal = 12.dp, vertical = 6.dp)) {
            Icon(
                Icons.Outlined.Settings, "设置", tint = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.size(32.dp).clip(CircleShape).clickable { model.select(Route.SETTINGS) }.padding(6.dp),
            )
        }
    }
}

@Composable
private fun Parent(title: String, icon: ImageVector, model: AppModel, route: Route, open: Boolean, toggle: () -> Unit) {
    val rot by animateFloatAsState(if (open) 0f else -90f, label = "chev")
    SidebarRow(title, icon, model.route == route && model.stack.isEmpty(), bold = true, indent = 0, onClick = { model.select(route) }) {
        Icon(
            Icons.Outlined.KeyboardArrowDown, null, tint = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.size(22.dp).rotate(rot).clip(CircleShape).clickable(onClick = toggle).padding(2.dp),
        )
    }
}

@Composable
private fun Child(title: String, icon: ImageVector, model: AppModel, route: Route) =
    SidebarRow(title, icon, model.route == route, bold = false, indent = 16, onClick = { model.select(route) })

@Composable
private fun SidebarRow(title: String, icon: ImageVector, selected: Boolean, bold: Boolean, indent: Int, onClick: () -> Unit, trailing: @Composable () -> Unit = {}) {
    Row(
        Modifier.fillMaxWidth().padding(start = indent.dp).clip(RoundedCornerShape(7.dp))
            .background(if (selected) MaterialTheme.colorScheme.onSurface.copy(alpha = 0.09f) else androidx.compose.ui.graphics.Color.Transparent)
            .clickable(onClick = onClick).padding(horizontal = 10.dp, vertical = 7.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(icon, null, tint = FF.Accent, modifier = Modifier.size(16.dp))
        Text(title, fontSize = 13.sp, fontWeight = if (bold) FontWeight.SemiBold else FontWeight.Medium, modifier = Modifier.padding(start = 10.dp).weight(1f))
        trailing()
    }
}
