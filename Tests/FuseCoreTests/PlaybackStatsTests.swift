import CFFmpeg
import Foundation
import XCTest
@testable import FuseCore

final class PlaybackStatsTests: XCTestCase {

    private static func makePacket(byteCount: Int, duration: Int64 = 100) -> Packet {
        let pkt = Packet()
        av_new_packet(pkt.ptr, Int32(byteCount))
        pkt.ptr.pointee.duration = duration
        return pkt
    }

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
        appendLE(UInt16(1))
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

    private final class InMemoryByteSource: ByteSource, @unchecked Sendable {
        private let payload: Data
        var size: Int64? { Int64(payload.count) }
        init(_ payload: Data) { self.payload = payload }
        func read(at offset: Int64, count: Int) throws -> Data {
            guard offset >= 0, offset < Int64(payload.count), count > 0 else { return Data() }
            let start = Int(offset)
            let end = min(payload.count, start + count)
            return payload.subdata(in: start..<end)
        }
        func cancel() {}
    }

    func testPacketQueueDequeuedBytesMonotonicAcrossFlush() {
        let q = PacketQueue(timeBase: AVRational(num: 1, den: 1000))
        XCTAssertEqual(q.dequeuedBytes, 0)

        q.put(Self.makePacket(byteCount: 1200))
        q.put(Self.makePacket(byteCount: 800))
        XCTAssertEqual(q.bytes, 2000)

        guard case .packet(let first, _)? = q.get(timeout: 1) else {
            return XCTFail("Expected first packet")
        }
        XCTAssertEqual(first.size, 1200)
        XCTAssertEqual(q.dequeuedBytes, 1200)

        // Flush clears queued bytes but preserves monotonic dequeuedBytes across seeks.
        q.flush()
        XCTAssertEqual(q.bytes, 0)
        XCTAssertEqual(q.dequeuedBytes, 1200)

        guard case .flush? = q.get(timeout: 1) else {
            return XCTFail("Expected flush marker")
        }
        XCTAssertEqual(q.dequeuedBytes, 1200)

        q.put(Self.makePacket(byteCount: 500))
        guard case .packet(let second, _)? = q.get(timeout: 1) else {
            return XCTFail("Expected post-flush packet")
        }
        XCTAssertEqual(second.size, 500)
        XCTAssertEqual(q.dequeuedBytes, 1700)
    }

    func testPlaybackStatsCodableRoundTripAndLegacyDefaults() throws {
        var stats = PlaybackStats()
        stats.container = "Matroska / WebM"
        stats.demuxer = "matroska,webm"
        stats.videoWidth = 3840
        stats.videoHeight = 2160
        stats.videoCodec = "HEVC"
        stats.audioCodec = "EAC3"
        stats.colorInfo = "BT2020 / PQ / BT2020NC / 10-bit"
        stats.containerBitrate = 24_500_000
        stats.videoStreamBitrate = 22_000_000
        stats.audioStreamBitrate = 768_000
        stats.videoBytesConsumed = 12_345_678
        stats.audioBytesConsumed = 456_789
        stats.demuxBytesRead = 13_000_000
        stats.videoBufferedSeconds = 18.4
        stats.audioBufferedSeconds = 19.2
        stats.videoQueueBytes = 4_000_000
        stats.audioQueueBytes = 120_000
        stats.cacheMemoryLimit = 128 << 20
        stats.cacheDiskLimit = 2048 << 20
        stats.cacheMode = "automatic"
        stats.isNetworkSource = true
        stats.volumePercent = 85
        stats.isMuted = false
        stats.loudnessNormalized = true

        let encoded = try JSONEncoder().encode(stats)
        let decoded = try JSONDecoder().decode(PlaybackStats.self, from: encoded)
        XCTAssertEqual(decoded.videoWidth, 3840)
        XCTAssertEqual(decoded.videoHeight, 2160)
        XCTAssertEqual(decoded.videoCodec, "HEVC")
        XCTAssertEqual(decoded.audioCodec, "EAC3")
        XCTAssertEqual(decoded.colorInfo, "BT2020 / PQ / BT2020NC / 10-bit")
        XCTAssertEqual(decoded.containerBitrate, 24_500_000)
        XCTAssertEqual(decoded.videoBytesConsumed, 12_345_678)
        XCTAssertEqual(decoded.videoBufferedSeconds, 18.4, accuracy: 0.001)
        XCTAssertEqual(decoded.cacheMode, "automatic")
        XCTAssertEqual(decoded.isNetworkSource, true)
        XCTAssertEqual(decoded.volumePercent, 85)
        XCTAssertEqual(decoded.loudnessNormalized, true)

        // Legacy partial JSON without the new fields should decode cleanly with defaults.
        let legacyJSON = #"{"container":"MP4","demuxer":"mov,mp4","bufferedSeconds":12.5}"#.data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(PlaybackStats.self, from: legacyJSON)
        XCTAssertEqual(legacyDecoded.container, "MP4")
        XCTAssertEqual(legacyDecoded.bufferedSeconds, 12.5, accuracy: 0.001)
        XCTAssertEqual(legacyDecoded.volumePercent, 100)
        XCTAssertEqual(legacyDecoded.isNetworkSource, false)
        XCTAssertEqual(legacyDecoded.videoBytesConsumed, 0)
    }

    func testDemuxerStreamBufferStatsTracksQueueAndConsumption() throws {
        var opts = OpenOptions()
        opts.source = InMemoryByteSource(Self.makeSilentWAV(durationSeconds: 3))
        opts.formatHint = "wav"
        opts.useCachingInput = false

        let demuxer = try Demuxer(url: "mem://stats-test.wav", options: opts)
        defer { demuxer.stop() }
        guard let audioIdx = demuxer.info.audioStreams.first?.index else {
            return XCTFail("Expected audio stream in synthetic WAV")
        }
        let q = demuxer.queue(for: audioIdx)
        demuxer.start()

        let deadline = Date().addingTimeInterval(3.0)
        while !demuxer.reachedEOF && q.count == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(demuxer.totalBytesRead, 0)

        let beforeConsume = demuxer.streamBufferStats(videoIndex: nil, audioIndex: audioIdx)
        XCTAssertGreaterThan(beforeConsume.audioQueueBytes, 0)
        XCTAssertGreaterThan(beforeConsume.audioBufferedSeconds, 0)
        XCTAssertEqual(beforeConsume.audioDequeuedBytes, 0)

        if case .packet? = q.get(timeout: 1.0) {
            let afterConsume = demuxer.streamBufferStats(videoIndex: nil, audioIndex: audioIdx)
            XCTAssertGreaterThan(afterConsume.audioDequeuedBytes, 0)
        } else {
            XCTFail("Expected dequeued audio packet")
        }
    }
}
