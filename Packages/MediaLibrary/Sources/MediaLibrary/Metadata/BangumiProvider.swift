import Foundation

/// Public Bangumi v0 animation metadata. No account is required for public subjects.
public struct BangumiProvider: MetadataProvider {
    public static var defaultBaseURL: URL { URL(string: "https://api.bgm.tv")! }
    public let id = "bangumi"
    private let baseURL: URL
    private let http: any HTTPClient

    public init(baseURL: URL = Self.defaultBaseURL, http: any HTTPClient = URLSessionHTTPClient()) {
        self.baseURL = baseURL
        self.http = http
    }

    public func search(_ text: String, kind: MetadataKind, year: Int?) async throws -> [MetadataCandidate] {
        guard kind == .series else { return [] }
        return try await subjects(matching: text).compactMap { subject in
            guard let title = subject.displayTitle else { return nil }
            return MetadataCandidate(provider: id, kind: kind, providerID: String(subject.id), title: title,
                                     originalTitle: subject.name?.nilIfBlank, year: subject.date?.leadingYear,
                                     overview: subject.summary?.nilIfBlank, posterURL: subject.poster)
        }.sorted { a, b in
            guard let year else { return false }
            return a.year == year && b.year != year
        }
    }

    public func seriesMetadata(for query: MetadataQuery) async throws -> SeriesMetadata? {
        let subject: Subject
        if let id = query.bangumiID, id > 0 {
            guard let exact: Subject = try await response(request("v0", "subjects", String(id))),
                  exact.id == id, exact.isAnimation else { return nil }
            subject = exact
        } else {
            guard let title = query.title.nilIfBlank else { return nil }
            let key = TitleNormalizer.matchKey(title: title, year: nil)
            let candidates = try await subjects(matching: title).filter { subject in
                subject.names.contains { TitleNormalizer.matchKey(title: $0, year: nil) == key }
                    && (query.year == nil || subject.date?.leadingYear == query.year)
            }
            guard candidates.count == 1, let match = candidates.first else { return nil }
            subject = match
        }
        guard let title = subject.displayTitle else { return nil }

        let season = query.bangumiID != nil && query.seasonNumbers.count == 1 ? query.seasonNumbers[0] : 1
        let episodes = season > 0 && (query.seasonNumbers.isEmpty || query.seasonNumbers.contains(season))
            ? try await episodes(for: subject.id, season: season) : []
        var result = SeriesMetadata(
            title: title, originalTitle: subject.name?.nilIfBlank,
            year: subject.date?.leadingYear, firstAirDate: subject.date?.nilIfBlank,
            overview: subject.summary?.nilIfBlank,
            rating: subject.rating.flatMap { (0...10).contains($0.score) && $0.score > 0 ? $0.score : nil },
            posterURL: subject.poster,
            seasons: episodes.isEmpty ? [] : [SeasonMetadata(seasonNumber: season, episodes: episodes)],
            sources: [id])
        result.nfoDetails = NFODetails(ids: [id: String(subject.id)])
        return result
    }

    private func subjects(matching text: String) async throws -> [Subject] {
        guard let keyword = text.nilIfBlank else { return [] }
        var req = request("v0", "search", "subjects", query: [.init(name: "limit", value: "20")])
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(SearchRequest(keyword: keyword))
        let page: Page<Subject>? = try await response(req)
        return page?.data.filter { $0.id > 0 && $0.isAnimation } ?? []
    }

    private func episodes(for id: Int, season: Int) async throws -> [EpisodeMetadata] {
        var items: [Int: EpisodeMetadata] = [:]
        let limit = 100
        for offset in stride(from: 0, to: 2_000, by: limit) {
            let req = request("v0", "episodes", query: [
                .init(name: "subject_id", value: String(id)), .init(name: "type", value: "0"),
                .init(name: "limit", value: String(limit)), .init(name: "offset", value: String(offset))
            ])
            guard let page: Page<BangumiEpisode> = try await response(req) else { break }
            for ep in page.data where ep.type == nil || ep.type == 0 {
                guard let number = (ep.ep ?? ep.sort).flatMap({ Int(exactly: $0) }),
                      number > 0, items[number] == nil else { continue }
                items[number] = EpisodeMetadata(seasonNumber: season, episodeNumber: number,
                                                title: ep.nameCN?.nilIfBlank ?? ep.name?.nilIfBlank,
                                                overview: ep.desc?.nilIfBlank, airDate: ep.airdate?.nilIfBlank)
            }
            if page.data.count < limit || offset + page.data.count >= (page.total ?? Int.max) { break }
        }
        return items.values.sorted { $0.episodeNumber < $1.episodeNumber }
    }

    private func request(_ paths: String..., query: [URLQueryItem] = []) -> URLRequest {
        let endpoint = paths.reduce(baseURL) { $0.appendingPathComponent($1) }
        var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        if !query.isEmpty { url?.queryItems = query }
        var req = URLRequest(url: url?.url ?? endpoint, timeoutInterval: 12)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("FreeFuse/macOS", forHTTPHeaderField: "User-Agent")
        return req
    }

    private func response<T: Decodable>(_ request: URLRequest) async throws -> T? {
        do { return try await http.getJSON(T.self, request) }
        catch MetadataError.http(status: 404, url: _) { return nil }
    }

    private struct SearchRequest: Encodable {
        struct Filter: Encodable { let type = [2] }
        let keyword: String
        let filter = Filter()
    }

    private struct Page<Item: Decodable>: Decodable {
        var data: [Item]
        var total: Int?
    }

    private struct Subject: Decodable {
        struct Rating: Decodable { var score: Double }
        struct Info: Decodable {
            var key: String
            var value: String?
            struct Value: Decodable { var v: String? }
            var values: [Value]?

            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: CodingKeys.self)
                key = try box.decode(String.self, forKey: .key)
                value = try? box.decode(String.self, forKey: .value)
                values = try? box.decode([Value].self, forKey: .value)
            }

            enum CodingKeys: String, CodingKey { case key, value }
        }

        var id: Int
        var type: Int
        var name: String?
        var nameCN: String?
        var summary: String?
        var date: String?
        var rating: Rating?
        var images: [String: String]?
        var infobox: [Info]?

        enum CodingKeys: String, CodingKey {
            case id, type, name, nameCN = "name_cn", summary, date, rating, images, infobox
        }

        var isAnimation: Bool { type == 2 }
        var displayTitle: String? { nameCN?.nilIfBlank ?? name?.nilIfBlank }
        var names: [String] {
            var names = [name, nameCN].compactMap { $0?.nilIfBlank }
            for info in infobox ?? [] where info.key == "别名" || info.key == "別名" {
                if let value = info.value?.nilIfBlank { names.append(value) }
                names += (info.values ?? []).compactMap { $0.v?.nilIfBlank }
            }
            return names
        }
        var poster: URL? {
            guard let raw = images?["large"] ?? images?["common"], let url = URL(string: raw),
                  url.scheme == "https", url.host != nil else { return nil }
            return url
        }
    }

    private struct BangumiEpisode: Decodable {
        var type: Int?
        var sort: Double?
        var ep: Double?
        var name: String?
        var nameCN: String?
        var desc: String?
        var airdate: String?

        enum CodingKeys: String, CodingKey { case type, sort, ep, name, nameCN = "name_cn", desc, airdate }
    }
}
