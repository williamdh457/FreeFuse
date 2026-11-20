package app.freefuse.sources

import app.freefuse.sources.metadata.*
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.Assert.*
import org.junit.Test

class MetadataTest {
    @Test fun persistedAddressRejectsEmbeddedSecrets() {
        for (url in listOf("https://user:password@example.com", "https://example.com/?api_key=secret", "https://example.com/#token")) {
            try { SourceConfig("s", app.freefuse.model.SourceKind.WEBDAV, "Source", url).validateLocation(); fail("secret address accepted") }
            catch (_: IllegalArgumentException) {}
        }
        SourceConfig("s", app.freefuse.model.SourceKind.WEBDAV, "Source", "https://example.com/dav").validateLocation()
    }

    @Test fun localSourceRejectsSiblingPathAndMissingDirectory() = runBlocking {
        val root = kotlin.io.path.createTempDirectory("freefuse-local").toFile()
        val sibling = java.io.File(root.parentFile, root.name + "-sibling").apply { mkdirs() }
        try {
            java.io.File(sibling, "secret.nfo").writeText("private")
            val c = SourceConfig("local", app.freefuse.model.SourceKind.LOCAL, "Local", root.path)
            val source = LocalSource(c)
            try { source.read("/../${sibling.name}/secret.nfo", 100); fail("escaped root") } catch (_: SourceError.Invalid) {}
            try { source.list("/missing"); fail("missing reported empty") } catch (_: SourceError.NotFound) {}
            java.io.File(root, "big.nfo").writeBytes(ByteArray(101))
            try { source.read("/big.nfo", 100); fail("oversize accepted") } catch (_: SourceError.Invalid) {}
        } finally { root.deleteRecursively(); sibling.deleteRecursively() }
    }
    @Test fun rateLimitPreventsImmediateSecondRequest() = runBlocking {
        MockWebServer().use { s ->
            s.enqueue(MockResponse().setResponseCode(429).addHeader("Retry-After", "60"))
            val client = OnlineMetadata(MemoryCredentialStore(), tvmaze = s.url("/"))
            try { client.lookup("First", null, true) } catch (_: SourceError.Http) {}
            try { client.lookup("Second", null, true); fail("rate limit ignored") } catch (_: SourceError.Invalid) {}
            assertEquals(1, s.requestCount)
        }
    }

    @Test fun nfoMovieIDsAndGenres() {
        val m = Nfo.parse("""<movie><title>测试 &amp; 电影</title><year>2024</year><plot>简介</plot><uniqueid type="tmdb">42</uniqueid><uniqueid type="imdb">tt1234</uniqueid><genre>剧情</genre><genre>科幻</genre><rating>8.2</rating><fanart><thumb>https://images.example/bg.jpg</thumb></fanart></movie>""".toByteArray())
        assertEquals("测试 & 电影", m.title); assertEquals(42, m.tmdbID); assertEquals("tt1234", m.imdbID)
        assertEquals(listOf("剧情", "科幻"), m.genres); assertEquals("https://images.example/bg.jpg", m.backdrop)
    }
    @Test fun nfoEpisodeAndUnsafeImage() {
        val m = Nfo.parse("""<episodedetails><title>Pilot</title><season>1</season><episode>2</episode><aired>2024-01-02</aired><thumb>https://host/image?token=secret</thumb></episodedetails>""".toByteArray())
        assertEquals(1, m.season); assertEquals(2, m.episode); assertNull(m.poster)
    }
    @Test fun nfoRejectsXXEIncludingUtf16() {
        val xml = """<!DOCTYPE movie [<!ENTITY x SYSTEM "file:///etc/passwd">]><movie><title>&x;</title></movie>"""
        for (charset in listOf(Charsets.UTF_8, Charsets.UTF_16)) {
            try { Nfo.parse(xml.toByteArray(charset)); fail("DTD accepted") } catch (_: IllegalArgumentException) {}
        }
    }
    @Test fun nfoRejectsOversizeAndWrongRoot() {
        for (b in listOf(ByteArray(Nfo.MAX_BYTES + 1), "<html/>".toByteArray())) {
            try { Nfo.parse(b); fail("accepted") } catch (_: IllegalArgumentException) {}
        }
    }
    @Test fun tmdbExactYearAndLanguage() = runBlocking {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("""{"results":[{"id":1,"title":"Dune","release_date":"1984-01-01"},{"id":2,"title":"Dune","release_date":"2021-01-01"}]}"""))
            server.enqueue(MockResponse().setBody("""{"id":2,"title":"沙丘","release_date":"2021-01-01","poster_path":"/dune.jpg","runtime":155,"genres":[{"name":"科幻"}]}"""))
            val creds = MemoryCredentialStore().apply { setSecret("tmdb.apiKey", "test-key"); setSecret("metadata.language", "zh-CN") }
            val client = OnlineMetadata(creds, tmdb = server.url("/3/"))
            val m = client.lookup("Dune", 2021, false)!!
            assertEquals(2, m.tmdbID); assertEquals("沙丘", m.title); assertEquals("https://image.tmdb.org/t/p/w500/dune.jpg", m.poster)
            assertEquals("zh-CN", server.takeRequest().requestUrl!!.queryParameter("language"))
            assertEquals("/3/movie/2", server.takeRequest().requestUrl!!.encodedPath)
            assertEquals(m, client.lookup("Dune", 2021, false)); assertEquals(2, server.requestCount)
        }
    }
    @Test fun ambiguityDoesNotPickFirst() = runBlocking {
        MockWebServer().use { server ->
            server.enqueue(MockResponse().setBody("""{"results":[{"id":1,"title":"Dune"},{"id":2,"title":"Dune"}]}"""))
            val c = OnlineMetadata(MemoryCredentialStore().apply { setSecret("tmdb.apiKey", "key") }, tmdb = server.url("/"))
            assertNull(c.lookup("Dune", null, false)); assertEquals(1, server.requestCount)
        }
    }
    @Test fun tvmazeWithoutKeyAndAmbiguousShow() = runBlocking {
        MockWebServer().use { s ->
            s.enqueue(MockResponse().setBody("""[{"show":{"name":"Dark","premiered":"2017-12-01","summary":"<p>Time &amp; space</p>","image":{"original":"https://example.com/poster.jpg"},"genres":["Drama"],"rating":{"average":8.7}}}]"""))
            val m = OnlineMetadata(MemoryCredentialStore(), tvmaze = s.url("/")).lookup("Dark", 2017, true)!!
            assertEquals("tvmaze", m.provider); assertEquals("Time & space", m.overview)
            assertEquals("/search/shows", s.takeRequest().requestUrl!!.encodedPath)
        }
    }
    @Test fun metadataDoesNotFollowRedirectWithApiKey() = runBlocking {
        MockWebServer().use { s -> MockWebServer().use { other ->
            s.enqueue(MockResponse().setResponseCode(302).addHeader("Location", other.url("/steal")))
            val c = OnlineMetadata(MemoryCredentialStore().apply { setSecret("tmdb.apiKey", "secret") }, tmdb = s.url("/"))
            try { c.lookup("Film", 2024, false); fail("redirect accepted") } catch (_: SourceError.Http) {}
            assertEquals(0, other.requestCount)
        } }
    }
    @Test fun missingMovieKeyDoesNotMakeRequest() = runBlocking {
        MockWebServer().use { s ->
            assertNull(OnlineMetadata(MemoryCredentialStore(), tmdb = s.url("/")).lookup("Film", 2024, false))
            assertEquals(0, s.requestCount)
        }
    }
}
