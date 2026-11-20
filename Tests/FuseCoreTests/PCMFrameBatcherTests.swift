import Foundation
import XCTest
@testable import FuseCore

final class PCMFrameBatcherTests: XCTestCase {
    private func frame(_ values: [Float], pts: Double, serial: Int = 0, channels: Int = 2) -> AudioFrame {
        AudioFrame(data: values.withUnsafeBytes { Data($0) }, sampleRate: 48000, channels: channels, pts: pts,
                   serial: serial, channelLabels: channels == 2 ? [1, 2] : [])
    }
    func testTinyTrueHDFramesKeepEverySampleAndContinuousTime() throws {
        var batcher = PCMFrameBatcher(); var blocks: [AudioFrame] = []; var expected: [Float] = []
        for i in 0..<100 {
            let values = (0..<80).map { Float(i * 80 + $0) / 10000 }
            expected += values
            blocks += try batcher.append(frame(values, pts: 120 + Double(i * 40) / 48000))
        }
        if let tail = batcher.finish() { blocks.append(tail) }
        XCTAssertEqual(blocks.map(\.sampleCount), [1024, 1024, 1024, 928])
        let actual = blocks.flatMap { $0.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        XCTAssertEqual(actual, expected)
        var count = 0
        for block in blocks {
            XCTAssertEqual(block.pts, 120 + Double(count) / 48000, accuracy: 1e-9)
            XCTAssertEqual(block.channelLabels, [1, 2]); count += block.sampleCount
        }
    }
    func testDiscontinuousTimeAndFormatsNeverGetCombined() throws {
        var batcher = PCMFrameBatcher()
        XCTAssertTrue(try batcher.append(frame([Float](repeating: 0.1, count: 80), pts: 1)).isEmpty)
        let beforeGap = try batcher.append(frame([Float](repeating: 0.2, count: 80), pts: 2))
        XCTAssertEqual(beforeGap.count, 1); XCTAssertEqual(beforeGap[0].sampleCount, 40); XCTAssertEqual(beforeGap[0].pts, 1)
        let beforeFormat = try batcher.append(frame([Float](repeating: 0.3, count: 160), pts: 2 + 40.0 / 48000, channels: 8))
        XCTAssertEqual(beforeFormat.count, 1); XCTAssertEqual(beforeFormat[0].channels, 2)
        XCTAssertEqual(batcher.finish()?.channels, 8)
    }
    func testSeekResetDropsPartialOldAudioAndEOFEmitsShortTail() throws {
        var batcher = PCMFrameBatcher()
        _ = try batcher.append(frame([Float](repeating: 0.1, count: 80), pts: 0))
        batcher.reset()
        _ = try batcher.append(frame([Float](repeating: 0.2, count: 32), pts: 4, serial: 1))
        let tail = try XCTUnwrap(batcher.finish())
        XCTAssertEqual(tail.sampleCount, 16); XCTAssertEqual(tail.serial, 1); XCTAssertEqual(tail.pts, 4)
        XCTAssertNil(batcher.finish())
    }
}
