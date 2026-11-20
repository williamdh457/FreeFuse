package app.freefuse.data

import androidx.room.Entity
import androidx.room.ForeignKey
import androidx.room.Index
import androidx.room.PrimaryKey

// Table and column names follow the Mac GRDB schema (MediaLibrary/Database, migrations v1–v8) so the
// two stores stay conceptually interchangeable. Room schema v1 = the Mac schema as of v8, minus
// tables not yet used on Android (credit/person/collection/playlist come with later phases).

@Entity(tableName = "source")
data class SourceRow(
    @PrimaryKey val id: String,
    val name: String,
    val kind: String,
    /** SourceConfig as JSON (no secrets). */
    val config: String,
    val isEnabled: Boolean = true,
    /** v8: offline ≠ missing. */
    val isOnline: Boolean = true,
    val offlineReason: String? = null,
    val createdAt: Long,
    val lastScannedAt: Long? = null,
    val sortOrder: Int = 0,
)

@Entity(
    tableName = "media_file",
    indices = [Index("sourceID"), Index(value = ["sourceID", "path"], unique = true)],
    foreignKeys = [ForeignKey(SourceRow::class, ["id"], ["sourceID"], onDelete = ForeignKey.CASCADE)],
)
data class MediaFileRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val sourceID: String,
    /** Path inside the source; for server items `/<itemId>#<mediaSourceId>`. */
    val path: String,
    val fileName: String,
    val size: Long = 0,
    val modifiedAt: Long = 0,
    val duration: Double? = null,
    val width: Int? = null,
    val height: Int? = null,
    val hdrType: String? = null,
    val videoCodec: String? = null,
    val audioCodec: String? = null,
    val audioChannels: Int? = null,
    val container: String? = null,
    val serverItemID: String? = null,
    val serverMediaSourceID: String? = null,
    val isMissing: Boolean = false,
    val addedAt: Long,
    val updatedAt: Long,
    /** Scan generation that last saw the file (missing detection after a complete walk). */
    val seenToken: Long = 0,
)

@Entity(tableName = "movie", indices = [Index("matchKey"), Index("tmdbID"), Index("addedAt")])
data class MovieRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val title: String,
    val originalTitle: String? = null,
    val sortTitle: String,
    val year: Int? = null,
    val overview: String? = null,
    val tagline: String? = null,
    val rating: Double? = null,
    val runtime: Int? = null,
    val posterURL: String? = null,
    val backdropURL: String? = null,
    /** v7 */
    val logoURL: String? = null,
    val trailerURL: String? = null,
    val genres: String = "",
    val tmdbID: Int? = null,
    val imdbID: String? = null,
    /** `server:<source>:<item>` for server-owned rows, else TitleNormalizer.matchKey. */
    val matchKey: String,
    val metadataSource: String? = null,
    val addedAt: Long,
    val updatedAt: Long,
)

@Entity(tableName = "series", indices = [Index("matchKey")])
data class SeriesRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val title: String,
    val sortTitle: String,
    val year: Int? = null,
    val overview: String? = null,
    val rating: Double? = null,
    val status: String? = null,
    val network: String? = null,
    val posterURL: String? = null,
    val backdropURL: String? = null,
    val logoURL: String? = null,
    val genres: String = "",
    val tmdbID: Int? = null,
    val imdbID: String? = null,
    val matchKey: String,
    val metadataSource: String? = null,
    val addedAt: Long,
    val updatedAt: Long,
)

@Entity(
    tableName = "season",
    indices = [Index(value = ["seriesID", "seasonNumber"], unique = true)],
    foreignKeys = [ForeignKey(SeriesRow::class, ["id"], ["seriesID"], onDelete = ForeignKey.CASCADE)],
)
data class SeasonRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val seriesID: Long,
    val seasonNumber: Int,
    val title: String? = null,
    val posterURL: String? = null,
)

@Entity(
    tableName = "episode",
    indices = [Index("seasonID"), Index(value = ["seriesID", "seasonNumber", "episodeNumber"], unique = true)],
    foreignKeys = [
        ForeignKey(SeriesRow::class, ["id"], ["seriesID"], onDelete = ForeignKey.CASCADE),
        ForeignKey(SeasonRow::class, ["id"], ["seasonID"], onDelete = ForeignKey.CASCADE),
    ],
)
data class EpisodeRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val seriesID: Long,
    val seasonID: Long,
    val seasonNumber: Int,
    val episodeNumber: Int,
    val title: String? = null,
    val overview: String? = null,
    val airDate: String? = null,
    val stillURL: String? = null,
    val runtime: Int? = null,
    val addedAt: Long,
    val updatedAt: Long,
)

@Entity(
    tableName = "file_link",
    indices = [Index("mediaFileID"), Index("movieID"), Index("episodeID")],
    foreignKeys = [
        ForeignKey(MediaFileRow::class, ["id"], ["mediaFileID"], onDelete = ForeignKey.CASCADE),
        ForeignKey(MovieRow::class, ["id"], ["movieID"], onDelete = ForeignKey.CASCADE),
        ForeignKey(EpisodeRow::class, ["id"], ["episodeID"], onDelete = ForeignKey.CASCADE),
    ],
)
data class FileLinkRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val mediaFileID: Long,
    val movieID: Long? = null,
    val episodeID: Long? = null,
    val versionLabel: String? = null,
    val createdAt: Long,
)

@Entity(tableName = "playback_state", indices = [Index(value = ["movieID"], unique = true), Index(value = ["episodeID"], unique = true), Index("lastPlayedAt")])
data class PlaybackRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val movieID: Long? = null,
    val episodeID: Long? = null,
    val mediaFileID: Long? = null,
    val position: Double = 0.0,
    val duration: Double? = null,
    val isWatched: Boolean = false,
    val playCount: Int = 0,
    val lastPlayedAt: Long? = null,
    val updatedAt: Long,
)

@Entity(tableName = "favorite", indices = [Index(value = ["movieID"], unique = true), Index(value = ["seriesID"], unique = true)])
data class FavoriteRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val movieID: Long? = null,
    val seriesID: Long? = null,
    val createdAt: Long,
)

/** v7 稍后观看 */
@Entity(tableName = "watchlist", indices = [Index(value = ["movieID"], unique = true), Index(value = ["seriesID"], unique = true)])
data class WatchlistRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val movieID: Long? = null,
    val seriesID: Long? = null,
    val createdAt: Long,
)

@Entity(tableName = "credit", indices = [Index("movieID"), Index("seriesID")])
data class CreditRow(
    @PrimaryKey(autoGenerate = true) val id: Long = 0,
    val movieID: Long? = null,
    val seriesID: Long? = null,
    val name: String,
    val role: String,
    val character: String? = null,
    val profileURL: String? = null,
    val sortOrder: Int = 0,
)
