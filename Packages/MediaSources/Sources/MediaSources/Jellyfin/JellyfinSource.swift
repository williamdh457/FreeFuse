import Foundation

/// Jellyfin and Emby (same API lineage). Direct Mode: browse by server metadata, stream the original file
/// (`/Videos/{id}/stream?static=true`), report progress back.
public actor JellyfinSource: ServerLibrary, InvalidatableHTTPSource {
    nonisolated func invalidateHTTPConnections() { http.retire() }
    nonisolated func ensureActiveHTTPConnection() throws { try http.checkActive() }
    public nonisolated let id: UUID
    public nonisolated let kind: SourceKind
    public nonisolated let displayName: String
    /// e.g. `http://192.168.1.10:8096` (or with a base path, `https://host/jellyfin`).
    public nonisolated let serverURL: URL
    public nonisolated let username: String
    /// Sent as DeviceId; must be stable per installation+source or the server piles up sessions.
    public nonisolated let deviceID: String
    public nonisolated let clientName: String
    public nonisolated let clientVersion: String
    public nonisolated let deviceName: String

    private let password: String?
    private let keychain: KeychainStore?
    private let configRevision: Int
    public nonisolated let proxyRoute: SourceProxyRoute?
    private let http: HTTPClient
    public private(set) var accessToken: String?
    public private(set) var userID: String?
    private var negotiatedSessions: Set<String> = []
    private var stoppedSessions: Set<String> = []

    public init(id: UUID = UUID(), displayName: String? = nil, serverURL: URL, username: String,
                password: String? = nil, flavor: SourceKind = .jellyfin, accessToken: String? = nil,
                userID: String? = nil, keychain: KeychainStore? = nil, deviceID: String? = nil,
                clientName: String = "FreeFuse", clientVersion: String = "0.1",
                deviceName: String = Host.current().localizedName ?? "Mac", session: URLSession? = nil,
                proxyRoute: SourceProxyRoute? = nil, configRevision: Int = 0) {
        precondition(flavor == .jellyfin || flavor == .emby)
        self.id = id
        self.kind = flavor
        self.displayName = displayName ?? serverURL.host() ?? "Jellyfin"
        self.serverURL = serverURL
        self.username = username
        self.password = password
        self.keychain = keychain
        self.deviceID = deviceID ?? id.uuidString
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.deviceName = deviceName
        self.proxyRoute = proxyRoute
        self.configRevision = configRevision
        self.http = HTTPClient(session: proxyRoute.map { URLSession(configuration: $0.sessionConfiguration()) } ?? session)
        var token = accessToken
        var uid = userID
        if token == nil, let keychain, let saved = try? keychain.session(for: id) {
            token = saved.token
            uid = uid ?? saved.userID
        }
        self.accessToken = token
        self.userID = uid
    }

    // MARK: Auth

    /// `MediaBrowser Client="…", Device="…", DeviceId="…", Version="…"[, Token="…"]`
    public nonisolated func authorizationValue(token: String?) -> String {
        // Header values must be ASCII; Jellyfin/Emby URL-decode each field (jellyfin-web uses encodeURIComponent).
        func q(_ s: String) -> String {
            var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
            allowed.insert(charactersIn: "-_.!~*'() ")
            return (s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s).replacingOccurrences(of: " ", with: "%20")
        }
        var v = "MediaBrowser Client=\"\(q(clientName))\", Device=\"\(q(deviceName))\", DeviceId=\"\(q(deviceID))\", Version=\"\(q(clientVersion))\""
        if let token { v += ", Token=\"\(token)\"" }
        return v
    }

    /// Headers the player should send when opening a stream / image.
    ///
    /// Jellyfin ≥ 10.11 (incl. 12.x) disables the legacy `X-Emby-Token` / `X-Emby-Authorization` /
    /// `api_key` methods by default and only accepts `Authorization: MediaBrowser …, Token="…"`
    /// (or `?ApiKey=`). Emby still wants the `X-Emby-*` headers. We send both families.
    public func authHeaders() -> [String: String] {
        Self.headers(kind: kind, value: authorizationValue(token: accessToken), token: accessToken)
    }

    static func headers(kind: SourceKind, value: String, token: String?) -> [String: String] {
        var h = ["X-Emby-Authorization": value]
        if kind == .jellyfin { h["Authorization"] = value }
        if let token { h["X-Emby-Token"] = token }
        return h
    }

    /// Query items that authenticate a bare URL (for players that can't send headers).
    static func tokenQuery(kind: SourceKind, token: String?) -> [String: String?] {
        guard let token else { return [:] }
        return kind == .jellyfin ? ["ApiKey": token, "api_key": token] : ["api_key": token]
    }

    public func authenticate() async throws {
        if accessToken != nil, userID != nil { return }
        try await login()
    }

    /// Force a fresh `/Users/AuthenticateByName`.
    public func login() async throws {
        guard let password else {
            throw MediaSourceError.invalidConfiguration("no password and no saved token")
        }
        var req = makeRequest("/Users/AuthenticateByName", method: "POST", token: nil)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["Username": username, "Pw": password])
        let (data, resp) = try await http.raw(req)
        if resp.statusCode == 401 || resp.statusCode == 403 || resp.statusCode == 400 {
            throw MediaSourceError.authenticationFailed
        }
        try HTTPClient.check(resp, data: data, url: req.url)
        let result: JellyfinDTO.AuthenticationResult
        do { result = try JSONDecoder().decode(JellyfinDTO.AuthenticationResult.self, from: data) } catch {
            throw MediaSourceError.decoding("AuthenticationResult: \(error)")
        }
        guard let token = result.AccessToken, let uid = result.User?.Id else { throw MediaSourceError.authenticationFailed }
        if let keychain {
            let saved = KeychainStore.ServerSession(token: token, userID: uid, origin: NASServerValidation.canonicalOrigin(serverURL),
                                                    username: username, configRevision: configRevision)
            guard try keychain.setSessionIfCurrent(saved, expectedRevision: configRevision, for: id) else {
                throw MediaSourceError.authenticationFailed
            }
        }
        accessToken = token
        userID = uid
    }

    /// Tell the server to drop the token, and forget it locally.
    public func logout() async {
        if accessToken != nil {
            let req = makeRequest("/Sessions/Logout", method: "POST", token: accessToken)
            _ = try? await http.raw(req)
        }
        accessToken = nil
        userID = nil
        try? keychain?.delete(.session, for: id)
    }

    public func publicInfo() async throws -> JellyfinDTO.PublicSystemInfo {
        try await http.json(JellyfinDTO.PublicSystemInfo.self, makeRequest("/System/Info/Public", token: nil))
    }

    // MARK: MediaSource

    public func testConnection() async throws {
        _ = try await publicInfo()
        try await authenticate()
        _ = try await libraries()
    }

    /// Folder-style browsing: "/" → libraries, "/<lib>" → children, "/<lib>/<series>" → seasons, …
    public func list(path: String) async throws -> [SourceEntry] {
        let comps = SourcePath.components(path)
        if comps.isEmpty {
            return try await libraries().map {
                SourceEntry(name: $0.name, isDirectory: true, path: "/" + $0.id)
            }
        }
        let parent = comps.last!
        let res: JellyfinDTO.ItemsResult = try await get(itemsPath(), query: [
            "ParentId": parent, "Fields": Self.fields, "SortBy": "IsFolder,SortName", "SortOrder": "Ascending",
            "userId": kind == .jellyfin ? userID : nil,
        ])
        return res.Items.map { d in
            let isFolder = d.IsFolder ?? (d.MediaSources == nil)
            return SourceEntry(name: d.Name ?? d.Id, isDirectory: isFolder,
                               size: d.MediaSources?.first?.Size,
                               modified: JellyfinMapper.date(d.PremiereDate), path: SourcePath.join(path, d.Id))
        }
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        guard let itemID = SourcePath.components(entry.path).last else { throw MediaSourceError.notFound(entry.path) }
        let it = try await item(id: itemID)
        return try await playable(for: it, version: nil)
    }

    // MARK: ServerLibrary

    static let fields = "ProviderIds,Overview,Genres,MediaSources,MediaStreams,PremiereDate,SortName,ProductionYear,Path,ChildCount"

    public func libraries() async throws -> [ServerLibraryInfo] {
        try await authenticate()
        let res: JellyfinDTO.ItemsResult = try await get(candidates: ["/Users/\(userID!)/Views", "/UserViews"],
                                                         query: ["userId": userID])
        return res.Items.map {
            ServerLibraryInfo(id: $0.Id, name: $0.Name ?? $0.Id, kind: JellyfinMapper.libraryKind($0.CollectionType),
                              imageURL: JellyfinMapper.image(base: serverURL, itemID: $0.Id, type: "Primary",
                                                             tag: $0.ImageTags?["Primary"], maxWidth: 600))
        }
    }

    public func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem] {
        let types: String = switch library.kind {
        case .movies: "Movie"
        case .shows: "Series"
        case .music: "MusicAlbum"
        default: "Movie,Series,Video"
        }
        let res: JellyfinDTO.ItemsResult = try await get(itemsPath(), query: [
            "ParentId": library.id, "Recursive": "true", "IncludeItemTypes": types, "Fields": Self.fields,
            "SortBy": "SortName", "SortOrder": "Ascending", "StartIndex": "\(offset)", "Limit": "\(limit)",
            "userId": kind == .jellyfin ? userID : nil,
        ])
        return res.Items.map(map)
    }

    public func seasons(ofShow showID: String) async throws -> [ServerItem] {
        try await authenticate()
        let res: JellyfinDTO.ItemsResult = try await get("/Shows/\(showID)/Seasons", query: [
            // Emby matches query keys case-insensitively and joins duplicates ("a,a"), which breaks its GUID parser.
            kind == .emby ? "UserId" : "userId": userID, "Fields": "Overview,PremiereDate,ProductionYear,ProviderIds",
        ])
        return res.Items.map(map)
    }

    public func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem] {
        try await authenticate()
        var episodes: [ServerItem] = []; var offset = 0
        while true {
            let res: JellyfinDTO.ItemsResult = try await get("/Shows/\(showID)/Episodes", query: [
                kind == .emby ? "UserId" : "userId": userID, kind == .emby ? "SeasonId" : "seasonId": seasonID, "Fields": Self.fields, "StartIndex": "\(offset)", "Limit": "200"])
            episodes += res.Items.map(map)
            if res.Items.count < 200 { break }; offset += res.Items.count
        }
        return episodes
    }

    public func item(id itemID: String) async throws -> ServerItem {
        try await authenticate()
        let d: JellyfinDTO.BaseItem = try await get(candidates: ["/Users/\(userID!)/Items/\(itemID)", "/Items/\(itemID)"],
                                                     query: ["userId": userID, "Fields": Self.fields])
        return map(d)
    }

    public func continueWatching(limit: Int) async throws -> [ServerItem] {
        try await authenticate()
        let res: JellyfinDTO.ItemsResult = try await get(
            candidates: ["/Users/\(userID!)/Items/Resume", "/UserItems/Resume"],
            query: ["userId": userID, "Limit": "\(limit)", "Fields": Self.fields, "MediaTypes": "Video",
                    "Recursive": "true"])
        return res.Items.map(map)
    }

    /// "Next Up" episodes (Jellyfin/Emby) – complements `continueWatching`.
    public func nextUp(limit: Int = 20) async throws -> [ServerItem] {
        try await authenticate()
        let res: JellyfinDTO.ItemsResult = try await get("/Shows/NextUp", query: [
            kind == .emby ? "UserId" : "userId": userID, "Limit": "\(limit)", "Fields": Self.fields,
        ])
        return res.Items.map(map)
    }

    public func search(_ query: String, limit: Int) async throws -> [ServerItem] {
        let res: JellyfinDTO.ItemsResult = try await get(itemsPath(), query: [
            "searchTerm": query, "Recursive": "true", "IncludeItemTypes": "Movie,Series,Episode",
            "Limit": "\(limit)", "Fields": Self.fields, "userId": kind == .jellyfin ? userID : nil,
        ])
        return res.Items.map(map)
    }

    public func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem {
        try await authenticate()
        var full = item
        if full.versions.isEmpty { full = try await self.item(id: item.id) }
        let v = version ?? full.versions.first
        var c = URLComponents(url: serverURL.appendingSourcePath("/Videos/\(item.id)/stream"), resolvingAgainstBaseURL: false)!
        c.addQuery(["static": "true", "MediaSourceId": v?.id, "DeviceId": deviceID]
            .merging(Self.tokenQuery(kind: kind, token: accessToken)) { a, _ in a })
        let subs = (v?.subtitleStreams ?? []).filter(\.isExternal).compactMap(\.url)
        return PlayableItem(url: c.url!, headers: authHeaders(), externalSubtitles: subs, title: full.title,
                            itemID: item.id, mediaSourceID: v?.id,
                            resumePosition: full.playbackPosition > 0 ? full.playbackPosition : nil,
                            allowsCrossOriginRedirects: true, proxyRoute: proxyRoute)
    }

    /// Negotiate using PlaybackInfo rather than guessing a transcode URL. Each replacement gets a new
    /// PlaySessionId so stopping the old stream cannot terminate the new seek/quality session.
    public func negotiatePlayback(for item: ServerItem, version: ServerMediaVersion?,
                                  options: ServerPlaybackOptions) async throws -> ServerPlaybackSession {
        try options.validate(); try await authenticate()
        let full = item.versions.isEmpty ? try await self.item(id: item.id) : item
        guard let selected = version ?? full.versions.first,
              full.versions.contains(where: { $0.id == selected.id }) else {
            throw MediaSourceError.notFound("requested media version is unavailable")
        }
        if options.mode == .original {
            var playable = try await self.playable(for: full, version: selected)
            playable.url = try ServerStreamURL.resolve(playable.url.absoluteString, base: serverURL)
            return ServerPlaybackSession(sourceID: id, playable: playable, requestedStartTime: options.startTime)
        }
        let caps = options.capabilities
        let allowOriginal = options.mode != .transcode && options.permitsOriginal(selected)
        var profile: [String: Any] = [
            "Name": "FreeFuse", "MaxStreamingBitrate": options.maxBitrate ?? 2_000_000_000,
            "DirectPlayProfiles": [["Container": caps.containers.joined(separator: ","), "Type": "Video",
                "VideoCodec": caps.videoCodecs.joined(separator: ","), "AudioCodec": caps.audioCodecs.joined(separator: ",")]],
            "TranscodingProfiles": [["Container": "ts", "Type": "Video", "VideoCodec": "h264", "AudioCodec": "aac",
                "Protocol": "hls", "Context": "Streaming", "MaxAudioChannels": "\(caps.maxAudioChannels)",
                "MinSegments": 2, "BreakOnNonKeyFrames": true]],
            "SubtitleProfiles": [["Format": "srt", "Method": "External"], ["Format": "ass", "Method": "External"],
                ["Format": "pgssub", "Method": "Encode"], ["Format": "dvdsub", "Method": "Encode"]]
        ]
        if let height = options.maxHeight {
            profile["CodecProfiles"] = [["Type": "Video", "Codec": "h264,hevc,av1,vp9",
                "Conditions": [["Condition": "LessThanEqual", "Property": "Height", "Value": "\(height)", "IsRequired": true]]]]
        }
        var body: [String: Any] = ["UserId": userID!, "MediaSourceId": selected.id,
            "StartTimeTicks": Int64(options.startTime * JellyfinMapper.ticksPerSecond),
            "MaxStreamingBitrate": options.maxBitrate ?? 2_000_000_000, "MaxAudioChannels": caps.maxAudioChannels,
            "EnableDirectPlay": allowOriginal, "EnableDirectStream": allowOriginal, "EnableTranscoding": true,
            "AllowVideoStreamCopy": options.mode != .transcode, "AllowAudioStreamCopy": true,
            "AutoOpenLiveStream": false, "DeviceProfile": profile]
        if let index = options.audioStreamIndex { body["AudioStreamIndex"] = index }
        if let index = options.subtitleStreamIndex { body["SubtitleStreamIndex"] = index }
        var request = makeRequest("/Items/\(item.id)/PlaybackInfo", method: "POST", token: accessToken)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await sendAuthed(request)
        let info: JellyfinDTO.PlaybackInfo
        do { info = try JSONDecoder().decode(JellyfinDTO.PlaybackInfo.self, from: data) }
        catch { throw MediaSourceError.decoding("invalid server playback negotiation") }
        if let error = info.ErrorCode { throw MediaSourceError.unsupported("server playback denied: \(error)") }
        guard let source = info.MediaSources?.first(where: { $0.Id == selected.id }) else {
            throw MediaSourceError.notFound("server did not return the requested media version")
        }
        let sessionID = info.PlaySessionId ?? UUID().uuidString
        if allowOriginal, source.SupportsDirectPlay == true || source.SupportsDirectStream == true {
            var playable = try await self.playable(for: full, version: selected)
            if let direct = source.DirectStreamUrl {
                playable.url = try ServerStreamURL.resolve(direct, base: serverURL, allowCrossOrigin: true)
                if !ServerStreamURL.sameOrigin(playable.url, serverURL) {
                    playable.headers = HTTPHeaderSanitizer.strippingAuthHeaders(from: playable.headers)
                }
            } else {
                playable.url = try ServerStreamURL.resolve(playable.url.absoluteString, base: serverURL)
            }
            playable.allowsCrossOriginRedirects = true
            return ServerPlaybackSession(sourceID: id, playable: playable, playSessionID: sessionID,
                playMethod: source.SupportsDirectPlay == true ? .directPlay : .directStream, requestedStartTime: options.startTime)
        }
        guard source.SupportsTranscoding == true, let rawURL = source.TranscodingUrl,
              let returnedSession = info.PlaySessionId, !returnedSession.isEmpty else {
            throw MediaSourceError.unsupported("server provided no compatible transcode")
        }
        let url: URL
        do { url = try ServerStreamURL.resolve(rawURL, base: serverURL) }
        catch {
            try? await stopEncoding(sessionID: returnedSession)
            throw error
        }
        guard source.TranscodingSubProtocol?.lowercased() == "hls" || url.pathExtension.lowercased() == "m3u8" else {
            try? await stopEncoding(sessionID: returnedSession)
            throw MediaSourceError.unsupported("server returned a non-HLS transcode")
        }
        negotiatedSessions.insert(returnedSession)
        let playable = PlayableItem(url: url, headers: authHeaders(), title: full.title, itemID: item.id,
            mediaSourceID: selected.id, resumePosition: full.playbackPosition > 0 ? full.playbackPosition : nil,
            proxyRoute: proxyRoute)
        return ServerPlaybackSession(sourceID: id, playable: playable, playSessionID: returnedSession, playMethod: .transcode,
            requestedStartTime: options.startTime, streamKind: .hls)
    }

    public func stopPlayback(_ session: ServerPlaybackSession) async throws {
        guard session.sourceID == id else { throw MediaSourceError.invalidConfiguration("playback belongs to another source") }
        if session.streamKind == .file { return }
        try session.validateEncoderCleanup(sourceID: id)
        guard !stoppedSessions.contains(session.playSessionID) else { return }
        try await stopEncoding(sessionID: session.playSessionID)
        negotiatedSessions.remove(session.playSessionID)
        // Bound process-local deduplication; replay after restart still performs an idempotent stop.
        if stoppedSessions.count >= 1024 { stoppedSessions.removeAll(keepingCapacity: true) }
        stoppedSessions.insert(session.playSessionID)
    }
    private func stopEncoding(sessionID: String) async throws {
        let request = makeRequest("/Videos/ActiveEncodings", method: "DELETE", token: accessToken,
            query: ["DeviceId": deviceID, "PlaySessionId": sessionID])
        // A cancelled open/seek still owns server-side resources. Do not inherit that cancellation
        // for its bounded cleanup request; URLSession would otherwise skip sending the DELETE.
        let cleanup = Task.detached { [self] in
            do { try await self.sendAuthed(request) } catch MediaSourceError.notFound { /* already stopped */ }
        }
        try await cleanup.value
    }

    public func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws {
        try await authenticate()
        let path: String = switch event {
        case .start: "/Sessions/Playing"
        case .progress: "/Sessions/Playing/Progress"
        case .stop: "/Sessions/Playing/Stopped"
        }
        var body: [String: Any] = [
            "ItemId": report.itemID,
            "PositionTicks": Int64(report.position * JellyfinMapper.ticksPerSecond),
            "PlaySessionId": report.playSessionID,
            "IsPaused": report.isPaused,
            "CanSeek": true,
            "PlayMethod": report.playMethod.rawValue,
        ]
        if let m = report.mediaSourceID { body["MediaSourceId"] = m }
        if event == .progress { body["EventName"] = report.isPaused ? "pause" : "timeupdate" }
        var req = makeRequest(path, method: "POST", token: accessToken)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        try await sendAuthed(req)
    }

    public func setPlayed(_ played: Bool, itemID: String) async throws {
        try await authenticate()
        let method = played ? "POST" : "DELETE"
        do {
            try await sendAuthed(makeRequest("/Users/\(userID!)/PlayedItems/\(itemID)", method: method, token: accessToken))
        } catch MediaSourceError.notFound {
            var req = makeRequest("/UserPlayedItems/\(itemID)", method: method, token: accessToken)
            var c = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!
            c.addQuery(["userId": userID])
            req.url = c.url
            try await sendAuthed(req)
        }
    }

    // MARK: Plumbing

    public func groups(kind: ServerGroup.Kind) async throws -> [ServerGroup] {
        var result: [ServerGroup] = []; var offset = 0
        while true {
            let page: JellyfinDTO.ItemsResult = try await get(itemsPath(), query: ["IncludeItemTypes": kind == .collection ? "BoxSet" : "Playlist",
                "Recursive": "true", "Fields": Self.fields, "StartIndex": "\(offset)", "Limit": "200", "UserId": userID])
            result += page.Items.map { ServerGroup(id: $0.Id, title: $0.Name ?? "", kind: kind, posterURL: map($0).posterURL) }
            if page.Items.count < 200 { break }; offset += page.Items.count
        }
        return result
    }
    public func items(in group: ServerGroup, offset: Int, limit: Int) async throws -> [ServerItem] {
        let page: JellyfinDTO.ItemsResult = try await get(group.kind == .playlist ? "/Playlists/\(group.id)/Items" : itemsPath(),
            query: ["ParentId": group.kind == .collection ? group.id : nil, "UserId": userID,
                "Fields": Self.fields, "StartIndex": "\(offset)", "Limit": "\(limit)"])
        return page.Items.map(map)
    }
    public func extras(of itemID: String) async throws -> [ServerItem] {
        let list: [JellyfinDTO.BaseItem] = try await get("/Items/\(itemID)/SpecialFeatures", query: ["UserId": userID])
        return list.map(map)
    }

    private func map(_ d: JellyfinDTO.BaseItem) -> ServerItem {
        JellyfinMapper.item(d, base: serverURL, tokenQuery: Self.tokenQuery(kind: kind, token: accessToken))
    }

    /// Jellyfin 10.9+ serves `/Items?userId=`; Emby wants `/Users/{id}/Items`.
    private func itemsPath() async throws -> String {
        try await authenticate()
        return kind == .emby ? "/Users/\(userID!)/Items" : "/Items"
    }

    private func makeRequest(_ path: String, method: String = "GET", token: String?, query: [String: String?] = [:]) -> URLRequest {
        var c = URLComponents(url: serverURL.appendingSourcePath(path), resolvingAgainstBaseURL: false)!
        c.addQuery(query)
        var req = URLRequest(url: c.url!)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in Self.headers(kind: kind, value: authorizationValue(token: token), token: token) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        return req
    }

    private func get<T: Decodable>(_ path: String, query: [String: String?]) async throws -> T {
        try await authenticate()
        let data = try await sendAuthed(makeRequest(path, token: accessToken, query: query))
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            throw MediaSourceError.decoding("\(T.self) from \(path): \(error)")
        }
    }

    /// Try routes in order, falling through on 404 (newer Jellyfin dropped some legacy `/Users/{id}/…` routes).
    private func get<T: Decodable>(candidates: [String], query: [String: String?]) async throws -> T {
        var lastError: Error = MediaSourceError.notFound(candidates.first ?? "")
        for p in candidates {
            do { return try await get(p, query: query) } catch MediaSourceError.notFound(let e) {
                lastError = MediaSourceError.notFound(e)
            }
        }
        throw lastError
    }

    /// Send with the current token; on 401 re-login once (when we have a password) and retry.
    @discardableResult
    private func sendAuthed(_ request: URLRequest) async throws -> Data {
        let (data, resp) = try await http.raw(request)
        if resp.statusCode == 401, password != nil {
            accessToken = nil
            try await login()
            var retry = request
            for (k, v) in Self.headers(kind: kind, value: authorizationValue(token: accessToken), token: accessToken) {
                retry.setValue(v, forHTTPHeaderField: k)
            }
            return try await http.send(retry)
        }
        try HTTPClient.check(resp, data: data, url: request.url)
        return data
    }
}


// MARK: - Media segments

extension JellyfinSource {
    private struct SegmentList: Decodable { var Items: [Segment]? }
    private struct Segment: Decodable { var `Type`: String?; var StartTicks: FlexibleNumber?; var EndTicks: FlexibleNumber? }
    private struct ChapterItem: Decodable { var Chapters: [Chapter]?; var RunTimeTicks: FlexibleNumber? }
    private struct Chapter: Decodable { var StartPositionTicks: FlexibleNumber?; var MarkerType: String?; var Name: String? }

    /// Jellyfin 10.10+: /MediaSegments/{id}. Emby: chapter markers (IntroStart / IntroEnd / CreditsStart).
    public func segments(itemID: String) async throws -> [MediaSegment] {
        try await authenticate()
        if kind == .jellyfin {
            let res: SegmentList = try await get("/MediaSegments/\(itemID)", query: [:])
            return MediaSegment.sanitized((res.Items ?? []).compactMap { s in
                guard let start = s.StartTicks?.value, let end = s.EndTicks?.value else { return nil }
                let kind: MediaSegment.Kind? = switch s.Type?.lowercased() {
                case "intro": .intro; case "outro": .credits; case "recap": .recap; case "preview": .preview; case "commercial": .commercial
                default: nil }
                return kind.map { MediaSegment(kind: $0, start: start / 10_000_000, end: end / 10_000_000) }
            })
        }
        let d: ChapterItem = try await get(candidates: ["/Users/\(userID!)/Items/\(itemID)", "/Items/\(itemID)"],
                                           query: ["UserId": userID, "Fields": "Chapters"])
        return Self.embySegments(d.Chapters?.map { ($0.StartPositionTicks?.value ?? 0, $0.MarkerType ?? "") } ?? [],
                                 runtime: d.RunTimeTicks.map { $0.value / 10_000_000 })
    }

    /// Pairs IntroStart/IntroEnd; CreditsStart runs to the end.
    static func embySegments(_ markers: [(ticks: Double, type: String)], runtime: Double?) -> [MediaSegment] {
        var out: [MediaSegment] = []; var introStart: Double?
        for m in markers.sorted(by: { $0.ticks < $1.ticks }) {
            let t = m.ticks / 10_000_000
            switch m.type.lowercased() {
            case "introstart": introStart = t
            case "introend": if let s = introStart { out.append(MediaSegment(kind: .intro, start: s, end: t)); introStart = nil }
            case "creditsstart": if let runtime { out.append(MediaSegment(kind: .credits, start: t, end: runtime)) }
            default: break
            }
        }
        return MediaSegment.sanitized(out, duration: runtime)
    }
}

extension JellyfinSource {
    struct TrickplayLayout: Codable, Sendable {
        var Width: Int
        var Height: Int
        var TileWidth: Int
        var TileHeight: Int
        var ThumbnailCount: Int
        var Interval: Int

        var isValid: Bool {
            (1...2048).contains(Width) && (1...2048).contains(Height)
                && (1...64).contains(TileWidth) && (1...64).contains(TileHeight)
                && (1...1_000_000).contains(ThumbnailCount) && (1...600_000).contains(Interval)
        }
    }

    private struct TrickplayItem: Decodable { var Trickplay: [String: [String: TrickplayLayout]]? }

    func trickplayLayout(itemID: String, mediaSourceID: String?) async throws -> TrickplayLayout? {
        guard Self.validPreviewID(itemID) else { throw MediaSourceError.invalidConfiguration("Invalid media item ID") }
        try await authenticate()
        let path = "/Items/\(itemID)"
        let info: TrickplayItem = try await get(path, query: ["userId": userID, "Fields": "Trickplay"])
        guard let versions = info.Trickplay else { return nil }
        let layouts: [String: TrickplayLayout]?
        if let id = mediaSourceID, !id.isEmpty {
            layouts = versions[id] ?? versions.first { $0.key.caseInsensitiveCompare(id) == .orderedSame }?.value
        } else {
            layouts = versions[itemID] ?? (versions.count == 1 ? versions.values.first : nil)
        }
        return layouts?.values.filter(\.isValid).min { abs($0.Width - 320) < abs($1.Width - 320) }
    }

    public func trickplayTile(itemID: String, width: Int, index: Int, mediaSourceID: String? = nil) async throws -> Data {
        guard Self.validPreviewID(itemID), (1...2048).contains(width), (0...1_000_000).contains(index) else {
            throw MediaSourceError.invalidConfiguration("Invalid Trickplay tile")
        }
        try await authenticate()
        let req = makeRequest("/Videos/\(itemID)/Trickplay/\(width)/\(index).jpg", token: accessToken,
                              query: ["MediaSourceId": mediaSourceID])
        return try await http.boundedData(req, byteLimit: 16 << 20)
    }

    public func fetchEmbyBIF(itemID: String) async throws -> PlexBIFIndex {
        guard kind == .emby, Self.validPreviewID(itemID) else { throw MediaSourceError.invalidConfiguration("Invalid Emby item ID") }
        try await authenticate()
        let req = makeRequest("/Videos/\(itemID)/index.bif", token: accessToken, query: ["Width": "320"])
        return try await PlexBIFIndex(data: http.boundedData(req, byteLimit: 48 << 20))
    }

    private static func validPreviewID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
