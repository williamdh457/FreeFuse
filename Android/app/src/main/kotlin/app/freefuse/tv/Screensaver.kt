package app.freefuse.tv

import android.service.dreams.DreamService
import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.ComposeView
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.LifecycleRegistry
import androidx.lifecycle.setViewTreeLifecycleOwner
import androidx.savedstate.SavedStateRegistry
import androidx.savedstate.SavedStateRegistryController
import androidx.savedstate.SavedStateRegistryOwner
import androidx.savedstate.setViewTreeSavedStateRegistryOwner
import app.freefuse.FreeFuseApplication
import app.freefuse.design.Artwork
import app.freefuse.library.LibraryRepository
import app.freefuse.nav.AppModel
import kotlinx.coroutines.delay
import java.time.LocalTime
import java.time.format.DateTimeFormatter

private data class Slide(val title: String, val caption: String?, val url: String?)

private suspend fun slides(repo: LibraryRepository): List<Slide> {
    val movies = repo.movies().map { Slide(it.title, it.year?.toString(), it.backdropUrl) }
    val shows = repo.series().map { Slide(it.title, it.network, it.backdropUrl) }
    return (movies + shows).shuffled()
}

@Composable
fun AerialScreensaver(model: AppModel, modifier: Modifier = Modifier) = ArtworkSlideshow(model.repo, modifier)

/**
 * Aerial / Apple TV screensaver feel without downloading any video: landscape art from the library,
 * a 20 s slow Ken Burns drift per slide, cross-dissolve, with the title and clock in the corner.
 */
@Composable
fun ArtworkSlideshow(repo: LibraryRepository, modifier: Modifier = Modifier) {
    var list by remember { mutableStateOf(emptyList<Slide>()) }
    var index by remember { mutableIntStateOf(0) }
    var clock by remember { mutableStateOf("") }
    LaunchedEffect(Unit) { list = slides(repo) }
    LaunchedEffect(list) { while (list.isNotEmpty()) { delay(20_000); index = (index + 1) % list.size } }
    LaunchedEffect(Unit) { while (true) { clock = LocalTime.now().format(DateTimeFormatter.ofPattern("HH:mm")); delay(10_000) } }
    val drift = rememberInfiniteTransition(label = "kb")
    val t by drift.animateFloat(0f, 1f, infiniteRepeatable(tween(20_000, easing = LinearEasing), RepeatMode.Reverse), label = "t")
    Box(modifier.background(Color.Black)) {
        val slide = list.getOrNull(index)
        Crossfade(slide, animationSpec = tween(2000), label = "slide") { s ->
            if (s != null) Artwork(
                s.url, s.title,
                Modifier.fillMaxSize().graphicsLayer {
                    val z = 1.08f + 0.08f * t
                    scaleX = z; scaleY = z
                    translationX = (t - 0.5f) * size.width * 0.04f
                    translationY = (0.5f - t) * size.height * 0.02f
                },
            )
        }
        Box(Modifier.fillMaxSize().background(Brush.verticalGradient(0.65f to Color.Transparent, 1f to Color.Black.copy(alpha = 0.6f))))
        Column(Modifier.align(Alignment.BottomStart).padding(48.dp)) {
            if (slide != null) {
                Text(slide.title, color = Color.White, fontSize = 26.sp, fontWeight = FontWeight.SemiBold)
                if (slide.caption != null) Text(slide.caption, color = Color.White.copy(alpha = 0.7f), fontSize = 16.sp)
            }
        }
        Text(clock, color = Color.White.copy(alpha = 0.85f), fontSize = 30.sp, fontWeight = FontWeight.Light,
            modifier = Modifier.align(Alignment.BottomEnd).padding(48.dp))
    }
}

/** System screensaver (设置 › 屏保) showing the same slideshow. */
class ArtworkDreamService : DreamService(), LifecycleOwner, SavedStateRegistryOwner {
    private val registry = LifecycleRegistry(this)
    private val saved = SavedStateRegistryController.create(this)
    override val lifecycle: Lifecycle get() = registry
    override val savedStateRegistry: SavedStateRegistry get() = saved.savedStateRegistry

    override fun onCreate() {
        super.onCreate()
        saved.performRestore(null)
        registry.handleLifecycleEvent(Lifecycle.Event.ON_CREATE)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        isInteractive = false; isFullscreen = true
        val view = ComposeView(this).apply {
            setViewTreeLifecycleOwner(this@ArtworkDreamService)
            setViewTreeSavedStateRegistryOwner(this@ArtworkDreamService)
            setContent { ArtworkSlideshow(FreeFuseApplication.instance.repository, Modifier.fillMaxSize()) }
        }
        setContentView(view)
    }

    override fun onDreamingStarted() { super.onDreamingStarted(); registry.handleLifecycleEvent(Lifecycle.Event.ON_RESUME) }
    override fun onDreamingStopped() { registry.handleLifecycleEvent(Lifecycle.Event.ON_PAUSE); super.onDreamingStopped() }
    override fun onDetachedFromWindow() { registry.handleLifecycleEvent(Lifecycle.Event.ON_DESTROY); super.onDetachedFromWindow() }
}
