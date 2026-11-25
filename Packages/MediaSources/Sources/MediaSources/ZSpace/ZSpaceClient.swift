import Foundation

/// 极空间极影视 (ZSpace) native server adapter implementing `ServerLibrary`.
public actor ZSpaceClient: ServerLibrary, InvalidatableHTTPSource {
    nonisolated func invalidateHTTPConnections() { http.retire() }
    public nonisolated let id: UUID
    public nonisolated let kind: SourceKind = .zspace
    public nonisolated let displayName: String
    public nonisolated let serverURL: URL
    public nonisolated let username: String
    public nonisolated let allowInsecureHTTP: Bool
    public nonisolated let configRevision: Int

    private struct ScanSession {
        var libraryID: String
        var seenIDs: Set<String>
    }

    private static let scanPageBits = 20
    private static let scanPageMask = (1 << scanPageBits) - 1
    private static let maxActiveScanSessions = 64

    private let canonicalOrigin: String
    private let password: String?
    private let keychain: KeychainStore?
    public nonisolated let proxyRoute: SourceProxyRoute?
    private let http: HTTPClient
    private var inFlightLogin: Task<Void, Error>?
    private var nextScanID: Int = 1
    private var scanSessions: [Int: ScanSession] = [:]
    private var scanSessionOrder: [Int] = []
    public private(set) var accessToken: String?
    public private(set) var userID: String?

    public init(id: UUID = UUID(), displayName: String? = nil, serverURL: URL, username: String,
                password: String? = nil, accessToken: String? = nil, userID: String? = nil,
                allowInsecureHTTP: Bool = false, configRevision: Int = 0,
                keychain: KeychainStore? = nil, session: URLSession? = nil,
                proxyRoute: SourceProxyRoute? = nil) throws {
        try NASServerValidation.validateURL(serverURL, allowInsecureHTTP: allowInsecureHTTP)
        guard let origin = NASServerValidation.canonicalOrigin(serverURL) else {
            throw MediaSourceError.invalidConfiguration("服务器地址无效")
        }
        self.id = id
        self.displayName = displayName ?? serverURL.host() ?? "极空间"
        self.serverURL = serverURL
        self.username = username
        self.allowInsecureHTTP = allowInsecureHTTP
        self.configRevision = configRevision
        self.canonicalOrigin = origin
        self.password = password
        self.keychain = keychain
        self.proxyRoute = proxyRoute
        self.http = HTTPClient(session: proxyRoute.map { URLSession(configuration: $0.sessionConfiguration()) } ?? session)
        var token = accessToken
        var uid = userID
        if token == nil, let keychain, let saved = try? keychain.session(for: id) {
            let currentRev = (try? keychain.configRevision(for: id)) ?? 0
            let revValid = (saved.configRevision ?? 0) == configRevision && configRevision >= currentRev
            if saved.origin == origin, saved.username == username, revValid {
                token = saved.token
                uid = uid ?? saved.userID
            }
        }
        self.accessToken = token
        self.userID = uid
    }

    // MARK: Auth

    public func authHeaders() -> [String: String] {
        guard let token = accessToken else { return [:] }
        return ["X-ZSpace-Token": token, "Authorization": "Bearer \(token)"]
    }

    public func authenticate() async throws {
        try NASServerValidation.validateURL(serverURL, allowInsecureHTTP: allowInsecureHTTP)
        if accessToken != nil { return }
        try await coalescedLogin(staleToken: nil)
    }

    public func login() async throws {
        try NASServerValidation.validateURL(serverURL, allowInsecureHTTP: allowInsecureHTTP)
        try await coalescedLogin(staleToken: accessToken)
    }

    private func coalescedLogin(staleToken: String?) async throws {
        if let staleToken, let current = accessToken, current != staleToken { return }
        if staleToken == nil, accessToken != nil { return }
        if let inFlightLogin {
            try await inFlightLogin.value
            return
        }
        let task = Task { try await self.performLogin() }
        inFlightLogin = task
        do {
            try await task.value
            inFlightLogin = nil
        } catch {
            inFlightLogin = nil
            throw error
        }
    }

    private func performLogin() async throws {
        try NASServerValidation.validateURL(serverURL, allowInsecureHTTP: allowInsecureHTTP)
        guard let password else {
            throw MediaSourceError.invalidConfiguration("未配置极空间密码或有效会话")
        }
        let body = try JSONSerialization.data(withJSONObject: ["account": username, "password": password])
        let req = makeRequest("/zspace/api/login", method: "POST", token: nil, body: body)
        let (data, resp) = try await http.raw(req)
        if resp.statusCode == 400 || resp.statusCode == 401 || resp.statusCode == 403 {
            throw MediaSourceError.authenticationFailed
        }
        try HTTPClient.check(resp, data: data, url: req.url)
        let root = try decodeEnvelope(data, context: "login")
        let payload = (root["data"] as? [String: Any]) ?? root
        guard let token = ZSpaceMapper.string(payload["token"] ?? payload["accessToken"]), !token.isEmpty else {
            throw MediaSourceError.authenticationFailed
        }
        let uid = ZSpaceMapper.string(payload["userId"] ?? payload["uid"])
        if let keychain {
            let newSession = KeychainStore.ServerSession(
                token: token,
                userID: uid,
                origin: canonicalOrigin,
                username: username,
                configRevision: configRevision
            )
            let accepted = try keychain.setSessionIfCurrent(newSession, expectedRevision: configRevision, for: id)
            guard accepted else {
                accessToken = nil
                throw MediaSourceError.authenticationFailed
            }
        }
        accessToken = token
        userID = uid
    }

    public func testConnection() async throws {
        try await authenticate()
        _ = try await libraries()
    }

    // MARK: ServerLibrary

    public func libraries() async throws -> [ServerLibraryInfo] {
        let root = try await requestJSON("/zspace/api/movie/libraries")
        return ZSpaceMapper.dicts(root["data"]).compactMap { row -> ServerLibraryInfo? in
            guard let id = ZSpaceMapper.string(row["id"] ?? row["libraryId"]),
                  let name = ZSpaceMapper.string(row["name"] ?? row["title"]) else { return nil }
            let kind = ZSpaceMapper.libraryKind(ZSpaceMapper.string(row["type"] ?? row["category"]))
            let imageURL = ZSpaceMapper.resolveImage(ZSpaceMapper.string(row["poster"] ?? row["cover"]), base: serverURL)
            return ServerLibraryInfo(id: id, name: name, kind: kind, imageURL: imageURL)
        }
    }

    public func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem] {
        let requestedLimit = max(1, limit)
        let pageIndex = max(0, offset) & Self.scanPageMask
        return try await items(libraryID: library.id, page: pageIndex + 1, pageSize: requestedLimit)
    }

    private func allocateScanID() -> Int {
        let id = nextScanID
        nextScanID += 1
        return id
    }

    private func storeScanSession(_ session: ScanSession, for scanID: Int) {
        if scanSessions[scanID] == nil {
            scanSessionOrder.append(scanID)
        }
        scanSessions[scanID] = session
        while scanSessionOrder.count > Self.maxActiveScanSessions {
            let evicted = scanSessionOrder.removeFirst()
            scanSessions.removeValue(forKey: evicted)
        }
    }

    private func removeScanSession(_ scanID: Int) {
        guard scanSessions.removeValue(forKey: scanID) != nil else { return }
        if let idx = scanSessionOrder.firstIndex(of: scanID) {
            scanSessionOrder.remove(at: idx)
        }
    }

    public func itemsPage(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> ServerItemPage {
        let requestedLimit = max(1, limit)
        let incomingOffset = max(0, offset)
        let incomingScanID = incomingOffset >> Self.scanPageBits
        let pageIndex = incomingOffset & Self.scanPageMask
        let page = pageIndex + 1
        let body = try JSONSerialization.data(withJSONObject: [
            "libraryId": library.id,
            "page": page,
            "pageSize": requestedLimit,
        ])
        let root = try await requestJSON("/zspace/api/movie/list", method: "POST", body: body)
        let pageData = try ZSpaceMapper.extractListPage(root["data"], root: root)
        var decoded: [ServerItem] = []
        decoded.reserveCapacity(pageData.rows.count)
        for row in pageData.rows {
            decoded.append(try ZSpaceMapper.item(row, base: serverURL))
        }

        // Isolate the unique-ID accumulator per scan invocation so concurrent direct browsing
        // or parallel scans of the same library can never reset or pollute each other.
        var activeScanID: Int?
        var seen: Set<String>
        if incomingOffset == 0 {
            seen = []
        } else if incomingScanID > 0,
                  let existing = scanSessions[incomingScanID],
                  existing.libraryID == library.id {
            activeScanID = incomingScanID
            seen = existing.seenIDs
        } else {
            seen = []
        }
        for item in decoded { seen.insert(item.id) }
        let fetched = seen.count

        func nextPageOffset() -> Int {
            let scanID = activeScanID ?? allocateScanID()
            storeScanSession(ScanSession(libraryID: library.id, seenIDs: seen), for: scanID)
            return (scanID << Self.scanPageBits) | (page & Self.scanPageMask)
        }

        func finishScan() {
            if let scanID = activeScanID {
                removeScanSession(scanID)
            }
        }

        if pageData.hasMore == true {
            guard !decoded.isEmpty else {
                finishScan()
                throw MediaSourceError.decoding("ZSpace empty page with has_more=true")
            }
            return ServerItemPage(items: decoded, isComplete: false, nextOffset: nextPageOffset(), authoritativeComplete: false)
        }
        if pageData.hasMore == false {
            finishScan()
            let countReached = pageData.total.map { fetched >= $0 } ?? true
            return ServerItemPage(items: decoded, isComplete: true, nextOffset: nil, authoritativeComplete: countReached)
        }
        if let total = pageData.total {
            if fetched < total {
                guard !decoded.isEmpty else {
                    finishScan()
                    throw MediaSourceError.decoding("ZSpace empty page before total")
                }
                return ServerItemPage(items: decoded, isComplete: false, nextOffset: nextPageOffset(), authoritativeComplete: false)
            }
            finishScan()
            return ServerItemPage(items: decoded, isComplete: true, nextOffset: nil, authoritativeComplete: true)
        }
        // Neither total nor has_more was supplied (or has_more was an unknown string):
        // never infer authoritative completion from a short page.
        if decoded.isEmpty {
            finishScan()
            return ServerItemPage(items: [], isComplete: true, nextOffset: nil, authoritativeComplete: false)
        }
        return ServerItemPage(items: decoded, isComplete: false, nextOffset: nextPageOffset(), authoritativeComplete: false)
    }

    public func items(libraryID: String, page: Int = 1, pageSize: Int = 100) async throws -> [ServerItem] {
        let body = try JSONSerialization.data(withJSONObject: [
            "libraryId": libraryID,
            "page": max(1, page),
            "pageSize": max(1, pageSize),
        ])
        let root = try await requestJSON("/zspace/api/movie/list", method: "POST", body: body)
        let pageData = try ZSpaceMapper.extractListPage(root["data"], root: root)
        return try pageData.rows.map { try ZSpaceMapper.item($0, base: serverURL) }
    }

    private static func isSublistAuthoritative(items: [ServerItem], total: Int?, hasMore: Bool?) -> Bool {
        if hasMore == true { return false }
        guard let total, total >= 0 else { return false }
        let uniqueCount = Set(items.map(\.id)).count
        return uniqueCount >= total
    }

    public func seasons(ofShow showID: String) async throws -> [ServerItem] {
        try await seasonsResult(ofShow: showID).items
    }

    public func seasonsResult(ofShow showID: String) async throws -> ServerSublistResult {
        let root = try await requestJSON("/zspace/api/movie/seasons", query: ["videoId": showID])
        let page = try ZSpaceMapper.extractSublistStrict(root["data"], root: root, context: "seasons")
        let items = try page.rows.map { row in
            var item = try ZSpaceMapper.item(row, base: serverURL, defaultKind: .season)
            if item.seriesID == nil { item.seriesID = showID }
            return item
        }
        return ServerSublistResult(
            items: items,
            authoritativeComplete: Self.isSublistAuthoritative(items: items, total: page.total, hasMore: page.hasMore)
        )
    }

    public func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem] {
        try await episodesResult(ofShow: showID, season: seasonID).items
    }

    public func episodesResult(ofShow showID: String, season seasonID: String?) async throws -> ServerSublistResult {
        var q: [String: String?] = ["videoId": showID]
        if let seasonID { q["seasonId"] = seasonID }
        let root = try await requestJSON("/zspace/api/movie/episodes", query: q)
        let page = try ZSpaceMapper.extractSublistStrict(root["data"], root: root, context: "episodes")
        let items = try page.rows.map { row in
            var item = try ZSpaceMapper.item(row, base: serverURL, defaultKind: .episode)
            if item.seriesID == nil { item.seriesID = showID }
            if item.seasonID == nil { item.seasonID = seasonID }
            return item
        }
        return ServerSublistResult(
            items: items,
            authoritativeComplete: Self.isSublistAuthoritative(items: items, total: page.total, hasMore: page.hasMore)
        )
    }

    public func episodes(seriesID: String, season: Int?) async throws -> [ServerItem] {
        try await episodes(ofShow: seriesID, season: season.map(String.init))
    }

    public func item(id: String) async throws -> ServerItem {
        let root = try await requestJSON("/zspace/api/movie/detail", query: ["id": id])
        let payload = (root["data"] as? [String: Any]) ?? root
        return try ZSpaceMapper.item(payload, base: serverURL)
    }

    public func detail(itemID: String) async throws -> ServerItem {
        try await item(id: itemID)
    }

    public func continueWatching(limit: Int) async throws -> [ServerItem] {
        let root = try await requestJSON("/zspace/api/movie/history", query: ["limit": "\(limit)"])
        return ZSpaceMapper.extractList(root["data"]).compactMap { try? ZSpaceMapper.item($0, base: serverURL) }
    }

    public func search(_ query: String, limit: Int) async throws -> [ServerItem] {
        let root = try await requestJSON("/zspace/api/movie/search", query: ["keyword": query, "limit": "\(limit)"])
        return ZSpaceMapper.extractList(root["data"]).compactMap { try? ZSpaceMapper.item($0, base: serverURL) }
    }

    public func search(query: String) async throws -> [ServerItem] {
        try await search(query, limit: 50)
    }

    public func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem {
        try await authenticate()
        let chosen = version ?? item.versions.first
        let link = try await resolveStreamLink(for: item, version: chosen)
        let itemCopy = item
        let chosenCopy = chosen
        return PlayableItem(
            url: link.url,
            headers: link.headers,
            title: item.title,
            itemID: item.id,
            mediaSourceID: chosen?.id,
            resumePosition: item.playbackPosition > 0 ? item.playbackPosition : nil,
            linkRefresher: LinkRefresher(expires: link.expires) {
                try await self.refreshStreamLink(for: itemCopy, version: chosenCopy)
            }, proxyRoute: proxyRoute
        )
    }

    private func refreshStreamLink(for item: ServerItem, version: ServerMediaVersion?) async throws -> ResolvedLink {
        if password != nil {
            let stale = accessToken
            accessToken = nil
            try await coalescedLogin(staleToken: stale)
        }
        return try await resolveStreamLink(for: item, version: version)
    }

    public func negotiatePlayback(for item: ServerItem, version: ServerMediaVersion? = nil,
                                  options: ServerPlaybackOptions = .init()) async throws -> ServerPlaybackSession {
        try options.validate()
        guard options.mode == .original else { throw MediaSourceError.unsupported("server transcoding") }
        let playable = try await playable(for: item, version: version)
        let isHLS = playable.url.pathExtension.lowercased() == "m3u8"
        return ServerPlaybackSession(
            sourceID: id,
            playable: playable,
            playMethod: isHLS ? .directStream : .directPlay,
            requestedStartTime: options.startTime,
            streamKind: isHLS ? .hls : .file
        )
    }

    private func resolveStreamLink(for item: ServerItem, version: ServerMediaVersion?) async throws -> ResolvedLink {
        var obj: [String: Any] = ["id": item.id]
        if let version { obj["fileId"] = version.id }
        let body = try JSONSerialization.data(withJSONObject: obj)
        let root = try await requestJSON("/zspace/api/movie/play", method: "POST", body: body)
        let data = (root["data"] as? [String: Any]) ?? root
        guard let rawURL = ZSpaceMapper.string(data["url"] ?? data["playUrl"] ?? data["streamUrl"]),
              !rawURL.isEmpty else {
            throw MediaSourceError.decoding("ZSpace play URL missing")
        }
        let streamURL = try ServerStreamURL.resolve(rawURL, base: serverURL)
        return ResolvedLink(url: streamURL, headers: authHeaders(), expires: Date().addingTimeInterval(300))
    }

    public func playback(itemID: String, options: ServerPlaybackOptions = .init()) async throws -> ServerPlaybackSession {
        let item = try await detail(itemID: itemID)
        return try await negotiatePlayback(for: item, version: item.versions.first, options: options)
    }

    public func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws {
        var obj: [String: Any] = [
            "id": report.itemID,
            "position": report.position,
            "duration": report.duration ?? 0,
            "paused": report.isPaused,
            "event": event.rawValue,
        ]
        if let mediaSourceID = report.mediaSourceID { obj["fileId"] = mediaSourceID }
        let body = try JSONSerialization.data(withJSONObject: obj)
        _ = try await requestJSON("/zspace/api/movie/progress", method: "POST", body: body)
    }

    public func reportProgress(itemID: String, position: Double, duration: Double? = nil, paused: Bool = false) async throws {
        let report = PlaybackReport(itemID: itemID, position: position, duration: duration, isPaused: paused)
        try await self.report(.progress, report)
    }

    public func setPlayed(_ played: Bool, itemID: String) async throws {
        let body = try JSONSerialization.data(withJSONObject: ["id": itemID, "watched": played])
        _ = try await requestJSON("/zspace/api/movie/watched", method: "POST", body: body)
    }

    public func markWatched(itemID: String, watched: Bool) async throws {
        try await setPlayed(watched, itemID: itemID)
    }

    // MARK: MediaSource folder browsing

    public func list(path: String) async throws -> [SourceEntry] {
        let parts = SourcePath.components(path)
        if parts.isEmpty {
            return try await libraries().map {
                SourceEntry(name: $0.name, isDirectory: true, path: SourcePath.join("/", $0.id), identity: $0.id)
            }
        }
        if parts.count == 1 {
            let lib = ServerLibraryInfo(id: parts[0], name: parts[0], kind: .mixed)
            return try await items(in: lib, offset: 0, limit: 500).map { item in
                let isDir = !item.isPlayable
                return SourceEntry(name: item.title, isDirectory: isDir, path: SourcePath.join(path, item.id), identity: item.id)
            }
        }
        return try await episodes(ofShow: parts[1], season: nil).map { ep in
            SourceEntry(name: ep.title, isDirectory: false, path: SourcePath.join(path, ep.id), identity: ep.id)
        }
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        let id = entry.identity ?? SourcePath.components(entry.path).last ?? ""
        guard !id.isEmpty else { throw MediaSourceError.notFound(entry.path) }
        let full = try await item(id: id)
        return try await playable(for: full, version: nil)
    }

    // MARK: Plumbing

    private func makeRequest(_ path: String, method: String = "GET", token: String?,
                             query: [String: String?] = [:], body: Data? = nil) -> URLRequest {
        var c = URLComponents(url: serverURL.appendingSourcePath(path), resolvingAgainstBaseURL: false)!
        c.addQuery(query)
        var req = URLRequest(url: c.url!)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token {
            req.setValue(token, forHTTPHeaderField: "X-ZSpace-Token")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func requestJSON(_ path: String, method: String = "GET",
                             query: [String: String?] = [:], body: Data? = nil) async throws -> [String: Any] {
        try NASServerValidation.validateURL(serverURL, allowInsecureHTTP: allowInsecureHTTP)
        try await authenticate()
        let usedToken = accessToken
        let req = makeRequest(path, method: method, token: usedToken, query: query, body: body)
        let (data, resp) = try await http.raw(req)
        if resp.statusCode == 401 || resp.statusCode == 403 {
            return try await retryWithFreshLogin(path: path, method: method, query: query, body: body, staleToken: usedToken)
        }
        try HTTPClient.check(resp, data: data, url: req.url)
        do {
            return try decodeEnvelope(data, context: path)
        } catch MediaSourceError.authenticationFailed {
            return try await retryWithFreshLogin(path: path, method: method, query: query, body: body, staleToken: usedToken)
        }
    }

    private func retryWithFreshLogin(path: String, method: String, query: [String: String?], body: Data?,
                                     staleToken: String?) async throws -> [String: Any] {
        guard password != nil else { throw MediaSourceError.authenticationFailed }
        try await coalescedLogin(staleToken: staleToken)
        let retryReq = makeRequest(path, method: method, token: accessToken, query: query, body: body)
        let (retryData, retryResp) = try await http.raw(retryReq)
        if retryResp.statusCode == 401 || retryResp.statusCode == 403 {
            throw MediaSourceError.authenticationFailed
        }
        try HTTPClient.check(retryResp, data: retryData, url: retryReq.url)
        return try decodeEnvelope(retryData, context: path)
    }

    private func decodeEnvelope(_ data: Data, context: String) throws -> [String: Any] {
        if data.isEmpty { return [:] }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaSourceError.decoding("ZSpace \(context): not JSON")
        }
        if let code = ZSpaceMapper.int(obj["code"]), code != 0 {
            if code == 401 || code == 403 { throw MediaSourceError.authenticationFailed }
            let msg = NASServerValidation.sanitizeErrorMessage(ZSpaceMapper.string(obj["msg"] ?? obj["message"]))
            throw MediaSourceError.unsupported("极空间错误 \(code)\(msg.isEmpty ? "" : ": \(msg)")")
        }
        return obj
    }
}

private enum ZSpaceMapper {
    static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    static func int(_ v: Any?) -> Int? {
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let objCType = String(cString: n.objCType)
            if objCType == "f" || objCType == "d" {
                let d = n.doubleValue
                guard d.isFinite, d.rounded(.towardZero) == d, let exact = Int(exactly: d) else { return nil }
                return exact
            }
            return n.intValue
        }
        if let s = v as? String { return Int(s) }
        return nil
    }

    static func int64(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber { return n.int64Value }
        if let s = v as? String { return Int64(s) }
        return nil
    }

    static func double(_ v: Any?) -> Double? {
        if let n = v as? NSNumber { return n.doubleValue }
        if let s = v as? String { return Double(s) }
        return nil
    }

    static func bool(_ v: Any?) -> Bool? {
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
            if let exact = int(n) {
                if exact == 0 { return false }
                if exact == 1 { return true }
            }
            return nil
        }
        if let b = v as? Bool { return b }
        if let s = v as? String {
            switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "1", "true", "yes": return true
            case "0", "false", "no": return false
            default: return nil
            }
        }
        return nil
    }

    static func dicts(_ v: Any?) -> [[String: Any]] {
        v as? [[String: Any]] ?? []
    }

    static func extractList(_ v: Any?) -> [[String: Any]] {
        if let arr = v as? [[String: Any]] { return arr }
        if let dict = v as? [String: Any] {
            return dicts(dict["list"] ?? dict["items"] ?? dict["records"])
        }
        return []
    }

    static func extractSublistStrict(_ v: Any?, root: [String: Any], context: String) throws -> (rows: [[String: Any]], total: Int?, hasMore: Bool?) {
        let rootTotal = int(root["total"] ?? root["total_count"] ?? root["totalCount"] ?? root["count"])
        let rootHasMore = bool(root["has_more"] ?? root["hasMore"])
        if let arr = v as? [[String: Any]] {
            return (arr, rootTotal, rootHasMore)
        }
        if let dict = v as? [String: Any],
           let raw = dict["list"] ?? dict["items"] ?? dict["records"],
           let rows = raw as? [[String: Any]] {
            let total = int(dict["total"] ?? dict["total_count"] ?? dict["totalCount"] ?? dict["count"]) ?? rootTotal
            let hasMore = bool(dict["has_more"] ?? dict["hasMore"] ?? root["has_more"] ?? root["hasMore"])
            return (rows, total, hasMore)
        }
        throw MediaSourceError.decoding("ZSpace \(context) list invalid")
    }

    static func extractListPage(_ v: Any?, root: [String: Any]) throws -> (rows: [[String: Any]], total: Int?, hasMore: Bool?) {
        if let arr = v as? [[String: Any]] {
            return (arr, int(root["total"]), bool(root["has_more"] ?? root["hasMore"]))
        }
        if let dict = v as? [String: Any] {
            let rawList = dict["list"] ?? dict["items"] ?? dict["records"]
            guard let rows = rawList as? [[String: Any]] else {
                throw MediaSourceError.decoding("ZSpace list envelope invalid")
            }
            let total = int(dict["total"] ?? dict["total_count"] ?? dict["totalCount"] ?? root["total"])
            let hasMore = bool(dict["has_more"] ?? dict["hasMore"] ?? root["has_more"] ?? root["hasMore"])
            return (rows, total, hasMore)
        }
        throw MediaSourceError.decoding("ZSpace list envelope invalid")
    }

    static func libraryKind(_ raw: String?) -> ServerLibraryInfo.Kind {
        switch raw?.lowercased() {
        case "movie", "movies": .movies
        case "tv", "series", "show", "shows": .shows
        case "music", "audio": .music
        case "mixed": .mixed
        default: .other
        }
    }

    static func itemKind(_ raw: String?, fallback: ServerItem.Kind = .movie) -> ServerItem.Kind {
        switch raw?.lowercased() {
        case "movie": .movie
        case "tv", "series", "show": .show
        case "season": .season
        case "episode": .episode
        case "folder": .folder
        case "video": .video
        default: fallback
        }
    }

    static func resolveImage(_ raw: String?, base: URL) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        return try? ServerStreamURL.resolve(raw, base: base)
    }

    static func item(_ row: [String: Any], base: URL, defaultKind: ServerItem.Kind = .movie) throws -> ServerItem {
        guard let id = string(row["id"] ?? row["videoId"]), !id.isEmpty,
              let title = string(row["title"] ?? row["name"]), !title.isEmpty else {
            throw MediaSourceError.decoding("ZSpace item row invalid")
        }
        let kind = itemKind(string(row["type"] ?? row["videoType"]), fallback: defaultKind)
        var versions: [ServerMediaVersion] = []
        if let rawVersions = row["files"] ?? row["versions"] ?? row["mediaFiles"], !(rawVersions is NSNull) {
            guard let versionRows = rawVersions as? [[String: Any]] else {
                throw MediaSourceError.decoding("ZSpace versions invalid")
            }
            versions.reserveCapacity(versionRows.count)
            for m in versionRows {
                guard let mid = string(m["id"] ?? m["fileId"]), !mid.isEmpty else {
                    throw MediaSourceError.decoding("ZSpace version row invalid")
                }
                versions.append(ServerMediaVersion(
                    id: mid,
                    name: string(m["name"] ?? m["title"]),
                    container: string(m["container"] ?? m["ext"]),
                    size: int64(m["size"]),
                    bitrate: int(m["bitrate"]),
                    width: int(m["width"]),
                    height: int(m["height"]),
                    videoCodec: string(m["videoCodec"] ?? m["vcodec"]),
                    audioCodec: string(m["audioCodec"] ?? m["acodec"]),
                    path: string(m["path"])
                ))
            }
        }
        let versionsAuthoritative: Bool
        if kind == .movie || kind == .episode || kind == .video {
            let uniqueVersionCount = Set(versions.map(\.id)).count
            let totalVersions = int(
                row["totalVersions"] ?? row["total_versions"] ?? row["versionTotal"]
                    ?? row["fileCount"] ?? row["file_count"] ?? row["filesCount"]
                    ?? row["mediaCount"] ?? row["versionsCount"] ?? row["versions_count"]
            )
            let versionsHasMore = bool(
                row["versionsHasMore"] ?? row["versions_has_more"] ?? row["filesHasMore"]
                    ?? row["files_has_more"] ?? row["mediaHasMore"] ?? row["media_has_more"]
            )
            let versionsComplete = bool(
                row["versionsComplete"] ?? row["versions_complete"] ?? row["filesComplete"]
                    ?? row["files_complete"] ?? row["mediaComplete"] ?? row["media_complete"]
            )
            if versionsHasMore == true || versionsComplete == false {
                versionsAuthoritative = false
            } else if let totalVersions {
                versionsAuthoritative = totalVersions >= 0 && uniqueVersionCount >= totalVersions
            } else if versionsComplete == true || versionsHasMore == false {
                versionsAuthoritative = true
            } else {
                versionsAuthoritative = false
            }
        } else {
            versionsAuthoritative = true
        }
        return ServerItem(
            id: id,
            kind: kind,
            title: title,
            overview: string(row["overview"] ?? row["intro"]),
            year: int(row["year"]),
            rating: double(row["rating"] ?? row["score"]),
            posterURL: resolveImage(string(row["poster"] ?? row["cover"]), base: base),
            backdropURL: resolveImage(string(row["backdrop"] ?? row["fanart"]), base: base),
            duration: double(row["duration"]),
            seriesID: string(row["seriesId"] ?? row["tvId"]),
            seriesTitle: string(row["seriesTitle"] ?? row["tvTitle"]),
            seasonID: string(row["seasonId"]),
            seasonNumber: int(row["seasonNumber"] ?? row["season"]),
            episodeNumber: int(row["episodeNumber"] ?? row["episode"]),
            isPlayed: bool(row["watched"] ?? row["isPlayed"]) ?? false,
            playbackPosition: double(row["position"] ?? row["playbackPosition"]) ?? 0,
            versions: versions,
            tmdbID: int(row["tmdbId"]),
            imdbID: string(row["imdbId"]),
            versionsAuthoritative: versionsAuthoritative
        )
    }
}
