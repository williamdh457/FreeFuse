package app.freefuse.mobile

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.material.icons.outlined.Add
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.getValue
import app.freefuse.FreeFuseApplication
import kotlinx.coroutines.flow.MutableStateFlow
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Cloud
import androidx.compose.material.icons.outlined.CloudOff
import androidx.compose.material.icons.outlined.Dns
import androidx.compose.material.icons.outlined.Folder
import androidx.compose.material.icons.outlined.Lan
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material.icons.outlined.PhoneAndroid
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.freefuse.design.Appearance
import app.freefuse.design.FF
import app.freefuse.design.PillPicker
import app.freefuse.design.formatBytes
import app.freefuse.library.parsing.FilenameParser
import app.freefuse.model.FileEntry
import app.freefuse.model.SourceInfo
import app.freefuse.model.SourceKind
import app.freefuse.nav.AppModel
import app.freefuse.nav.Page

fun sourceIcon(s: SourceInfo): ImageVector = when (s.kind) {
    SourceKind.LOCAL -> Icons.Outlined.PhoneAndroid
    SourceKind.SMB -> Icons.Outlined.Lan
    SourceKind.WEBDAV -> Icons.Outlined.Cloud
    SourceKind.JELLYFIN, SourceKind.EMBY, SourceKind.PLEX -> Icons.Outlined.Dns
}

/** Tile gradient per source type, as on the Mac Files page. */
private fun sourceGradient(kind: SourceKind): List<Color> = when (kind) {
    SourceKind.LOCAL -> listOf(Color(0xFF5B6B7A), Color(0xFF2E3742))
    SourceKind.SMB -> listOf(Color(0xFF3B82C4), Color(0xFF1D4A7A))
    SourceKind.WEBDAV -> listOf(Color(0xFF4AA88B), Color(0xFF1F5E4C))
    SourceKind.JELLYFIN -> listOf(Color(0xFF8E5BD8), Color(0xFF3F7FD8))
    SourceKind.EMBY -> listOf(Color(0xFF52B54B), Color(0xFF2A6E26))
    SourceKind.PLEX -> listOf(Color(0xFFE5A00D), Color(0xFF8A5A00))
}

private fun kindName(kind: SourceKind) = when (kind) {
    SourceKind.LOCAL -> "本地"; SourceKind.SMB -> "SMB"; SourceKind.WEBDAV -> "WebDAV"
    SourceKind.JELLYFIN -> "Jellyfin"; SourceKind.EMBY -> "Emby"; SourceKind.PLEX -> "Plex"
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun FilesScreen(model: AppModel, wide: Boolean) {
    val sources = rememberLoad(model, emptyList<SourceInfo>()) { model.repo.sources() }
    val store = FreeFuseApplication.instance.store
    val scanning by (store?.scanning ?: remember { MutableStateFlow(emptySet<String>()) }).collectAsState()
    val errors by (store?.lastError ?: remember { MutableStateFlow(emptyMap<String, String>()) }).collectAsState()
    var adding by remember { mutableStateOf(false) }
    var actions by remember { mutableStateOf<SourceInfo?>(null) }
    LazyVerticalGrid(
        GridCells.Adaptive(if (wide) 230.dp else 160.dp), Modifier.fillMaxSize(),
        contentPadding = PaddingValues(start = FF.PagePadding, end = FF.PagePadding, bottom = 30.dp),
        horizontalArrangement = Arrangement.spacedBy(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        item(span = { GridItemSpan(maxLineSpan) }) { PageTitle("文件", "${sources.size} 个来源") }
        items(sources, key = { it.id }) { s ->
            Box(
                Modifier.fillMaxWidth().aspectRatio(16f / 10f).clip(RoundedCornerShape(FF.CardRadius))
                    .background(Brush.linearGradient(sourceGradient(s.kind))).alpha(if (s.online) 1f else 0.5f)
                    .combinedClickable(onLongClick = { actions = s }) { model.push(Page.Folder(s.id, "/", s.name)) }.padding(14.dp),
            ) {
                Icon(sourceIcon(s), null, tint = Color.White.copy(alpha = 0.9f), modifier = Modifier.size(30.dp))
                if (s.id in scanning) CircularProgressIndicator(Modifier.align(Alignment.TopEnd).size(18.dp), color = Color.White, strokeWidth = 2.dp)
                else if (!s.online) Icon(Icons.Outlined.CloudOff, "离线", tint = Color.White, modifier = Modifier.align(Alignment.TopEnd).size(18.dp))
                Column(Modifier.align(Alignment.BottomStart)) {
                    Text(s.name, color = Color.White, fontWeight = FontWeight.Bold, fontSize = 16.sp, maxLines = 1)
                    val status = when {
                        s.id in scanning -> "正在更新资料库…"
                        !s.online -> "离线"
                        errors[s.id] != null -> errors[s.id]
                        else -> null
                    }
                    Text(listOfNotNull(kindName(s.kind), status).joinToString(" · "), color = Color.White.copy(alpha = 0.75f), fontSize = 12.sp, maxLines = 2)
                }
            }
        }
        item(key = "add") {
            Box(
                Modifier.fillMaxWidth().aspectRatio(16f / 10f).clip(RoundedCornerShape(FF.CardRadius))
                    .background(MaterialTheme.colorScheme.surfaceVariant).clickable { adding = true },
                contentAlignment = Alignment.Center,
            ) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Icon(Icons.Outlined.Add, null, tint = FF.Accent, modifier = Modifier.size(30.dp))
                    Text("添加来源", fontSize = 14.sp, modifier = Modifier.padding(top = 6.dp))
                }
            }
        }
    }
    if (adding) AddSourceDialog(onDismiss = { adding = false }) { adding = false; model.message = "已添加“${it.name}”，正在更新资料库" }
    actions?.let { SourceActionsDialog(it) { actions = null } }
}

/** Folder listing: directories and video files only (like the Mac Files browser). */
@Composable
fun FolderScreen(model: AppModel, page: Page.Folder) {
    val entries = rememberLoad(model, emptyList<FileEntry>(), page) {
        model.repo.browse(page.sourceId, page.path).filter { it.isDirectory || it.playable || FilenameParser.isVideoFile(it.name) }
    }
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 30.dp)) {
        item { PageTitle(page.title, page.path) }
        items(entries, key = { it.path }) { e ->
            Row(
                Modifier.fillMaxWidth().clickable {
                    if (e.isDirectory) model.push(Page.Folder(page.sourceId, e.path, e.name))
                    else model.playFile(page.sourceId, e.path)
                }.padding(horizontal = FF.PagePadding, vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(if (e.isDirectory) Icons.Outlined.Folder else Icons.Outlined.Movie, null, tint = FF.Accent, modifier = Modifier.size(22.dp))
                Column(Modifier.padding(start = 14.dp).weight(1f)) {
                    Text(e.name, fontSize = 15.sp, maxLines = 1)
                    if (!e.isDirectory && e.sizeBytes != null) Text(formatBytes(e.sizeBytes), fontSize = 12.sp, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (!e.isDirectory) Icon(Icons.Outlined.PlayCircle, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            HorizontalDivider(Modifier.padding(start = FF.PagePadding + 36.dp), color = MaterialTheme.colorScheme.outline)
        }
    }
}

@Composable
fun SettingsScreen(model: AppModel) {
    var metadata by remember { mutableStateOf(false) }
    if (metadata) MetadataDialog { metadata = false }
    val p = model.prefs
    val d = p.display
    LazyColumn(Modifier.fillMaxSize(), contentPadding = PaddingValues(bottom = 30.dp)) {
        item { PageTitle("设置") }
        item { Group("外观") }
        item {
            Row(Modifier.fillMaxWidth().padding(horizontal = FF.PagePadding, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("主题", Modifier.weight(1f), fontSize = 15.sp)
                PillPicker(listOf(Appearance.SYSTEM to "跟随系统", Appearance.DARK to "深色", Appearance.LIGHT to "浅色"), p.appearance,
                    { model.prefs = p.copy(appearance = it) })
            }
        }
        item { Toggle("显示海报标题", d.showPosterTitles) { model.prefs = p.copy(display = d.copy(showPosterTitles = it)) } }
        item { Toggle("已观看标记", d.watchedIndicators) { model.prefs = p.copy(display = d.copy(watchedIndicators = it)) } }
        item { Toggle("显示评分", d.showRatings) { model.prefs = p.copy(display = d.copy(showRatings = it)) } }
        item { Toggle("防剧透（隐藏未看剧集简介）", d.spoilerProtection) { model.prefs = p.copy(display = d.copy(spoilerProtection = it)) } }
        item { Group("资料库") }
        item { androidx.compose.material3.TextButton(onClick = { metadata = true }, modifier = Modifier.padding(horizontal = FF.PagePadding)) { Text("元数据与插图") } }
        item { Group("播放") }
        item { Toggle("自动从上次位置继续", p.resumeAutomatically) { model.prefs = p.copy(resumeAutomatically = it) } }
    }
}

@Composable
private fun Group(title: String) = Text(
    title, fontSize = 13.sp, fontWeight = FontWeight.SemiBold, color = MaterialTheme.colorScheme.onSurfaceVariant,
    modifier = Modifier.padding(start = FF.PagePadding, top = 18.dp, bottom = 4.dp),
)

@Composable
private fun Toggle(title: String, value: Boolean, set: (Boolean) -> Unit) {
    Row(
        Modifier.fillMaxWidth().clickable { set(!value) }.padding(horizontal = FF.PagePadding, vertical = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(title, Modifier.weight(1f), fontSize = 15.sp)
        Switch(value, set, colors = SwitchDefaults.colors(checkedTrackColor = FF.Accent))
    }
}
