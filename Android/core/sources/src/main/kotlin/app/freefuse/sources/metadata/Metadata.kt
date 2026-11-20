package app.freefuse.sources.metadata

import app.freefuse.sources.*
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.*
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import org.w3c.dom.Element
import java.io.ByteArrayInputStream
import javax.xml.parsers.DocumentBuilderFactory

/** Descriptive data only: never stores an API key or authenticated image URL. */
data class Metadata(
    val title: String? = null, val year: Int? = null, val overview: String? = null,
    val poster: String? = null, val backdrop: String? = null, val rating: Double? = null,
    val runtime: Int? = null, val genres: List<String> = emptyList(),
    val tmdbID: Int? = null, val imdbID: String? = null, val provider: String = "nfo",
    val posterFile: String? = null, val backdropFile: String? = null,
    val season: Int? = null, val episode: Int? = null, val aired: String? = null,
)

object Nfo {
    const val MAX_BYTES = 1 shl 20
    fun parse(bytes: ByteArray): Metadata {
        require(bytes.size <= MAX_BYTES) { "NFO 超过 1 MiB" }
        // Reject before parsing, including UTF-16/32 documents. No DTD or entity expansion is needed by NFO.
        val probe = bytes.toString(Charsets.UTF_8).replace("\u0000", "")
        require(!probe.contains("<!DOCTYPE", true) && !probe.contains("<!ENTITY", true)) { "NFO 不允许 DTD 或实体声明" }
        val factory = DocumentBuilderFactory.newInstance().apply {
            isExpandEntityReferences = false
            runCatching { setFeature("http://xml.org/sax/features/external-general-entities", false) }
            runCatching { setFeature("http://xml.org/sax/features/external-parameter-entities", false) }
        }
        val root = factory.newDocumentBuilder().apply {
            setEntityResolver { _, _ -> org.xml.sax.InputSource(java.io.StringReader("")) }
        }.parse(ByteArrayInputStream(bytes)).documentElement
        require(root.tagName in listOf("movie", "tvshow", "episodedetails")) { "不支持的 NFO 类型" }
        fun children(name: String) = (0 until root.childNodes.length).mapNotNull { root.childNodes.item(it) as? Element }.filter { it.tagName == name }
        fun value(name: String) = children(name).firstOrNull()?.textContent?.trim()?.takeIf { it.isNotEmpty() }
        fun id(kind: String) = children("uniqueid").firstOrNull { it.getAttribute("type").equals(kind, true) }?.textContent?.trim()
        return Metadata(
            title = value("title"), year = value("year")?.toIntOrNull(), overview = value("plot"),
            poster = value("thumb")?.let(::publicImage),
            backdrop = children("fanart").firstOrNull()?.getElementsByTagName("thumb")?.item(0)?.textContent?.let(::publicImage),
            rating = value("rating")?.toDoubleOrNull()?.takeIf { it in 0.0..10.0 }, runtime = value("runtime")?.toIntOrNull(),
            genres = children("genre").map { it.textContent.trim() }.filter { it.isNotEmpty() },
            tmdbID = (id("tmdb") ?: value("tmdbid"))?.toIntOrNull(),
            imdbID = (id("imdb") ?: value("imdbid") ?: value("id"))?.takeIf { it.matches(Regex("tt[0-9]+")) },
            posterFile = value("thumb")?.let(::siblingImage),
            backdropFile = children("fanart").firstOrNull()?.getElementsByTagName("thumb")?.item(0)?.textContent?.let(::siblingImage),
            season = value("season")?.toIntOrNull(), episode = value("episode")?.toIntOrNull(), aired = value("aired"),
        )
    }
}

private fun siblingImage(raw: String): String? = raw.trim().takeIf {
    it.isNotBlank() && !it.contains('/') && !it.contains('\\') && !it.contains(':') && it !in listOf(".", "..")
}

private fun publicImage(raw: String): String? = runCatching {
    raw.trim().toHttpUrl().takeIf { it.username.isEmpty() && it.password.isEmpty() && it.query == null }?.toString()
}.getOrNull()

/** Exact normalized title + compatible year; ambiguous search results are deliberately left unmatched. */
fun metadataTitleKey(title: String) = java.text.Normalizer.normalize(title, java.text.Normalizer.Form.NFKC)
    .lowercase(java.util.Locale.ROOT).filter { it.isLetterOrDigit() }

class OnlineMetadata(
    private val credentials: CredentialStore,
    private val client: OkHttpClient = Http.client.newBuilder().followRedirects(false).followSslRedirects(false).build(),
    private val tmdb: HttpUrl = "https://api.themoviedb.org/3/".toHttpUrl(),
    private val tvmaze: HttpUrl = "https://api.tvmaze.com/".toHttpUrl(),
) {
    private val gate = Mutex()
    private var lastRequest = 0L
    private var blockedUntil = 0L
    private val cache = object : LinkedHashMap<String, Metadata?>(128, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Metadata?>) = size > 256
    }
    suspend fun lookup(title: String, year: Int?, series: Boolean, tmdbID: Int? = null): Metadata? = withContext(Dispatchers.IO) {
        gate.withLock {
            val key = "${credentials.secret("metadata.language") ?: "zh-CN"}:$series:$title:$year:$tmdbID"
            if (cache.containsKey(key)) return@withLock cache[key]
            val apiKey = credentials.secret("tmdb.apiKey")?.takeIf { it.isNotBlank() }
            val result = when {
                apiKey != null -> tmdb(title, year, series, tmdbID, apiKey)
                series -> maze(title, year)
                else -> null
            }
            cache[key] = result
            result
        }
    }
    suspend fun clear() = gate.withLock { cache.clear() }
    private suspend fun get(url: HttpUrl): JsonElement? {
        val now = System.nanoTime() / 1_000_000
        if (now < blockedUntil) throw SourceError.Invalid("元数据服务限流，请稍后重试")
        delay((350 - (now - lastRequest)).coerceAtLeast(0))
        lastRequest = System.nanoTime() / 1_000_000
        return client.send(Request.Builder().url(url).header("Accept", "application/json").build()).use {
            if (it.code == 429) {
                blockedUntil = System.nanoTime() / 1_000_000 + ((it.header("Retry-After")?.toLongOrNull() ?: 60).coerceIn(1, 3600) * 1000)
            }
            if (it.code == 404) return null
            it.checkOk()
            Json.parseToJsonElement(it.bytesCapped(4 shl 20).toString(Charsets.UTF_8))
        }
    }
    private suspend fun tmdb(title: String, year: Int?, series: Boolean, id: Int?, key: String): Metadata? {
        val type = if (series) "tv" else "movie"
        fun url(path: String) = tmdb.newBuilder().addPathSegments(path).addQueryParameter("api_key", key)
            .addQueryParameter("language", credentials.secret("metadata.language") ?: "zh-CN")
        val foundID = id ?: run {
            val candidates = get(url("search/$type").addQueryParameter("query", title).addQueryParameter("include_adult", "false").build())
                ?.jsonObject?.get("results")?.jsonArray ?: return null
            candidates.map { it.jsonObject }.filter {
                listOfNotNull(it.s("title"), it.s("name"), it.s("original_title"), it.s("original_name")).any { n -> metadataTitleKey(n) == metadataTitleKey(title) } &&
                    (year == null || (it.s("release_date") ?: it.s("first_air_date"))?.take(4)?.toIntOrNull() == year)
            }.singleOrNull()?.i("id") ?: return null
        }
        val o = get(url("$type/$foundID").build())?.jsonObject ?: return null
        fun art(k: String, size: String) = o.s(k)?.takeIf { it.startsWith('/') }?.let { "https://image.tmdb.org/t/p/$size$it" }
        return Metadata(o.s("title") ?: o.s("name"), (o.s("release_date") ?: o.s("first_air_date"))?.take(4)?.toIntOrNull(),
            o.s("overview"), art("poster_path", "w500"), art("backdrop_path", "w1280"), o["vote_average"]?.jsonPrimitive?.doubleOrNull,
            o.i("runtime"), o["genres"]?.jsonArray?.mapNotNull { it.jsonObject.s("name") } ?: emptyList(),
            foundID, o.s("imdb_id"), "tmdb")
    }
    private suspend fun maze(title: String, year: Int?): Metadata? {
        val list = get(tvmaze.newBuilder().addPathSegments("search/shows").addQueryParameter("q", title).build())?.jsonArray ?: return null
        val o = list.map { it.jsonObject["show"]!!.jsonObject }.filter {
            it.s("name")?.let(::metadataTitleKey) == metadataTitleKey(title) &&
                (year == null || it.s("premiered")?.take(4)?.toIntOrNull() == year)
        }.singleOrNull() ?: return null
        val image = o["image"] as? JsonObject
        return Metadata(title = o.s("name"), year = o.s("premiered")?.take(4)?.toIntOrNull(),
            overview = o.s("summary")?.replace(Regex("<[^>]*>"), "")?.replace("&amp;", "&"),
            poster = image?.s("original")?.let(::publicImage), rating = (o["rating"] as? JsonObject)?.get("average")?.jsonPrimitive?.doubleOrNull,
            genres = o["genres"]?.jsonArray?.map { it.jsonPrimitive.content } ?: emptyList(),
            imdbID = (o["externals"] as? JsonObject)?.s("imdb"), provider = "tvmaze")
    }
}
private fun JsonObject.s(key: String) = (get(key) as? JsonPrimitive)?.contentOrNull?.takeIf { it.isNotBlank() }
private fun JsonObject.i(key: String) = (get(key) as? JsonPrimitive)?.intOrNull
