import CFFmpeg
import Foundation

/// Thread-safe packet queue with serial numbers (bumped on flush/seek) so consumers can drop stale data.
public final class PacketQueue: @unchecked Sendable {
    public enum Item {
        case packet(Packet, serial: Int)
        case flush(serial: Int)   // decoder must flush buffers
        case eof(serial: Int)
    }

    private var items: [Item] = []
    private var head = 0
    private let cond = NSCondition()
    private var _serial = 0
    private var _bytes = 0
    private var _durationTS: Int64 = 0
    private var _dequeuedBytes: Int64 = 0
    private var aborted = false
    public let timeBase: AVRational
    /// Called (on the flushing thread) with the new _serial, so blocked downstream producers can be released.
    private var flushHandler: ((Int) -> Void)?
    public var onFlush: ((Int) -> Void)? {
        get { cond.lock(); defer { cond.unlock() }; return flushHandler }
        set { cond.lock(); flushHandler = newValue; cond.unlock() }
    }

    public var serial: Int { cond.lock(); defer { cond.unlock() }; return _serial }

    public var bytes: Int { cond.lock(); defer { cond.unlock() }; return _bytes }

    public var durationTS: Int64 { cond.lock(); defer { cond.unlock() }; return _durationTS }

    /// Monotonically increasing total payload bytes consumed via `get(timeout:)`; preserved across `flush()` / seeks.
    public var dequeuedBytes: Int64 { cond.lock(); defer { cond.unlock() }; return _dequeuedBytes }

    public init(timeBase: AVRational) { self.timeBase = timeBase }

    public var count: Int { cond.lock(); defer { cond.unlock() }; return items.count - head }
    public var bufferedSeconds: Double { cond.lock(); defer { cond.unlock() }; return Double(_durationTS) * timeBase.double }

    /// Buffered duration with PTS/DTS span fallback for containers/codecs (e.g. MPEG-TS/HLS, Opus, ALAC)
    /// where individual AVPackets may carry `duration == 0`.
    public var estimatedBufferedSeconds: Double {
        cond.lock(); defer { cond.unlock() }
        let byDuration = Double(_durationTS) * timeBase.double
        if byDuration > 0 { return byDuration }
        guard head < items.count else { return 0 }
        var firstTS: Int64?
        var lastTS: Int64?
        for i in head..<items.count {
            if case .packet(let p, _) = items[i] {
                let ts = p.ptr.pointee.dts != AV_NOPTS ? p.ptr.pointee.dts : p.ptr.pointee.pts
                if ts != AV_NOPTS {
                    if firstTS == nil { firstTS = ts }
                    lastTS = ts
                }
            }
        }
        if let f = firstTS, let l = lastTS, l > f {
            return Double(l - f) * timeBase.double
        }
        return 0
    }

    public func put(_ p: Packet) {
        cond.lock()
        items.append(.packet(p, serial: _serial))
        _bytes += p.size
        _durationTS += max(0, p.ptr.pointee.duration)
        cond.signal(); cond.unlock()
    }

    public func putEOF() {
        cond.lock(); items.append(.eof(serial: _serial)); cond.signal(); cond.unlock()
    }

    /// Drops everything and bumps _serial; consumer receives a `.flush`.
    public func flush() {
        cond.lock()
        items.removeAll(keepingCapacity: true); head = 0
        _bytes = 0; _durationTS = 0
        _serial += 1
        items.append(.flush(serial: _serial))
        let s = _serial; let handler = flushHandler
        cond.broadcast(); cond.unlock()
        handler?(s)
    }

    public func abort() { cond.lock(); aborted = true; cond.broadcast(); cond.unlock() }
    public func reset() { cond.lock(); aborted = false; cond.unlock() }

    /// Blocks until an item is available, or returns nil on abort / timeout.
    public func get(timeout: TimeInterval? = nil) -> Item? {
        cond.lock(); defer { cond.unlock() }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while head >= items.count && !aborted {
            if let d = deadline { if !cond.wait(until: d) { return nil } } else { cond.wait() }
        }
        if aborted { return nil }
        let it = items[head]; head += 1
        if head > 256 && head * 2 > items.count { items.removeFirst(head); head = 0 }
        if case .packet(let p, _) = it {
            _bytes -= p.size
            _durationTS -= max(0, p.ptr.pointee.duration)
            _dequeuedBytes += Int64(p.size)
        }
        return it
    }
}
