import CFFmpeg
import simd
import XCTest
@testable import FuseCore

final class ColorMathTests: XCTestCase {
    func testPQRoundTripAndAnchors() {
        for nits in [0.0, 0.1, 1, 100, 203, 1000, 4000, 10000] {
            XCTAssertEqual(ColorMath.pqEOTF(ColorMath.pqOETF(nits)), nits, accuracy: max(1e-6, nits * 1e-6))
        }
        // BT.2100 reference: 100 nits ≈ 0.5081, 1000 nits ≈ 0.7518, 10000 nits = 1.0
        XCTAssertEqual(ColorMath.pqOETF(100), 0.5081, accuracy: 1e-3)
        XCTAssertEqual(ColorMath.pqOETF(1000), 0.7518, accuracy: 1e-3)
        XCTAssertEqual(ColorMath.pqOETF(10000), 1.0, accuracy: 1e-9)
    }

    private func apply(_ m: simd_float4x4, _ code: SIMD3<Float>, bits: Int) -> SIMD3<Float> {
        let maxCode = Float((1 << bits) - 1)
        let v = m * SIMD4<Float>(code / maxCode, 1)
        return SIMD3(v.x, v.y, v.z)
    }

    func testLimitedRangeBlackWhite8And10Bit() {
        for bits in [8, 10] {
            let sh = Float(1 << (bits - 8))
            for matrix in [ColorMatrix.bt709, .bt601, .bt2020nc] {
                let m = ColorMath.yuvToRGB(matrix: matrix, fullRange: false, bitDepth: bits)
                let white = apply(m, SIMD3(235 * sh, 128 * sh, 128 * sh), bits: bits)
                let black = apply(m, SIMD3(16 * sh, 128 * sh, 128 * sh), bits: bits)
                for i in 0..<3 {
                    XCTAssertEqual(white[i], 1, accuracy: 1e-4, "\(matrix) \(bits)bit white")
                    XCTAssertEqual(black[i], 0, accuracy: 1e-4, "\(matrix) \(bits)bit black")
                }
            }
        }
    }

    func testBT709PrimaryRed() {
        // BT.709 limited range red: Y=63, Cb=102, Cr=240 -> R'G'B' ≈ (1, 0, 0)
        let m = ColorMath.yuvToRGB(matrix: .bt709, fullRange: false, bitDepth: 8)
        let red = apply(m, SIMD3(63, 102, 240), bits: 8)
        XCTAssertEqual(red.x, 1, accuracy: 0.01); XCTAssertEqual(red.y, 0, accuracy: 0.01); XCTAssertEqual(red.z, 0, accuracy: 0.01)
    }

    func testFullRangeMidGray() {
        let m = ColorMath.yuvToRGB(matrix: .bt709, fullRange: true, bitDepth: 8)
        let g = apply(m, SIMD3(128, 128, 128), bits: 8)
        for i in 0..<3 { XCTAssertEqual(g[i], 128.0 / 255, accuracy: 1e-3) }
    }

    func testGamutMatrices() {
        let id = ColorMath.gamut(from: .bt709, to: .bt709)
        XCTAssertEqual(id, matrix_identity_double3x3)
        // white stays white across gamuts (shared D65)
        for (a, b) in [(ColorPrimaries.bt2020, ColorPrimaries.bt709), (.bt709, .p3), (.p3, .bt2020)] {
            let w = ColorMath.gamut(from: a, to: b) * SIMD3<Double>(1, 1, 1)
            for i in 0..<3 { XCTAssertEqual(w[i], 1, accuracy: 1e-6) }
        }
        // BT.709 -> BT.2020 red (ITU-R BT.2087): (0.6274, 0.0691, 0.0164)
        let r = ColorMath.gamut(from: .bt709, to: .bt2020) * SIMD3<Double>(1, 0, 0)
        XCTAssertEqual(r.x, 0.6274, accuracy: 1e-3); XCTAssertEqual(r.y, 0.0691, accuracy: 1e-3); XCTAssertEqual(r.z, 0.0164, accuracy: 1e-3)
    }
}

final class QueueTests: XCTestCase {
    func testPacketQueueSerialFlush() {
        let q = PacketQueue(timeBase: AVRational(num: 1, den: 1000))
        q.put(Packet()); q.put(Packet())
        var released = -1
        q.onFlush = { released = $0 }
        q.flush()
        XCTAssertEqual(released, 1)
        guard case .flush(let s)? = q.get(timeout: 0.1) else { return XCTFail("expected flush") }
        XCTAssertEqual(s, 1)
        XCTAssertNil(q.get(timeout: 0.05))
    }

    func testFrameQueueRejectsStaleSerial() {
        let q = FrameQueue<Int>(capacity: 2)
        XCTAssertTrue(q.put(1, serial: 0))
        q.flush(serial: 1)
        XCTAssertFalse(q.put(2, serial: 0))
        XCTAssertTrue(q.put(3, serial: 1))
        XCTAssertEqual(q.peek(), 3)
    }

    func testFrameQueueFlushReleasesBlockedProducer() {
        let q = FrameQueue<Int>(capacity: 1)
        q.put(1, serial: 0)
        let done = expectation(description: "released")
        DispatchQueue.global().async { XCTAssertFalse(q.put(2, serial: 0)); done.fulfill() }
        usleep(50_000)
        q.flush(serial: 1)
        wait(for: [done], timeout: 1)
    }
}

final class SidecarTests: XCTestCase {
    func testSidecarDiscovery() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fc-sidecar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for f in ["Movie (2010).mkv", "Movie (2010).zh.srt", "Movie (2010).en.forced.srt", "Movie (2010).ass", "Other.srt"] {
            FileManager.default.createFile(atPath: dir.appendingPathComponent(f).path, contents: Data("1".utf8))
        }
        let s = SubtitleTrack.sidecars(for: dir.appendingPathComponent("Movie (2010).mkv").path)
        XCTAssertEqual(s.count, 3)
        XCTAssertTrue(s.contains { $0.language == "zh" && !$0.forced })
        XCTAssertTrue(s.contains { $0.language == "en" && $0.forced })
    }
}
