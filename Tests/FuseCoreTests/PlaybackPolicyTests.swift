import CFFmpeg
import CoreMedia
import VideoToolbox
import XCTest
@testable import FuseCore

final class PlaybackPolicyTests: XCTestCase {
    private let hdrHost = VideoOutputCapabilities(systemLayerAvailable: true, supportsHDR: true, supportsDolbyVision: true)

    private func color(_ transfer: TransferFunction, bits: Int = 10, dv: (profile: Int, compat: Int)? = nil) -> ColorInfo {
        var c = ColorInfo(); c.transfer = transfer; c.bitDepth = bits
        if transfer != .sdr { c.primaries = .bt2020; c.matrix = .bt2020nc }
        if let dv { c.dolbyVision = DolbyVisionConfig(profile: dv.profile, level: 6, rpuPresent: true, elPresent: false, blPresent: true, blSignalCompatibilityID: dv.compat) }
        return c
    }

    private func route(_ c: ColorInfo, codec: String = "hevc", output: VideoOutputCapabilities? = nil, preference: RenderPreference = .automatic,
                       hardware: Bool = true, composition: Bool = false, interlaced: Bool = false, dv: Bool = true, hdr: Bool = true) -> VideoRouteDecision {
        PlaybackPolicy.video(preference: preference, codec: codec, color: c, output: output ?? hdrHost, hardwareAllowed: hardware,
                             needsComposition: composition, interlaced: interlaced, dolbyVisionEnabled: dv, hdrEnabled: hdr)
    }

    func testDVNativeNeedsAHostAndKnownDisplaySupport() {
        var c = color(.pq, dv: (5, 0))
        XCTAssertEqual(route(c, output: .init()).path, .metal)
        XCTAssertEqual(route(c).path, .system)
        XCTAssertEqual(route(c, composition: true).path, .metal)
        XCTAssertEqual(route(c, preference: .system, hardware: false).path, .metal)
        c.dolbyVision!.profile = 7; c.dolbyVision!.elPresent = true
        XCTAssertEqual(route(c).reason, "unsupported-native-dv-profile")
    }

    func testDynamicRangeClasses() {
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.sdr)), .sdr)
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.pq)), .hdr)
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.hlg)), .hdr)
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.pq, bits: 8)), .sdr, "8-bit 4:2:0 is never HDR")
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.sdr, dv: (5, 0))), .dolbyVision, "P5 has no usable transfer tag")
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.pq, dv: (8, 1))), .dolbyVision)
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.hlg, dv: (8, 4))), .dolbyVision)
        XCTAssertEqual(PlaybackPolicy.dynamicRange(color(.sdr, dv: (8, 2))), .sdr, "P8.2 is SDR-compatible")
    }

    func testAutomaticRouteFollowsCodecAndDynamicRange() {
        XCTAssertEqual(route(color(.pq)).reason, "native-hdr-display")
        XCTAssertEqual(route(color(.pq, dv: (8, 1))).reason, "native-dolby-vision-display")
        XCTAssertEqual(route(color(.sdr)).reason, "sdr-metal-color-management")
        XCTAssertEqual(route(color(.sdr, dv: (8, 2))).path, .metal)
        XCTAssertEqual(route(color(.pq), codec: "h264").reason, "system-layer-hevc-only")
        XCTAssertEqual(route(color(.pq), codec: "av1").path, .metal)
        XCTAssertEqual(route(color(.pq), interlaced: true).reason, "interlaced-source-metal")
    }

    func testHostCapabilityGates() {
        XCTAssertEqual(route(color(.pq), output: .init(systemLayerAvailable: false, supportsHDR: true)).reason, "system-display-host-unavailable")
        XCTAssertEqual(route(color(.pq), output: .init(systemLayerAvailable: true, supportsHDR: false)).reason, "display-without-hdr-metal-tonemap")
        XCTAssertEqual(route(color(.pq), output: .init(systemLayerAvailable: true, supportsHDR: true, hevcHardwareDecode: false)).reason, "no-hevc-hardware-decoder")
    }

    func testHLGUsesReportedModesOrDV84() {
        let noHLG = VideoOutputCapabilities(systemLayerAvailable: true, supportsHDR: true, hdrModes: [.hdr10])
        XCTAssertEqual(route(color(.hlg), output: noHLG).reason, "hlg-not-reported-metal")
        XCTAssertEqual(route(color(.hlg)).reason, "native-hlg-reported")
        XCTAssertEqual(route(color(.hlg, dv: (8, 4)), output: noHLG).reason, "dv-output-unsupported-metal-reconstruction")
        XCTAssertEqual(route(color(.hlg, dv: (8, 4))).reason, "native-dv-hlg-compatible")
        XCTAssertEqual(route(color(.hlg, bits: 8)).path, .metal)
    }

    func testSettingsAndPreferencesStillWin() {
        XCTAssertEqual(route(color(.pq), preference: .metal).path, .metal)
        XCTAssertEqual(route(color(.pq), hdr: false).reason, "hdr-to-sdr-requested")
        XCTAssertEqual(route(color(.pq, dv: (8, 1)), dv: false).reason, "dv-disabled-use-base-layer")
        XCTAssertEqual(route(color(.sdr, dv: (5, 0)), dv: false).reason, "dv-disabled-metal-reshape")
        XCTAssertEqual(route(color(.sdr), codec: "h264", preference: .system).path, .system, "explicit system request keeps preflight")
    }

    func testProbeCombination() {
        let hdr = VideoOutputCapabilities.evaluate(systemLayerAvailable: true, hevcHardware: true, eligibleForHDR: true, edrHeadroom: 4)
        XCTAssertTrue(hdr.supportsHDR); XCTAssertTrue(hdr.hdrModes.isEmpty)
        XCTAssertFalse(hdr.supportsDolbyVision)
        XCTAssertEqual(hdr.support(for: .dolbyVision), .unknown)
        XCTAssertEqual(hdr.support(for: .hlg), .unknown)
        XCTAssertEqual(route(color(.pq), output: hdr).reason, "system-hdr-output-unverified")
        XCTAssertEqual(route(color(.pq, dv: (5, 0)), output: hdr).reason, "dv-output-capability-unknown-metal-reconstruction")
        XCTAssertFalse(VideoOutputCapabilities.evaluate(systemLayerAvailable: true, hevcHardware: true, eligibleForHDR: true, edrHeadroom: 1).supportsHDR)
        XCTAssertFalse(VideoOutputCapabilities.evaluate(systemLayerAvailable: true, hevcHardware: true, eligibleForHDR: false, edrHeadroom: 4).supportsHDR)
        let noHW = VideoOutputCapabilities.evaluate(systemLayerAvailable: true, hevcHardware: false, eligibleForHDR: true, edrHeadroom: 4)
        XCTAssertFalse(noHW.supportsHDR); XCTAssertEqual(route(color(.pq), output: noHW).path, .metal)
    }

    // x265 Main10 64×64 VPS/SPS/PPS in Annex-B form (the shape TS/raw HEVC extradata takes).
    private let annexB = Data(hex: "0000000140010c01ffff02200000030090000003000003001e959809" +
        "0000000142010102200000030090000003000003001ea0208104d96566924caf016808000003000800000300c040" +
        "000000014401c172b42240")

    func testHEVCConfigurationFromAnnexBMatchesCoreMedia() throws {
        let built = try CompressedVideoFormat.hevcConfiguration(fromAnnexB: annexB)
        let sps = try HEVCSequenceInfo(sps: try VideoBitstream.nalUnits(annexB, lengthSize: 4)[1])
        XCTAssertEqual(sps.profileByte & 31, 2, "Main10"); XCTAssertEqual(sps.bitDepthLuma, 10); XCTAssertEqual(sps.chromaFormat, 1)
        XCTAssertEqual(sps.width, 64); XCTAssertEqual(sps.height, 64)
        XCTAssertEqual(built[0], 1); XCTAssertEqual(built[22], 3, "VPS, SPS, PPS arrays")
        XCTAssertEqual(built[21] & 3, 3, "4-byte NAL lengths")
        // CoreMedia's own hvcC for the same parameter sets is the reference.
        let (reference, _) = try CompressedVideoFormat.make(codec: AV_CODEC_ID_HEVC, width: 64, height: 64, configuration: annexB)
        let atoms = CMFormatDescriptionGetExtension(reference, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        let cm = try XCTUnwrap(atoms?["hvcC"] as? Data)
        XCTAssertEqual([UInt8](built.prefix(13)), [UInt8](cm.prefix(13)), "profile/tier/compat/constraints/level")
        XCTAssertEqual(built[16] & 3, cm[16] & 3); XCTAssertEqual(built[17] & 7, cm[17] & 7); XCTAssertEqual(built[18] & 7, cm[18] & 7)
        XCTAssertEqual(try VideoBitstream.parameterSets(built, hevc: true), try VideoBitstream.parameterSets(cm, hevc: true))
        // The built record must round-trip through CoreMedia as an hvcC atom.
        _ = try CompressedVideoFormat.make(codec: AV_CODEC_ID_HEVC, width: 64, height: 64, configuration: built)
    }

    func testDolbyVisionDescriptionFromAnnexB() throws {
        let dv = DolbyVisionConfig(profile: 8, level: 6, rpuPresent: true, elPresent: false, blPresent: true, blSignalCompatibilityID: 1)
        let dvcC = CompressedVideoFormat.dolbyVisionConfiguration(dv)
        XCTAssertEqual(dvcC.count, 24); XCTAssertEqual(dvcC[2] >> 1, 8); XCTAssertEqual(dvcC[3] >> 3, 6); XCTAssertEqual(dvcC[3] & 7, 5); XCTAssertEqual(dvcC[4] >> 4, 1)
        let desc = try CompressedVideoFormat.makeDolbyVision(dv, width: 64, height: 64, configuration: annexB, color: color(.pq))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(desc), kCMVideoCodecType_DolbyVisionHEVC)
        let atoms = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        XCTAssertEqual(atoms?["dvcC"] as? Data, dvcC)
        XCTAssertEqual((atoms?["hvcC"] as? Data)?.first, 1)
        XCTAssertThrowsError(try CompressedVideoFormat.hevcConfiguration(fromAnnexB: annexB.prefix(30)))
    }

    func testCompressedAudioPolicyRespectsDSPRateAndRejection() {
        let output = AudioOutputCapabilities(systemDecoders: ["ac3", "eac3"])
        XCTAssertNil(PlaybackPolicy.compressedAudio(codec: "eac3", enabled: true, rate: 1, requiresPCM: false, rejected: false, capabilities: output))
        XCTAssertNotNil(PlaybackPolicy.compressedAudio(codec: "eac3", enabled: true, rate: 1.5, requiresPCM: false, rejected: false, capabilities: output))
        XCTAssertNotNil(PlaybackPolicy.compressedAudio(codec: "eac3", enabled: true, rate: 1, requiresPCM: true, rejected: false, capabilities: output))
        XCTAssertNotNil(PlaybackPolicy.compressedAudio(codec: "eac3", enabled: true, rate: 1, requiresPCM: false, rejected: true, capabilities: output))
        XCTAssertNotNil(PlaybackPolicy.compressedAudio(codec: "truehd", enabled: true, rate: 1, requiresPCM: false, rejected: false, capabilities: output))
        XCTAssertNotNil(PlaybackPolicy.compressedAudio(codec: "eac3", enabled: true, rate: 1, requiresPCM: false, rejected: false, capabilities: .init()))
    }
}

private extension Data {
    init(hex: String) {
        var bytes: [UInt8] = []; var it = hex.makeIterator()
        while let a = it.next(), let b = it.next() { bytes.append(UInt8(String([a, b]), radix: 16)!) }
        self.init(bytes)
    }
}

/// End-to-end check of the Annex-B Dolby Vision description: the P8.1 sample's parameter sets are re-framed as Annex-B
/// (what a TS demuxer would supply), the built hvcC+dvcC description is handed to VideoToolbox, and the first keyframe must decode.
final class AnnexBDolbyVisionDecodeTests: XCTestCase {
    func testBuiltDVDescriptionDecodesARealKeyframe() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let path = root.appendingPathComponent("Samples/DolbyVision/Test Jellyfin 1080p DV P8.1.mp4").path
        try XCTSkipUnless(FileManager.default.fileExists(atPath: path))
        let demuxer = try Demuxer(url: path)
        defer { demuxer.stop() }
        let index = try XCTUnwrap(demuxer.info.streams.firstIndex { $0.type == .video })
        let par = demuxer.stream(index).pointee.codecpar.pointee
        let hvcC = Data(bytes: par.extradata, count: Int(par.extradata_size))
        let sets = try VideoBitstream.parameterSets(hvcC, hevc: true).sorted { $0.key < $1.key }.map(\.value)
        var annexB = Data(); for unit in sets { annexB.append(contentsOf: [0, 0, 0, 1]); annexB.append(unit) }
        let dv = try XCTUnwrap(demuxer.info.streams[index].color.dolbyVision)
        let format = try CompressedVideoFormat.makeDolbyVision(dv, width: par.width, height: par.height, configuration: annexB,
                                                              color: demuxer.info.streams[index].color)
        var session: VTDecompressionSession?
        XCTAssertEqual(VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                                                    imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session), noErr)
        let vt = try XCTUnwrap(session); defer { VTDecompressionSessionInvalidate(vt) }
        let queue = demuxer.queue(for: index); demuxer.start()
        var decoded = false
        let deadline = Date().addingTimeInterval(5)
        while !decoded, Date() < deadline {
            guard case .packet(let packet, _)? = queue.get(timeout: 0.1), packet.isKey else { continue }
            let p = packet.ptr.pointee
            var block: CMBlockBuffer?
            XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: Int(p.size), blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: Int(p.size), flags: 0, blockBufferOut: &block), noErr)
            CMBlockBufferReplaceDataBytes(with: p.data, blockBuffer: block!, offsetIntoDestination: 0, dataLength: Int(p.size))
            var sample: CMSampleBuffer?; var size = Int(p.size)
            XCTAssertEqual(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), noErr)
            var image: CVImageBuffer?
            let status = VTDecompressionSessionDecodeFrame(vt, sampleBuffer: sample!, flags: [], infoFlagsOut: nil) { status, _, buffer, _, _ in
                XCTAssertEqual(status, noErr); image = buffer
            }
            XCTAssertEqual(status, noErr)
            VTDecompressionSessionWaitForAsynchronousFrames(vt)
            let buffer = try XCTUnwrap(image)
            XCTAssertEqual(CVPixelBufferGetWidth(buffer), Int(par.width))
            decoded = true
        }
        XCTAssertTrue(decoded)
    }

    func testAnnexBTrailingZeroBytesAreNotPartOfTheNAL() throws {
        let stream = Data([0, 0, 0, 1, 0x40, 0x01, 0x90, 0, 0, 0, 0, 1, 0x42, 0x01, 0x80])
        XCTAssertEqual(try VideoBitstream.nalUnits(stream, lengthSize: 4), [Data([0x40, 0x01, 0x90]), Data([0x42, 0x01, 0x80])])
    }
}
