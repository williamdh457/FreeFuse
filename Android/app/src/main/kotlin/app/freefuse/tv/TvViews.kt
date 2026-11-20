package app.freefuse.tv

import android.view.KeyEvent as AndroidKeyEvent
import android.app.Activity
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.outlined.Backspace
import androidx.compose.material.icons.filled.Bookmark
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.outlined.BookmarkBorder
import androidx.compose.material.icons.outlined.Clear
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material.icons.outlined.Replay
import androidx.compose.material.icons.outlined.Search
import androidx.compose.material.icons.outlined.Settings
import androidx.compose.material.icons.outlined.SpaceBar
import androidx.compose.material.icons.outlined.StarOutline
import androidx.compose.material.icons.outlined.Theaters
import androidx.compose.material.icons.outlined.Visibility
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.nativeKeyCode
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.key.utf16CodePoint
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.freefuse.design.Artwork
import app.freefuse.design.FF
import app.freefuse.design.HeroTitle
import app.freefuse.design.ProgressStrip
import app.freefuse.design.RatingChip
import app.freefuse.nav.AppModel
import kotlinx.coroutines.delay

/**
 * Ten-foot UI, laid out like TVRootView: dark full-bleed artwork of the focused item, title/logo + facts +
 * overview in the upper half, big shelves below with a lifted focus card. All metrics are the Mac's
 * 1920-wide values multiplied by [s].
 */
@Composable
fun TvRoot(model: AppModel) {
    val scope = rememberCoroutineScope()
    val tv = remember { TvState(model, scope) }
    val activity = LocalContext.current as? Activity
    val focus = remember { FocusRequester() }
    var lastInput by remember { mutableLongStateOf(System.currentTimeMillis()) }
    var dreaming by remember { androidx.compose.runtime.mutableStateOf(false) }
    val voice = rememberVoiceInput { text -> tv.updateQuery(text) }

    LaunchedEffect(tv.modal) { if (!tv.modal) focus.requestFocus() }
    val revision by model.repo.revision.collectAsState()
    LaunchedEffect(revision) { if (revision > 0) tv.reload(restoreFocus = true) }
    LaunchedEffect(tv.voiceRequested) { if (tv.voiceRequested > 0) voice.start() }
    // Aerial-style screensaver after 5 idle minutes (the system DreamService covers the rest).
    LaunchedEffect(lastInput) { delay(5 * 60_000L); dreaming = true }

    BoxWithConstraints(
        Modifier.fillMaxSize().background(Color.Black)
            .focusRequester(focus).focusable()
            .onPreviewKeyEvent { e ->
                if (tv.modal || model.message != null) return@onPreviewKeyEvent false
                lastInput = System.currentTimeMillis()
                if (dreaming) { if (e.type == KeyEventType.KeyUp) dreaming = false; return@onPreviewKeyEvent true }
                if (e.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                val key = when (e.key.nativeKeyCode) {
                    AndroidKeyEvent.KEYCODE_DPAD_UP -> RemoteKey.UP
                    AndroidKeyEvent.KEYCODE_DPAD_DOWN -> RemoteKey.DOWN
                    AndroidKeyEvent.KEYCODE_DPAD_LEFT -> RemoteKey.LEFT
                    AndroidKeyEvent.KEYCODE_DPAD_RIGHT -> RemoteKey.RIGHT
                    AndroidKeyEvent.KEYCODE_DPAD_CENTER, AndroidKeyEvent.KEYCODE_ENTER, AndroidKeyEvent.KEYCODE_NUMPAD_ENTER,
                    AndroidKeyEvent.KEYCODE_BUTTON_A -> RemoteKey.SELECT
                    AndroidKeyEvent.KEYCODE_MEDIA_PLAY_PAUSE, AndroidKeyEvent.KEYCODE_MEDIA_PLAY -> RemoteKey.PLAY_PAUSE
                    AndroidKeyEvent.KEYCODE_BACK, AndroidKeyEvent.KEYCODE_ESCAPE, AndroidKeyEvent.KEYCODE_BUTTON_B -> RemoteKey.BACK
                    AndroidKeyEvent.KEYCODE_MENU -> RemoteKey.MENU
                    AndroidKeyEvent.KEYCODE_SEARCH, AndroidKeyEvent.KEYCODE_VOICE_ASSIST -> RemoteKey.VOICE
                    AndroidKeyEvent.KEYCODE_DEL -> { if (tv.isSearch) tv.perform(TvAction.Backspace); return@onPreviewKeyEvent tv.isSearch }
                    else -> {
                        // Physical keyboard typing on the search screen.
                        val cp = e.utf16CodePoint
                        if (tv.isSearch && cp > 31 && !Character.isISOControl(cp)) { tv.updateQuery(tv.query + String(Character.toChars(cp))); return@onPreviewKeyEvent true }
                        return@onPreviewKeyEvent false
                    }
                }
                if (!tv.handle(key)) activity?.finish()
                true
            }
            .pointerInput(Unit) {
                awaitPointerEventScope { while (true) { val ev = awaitPointerEvent(); if (ev.type == PointerEventType.Move) lastInput = System.currentTimeMillis() } }
            },
    ) {
        val s = (maxWidth.value / 1920f).coerceAtLeast(0.3f)
        val screenHeight = maxHeight
        val tabScreen = tv.isTabScreen
        val backdrop = tv.header?.backdrop ?: tv.focusedItem?.backdrop
        TvBackground(backdrop, tv.focusedItem?.id ?: tv.header?.title)
        Column(Modifier.fillMaxSize()) {
            if (tabScreen) TvTabBar(tv, s, Modifier.padding(top = (34 * s).dp))
            Box(
                Modifier.fillMaxWidth().height(screenHeight * (if (tabScreen) 0.40f else 0.46f)).padding(horizontal = (90 * s).dp),
                contentAlignment = Alignment.BottomStart,
            ) { TvInfoPanel(tv, s, voice) }
            TvShelves(tv, s)
        }
        TvVoiceOverlay(voice, s)
        if (tv.addingSource) app.freefuse.mobile.AddSourceDialog(onDismiss = { tv.addingSource = false }) {
            tv.addingSource = false; tv.reload(restoreFocus = true)
        }
        tv.managingSource?.let { source -> app.freefuse.mobile.SourceActionsDialog(source) { tv.managingSource = null; tv.reload(restoreFocus = true) } }
        if (tv.choosingScope) app.freefuse.mobile.ScopeDialog(model) { tv.choosingScope = false }
        if (tv.editingMetadata) app.freefuse.mobile.MetadataDialog { tv.editingMetadata = false }
        model.message?.let { msg -> androidx.compose.material3.AlertDialog(onDismissRequest = { model.message = null },
            text = { Text(msg) }, confirmButton = { androidx.compose.material3.TextButton(onClick = { model.message = null }) { Text("确定") } }) }
        if (tv.loading && tv.rows.isEmpty()) CircularProgressIndicator(Modifier.align(Alignment.Center), color = Color.White)
        AnimatedVisibility(dreaming, enter = fadeIn(tween(1200)), exit = fadeOut(tween(400))) {
            AerialScreensaver(model, Modifier.fillMaxSize())
        }
    }
}

@Composable
private fun TvBackground(url: String?, key: String?) {
    Box(Modifier.fillMaxSize().background(Color(0xFF0F0F0F))) {
        Crossfade(url to key, animationSpec = tween(350), label = "bg") { (u, k) ->
            if (u != null) Artwork(u, k ?: "", Modifier.fillMaxSize(), placeholder = Icons.Outlined.Movie)
        }
        Box(
            Modifier.fillMaxSize().background(
                Brush.verticalGradient(0f to Color.Black.copy(alpha = 0.15f), 0.45f to Color.Black.copy(alpha = 0.55f), 0.75f to Color.Black.copy(alpha = 0.92f), 1f to Color.Black),
            ),
        )
        Box(Modifier.fillMaxSize().background(Brush.horizontalGradient(0f to Color.Black.copy(alpha = 0.75f), 0.5f to Color.Transparent)))
    }
}

@Composable
private fun TvTabBar(tv: TvState, s: Float, modifier: Modifier) {
    Box(modifier.fillMaxWidth(), contentAlignment = Alignment.Center) {
        Row(
            Modifier.clip(CircleShape).background(Color.White.copy(alpha = 0.12f)).padding((8 * s).dp),
            horizontalArrangement = Arrangement.spacedBy((10 * s).dp),
        ) {
            TvTab.entries.forEach { t ->
                val current = tv.tab == t
                val focused = tv.focusRow == -1 && current
                val scale by animateFloatAsState(if (focused) 1.06f else 1f, label = "tab")
                Row(
                    Modifier.scale(scale).clip(CircleShape)
                        .background(if (focused) Color.White else if (current) Color.White.copy(alpha = 0.16f) else Color.Transparent)
                        .pointerInput(t) { detectTapGestures { tv.select(t) } }
                        .padding(horizontal = (26 * s).dp, vertical = (10 * s).dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy((8 * s).dp),
                ) {
                    val fg = if (focused) Color.Black else Color.White.copy(alpha = if (current) 1f else 0.6f)
                    if (t == TvTab.SEARCH) Icon(Icons.Outlined.Search, null, tint = fg, modifier = Modifier.size((28 * s).dp))
                    if (t == TvTab.SETTINGS) Icon(Icons.Outlined.Settings, null, tint = fg, modifier = Modifier.size((28 * s).dp))
                    if (!t.iconOnly || current) Text(t.title, color = fg, fontSize = (26 * s).sp, fontWeight = if (current) FontWeight.SemiBold else FontWeight.Normal)
                }
            }
        }
    }
}

/** Upper half: logo or title, facts, overview, ratings — for the detail header or the focused shelf item. */
@Composable
private fun TvInfoPanel(tv: TvState, s: Float, voice: VoiceInputState) {
    val h = tv.header
    val item = tv.focusedItem
    Column(Modifier.padding(bottom = (24 * s).dp), verticalArrangement = Arrangement.spacedBy((12 * s).dp)) {
        when {
            tv.isSearch && tv.focusRow <= 0 -> {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy((16 * s).dp)) {
                    Icon(Icons.Outlined.Search, null, tint = Color.White.copy(alpha = 0.7f), modifier = Modifier.size((48 * s).dp))
                    Text(tv.query.ifEmpty { "电影、剧集名称" }, fontSize = (56 * s).sp, fontWeight = FontWeight.Bold, maxLines = 1,
                        color = Color.White.copy(alpha = if (tv.query.isEmpty()) 0.35f else 1f))
                    if (tv.query.isNotEmpty()) Box(Modifier.width((4 * s).dp).height((56 * s).dp).background(FF.Accent))
                }
                Text(if (voice.available) "按遥控器语音键说出片名，或用键盘直接输入。" else "用键盘输入片名（此设备没有语音识别服务）。",
                    fontSize = (20 * s).sp, color = Color.White.copy(alpha = 0.6f))
            }
            tv.screen == TvScreen.Tab(TvTab.SETTINGS) -> {
                Text("设置", fontSize = (64 * s).sp, fontWeight = FontWeight.ExtraBold, color = Color.White)
                Text("用遥控器上下选择，OK 切换。", fontSize = (22 * s).sp, color = Color.White.copy(alpha = 0.7f))
            }
            h != null -> {
                HeroTitle(h.title, h.logo, Modifier.widthIn(max = (560 * s).dp), fontSize = (64 * s).toInt())
                if (h.heading != null) Text(h.heading, fontSize = (30 * s).sp, fontWeight = FontWeight.Bold, color = Color.White)
                if (!h.meta.isNullOrEmpty()) Text(h.meta, fontSize = (22 * s).sp, color = Color.White.copy(alpha = 0.7f))
                if (h.overview != null) Text(h.overview, fontSize = (22 * s).sp, maxLines = 3, overflow = TextOverflow.Ellipsis,
                    color = Color.White.copy(alpha = 0.9f), modifier = Modifier.widthIn(max = (1100 * s).dp))
                if (h.ratings.isNotEmpty()) Row(horizontalArrangement = Arrangement.spacedBy((22 * s).dp)) {
                    h.ratings.forEach { RatingChip(it.source, it.value, scale = 1.3f * s * 2) }
                }
            }
            item != null -> {
                HeroTitle(item.title, item.logo, Modifier.widthIn(max = (900 * s).dp), fontSize = (64 * s).toInt())
                val sub = listOf(item.meta, item.subtitle).firstOrNull { !it.isNullOrEmpty() }
                if (sub != null) Text(sub, fontSize = (22 * s).sp, color = Color.White.copy(alpha = 0.7f))
                if (item.overview != null) Text(item.overview, fontSize = (22 * s).sp, maxLines = 3, overflow = TextOverflow.Ellipsis,
                    color = Color.White.copy(alpha = 0.9f), modifier = Modifier.widthIn(max = (1000 * s).dp))
            }
        }
    }
}

@Composable
private fun TvShelves(tv: TvState, s: Float) {
    val list = rememberLazyListState()
    LaunchedEffect(tv.focusRow, tv.rows) {
        val r = tv.focusRow
        if (r >= 0 && tv.rows.getOrNull(r)?.style != TvRowStyle.SETTING) list.animateScrollToItem(r)
        else if (r == -1 && tv.rows.isNotEmpty()) list.animateScrollToItem(0)
    }
    if (tv.rows.isEmpty() && !tv.loading && !tv.isSearch) {
        Text("这里还没有内容", fontSize = (26 * s).sp, color = Color.White.copy(alpha = 0.6f), modifier = Modifier.padding(start = (90 * s).dp))
    }
    LazyColumn(
        state = list, userScrollEnabled = false,
        contentPadding = PaddingValues(top = (20 * s).dp, bottom = (200 * s).dp),
    ) {
        itemsIndexed(tv.rows, key = { _, r -> r.id }) { r, row ->
            TvShelf(tv, row, r, s, Modifier.padding(bottom = if (row.style == TvRowStyle.SETTING) 0.dp else (34 * s).dp))
        }
    }
}

@Composable
private fun TvShelf(tv: TvState, row: TvRow, rowIndex: Int, s: Float, modifier: Modifier) {
    val state = rememberLazyListState()
    val focusedHere = tv.focusRow == rowIndex
    LaunchedEffect(focusedHere, tv.focusCol) {
        if (focusedHere && tv.focusCol in row.items.indices) {
            // Keep the focused card about 30% in from the left, like scrollTo(anchor: x 0.3).
            val target = (tv.focusCol - 1).coerceAtLeast(0)
            if (row.style == TvRowStyle.KEYS) state.animateScrollToItem((tv.focusCol - 8).coerceAtLeast(0)) else state.animateScrollToItem(target)
        }
    }
    Column(modifier, verticalArrangement = Arrangement.spacedBy((14 * s).dp)) {
        if (row.title != null) {
            Text(row.title, fontSize = (26 * s).sp, fontWeight = FontWeight.SemiBold, color = Color.White.copy(alpha = if (focusedHere) 1f else 0.7f),
                modifier = Modifier.padding(start = (90 * s).dp))
        }
        val spacing = when (row.style) {
            TvRowStyle.BUTTONS -> 18 * s; TvRowStyle.PILLS -> 12 * s; TvRowStyle.KEYS -> 6 * s; TvRowStyle.SETTING -> 0f; else -> 36 * s
        }
        LazyRow(
            state = state, userScrollEnabled = false,
            contentPadding = PaddingValues(horizontal = (90 * s).dp, vertical = ((if (row.style == TvRowStyle.SETTING) 5 else 22) * s).dp),
            horizontalArrangement = Arrangement.spacedBy(spacing.dp),
        ) {
            itemsIndexed(row.items, key = { _, it -> it.id }) { c, item ->
                val focused = focusedHere && tv.focusCol == c
                Box(
                    Modifier.pointerInput(rowIndex, c) {
                        detectTapGestures { tv.click(rowIndex, c) }
                    }.pointerInput(rowIndex, c) {
                        awaitPointerEventScope { while (true) { if (awaitPointerEvent().type == PointerEventType.Enter) tv.hover(rowIndex, c) } }
                    },
                ) { TvCardFor(row.style, item, focused, s) }
            }
        }
    }
}

@Composable
private fun TvCardFor(style: TvRowStyle, item: TvItem, focused: Boolean, s: Float) {
    when (style) {
        TvRowStyle.LANDSCAPE -> TvCard(item, focused, 440 * s, 9f / 16f, s)
        TvRowStyle.POSTER -> TvCard(item, focused, 230 * s, 1.5f, s)
        TvRowStyle.BUTTONS -> TvButton(item, focused, s)
        TvRowStyle.KEYS -> {
            val scale by animateFloatAsState(if (focused) 1.18f else 1f, label = "key")
            Box(
                Modifier.scale(scale).width(((if (item.icon == null) 46 else 70) * s).dp).height((56 * s).dp)
                    .clip(RoundedCornerShape((10 * s).dp)).background(if (focused) Color.White else Color.White.copy(alpha = 0.08f)),
                contentAlignment = Alignment.Center,
            ) {
                val fg = if (focused) Color.Black else Color.White.copy(alpha = 0.85f)
                val icon = item.icon?.vector()
                if (icon != null) Icon(icon, item.title, tint = fg, modifier = Modifier.size((28 * s).dp))
                else Text(item.title.uppercase(), color = fg, fontSize = (26 * s).sp, fontWeight = FontWeight.Medium)
            }
        }
        TvRowStyle.SETTING -> {
            val scale by animateFloatAsState(if (focused) 1.02f else 1f, label = "set")
            Row(
                Modifier.scale(scale).width((1100 * s).dp).height((66 * s).dp).clip(RoundedCornerShape((14 * s).dp))
                    .background(if (focused) Color.White else Color.White.copy(alpha = 0.08f)).padding(horizontal = (30 * s).dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                val fg = if (focused) Color.Black else Color.White
                Text(item.title, color = fg, fontSize = (26 * s).sp, fontWeight = FontWeight.Medium, modifier = Modifier.weight(1f))
                if (!item.subtitle.isNullOrEmpty()) Text(item.subtitle, color = fg.copy(alpha = 0.7f), fontSize = (24 * s).sp)
            }
        }
        TvRowStyle.PILLS -> {
            val scale by animateFloatAsState(if (focused) 1.08f else 1f, label = "pill")
            Text(
                item.title, fontSize = (24 * s).sp, fontWeight = if (item.selected) FontWeight.SemiBold else FontWeight.Normal,
                color = if (focused) Color.Black else Color.White.copy(alpha = if (item.selected) 1f else 0.65f),
                modifier = Modifier.scale(scale).clip(CircleShape)
                    .background(if (focused) Color.White else if (item.selected) Color.White.copy(alpha = 0.18f) else Color.Transparent)
                    .padding(horizontal = (24 * s).dp, vertical = (10 * s).dp),
            )
        }
    }
}

@Composable
private fun TvCard(item: TvItem, focused: Boolean, width: Float, aspect: Float, s: Float) {
    val scale by animateFloatAsState(if (focused) 1.12f else 1f, tween(180), label = "card")
    val lift by animateDpAsState(if (focused) (14 * s).dp else 0.dp, label = "lift")
    Column(Modifier.width(width.dp), verticalArrangement = Arrangement.spacedBy((10 * s).dp)) {
        Box(
            Modifier.width(width.dp).height((width * aspect).dp)
                .graphicsLayer { scaleX = scale; scaleY = scale; alpha = if (item.dimmed) 0.45f else 1f }
                .shadow(if (focused) (26 * s).dp else (8 * s).dp, RoundedCornerShape((14 * s).dp))
                .clip(RoundedCornerShape((14 * s).dp))
                .border((3 * s).dp, Color.White.copy(alpha = if (focused) 0.9f else 0f), RoundedCornerShape((14 * s).dp)),
        ) {
            Artwork(item.image, item.title, Modifier.matchParentSize())
            val p = item.progress
            if (p != null && p > 0.01 && p < 0.99) ProgressStrip(p, Modifier.align(Alignment.BottomCenter).padding(horizontal = (12 * s).dp, vertical = (10 * s).dp), height = (6 * s).dp)
        }
        Column(Modifier.offset(y = lift).graphicsLayer { alpha = if (focused) 1f else 0.75f }) {
            Text(item.title, fontSize = (20 * s).sp, fontWeight = FontWeight.SemiBold, color = Color.White, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (!item.subtitle.isNullOrEmpty()) Text(item.subtitle, fontSize = (17 * s).sp, color = Color.White.copy(alpha = 0.6f), maxLines = 1)
        }
    }
}

@Composable
private fun TvButton(item: TvItem, focused: Boolean, s: Float) {
    val primary = item.id == "play"
    val scale by animateFloatAsState(if (focused) 1.08f else 1f, label = "btn")
    Row(
        Modifier.scale(scale).shadow(if (focused) (14 * s).dp else 0.dp, CircleShape).clip(CircleShape)
            .background(if (focused) Color.White else Color.White.copy(alpha = 0.16f))
            .height((70 * s).dp).widthIn(min = (70 * s).dp)
            .padding(horizontal = (if (primary || focused) 30 * s else 0f).dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy((10 * s).dp, Alignment.CenterHorizontally),
    ) {
        val fg = if (focused) Color.Black else if (item.selected) FF.Accent else Color.White
        item.icon?.vector()?.let { Icon(it, null, tint = fg, modifier = Modifier.size((26 * s).dp)) }
        if (primary || focused) Text(item.title, color = fg, fontSize = (22 * s).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
    }
}

private fun TvIcon.vector(): ImageVector = when (this) {
    TvIcon.PLAY -> Icons.Filled.PlayArrow
    TvIcon.RESTART -> Icons.Outlined.Replay
    TvIcon.WATCHED -> Icons.Outlined.Visibility
    TvIcon.BOOKMARK -> Icons.Outlined.BookmarkBorder
    TvIcon.BOOKMARK_ON -> Icons.Filled.Bookmark
    TvIcon.STAR -> Icons.Outlined.StarOutline
    TvIcon.STAR_ON -> Icons.Filled.Star
    TvIcon.TRAILER -> Icons.Outlined.Theaters
    TvIcon.MIC -> Icons.Filled.Mic
    TvIcon.SPACE -> Icons.Outlined.SpaceBar
    TvIcon.DELETE -> Icons.AutoMirrored.Outlined.Backspace
    TvIcon.CLEAR -> Icons.Outlined.Clear
}

/** "正在聆听…" capsule while dictating (or the reason it cannot). */
@Composable
private fun TvVoiceOverlay(voice: VoiceInputState, s: Float) {
    Box(Modifier.fillMaxSize().padding(bottom = (60 * s).dp), contentAlignment = Alignment.BottomCenter) {
        AnimatedVisibility(voice.listening || voice.error != null, enter = fadeIn(), exit = fadeOut()) {
            val err = voice.error
            Row(
                Modifier.clip(CircleShape).background(if (err != null) Color(0x99FF3B30) else Color.White.copy(alpha = 0.16f))
                    .padding(horizontal = (34 * s).dp, vertical = (20 * s).dp),
                verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy((16 * s).dp),
            ) {
                if (err == null) Icon(Icons.Filled.Mic, null, tint = Color.White, modifier = Modifier.size((30 * s).dp))
                Column {
                    Text(err ?: voice.partial.ifEmpty { "正在聆听…" }, color = Color.White, fontSize = (28 * s).sp, fontWeight = FontWeight.SemiBold, maxLines = 1)
                    if (err == null) Text("说完会自动停止", color = Color.White.copy(alpha = 0.65f), fontSize = (18 * s).sp)
                }
            }
        }
    }
    LaunchedEffect(voice.error) { if (voice.error != null) { delay(4000); voice.dismissError() } }
}

