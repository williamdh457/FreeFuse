import Foundation

/// Bridges Swift task cancellation to blocking C/URLSession IO without polling the main thread.
public final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var actions: [@Sendable () -> Void] = []
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    public func onCancel(_ action: @escaping @Sendable () -> Void) {
        lock.lock()
        if cancelled { lock.unlock(); action() } else { actions.append(action); lock.unlock() }
    }
    public func cancel() {
        lock.lock(); guard !cancelled else { lock.unlock(); return }
        cancelled = true; let handlers = actions; actions.removeAll(); lock.unlock()
        handlers.forEach { $0() }
    }
}
