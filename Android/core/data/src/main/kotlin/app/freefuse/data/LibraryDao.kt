package app.freefuse.data

import android.content.Context
import androidx.room.Dao
import androidx.room.Database
import androidx.room.Insert
import androidx.room.OnConflictStrategy
import androidx.room.Query
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.Transaction
import androidx.room.Update
import androidx.room.Upsert

/** A version row joined with its source state (MediaVersion on the Mac). */
data class VersionRow(
    val linkID: Long,
    val versionLabel: String?,
    val fileID: Long,
    val sourceID: String,
    val path: String,
    val fileName: String,
    val size: Long,
    val width: Int?,
    val height: Int?,
    val hdrType: String?,
    val videoCodec: String?,
    val audioCodec: String?,
    val audioChannels: Int?,
    val serverItemID: String?,
    val serverMediaSourceID: String?,
    val isMissing: Boolean,
    val sourceName: String,
    val sourceKind: String,
    val isOnline: Boolean,
    val isEnabled: Boolean,
    val addedAt: Long,
)

data class MovieListRow(
    val id: Long, val title: String, val year: Int?, val overview: String?, val posterURL: String?, val backdropURL: String?,
    val logoURL: String?, val runtime: Int?, val rating: Double?, val genres: String, val trailerURL: String?, val metadataSource: String?,
    val position: Double?, val duration: Double?, val isWatched: Boolean?, val isFavorite: Boolean, val isWatchlisted: Boolean,
    val versionCount: Int, val playableCount: Int, val maxHeight: Int?, val hdrType: String?, val addedAt: Long, val lastPlayedAt: Long?,
)

data class SeriesListRow(
    val id: Long, val title: String, val year: Int?, val overview: String?, val posterURL: String?, val backdropURL: String?,
    val logoURL: String?, val rating: Double?, val genres: String, val network: String?, val metadataSource: String?,
    val episodeCount: Int, val watchedCount: Int, val playableCount: Int, val isFavorite: Boolean, val isWatchlisted: Boolean,
    val lastAdded: Long?,
)

data class EpisodeListRow(
    val id: Long, val seriesID: Long, val seriesTitle: String, val seasonNumber: Int, val episodeNumber: Int,
    val title: String?, val overview: String?, val airDate: String?, val stillURL: String?, val runtime: Int?,
    val position: Double?, val duration: Double?, val isWatched: Boolean?, val lastPlayedAt: Long?,
    val versionCount: Int, val playableCount: Int, val seriesBackdrop: String?, val seriesLogo: String?,
)

private const val PLAYABLE = "(f.isMissing = 0 AND s.isOnline = 1 AND s.isEnabled = 1)"

@Dao
interface LibraryDao {
    // ---- Sources
    @Query("SELECT * FROM source ORDER BY sortOrder, createdAt") suspend fun sources(): List<SourceRow>
    @Query("SELECT * FROM source WHERE id = :id") suspend fun source(id: String): SourceRow?
    @Upsert suspend fun upsertSource(s: SourceRow)
    @Query("DELETE FROM source WHERE id = :id") suspend fun deleteSource(id: String)
    @Query("UPDATE source SET isOnline = :online, offlineReason = :reason WHERE id = :id") suspend fun setOnline(id: String, online: Boolean, reason: String?)
    @Query("UPDATE source SET lastScannedAt = :at WHERE id = :id") suspend fun setScanned(id: String, at: Long)

    // ---- Files
    @Query("SELECT * FROM media_file WHERE sourceID = :sourceID AND path = :path") suspend fun file(sourceID: String, path: String): MediaFileRow?
    @Query("SELECT * FROM media_file WHERE id = :id") suspend fun fileById(id: Long): MediaFileRow?
    @Insert suspend fun insertFile(f: MediaFileRow): Long
    @Update suspend fun updateFile(f: MediaFileRow)
    @Query("UPDATE media_file SET isMissing = 1 WHERE sourceID = :sourceID AND seenToken <> :token") suspend fun markUnseenMissing(sourceID: String, token: Long): Int
    @Query("SELECT * FROM file_link WHERE mediaFileID = :fileID") suspend fun linksForFile(fileID: Long): List<FileLinkRow>
    @Insert suspend fun insertLink(l: FileLinkRow): Long
    @Query("DELETE FROM file_link WHERE mediaFileID = :fileID") suspend fun deleteLinks(fileID: Long)

    // ---- Movies / series rows
    @Query("SELECT * FROM movie WHERE matchKey = :key") suspend fun moviesByKey(key: String): List<MovieRow>
    @Query("SELECT * FROM movie WHERE id = :id") suspend fun movieRow(id: Long): MovieRow?
    @Insert suspend fun insertMovie(m: MovieRow): Long
    @Update suspend fun updateMovie(m: MovieRow)
    @Query("SELECT * FROM series WHERE matchKey = :key") suspend fun seriesByKey(key: String): List<SeriesRow>
    @Query("SELECT * FROM series WHERE id = :id") suspend fun seriesRow(id: Long): SeriesRow?
    @Insert suspend fun insertSeries(s: SeriesRow): Long
    @Update suspend fun updateSeries(s: SeriesRow)
    @Query("SELECT * FROM season WHERE seriesID = :seriesID AND seasonNumber = :n") suspend fun season(seriesID: Long, n: Int): SeasonRow?
    @Insert suspend fun insertSeason(s: SeasonRow): Long
    @Query("SELECT * FROM episode WHERE seriesID = :seriesID AND seasonNumber = :s AND episodeNumber = :e") suspend fun episodeRow(seriesID: Long, s: Int, e: Int): EpisodeRow?
    @Query("SELECT * FROM episode WHERE id = :id") suspend fun episodeById(id: Long): EpisodeRow?
    @Insert suspend fun insertEpisode(e: EpisodeRow): Long
    @Update suspend fun updateEpisode(e: EpisodeRow)

    @Query("SELECT * FROM movie WHERE tmdbID = :id LIMIT 1") suspend fun movieByTmdb(id: Int): MovieRow?
    @Query("SELECT * FROM movie WHERE imdbID = :id LIMIT 1") suspend fun movieByImdb(id: String): MovieRow?
    @Query("SELECT * FROM movie WHERE matchKey = :key LIMIT 1") suspend fun movieByKey(key: String): MovieRow?
    @Query("SELECT * FROM movie WHERE year IS NULL OR year = :year") suspend fun moviesForYear(year: Int?): List<MovieRow>
    @Query("SELECT * FROM movie WHERE lower(title) = lower(:title) OR title LIKE :title") suspend fun moviesNamed(title: String): List<MovieRow>
    @Query("SELECT * FROM series WHERE lower(title) = lower(:title) OR title LIKE :title") suspend fun seriesNamed(title: String): List<SeriesRow>
    @Query("SELECT * FROM series WHERE tmdbID = :id LIMIT 1") suspend fun seriesByTmdb(id: Int): SeriesRow?
    @Query("SELECT * FROM series WHERE imdbID = :id LIMIT 1") suspend fun seriesByImdb(id: String): SeriesRow?
    @Query("SELECT * FROM series WHERE matchKey = :key LIMIT 1") suspend fun seriesByKeyOne(key: String): SeriesRow?
    @Query("SELECT * FROM series WHERE year IS NULL OR year = :year") suspend fun seriesForYear(year: Int?): List<SeriesRow>

    /** Movies whose title+year match, ignoring year when [year] is null — for merging local copies into server rows. */
    @Query("SELECT * FROM movie WHERE (matchKey = :key OR (matchKey LIKE 'server:%' AND lower(title) = lower(:title) AND (:year IS NULL OR year = :year)))")
    suspend fun movieCandidates(key: String, title: String, year: Int?): List<MovieRow>
    @Query("SELECT * FROM series WHERE (matchKey = :key OR (matchKey LIKE 'server:%' AND lower(title) = lower(:title)))")
    suspend fun seriesCandidates(key: String, title: String): List<SeriesRow>

    /** Drops works no longer linked to any file (after a source is removed). */
    @Query("DELETE FROM movie WHERE id NOT IN (SELECT movieID FROM file_link WHERE movieID IS NOT NULL)") suspend fun pruneMovies()
    @Query("DELETE FROM episode WHERE id NOT IN (SELECT episodeID FROM file_link WHERE episodeID IS NOT NULL)") suspend fun pruneEpisodes()
    @Query("DELETE FROM season WHERE id NOT IN (SELECT seasonID FROM episode)") suspend fun pruneSeasons()
    @Query("DELETE FROM series WHERE id NOT IN (SELECT seriesID FROM episode)") suspend fun pruneSeries()

    // ---- Lists (scope = source IDs, hide offline optional)
    @Query("""
        SELECT m.id, m.title, m.year, m.overview, m.posterURL, m.backdropURL, m.logoURL, m.runtime, m.rating, m.genres, m.trailerURL, m.metadataSource,
               p.position, p.duration, p.isWatched,
               EXISTS(SELECT 1 FROM favorite WHERE movieID = m.id) AS isFavorite,
               EXISTS(SELECT 1 FROM watchlist WHERE movieID = m.id) AS isWatchlisted,
               COUNT(f.id) AS versionCount, SUM(CASE WHEN $PLAYABLE THEN 1 ELSE 0 END) AS playableCount,
               MAX(f.height) AS maxHeight, MAX(f.hdrType) AS hdrType, m.addedAt, p.lastPlayedAt
        FROM movie m
        JOIN file_link l ON l.movieID = m.id JOIN media_file f ON f.id = l.mediaFileID JOIN source s ON s.id = f.sourceID
        LEFT JOIN playback_state p ON p.movieID = m.id
        WHERE f.isMissing = 0 AND s.isEnabled = 1 AND (:all OR f.sourceID IN (:sources))
        GROUP BY m.id
        HAVING (:hideOffline = 0 OR playableCount > 0)
        ORDER BY m.sortTitle COLLATE NOCASE
    """)
    suspend fun movies(all: Boolean, sources: List<String>, hideOffline: Boolean): List<MovieListRow>

    @Query("""
        SELECT se.id, se.title, se.year, se.overview, se.posterURL, se.backdropURL, se.logoURL, se.rating, se.genres, se.network, se.metadataSource,
               COUNT(DISTINCT e.id) AS episodeCount,
               COUNT(DISTINCT CASE WHEN p.isWatched = 1 THEN e.id END) AS watchedCount,
               COUNT(DISTINCT CASE WHEN $PLAYABLE THEN e.id END) AS playableCount,
               EXISTS(SELECT 1 FROM favorite WHERE seriesID = se.id) AS isFavorite,
               EXISTS(SELECT 1 FROM watchlist WHERE seriesID = se.id) AS isWatchlisted,
               MAX(e.addedAt) AS lastAdded
        FROM series se
        JOIN episode e ON e.seriesID = se.id JOIN file_link l ON l.episodeID = e.id JOIN media_file f ON f.id = l.mediaFileID
        JOIN source s ON s.id = f.sourceID LEFT JOIN playback_state p ON p.episodeID = e.id
        WHERE f.isMissing = 0 AND s.isEnabled = 1 AND (:all OR f.sourceID IN (:sources))
        GROUP BY se.id
        HAVING (:hideOffline = 0 OR playableCount > 0)
        ORDER BY se.sortTitle COLLATE NOCASE
    """)
    suspend fun series(all: Boolean, sources: List<String>, hideOffline: Boolean): List<SeriesListRow>

    @Query("""
        SELECT e.id, e.seriesID, se.title AS seriesTitle, e.seasonNumber, e.episodeNumber, e.title, e.overview, e.airDate, e.stillURL, e.runtime,
               p.position, p.duration, p.isWatched, p.lastPlayedAt,
               COUNT(f.id) AS versionCount, SUM(CASE WHEN $PLAYABLE THEN 1 ELSE 0 END) AS playableCount,
               se.backdropURL AS seriesBackdrop, se.logoURL AS seriesLogo
        FROM episode e JOIN series se ON se.id = e.seriesID
        JOIN file_link l ON l.episodeID = e.id JOIN media_file f ON f.id = l.mediaFileID JOIN source s ON s.id = f.sourceID
        LEFT JOIN playback_state p ON p.episodeID = e.id
        WHERE e.seriesID = :seriesID AND f.isMissing = 0 AND s.isEnabled = 1 AND (:all OR f.sourceID IN (:sources))
        GROUP BY e.id ORDER BY e.seasonNumber, e.episodeNumber
    """)
    suspend fun episodes(seriesID: Long, all: Boolean, sources: List<String>): List<EpisodeListRow>

    @Query("""
        SELECT e.id, e.seriesID, se.title AS seriesTitle, e.seasonNumber, e.episodeNumber, e.title, e.overview, e.airDate, e.stillURL, e.runtime,
               p.position, p.duration, p.isWatched, p.lastPlayedAt,
               (SELECT COUNT(*) FROM file_link WHERE episodeID = e.id) AS versionCount, 1 AS playableCount,
               se.backdropURL AS seriesBackdrop, se.logoURL AS seriesLogo
        FROM episode e JOIN series se ON se.id = e.seriesID LEFT JOIN playback_state p ON p.episodeID = e.id
        WHERE e.id = :id
    """)
    suspend fun episode(id: Long): EpisodeListRow?

    @Query("""
        SELECT l.id AS linkID, l.versionLabel, f.id AS fileID, f.sourceID, f.path, f.fileName, f.size, f.width, f.height, f.hdrType,
               f.videoCodec, f.audioCodec, f.audioChannels, f.serverItemID, f.serverMediaSourceID, f.isMissing,
               s.name AS sourceName, s.kind AS sourceKind, s.isOnline, s.isEnabled, f.addedAt
        FROM file_link l JOIN media_file f ON f.id = l.mediaFileID JOIN source s ON s.id = f.sourceID
        WHERE (l.movieID = :movieID OR l.episodeID = :episodeID) AND f.isMissing = 0
    """)
    suspend fun versions(movieID: Long?, episodeID: Long?): List<VersionRow>

    // ---- Playback / user state
    @Query("SELECT * FROM playback_state WHERE movieID = :id") suspend fun moviePlayback(id: Long): PlaybackRow?
    @Query("SELECT * FROM playback_state WHERE episodeID = :id") suspend fun episodePlayback(id: Long): PlaybackRow?
    @Upsert suspend fun upsertPlayback(p: PlaybackRow)
    @Query("SELECT id FROM episode WHERE seriesID = :seriesID") suspend fun episodeIDs(seriesID: Long): List<Long>
    @Query("SELECT e.seriesID FROM playback_state p JOIN episode e ON e.id = p.episodeID WHERE p.lastPlayedAt IS NOT NULL GROUP BY e.seriesID ORDER BY MAX(p.lastPlayedAt) DESC LIMIT :limit")
    suspend fun recentlyPlayedSeries(limit: Int): List<Long>

    @Query("SELECT COUNT(*) FROM favorite WHERE movieID = :m OR seriesID = :s") suspend fun isFavorite(m: Long?, s: Long?): Int
    @Insert(onConflict = OnConflictStrategy.IGNORE) suspend fun addFavorite(f: FavoriteRow)
    @Query("DELETE FROM favorite WHERE movieID = :m OR seriesID = :s") suspend fun removeFavorite(m: Long?, s: Long?)
    @Insert(onConflict = OnConflictStrategy.IGNORE) suspend fun addWatchlist(w: WatchlistRow)
    @Query("DELETE FROM watchlist WHERE movieID = :m OR seriesID = :s") suspend fun removeWatchlist(m: Long?, s: Long?)

    @Query("SELECT * FROM credit WHERE movieID = :m OR seriesID = :s ORDER BY sortOrder") suspend fun credits(m: Long?, s: Long?): List<CreditRow>
    @Query("DELETE FROM credit WHERE movieID = :m OR seriesID = :s") suspend fun clearCredits(m: Long?, s: Long?)
    @Insert suspend fun insertCredits(c: List<CreditRow>)

    @Transaction
    suspend fun removeSource(id: String) {
        deleteSource(id)
        prune()
    }

    @Transaction
    suspend fun prune() { pruneMovies(); pruneEpisodes(); pruneSeasons(); pruneSeries() }
}

@Database(
    entities = [SourceRow::class, MediaFileRow::class, MovieRow::class, SeriesRow::class, SeasonRow::class, EpisodeRow::class,
        FileLinkRow::class, PlaybackRow::class, FavoriteRow::class, WatchlistRow::class, CreditRow::class],
    version = 1,
    exportSchema = true,
)
abstract class LibraryDatabase : RoomDatabase() {
    abstract fun dao(): LibraryDao

    companion object {
        fun open(context: Context, name: String = "library.sqlite"): LibraryDatabase =
            Room.databaseBuilder(context, LibraryDatabase::class.java, name).build()
    }
}
