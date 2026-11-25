import Foundation

/// The app supplies these catalog fields to Spotlight. Profile activity and source URLs stay in the library.
public struct LibrarySpotlightRecord: Sendable, Equatable {
    public let title: String
    public let overview: String?
    public let year: Int?

    public init(title: String, overview: String? = nil, year: Int? = nil) {
        self.title = title
        self.overview = overview.map { String($0.prefix(1_024)) }
        self.year = year
    }

    public static func reference(for identifier: String) -> MediaItemRef? {
        let parts = identifier.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, let id = Int64(parts[1]), id > 0 else { return nil }
        switch parts[0] {
        case "movie": return .movie(id)
        case "series": return .series(id)
        default: return nil
        }
    }
}

public struct LibrarySpotlightDelta: Sendable, Equatable {
    public let reset: Bool
    public let upserts: [String]
    public let deletions: [String]

    public init(previous: [String: LibrarySpotlightRecord]?, next: [String: LibrarySpotlightRecord], enabled: Bool) {
        reset = previous == nil || !enabled
        if enabled {
            upserts = next.keys.filter { previous?[$0] != next[$0] }.sorted()
            deletions = previous?.keys.filter { next[$0] == nil }.sorted() ?? []
        } else {
            upserts = []
            deletions = []
        }
    }
}
