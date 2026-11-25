import CoreGraphics
import XCTest
@testable import FuseCore

@MainActor
final class NowPlayingTests: XCTestCase {
    private func makeTestImage(width: Int = 8, height: Int = 8) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(ctx.makeImage())
    }

    func testVideoMovieAndEpisodeMetadataSync() throws {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        var now: TimeInterval = 100
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource, nowProvider: { now })

        let art = try makeTestImage()
        let movieTarget = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(
                mediaType: .video,
                isEpisode: false,
                title: "Inception",
                artist: "2010",
                duration: 8880,
                elapsedTime: 120,
                playbackRate: 1.0,
                isPlaying: true,
                canSeek: true,
                canGoNext: false,
                canGoPrevious: false,
                skipForwardInterval: 15,
                skipBackwardInterval: 10,
                supportedPlaybackRates: [0.5, 1.0, 1.25, 1.5, 2.0],
                artworkImage: art,
                artworkKey: "movie-inception"
            )
        )

        center.activate(movieTarget)
        XCTAssertEqual(sink.publications.last?.state, .playing)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "Inception")
        XCTAssertEqual(sink.publications.last?.metadata?.artist, "2010")
        XCTAssertEqual(sink.publications.last?.metadata?.isEpisode, false)
        XCTAssertTrue(sink.publications.last?.metadata?.artworkImage === art)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, true)
        XCTAssertEqual(cmdSource.lastCapabilities?.skipForwardInterval, 15)
        XCTAssertEqual(cmdSource.lastCapabilities?.canGoNext, false)

        // Switch to an episode
        now += 1
        movieTarget.metadata = NowPlayingMetadata(
            mediaType: .video,
            isEpisode: true,
            title: "Severance",
            artist: "S02E01 · Hello, Ms. Cobel",
            duration: 3200,
            elapsedTime: 0,
            playbackRate: 1.25,
            isPlaying: true,
            canSeek: true,
            canGoNext: true,
            canGoPrevious: true,
            artworkImage: art,
            artworkKey: "ep-s02e01"
        )
        center.update(from: movieTarget, force: true)
        XCTAssertEqual(sink.publications.last?.metadata?.isEpisode, true)
        XCTAssertEqual(sink.publications.last?.metadata?.artist, "S02E01 · Hello, Ms. Cobel")
        XCTAssertEqual(sink.publications.last?.metadata?.playbackRate, 1.25)
        XCTAssertEqual(cmdSource.lastCapabilities?.canGoNext, true)
        XCTAssertEqual(cmdSource.lastCapabilities?.canGoPrevious, true)
    }

    func testMusicMetadataAndThrottlingVsForcePublish() throws {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        var now: TimeInterval = 500
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource, nowProvider: { now })

        let cover = try makeTestImage()
        let music = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(
                mediaType: .music,
                title: "Clair de Lune",
                artist: "Claude Debussy",
                albumTitle: "Suite bergamasque · 1905",
                duration: 300,
                elapsedTime: 10,
                playbackRate: 1.0,
                isPlaying: true,
                canSeek: true,
                canGoNext: true,
                canGoPrevious: false,
                supportedPlaybackRates: [1.0],
                artworkImage: cover,
                artworkKey: "/music/clair.flac"
            )
        )

        center.activate(music)
        let initialPublishes = sink.publications.count
        XCTAssertEqual(sink.publications.last?.metadata?.mediaType, .music)
        XCTAssertEqual(sink.publications.last?.metadata?.albumTitle, "Suite bergamasque · 1905")

        // Normal tick progression within 1s drift must be throttled
        now += 0.2
        music.metadata.elapsedTime = 10.2
        center.update(from: music, force: false)
        XCTAssertEqual(sink.publications.count, initialPublishes)

        now += 0.8
        music.metadata.elapsedTime = 11.0
        center.update(from: music, force: false)
        XCTAssertEqual(sink.publications.count, initialPublishes)

        // Sudden position jump > 1s without force must publish immediately
        music.metadata.elapsedTime = 45.0
        center.update(from: music, force: false)
        XCTAssertEqual(sink.publications.count, initialPublishes + 1)
        XCTAssertEqual(sink.publications.last?.metadata?.elapsedTime, 45.0)

        // force: true must always publish immediately even if elapsedTime barely changed
        music.metadata.elapsedTime = 45.1
        center.update(from: music, force: true)
        XCTAssertEqual(sink.publications.count, initialPublishes + 2)

        // State transition (playing -> paused) must publish immediately even with force: false
        music.metadata.isPlaying = false
        center.update(from: music, force: false)
        XCTAssertEqual(sink.publications.count, initialPublishes + 3)
        XCTAssertEqual(sink.publications.last?.state, .paused)
    }

    func testAllTenRemoteCommandsDriveTargetAndRejectWhenNoActiveSession() {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource)

        // No active session -> all commands return .noActionableItem
        XCTAssertEqual(cmdSource.inject(.play), .noActionableItem)
        XCTAssertEqual(cmdSource.inject(.togglePlayPause), .noActionableItem)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)

        let target = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(
                mediaType: .video,
                title: "Test Video",
                duration: 200,
                elapsedTime: 20,
                playbackRate: 1.0,
                isPlaying: false,
                canSeek: true,
                canGoNext: true,
                canGoPrevious: true,
                supportedPlaybackRates: [0.5, 1.0, 1.5, 2.0]
            )
        )
        center.activate(target)

        XCTAssertEqual(cmdSource.inject(.play), .success)
        XCTAssertTrue(target.metadata.isPlaying)
        XCTAssertEqual(sink.publications.last?.state, .playing)

        XCTAssertEqual(cmdSource.inject(.pause), .success)
        XCTAssertFalse(target.metadata.isPlaying)
        XCTAssertEqual(sink.publications.last?.state, .paused)

        XCTAssertEqual(cmdSource.inject(.togglePlayPause), .success)
        XCTAssertTrue(target.metadata.isPlaying)

        XCTAssertEqual(cmdSource.inject(.skipForward(interval: 15)), .success)
        XCTAssertEqual(target.metadata.elapsedTime, 35)

        XCTAssertEqual(cmdSource.inject(.skipBackward(interval: 10)), .success)
        XCTAssertEqual(target.metadata.elapsedTime, 25)

        XCTAssertEqual(cmdSource.inject(.changePlaybackPosition(position: 90)), .success)
        XCTAssertEqual(target.metadata.elapsedTime, 90)

        XCTAssertEqual(cmdSource.inject(.changePlaybackRate(rate: 1.5)), .success)
        XCTAssertEqual(target.metadata.playbackRate, 1.5)

        XCTAssertEqual(cmdSource.inject(.nextTrack), .success)
        XCTAssertEqual(target.metadata.title, "Test Video #2")

        XCTAssertEqual(cmdSource.inject(.previousTrack), .success)
        XCTAssertEqual(target.metadata.title, "Test Video #1")

        XCTAssertEqual(cmdSource.inject(.stop), .success)
        XCTAssertFalse(target.isNowPlayingValid)
        XCTAssertNil(center.activeTargetID)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(cmdSource.inject(.play), .noActionableItem)
    }

    func testMultiWindowArbitrationNonHijackAndFallbackOnClose() {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource)

        let windowA = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "Window A", duration: 100, elapsedTime: 5, isPlaying: true)
        )
        let windowB = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .music, title: "Window B", duration: 180, elapsedTime: 12, isPlaying: true)
        )

        center.activate(windowA)
        XCTAssertEqual(center.activeTargetID, windowA.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "Window A")

        // Background window B ticking must NOT hijack active Window A
        windowB.metadata.elapsedTime = 20
        center.update(from: windowB, force: false)
        XCTAssertEqual(center.activeTargetID, windowA.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "Window A")

        // Focusing Window B takes over Now Playing
        center.activate(windowB)
        XCTAssertEqual(center.activeTargetID, windowB.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "Window B")

        // Closing Window B falls back to remaining live Window A
        windowB.isNowPlayingValid = false
        center.deactivate(windowB, fallback: windowA)
        XCTAssertEqual(center.activeTargetID, windowA.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "Window A")
        XCTAssertEqual(sink.publications.last?.state, .playing)

        // Closing Window A with no fallback clears Now Playing cleanly to .stopped
        windowA.isNowPlayingValid = false
        center.deactivate(windowA, fallback: nil)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)
    }

    func testInvalidActiveTargetUpdateDispatchActivateClearsOrFallsBack() {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource)

        // 1. No fallback: update(from:force:) after active target becomes invalid clears state to .stopped
        let a1 = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(
                mediaType: .video,
                title: "ErrorMovie1",
                duration: 120,
                elapsedTime: 10,
                isPlaying: true,
                canSeek: true,
                canGoNext: true,
                canGoPrevious: true
            )
        )
        center.activate(a1)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "ErrorMovie1")
        XCTAssertEqual(sink.publications.last?.state, .playing)

        a1.isNowPlayingValid = false
        center.update(from: a1, force: true)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)
        XCTAssertEqual(cmdSource.lastCapabilities?.canSeek, false)
        XCTAssertEqual(cmdSource.lastCapabilities?.canGoNext, false)
        XCTAssertEqual(cmdSource.lastCapabilities?.canGoPrevious, false)

        // 2. No fallback: dispatch(.pause) after active target becomes invalid returns .noActionableItem and clears state
        let a2 = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .music, title: "ErrorTrack2", duration: 200, elapsedTime: 25, isPlaying: true)
        )
        center.activate(a2)
        a2.isNowPlayingValid = false
        XCTAssertEqual(center.dispatch(.pause), .noActionableItem)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)

        // 3. No fallback: activate(invalidActiveTarget) clears state cleanly
        let a3 = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "ErrorMovie3", duration: 90, elapsedTime: 5, isPlaying: true)
        )
        center.activate(a3)
        a3.isNowPlayingValid = false
        center.activate(a3)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)

        // 4. With valid registered fallbacks: prefers playing target over paused target, then clears when none remain
        let pausedFallback = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .music, title: "PausedFallback", duration: 180, elapsedTime: 30, isPlaying: false)
        )
        let playingFallback = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "PlayingFallback", duration: 300, elapsedTime: 40, isPlaying: true)
        )
        let a4 = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "FailingPrimary", duration: 240, elapsedTime: 15, isPlaying: true)
        )
        center.register(pausedFallback)
        center.register(playingFallback)
        center.activate(a4)
        XCTAssertEqual(center.activeTargetID, a4.nowPlayingID)

        a4.isNowPlayingValid = false
        center.update(from: a4, force: true)
        XCTAssertEqual(center.activeTargetID, playingFallback.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "PlayingFallback")
        XCTAssertEqual(sink.publications.last?.state, .playing)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, true)

        playingFallback.isNowPlayingValid = false
        XCTAssertEqual(center.dispatch(.pause), .success)
        XCTAssertEqual(center.activeTargetID, pausedFallback.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "PausedFallback")
        XCTAssertEqual(sink.publications.last?.state, .paused)

        pausedFallback.isNowPlayingValid = false
        center.activate(pausedFallback)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)
    }

    func testDeallocatedActiveTargetDispatchClearsStaleStateAndReturnsNoActionableItem() {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource)

        weak var weakTarget: MockNowPlayingTarget?
        do {
            let transient = MockNowPlayingTarget(
                metadata: NowPlayingMetadata(
                    mediaType: .music,
                    title: "TransientTrack",
                    duration: 210,
                    elapsedTime: 12,
                    isPlaying: true,
                    canSeek: true,
                    canGoNext: true,
                    canGoPrevious: true
                )
            )
            weakTarget = transient
            center.activate(transient)
            XCTAssertEqual(sink.publications.last?.metadata?.title, "TransientTrack")
            XCTAssertEqual(sink.publications.last?.state, .playing)
        }
        XCTAssertNil(weakTarget, "Transient target must be deallocated before dispatch")

        XCTAssertEqual(center.dispatch(.play), .noActionableItem)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)
        XCTAssertEqual(cmdSource.lastCapabilities?.canSeek, false)
        XCTAssertEqual(cmdSource.lastCapabilities?.canGoNext, false)
        XCTAssertEqual(cmdSource.lastCapabilities?.canGoPrevious, false)

        // When a valid registered target remains and active target deallocates, fallback activates cleanly
        let survivor = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "SurvivorVideo", duration: 600, elapsedTime: 50, isPlaying: false)
        )
        center.register(survivor)
        weak var weakSecond: MockNowPlayingTarget?
        do {
            let transient2 = MockNowPlayingTarget(
                metadata: NowPlayingMetadata(mediaType: .video, title: "Transient2", duration: 100, elapsedTime: 5, isPlaying: true)
            )
            weakSecond = transient2
            center.activate(transient2)
        }
        XCTAssertNil(weakSecond)
        XCTAssertEqual(center.dispatch(.play), .success)
        XCTAssertEqual(center.activeTargetID, survivor.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "SurvivorVideo")
        XCTAssertEqual(sink.publications.last?.state, .playing)
    }

    func testFailedCommandInvalidatingTargetClearsOrFallsBack() {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource)

        // 1. No fallback: .commandFailed + !isNowPlayingValid clears stale state immediately
        let failingNoBackup = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(
                mediaType: .video,
                title: "FailDuringCmd",
                duration: 120,
                elapsedTime: 15,
                isPlaying: true,
                canSeek: true
            )
        )
        failingNoBackup.customCommandHandler = { [weak failingNoBackup] _ in
            failingNoBackup?.isNowPlayingValid = false
            return .commandFailed
        }
        center.activate(failingNoBackup)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "FailDuringCmd")
        XCTAssertEqual(sink.publications.last?.state, .playing)

        XCTAssertEqual(center.dispatch(.changePlaybackRate(rate: 2.0)), .commandFailed)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)

        // 2. No fallback: .noActionableItem + !isNowPlayingValid also clears stale state immediately
        let noItemFailing = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .music, title: "FailNoItem", duration: 180, elapsedTime: 20, isPlaying: true)
        )
        noItemFailing.customCommandHandler = { [weak noItemFailing] _ in
            noItemFailing?.isNowPlayingValid = false
            return .noActionableItem
        }
        center.activate(noItemFailing)
        XCTAssertEqual(center.dispatch(.nextTrack), .noActionableItem)
        XCTAssertNil(center.activeTargetID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, false)

        // 3. With valid registered fallback: .commandFailed + !isNowPlayingValid falls back to backup immediately
        let backup = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .music, title: "BackupAfterFail", duration: 240, elapsedTime: 30, isPlaying: false)
        )
        let failingWithBackup = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "FailWithBackup", duration: 300, elapsedTime: 40, isPlaying: true)
        )
        failingWithBackup.customCommandHandler = { [weak failingWithBackup] _ in
            failingWithBackup?.isNowPlayingValid = false
            return .commandFailed
        }
        center.register(backup)
        center.activate(failingWithBackup)
        XCTAssertEqual(center.activeTargetID, failingWithBackup.nowPlayingID)

        XCTAssertEqual(center.dispatch(.play), .commandFailed)
        XCTAssertEqual(center.activeTargetID, backup.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "BackupAfterFail")
        XCTAssertEqual(sink.publications.last?.state, .paused)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, true)
    }

    func testExplicitUnregisteredFallbackRemainsRegisteredAcrossSubsequentActivateAndDeactivate() {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource)

        let windowA = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "WindowA", duration: 100, elapsedTime: 5, isPlaying: true)
        )
        let unregisteredC = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .music, title: "UnregisteredC", duration: 200, elapsedTime: 10, isPlaying: true)
        )
        let windowD = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "WindowD", duration: 300, elapsedTime: 20, isPlaying: true)
        )

        center.activate(windowA)
        windowA.isNowPlayingValid = false
        center.deactivate(windowA, fallback: unregisteredC)
        XCTAssertEqual(center.activeTargetID, unregisteredC.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "UnregisteredC")

        center.activate(windowD)
        XCTAssertEqual(center.activeTargetID, windowD.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "WindowD")

        windowD.isNowPlayingValid = false
        center.deactivate(windowD)
        XCTAssertEqual(center.activeTargetID, unregisteredC.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "UnregisteredC")
        XCTAssertEqual(sink.publications.last?.state, .playing)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, true)
    }

    func testValidTargetReturningNilMetadataClearsStaleInfoPreservingActiveSession() {
        let sink = MockNowPlayingSink()
        let cmdSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: cmdSource)

        let target = MockNowPlayingTarget(
            metadata: NowPlayingMetadata(mediaType: .video, title: "ActiveMovie", duration: 150, elapsedTime: 12, isPlaying: true)
        )
        center.activate(target)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "ActiveMovie")
        XCTAssertEqual(sink.publications.last?.state, .playing)

        // Same active target still valid but metadata becomes nil -> activate must clear stale info while preserving active session
        target.returnsNilMetadata = true
        center.activate(target)
        XCTAssertEqual(center.activeTargetID, target.nowPlayingID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, true)

        // Restore metadata then clear again via update(from:force:)
        target.returnsNilMetadata = false
        center.update(from: target, force: true)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "ActiveMovie")
        XCTAssertEqual(sink.publications.last?.state, .playing)

        target.returnsNilMetadata = true
        center.update(from: target, force: true)
        XCTAssertEqual(center.activeTargetID, target.nowPlayingID)
        XCTAssertNil(sink.publications.last?.metadata)
        XCTAssertEqual(sink.publications.last?.state, .stopped)
        XCTAssertEqual(cmdSource.lastCapabilities?.hasActiveSession, true)
    }

    func testCommandCannotRepublishMetadataAfterItsTargetWasReplaced() {
        let sink = MockNowPlayingSink()
        let commandSource = MockRemoteCommandSource()
        let center = NowPlayingCenter(infoSink: sink, commandSource: commandSource)
        let video = MockNowPlayingTarget(metadata: .init(mediaType: .video, title: "Video"))
        let music = MockNowPlayingTarget(metadata: .init(mediaType: .music, title: "Music"))
        video.customCommandHandler = { [weak center] _ in
            center?.activate(music)
            return .success
        }
        center.activate(video)
        XCTAssertEqual(commandSource.targetID, video.nowPlayingID)

        XCTAssertEqual(commandSource.inject(.stop), .success)
        XCTAssertEqual(center.activeTargetID, music.nowPlayingID)
        XCTAssertEqual(commandSource.targetID, music.nowPlayingID)
        XCTAssertEqual(sink.publications.last?.metadata?.title, "Music")
    }
}

@MainActor
private final class MockNowPlayingSink: NowPlayingInfoSink {
    struct Publication {
        let metadata: NowPlayingMetadata?
        let state: NowPlayingPlaybackState
    }

    var publications: [Publication] = []

    func publish(metadata: NowPlayingMetadata?, playbackState: NowPlayingPlaybackState) {
        publications.append(Publication(metadata: metadata, state: playbackState))
    }
}

@MainActor
private final class MockRemoteCommandSource: RemoteCommandSource {
    struct Capabilities: Equatable {
        let hasActiveSession: Bool
        let canSeek: Bool
        let canGoNext: Bool
        let canGoPrevious: Bool
        let skipForwardInterval: Double
        let skipBackwardInterval: Double
        let supportedRates: [Double]
    }

    var onCommand: ((NowPlayingRemoteCommand) -> NowPlayingCommandResult)?
    var lastCapabilities: Capabilities?
    var targetID: ObjectIdentifier?

    func setCommandTarget(_ target: ObjectIdentifier?) {
        targetID = target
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
        lastCapabilities = Capabilities(
            hasActiveSession: hasActiveSession,
            canSeek: canSeek,
            canGoNext: canGoNext,
            canGoPrevious: canGoPrevious,
            skipForwardInterval: skipForwardInterval,
            skipBackwardInterval: skipBackwardInterval,
            supportedRates: supportedRates
        )
    }

    func inject(_ command: NowPlayingRemoteCommand) -> NowPlayingCommandResult {
        onCommand?(command) ?? .noActionableItem
    }
}

@MainActor
private final class MockNowPlayingTarget: NowPlayingControllable {
    var isNowPlayingValid: Bool
    var returnsNilMetadata = false
    var metadata: NowPlayingMetadata
    var customCommandHandler: ((NowPlayingRemoteCommand) -> NowPlayingCommandResult)?
    private var trackNumber = 1

    init(metadata: NowPlayingMetadata, isValid: Bool = true) {
        self.metadata = metadata
        self.isNowPlayingValid = isValid
    }

    func makeNowPlayingMetadata() -> NowPlayingMetadata? {
        (isNowPlayingValid && !returnsNilMetadata) ? metadata : nil
    }

    func handleNowPlayingCommand(_ command: NowPlayingRemoteCommand) -> NowPlayingCommandResult {
        guard isNowPlayingValid else { return .noActionableItem }
        if let customCommandHandler {
            return customCommandHandler(command)
        }
        switch command {
        case .play:
            metadata.isPlaying = true
            return .success
        case .pause:
            metadata.isPlaying = false
            return .success
        case .togglePlayPause:
            metadata.isPlaying.toggle()
            return .success
        case .stop:
            metadata.isPlaying = false
            isNowPlayingValid = false
            return .success
        case .nextTrack:
            guard metadata.canGoNext else { return .noActionableItem }
            trackNumber += 1
            metadata.title = "Test Video #\(trackNumber)"
            metadata.elapsedTime = 0
            return .success
        case .previousTrack:
            guard metadata.canGoPrevious else { return .noActionableItem }
            trackNumber = max(1, trackNumber - 1)
            metadata.title = "Test Video #\(trackNumber)"
            metadata.elapsedTime = 0
            return .success
        case .skipForward(let interval):
            guard metadata.canSeek else { return .noActionableItem }
            metadata.elapsedTime = min(metadata.duration, metadata.elapsedTime + interval)
            return .success
        case .skipBackward(let interval):
            guard metadata.canSeek else { return .noActionableItem }
            metadata.elapsedTime = max(0, metadata.elapsedTime - interval)
            return .success
        case .changePlaybackPosition(let position):
            guard metadata.canSeek else { return .noActionableItem }
            metadata.elapsedTime = min(metadata.duration, max(0, position))
            return .success
        case .changePlaybackRate(let rate):
            guard rate > 0 else { return .commandFailed }
            metadata.playbackRate = rate
            return .success
        }
    }
}
