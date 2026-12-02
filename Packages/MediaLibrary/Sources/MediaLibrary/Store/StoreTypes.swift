import Foundation
import GRDB

/// Which media types `dailyPicks` draws from.
public enum DailyPicksKind: Sendable, Hashable {
    case all, movies, shows
}

/// Which sources a query looks at. `sourceIDs == nil` means every enabled source ("全部").
public struct SourceScope: Sendable, Hashable, Codable {
    public var sourceIDs: Set<Int64>?
    /// Hide items whose only copies are on offline (unplugged / unreachable) sources.
    public var hideOffline: Bool
    /// Versions on these sources sort first (the source the user is browsing).
    public var preferredSourceIDs: Set<Int64>?
    /// Ordered source IDs reflecting the user's global source priority (index 0 = highest).
    public var sourcePriority: [Int64]

    public init(sourceIDs: Set<Int64>? = nil, hideOffline: Bool = false,
                preferredSourceIDs: Set<Int64>? = nil, sourcePriority: [Int64] = []) {
        self.sourceIDs = sourceIDs
        self.hideOffline = hideOffline
        self.preferredSourceIDs = preferredSourceIDs
        self.sourcePriority = sourcePriority
    }

    private enum CodingKeys: String, CodingKey {
        case sourceIDs, hideOffline, preferredSourceIDs, sourcePriority
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sourceIDs = try c.decodeIfPresent(Set<Int64>.self, forKey: .sourceIDs)
        hideOffline = try c.decodeIfPresent(Bool.self, forKey: .hideOffline) ?? false
        preferredSourceIDs = try c.decodeIfPresent(Set<Int64>.self, forKey: .preferredSourceIDs)
        sourcePriority = try c.decodeIfPresent([Int64].self, forKey: .sourcePriority) ?? []
    }

    public static let all = SourceScope()
    public var isAll: Bool { sourceIDs == nil }

    /// SQL predicate on a `media_file` alias: present, on an enabled source inside the scope.
    func usable(_ f: String = "f", requireOnline: Bool? = nil) -> String {
        var source = "SELECT id FROM source WHERE isEnabled = 1"
        if requireOnline ?? hideOffline { source += " AND isOnline = 1" }
        if let ids = sourceIDs { source += ids.isEmpty ? " AND 0" : " AND id IN (\(ids.sorted().map(String.init).joined(separator: ",")))" }
        return "\(f).isMissing = 0 AND \(f).sourceID IN (\(source))"
    }
}

/// A file playable for a movie / episode, with its version label.
public struct MediaVersion: Sendable, Hashable, Identifiable {
    public var link: FileLink
    public var file: MediaFile
    /// Library source row (one per local share / per server library).
    public var sourceName: String = ""
    public var sourceKind: SourceKind = .other
    public var isOnline: Bool = true
    public var isSourceEnabled: Bool = true
    public var id: Int64 { link.id ?? -1 }
    public var label: String { link.versionLabel ?? file.derivedVersionLabel ?? file.fileName }
    /// Present on disk / server and its source is reachable right now.
    public var isPlayable: Bool { !file.isMissing && isOnline && isSourceEnabled }
    public init(link: FileLink, file: MediaFile, sourceName: String = "", sourceKind: SourceKind = .other,
                isOnline: Bool = true, isSourceEnabled: Bool = true) {
        self.link = link; self.file = file; self.sourceName = sourceName; self.sourceKind = sourceKind
        self.isOnline = isOnline; self.isSourceEnabled = isSourceEnabled
    }
}

public struct MovieListItem: Sendable, Hashable, Identifiable {
    public var movie: Movie
    public var playback: PlaybackState?
    /// Best available resolution among versions.
    public var resolution: ResolutionClass
    /// Best HDR format among versions.
    public var hdrType: HDRType
    public var versionCount: Int
    public var isFavorite: Bool
    /// Has copies, but every one sits on an offline source (show grayed, "离线").
    public var isOffline: Bool = false
    public var id: Int64 { movie.id ?? -1 }
    public var isWatched: Bool { playback?.isWatched ?? false }
}

public struct SeriesListItem: Sendable, Hashable, Identifiable {
    public var series: Series
    public var episodeCount: Int
    public var watchedEpisodeCount: Int
    public var lastEpisodeAddedAt: Date?
    public var isFavorite: Bool
    public var isOffline: Bool = false
    public var id: Int64 { series.id ?? -1 }
    public var unwatchedEpisodeCount: Int { episodeCount - watchedEpisodeCount }
    public var isWatched: Bool { episodeCount > 0 && watchedEpisodeCount == episodeCount }
}

public enum LibraryItem: Sendable, Hashable, Identifiable {
    case movie(MovieListItem)
    case series(SeriesListItem)

    public var id: String {
        switch self {
        case .movie(let m): "movie-\(m.id)"
        case .series(let s): "series-\(s.id)"
        }
    }

    public var ref: MediaItemRef {
        switch self {
        case .movie(let m): .movie(m.id)
        case .series(let s): .series(s.id)
        }
    }

    public var title: String {
        switch self {
        case .movie(let m): m.movie.title
        case .series(let s): s.series.title
        }
    }

    public var isOffline: Bool {
        switch self {
        case .movie(let m): m.isOffline
        case .series(let s): s.isOffline
        }
    }
}

public struct SeasonListItem: Sendable, Hashable, Identifiable {
    public var season: Season
    public var episodeCount: Int
    public var watchedEpisodeCount: Int
    public var id: Int64 { season.id ?? -1 }
}

public struct EpisodeListItem: Sendable, Hashable, Identifiable {
    public var episode: Episode
    public var playback: PlaybackState?
    public var versions: [MediaVersion]
    public var id: Int64 { episode.id ?? -1 }
    public var isWatched: Bool { playback?.isWatched ?? false }
    public var isAvailable: Bool { versions.contains { !$0.file.isMissing } }
    /// Available but every copy is on an offline source.
    public var isOffline: Bool { isAvailable && !versions.contains(where: \.isPlayable) }
}

public struct ContinueWatchingItem: Sendable, Hashable, Identifiable {
    public enum Content: Sendable, Hashable {
        case movie(Movie)
        case episode(Episode, Series)
    }

    public var content: Content
    public var playback: PlaybackState?
    /// True for "next episode" suggestions (the previous one was finished).
    public var isUpNext: Bool
    public var sortDate: Date
    public var isOffline: Bool = false

    public var id: String {
        switch content {
        case .movie(let m): "movie-\(m.id ?? -1)"
        case .episode(let e, _): "episode-\(e.id ?? -1)"
        }
    }

    public var ref: MediaItemRef {
        switch content {
        case .movie(let m): .movie(m.id ?? -1)
        case .episode(let e, _): .episode(e.id ?? -1)
        }
    }
}

public struct MovieDetail: Sendable, Hashable {
    public var movie: Movie
    public var versions: [MediaVersion]
    public var extras: [Extra]
    public var genres: [String]
    public var cast: [CastEntry]
    public var crew: [CastEntry]
    public var playback: PlaybackState?
    public var isFavorite: Bool
    public var collections: [Collection]
    public var isWatchlisted: Bool = false
}

public struct SeriesDetail: Sendable, Hashable {
    public var series: Series
    public var seasons: [SeasonListItem]
    public var extras: [Extra]
    public var genres: [String]
    public var cast: [CastEntry]
    public var isFavorite: Bool
    public var isWatchlisted: Bool = false
}

/// Single-episode page (Infuse: tap the text under an episode card).
public struct EpisodeDetail: Sendable, Hashable {
    public var item: EpisodeListItem
    public var series: Series
    public var cast: [CastEntry]
    public var isFavorite: Bool
    public var isWatchlisted: Bool
}

/// Person sheet: cached bio plus the works of this person that exist in the library.
public struct PersonDetail: Sendable, Hashable {
    public var person: Person
    public var libraryWorks: [LibraryItem]
    public var onlineWorks: [PersonWork]
}

public struct CastEntry: Sendable, Hashable, Identifiable {
    public var person: Person
    public var role: CreditRole
    public var character: String?
    public var id: String { "\(person.id ?? -1)-\(role.rawValue)-\(character ?? "")" }
}

public struct SearchResult: Sendable, Hashable, Identifiable {
    public var kind: MetadataKind
    public var itemID: Int64
    public var title: String
    public var originalTitle: String?
    public var year: Int?
    public var posterURL: String?
    public var posterPath: String?
    public var id: String { "\(kind.rawValue)-\(itemID)" }
    public var ref: MediaItemRef { kind == .movie ? .movie(itemID) : .series(itemID) }
}

public struct PlaylistEntry: Sendable, Hashable, Identifiable {
    public var item: PlaylistItem
    public var ref: MediaItemRef
    public var title: String
    public var subtitle: String?
    public var posterURL: String?
    /// Local cached copy of the poster (movies) / series poster (episodes).
    public var posterPath: String?
    /// Landscape still for an episode (the series backdrop is the fallback).
    public var stillURL: String?
    public var backdropURL: String?
    public var backdropPath: String?
    public var overview: String?
    /// Metadata runtime in minutes (episode runtime or movie runtime).
    public var runtime: Int?
    /// Series of an episode entry, for the series poster fallback.
    public var seriesID: Int64?
    public var seriesTitle: String?
    /// "S01E02" for an episode entry.
    public var episodeCode: String?
    /// Last playback position in seconds (0 when never played).
    public var position: Double = 0
    /// Known duration in seconds (playback state first, then the best file).
    public var duration: Double?
    public var isWatched: Bool = false
    /// At least one file exists on an enabled source.
    public var isAvailable: Bool = true
    /// Available, but every copy sits on an offline source.
    public var isOffline: Bool = false
    public var isFavorite: Bool = false
    public var lastPlayedAt: Date?
    /// Best file dimensions / HDR, used for the hero badges.
    public var width: Int?
    public var height: Int?
    public var hdrRaw: String?
    public var id: Int64 { item.id ?? -1 }

    /// 0...1 when the duration is known.
    public var progress: Double? {
        guard let duration, duration > 0 else { return nil }
        return min(max(position / duration, 0), 1)
    }

    /// Seconds left, when both position and duration are known.
    public var remaining: Double? {
        guard let duration, duration > 0 else { return nil }
        return max(0, duration - position)
    }

    /// Started but not finished. A position without a known duration still counts.
    public var isInProgress: Bool {
        guard !isWatched, position > 5 else { return false }
        if let progress { return progress < 0.9 }
        return true
    }

    public var resolution: ResolutionClass? {
        guard width != nil || height != nil else { return nil }
        return ResolutionClass(width: width, height: height)
    }

    public var hdrType: HDRType? {
        hdrRaw.flatMap(HDRType.init(rawValue:))
    }
}

/// One row of the playlists index: artwork previews + aggregate state, loaded in one pass.
public struct PlaylistSummary: Sendable, Hashable, Identifiable {
    public var playlist: Playlist
    public var entryCount: Int
    public var inProgressCount: Int
    /// Sum of known durations, nil when no entry has a duration.
    public var totalDuration: Double?
    /// Up to three entries: in-progress first (most recent), then playlist order.
    public var previews: [PlaylistEntry]
    public var id: Int64 { playlist.id ?? -1 }

    public init(playlist: Playlist, entryCount: Int, inProgressCount: Int,
                totalDuration: Double?, previews: [PlaylistEntry]) {
        self.playlist = playlist
        self.entryCount = entryCount
        self.inProgressCount = inProgressCount
        self.totalDuration = totalDuration
        self.previews = previews
    }
}

public struct UnidentifiedFileItem: Sendable, Hashable, Identifiable {
    public var file: MediaFile
    public var sourceName: String
    public var sourceKind: SourceKind
    public var isOffline: Bool
    /// Target suitable for `RematchSheet` (`.movie(id)` or `.series(id)`, or `nil` if unlinked).
    public var targetRef: MediaItemRef?
    /// Direct library item reference (`.movie(id)` or `.episode(id)`).
    public var itemRef: MediaItemRef?
    public var linkedTitle: String?
    public var seasonNumber: Int?
    public var episodeNumber: Int?

    public var id: Int64 { file.id ?? -1 }

    public init(file: MediaFile, sourceName: String, sourceKind: SourceKind, isOffline: Bool,
                targetRef: MediaItemRef? = nil, itemRef: MediaItemRef? = nil,
                linkedTitle: String? = nil, seasonNumber: Int? = nil, episodeNumber: Int? = nil) {
        self.file = file; self.sourceName = sourceName; self.sourceKind = sourceKind; self.isOffline = isOffline
        self.targetRef = targetRef; self.itemRef = itemRef; self.linkedTitle = linkedTitle
        self.seasonNumber = seasonNumber; self.episodeNumber = episodeNumber
    }
}

public struct LibraryCounts: Sendable, Equatable {
    public var movies: Int
    public var series: Int
    public var episodes: Int
    public var extras: Int
    public var files: Int
    public var missingFiles: Int
    public var unidentifiedFiles: Int

    public init(movies: Int, series: Int, episodes: Int, extras: Int,
                files: Int, missingFiles: Int, unidentifiedFiles: Int = 0) {
        self.movies = movies; self.series = series; self.episodes = episodes; self.extras = extras
        self.files = files; self.missingFiles = missingFiles; self.unidentifiedFiles = unidentifiedFiles
    }
}

// MARK: - Filters

/// "1940s" … "2020+". `.s1940s` also includes anything older.
public enum Decade: Int, Sendable, CaseIterable, Hashable {
    case s1940s = 1940, s1950s = 1950, s1960s = 1960, s1970s = 1970, s1980s = 1980,
         s1990s = 1990, s2000s = 2000, s2010s = 2010, s2020sAndLater = 2020

    public var displayName: String { self == .s2020sAndLater ? "2020+" : "\(rawValue)s" }

    var lowerBound: Int? { self == .s1940s ? nil : rawValue }
    var upperBound: Int? { self == .s2020sAndLater ? nil : rawValue + 9 }
}

public enum RatingBand: Int, Sendable, CaseIterable, Hashable {
    case under5 = 0, from5 = 5, from6 = 6, from7 = 7, from8 = 8, from9 = 9

    public var displayName: String {
        switch self {
        case .under5: "< 5"
        case .from9: "9+"
        default: "\(rawValue)–\(rawValue + 1)"
        }
    }

    var range: (Double, Double) {
        switch self {
        case .under5: (0, 5)
        case .from9: (9, 10.01)
        default: (Double(rawValue), Double(rawValue + 1))
        }
    }
}

public enum WatchedFilter: Sendable, Hashable {
    case all, watched, unwatched
}

public struct MovieFilter: Sendable, Hashable {
    public var genre: String?
    public var decade: Decade?
    public var rating: RatingBand?
    public var resolution: ResolutionClass?
    public var watched: WatchedFilter
    /// Include movies whose files are all missing.
    public var includeUnavailable: Bool
    public var scope: SourceScope

    public init(genre: String? = nil, decade: Decade? = nil, rating: RatingBand? = nil,
                resolution: ResolutionClass? = nil, watched: WatchedFilter = .all, includeUnavailable: Bool = false,
                scope: SourceScope = .all) {
        self.genre = genre; self.decade = decade; self.rating = rating; self.resolution = resolution
        self.watched = watched; self.includeUnavailable = includeUnavailable; self.scope = scope
    }
}

public enum MovieSort: Sendable, Hashable {
    case title, dateAdded, releaseDate
}

public enum CollectionSortOrder: String, Codable, Sendable, CaseIterable, Hashable {
    case releaseDate
    case manual
    case title
}

public typealias LibraryObservation<T> = ValueObservation<ValueReducers.Fetch<T>>
