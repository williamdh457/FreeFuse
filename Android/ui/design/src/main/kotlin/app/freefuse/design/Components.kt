package app.freefuse.design

import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.outlined.CloudOff
import androidx.compose.material.icons.outlined.Movie
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ColorFilter
import androidx.compose.ui.graphics.ColorMatrix
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.SubcomposeAsyncImage

/**
 * Remote artwork with the Mac placeholder: a dark gradient tinted from the title, with a symbol.
 * Never stretches portrait art into landscape slots (callers pass the right URL or null).
 */
@Composable
fun Artwork(
    url: String?,
    seed: String,
    modifier: Modifier = Modifier,
    placeholder: ImageVector = Icons.Outlined.Movie,
    grayscale: Boolean = false,
    contentScale: ContentScale = ContentScale.Crop,
) {
    val filter = remember(grayscale) {
        if (grayscale) ColorFilter.colorMatrix(ColorMatrix().apply { setToSaturation(0f) }) else null
    }
    Box(modifier) {
        if (url.isNullOrEmpty()) {
            ArtPlaceholder(seed, placeholder)
        } else {
            SubcomposeAsyncImage(
                model = url, contentDescription = null, contentScale = contentScale,
                colorFilter = filter, modifier = Modifier.fillMaxSize(),
                // Slot content gets fixed constraints; wrap so the icon keeps its own size.
                loading = { Box(Modifier.fillMaxSize()) { ArtPlaceholder(seed, placeholder) } },
                error = { Box(Modifier.fillMaxSize()) { ArtPlaceholder(seed, placeholder) } },
            )
        }
    }
}

@Composable
private fun BoxScope.ArtPlaceholder(seed: String, icon: ImageVector) {
    val hue = ((seed.hashCode() and 0x7fffffff) % 360).toFloat()
    val top = Color.hsv(hue, 0.35f, 0.32f)
    val bottom = Color.hsv((hue + 30) % 360, 0.45f, 0.16f)
    Box(Modifier.matchParentSize().background(Brush.verticalGradient(listOf(top, bottom))))
    Icon(icon, null, tint = Color.White.copy(alpha = 0.35f), modifier = Modifier.align(Alignment.Center).size(34.dp))
}

/** Thin progress bar under a poster / still (Infuse orange). */
@Composable
fun ProgressStrip(progress: Double, modifier: Modifier = Modifier, height: Dp = 4.dp) {
    Box(modifier.fillMaxWidth().height(height).clip(CircleShape).background(Color.Black.copy(alpha = 0.45f))) {
        Box(
            Modifier.fillMaxWidth(progress.coerceIn(0.03, 1.0).toFloat()).height(height)
                .clip(CircleShape).background(FF.Accent),
        )
    }
}

/** Progress bar pinned inside the bottom edge of artwork (BottomProgress on the Mac). */
@Composable
fun BoxScope.BottomProgress(progress: Double?) {
    if (progress != null && progress > 0.01 && progress < 0.99) {
        ProgressStrip(progress, Modifier.align(Alignment.BottomCenter).padding(horizontal = 8.dp, vertical = 7.dp))
    }
}

/** Watched check / unwatched-count corner badge. */
@Composable
fun WatchBadge(watched: Boolean, unwatchedCount: Int? = null, modifier: Modifier = Modifier) {
    if (watched) {
        Box(modifier.padding(6.dp).size(20.dp).clip(CircleShape).background(Color.White), contentAlignment = Alignment.Center) {
            Icon(Icons.Filled.CheckCircle, null, tint = FF.Accent, modifier = Modifier.size(20.dp))
        }
    } else if (unwatchedCount != null && unwatchedCount > 0) {
        Text(
            "$unwatchedCount", color = Color.White, fontSize = 11.sp, fontWeight = FontWeight.Bold,
            modifier = modifier.padding(6.dp).clip(CircleShape).background(FF.Accent).padding(horizontal = 6.dp, vertical = 1.dp),
        )
    }
}

/** Outlined spec badge ("4K", "HDR10", "Atmos"). */
@Composable
fun TechBadge(text: String, color: Color = MaterialTheme.colorScheme.onSurfaceVariant) {
    Text(
        text, fontSize = 10.sp, fontWeight = FontWeight.SemiBold, color = color, maxLines = 1,
        modifier = Modifier.border(1.dp, color, RoundedCornerShape(3.dp)).padding(horizontal = 5.dp, vertical = 1.dp),
    )
}

/** "离线" capsule for items whose only copies are unreachable. */
@Composable
fun OfflineBadge(modifier: Modifier = Modifier) {
    Row(
        modifier.padding(8.dp).clip(CircleShape).background(Color.Black.copy(alpha = 0.65f))
            .padding(horizontal = 7.dp, vertical = 3.dp),
        verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Icon(Icons.Outlined.CloudOff, null, tint = Color.White, modifier = Modifier.size(11.dp))
        Text("离线", color = Color.White, fontSize = 10.sp, fontWeight = FontWeight.Bold)
    }
}

/** Grays artwork out (Infuse keeps unavailable items in place, dimmed). */
fun Modifier.offline(offline: Boolean): Modifier = if (offline) this.alpha(0.55f) else this

/** Section title + orange "查看全部". */
@Composable
fun SectionHeader(title: String, modifier: Modifier = Modifier, trailing: String = "查看全部", action: (() -> Unit)? = null) {
    Row(modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(title, style = MaterialTheme.typography.titleLarge, modifier = Modifier.weight(1f))
        if (action != null) {
            Text(
                trailing, color = FF.Accent, fontSize = 13.sp, fontWeight = FontWeight.SemiBold,
                modifier = Modifier.clip(RoundedCornerShape(6.dp)).clickable(onClick = action).padding(4.dp),
            )
        }
    }
}

/** Pill segmented selector (season picker / 全部·已同步). */
@Composable
fun <T> PillPicker(options: List<Pair<T, String>>, selection: T?, onSelect: (T) -> Unit, modifier: Modifier = Modifier) {
    Row(
        modifier.clip(CircleShape).background(MaterialTheme.colorScheme.onSurface.copy(alpha = 0.07f)).padding(2.dp),
        horizontalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        for ((value, label) in options) {
            val on = value == selection
            Text(
                label, fontSize = 13.sp, fontWeight = if (on) FontWeight.SemiBold else FontWeight.Normal,
                color = if (on) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.clip(CircleShape)
                    .then(if (on) Modifier.background(MaterialTheme.colorScheme.surfaceContainer) else Modifier)
                    .clickable { onSelect(value) }.padding(horizontal = 14.dp, vertical = 5.dp),
            )
        }
    }
}

/** A drawn source mark (no third-party artwork bundled) + the score. */
@Composable
fun RatingChip(source: String, value: String, scale: Float = 1f) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy((6 * scale).dp)) {
        RatingMark(source, scale)
        Text(value, fontSize = (15 * scale).sp, fontWeight = FontWeight.Medium)
    }
}

@Composable
fun RatingMark(source: String, scale: Float = 1f) {
    @Composable
    fun tag(t: String, fg: Color, bg: Brush, size: Float) = Text(
        t, color = fg, fontSize = (size * scale).sp, fontWeight = FontWeight.Black, maxLines = 1,
        modifier = Modifier.clip(RoundedCornerShape(3.dp)).background(bg).padding(horizontal = 4.dp, vertical = 1.dp),
    )
    when (source.lowercase()) {
        "tmdb" -> tag("TMDB", Color.White, Brush.horizontalGradient(listOf(Color(0xFF90CEA1), Color(0xFF01B4E4))), 9f)
        "imdb" -> tag("IMDb", Color.Black, Brush.linearGradient(listOf(Color(0xFFF5C518), Color(0xFFF5C518))), 10.5f)
        "douban" -> tag("豆瓣", Color.White, Brush.linearGradient(listOf(Color(0xFF00B545), Color(0xFF00B545))), 10f)
        "rottentomatoes" -> Text("🍅", fontSize = (14 * scale).sp)
        "metacritic" -> tag("MC", Color.White, Brush.linearGradient(listOf(Color(0xFF333333), Color(0xFF333333))), 9.5f)
        "tvmaze" -> tag("TVMAZE", Color.White, Brush.linearGradient(listOf(Color(0xFF3D948C), Color(0xFF3D948C))), 8.5f)
        else -> Icon(Icons.Filled.Star, null, tint = FF.Accent, modifier = Modifier.size((13 * scale).dp))
    }
}

/** Scale-on-press feedback used where a hover state would be on the Mac. */
@Composable
fun pressScale(pressed: Boolean): Float {
    val s by animateFloatAsState(if (pressed) 0.97f else 1f, label = "press")
    return s
}

@Composable
fun EmptyState(icon: ImageVector, title: String, message: String, modifier: Modifier = Modifier, action: (@Composable () -> Unit)? = null) {
    Column(modifier.fillMaxWidth().padding(40.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(10.dp)) {
        Icon(icon, null, tint = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.size(52.dp))
        Text(title, style = MaterialTheme.typography.headlineMedium)
        Text(message, color = MaterialTheme.colorScheme.onSurfaceVariant, style = MaterialTheme.typography.bodyMedium,
            maxLines = 4, overflow = TextOverflow.Ellipsis)
        action?.invoke()
    }
}
