import CoreGraphics
import Foundation

public enum NowPlayingMediaType: Sendable, Equatable {
    case video
    case music
}

public enum NowPlayingPlaybackState: Sendable, Equatable {
    case unknown
    case stopped
    case paused
    case playing
}

public struct NowPlayingMetadata: Equatable, @unchecked Sendable {
    public var mediaType: NowPlayingMediaType
    public var isEpisode: Bool
    public var title: String
    /// Subtitle/episode line for video (e.g. "S04E07 · Title" or "2024"), or artist name for music.
    public var artist: String?
    /// Album title (and year) for music, or series title when distinct.
    public var albumTitle: String?
    public var duration: Double
    public var elapsedTime: Double
    public var playbackRate: Double
    public var defaultPlaybackRate: Double
    public var isPlaying: Bool
    public var canSeek: Bool
    public var canGoNext: Bool
    public var canGoPrevious: Bool
    public var skipForwardInterval: Double
    public var skipBackwardInterval: Double
    public var supportedPlaybackRates: [Double]
    public var artworkImage: CGImage?
    public var artworkKey: String?

    public init(
        mediaType: NowPlayingMediaType,
        isEpisode: Bool = false,
        title: String,
        artist: String? = nil,
        albumTitle: String? = nil,
        duration: Double = 0,
        elapsedTime: Double = 0,
        playbackRate: Double = 1.0,
        defaultPlaybackRate: Double = 1.0,
        isPlaying: Bool = false,
        canSeek: Bool = true,
        canGoNext: Bool = false,
        canGoPrevious: Bool = false,
        skipForwardInterval: Double = 10,
        skipBackwardInterval: Double = 10,
        supportedPlaybackRates: [Double] = [1.0],
        artworkImage: CGImage? = nil,
        artworkKey: String? = nil
    ) {
        self.mediaType = mediaType
        self.isEpisode = isEpisode
        self.title = title
        self.artist = artist
        self.albumTitle = albumTitle
        self.duration = duration
        self.elapsedTime = elapsedTime
        self.playbackRate = playbackRate
        self.defaultPlaybackRate = defaultPlaybackRate
        self.isPlaying = isPlaying
        self.canSeek = canSeek
        self.canGoNext = canGoNext
        self.canGoPrevious = canGoPrevious
        self.skipForwardInterval = skipForwardInterval
        self.skipBackwardInterval = skipBackwardInterval
        self.supportedPlaybackRates = supportedPlaybackRates
        self.artworkImage = artworkImage
        self.artworkKey = artworkKey
    }

    public static func == (lhs: NowPlayingMetadata, rhs: NowPlayingMetadata) -> Bool {
        lhs.mediaType == rhs.mediaType
            && lhs.isEpisode == rhs.isEpisode
            && lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.albumTitle == rhs.albumTitle
            && lhs.duration == rhs.duration
            && lhs.elapsedTime == rhs.elapsedTime
            && lhs.playbackRate == rhs.playbackRate
            && lhs.defaultPlaybackRate == rhs.defaultPlaybackRate
            && lhs.isPlaying == rhs.isPlaying
            && lhs.canSeek == rhs.canSeek
            && lhs.canGoNext == rhs.canGoNext
            && lhs.canGoPrevious == rhs.canGoPrevious
            && lhs.skipForwardInterval == rhs.skipForwardInterval
            && lhs.skipBackwardInterval == rhs.skipBackwardInterval
            && lhs.supportedPlaybackRates == rhs.supportedPlaybackRates
            && lhs.artworkKey == rhs.artworkKey
            && lhs.artworkImage === rhs.artworkImage
    }
}

public enum NowPlayingRemoteCommand: Sendable, Equatable {
    case play
    case pause
    case togglePlayPause
    case stop
    case nextTrack
    case previousTrack
    case skipForward(interval: Double)
    case skipBackward(interval: Double)
    case changePlaybackPosition(position: Double)
    case changePlaybackRate(rate: Double)
}

public enum NowPlayingCommandResult: Sendable, Equatable {
    case success
    case noActionableItem
    case commandFailed
}

@MainActor
public protocol NowPlayingControllable: AnyObject {
    var nowPlayingID: ObjectIdentifier { get }
    var isNowPlayingValid: Bool { get }
    func makeNowPlayingMetadata() -> NowPlayingMetadata?
    func handleNowPlayingCommand(_ command: NowPlayingRemoteCommand) -> NowPlayingCommandResult
}

public extension NowPlayingControllable {
    var nowPlayingID: ObjectIdentifier { ObjectIdentifier(self) }
}

@MainActor
public protocol NowPlayingInfoSink: AnyObject {
    func publish(metadata: NowPlayingMetadata?, playbackState: NowPlayingPlaybackState)
}

@MainActor
public protocol RemoteCommandSource: AnyObject {
    var onCommand: ((NowPlayingRemoteCommand) -> NowPlayingCommandResult)? { get set }
    func setCommandTarget(_ target: ObjectIdentifier?)
    func configureCapabilities(
        hasActiveSession: Bool,
        canSeek: Bool,
        canGoNext: Bool,
        canGoPrevious: Bool,
        skipForwardInterval: Double,
        skipBackwardInterval: Double,
        supportedRates: [Double]
    )
}

public extension RemoteCommandSource {
    func setCommandTarget(_ target: ObjectIdentifier?) {}
}

/// Platform-independent Now Playing session coordinator and remote-command dispatcher.
@MainActor
public final class NowPlayingCenter {
    private struct WeakTarget {
        weak var value: (any NowPlayingControllable)?
    }

    private let infoSink: any NowPlayingInfoSink
    private let commandSource: any RemoteCommandSource
    private let nowProvider: () -> TimeInterval

    private weak var activeTarget: (any NowPlayingControllable)? {
        didSet { commandSource.setCommandTarget(activeTarget?.nowPlayingID) }
    }
    private var registeredTargets: [ObjectIdentifier: WeakTarget] = [:]
    private var lastPublishedMetadata: NowPlayingMetadata?
    private var lastPublishedState: NowPlayingPlaybackState = .stopped
    private var lastPublishUptime: TimeInterval = -.infinity
    private var hasActivePublishedSession = false

    public var activeTargetID: ObjectIdentifier? {
        guard let activeTarget, activeTarget.isNowPlayingValid else { return nil }
        return activeTarget.nowPlayingID
    }

    public init(
        infoSink: any NowPlayingInfoSink,
        commandSource: any RemoteCommandSource,
        nowProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.infoSink = infoSink
        self.commandSource = commandSource
        self.nowProvider = nowProvider
        self.commandSource.onCommand = { [weak self] command in
            guard let self else { return .noActionableItem }
            return self.dispatch(command)
        }
        clearPublishedState()
    }

    public func register(_ target: any NowPlayingControllable) {
        pruneInvalidTargets()
        guard target.isNowPlayingValid else { return }
        registeredTargets[target.nowPlayingID] = WeakTarget(value: target)
    }

    public func activate(_ target: any NowPlayingControllable) {
        guard target.isNowPlayingValid else {
            registeredTargets.removeValue(forKey: target.nowPlayingID)
            if activeTarget === target {
                deactivate(target)
            } else {
                pruneInvalidTargets()
            }
            return
        }
        pruneRegisteredTargetsOnly()
        registeredTargets[target.nowPlayingID] = WeakTarget(value: target)
        activeTarget = target
        if let metadata = target.makeNowPlayingMetadata() {
            publish(metadata: metadata, force: true)
        } else {
            clearPublishedInfoPreservingActiveSession()
        }
    }

    public func update(from target: any NowPlayingControllable, force: Bool = false) {
        guard target.isNowPlayingValid else {
            registeredTargets.removeValue(forKey: target.nowPlayingID)
            if activeTarget === target {
                deactivate(target)
            } else {
                pruneInvalidTargets()
            }
            return
        }
        pruneInvalidTargets()
        registeredTargets[target.nowPlayingID] = WeakTarget(value: target)

        if let current = activeTarget {
            guard current === target else {
                // Non-active background windows must never hijack the active Now Playing session.
                return
            }
        } else {
            activeTarget = target
        }

        guard let metadata = target.makeNowPlayingMetadata() else {
            clearPublishedInfoPreservingActiveSession()
            return
        }
        publish(metadata: metadata, force: force)
    }

    public func deactivate(_ target: any NowPlayingControllable, fallback: (any NowPlayingControllable)? = nil) {
        let wasActive = (activeTarget === target)
            || (activeTarget == nil && (hasActivePublishedSession || lastPublishedMetadata != nil || lastPublishedState != .stopped))
            || (activeTarget?.isNowPlayingValid == false)
        registeredTargets.removeValue(forKey: target.nowPlayingID)
        guard wasActive else {
            pruneInvalidTargets()
            return
        }

        activeTarget = nil
        pruneRegisteredTargetsOnly()
        let nextTarget = chooseFallbackTarget(excluding: target.nowPlayingID, preferred: fallback)
        switchActiveTarget(to: nextTarget)
    }

    @discardableResult
    public func dispatch(_ command: NowPlayingRemoteCommand) -> NowPlayingCommandResult {
        pruneInvalidTargets()
        guard let target = activeTarget, target.isNowPlayingValid else {
            if activeTarget != nil || hasActivePublishedSession || lastPublishedMetadata != nil || lastPublishedState != .stopped {
                activeTarget = nil
                clearPublishedState()
            }
            return .noActionableItem
        }

        let result = target.handleNowPlayingCommand(command)
        // A command such as Stop can close its window and select another player before it returns.
        guard activeTarget === target else { return result }
        if !target.isNowPlayingValid {
            deactivate(target)
            return result
        }
        if result == .success {
            if let meta = target.makeNowPlayingMetadata() {
                publish(metadata: meta, force: true)
            } else if command == .stop {
                clearPublishedState()
            } else {
                clearPublishedInfoPreservingActiveSession()
            }
        }
        return result
    }

    // MARK: - Private Helpers

    private func pruneRegisteredTargetsOnly() {
        registeredTargets = registeredTargets.filter { _, holder in
            guard let target = holder.value else { return false }
            return target.isNowPlayingValid
        }
    }

    private func chooseFallbackTarget(
        excluding excludedID: ObjectIdentifier? = nil,
        preferred: (any NowPlayingControllable)? = nil
    ) -> (any NowPlayingControllable)? {
        if let preferred, preferred.nowPlayingID != excludedID, preferred.isNowPlayingValid {
            return preferred
        }
        let candidates = registeredTargets.values.compactMap(\.value).filter {
            $0.nowPlayingID != excludedID && $0.isNowPlayingValid
        }
        if let playing = candidates.first(where: { $0.makeNowPlayingMetadata()?.isPlaying == true }) {
            return playing
        }
        return candidates.first
    }

    private func switchActiveTarget(to nextTarget: (any NowPlayingControllable)?) {
        if let nextTarget {
            registeredTargets[nextTarget.nowPlayingID] = WeakTarget(value: nextTarget)
            activeTarget = nextTarget
            if let meta = nextTarget.makeNowPlayingMetadata() {
                publish(metadata: meta, force: true)
            } else {
                clearPublishedInfoPreservingActiveSession()
            }
        } else {
            activeTarget = nil
            clearPublishedState()
        }
    }

    private func pruneInvalidTargets() {
        pruneRegisteredTargetsOnly()
        let activeLost: Bool = {
            if let active = activeTarget {
                return !active.isNowPlayingValid
            }
            return hasActivePublishedSession || lastPublishedMetadata != nil || lastPublishedState != .stopped
        }()
        guard activeLost else { return }
        activeTarget = nil
        let nextTarget = chooseFallbackTarget()
        switchActiveTarget(to: nextTarget)
    }

    private func publish(metadata: NowPlayingMetadata, force: Bool) {
        let newState: NowPlayingPlaybackState = metadata.isPlaying ? .playing : .paused
        let now = nowProvider()

        if !force, let last = lastPublishedMetadata, lastPublishedState == newState, Self.materiallyMatches(last, metadata) {
            let dt = max(0, now - lastPublishUptime)
            let predictedElapsed = last.isPlaying ? (last.elapsedTime + dt * last.playbackRate) : last.elapsedTime
            if abs(metadata.elapsedTime - predictedElapsed) <= 1.0 {
                return
            }
        }

        lastPublishedMetadata = metadata
        lastPublishedState = newState
        lastPublishUptime = now
        hasActivePublishedSession = true
        infoSink.publish(metadata: metadata, playbackState: newState)
        commandSource.configureCapabilities(
            hasActiveSession: true,
            canSeek: metadata.canSeek,
            canGoNext: metadata.canGoNext,
            canGoPrevious: metadata.canGoPrevious,
            skipForwardInterval: metadata.skipForwardInterval,
            skipBackwardInterval: metadata.skipBackwardInterval,
            supportedRates: metadata.supportedPlaybackRates
        )
    }

    private func clearPublishedInfoPreservingActiveSession() {
        lastPublishedMetadata = nil
        lastPublishedState = .stopped
        lastPublishUptime = -.infinity
        hasActivePublishedSession = true
        infoSink.publish(metadata: nil, playbackState: .stopped)
        commandSource.configureCapabilities(
            hasActiveSession: true,
            canSeek: false,
            canGoNext: false,
            canGoPrevious: false,
            skipForwardInterval: 10,
            skipBackwardInterval: 10,
            supportedRates: [1.0]
        )
    }

    private func clearPublishedState() {
        lastPublishedMetadata = nil
        lastPublishedState = .stopped
        lastPublishUptime = -.infinity
        hasActivePublishedSession = false
        infoSink.publish(metadata: nil, playbackState: .stopped)
        commandSource.configureCapabilities(
            hasActiveSession: false,
            canSeek: false,
            canGoNext: false,
            canGoPrevious: false,
            skipForwardInterval: 10,
            skipBackwardInterval: 10,
            supportedRates: [1.0]
        )
    }

    private static func materiallyMatches(_ lhs: NowPlayingMetadata, _ rhs: NowPlayingMetadata) -> Bool {
        lhs.mediaType == rhs.mediaType
            && lhs.isEpisode == rhs.isEpisode
            && lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.albumTitle == rhs.albumTitle
            && abs(lhs.duration - rhs.duration) <= 0.25
            && abs(lhs.playbackRate - rhs.playbackRate) <= 0.001
            && abs(lhs.defaultPlaybackRate - rhs.defaultPlaybackRate) <= 0.001
            && lhs.isPlaying == rhs.isPlaying
            && lhs.canSeek == rhs.canSeek
            && lhs.canGoNext == rhs.canGoNext
            && lhs.canGoPrevious == rhs.canGoPrevious
            && abs(lhs.skipForwardInterval - rhs.skipForwardInterval) <= 0.01
            && abs(lhs.skipBackwardInterval - rhs.skipBackwardInterval) <= 0.01
            && lhs.supportedPlaybackRates == rhs.supportedPlaybackRates
            && lhs.artworkKey == rhs.artworkKey
            && lhs.artworkImage === rhs.artworkImage
    }
}
