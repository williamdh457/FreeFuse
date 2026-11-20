import Foundation

public enum SegmentSkipMode: Sendable, Equatable { case off, button, autoDelay, autoInstant }

/// Per-playback skip state. Time is supplied by the host's monotonic clock. Pauses/buffering freeze
/// the delay; cancellation/manual/automatic skips survive seeks until a new item resets the policy.
public struct SegmentSkipPolicy: Sendable {
    public enum Decision: Sendable, Equatable { case hidden, offer(remaining: Double?), skip }
    private var skipped = Set<MediaSegment>()
    private var dismissed = Set<MediaSegment>()
    private var current: MediaSegment?
    private var mode: SegmentSkipMode?
    private var remaining: Double = 5
    private var lastTime: Double?
    private var wasPlaying = false
    public init() {}
    public func isDismissed(_ segment: MediaSegment) -> Bool { dismissed.contains(segment) }
    public mutating func markSkipped(_ segment: MediaSegment) { skipped.insert(segment) }
    public mutating func dismiss(_ segment: MediaSegment) { dismissed.insert(segment); skipped.insert(segment) }

    public mutating func update(_ segment: MediaSegment?, mode: SegmentSkipMode, playing: Bool, now: Double) -> Decision {
        guard now.isFinite else { return .hidden }
        defer { lastTime = now; wasPlaying = playing }
        guard let segment, mode != .off, segment.start.isFinite, segment.end.isFinite,
              segment.start >= 0, segment.end > segment.start, !dismissed.contains(segment) else {
            current = nil; self.mode = nil; lastTime = nil; remaining = 5
            return .hidden
        }
        if current != segment || self.mode != mode {
            current = segment; self.mode = mode; remaining = 5; lastTime = nil
        }
        guard !skipped.contains(segment), segment.kind != .commercial else { return .offer(remaining: nil) }
        switch mode {
        case .off: return .hidden
        case .button: return .offer(remaining: nil)
        case .autoInstant:
            if playing { skipped.insert(segment); return .skip }
            return .offer(remaining: nil)
        case .autoDelay:
            if playing, wasPlaying, let lastTime { remaining = max(0, remaining - max(0, now - lastTime)) }
            if remaining <= 0, playing { skipped.insert(segment); return .skip }
            return .offer(remaining: remaining)
        }
    }
}
