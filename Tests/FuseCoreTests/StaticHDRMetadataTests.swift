import Foundation
import XCTest
@testable import FuseCore

final class StaticHDRMetadataTests: XCTestCase {
    private func message(_ payload: [UInt8], type: UInt8, hevc: Bool = true) -> Data {
        let rbsp = [type, UInt8(payload.count)] + payload + [0x80]
        var bytes: [UInt8] = hevc ? [39 << 1, 1] : [6]; var zeros = 0
        for byte in rbsp {
            if zeros >= 2 && byte <= 3 { bytes.append(3); zeros = 0 }
            bytes.append(byte); zeros = byte == 0 ? zeros + 1 : 0
        }
        return Data(bytes)
    }
    private func master(_ maximum: UInt32) -> Data {
        var payload = [UInt8](repeating: 0, count: 16)
        for value in [maximum * 10000, 1] { payload += withUnsafeBytes(of: value.bigEndian) { Array($0) } }
        return message(payload, type: 137)
    }
    func testSEIOverridesContainerAndPersistsUntilReset() {
        var state = StaticHDRMetadata(); var base = ColorInfo()
        base.mastering = MasteringDisplay(minLuminance: 0.005, maxLuminance: 1000)
        let first = state.color(for: [master(600), message([2, 88, 1, 144], type: 144)], hevc: true, base: base)
        XCTAssertEqual(first.mastering?.maxLuminance, 600)
        XCTAssertEqual(first.mastering?.minLuminance ?? -1, 0.0001, accuracy: 1e-8)
        XCTAssertEqual(first.contentLight, ContentLightLevel(maxCLL: 600, maxFALL: 400))
        XCTAssertEqual(state.color(for: [], hevc: true, base: base), first)
        state.reset()
        XCTAssertEqual(state.color(for: [], hevc: true, base: base), base)
    }
    func testMalformedOrUnrelatedSEIDoesNotEraseMetadata() {
        var state = StaticHDRMetadata(); let base = ColorInfo()
        let good = state.color(for: [master(600)], hevc: true, base: base)
        let bad = [Data([78, 1, 137, 24, 0, 0, 3]), Data([78, 1, 255]),
                   message([0, 0], type: 137), master(0), master(10001), message([255,255,0,0], type: 144), Data([2, 1])]
        for unit in bad { XCTAssertEqual(state.color(for: [unit], hevc: true, base: base), good) }
    }
    func testH264ContentLightAndEarlierFrameSnapshotRemainCorrect() {
        var state = StaticHDRMetadata(); let base = ColorInfo()
        let old = state.color(for: [master(600)], hevc: true, base: base)
        let new = state.color(for: [master(1000)], hevc: true, base: base)
        XCTAssertEqual(old.mastering?.maxLuminance, 600); XCTAssertEqual(new.mastering?.maxLuminance, 1000)
        let h264 = state.color(for: [message([3, 232, 1, 144], type: 144, hevc: false)], hevc: false, base: base)
        XCTAssertEqual(h264.contentLight?.maxCLL, 1000)
    }
}
