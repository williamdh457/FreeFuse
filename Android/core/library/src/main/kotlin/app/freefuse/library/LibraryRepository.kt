package app.freefuse.library

import app.freefuse.model.EpisodeItem
import app.freefuse.model.FileEntry
import app.freefuse.model.HomeData
import app.freefuse.model.MediaRef
import app.freefuse.model.MovieDetail
import app.freefuse.model.MovieItem
import app.freefuse.model.PlayRequest
import app.freefuse.model.SearchHit
import app.freefuse.model.SeriesDetail
import app.freefuse.model.SeriesItem
import app.freefuse.model.SourceInfo
import kotlinx.coroutines.flow.StateFlow

enum class PlayerEvent { START, PROGRESS, STOP }

/** Movie list presets matching the Mac sidebar (MoviesView presets). */
sealed interface MovieQuery {
    data object All : MovieQuery
    data object RecentlyAdded : MovieQuery
    data object Unwatched : MovieQuery
    data object TopRated : MovieQuery
    data object Favorites : MovieQuery
    data object Watchlist : MovieQuery
    data class Genre(val name: String) : MovieQuery
}

/**
 * The surface the three UIs (phone, tablet, TV) talk to — the Kotlin counterpart of what the Mac
 * app reaches through FreeFuseBackend + LibraryStore. One implementation is in-memory demo data;
 * the real one sits on Room + the source clients.
 */
interface LibraryRepository {
    /** Bumped whenever library contents change (scan, watched state, progress), like AppModel.refreshToken. */
    val revision: StateFlow<Int>

    suspend fun home(): HomeData
    suspend fun movies(query: MovieQuery = MovieQuery.All): List<MovieItem>
    suspend fun series(): List<SeriesItem>
    suspend fun genres(): List<String>
    suspend fun movie(id: Long): MovieDetail?
    suspend fun seriesDetail(id: Long): SeriesDetail?
    suspend fun episodes(seriesId: Long, season: Int): List<EpisodeItem>
    suspend fun episode(id: Long): EpisodeItem?
    suspend fun search(query: String): List<SearchHit>

    suspend fun setWatched(ref: MediaRef, watched: Boolean)
    suspend fun setFavorite(ref: MediaRef, favorite: Boolean)
    suspend fun setWatchlisted(ref: MediaRef, on: Boolean)
    suspend fun saveProgress(ref: MediaRef, positionSeconds: Double, durationSeconds: Double)

    suspend fun sources(): List<SourceInfo>
    suspend fun browse(sourceId: String, path: String): List<FileEntry>

    /** Plays a file picked in the Files browser. */
    suspend fun playFile(sourceId: String, path: String): PlayRequest

    /** Player callbacks so servers get start/progress/stop reports. */
    suspend fun playbackEvent(request: PlayRequest, event: PlayerEvent, positionSeconds: Double, paused: Boolean = false) {}

    /** Resolves what to play; null when every copy is offline. */
    suspend fun playRequest(ref: MediaRef, fromStart: Boolean = false): PlayRequest?
}
