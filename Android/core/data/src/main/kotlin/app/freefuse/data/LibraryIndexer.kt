package app.freefuse.data

import androidx.room.withTransaction
import app.freefuse.library.parsing.FilenameParser
import app.freefuse.library.parsing.ParsedMedia
import app.freefuse.library.parsing.TitleNormalizer
import app.freefuse.model.MediaKind
import app.freefuse.sources.MediaServerClient
import app.freefuse.sources.ServerItem
import app.freefuse.sources.ServerLibrary
import app.freefuse.sources.ServerVersion
import app.freefuse.sources.SourceConfig
import app.freefuse.sources.SourceEntry
import app.freefuse.sources.SourceError
import app.freefuse.sources.SourceFactory
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.withLock
import kotlin.coroutines.coroutineContext

data class ScanResult(val files: Int, val added: Int, val missing: Int, val complete: Boolean, val warnings: List<String>)

/**
 * Indexes one source into the database (LibraryScanner + ServerLibrarySync on the Mac).
 * Semantics kept from the Mac:
 * - files are marked missing only after a complete walk (any failed sub-listing ⇒ nothing marked);
 * - an unreachable root means the source is offline, which is not the same as its files being missing;
 * - only `server:`-prefixed rows are owned by a server; local copies fill gaps or merge into a server
 *   row when title + year match exactly one of them.
 */
class LibraryIndexer(private val db: LibraryDatabase, private val factory: SourceFactory, private val credentials: app.freefuse.sources.CredentialStore, private val artwork: MetadataArtworkCache? = null) {
    private val dao = db.dao()
    private val online = app.freefuse.sources.metadata.OnlineMetadata(credentials)
    suspend fun clearMetadataCache() = online.clear()


    /** One source at a time: merging across sources depends on what the others already wrote. */
    private val gate = kotlinx.coroutines.sync.Mutex()

    suspend fun index(config: SourceConfig): ScanResult = gate.withLock {
        if (config.isMediaServer) syncServer(config) else scanFiles(config)
    }

    // ---------------------------------------------------------------- file sources

    private suspend fun scanFiles(config: SourceConfig): ScanResult {
        val source = factory.get(config)
        val token = System.currentTimeMillis()
        val warnings = mutableListOf<String>()
        val root = try { source.list("/") } catch (e: CancellationException) { throw e } catch (e: Exception) {
            throw if (e is SourceError) e else SourceError.Unreachable(e.message ?: e.javaClass.simpleName, e)
        }
        var complete = true
        var files = 0
        var added = 0
        val excluded = config.excluded.map { it.lowercase() }.toSet()

        suspend fun visit(entries: List<SourceEntry>, depth: Int, inheritedShow: app.freefuse.sources.metadata.Metadata? = null) {
            suspend fun image(name: String?): String? {
                val entry = entries.firstOrNull { !it.isDirectory && it.name.equals(name, true) } ?: return null
                return try { artwork?.image(source, entry) }
                catch (e: CancellationException) { throw e }
                catch (_: Exception) { null }
            }
            suspend fun readNfo(entry: SourceEntry?): app.freefuse.sources.metadata.Metadata? {
                if (entry == null) return null
                return try {
                    val m = app.freefuse.sources.metadata.Nfo.parse(source.read(entry.path, app.freefuse.sources.metadata.Nfo.MAX_BYTES))
                    m.copy(poster = image(m.posterFile) ?: m.poster, backdrop = image(m.backdropFile) ?: m.backdrop)
                }
                catch (e: CancellationException) { throw e }
                catch (e: Exception) { warnings += "${entry.name}: NFO 读取失败（${e.javaClass.simpleName}）"; null }
            }
            val localShow = readNfo(entries.firstOrNull { it.name.equals("tvshow.nfo", true) })
            val poster = image("poster.jpg") ?: image("poster.png") ?: image("folder.jpg")
            val backdrop = image("fanart.jpg") ?: image("fanart.png")
            val show = localShow?.copy(poster = poster ?: localShow.poster, backdrop = backdrop ?: localShow.backdrop) ?: inheritedShow
            for (e in entries.sortedBy { it.isDirectory }) {
                coroutineContext.ensureActive()
                if (e.name.startsWith(".") || e.name.startsWith("@") || e.name.lowercase() in excluded) continue
                if (e.isDirectory) {
                    if (depth >= MAX_DEPTH) { complete = false; continue }
                    val children = try { source.list(e.path) } catch (x: CancellationException) { throw x } catch (x: Exception) {
                        complete = false; warnings += "${e.path}: ${x.message}"; continue
                    }
                    visit(children, depth + 1, show)
                } else if (FilenameParser.isVideoFile(e.name)) {
                    if (files >= MAX_FILES) { complete = false; return }
                    files++
                    if (indexFile(config, e, token)) added++
                    val sidecar = readNfo(entries.firstOrNull { !it.isDirectory && it.name.equals(e.name.substringBeforeLast('.') + ".nfo", true) }
                        ?: entries.firstOrNull { it.name.equals("movie.nfo", true) && entries.count { x -> FilenameParser.isVideoFile(x.name) } == 1 })
                    val movieFolder = FilenameParser.parse(e.path).kind == MediaKind.MOVIE && entries.count { x -> FilenameParser.isVideoFile(x.name) } == 1
                    val ownPoster = image(e.name.substringBeforeLast('.') + "-poster.jpg") ?: if (movieFolder) poster else null
                    val ownBackdrop = image(e.name.substringBeforeLast('.') + "-fanart.jpg") ?: if (movieFolder) backdrop else null
                    val nfo = if (sidecar != null || ownPoster != null || ownBackdrop != null) (sidecar ?: app.freefuse.sources.metadata.Metadata(provider = "localArtwork")).copy(
                        poster = ownPoster ?: sidecar?.poster, backdrop = ownBackdrop ?: sidecar?.backdrop) else null
                    try { enrich(config, e, nfo, show) }
                    catch (x: CancellationException) { throw x }
                    catch (x: Exception) { if (warnings.size < 100) warnings += "${e.name}: 在线资料暂不可用" }
                }
            }
        }
        visit(root, 0)
        val missing = if (complete) dao.markUnseenMissing(config.id, token) else 0
        dao.setScanned(config.id, System.currentTimeMillis())
        return ScanResult(files, added, missing, complete, warnings)
    }

    /** Network and sidecar reads happen outside Room transactions. Server-owned records are untouched. */
    private suspend fun enrich(config: SourceConfig, entry: SourceEntry, nfo: app.freefuse.sources.metadata.Metadata?, show: app.freefuse.sources.metadata.Metadata?) {
        val file = dao.file(config.id, entry.path) ?: return
        val links = dao.linksForFile(file.id)
        val now = System.currentTimeMillis()
        for (link in links) {
            link.movieID?.let { id ->
                val row = dao.movieRow(id) ?: return@let
                if (row.matchKey.startsWith("server:")) return@let
                val remote = if (credentials.secret("metadata.online") != "false" && (row.posterURL == null || row.overview == null))
                    online.lookup(nfo?.title ?: row.title, nfo?.year ?: row.year, false, nfo?.tmdbID ?: row.tmdbID) else null
                db.withTransaction {
                    val r = dao.movieRow(id) ?: return@withTransaction
                    if (r.matchKey.startsWith("server:")) return@withTransaction
                    val title = nfo?.title ?: r.title.takeUnless { r.metadataSource == "filename" } ?: remote?.title ?: r.title
                    dao.updateMovie(r.copy(title = title, sortTitle = TitleNormalizer.sortTitle(title), year = nfo?.year ?: r.year ?: remote?.year,
                        overview = nfo?.overview ?: r.overview ?: remote?.overview, posterURL = nfo?.poster ?: r.posterURL ?: remote?.poster,
                        backdropURL = nfo?.backdrop ?: r.backdropURL ?: remote?.backdrop, rating = nfo?.rating ?: r.rating ?: remote?.rating,
                        runtime = nfo?.runtime ?: r.runtime ?: remote?.runtime,
                        genres = nfo?.genres?.takeIf { it.isNotEmpty() }?.joinToString(GENRE_SEP) ?: r.genres.ifEmpty { remote?.genres?.joinToString(GENRE_SEP) ?: "" },
                        tmdbID = nfo?.tmdbID ?: r.tmdbID ?: remote?.tmdbID, imdbID = nfo?.imdbID ?: r.imdbID ?: remote?.imdbID,
                        metadataSource = if (nfo?.provider == "nfo") "nfo" else remote?.provider ?: r.metadataSource, updatedAt = now))
                }
            }
            link.episodeID?.let { id ->
                val ep = dao.episodeById(id) ?: return@let
                val row = dao.seriesRow(ep.seriesID) ?: return@let
                if (row.matchKey.startsWith("server:")) return@let
                val remote = if (credentials.secret("metadata.online") != "false" && (row.posterURL == null || row.overview == null))
                    online.lookup(show?.title ?: row.title, show?.year ?: row.year, true, show?.tmdbID ?: row.tmdbID) else null
                db.withTransaction {
                    val r = dao.seriesRow(ep.seriesID) ?: return@withTransaction
                    if (r.matchKey.startsWith("server:")) return@withTransaction
                    val title = show?.title ?: r.title.takeUnless { r.metadataSource == "filename" } ?: remote?.title ?: r.title
                    dao.updateSeries(r.copy(title = title, sortTitle = TitleNormalizer.sortTitle(title), year = show?.year ?: r.year ?: remote?.year,
                        overview = show?.overview ?: r.overview ?: remote?.overview, posterURL = show?.poster ?: r.posterURL ?: remote?.poster,
                        backdropURL = show?.backdrop ?: r.backdropURL ?: remote?.backdrop, rating = show?.rating ?: r.rating ?: remote?.rating,
                        genres = show?.genres?.takeIf { it.isNotEmpty() }?.joinToString(GENRE_SEP) ?: r.genres.ifEmpty { remote?.genres?.joinToString(GENRE_SEP) ?: "" },
                        tmdbID = show?.tmdbID ?: r.tmdbID ?: remote?.tmdbID, imdbID = show?.imdbID ?: r.imdbID ?: remote?.imdbID,
                        metadataSource = if (show != null) "nfo" else remote?.provider ?: r.metadataSource, updatedAt = now))
                    // An episode NFO cannot silently renumber a linked episode, including multi-episode files.
                    if (nfo != null && (nfo.season == null || nfo.season == ep.seasonNumber) && (nfo.episode == null || nfo.episode == ep.episodeNumber)) {
                        val current = dao.episodeById(id) ?: return@withTransaction
                        dao.updateEpisode(current.copy(title = nfo.title ?: current.title, overview = nfo.overview ?: current.overview,
                            stillURL = nfo.poster ?: current.stillURL, runtime = nfo.runtime ?: current.runtime, airDate = nfo.aired ?: current.airDate, updatedAt = now))
                    }
                }
            }
        }
    }

    /** Returns true when the file is new or changed and was (re)linked. */
    private suspend fun indexFile(config: SourceConfig, e: SourceEntry, token: Long): Boolean = db.withTransaction {
        val now = System.currentTimeMillis()
        val existing = dao.file(config.id, e.path)
        if (existing != null && existing.size == (e.size ?: 0) && dao.linksForFile(existing.id).isNotEmpty()) {
            dao.updateFile(existing.copy(isMissing = false, seenToken = token, modifiedAt = e.modified ?: existing.modifiedAt))
            return@withTransaction false
        }
        val parsed = FilenameParser.parse(e.path)
        val row = MediaFileRow(
            id = existing?.id ?: 0, sourceID = config.id, path = e.path, fileName = e.name, size = e.size ?: 0,
            modifiedAt = e.modified ?: 0, height = heightFor(parsed.resolution), container = e.name.substringAfterLast('.', "").lowercase(),
            addedAt = existing?.addedAt ?: now, updatedAt = now, seenToken = token,
        )
        val fileID = if (existing == null) dao.insertFile(row) else { dao.updateFile(row); dao.deleteLinks(row.id); row.id }
        link(fileID, parsed, now)
        true
    }

    private suspend fun link(fileID: Long, p: ParsedMedia, now: Long) {
        if (p.title.isBlank()) return
        when (p.kind) {
            MediaKind.MOVIE -> {
                val movieID = localMovie(p, now)
                dao.insertLink(FileLinkRow(mediaFileID = fileID, movieID = movieID, versionLabel = p.versionLabel, createdAt = now))
            }
            MediaKind.EPISODE -> {
                val seriesID = localSeries(p, now)
                val season = p.season ?: 1
                for (n in p.episodes.ifEmpty { listOfNotNull(p.episode) }) {
                    val epID = episode(seriesID, season, n, if (n == p.episode) p.episodeTitle else null, null, now)
                    dao.insertLink(FileLinkRow(mediaFileID = fileID, episodeID = epID, versionLabel = p.versionLabel, createdAt = now))
                }
            }
            MediaKind.EXTRA -> Unit // Extras come with a later phase (Mac: extras shelf on the detail page).
        }
    }

    private suspend fun localMovie(p: ParsedMedia, now: Long): Long {
        val key = TitleNormalizer.matchKey(p.title, p.year)
        val candidates = dao.movieCandidates(key, p.title, p.year)
        candidates.firstOrNull { it.matchKey == key }?.let { return it.id }
        // Merge into a server-owned row only when title + year single it out.
        if (p.year != null) dao.moviesForYear(p.year).filter {
            it.matchKey.startsWith("server:") && it.year == p.year && TitleNormalizer.matchKey(it.title, p.year) == key
        }.singleOrNull()?.let { return it.id }
        return dao.insertMovie(MovieRow(
            title = p.title, sortTitle = TitleNormalizer.sortTitle(p.title), year = p.year, tmdbID = p.tmdbID, imdbID = p.imdbID,
            matchKey = key, metadataSource = "filename", addedAt = now, updatedAt = now,
        ))
    }

    private suspend fun localSeries(p: ParsedMedia, now: Long): Long {
        val key = TitleNormalizer.matchKey(p.title, null)
        val candidates = dao.seriesCandidates(key, p.title)
        candidates.firstOrNull { it.matchKey == key }?.let { return it.id }
        candidates.filter { it.matchKey.startsWith("server:") }.singleOrNull()?.let { return it.id }
        return dao.insertSeries(SeriesRow(
            title = p.title, sortTitle = TitleNormalizer.sortTitle(p.title), year = p.year, matchKey = key,
            metadataSource = "filename", addedAt = now, updatedAt = now,
        ))
    }

    private suspend fun episode(seriesID: Long, season: Int, number: Int, title: String?, server: ServerItem?, now: Long): Long {
        val seasonID = dao.season(seriesID, season)?.id ?: dao.insertSeason(SeasonRow(seriesID = seriesID, seasonNumber = season))
        val existing = dao.episodeRow(seriesID, season, number)
        if (existing != null) {
            if (server != null) dao.updateEpisode(existing.copy(
                title = server.title.ifEmpty { existing.title }, overview = server.overview, stillURL = server.thumbUrl ?: server.backdropUrl,
                airDate = server.premiereDate?.take(10), runtime = server.durationSeconds?.let { (it / 60).toInt() }, updatedAt = now,
            )) else if (existing.title == null && title != null) dao.updateEpisode(existing.copy(title = title, updatedAt = now))
            return existing.id
        }
        return dao.insertEpisode(EpisodeRow(
            seriesID = seriesID, seasonID = seasonID, seasonNumber = season, episodeNumber = number,
            title = server?.title?.ifEmpty { null } ?: title, overview = server?.overview, stillURL = server?.thumbUrl ?: server?.backdropUrl,
            airDate = server?.premiereDate?.take(10), runtime = server?.durationSeconds?.let { (it / 60).toInt() },
            addedAt = now, updatedAt = now,
        ))
    }

    // ---------------------------------------------------------------- media servers

    private suspend fun syncServer(config: SourceConfig): ScanResult {
        val client = factory.get(config) as MediaServerClient
        val token = System.currentTimeMillis()
        val libs = client.libraries().filter {
            it.kind == ServerLibrary.Kind.MOVIES || it.kind == ServerLibrary.Kind.SHOWS || it.kind == ServerLibrary.Kind.MIXED
        }.filter { !config.libraryMode || config.libraries.isEmpty() || it.id in config.libraries }
        var files = 0
        var added = 0
        var complete = true
        val warnings = mutableListOf<String>()
        for (lib in libs) {
            val items = try { client.allItems(lib) } catch (e: CancellationException) { throw e } catch (e: Exception) {
                complete = false; warnings += "${lib.name}: ${e.message}"; continue
            }
            for (item in items) {
                coroutineContext.ensureActive()
                when (item.kind) {
                    ServerItem.Kind.MOVIE, ServerItem.Kind.VIDEO -> {
                        // Servers without online metadata list "Extras/Featurettes" clips as movies; the scanner treats them as extras.
                        val path = item.versions.firstOrNull()?.path ?: item.path
                        if (path != null && FilenameParser.parse(path.replace('\\', '/')).kind == MediaKind.EXTRA) continue
                        val n = serverMovie(config, fileNamed(item, path), token); files += n.first; added += n.second
                    }
                    ServerItem.Kind.SERIES -> {
                        val eps = try { client.episodes(item.id) } catch (e: CancellationException) { throw e } catch (e: Exception) {
                            complete = false; warnings += "${item.title}: ${e.message}"; continue
                        }
                        val n = serverSeries(config, item, eps, token); files += n.first; added += n.second
                    }
                    else -> Unit
                }
            }
        }
        val missing = if (complete) dao.markUnseenMissing(config.id, token) else 0
        dao.prune() // rows left without files after merging (e.g. an earlier duplicate of a show another source also has)
        dao.setScanned(config.id, System.currentTimeMillis())
        return ScanResult(files, added, missing, complete, warnings)
    }

    /** Offline servers title a movie after its file ("Dune.Part.Two"); use what the file name parser makes of it. */
    private fun fileNamed(item: ServerItem, path: String?): ServerItem {
        val stem = path?.replace('\\', '/')?.substringAfterLast('/')?.substringBeforeLast('.') ?: return item
        if (!stem.startsWith(item.title) || item.title.contains(' ')) return item
        val p = FilenameParser.parse(path.replace('\\', '/').substringAfterLast('/'))
        return if (p.title.isBlank()) item else item.copy(title = p.title, year = item.year ?: p.year, sortTitle = null)
    }

    /** Normalized title(+year) lookup, the same key the local scanner uses (ServerIndex.titleMatch). */
    private suspend fun movieTitleMatch(title: String, year: Int?): MovieRow? {
        if (year != null) dao.movieByKey(TitleNormalizer.matchKey(title, year))?.let { return it }
        dao.movieByKey(TitleNormalizer.matchKey(title, null))?.let { return it }
        val bare = TitleNormalizer.matchKey(title, null)
        dao.moviesForYear(year).filter { TitleNormalizer.matchKey(it.title, null) == bare }.singleOrNull()?.let { return it }
        // No year on our side (offline server): accept a title match only when it is unambiguous.
        return if (year == null) dao.moviesNamed(title).filter { TitleNormalizer.matchKey(it.title, null) == bare }.singleOrNull() else null
    }

    private suspend fun seriesTitleMatch(title: String, year: Int?): SeriesRow? {
        if (year != null) dao.seriesByKeyOne(TitleNormalizer.matchKey(title, year))?.let { return it }
        dao.seriesByKeyOne(TitleNormalizer.matchKey(title, null))?.let { return it }
        val bare = TitleNormalizer.matchKey(title, null)
        dao.seriesForYear(year).filter { TitleNormalizer.matchKey(it.title, null) == bare }.singleOrNull()?.let { return it }
        return if (year == null) dao.seriesNamed(title).filter { TitleNormalizer.matchKey(it.title, null) == bare }.singleOrNull() else null
    }

    private fun serverKey(config: SourceConfig, id: String) = "server:${config.id}:$id"

    private suspend fun serverMovie(config: SourceConfig, item: ServerItem, token: Long): Pair<Int, Int> = db.withTransaction {
        val now = System.currentTimeMillis()
        val key = serverKey(config, item.id)
        // Infuse-style merge: the same film from a local share / another server becomes one item with more files.
        var existing = dao.moviesByKey(key).firstOrNull()
            ?: item.tmdbId?.let { dao.movieByTmdb(it) } ?: item.imdbId?.let { dao.movieByImdb(it) }
        if (existing == null || existing.matchKey.startsWith("server:")) {
            movieTitleMatch(item.title, item.year)?.takeIf { it.id != existing?.id }?.let { existing = it }
        }
        val e = existing
        val owns = e == null || e.matchKey.startsWith("server:")
        val genres = item.genres.joinToString(GENRE_SEP)
        val row = if (e != null && !owns) e.copy(
            // Local scanner owns this one: the server only fills gaps.
            overview = e.overview ?: item.overview, year = e.year ?: item.year, rating = e.rating ?: item.rating,
            posterURL = e.posterURL ?: item.posterUrl, backdropURL = e.backdropURL ?: item.backdropUrl, logoURL = e.logoURL ?: item.logoUrl,
            genres = e.genres.ifEmpty { genres }, tmdbID = e.tmdbID ?: item.tmdbId, imdbID = e.imdbID ?: item.imdbId, updatedAt = now,
        ) else MovieRow(
            id = e?.id ?: 0, title = item.title, sortTitle = item.sortTitle ?: TitleNormalizer.sortTitle(item.title),
            year = item.year ?: e?.year, overview = item.overview ?: e?.overview, rating = item.rating ?: e?.rating,
            runtime = item.durationSeconds?.let { (it / 60).toInt() } ?: e?.runtime,
            posterURL = item.posterUrl ?: e?.posterURL, backdropURL = item.backdropUrl ?: e?.backdropURL, logoURL = item.logoUrl ?: e?.logoURL,
            genres = genres.ifEmpty { e?.genres ?: "" }, tmdbID = item.tmdbId ?: e?.tmdbID, imdbID = item.imdbId ?: e?.imdbID,
            matchKey = e?.matchKey ?: key, metadataSource = config.kind.name.lowercase(), addedAt = e?.addedAt ?: now, updatedAt = now,
        )
        val movieID = if (e == null) dao.insertMovie(row) else { dao.updateMovie(row); row.id }
        val added = serverFiles(config, item, token, now) { fileID, label ->
            dao.insertLink(FileLinkRow(mediaFileID = fileID, movieID = movieID, versionLabel = label, createdAt = now))
        }
        syncPlayback(movieID, null, item, now)
        Pair(maxOf(item.versions.size, 1), added)
    }

    private suspend fun serverSeries(config: SourceConfig, show: ServerItem, episodes: List<ServerItem>, token: Long): Pair<Int, Int> = db.withTransaction {
        val now = System.currentTimeMillis()
        val key = serverKey(config, show.id)
        val title = recoveredShowTitle(show.title, episodes.mapNotNull { it.versions.firstOrNull()?.path ?: it.path })
        var existing = dao.seriesByKey(key).firstOrNull()
            ?: show.tmdbId?.let { dao.seriesByTmdb(it) } ?: show.imdbId?.let { dao.seriesByImdb(it) }
        if (existing == null || existing.matchKey.startsWith("server:")) {
            seriesTitleMatch(title, show.year)?.takeIf { it.id != existing?.id }?.let { existing = it }
        }
        val e = existing
        val owns = e == null || e.matchKey.startsWith("server:")
        val genres = show.genres.joinToString(GENRE_SEP)
        val row = if (e != null && !owns) e.copy(
            overview = e.overview ?: show.overview, year = e.year ?: show.year, rating = e.rating ?: show.rating,
            posterURL = e.posterURL ?: show.posterUrl, backdropURL = e.backdropURL ?: show.backdropUrl, logoURL = e.logoURL ?: show.logoUrl,
            genres = e.genres.ifEmpty { genres }, tmdbID = e.tmdbID ?: show.tmdbId, imdbID = e.imdbID ?: show.imdbId, updatedAt = now,
        ) else SeriesRow(
            id = e?.id ?: 0, title = title, sortTitle = show.sortTitle?.takeIf { title == show.title } ?: TitleNormalizer.sortTitle(title),
            year = show.year ?: e?.year, overview = show.overview ?: e?.overview, rating = show.rating ?: e?.rating,
            posterURL = show.posterUrl ?: e?.posterURL, backdropURL = show.backdropUrl ?: e?.backdropURL, logoURL = show.logoUrl ?: e?.logoURL,
            genres = genres.ifEmpty { e?.genres ?: "" }, tmdbID = show.tmdbId ?: e?.tmdbID, imdbID = show.imdbId ?: e?.imdbID,
            matchKey = e?.matchKey ?: key, metadataSource = config.kind.name.lowercase(), addedAt = e?.addedAt ?: now, updatedAt = now,
        )
        val seriesID = if (e == null) dao.insertSeries(row) else { dao.updateSeries(row); row.id }
        var files = 0
        var added = 0
        for (ep in episodes) {
            // Servers sometimes lack numbering; recover it from the file name like the Mac does.
            val parsed = ep.path?.let { FilenameParser.parse(it) }
            val season = ep.seasonNumber ?: parsed?.season ?: 1
            val number = ep.episodeNumber ?: parsed?.episode ?: continue
            // Offline servers name episodes after the file ("Show.S01E01.1080p…"); that is not a title.
            val stem = ep.path?.replace('\\', '/')?.substringAfterLast('/')
            val usable = if (stem != null && (ep.title == stem || ep.title == stem.substringBeforeLast('.'))) ep.copy(title = parsed?.episodeTitle ?: "") else ep
            val epID = episode(seriesID, season, number, null, usable, now)
            added += serverFiles(config, ep, token, now) { fileID, label ->
                dao.insertLink(FileLinkRow(mediaFileID = fileID, episodeID = epID, versionLabel = label, createdAt = now))
            }
            syncPlayback(null, epID, ep, now)
            files += maxOf(ep.versions.size, 1)
        }
        Pair(files, added)
    }

    /** One media_file per server version, path `/<itemId>#<mediaSourceId>`. */
    private suspend fun serverFiles(config: SourceConfig, item: ServerItem, token: Long, now: Long, link: suspend (Long, String?) -> Unit): Int {
        var added = 0
        val versions: List<ServerVersion?> = item.versions.ifEmpty { listOf(null) }
        for (v in versions) {
            val path = "/${item.id}" + (v?.id?.let { "#$it" } ?: "")
            val existing = dao.file(config.id, path)
            val row = MediaFileRow(
                id = existing?.id ?: 0, sourceID = config.id, path = path,
                fileName = v?.path?.substringAfterLast('/')?.substringAfterLast('\\') ?: item.title,
                size = v?.size ?: 0, duration = item.durationSeconds, width = v?.width, height = v?.height,
                hdrType = v?.videoRange?.takeIf { !it.equals("SDR", true) }, videoCodec = v?.videoCodec, audioCodec = v?.audioCodec,
                audioChannels = v?.audioChannels, container = v?.container, serverItemID = item.id, serverMediaSourceID = v?.id,
                addedAt = existing?.addedAt ?: now, updatedAt = now, seenToken = token,
            )
            val fileID = if (existing == null) { added++; dao.insertFile(row) } else { dao.updateFile(row); dao.deleteLinks(row.id); row.id }
            link(fileID, if (item.versions.size > 1) v?.label else null)
        }
        return added
    }

    /** Server user data wins when it is at least as recent as ours. */
    private suspend fun syncPlayback(movieID: Long?, episodeID: Long?, item: ServerItem, now: Long) {
        val local = if (movieID != null) dao.moviePlayback(movieID) else dao.episodePlayback(episodeID!!)
        val serverAt = item.lastPlayedAt
        if (local != null && local.lastPlayedAt != null && (serverAt == null || serverAt < local.lastPlayedAt)) return
        if (local == null && !item.played && item.positionSeconds <= 0) return
        dao.upsertPlayback(PlaybackRow(
            id = local?.id ?: 0, movieID = movieID, episodeID = episodeID, mediaFileID = local?.mediaFileID,
            position = if (item.played) 0.0 else item.positionSeconds, duration = item.durationSeconds ?: local?.duration,
            isWatched = item.played, playCount = local?.playCount ?: if (item.played) 1 else 0,
            lastPlayedAt = serverAt ?: local?.lastPlayedAt, updatedAt = now,
        ))
    }

    companion object {
        const val GENRE_SEP = "|"
        private val seasonLike = Regex("""^(?i)(season\s*\d+|s\d{1,2}|specials|第\s*[0-9一二三四五六七八九十]+\s*季)$""")

        /** Servers without online metadata sometimes name a show after its season folder ("第1季"); recover the show folder. */
        fun recoveredShowTitle(title: String, episodePaths: List<String>): String {
            if (!seasonLike.matches(title.trim())) return title
            for (path in episodePaths) {
                val parts = path.replace('\\', '/').split('/').filter { it.isNotEmpty() }
                val i = parts.indexOfLast { seasonLike.matches(it.trim()) }
                if (i > 0) return parts[i - 1]
            }
            return title
        }
        private const val MAX_DEPTH = 12
        private const val MAX_FILES = 50_000

        fun heightFor(resolution: String?): Int? = when (resolution?.lowercase()) {
            null -> null
            "2160p", "4k", "uhd" -> 2160
            "1440p" -> 1440
            "1080p", "1080i" -> 1080
            "720p" -> 720
            "576p", "576i" -> 576
            "480p", "480i" -> 480
            else -> resolution.filter(Char::isDigit).toIntOrNull()
        }
    }
}
