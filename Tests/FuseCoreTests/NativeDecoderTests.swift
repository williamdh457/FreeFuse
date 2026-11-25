import CFFmpeg
import CoreGraphics
import CoreVideo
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

    private func adjacentRowLumaDiff(_ frame: VideoFrame) throws -> Double {
        if let pb = frame.pixelBuffer {
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
            let w = CVPixelBufferGetWidthOfPlane(pb, 0)
            let h = CVPixelBufferGetHeightOfPlane(pb, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pb, 0)).assumingMemoryBound(to: UInt8.self)
            var sum = 0.0
            var count = 0
            for y in (h / 4)..<(3 * h / 4 - 1) {
                let row0 = base.advanced(by: y * stride)
                let row1 = base.advanced(by: (y + 1) * stride)
                for x in Swift.stride(from: w / 4, to: 3 * w / 4, by: 2) {
                    sum += abs(Double(row0[x]) - Double(row1[x]))
                    count += 1
                }
            }
            return sum / Double(max(1, count))
        }
        let f = try XCTUnwrap(frame.frame)
        let fp = f.ptr.pointee
        let w = Int(fp.width), h = Int(fp.height)
        let stride = Int(fp.linesize_at(0))
        let base = try XCTUnwrap(fp.data_ptr(0))
        var sum = 0.0
        var count = 0
        for y in (h / 4)..<(3 * h / 4 - 1) {
            let row0 = base.advanced(by: y * stride)
            let row1 = base.advanced(by: (y + 1) * stride)
            for x in Swift.stride(from: w / 4, to: 3 * w / 4, by: 2) {
                sum += abs(Double(row0[x]) - Double(row1[x]))
                count += 1
            }
        }
        return sum / Double(max(1, count))
    }

    private func synthesizeInterlaced1080i(codecArgs: [String], to url: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = [
            "-y", "-v", "error",
            "-f", "lavfi", "-i", "color=c=black:s=1920x1080:r=50:d=0.6,geq=lum='if(lt(mod(X-T*240\\,240)\\,120)\\,235\\,16)':cb=128:cr=128",
            "-vf", "tinterlace=interleave_top,setfield=tff"
        ] + codecArgs + ["-pix_fmt", "yuv420p", url.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw XCTSkip("ffmpeg unavailable for interlaced fixture synthesis")
        }
    }

    private func decodeAllFrames(url: URL, preference: DecoderPreference, deinterlace: DeinterlaceMode) throws -> (decoder: VideoDecoder, frames: [VideoFrame]) {
        let demuxer = try Demuxer(url: url.path)
        let vIdx = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
        XCTAssertTrue(demuxer.info.streams[vIdx].isInterlaced)
        let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true, preference: preference, deinterlaceMode: deinterlace)
        decoder.start()
        demuxer.start()
        defer {
            demuxer.stop()
            decoder.stop()
        }
        var frames: [VideoFrame] = []
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let failure = decoder.failure ?? demuxer.failure { throw failure }
            guard let item = decoder.output.get(timeout: 0.1) else { continue }
            switch item {
            case .frame(let f): frames.append(f)
            case .eof: return (decoder, frames)
            }
        }
        XCTFail("Timed out decoding interlaced fixture")
        return (decoder, frames)
    }

    func testNativeVTHEVC1080iDeinterlacesAndDoublesFieldRate() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ff-hevc-1080i-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try synthesizeInterlaced1080i(
            codecArgs: ["-c:v", "libx265", "-preset", "ultrafast", "-x265-params", "interlace=tff:log-level=error"],
            to: tmp
        )

        // Active deinterlacing (.bwdif -> yadif_videotoolbox send_field) on nativeVT hardware decode
        let (decOn, framesOn) = try decodeAllFrames(url: tmp, preference: .nativeVT, deinterlace: .bwdif)
        XCTAssertEqual(decOn.stats.decoderName, "native VideoToolbox")
        XCTAssertTrue(decOn.stats.hardware)
        XCTAssertTrue(decOn.stats.deinterlacing)
        XCTAssertGreaterThanOrEqual(framesOn.count, 26, "25i -> 50p field-rate output expected ~28-30 frames")
        let midOn = framesOn[framesOn.count / 2]
        XCTAssertFalse(midOn.isInterlaced)
        XCTAssertEqual(midOn.fieldOrder, .progressive)
        XCTAssertEqual(midOn.duration, 0.02, accuracy: 0.005)
        let diffOn = try adjacentRowLumaDiff(midOn)
        XCTAssertLessThan(diffOn, 2.0, "Deinterlaced HEVC 1080i still has combing artifacts: \(diffOn)")

        // Control group with deinterlacing disabled
        let (decOff, framesOff) = try decodeAllFrames(url: tmp, preference: .nativeVT, deinterlace: .off)
        XCTAssertFalse(decOff.stats.deinterlacing)
        XCTAssertLessThanOrEqual(framesOff.count, 16)
        let midOff = framesOff[framesOff.count / 2]
        XCTAssertTrue(midOff.isInterlaced)
        let diffOff = try adjacentRowLumaDiff(midOff)
        XCTAssertGreaterThan(diffOff, 5.0, "Control frame expected interlaced combing > 5.0, got \(diffOff)")
    }

    func testH264MBAFF1080iDeinterlacesUnderAutomaticDecoder() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ff-h264-1080i-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try synthesizeInterlaced1080i(
            codecArgs: ["-c:v", "libx264", "-preset", "ultrafast", "-flags", "+ilme+ildct", "-field_order", "tt"],
            to: tmp
        )

        let engine = PlayerEngine()
        defer { engine.close() }
        var req = PlayerEngine.OpenRequest(url: tmp.path)
        req.autoplay = false
        req.decoderPreference = .automatic
        try engine.open(req)
        let deadline = Date().addingTimeInterval(5)
        while engine.state != .paused, Date() < deadline {
            if case .failed(let msg) = engine.state { XCTFail("Playback failed: \(msg)"); return }
            usleep(5000)
        }
        XCTAssertEqual(engine.state, .paused)

        let (dec, frames) = try decodeAllFrames(url: tmp, preference: .automatic, deinterlace: .bwdif)
        XCTAssertTrue(dec.stats.deinterlacing)
        XCTAssertGreaterThanOrEqual(frames.count, 26)
        let mid = frames[frames.count / 2]
        XCTAssertFalse(mid.isInterlaced)
        XCTAssertEqual(mid.fieldOrder, .progressive)
        let diff = try adjacentRowLumaDiff(mid)
        XCTAssertLessThan(diff, 2.0, "Deinterlaced H.264 MBAFF still has combing artifacts: \(diff)")
    }
}
