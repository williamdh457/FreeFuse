import Foundation

/// Synchronized settings; processing graphs belong to each audio decoder thread.
public final class AudioFilterChain: @unchecked Sendable {
    private let lock = NSLock()
    private var value = AudioProcessingSettings()
    public init() {}
    public var settings: AudioProcessingSettings {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }
    public var gain: Float { get { settings.gain } set { lock.lock(); value.gain = min(3, max(1, newValue)); lock.unlock() } }
    public var centerMixLevel: Double { get { settings.centerMixLevel } set { lock.lock(); value.centerMixLevel = newValue; lock.unlock() } }
    public var lfeMixLevel: Double { get { settings.lfeMixLevel } set { lock.lock(); value.lfeMixLevel = newValue; lock.unlock() } }
    public var limiter: Bool { get { settings.limiter } set { lock.lock(); value.limiter = newValue; lock.unlock() } }
}
