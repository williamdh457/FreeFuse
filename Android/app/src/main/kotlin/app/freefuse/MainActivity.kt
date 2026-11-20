package app.freefuse

import android.app.Application
import android.app.UiModeManager
import android.content.Context
import android.content.res.Configuration
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.material3.windowsizeclass.ExperimentalMaterial3WindowSizeClassApi
import androidx.compose.material3.windowsizeclass.calculateWindowSizeClass
import android.os.Build
import android.util.Log
import app.freefuse.data.KeystoreCredentialStore
import app.freefuse.data.LibraryDatabase
import app.freefuse.data.LibraryStore
import app.freefuse.demo.DemoLibrary
import app.freefuse.model.SourceKind
import app.freefuse.sources.SourceConfig
import app.freefuse.sources.SourceFactory
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.launch
import java.util.UUID
import app.freefuse.design.Appearance
import app.freefuse.design.FreeFuseTheme
import app.freefuse.library.LibraryRepository
import app.freefuse.mobile.MobileRoot
import app.freefuse.nav.AppModel
import app.freefuse.player.PlayerHost
import app.freefuse.tv.TvRoot

class FreeFuseApplication : Application() {
    lateinit var repository: LibraryRepository
        private set
    /** The real library; null only if the encrypted credential store could not be opened. */
    var store: LibraryStore? = null
        private set

    override fun onCreate() {
        super.onCreate()
        instance = this
        val s = runCatching {
            val prefs = getSharedPreferences("freefuse", MODE_PRIVATE)
            val deviceId = prefs.getString("deviceId", null) ?: UUID.randomUUID().toString().also { prefs.edit().putString("deviceId", it).apply() }
            LibraryStore(LibraryDatabase.open(this), KeystoreCredentialStore(this), SourceFactory(KeystoreCredentialStore(this), deviceId, Build.MODEL ?: "Android"), java.io.File(cacheDir, "metadata-artwork"))
        }.onFailure { Log.e("FreeFuse", "library store unavailable", it) }.getOrNull()
        store = s
        repository = s ?: DemoLibrary()
        // Mac: sources are re-indexed at launch (incremental; offline ones are detected, not marked missing).
        s?.refreshAll()
    }

    companion object {
        lateinit var instance: FreeFuseApplication
            private set
    }
}

/** True on Android TV / Google TV (leanback UI mode) — selects the ten-foot UI. */
fun Context.isTelevision(): Boolean {
    val ui = getSystemService(Context.UI_MODE_SERVICE) as UiModeManager
    return ui.currentModeType == Configuration.UI_MODE_TYPE_TELEVISION ||
        packageManager.hasSystemFeature("android.software.leanback_only")
}

class MainActivity : ComponentActivity() {
    private val model: AppModel by viewModels()

    @OptIn(ExperimentalMaterial3WindowSizeClassApi::class)
    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        val tv = isTelevision()
        if (BuildConfig.DEBUG) seedFromIntent()
        setContent {
            val prefs = model.prefs
            FreeFuseTheme(if (tv) Appearance.DARK else prefs.appearance, prefs.display) {
                val player = model.player
                if (player != null) {
                    PlayerHost(player, model, tv)
                } else if (tv) {
                    TvRoot(model)
                } else {
                    MobileRoot(model, calculateWindowSizeClass(this))
                }
            }
        }
    }
}

/**
 * DEBUG only (like FREEFUSE_SEED_SOURCES on the Mac): `adb shell am start -n app.freefuse/.MainActivity
 * --es ff_seed 'jellyfin|名称|http://10.0.2.2:8096|ffuser[|lib];…' --es ff_seed_password <pw>`.
 * The password goes straight to the Keystore-backed store, never into the source JSON.
 */
private fun MainActivity.seedFromIntent() {
    val spec = intent?.getStringExtra("ff_seed") ?: return
    val password = intent.getStringExtra("ff_seed_password")
    val store = FreeFuseApplication.instance.store ?: return
    lifecycleScope.launch {
        for (entry in spec.split(';').map { it.trim() }.filter { it.isNotEmpty() }) {
            val f = entry.split('|')
            val kind = runCatching { SourceKind.valueOf(f[0].uppercase()) }.getOrNull() ?: continue
            val config = SourceConfig("seed-${f[0].lowercase()}-${f[1]}", kind, f[1], f[2], f.getOrNull(3)?.ifEmpty { null },
                libraryMode = f.getOrNull(4) == "lib")
            runCatching { store.addSource(config, password) }
                .onSuccess { Log.i("FreeFuse", "seeded ${config.name}") }
                .onFailure { Log.w("FreeFuse", "seed ${config.name} failed", it) }
        }
    }
}
