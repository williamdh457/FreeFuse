import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources

public struct BackendPlaybackSnapshot: Sendable, Codable {
    public let state: String
    public let position: Double
    public let duration: Double
    public let decoder: String
    public let hardware: Bool
    public let droppedFrames: Int
    public let videoRouteReason: String
    public let audioRouteReason: String
    public let audioDevice: String
    public let atmosStatus: String
    public let hdrOutputStatus: String
    public let playMethod: String
    public var failureMessage: String? = nil
}

public struct BackendExternalPlaybackRequest: Sendable {
    public let request: PlayerEngine.OpenRequest
    public let startTime: Double
    public let timelineOffset: Double
    public let duration: Double
}

/// A headless session owns driving, resume, persistence, and ordered server reporting.
public actor BackendPlaybackSession {
    public nonisolated let engine = PlayerEngine()
    private let backend: FreeFuseBackend
    private let item: MediaItemRef?
    private let fileID: Int64?
    private let profileID: Int64
    private var playable: PlayableItem
    private let directBinding: ServerBinding?
    private let sessionID = UUID().uuidString
    private var loop: Task<Void, Never>?
    private var countedPlayback = false
    private var registration: Task<Void, Never>?
    private let cancellation = CancellationToken()
    private var closed = false
    private var started = false
    private var finalSnapshot: BackendPlaybackSnapshot?
    private var lastSaved = Date.distantPast
    private var lastReported = Date.distantPast
    private var lastState = ""
    private var webhookPaused: Bool?
    private var transitioning = false
    private var desiredVolume: Float = 1
    private var desiredRate: Float = 1
    private var negotiated: ServerPlaybackSession?
    private var serverContext: BackendServerPlaybackContext?
    private let sourceLocation: (connectionID: UUID, path: String)?
    private var smartDownloadsEvaluated = false
    private var timelineOffset: Double = 0
    private var externalPlayback: (position: Double, duration: Double, paused: Bool)?
    private var externalPlaybackID: UUID?
    private var reportedSessionID: String?
    private var saveTail: Task<Void, Error>?
    private var subtitleFile: URL?
    private var observers: [UUID: AsyncStream<BackendPlaybackSnapshot>.Continuation] = [:]
    private var discInteractiveMenus: Bool

    init(backend: FreeFuseBackend, item: MediaItemRef?, fileID: Int64?, playable: PlayableItem,
         profileID: Int64 = LibraryProfile.defaultID, directBinding: ServerBinding? = nil,
         negotiated: ServerPlaybackSession? = nil, serverContext: BackendServerPlaybackContext? = nil,
         sourceLocation: (connectionID: UUID, path: String)? = nil, discInteractiveMenus: Bool = false) {
        self.backend = backend; self.item = item; self.fileID = fileID; self.playable = playable; self.directBinding = directBinding
        self.profileID = profileID
        self.negotiated = negotiated; self.serverContext = serverContext; self.sourceLocation = sourceLocation
        self.discInteractiveMenus = discInteractiveMenus
        timelineOffset = negotiated?.streamKind == .hls ? (negotiated?.requestedStartTime ?? 0) : 0
    }

    /// Updates whether interactive Blu-ray/DVD menus are enabled when the engine opens the media.
    public func setDiscInteractiveMenus(_ enabled: Bool) {
        discInteractiveMenus = enabled
    }
    deinit {
        loop?.cancel(); cancellation.cancel(); engine.close()
        if let subtitleFile { try? FileManager.default.removeItem(at: subtitleFile) }
        if let negotiated, let serverContext {
            let backend = backend
            Task { try? await backend.stopNegotiatedSession(negotiated, server: serverContext.server) }
        }
        if countedPlayback {
            let backend = backend; let registration = registration
            Task { await registration?.value; await backend.playbackFinished() }
        }
    }

    public func start(headless: Bool = true, muted: Bool = false) async throws {
        guard !started, !closed, !transitioning else { throw BackendError.cancelled }
        transitioning = true; defer { transitioning = false }
        if muted { desiredVolume = 0 }
        do {
            // Open and configure while paused, so initial mute and the selected rate take effect before audio starts.
            do {
                try await openEngine(autoplay: false)
            } catch {
                if case BackendError.cancelled = error { throw error }
                guard !Task.isCancelled, !closed,
                      let offlinePlayable = await backend.offlinePlayableFallback(
                          item: item,
                          fileID: fileID,
                          directBinding: directBinding,
                          sourceLocation: sourceLocation,
                          currentPlayable: playable
                      ) else {
                    throw error
                }
                if let oldRemote = negotiated, let ctx = serverContext {
                    negotiated = nil
                    serverContext = nil
                    Task { [backend] in try? await backend.stopNegotiatedSession(oldRemote, server: ctx.server) }
                }
                timelineOffset = 0
                playable = offlinePlayable
                try await openEngine(autoplay: false)
            }
            try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
            // An explicit embedded stream or -1 must never be replaced by the first external subtitle.
            if serverContext?.options.subtitleStreamIndex == nil, let subtitle = playable.externalSubtitles.first {
                let subItem = ResourceReader.subtitleItem(subtitle, for: playable)
                if let data = try? await ResourceReader.read(subItem, limit: 8 << 20) {
                    try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
                    let folder = backend.cacheGovernance.l3SubtitlesDirectory
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let path = folder.appendingPathComponent(sessionID).appendingPathExtension(subtitle.pathExtension)
                    try data.write(to: path, options: .atomic); subtitleFile = path
                    engine.selectSubtitle(.external(path.path))
                    let governance = backend.cacheGovernance
                    Task { try? await governance.enforceL3Bounds() }
                }
            }
            try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
            // Store the registration task before awaiting it: close/deinit can then balance the exact same registration.
            let backend = backend
            let task = Task { await backend.playbackStarted() }
            registration = task; countedPlayback = true
            await task.value
            try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
            engine.play()
            let initialSave = enqueueSave(event: .start, report: true)
            try await initialSave.value
            try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
            started = true
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    await self.step(headless: headless)
                    do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                }
            }
        } catch {
            // Includes subtitle staging, persistence and cancellation failures, not just engine.open.
            try? await close()
            throw error
        }
    }

    private func openEngine(autoplay: Bool = false) async throws {
        var request = playable.openRequest(); request.options.cancellationToken = cancellation
        request.options.discInteractiveMenus = discInteractiveMenus
        request.options.streamingCache = await backend.currentStreamingCacheConfiguration()
        request.autoplay = false
        if let negotiated, negotiated.requestedStartTime > 0 { request.startTime = negotiated.requestedStartTime }
        if negotiated?.streamKind == .hls {
            request.startTime = 0; request.options.formatHint = "hls"
            request.options.useCachingInput = false; request.options.nestedHTTP = true
        } else if negotiated == nil, ["m3u8", "m3u"].contains(playable.url.pathExtension.lowercased()) {
            request.options.formatHint = "hls"
            request.options.useCachingInput = false
            request.options.nestedHTTP = true
        }
        let immutableRequest = request
        let engine = engine; let cancellation = cancellation
        try await withTaskCancellationHandler {
            try await Task.detached { try engine.open(immutableRequest) }.value
        } onCancel: { cancellation.cancel() }
        try Task.checkCancellation(); guard !closed else { engine.close(); throw BackendError.cancelled }
        if let fileID, let info = engine.info {
            await backend.backfillTechnicalDetails(fileID: fileID, info: info)
        }
        if negotiated?.streamKind != .hls, let options = serverContext?.options {
            if let index = options.audioStreamIndex { engine.selectAudio(index) }
            if let index = options.subtitleStreamIndex, index >= 0 { engine.selectSubtitle(.embedded(index)) }
        }
        engine.setVolume(desiredVolume); engine.setRate(desiredRate)
        if autoplay { engine.play() }
    }

    public func pause() async throws {
        guard started, !closed, !transitioning else { throw BackendError.cancelled }
        engine.pause(); try await enqueueSave(event: .progress, report: true).value
    }
    public func play() async throws {
        guard started, !closed, !transitioning else { throw BackendError.cancelled }
        engine.play(); try await enqueueSave(event: .progress, report: true).value
    }
    public func seek(to seconds: Double) async throws {
        guard seconds.isFinite, seconds >= 0, started, !closed, !transitioning else { throw BackendError.invalidResource }
        guard let old = negotiated, old.requiresReopenForSeek, let context = serverContext else {
            engine.seek(to: seconds); try await enqueueSave(event: .progress, report: true).value; return
        }
        transitioning = true; defer { transitioning = false }
        var options = context.options; options.startTime = min(seconds, max(0, (context.item.duration ?? seconds + 1) - 0.05))
        // Negotiation failure leaves the original stream running. Once replacement starts, failure is terminal.
        let replacement = try await context.server.negotiatePlayback(for: context.item, version: context.version, options: options)
        do {
            try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
            let resume = engine.playbackRequested
            // Renderer volume is capped at1; the remainder may live in the PCM gain filter.
            desiredVolume = (engine.audioOutput?.volume ?? 1) * engine.audioFilters.gain
            desiredRate = engine.clock.playbackRate
            engine.pause()
            let oldStop = enqueueSave(event: .stop, report: true)
            engine.close(); negotiated = replacement; playable = replacement.playable
            timelineOffset = replacement.streamKind == .hls ? replacement.requestedStartTime : 0
            try await openEngine(autoplay: false)
            try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
            if resume { engine.play() }
            // The save tail guarantees old stop precedes new start, with immutable original-timeline snapshots.
            let newStart = enqueueSave(event: .start, report: true)
            try await oldStop.value; try await newStart.value
            try Task.checkCancellation(); guard !closed else { throw BackendError.cancelled }
            try? await backend.stopNegotiatedSession(old, server: context.server)
        } catch {
            try? await backend.stopNegotiatedSession(replacement, server: context.server)
            try? await backend.stopNegotiatedSession(old, server: context.server)
            try? await close()
            throw error
        }
    }
    public func setRate(_ rate: Float) {
        guard !closed, !transitioning, rate.isFinite, rate > 0, rate <= 4 else { return }
        desiredRate = rate; engine.setRate(rate)
    }
    public func setVolume(_ volume: Float) {
        guard !closed, !transitioning, volume.isFinite else { return }
        desiredVolume = min(3, max(0, volume)); engine.setVolume(desiredVolume)
    }
    /// The stream currently opened (changes after a transcode seek replaces it).
    public var currentPlayable: PlayableItem { playable }

    /// A relay consumes the currently negotiated stream. Convert the original movie position to the
    /// stream's timeline, and retain bounded same-origin handling for server-transcoded HLS.
    public func externalPlaybackRequest(at position: Double) throws -> BackendExternalPlaybackRequest {
        guard started, !closed, !transitioning, position.isFinite, position >= 0 else { throw BackendError.invalidResource }
        var request = playable.openRequest()
        if negotiated?.streamKind == .hls || (negotiated == nil && ["m3u8", "m3u"].contains(playable.url.pathExtension.lowercased())) {
            request.options.formatHint = "hls"; request.options.useCachingInput = false; request.options.nestedHTTP = true
        }
        return BackendExternalPlaybackRequest(request: request, startTime: max(0, position - timelineOffset), timelineOffset: timelineOffset,
                                              duration: serverContext?.item.duration ?? engine.duration + timelineOffset)
    }

    public func beginExternalPlayback(position: Double, duration: Double, paused: Bool) throws -> UUID {
        guard started, !closed, !transitioning, position.isFinite, duration.isFinite, position >= 0, duration > 0 else { throw BackendError.invalidResource }
        let id = UUID(); externalPlaybackID = id
        engine.pause(); externalPlayback = (min(position, duration), duration, paused)
        return id
    }

    /// Host-reported output position (e.g. AVPlayer/AirPlay). The paused local decoder must not
    /// overwrite external progress with its old clock, including on stop/window close.
    public func updateExternalPlayback(id: UUID, position: Double, duration: Double, paused: Bool) async throws {
        guard started, !closed, !transitioning, externalPlaybackID == id,
              position.isFinite, duration.isFinite, position >= 0, duration > 0 else { throw BackendError.invalidResource }
        let changed = externalPlayback?.paused != paused
        externalPlayback = (min(position, duration), duration, paused)
        if changed || Date().timeIntervalSince(lastSaved) >= 5 {
            try await enqueueSave(event: .progress, report: changed || Date().timeIntervalSince(lastReported) >= 10).value
        }
    }

    public func resumeLocalPlayback(at position: Double, autoplay: Bool) async throws {
        guard started, !closed, !transitioning else { throw BackendError.cancelled }
        externalPlaybackID = nil // reject in-flight updates from the relay before yielding to persistence
        if externalPlayback != nil { try await enqueueSave(event: .progress, report: true).value }
        guard !closed else { throw BackendError.cancelled }
        externalPlayback = nil
        try await seek(to: position)
        if autoplay { try await play() } else { try await pause() }
    }

    private var cachedSegments: [MediaSegment]?
    /// Server skip markers use the original movie timeline, like snapshot().position and seek(to:).
    public func mediaSegments() async -> [MediaSegment] {
        if let cachedSegments { return cachedSegments }
        var binding = directBinding
        if binding == nil, let fileID { binding = try? await backend.serverBinding(fileID: fileID) }
        let server: (any ServerLibrary)? = if let s = serverContext?.server { s } else if let binding { try? await backend.server(connectionID: binding.connectionID) } else { nil }
        guard let server, let itemID = binding?.itemID ?? serverContext?.item.id ?? playable.itemID else { cachedSegments = []; return [] }
        let list = MediaSegment.sanitized((try? await server.segments(itemID: itemID)) ?? [], duration: serverContext?.item.duration)
        cachedSegments = list
        return list
    }
    /// A server-generated preview for the selected media version, created without opening the media bytes.
    public func makeTimelinePreview() -> ServerTimelinePreview? {
        guard let context = serverContext else { return nil }
        let selectedID = playable.mediaSourceID ?? context.version?.id
        let diskCache: TimelinePreviewDiskCache? = backend.streamingCacheBox.value.mode == .memoryOnly
            ? nil
            : backend.cacheGovernance.timelinePreviewCache
        if let jellyfin = context.server as? JellyfinSource {
            return ServerTimelinePreview(server: jellyfin, itemID: context.item.id, mediaSourceID: selectedID, diskCache: diskCache)
        }
        if let plex = context.server as? PlexSource {
            let version = context.item.versions.first { $0.id == selectedID } ?? context.version
            guard let key = version?.partKey else { return nil }
            let parts = URLComponents(string: key)?.path.split(separator: "/") ?? []
            guard parts.count >= 4, parts[0] == "library", parts[1] == "parts" else { return nil }
            return ServerTimelinePreview(plex: plex, partID: String(parts[2]), diskCache: diskCache)
        }
        return nil
    }

    public var isClosed: Bool { closed }
    public var timelineStart: Double { timelineOffset }

    public func snapshot() -> BackendPlaybackSnapshot {
        if let finalSnapshot { return finalSnapshot }
        let s = engine.stats
        let failure: String?
        if externalPlayback == nil, case .failed(let message) = engine.state { failure = message } else { failure = nil }
        return BackendPlaybackSnapshot(state: externalPlayback.map { $0.paused ? "paused" : "playing" } ?? String(describing: engine.state), position: externalPlayback?.position ?? engine.currentTime + timelineOffset,
            duration: externalPlayback?.duration ?? serverContext?.item.duration ?? engine.duration + timelineOffset,
            decoder: externalPlayback == nil ? s.videoDecoder : "external", hardware: externalPlayback == nil && s.hardwareDecoding, droppedFrames: s.droppedFrames,
            videoRouteReason: externalPlayback == nil ? s.videoRouteReason : "system-player-relay",
            audioRouteReason: externalPlayback == nil ? s.audioRouteReason : "system-player-default-track",
            audioDevice: externalPlayback == nil ? s.audioDevice : "system-managed",
            atmosStatus: externalPlayback == nil ? s.atmosStatus : "system-output-unverified",
            hdrOutputStatus: externalPlayback == nil ? s.hdrOutputStatus : "system-output-unverified",
            playMethod: negotiated?.playMethod.rawValue ?? ServerPlayMethod.directPlay.rawValue, failureMessage: failure)
    }
    public func events() -> AsyncStream<BackendPlaybackSnapshot> {
        let id = UUID()
        return AsyncStream { continuation in
            if closed { if let finalSnapshot { continuation.yield(finalSnapshot) }; continuation.finish(); return }
            observers[id] = continuation; continuation.yield(snapshot())
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }
    private func removeObserver(_ id: UUID) { observers[id] = nil }

    private func step(headless: Bool) async {
        guard !closed, !transitioning else { return }
        if externalPlayback == nil {
            if headless { _ = engine.presenter.frame(for: engine.clock.time) }
            engine.tick()
        }
        let now = Date(); let status = externalPlayback.map { $0.paused ? "paused" : "playing" } ?? String(describing: engine.state)
        let changed = status != lastState
        if changed || now.timeIntervalSince(lastSaved) >= 5 {
            lastState = status
            try? await enqueueSave(event: .progress, report: changed || now.timeIntervalSince(lastReported) >= 10).value
            guard !closed, !transitioning else { return }
            let value = snapshot(); for observer in observers.values { observer.yield(value) }
        }
        if externalPlayback == nil {
            if engine.state == .ended { try? await close() }
            if case .failed = engine.state { try? await close() }
        }
    }

    /// Queue before the first suspension. Every value identifying the stream belongs to this instant,
    /// even if a seek/close runs while a database operation or server request is awaiting completion.
    private func markSmartDownloadsEvaluatedIfNeeded() -> Bool {
        guard !smartDownloadsEvaluated else { return false }
        smartDownloadsEvaluated = true
        return true
    }

    private func enqueueSave(event: PlaybackEvent, report: Bool) -> Task<Void, Error> {
        let position = externalPlayback?.position ?? engine.currentTime + timelineOffset
        let duration = externalPlayback?.duration ?? serverContext?.item.duration ?? engine.duration + timelineOffset
        let capturedSessionID = negotiated?.playSessionID ?? sessionID
        let capturedMethod = negotiated?.playMethod ?? .directPlay
        let capturedMediaSource = negotiated?.playable.mediaSourceID
        let paused = externalPlayback?.paused ?? !engine.isPlaying
        let webhookEvent: WebhookDispatcher.Event?
        switch event {
        case .start:
            webhookPaused = paused
            webhookEvent = .playbackStarted
        case .stop:
            webhookPaused = nil
            webhookEvent = .playbackStopped
        case .progress:
            if let prior = webhookPaused, prior != paused {
                webhookPaused = paused
                webhookEvent = paused ? .playbackPaused : .playbackResumed
            } else {
                webhookEvent = nil
            }
        }
        let title = playable.title ?? ""
        let sourceURL = playable.url
        if event == .start { reportedSessionID = capturedSessionID }
        else if event == .stop, reportedSessionID == capturedSessionID { reportedSessionID = nil }
        lastSaved = Date(); if report { lastReported = Date() }
        let previous = saveTail
        let backend = backend; let item = item; let fileID = fileID; let directBinding = directBinding; let profileID = profileID
        let task = Task {
            // A failed progress save must not suppress a later stop or its cleanup.
            _ = try? await previous?.value
            if let webhookEvent { await backend.emitWebhook(webhookEvent, title: title, sourceURL: sourceURL, position: position) }
            if let item {
                let progressResult = try await backend.store.updatePlaybackProgressWithCompletion(
                    item, position: position, duration: duration, mediaFileID: fileID, profileID: profileID
                )
                if progressResult.reachedThreshold,
                   self.markSmartDownloadsEvaluatedIfNeeded(),
                   case .episode(let epID) = item,
                   let coordinator = await backend.smartDownloads {
                    Task { _ = try? await coordinator.evaluateAfterPlayback(episodeID: epID, isWatched: true, profileID: profileID) }
                }
            }
            guard report, profileID == LibraryProfile.defaultID else { return }
            let binding: ServerBinding?
            if let directBinding { binding = directBinding }
            else if let fileID { binding = try await backend.serverBinding(fileID: fileID) }
            else { binding = nil }
            if let binding {
                try await backend.enqueueReport(connection: binding.connectionID, event: event,
                    report: PlaybackReport(itemID: binding.itemID, mediaSourceID: capturedMediaSource ?? (binding.versionID.isEmpty ? nil : binding.versionID),
                        position: position, duration: duration, isPaused: paused, playSessionID: capturedSessionID, playMethod: capturedMethod))
                try? await backend.flushPlaybackReports()
            }
        }
        saveTail = task
        return task
    }

    public func close() async throws {
        guard !closed else { return }
        // Capture/persist the last timeline before engine.close resets clock state. The save is queued
        // synchronously, so an in-flight start/progress cannot overtake its stop event.
        finalSnapshot = snapshot()
        let stopSave = reportedSessionID == (negotiated?.playSessionID ?? sessionID) ? enqueueSave(event: .stop, report: true) : saveTail
        closed = true; started = false; cancellation.cancel(); loop?.cancel(); loop = nil
        let remote = negotiated; negotiated = nil
        engine.close()
        if let subtitleFile { try? FileManager.default.removeItem(at: subtitleFile); self.subtitleFile = nil }
        for observer in observers.values { if let finalSnapshot { observer.yield(finalSnapshot) }; observer.finish() }; observers.removeAll()
        let unregister = countedPlayback
        countedPlayback = false
        if unregister { await registration?.value; await backend.playbackFinished() }
        var persistenceError: Error?
        do { try await stopSave?.value } catch { persistenceError = error }
        if let remote, let serverContext { try? await backend.stopNegotiatedSession(remote, server: serverContext.server) }
        if let persistenceError { throw persistenceError }
    }
}

extension FreeFuseBackend {
    public func playbackServer(connectionID: UUID, itemID: String, versionID: String? = nil,
                               options: ServerPlaybackOptions = .init(), discInteractiveMenus: Bool = false,
                               startOverride: Double? = nil, profileID owner: Int64? = nil,
                               preferOfflineCopy: Bool? = nil) async throws -> BackendPlaybackSession {
        let profileID: Int64
        if let owner { profileID = owner } else { profileID = try await store.activeProfileID() }
        let wantsOfflineFirst = preferOfflineCopy ?? preferOfflinePlayback
        let ref = try? await libraryItem(connectionID: connectionID, serverItemID: itemID)
        if wantsOfflineFirst, let localSession = try await serverOfflinePlaybackSession(
            connectionID: connectionID, itemID: itemID, versionID: versionID,
            libraryRef: ref, startOverride: startOverride, profileID: profileID
        ) {
            return localSession
        }
        do {
            let server = try await self.server(connectionID: connectionID)
            let item = try await server.item(id: itemID)
            if let versionID, !item.versions.contains(where: { $0.id == versionID }) {
                throw BackendError.notFound
            }
            let version = item.versions.first { $0.id == versionID }
            var policy = options
            if let startOverride { policy.startTime = max(0, startOverride) }
            else if profileID == LibraryProfile.defaultID, policy.startTime == 0, !item.isPlayed { policy.startTime = max(0, item.playbackPosition) }
            else if profileID != LibraryProfile.defaultID, policy.startTime == 0, let ref,
               let state = try await store.playbackState(for: ref, profileID: profileID), !state.isWatched {
                policy.startTime = state.position
            }
            let negotiated = try await server.negotiatePlayback(for: item, version: version, options: policy)
            return BackendPlaybackSession(backend: self, item: profileID == LibraryProfile.defaultID ? nil : ref,
                fileID: nil, playable: negotiated.playable,
                profileID: profileID,
                directBinding: ServerBinding(connectionID: connectionID, itemID: itemID, versionID: versionID ?? negotiated.playable.mediaSourceID ?? ""),
                negotiated: negotiated, serverContext: .init(server: server, item: item, version: version, options: policy),
                discInteractiveMenus: discInteractiveMenus)
        } catch {
            if let localSession = try await serverOfflinePlaybackSession(
                connectionID: connectionID, itemID: itemID, versionID: versionID,
                libraryRef: ref, startOverride: startOverride, profileID: profileID
            ) {
                return localSession
            }
            throw error
        }
    }

    private func serverOfflinePlaybackSession(connectionID: UUID, itemID: String, versionID: String?,
                                              libraryRef: MediaItemRef?, startOverride: Double?, profileID: Int64) async throws -> BackendPlaybackSession? {
        guard let downloads = attachedDownloads,
              let downloaded = await downloads.offlineItem(serverItemID: itemID, versionID: versionID, connectionID: connectionID),
              let localURL = downloaded.localURL,
              FileManager.default.fileExists(atPath: localURL.path) else { return nil }
        var playable = PlayableItem(url: localURL, externalSubtitles: downloaded.downloadedSubtitles, title: downloaded.fileName)
        if let startOverride {
            playable.resumePosition = max(0, startOverride)
        } else if let libraryRef, let state = try await store.playbackState(for: libraryRef, profileID: profileID) {
            playable.resumePosition = state.isWatched ? 0 : state.position
        }
        let binding = ServerBinding(connectionID: connectionID, itemID: itemID, versionID: versionID ?? "")
        return BackendPlaybackSession(backend: self, item: libraryRef, fileID: downloaded.sourceFileID,
                                      playable: playable, profileID: profileID, directBinding: binding)
    }

    func enqueueReport(connection: UUID, event: PlaybackEvent, report: PlaybackReport) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO pending_playback (connectionID, sessionID, event, itemID, versionID, position, duration, paused, playMethod) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                arguments: [connection.uuidString, report.playSessionID, event.rawValue, report.itemID, report.mediaSourceID, report.position, report.duration, report.isPaused, report.playMethod.rawValue])
        }
    }

    public func flushPlaybackReports() async throws {
        guard !flushingReports else { return }; flushingReports = true
        defer { flushingReports = false }
        let rows = try await database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM pending_playback ORDER BY id").map { row in
                PendingReport(id: row["id"], connection: row["connectionID"], event: row["event"],
                    report: PlaybackReport(itemID: row["itemID"], mediaSourceID: row["versionID"], position: row["position"],
                        duration: row["duration"], isPaused: row["paused"], playSessionID: row["sessionID"],
                        playMethod: ServerPlayMethod(rawValue: row["playMethod"]) ?? .directPlay))
            }
        }
        var blocked = Set<String>()
        for row in rows {
            let connection = row.connection
            guard !blocked.contains(connection), let id = UUID(uuidString: connection) else { continue }
            do {
                let server = try await server(connectionID: id)
                let report = row.report
                guard let event = PlaybackEvent(rawValue: row.event) else { throw BackendError.invalidResource }
                try await server.report(event, report)
                let rowID = row.id
                try await database.writer.write { try $0.execute(sql: "DELETE FROM pending_playback WHERE id = ?", arguments: [rowID]) }
            } catch { blocked.insert(connection) }
        }
        try await flushEncoderCleanup()
    }
}

private struct PendingReport: Sendable { let id: Int64; let connection: String; let event: String; let report: PlaybackReport }

struct BackendServerPlaybackContext: Sendable {
    let server: any ServerLibrary
    let item: ServerItem
    let version: ServerMediaVersion?
    let options: ServerPlaybackOptions
}
