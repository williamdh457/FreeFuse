import CFFmpeg
import Foundation
import XCTest
@testable import FuseCore

private final class PatternSource: ByteSource, @unchecked Sendable {
    let size: Int64?
    private let lock = NSLock()
    private var stopped = false
    private var reads: [Int64: Int] = [:]
    init(size: Int64 = 8 << 20) { self.size = size }
    func read(at offset: Int64, count: Int) throws -> Data {
        lock.lock(); defer { lock.unlock() }
        if stopped { throw HTTPSourceError.cancelled }
        reads[offset, default: 0] += 1
        let length = Int(min(Int64(count), max(0, size! - offset)))
        return Data((0..<length).map { UInt8((offset + Int64($0)) % 251) })
    }
    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    func timesRead(at offset: Int64) -> Int { lock.lock(); defer { lock.unlock() }; return reads[offset, default: 0] }
}

final class StreamingCacheTests: XCTestCase {
    private func waitFor(_ message: String, timeout: TimeInterval = 3, _ predicate: () -> Bool) {
        let until = Date().addingTimeInterval(timeout)
        while Date() < until, !predicate() { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertTrue(predicate(), message)
    }
    private func read(_ input: CachingInput, count: Int) -> (Int32, Data) {
        var data = Data(count: count)
        let got = data.withUnsafeMutableBytes { input.avio!.pointee.read_packet!(input.avio!.pointee.opaque, $0.bindMemory(to: UInt8.self).baseAddress, Int32(count)) }
        return (got, got > 0 ? data.prefix(Int(got)) : Data())
    }
    private func seek(_ input: CachingInput, _ offset: Int64, _ whence: Int32 = SEEK_SET) -> Int64 {
        input.avio!.pointee.seek!(input.avio!.pointee.opaque, offset, whence)
    }
    func testMemoryOnlyBoundedAndSeekCancellation() {
        let source = PatternSource()
        let cache = CachingInput(source: source, configuration: .init(mode: .memoryOnly, memoryMB: 1), chunkSize: 64 << 10)
        defer { cache.close() }
        waitFor("memory preload") { cache.bufferedAhead >= 700 << 10 }
        XCTAssertLessThanOrEqual(cache.snapshot.memoryBytes, 1 << 20)
        XCTAssertEqual(cache.snapshot.diskBytes, 0)
        XCTAssertEqual(seek(cache, 2 << 20), 2 << 20)
        let (count, data) = read(cache, count: 100)
        XCTAssertEqual(count, 100)
        XCTAssertEqual(data, Data((0..<100).map { UInt8(((2 << 20) + $0) % 251) }))
        XCTAssertEqual(seek(cache, -1), -1)
        XCTAssertEqual(seek(cache, Int64.max, SEEK_CUR), -1)
        cache.close()
        XCTAssertLessThan(read(cache, count: 1).0, 0)
        XCTAssertEqual(seek(cache, 0), -1)
    }
    func testDiskCacheSeekHitCapacityAndCloseCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-cache-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = PatternSource()
        let cache = CachingInput(source: source, configuration: .init(mode: .limited, memoryMB: 1, diskMB: 3, directory: root), chunkSize: 64 << 10)
        defer { cache.close() }
        waitFor("disk preloading") { cache.bufferedAhead >= 3 << 20 }
        XCTAssertTrue(cache.snapshot.diskAvailable)
        XCTAssertLessThanOrEqual(cache.snapshot.memoryBytes, 1 << 20)
        XCTAssertLessThanOrEqual(cache.snapshot.diskBytes, 3 << 20)
        let target: Int64 = 2 << 20
        let previouslyRead = source.timesRead(at: target)
        XCTAssertEqual(seek(cache, target), target)
        let (count, data) = read(cache, count: 100)
        XCTAssertEqual(count, 100)
        XCTAssertEqual(data, Data((0..<100).map { UInt8((target + Int64($0)) % 251) }))
        XCTAssertEqual(source.timesRead(at: target), previouslyRead)
        XCTAssertGreaterThanOrEqual(cache.snapshot.diskHits, 1)
        cache.close()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testDiskFailureFallsBackToMemoryAndLegacyDoesNotReadAhead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-cache-file-\(UUID())")
        try Data([1]).write(to: root); defer { try? FileManager.default.removeItem(at: root) }
        let fallback = CachingInput(source: PatternSource(), configuration: .init(mode: .automatic, memoryMB: 1, diskMB: 2, directory: root), chunkSize: 64 << 10)
        defer { fallback.close() }
        XCTAssertFalse(fallback.snapshot.diskAvailable)
        XCTAssertEqual(read(fallback, count: 3).1, Data([0, 1, 2]))
        let legacy = CachingInput(source: PatternSource(), configuration: .legacy, chunkSize: 64 << 10)
        defer { legacy.close() }
        waitFor("one demand chunk") { legacy.bytesFetched == 64 << 10 }
        Thread.sleep(forTimeInterval: 0.02)
        XCTAssertEqual(legacy.bytesFetched, 64 << 10)
        XCTAssertFalse(legacy.snapshot.diskAvailable)
    }
    func testFileReadValidationAndCancellation() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-file-\(UUID())")
        try Data([1, 2, 3]).write(to: path); defer { try? FileManager.default.removeItem(at: path) }
        let file = try FileSource(path: path.path)
        XCTAssertThrowsError(try file.read(at: -1, count: 1))
        XCTAssertThrowsError(try file.read(at: 0, count: -1))
        XCTAssertEqual(try file.read(at: 1, count: 3), Data([2, 3]))
        file.cancel()
        XCTAssertThrowsError(try file.read(at: 0, count: 1))
    }

    func testConcurrentPrefetchSpeedupAndSingleReadPerChunk() {
        final class ThrottledSource: ByteSource, @unchecked Sendable {
            let size: Int64?
            private let lock = NSLock()
            private var reads: [Int64: Int] = [:]
            private var stopped = false
            let delay: TimeInterval
            init(size: Int64 = 1 << 20, delay: TimeInterval = 0.04) {
                self.size = size
                self.delay = delay
            }
            func read(at offset: Int64, count: Int) throws -> Data {
                Thread.sleep(forTimeInterval: delay)
                lock.lock(); defer { lock.unlock() }
                if stopped { throw HTTPSourceError.cancelled }
                reads[offset, default: 0] += 1
                let len = Int(min(Int64(count), max(0, size! - offset)))
                return Data((0..<len).map { UInt8((offset + Int64($0)) % 251) })
            }
            func cancel() { lock.lock(); stopped = true; lock.unlock() }
            func allReadCounts() -> [Int64: Int] { lock.lock(); defer { lock.unlock() }; return reads }
        }

        let src1 = ThrottledSource(size: 1 << 20, delay: 0.04)
        let c1 = CachingInput(
            source: src1,
            configuration: .init(mode: .memoryOnly, memoryMB: 2, prefetchConcurrency: 1),
            chunkSize: 64 << 10
        )
        let t1Start = Date()
        waitFor("single worker preload", timeout: 5) { c1.bufferedAhead >= 768 << 10 }
        let t1 = Date().timeIntervalSince(t1Start)
        c1.close()

        let src4 = ThrottledSource(size: 1 << 20, delay: 0.04)
        let c4 = CachingInput(
            source: src4,
            configuration: .init(mode: .memoryOnly, memoryMB: 2, prefetchConcurrency: 4),
            chunkSize: 64 << 10
        )
        let t4Start = Date()
        waitFor("4 worker preload", timeout: 5) { c4.bufferedAhead >= 768 << 10 }
        let t4 = Date().timeIntervalSince(t4Start)
        c4.close()

        XCTAssertLessThan(t4, t1 * 0.65, "4 workers (\(t4)s) should beat 1 worker (\(t1)s)")
        for (_, count) in src4.allReadCounts() {
            XCTAssertEqual(count, 1, "Chunk read more than once under concurrent prefetch")
        }
    }

    func testTransientErrorExponentialBackoffRecoveryAndSeekRestart() throws {
        final class FlakySource: ByteSource, @unchecked Sendable {
            let size: Int64?
            private let lock = NSLock()
            private var failCount = 0
            var failRemaining: Int
            var failError: Error
            var stopped = false
            init(size: Int64 = 128 << 10, failRemaining: Int, failError: Error = URLError(.notConnectedToInternet)) {
                self.size = size
                self.failRemaining = failRemaining
                self.failError = failError
            }
            func read(at offset: Int64, count: Int) throws -> Data {
                lock.lock(); defer { lock.unlock() }
                if stopped { throw HTTPSourceError.cancelled }
                if offset >= 32 << 10 && failRemaining > 0 {
                    failRemaining -= 1
                    failCount += 1
                    throw failError
                }
                let len = Int(min(Int64(count), max(0, size! - offset)))
                return Data((0..<len).map { UInt8((offset + Int64($0)) % 251) })
            }
            func heal() { lock.lock(); failRemaining = 0; lock.unlock() }
            func cancel() { lock.lock(); stopped = true; lock.unlock() }
        }

        // 1) Recovers cleanly within budget
        let flaky1 = FlakySource(size: 128 << 10, failRemaining: 4, failError: HTTPSourceError.status(503))
        let cache1 = CachingInput(
            source: flaky1,
            configuration: .init(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 2,
                recoveryMaxRetries: 6,
                recoveryTimeout: 5.0,
                recoveryInitialBackoff: 0.03,
                recoveryMaxBackoff: 0.1
            ),
            chunkSize: 16 << 10
        )
        defer { cache1.close() }
        var output = Data()
        while output.count < 128 << 10 {
            let (n, d) = read(cache1, count: 16 << 10)
            XCTAssertGreaterThan(n, 0, "Should recover instead of failing playback")
            output.append(d)
        }
        XCTAssertEqual(output, Data((0..<(128 << 10)).map { UInt8($0 % 251) }))
        XCTAssertNil(cache1.lastError)

        // 2) Exhausts budget -> avRead fails; then source heals + avSeek clears transient failure and restarts workers
        let flaky2 = FlakySource(size: 128 << 10, failRemaining: 100, failError: URLError(.notConnectedToInternet))
        let cache2 = CachingInput(
            source: flaky2,
            configuration: .init(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 2,
                recoveryMaxRetries: 2,
                recoveryTimeout: 2.0,
                recoveryInitialBackoff: 0.02,
                recoveryMaxBackoff: 0.05
            ),
            chunkSize: 16 << 10
        )
        defer { cache2.close() }
        // Read first 2 chunks (32 KiB) cleanly
        for _ in 0..<2 {
            let (n, _) = read(cache2, count: 16 << 10)
            XCTAssertEqual(n, 16 << 10)
        }
        // Next read waits through 2 retries and returns < 0 with transient lastError
        let (failN, _) = read(cache2, count: 16 << 10)
        XCTAssertLessThan(failN, 0)
        XCTAssertNotNil(cache2.lastError)

        // Heal network and seek -> workers restart and deliver exact target bytes
        flaky2.heal()
        let seekTarget: Int64 = 64 << 10
        XCTAssertEqual(seek(cache2, seekTarget), seekTarget)
        let (resumedN, resumedData) = read(cache2, count: 1024)
        XCTAssertEqual(resumedN, 1024)
        XCTAssertEqual(resumedData, Data((0..<1024).map { UInt8((Int(seekTarget) + $0) % 251) }))
        XCTAssertNil(cache2.lastError)
    }

    func testCancellationExitsQuicklyDuringRecoveryBackoff() {
        final class AlwaysOffline: ByteSource, @unchecked Sendable {
            let size: Int64? = 1 << 20
            func read(at offset: Int64, count: Int) throws -> Data { throw URLError(.notConnectedToInternet) }
            func cancel() {}
        }
        let token = CancellationToken()
        let cache = CachingInput(
            source: AlwaysOffline(),
            configuration: .init(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 4,
                recoveryMaxRetries: 8,
                recoveryTimeout: 30.0,
                recoveryInitialBackoff: 5.0,
                recoveryMaxBackoff: 10.0
            ),
            chunkSize: 16 << 10,
            cancellationToken: token
        )
        Thread.sleep(forTimeInterval: 0.05)
        let t0 = Date()
        token.cancel()
        cache.close()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 0.3)
    }

    func testLegacyModeResumesMidChunkAfterTransientErrorWithoutDeadlock() {
        final class LegacyMidChunkFlakySource: ByteSource, @unchecked Sendable {
            let size: Int64? = 1 << 20
            private let lock = NSLock()
            private var injectedFailure = false
            private var stopped = false
            func read(at offset: Int64, count: Int) throws -> Data {
                lock.lock(); defer { lock.unlock() }
                if stopped { throw HTTPSourceError.cancelled }
                if offset >= 256 << 10 && !injectedFailure {
                    injectedFailure = true
                    throw URLError(.networkConnectionLost)
                }
                let len = Int(min(Int64(count), max(0, size! - offset)))
                return Data((0..<len).map { UInt8((offset + Int64($0)) % 251) })
            }
            func cancel() { lock.lock(); stopped = true; lock.unlock() }
        }

        let cache = CachingInput(source: LegacyMidChunkFlakySource(), configuration: .legacy, chunkSize: 512 << 10)
        defer { cache.close() }

        let done = expectation(description: "legacy mid-chunk recovery finished")
        let resultLock = NSLock()
        var out = Data()
        var readErr: Error?
        DispatchQueue.global().async {
            defer { done.fulfill() }
            while out.count < 1 << 20 {
                let (n, d) = self.read(cache, count: 128 << 10)
                if n <= 0 {
                    resultLock.withLock { readErr = cache.lastError ?? HTTPSourceError.truncatedResponse }
                    return
                }
                out.append(d)
            }
        }
        wait(for: [done], timeout: 4.0)
        XCTAssertNil(resultLock.withLock { readErr })
        XCTAssertEqual(out, Data((0..<(1 << 20)).map { UInt8($0 % 251) }))
        XCTAssertNil(cache.lastError)
    }

    func testConcurrentWorkersSurviveTransientBlipWaveWithoutBurningRetryBudget() {
        final class WaveDropSource: ByteSource, @unchecked Sendable {
            let size: Int64? = 1 << 20
            private let lock = NSLock()
            private var blipDeadline: Date?
            private var stopped = false
            func read(at offset: Int64, count: Int) throws -> Data {
                lock.lock(); defer { lock.unlock() }
                if stopped { throw HTTPSourceError.cancelled }
                if offset >= 256 << 10 {
                    if blipDeadline == nil {
                        blipDeadline = Date().addingTimeInterval(0.10)
                    }
                    if let deadline = blipDeadline, Date() < deadline {
                        throw URLError(.networkConnectionLost)
                    }
                }
                let len = Int(min(Int64(count), max(0, size! - offset)))
                return Data((0..<len).map { UInt8((offset + Int64($0)) % 251) })
            }
            func cancel() { lock.lock(); stopped = true; lock.unlock() }
        }

        let cache = CachingInput(
            source: WaveDropSource(),
            configuration: .init(
                mode: .memoryOnly,
                memoryMB: 2,
                prefetchConcurrency: 4,
                recoveryMaxRetries: 3,
                recoveryTimeout: 5.0,
                recoveryInitialBackoff: 0.04,
                recoveryMaxBackoff: 0.2
            ),
            chunkSize: 64 << 10
        )
        defer { cache.close() }

        var output = Data()
        while output.count < 1 << 20 {
            let (n, d) = read(cache, count: 64 << 10)
            XCTAssertGreaterThan(n, 0, "4 concurrent workers must survive 100ms outage with recoveryMaxRetries=3; lastError=\(String(describing: cache.lastError))")
            if n <= 0 { break }
            output.append(d)
        }
        XCTAssertEqual(output, Data((0..<(1 << 20)).map { UInt8($0 % 251) }))
        XCTAssertNil(cache.lastError)
    }

    func testSeekDuringRecoveryBackoffUnblocksImmediately() {
        final class BackoffThenHealthySource: ByteSource, @unchecked Sendable {
            let size: Int64? = 8 << 20
            private let lock = NSLock()
            private var stopped = false
            private var failCount = 0
            func read(at offset: Int64, count: Int) throws -> Data {
                lock.lock()
                if stopped { lock.unlock(); throw HTTPSourceError.cancelled }
                if offset < (4 << 20) {
                    failCount += 1
                    lock.unlock()
                    throw URLError(.networkConnectionLost)
                }
                lock.unlock()
                let len = Int(min(Int64(count), max(0, size! - offset)))
                return Data((0..<len).map { UInt8((offset + Int64($0)) % 251) })
            }
            func cancel() { lock.lock(); stopped = true; lock.unlock() }
            var failures: Int { lock.withLock { failCount } }
        }

        let source = BackoffThenHealthySource()
        let cache = CachingInput(
            source: source,
            configuration: .init(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 1,
                recoveryMaxRetries: 3,
                recoveryTimeout: 10.0,
                recoveryInitialBackoff: 0.9,
                recoveryMaxBackoff: 1.8
            ),
            chunkSize: 64 << 10
        )
        defer { cache.close() }

        waitFor("enter recovery backoff") { source.failures >= 1 }
        Thread.sleep(forTimeInterval: 0.03)
        XCTAssertNil(cache.lastError)

        let target: Int64 = 4 << 20
        let t0 = Date()
        XCTAssertEqual(seek(cache, target), target)
        let (n, data) = read(cache, count: 16)
        let elapsed = Date().timeIntervalSince(t0)

        XCTAssertEqual(n, 16)
        XCTAssertEqual(data, Data((0..<16).map { UInt8((Int(target) + $0) % 251) }))
        XCTAssertNil(cache.lastError)
        XCTAssertLessThan(elapsed, 0.2, "Seek during active backoff must wake worker immediately (elapsed=\(elapsed)s)")
    }

    func testSeekBeforeBudgetExhaustionResetsRetryBudgetForNewPosition() {
        final class BudgetSplitSource: ByteSource, @unchecked Sendable {
            let size: Int64? = 8 << 20
            private let lock = NSLock()
            private var stopped = false
            private var preFailures = 0
            private var postFailures = 0
            func read(at offset: Int64, count: Int) throws -> Data {
                lock.lock(); defer { lock.unlock() }
                if stopped { throw HTTPSourceError.cancelled }
                if offset < (4 << 20) {
                    preFailures += 1
                    throw URLError(.networkConnectionLost)
                }
                if postFailures < 2 {
                    postFailures += 1
                    throw URLError(.networkConnectionLost)
                }
                let len = Int(min(Int64(count), max(0, size! - offset)))
                return Data((0..<len).map { UInt8((offset + Int64($0)) % 251) })
            }
            func cancel() { lock.lock(); stopped = true; lock.unlock() }
            var preFailCount: Int { lock.withLock { preFailures } }
        }

        let source = BudgetSplitSource()
        let cache = CachingInput(
            source: source,
            configuration: .init(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 1,
                recoveryMaxRetries: 3,
                recoveryTimeout: 10.0,
                recoveryInitialBackoff: 0.12,
                recoveryMaxBackoff: 0.30
            ),
            chunkSize: 64 << 10
        )
        defer { cache.close() }

        waitFor("consume 2 of 3 retries pre-seek") { source.preFailCount >= 2 }
        Thread.sleep(forTimeInterval: 0.03)
        XCTAssertNil(cache.lastError)

        let target: Int64 = 4 << 20
        XCTAssertEqual(seek(cache, target), target)
        let (n, data) = read(cache, count: 16)
        XCTAssertEqual(n, 16, "Seek before budget exhaustion must grant a fresh retry budget (lastError=\(String(describing: cache.lastError)))")
        XCTAssertEqual(data, Data((0..<16).map { UInt8((Int(target) + $0) % 251) }))
        XCTAssertNil(cache.lastError)
    }

    func testStaleSlowFailureBeforeSeekDoesNotTaintNewSeekWave() {
        final class StaleSlowFailSource: ByteSource, @unchecked Sendable {
            let size: Int64? = 8 << 20
            private let lock = NSLock()
            private var stopped = false
            let oldReadStarted = DispatchSemaphore(value: 0)
            private var signaledStart = false
            func read(at offset: Int64, count: Int) throws -> Data {
                if offset < (4 << 20) {
                    let shouldSignal = lock.withLock { () -> Bool in
                        if !signaledStart { signaledStart = true; return true }
                        return false
                    }
                    if shouldSignal { oldReadStarted.signal() }
                    Thread.sleep(forTimeInterval: 0.15)
                    if lock.withLock({ stopped }) { throw HTTPSourceError.cancelled }
                    throw URLError(.networkConnectionLost)
                }
                if lock.withLock({ stopped }) { throw HTTPSourceError.cancelled }
                let len = Int(min(Int64(count), max(0, size! - offset)))
                return Data((0..<len).map { UInt8((offset + Int64($0)) % 251) })
            }
            func cancel() { lock.lock(); stopped = true; lock.unlock() }
        }

        let source = StaleSlowFailSource()
        let cache = CachingInput(
            source: source,
            configuration: .init(
                mode: .memoryOnly,
                memoryMB: 1,
                prefetchConcurrency: 1,
                recoveryMaxRetries: 1,
                recoveryTimeout: 5.0,
                recoveryInitialBackoff: 0.8,
                recoveryMaxBackoff: 0.8
            ),
            chunkSize: 64 << 10
        )
        defer { cache.close() }

        XCTAssertEqual(source.oldReadStarted.wait(timeout: .now() + 2.0), .success)
        Thread.sleep(forTimeInterval: 0.02)

        let target: Int64 = 4 << 20
        let t0 = Date()
        XCTAssertEqual(seek(cache, target), target)
        let (n, data) = read(cache, count: 16)
        let elapsed = Date().timeIntervalSince(t0)

        XCTAssertEqual(n, 16)
        XCTAssertEqual(data, Data((0..<16).map { UInt8((Int(target) + $0) % 251) }))
        XCTAssertNil(cache.lastError)
        XCTAssertLessThan(elapsed, 0.4, "Stale failure from pre-seek wave must not impose 0.8s backoff on post-seek wave (elapsed=\(elapsed)s)")
    }
}
