import Foundation
import FreeFuseBackend
import FuseCore
import MediaLibrary
import MediaSources

/// Backend-free playback session for files opened from Finder / Dock / ⌘O: drives a FuseCore `PlayerEngine`
/// directly. No database, sources, scheduler or server reporting; progress goes to `QuickProgressStore`.
actor LocalPlaybackSession: PlaybackDriver {
    nonisolated let engine = PlayerEngine()
    private let playable: PlayableItem
    private let sidecar: URL?
    private let rememberProgress: Bool
    private let profileID: Int64
    private let cancellation = CancellationToken()
    private var loop: Task<Void, Never>?
    private var started = false
    private var closed = false
    /// Nobody draws (hidden window, or audio only): the session drains decoded frames itself so the queues keep moving.
    private var suspended = false
    private var desiredVolume: Float = 1
    private var desiredRate: Float = 1
    private var external: (position: Double, duration: Double, paused: Bool)?
    private var externalID: UUID?
    private var lastSaved = Date.distantPast
    private var finalSnapshot: PlaybackSnapshot?
    nonisolated(unsafe) private var backgroundActivity: NSObjectProtocol?

    /// `drainsFrames`: no view will ever attach (music window), so frames are always drained here.
    init(url: URL, start: Double, sidecar: URL?, rememberProgress: Bool, drainsFrames: Bool = false,
         profileID: Int64 = ProfilePreferences.currentID) {
        var p = PlayableItem(url: url)
        p.resumePosition = start
        playable = p
        self.sidecar = sidecar
        self.rememberProgress = rememberProgress && url.isFileURL
        self.profileID = profileID
        suspended = drainsFrames
    }

    deinit {
        loop?.cancel()
        cancellation.cancel()
        if let activity = backgroundActivity {
            backgroundActivity = nil
            ProcessInfo.processInfo.endActivity(activity)
        }
        engine.close()
    }

    func start(headless: Bool, muted: Bool) async throws {
        try await start(headless: headless, muted: muted, beforeOpen: nil, beforePlay: nil)
    }

    func start(headless: Bool, muted: Bool, beforeOpen: (@Sendable (PlayerEngine) -> Void)? = nil, beforePlay: (@MainActor @Sendable (PlayerEngine) -> Void)?) async throws {
        guard !started, !closed else { throw BackendError.cancelled }
        if AppLaunchPolicy.isBackgroundTestMode && backgroundActivity == nil {
            backgroundActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "FreeFuse local background playback"
            )
        }
        if muted { desiredVolume = 0 }
        var request = playable.openRequest()
        request.autoplay = false
        request.options.cancellationToken = cancellation
        request.options.discInteractiveMenus = Preferences.load().discInteractiveMenus
        let engine = engine, immutable = request, token = cancellation
        if let beforeOpen { beforeOpen(engine) }
        do {
            try await withTaskCancellationHandler {
                try await Task.detached { try engine.open(immutable) }.value
            } onCancel: { token.cancel() }
        } catch { engine.close(); closed = true; throw error }
        guard !closed else { engine.close(); throw BackendError.cancelled }
        engine.setVolume(desiredVolume); engine.setRate(desiredRate)
        if let sidecar { engine.selectSubtitle(.external(sidecar.path)) }
        if let beforePlay {
            await MainActor.run { beforePlay(engine) }
            guard !closed else { engine.close(); throw BackendError.cancelled }
        }
        engine.play()
        started = true
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = await self.step()
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            }
        }
    }

    /// While a view draws, its display link already ticks the engine; this loop only watches for the end and
    /// saves progress, so it runs at 10 Hz. Without a view it drains frames at ~125 Hz (8 ms) to avoid 60/120fps frame skips.
    private func step() -> Int {
        guard !closed else { return 1000 }
        if external == nil {
            if suspended { _ = engine.presenter.frame(for: engine.clock.time) }
            engine.tick()
            switch engine.state {
            case .ended:
                saveProgress(position: engine.duration, duration: engine.duration)
                shutdown(); return 1000
            case .failed:
                shutdown(); return 1000
            default: break
            }
        }
        if Date().timeIntervalSince(lastSaved) >= 5 { let s = playbackSnapshot(); saveProgress(position: s.position, duration: s.duration) }
        return suspended ? 8 : 100
    }

    private func saveProgress(position: Double, duration: Double) {
        lastSaved = Date()
        guard rememberProgress, duration > 0 else { return }
        QuickProgressStore.shared.update(playable.url, position: position, duration: duration, profileID: profileID)
    }

    func play() throws { guard started, !closed else { throw BackendError.cancelled }; engine.play() }
    func pause() throws {
        guard started, !closed else { throw BackendError.cancelled }
        engine.pause(); let s = playbackSnapshot(); saveProgress(position: s.position, duration: s.duration)
    }
    func seek(to seconds: Double) throws {
        guard seconds.isFinite, seconds >= 0, started, !closed else { throw BackendError.invalidResource }
        engine.seek(to: seconds)
    }
    func setRate(_ rate: Float) {
        guard !closed, rate.isFinite, rate > 0, rate <= 4 else { return }
        desiredRate = rate; engine.setRate(rate)
    }
    func setVolume(_ volume: Float) {
        guard !closed, volume.isFinite else { return }
        desiredVolume = min(3, max(0, volume)); engine.setVolume(desiredVolume)
    }

    var currentPlayable: PlayableItem { playable }
    var isClosed: Bool { closed }

    func playbackSnapshot() -> PlaybackSnapshot {
        if let finalSnapshot { return finalSnapshot }
        let failure: String?
        if case .failed(let message) = engine.state { failure = message } else { failure = nil }
        return PlaybackSnapshot(position: external?.position ?? engine.currentTime,
                                duration: external?.duration ?? engine.duration,
                                playMethod: ServerPlayMethod.directPlay.rawValue, failureMessage: failure)
    }

    func mediaSegments() -> [MediaSegment] { [] }
    func makeTimelinePreview() -> ServerTimelinePreview? { nil }

    func externalRequest(at position: Double) throws -> ExternalPlaybackRequest {
        guard started, !closed, position.isFinite, position >= 0 else { throw BackendError.invalidResource }
        return ExternalPlaybackRequest(request: playable.openRequest(), startTime: position, timelineOffset: 0, duration: engine.duration)
    }

    func beginExternalPlayback(position: Double, duration: Double, paused: Bool) throws -> UUID {
        guard started, !closed, position.isFinite, duration.isFinite, position >= 0, duration > 0 else { throw BackendError.invalidResource }
        let id = UUID(); externalID = id
        engine.pause(); external = (min(position, duration), duration, paused)
        return id
    }

    func updateExternalPlayback(id: UUID, position: Double, duration: Double, paused: Bool) throws {
        guard started, !closed, externalID == id, position.isFinite, duration.isFinite, position >= 0, duration > 0 else { throw BackendError.invalidResource }
        external = (min(position, duration), duration, paused)
    }

    func resumeLocalPlayback(at position: Double, autoplay: Bool) throws {
        guard started, !closed else { throw BackendError.cancelled }
        externalID = nil; external = nil
        try seek(to: position)
        if autoplay { try play() } else { try pause() }
    }

    func setPresentationSuspended(_ suspended: Bool) -> Bool {
        self.suspended = suspended
        return true
    }

    func close() {
        guard !closed else { return }
        let s = playbackSnapshot()
        saveProgress(position: s.position, duration: s.duration)
        shutdown()
    }

    private func shutdown() {
        guard !closed else { return }
        finalSnapshot = playbackSnapshot()
        closed = true; started = false
        cancellation.cancel(); loop?.cancel(); loop = nil
        if let activity = backgroundActivity {
            backgroundActivity = nil
            ProcessInfo.processInfo.endActivity(activity)
        }
        engine.close()
    }
}

/// Per-file resume positions for quick-open windows: a small JSON file, never the library database.
/// Keys are standardized file paths; finished or barely started files are removed. At most 1000 entries.
final class QuickProgressStore: @unchecked Sendable {
    static let shared = QuickProgressStore()

    private struct Entry: Codable { var position: Double; var duration: Double; var updated: Date }
    private let lock = NSLock()
    private var entries: [Int64: [String: Entry]] = [:]
    private var deletedProfiles = Set<Int64>()
    private let file: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/FreeFuse/QuickPlayer/progress.json")

    private func progressFile(_ profileID: Int64) -> URL {
        if profileID == LibraryProfile.defaultID { return file }
        return file.deletingLastPathComponent().appendingPathComponent("progress-\(profileID).json")
    }

    private func load(_ profileID: Int64) -> [String: Entry] {
        if let entries = entries[profileID] { return entries }
        let decoded = (try? Data(contentsOf: progressFile(profileID))).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        entries[profileID] = decoded
        return decoded
    }

    private static func key(_ url: URL) -> String { url.standardizedFileURL.path }

    /// Where to resume, or nil to start from the beginning.
    func position(for url: URL, profileID: Int64 = ProfilePreferences.currentID) -> Double? {
        guard url.isFileURL else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard !deletedProfiles.contains(profileID) else { return nil }
        return load(profileID)[Self.key(url)]?.position
    }

    func update(_ url: URL, position: Double, duration: Double, profileID: Int64) {
        guard url.isFileURL, position.isFinite, duration.isFinite, duration > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        guard !deletedProfiles.contains(profileID) else { return }
        var all = load(profileID)
        let key = Self.key(url)
        let remaining = duration - position
        // Like the library: under 5 s is "not started", the last 5% (or 10 s) counts as finished.
        if position < 5 || remaining < max(10, duration * 0.05) {
            guard all.removeValue(forKey: key) != nil else { return }
        } else {
            all[key] = Entry(position: position, duration: duration, updated: Date())
            if all.count > 1000 {
                for old in all.sorted(by: { $0.value.updated < $1.value.updated }).prefix(all.count - 1000) { all[old.key] = nil }
            }
        }
        entries[profileID] = all
        let file = progressFile(profileID)
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(all) { try? data.write(to: file, options: .atomic) }
    }

    func removeProfile(_ id: Int64) {
        guard id != LibraryProfile.defaultID else { return }
        lock.lock(); defer { lock.unlock() }
        deletedProfiles.insert(id)
        entries[id] = nil
        try? FileManager.default.removeItem(at: progressFile(id))
    }
}
