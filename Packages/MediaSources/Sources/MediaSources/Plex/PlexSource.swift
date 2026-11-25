import Foundation

/// Identifies this app to Plex (`X-Plex-*` headers).
public struct PlexClientInfo: Sendable, Hashable {
    /// Must be stable per installation (Plex ties tokens/devices to it).
    public var clientIdentifier: String
    public var product: String
    public var version: String
    public var platform: String
    public var deviceName: String

    public init(clientIdentifier: String, product: String = "FreeFuse", version: String = "0.1",
                platform: String = "macOS", deviceName: String = Host.current().localizedName ?? "Mac") {
        self.clientIdentifier = clientIdentifier
        self.product = product
        self.version = version
        self.platform = platform
        self.deviceName = deviceName
    }

    public func headers(token: String?) -> [String: String] {
        var h = [
            "X-Plex-Client-Identifier": clientIdentifier,
            "X-Plex-Product": product,
            "X-Plex-Version": version,
            "X-Plex-Platform": platform,
            "X-Plex-Device": platform,
            "X-Plex-Device-Name": deviceName,
            "Accept": "application/json",
        ]
        if let token { h["X-Plex-Token"] = token }
        return h
    }
}

/// plex.tv account helpers: PIN sign-in and server discovery.
public struct PlexAccount: Sendable {
    public static let plexTV = URL(string: "https://plex.tv")!
    public var client: PlexClientInfo
    public var baseURL: URL
    private let http: HTTPClient

    public init(client: PlexClientInfo, baseURL: URL = PlexAccount.plexTV, session: URLSession? = nil) {
        self.client = client
        self.baseURL = baseURL
        self.http = HTTPClient(session: session)
    }

    /// Step 1: create a PIN. Show `code` to the user or open `authURL(for:)`.
    public func createPin(strong: Bool = true) async throws -> PlexDTO.Pin {
        var c = URLComponents(url: baseURL.appendingSourcePath("/api/v2/pins"), resolvingAgainstBaseURL: false)!
        if strong { c.queryItems = [URLQueryItem(name: "strong", value: "true")] }
        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"
        for (k, v) in client.headers(token: nil) { req.setValue(v, forHTTPHeaderField: k) }
        return try await http.json(PlexDTO.Pin.self, req)
    }

    /// Browser URL where the user approves the PIN (`app.plex.tv/auth#?…`).
    public func authURL(for pin: PlexDTO.Pin, forwardURL: URL? = nil) -> URL {
        var c = URLComponents(string: "https://app.plex.tv/auth")!
        var frag = URLComponents()
        frag.queryItems = [
            URLQueryItem(name: "clientID", value: client.clientIdentifier),
            URLQueryItem(name: "code", value: pin.code),
            URLQueryItem(name: "context[device][product]", value: client.product),
        ]
        if let forwardURL { frag.queryItems?.append(URLQueryItem(name: "forwardUrl", value: forwardURL.absoluteString)) }
        c.fragment = "?" + (frag.percentEncodedQuery ?? "")
        return c.url!
    }

    /// Step 2: poll once. Returns the token when the user has approved, nil while pending.
    public func checkPin(id: Int) async throws -> String? {
        var req = URLRequest(url: baseURL.appendingSourcePath("/api/v2/pins/\(id)"))
        for (k, v) in client.headers(token: nil) { req.setValue(v, forHTTPHeaderField: k) }
        let pin = try await http.json(PlexDTO.Pin.self, req)
        return pin.authToken.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Poll until approved or `timeout` elapses.
    public func waitForToken(pin: PlexDTO.Pin, interval: Duration = .seconds(2), timeout: Duration = .seconds(300)) async throws -> String {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            try Task.checkCancellation()
            if let token = try await checkPin(id: pin.id) { return token }
            try await Task.sleep(for: interval)
        }
        throw MediaSourceError.authenticationFailed
    }

    /// Servers on the account, with their connection URIs (local ones first).
    public func servers(token: String) async throws -> [PlexDTO.Resource] {
        var c = URLComponents(url: baseURL.appendingSourcePath("/api/v2/resources"), resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "includeHttps", value: "1"), URLQueryItem(name: "includeRelay", value: "1")]
        var req = URLRequest(url: c.url!)
        for (k, v) in client.headers(token: token) { req.setValue(v, forHTTPHeaderField: k) }
        let all = try await http.json([PlexDTO.Resource].self, req)
        return all.filter(\.isServer).map { r in
            var r = r
            r.connections = r.connections?.sorted { ($0.local == true ? 0 : 1, $0.relay == true ? 1 : 0) < ($1.local == true ? 0 : 1, $1.relay == true ? 1 : 0) }
            return r
        }
    }
}

/// A Plex Media Server, browsed in Direct Mode and streamed straight from the Part file.
public actor PlexSource: ServerLibrary, InvalidatableHTTPSource {
    nonisolated func invalidateHTTPConnections() { http.retire() }
    nonisolated func ensureActiveHTTPConnection() throws { try http.checkActive() }
    public nonisolated let id: UUID
    public nonisolated let kind: SourceKind = .plex
    public nonisolated let displayName: String
    /// e.g. `http://192.168.1.10:32400`
    public nonisolated let serverURL: URL
    public nonisolated let client: PlexClientInfo
    public private(set) var token: String?
    private let keychain: KeychainStore?
    public nonisolated let proxyRoute: SourceProxyRoute?
    private let http: HTTPClient
    private var negotiatedSessions: Set<String> = []
    private var stoppedSessions: Set<String> = []

    public init(id: UUID = UUID(), displayName: String? = nil, serverURL: URL, token: String? = nil,
                keychain: KeychainStore? = nil, client: PlexClientInfo? = nil, session: URLSession? = nil,
                proxyRoute: SourceProxyRoute? = nil) {
        self.id = id
        self.displayName = displayName ?? serverURL.host() ?? "Plex"
        self.serverURL = serverURL
        self.keychain = keychain
        self.client = client ?? PlexClientInfo(clientIdentifier: id.uuidString)
        self.proxyRoute = proxyRoute
        self.http = HTTPClient(session: proxyRoute.map { URLSession(configuration: $0.sessionConfiguration()) } ?? session)
        self.token = token ?? (try? keychain?.string(.plexToken, for: id))
    }

    /// Set (and persist) the token obtained via `PlexAccount` or typed in manually.
    public func setToken(_ token: String) {
        self.token = token
        try? keychain?.setString(token, .plexToken, for: id)
    }

    public func authenticate() async throws {
        guard token != nil else { throw MediaSourceError.invalidConfiguration("Plex token missing (manual or PIN sign-in)") }
    }

    // MARK: MediaSource

    public func testConnection() async throws {
        try await authenticate()
        _ = try await libraries()
    }

    /// "/" → sections; "/<section>" → items; "/<section>/<show>" → seasons; … ; leaves are playable.
    public func list(path: String) async throws -> [SourceEntry] {
        let comps = SourcePath.components(path)
        if comps.isEmpty {
            return try await libraries().map { SourceEntry(name: $0.name, isDirectory: true, path: "/" + $0.id) }
        }
        let items: [ServerItem]
        if comps.count == 1 {
            items = try await fetch("/library/sections/\(comps[0])/all", query: [:])
        } else {
            items = try await fetch("/library/metadata/\(comps.last!)/children", query: [:])
        }
        return items.map {
            SourceEntry(name: $0.title, isDirectory: !$0.isPlayable, size: $0.versions.first?.size,
                        modified: $0.premiereDate, path: SourcePath.join(path, $0.id))
        }
    }

    public func playable(for entry: SourceEntry) async throws -> PlayableItem {
        guard let key = SourcePath.components(entry.path).last else { throw MediaSourceError.notFound(entry.path) }
        return try await playable(for: try await item(id: key), version: nil)
    }

    // MARK: ServerLibrary

    public func libraries() async throws -> [ServerLibraryInfo] {
        let res = try await container("/library/sections", query: [:])
        return (res.Directory ?? []).map {
            ServerLibraryInfo(id: $0.key, name: $0.title ?? $0.key, kind: PlexMapper.libraryKind($0.type),
                              imageURL: PlexMapper.url(serverURL, $0.thumb, token: token))
        }
    }

    public func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem] {
        try await fetch("/library/sections/\(library.id)/all", query: [
            "X-Plex-Container-Start": "\(offset)", "X-Plex-Container-Size": "\(limit)", "sort": "titleSort",
        ])
    }

    public func seasons(ofShow showID: String) async throws -> [ServerItem] {
        try await fetchAll("/library/metadata/\(showID)/children", query: [:]).filter { $0.kind == .season }
    }

    public func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem] {
        if let seasonID { return try await fetchAll("/library/metadata/\(seasonID)/children", query: [:]) }
        return try await fetchAll("/library/metadata/\(showID)/allLeaves", query: [:])
    }

    public func item(id: String) async throws -> ServerItem {
        guard let first = try await fetch("/library/metadata/\(id)", query: [:]).first else {
            throw MediaSourceError.notFound(id)
        }
        return first
    }

    public func continueWatching(limit: Int) async throws -> [ServerItem] {
        Array(try await fetch("/library/onDeck", query: ["X-Plex-Container-Size": "\(limit)"]).prefix(limit))
    }

    public func search(_ query: String, limit: Int) async throws -> [ServerItem] {
        let res = try await container("/hubs/search", query: ["query": query, "limit": "\(limit)"])
        let tok = token
        let fromHubs = (res.Hub ?? []).flatMap { $0.Metadata ?? [] }
        let all = (fromHubs.isEmpty ? (res.Metadata ?? []) : fromHubs).map { PlexMapper.item($0, base: serverURL, token: tok) }
        return Array(all.filter { $0.kind != .other }.prefix(limit))
    }

    public func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem {
        try await authenticate()
        var full = item
        if full.versions.isEmpty || full.versions.allSatisfy({ $0.partKey == nil }) { full = try await self.item(id: item.id) }
        guard let v = version ?? full.versions.first, let key = v.partKey,
              let location = PlexMapper.url(serverURL, key, token: token) else {
            throw MediaSourceError.notFound("no playable part for \(item.id)")
        }
        let url = try ServerStreamURL.resolve(location.absoluteString, base: serverURL, allowCrossOrigin: true)
        let subs = v.subtitleStreams.filter(\.isExternal).compactMap(\.url)
        let sameOrigin = ServerStreamURL.sameOrigin(url, serverURL)
        let headers = client.headers(token: sameOrigin ? token : nil).filter { $0.key != "Accept" }
        return PlayableItem(url: url, headers: headers,
                            externalSubtitles: subs, title: full.title, itemID: item.id, mediaSourceID: v.id,
                            resumePosition: full.playbackPosition > 0 ? full.playbackPosition : nil,
                            allowsCrossOriginRedirects: proxyRoute != nil, proxyRoute: proxyRoute)
    }

    public func negotiatePlayback(for item: ServerItem, version: ServerMediaVersion?,
                                  options: ServerPlaybackOptions) async throws -> ServerPlaybackSession {
        try options.validate(); try await authenticate()
        let full = item.versions.isEmpty ? try await self.item(id: item.id) : item
        guard let selected = version ?? full.versions.first,
              let mediaIndex = full.versions.firstIndex(where: { $0.id == selected.id }) else {
            throw MediaSourceError.notFound("requested media version is unavailable")
        }
        if options.mode == .original {
            var playable = try await self.playable(for: full, version: selected)
            playable.url = try ServerStreamURL.resolve(playable.url.absoluteString, base: serverURL)
            return ServerPlaybackSession(sourceID: id, playable: playable, requestedStartTime: options.startTime)
        }
        let sessionID = UUID().uuidString
        let allowOriginal = options.mode != .transcode && options.permitsOriginal(selected)
        let height = options.maxHeight ?? 2160
        let width = Int((Double(height) * 16 / 9 / 2).rounded(.up)) * 2
        var query: [String: String?] = ["path": "/library/metadata/\(item.id)", "mediaIndex": "\(selected.serverMediaIndex ?? mediaIndex)", "partIndex": "\(selected.serverPartIndex ?? 0)",
            "protocol": "hls", "session": sessionID, "transcodeSessionId": sessionID,
            "offset": String(options.startTime), "directPlay": allowOriginal ? "1" : "0",
            "directStream": allowOriginal ? "1" : "0", "directStreamAudio": "1", "hasMDE": "1",
            "autoAdjustQuality": "0", "videoQuality": "100", "videoResolution": "\(width)x\(height)",
            "audioChannelCount": "\(options.capabilities.maxAudioChannels)", "maxAudioChannels": "\(options.capabilities.maxAudioChannels)",
            "location": options.maxBitrate == nil ? "lan" : "wan", "secondsPerSegment": "4",
            "subtitles": options.subtitleStreamIndex.map { $0 >= 0 ? "burn" : "none" } ?? "none",
            "advancedSubtitles": "burn", "audioBoost": "100", "fastSeek": "1"]
        if let bitrate = options.maxBitrate {
            query["maxVideoBitrate"] = "\(bitrate / 1000)"; query["videoBitrate"] = "\(bitrate / 1000)"
        }
        if let index = options.audioStreamIndex {
            guard let streamID = selected.serverAudioStreamIDs?[index] else {
                throw MediaSourceError.notFound("requested audio stream has no Plex stream ID")
            }
            query["audioStreamID"] = streamID
        }
        if let index = options.subtitleStreamIndex {
            if index == -1 { query["subtitleStreamID"] = "-1" }
            else {
                guard let streamID = selected.subtitleStreams.first(where: { $0.index == index })?.serverStreamID else {
                    throw MediaSourceError.notFound("requested subtitle stream has no Plex stream ID")
                }
                query["subtitleStreamID"] = streamID
            }
        }
        var decisionRequest = try request("/video/:/transcode/universal/decision", query: query)
        let extra = "add-transcode-target(type=videoProfile&context=streaming&protocol=hls&container=mpegts&videoCodec=h264&audioCodec=aac&replace=true)"
        decisionRequest.setValue("Generic", forHTTPHeaderField: "X-Plex-Client-Profile-Name")
        decisionRequest.setValue(extra, forHTTPHeaderField: "X-Plex-Client-Profile-Extra")
        decisionRequest.setValue(sessionID, forHTTPHeaderField: "X-Plex-Session-Identifier")
        let data = try await http.send(decisionRequest)
        let json = data.first(where: { ![9, 10, 13, 32].contains($0) }) == 60 ? try PlexXML.jsonData(from: data) : data
        let object = try JSONSerialization.jsonObject(with: json) as? [String: Any]
        guard let container = object?["MediaContainer"] as? [String: Any] else {
            throw MediaSourceError.decoding("invalid Plex playback decision")
        }
        func number(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue ?? (value as? String).flatMap(Int.init) }
        if let code = number(container["generalDecisionCode"]), code >= 2000 {
            throw MediaSourceError.unsupported("Plex rejected playback (decision \(code))")
        }
        func list(_ value: Any?) -> [[String: Any]] {
            if let a = value as? [[String: Any]] { return a }; if let d = value as? [String: Any] { return [d] }; return []
        }
        let media = list(list(container["Metadata"]).first?["Media"])
        guard let chosen = media.first, (chosen["id"].map { String(describing: $0) } == selected.id || chosen["id"] == nil),
              let part = list(chosen["Part"]).first else { throw MediaSourceError.decoding("Plex returned no matching media decision") }
        let decision = (part["decision"] as? String)?.lowercased()
        if allowOriginal && (decision == "directplay" || number(container["directPlayDecisionCode"]) == 1000) {
            var playable = try await self.playable(for: full, version: selected)
            playable.url = try ServerStreamURL.resolve(playable.url.absoluteString, base: serverURL)
            return ServerPlaybackSession(sourceID: id, playable: playable, playSessionID: sessionID, requestedStartTime: options.startTime)
        }
        guard decision == "transcode" || decision == "copy" || decision == "directstream"
                || number(container["transcodeDecisionCode"]) == 1001 else {
            throw MediaSourceError.unsupported("Plex supplied no compatible streaming decision")
        }
        let start = try request("/video/:/transcode/universal/start.m3u8", query: query)
        guard let url = start.url else { throw MediaSourceError.decoding("invalid Plex transcode URL") }
        var headers = start.allHTTPHeaderFields ?? [:]
        headers["X-Plex-Client-Profile-Name"] = "Generic"; headers["X-Plex-Client-Profile-Extra"] = extra
        headers["X-Plex-Session-Identifier"] = sessionID
        headers.removeValue(forKey: "Accept")
        negotiatedSessions.insert(sessionID)
        let streams = list(part["Stream"])
        let method: ServerPlayMethod = decision == "transcode" || streams.contains(where: { ($0["decision"] as? String) == "transcode" }) ? .transcode : .directStream
        let playable = PlayableItem(url: url, headers: headers, title: full.title, itemID: item.id, mediaSourceID: selected.id,
            resumePosition: full.playbackPosition > 0 ? full.playbackPosition : nil, proxyRoute: proxyRoute)
        return ServerPlaybackSession(sourceID: id, playable: playable, playSessionID: sessionID, playMethod: method,
            requestedStartTime: options.startTime, streamKind: .hls)
    }

    public func stopPlayback(_ session: ServerPlaybackSession) async throws {
        guard session.sourceID == id else { throw MediaSourceError.invalidConfiguration("playback belongs to another source") }
        if session.streamKind == .file { return }
        try session.validateEncoderCleanup(sourceID: id)
        guard !stoppedSessions.contains(session.playSessionID) else { return }
        var req = try request("/video/:/transcode/universal/stop", query: ["session": session.playSessionID])
        req.setValue(session.playSessionID, forHTTPHeaderField: "X-Plex-Session-Identifier")
        let client = http
        let cleanupRequest = req
        let cleanup = Task.detached {
            do { try await client.send(cleanupRequest) } catch MediaSourceError.notFound { /* already stopped */ }
        }
        try await cleanup.value
        negotiatedSessions.remove(session.playSessionID)
        // Bound process-local deduplication; replay after restart still performs an idempotent stop.
        if stoppedSessions.count >= 1024 { stoppedSessions.removeAll(keepingCapacity: true) }
        stoppedSessions.insert(session.playSessionID)
    }

    public func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws {
        let state: String = switch event {
        case .start, .progress: report.isPaused ? "paused" : "playing"
        case .stop: "stopped"
        }
        var q: [String: String?] = [
            "ratingKey": report.itemID,
            "key": "/library/metadata/\(report.itemID)",
            "state": state,
            "time": "\(Int(report.position * 1000))",
            "playbackTime": "\(Int(report.position * 1000))",
            "hasMDE": "1",
        ]
        if let d = report.duration { q["duration"] = "\(Int(d * 1000))" }
        var req = try request("/:/timeline", query: q)
        req.setValue(report.playSessionID, forHTTPHeaderField: "X-Plex-Session-Identifier")
        try await http.send(req)
    }

    public func setPlayed(_ played: Bool, itemID: String) async throws {
        let req = try request(played ? "/:/scrobble" : "/:/unscrobble",
                              query: ["key": itemID, "identifier": "com.plexapp.plugins.library"])
        try await http.send(req)
    }

    // MARK: Plumbing

    public func groups(kind: ServerGroup.Kind) async throws -> [ServerGroup] {
        var groups: [ServerGroup] = []
        if kind == .playlist {
            let items = try await fetchAll("/playlists", query: ["playlistType": "video"])
            return items.map { ServerGroup(id: $0.id, title: $0.title, kind: kind, posterURL: $0.posterURL) }
        }
        for library in try await libraries() {
            groups += try await fetchAll("/library/sections/\(library.id)/collections", query: [:]).map {
                ServerGroup(id: $0.id, title: $0.title, kind: kind, posterURL: $0.posterURL)
            }
        }
        return groups
    }
    public func items(in group: ServerGroup, offset: Int, limit: Int) async throws -> [ServerItem] {
        let path = group.kind == .playlist ? "/playlists/\(group.id)/items" : "/library/collections/\(group.id)/children"
        return try await fetch(path, query: ["X-Plex-Container-Start": "\(offset)", "X-Plex-Container-Size": "\(limit)"])
    }
    public func extras(of itemID: String) async throws -> [ServerItem] {
        let response = try await container("/library/metadata/\(itemID)", query: ["includeExtras": "1"])
        return (response.Metadata?.first?.Extras?.Metadata ?? []).map { PlexMapper.item($0, base: serverURL, token: token) }
    }
    private func fetchAll(_ path: String, query: [String: String?]) async throws -> [ServerItem] {
        var offset = 0; var items: [ServerItem] = []; var seen = Set<String>()
        while true {
            var parameters = query; parameters["X-Plex-Container-Start"] = "\(offset)"; parameters["X-Plex-Container-Size"] = "200"
            let page = try await fetch(path, query: parameters)
            let fresh = page.filter { seen.insert($0.id).inserted }
            if !page.isEmpty && fresh.isEmpty { throw MediaSourceError.decoding("server ignored pagination") }
            items += fresh
            if page.count < 200 { return items }; offset += page.count
        }
    }

    private func request(_ path: String, query: [String: String?]) throws -> URLRequest {
        guard let token else { throw MediaSourceError.invalidConfiguration("Plex token missing") }
        var c = URLComponents(url: serverURL, resolvingAgainstBaseURL: false)!
        var basePath = c.percentEncodedPath
        if basePath.hasSuffix("/") { basePath.removeLast() }
        // Plex paths like "/:/timeline" must keep the colon literal.
        c.percentEncodedPath = basePath + path
        c.addQuery(query)
        var req = URLRequest(url: c.url!)
        for (k, v) in client.headers(token: token) { req.setValue(v, forHTTPHeaderField: k) }
        return req
    }

    private func container(_ path: String, query: [String: String?]) async throws -> PlexDTO.Container {
        var parameters = query; parameters["includeGuids"] = "1"
        let data = try await http.send(try request(path, query: parameters))
        return try PlexXML.decode(PlexDTO.Response.self, from: data).MediaContainer
    }

    private func fetch(_ path: String, query: [String: String?]) async throws -> [ServerItem] {
        let tok = token
        return (try await container(path, query: query).Metadata ?? []).map { PlexMapper.item($0, base: serverURL, token: tok) }
    }
}


// MARK: - Markers

extension PlexSource {
    private struct MarkerResponse: Decodable { var MediaContainer: MarkerContainer }
    private struct MarkerContainer: Decodable { var Metadata: [MarkerItem]? }
    private struct MarkerItem: Decodable { var Marker: [Marker]? }
    private struct Marker: Decodable { var type: String?; var startTimeOffset: FlexibleNumber?; var endTimeOffset: FlexibleNumber? }

    /// /library/metadata/{id}?includeMarkers=1 → intro / credits / commercial markers (milliseconds).
    public func segments(itemID: String) async throws -> [MediaSegment] {
        let data = try await http.send(try request("/library/metadata/\(itemID)", query: ["includeMarkers": "1"]))
        let res = try PlexXML.decode(MarkerResponse.self, from: data)
        return MediaSegment.sanitized((res.MediaContainer.Metadata?.first?.Marker ?? []).compactMap { m in
            guard let s = m.startTimeOffset?.value, let e = m.endTimeOffset?.value else { return nil }
            let kind: MediaSegment.Kind? = switch m.type?.lowercased() { case "intro": .intro; case "credits": .credits; case "commercial": .commercial; default: nil }
            return kind.map { MediaSegment(kind: $0, start: s / 1000, end: e / 1000) }
        })
    }
}


// MARK: - User rating

extension PlexSource {
    public nonisolated var supportsUserRating: Bool { true }
    /// PUT /:/rate (0–10; -1 clears).
    public func setUserRating(_ value: Double?, itemID: String) async throws {
        var req = try request("/:/rate", query: ["key": itemID, "identifier": "com.plexapp.plugins.library",
                                                 "rating": value.map { String(format: "%g", min(10, max(0, $0))) } ?? "-1"])
        req.httpMethod = "PUT"
        _ = try await http.send(req)
    }
}

extension PlexSource {
    public func fetchBIFIndex(partID: String) async throws -> PlexBIFIndex {
        guard !partID.isEmpty, partID.utf8.count <= 32, partID.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw MediaSourceError.invalidConfiguration("Invalid Plex part ID")
        }
        let request = try request("/library/parts/\(partID)/indexes/sd", query: [:])
        return try await PlexBIFIndex(data: http.boundedData(request, byteLimit: 48 << 20))
    }
}
