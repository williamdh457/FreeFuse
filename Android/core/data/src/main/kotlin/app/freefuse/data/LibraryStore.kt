package app.freefuse.data

import app.freefuse.library.LibraryRepository
import app.freefuse.library.MovieQuery
import app.freefuse.library.PlayerEvent
import app.freefuse.library.parsing.FilenameParser
import app.freefuse.library.parsing.TitleNormalizer
import app.freefuse.model.CastEntry
import app.freefuse.model.ContinueItem
import app.freefuse.model.EpisodeItem
import app.freefuse.model.FileEntry
import app.freefuse.model.HomeData
import app.freefuse.model.MediaRef
import app.freefuse.model.MovieDetail
import app.freefuse.model.MovieItem
import app.freefuse.model.PlayRequest
import app.freefuse.model.Rating
import app.freefuse.model.SearchHit
import app.freefuse.model.SeasonItem
import app.freefuse.model.SeriesDetail
import app.freefuse.model.SeriesItem
import app.freefuse.model.SourceInfo
import app.freefuse.model.SourceKind
import app.freefuse.model.VersionInfo
import app.freefuse.sources.MediaServerClient
import app.freefuse.sources.PlaybackEvent
import app.freefuse.sources.SourceConfig
import app.freefuse.sources.SourceError
import app.freefuse.sources.SourceFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import java.time.LocalDate
import java.util.UUID
import kotlin.random.Random

/** Scope filter (LibraryScope on the Mac): null = every source. */
data class Scope(val sourceIDs: List<String>? = null, val hideOffline: Boolean = false)

/**
 * The real library: Room + source clients. Implements the UI contract and owns source management,
 * scanning and the server round-trips (played state, progress reports).
 */
class LibraryStore(
    private val db: LibraryDatabase,
    val credentials: KeystoreCredentialStore,
    val factory: SourceFactory,
    artworkDirectory: java.io.File? = null,
) : LibraryRepository {
    private val dao = db.dao()
    private val indexer = LibraryIndexer(db, factory, credentials, artworkDirectory?.let(::MetadataArtworkCache))
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val scanLocks = mutableMapOf<String, Mutex>()

    private val _revision = MutableStateFlow(0)
    override val revision: StateFlow<Int> = _revision.asStateFlow()
    private fun bump() = _revision.update { it + 1 }

    private val _scanning = MutableStateFlow<Set<String>>(emptySet())
    val scanning: StateFlow<Set<String>> = _scanning.asStateFlow()
    private val _lastError = MutableStateFlow<Map<String, String>>(emptyMap())
    val lastError: StateFlow<Map<String, String>> = _lastError.asStateFlow()

    var filter = Scope()
        set(value) { field = value; bump() }

    private val all get() = filter.sourceIDs == null
    private val ids get() = filter.sourceIDs ?: emptyList()

    // ================================================================ sources

    suspend fun configs(): List<SourceConfig> = dao.sources().mapNotNull { config(it) }
    private fun config(row: SourceRow) = runCatching { json.decodeFromString<SourceConfig>(row.config) }.getOrNull()
    suspend fun config(id: String) = dao.source(id)?.let(::config)

    /** Tests the connection first (wrong password never gets saved), then stores it and starts indexing. */
    suspend fun addSource(config: SourceConfig, password: String?): SourceConfig = withContext(Dispatchers.IO) {
        val c = if (config.id.isBlank()) config.copy(id = UUID.randomUUID().toString()) else config
        c.validateLocation()
        val existingConfig = config(c.id)
        require(existingConfig == null || existingConfig.kind == c.kind) { "同一来源不能更换协议类型" }
        val previous = credentials.password(c.id)
        val previousSession = credentials.session(c.id)
        if (password != null) credentials.setPassword(c.id, password)
        try {
            factory.forget(c.id)
            val client = factory.get(c)
            if (client is MediaServerClient) client.login() else client.testConnection()
        } catch (e: Exception) {
            credentials.setPassword(c.id, previous)
            credentials.setSession(c.id, previousSession)
            factory.forget(c.id)
            throw e
        }
        val existing = dao.source(c.id)
        dao.upsertSource(SourceRow(
            id = c.id, name = c.name, kind = c.kind.name, config = json.encodeToString(c),
            createdAt = existing?.createdAt ?: System.currentTimeMillis(), lastScannedAt = existing?.lastScannedAt,
            sortOrder = existing?.sortOrder ?: dao.sources().size,
        ))
        bump()
        if (c.includedInLibrary) refresh(c.id)
        c
    }

    suspend fun removeSource(id: String): Unit = withContext(Dispatchers.IO) {
        (factory.get(config(id) ?: return@withContext) as? MediaServerClient)?.let { runCatching { it.logout() } }
        factory.forget(id)
        credentials.forget(id)
        dao.removeSource(id)
        bump()
    }

    /** Indexes one source in the background; repeated calls while it runs are ignored. */
    fun refresh(id: String): Job = scope.launch {
        val lock = synchronized(scanLocks) { scanLocks.getOrPut(id) { Mutex() } }
        if (lock.isLocked) return@launch
        lock.withLock {
            val c = config(id) ?: return@withLock
            if (!c.includedInLibrary) return@withLock
            _scanning.update { it + id }
            bump()
            try {
                val result = indexer.index(c)
                if (result.warnings.isNotEmpty()) _lastError.update { it + (id to result.warnings.first()) }
                dao.setOnline(id, true, null)
                if (result.warnings.isEmpty()) _lastError.update { it - id }
            } catch (e: CancellationException) { throw e } catch (e: Exception) {
                // Unreachable = offline (files stay, greyed out); anything else is just an error.
                if (e is SourceError.Unreachable) dao.setOnline(id, false, e.message)
                _lastError.update { it + (id to (e.message ?: e.javaClass.simpleName)) }
            } finally {
                _scanning.update { it - id }
                bump()
            }
        }
    }

    fun metadataChanged() = scope.launch { indexer.clearMetadataCache(); refreshAll() }

    fun refreshAll() = scope.launch { dao.sources().filter { it.isEnabled }.forEach { refresh(it.id) } }

    override suspend fun sources(): List<SourceInfo> = dao.sources().mapNotNull { row ->
        val c = config(row) ?: return@mapNotNull null
        SourceInfo(row.id, row.name, c.kind, c.location, row.isOnline, c.includedInLibrary)
    }

    override suspend fun browse(sourceId: String, path: String): List<FileEntry> = withContext(Dispatchers.IO) {
        val c = config(sourceId) ?: throw SourceError.NotFound(sourceId)
        val source = factory.get(c)
        val entries = try { source.list(path) } catch (e: SourceError.Unreachable) {
            dao.setOnline(sourceId, false, e.message); bump(); throw e
        }
        entries.map {
            FileEntry(it.name, it.path, it.isDirectory, it.size, it.modified,
                playable = !it.isDirectory && (c.isMediaServer || FilenameParser.isVideoFile(it.name)))
        }
    }

    override suspend fun playFile(sourceId: String, path: String): PlayRequest = withContext(Dispatchers.IO) {
        val c = config(sourceId) ?: throw SourceError.NotFound(sourceId)
        val p = factory.get(c).playable(path)
        val file = dao.file(sourceId, path)
        PlayRequest(p.title ?: path.substringAfterLast('/'), p.url, null, p.resumeSeconds ?: 0.0, p.headers,
            sourceId = sourceId, serverItemId = p.serverItemId, mediaSourceId = p.mediaSourceId, mediaFileId = file?.id)
    }

    // ================================================================ lists

    private fun ratings(rating: Double?, source: String?): List<Rating> =
        rating?.takeIf { it > 0 }?.let { listOf(Rating(when (source) { "tmdb" -> "TMDB"; "tvmaze" -> "TVmaze"; else -> "评分" }, "%.1f".format(it))) } ?: emptyList()

    private fun resolution(h: Int?) = when {
        h == null || h <= 0 -> null
        h >= 2000 -> "4K"
        h >= 1000 -> "1080p"
        h >= 700 -> "720p"
        else -> "SD"
    }

    private fun progress(position: Double?, duration: Double?, watched: Boolean?) =
        if (watched != true && position != null && position > 0 && duration != null && duration > 0) (position / duration).coerceIn(0.0, 1.0) else null

    private fun MovieListRow.item() = MovieItem(
        id, title, year, overview, posterURL, backdropURL, logoURL, runtime,
        genres.split(LibraryIndexer.GENRE_SEP).filter { it.isNotBlank() }, ratings(rating, metadataSource),
        resolution(maxHeight), hdrType, progress(position, duration, isWatched), position?.takeIf { it > 0 && isWatched != true },
        isWatched == true, isFavorite, isWatchlisted, playableCount == 0, versionCount, trailerURL,
    )

    private fun SeriesListRow.item() = SeriesItem(
        id, title, year, overview, posterURL, backdropURL, logoURL,
        genres.split(LibraryIndexer.GENRE_SEP).filter { it.isNotBlank() }, ratings(rating, metadataSource),
        episodeCount, watchedCount, isFavorite, isWatchlisted, playableCount == 0, network,
    )

    private fun EpisodeListRow.item() = EpisodeItem(
        id, seriesID, seriesTitle, seasonNumber, episodeNumber, title, overview, stillURL, runtime, airDate,
        progress(position, duration, isWatched), position?.takeIf { it > 0 && isWatched != true }, isWatched == true, playableCount == 0,
    )

    private suspend fun allMovies() = dao.movies(all, ids, filter.hideOffline).map { it.item() to it }
    private suspend fun allSeries() = dao.series(all, ids, filter.hideOffline).map { it.item() to it }

    override suspend fun movies(query: MovieQuery): List<MovieItem> {
        val rows = allMovies()
        return when (query) {
            MovieQuery.All -> rows.map { it.first }
            MovieQuery.RecentlyAdded -> rows.sortedByDescending { it.second.addedAt }.map { it.first }
            MovieQuery.Unwatched -> rows.map { it.first }.filter { !it.watched }
            MovieQuery.TopRated -> rows.filter { (it.second.rating ?: 0.0) >= 7.0 }.sortedByDescending { it.second.rating }.map { it.first }
            MovieQuery.Favorites -> rows.map { it.first }.filter { it.favorite }
            MovieQuery.Watchlist -> rows.map { it.first }.filter { it.watchlisted }
            is MovieQuery.Genre -> rows.map { it.first }.filter { query.name in it.genres }
        }
    }

    override suspend fun series(): List<SeriesItem> = allSeries().map { it.first }

    override suspend fun genres(): List<String> =
        (allMovies().flatMap { it.first.genres } + allSeries().flatMap { it.first.genres }).groupingBy { it }.eachCount()
            .entries.sortedByDescending { it.value }.map { it.key }

    override suspend fun home(): HomeData {
        val movies = allMovies()
        val series = allSeries()
        val cont = mutableListOf<Pair<Long, ContinueItem>>()
        movies.filter { it.first.progress != null }.forEach { (m, r) ->
            cont += (r.lastPlayedAt ?: 0L) to ContinueItem(m.ref, m.title, m.year?.toString(), m.posterUrl, m.backdropUrl, m.logoUrl,
                m.overview, m.progress, m.positionSeconds, offline = m.offline)
        }
        for (sid in dao.recentlyPlayedSeries(20)) {
            val eps = dao.episodes(sid, all, ids)
            val s = series.firstOrNull { it.first.id == sid }?.first ?: continue
            val pick = nextUp(eps) ?: continue
            val (ep, row) = pick
            if (ep.watched) continue
            val playedAt = eps.mapNotNull { it.lastPlayedAt }.maxOrNull() ?: 0L
            cont += playedAt to ContinueItem(ep.ref, s.title, "${ep.code} · ${ep.displayTitle}", ep.stillUrl ?: s.backdropUrl,
                row.seriesBackdrop ?: s.backdropUrl, row.seriesLogo, ep.overview, ep.progress, ep.positionSeconds,
                isUpNext = ep.progress == null, offline = ep.offline)
        }
        val movieItems = movies.map { it.first }
        val daySeed = LocalDate.now().toEpochDay()
        return HomeData(
            continueWatching = cont.sortedByDescending { it.first }.map { it.second }.take(20),
            recentMovies = movies.sortedByDescending { it.second.addedAt }.map { it.first }.take(20),
            recentSeries = series.sortedByDescending { it.second.lastAdded ?: 0 }.map { it.first }.take(20),
            picks = movieItems.filter { !it.offline }.shuffled(Random(daySeed)).take(12),
            unwatched = movieItems.filter { !it.watched }.take(20),
            favorites = movieItems.filter { it.favorite },
            watchlist = movieItems.filter { it.watchlisted },
        )
    }

    /** Infuse rule: an episode in progress, else the one after the last watched, else the first unwatched. */
    private fun nextUp(eps: List<EpisodeListRow>): Pair<EpisodeItem, EpisodeListRow>? {
        val items = eps.map { it.item() to it }
        items.filter { it.first.progress != null }.maxByOrNull { it.second.lastPlayedAt ?: 0 }?.let { return it }
        val lastWatched = items.filter { it.first.watched }.maxByOrNull { it.second.lastPlayedAt ?: 0 }
        if (lastWatched != null) {
            val i = items.indexOf(lastWatched)
            items.drop(i + 1).firstOrNull { !it.first.watched }?.let { return it }
        }
        return items.firstOrNull { !it.first.watched } ?: items.firstOrNull()
    }

    override suspend fun movie(id: Long): MovieDetail? {
        val (m, _) = allMovies().firstOrNull { it.first.id == id } ?: dao.movies(true, emptyList(), false).firstOrNull { it.id == id }?.let { it.item() to it } ?: return null
        val similar = if (m.genres.isEmpty()) emptyList() else allMovies().map { it.first }.filter { it.id != id && it.genres.any { g -> g in m.genres } }.take(12)
        return MovieDetail(m, cast(id, null), versions(id, null), emptyList(), similar)
    }

    override suspend fun seriesDetail(id: Long): SeriesDetail? {
        val s = allSeries().firstOrNull { it.first.id == id }?.first ?: dao.series(true, emptyList(), false).firstOrNull { it.id == id }?.item() ?: return null
        val eps = dao.episodes(id, all, ids)
        val seasons = eps.groupBy { it.seasonNumber }.map { (n, list) ->
            SeasonItem(id * 1000 + n, id, n, null, null, list.size, list.count { it.isWatched == true })
        }.sortedBy { if (it.number == 0) Int.MAX_VALUE else it.number }
        return SeriesDetail(s, seasons, cast(null, id), nextUp(eps)?.first)
    }

    override suspend fun episodes(seriesId: Long, season: Int): List<EpisodeItem> =
        dao.episodes(seriesId, all, ids).filter { it.seasonNumber == season }.map { it.item() }

    override suspend fun episode(id: Long): EpisodeItem? = dao.episode(id)?.item()?.let { e ->
        e.copy(offline = dao.versions(null, id).none { it.playable })
    }

    override suspend fun search(query: String): List<SearchHit> {
        val q = query.trim()
        if (q.isEmpty()) return emptyList()
        val key = TitleNormalizer.matchKey(q, null)
        fun hit(title: String) = title.contains(q, ignoreCase = true) || (key.isNotEmpty() && TitleNormalizer.matchKey(title, null).contains(key))
        return allMovies().map { it.first }.filter { hit(it.title) }.map { SearchHit.Movie(it) } +
            allSeries().map { it.first }.filter { hit(it.title) }.map { SearchHit.Series(it) }
    }

    private suspend fun cast(movieID: Long?, seriesID: Long?) =
        dao.credits(movieID, seriesID).map { CastEntry(it.name, it.role, it.character, it.profileURL) }

    private val VersionRow.playable get() = !isMissing && isOnline && isEnabled

    private suspend fun versions(movieID: Long?, episodeID: Long?): List<VersionInfo> =
        orderedVersions(movieID, episodeID).map { v ->
            VersionInfo(
                v.fileID, v.versionLabel ?: resolution(v.height) ?: v.sourceName, v.sourceName,
                runCatching { SourceKind.valueOf(v.sourceKind) }.getOrDefault(SourceKind.LOCAL), v.fileName,
                v.size.takeIf { it > 0 }, v.videoCodec, listOfNotNull(v.audioCodec, v.audioChannels?.let { ch -> channels(ch) }).joinToString(" ").ifEmpty { null },
                resolution(v.height), v.hdrType, v.playable,
            )
        }

    private fun channels(n: Int) = when (n) { 1 -> "单声道"; 2 -> "立体声"; 6 -> "5.1"; 8 -> "7.1"; else -> "${n}ch" }

    /** Mac ordering: playable > last played file > current scope > local > quality. */
    private suspend fun orderedVersions(movieID: Long?, episodeID: Long?): List<VersionRow> {
        val last = (if (movieID != null) dao.moviePlayback(movieID) else episodeID?.let { dao.episodePlayback(it) })?.mediaFileID
        val inScope = filter.sourceIDs?.toSet()
        return dao.versions(movieID, episodeID).sortedWith(
            compareByDescending<VersionRow> { it.playable }
                .thenByDescending { it.fileID == last }
                .thenByDescending { inScope == null || it.sourceID in inScope }
                .thenByDescending { it.sourceKind == SourceKind.LOCAL.name }
                .thenByDescending { it.height ?: 0 }
        )
    }

    // ================================================================ user state

    private suspend fun episodeIDs(ref: MediaRef): List<Long> = when (ref) {
        is MediaRef.Episode -> listOf(ref.id)
        is MediaRef.Series -> dao.episodeIDs(ref.id)
        is MediaRef.Movie -> emptyList()
    }

    override suspend fun setWatched(ref: MediaRef, watched: Boolean) {
        val now = System.currentTimeMillis()
        suspend fun apply(movieID: Long?, episodeID: Long?) {
            val p = if (movieID != null) dao.moviePlayback(movieID) else dao.episodePlayback(episodeID!!)
            dao.upsertPlayback(PlaybackRow(
                id = p?.id ?: 0, movieID = movieID, episodeID = episodeID, mediaFileID = p?.mediaFileID, position = 0.0,
                duration = p?.duration, isWatched = watched, playCount = (p?.playCount ?: 0) + if (watched) 1 else 0,
                lastPlayedAt = if (watched) now else p?.lastPlayedAt, updatedAt = now,
            ))
            pushPlayed(dao.versions(movieID, episodeID), watched)
        }
        if (ref is MediaRef.Movie) apply(ref.id, null) else episodeIDs(ref).forEach { apply(null, it) }
        bump()
    }

    /** Writes played state back to every server that holds a copy (best effort, off the UI path). */
    private fun pushPlayed(versions: List<VersionRow>, played: Boolean) {
        versions.filter { it.serverItemID != null }.distinctBy { it.sourceID to it.serverItemID }.forEach { v ->
            scope.launch {
                val c = config(v.sourceID) ?: return@launch
                runCatching { (factory.get(c) as? MediaServerClient)?.setPlayed(v.serverItemID!!, played) }
            }
        }
    }

    override suspend fun setFavorite(ref: MediaRef, favorite: Boolean) {
        val (m, s) = when (ref) { is MediaRef.Movie -> ref.id to null; is MediaRef.Series -> null to ref.id; is MediaRef.Episode -> return }
        if (favorite) dao.addFavorite(FavoriteRow(movieID = m, seriesID = s, createdAt = System.currentTimeMillis())) else dao.removeFavorite(m, s)
        bump()
    }

    override suspend fun setWatchlisted(ref: MediaRef, on: Boolean) {
        val (m, s) = when (ref) { is MediaRef.Movie -> ref.id to null; is MediaRef.Series -> null to ref.id; is MediaRef.Episode -> return }
        if (on) dao.addWatchlist(WatchlistRow(movieID = m, seriesID = s, createdAt = System.currentTimeMillis())) else dao.removeWatchlist(m, s)
        bump()
    }

    private val lastFile = mutableMapOf<MediaRef, Long>()

    override suspend fun saveProgress(ref: MediaRef, positionSeconds: Double, durationSeconds: Double) {
        val (movieID, episodeID) = when (ref) { is MediaRef.Movie -> ref.id to null; is MediaRef.Episode -> null to ref.id; is MediaRef.Series -> return }
        val now = System.currentTimeMillis()
        val p = if (movieID != null) dao.moviePlayback(movieID) else dao.episodePlayback(episodeID!!)
        // Same as the Mac (LibraryStore.watchedThreshold): 90% marks it watched and resets the position.
        val finished = durationSeconds > 0 && positionSeconds >= durationSeconds * 0.9
        dao.upsertPlayback(PlaybackRow(
            id = p?.id ?: 0, movieID = movieID, episodeID = episodeID, mediaFileID = lastFile[ref] ?: p?.mediaFileID,
            position = if (finished) 0.0 else positionSeconds, duration = durationSeconds.takeIf { it > 0 } ?: p?.duration,
            isWatched = finished || (p?.isWatched == true && positionSeconds < 1), playCount = (p?.playCount ?: 0) + if (finished && p?.isWatched != true) 1 else 0,
            lastPlayedAt = now, updatedAt = now,
        ))
        if (finished && p?.isWatched != true) pushPlayed(dao.versions(movieID, episodeID), true)
        bump()
    }

    override suspend fun playbackEvent(request: PlayRequest, event: PlayerEvent, positionSeconds: Double, paused: Boolean) {
        val item = request.serverItemId ?: return
        val c = config(request.sourceId ?: return) ?: return
        val client = factory.get(c) as? MediaServerClient ?: return
        val e = when (event) { PlayerEvent.START -> PlaybackEvent.START; PlayerEvent.PROGRESS -> PlaybackEvent.PROGRESS; PlayerEvent.STOP -> PlaybackEvent.STOP }
        scope.launch { runCatching { client.report(e, item, request.mediaSourceId, positionSeconds, paused) } }
    }

    // ================================================================ play

    override suspend fun playRequest(ref: MediaRef, fromStart: Boolean): PlayRequest? = when (ref) {
        is MediaRef.Series -> seriesDetail(ref.id)?.nextUp?.let { playRequest(it.ref, fromStart) }
        is MediaRef.Movie -> {
            val m = movie(ref.id) ?: return null
            open(ref, ref.id, null, m.movie.title, m.movie.year?.toString(), fromStart)
        }
        is MediaRef.Episode -> {
            val e = episode(ref.id) ?: return null
            open(ref, null, ref.id, e.seriesTitle, "${e.code} · ${e.displayTitle}", fromStart)
        }
    }

    private suspend fun open(ref: MediaRef, movieID: Long?, episodeID: Long?, title: String, subtitle: String?, fromStart: Boolean): PlayRequest? = withContext(Dispatchers.IO) {
        val versions = orderedVersions(movieID, episodeID).filter { it.playable }
        val p = if (movieID != null) dao.moviePlayback(movieID) else dao.episodePlayback(episodeID!!)
        val start = if (fromStart || p?.isWatched == true) 0.0 else p?.position ?: 0.0
        var lastError: Exception? = null
        for (v in versions) {
            val c = config(v.sourceID) ?: continue
            try {
                val source = factory.get(c)
                val playable = if (v.serverItemID != null && source is MediaServerClient) source.playable(v.serverItemID, v.serverMediaSourceID, title)
                    else source.playable(v.path)
                lastFile[ref] = v.fileID
                return@withContext PlayRequest(title, playable.url, subtitle, start, playable.headers, ref,
                    sourceId = v.sourceID, serverItemId = playable.serverItemId, mediaSourceId = playable.mediaSourceId, mediaFileId = v.fileID,
                    alternatives = versions.filter { it.fileID != v.fileID }.map { it.sourceName }.distinct())
            } catch (e: CancellationException) { throw e } catch (e: SourceError.Unreachable) {
                // Re-checked once and still offline: mark it and try the next copy (never silently for a chosen version).
                dao.setOnline(v.sourceID, false, e.message); bump(); lastError = e
            } catch (e: Exception) { lastError = e }
        }
        if (lastError != null && versions.isNotEmpty()) throw lastError
        null
    }
}
