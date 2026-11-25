import Foundation
import MediaSources

/// Inbound URLs are parsed before opening the library or creating a playback session.
public enum FreeFuseLink: Equatable, Sendable {
    case play(URL, subtitle: URL?, start: Double)
    case movie(tmdbID: Int, play: Bool)
    case series(tmdbID: Int, season: Int?, episode: Int?, play: Bool)
    case search(String)

    public init?(_ url: URL) {
        guard url.scheme?.lowercased() == "freefuse", url.user == nil, url.password == nil,
              url.port == nil, url.fragment == nil, url.absoluteString.utf8.count <= 16_384,
              let host = url.host?.lowercased(),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        var parameters: [String: String] = [:]
        for item in components.queryItems ?? [] {
            let name = item.name.lowercased()
            guard parameters.updateValue(item.value ?? "", forKey: name) == nil else { return nil }
        }
        let path = components.path
        let action: String
        if host == "x-callback-url" {
            guard path == "/play" else { return nil }
            action = "play"
        } else { action = host }
        let shouldPlay = parameters["play"].map { $0.isEmpty || $0 == "1" || $0.lowercased() == "true" } ?? false
        switch action {
        case "play":
            guard host == "x-callback-url" || path.isEmpty || path == "/",
                  let media = parameters["url"].flatMap(Self.mediaURL) else { return nil }
            let start: Double
            if let raw = parameters["position"] ?? parameters["time"] {
                guard let value = Double(raw), value.isFinite, value >= 0 else { return nil }
                start = value
            } else { start = 0 }
            var subtitle: URL?
            if let raw = parameters["sub"], !raw.isEmpty {
                guard let candidate = Self.mediaURL(raw),
                      (!candidate.isFileURL || media.isFileURL),
                      MediaFileTypes.subtitle.contains(candidate.pathExtension.lowercased()) else { return nil }
                subtitle = candidate
            }
            self = .play(media, subtitle: subtitle, start: start)
        case "movie":
            let raw = path.isEmpty || path == "/" ? parameters["id"] : String(path.dropFirst())
            guard let id = raw.flatMap(Int.init), id > 0 else { return nil }
            self = .movie(tmdbID: id, play: shouldPlay)
        case "series":
            let raw = path.isEmpty || path == "/" ? parameters["id"] : String(path.dropFirst())
            guard let raw else { return nil }
            let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
            let numbers = parts.compactMap { Int($0) }
            guard (1...3).contains(parts.count), numbers.count == parts.count, numbers[0] > 0 else { return nil }
            let season = numbers.count > 1 ? numbers[1] : nil
            let episode = numbers.count > 2 ? numbers[2] : nil
            self = .series(tmdbID: numbers[0], season: season, episode: episode, play: shouldPlay)
        case "search":
            guard path.isEmpty || path == "/", let query = parameters["q"].flatMap(Self.searchQuery) else { return nil }
            self = .search(query)
        default:
            return nil
        }
    }

    public static func searchQuery(_ raw: String) -> String? {
        let text = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        return text.isEmpty ? nil : text
    }

    private static func mediaURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw), url.user == nil, url.password == nil else { return nil }
        if url.isFileURL {
            guard url.path.hasPrefix("/"), url.path != "/", (url.host ?? "").isEmpty || url.host == "localhost" else { return nil }
        } else {
            guard let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
                  let host = url.host, !host.isEmpty else { return nil }
        }
        return url
    }
}
