import CFFmpeg
import Foundation
import XCTest
@testable import FuseCore

final class PlayerEngineResponsivenessTests: XCTestCase {

    // MARK: - Synthetic PCM WAV fixture

    /// Generates an in-memory 48kHz stereo 16-bit PCM WAV of `durationSeconds` seconds.
    private static func makeSilentWAV(durationSeconds: Int) -> Data {
        let sampleRate: UInt32 = 48_000
        let channels: UInt16 = 2
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let dataSize: UInt32 = byteRate * UInt32(durationSeconds)
        let riffSize: UInt32 = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }

    /// Controllable ByteSource that can gate reads, pace remote fetches, stall, or inject permanent IO errors.
    private final class ControllableWAVSource: ByteSource, @unchecked Sendable {
        enum Mode {
            case immediate
            case gateFirstRead
            case paceAfterOffset(threshold: Int64, stepBytes: Int, stepDelay: TimeInterval)
            case failAfterOffset(threshold: Int64, error: Error)
            case stallAfterOffset(threshold: Int64)
        }

        private let payload: Data
        private let mode: Mode
        private let cond = NSCondition()
        private var released = false
        private var cancelled = false
        private var enteredGate = false
        private var readCount = 0

        var size: Int64? { Int64(payload.count) }

        var isCancelled: Bool {
            cond.lock(); defer { cond.unlock() }
            return cancelled
        }

        init(payload: Data, mode: Mode) {
            self.payload = payload
            self.mode = mode
        }

        func waitUntilGateEntered(timeout: TimeInterval = 5.0) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            cond.lock()
            defer { cond.unlock() }
            while !enteredGate && !cancelled && Date() < deadline {
                cond.wait(until: deadline)
            }
            return enteredGate
        }

        func releaseGate() {
            cond.lock()
            released = true
            cond.broadcast()
            cond.unlock()
        }

        func cancel() {
            cond.lock()
            cancelled = true
            cond.broadcast()
            cond.unlock()
        }

        func read(at offset: Int64, count: Int) throws -> Data {
            cond.lock()
            if cancelled {
                cond.unlock()
                throw HTTPSourceError.cancelled
            }
            readCount += 1
            let currentRead = readCount
            switch mode {
            case .immediate:
                cond.unlock()
            case .gateFirstRead:
                if currentRead == 1 {
                    enteredGate = true
                    cond.broadcast()
                    while !released && !cancelled {
                        cond.wait()
                    }
                    let wasCancelled = cancelled
                    cond.unlock()
                    if wasCancelled { throw HTTPSourceError.cancelled }
                } else {
                    cond.unlock()
                }
            case .paceAfterOffset(let threshold, let stepBytes, let stepDelay):
                if offset >= threshold {
                    let wakeAt = Date().addingTimeInterval(stepDelay)
                    while !cancelled && Date() < wakeAt {
                        cond.wait(until: wakeAt)
                    }
                    let wasCancelled = cancelled
                    cond.unlock()
                    if wasCancelled { throw HTTPSourceError.cancelled }
                    let start = Int(offset)
                    guard start < payload.count else { return Data() }
                    let end = min(payload.count, start + min(count, stepBytes))
                    return payload[start..<end]
                } else {
                    cond.unlock()
                }
            case .failAfterOffset(let threshold, let error):
                cond.unlock()
                if offset >= threshold {
                    throw error
                }
            case .stallAfterOffset(let threshold):
                if offset >= threshold {
                    enteredGate = true
                    cond.broadcast()
                    while !released && !cancelled {
                        cond.wait()
                    }
                    let wasCancelled = cancelled
                    cond.unlock()
                    if wasCancelled { throw HTTPSourceError.cancelled }
                } else {
                    cond.unlock()
                }
            }

            let start = Int(offset)
            guard start >= 0, start < payload.count else { return Data() }
            let end = min(payload.count, start + max(0, count))
            return payload[start..<end]
        }
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            usleep(5_000)
        }
        return predicate()
    }

    // MARK: - Tests

    func testOpenDoesNotBlockControlQueueOrLightweightQueries() throws {
        let wav = Self.makeSilentWAV(durationSeconds: 3)
        let source = ControllableWAVSource(payload: wav, mode: .gateFirstRead)
        let engine = PlayerEngine()
        defer {
            source.cancel()
            engine.close()
        }

        var req = PlayerEngine.OpenRequest(url: "https://fixture.invalid/slow-open.wav")
        req.autoplay = true
        req.options.source = source
        req.options.formatHint = "wav"
        req.options.cacheMB = 1

        let openDone = expectation(description: "open completes")
        var openError: Error?
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try engine.open(req)
            } catch {
                openError = error
            }
            openDone.fulfill()
        }

        XCTAssertTrue(source.waitUntilGateEntered(timeout: 5.0), "Demuxer should enter gated read")
        XCTAssertEqual(engine.state, .opening)

        // None of these calls should block on the in-flight Demuxer(url:options:).
        let t0 = Date()
        XCTAssertTrue(engine.playbackRequested)
        XCTAssertFalse(engine.isMuted)
        engine.setMuted(true)
        XCTAssertTrue(engine.isMuted)
        engine.setPostProcessActive(true)
        engine.setSDRColorCompositionActive(true)
        engine.pause()
        XCTAssertFalse(engine.playbackRequested)
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 0.25, "Control queue / state queries must stay responsive during open, took \(elapsed)s")

        source.releaseGate()
        wait(for: [openDone], timeout: 5.0)
        XCTAssertNil(openError)

        // User's pause() during .opening must be preserved once preroll finishes.
        XCTAssertTrue(waitUntil(timeout: 5.0) { engine.state == .paused }, "Expected .paused, got \(engine.state)")
        XCTAssertFalse(engine.playbackRequested)
    }

    func testCloseDuringSlowOpenCancelsPromptlyWithoutStatePollution() throws {
        let wav = Self.makeSilentWAV(durationSeconds: 3)
        let source = ControllableWAVSource(payload: wav, mode: .gateFirstRead)
        let engine = PlayerEngine()
        defer {
            source.cancel()
            engine.close()
        }

        var req = PlayerEngine.OpenRequest(url: "https://fixture.invalid/cancel-open.wav")
        req.autoplay = false
        req.options.source = source
        req.options.formatHint = "wav"
        req.options.cacheMB = 1

        let openDone = expectation(description: "cancelled open returns")
        var openError: Error?
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try engine.open(req)
            } catch {
                openError = error
            }
            openDone.fulfill()
        }

        XCTAssertTrue(source.waitUntilGateEntered(timeout: 5.0))

        let closeStart = Date()
        engine.close()
        let closeElapsed = Date().timeIntervalSince(closeStart)
        XCTAssertLessThan(closeElapsed, 0.25, "close() must not wait for in-flight open, took \(closeElapsed)s")

        wait(for: [openDone], timeout: 3.0)
        XCTAssertNotNil(openError)
        XCTAssertTrue(source.isCancelled)
        XCTAssertEqual(engine.state, .idle, "Cancelled open must not overwrite .idle with .failed")
        XCTAssertNil(engine.demuxer)
    }

    func testNewOpenSupersedesInFlightSlowOpen() throws {
        let wav = Self.makeSilentWAV(durationSeconds: 3)
        let slowSource = ControllableWAVSource(payload: wav, mode: .gateFirstRead)
        let fastSource = ControllableWAVSource(payload: wav, mode: .immediate)
        let engine = PlayerEngine()
        defer {
            slowSource.cancel()
            fastSource.cancel()
            engine.close()
        }

        var req1 = PlayerEngine.OpenRequest(url: "https://fixture.invalid/first.wav")
        req1.autoplay = false
        req1.options.source = slowSource
        req1.options.formatHint = "wav"
        req1.options.cacheMB = 1

        let firstDone = expectation(description: "first open exits cancelled")
        var firstError: Error?
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try engine.open(req1)
            } catch {
                firstError = error
            }
            firstDone.fulfill()
        }

        XCTAssertTrue(slowSource.waitUntilGateEntered(timeout: 5.0))

        var req2 = PlayerEngine.OpenRequest(url: "https://fixture.invalid/second.wav")
        req2.autoplay = false
        req2.options.source = fastSource
        req2.options.formatHint = "wav"
        req2.options.cacheMB = 1

        try engine.open(req2)

        wait(for: [firstDone], timeout: 3.0)
        XCTAssertNotNil(firstError)
        XCTAssertTrue(slowSource.isCancelled)
        XCTAssertTrue(waitUntil(timeout: 5.0) { engine.state == .paused }, "Second open should finish in .paused, got \(engine.state)")
        XCTAssertEqual(engine.demuxer?.url, "https://fixture.invalid/second.wav")
    }

    func testNetworkPrerollSurvivesBeyondLocalTimeoutWhileMakingProgress() throws {
        // 16s WAV (~3.07 MB): chunk 0 (0..<1MB) opens fast; seeking to 8s (~1.53MB) reads chunk 1 slowly.
        let wav = Self.makeSilentWAV(durationSeconds: 16)
        let threshold: Int64 = 1 << 20
        // Feed 128 KB every 70 ms across chunk 1 (~8 steps ≈ 0.56s), exceeding both localTimeout (0.2s) and stallTimeout (0.35s)
        // if progress were not tracked.
        let source = ControllableWAVSource(
            payload: wav,
            mode: .paceAfterOffset(threshold: threshold, stepBytes: 128 << 10, stepDelay: 0.07)
        )
        let engine = PlayerEngine()
        engine.localPrerollTimeout = 0.2
        engine.networkPrerollStallTimeout = 0.35
        engine.networkPrerollHardTimeout = 5.0
        defer {
            source.cancel()
            engine.close()
        }

        var req = PlayerEngine.OpenRequest(url: "https://fixture.invalid/paced-network.wav")
        req.autoplay = false
        req.startTime = 8.0
        req.options.source = source
        req.options.formatHint = "wav"
        req.options.streamingCache = StreamingCacheConfiguration(
            mode: .memoryOnly,
            memoryMB: 1,
            prefetchConcurrency: 1,
            recoveryMaxRetries: 0,
            recoveryTimeout: 0
        )

        try engine.open(req)
        XCTAssertTrue(waitUntil(timeout: 5.0) { engine.state == .paused }, "Progressing network preroll should succeed, got \(engine.state)")
    }

    func testNetworkPrerollFailsFastOnPermanentInputError() throws {
        let wav = Self.makeSilentWAV(durationSeconds: 16)
        let threshold: Int64 = 1 << 20
        let source = ControllableWAVSource(
            payload: wav,
            mode: .failAfterOffset(threshold: threshold, error: HTTPSourceError.status(403))
        )
        let engine = PlayerEngine()
        engine.networkPrerollStallTimeout = 30
        engine.networkPrerollHardTimeout = 60
        defer {
            source.cancel()
            engine.close()
        }

        var req = PlayerEngine.OpenRequest(url: "https://fixture.invalid/error-network.wav")
        req.autoplay = false
        req.startTime = 8.0
        req.options.source = source
        req.options.formatHint = "wav"
        req.options.streamingCache = StreamingCacheConfiguration(
            mode: .memoryOnly,
            memoryMB: 1,
            prefetchConcurrency: 1,
            recoveryMaxRetries: 0,
            recoveryTimeout: 0
        )

        let started = Date()
        try engine.open(req)
        let failed = waitUntil(timeout: 3.0) {
            if case .failed = engine.state { return true }
            return false
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(failed, "Permanent IO error should fail preroll immediately, state=\(engine.state)")
        XCTAssertLessThan(elapsed, 2.5, "Should fail fast instead of waiting for 30s network timeout")
    }

    func testNetworkPrerollTimesOutWhenStalledAndExitsCleanlyOnClose() throws {
        let wav = Self.makeSilentWAV(durationSeconds: 16)
        let threshold: Int64 = 1 << 20

        // 1. Stalled with no progress should time out after networkPrerollStallTimeout.
        do {
            let source = ControllableWAVSource(payload: wav, mode: .stallAfterOffset(threshold: threshold))
            let engine = PlayerEngine()
            engine.networkPrerollStallTimeout = 0.3
            engine.networkPrerollHardTimeout = 2.0
            defer {
                source.cancel()
                engine.close()
            }

            var req = PlayerEngine.OpenRequest(url: "https://fixture.invalid/stalled-network.wav")
            req.autoplay = false
            req.startTime = 8.0
            req.options.source = source
            req.options.formatHint = "wav"
            req.options.streamingCache = StreamingCacheConfiguration(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 1,
                recoveryMaxRetries: 0,
                recoveryTimeout: 0
            )

            try engine.open(req)
            let timedOut = waitUntil(timeout: 3.0) {
                if case .failed(let msg) = engine.state {
                    return msg.contains("preroll timed out")
                }
                return false
            }
            XCTAssertTrue(timedOut, "Stalled network preroll should time out, state=\(engine.state)")
        }

        // 2. Closing during stalled preroll should exit cleanly to .idle without failing.
        do {
            let source = ControllableWAVSource(payload: wav, mode: .stallAfterOffset(threshold: threshold))
            let engine = PlayerEngine()
            engine.networkPrerollStallTimeout = 30
            engine.networkPrerollHardTimeout = 60
            defer {
                source.cancel()
                engine.close()
            }

            var req = PlayerEngine.OpenRequest(url: "https://fixture.invalid/close-during-preroll.wav")
            req.autoplay = false
            req.startTime = 8.0
            req.options.source = source
            req.options.formatHint = "wav"
            req.options.streamingCache = StreamingCacheConfiguration(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 1,
                recoveryMaxRetries: 0,
                recoveryTimeout: 0
            )

            try engine.open(req)
            XCTAssertTrue(source.waitUntilGateEntered(timeout: 5.0))
            let t0 = Date()
            engine.close()
            XCTAssertLessThan(Date().timeIntervalSince(t0), 0.25)
            XCTAssertEqual(engine.state, .idle)
        }
    }

    func testAdaptiveResumeHysteresisScalesSafelyWithRepeatedRebuffers() {
        // Under a 12s remote demuxer queue ceiling, resume target escalates smoothly without exceeding 65% cap (7.8s).
        XCTAssertEqual(PlayerEngine.adaptiveResumeSeconds(base: 2.5, recentRebuffers: 0, maxDemuxBufferSeconds: 12), 2.5, accuracy: 0.001)
        XCTAssertEqual(PlayerEngine.adaptiveResumeSeconds(base: 2.5, recentRebuffers: 1, maxDemuxBufferSeconds: 12), 2.5, accuracy: 0.001)
        XCTAssertEqual(PlayerEngine.adaptiveResumeSeconds(base: 2.5, recentRebuffers: 2, maxDemuxBufferSeconds: 12), 4.5, accuracy: 0.001)
        XCTAssertEqual(PlayerEngine.adaptiveResumeSeconds(base: 2.5, recentRebuffers: 3, maxDemuxBufferSeconds: 12), 7.0, accuracy: 0.001)
        XCTAssertEqual(PlayerEngine.adaptiveResumeSeconds(base: 2.5, recentRebuffers: 6, maxDemuxBufferSeconds: 12), 7.0, accuracy: 0.001)
        // Small demux cap clamps safely below ceiling so buffering can always resume.
        XCTAssertEqual(PlayerEngine.adaptiveResumeSeconds(base: 2.5, recentRebuffers: 4, maxDemuxBufferSeconds: 6), 3.9, accuracy: 0.001)
    }
}
