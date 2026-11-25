import Foundation
import FreeFuseBackend
import FuseCore
import MediaSources

/// What PlayerController needs from a playback session. Implemented by the library backend's session and by
/// the backend-free `LocalPlaybackSession` that quick-open windows use (no database, no sources).
protocol PlaybackDriver: AnyObject, Sendable {
    nonisolated var engine: PlayerEngine { get }
    func start(headless: Bool, muted: Bool) async throws
    func play() async throws
    func pause() async throws
    func seek(to seconds: Double) async throws
    func setRate(_ rate: Float) async
    func setVolume(_ volume: Float) async
    var currentPlayable: PlayableItem { get async }
    var isClosed: Bool { get async }
    func playbackSnapshot() async -> PlaybackSnapshot
    func mediaSegments() async -> [MediaSegment]
    func makeTimelinePreview() async -> ServerTimelinePreview?
    func externalRequest(at position: Double) async throws -> ExternalPlaybackRequest
    func beginExternalPlayback(position: Double, duration: Double, paused: Bool) async throws -> UUID
    func updateExternalPlayback(id: UUID, position: Double, duration: Double, paused: Bool) async throws
    func resumeLocalPlayback(at position: Double, autoplay: Bool) async throws
    func close() async throws
    /// Window hidden/minimised: keep decoding/draining frames off-screen so audio and the clock continue, but let
    /// the view stop drawing. Returns false when the session cannot drain frames itself (the view keeps rendering).
    func setPresentationSuspended(_ suspended: Bool) async -> Bool
}

struct PlaybackSnapshot: Sendable {
    var position: Double
    var duration: Double
    var playMethod: String
    var failureMessage: String? = nil
}

struct ExternalPlaybackRequest: Sendable {
    var request: PlayerEngine.OpenRequest
    var startTime: Double
    var timelineOffset: Double
    var duration: Double
}

extension BackendPlaybackSession: PlaybackDriver {
    func playbackSnapshot() -> PlaybackSnapshot {
        let s = snapshot()
        return PlaybackSnapshot(position: s.position, duration: s.duration, playMethod: s.playMethod, failureMessage: s.failureMessage)
    }
    func externalRequest(at position: Double) throws -> ExternalPlaybackRequest {
        let r = try externalPlaybackRequest(at: position)
        return ExternalPlaybackRequest(request: r.request, startTime: r.startTime, timelineOffset: r.timelineOffset, duration: r.duration)
    }
    /// The backend session only drains frames in headless mode, chosen at start; keep the view rendering.
    func setPresentationSuspended(_ suspended: Bool) -> Bool { false }
}

/// Who owns a player window: the library (`AppModel`) or a quick-open window (`QuickPlayback`).
@MainActor
protocol PlayerHost: AnyObject {
    var prefs: Preferences { get set }
    func makeSession(_ item: QueueItem, start: Double?, options: ServerPlaybackOptions, profileID: Int64) async throws -> any PlaybackDriver
    /// Subtitle files next to the item, offered in the subtitle menu (local files only).
    func sidecarSubtitles(for item: QueueItem) -> [URL]
    func openSubtitlesClient() -> OpenSubtitlesClient?
    func playerDidClose(_ player: PlayerController)
}

extension AppModel: PlayerHost {
    func makeSession(_ item: QueueItem, start: Double?, options: ServerPlaybackOptions, profileID: Int64) async throws -> any PlaybackDriver {
        switch item {
        case .library(let ref, let fileID, let preferredSourceID):
            let prefer: Set<Int64>? = preferredSourceID.map { [$0] } ?? resolvedScope.preferredSourceIDs
            return try await backend.playback(for: ref, fileID: fileID, prefer: prefer,
                                              options: options, startOverride: start, profileID: profileID)
        case .server(let conn, let si):
            var opts = options
            if start == nil { opts.startTime = 0 }
            return try await backend.playbackServer(connectionID: conn, itemID: si.id, options: opts, startOverride: start,
                                                    profileID: profileID)
        case .entry(let conn, let entry):
            return try await backend.playback(connectionID: conn, entry: entry, startTime: start ?? 0)
        case .plugin(let source, let entry):
            return try await backend.playback(resource: source.playable(entry), startTime: start ?? 0)
        case .url(let url, let subtitle):
            return await backend.playback(url: url, startTime: start ?? 0, subtitle: subtitle)
        case .download(let item):
            return try await backend.playback(downloadedItem: item, startOverride: start, profileID: profileID)
        }
    }
    func sidecarSubtitles(for item: QueueItem) -> [URL] { [] }
    func openSubtitlesClient() -> OpenSubtitlesClient? { backend.openSubtitlesClient() }
    func playerDidClose(_ closed: PlayerController) { playerDidClose(closed as PlayerController?) }
}
