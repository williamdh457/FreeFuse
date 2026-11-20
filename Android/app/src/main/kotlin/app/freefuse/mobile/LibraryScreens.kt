package app.freefuse.mobile

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Construction
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.freefuse.design.EmptyState
import app.freefuse.design.FF
import app.freefuse.design.LandscapeCard
import app.freefuse.design.PosterCard
import app.freefuse.design.Shelf
import app.freefuse.library.MovieQuery
import app.freefuse.model.ContinueItem
import app.freefuse.model.HomeData
import app.freefuse.model.MediaRef
import app.freefuse.model.MovieItem
import app.freefuse.model.SearchHit
import app.freefuse.model.SeriesItem
import app.freefuse.nav.AppModel
import app.freefuse.nav.Page
import app.freefuse.nav.Route
import kotlinx.coroutines.delay

/** Re-runs [load] whenever the library revision changes (AppModel.refreshToken on the Mac). */
@Composable
fun <T> rememberLoad(model: AppModel, initial: T, vararg keys: Any?, load: suspend () -> T): T {
    val rev by model.repo.revision.collectAsState()
    val value by produceState(initial, rev, *keys) {
        value = try { load() } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (e: Exception) {
            model.message = e.message ?: e.javaClass.simpleName; value
        }
    }
    return value
}

fun AppModel.open(ref: MediaRef) = when (ref) {
    is MediaRef.Movie -> push(Page.Movie(ref.id))
    is MediaRef.Series -> push(Page.Series(ref.id))
    is MediaRef.Episode -> push(Page.Episode(ref.id))
}

@Composable
fun PageTitle(title: String, subtitle: String? = null) {
    Column(Modifier.statusBarsPadding().padding(start = FF.PagePadding + 34.dp, end = FF.PagePadding, top = 14.dp, bottom = 8.dp)) {
        Text(title, fontSize = 28.sp, fontWeight = FontWeight.Bold)
        if (subtitle != null) Text(subtitle, fontSize = 13.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

// ---- 主页

@Composable
fun HomeScreen(model: AppModel, wide: Boolean) {
    val home = rememberLoad(model, null as HomeData?) { model.repo.home() }
    val heroWidth: Dp = if (wide) 380.dp else 300.dp
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 30.dp), verticalArrangement = Arrangement.spacedBy(30.dp)) {
        item { PageTitle("主页") }
        val h = home ?: return@LazyColumn
        if (h.isEmpty) item {
            EmptyState(Icons.Outlined.PlayCircle, "欢迎使用 FreeFuse", "添加本地文件夹、SMB、WebDAV，或连接 Plex / Emby / Jellyfin，影片会自动整理成海报墙。")
        }
        if (h.continueWatching.isNotEmpty()) item {
            // Infuse: the first row is untitled, with large landscape cards.
            Shelf(null) { items(h.continueWatching, key = { it.ref.toString() }) { ContinueCard(model, it, heroWidth) } }
        }
        movieShelf("最近添加的电影", h.recentMovies, model) { model.select(Route.RECENTLY_ADDED) }
        if (h.recentSeries.isNotEmpty()) item {
            Shelf("最近更新的剧集", onSeeAll = { model.select(Route.TV_SHOWS) }) {
                items(h.recentSeries, key = { it.id }) { SeriesTile(model, it) }
            }
        }
        movieShelf("每日精选", h.picks, model) { model.select(Route.PICKS) }
        movieShelf("未观看的电影", h.unwatched, model) { model.select(Route.UNWATCHED) }
        movieShelf("稍后观看", h.watchlist, model) { model.select(Route.WATCHLIST) }
        movieShelf("收藏", h.favorites, model) { model.select(Route.FAVORITES) }
    }
}

private fun androidx.compose.foundation.lazy.LazyListScope.movieShelf(title: String, list: List<MovieItem>, model: AppModel, seeAll: () -> Unit) {
    if (list.isEmpty()) return
    item(key = title) { Shelf(title, onSeeAll = seeAll) { items(list, key = { it.id }) { MovieTile(model, it) } } }
}

@Composable
fun ContinueCard(model: AppModel, item: ContinueItem, width: Dp) {
    LandscapeCard(
        title = item.title, imageUrl = item.imageUrl ?: item.backdropUrl, subtitle = item.subtitle,
        progress = item.progress, offline = item.offline, width = width,
        onTitleClick = { model.open(item.ref) },
    ) { model.play(item.ref) }
}

@Composable
fun MovieTile(model: AppModel, m: MovieItem, width: Dp? = FF.PosterWidth) =
    PosterCard(m.title, m.posterUrl, subtitle = m.year?.toString(), watched = m.watched, progress = m.progress,
        offline = m.offline, width = width) { model.push(Page.Movie(m.id)) }

@Composable
fun SeriesTile(model: AppModel, s: SeriesItem, width: Dp? = FF.PosterWidth) =
    PosterCard(s.title, s.posterUrl, subtitle = s.year?.toString(), watched = s.watched,
        unwatchedCount = s.unwatchedCount, offline = s.offline, width = width) { model.push(Page.Series(s.id)) }

// ---- Grids

private fun gridCells(wide: Boolean) = GridCells.Adaptive(if (wide) 150.dp else 104.dp)

@Composable
fun MovieGridScreen(model: AppModel, title: String, query: MovieQuery, wide: Boolean, picks: Boolean = false) {
    val list = rememberLoad(model, emptyList<MovieItem>(), query, picks) {
        if (picks) model.repo.home().picks else model.repo.movies(query)
    }
    LazyVerticalGrid(
        gridCells(wide), Modifier.fillMaxSize(),
        contentPadding = PaddingValues(start = FF.PagePadding, end = FF.PagePadding, bottom = 30.dp),
        horizontalArrangement = Arrangement.spacedBy(18.dp), verticalArrangement = Arrangement.spacedBy(20.dp),
    ) {
        item(span = { GridItemSpan(maxLineSpan) }) { Box(Modifier.padding(start = 0.dp)) { PageTitle(title, "${list.size} 部") } }
        items(list, key = { it.id }) { MovieTile(model, it, width = null) }
    }
}

@Composable
fun ShowsScreen(model: AppModel, wide: Boolean) {
    val list = rememberLoad(model, emptyList<SeriesItem>()) { model.repo.series() }
    LazyVerticalGrid(
        gridCells(wide), Modifier.fillMaxSize(),
        contentPadding = PaddingValues(start = FF.PagePadding, end = FF.PagePadding, bottom = 30.dp),
        horizontalArrangement = Arrangement.spacedBy(18.dp), verticalArrangement = Arrangement.spacedBy(20.dp),
    ) {
        item(span = { GridItemSpan(maxLineSpan) }) { PageTitle("电视节目", "${list.size} 部") }
        items(list, key = { it.id }) { SeriesTile(model, it, width = null) }
    }
}

@Composable
fun GenresScreen(model: AppModel, wide: Boolean) {
    val genres = rememberLoad(model, emptyList<String>()) { model.repo.genres() }
    LazyVerticalGrid(
        GridCells.Adaptive(if (wide) 220.dp else 150.dp), Modifier.fillMaxSize(),
        contentPadding = PaddingValues(start = FF.PagePadding, end = FF.PagePadding, bottom = 30.dp),
        horizontalArrangement = Arrangement.spacedBy(14.dp), verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        item(span = { GridItemSpan(maxLineSpan) }) { PageTitle("类型") }
        items(genres) { g ->
            val hue = ((g.hashCode() and 0x7fffffff) % 360).toFloat()
            Box(
                Modifier.fillMaxWidth().aspectRatio(16f / 9f).clip(RoundedCornerShape(FF.CardRadius))
                    .background(Brush.linearGradient(listOf(Color.hsv(hue, 0.55f, 0.55f), Color.hsv((hue + 40) % 360, 0.6f, 0.3f))))
                    .clickable { model.push(Page.Genre(g)) },
                contentAlignment = Alignment.BottomStart,
            ) { Text(g, color = Color.White, fontSize = 18.sp, fontWeight = FontWeight.Bold, modifier = Modifier.padding(12.dp)) }
        }
    }
}

// ---- 搜索

@Composable
fun SearchScreen(model: AppModel, wide: Boolean) {
    var query by rememberSaveable { mutableStateOf("") }
    var debounced by remember { mutableStateOf("") }
    LaunchedEffect(query) { delay(250); debounced = query }   // same 0.25 s debounce as the TV search
    val hits = rememberLoad(model, emptyList<SearchHit>(), debounced) { model.repo.search(debounced) }
    val focus = remember { FocusRequester() }
    LaunchedEffect(Unit) { focus.requestFocus() }
    LazyVerticalGrid(
        gridCells(wide), Modifier.fillMaxSize(),
        contentPadding = PaddingValues(start = FF.PagePadding, end = FF.PagePadding, bottom = 30.dp),
        horizontalArrangement = Arrangement.spacedBy(18.dp), verticalArrangement = Arrangement.spacedBy(20.dp),
    ) {
        item(span = { GridItemSpan(maxLineSpan) }) {
            Column {
                PageTitle("搜索")
                Row(
                    Modifier.fillMaxWidth().clip(CircleShape).background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.07f))
                        .padding(horizontal = 14.dp, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Icon(Icons.Outlined.Search, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    Spacer(Modifier.padding(4.dp))
                    Box(Modifier.weight(1f)) {
                        if (query.isEmpty()) Text("电影、剧集名称", color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 16.sp)
                        BasicTextField(
                            query, { query = it }, singleLine = true,
                            textStyle = TextStyle(fontSize = 16.sp, color = MaterialTheme.colorScheme.onSurface),
                            cursorBrush = SolidColor(FF.Accent), modifier = Modifier.fillMaxWidth().focusRequester(focus),
                        )
                    }
                }
            }
        }
        if (debounced.isNotBlank() && hits.isEmpty()) item(span = { GridItemSpan(maxLineSpan) }) {
            Text("没有找到“$debounced”", color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(20.dp))
        }
        items(hits, key = { it.toString() }) { h ->
            when (h) {
                is SearchHit.Movie -> MovieTile(model, h.item, width = null)
                is SearchHit.Series -> SeriesTile(model, h.item, width = null)
            }
        }
    }
}

@Composable
fun ComingSoon(title: String) {
    Column(Modifier.fillMaxSize()) {
        PageTitle(title)
        EmptyState(Icons.Outlined.Construction, title, "这一页正在从 Mac 版移植。")
        Spacer(Modifier.height(1.dp))
    }
}
