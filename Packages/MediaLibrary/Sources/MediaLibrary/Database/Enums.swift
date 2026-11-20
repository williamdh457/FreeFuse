import Foundation
import GRDB

/// Kind of a media library source.
public enum SourceKind: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case local, smb, webdav, jellyfin, emby, plex, nfs, ftp, sftp, other
}

/// High dynamic range flavour of a video stream.
public enum HDRType: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case sdr
    case hdr10
    case hdr10Plus = "hdr10plus"
    case hlg
    case dolbyVision = "dolbyvision"

    public var displayName: String {
        switch self {
        case .sdr: "SDR"
        case .hdr10: "HDR10"
        case .hdr10Plus: "HDR10+"
        case .hlg: "HLG"
        case .dolbyVision: "Dolby Vision"
        }
    }
}

/// What a file has been identified as.
public enum MediaKind: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case movie
    case episode
    case extra
}

/// Kind of bonus material.
public enum ExtraKind: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case featurette
    case trailer
    case behindTheScenes = "behindthescenes"
    case deletedScene = "deletedscene"
    case interview
    case scene
    case short
    case other
}

/// Role of a person in a credit.
public enum CreditRole: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case cast, director, writer, producer, creator
}

/// Resolution bucket used by filters.
public enum ResolutionClass: Int, Codable, Sendable, CaseIterable, Comparable {
    case sd = 0
    case hd = 1
    case fullHD = 2
    case uhd4K = 3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    public var displayName: String {
        switch self {
        case .sd: "SD"
        case .hd: "HD"
        case .fullHD: "FHD"
        case .uhd4K: "4K"
        }
    }

    /// Classifies a frame size. Width is checked as well as height so that
    /// letterboxed / cropped encodes (e.g. 1920x800) still count as FHD.
    public init(width: Int?, height: Int?) {
        let w = width ?? 0, h = height ?? 0
        if w >= 3200 || h >= 2000 { self = .uhd4K }
        else if w >= 1800 || h >= 1000 { self = .fullHD }
        else if w >= 1200 || h >= 700 { self = .hd }
        else { self = .sd }
    }

    /// SQL expression classifying `w`/`h` column expressions into the raw value.
    static func sqlCase(width w: String, height h: String) -> String {
        """
        (CASE WHEN IFNULL(\(w),0) >= 3200 OR IFNULL(\(h),0) >= 2000 THEN 3 \
        WHEN IFNULL(\(w),0) >= 1800 OR IFNULL(\(h),0) >= 1000 THEN 2 \
        WHEN IFNULL(\(w),0) >= 1200 OR IFNULL(\(h),0) >= 700 THEN 1 ELSE 0 END)
        """
    }
}

/// A reference to a playable / browsable library item.
public enum MediaItemRef: Hashable, Sendable, Codable {
    case movie(Int64)
    case series(Int64)
    case episode(Int64)

    public var id: Int64 {
        switch self {
        case .movie(let id), .series(let id), .episode(let id): id
        }
    }

    var movieID: Int64? { if case .movie(let id) = self { id } else { nil } }
    var seriesID: Int64? { if case .series(let id) = self { id } else { nil } }
    var episodeID: Int64? { if case .episode(let id) = self { id } else { nil } }

    /// Builds a reference from the nullable foreign key columns used by
    /// polymorphic tables (favorite, collection_item, playlist_item, …).
    init?(movieID: Int64?, seriesID: Int64?, episodeID: Int64?) {
        if let movieID { self = .movie(movieID) }
        else if let seriesID { self = .series(seriesID) }
        else if let episodeID { self = .episode(episodeID) }
        else { return nil }
    }
}
