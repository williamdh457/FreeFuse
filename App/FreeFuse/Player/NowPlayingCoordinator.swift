import AppKit
import Foundation
import FuseCore
import MediaPlayer

@MainActor
final class SystemMediaPlayerSink: NowPlayingInfoSink {
    private var cachedArtworkKey: String?
    private weak var cachedArtworkImage: CGImage?
    private var cachedMPArtwork: MPMediaItemArtwork?

    func publish(metadata: NowPlayingMetadata?, playbackState: NowPlayingPlaybackState) {
        let center = MPNowPlayingInfoCenter.default()
        guard let metadata else {
            cachedArtworkKey = nil
            cachedArtworkImage = nil
            cachedMPArtwork = nil
            center.nowPlayingInfo = nil
            center.playbackState = mapState(playbackState)
            return
        }

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: metadata.title,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, metadata.elapsedTime),
            MPNowPlayingInfoPropertyPlaybackRate: metadata.isPlaying ? metadata.playbackRate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: metadata.defaultPlaybackRate,
            MPNowPlayingInfoPropertyMediaType: NSNumber(value: mediaTypeValue(for: metadata))
        ]

        if let artist = metadata.artist, !artist.isEmpty {
            info[MPMediaItemPropertyArtist] = artist
        }
        if let albumTitle = metadata.albumTitle, !albumTitle.isEmpty {
            info[MPMediaItemPropertyAlbumTitle] = albumTitle
        }
        if metadata.duration.isFinite, metadata.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = metadata.duration
        }
        if let artwork = resolveArtwork(for: metadata) {
            info[MPMediaItemPropertyArtwork] = artwork
        }

        center.nowPlayingInfo = info
        center.playbackState = mapState(playbackState)
    }

    private func mediaTypeValue(for metadata: NowPlayingMetadata) -> UInt {
        switch metadata.mediaType {
        case .music:
            return MPNowPlayingInfoMediaType.audio.rawValue
        case .video:
            return MPNowPlayingInfoMediaType.video.rawValue
        }
    }

    private func mapState(_ state: NowPlayingPlaybackState) -> MPNowPlayingPlaybackState {
        switch state {
        case .unknown: return .unknown
        case .stopped: return .stopped
        case .paused: return .paused
        case .playing: return .playing
        }
    }

    private func resolveArtwork(for metadata: NowPlayingMetadata) -> MPMediaItemArtwork? {
        guard let cgImage = metadata.artworkImage else {
            cachedArtworkKey = nil
            cachedArtworkImage = nil
            cachedMPArtwork = nil
            return nil
        }
        if cachedArtworkImage === cgImage,
           cachedArtworkKey == metadata.artworkKey,
           let cachedMPArtwork {
            return cachedMPArtwork
        }
        let bounds = NSSize(width: cgImage.width, height: cgImage.height)
        let artwork = MPMediaItemArtwork(boundsSize: bounds) { _ in
            NSImage(cgImage: cgImage, size: bounds)
        }
        cachedArtworkImage = cgImage
        cachedArtworkKey = metadata.artworkKey
        cachedMPArtwork = artwork
        return artwork
    }
}

@MainActor
final class SystemRemoteCommandSource: RemoteCommandSource {
    private struct CapabilitySnapshot {
        var hasActiveSession = false
        var canSeek = false
        var canGoNext = false
        var canGoPrevious = false
        var canChangeRate = false
        var targetID: ObjectIdentifier?
        var generation: UInt64 = 0
    }

    var onCommand: ((NowPlayingRemoteCommand) -> NowPlayingCommandResult)?
    var currentTargetID: (() -> ObjectIdentifier?)?

    private let snapshotLock = NSLock()
    nonisolated(unsafe) private var snapshot = CapabilitySnapshot()
    nonisolated(unsafe) private var registrations: [(command: MPRemoteCommand, token: Any)] = []

    init() {
        let center = MPRemoteCommandCenter.shared()

        register(center.playCommand) { [weak self] _ in
            self?.enqueueCommand(.play) { $0.hasActiveSession } ?? .noActionableNowPlayingItem
        }
        register(center.pauseCommand) { [weak self] _ in
            self?.enqueueCommand(.pause) { $0.hasActiveSession } ?? .noActionableNowPlayingItem
        }
        register(center.togglePlayPauseCommand) { [weak self] _ in
            self?.enqueueCommand(.togglePlayPause) { $0.hasActiveSession } ?? .noActionableNowPlayingItem
        }
        register(center.stopCommand) { [weak self] _ in
            self?.enqueueCommand(.stop) { $0.hasActiveSession } ?? .noActionableNowPlayingItem
        }
        register(center.nextTrackCommand) { [weak self] _ in
            self?.enqueueCommand(.nextTrack) { $0.hasActiveSession && $0.canGoNext } ?? .noActionableNowPlayingItem
        }
        register(center.previousTrackCommand) { [weak self] _ in
            self?.enqueueCommand(.previousTrack) { $0.hasActiveSession && ($0.canGoPrevious || $0.canSeek) } ?? .noActionableNowPlayingItem
        }
        register(center.skipForwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            return self?.enqueueCommand(.skipForward(interval: interval)) { $0.hasActiveSession && $0.canSeek } ?? .noActionableNowPlayingItem
        }
        register(center.skipBackwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 10
            return self?.enqueueCommand(.skipBackward(interval: interval)) { $0.hasActiveSession && $0.canSeek } ?? .noActionableNowPlayingItem
        }
        register(center.changePlaybackPositionCommand) { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent,
                  posEvent.positionTime.isFinite else { return .commandFailed }
            return self?.enqueueCommand(.changePlaybackPosition(position: posEvent.positionTime)) {
                $0.hasActiveSession && $0.canSeek
            } ?? .noActionableNowPlayingItem
        }
        register(center.changePlaybackRateCommand) { [weak self] event in
            guard let rateEvent = event as? MPChangePlaybackRateCommandEvent,
                  rateEvent.playbackRate.isFinite, rateEvent.playbackRate > 0 else { return .commandFailed }
            return self?.enqueueCommand(.changePlaybackRate(rate: Double(rateEvent.playbackRate))) {
                $0.hasActiveSession && $0.canChangeRate
            } ?? .noActionableNowPlayingItem
        }
    }

    deinit {
        for entry in registrations {
            entry.command.removeTarget(entry.token)
        }
    }

    func setCommandTarget(_ target: ObjectIdentifier?) {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        guard snapshot.targetID != target else { return }
        snapshot = CapabilitySnapshot(targetID: target, generation: snapshot.generation &+ 1)
    }

    func configureCapabilities(
        hasActiveSession: Bool,
        canSeek: Bool,
        canGoNext: Bool,
        canGoPrevious: Bool,
        skipForwardInterval: Double,
        skipBackwardInterval: Double,
        supportedRates: [Double]
    ) {
        snapshotLock.lock()
        snapshot.hasActiveSession = hasActiveSession
        snapshot.canSeek = canSeek
        snapshot.canGoNext = canGoNext
        snapshot.canGoPrevious = canGoPrevious
        snapshot.canChangeRate = supportedRates.count > 1
        snapshotLock.unlock()

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = hasActiveSession
        center.pauseCommand.isEnabled = hasActiveSession
        center.togglePlayPauseCommand.isEnabled = hasActiveSession
        center.stopCommand.isEnabled = hasActiveSession
        center.nextTrackCommand.isEnabled = hasActiveSession && canGoNext
        center.previousTrackCommand.isEnabled = hasActiveSession && (canGoPrevious || canSeek)
        center.skipForwardCommand.isEnabled = hasActiveSession && canSeek
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: max(1, skipForwardInterval))]
        center.skipBackwardCommand.isEnabled = hasActiveSession && canSeek
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: max(1, skipBackwardInterval))]
        center.changePlaybackPositionCommand.isEnabled = hasActiveSession && canSeek
        center.changePlaybackRateCommand.isEnabled = hasActiveSession && supportedRates.count > 1
        center.changePlaybackRateCommand.supportedPlaybackRates = supportedRates.map { NSNumber(value: $0) }
    }

    private func register(_ command: MPRemoteCommand, handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        let token = command.addTarget(handler: handler)
        registrations.append((command, token))
    }

    nonisolated private func enqueueCommand(
        _ command: NowPlayingRemoteCommand,
        allowed: (CapabilitySnapshot) -> Bool
    ) -> MPRemoteCommandHandlerStatus {
        snapshotLock.lock()
        let current = snapshot
        snapshotLock.unlock()
        guard let targetID = current.targetID, allowed(current) else { return .noActionableNowPlayingItem }
        if Thread.isMainThread {
            return MainActor.assumeIsolated {
                dispatchAcceptedCommand(command, targetID: targetID, generation: current.generation)
            }
        }
        Task { @MainActor [weak self] in
            _ = self?.dispatchAcceptedCommand(command, targetID: targetID, generation: current.generation)
        }
        return .success
    }

    private func dispatchAcceptedCommand(
        _ command: NowPlayingRemoteCommand,
        targetID: ObjectIdentifier,
        generation: UInt64
    ) -> MPRemoteCommandHandlerStatus {
        snapshotLock.lock()
        let sameSession = snapshot.hasActiveSession && snapshot.generation == generation
        snapshotLock.unlock()
        guard sameSession, currentTargetID?() == targetID else { return .noActionableNowPlayingItem }
        switch onCommand?(command) {
        case .success: return .success
        case .commandFailed: return .commandFailed
        case .noActionableItem, nil: return .noActionableNowPlayingItem
        }
    }
}

@MainActor
final class NowPlayingCoordinator {
    static let shared = NowPlayingCoordinator()

    let center: NowPlayingCenter

    private init() {
        let commandSource = SystemRemoteCommandSource()
        let center = NowPlayingCenter(
            infoSink: SystemMediaPlayerSink(),
            commandSource: commandSource
        )
        commandSource.currentTargetID = { [weak center] in center?.activeTargetID }
        self.center = center
    }

    func activate(_ target: any NowPlayingControllable) {
        center.activate(target)
    }

    func update(from target: any NowPlayingControllable, force: Bool = false) {
        center.update(from: target, force: force)
    }

    func deactivate(_ target: any NowPlayingControllable) {
        center.deactivate(target, fallback: fallbackTarget(excluding: target))
    }

    /// Resolves another live player window without ever triggering `AppModel.shared` lazy initialization.
    func fallbackTarget(excluding excluded: any NowPlayingControllable) -> (any NowPlayingControllable)? {
        let keyWindow = NSApp.keyWindow
        var candidates: [(window: NSWindow, target: any NowPlayingControllable)] = []

        if let libraryPlayer = AppModel.loaded?.player {
            candidates.append((libraryPlayer.window, libraryPlayer))
        }
        for quickPlayer in QuickPlayback.shared.players {
            candidates.append((quickPlayer.window, quickPlayer))
        }
        if let music = QuickPlayback.shared.music {
            candidates.append((music.window, music))
        }

        let valid = candidates.filter {
            $0.target.nowPlayingID != excluded.nowPlayingID && $0.target.isNowPlayingValid
        }
        if let keyMatch = valid.first(where: { $0.window === keyWindow }) {
            return keyMatch.target
        }
        if let playingMatch = valid.first(where: { $0.target.makeNowPlayingMetadata()?.isPlaying == true }) {
            return playingMatch.target
        }
        return valid.last?.target
    }
}
