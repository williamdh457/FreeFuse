import Foundation
import Testing
@testable import MediaSources

private final class PlaybackStub: URLProtocol, @unchecked Sendable {
    static let handler = Locked<(@Sendable (URLRequest) throws -> (Int, Data))?>(nil)
    static let requests = Locked<[URLRequest]>([])
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.update { $0.append(request) }
        do {
            let handler = try #require(Self.handler.get())
            let (status, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
    static func session(_ handler: @escaping @Sendable (URLRequest) throws -> (Int, Data)) -> URLSession {
        Self.handler.set(handler); Self.requests.set([])
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [PlaybackStub.self]
        return URLSession(configuration: config)
    }
    static func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }; var bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&bytes, maxLength: bytes.count); if n <= 0 { break }; data.append(contentsOf: bytes.prefix(n)) }
        }
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@Suite("Server playback negotiation", .serialized)
struct ServerPlaybackTests {
    let base = URL(string: "https://media.example/jellyfin")!
    var version: ServerMediaVersion { .init(id: "v1", container: "mkv", bitrate: 40_000_000, height: 2160, videoCodec: "hevc", audioCodec: "eac3") }
    var movie: ServerItem { .init(id: "movie", kind: .movie, title: "Test", versions: [version]) }
    static func json(_ string: String) -> Data { Data(string.utf8) }

    @Test func jellyfinQualitySeekReportAndCleanup() async throws {
        let session = PlaybackStub.session { req in
            if req.url!.path.hasSuffix("PlaybackInfo") {
                #expect(req.httpMethod == "POST")
                let body = try PlaybackStub.body(req)
                #expect(body["MediaSourceId"] as? String == "v1")
                #expect(body["StartTimeTicks"] as? Int64 == 902_500_000)
                #expect(body["MaxStreamingBitrate"] as? Int == 4_000_000)
                #expect(body["EnableDirectPlay"] as? Bool == false)
                #expect(body["AllowVideoStreamCopy"] as? Bool == false)
                #expect(req.value(forHTTPHeaderField: "Authorization")?.contains("secret") == true)
                return (200, Self.json(#"{"PlaySessionId":"ps1","MediaSources":[{"Id":"v1","SupportsTranscoding":true,"TranscodingSubProtocol":"hls","TranscodingUrl":"/Videos/movie/master.m3u8?ApiKey=secret&MediaSourceId=v1&StartTimeTicks=902500000"}]}"#))
            }
            if req.url!.path.hasSuffix("ActiveEncodings") {
                #expect(req.httpMethod == "DELETE")
                let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!
                #expect(q.contains(.init(name: "PlaySessionId", value: "ps1")))
                #expect(q.contains(.init(name: "DeviceId", value: "device")))
            } else if req.url!.path.hasSuffix("Playing") {
                #expect(try PlaybackStub.body(req)["PlayMethod"] as? String == "Transcode")
            }
            return (204, Data())
        }
        defer { session.invalidateAndCancel() }
        let source = JellyfinSource(serverURL: base, username: "u", accessToken: "secret", userID: "uid", deviceID: "device", session: session)
        let result = try await source.negotiatePlayback(for: movie, version: version,
            options: .init(mode: .transcode, maxBitrate: 4_000_000, maxHeight: 720, startTime: 90.25))
        #expect(result.playMethod == .transcode && result.streamKind == .hls && result.requiresReopenForSeek)
        #expect(result.playable.url.path == "/jellyfin/Videos/movie/master.m3u8")
        #expect(!result.playable.url.absoluteString.contains("secret"))
        try await source.report(.start, .init(itemID: movie.id, position: 90.25, playSessionID: result.playSessionID, playMethod: result.playMethod))
        try await source.stopPlayback(result); try await source.stopPlayback(result)
        #expect(PlaybackStub.requests.get().filter { $0.httpMethod == "DELETE" }.count == 1)
    }

    @Test func automaticHonorsBudgetAndExactVersion() async throws {
        let session = PlaybackStub.session { req in
            let body = try PlaybackStub.body(req)
            // Server may incorrectly advertise direct play despite a low bitrate cap; never ignore the local cap.
            #expect(body["EnableDirectStream"] as? Bool == false)
            return (200, Self.json(#"{"PlaySessionId":"ps2","MediaSources":[{"Id":"v1","SupportsDirectPlay":true,"SupportsDirectStream":true,"SupportsTranscoding":true,"TranscodingUrl":"/Videos/movie/master.m3u8"}]}"#))
        }
        defer { session.invalidateAndCancel() }
        let source = JellyfinSource(serverURL: base, username: "u", accessToken: "t", userID: "uid", session: session)
        let result = try await source.negotiatePlayback(for: movie, version: version, options: .init(mode: .automatic, maxBitrate: 2_000_000))
        #expect(result.streamKind == .hls)
        await #expect(throws: MediaSourceError.self) {
            try await source.negotiatePlayback(for: movie, version: .init(id: "missing"), options: .init())
        }
        #expect(PlaybackStub.requests.get().count == 1)
    }

    @Test func crossOriginTranscodeRejectedAndCleaned() async throws {
        let session = PlaybackStub.session { req in
            if req.httpMethod == "DELETE" { return (204, Data()) }
            return (200, Self.json(#"{"PlaySessionId":"ps-bad","MediaSources":[{"Id":"v1","SupportsTranscoding":true,"TranscodingUrl":"https://attacker.example/master.m3u8"}]}"#))
        }
        defer { session.invalidateAndCancel() }
        let source = JellyfinSource(serverURL: base, username: "u", accessToken: "t", userID: "uid", session: session)
        await #expect(throws: MediaSourceError.self) {
            try await source.negotiatePlayback(for: movie, version: version, options: .init(mode: .transcode))
        }
        #expect(PlaybackStub.requests.get().count == 2)
        #expect(PlaybackStub.requests.get().allSatisfy { $0.url?.host == "media.example" })
    }

    @Test func cancelledCallerStillStopsEncoding() async throws {
        let session = PlaybackStub.session { req in
            if req.httpMethod == "DELETE" { return (204, Data()) }
            return (200, Self.json(#"{"PlaySessionId":"cancelled-open","MediaSources":[{"Id":"v1","SupportsTranscoding":true,"TranscodingUrl":"/Videos/movie/master.m3u8"}]}"#))
        }
        defer { session.invalidateAndCancel() }
        let source = JellyfinSource(serverURL: base, username: "u", accessToken: "t", userID: "uid", session: session)
        let playback = try await source.negotiatePlayback(for: movie, version: version, options: .init(mode: .transcode))
        let cleanup = Task { try await source.stopPlayback(playback) }
        cleanup.cancel()
        try await cleanup.value
        #expect(PlaybackStub.requests.get().contains { $0.httpMethod == "DELETE" })
    }

    @Test func restoredEncodingCanBeStoppedWithoutInMemoryNegotiation() async throws {
        let session = PlaybackStub.session { req in
            #expect(req.httpMethod == "DELETE" || req.url!.path.hasSuffix("stop"))
            return (404, Data())
        }
        defer { session.invalidateAndCancel() }
        let jfID = UUID(); let plexID = UUID()
        let jf = JellyfinSource(id: jfID, serverURL: base, username: "u", accessToken: "t", userID: "uid", session: session)
        let plex = PlexSource(id: plexID, serverURL: URL(string: "https://media.example/plex")!, token: "t", session: session)
        let inert = PlayableItem(url: URL(fileURLWithPath: "/"))
        let a = ServerPlaybackSession(sourceID: jfID, playable: inert, playSessionID: "restored-jf", playMethod: .transcode, streamKind: .hls)
        let b = ServerPlaybackSession(sourceID: plexID, playable: inert, playSessionID: "restored-plex", playMethod: .transcode, streamKind: .hls)
        try await jf.stopPlayback(a); try await jf.stopPlayback(a)
        try await plex.stopPlayback(b); try await plex.stopPlayback(b)
        #expect(PlaybackStub.requests.get().count == 2)
    }

    @Test func embyOriginalUsesHeaderAndBasePath() async throws {
        let session = PlaybackStub.session { _ in Issue.record("original mode should not request negotiation"); return (500, Data()) }
        defer { session.invalidateAndCancel() }
        let source = JellyfinSource(serverURL: base, username: "u", flavor: .emby, accessToken: "secret", userID: "uid", session: session)
        let result = try await source.negotiatePlayback(for: movie, version: version, options: .init(startTime: 15))
        #expect(result.streamKind == .file && !result.requiresReopenForSeek)
        #expect(result.playable.url.path == "/jellyfin/Videos/movie/stream")
        #expect(!result.playable.url.absoluteString.contains("secret"))
        #expect(result.playable.headers["X-Emby-Token"] == "secret")
        #expect(result.playable.headers["Authorization"] == nil)
    }

    @Test func plexDecisionAndStop() async throws {
        let session = PlaybackStub.session { req in
            if req.url!.path.hasSuffix("stop") { return (404, Data()) }
            #expect(req.url!.path == "/plex/video/:/transcode/universal/decision")
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!
            #expect(q.contains(.init(name: "maxVideoBitrate", value: "4000")))
            #expect(q.contains(.init(name: "offset", value: "25.5")))
            #expect(q.contains(.init(name: "mediaIndex", value: "3")))
            #expect(q.contains(.init(name: "audioStreamID", value: "9001")))
            #expect(q.contains(.init(name: "subtitleStreamID", value: "9010")))
            #expect(q.contains(.init(name: "directPlay", value: "0")))
            #expect(req.value(forHTTPHeaderField: "X-Plex-Client-Profile-Extra")?.contains("videoCodec=h264") == true)
            return (200, Self.json(#"{"MediaContainer":{"generalDecisionCode":1001,"transcodeDecisionCode":1001,"Metadata":[{"Media":[{"id":"v2","Part":[{"decision":"transcode","Stream":[{"decision":"transcode"}]}]}]}]}}"#))
        }
        defer { session.invalidateAndCancel() }
        let source = PlexSource(serverURL: URL(string: "https://media.example/plex")!, token: "secret", session: session)
        let other = ServerMediaVersion(id: "v2", container: "mkv", bitrate: 50_000_000, height: 2160, videoCodec: "hevc", audioCodec: "truehd", partKey: "/library/parts/2/file.mkv", serverMediaIndex: 3, serverAudioStreamIDs: [2: "9001"], subtitleStreams: [.init(index: 4, isExternal: false, serverStreamID: "9010")])
        var full = movie; full.versions += [other]
        let result = try await source.negotiatePlayback(for: full, version: other, options: .init(mode: .transcode, maxBitrate: 4_000_000, maxHeight: 720, startTime: 25.5, audioStreamIndex: 2, subtitleStreamIndex: 4))
        #expect(result.playable.url.path == "/plex/video/:/transcode/universal/start.m3u8")
        #expect(result.playable.headers["X-Plex-Token"] == "secret")
        #expect(!result.playable.url.absoluteString.contains("secret"))
        #expect(result.playMethod == .transcode && result.playable.mediaSourceID == "v2")
        try await source.stopPlayback(result); try await source.stopPlayback(result)
        #expect(PlaybackStub.requests.get().count == 2)
    }

    @Test func plexDenialDoesNotStartStream() async throws {
        let session = PlaybackStub.session { _ in
            (200, Self.json(#"{"MediaContainer":{"generalDecisionCode":2000,"generalDecisionText":"not allowed"}}"#))
        }
        defer { session.invalidateAndCancel() }
        let source = PlexSource(serverURL: URL(string: "https://media.example")!, token: "secret", session: session)
        await #expect(throws: MediaSourceError.self) {
            try await source.negotiatePlayback(for: movie, version: version, options: .init(mode: .transcode))
        }
        #expect(PlaybackStub.requests.get().count == 1)
    }

    @Test func plexXMLAutomaticDirectDecision() async throws {
        let session = PlaybackStub.session { req in
            #expect(req.url!.path.hasSuffix("decision"))
            return (200, Data(#"<MediaContainer generalDecisionCode="1000" directPlayDecisionCode="1000"><Video ratingKey="movie"><Media id="v1"><Part decision="directplay" /></Media></Video></MediaContainer>"#.utf8))
        }
        defer { session.invalidateAndCancel() }
        let source = PlexSource(serverURL: URL(string: "https://media.example/plex")!, token: "secret", session: session)
        var v = version; v.partKey = "/library/parts/1/file.mkv"
        var full = movie; full.versions = [v]
        let result = try await source.negotiatePlayback(for: full, version: v, options: .init(mode: .automatic))
        #expect(result.playMethod == .directPlay && result.streamKind == .file)
        #expect(result.playable.url.path == "/plex/library/parts/1/file.mkv")
        #expect(!result.playable.url.absoluteString.contains("secret"))
        try await source.stopPlayback(result)
        #expect(PlaybackStub.requests.get().count == 1)
    }

    @Test func urlScopeAndInvalidLimits() throws {
        for raw in ["//attacker.example/a", "http://media.example/jellyfin/a", "https://media.example:444/jellyfin/a", "https://u:p@media.example/jellyfin/a", "https://media.example/other/a", "../private/a"] {
            #expect(throws: MediaSourceError.self) { try ServerStreamURL.resolve(raw, base: base) }
        }
        let url = try ServerStreamURL.resolve("Videos/m/master.m3u8?api_key=secret&x=1", base: base)
        #expect(url.path == "/jellyfin/Videos/m/master.m3u8")
        #expect(!url.absoluteString.contains("secret"))
        for options in [ServerPlaybackOptions(maxBitrate: -1), .init(startTime: .nan), .init(startTime: .infinity), .init(maxHeight: 0)] {
            #expect(throws: MediaSourceError.self) { try options.validate() }
        }
    }
}
