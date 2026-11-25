import Foundation
import MediaSources

/// What we know about the video when looking for subtitles online.
public struct SubtitleSearchQuery: Sendable, Hashable {
    public var title: String
    public var year: Int?
    public var season: Int?
    public var episode: Int?
    public var imdbID: String?
    public var tmdbID: Int?
    /// OpenSubtitles language codes, e.g. ["zh-cn", "zh-tw", "en"].
    public var languages: [String]
    /// OpenSubtitles 64-bit file hash (exact-file match), when the file is readable locally.
    public var movieHash: String?
    public init(title: String, year: Int? = nil, season: Int? = nil, episode: Int? = nil, imdbID: String? = nil,
                tmdbID: Int? = nil, languages: [String], movieHash: String? = nil) {
        self.title = title; self.year = year; self.season = season; self.episode = episode; self.imdbID = imdbID
        self.tmdbID = tmdbID; self.languages = languages; self.movieHash = movieHash
    }
}

public struct OnlineSubtitle: Sendable, Hashable, Identifiable {
    public var id: Int            // OpenSubtitles file_id
    public var language: String
    public var release: String
    public var fileName: String
    public var downloads: Int
    public var rating: Double
    public var hearingImpaired: Bool
    public var hashMatch: Bool
    public var aiTranslated: Bool
    public var uploader: String?
}

public enum OnlineSubtitleError: Error, LocalizedError {
    case missingAPIKey, http(Int, String), quotaExceeded(String), invalidResponse
    public var errorDescription: String? {
        switch self {
        case .missingAPIKey: "尚未设置 OpenSubtitles API Key（设置 › 通用 › 字幕）"
        case .http(let code, let message): "OpenSubtitles 返回 \(code)：\(message)"
        case .quotaExceeded(let message): "今日下载次数已用完：\(message)"
        case .invalidResponse: "OpenSubtitles 响应无法解析"
        }
    }
}

public enum SubtitleDownloadPayload {
    /// Online providers return a raw subtitle member. The host never extracts an archive.
    public static func isUnpackedResponse(_ data: Data) -> Bool {
        guard !data.isEmpty, !data.starts(with: [0x50, 0x4b]), !data.starts(with: [0x52, 0x61, 0x72, 0x21]),
              !data.starts(with: [0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c]), !data.starts(with: [0x1f, 0x8b]) else { return false }
        let prefix = String(decoding: data.prefix(256), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))).lowercased()
        return !prefix.hasPrefix("<html") && !prefix.hasPrefix("<!doctype") && !prefix.hasPrefix("{\"error\"")
    }
}

/// OpenSubtitles.com REST v1 client (Infuse's built-in subtitle search uses the same service).
/// Credentials come from the Keychain; nothing is written to sources.json or SQLite.
public actor OpenSubtitlesClient {
    public static let baseURL = URL(string: "https://api.opensubtitles.com/api/v1/")!
    private let apiKey: String
    private let username: String?
    private let password: String?
    private let cacheDirectory: URL
    private let session: URLSession
    private var token: String?
    private var base: URL

    public init(apiKey: String, username: String? = nil, password: String? = nil, cacheDirectory: URL,
                session: URLSession = .shared, baseURL: URL = OpenSubtitlesClient.baseURL) {
        self.apiKey = apiKey; self.username = username; self.password = password
        self.cacheDirectory = cacheDirectory; self.session = session; self.base = baseURL
    }

    /// Search, best first: exact file hash, preferred language order, not machine translated, most downloaded.
    public func search(_ q: SubtitleSearchQuery) async throws -> [OnlineSubtitle] {
        var items: [String: String] = ["languages": q.languages.map { $0.lowercased() }.joined(separator: ",")]
        if let h = q.movieHash { items["moviehash"] = h }
        if let imdb = q.imdbID?.lowercased().replacingOccurrences(of: "tt", with: ""), let n = Int(imdb) {
            items[q.season != nil ? "parent_imdb_id" : "imdb_id"] = String(n)
        } else if let tmdb = q.tmdbID {
            items[q.season != nil ? "parent_tmdb_id" : "tmdb_id"] = String(tmdb)
        } else {
            items["query"] = q.title.lowercased()
            if let y = q.year, q.season == nil { items["year"] = String(y) }
        }
        if let s = q.season { items["season_number"] = String(s); items["type"] = "episode" }
        if let e = q.episode { items["episode_number"] = String(e) }
        // The API redirects unless parameters are sorted alphabetically.
        var c = URLComponents(url: base.appendingPathComponent("subtitles"), resolvingAgainstBaseURL: false)!
        c.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        let data = try await send(URLRequest(url: c.url!))
        return Self.parseSearch(data, languages: q.languages)
    }

    /// Downloads one subtitle file into the cache and returns its local path.
    public func download(_ sub: OnlineSubtitle) async throws -> URL {
        let dir = cacheDirectory.appendingPathComponent("subtitles", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = (sub.fileName as NSString).pathExtension.lowercased()
        let local = dir.appendingPathComponent("\(sub.id).\(["srt", "ass", "ssa", "vtt", "sub"].contains(ext) ? ext : "srt")")
        if FileManager.default.fileExists(atPath: local.path) { return local }
        if token == nil, username != nil { try? await login() }
        var req = URLRequest(url: base.appendingPathComponent("download"))
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: ["file_id": sub.id, "sub_format": ext == "ass" || ext == "ssa" ? ext : "srt"])
        let data = try await send(req)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let link = (obj["link"] as? String).flatMap(URL.init(string:)), SubtitleRedirectPolicy.isSecureDownload(link) else {
            if let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String { throw OnlineSubtitleError.quotaExceeded(msg) }
            throw OnlineSubtitleError.invalidResponse
        }
        let limit = 16 << 20
        let (bytes, response) = try await session.bytes(from: link, delegate: SubtitleRedirectPolicy.download)
        defer { bytes.task.cancel() }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              response.expectedContentLength <= limit else { throw OnlineSubtitleError.invalidResponse }
        var file = Data()
        for try await byte in bytes {
            guard file.count < limit else { throw OnlineSubtitleError.invalidResponse }
            file.append(byte)
        }
        guard SubtitleDownloadPayload.isUnpackedResponse(file) else { throw OnlineSubtitleError.invalidResponse }
        try Self.normalizedText(file).write(to: local, options: .atomic)
        try? CacheGovernance.enforceL3DirectoryBounds(l3Root: cacheDirectory)
        return local
    }

    private func login() async throws {
        guard let username, let password else { return }
        var req = URLRequest(url: base.appendingPathComponent("login"))
        req.httpMethod = "POST"
        req.httpBody = try JSONSerialization.data(withJSONObject: ["username": username, "password": password])
        let data = try await send(req, authorize: false)
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        token = obj?["token"] as? String
        if let host = (obj?["base_url"] as? String)?.lowercased(),
           host.hasSuffix(".opensubtitles.com"), let url = URL(string: "https://\(host)/api/v1/"),
           url.host() == host, url.user == nil, url.port == nil { base = url }
    }

    private func send(_ request: URLRequest, authorize: Bool = true) async throws -> Data {
        var req = request
        req.setValue(apiKey, forHTTPHeaderField: "Api-Key")
        req.setValue("FreeFuse v0.1", forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if req.httpBody != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if authorize, let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 20
        let (data, response) = try await session.data(for: req, delegate: SubtitleRedirectPolicy.api)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let message = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String
            if code == 406 || code == 429 { throw OnlineSubtitleError.quotaExceeded(message ?? "\(code)") }
            throw OnlineSubtitleError.http(code, message ?? HTTPURLResponse.localizedString(forStatusCode: code))
        }
        return data
    }

    static func parseSearch(_ data: Data, languages: [String]) -> [OnlineSubtitle] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["data"] as? [[String: Any]] else { return [] }
        let result: [OnlineSubtitle] = list.compactMap { entry in
            guard let a = entry["attributes"] as? [String: Any], let files = a["files"] as? [[String: Any]],
                  let file = files.first, let fileID = file["file_id"] as? Int else { return nil }
            return OnlineSubtitle(id: fileID, language: (a["language"] as? String ?? "").lowercased(),
                                  release: a["release"] as? String ?? "", fileName: file["file_name"] as? String ?? "",
                                  downloads: a["download_count"] as? Int ?? 0, rating: (a["ratings"] as? NSNumber)?.doubleValue ?? 0,
                                  hearingImpaired: a["hearing_impaired"] as? Bool ?? false, hashMatch: a["moviehash_match"] as? Bool ?? false,
                                  aiTranslated: (a["ai_translated"] as? Bool ?? false) || (a["machine_translated"] as? Bool ?? false),
                                  uploader: (a["uploader"] as? [String: Any])?["name"] as? String)
        }
        let order = languages.map { $0.lowercased() }
        func rank(_ s: OnlineSubtitle) -> (Int, Int, Int, Int, Int) {
            (s.hashMatch ? 0 : 1, order.firstIndex(of: s.language) ?? order.count, s.aiTranslated ? 1 : 0, s.hearingImpaired ? 1 : 0, -s.downloads)
        }
        return result.sorted { rank($0) < rank($1) }
    }

    /// Converts legacy encodings (GBK/Big5/Latin-1) to UTF-8 so libass and the parser read them.
    static func normalizedText(_ data: Data) -> Data {
        if String(data: data, encoding: .utf8) != nil { return data }
        let candidates: [CFStringEncodings] = [.GB_18030_2000, .big5, .shiftJIS, .EUC_KR]
        for c in candidates {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(c.rawValue)))
            if let s = String(data: data, encoding: enc) { return Data(s.utf8) }
        }
        return Data((String(data: data, encoding: .isoLatin1) ?? "").utf8)
    }

    /// OpenSubtitles hash: file size + sum of the first and last 64 KiB as little-endian UInt64 words.
    public static func movieHash(fileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let chunk: UInt64 = 65536
        guard size >= chunk else { throw OnlineSubtitleError.invalidResponse }
        var hash = size
        func add(_ data: Data) {
            data.withUnsafeBytes { raw in
                for i in 0..<(raw.count / 8) { hash = hash &+ UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) }
            }
        }
        try handle.seek(toOffset: 0); add(try handle.read(upToCount: Int(chunk)) ?? Data())
        try handle.seek(toOffset: size - chunk); add(try handle.read(upToCount: Int(chunk)) ?? Data())
        return String(format: "%016llx", hash)
    }

    /// App language preferences ("zh", "chi", "en", "eng"…) → OpenSubtitles codes.
    public static func languageCodes(from preferred: [String]) -> [String] {
        var out: [String] = []
        for l in preferred.map({ $0.lowercased() }) {
            let mapped: [String]
            switch l {
            case "zh", "chi", "zho", "cmn", "chs", "sc", "zh-cn", "zh-hans": mapped = ["zh-cn", "zh-tw"]
            case "cht", "tc", "zh-tw", "zh-hant": mapped = ["zh-tw", "zh-cn"]
            case "en", "eng": mapped = ["en"]
            case "ja", "jpn": mapped = ["ja"]
            case "ko", "kor": mapped = ["ko"]
            case "fr", "fre", "fra": mapped = ["fr"]
            case "de", "ger", "deu": mapped = ["de"]
            case "es", "spa": mapped = ["es"]
            default: mapped = l.count == 2 ? [l] : []
            }
            for m in mapped where !out.contains(m) { out.append(m) }
        }
        return out.isEmpty ? ["en"] : out
    }
}

extension BackendSecrets {
    private static let osKey = UUID(uuidString: "6F1C0D2E-3B57-4E0B-9C11-2B5C3A1F0E01")!
    private static let osUser = UUID(uuidString: "6F1C0D2E-3B57-4E0B-9C11-2B5C3A1F0E02")!
    private static let osPassword = UUID(uuidString: "6F1C0D2E-3B57-4E0B-9C11-2B5C3A1F0E03")!

    public struct OpenSubtitlesCredential: Sendable { public var apiKey: String; public var username: String?; public var password: String? }

    public func openSubtitles() -> OpenSubtitlesCredential? {
        guard let key = try? keychainString(Self.osKey), !key.isEmpty else { return nil }
        return OpenSubtitlesCredential(apiKey: key, username: try? keychainString(Self.osUser), password: try? keychainString(Self.osPassword))
    }
    public func setOpenSubtitles(apiKey: String?, username: String?, password: String?) throws {
        try setKeychainString(apiKey, Self.osKey); try setKeychainString(username, Self.osUser); try setKeychainString(password, Self.osPassword)
    }
}

extension FreeFuseBackend {
    /// Client built from Keychain credentials, or nil when no API key is configured.
    /// Stores downloaded subtitles inside L3 `TempCache/subtitles/`.
    public nonisolated func openSubtitlesClient() -> OpenSubtitlesClient? {
        BackendSecrets().makeOpenSubtitlesClient(cacheDirectory: cacheGovernance.l3Directory)
    }
}

final class SubtitleRedirectPolicy: NSObject, URLSessionTaskDelegate {
    static let api = SubtitleRedirectPolicy(allowDownloadRedirect: false)
    static let download = SubtitleRedirectPolicy(allowDownloadRedirect: true)
    private let allowDownloadRedirect: Bool

    private init(allowDownloadRedirect: Bool) { self.allowDownloadRedirect = allowDownloadRedirect }

    static func isSecureDownload(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && ProxyConfiguration.allowsTarget(url)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard allowDownloadRedirect, let url = request.url, Self.isSecureDownload(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(URLRequest(url: url))
    }
}
