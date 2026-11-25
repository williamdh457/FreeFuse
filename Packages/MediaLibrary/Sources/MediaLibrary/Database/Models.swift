import Foundation
import GRDB

// All records follow the same conventions:
// - `id` is an auto-incremented `Int64?` (nil before insertion; use
//   `insertAndFetch(_:)` to get the stored copy back).
// - Column names equal the Swift property names (camelCase); table names are
//   snake_case.

// MARK: - Source

public struct Source: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "source"
    public var id: Int64?
    public var name: String
    public var kind: SourceKind
    /// Root location. A file system path for `.local`, a URL string otherwise.
    public var rootPath: String
    public var isEnabled: Bool
    public var createdAt: Date
    public var lastScannedAt: Date?
    /// Last known reachability; offline sources keep their files (grayed in the UI) instead of marking them missing.
    public var isOnline: Bool

    public init(id: Int64? = nil, name: String, kind: SourceKind = .local, rootPath: String,
                isEnabled: Bool = true, createdAt: Date = Date(), lastScannedAt: Date? = nil, isOnline: Bool = true) {
        self.id = id; self.name = name; self.kind = kind; self.rootPath = rootPath
        self.isEnabled = isEnabled; self.createdAt = createdAt; self.lastScannedAt = lastScannedAt; self.isOnline = isOnline
    }

    public var rootURL: URL {
        kind == .local ? URL(fileURLWithPath: rootPath) : (URL(string: rootPath) ?? URL(fileURLWithPath: rootPath))
    }
}

// MARK: - MediaFile

public struct MediaFile: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "media_file"
    public var id: Int64?
    public var sourceID: Int64
    /// Path relative to the source root (always uses `/`).
    public var path: String
    /// Absolute URL string (file:// for local sources).
    public var url: String
    public var fileName: String
    public var size: Int64
    public var modifiedAt: Date
    public var duration: Double?
    public var width: Int?
    public var height: Int?
    public var hdrType: HDRType?
    public var videoCodec: String?
    public var audioCodec: String?
    public var container: String?
    public var bitRate: Int64?
    public var audioChannels: Int?
    public var kind: MediaKind?
    public var isMissing: Bool
    public var addedAt: Date
    public var updatedAt: Date
    public var probedAt: Date?
    public var probeState: String = "unprobed"

    public init(id: Int64? = nil, sourceID: Int64, path: String, url: String, fileName: String,
                size: Int64, modifiedAt: Date, duration: Double? = nil, width: Int? = nil, height: Int? = nil,
                hdrType: HDRType? = nil, videoCodec: String? = nil, audioCodec: String? = nil,
                container: String? = nil, bitRate: Int64? = nil, audioChannels: Int? = nil,
                kind: MediaKind? = nil, isMissing: Bool = false, addedAt: Date = Date(),
                updatedAt: Date = Date(), probedAt: Date? = nil) {
        self.id = id; self.sourceID = sourceID; self.path = path; self.url = url; self.fileName = fileName
        self.size = size; self.modifiedAt = modifiedAt; self.duration = duration; self.width = width
        self.height = height; self.hdrType = hdrType; self.videoCodec = videoCodec; self.audioCodec = audioCodec
        self.container = container; self.bitRate = bitRate; self.audioChannels = audioChannels; self.kind = kind
        self.isMissing = isMissing; self.addedAt = addedAt; self.updatedAt = updatedAt; self.probedAt = probedAt
    }

    public var resolutionClass: ResolutionClass { ResolutionClass(width: width, height: height) }
    public var fileURL: URL? { URL(string: url) }
}

// MARK: - Movie

public struct Movie: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "movie"
    public var id: Int64?
    public var title: String
    public var originalTitle: String?
    public var sortTitle: String
    public var nfoDetails: NFODetails? = nil
    public var year: Int?
    public var releaseDate: String?
    public var overview: String?
    public var tagline: String?
    public var rating: Double?
    public var runtime: Int?
    public var posterURL: String?
    public var backdropURL: String?
    /// Local cached copy of the poster (file path), filled by `ArtworkCache`.
    public var posterPath: String?
    public var backdropPath: String?
    public var tmdbID: Int?
    public var imdbID: String?
    /// Transparent title logo (TMDB images.logos) and an online trailer page (TMDB videos).
    public var logoURL: String? = nil
    public var trailerURL: String? = nil
    /// Normalized "title|year" used to merge versions of the same movie.
    public var matchKey: String
    public var metadataSource: String?
    public var metadataUpdatedAt: Date?
    /// User locked the match (via re-match); automatic refresh keeps the IDs.
    public var isLocked: Bool
    public var addedAt: Date
    public var updatedAt: Date

    public init(id: Int64? = nil, title: String, originalTitle: String? = nil, sortTitle: String? = nil,
                year: Int? = nil, releaseDate: String? = nil, overview: String? = nil, tagline: String? = nil,
                rating: Double? = nil, runtime: Int? = nil, posterURL: String? = nil, backdropURL: String? = nil,
                posterPath: String? = nil, backdropPath: String? = nil, tmdbID: Int? = nil, imdbID: String? = nil,
                matchKey: String? = nil, metadataSource: String? = nil, metadataUpdatedAt: Date? = nil,
                isLocked: Bool = false, addedAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.title = title; self.originalTitle = originalTitle
        self.sortTitle = sortTitle ?? TitleNormalizer.sortTitle(title)
        self.year = year; self.releaseDate = releaseDate; self.overview = overview; self.tagline = tagline
        self.rating = rating; self.runtime = runtime; self.posterURL = posterURL; self.backdropURL = backdropURL
        self.posterPath = posterPath; self.backdropPath = backdropPath; self.tmdbID = tmdbID; self.imdbID = imdbID
        self.matchKey = matchKey ?? TitleNormalizer.matchKey(title: title, year: year)
        self.metadataSource = metadataSource; self.metadataUpdatedAt = metadataUpdatedAt; self.isLocked = isLocked
        self.addedAt = addedAt; self.updatedAt = updatedAt
    }
}

// MARK: - Series / Season / Episode

public struct Series: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "series"
    public var id: Int64?
    public var title: String
    public var originalTitle: String?
    public var sortTitle: String
    public var nfoDetails: NFODetails? = nil
    public var year: Int?
    public var firstAirDate: String?
    public var overview: String?
    public var rating: Double?
    public var status: String?
    public var posterURL: String?
    public var backdropURL: String?
    public var posterPath: String?
    public var backdropPath: String?
    public var tmdbID: Int?
    public var tvmazeID: Int?
    public var imdbID: String?
    public var logoURL: String? = nil
    public var trailerURL: String? = nil
    public var matchKey: String
    public var metadataSource: String?
    public var metadataUpdatedAt: Date?
    public var isLocked: Bool
    public var addedAt: Date
    public var updatedAt: Date

    public init(id: Int64? = nil, title: String, originalTitle: String? = nil, sortTitle: String? = nil,
                year: Int? = nil, firstAirDate: String? = nil, overview: String? = nil, rating: Double? = nil,
                status: String? = nil, posterURL: String? = nil, backdropURL: String? = nil,
                posterPath: String? = nil, backdropPath: String? = nil, tmdbID: Int? = nil,
                tvmazeID: Int? = nil, imdbID: String? = nil, matchKey: String? = nil,
                metadataSource: String? = nil, metadataUpdatedAt: Date? = nil, isLocked: Bool = false,
                addedAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.title = title; self.originalTitle = originalTitle
        self.sortTitle = sortTitle ?? TitleNormalizer.sortTitle(title)
        self.year = year; self.firstAirDate = firstAirDate; self.overview = overview; self.rating = rating
        self.status = status; self.posterURL = posterURL; self.backdropURL = backdropURL
        self.posterPath = posterPath; self.backdropPath = backdropPath; self.tmdbID = tmdbID
        self.tvmazeID = tvmazeID; self.imdbID = imdbID
        self.matchKey = matchKey ?? TitleNormalizer.matchKey(title: title, year: nil)
        self.metadataSource = metadataSource; self.metadataUpdatedAt = metadataUpdatedAt; self.isLocked = isLocked
        self.addedAt = addedAt; self.updatedAt = updatedAt
    }
}

public struct Season: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "season"
    public var id: Int64?
    public var seriesID: Int64
    public var seasonNumber: Int
    public var title: String?
    public var overview: String?
    public var posterURL: String?
    public var airDate: String?

    public init(id: Int64? = nil, seriesID: Int64, seasonNumber: Int, title: String? = nil,
                overview: String? = nil, posterURL: String? = nil, airDate: String? = nil) {
        self.id = id; self.seriesID = seriesID; self.seasonNumber = seasonNumber; self.title = title
        self.overview = overview; self.posterURL = posterURL; self.airDate = airDate
    }

    public var displayTitle: String { title ?? (seasonNumber == 0 ? "Specials" : "Season \(seasonNumber)") }
}

public struct Episode: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "episode"
    public var id: Int64?
    public var seriesID: Int64
    public var seasonID: Int64
    public var seasonNumber: Int
    public var episodeNumber: Int
    public var title: String?
    public var overview: String?
    public var airDate: String?
    public var stillURL: String?
    public var runtime: Int?
    public var rating: Double?
    public var addedAt: Date
    public var updatedAt: Date

    public init(id: Int64? = nil, seriesID: Int64, seasonID: Int64, seasonNumber: Int, episodeNumber: Int,
                title: String? = nil, overview: String? = nil, airDate: String? = nil, stillURL: String? = nil,
                runtime: Int? = nil, rating: Double? = nil, addedAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.seriesID = seriesID; self.seasonID = seasonID; self.seasonNumber = seasonNumber
        self.episodeNumber = episodeNumber; self.title = title; self.overview = overview; self.airDate = airDate
        self.stillURL = stillURL; self.runtime = runtime; self.rating = rating
        self.addedAt = addedAt; self.updatedAt = updatedAt
    }

    public var code: String { String(format: "S%02dE%02d", seasonNumber, episodeNumber) }
}

// MARK: - FileLink (work <-> file, many-to-many; one row per version)

public struct FileLink: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "file_link"
    public var id: Int64?
    public var mediaFileID: Int64
    public var movieID: Int64?
    public var episodeID: Int64?
    /// e.g. "2160p", "Director's Cut", "1080p".
    public var versionLabel: String?
    public var isPrimary: Bool
    public var createdAt: Date

    public init(id: Int64? = nil, mediaFileID: Int64, movieID: Int64? = nil, episodeID: Int64? = nil,
                versionLabel: String? = nil, isPrimary: Bool = false, createdAt: Date = Date()) {
        self.id = id; self.mediaFileID = mediaFileID; self.movieID = movieID; self.episodeID = episodeID
        self.versionLabel = versionLabel; self.isPrimary = isPrimary; self.createdAt = createdAt
    }
}

// MARK: - Extra

public struct Extra: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "extra"
    public var id: Int64?
    public var mediaFileID: Int64
    public var movieID: Int64?
    public var seriesID: Int64?
    public var title: String
    public var kind: ExtraKind
    public var addedAt: Date

    public init(id: Int64? = nil, mediaFileID: Int64, movieID: Int64? = nil, seriesID: Int64? = nil,
                title: String, kind: ExtraKind, addedAt: Date = Date()) {
        self.id = id; self.mediaFileID = mediaFileID; self.movieID = movieID; self.seriesID = seriesID
        self.title = title; self.kind = kind; self.addedAt = addedAt
    }
}

// MARK: - People / credits / genres

public struct Person: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "person"
    public var id: Int64?
    public var name: String
    public var tmdbID: Int?
    public var tvmazeID: Int?
    public var profileURL: String?
    public var biography: String? = nil
    public var birthday: String? = nil
    public var deathday: String? = nil
    public var birthplace: String? = nil
    /// JSON-encoded `[PersonWork]` from the online provider.
    public var knownFor: String? = nil
    public var detailFetchedAt: Date? = nil

    public init(id: Int64? = nil, name: String, tmdbID: Int? = nil, tvmazeID: Int? = nil, profileURL: String? = nil) {
        self.id = id; self.name = name; self.tmdbID = tmdbID; self.tvmazeID = tvmazeID; self.profileURL = profileURL
    }
}

public struct Credit: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "credit"
    public var id: Int64?
    public var personID: Int64
    public var movieID: Int64?
    public var seriesID: Int64?
    public var episodeID: Int64?
    public var role: CreditRole
    public var character: String?
    public var sortOrder: Int

    public init(id: Int64? = nil, personID: Int64, movieID: Int64? = nil, seriesID: Int64? = nil,
                episodeID: Int64? = nil, role: CreditRole, character: String? = nil, sortOrder: Int = 0) {
        self.id = id; self.personID = personID; self.movieID = movieID; self.seriesID = seriesID
        self.episodeID = episodeID; self.role = role; self.character = character; self.sortOrder = sortOrder
    }
}

public struct Genre: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "genre"
    public var id: Int64?
    public var name: String
    public var tmdbID: Int?

    public init(id: Int64? = nil, name: String, tmdbID: Int? = nil) {
        self.id = id; self.name = name; self.tmdbID = tmdbID
    }
}

public struct MovieGenre: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "movie_genre"
    public var movieID: Int64
    public var genreID: Int64
    public init(movieID: Int64, genreID: Int64) { self.movieID = movieID; self.genreID = genreID }
}

public struct SeriesGenre: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "series_genre"
    public var seriesID: Int64
    public var genreID: Int64
    public init(seriesID: Int64, genreID: Int64) { self.seriesID = seriesID; self.genreID = genreID }
}

// MARK: - Playback state

public struct PlaybackState: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "playback_state"
    public var id: Int64?
    public var profileID: Int64
    public var movieID: Int64?
    public var episodeID: Int64?
    /// File that was last played (which version).
    public var mediaFileID: Int64?
    /// Seconds.
    public var position: Double
    /// Seconds.
    public var duration: Double?
    public var isWatched: Bool
    public var playCount: Int
    public var lastPlayedAt: Date?
    public var updatedAt: Date
    public var hiddenFromContinueWatching: Bool = false

    public init(id: Int64? = nil, profileID: Int64 = LibraryProfile.defaultID, movieID: Int64? = nil, episodeID: Int64? = nil, mediaFileID: Int64? = nil,
                position: Double = 0, duration: Double? = nil, isWatched: Bool = false, playCount: Int = 0,
                lastPlayedAt: Date? = nil, updatedAt: Date = Date(), hiddenFromContinueWatching: Bool = false) {
        self.id = id; self.profileID = profileID; self.movieID = movieID; self.episodeID = episodeID; self.mediaFileID = mediaFileID
        self.position = position; self.duration = duration; self.isWatched = isWatched; self.playCount = playCount
        self.lastPlayedAt = lastPlayedAt; self.updatedAt = updatedAt
        self.hiddenFromContinueWatching = hiddenFromContinueWatching
    }

    /// 0...1 when the duration is known.
    public var progress: Double? {
        guard let duration, duration > 0 else { return nil }
        return min(max(position / duration, 0), 1)
    }
}

// MARK: - Favorites / collections / playlists

/// Infuse "Watchlist" (bookmark button), same shape as `Favorite`.
public struct WatchlistEntry: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "watchlist"
    public var id: Int64?
    public var profileID: Int64
    public var movieID: Int64?
    public var seriesID: Int64?
    public var episodeID: Int64?
    public var createdAt: Date

    public init(id: Int64? = nil, profileID: Int64 = LibraryProfile.defaultID, movieID: Int64? = nil, seriesID: Int64? = nil, episodeID: Int64? = nil, createdAt: Date = Date()) {
        self.id = id; self.profileID = profileID; self.movieID = movieID; self.seriesID = seriesID; self.episodeID = episodeID; self.createdAt = createdAt
    }
    public var item: MediaItemRef? { MediaItemRef(movieID: movieID, seriesID: seriesID, episodeID: episodeID) }
}

/// Cached third-party rating (Douban, IMDb, Rotten Tomatoes, Metacritic…).
public struct ExternalRating: Codable, Sendable, Hashable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "external_rating"
    public var subject: String
    public var source: String
    public var value: Double?
    public var display: String?
    public var votes: Int?
    public var url: String?
    public var fetchedAt: Date
    public init(subject: String, source: String, value: Double?, display: String?, votes: Int? = nil, url: String? = nil, fetchedAt: Date = Date()) {
        self.subject = subject; self.source = source; self.value = value; self.display = display
        self.votes = votes; self.url = url; self.fetchedAt = fetchedAt
    }
}

/// One work in a person's filmography (online provider).
public struct PersonWork: Codable, Sendable, Hashable, Identifiable {
    public var title: String
    public var year: Int?
    public var character: String?
    public var posterURL: String?
    public var isSeries: Bool
    public var id: String { "\(title)-\(year ?? 0)-\(character ?? "")" }
    public init(title: String, year: Int?, character: String?, posterURL: String?, isSeries: Bool) {
        self.title = title; self.year = year; self.character = character; self.posterURL = posterURL; self.isSeries = isSeries
    }
}

public struct Favorite: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "favorite"
    public var id: Int64?
    public var profileID: Int64
    public var movieID: Int64?
    public var seriesID: Int64?
    public var episodeID: Int64?
    public var createdAt: Date

    public init(id: Int64? = nil, profileID: Int64 = LibraryProfile.defaultID, movieID: Int64? = nil, seriesID: Int64? = nil, episodeID: Int64? = nil,
                createdAt: Date = Date()) {
        self.id = id; self.profileID = profileID; self.movieID = movieID; self.seriesID = seriesID; self.episodeID = episodeID
        self.createdAt = createdAt
    }

    public var item: MediaItemRef? { MediaItemRef(movieID: movieID, seriesID: seriesID, episodeID: episodeID) }
}

public struct Collection: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "collection"
    public var id: Int64?
    public var name: String
    public var overview: String?
    public var posterURL: String?
    /// Set for automatic TMDB collections ("belongs_to_collection").
    public var tmdbCollectionID: Int?
    public var sortOrder: String? = nil
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: Int64? = nil, name: String, overview: String? = nil, posterURL: String? = nil,
                tmdbCollectionID: Int? = nil, sortOrder: String? = nil, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.name = name; self.overview = overview; self.posterURL = posterURL
        self.tmdbCollectionID = tmdbCollectionID; self.sortOrder = sortOrder
        self.createdAt = createdAt; self.updatedAt = updatedAt
    }

    public var effectiveSortOrder: CollectionSortOrder {
        sortOrder.flatMap(CollectionSortOrder.init(rawValue:)) ?? (tmdbCollectionID != nil ? .releaseDate : .manual)
    }
}

public struct CollectionItem: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "collection_item"
    public var id: Int64?
    public var collectionID: Int64
    public var movieID: Int64?
    public var seriesID: Int64?
    public var position: Int
    public var addedAt: Date

    public init(id: Int64? = nil, collectionID: Int64, movieID: Int64? = nil, seriesID: Int64? = nil,
                position: Int = 0, addedAt: Date = Date()) {
        self.id = id; self.collectionID = collectionID; self.movieID = movieID; self.seriesID = seriesID
        self.position = position; self.addedAt = addedAt
    }

    public var item: MediaItemRef? { MediaItemRef(movieID: movieID, seriesID: seriesID, episodeID: nil) }
}

public struct Playlist: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "playlist"
    public var id: Int64?
    public var profileID: Int64?
    public var name: String
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: Int64? = nil, profileID: Int64? = nil, name: String, createdAt: Date = Date(), updatedAt: Date = Date()) {
        self.id = id; self.profileID = profileID; self.name = name; self.createdAt = createdAt; self.updatedAt = updatedAt
    }
}

public struct PlaylistItem: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "playlist_item"
    public var id: Int64?
    public var playlistID: Int64
    public var movieID: Int64?
    public var episodeID: Int64?
    public var position: Int
    public var addedAt: Date

    public init(id: Int64? = nil, playlistID: Int64, movieID: Int64? = nil, episodeID: Int64? = nil,
                position: Int = 0, addedAt: Date = Date()) {
        self.id = id; self.playlistID = playlistID; self.movieID = movieID; self.episodeID = episodeID
        self.position = position; self.addedAt = addedAt
    }

    public var item: MediaItemRef? { MediaItemRef(movieID: movieID, seriesID: nil, episodeID: episodeID) }
}

// MARK: - Associations

extension Movie {
    public static let fileLinks = hasMany(FileLink.self)
    public static let files = hasMany(MediaFile.self, through: fileLinks, using: FileLink.file)
    public static let extras = hasMany(Extra.self)
    public static let playbackState = hasOne(PlaybackState.self)
}

extension Series {
    public static let seasons = hasMany(Season.self)
    public static let episodes = hasMany(Episode.self)
    public static let extras = hasMany(Extra.self)
}

extension Season {
    public static let series = belongsTo(Series.self)
    public static let episodes = hasMany(Episode.self)
}

extension Episode {
    public static let series = belongsTo(Series.self)
    public static let season = belongsTo(Season.self)
    public static let fileLinks = hasMany(FileLink.self)
    public static let files = hasMany(MediaFile.self, through: fileLinks, using: FileLink.file)
    public static let playbackState = hasOne(PlaybackState.self)
}

extension FileLink {
    public static let file = belongsTo(MediaFile.self)
    public static let movie = belongsTo(Movie.self)
    public static let episode = belongsTo(Episode.self)
}

extension MediaFile {
    public static let source = belongsTo(Source.self)
    public static let links = hasMany(FileLink.self)
}

extension Extra {
    public static let file = belongsTo(MediaFile.self)
}


/// Personal rating, 0–10 (half stars = 1-point steps on a 5-star control).
public struct UserRating: Codable, Sendable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "user_rating"
    public var id: Int64?
    public var profileID: Int64
    public var movieID: Int64?
    public var seriesID: Int64?
    public var episodeID: Int64?
    /// nil = cleared (tombstone).
    public var value: Double?
    public var updatedAt: Date
    public init(id: Int64? = nil, profileID: Int64 = LibraryProfile.defaultID, movieID: Int64? = nil, seriesID: Int64? = nil, episodeID: Int64? = nil, value: Double?, updatedAt: Date = Date()) {
        self.id = id; self.profileID = profileID; self.movieID = movieID; self.seriesID = seriesID; self.episodeID = episodeID; self.value = value; self.updatedAt = updatedAt
    }
    public var item: MediaItemRef? { MediaItemRef(movieID: movieID, seriesID: seriesID, episodeID: episodeID) }
}
