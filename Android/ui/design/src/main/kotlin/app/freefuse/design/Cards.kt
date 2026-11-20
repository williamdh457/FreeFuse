package app.freefuse.design

import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.PlayCircle
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/**
 * 2:3 poster card used across grids and shelves (PosterCard in Components.swift).
 * Tap opens; long-press is the context menu the Mac shows on right-click.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun PosterCard(
    title: String,
    posterUrl: String?,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    watched: Boolean = false,
    unwatchedCount: Int? = null,
    progress: Double? = null,
    offline: Boolean = false,
    width: Dp? = FF.PosterWidth,
    onLongClick: (() -> Unit)? = null,
    onClick: () -> Unit,
) {
    val prefs = LocalDisplayPrefs.current
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    Column(
        (if (width != null) modifier.width(width) else modifier.fillMaxWidth())
            .combinedClickable(interactionSource = source, indication = null, onClick = onClick, onLongClick = onLongClick),
        verticalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        Box(
            Modifier.fillMaxWidth().aspectRatio(2f / 3f).scale(pressScale(pressed))
                .shadow(5.dp, RoundedCornerShape(FF.CardRadius)).clip(RoundedCornerShape(FF.CardRadius)).offline(offline),
        ) {
            Artwork(posterUrl, title, Modifier.matchParentSize(), grayscale = offline)
            BottomProgress(progress)
            if (prefs.watchedIndicators) WatchBadge(watched, unwatchedCount, Modifier.align(Alignment.TopEnd))
            if (offline) OfflineBadge(Modifier.align(Alignment.TopStart))
        }
        if (prefs.showPosterTitles) {
            Text(title, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(top = 3.dp))
            if (subtitle != null) Text(subtitle, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
        }
    }
}

/**
 * 16:9 card: Continue Watching (big, untitled first row), episodes, server items.
 * Infuse: tapping the image plays, tapping the text opens details — both callbacks are exposed.
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun LandscapeCard(
    title: String,
    imageUrl: String?,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    progress: Double? = null,
    watched: Boolean = false,
    offline: Boolean = false,
    width: Dp? = FF.LandscapeWidth,
    showPlayGlyph: Boolean = false,
    onTitleClick: (() -> Unit)? = null,
    onLongClick: (() -> Unit)? = null,
    onClick: () -> Unit,
) {
    val prefs = LocalDisplayPrefs.current
    val source = remember { MutableInteractionSource() }
    val pressed by source.collectIsPressedAsState()
    Column((if (width != null) modifier.width(width) else modifier.fillMaxWidth()), verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Box(
            Modifier.fillMaxWidth().aspectRatio(16f / 9f).scale(pressScale(pressed))
                .shadow(5.dp, RoundedCornerShape(FF.CardRadius)).clip(RoundedCornerShape(FF.CardRadius)).offline(offline)
                .combinedClickable(interactionSource = source, indication = null, onClick = onClick, onLongClick = onLongClick),
        ) {
            Artwork(imageUrl, title, Modifier.matchParentSize(), placeholder = Icons.Outlined.PlayCircle, grayscale = offline)
            BottomProgress(progress)
            if (prefs.watchedIndicators) WatchBadge(watched, null, Modifier.align(Alignment.TopEnd))
            if (offline) OfflineBadge(Modifier.align(Alignment.TopStart))
        }
        Column(
            Modifier.padding(top = 4.dp).combinedClickable(
                interactionSource = remember { MutableInteractionSource() }, indication = null,
                onClick = onTitleClick ?: onClick, onLongClick = onLongClick,
            ),
        ) {
            Text(title, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            if (subtitle != null) Text(subtitle, fontSize = 11.5.sp, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
        }
    }
}

/** Horizontal shelf with optional Infuse section header and "查看全部". */
@Composable
fun Shelf(
    title: String?,
    modifier: Modifier = Modifier,
    horizontalPadding: Dp = FF.PagePadding,
    spacing: Dp = 16.dp,
    onSeeAll: (() -> Unit)? = null,
    content: LazyListScope.() -> Unit,
) {
    Column(modifier.fillMaxWidth(), verticalArrangement = Arrangement.spacedBy(10.dp)) {
        if (title != null) SectionHeader(title, Modifier.padding(horizontal = horizontalPadding), action = onSeeAll)
        LazyRow(
            contentPadding = PaddingValues(horizontal = horizontalPadding),
            horizontalArrangement = Arrangement.spacedBy(spacing),
            content = content,
        )
    }
}
