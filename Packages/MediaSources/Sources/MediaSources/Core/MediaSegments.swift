import Foundation

/// Server-provided skip markers (Jellyfin MediaSegments, Emby chapter markers, Plex intro/credits markers).
public struct MediaSegment: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable { case intro, recap, credits, preview, commercial }
    public var kind: Kind
    /// Seconds on the original file timeline.
    public var start: Double
    public var end: Double
    public init(kind: Kind, start: Double, end: Double) { self.kind = kind; self.start = start; self.end = end }

    /// Drops empty/invalid ranges and sorts by start.
    public static func sanitized(_ list: [MediaSegment], duration: Double? = nil) -> [MediaSegment] {
        list.compactMap { s in
            guard s.start.isFinite, s.end.isFinite else { return nil }
            var s = s
            if let duration, duration > 0 { s.end = min(s.end, duration) }
            return s.start.isFinite && s.end.isFinite && s.start >= 0 && s.end - s.start >= 1 ? s : nil
        }.sorted { $0.start < $1.start }
    }
}

public extension ServerLibrary {
    func segments(itemID: String) async throws -> [MediaSegment] { throw MediaSourceError.unsupported("media segments") }
}

/// Accepts JSON numbers and Plex-XML string attributes alike.
struct FlexibleNumber: Decodable, Sendable {
    let value: Double
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let d = try? c.decode(Double.self) { value = d }
        else if let s = try? c.decode(String.self), let d = Double(s) { value = d }
        else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a number") }
    }
}
