package app.freefuse.sources

import app.freefuse.model.SourceKind
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import java.net.URLEncoder
import java.time.Instant
import java.time.OffsetDateTime

/** Server-side library (ServerLibraryInfo). */
data class ServerLibrary(val id: String, val name: String, val kind: Kind, val imageUrl: String?) {
    enum class Kind { MOVIES, SHOWS, MIXED, MUSIC, OTHER }
}

data class ServerVersion(
    val id: String,
    val name: String?,
    val container: String?,
    val size: Long?,
    val width: Int?,
    val height: Int?,
    val videoCodec: String?,
    val audioCodec: String?,
    val audioChannels: Int?,
    val videoRange: String?,
    val path: String?,
) {
    val label: String
        get() = name?.takeIf { it.isNotBlank() } ?: when {
            (width ?: 0) >= 3800 || (height ?: 0) >= 2000 -> "4K"
            (height ?: 0) >= 1000 -> "1080p"
            (height ?: 0) >= 700 -> "720p"
            height != null -> "${height}p"
            else -> container ?: "版本"
        }
}

/** Normalised Jellyfin / Emby item (ServerItem). Image URLs carry no token — headers authenticate them. */
data class ServerItem(
    val id: String,
    val kind: Kind,
    val title: String,
    val sortTitle: String? = null,
    val overview: String? = null,
    val year: Int? = null,
    val rating: Double? = null,
    val officialRating: String? = null,
    val posterUrl: String? = null,
    val backdropUrl: String? = null,
    val thumbUrl: String? = null,
    val logoUrl: String? = null,
    val durationSeconds: Double? = null,
    val seriesId: String? = null,
    val seriesTitle: String? = null,
    val seasonId: String? = null,
    val seasonNumber: Int? = null,
    val episodeNumber: Int? = null,
    val premiereDate: String? = null,
    val genres: List<String> = emptyList(),
    val played: Boolean = false,
    val positionSeconds: Double = 0.0,
    val lastPlayedAt: Long? = null,
    val unplayedCount: Int? = null,
    val favorite: Boolean = false,
    val versions: List<ServerVersion> = emptyList(),
    val tmdbId: Int? = null,
    val imdbId: String? = null,
    val path: String? = null,
) {
    enum class Kind { MOVIE, SERIES, SEASON, EPISODE, VIDEO, FOLDER, OTHER }
    val isPlayable get() = kind == Kind.MOVIE || kind == Kind.EPISODE || kind == Kind.VIDEO
}

/** Playback progress report (start / progress / stop). */
enum class PlaybackEvent { START, PROGRESS, STOP }

/**
 * Jellyfin + Emby client, port of JellyfinSource.swift. Same auth rules: Jellyfin ≥ 10.11 only accepts
 * `Authorization: MediaBrowser …, Token="…"`, Emby still wants `X-Emby-*` — both families are sent.
 */
class MediaServerClient(
    override val config: SourceConfig,
    private val credentials: CredentialStore,
    private val deviceId: String,
    private val deviceName: String = "Android",
    private val clientName: String = "FreeFuse",
    private val clientVersion: String = "0.1.0",
) : FileSource {
    private val kind = config.kind
    private val base: HttpUrl = config.location.trimEnd('/').toHttpUrl()
    private val json = Json { ignoreUnknownKeys = true; coerceInputValues = true }
    private var token: String? = credentials.session(config.id)?.token
    private var userId: String? = credentials.session(config.id)?.userId

    init { require(kind == SourceKind.JELLYFIN || kind == SourceKind.EMBY) { "not a Jellyfin/Emby source" } }

    // ---- Auth

    fun authorizationValue(t: String? = token): String {
        fun q(s: String) = URLEncoder.encode(s, "UTF-8").replace("+", "%20")
        var v = "MediaBrowser Client=\"${q(clientName)}\", Device=\"${q(deviceName)}\", DeviceId=\"${q(deviceId)}\", Version=\"${q(clientVersion)}\""
        if (t != null) v += ", Token=\"$t\""
        return v
    }

    /** Headers the player sends for streams and images. */
    fun authHeaders(): Map<String, String> = buildMap {
        val v = authorizationValue()
        put("X-Emby-Authorization", v)
        if (kind == SourceKind.JELLYFIN) put("Authorization", v)
        token?.let { put("X-Emby-Token", it) }
    }

    suspend fun authenticate() { if (token == null || userId == null) login() }

    suspend fun login() {
        val password = credentials.password(config.id) ?: throw SourceError.Invalid("没有保存密码")
        val body = buildJsonObject { put("Username", config.username ?: ""); put("Pw", password) }.toString()
        val req = request("/Users/AuthenticateByName", null).post(body.toRequestBody(JSON)).build()
        val resp = Http.client.send(req)
        resp.use {
            if (it.code in setOf(400, 401, 403)) throw SourceError.AuthenticationFailed()
            it.checkOk()
            val r = decode<AuthResult>(it.bytesCapped(4 shl 20))
            token = r.AccessToken ?: throw SourceError.AuthenticationFailed()
            userId = r.User?.Id ?: throw SourceError.AuthenticationFailed()
        }
        credentials.setSession(config.id, ServerSession(token!!, userId!!))
    }

    suspend fun logout() {
        if (token != null) runCatching { Http.client.send(request("/Sessions/Logout", token).post(ByteArray(0).toRequestBody()).build()).close() }
        token = null; userId = null
        credentials.setSession(config.id, null)
    }

    override suspend fun testConnection() { login(); libraries() }

    // ---- Library

    suspend fun libraries(): List<ServerLibrary> {
        authenticate()
        val r: ItemsResult = getFirst(listOf("/Users/$userId/Views", "/UserViews"), mapOf("userId" to userId))
        return r.Items.map {
            ServerLibrary(it.Id, it.Name ?: it.Id, libraryKind(it.CollectionType), image(it.Id, "Primary", it.ImageTags?.get("Primary"), 600))
        }
    }

    suspend fun items(library: ServerLibrary, offset: Int, limit: Int): List<ServerItem> {
        val types = when (library.kind) {
            ServerLibrary.Kind.MOVIES -> "Movie"; ServerLibrary.Kind.SHOWS -> "Series"; else -> "Movie,Series,Video"
        }
        val r: ItemsResult = get(itemsPath(), mapOf(
            "ParentId" to library.id, "Recursive" to "true", "IncludeItemTypes" to types, "Fields" to FIELDS,
            "SortBy" to "SortName", "SortOrder" to "Ascending", "StartIndex" to "$offset", "Limit" to "$limit",
            "userId" to if (kind == SourceKind.JELLYFIN) userId else null,
        ))
        return r.Items.map(::map)
    }

    /** Every item of a library, paged 200 at a time (bounded to 20 000 to stay safe on huge servers). */
    suspend fun allItems(library: ServerLibrary): List<ServerItem> {
        val out = mutableListOf<ServerItem>()
        while (out.size < 20_000) {
            val page = items(library, out.size, 200)
            out += page
            if (page.size < 200) break
        }
        return out
    }

    suspend fun seasons(showId: String): List<ServerItem> {
        authenticate()
        val r: ItemsResult = get("/Shows/$showId/Seasons", mapOf(
            (if (kind == SourceKind.EMBY) "UserId" else "userId") to userId, "Fields" to "Overview,PremiereDate,ProductionYear,ProviderIds",
        ))
        return r.Items.map(::map)
    }

    suspend fun episodes(showId: String, seasonId: String? = null): List<ServerItem> {
        authenticate()
        val out = mutableListOf<ServerItem>()
        while (true) {
            val r: ItemsResult = get("/Shows/$showId/Episodes", mapOf(
                (if (kind == SourceKind.EMBY) "UserId" else "userId") to userId,
                (if (kind == SourceKind.EMBY) "SeasonId" else "seasonId") to seasonId,
                "Fields" to FIELDS, "StartIndex" to "${out.size}", "Limit" to "200",
            ))
            out += r.Items.map(::map)
            if (r.Items.size < 200) break
        }
        return out
    }

    suspend fun item(id: String): ServerItem {
        authenticate()
        val d: BaseItem = getFirst(listOf("/Users/$userId/Items/$id", "/Items/$id"), mapOf("userId" to userId, "Fields" to FIELDS))
        return map(d)
    }

    suspend fun continueWatching(limit: Int = 20): List<ServerItem> {
        authenticate()
        val r: ItemsResult = getFirst(listOf("/Users/$userId/Items/Resume", "/UserItems/Resume"),
            mapOf("userId" to userId, "Limit" to "$limit", "Fields" to FIELDS, "MediaTypes" to "Video", "Recursive" to "true"))
        return r.Items.map(::map)
    }

    suspend fun nextUp(limit: Int = 20): List<ServerItem> {
        authenticate()
        val r: ItemsResult = get("/Shows/NextUp", mapOf((if (kind == SourceKind.EMBY) "UserId" else "userId") to userId, "Limit" to "$limit", "Fields" to FIELDS))
        return r.Items.map(::map)
    }

    suspend fun search(query: String, limit: Int = 40): List<ServerItem> {
        val r: ItemsResult = get(itemsPath(), mapOf(
            "searchTerm" to query, "Recursive" to "true", "IncludeItemTypes" to "Movie,Series,Episode", "Limit" to "$limit",
            "Fields" to FIELDS, "userId" to if (kind == SourceKind.JELLYFIN) userId else null,
        ))
        return r.Items.map(::map)
    }

    // ---- Playback

    /** Direct stream (`static=true`) with the auth headers; the token is never put in the URL. */
    suspend fun playable(item: ServerItem, version: ServerVersion? = null): Playable {
        authenticate()
        val full = if (item.versions.isEmpty()) item(item.id) else item
        val v = version ?: full.versions.firstOrNull()
        val url = base.newBuilder().addPathSegments("Videos/${item.id}/stream")
            .addQueryParameter("static", "true").apply { v?.id?.let { addQueryParameter("MediaSourceId", it) } }
            .addQueryParameter("DeviceId", deviceId).build()
        return Playable(url.toString(), authHeaders(), full.title, full.positionSeconds.takeIf { it > 0 },
            serverItemId = item.id, mediaSourceId = v?.id)
    }

    /** Stream for a stored item/version pair (what the library database keeps). */
    suspend fun playable(itemId: String, mediaSourceId: String?, title: String): Playable {
        authenticate()
        val url = base.newBuilder().addPathSegments("Videos/$itemId/stream")
            .addQueryParameter("static", "true").apply { mediaSourceId?.let { addQueryParameter("MediaSourceId", it) } }
            .addQueryParameter("DeviceId", deviceId).build()
        return Playable(url.toString(), authHeaders(), title, serverItemId = itemId, mediaSourceId = mediaSourceId)
    }

    suspend fun report(event: PlaybackEvent, itemId: String, mediaSourceId: String?, positionSeconds: Double, paused: Boolean = false) {
        authenticate()
        val path = when (event) {
            PlaybackEvent.START -> "/Sessions/Playing"
            PlaybackEvent.PROGRESS -> "/Sessions/Playing/Progress"
            PlaybackEvent.STOP -> "/Sessions/Playing/Stopped"
        }
        val body = buildJsonObject {
            put("ItemId", itemId)
            mediaSourceId?.let { put("MediaSourceId", it) }
            put("PositionTicks", (positionSeconds * 10_000_000).toLong())
            put("IsPaused", paused)
            put("CanSeek", true)
            put("PlayMethod", "DirectStream")
        }.toString()
        send(request(path, token).post(body.toRequestBody(JSON)))
    }

    suspend fun setPlayed(itemId: String, played: Boolean) {
        authenticate()
        val b = request("/Users/$userId/PlayedItems/$itemId", token)
        send(if (played) b.post(ByteArray(0).toRequestBody()) else b.delete())
    }

    suspend fun setFavorite(itemId: String, favorite: Boolean) {
        authenticate()
        val b = request("/Users/$userId/FavoriteItems/$itemId", token)
        send(if (favorite) b.post(ByteArray(0).toRequestBody()) else b.delete())
    }

    // ---- FileSource: "/" → libraries, "/<lib>" → children, …

    override suspend fun list(path: String): List<SourceEntry> {
        val comps = SourcePath.components(path)
        if (comps.isEmpty()) return libraries().map { SourceEntry(it.name, "/" + it.id, true) }
        val r: ItemsResult = get(itemsPath(), mapOf(
            "ParentId" to comps.last(), "Fields" to FIELDS, "SortBy" to "IsFolder,SortName", "SortOrder" to "Ascending",
            "userId" to if (kind == SourceKind.JELLYFIN) userId else null,
        ))
        return r.Items.map { d ->
            SourceEntry(d.Name ?: d.Id, SourcePath.join(path, d.Id), d.IsFolder ?: (d.MediaSources == null), d.MediaSources?.firstOrNull()?.Size)
        }
    }

    override suspend fun playable(path: String): Playable = playable(item(SourcePath.name(path)))

    override suspend fun read(path: String, maxBytes: Int): ByteArray = throw SourceError.Invalid("服务器来源不支持直接读取文件")

    // ---- Internals

    private suspend fun itemsPath(): String { authenticate(); return if (kind == SourceKind.EMBY) "/Users/$userId/Items" else "/Items" }

    private fun request(path: String, t: String?, query: Map<String, String?> = emptyMap()): Request.Builder {
        val url = base.newBuilder().addPathSegments(path.trimStart('/')).apply {
            query.forEach { (k, v) -> if (v != null) addQueryParameter(k, v) }
        }.build()
        return Request.Builder().url(url).header("Accept", "application/json").apply {
            val v = authorizationValue(t)
            header("X-Emby-Authorization", v)
            if (kind == SourceKind.JELLYFIN) header("Authorization", v)
            if (t != null) header("X-Emby-Token", t)
        }
    }

    private suspend inline fun <reified T> get(path: String, query: Map<String, String?>): T {
        authenticate()
        return decode(send(request(path, token, query)))
    }

    /** Try routes in order, falling through on 404 (newer Jellyfin dropped some `/Users/{id}/…` routes). */
    private suspend inline fun <reified T> getFirst(paths: List<String>, query: Map<String, String?>): T {
        var last: Exception = SourceError.NotFound(paths.first())
        for (p in paths) {
            try { return get(p, query) } catch (e: SourceError.NotFound) { last = e }
        }
        throw last
    }

    /** Sends with the current token; on 401 logs in again once and retries. */
    private suspend fun send(b: Request.Builder): ByteArray {
        val first = Http.client.send(b.build())
        if (first.code == 401 && credentials.password(config.id) != null) {
            first.close()
            token = null; login()
            val v = authorizationValue()
            b.header("X-Emby-Authorization", v).header("X-Emby-Token", token!!)
            if (kind == SourceKind.JELLYFIN) b.header("Authorization", v)
            return Http.client.send(b.build()).use { it.checkOk().bytesCapped(64 shl 20) }
        }
        return first.use { it.checkOk().bytesCapped(64 shl 20) }
    }

    private inline fun <reified T> decode(bytes: ByteArray): T = try {
        json.decodeFromString<T>(bytes.decodeToString())
    } catch (e: Exception) { throw SourceError.Decoding("${T::class.simpleName}: ${e.message?.take(200)}") }

    private fun image(itemId: String, type: String, tag: String?, maxWidth: Int): String? = tag?.let {
        base.newBuilder().addPathSegments("Items/$itemId/Images/$type").addQueryParameter("tag", it)
            .addQueryParameter("maxWidth", "$maxWidth").addQueryParameter("quality", "90").build().toString()
    }

    private fun map(d: BaseItem): ServerItem {
        var poster = image(d.Id, "Primary", d.ImageTags?.get("Primary"), 600)
        if (d.Type == "Episode" || d.Type == "Season") {
            poster = d.SeriesId?.let { image(it, "Primary", d.SeriesPrimaryImageTag, 600) } ?: poster
        }
        var backdrop = image(d.Id, "Backdrop", d.BackdropImageTags?.firstOrNull(), 1920)
        if (backdrop == null) d.ParentBackdropItemId?.let { backdrop = image(it, "Backdrop", d.ParentBackdropImageTags?.firstOrNull(), 1920) }
        val thumb = image(d.Id, if (d.Type == "Episode") "Primary" else "Thumb", if (d.Type == "Episode") d.ImageTags?.get("Primary") else d.ImageTags?.get("Thumb"), 800)
        val logo = image(d.Id, "Logo", d.ImageTags?.get("Logo"), 800)
            ?: d.ParentLogoItemId?.let { image(it, "Logo", d.ParentLogoImageTag, 800) }
        return ServerItem(
            id = d.Id,
            kind = when (d.Type) {
                "Movie" -> ServerItem.Kind.MOVIE; "Series" -> ServerItem.Kind.SERIES; "Season" -> ServerItem.Kind.SEASON
                "Episode" -> ServerItem.Kind.EPISODE; "Video" -> ServerItem.Kind.VIDEO
                "Folder", "CollectionFolder", "BoxSet" -> ServerItem.Kind.FOLDER; else -> ServerItem.Kind.OTHER
            },
            title = d.Name ?: d.Id, sortTitle = d.SortName, overview = d.Overview, year = d.ProductionYear,
            rating = d.CommunityRating, officialRating = d.OfficialRating, posterUrl = poster, backdropUrl = backdrop,
            thumbUrl = thumb, logoUrl = logo, durationSeconds = d.RunTimeTicks?.let { it / 10_000_000.0 },
            seriesId = d.SeriesId, seriesTitle = d.SeriesName, seasonId = d.SeasonId,
            seasonNumber = if (d.Type == "Season") d.IndexNumber else d.ParentIndexNumber,
            episodeNumber = if (d.Type == "Episode") d.IndexNumber else null,
            premiereDate = d.PremiereDate?.take(10), genres = d.Genres ?: emptyList(),
            played = d.UserData?.Played ?: false,
            positionSeconds = (d.UserData?.PlaybackPositionTicks ?: 0) / 10_000_000.0,
            lastPlayedAt = d.UserData?.LastPlayedDate?.let { runCatching { OffsetDateTime.parse(it).toInstant().toEpochMilli() }.getOrNull() ?: runCatching { Instant.parse(it).toEpochMilli() }.getOrNull() },
            unplayedCount = d.UserData?.UnplayedItemCount, favorite = d.UserData?.IsFavorite ?: false,
            versions = d.MediaSources.orEmpty().map { s ->
                val video = s.MediaStreams?.firstOrNull { it.Type == "Video" }
                val audio = s.MediaStreams?.firstOrNull { it.Type == "Audio" && (it.IsDefault ?: false) } ?: s.MediaStreams?.firstOrNull { it.Type == "Audio" }
                ServerVersion(s.Id, s.Name?.takeIf { (d.MediaSources?.size ?: 0) > 1 }, s.Container, s.Size, video?.Width, video?.Height,
                    video?.Codec, audio?.Codec, audio?.Channels, video?.VideoRangeType ?: video?.VideoRange, s.Path)
            },
            tmdbId = d.ProviderIds?.entries?.firstOrNull { it.key.equals("Tmdb", true) }?.value?.toIntOrNull(),
            imdbId = d.ProviderIds?.entries?.firstOrNull { it.key.equals("Imdb", true) }?.value,
            path = d.Path,
        )
    }

    private fun libraryKind(c: String?) = when (c?.lowercase()) {
        "movies" -> ServerLibrary.Kind.MOVIES; "tvshows" -> ServerLibrary.Kind.SHOWS
        "music" -> ServerLibrary.Kind.MUSIC; null, "mixed", "homevideos", "folders" -> ServerLibrary.Kind.MIXED
        else -> ServerLibrary.Kind.OTHER
    }

    companion object {
        const val FIELDS = "ProviderIds,Overview,Genres,MediaSources,MediaStreams,PremiereDate,SortName,ProductionYear,Path,ChildCount"
        private val JSON = "application/json".toMediaType()
    }

    // ---- DTOs (field names as the server sends them)

    @Serializable private class AuthResult(val User: UserDto? = null, val AccessToken: String? = null)
    @Serializable private class UserDto(val Id: String)
    @Serializable private class ItemsResult(val Items: List<BaseItem> = emptyList(), val TotalRecordCount: Int? = null)
    @Serializable private class UserData(
        val Played: Boolean? = null, val PlaybackPositionTicks: Long? = null, val UnplayedItemCount: Int? = null,
        val IsFavorite: Boolean? = null, val LastPlayedDate: String? = null,
    )
    @Serializable private class Stream(
        val Type: String? = null, val Codec: String? = null, val Language: String? = null, val IsDefault: Boolean? = null,
        val Width: Int? = null, val Height: Int? = null, val Channels: Int? = null, val VideoRange: String? = null, val VideoRangeType: String? = null,
    )
    @Serializable private class MediaSource(
        val Id: String, val Name: String? = null, val Path: String? = null, val Container: String? = null,
        val Size: Long? = null, val MediaStreams: List<Stream>? = null,
    )
    @Serializable private class BaseItem(
        val Id: String, val Name: String? = null, val SortName: String? = null, val Type: String? = null,
        val CollectionType: String? = null, val IsFolder: Boolean? = null, val Overview: String? = null,
        val ProductionYear: Int? = null, val CommunityRating: Double? = null, val OfficialRating: String? = null,
        val RunTimeTicks: Long? = null, val PremiereDate: String? = null, val Genres: List<String>? = null,
        val SeriesId: String? = null, val SeriesName: String? = null, val SeasonId: String? = null,
        val IndexNumber: Int? = null, val ParentIndexNumber: Int? = null,
        val ImageTags: Map<String, String>? = null, val BackdropImageTags: List<String>? = null,
        val ParentBackdropItemId: String? = null, val ParentBackdropImageTags: List<String>? = null,
        val SeriesPrimaryImageTag: String? = null, val ParentLogoItemId: String? = null, val ParentLogoImageTag: String? = null,
        val UserData: UserData? = null, val MediaSources: List<MediaSource>? = null,
        val ProviderIds: Map<String, String>? = null, val Path: String? = null,
    )
}
