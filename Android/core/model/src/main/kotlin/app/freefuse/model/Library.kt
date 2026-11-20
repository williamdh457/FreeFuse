package app.freefuse.model

import kotlinx.serialization.Serializable

/** Mirrors MediaLibrary.MediaItemRef. */
@Serializable
sealed interface MediaRef {
    val id: Long
    @Serializable data class Movie(override val id: Long) : MediaRef
    @Serializable data class Series(override val id: Long) : MediaRef
    @Serializable data class Episode(override val id: Long) : MediaRef
}

/** One external or local score (HeroRating on the Mac). */
@Serializable
data class Rating(val source: String, val value: String, val url: String? = null)

@Serializable
data class MovieItem(
    val id: Long,
    val title: String,
    val year: Int? = null,
    val overview: String? = null,
    val posterUrl: String? = null,
    val backdropUrl: String? = null,
    val logoUrl: String? = null,
    val runtimeMinutes: Int? = null,
    val genres: List<String> = emptyList(),
    val ratings: List<Rating> = emptyList(),
    val resolution: String? = null,
    val hdr: String? = null,
    val progress: Double? = null,
    val positionSeconds: Double? = null,
    val watched: Boolean = false,
    val favorite: Boolean = false,
    val watchlisted: Boolean = false,
    val offline: Boolean = false,
    val versionCount: Int = 1,
    val trailerUrl: String? = null,
) {
    val ref get() = MediaRef.Movie(id)
}

@Serializable
data class SeriesItem(
    val id: Long,
    val title: String,
    val year: Int? = null,
    val overview: String? = null,
    val posterUrl: String? = null,
    val backdropUrl: String? = null,
    val logoUrl: String? = null,
    val genres: List<String> = emptyList(),
    val ratings: List<Rating> = emptyList(),
    val episodeCount: Int = 0,
    val watchedEpisodeCount: Int = 0,
    val favorite: Boolean = false,
    val watchlisted: Boolean = false,
    val offline: Boolean = false,
    val network: String? = null,
) {
    val ref get() = MediaRef.Series(id)
    val unwatchedCount get() = episodeCount - watchedEpisodeCount
    val watched get() = episodeCount > 0 && watchedEpisodeCount == episodeCount
}

@Serializable
data class SeasonItem(
    val id: Long,
    val seriesId: Long,
    val number: Int,
    val title: String? = null,
    val posterUrl: String? = null,
    val episodeCount: Int = 0,
    val watchedEpisodeCount: Int = 0,
) {
    val displayName get() = title ?: if (number == 0) "特别篇" else "第 $number 季"
}

@Serializable
data class EpisodeItem(
    val id: Long,
    val seriesId: Long,
    val seriesTitle: String,
    val season: Int,
    val number: Int,
    val title: String? = null,
    val overview: String? = null,
    val stillUrl: String? = null,
    val runtimeMinutes: Int? = null,
    val airDate: String? = null,
    val progress: Double? = null,
    val positionSeconds: Double? = null,
    val watched: Boolean = false,
    val offline: Boolean = false,
) {
    val ref get() = MediaRef.Episode(id)
    /** "S1E2" heading used by the Mac hero. */
    val code get() = "S${season}E$number"
    val displayTitle get() = title ?: "第 $number 集"
}

/** Continue Watching / Up Next row entry. */
@Serializable
data class ContinueItem(
    val ref: MediaRef,
    val title: String,
    val subtitle: String? = null,
    val imageUrl: String? = null,
    val backdropUrl: String? = null,
    val logoUrl: String? = null,
    val overview: String? = null,
    val progress: Double? = null,
    val positionSeconds: Double? = null,
    val isUpNext: Boolean = false,
    val offline: Boolean = false,
)

@Serializable
data class CastEntry(val name: String, val role: String, val character: String? = null, val photoUrl: String? = null)

/** One playable copy of a work (MediaVersion on the Mac). */
@Serializable
data class VersionInfo(
    val id: Long,
    val label: String,
    val sourceName: String,
    val sourceKind: SourceKind,
    val fileName: String,
    val sizeBytes: Long? = null,
    val videoCodec: String? = null,
    val audio: String? = null,
    val resolution: String? = null,
    val hdr: String? = null,
    val online: Boolean = true,
)

@Serializable
data class MovieDetail(
    val movie: MovieItem,
    val cast: List<CastEntry> = emptyList(),
    val versions: List<VersionInfo> = emptyList(),
    val collections: List<String> = emptyList(),
    val similar: List<MovieItem> = emptyList(),
)

@Serializable
data class SeriesDetail(
    val series: SeriesItem,
    val seasons: List<SeasonItem> = emptyList(),
    val cast: List<CastEntry> = emptyList(),
    /** Episode the Play button resumes or starts (Infuse: last watched / next unwatched). */
    val nextUp: EpisodeItem? = null,
)

@Serializable
data class SourceInfo(
    val id: String,
    val name: String,
    val kind: SourceKind,
    val address: String = "",
    val online: Boolean = true,
    val inLibrary: Boolean = true,
)

@Serializable
data class FileEntry(
    val name: String,
    val path: String,
    val isDirectory: Boolean,
    val sizeBytes: Long? = null,
    val modified: Long? = null,
    /** Server items have no file extension, so the source decides what is playable. */
    val playable: Boolean = false,
)

/** Everything the player needs to open one item. */
@Serializable
data class PlayRequest(
    val title: String,
    val url: String,
    val subtitle: String? = null,
    val startSeconds: Double = 0.0,
    val headers: Map<String, String> = emptyMap(),
    val ref: MediaRef? = null,
    /** Where it comes from, for server playback reports and the SMB data source. */
    val sourceId: String? = null,
    val serverItemId: String? = null,
    val mediaSourceId: String? = null,
    val mediaFileId: Long? = null,
    /** Other copies, offered when this one fails (播放失败 → 改用其他来源). */
    val alternatives: List<String> = emptyList(),
)

@Serializable
data class HomeData(
    val continueWatching: List<ContinueItem> = emptyList(),
    val recentMovies: List<MovieItem> = emptyList(),
    val recentSeries: List<SeriesItem> = emptyList(),
    val picks: List<MovieItem> = emptyList(),
    val unwatched: List<MovieItem> = emptyList(),
    val favorites: List<MovieItem> = emptyList(),
    val watchlist: List<MovieItem> = emptyList(),
) {
    val isEmpty get() = continueWatching.isEmpty() && recentMovies.isEmpty() && recentSeries.isEmpty()
}

sealed interface SearchHit {
    data class Movie(val item: MovieItem) : SearchHit
    data class Series(val item: SeriesItem) : SearchHit
}
