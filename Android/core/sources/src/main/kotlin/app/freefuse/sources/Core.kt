package app.freefuse.sources

import app.freefuse.model.SourceKind
import kotlinx.serialization.Serializable

/**
 * A configured source (SourceConfiguration on the Mac). Never contains a password or token —
 * those live in [CredentialStore] (Android Keystore-backed), keyed by [id].
 */
@Serializable
data class SourceConfig(
    val id: String,
    val kind: SourceKind,
    val name: String,
    /** Base URL for servers/WebDAV, `smb://host:port/share[/sub]`, or an absolute local path. */
    val location: String,
    val username: String? = null,
    /** Media servers: full sync of the selected libraries (资料库模式). */
    val libraryMode: Boolean = false,
    /** Direct-mode servers: lightweight titles/versions/artwork sync so they appear in "全部" (在全部中显示). */
    val showInLibrary: Boolean = true,
    /** Library IDs chosen for library mode; empty = all video libraries. */
    val libraries: List<String> = emptyList(),
    /** Folder names skipped while scanning file sources. */
    val excluded: List<String> = emptyList(),
) {
    /** Persisted source addresses must never smuggle a password/token into Room JSON. */
    fun validateLocation() {
        if (kind == SourceKind.LOCAL) {
            require(location.startsWith('/')) { "本地来源需要绝对目录路径" }
            return
        }
        val uri = runCatching { java.net.URI(location) }.getOrNull()
            ?: throw SourceError.Invalid("来源地址无效")
        require(uri.userInfo == null && uri.rawQuery == null && uri.rawFragment == null) { "地址不能包含账号、密码或查询参数，请使用单独的凭据输入框" }
        require(!uri.host.isNullOrBlank()) { "来源地址缺少主机" }
        require(if (kind == SourceKind.SMB) uri.scheme.equals("smb", true) else uri.scheme in listOf("http", "https")) { "来源协议不支持" }
    }

    val isMediaServer get() = kind == SourceKind.JELLYFIN || kind == SourceKind.EMBY || kind == SourceKind.PLEX
    val includedInLibrary get() = libraryMode || showInLibrary
}

interface CredentialStore {
    fun password(sourceId: String): String?
    fun setPassword(sourceId: String, password: String?)
    fun session(sourceId: String): ServerSession?
    fun setSession(sourceId: String, session: ServerSession?)
    fun secret(name: String): String?
    fun setSecret(name: String, value: String?)
}

@Serializable
data class ServerSession(val token: String, val userId: String)

/** In-memory store for tests and previews. */
class MemoryCredentialStore : CredentialStore {
    private val map = mutableMapOf<String, Any?>()
    override fun password(sourceId: String) = map["pw:$sourceId"] as String?
    override fun setPassword(sourceId: String, password: String?) { map["pw:$sourceId"] = password }
    override fun session(sourceId: String) = map["s:$sourceId"] as ServerSession?
    override fun setSession(sourceId: String, session: ServerSession?) { map["s:$sourceId"] = session }
    override fun secret(name: String) = map["k:$name"] as String?
    override fun setSecret(name: String, value: String?) { map["k:$name"] = value }
}

sealed class SourceError(message: String, cause: Throwable? = null) : Exception(message, cause) {
    class AuthenticationFailed : SourceError("用户名或密码错误")
    class Unreachable(why: String, cause: Throwable? = null) : SourceError("无法连接：$why", cause)
    class NotFound(path: String) : SourceError("找不到：$path")
    class Http(val code: Int, url: String) : SourceError("服务器返回 $code（$url）")
    class Invalid(why: String) : SourceError(why)
    class Decoding(why: String) : SourceError("无法解析服务器响应：$why")
}

/** One directory entry (SourceEntry on the Mac). */
data class SourceEntry(
    val name: String,
    /** Path relative to the source root, always starting with "/". */
    val path: String,
    val isDirectory: Boolean,
    val size: Long? = null,
    val modified: Long? = null,
)

/** What the player opens: a URL plus headers, or an SMB location the custom data source handles. */
data class Playable(
    val url: String,
    val headers: Map<String, String> = emptyMap(),
    val title: String? = null,
    val resumeSeconds: Double? = null,
    val externalSubtitles: List<String> = emptyList(),
    /** Server item being played, for progress reports. */
    val serverItemId: String? = null,
    val mediaSourceId: String? = null,
)

/** File-style browsing (local / SMB / WebDAV, and folder view of servers). */
interface FileSource {
    val config: SourceConfig
    suspend fun list(path: String): List<SourceEntry>
    suspend fun playable(path: String): Playable
    /** Small text reads (NFO / subtitles), capped. */
    suspend fun read(path: String, maxBytes: Int = 1 shl 20): ByteArray
    suspend fun testConnection() { list("/") }
}

object SourcePath {
    fun components(path: String) = path.split('/').filter { it.isNotEmpty() }
    fun join(base: String, name: String) = (base.trimEnd('/') + "/" + name.trim('/')).let { if (it.startsWith("/")) it else "/$it" }
    fun parent(path: String) = components(path).dropLast(1).joinToString("/", prefix = "/")
    fun name(path: String) = components(path).lastOrNull() ?: ""
}
