import Foundation

/// Explicit server quality policy. Automatic negotiates within the supplied bandwidth/device limits;
/// original never silently substitutes a different encode or media version.
public struct ServerPlaybackOptions: Sendable, Hashable, Codable {
    public enum Mode: String, Sendable, Codable { case original, automatic, transcode }
    public var mode: Mode
    /// Bits per second (Plex's API is converted to kbps internally).
    public var maxBitrate: Int?
    public var maxHeight: Int?
    public var startTime: Double
    public var audioStreamIndex: Int?
    /// -1 disables server subtitles. A nonnegative index requests server rendering/burning when needed.
    public var subtitleStreamIndex: Int?
    public var capabilities: ServerPlaybackCapabilities
    public init(mode: Mode = .original, maxBitrate: Int? = nil, maxHeight: Int? = nil, startTime: Double = 0,
                audioStreamIndex: Int? = nil, subtitleStreamIndex: Int? = nil,
                capabilities: ServerPlaybackCapabilities = .freeFuse) {
        self.mode = mode; self.maxBitrate = maxBitrate; self.maxHeight = maxHeight; self.startTime = startTime
        self.audioStreamIndex = audioStreamIndex; self.subtitleStreamIndex = subtitleStreamIndex; self.capabilities = capabilities
    }
    func validate() throws {
        guard startTime.isFinite, startTime >= 0, startTime <= Double(Int64.max / 10_000_000),
              maxBitrate.map({ (64_000...2_000_000_000).contains($0) }) ?? true,
              maxHeight.map({ (144...16384).contains($0) }) ?? true,
              audioStreamIndex.map({ $0 >= 0 }) ?? true, subtitleStreamIndex.map({ $0 >= -1 }) ?? true,
              (1...8).contains(capabilities.maxAudioChannels),
              !capabilities.videoCodecs.isEmpty, !capabilities.audioCodecs.isEmpty, !capabilities.containers.isEmpty,
              (capabilities.videoCodecs + capabilities.audioCodecs + capabilities.containers).allSatisfy({
                  !$0.isEmpty && $0.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789_-").contains($0) }
              }) else { throw MediaSourceError.invalidConfiguration("invalid server playback limits or capabilities") }
    }
    func permitsOriginal(_ version: ServerMediaVersion) -> Bool {
        if let cap = maxBitrate, (version.bitrate ?? Int.max) > cap { return false }
        if let cap = maxHeight, (version.height ?? Int.max) > cap { return false }
        if let codec = version.videoCodec?.lowercased(), !capabilities.videoCodecs.contains(codec) { return false }
        if let codec = version.audioCodec?.lowercased(), !capabilities.audioCodecs.contains(codec) { return false }
        if let container = version.container?.lowercased(), !capabilities.containers.contains(container) { return false }
        return true
    }
}

/// Advertise decode capabilities, not HDMI bitstream passthrough. Audio can always be decoded to PCM.
public struct ServerPlaybackCapabilities: Sendable, Hashable, Codable {
    public var containers: [String]
    public var videoCodecs: [String]
    public var audioCodecs: [String]
    public var maxAudioChannels: Int
    public init(containers: [String], videoCodecs: [String], audioCodecs: [String], maxAudioChannels: Int = 8) {
        self.containers = containers; self.videoCodecs = videoCodecs; self.audioCodecs = audioCodecs; self.maxAudioChannels = maxAudioChannels
    }
    public static let freeFuse = Self(containers: ["mkv", "matroska", "mp4", "mov", "m4v", "ts", "mpegts", "avi", "webm"],
        videoCodecs: ["h264", "hevc", "av1", "vp9", "vp8", "mpeg2video", "mpeg4", "vc1"],
        audioCodecs: ["aac", "ac3", "eac3", "mp3", "flac", "alac", "opus", "vorbis", "dts", "truehd", "pcm_s16le", "pcm_s24le", "pcm_f32le"])
}

public enum ServerPlayMethod: String, Sendable, Hashable, Codable { case directPlay = "DirectPlay", directStream = "DirectStream", transcode = "Transcode" }

/// Ephemeral negotiated state. Never persist `playable` (it can contain authentication or expiring URLs).
public struct ServerPlaybackSession: Sendable, Hashable {
    public enum StreamKind: String, Sendable, Hashable, Codable { case file, hls }
    public var sourceID: UUID
    public var playable: PlayableItem
    public var playSessionID: String
    public var playMethod: ServerPlayMethod
    public var requestedStartTime: Double
    public var streamKind: StreamKind
    /// Transcoded HLS seeks require a replacement negotiation with the desired startTime, then old-session cleanup.
    public var requiresReopenForSeek: Bool { streamKind == .hls }
    public init(sourceID: UUID, playable: PlayableItem, playSessionID: String = UUID().uuidString,
                playMethod: ServerPlayMethod = .directPlay, requestedStartTime: Double = 0, streamKind: StreamKind = .file) {
        self.sourceID = sourceID; self.playable = playable; self.playSessionID = playSessionID; self.playMethod = playMethod
        self.requestedStartTime = requestedStartTime; self.streamKind = streamKind
    }
}

public extension ServerLibrary {
    func negotiatePlayback(for item: ServerItem, version: ServerMediaVersion? = nil,
                           options: ServerPlaybackOptions = .init()) async throws -> ServerPlaybackSession {
        try options.validate()
        guard options.mode == .original else { throw MediaSourceError.unsupported("server transcoding") }
        return try await ServerPlaybackSession(sourceID: id, playable: playable(for: item, version: version), requestedStartTime: options.startTime)
    }
    func stopPlayback(_ session: ServerPlaybackSession) async throws {}
}

extension ServerPlaybackSession {
    func validateEncoderCleanup(sourceID: UUID) throws {
        guard self.sourceID == sourceID else { throw MediaSourceError.invalidConfiguration("playback belongs to another source") }
        guard streamKind == .hls, playMethod == .transcode || playMethod == .directStream,
              !playSessionID.isEmpty, playSessionID.utf8.count <= 256,
              playSessionID.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.").contains($0) }) else {
            throw MediaSourceError.invalidConfiguration("invalid encoder cleanup session")
        }
    }
}

/// Only attach a server's credentials to its own HTTP origin and reverse-proxy base path.
/// A server-provided cross-origin source must be explicitly integrated by a separate unauthenticated path.
public enum ServerStreamURL {
    public static func resolve(_ raw: String, base: URL, allowCrossOrigin: Bool = false) throws -> URL {
        guard var components = URLComponents(string: raw), !raw.hasPrefix("//") else {
            throw MediaSourceError.decoding("invalid server stream URL")
        }
        let url: URL?
        if components.scheme != nil { url = components.url }
        else {
            let basePath = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if components.path.hasPrefix("/"), !basePath.isEmpty,
               components.path != "/" + basePath, !components.path.hasPrefix("/" + basePath + "/") {
                components.path = "/" + basePath + components.path
            }
            let slashBase = base.absoluteString.hasSuffix("/") ? base : base.appendingPathComponent("")
            url = components.url(relativeTo: slashBase)?.absoluteURL
        }
        guard let url, url.user == nil, url.password == nil,
              let urlScheme = url.scheme?.lowercased(), ["http", "https"].contains(urlScheme) else {
            throw MediaSourceError.invalidConfiguration("server stream URL is outside the authenticated origin")
        }
        if base.scheme?.lowercased() == "https", urlScheme != "https" {
            throw MediaSourceError.invalidConfiguration("refused HTTPS to HTTP downgrade")
        }
        let isSameOrigin = sameOrigin(url, base)
        if !allowCrossOrigin {
            guard isSameOrigin else {
                throw MediaSourceError.invalidConfiguration("server stream URL is outside the authenticated origin")
            }
        }
        if isSameOrigin {
            guard base.path == "/" || base.path.isEmpty || url.path == base.path || url.path.hasPrefix("/" + base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/") else {
                throw MediaSourceError.invalidConfiguration("server stream URL is outside the authenticated origin")
            }
        }
        guard var clean = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw MediaSourceError.decoding("invalid server stream URL") }
        let sensitive = Set(["api_key", "apikey", "x-plex-token", "access_token", "token"])
        let filtered = clean.queryItems?.filter { !sensitive.contains($0.name.lowercased()) }
        clean.queryItems = (filtered?.isEmpty == true) ? nil : filtered
        clean.fragment = nil
        guard let result = clean.url else { throw MediaSourceError.decoding("invalid server stream URL") }
        return result
    }
    public static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func port(_ url: URL) -> Int? { url.port ?? (url.scheme?.lowercased() == "https" ? 443 : url.scheme?.lowercased() == "http" ? 80 : nil) }
        return ["http", "https"].contains(a.scheme?.lowercased() ?? "") && a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased() && port(a) == port(b)
    }
}
