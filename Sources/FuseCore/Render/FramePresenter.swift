import Foundation

/// Picks the video frame that should be on screen for a given clock time; counts late drops.
public final class FramePresenter: @unchecked Sendable {
    private var storedCurrent: VideoFrame?
    private var storedDropped = 0
    private var storedPresented = 0
    private var storedReachedEOF = false
    private var queue: FrameQueue<VideoFrame>?
    private var currentShown = false
    private let lock = NSLock()

    public var current: VideoFrame? { lock.lock(); defer { lock.unlock() }; return storedCurrent }

    public var dropped: Int { lock.lock(); defer { lock.unlock() }; return storedDropped }

    public var presented: Int { lock.lock(); defer { lock.unlock() }; return storedPresented }

    public var reachedEOF: Bool { lock.lock(); defer { lock.unlock() }; return storedReachedEOF }

    public init() {}

    public func attach(_ q: FrameQueue<VideoFrame>?) { lock.lock(); queue = q; storedCurrent = nil; storedReachedEOF = false; storedDropped = 0; storedPresented = 0; lock.unlock() }

    public func reset() { lock.lock(); storedCurrent = nil; storedReachedEOF = false; lock.unlock() }

    /// Returns (frame, changed). `force` shows the next frame regardless of time (paused after seek).
    public func frame(for t: Double, force: Bool = false, tolerance: Double = 0.002) -> (VideoFrame?, Bool) {
        lock.lock(); defer { lock.unlock() }
        guard let q = queue else { return (storedCurrent, false) }
        if let c = storedCurrent, c.serial != q.serial { storedCurrent = nil }
        var changed = false
        while true {
            if q.headIsEOF { _ = q.pop(); storedReachedEOF = true; break }
            guard let head = q.peek() else { break }
            if head.serial != q.serial { _ = q.pop(); continue }
            let due = head.pts <= t + tolerance || (storedCurrent == nil && force)
            guard due else { break }
            // if the following frame is also due, this one is late -> drop it
            if let next = q.peek(at: 1), next.serial == q.serial, next.pts <= t + tolerance, storedCurrent != nil || !force {
                _ = q.pop(); storedDropped += 1; continue
            }
            _ = q.pop()
            storedCurrent = head; changed = true; storedPresented += 1
            if force { break }
        }
        return (storedCurrent, changed)
    }

    /// Advances by a single frame from the decoded queue (used for frame-by-frame stepping while paused).
    public func stepForward() -> VideoFrame? {
        lock.lock(); defer { lock.unlock() }
        guard let q = queue else { return nil }
        while true {
            guard let item = q.pop() else { return nil }
            switch item {
            case .eof:
                storedReachedEOF = true
                return nil
            case .frame(let head):
                if head.serial != q.serial { continue }
                storedCurrent = head
                storedPresented += 1
                return head
            }
        }
    }
}
