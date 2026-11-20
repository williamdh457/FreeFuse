import CoreGraphics
import Foundation
import XCTest
@testable import FuseCore

final class NativeDecoderTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    private func frame(_ path: String, software: Bool = false, at time: Double = 3) throws -> (PlayerEngine, VideoFrame) {
        let engine = PlayerEngine()
        var request = PlayerEngine.OpenRequest(url: root.appendingPathComponent(path).path)
        request.autoplay = false; request.startTime = time
        request.hardwareDecoding = !software; request.decoderPreference = software ? .software : .nativeVT
        try engine.open(request)
        let deadline = Date().addingTimeInterval(5)
        while engine.state != .paused, Date() < deadline {
            if case .failed(let message) = engine.state { engine.close(); throw FFError(code: -1, context: message) }
            usleep(5000)
        }
        guard let frame = engine.presenter.current else { engine.close(); throw FFError(code: -1, context: "no frame") }
        return (engine, frame)
    }
    func testNativeH264AccurateSeekAndLifecycle() throws {
        let (engine, first) = try frame("Samples/Engine/avsync.mp4")
        defer { engine.close() }
        XCTAssertEqual(engine.stats.videoDecoder, "native VideoToolbox")
        XCTAssertTrue(engine.stats.hardwareDecoding)
        XCTAssertEqual(first.pts, 3, accuracy: 1.0 / 60)
        for target in [0.5, 7.3, 2.0, 9.9] {
            engine.seek(to: target)
            let deadline = Date().addingTimeInterval(3)
            while engine.state != .paused, Date() < deadline { usleep(2000) }
            let f = try XCTUnwrap(engine.presenter.current)
            XCTAssertLessThanOrEqual(f.pts, target + 0.002)
            XCTAssertGreaterThan(f.pts + f.duration, target - 0.002)
        }
        for n in 0..<15 { engine.seek(to: Double(n % 9)) }
        engine.close()
        XCTAssertEqual(engine.state, .idle)
    }
    func testNativeHDR10() throws {
        let (engine, frame) = try frame("Samples/Movies/Dune.Part.Two.2024.2160p.HDR10.mkv")
        defer { engine.close() }
        XCTAssertEqual(frame.color.transfer, .pq)
        XCTAssertEqual(frame.color.primaries, .bt2020)
        XCTAssertEqual(frame.color.bitDepth, 10)
    }
    func testNativeAV1AndP8() throws {
        let (av1, frame) = try frame("Samples/Engine/av1.mkv", at: 2)
        XCTAssertTrue(av1.stats.hardwareDecoding); XCTAssertNotNil(frame.pixelBuffer); av1.close()
        let (dv, p8) = try self.frame("Samples/DolbyVision/Test Jellyfin 1080p DV P8.1.mp4")
        XCTAssertNotNil(p8.nativeDovi); XCTAssertEqual(p8.color.transfer, .pq); dv.close()
    }
    func testNativeDVMetadataMatchesSoftware() throws {
        let path = "Samples/DolbyVision/Test Jellyfin 1080p DV P5.mp4"
        let (native, nf) = try frame(path); defer { native.close() }
        let (software, sf) = try frame(path, software: true); defer { software.close() }
        let metadata = try XCTUnwrap(nf.nativeDovi)
        let reference = DoviParams.bytes(from: try XCTUnwrap(sf.doviMetadata)).0
        XCTAssertEqual(metadata.shaderBytes.count, reference.count)
        let actual = metadata.shaderBytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let expected = reference.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        // Compare matrices and the coefficients actually selected by this sample; unused padding is irrelevant.
        for i in actual.indices { XCTAssertEqual(actual[i], expected[i], accuracy: 0.0001, "RPU float \(i)") }
        XCTAssertEqual(nf.color.primaries, .bt2020)
    }

    func testProfile5StillReshapesWhenDVAndHDRAreDisabled() throws {
        let (engine, frame) = try frame("Samples/DolbyVision/Test Jellyfin 1080p DV P5.mp4")
        defer { engine.close() }
        let renderer = OffscreenRenderer(); renderer.renderer.settings.hdrEnabled = false
        let reference = try renderer.render(frame, size: CGSize(width: 128, height: 72))
        renderer.renderer.settings.dolbyVisionEnabled = false
        let result = try renderer.render(frame, size: CGSize(width: 128, height: 72))
        XCTAssertFalse(renderer.renderer.outputConfig(for: frame.color, display: .init(headroom: 4)).wantsEDR)
        XCTAssertEqual(reference.dataProvider?.data as Data?, result.dataProvider?.data as Data?)
    }

    private func linearPixels(_ image: CGImage) throws -> [Float] {
        XCTAssertEqual(image.bitsPerComponent, 16)
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        return data.withUnsafeBytes { raw in
            (0..<image.height).flatMap { y in
                let row = raw.baseAddress!.advanced(by: y * image.bytesPerRow).assumingMemoryBound(to: Float16.self)
                return (0..<image.width * 4).map { Float(row[$0]) }
            }
        }
    }

    func testHDRAndDVRenderedPixelsAcrossHeadroomsAndSeek() throws {
        let paths = ["Samples/Quality/video/hevc_hlg.mkv",
                     "Samples/DolbyVision/Test Jellyfin 1080p DV P5.mp4",
                     "Samples/DolbyVision/Test Jellyfin 1080p DV P8.1.mp4"]
        for path in paths {
            let target = path.contains("hevc_hlg") ? 1.0 : 5.0
            let (native, nf) = try frame(path, at: target); defer { native.close() }
            let (software, sf) = try frame(path, software: true, at: target); defer { software.close() }
            XCTAssertEqual(nf.pts, sf.pts, accuracy: 0.001)
            let off = OffscreenRenderer()
            var initial: [Float] = []
            for headroom in [1.0, 1.02, 2, 4, 8] {
                let caps = DisplayCapabilities(headroom: headroom)
                let hw = try linearPixels(off.render(nf, display: caps, size: CGSize(width: 128, height: 72)))
                let sw = try linearPixels(off.render(sf, display: caps, size: CGSize(width: 128, height: 72)))
                XCTAssertTrue(hw.allSatisfy { $0.isFinite && $0 >= -0.001 && $0 <= Float(headroom) + 0.01 }, "\(path) h=\(headroom)")
                let mse = zip(hw, sw).reduce(0.0) { $0 + pow(Double($1.0 - $1.1), 2) } / Double(hw.count)
                let psnr = -10 * log10(max(mse, 1e-20) / (headroom * headroom))
                XCTAssertGreaterThan(psnr, 45, "hardware/software \(path) h=\(headroom), PSNR \(psnr)")
                if headroom == 2 { initial = hw }
            }
            // Returning to the same frame after backward/forward seeks must not retain another RPU.
            for seek in [target + 0.5, 0.0, target] {
                native.seek(to: seek)
                let deadline = Date().addingTimeInterval(5)
                while native.state != .paused, Date() < deadline { usleep(2000) }
                XCTAssertEqual(native.state, .paused)
            }
            let revisited = try XCTUnwrap(native.presenter.current)
            XCTAssertEqual(revisited.pts, nf.pts, accuracy: 0.001)
            let pixels = try linearPixels(off.render(revisited, display: .init(headroom: 2), size: CGSize(width: 128, height: 72)))
            XCTAssertEqual(pixels, initial, "seek history changed \(path) pixels")
        }
    }
}
