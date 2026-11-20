package app.freefuse.design

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.LocalContentColor
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

/** Design tokens lifted from the Mac app (Common/Components.swift `Theme`). */
object FF {
    /** Infuse orange: Color(red: 0.97, green: 0.53, blue: 0.18). */
    val Accent = Color(0xFFF7872E)
    val PosterWidth = 150.dp
    val LandscapeWidth = 260.dp
    val PagePadding = 28.dp
    val CardRadius = 10.dp
    val TvCardRadius = 14.dp

    /** Window background equivalents of NSColor.windowBackgroundColor. */
    val DarkBackground = Color(0xFF1E1E1E)
    val LightBackground = Color(0xFFECECEC)
}

enum class Appearance { SYSTEM, DARK, LIGHT }

/** App-wide display preferences that components read (Preferences.swift subset). */
data class DisplayPrefs(
    val showPosterTitles: Boolean = true,
    val watchedIndicators: Boolean = true,
    val showRatings: Boolean = true,
    val spoilerProtection: Boolean = false,
)

val LocalDisplayPrefs = staticCompositionLocalOf { DisplayPrefs() }

private val FFTypography = Typography(
    displayLarge = TextStyle(fontSize = 46.sp, fontWeight = FontWeight.ExtraBold, letterSpacing = (-0.8).sp),
    headlineMedium = TextStyle(fontSize = 22.sp, fontWeight = FontWeight.Bold),
    titleLarge = TextStyle(fontSize = 17.sp, fontWeight = FontWeight.Bold),
    titleMedium = TextStyle(fontSize = 14.sp, fontWeight = FontWeight.SemiBold),
    bodyMedium = TextStyle(fontSize = 14.sp),
    bodySmall = TextStyle(fontSize = 12.sp),
    labelMedium = TextStyle(fontSize = 12.5.sp, fontWeight = FontWeight.SemiBold),
    labelSmall = TextStyle(fontSize = 11.sp, fontWeight = FontWeight.SemiBold),
)

@Composable
fun FreeFuseTheme(
    appearance: Appearance = Appearance.SYSTEM,
    prefs: DisplayPrefs = DisplayPrefs(),
    content: @Composable () -> Unit,
) {
    val dark = when (appearance) {
        Appearance.SYSTEM -> isSystemInDarkTheme()
        Appearance.DARK -> true
        Appearance.LIGHT -> false
    }
    val scheme = if (dark) darkColorScheme(
        primary = FF.Accent, onPrimary = Color.White, secondary = FF.Accent,
        background = FF.DarkBackground, surface = FF.DarkBackground,
        surfaceVariant = Color(0xFF2A2A2A), surfaceContainer = Color(0xFF262626),
        onBackground = Color.White, onSurface = Color.White, onSurfaceVariant = Color(0xFFA8A8A8),
        outline = Color(0x33FFFFFF),
    ) else lightColorScheme(
        primary = FF.Accent, onPrimary = Color.White, secondary = FF.Accent,
        background = FF.LightBackground, surface = FF.LightBackground,
        surfaceVariant = Color(0xFFE0E0E0), surfaceContainer = Color(0xFFF5F5F5),
        onBackground = Color(0xFF1C1C1C), onSurface = Color(0xFF1C1C1C), onSurfaceVariant = Color(0xFF6E6E6E),
        outline = Color(0x22000000),
    )
    MaterialTheme(colorScheme = scheme, typography = FFTypography) {
        // Text outside a Surface would otherwise default to black, unreadable in dark mode / on TV.
        CompositionLocalProvider(LocalDisplayPrefs provides prefs, LocalContentColor provides scheme.onBackground, content = content)
    }
}
