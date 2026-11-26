import AVFoundation
import CFFmpeg
import CoreAudio
import CoreMedia
import XCTest
@testable import FuseCore

final class SpatialAudioTests: XCTestCase {
    func testSpatialAudioModeMappingAndDeviceCapabilities() {
        let airpods = SpatialAudioDeviceCapabilities.from(
            capabilities: AudioOutputCapabilities(deviceUID: "airpods-uid", deviceName: "AirPods Pro", deviceChannels: 2, sampleRate: 48000, transport: "bluetooth", systemDecoders: ["ac3", "eac3"])
        )
        XCTAssertTrue(airpods.isAppleSpatialHeadphones)
        XCTAssertTrue(airpods.supportsSpatialAudio)
        XCTAssertTrue(airpods.supportsHeadTracking)

        XCTAssertEqual(SpatialAudioMode.automatic.defaultSpatializationFormats, .monoStereoAndMultichannel)
        XCTAssertEqual(SpatialAudioMode.multichannelAndStereo.defaultSpatializationFormats, .monoStereoAndMultichannel)
        XCTAssertEqual(SpatialAudioMode.multichannelOnly.defaultSpatializationFormats, .multichannel)
        XCTAssertEqual(SpatialAudioMode.off.defaultSpatializationFormats, [])

        XCTAssertEqual(SpatialAudioMode.automatic.allowedSpatializationFormats(for: airpods), .monoStereoAndMultichannel)
        XCTAssertEqual(SpatialAudioMode.multichannelAndStereo.allowedSpatializationFormats(for: airpods), .monoStereoAndMultichannel)
        XCTAssertEqual(SpatialAudioMode.multichannelOnly.allowedSpatializationFormats(for: airpods), .multichannel)
        XCTAssertEqual(SpatialAudioMode.off.allowedSpatializationFormats(for: airpods), [])

        // Binaural software headphone surround must suppress Apple Spatial Audio double-processing.
        XCTAssertEqual(
            SpatialAudioMode.automatic.allowedSpatializationFormats(for: airpods, headphoneSurround: .naturalCrossfeed),
            []
        )
        XCTAssertEqual(
            SpatialAudioMode.multichannelAndStereo.allowedSpatializationFormats(for: airpods, headphoneSurround: .cinemaBinaural),
            []
        )

        // Renamed Bluetooth headphones (including custom-named AirPods/Beats) must not be rejected.
        let renamedBT = SpatialAudioDeviceCapabilities.from(
            capabilities: AudioOutputCapabilities(deviceUID: "bt-renamed-uid", deviceName: "王梓涵的耳机", deviceChannels: 2, sampleRate: 48000, transport: "bluetooth", systemDecoders: [])
        )
        XCTAssertTrue(renamedBT.isBluetoothHeadphones)
        XCTAssertFalse(renamedBT.isAppleSpatialHeadphones)
        XCTAssertTrue(renamedBT.supportsSpatialAudio)
        XCTAssertEqual(renamedBT.routeSummary, "蓝牙音频设备（空间音频由 macOS 控制中心管理）")
        XCTAssertEqual(SpatialAudioMode.automatic.allowedSpatializationFormats(for: renamedBT), .monoStereoAndMultichannel)
        XCTAssertEqual(SpatialAudioMode.automatic.allowedSpatializationFormats(for: renamedBT, headphoneSurround: .naturalCrossfeed), [])
        let renamedRoute = renamedBT.routeDiagnosticLabel(mode: .automatic, headphoneSurround: .off, rendererMode: "pcm", channels: 6)
        XCTAssertTrue(renamedRoute.contains("system-managed"))
        XCTAssertFalse(renamedRoute.contains("not-spatial"))
        XCTAssertNotEqual(renamedRoute, "off")

        let hdmi = SpatialAudioDeviceCapabilities.from(
            capabilities: AudioOutputCapabilities(deviceUID: "hdmi-uid", deviceName: "AVR-X3800H", deviceChannels: 8, sampleRate: 48000, transport: "hdmi", systemDecoders: [])
        )
        XCTAssertFalse(hdmi.supportsSpatialAudio)
        XCTAssertEqual(SpatialAudioMode.automatic.allowedSpatializationFormats(for: hdmi), .monoStereoAndMultichannel)
        XCTAssertEqual(SpatialAudioMode.automatic.allowedSpatializationFormats(for: hdmi, headphoneSurround: .cinemaBinaural), [])
    }

    func testAudioOutputSyncsSpatializationAndDiagnostics() {
        let out = AudioOutput(clock: MasterClock())
        out.muted = true
        out.volume = 0
        XCTAssertEqual(out.spatialAudioMode, .automatic)
        XCTAssertEqual(out.renderer.allowedAudioSpatializationFormats, .monoStereoAndMultichannel)
        XCTAssertEqual(out.diagnostics.spatialAudioMode, SpatialAudioMode.automatic.rawValue)

        out.spatialAudioMode = .multichannelAndStereo
        XCTAssertEqual(out.renderer.allowedAudioSpatializationFormats, .monoStereoAndMultichannel)
        XCTAssertEqual(out.diagnostics.spatialAudioMode, SpatialAudioMode.multichannelAndStereo.rawValue)

        out.headphoneSurroundMode = .naturalCrossfeed
        XCTAssertEqual(out.renderer.allowedAudioSpatializationFormats, [])
        XCTAssertTrue(out.diagnostics.spatialAudioRoute.contains("binaural"))

        out.headphoneSurroundMode = .off
        out.spatialAudioMode = .multichannelOnly
        XCTAssertEqual(out.renderer.allowedAudioSpatializationFormats, .multichannel)

        let q = FrameQueue<AudioFrame>(capacity: 4)
        out.attach(q)
        out.prepareHDMIAttachment()
        XCTAssertEqual(out.renderer.allowedAudioSpatializationFormats, .multichannel)
        if ProcessInfo.processInfo.environment["FC_SILENT_TEST"] == "1" {
            XCTAssertTrue(out.renderer.isMuted)
            XCTAssertEqual(out.renderer.volume, 0)
        }
        out.detach()
    }

    func testSilentTestGateLocksHardwareMuteWhilePreservingPCMTap() {
        let out = AudioOutput(clock: MasterClock())
        out.volume = 0.85
        out.muted = false
        let expectation = expectation(description: "pcmTap receives unattenuated PCM")
        final class TapPeakBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Float = 0
            func record(_ frame: AudioFrame) {
                let samples = frame.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let peak = samples.map(abs).max() ?? 0
                lock.lock(); value = max(value, peak); lock.unlock()
            }
            var peak: Float { lock.lock(); defer { lock.unlock() }; return value }
        }
        let tapBox = TapPeakBox()
        out.pcmTap = { frame in
            tapBox.record(frame)
            expectation.fulfill()
        }
        let samples = [Float](repeating: 0.5, count: 1024 * 2)
        let q = FrameQueue<AudioFrame>(capacity: 4)
        out.attach(q)
        q.put(AudioFrame(data: samples.withUnsafeBytes { Data($0) }, sampleRate: 48000, channels: 2, pts: 0, serial: 0), serial: 0)
        wait(for: [expectation], timeout: 3)
        XCTAssertEqual(tapBox.peak, 0.5, accuracy: 1e-5)
        if ProcessInfo.processInfo.environment["FC_SILENT_TEST"] == "1" {
            XCTAssertTrue(out.renderer.isMuted)
            XCTAssertEqual(out.renderer.volume, 0)
        }
        out.detach()
    }

    func testMultichannelAtmosChannelLabelsAndTargetChannelsPolicy() throws {
        var builder = AudioSampleBufferBuilder()
        let labels512: [AudioChannelLabel] = [
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
            kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight
        ]
        let frame512 = AudioFrame(
            data: [Float](repeating: 0.1, count: 1024 * 8).withUnsafeBytes { Data($0) },
            sampleRate: 48000, channels: 8, pts: 0, serial: 0, channelLabels: labels512
        )
        let sb512 = try builder.make(frame512)
        let desc512 = try XCTUnwrap(CMSampleBufferGetFormatDescription(sb512))
        var size512 = 0
        let layout512 = try XCTUnwrap(CMAudioFormatDescriptionGetChannelLayout(desc512, sizeOut: &size512))
        XCTAssertEqual(layout512.pointee.mNumberChannelDescriptions, 8)

        let labels714: [AudioChannelLabel] = [
            kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center, kAudioChannelLabel_LFEScreen,
            kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_RearSurroundRight,
            kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround,
            kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_VerticalHeightRight,
            kAudioChannelLabel_TopBackLeft, kAudioChannelLabel_TopBackRight
        ]
        let frame714 = AudioFrame(
            data: [Float](repeating: 0.1, count: 1024 * 12).withUnsafeBytes { Data($0) },
            sampleRate: 48000, channels: 12, pts: 0, serial: 0, channelLabels: labels714
        )
        let sb714 = try builder.make(frame714)
        let desc714 = try XCTUnwrap(CMSampleBufferGetFormatDescription(sb714))
        var size714 = 0
        let layout714 = try XCTUnwrap(CMAudioFormatDescriptionGetChannelLayout(desc714, sizeOut: &size714))
        XCTAssertEqual(layout714.pointee.mNumberChannelDescriptions, 12)
        XCTAssertEqual(AudioOutput.layoutTag(channels: 12), kAudioChannelLayoutTag_Atmos_7_1_4)

        XCTAssertEqual(
            PlaybackPolicy.targetPCMChannels(sourceChannels: 12, maxChannels: 8, outputMode: .automatic, spatialAudioMode: .automatic, headphoneSurround: .off, channelMixMode: .normal),
            12
        )
        XCTAssertEqual(
            PlaybackPolicy.targetPCMChannels(sourceChannels: 12, maxChannels: 8, outputMode: .automatic, spatialAudioMode: .automatic, headphoneSurround: .naturalCrossfeed, channelMixMode: .normal),
            2
        )
        XCTAssertEqual(
            PlaybackPolicy.targetPCMChannels(sourceChannels: 6, maxChannels: 8, outputMode: .stereoPCM, spatialAudioMode: .automatic, headphoneSurround: .off, channelMixMode: .normal),
            2
        )

        let caps = AudioOutputCapabilities(systemDecoders: ["ac3", "eac3"])
        XCTAssertNil(PlaybackPolicy.compressedAudio(codec: "eac3", enabled: true, rate: 1, requiresPCM: false, rejected: false, capabilities: caps, isAtmos: true, dolbyAtmosEnabled: true))
        XCTAssertEqual(
            PlaybackPolicy.compressedAudio(codec: "eac3", enabled: true, rate: 1, requiresPCM: false, rejected: false, capabilities: caps, isAtmos: true, dolbyAtmosEnabled: false),
            "dolby-atmos-disabled"
        )
    }

    func testHeadphoneSurroundFilterProbingFallbackAndCrossfeedProcessing() throws {
        XCTAssertEqual(
            PCMProcessor.headphoneSurroundFilterStrings(for: .naturalCrossfeed, hasBS2B: false, hasCrossfeed: false, hasHaas: false),
            ["pan=stereo|c0=0.82*c0+0.18*c1|c1=0.82*c1+0.18*c0"]
        )
        XCTAssertEqual(
            PCMProcessor.headphoneSurroundFilterStrings(for: .cinemaBinaural, hasBS2B: false, hasCrossfeed: false, hasHaas: false),
            ["pan=stereo|c0=0.76*c0+0.24*c1|c1=0.76*c1+0.24*c0"]
        )
        XCTAssertTrue(
            PCMProcessor.headphoneSurroundFilterStrings(for: .naturalCrossfeed, hasBS2B: false, hasCrossfeed: true, hasHaas: false)
                .first?.hasPrefix("crossfeed=") == true
        )

        for mode in [HeadphoneSurroundMode.naturalCrossfeed, .cinemaBinaural] {
            let processor = PCMProcessor()
            var settings = AudioProcessingSettings()
            settings.headphoneSurround = mode
            settings.limiter = false
            // Pure left-channel 1 kHz tone; crossfeed/binaural must bleed measurable energy into right ear.
            var stereo = [Float](repeating: 0, count: 4800 * 2)
            for i in 0..<4800 {
                stereo[i * 2] = 0.5 * sin(2 * .pi * 1000 * Float(i) / 48000)
            }
            let input = stereo.withUnsafeBytes { Data($0) }
            let out = try processor.process(input, rate: 48000, channels: 2, pts: 0, settings: settings) + processor.finish()
            let samples = out.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
            XCTAssertEqual(samples.count, stereo.count)
            var rightPeak: Float = 0
            for i in stride(from: 1, to: samples.count, by: 2) { rightPeak = max(rightPeak, abs(samples[i])) }
            XCTAssertGreaterThan(rightPeak, 0.03, "Mode \(mode) produced no crossfeed into right channel")
        }
    }

    func testChannelMixModesMonoLeftRightSwap() throws {
        let processor = PCMProcessor()
        var stereo = [Float](repeating: 0, count: 1024 * 2)
        for i in 0..<1024 {
            stereo[i * 2] = 0.6
            stereo[i * 2 + 1] = -0.2
        }
        let input = stereo.withUnsafeBytes { Data($0) }

        func run(_ mode: AudioChannelMixMode) throws -> (Float, Float) {
            var s = AudioProcessingSettings()
            s.channelMixMode = mode
            s.limiter = false
            let out = try processor.process(input, rate: 48000, channels: 2, pts: 0, settings: s) + processor.finish()
            let vals = out.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
            XCTAssertGreaterThanOrEqual(vals.count, 200)
            return (vals[100], vals[101])
        }

        let (mL, mR) = try run(.mono)
        XCTAssertEqual(mL, 0.2, accuracy: 1e-4)
        XCTAssertEqual(mR, 0.2, accuracy: 1e-4)

        let (lL, lR) = try run(.leftOnly)
        XCTAssertEqual(lL, 0.6, accuracy: 1e-4)
        XCTAssertEqual(lR, 0.6, accuracy: 1e-4)

        let (rL, rR) = try run(.rightOnly)
        XCTAssertEqual(rL, -0.2, accuracy: 1e-4)
        XCTAssertEqual(rR, -0.2, accuracy: 1e-4)

        let (sL, sR) = try run(.swapLR)
        XCTAssertEqual(sL, -0.2, accuracy: 1e-4)
        XCTAssertEqual(sR, 0.6, accuracy: 1e-4)
    }

    func testPlayerEngineAutomaticPreservesMultichannelAndHeadphoneSurroundDownmixes() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Samples/Engine/eac3_51.mkv").path
        let engine = PlayerEngine(); defer { engine.close() }
        engine.setMuted(true)
        engine.setVolume(0)
        engine.audioPassthrough = false
        engine.setSpatialAudioMode(.automatic)
        var req = PlayerEngine.OpenRequest(url: url)
        req.autoplay = false
        try engine.open(req)

        let deadline = Date().addingTimeInterval(5)
        while engine.state != .paused, Date() < deadline { usleep(2000) }
        XCTAssertEqual(engine.audioDecoder?.outFormat.channels, 6)

        var settings = AudioProcessingSettings()
        settings.headphoneSurround = .naturalCrossfeed
        engine.setAudioProcessing(settings)

        let deadline2 = Date().addingTimeInterval(5)
        while (engine.state != .paused || engine.audioDecoder?.outFormat.channels != 2), Date() < deadline2 { usleep(2000) }
        XCTAssertEqual(engine.audioDecoder?.outFormat.channels, 2)
    }

    func testMultichannelPCMProcessorCrossfeedChannelMetadataAndSampleBuffer() throws {
        let processor = PCMProcessor()
        var settings = AudioProcessingSettings()
        settings.headphoneSurround = .naturalCrossfeed
        settings.channelMixMode = .swapLR
        settings.limiter = false

        let samplesPerChannel = 1024
        var sixCh = [Float](repeating: 0, count: samplesPerChannel * 6)
        for i in 0..<samplesPerChannel {
            sixCh[i * 6 + 0] = 0.4 * sin(2 * .pi * 440 * Float(i) / 48000) // FL
            sixCh[i * 6 + 1] = 0.1 * sin(2 * .pi * 880 * Float(i) / 48000) // FR
        }
        let input = sixCh.withUnsafeBytes { Data($0) }
        let blocks = try processor.processBlocks(input, rate: 48000, channels: 6, pts: 0.25, settings: settings)
            + processor.finishBlocks()
        XCTAssertFalse(blocks.isEmpty)

        var builder = AudioSampleBufferBuilder()
        for block in blocks {
            XCTAssertEqual(block.channels, 2)
            XCTAssertEqual(block.channelLabels, [kAudioChannelLabel_Left, kAudioChannelLabel_Right])
            XCTAssertEqual(block.data.count % (4 * block.channels), 0)
            let frame = AudioFrame(
                data: block.data,
                sampleRate: 48000,
                channels: block.channels,
                pts: block.pts,
                serial: 1,
                channelLabels: block.channelLabels
            )
            let sb = try builder.make(frame)
            XCTAssertGreaterThan(CMSampleBufferGetNumSamples(sb), 0)
        }
    }
}
