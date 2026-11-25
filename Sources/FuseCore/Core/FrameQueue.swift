import Foundation

/// Bounded, serial-aware queue between a decoder thread and a consumer.
public final class FrameQueue<T>: @unchecked Sendable {
    public enum Item { case frame(T), eof }
    private var items: [(Item, Int)] = []
    private let cond = NSCondition()
    public let capacity: Int
    private var aborted = false
    private var _serial = 0
    private var _eofReached = false
    private var readableHandler: (() -> Void)?

    /// Called outside the queue lock when an empty queue becomes readable. Consumers must schedule their own work.
    public func setReadableHandler(_ handler: (() -> Void)?) {
        cond.lock(); readableHandler = handler; let ready = !items.isEmpty; cond.unlock()
        if ready { handler?() }
    }

    public var serial: Int { cond.lock(); defer { cond.unlock() }; return _serial }

    public var eofReached: Bool { cond.lock(); defer { cond.unlock() }; return _eofReached }

    public init(capacity: Int) { self.capacity = capacity }

    public var count: Int { cond.lock(); defer { cond.unlock() }; return items.count }

    /// A seek must ignore the complete snapshot of a previous serial, including a queued EOF.
    func preroll(minimumSerial: Int) -> (frame: T?, count: Int, eof: Bool) {
        cond.lock(); defer { cond.unlock() }
        guard _serial >= minimumSerial else { return (nil, 0, false) }
        switch items.first?.0 {
        case .frame(let frame): return (frame, items.count, false)
        case .eof: return (nil, 0, true)
        case nil: return (nil, 0, _eofReached)
        }
    }

    /// Blocks while full. Returns false if the frame was discarded (abort / _serial changed).
    @discardableResult
    public func put(_ f: T, serial s: Int) -> Bool {
        cond.lock()
        while items.count >= capacity && !aborted && s == _serial { cond.wait(until: Date().addingTimeInterval(0.05)) }
        guard !aborted, s == _serial else { cond.unlock(); return false }
        let notify = items.isEmpty ? readableHandler : nil
        items.append((.frame(f), s)); cond.broadcast(); cond.unlock()
        notify?(); return true
    }

    public func putEOF(serial s: Int) {
        cond.lock()
        let notify = s == _serial && items.isEmpty ? readableHandler : nil
        if s == _serial { items.append((.eof, s)) }; cond.broadcast(); cond.unlock()
        notify?()
    }

    public func flush(serial s: Int) {
        cond.lock(); items.removeAll(); _serial = s; _eofReached = false; cond.broadcast(); cond.unlock()
    }

    public func abort() { cond.lock(); aborted = true; cond.broadcast(); cond.unlock() }

    /// Non-blocking peek at the head frame.
    public func peek() -> T? {
        cond.lock(); defer { cond.unlock() }
        if let (it, _) = items.first, case .frame(let f) = it { return f }
        return nil
    }
    public func peek(at i: Int) -> T? {
        cond.lock(); defer { cond.unlock() }
        guard i < items.count, case .frame(let f) = items[i].0 else { return nil }
        return f
    }

    public var headIsEOF: Bool {
        cond.lock(); defer { cond.unlock() }
        if let (it, _) = items.first, case .eof = it { return true }
        return false
    }

    /// Non-blocking pop.
    public func pop() -> Item? {
        cond.lock(); defer { cond.unlock() }
        guard !items.isEmpty else { return nil }
        let (it, _) = items.removeFirst()
        if case .eof = it { _eofReached = true }
        cond.broadcast(); return it
    }

    /// Blocking pop with timeout.
    public func get(timeout: TimeInterval) -> Item? {
        cond.lock(); defer { cond.unlock() }
        let d = Date().addingTimeInterval(timeout)
        while items.isEmpty && !aborted { if !cond.wait(until: d) { return nil } }
        guard !items.isEmpty else { return nil }
        let (it, _) = items.removeFirst()
        if case .eof = it { _eofReached = true }
        cond.broadcast(); return it
    }
}
