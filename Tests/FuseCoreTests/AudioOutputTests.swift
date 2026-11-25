import AVFoundation
import CoreMedia
import XCTest
@testable import FuseCore

final class AudioOutputTests: XCTestCase {
    private func frame(serial: Int = 0, pts: Double = 0, channels: Int = 2, rate: Int = 48000,
                       samples: [Float]? = nil, labels: [AudioChannelLabel] = []) -> AudioFrame {
        let values = samples ?? [Float](repeating: 0.1, count: 1024 * channels)
        return AudioFrame(data: values.withUnsafeBytes { Data($0) }, sampleRate: rate, channels: channels,
                          pts: pts, serial: serial, channelLabels: labels)
    }
    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline { if condition() { return }; usleep(2000) }
        XCTFail("condition not reached", file: file, line: line)
    }
    func testPCMBufferContainsInterleavedSamplesAndExactTimestamp() throws {
        var builder = AudioSampleBufferBuilder()
        for channels in [1, 2, 6, 8] {
            let f = frame(pts: 12.25, channels: channels)
            let sb = try builder.make(f, delay: 0.125)
            XCTAssertEqual(CMSampleBufferGetNumSamples(sb), 1024)
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sb).seconds, 12.375, accuracy: 1e-8)
            let desc = try XCTUnwrap(CMSampleBufferGetFormatDescription(sb))
            let asbd = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(desc)).pointee
            XCTAssertEqual(asbd.mChannelsPerFrame, UInt32(channels))
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sb))
            var actual = Data(count: f.data.count)
            let status = actual.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            XCTAssertEqual(status, noErr); XCTAssertEqual(actual, f.data)
        }
    }
    func testInvalidPCMIsReportedInsteadOfDroppedOrSubmitted() {
        var builder = AudioSampleBufferBuilder()
        for f in [frame(rate: 0), frame(samples: []), frame(pts: .nan), frame(samples: [.nan, 0]),
                  frame(samples: [.infinity, 0]), frame(samples: [0]), frame(labels: [kAudioChannelLabel_Left])] {
            XCTAssertThrowsError(try builder.make(f))
        }
    }
    func testSevenPointOneSampleBufferKeepsSideAndRearLabels() throws {
        var builder = AudioSampleBufferBuilder()
        let labels: [AudioChannelLabel] = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
            kAudioChannelLabel_LFEScreen, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        let sb = try builder.make(frame(channels: 8, labels: labels))
        let desc = try XCTUnwrap(CMSampleBufferGetFormatDescription(sb))
        var size = 0
        let layout = try XCTUnwrap(CMAudioFormatDescriptionGetChannelLayout(desc, sizeOut: &size))
        XCTAssertEqual(layout.pointee.mNumberChannelDescriptions, 8)
        let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        let descriptions = UnsafeRawPointer(layout).advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
        XCTAssertEqual((0..<8).map { descriptions[$0].mChannelLabel }, labels)
    }

    func testAudioOutputDiagnosticsEncodesAndDecodesOutputDeviceUID() throws {
        var diag = AudioOutputDiagnostics()
        XCTAssertNil(diag.outputDeviceUID)
        diag.outputDeviceUID = "AppleUSBAudioEngine:TestDAC:1234"
        let data = try JSONEncoder().encode(diag)
        let decoded = try JSONDecoder().decode(AudioOutputDiagnostics.self, from: data)
        XCTAssertEqual(decoded.outputDeviceUID, "AppleUSBAudioEngine:TestDAC:1234")
    }

    // MARK: - Real AudioOutput / PlayerEngine Session Tests (touch CoreAudio/AVFoundation; defer when audio hardware tests are disabled)

    func testOutputDeviceUIDPersistsAcrossFlushAndClearInput() {
        let out = AudioOutput(clock: MasterClock())
        out.volume = 0
        out.outputDeviceUID = "Mock-USB-DAC-UID"
        XCTAssertEqual(out.outputDeviceUID, "Mock-USB-DAC-UID")
        XCTAssertEqual(out.renderer.audioOutputDeviceUniqueID, "Mock-USB-DAC-UID")
        XCTAssertEqual(out.diagnostics.outputDeviceUID, "Mock-USB-DAC-UID")

        out.flush(serial: 1)
        XCTAssertEqual(out.outputDeviceUID, "Mock-USB-DAC-UID")
        XCTAssertEqual(out.diagnostics.outputDeviceUID, "Mock-USB-DAC-UID")

        let q = FrameQueue<AudioFrame>(capacity: 4)
        out.attach(q)
        out.detach()
        XCTAssertEqual(out.outputDeviceUID, "Mock-USB-DAC-UID")
        XCTAssertEqual(out.renderer.audioOutputDeviceUniqueID, "Mock-USB-DAC-UID")
        XCTAssertEqual(out.diagnostics.outputDeviceUID, "Mock-USB-DAC-UID")

        out.outputDeviceUID = ""
        XCTAssertNil(out.outputDeviceUID)
        XCTAssertNil(out.renderer.audioOutputDeviceUniqueID)
        XCTAssertNil(out.diagnostics.outputDeviceUID)
    }
    func testEmptyDecoderQueueWakesOnNewData() {
        let out = AudioOutput(clock: MasterClock()); out.volume = 0
        let q = FrameQueue<AudioFrame>(capacity: 4); out.attach(q)
        XCTAssertEqual(out.diagnostics.buffersEnqueued, 0)
        q.put(frame(), serial: 0)
        eventually { out.diagnostics.buffersEnqueued == 1 }
        q.put(frame(pts: 1024.0 / 48000), serial: 0)
        eventually { out.diagnostics.buffersEnqueued == 2 }
        XCTAssertEqual(out.diagnostics.channels, 2); XCTAssertGreaterThan(out.diagnostics.lastRMS, 0.09)
        out.detach()
    }
    func testSeekDoesNotConsumeIntermediateSerialFrames() {
        let out = AudioOutput(clock: MasterClock()); out.volume = 0
        let q = FrameQueue<AudioFrame>(capacity: 4); out.attach(q)
        out.flush(serial: 2)
        q.flush(serial: 1); q.put(frame(serial: 1), serial: 1)
        usleep(20000)
        XCTAssertEqual(q.count, 1); XCTAssertEqual(out.diagnostics.buffersEnqueued, 0)
        q.flush(serial: 2); q.put(frame(serial: 2, pts: 2), serial: 2)
        eventually { out.diagnostics.buffersEnqueued == 1 }
        XCTAssertEqual(out.diagnostics.lastPTS, 2); out.detach()
    }
    func testAutomaticFlushStopsOldSupplyUntilRecovery() {
        let out = AudioOutput(clock: MasterClock()); out.volume = 0
        let q = FrameQueue<AudioFrame>(capacity: 8); out.attach(q)
        q.put(frame(), serial: 0)
        eventually { out.diagnostics.buffersEnqueued == 1 }
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: out.renderer)
        eventually { out.diagnostics.recoveryPending }
        let count = out.diagnostics.buffersEnqueued
        q.put(frame(pts: 1), serial: 0)
        usleep(20000)
        XCTAssertEqual(out.diagnostics.buffersEnqueued, count)
        XCTAssertEqual(out.bufferedAhead, 0)
        q.flush(serial: 1); out.flush(serial: 1); q.put(frame(serial: 1, pts: 1), serial: 1)
        eventually { out.diagnostics.buffersEnqueued == count + 1 }
        XCTAssertFalse(out.diagnostics.recoveryPending); out.detach()
    }
    func testOutputConfigurationChangeDoesNotRestartDetachedSource() {
        let out = AudioOutput(clock: MasterClock()); out.volume = 0
        let q = FrameQueue<AudioFrame>(capacity: 4); out.attach(q); out.detach()
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererOutputConfigurationDidChange, object: out.renderer)
        q.put(frame(), serial: 0); usleep(20000)
        XCTAssertEqual(out.diagnostics.mode, "detached")
        XCTAssertEqual(out.diagnostics.buffersEnqueued, 0); XCTAssertFalse(out.diagnostics.recoveryPending)
    }
    func testSystemFlushRecoveryPreservesPausedPosition() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = PlayerEngine(); defer { engine.close() }
        var request = PlayerEngine.OpenRequest(url: root.appendingPathComponent("Samples/Engine/avsync.mp4").path)
        request.autoplay = false; request.startTime = 1
        try engine.open(request); engine.setVolume(0)
        eventually { engine.state == .paused }
        let out = try XCTUnwrap(engine.audioOutput)
        let generation = out.diagnostics.generation
        NotificationCenter.default.post(name: .AVSampleBufferAudioRendererWasFlushedAutomatically, object: out.renderer)
        eventually { out.diagnostics.generation >= generation + 2 && engine.state == .paused && !out.diagnostics.recoveryPending }
        XCTAssertEqual(engine.currentTime, 1, accuracy: 0.05); XCTAssertFalse(engine.playbackRequested)
        XCTAssertGreaterThan(out.diagnostics.buffersEnqueued, 0)
    }

    func testStereoCompatibilityModeActuallyRemixesAndPreservesPause() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = PlayerEngine(); defer { engine.close() }
        var request = PlayerEngine.OpenRequest(url: root.appendingPathComponent("Samples/Engine/eac3_51.mkv").path)
        request.autoplay = false
        engine.setAudioOutputMode(.stereoPCM)
        try engine.open(request); engine.setVolume(0)
        eventually { engine.state == .paused && engine.stats.audioOutput?.channels == 2 }
        XCTAssertNil(engine.passthrough); XCTAssertEqual(engine.audioDecoder?.outFormat.channels, 2)
        engine.setAudioOutputMode(.multichannelPCM)
        eventually { engine.state == .paused && engine.stats.audioOutput?.channels == 6 }
        XCTAssertEqual(engine.audioDecoder?.outFormat.channels, 6); XCTAssertFalse(engine.playbackRequested)
    }

    func testFiftySeeksAndPauseResumesKeepCurrentSerialAndSupply() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = PlayerEngine(); defer { engine.close() }
        var request = PlayerEngine.OpenRequest(url: root.appendingPathComponent("Samples/Engine/avsync.mp4").path)
        request.autoplay = false
        try engine.open(request); engine.setVolume(0)
        eventually { engine.state == .paused }
        for i in 0..<50 {
            let target = Double((i * 73) % 97) / 100 * max(0, engine.duration - 0.25)
            engine.seek(to: target)
            eventually { engine.state == .paused && (engine.stats.audioOutput?.lastPTS ?? -1) >= target }
            XCTAssertEqual(engine.stats.audioOutput?.serial, engine.audioDecoder?.inputSerial)
            XCTAssertEqual(engine.currentTime, target, accuracy: 0.05)
            engine.play(); engine.tick(); engine.pause()
            XCTAssertFalse(engine.playbackRequested)
            XCTAssertNil(engine.audioOutput?.failure)
        }
    }

    func testRepeatedOpenAndResumeOfFourAudioFormats() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = ["aac_stereo", "dts_5.1", "truehd_5.1", "eac3_5.1"]
        for file in files {
            let url = root.appendingPathComponent("Samples/Quality/audio/\(file).mkv")
            try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path), "run the local quality audio suite first")
            let engine = PlayerEngine(); defer { engine.close() }
            for i in 0..<20 {
                var request = PlayerEngine.OpenRequest(url: url.path)
                request.autoplay = false; request.startTime = i % 2 == 0 ? 0 : 1
                try engine.open(request); engine.setVolume(0)
                eventually { engine.state == .paused && (engine.stats.audioOutput?.buffersEnqueued ?? 0) > 0 }
                XCTAssertNil(engine.audioOutput?.failure, "\(file) iteration \(i)")
                XCTAssertNil(engine.audioDecoder?.failure, "\(file) iteration \(i)")
                if engine.passthrough == nil { XCTAssertGreaterThan(engine.stats.audioOutput?.lastPeak ?? 0, 0) }
                engine.play(); engine.tick(); engine.pause()
            }
        }
    }

    func testNonFiniteProcessingSettingFailsVisibly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let engine = PlayerEngine(); defer { engine.close() }
        var settings = engine.audioFilters.settings; settings.centerMixLevel = .nan
        engine.setAudioProcessing(settings)
        var request = PlayerEngine.OpenRequest(url: root.appendingPathComponent("Samples/Engine/avsync.mp4").path)
        request.autoplay = false
        try engine.open(request); engine.setVolume(0)
        eventually { if case .failed = engine.state { return true }; return false }
        XCTAssertTrue(String(describing: engine.audioDecoder?.failure).contains("non-finite"))
    }
}
