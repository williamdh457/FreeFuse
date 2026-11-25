import CryptoKit
import Foundation
import Synchronization

/// WebDAV share (PROPFIND Depth: 1), Basic or Digest auth.
public final class WebDAVSource: InvalidatableHTTPSource {
    func invalidateHTTPConnections() { http.retire() }
    public enum AuthScheme: String, Codable, Sendable {
        /// Send nothing first, then answer whatever the server challenges with (Digest preferred).
        case automatic
        /// Pre-emptive Basic on every request.
        case basic
        /// Digest; first request learns the nonce.
        case digest
        case none
    }

    public let id: UUID
    public let kind: SourceKind = .webdav
    public let displayName: String
    /// Root of the share, e.g. `http://nas.local:5005/media/`.
    public let baseURL: URL
    public let username: String?
    private let password: String?
    public let authScheme: AuthScheme

    private let http: HTTPClient
    private let proxyRoute: SourceProxyRoute?
    private struct AuthState {
        var resolved: AuthScheme?
        var digest: DigestAuthenticator?
    }
    private let state = Mutex(AuthState())

    public init(id: UUID = UUID(), displayName: String? = nil, baseURL: URL, username: String? = nil,
                password: String? = nil, authScheme: AuthScheme = .automatic, session: URLSession? = nil,
                proxyRoute: SourceProxyRoute? = nil) {
        self.id = id
        self.displayName = displayName ?? baseURL.host() ?? baseURL.absoluteString
        self.baseURL = baseURL
        self.username = username
        self.password = password
        self.authScheme = (username == nil && authScheme == .automatic) ? .none : authScheme
        self.proxyRoute = proxyRoute
        self.http = HTTPClient(session: proxyRoute.map { URLSession(configuration: $0.sessionConfiguration()) } ?? session)
        if self.authScheme != .automatic { state.withLock { $0.resolved = self.authScheme } }
    }

    // MARK: MediaSource

    public func list(path: String) async throws -> [SourceEntry] {
        let dir = SourcePath.normalize(path)
        let url = baseURL.appendingSourcePath(dir, directory: true)
        var req = URLRequest(url: url)
        req.httpMethod = "PROPFIND"
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(Self.propfindBody.utf8)
        let data = try await perform(req)
        let resources = try WebDAVXMLParser.parse(data)
        return entries(from: resources, listing: dir)
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        let url = baseURL.appendingSourcePath(entry.path)
        let siblingSubs: [SourceEntry]
        if let siblings = try? await list(path: SourcePath.parent(entry.path)) {
            siblingSubs = SourcePath.sidecarSubtitles(for: entry, in: siblings)
        } else {
            siblingSubs = []
        }
        if entry.fileExtension == "strm" || url.pathExtension.lowercased() == "strm" {
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            let data: Data
            do {
                data = try await perform(req, maxBytes: STRMParser.maxFileSize)
            } catch MediaSourceError.decoding(let msg) where msg.localizedCaseInsensitiveContains("Oversized") {
                throw STRMError.fileTooLarge
            }
            guard data.count <= STRMParser.maxFileSize else {
                throw STRMError.fileTooLarge
            }
            let target = try STRMParser.parse(data: data)
            let subs = await downloadSTRMSidecarSubtitles(siblingSubs)
            return PlayableItem(url: target.url, headers: target.headers, externalSubtitles: subs,
                                title: entry.name, allowsCrossOriginRedirects: true, proxyRoute: proxyRoute)
        }
        let subs = siblingSubs.map { baseURL.appendingSourcePath($0.path) }
        var headers: [String: String] = [:]
        var auth: PlaybackAuthentication?
        if let h = authorizationHeader(method: "GET", url: url) { headers["Authorization"] = h }
        if let username, let password {
            switch state.withLock({ $0.resolved }) {
            case .basic: auth = .basic(user: username, password: password)
            case .digest: auth = .digest(user: username, password: password)
            default: break
            }
        }
        return PlayableItem(url: url, headers: headers, externalSubtitles: subs, authentication: auth,
                            title: entry.name, allowsCrossOriginRedirects: true, proxyRoute: proxyRoute)
    }

    private static var strmSubtitleCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FreeFuse/TempCache/subtitles/webdav-strm", isDirectory: true)
    }

    private func downloadSTRMSidecarSubtitles(_ entries: [SourceEntry]) async -> [URL] {
        guard !entries.isEmpty else { return [] }
        let maxSubtitleBytes = 4 << 20
        let dir = Self.strmSubtitleCacheDirectory
        var staged: [URL] = []
        for sub in entries.prefix(16) where (sub.size ?? 0) <= maxSubtitleBytes {
            let ext = sub.fileExtension.isEmpty ? "srt" : sub.fileExtension
            let cacheInput = "\(id.uuidString)|\(sub.path)|\(sub.size ?? -1)|\(sub.modified?.timeIntervalSince1970 ?? 0)"
            let cacheKey = SHA256.hash(data: Data(cacheInput.utf8)).map { String(format: "%02x", $0) }.joined()
            let file = dir.appendingPathComponent("\(cacheKey).\(ext)")
            if FileManager.default.fileExists(atPath: file.path) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
                staged.append(file)
                continue
            }
            let subURL = baseURL.appendingSourcePath(sub.path)
            var req = URLRequest(url: subURL)
            req.httpMethod = "GET"
            guard let data = try? await perform(req, maxBytes: maxSubtitleBytes), !data.isEmpty, data.count <= maxSubtitleBytes else {
                continue
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try data.write(to: file, options: .atomic)
                staged.append(file)
            } catch {
                continue
            }
        }
        Self.pruneSTRMSubtitleCache(in: dir)
        return staged
    }

    private static func pruneSTRMSubtitleCache(in dir: URL, maxBytes: Int64 = 128 << 20, ttl: TimeInterval = 30 * 86_400) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let now = Date()
        var kept: [(url: URL, size: Int64, modified: Date)] = []
        for url in children {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let mod = vals.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(mod) > ttl {
                try? fm.removeItem(at: url)
                continue
            }
            kept.append((url, Int64(vals.fileSize ?? 0), mod))
        }
        var total = kept.reduce(Int64(0)) { $0 + $1.size }
        guard total > maxBytes else { return }
        kept.sort { $0.modified < $1.modified }
        for item in kept where total > maxBytes {
            if (try? fm.removeItem(at: item.url)) != nil {
                total -= item.size
            }
        }
    }

    public func testConnection() async throws {
        _ = try await list(path: "/")
    }

    /// Headers needed to GET `url` right now (subtitles, artwork, downloads).
    public func headers(for url: URL, method: String = "GET") -> [String: String] {
        authorizationHeader(method: method, url: url).map { ["Authorization": $0] } ?? [:]
    }

    // MARK: Internals

    static let propfindBody = """
    <?xml version="1.0" encoding="utf-8"?>
    <D:propfind xmlns:D="DAV:"><D:prop>\
    <D:resourcetype/><D:getcontentlength/><D:getlastmodified/><D:displayname/><D:getcontenttype/><D:getetag/>\
    </D:prop></D:propfind>
    """

    func entries(from resources: [DAVResource], listing dir: String) -> [SourceEntry] {
        let basePath = (WebDAVXMLParser.decodedPath(fromHref: baseURL.absoluteString))
        let baseNorm = SourcePath.normalize(basePath)
        return resources.compactMap { r -> SourceEntry? in
            var p = SourcePath.normalize(r.path)
            if baseNorm != "/" {
                guard p.hasPrefix(baseNorm) else { return nil }
                p = SourcePath.normalize(String(p.dropFirst(baseNorm.count)))
            }
            if p == dir { return nil } // the collection itself
            let name = r.name
            if name.isEmpty { return nil }
            return SourceEntry(name: name, isDirectory: r.isCollection, size: r.isCollection ? nil : r.contentLength,
                               modified: r.lastModified, path: p)
        }
        .sortedForBrowsing()
    }

    private func authorizationHeader(method: String, url: URL) -> String? {
        guard let username, let password else { return nil }
        return state.withLock { st -> String? in
            switch st.resolved {
            case .basic: return BasicAuth.header(user: username, password: password)
            case .digest:
                guard st.digest != nil else { return nil }
                return st.digest!.authorization(method: method, uri: url.requestTarget)
            default: return nil
            }
        }
    }

    /// Authenticated request for file operations (MOVE / DELETE).
    func send(_ request: URLRequest) async throws -> Data { try await perform(request) }

    /// Run a request, answering at most one 401 challenge (two when a Digest nonce went stale).
    private func perform(_ request: URLRequest, maxBytes: Int? = nil) async throws -> Data {
        var attempt = 0
        while true {
            var req = request
            if let h = authorizationHeader(method: req.httpMethod ?? "GET", url: req.url!) {
                req.setValue(h, forHTTPHeaderField: "Authorization")
            }
            let (data, resp) = if let maxBytes {
                try await http.raw(req, maxBytes: maxBytes)
            } else {
                try await http.raw(req)
            }
            if resp.statusCode == 401, attempt < 2, let username, let password,
               let header = resp.value(forHTTPHeaderField: "WWW-Authenticate") {
                attempt += 1
                let challenges = HTTPAuthChallenge.parse(header)
                let digest = challenges.first { $0.scheme.lowercased() == "digest" }
                let basic = challenges.first { $0.scheme.lowercased() == "basic" }
                let progressed: Bool = state.withLock { st in
                    let wanted = authScheme == .automatic ? nil : authScheme
                    if let digest, wanted == nil || wanted == .digest {
                        let stale = digest["stale"]?.lowercased() == "true"
                        let hadDigest = st.digest != nil && st.digest?.nonce != digest["nonce"]
                        if st.resolved == .digest, st.digest != nil, !stale, !hadDigest, attempt > 1 {
                            return false // same nonce rejected again → bad credentials
                        }
                        st.resolved = .digest
                        st.digest = DigestAuthenticator(user: username, password: password, challenge: digest)
                        return true
                    }
                    if basic != nil, wanted == nil || wanted == .basic, st.resolved != .basic {
                        st.resolved = .basic
                        return true
                    }
                    return false
                }
                if progressed { continue }
                throw MediaSourceError.authenticationFailed
            }
            if resp.statusCode == 207 || (200..<300).contains(resp.statusCode) { return data }
            try HTTPClient.check(resp, data: data, url: req.url)
            return data
        }
    }
}
