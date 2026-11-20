package app.freefuse.sources

import app.freefuse.model.SourceKind
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test

/**
 * Talks to the servers from scripts/run_test_servers.sh (same fixtures as the Swift integration tests).
 * Run with: FREEFUSE_IT=1 ./gw :core:sources:test
 */
class SourcesIntegrationTest {
    private val host = System.getenv("FREEFUSE_IT_HOST") ?: "127.0.0.1"
    private val user = System.getenv("FREEFUSE_IT_USER") ?: "ffuser"
    private val pass = System.getenv("FREEFUSE_IT_PASS") ?: "ffpass"
    private fun it() = assumeTrue(System.getenv("FREEFUSE_IT") == "1")

    private fun store(id: String) = MemoryCredentialStore().apply { setPassword(id, pass) }

    private fun server(kind: SourceKind, port: Int): MediaServerClient {
        val c = SourceConfig("t-$port", kind, kind.name, "http://$host:$port", user)
        return MediaServerClient(c, store(c.id), "it-device")
    }

    @Test fun jellyfinLibrariesItemsAndStream() = runBlocking {
        it()
        val s = server(SourceKind.JELLYFIN, 8096)
        val libs = s.libraries()
        assertTrue("libraries", libs.isNotEmpty())
        val all = libs.flatMap { s.allItems(it) }
        assertTrue("items", all.isNotEmpty())
        val playable = all.firstOrNull { it.isPlayable } ?: s.episodes(all.first { it.kind == ServerItem.Kind.SERIES }.id).first()
        val p = s.playable(playable)
        assertTrue(p.url.contains("/Videos/") && !p.url.contains("ApiKey") && !p.url.contains("api_key"))
        assertTrue(p.headers.containsKey("Authorization"))
        // Stream answers a ranged GET with the headers.
        val code = Http.client.newCall(okhttp3.Request.Builder().url(p.url).header("Range", "bytes=0-1023")
            .apply { p.headers.forEach { (k, v) -> header(k, v) } }.build()).execute().use { r -> r.code }
        assertTrue("stream $code", code == 206 || code == 200)
    }

    @Test fun embyLibraries() = runBlocking {
        it()
        val s = server(SourceKind.EMBY, 8097)
        val libs = s.libraries()
        assertTrue(libs.isNotEmpty())
        assertTrue(libs.flatMap { s.allItems(it) }.isNotEmpty())
    }

    @Test fun wrongPasswordIsAuthFailure() = runBlocking {
        it()
        val c = SourceConfig("bad", SourceKind.JELLYFIN, "J", "http://$host:8096", user)
        val s = MediaServerClient(c, MemoryCredentialStore().apply { setPassword("bad", "nope") }, "it-device")
        try { s.login(); throw AssertionError("expected failure") } catch (_: SourceError.AuthenticationFailed) {}
    }

    @Test fun webdavListAndRead() = runBlocking {
        it()
        val c = SourceConfig("w", SourceKind.WEBDAV, "W", "http://$host:8081", user)
        val s = WebDavSource(c, store("w"))
        val root = s.list("/")
        assertTrue("root ${root.map { it.name }}", root.any { it.isDirectory })
        val video = walk(s, "/").first()
        val p = s.playable(video.path)
        val code = s.client.newCall(okhttp3.Request.Builder().url(p.url).header("Range", "bytes=0-99")
            .apply { p.headers.forEach { (k, v) -> header(k, v) } }.build()).execute().use { r -> r.code }
        assertEquals(206, code)
    }

    @Test fun smbList() = runBlocking {
        it()
        val c = SourceConfig("s", SourceKind.SMB, "S", "smb://$host:4450/media", user)
        val s = SmbSource(c, store("s"))
        val root = s.list("/")
        assertTrue("root ${root.map { it.name }}", root.isNotEmpty())
        val video = walk(s, "/").first()
        assertTrue(s.read(video.path, 64 shl 20).size.toLong() == video.size || (video.size ?: 0) > 64 shl 20)
        s.close()
    }

    private suspend fun walk(s: FileSource, path: String, depth: Int = 0): List<SourceEntry> {
        if (depth > 4) return emptyList()
        val entries = s.list(path)
        return entries.filter { !it.isDirectory && it.name.substringAfterLast('.').lowercase() in setOf("mkv", "mp4", "m4v", "ts", "mov") }
            .sortedBy { it.size ?: Long.MAX_VALUE } +
            entries.filter { it.isDirectory }.flatMap { walk(s, it.path, depth + 1) }
    }
}
