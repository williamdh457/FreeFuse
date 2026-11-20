package app.freefuse.mobile

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Favorite
import androidx.compose.material.icons.outlined.BookmarkBorder
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.FavoriteBorder
import androidx.compose.material.icons.outlined.Layers
import androidx.compose.material.icons.outlined.Person
import androidx.compose.material.icons.outlined.Theaters
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.freefuse.design.Artwork
import app.freefuse.design.FF
import app.freefuse.design.GlassCircleButton
import app.freefuse.design.LandscapeCard
import app.freefuse.design.PillPicker
import app.freefuse.design.PrePlayHero
import app.freefuse.design.SectionHeader
import app.freefuse.design.Shelf
import app.freefuse.design.TechBadge
import app.freefuse.design.formatBytes
import app.freefuse.design.formatRemaining
import app.freefuse.design.formatRuntime
import app.freefuse.design.formatTime
import app.freefuse.model.CastEntry
import app.freefuse.model.EpisodeItem
import app.freefuse.model.MovieDetail
import app.freefuse.model.SeriesDetail
import app.freefuse.model.VersionInfo
import app.freefuse.nav.AppModel
import app.freefuse.nav.Page

/** Resume label: "继续播放" + "剩余 N 分钟" when there is a resume point (Infuse "Resume 00:00:37"). */
private fun playLabels(progress: Double?, position: Double?): Pair<String, String?> =
    if (progress != null && progress > 0.01) "继续播放" to (formatRemaining(position, progress) ?: position?.let(::formatTime))
    else "播放" to null

@Composable
fun MovieDetailScreen(model: AppModel, id: Long) {
    val detail = rememberLoad(model, null as MovieDetail?, id) { model.repo.movie(id) } ?: return
    val m = detail.movie
    val (playTitle, playDetail) = playLabels(m.progress, m.positionSeconds)
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 40.dp), verticalArrangement = Arrangement.spacedBy(28.dp)) {
        item {
            PrePlayHero(
                backdropUrl = m.backdropUrl, title = m.title, seed = m.title, washUrl = m.posterUrl, logoUrl = m.logoUrl,
                facts = listOfNotNull(m.year?.toString(), formatRuntime(m.runtimeMinutes), m.genres.take(2).joinToString(" · ").ifEmpty { null }),
                badges = listOfNotNull(m.resolution, m.hdr, detail.versions.firstOrNull()?.audio?.substringBefore(' ')),
                overview = m.overview, ratings = m.ratings, playTitle = playTitle, playDetail = playDetail, progress = m.progress,
                restart = { model.play(m.ref, fromStart = true) }, play = { model.play(m.ref) },
            ) {
                GlassCircleButton(if (m.watched) Icons.Filled.CheckCircle else Icons.Outlined.CheckCircle, "已观看", active = m.watched) { model.toggleWatched(m.ref, m.watched) }
                GlassCircleButton(if (m.watchlisted) Icons.Filled.Bookmark else Icons.Outlined.BookmarkBorder, "稍后观看", active = m.watchlisted) { model.toggleWatchlist(m.ref, m.watchlisted) }
                GlassCircleButton(Icons.Outlined.Theaters, "预告片", enabled = m.trailerUrl != null) { }
                GlassCircleButton(if (m.favorite) Icons.Filled.Favorite else Icons.Outlined.FavoriteBorder, "收藏", active = m.favorite) { model.toggleFavorite(m.ref, m.favorite) }
                if (detail.versions.size > 1) GlassCircleButton(Icons.Outlined.Layers, "版本") { }
            }
        }
        if (detail.cast.isNotEmpty()) item { CastShelf(detail.cast) }
        if (detail.versions.isNotEmpty()) item { VersionsSection(detail.versions) }
        if (detail.similar.isNotEmpty()) item {
            Shelf("更多类似影片") { items(detail.similar, key = { it.id }) { MovieTile(model, it) } }
        }
    }
}

@Composable
fun SeriesDetailScreen(model: AppModel, id: Long) {
    val detail = rememberLoad(model, null as SeriesDetail?, id) { model.repo.seriesDetail(id) } ?: return
    val s = detail.series
    val next = detail.nextUp
    var season by rememberSaveable(id) { mutableIntStateOf(next?.season ?: detail.seasons.firstOrNull()?.number ?: 1) }
    val episodes = rememberLoad(model, emptyList<EpisodeItem>(), id, season) { model.repo.episodes(id, season) }
    val (playTitle, playDetail) = playLabels(next?.progress, next?.positionSeconds)
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 40.dp), verticalArrangement = Arrangement.spacedBy(26.dp)) {
        item {
            PrePlayHero(
                backdropUrl = s.backdropUrl, title = s.title, seed = s.title, washUrl = s.posterUrl, logoUrl = s.logoUrl,
                heading = next?.let { "${it.code} · ${it.displayTitle}" },
                facts = listOfNotNull(s.year?.toString(), s.network, "${detail.seasons.size} 季", s.genres.take(2).joinToString(" · ").ifEmpty { null }),
                overview = next?.overview?.takeIf { next.progress != null } ?: s.overview, ratings = s.ratings,
                playTitle = if (next?.progress == null && next != null && s.watchedEpisodeCount > 0) "播放 ${next.code}" else playTitle,
                playDetail = playDetail, progress = next?.progress,
                restart = next?.let { { model.play(it.ref, fromStart = true) } }, play = { next?.let { model.play(it.ref) } },
            ) {
                GlassCircleButton(if (s.watched) Icons.Filled.CheckCircle else Icons.Outlined.CheckCircle, "已观看", active = s.watched) { model.toggleWatched(s.ref, s.watched) }
                GlassCircleButton(if (s.watchlisted) Icons.Filled.Bookmark else Icons.Outlined.BookmarkBorder, "稍后观看", active = s.watchlisted) { model.toggleWatchlist(s.ref, s.watchlisted) }
                GlassCircleButton(if (s.favorite) Icons.Filled.Favorite else Icons.Outlined.FavoriteBorder, "收藏", active = s.favorite) { model.toggleFavorite(s.ref, s.favorite) }
            }
        }
        item {
            Column(verticalArrangement = Arrangement.spacedBy(14.dp)) {
                if (detail.seasons.size > 1) {
                    PillPicker(detail.seasons.map { it.number to it.displayName }, season, { season = it }, Modifier.padding(horizontal = FF.PagePadding))
                } else {
                    SectionHeader(detail.seasons.firstOrNull()?.displayName ?: "剧集", Modifier.padding(horizontal = FF.PagePadding))
                }
                Shelf(null) {
                    items(episodes, key = { it.id }) { e ->
                        LandscapeCard(
                            title = "${e.number}. ${e.displayTitle}", imageUrl = e.stillUrl,
                            subtitle = listOfNotNull(formatRuntime(e.runtimeMinutes), e.airDate).joinToString(" · ").ifEmpty { null },
                            progress = e.progress, watched = e.watched, offline = e.offline,
                            onTitleClick = { model.push(Page.Episode(e.id)) },
                        ) { model.play(e.ref) }
                    }
                }
            }
        }
        if (detail.cast.isNotEmpty()) item { CastShelf(detail.cast) }
    }
}

@Composable
fun EpisodeDetailScreen(model: AppModel, id: Long) {
    val e = rememberLoad(model, null as EpisodeItem?, id) { model.repo.episode(id) } ?: return
    val (playTitle, playDetail) = playLabels(e.progress, e.positionSeconds)
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 40.dp)) {
        item {
            PrePlayHero(
                backdropUrl = e.stillUrl, title = e.seriesTitle, seed = e.seriesTitle, heading = "${e.code} · ${e.displayTitle}",
                facts = listOfNotNull(e.airDate, formatRuntime(e.runtimeMinutes)), overview = e.overview,
                playTitle = playTitle, playDetail = playDetail, progress = e.progress,
                restart = { model.play(e.ref, fromStart = true) }, play = { model.play(e.ref) },
            ) {
                GlassCircleButton(if (e.watched) Icons.Filled.CheckCircle else Icons.Outlined.CheckCircle, "已观看", active = e.watched) { model.toggleWatched(e.ref, e.watched) }
                GlassCircleButton(Icons.Outlined.Layers, "前往全部剧集") { model.pop(); model.push(Page.Series(e.seriesId)) }
            }
        }
    }
}

@Composable
private fun CastShelf(cast: List<CastEntry>) {
    Shelf("演职人员") {
        items(cast, key = { it.name + it.role }) { c ->
            Column(Modifier.width(96.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Artwork(c.photoUrl, c.name, Modifier.size(84.dp).clip(CircleShape), placeholder = Icons.Outlined.Person)
                Text(c.name, fontSize = 12.sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                Text(c.character ?: roleName(c.role), fontSize = 11.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
            }
        }
    }
}

private fun roleName(role: String) = when (role) {
    "director" -> "导演"; "writer" -> "编剧"; "producer" -> "制片"; else -> "演员"
}

/** File / version facts (Infuse shows these under the hero). */
@Composable
private fun VersionsSection(versions: List<VersionInfo>) {
    Column(Modifier.padding(horizontal = FF.PagePadding), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        SectionHeader(if (versions.size > 1) "版本（${versions.size}）" else "文件信息")
        versions.forEach { v ->
            Column(
                Modifier.fillMaxWidth().clip(RoundedCornerShape(FF.CardRadius))
                    .background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.05f)).padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(v.label, fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                    Text(v.sourceName, fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    if (!v.online) TechBadge("离线")
                }
                Text(v.fileName, fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    listOfNotNull(v.resolution, v.videoCodec, v.hdr, v.audio, formatBytes(v.sizeBytes).ifEmpty { null }).forEach { TechBadge(it) }
                }
            }
        }
        Box(Modifier.padding(top = 2.dp))
    }
}
