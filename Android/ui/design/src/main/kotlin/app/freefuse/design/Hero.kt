@file:OptIn(androidx.compose.foundation.ExperimentalFoundationApi::class)

package app.freefuse.design

import androidx.compose.animation.animateContentSize
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.blur
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import app.freefuse.model.Rating
import coil.compose.SubcomposeAsyncImage

/**
 * Infuse "PrePlayback" layout, the same arrangement as PrePlayHero in Common/Hero.swift:
 * a full-bleed backdrop dissolving into the page colour; a left column with the big title (or logo),
 * the progress-filled Play capsule and round action buttons; a right column with the heading,
 * facts + outlined badges, a two-line overview ("更多" only when truncated) and ratings.
 * On phones the two columns stack.
 */
@Composable
fun PrePlayHero(
    backdropUrl: String?,
    title: String,
    seed: String,
    modifier: Modifier = Modifier,
    washUrl: String? = null,
    logoUrl: String? = null,
    heading: String? = null,
    facts: List<String> = emptyList(),
    badges: List<String> = emptyList(),
    overview: String? = null,
    ratings: List<Rating> = emptyList(),
    playTitle: String = "播放",
    playDetail: String? = null,
    progress: Double? = null,
    restart: (() -> Unit)? = null,
    play: () -> Unit,
    buttons: @Composable RowScope.() -> Unit,
) {
    val spoiler = LocalDisplayPrefs.current.spoilerProtection
    val showRatings = LocalDisplayPrefs.current.showRatings
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val compact = maxWidth < 600.dp
        val heroHeight = if (compact) maxWidth * 1.15f else (maxWidth * 0.56f).coerceIn(460.dp, 760.dp)
        Box(Modifier.fillMaxWidth().height(heroHeight)) {
            if (backdropUrl != null) {
                Artwork(backdropUrl, seed, Modifier.fillMaxSize())
            } else {
                EmptyBackdrop(washUrl)
            }
            HeroFade()
            val info: @Composable () -> Unit = {
                Column(verticalArrangement = Arrangement.spacedBy(9.dp)) {
                    if (!heading.isNullOrEmpty()) Text(heading, style = MaterialTheme.typography.headlineMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    if (facts.isNotEmpty() || badges.isNotEmpty()) {
                        Row(horizontalArrangement = Arrangement.spacedBy(14.dp), verticalAlignment = Alignment.CenterVertically) {
                            facts.forEach { Text(it, fontSize = 14.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1) }
                            badges.forEach { TechBadge(it) }
                        }
                    }
                    if (!overview.isNullOrEmpty()) {
                        OverviewText(if (spoiler) "简介已隐藏（防剧透）" else overview, dim = spoiler)
                    }
                    if (showRatings && ratings.isNotEmpty()) {
                        Row(horizontalArrangement = Arrangement.spacedBy(18.dp), modifier = Modifier.padding(top = 2.dp)) {
                            ratings.forEach { RatingChip(it.source, it.value) }
                        }
                    }
                }
            }
            if (compact) {
                Column(
                    Modifier.align(Alignment.BottomStart).padding(horizontal = 20.dp, vertical = 18.dp),
                    verticalArrangement = Arrangement.spacedBy(14.dp),
                ) {
                    HeroTitle(title, logoUrl, Modifier.fillMaxWidth())
                    PlayCapsule(playTitle, playDetail, progress, restart, play, Modifier.fillMaxWidth())
                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp), content = buttons)
                    info()
                }
            } else {
                Row(
                    Modifier.align(Alignment.BottomStart).padding(horizontal = 44.dp, vertical = 26.dp),
                    horizontalArrangement = Arrangement.spacedBy(40.dp), verticalAlignment = Alignment.Bottom,
                ) {
                    Column(Modifier.width(280.dp), horizontalAlignment = Alignment.CenterHorizontally, verticalArrangement = Arrangement.spacedBy(14.dp)) {
                        HeroTitle(title, logoUrl, Modifier.fillMaxWidth())
                        PlayCapsule(playTitle, playDetail, progress, restart, play, Modifier.fillMaxWidth())
                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), content = buttons)
                    }
                    Box(Modifier.weight(1f).padding(bottom = 6.dp)) { info() }
                }
            }
        }
    }
}

/** No landscape art: a soft dark field tinted by the blurred poster (never a stretched portrait). */
@Composable
fun EmptyBackdrop(washUrl: String?) {
    Box(Modifier.fillMaxSize().background(Brush.verticalGradient(listOf(Color(0xFF292929), Color(0xFF4D4D4D))))) {
        if (washUrl != null) {
            SubcomposeAsyncImage(
                model = washUrl, contentDescription = null, contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize().blur(60.dp), alpha = 0.45f,
            )
        }
    }
}

/** Backdrop dissolve: clear at the top, the page colour under the text block. */
@Composable
fun HeroFade() {
    val bg = MaterialTheme.colorScheme.background
    Box(
        Modifier.fillMaxSize().background(
            Brush.verticalGradient(
                0f to Color.Transparent, 0.42f to Color.Transparent, 0.66f to bg.copy(alpha = 0.55f),
                0.84f to bg.copy(alpha = 0.92f), 1f to bg,
            ),
        ),
    )
    Box(Modifier.fillMaxSize().background(Brush.linearGradient(listOf(Color.Black.copy(alpha = 0.28f), Color.Transparent))))
}

/** Title logo with the big text title as the fallback. */
@Composable
fun HeroTitle(title: String, logoUrl: String?, modifier: Modifier = Modifier, fontSize: Int = 46) {
    var failed by remember(logoUrl) { mutableStateOf(logoUrl == null) }
    if (!failed) {
        SubcomposeAsyncImage(
            model = logoUrl, contentDescription = title, contentScale = ContentScale.Fit,
            modifier = modifier.heightIn(max = 120.dp),
            error = { failed = true },
        )
    } else {
        Text(
            title, fontSize = fontSize.sp, fontWeight = FontWeight.ExtraBold, letterSpacing = (-0.8).sp,
            color = Color.White, maxLines = 2, overflow = TextOverflow.Ellipsis, lineHeight = (fontSize * 1.05).sp,
            modifier = modifier,
        )
    }
}

/** Two-line overview; "更多" appears only when the text is actually truncated. */
@Composable
fun OverviewText(text: String, dim: Boolean = false, lines: Int = 2) {
    var expanded by rememberSaveable(text) { mutableStateOf(false) }
    var truncated by remember(text) { mutableStateOf(false) }
    Column(Modifier.animateContentSize()) {
        Text(
            text, fontSize = 14.sp, maxLines = if (expanded) Int.MAX_VALUE else lines, overflow = TextOverflow.Ellipsis,
            color = if (dim) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.onSurface,
            onTextLayout = { r: TextLayoutResult -> if (!expanded) truncated = r.hasVisualOverflow },
        )
        if (expanded || truncated) {
            Text(
                if (expanded) "收起" else "更多", fontSize = 11.sp, fontWeight = FontWeight.SemiBold,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                modifier = Modifier.clip(CircleShape).clickable { expanded = !expanded }.padding(vertical = 3.dp),
            )
        }
    }
}

/** Infuse's wide Play / Resume capsule: a light track filled up to the resume point. Long-press → 从头播放. */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun PlayCapsule(
    title: String,
    detail: String?,
    progress: Double?,
    restart: (() -> Unit)?,
    action: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    Box(
        modifier.height(50.dp).scale(pressScale(pressed)).shadow(5.dp, CircleShape).clip(CircleShape)
            .background(Color(0xFFC7C7C7).copy(alpha = 0.85f))
            .combinedClickable(interactionSource = source, indication = null, onClick = action, onLongClick = restart),
        contentAlignment = Alignment.Center,
    ) {
        val fill = progress?.coerceIn(0.06, 1.0)?.toFloat() ?: 1f
        Box(Modifier.align(Alignment.CenterStart).fillMaxWidth(fill).height(50.dp).background(Color.White))
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            if (detail == null) Icon(Icons.Filled.PlayArrow, null, tint = Color.Black, modifier = Modifier.size(20.dp))
            Text(title, color = Color.Black, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
            if (detail != null) Text(detail, color = Color.Black, fontSize = 16.sp)
        }
    }
}

/** Round frosted action button (watched / watchlist / trailer / favourite / versions). */
@Composable
fun GlassCircleButton(
    icon: ImageVector,
    contentDescription: String,
    modifier: Modifier = Modifier,
    active: Boolean = false,
    enabled: Boolean = true,
    size: Int = 48,
    onClick: () -> Unit,
) {
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    Box(
        modifier.size(size.dp).scale(pressScale(pressed)).shadow(4.dp, CircleShape).clip(CircleShape)
            .background(Color.White.copy(alpha = if (pressed) 0.75f else 0.6f))
            .border(0.8.dp, Brush.verticalGradient(listOf(Color.White.copy(alpha = 0.9f), Color.Black.copy(alpha = 0.12f))), CircleShape)
            .combinedClickable(interactionSource = source, indication = null, enabled = enabled, onClick = onClick),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            icon, contentDescription,
            tint = if (active) FF.Accent else Color.Black.copy(alpha = if (enabled) 0.82f else 0.35f),
            modifier = Modifier.size((size * 0.42f).dp),
        )
    }
}

/** 16:9 still helper for cards that need a fixed ratio. */
fun Modifier.landscape(): Modifier = this.aspectRatio(16f / 9f)
