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
}
