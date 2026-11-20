package app.freefuse.player

import androidx.annotation.OptIn
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.media3.common.C
import androidx.media3.common.Player
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.util.UnstableApi
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp

/** Uses Media3's actual tracks and support flags; unavailable tracks cannot be selected. */
@OptIn(UnstableApi::class)
@kotlin.OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
fun PlaybackOptions(player: Player, onDismiss: () -> Unit) {
    var revision by remember { mutableIntStateOf(0) }
    DisposableEffect(player) {
        val listener = object : Player.Listener { override fun onTracksChanged(tracks: androidx.media3.common.Tracks) { revision++ } }
        player.addListener(listener); onDispose { player.removeListener(listener) }
    }
    var speed by remember { mutableFloatStateOf(player.playbackParameters.speed) }
    val tracks = remember(revision) { player.currentTracks.groups }
    AlertDialog(onDismissRequest = onDismiss, title = { Text("播放选项") }, text = {
        LazyColumn(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            item { Text("播放速度") }
            item { FlowRow {
                listOf(0.5f, 1f, 1.25f, 1.5f, 2f).forEach { value ->
                    TextButton(onClick = { player.setPlaybackSpeed(value); speed = value }) { Text((if (speed == value) "✓" else "") + "${value}×") }
                }
            } }
            for (type in listOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_TEXT)) {
                item { Text(if (type == C.TRACK_TYPE_AUDIO) "音轨" else "字幕") }
                item { TextButton(onClick = {
                    player.trackSelectionParameters = player.trackSelectionParameters.buildUpon().clearOverridesOfType(type).setTrackTypeDisabled(type, false).build()
                    revision++
                }) { Text("自动选择") } }
                if (type == C.TRACK_TYPE_TEXT) item { TextButton(onClick = {
                    player.trackSelectionParameters = player.trackSelectionParameters.buildUpon().clearOverridesOfType(type).setTrackTypeDisabled(type, true).build()
                    revision++
                }) { Text(if (player.trackSelectionParameters.disabledTrackTypes.contains(type)) "✓ 关闭字幕" else "关闭字幕") } }
                tracks.filter { it.type == type }.forEach { group ->
                    for (index in 0 until group.length) {
                        val format = group.getTrackFormat(index)
                        val label = listOfNotNull(format.label, format.language, format.sampleMimeType?.substringAfter('/'),
                            format.channelCount.takeIf { it > 0 }?.let { "${it}ch" }).distinct().joinToString(" · ").ifEmpty { "轨道 ${index + 1}" }
                        item { TextButton(enabled = group.isTrackSupported(index), onClick = {
                            player.trackSelectionParameters = player.trackSelectionParameters.buildUpon().setTrackTypeDisabled(type, false)
                                .setOverrideForType(TrackSelectionOverride(group.mediaTrackGroup, index)).build()
                            revision++
                        }) { Text((if (group.isTrackSelected(index)) "✓ " else "") + label) } }
                    }
                }
            }
        }
    }, confirmButton = { TextButton(onClick = onDismiss) { Text("完成") } })
}
