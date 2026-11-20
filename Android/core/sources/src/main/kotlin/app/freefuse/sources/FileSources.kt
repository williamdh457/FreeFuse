package app.freefuse.sources

import com.hierynomus.msdtyp.AccessMask
import com.hierynomus.msfscc.FileAttributes
import com.hierynomus.mssmb2.SMB2CreateDisposition
import com.hierynomus.mssmb2.SMB2ShareAccess
import com.hierynomus.smbj.SMBClient
import com.hierynomus.smbj.SmbConfig
import com.hierynomus.smbj.auth.AuthenticationContext
import com.hierynomus.smbj.connection.Connection
import com.hierynomus.smbj.session.Session
import com.hierynomus.smbj.share.DiskShare
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.Authenticator
import okhttp3.Credentials
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.Route
import org.w3c.dom.Element
import java.io.File
import java.net.URI
import java.net.URLDecoder
import java.security.MessageDigest
import java.time.ZonedDateTime
import java.time.format.DateTimeFormatter
import java.util.EnumSet
import java.util.concurrent.TimeUnit
import javax.xml.parsers.DocumentBuilderFactory

// ---------------------------------------------------------------- Local

class LocalSource(override val config: SourceConfig) : FileSource {
    private val root = File(config.location)

    private fun file(path: String): File {
        val f = File(root, path.trimStart('/')).canonicalFile
        if (f != root.canonicalFile && !f.path.startsWith(root.canonicalPath.trimEnd('/') + "/")) throw SourceError.Invalid("路径越界")
        return f
    }

    override suspend fun list(path: String): List<SourceEntry> = withContext(Dispatchers.IO) {
        val dir = file(path)
        if (!root.exists()) throw SourceError.Unreachable("${config.location} 不存在（存储设备未插入？）")
        if (!dir.isDirectory) throw SourceError.NotFound(path)
        (dir.listFiles() ?: throw SourceError.Unreachable("无法读取目录")).filter { !it.name.startsWith(".") }.map {
            SourceEntry(it.name, SourcePath.join(path, it.name), it.isDirectory, if (it.isFile) it.length() else null, it.lastModified())
        }
    }

    override suspend fun playable(path: String) = Playable(file(path).toURI().toString(), title = SourcePath.name(path))

    override suspend fun read(path: String, maxBytes: Int): ByteArray = withContext(Dispatchers.IO) {
        val f = file(path)
        if (f.length() > maxBytes) throw SourceError.Invalid("文件过大")
        f.inputStream().use { input ->
            val output = java.io.ByteArrayOutputStream()
            val buffer = ByteArray(8192)
            while (true) {
                val n = input.read(buffer, 0, minOf(buffer.size, maxBytes - output.size() + 1))
                if (n < 0) break
                if (output.size() + n > maxBytes) throw SourceError.Invalid("文件过大")
                output.write(buffer, 0, n)
            }
            output.toByteArray()
        }
    }
}

// ---------------------------------------------------------------- WebDAV

/**
 * WebDAV with Basic and Digest auth (DigestAuth.swift), PROPFIND Depth 1, namespace-agnostic parsing
 * (servers use D:, ns0:, lp1: … prefixes).
 */
class WebDavSource(override val config: SourceConfig, credentials: CredentialStore) : FileSource {
    private val base: HttpUrl = config.location.trimEnd('/').toHttpUrl()
    private val user = config.username
    private val password = credentials.password(config.id)
    private val digest = DigestAuthenticator(user ?: "", password ?: "")

    val client: OkHttpClient = Http.client.newBuilder().authenticator(digest).readTimeout(60, TimeUnit.SECONDS).build()

    private fun url(path: String): HttpUrl = base.newBuilder().apply {
        SourcePath.components(path).forEach { addPathSegment(it) }
    }.build()

    /** Headers for the player: Basic is sent up-front; Digest is answered by the player's own authenticator. */
    fun authHeaders(): Map<String, String> =
        if (user != null && password != null && !digest.isDigest) mapOf("Authorization" to Credentials.basic(user, password)) else emptyMap()

    private fun Request.Builder.auth(): Request.Builder = apply {
        if (user != null && password != null && !digest.isDigest) header("Authorization", Credentials.basic(user, password))
    }

    override suspend fun list(path: String): List<SourceEntry> {
        val body = """<?xml version="1.0" encoding="utf-8"?><D:propfind xmlns:D="DAV:"><D:prop><D:resourcetype/><D:getcontentlength/><D:getlastmodified/><D:displayname/></D:prop></D:propfind>"""
        val dirUrl = url(path).newBuilder().addPathSegment("").build()
        val req = Request.Builder().url(dirUrl).auth().header("Depth", "1")
            .method("PROPFIND", body.toRequestBody()).build()
        val bytes = client.send(req).use { it.checkOk().bytesCapped(16 shl 20) }
        return withContext(Dispatchers.Default) { parse(bytes, dirUrl.encodedPath, path) }
    }

    private fun parse(xml: ByteArray, selfPath: String, path: String): List<SourceEntry> {
        val f = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = true
            runCatching { setFeature("http://apache.org/xml/features/disallow-doctype-decl", true) }
        }
        val doc = try { f.newDocumentBuilder().parse(xml.inputStream()) } catch (e: Exception) { throw SourceError.Decoding("PROPFIND: ${e.message}") }
        val responses = doc.getElementsByTagNameNS("DAV:", "response")
        val self = selfPath.trimEnd('/')
        val out = mutableListOf<SourceEntry>()
        for (i in 0 until responses.length) {
            val r = responses.item(i) as Element
            val href = r.text("href") ?: continue
            val hrefPath = runCatching { URI(href).rawPath ?: href }.getOrDefault(href)
            if (hrefPath.trimEnd('/') == self) continue
            val name = URLDecoder.decode(hrefPath.trimEnd('/').substringAfterLast('/'), "UTF-8")
            if (name.isEmpty() || name.startsWith(".")) continue
            val isDir = r.getElementsByTagNameNS("DAV:", "collection").length > 0
            val size = r.text("getcontentlength")?.toLongOrNull()
            val modified = r.text("getlastmodified")?.let { runCatching { ZonedDateTime.parse(it, DateTimeFormatter.RFC_1123_DATE_TIME).toInstant().toEpochMilli() }.getOrNull() }
            out += SourceEntry(name, SourcePath.join(path, name), isDir, if (isDir) null else size, modified)
        }
        return out
    }

    private fun Element.text(local: String): String? = getElementsByTagNameNS("DAV:", local).item(0)?.textContent?.trim()?.ifEmpty { null }

    override suspend fun playable(path: String) = Playable(url(path).toString(), authHeaders(), SourcePath.name(path))

    override suspend fun read(path: String, maxBytes: Int): ByteArray =
        client.send(Request.Builder().url(url(path)).auth().build()).use { it.checkOk().bytesCapped(maxBytes) }
}

/** RFC 7616 Digest (MD5, qop=auth) answering 401 challenges; falls back to Basic for Basic realms. */
class DigestAuthenticator(private val user: String, private val password: String) : Authenticator {
    @Volatile var isDigest = false; private set
    private var nc = 0

    override fun authenticate(route: Route?, response: Response): Request? {
        if (responseCount(response) >= 3) return null
        val challenge = response.headers("WWW-Authenticate").firstOrNull { it.startsWith("Digest", true) }
        if (challenge == null) {
            if (response.request.header("Authorization") != null) return null
            return response.request.newBuilder().header("Authorization", Credentials.basic(user, password)).build()
        }
        isDigest = true
        val p = Regex("""(\w+)=(?:"([^"]*)"|([^,\s]*))""").findAll(challenge.substringAfter(' '))
            .associate { it.groupValues[1].lowercase() to (it.groupValues[2].ifEmpty { it.groupValues[3] }) }
        val realm = p["realm"] ?: ""
        val nonce = p["nonce"] ?: return null
        val qop = p["qop"]?.split(',')?.map { it.trim() }?.firstOrNull { it == "auth" }
        val uri = response.request.url.encodedPath + (response.request.url.encodedQuery?.let { "?$it" } ?: "")
        fun md5(s: String) = MessageDigest.getInstance("MD5").digest(s.toByteArray()).joinToString("") { "%02x".format(it) }
        val ha1 = md5("$user:$realm:$password")
        val ha2 = md5("${response.request.method}:$uri")
        val cnonce = java.util.UUID.randomUUID().toString().replace("-", "").take(16)
        val ncValue = "%08x".format(synchronized(this) { ++nc })
        val resp = if (qop != null) md5("$ha1:$nonce:$ncValue:$cnonce:$qop:$ha2") else md5("$ha1:$nonce:$ha2")
        val header = buildString {
            append("Digest username=\"$user\", realm=\"$realm\", nonce=\"$nonce\", uri=\"$uri\", response=\"$resp\"")
            if (qop != null) append(", qop=$qop, nc=$ncValue, cnonce=\"$cnonce\"")
            p["opaque"]?.let { append(", opaque=\"$it\"") }
            append(", algorithm=MD5")
        }
        return response.request.newBuilder().header("Authorization", header).build()
    }

    private fun responseCount(r: Response): Int { var n = 1; var x = r.priorResponse; while (x != null) { n++; x = x.priorResponse }; return n }
}

// ---------------------------------------------------------------- SMB

/** `smb://host[:port]/share[/sub/dir]` parsed into parts. */
data class SmbLocation(val host: String, val port: Int, val share: String, val basePath: String) {
    companion object {
        fun parse(s: String): SmbLocation {
            val uri = URI(s.replace(" ", "%20"))
            val comps = (uri.path ?: "").split('/').filter { it.isNotEmpty() }
            if (uri.host == null || comps.isEmpty()) throw SourceError.Invalid("SMB 地址应为 smb://主机[:端口]/共享名")
            return SmbLocation(uri.host, if (uri.port > 0) uri.port else 445, comps.first(), comps.drop(1).joinToString("\\"))
        }
    }
}

/**
 * SMB2/3 via smbj. One cached connection per source; reads for the player go through [openShare]
 * (the app's Media3 DataSource) so no URL with credentials is ever built.
 */
class SmbSource(override val config: SourceConfig, private val credentials: CredentialStore) : FileSource {
    val location = SmbLocation.parse(config.location)
    private val client = SMBClient(SmbConfig.builder().withTimeout(15, TimeUnit.SECONDS).withSoTimeout(30, TimeUnit.SECONDS).build())
    private var connection: Connection? = null
    private var session: Session? = null
    private var share: DiskShare? = null

    @Synchronized
    fun openShare(): DiskShare {
        share?.takeIf { it.isConnected }?.let { return it }
        try {
            val c = connection?.takeIf { it.isConnected } ?: client.connect(location.host, location.port).also { connection = it }
            val auth = if (config.username.isNullOrEmpty()) AuthenticationContext.guest()
            else AuthenticationContext(config.username, (credentials.password(config.id) ?: "").toCharArray(), null)
            val s = c.authenticate(auth).also { session = it }
            return (s.connectShare(location.share) as DiskShare).also { share = it }
        } catch (e: com.hierynomus.mssmb2.SMBApiException) {
            throw if (e.statusCode == 0xC000006DL) SourceError.AuthenticationFailed() else SourceError.Unreachable(e.message ?: "SMB", e)
        } catch (e: java.io.IOException) {
            throw SourceError.Unreachable(e.message ?: "SMB", e)
        }
    }

    fun smbPath(path: String): String =
        (listOf(location.basePath).filter { it.isNotEmpty() } + SourcePath.components(path)).joinToString("\\")

    override suspend fun list(path: String): List<SourceEntry> = withContext(Dispatchers.IO) {
        openShare().list(smbPath(path)).filter { it.fileName != "." && it.fileName != ".." && !it.fileName.startsWith(".") }.map {
            val dir = (it.fileAttributes and FileAttributes.FILE_ATTRIBUTE_DIRECTORY.value) != 0L
            SourceEntry(it.fileName, SourcePath.join(path, it.fileName), dir, if (dir) null else it.endOfFile, it.lastWriteTime.toEpochMillis())
        }
    }

    /** `smb-ff://<sourceId>/<path>` — resolved by the app's SMB data source, carries no credentials. */
    override suspend fun playable(path: String) = Playable(
        "smb-ff://${config.id}" + SourcePath.components(path).joinToString("/", prefix = "/") { java.net.URLEncoder.encode(it, "UTF-8").replace("+", "%20") },
        title = SourcePath.name(path),
    )

    override suspend fun read(path: String, maxBytes: Int): ByteArray = withContext(Dispatchers.IO) {
        openShare().openFile(smbPath(path), EnumSet.of(AccessMask.GENERIC_READ), null, SMB2ShareAccess.ALL,
            SMB2CreateDisposition.FILE_OPEN, null).use { f ->
            val size = f.fileInformation.standardInformation.endOfFile
            if (size > maxBytes) throw SourceError.Invalid("文件过大")
            val buf = ByteArray(size.toInt()); var off = 0
            while (off < buf.size) { val n = f.read(buf, off.toLong(), off, buf.size - off); if (n <= 0) break; off += n }
            buf.copyOf(off)
        }
    }

    @Synchronized
    fun close() { runCatching { share?.close(); session?.close(); connection?.close() }; share = null; session = null; connection = null }
}

/** Builds the right client for a config. */
class SourceFactory(private val credentials: CredentialStore, private val deviceId: String, private val deviceName: String) {
    private val cache = mutableMapOf<String, FileSource>()

    @Synchronized
    fun get(config: SourceConfig): FileSource = cache[config.id]?.takeIf { it.config == config } ?: create(config).also {
        (cache.put(config.id, it) as? SmbSource)?.close()
    }

    @Synchronized
    fun forget(id: String) { (cache.remove(id) as? SmbSource)?.close() }

    private fun create(c: SourceConfig): FileSource = when (c.kind) {
        app.freefuse.model.SourceKind.LOCAL -> LocalSource(c)
        app.freefuse.model.SourceKind.WEBDAV -> WebDavSource(c, credentials)
        app.freefuse.model.SourceKind.SMB -> SmbSource(c, credentials)
        app.freefuse.model.SourceKind.JELLYFIN, app.freefuse.model.SourceKind.EMBY -> MediaServerClient(c, credentials, deviceId, deviceName)
        app.freefuse.model.SourceKind.PLEX -> throw SourceError.Invalid("Plex 还在移植中")
    }
}
