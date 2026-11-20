import Foundation

/// Wire models for the Jellyfin / Emby REST API (PascalCase JSON). Only the fields FreeFuse uses.
public enum JellyfinDTO {
    public struct AuthenticationResult: Decodable, Sendable {
        public var User: UserDto?
        public var AccessToken: String?
        public var ServerId: String?
    }

    public struct UserDto: Decodable, Sendable {
        public var Id: String
        public var Name: String?
        public var ServerId: String?
    }

    public struct PublicSystemInfo: Decodable, Sendable {
        public var ServerName: String?
        public var Version: String?
        public var Id: String?
        public var ProductName: String?
        public var StartupWizardCompleted: Bool?
    }

    public struct ItemsResult: Decodable, Sendable {
        public var Items: [BaseItem]
        public var TotalRecordCount: Int?
        public var StartIndex: Int?
    }

    public struct UserData: Decodable, Sendable {
        public var Played: Bool?
        public var PlaybackPositionTicks: Int64?
        public var PlayCount: Int?
        public var UnplayedItemCount: Int?
        public var IsFavorite: Bool?
        public var PlayedPercentage: Double?
        public var LastPlayedDate: String?
    }

    public struct MediaStream: Decodable, Sendable {
        public var `Type`: String?
        public var Codec: String?
        public var Language: String?
        public var Title: String?
        public var DisplayTitle: String?
        public var Index: Int?
        public var IsExternal: Bool?
        public var IsForced: Bool?
        public var IsDefault: Bool?
        public var Width: Int?
        public var Height: Int?
        public var DeliveryUrl: String?
        public var Path: String?
    }

    public struct MediaSourceInfo: Decodable, Sendable {
        public var Id: String
        public var Name: String?
        public var Path: String?
        public var Container: String?
        public var Size: Int64?
        public var Bitrate: Int?
        public var RunTimeTicks: Int64?
        public var MediaStreams: [MediaStream]?
        public var SupportsDirectPlay: Bool?
        public var SupportsDirectStream: Bool?
        public var SupportsTranscoding: Bool?
        public var TranscodingUrl: String?
        public var DirectStreamUrl: String?
        public var TranscodingSubProtocol: String?
    }

    public struct PlaybackInfo: Decodable, Sendable {
        public var MediaSources: [MediaSourceInfo]?
        public var PlaySessionId: String?
        public var ErrorCode: String?
    }

    public struct BaseItem: Decodable, Sendable {
        public var Id: String
        public var Name: String?
        public var SortName: String?
        public var `Type`: String?
        public var CollectionType: String?
        public var IsFolder: Bool?
        public var Overview: String?
        public var ProductionYear: Int?
        public var CommunityRating: Double?
        public var CriticRating: Double?
        public var OfficialRating: String?
        public var PremiereDate: String?
        public var RunTimeTicks: Int64?
        public var Genres: [String]?
        public var ProviderIds: [String: String]?
        public var ImageTags: [String: String]?
        public var BackdropImageTags: [String]?
        public var ParentBackdropItemId: String?
        public var ParentBackdropImageTags: [String]?
        public var SeriesId: String?
        public var SeriesName: String?
        public var SeriesPrimaryImageTag: String?
        public var SeasonId: String?
        public var SeasonName: String?
        public var IndexNumber: Int?
        public var ParentIndexNumber: Int?
        public var ChildCount: Int?
        public var UserData: UserData?
        public var MediaSources: [MediaSourceInfo]?
        public var MediaType: String?
        public var LocationType: String?
        public var Path: String?
    }

    /// UDP 7359 discovery reply.
    public struct DiscoveryReply: Decodable, Sendable {
        public var Address: String
        public var Id: String
        public var Name: String
        public var EndpointAddress: String?
    }
}

enum JellyfinMapper {
    static let ticksPerSecond = 10_000_000.0

    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        if let d = f.date(from: s) { return d }
        // Jellyfin sends 7 fractional digits ("2010-07-15T00:00:00.0000000Z"); trim to 3.
        if let dot = s.firstIndex(of: "."), let z = s.lastIndex(where: { $0 == "Z" || $0 == "+" }), dot < z {
            let frac = s[s.index(after: dot)..<z].prefix(3)
            let fixed = String(s[..<dot]) + "." + frac + String(s[z...])
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: fixed)
        }
        return nil
    }

    static func kind(_ type: String?) -> ServerItem.Kind {
        switch type {
        case "Movie": .movie
        case "Series": .show
        case "Season": .season
        case "Episode": .episode
        case "Video", "MusicVideo", "Trailer": .video
        case "Folder", "CollectionFolder", "BoxSet", "UserView": .folder
        default: .other
        }
    }

    static func libraryKind(_ collectionType: String?) -> ServerLibraryInfo.Kind {
        switch collectionType?.lowercased() {
        case "movies": .movies
        case "tvshows": .shows
        case "music": .music
        case nil, "", "mixed", "folders", "homevideos": .mixed
        default: .other
        }
    }

    static func image(base: URL, itemID: String, type: String, tag: String?, maxWidth: Int) -> URL? {
        guard let tag else { return nil }
        var c = URLComponents(url: base.appendingSourcePath("/Items/\(itemID)/Images/\(type)"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "tag", value: tag), URLQueryItem(name: "maxWidth", value: "\(maxWidth)"),
                        URLQueryItem(name: "quality", value: "90")]
        return c.url
    }

    static func item(_ d: JellyfinDTO.BaseItem, base: URL, tokenQuery: [String: String?] = [:]) -> ServerItem {
        let kind = kind(d.Type)
        var poster = image(base: base, itemID: d.Id, type: "Primary", tag: d.ImageTags?["Primary"], maxWidth: 600)
        if poster == nil, let sid = d.SeriesId {
            poster = image(base: base, itemID: sid, type: "Primary", tag: d.SeriesPrimaryImageTag, maxWidth: 600)
        }
        var backdrop = image(base: base, itemID: d.Id, type: "Backdrop", tag: d.BackdropImageTags?.first, maxWidth: 1920)
        if backdrop == nil, let pid = d.ParentBackdropItemId {
            backdrop = image(base: base, itemID: pid, type: "Backdrop", tag: d.ParentBackdropImageTags?.first, maxWidth: 1920)
        }
        let versions = (d.MediaSources ?? []).map { version($0, itemID: d.Id, base: base, tokenQuery: tokenQuery) }
        return ServerItem(
            id: d.Id, kind: kind, title: d.Name ?? "", sortTitle: d.SortName, overview: d.Overview,
            year: d.ProductionYear, rating: d.CommunityRating, officialRating: d.OfficialRating,
            posterURL: poster, backdropURL: backdrop,
            duration: d.RunTimeTicks.map { Double($0) / ticksPerSecond },
            seriesID: d.SeriesId, seriesTitle: d.SeriesName, seasonID: d.SeasonId,
            seasonNumber: kind == .season ? d.IndexNumber : d.ParentIndexNumber,
            episodeNumber: kind == .episode ? d.IndexNumber : nil,
            premiereDate: date(d.PremiereDate), genres: d.Genres ?? [],
            isPlayed: d.UserData?.Played ?? false,
            playbackPosition: Double(d.UserData?.PlaybackPositionTicks ?? 0) / ticksPerSecond,
            playCount: d.UserData?.PlayCount ?? 0, unplayedCount: d.UserData?.UnplayedItemCount,
            versions: versions, tmdbID: d.ProviderIds?["Tmdb"].flatMap(Int.init), imdbID: d.ProviderIds?["Imdb"],
            lastPlayedAt: date(d.UserData?.LastPlayedDate))
    }

    static func version(_ m: JellyfinDTO.MediaSourceInfo, itemID: String, base: URL, tokenQuery: [String: String?] = [:]) -> ServerMediaVersion {
        let streams = m.MediaStreams ?? []
        let video = streams.first { $0.Type == "Video" }
        let audio = streams.first { $0.Type == "Audio" }
        let subs: [ServerSubtitleStream] = streams.filter { $0.Type == "Subtitle" }.map { s in
            var url: URL?
            if s.IsExternal == true, let idx = s.Index {
                let ext = (s.Codec ?? "srt").lowercased() == "subrip" ? "srt" : (s.Codec ?? "srt").lowercased()
                var c = URLComponents(url: base.appendingSourcePath("/Videos/\(itemID)/\(m.Id)/Subtitles/\(idx)/Stream.\(ext)"),
                                      resolvingAgainstBaseURL: false)!
                c.addQuery(tokenQuery)
                url = c.url
            }
            return ServerSubtitleStream(index: s.Index ?? 0, language: s.Language, title: s.DisplayTitle ?? s.Title,
                                        codec: s.Codec, isExternal: s.IsExternal ?? false,
                                        isForced: s.IsForced ?? false, url: url)
        }
        return ServerMediaVersion(id: m.Id, name: m.Name, container: m.Container, size: m.Size, bitrate: m.Bitrate,
                                  width: video?.Width, height: video?.Height, videoCodec: video?.Codec,
                                  audioCodec: audio?.Codec, path: m.Path, subtitleStreams: subs)
    }
}
