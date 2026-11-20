package app.freefuse.player

import android.app.Activity
import android.view.KeyEvent as AndroidKeyEvent
import android.view.WindowManager
import androidx.activity.compose.BackHandler
import androidx.annotation.OptIn
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.focusable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.Forward10
import androidx.compose.material.icons.outlined.Replay10
import androidx.compose.material3.Icon
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.nativeKeyCode
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import app.freefuse.design.FF
import app.freefuse.design.formatTime
import app.freefuse.model.PlayRequest
import app.freefuse.nav.AppModel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import app.freefuse.FreeFuseApplication
import app.freefuse.library.PlayerEvent

/**
 * Full-screen player: Media3 ExoPlayer (MediaCodec hardware decoding; HDR/DV handed to the device)
 * with an Infuse-style HUD — title top-left, big centre transport, bottom scrubber with times.
 * Saves progress every 10 s and on close, same thresholds as the Mac (repository decides watched).
 * Remote: OK = play/pause, ←/→ = ∓10 s, Back = hide HUD then close.
 */
@OptIn(UnstableApi::class)
@Composable
fun PlayerHost(req: PlayRequest, model: AppModel, tv: Boolean) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val player = remember(req) {
        val http = dataSourceFactory(context, req, FreeFuseApplication.instance.store)
        ExoPlayer.Builder(context)
            .setRenderersFactory(DefaultRenderersFactory(context).setEnableDecoderFallback(true))
            .setMediaSourceFactory(DefaultMediaSourceFactory(context).setDataSourceFactory(http))
            .build().apply {
                trackSelectionParameters = trackSelectionParameters.buildUpon()
                    .setPreferredAudioLanguages("zh", "en").setPreferredTextLanguages("zh", "en")
                    .setSelectUndeterminedTextLanguage(false).build()
                setMediaItem(MediaItem.fromUri(req.url), (req.startSeconds * 1000).toLong())
                prepare(); playWhenReady = true
            }
    }
    var playing by remember { mutableStateOf(true) }
    var position by remember { mutableLongStateOf(0L) }
    var duration by remember { mutableLongStateOf(0L) }
    var hud by remember { mutableStateOf(true) }
    var hudToken by remember { mutableIntStateOf(0) }
    var scrub by remember { mutableFloatStateOf(-1f) }
    var options by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<String?>(null) }
    val focus = remember { FocusRequester() }

    fun save() {
        val ref = req.ref ?: return
        val d = player.duration
        if (d > 0) scope.launch { model.repo.saveProgress(ref, player.currentPosition / 1000.0, d / 1000.0) }
    }
    fun report(e: PlayerEvent) {
        val pos = player.currentPosition / 1000.0
        val paused = !player.isPlaying
        scope.launch { model.repo.playbackEvent(req, e, pos, paused) }
    }
    fun close() { model.finishPlayback(req, player.currentPosition / 1000.0, player.duration.coerceAtLeast(0) / 1000.0, !player.isPlaying) }
    fun poke() { hud = true; hudToken++ }

    DisposableEffect(player) {
        val l = object : Player.Listener {
            override fun onIsPlayingChanged(isPlaying: Boolean) { playing = isPlaying }
            override fun onPlayerError(e: PlaybackException) {
                error = "无法播放：${e.errorCodeName}" + if (req.alternatives.isNotEmpty()) "（可改用：${req.alternatives.joinToString("、")}）" else ""
            }
            override fun onPlaybackStateChanged(state: Int) { if (state == Player.STATE_ENDED) close() }
        }
        player.addListener(l)
        val window = (context as? Activity)?.window
        window?.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        onDispose { player.removeListener(l); player.release(); window?.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON) }
    }
    LaunchedEffect(player) {
        var ticks = 0
        while (true) {
            position = player.currentPosition; duration = player.duration.coerceAtLeast(0)
            if (ticks == 4) report(PlayerEvent.START)
            if (++ticks % 40 == 0) { save(); report(PlayerEvent.PROGRESS) }
            delay(250)
        }
    }
    LaunchedEffect(hudToken, playing) { if (playing) { delay(4000); hud = false } }
    LaunchedEffect(Unit) { focus.requestFocus() }
    BackHandler { if (hud && playing) hud = false else close() }

    Box(
        Modifier.fillMaxSize().background(Color.Black).focusRequester(focus).focusable()
            .onPreviewKeyEvent { e ->
                if (options) return@onPreviewKeyEvent false
                if (e.type != KeyEventType.KeyDown) return@onPreviewKeyEvent false
                when (e.key.nativeKeyCode) {
                    AndroidKeyEvent.KEYCODE_DPAD_CENTER, AndroidKeyEvent.KEYCODE_ENTER, AndroidKeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
                    AndroidKeyEvent.KEYCODE_SPACE -> { if (player.isPlaying) player.pause() else player.play(); poke(); true }
                    AndroidKeyEvent.KEYCODE_DPAD_LEFT, AndroidKeyEvent.KEYCODE_MEDIA_REWIND -> { player.seekBack(); poke(); true }
                    AndroidKeyEvent.KEYCODE_DPAD_RIGHT, AndroidKeyEvent.KEYCODE_MEDIA_FAST_FORWARD -> { player.seekForward(); poke(); true }
                    AndroidKeyEvent.KEYCODE_MENU -> { options = true; poke(); true }
                    AndroidKeyEvent.KEYCODE_DPAD_UP, AndroidKeyEvent.KEYCODE_DPAD_DOWN -> { poke(); true }
                    else -> false
                }
            }
            .pointerInput(Unit) { detectTapGestures(onTap = { if (hud) hud = false else poke() }, onDoubleTap = { o ->
                if (o.x < size.width / 2) player.seekBack() else player.seekForward(); poke()
            }) },
    ) {
        if (options) PlaybackOptions(player) { options = false; poke(); focus.requestFocus() }
        AndroidView(
            factory = { ctx -> PlayerView(ctx).apply { useController = false; resizeMode = AspectRatioFrameLayout.RESIZE_MODE_FIT; this.player = player } },
            modifier = Modifier.fillMaxSize(),
        )
        AnimatedVisibility(hud || error != null, enter = fadeIn(), exit = fadeOut()) {
            Box(Modifier.fillMaxSize()) {
                Box(Modifier.fillMaxSize().background(Brush.verticalGradient(0f to Color.Black.copy(alpha = 0.6f), 0.25f to Color.Transparent, 0.7f to Color.Transparent, 1f to Color.Black.copy(alpha = 0.75f))))
                Row(Modifier.fillMaxWidth().safeDrawingPadding().padding(20.dp), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text(req.title, color = Color.White, fontSize = if (tv) 26.sp else 20.sp, fontWeight = FontWeight.Bold, maxLines = 1)
                        req.subtitle?.let { Text(it, color = Color.White.copy(alpha = 0.7f), fontSize = 14.sp, maxLines = 1) }
                    }
                    if (!tv) HudButton(Icons.Outlined.Close, "关闭", 40) { close() }
                }
                Row(Modifier.align(Alignment.Center), horizontalArrangement = Arrangement.spacedBy(48.dp), verticalAlignment = Alignment.CenterVertically) {
                    HudButton(Icons.Outlined.Replay10, "后退 10 秒", 52) { player.seekBack(); poke() }
                    HudButton(if (playing) Icons.Filled.Pause else Icons.Filled.PlayArrow, if (playing) "暂停" else "播放", 76) {
                        if (player.isPlaying) player.pause() else player.play(); poke()
                    }
                    HudButton(Icons.Outlined.Forward10, "前进 10 秒", 52) { player.seekForward(); poke() }
                }
                Column(Modifier.align(Alignment.BottomCenter).fillMaxWidth().safeDrawingPadding().padding(horizontal = 24.dp, vertical = 16.dp)) {
                    if (error != null) Text(error!!, color = Color(0xFFFF6B5E), fontSize = 14.sp, modifier = Modifier.padding(bottom = 8.dp))
                    androidx.compose.material3.TextButton(onClick = { options = true; poke() }) { Text("音轨 · 字幕 · 倍速", color = Color.White) }
                    val frac = if (duration > 0) position.toFloat() / duration else 0f
                    Slider(
                        value = if (scrub >= 0) scrub else frac, onValueChange = { scrub = it; poke() },
                        onValueChangeFinished = { if (duration > 0) player.seekTo((scrub * duration).toLong()); scrub = -1f },
                        colors = SliderDefaults.colors(thumbColor = Color.White, activeTrackColor = FF.Accent, inactiveTrackColor = Color.White.copy(alpha = 0.3f)),
                    )
                    Row(Modifier.fillMaxWidth()) {
                        val shown = if (scrub >= 0) (scrub * duration).toLong() else position
                        Text(formatTime(shown / 1000.0), color = Color.White, fontSize = 13.sp, modifier = Modifier.weight(1f))
                        Text("-" + formatTime(((duration - shown).coerceAtLeast(0)) / 1000.0), color = Color.White.copy(alpha = 0.8f), fontSize = 13.sp)
                    }
                }
            }
        }
    }
}

@Composable
private fun HudButton(icon: ImageVector, label: String, size: Int, onClick: () -> Unit) {
    Box(
        Modifier.size(size.dp).clip(CircleShape).background(Color.White.copy(alpha = 0.14f))
            .clickable(interactionSource = remember { MutableInteractionSource() }, indication = null, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) { Icon(icon, label, tint = Color.White, modifier = Modifier.size((size * 0.55f).dp)) }
}
