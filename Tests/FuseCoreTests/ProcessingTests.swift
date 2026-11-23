import CFFmpeg
import AudioToolbox
import Foundation
import XCTest
@testable import FuseCore

final class ProcessingTests: XCTestCase {
    func testHDR10PlusCurveEndpointsMonotonicityAndFallback() throws {
        var raw = AVDynamicHDRPlus(); raw.num_windows = 1
        raw.params.0.tone_mapping_flag = 1
        raw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        raw.params.0.knee_point_x = AVRational(num: 1, den: 4); raw.params.0.knee_point_y = AVRational(num: 1, den: 2)
        raw.params.0.num_bezier_curve_anchors = 2
        raw.params.0.bezier_curve_anchors.0 = AVRational(num: 1, den: 3)
        raw.params.0.bezier_curve_anchors.1 = AVRational(num: 2, den: 3)
        let curve = try XCTUnwrap(HDR10PlusMetadata(raw))
        XCTAssertEqual(curve.mapped(0), 0, accuracy: 1e-8)
        XCTAssertEqual(curve.mapped(0.25), 0.5, accuracy: 1e-8)
        XCTAssertEqual(curve.mapped(1), 1, accuracy: 1e-8)
        var previous = 0.0
        for i in 0...1000 { let value = curve.mapped(Double(i) / 1000); XCTAssertGreaterThanOrEqual(value, previous); previous = value }
        raw.num_windows = 0; XCTAssertNil(HDR10PlusMetadata(raw))
        raw.num_windows = 1; raw.params.0.tone_mapping_flag = 0; XCTAssertNil(HDR10PlusMetadata(raw))
    }
    func testPCMAmplificationUsesLimiterWithoutTimingDrift() throws {
        let processor = PCMProcessor()
        var settings = AudioProcessingSettings(); settings.gain = 3
        let samples = [Float](repeating: 0.5, count: 4800 * 2)
        let input = samples.withUnsafeBytes { Data($0) }
        var output: [(Data, Double)] = []
        for i in 0..<5 { output += try processor.process(input, rate: 48000, channels: 2, pts: Double(i) * 0.1, settings: settings) }
        output += processor.finish()
        XCTAssertFalse(output.isEmpty)
        let count = output.reduce(0) { $0 + $1.0.count / 8 }
        XCTAssertEqual(count, 24000)
        XCTAssertEqual(output.first!.1, 0, accuracy: 1.0 / 48000)
        let peak = output.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }.map(abs).max()!
        XCTAssertLessThanOrEqual(peak, 1)
        XCTAssertGreaterThan(peak, 0.9)
    }
    func testBoostSwitchesPassthroughToPCM() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = PlayerEngine(); defer { engine.close() }
        var request = PlayerEngine.OpenRequest(url: root.appendingPathComponent("Samples/Engine/eac3_51.mkv").path)
        request.autoplay = false
        try engine.open(request)
        let deadline = Date().addingTimeInterval(5)
        while engine.state != .paused, Date() < deadline { usleep(2000) }
        XCTAssertNotNil(engine.passthrough)
        engine.setVolume(3)
        XCTAssertNil(engine.passthrough)
        XCTAssertNotNil(engine.audioDecoder)
        engine.close()
    }
    func testCancellationTokenIsIdempotentAndLateSubscriptionsRun() {
        let token = CancellationToken()
        let lock = NSLock(); var calls = 0
        token.onCancel { lock.lock(); calls += 1; lock.unlock() }
        token.cancel(); token.cancel()
        token.onCancel { lock.lock(); calls += 1; lock.unlock() }
        XCTAssertTrue(token.isCancelled); XCTAssertEqual(calls, 2)
    }

    func testMultiwindowHDR10PlusPreservesOriginalPayloadForSystem() throws {
        var raw = AVDynamicHDRPlus(); raw.application_version = 1; raw.num_windows = 2
        raw.targeted_system_display_maximum_luminance = AVRational(num: 1000, den: 1)
        raw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        raw.params.1 = raw.params.0
        var bytes: UnsafeMutablePointer<UInt8>?; var size = 0
        XCTAssertEqual(av_dynamic_hdr_plus_to_t35(&raw, &bytes, &size), 0)
        let pointer = try XCTUnwrap(bytes); defer { av_free(pointer) }
        let payload = Data([0xB5, 0, 0x3C, 0, 1, 4]) + Data(bytes: pointer, count: size)
        XCTAssertLessThan(payload.count, 255)
        var unescaped = Data([4, UInt8(payload.count)]); unescaped.append(payload); unescaped.append(0x80)
        var nalu = Data([39 << 1, 1]); var zeroes = 0
        for byte in unescaped {
            if zeroes >= 2 && byte <= 3 { nalu.append(3); zeroes = 0 }
            nalu.append(byte); zeroes = byte == 0 ? zeroes + 1 : 0
        }
        XCTAssertEqual(HDR10PlusMetadata.t35Payload(fromHEVC: [nalu]), payload)
        XCTAssertNil(HDR10PlusMetadata.fromHEVC([nalu])) // Metal explicitly falls back rather than inventing window geometry.
    }

    func testHDR10Plus1080pPixelCoordinatesAndT35Parsing() throws {
        var raw = AVDynamicHDRPlus(); raw.application_version = 1; raw.num_windows = 2
        raw.targeted_system_display_maximum_luminance = AVRational(num: 1000, den: 1)
        raw.params.0.tone_mapping_flag = 1
        raw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        raw.params.0.knee_point_x = AVRational(num: 1, den: 4)
        raw.params.0.knee_point_y = AVRational(num: 1, den: 2)
        raw.params.0.num_bezier_curve_anchors = 1
        raw.params.0.bezier_curve_anchors.0 = AVRational(num: 1, den: 2)
        raw.params.0.window_upper_left_corner_x = AVRational(num: 0, den: 1)
        raw.params.0.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        raw.params.0.window_lower_right_corner_x = AVRational(num: 1920, den: 1)
        raw.params.0.window_lower_right_corner_y = AVRational(num: 1080, den: 1)

        raw.params.1 = raw.params.0
        raw.params.1.window_upper_left_corner_x = AVRational(num: 960, den: 1)
        raw.params.1.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        raw.params.1.window_lower_right_corner_x = AVRational(num: 1920, den: 1)
        raw.params.1.window_lower_right_corner_y = AVRational(num: 1080, den: 1)

        var bytes: UnsafeMutablePointer<UInt8>?; var size = 0
        XCTAssertEqual(av_dynamic_hdr_plus_to_t35(&raw, &bytes, &size), 0)
        let pointer = try XCTUnwrap(bytes); defer { av_free(pointer) }
        let payload = Data([0xB5, 0, 0x3C, 0, 1, 4]) + Data(bytes: pointer, count: size)
        var unescaped = Data([4, UInt8(payload.count)]); unescaped.append(payload); unescaped.append(0x80)
        var nalu = Data([39 << 1, 1]); var zeroes = 0
        for byte in unescaped {
            if zeroes >= 2 && byte <= 3 { nalu.append(3); zeroes = 0 }
            nalu.append(byte); zeroes = byte == 0 ? zeroes + 1 : 0
        }

        let parsed = try XCTUnwrap(HDR10PlusMetadata.fromHEVC([nalu], frameSize: CGSize(width: 1920, height: 1080)))
        XCTAssertEqual(parsed.windows.count, 2)
        XCTAssertEqual(parsed.windows[0].bounds, SIMD4<Float>(0, 0, 1, 1))
        XCTAssertEqual(parsed.windows[1].bounds, SIMD4<Float>(0.5, 0, 1, 1))

        // Safe empty/invalid validation guards (cannot bypass validation via init(windows:))
        XCTAssertNil(HDR10PlusMetadata(validatingWindows: []))
        XCTAssertNil(HDR10PlusMetadata(windows: []))
        XCTAssertNil(HDR10PlusMetadata(windows: [HDR10PlusWindow(windowIndex: 0, peak: 1000, kneeX: 0.5, kneeY: 0.5, anchors: [0.8, 0.2])]))
        XCTAssertNil(HDR10PlusMetadata(windows: [HDR10PlusWindow(windowIndex: 0, peak: -10, kneeX: 0.5, kneeY: 0.5, anchors: [])]))

        // Explicit pixel vs normalized coordinate space distinction
        var smallCoord = AVDynamicHDRPlus(); smallCoord.num_windows = 2
        smallCoord.params.0.tone_mapping_flag = 1
        smallCoord.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        smallCoord.params.0.knee_point_x = AVRational(num: 1, den: 4); smallCoord.params.0.knee_point_y = AVRational(num: 1, den: 2)
        smallCoord.params.0.window_upper_left_corner_x = AVRational(num: 0, den: 1)
        smallCoord.params.0.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        smallCoord.params.0.window_lower_right_corner_x = AVRational(num: 1, den: 1)
        smallCoord.params.0.window_lower_right_corner_y = AVRational(num: 1, den: 1)
        smallCoord.params.1 = smallCoord.params.0
        smallCoord.params.1.window_upper_left_corner_x = AVRational(num: 0, den: 1)
        smallCoord.params.1.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        smallCoord.params.1.window_lower_right_corner_x = AVRational(num: 1, den: 1)
        smallCoord.params.1.window_lower_right_corner_y = AVRational(num: 1, den: 1)
        let normParsed = try XCTUnwrap(HDR10PlusMetadata(smallCoord, frameSize: CGSize(width: 100, height: 100), coordinateSpace: .normalized))
        let pixParsed = try XCTUnwrap(HDR10PlusMetadata(smallCoord, frameSize: CGSize(width: 100, height: 100), coordinateSpace: .pixel))
        XCTAssertEqual(normParsed.window(at: 1)?.bounds.z ?? 0, 1.0, accuracy: 1e-5)
        XCTAssertEqual(pixParsed.window(at: 1)?.bounds.z ?? 0, 0.01, accuracy: 1e-5)

        // Window 0 missing tone_mapping_flag should NOT promote window 1 to global window 0
        raw.params.0.tone_mapping_flag = 0
        let win1Only = try XCTUnwrap(HDR10PlusMetadata(raw, frameSize: CGSize(width: 1920, height: 1080)))
        XCTAssertFalse(win1Only.hasGlobalCurve)
        XCTAssertNil(win1Only.globalWindow)
        XCTAssertEqual(win1Only.windows.count, 1)
        XCTAssertEqual(win1Only.windows[0].windowIndex, 1)
        XCTAssertEqual(win1Only.window(at: 1)?.bounds, SIMD4<Float>(0.5, 0, 1, 1))
    }

    func testMissingParameterSetsFailWithoutCrashing() {
        XCTAssertThrowsError(try CompressedVideoFormat.make(codec: AV_CODEC_ID_HEVC, width: 64, height: 64, configuration: Data()))
        XCTAssertThrowsError(try CompressedVideoFormat.make(codec: AV_CODEC_ID_H264, width: 64, height: 64, configuration: Data([0, 0, 1, 0x67, 1])))
    }

    func testSevenPointOneKeepsSideAndRearChannelsDistinct() {
        var layout = AVChannelLayout(); av_channel_layout_default(&layout, 8)
        defer { av_channel_layout_uninit(&layout) }
        XCTAssertEqual(AudioChannelMapping.labels(for: layout), [kAudioChannelLabel_Left, kAudioChannelLabel_Right,
            kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen, kAudioChannelLabel_RearSurroundLeft,
            kAudioChannelLabel_RearSurroundRight, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround])
    }

    func testCenterBoostDoesNotBoostLFEInTwoPointOne() throws {
        let processor = PCMProcessor(); var settings = AudioProcessingSettings()
        settings.centerBoostDB = 20; settings.limiter = false
        var layout = AVChannelLayout(); av_channel_layout_default(&layout, 3)
        defer { av_channel_layout_uninit(&layout) }
        XCTAssertLessThan(av_channel_layout_index_from_channel(&layout, AV_CHAN_FRONT_CENTER), 0)
        let input = [Float](repeating: 0.1, count: 300)
        let result = try processor.process(input.withUnsafeBytes { Data($0) }, rate: 48000, channels: 3, pts: 0, settings: settings) + processor.finish()
        let samples = result.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        XCTAssertEqual(samples.count, 300)
        for value in samples { XCTAssertEqual(value, 0.1, accuracy: 0.00001) }
    }

    func testNightModeCompressesLoudTransientsAndRespectsLimiter() throws {
        let processor = PCMProcessor()
        var settings = AudioProcessingSettings()
        settings.nightMode = true
        // Feed 0.4s quiet (0.04) followed by 0.4s loud (0.9) at 48kHz stereo
        let quiet = [Float](repeating: 0.04, count: 4800 * 2)
        let loud = [Float](repeating: 0.90, count: 4800 * 2)
        var out: [(Data, Double)] = []
        for _ in 0..<4 {
            out += try processor.process(quiet.withUnsafeBytes { Data($0) }, rate: 48000, channels: 2, pts: 0, settings: settings)
        }
        for _ in 0..<4 {
            out += try processor.process(loud.withUnsafeBytes { Data($0) }, rate: 48000, channels: 2, pts: 0.4, settings: settings)
        }
        out += processor.finish()
        let samples = out.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        XCTAssertEqual(samples.count, 8 * 4800 * 2)
        let peak = samples.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(peak, 1.0)
        // Quiet tail should be boosted / loud tail compressed relative to raw 0.90/0.04 = 22.5x
        let quietAvg = samples.prefix(4800 * 2).map(abs).reduce(0, +) / Float(4800 * 2)
        let loudAvg = samples.suffix(4800 * 2).map(abs).reduce(0, +) / Float(4800 * 2)
        XCTAssertGreaterThan(quietAvg, 0.04)
        XCTAssertLessThan(loudAvg / max(quietAvg, 1e-5), 22.5)
    }

    func testNativeChannelLayoutPreservation() throws {
        var layout = AVChannelLayout()
        XCTAssertGreaterThanOrEqual(av_channel_layout_from_string(&layout, "5.1"), 0)
        defer { av_channel_layout_uninit(&layout) }
        let labels = AudioChannelMapping.labels(for: layout)
        XCTAssertEqual(labels, [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
                                kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround])
        let processor = PCMProcessor()
        var settings = AudioProcessingSettings()
        settings.nightMode = true
        let input = (0..<(4800 * 6)).map { Float($0 % 6) * 0.1 }
        let result = try processor.process(input.withUnsafeBytes { Data($0) }, rate: 48000, channels: 6, pts: 0, settings: settings, layoutName: "5.1") + processor.finish()
        let count = result.reduce(0) { $0 + $1.0.count / (4 * 6) }
        XCTAssertEqual(count, 4800)
    }

    func testAudioEqualizerBoostsTargetBand() throws {
        let rate = 48000
        let count = 9600
        // 60 Hz mono sine wave at amplitude 0.1
        let input: [Float] = (0..<count).map { i in
            0.1 * sin(2 * Float.pi * 60 * Float(i) / Float(rate))
        }
        let processor = PCMProcessor()
        var flat = AudioProcessingSettings()
        flat.equalizer = AudioEqualizer(preset: .flat)
        XCTAssertFalse(flat.requiresPCM)

        var bass = AudioProcessingSettings()
        bass.equalizer = AudioEqualizer(preset: .bassBoost)
        XCTAssertTrue(bass.requiresPCM)

        let out = try processor.process(input.withUnsafeBytes { Data($0) }, rate: rate, channels: 1, pts: 0, settings: bass) + processor.finish()
        let samples = out.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        XCTAssertEqual(samples.count, count)
        let tail = samples.suffix(4800)
        let rmsOut = sqrt(tail.map { Double($0 * $0) }.reduce(0, +) / Double(tail.count))
        let rmsIn = 0.1 / sqrt(2.0)
        XCTAssertGreaterThan(rmsOut, rmsIn * 1.35)
        XCTAssertLessThanOrEqual(samples.map(abs).max() ?? 0, 1.0)
    }
}
