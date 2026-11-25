import CFFmpeg
import XCTest
@testable import FuseCore

final class IEC61937MuxerTests: XCTestCase {
    func testTrueHDAccumulatesMATWithoutDecoding() throws {
        let muxer = try makeMuxer(codec: AV_CODEC_ID_TRUEHD, profile: AV_PROFILE_UNKNOWN)
        XCTAssertNil(try muxer.write(makePacket([UInt8](repeating: 0, count: 32))))
        var bursts: [IEC61937Burst] = []
        for index in 0..<65 {
            let timing = index * 40
            var bytes = [UInt8](repeating: 0, count: 32)
            bytes[1] = 16
            bytes[2] = UInt8(timing >> 8)
            bytes[3] = UInt8(truncatingIfNeeded: timing)
            if index == 0 { bytes.replaceSubrange(4..<8, with: [0xf8, 0x72, 0x6f, 0xba]) }
            if let burst = try muxer.write(makePacket(bytes)) { bursts.append(burst) }
        }
        XCTAssertEqual(bursts.count, 2)
        XCTAssertEqual(bursts.first?.bytes.count, 61_440)
        XCTAssertEqual(bursts.first?.bytes.prefix(10), Data([0x72, 0xf8, 0x1f, 0x4e, 0x16, 0, 0xf0, 0xef, 0x9e, 0x07]))
    }

    func testDTSHDRejectsCoreOnlyAndCoreFallbackInsideHDBurst() throws {
        let muxer = try makeMuxer(codec: AV_CODEC_ID_DTS, profile: AV_PROFILE_DTS_HD_MA)
        let core: [UInt8] = [0x7f, 0xfe, 0x80, 0x01, 0, 0x3c, 0, 0xf0, 0x34, 0, 0, 0, 0, 0, 0, 0]
        XCTAssertThrowsError(try muxer.write(makePacket(core)))
        let extensionHeader: [UInt8] = [0x64, 0x58, 0x20, 0x25, 0, 0, 0, 0]
        let packet = core + extensionHeader
        let burst = try XCTUnwrap(muxer.write(makePacket(packet)))
        XCTAssertEqual(burst.bytes.count, 32_768)
        XCTAssertEqual(burst.bytes[4], 0x11)
        XCTAssertEqual(burst.bytes[18], UInt8(packet.count))
        let oversized = packet + [UInt8](repeating: 0, count: 33_000)
        XCTAssertThrowsError(try muxer.write(makePacket(oversized)))
    }

    private func makeMuxer(codec: AVCodecID, profile: Int32) throws -> IEC61937Muxer {
        var parameters = avcodec_parameters_alloc()
        defer { avcodec_parameters_free(&parameters) }
        let values = try XCTUnwrap(parameters)
        values.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        values.pointee.codec_id = codec
        values.pointee.profile = profile
        values.pointee.sample_rate = 48_000
        return try IEC61937Muxer(parameters: values)
    }

    private func makePacket(_ bytes: [UInt8]) throws -> Packet {
        let packet = Packet()
        try check(av_new_packet(packet.ptr, Int32(bytes.count)), "Allocate synthetic packet")
        bytes.withUnsafeBufferPointer { buffer in
            packet.ptr.pointee.data.update(from: buffer.baseAddress!, count: bytes.count)
        }
        return packet
    }
}
