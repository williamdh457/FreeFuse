import CryptoKit
import Foundation

public enum SubtitleSearchProvider: String, CaseIterable, Sendable {
    case assrt, subdl

    public var title: String {
        switch self { case .assrt: "Assrt"; case .subdl: "SubDL" }
    }

    fileprivate var keychainID: UUID {
        switch self {
        case .assrt: UUID(uuidString: "8C812A64-A940-445A-A8F9-027D94518D08")!
        case .subdl: UUID(uuidString: "8C812A64-A940-445A-A8F9-027D94518D09")!
        }
    }
}

extension BackendSecrets {
    public func subtitleAPIKey(for provider: SubtitleSearchProvider) -> String? {
        guard let key = try? keychainString(provider.keychainID), !key.isEmpty else { return nil }
        return key
    }

    public func setSubtitleAPIKey(_ value: String?, for provider: SubtitleSearchProvider) throws {
        let key = value?.trimmingCharacters(in: .whitespacesAndNewlines)
        try setKeychainString(key?.isEmpty == true ? nil : key, provider.keychainID)
    }
}

public struct ProviderSubtitle: Identifiable, Sendable {
    public let provider: SubtitleSearchProvider
    public let id: String
    public let title: String
    public let fileName: String?
    public let language: String?
    public let hearingImpaired: Bool
    fileprivate let downloadPath: String?
    fileprivate let assrtID: Int?
}

public struct AdditionalSubtitleSearch: Sendable {
    private let key: String
    public let provider: SubtitleSearchProvider
    private let directory: URL
    private let l3TrimRoot: URL
    private let session: URLSession

    private static let extensions: Set<String> = ["srt", "ass", "ssa", "vtt", "smi"]
    private static let cache = CacheGovernance.defaultL3Directory.appendingPathComponent("subtitles", isDirectory: true)
    public init?(provider: SubtitleSearchProvider, cacheDirectory: URL? = nil) {
        let secrets = BackendSecrets()
        guard let key = secrets.subtitleAPIKey(for: provider),
              let config = try? secrets.subtitleSessionConfiguration() else { return nil }
        config.urlCache = nil
        config.timeoutIntervalForResource = 25
        self.key = key
        self.provider = provider
        session = URLSession(configuration: config)
        let base = cacheDirectory ?? Self.cache
        directory = base.appendingPathComponent(provider.rawValue, isDirectory: true)
        l3TrimRoot = cacheDirectory ?? CacheGovernance.defaultL3Directory
    }

    public func search(_ query: SubtitleSearchQuery) async throws -> [ProviderSubtitle] {
        switch provider {
        case .assrt:
            var search = query.title
            if let season = query.season {
                search += String(format: " S%02d", season)
                if let episode = query.episode { search += String(format: "E%02d", episode) }
            } else if let year = query.year {
                search += " \(year)"
            }
            let data = try await load(api: "/v1/sub/search", fields: ["q": search, "cnt": "15", "filelist": "1"])
            return try Self.parseAssrtSearch(data)
        case .subdl:
            let data = try await load(api: "/api/v1/subtitles", fields: Self.subdlQuery(query))
            return try Self.parseSubDL(data, query: query)
        }
    }

    static func subdlQuery(_ query: SubtitleSearchQuery) -> [String: String] {
        var fields = ["type": query.season == nil ? "movie" : "tv", "unpack": "1", "subs_per_page": "25",
                      "client": "custom_integration"]
        if let imdbID = query.imdbID, !imdbID.isEmpty { fields["imdb_id"] = imdbID }
        else if let tmdbID = query.tmdbID { fields["tmdb_id"] = String(tmdbID) }
        else { fields["film_name"] = query.title }
        if let year = query.year, query.season == nil { fields["year"] = String(year) }
        if let season = query.season { fields["season_number"] = String(season) }
        if let episode = query.episode { fields["episode_number"] = String(episode) }
        let codes = query.languages.map { code in
            switch code.lowercased() {
            case "zh", "zh-cn", "zh-tw": "ZH"
            default: code.uppercased()
            }
        }
        var seen = Set<String>()
        fields["languages"] = codes.filter { seen.insert($0).inserted }.joined(separator: ",")
        return fields
    }

    public func download(_ subtitle: ProviderSubtitle) async throws -> URL {
        guard subtitle.provider == provider else { throw Failure.invalid(provider) }
        let cacheKey = SHA256.hash(data: Data(subtitle.id.utf8)).map { String(format: "%02x", $0) }.joined()
        if let type = subtitle.fileName.flatMap(Self.subtitleExtension) {
            let cached = directory.appendingPathComponent(cacheKey).appendingPathExtension(type)
            if FileManager.default.fileExists(atPath: cached.path) { return cached }
        }
        let url: URL
        let type: String
        switch provider {
        case .assrt:
            guard let id = subtitle.assrtID else { throw Failure.invalid(provider) }
            let data = try await load(api: "/v1/sub/detail", fields: ["id": String(id)])
            guard let (resolved, resolvedType) = try Self.assrtDownload(data, id: id, fileName: subtitle.fileName) else {
                throw Failure.unsupportedFile(provider)
            }
            url = resolved; type = resolvedType
        case .subdl:
            guard let path = subtitle.downloadPath, let name = subtitle.fileName, let ext = Self.subtitleExtension(name),
                  let target = Self.subdlDownloadURL(path) else { throw Failure.invalid(provider) }
            url = target; type = ext
        }
        let bytes = try await request(URLRequest(url: url), limit: 8 << 20)
        guard SubtitleDownloadPayload.isUnpackedResponse(bytes) else {
            throw Failure.unsupportedFile(provider)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory.appendingPathComponent(cacheKey).appendingPathExtension(type)
        try bytes.write(to: output, options: .atomic)
        try? CacheGovernance.enforceL3DirectoryBounds(l3Root: l3TrimRoot)
        return output
    }

    private func load(api path: String, fields: [String: String]) async throws -> Data {
        var address = URLComponents()
        address.scheme = "https"
        address.host = (provider == .assrt) ? "api.assrt.net" : "api.subdl.com"
        address.path = path
        var query = fields
        if provider == .subdl { query["api_key"] = key }
        address.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = address.url else { throw Failure.invalid(provider) }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if provider == .assrt { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return try await self.request(request, limit: 4 << 20)
    }

    private func request(_ request: URLRequest, limit: Int) async throws -> Data {
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: SubtitleRedirectPolicy.api)
            defer { bytes.task.cancel() }
            guard let status = (response as? HTTPURLResponse)?.statusCode else { throw Failure.invalid(provider) }
            guard (200..<300).contains(status) else { throw Failure.status(provider, status) }
            guard response.expectedContentLength <= limit else { throw Failure.invalid(provider) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw Failure.invalid(provider) }
                data.append(byte)
            }
            return data
        } catch let error as Failure {
            throw error
        } catch {
            // System URL errors can include the SubDL request URL containing its API key.
            try Task.checkCancellation()
            throw Failure.connection(provider)
        }
    }

    private struct AssrtResponse: Decodable {
        struct Row: Decodable {
            struct Member: Decodable { var f: String; var url: String? }
            struct Language: Decodable { var desc: String? }
            var id: Int
            var revision: Int?
            var native_name: String?
            var videoname: String?
            var filename: String?
            var url: String?
            var filelist: [Member]?
            var lang: Language?
        }
        struct Result: Decodable { var subs: [Row]? }
        var status: Int
        var sub: Result?
    }

    private static func assrtRows(_ data: Data) throws -> [AssrtResponse.Row] {
        guard let response = try? JSONDecoder().decode(AssrtResponse.self, from: data) else { throw Failure.invalid(.assrt) }
        guard response.status == 0 else { throw Failure.status(.assrt, response.status) }
        return response.sub?.subs ?? []
    }

    static func parseAssrtSearch(_ data: Data) throws -> [ProviderSubtitle] {
        var seen = Set<String>()
        var output: [ProviderSubtitle] = []
        for row in try assrtRows(data) where row.id > 0 {
            let title = row.native_name ?? row.videoname ?? "Assrt #\(row.id)"
            let names = row.filelist?.map(\.f).filter { subtitleExtension($0) != nil } ?? []
            let options = names.isEmpty ? [row.filename.flatMap { subtitleExtension($0) == nil ? nil : $0 }] : names.map(Optional.some)
            for name in options.prefix(8) {
                let identity = "\(row.id):\(row.revision ?? 0):\(name ?? "")"
                guard seen.insert(identity).inserted else { continue }
                output.append(.init(provider: .assrt, id: identity, title: title, fileName: name, language: row.lang?.desc,
                                    hearingImpaired: false, downloadPath: nil, assrtID: row.id))
            }
        }
        return Array(output.prefix(50))
    }

    static func assrtDownload(_ data: Data, id: Int, fileName: String?) throws -> (URL, String)? {
        guard let row = try assrtRows(data).first(where: { $0.id == id }) else { return nil }
        var files = row.filelist?.compactMap { member -> (String, String)? in
            member.url.map { (member.f, $0) }
        } ?? []
        if let name = row.filename, let address = row.url { files.append((name, address)) }
        for (name, address) in files where fileName == nil || name == fileName {
            guard let ext = subtitleExtension(name), var url = URLComponents(string: address),
                  let domain = url.host?.lowercased(),
                  domain == "assrt.net" || (domain.hasSuffix(".assrt.net") && domain.hasPrefix("file")),
                  url.user == nil, url.password == nil, url.port == nil,
                  url.scheme == "http" || url.scheme == "https" else { continue }
            url.scheme = "https"
            if let target = url.url { return (target, ext) }
        }
        return nil
    }

    private struct SubDLResponse: Decodable {
        struct Pack: Decodable {
            struct Member: Decodable {
                var name: String
                var url: String
                var release_name: String?
                var language: String?
                var season: Int?
                var episode: Int?
                var hi: Bool?
            }
            var name: String?
            var release_name: String?
            var lang: String?
            var season: Int?
            var episode: Int?
            var hi: Bool?
            var unpack_files: [Member]?
        }
        var status: Bool
        var subtitles: [Pack]?
        var error: String?
    }

    static func parseSubDL(_ data: Data, query: SubtitleSearchQuery) throws -> [ProviderSubtitle] {
        guard let response = try? JSONDecoder().decode(SubDLResponse.self, from: data) else { throw Failure.invalid(.subdl) }
        if !response.status {
            let text = response.error?.lowercased() ?? ""
            if text.contains("not found") || text.contains("no subtitle") { return [] }
            throw Failure.invalid(.subdl)
        }
        var seen = Set<String>()
        var output: [ProviderSubtitle] = []
        for pack in response.subtitles ?? [] {
            for file in pack.unpack_files ?? [] {
                if let wanted = query.season, let season = file.season ?? pack.season, wanted != season { continue }
                if let wanted = query.episode, (file.episode ?? pack.episode) != wanted { continue }
                guard subtitleExtension(file.name) != nil, let url = subdlDownloadURL(file.url),
                      seen.insert(url.path).inserted else { continue }
                output.append(.init(provider: .subdl, id: url.path, title: file.release_name ?? pack.release_name ?? file.name,
                                    fileName: file.name, language: file.language ?? pack.lang, hearingImpaired: file.hi ?? pack.hi ?? false,
                                    downloadPath: url.path, assrtID: nil))
            }
        }
        return Array(output.prefix(50))
    }

    private static func subtitleExtension(_ name: String) -> String? {
        let ext = (name as NSString).pathExtension.lowercased()
        return extensions.contains(ext) ? ext : nil
    }

    private static func subdlDownloadURL(_ path: String) -> URL? {
        let base = URL(string: "https://dl.subdl.com")!
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL, url.scheme == "https", url.host == base.host,
              url.user == nil, url.password == nil, url.port == nil, url.query == nil, url.fragment == nil,
              url.pathComponents.count == 4, url.pathComponents[1] == "subtitle",
              url.pathComponents.suffix(2).allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy {
                  ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
              } }) else { return nil }
        return url
    }

    private enum Failure: LocalizedError {
        case connection(SubtitleSearchProvider), invalid(SubtitleSearchProvider)
        case status(SubtitleSearchProvider, Int)
        case unsupportedFile(SubtitleSearchProvider)

        var errorDescription: String? {
            switch self {
            case .connection(let provider): "无法连接 \(provider.title)"
            case .invalid(let provider): "\(provider.title) 未返回可用的字幕响应"
            case .status(let provider, let status): "\(provider.title) 请求失败（\(status)）"
            case .unsupportedFile(let provider): "\(provider.title) 没有可直接读取的文本字幕文件"
            }
        }
    }
}
