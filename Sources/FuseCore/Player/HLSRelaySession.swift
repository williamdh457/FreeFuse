import Foundation

/// Owns a single local HLS relay. Preparation is cancellable and stale preparations clean up their
/// own files; stopping never deletes a segment while the transmuxing writer is still using it.
public final class HLSRelaySession: @unchecked Sendable {
    public let transmuxer: HLSTransmuxer
    public let server: LocalHLSServer
    public let directory: URL
    public let url: URL
    /// Receiver offset from the preceding keyframe to the requested source position.
    public let initialPlaybackTime: Double
    private let lock = NSLock()
    private var stopped = false

    private init(transmuxer: HLSTransmuxer, server: LocalHLSServer, directory: URL, url: URL, initialPlaybackTime: Double) {
        self.transmuxer = transmuxer; self.server = server; self.directory = directory; self.url = url
        self.initialPlaybackTime = initialPlaybackTime
    }

    private final class Pending: @unchecked Sendable {
        let token = CancellationToken()
        let lock = NSLock()
        var transmuxer: HLSTransmuxer?
        func set(_ value: HLSTransmuxer) {
            lock.lock(); transmuxer = value; let cancelled = token.isCancelled; lock.unlock()
            if cancelled { value.stop() }
        }
        func cancel() {
            token.cancel(); lock.lock(); let t = transmuxer; lock.unlock(); t?.stop()
        }
    }

    public static func prepare(request: PlayerEngine.OpenRequest, start: Double, host: String) async throws -> HLSRelaySession {
        let pending = Pending()
        let build = Task.detached(priority: .userInitiated) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuseAirPlay-\(UUID().uuidString)")
            var t: HLSTransmuxer?, server: LocalHLSServer?
            var committed = false
            defer { if !committed { dispose(t, server: server, directory: directory) } }
            var options = request.options; options.cancellationToken = pending.token
            guard !pending.token.isCancelled else { throw CancellationError() }
            let transmuxer = try HLSTransmuxer(url: request.url, options: options, start: start, directory: directory)
            t = transmuxer; pending.set(transmuxer)
            guard !pending.token.isCancelled else { throw CancellationError() }
            transmuxer.start()
            let ready = transmuxer.waitForSegments(1, timeout: 30)
            guard !pending.token.isCancelled else { throw CancellationError() }
            if let failure = transmuxer.failure { throw failure }
            guard ready else { throw URLError(.timedOut) }
            let initial = max(0, (start.isFinite ? start : 0) - transmuxer.startTime)
            // A receiver must be able to seek past preroll before the local player hands off.
            guard transmuxer.waitForOutput(seconds: initial + 0.2, timeout: 30) else { throw URLError(.timedOut) }
            guard !pending.token.isCancelled else { throw CancellationError() }
            if let failure = transmuxer.failure { throw failure }
            let service = try LocalHLSServer(directory: directory, loopbackOnly: host == "127.0.0.1"); server = service
            try service.start()
            guard !pending.token.isCancelled else { throw CancellationError() }
            guard let url = service.url(for: "index.m3u8", host: host) else { throw URLError(.cannotConnectToHost) }
            let relay = HLSRelaySession(transmuxer: transmuxer, server: service, directory: directory, url: url, initialPlaybackTime: initial)
            committed = true
            return relay
        }
        return try await withTaskCancellationHandler {
            let relay = try await build.value
            if Task.isCancelled { relay.stop(); throw CancellationError() }
            return relay
        } onCancel: { pending.cancel(); build.cancel() }
    }

    public func stop() {
        lock.lock(); let first = !stopped; stopped = true; lock.unlock()
        if first { Self.dispose(transmuxer, server: server, directory: directory) }
    }

    private static func dispose(_ t: HLSTransmuxer?, server: LocalHLSServer?, directory: URL) {
        server?.stop(); t?.stop()
        DispatchQueue.global(qos: .utility).async {
            guard t?.waitUntilStopped(timeout: 30) != false else { return }
            if FileManager.default.fileExists(atPath: directory.path) { try? FileManager.default.removeItem(at: directory) }
        }
    }
    deinit { stop() }
}
