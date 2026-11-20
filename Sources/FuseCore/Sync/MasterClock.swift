import AVFoundation
import CoreMedia

/// Single playback clock, backed by AVSampleBufferRenderSynchronizer (audio device clock when an audio
/// renderer is attached, host clock otherwise). All renderers align to it.
public final class MasterClock: @unchecked Sendable {
    public let synchronizer = AVSampleBufferRenderSynchronizer()
    public private(set) var rate: Float = 0
    public private(set) var playbackRate: Float = 1

    public init() { synchronizer.delaysRateChangeUntilHasSufficientMediaData = false }

    public var time: Double {
        let t = synchronizer.currentTime()
        return t.isValid ? t.seconds : 0
    }

    public func setTime(_ seconds: Double, running: Bool) {
        rate = running ? playbackRate : 0
        synchronizer.setRate(rate, time: CMTime(seconds: seconds, preferredTimescale: 90000))
    }

    public func pause() { rate = 0; synchronizer.rate = 0 }
    public func resume() { rate = playbackRate; synchronizer.rate = rate }
    public func setPlaybackRate(_ r: Float) {
        playbackRate = r
        if rate != 0 { rate = r; synchronizer.rate = r }
    }
    public var isRunning: Bool { rate != 0 }
}
