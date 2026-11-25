import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

public enum DecoderPreference: String, Sendable, Codable { case automatic, nativeVT, software }

/// Access-unit framing shared by VT and the compressed system renderer.
enum VideoBitstream {
    static func nalUnits(_ bytes: Data, lengthSize: Int, annexB: Bool? = nil) throws -> [Data] {
        let b = [UInt8](bytes)
        guard !b.isEmpty else { return [] }
        if annexB ?? (b.starts(with: [0, 0, 1]) || b.starts(with: [0, 0, 0, 1])) {
            var starts: [(Int, Int)] = []; var i = 0
            while i + 2 < b.count {
                if b[i] == 0 && b[i + 1] == 0 {
                    if b[i + 2] == 1 { starts.append((i, i + 3)); i += 3; continue }
                    if i + 3 < b.count && b[i + 2] == 0 && b[i + 3] == 1 { starts.append((i, i + 4)); i += 4; continue }
                }
                i += 1
            }
            return starts.enumerated().compactMap { n, start in
                var end = n + 1 < starts.count ? starts[n + 1].0 : b.count
                // trailing_zero_8bits belong to the byte stream, not the NAL (a NAL never ends in 0x00); keeping them makes
                // the same parameter set compare unequal between extradata and in-band copies.
                while end > start.1, b[end - 1] == 0 { end -= 1 }
                return end > start.1 ? Data(b[start.1..<end]) : nil
            }
        }
        guard (1...4).contains(lengthSize) else { throw FFError(code: -1, context: "invalid NAL length size") }
        var result: [Data] = []; var i = 0
        while i < b.count {
            guard i + lengthSize <= b.count else { throw FFError(code: -1, context: "truncated NAL length") }
            var length = 0
            for j in 0..<lengthSize { length = (length << 8) | Int(b[i + j]) }
            i += lengthSize
            guard length > 0, length <= b.count - i else { throw FFError(code: -1, context: "truncated NAL") }
            result.append(Data(b[i..<i + length])); i += length
        }
        return result
    }
    /// Key for a parameter-set NAL: `type << 16 | id`, or nil when the unit is not VPS/SPS/PPS.
    /// Streams may carry several PPS (Blu-ray AVC alternates pps_id 0/1) or SPS; each id must be kept separately,
    /// otherwise a later set overwrites one still referenced by upcoming slices (VT then fails with -12909).
    static func parameterSetKey(_ unit: Data, hevc: Bool) -> Int? {
        guard let first = unit.first else { return nil }
        let type = hevc ? Int(first >> 1 & 63) : Int(first & 31)
        guard hevc ? (32...34).contains(type) : (type == 7 || type == 8) else { return nil }
        // Remove emulation-prevention bytes from the head, enough to read the id.
        var rbsp: [UInt8] = []
        var zeros = 0
        for byte in unit.dropFirst(hevc ? 2 : 1).prefix(32) {
            if zeros >= 2 && byte == 3 { zeros = 0; continue }
            zeros = byte == 0 ? zeros + 1 : 0
            rbsp.append(byte)
        }
        var bit = 0
        func readBits(_ n: Int) -> Int? {
            var value = 0
            for _ in 0..<n {
                guard bit / 8 < rbsp.count else { return nil }
                value = value << 1 | Int(rbsp[bit / 8] >> (7 - UInt8(bit % 8)) & 1); bit += 1
            }
            return value
        }
        func ue() -> Int? {
            var leading = 0
            while let b = readBits(1), b == 0 { leading += 1; if leading > 31 { return nil } }
            guard let rest = readBits(leading) else { return nil }
            return (1 << leading) - 1 + rest
        }
        var id: Int?
        switch (hevc, type) {
        case (false, 7): bit = 24; id = ue()          // profile_idc, constraint flags, level_idc, then seq_parameter_set_id
        case (false, 8): id = ue()                    // pic_parameter_set_id
        case (true, 32): id = readBits(4)             // vps_video_parameter_set_id
        case (true, 34): id = ue()                    // pps_pic_parameter_set_id
        default: id = 0                               // HEVC SPS id sits behind profile_tier_level; streams rarely carry several
        }
        return type << 16 | (id ?? 0)
    }

    static func parameterSets(_ configuration: Data, hevc: Bool) throws -> [Int: Data] {
        let bytes = [UInt8](configuration)
        guard bytes.first == 1 else {
            var result: [Int: Data] = [:]
            for unit in try nalUnits(configuration, lengthSize: 4) { if let key = parameterSetKey(unit, hevc: hevc) { result[key] = unit } }
            return result
        }
        var index = hevc ? 23 : 6; var result: [Int: Data] = [:]
        func length16() throws -> Int {
            guard index + 2 <= bytes.count else { throw FFError(code: -1, context: "truncated parameter set") }
            let value = Int(bytes[index]) << 8 | Int(bytes[index + 1]); index += 2; return value
        }
        func read(_ count: Int) throws {
            for _ in 0..<count {
                let length = try length16()
                guard length > 0, index + length <= bytes.count else { throw FFError(code: -1, context: "invalid parameter set length") }
                let unit = Data(bytes[index..<index + length]); index += length
                if let key = parameterSetKey(unit, hevc: hevc) { result[key] = unit }
            }
        }
        if hevc {
            guard bytes.count > 22 else { return [:] }
            for _ in 0..<bytes[22] { guard index < bytes.count else { throw FFError(code: -1, context: "truncated HEVC configuration") }; index += 1; try read(length16()) }
        } else {
            guard bytes.count > 5 else { return [:] }
            try read(Int(bytes[5] & 31))
            if index < bytes.count { let count = Int(bytes[index]); index += 1; try read(count) }
        }
        return result
    }

    static func lengthPrefixed(_ units: [Data]) -> Data {
        var data = Data()
        for unit in units { var n = UInt32(unit.count).bigEndian; withUnsafeBytes(of: &n) { data.append(contentsOf: $0) }; data.append(unit) }
        return data
    }
}

/// Owns an asynchronous VT session. Callbacks only stage bounded output; the decoder worker feeds FrameQueue.
final class NativeVTDecoder {
    private var session: VTDecompressionSession?
    private(set) var format: CMVideoFormatDescription!
    private(set) var hardware = false
    private let codec: AVCodecID
    private let width: Int32, height: Int32
    private let color: ColorInfo
    private let aspect: Double
    private let rotation: Int
    private let timeBase: AVRational
    private let startTime: Double
    private let frameDuration: Double
    private let reorderDepth: Int
    private let maxInFlight: Int
    private let streamInterlaced: Bool
    private let streamFieldOrder: VideoFieldOrder
    private let streamStereo3D: Stereo3DMode
    private let streamStereo3DPacking: Stereo3DPacking
    private var configuration: Data
    private var lengthSize = 4
    private var sourceAnnexB = false
    private var parameterSets: [Int: Data] = [:]
    private let condition = NSCondition()
    private var pending: [UInt64: Double] = [:]
    private var nextSubmissionID: UInt64 = 0
    private var ready: [(gen: Int, frame: VideoFrame)] = []
    private var failure: Error?
    private var generation = 0
    private var rpuParser = DolbyRPUParser()
    private var staticHDR = StaticHDRMetadata()
    private var elDecoder: DoviELDecoder?
    var dolbyVisionFELEnabled: Bool = true {
        didSet { elDecoder?.enabled = dolbyVisionFELEnabled }
    }

    init(demuxer: Demuxer, streamIndex: Int) throws {
        let stream = demuxer.stream(streamIndex).pointee
        let par = stream.codecpar.pointee
        codec = par.codec_id; width = par.width; height = par.height
        switch par.field_order {
        case AV_FIELD_TT, AV_FIELD_TB:
            streamInterlaced = true
            streamFieldOrder = .topFirst
        case AV_FIELD_BB, AV_FIELD_BT:
            streamInterlaced = true
            streamFieldOrder = .bottomFirst
        default:
            streamInterlaced = false
            streamFieldOrder = .progressive
        }
        var resolvedColor = demuxer.info.streams[streamIndex].color
        if resolvedColor.matrix == .unknown { resolvedColor.matrix = par.height > 576 ? .bt709 : .bt601 }
        if resolvedColor.primaries == .unknown { resolvedColor.primaries = resolvedColor.matrix == .bt2020nc ? .bt2020 : (par.height > 576 ? .bt709 : .bt601) }
        if let dv = resolvedColor.dolbyVision {
            resolvedColor.primaries = .bt2020; resolvedColor.matrix = .bt2020nc
            resolvedColor.transfer = dv.blSignalCompatibilityID == 4 ? .hlg : .pq
        }
        color = resolvedColor
        aspect = demuxer.info.streams[streamIndex].sampleAspect
        rotation = demuxer.info.streams[streamIndex].clockwiseRotation
        streamStereo3D = demuxer.info.streams[streamIndex].stereo3D
        streamStereo3DPacking = demuxer.info.streams[streamIndex].stereo3DPacking
        timeBase = stream.time_base
        startTime = demuxer.ctx!.pointee.start_time == AV_NOPTS ? 0 : Double(demuxer.ctx!.pointee.start_time) / Double(AV_TIME_BASE)
        frameDuration = 1 / max(1, demuxer.info.streams[streamIndex].frameRate)
        reorderDepth = min(16, max(2, Int(par.video_delay)))
        maxInFlight = max(12, reorderDepth + 6)
        configuration = par.extradata.map { Data(bytes: $0, count: Int(par.extradata_size)) } ?? Data()
        sourceAnnexB = configuration.first != 1
        if codec == AV_CODEC_ID_H264 || codec == AV_CODEC_ID_HEVC { parameterSets = try VideoBitstream.parameterSets(configuration, hevc: codec == AV_CODEC_ID_HEVC) }
        if color.dolbyVision?.profile == 7 {
            let decoder = DoviELDecoder(blWidth: width, blHeight: height)
            decoder.enabled = dolbyVisionFELEnabled
            elDecoder = decoder
        }
        try create()
    }
    deinit { invalidate() }

    private func create() throws {
        let description = try CompressedVideoFormat.make(codec: codec, width: width, height: height, configuration: configuration)
        format = description.0; if configuration.first == 1 { lengthSize = description.1 }
        let deep = color.bitDepth > 8
        let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: deep ? (color.fullRange ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) : (color.fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]
        let spec = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
        let result = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: spec,
            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
        guard result == noErr, let session else { throw FFError(code: result, context: "create native VT session") }
        var value: CFTypeRef?
        VTSessionCopyProperty(session, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, allocator: nil, valueOut: &value)
        hardware = (value as? Bool) == true
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata, value: kCFBooleanTrue)
    }

    private func invalidateBaseSession() {
        condition.lock()
        generation += 1
        let oldSession = session
        session = nil
        condition.broadcast()
        condition.unlock()
        if let oldSession {
            VTDecompressionSessionWaitForAsynchronousFrames(oldSession)
            VTDecompressionSessionInvalidate(oldSession)
        }
        condition.lock()
        pending.removeAll()
        ready.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    func invalidate() {
        invalidateBaseSession()
        elDecoder?.invalidate()
    }

    func reset() throws {
        invalidateBaseSession()
        rpuParser.reset()
        staticHDR.reset()
        elDecoder?.reset()
        failure = nil
        try create()
    }

    func submit(_ packet: Packet, serial: Int) throws -> [VideoFrame] {
        var extraSize = 0
        if let extra = av_packet_get_side_data(packet.ptr, AV_PKT_DATA_NEW_EXTRADATA, &extraSize), extraSize > 0 {
            let next = Data(bytes: extra, count: extraSize)
            if next != configuration { invalidate(); staticHDR.reset(); configuration = next; sourceAnnexB = next.first != 1; try create() }
        }
        guard self.session != nil else { throw FFError(code: -1, context: "VT session closed") }
        condition.lock()
        let entryGeneration = generation
        while pending.count >= maxInFlight && generation == entryGeneration && failure == nil && self.session != nil {
            condition.wait(until: Date().addingTimeInterval(0.02))
        }
        let error = failure
        let stale = (generation != entryGeneration || self.session == nil)
        condition.unlock()
        if let error { throw error }
        if stale { return [] }
        guard self.session != nil else { throw FFError(code: -1, context: "VT session closed") }
        let p = packet.ptr.pointee
        guard let raw = p.data, p.size > 0 else { return [] }
        let pts = (seconds(p.pts != AV_NOPTS ? p.pts : p.dts, timeBase) ?? 0) - startTime
        let duration = seconds(p.duration, timeBase).flatMap { $0 > 0 ? $0 : nil } ?? frameDuration
        var data = Data(bytes: raw, count: Int(p.size))
        var preceding: [VideoFrame] = []
        var hdr: HDR10PlusMetadata?
        var dovi: DoviRenderMetadata?
        var captionSize = 0
        let sideData = av_packet_get_side_data(packet.ptr, AV_PKT_DATA_A53_CC, &captionSize)
        var captions: Data?
        if let sideData, (3...192).contains(captionSize) { captions = Data(bytes: sideData, count: captionSize) }
        var frameColor = color
        if codec == AV_CODEC_ID_HEVC || codec == AV_CODEC_ID_H264 {
            let units = try VideoBitstream.nalUnits(data, lengthSize: lengthSize, annexB: sourceAnnexB)
            let hevc = codec == AV_CODEC_ID_HEVC
            if captions == nil { captions = CaptionUserData.triplets(in: units, hevc: hevc) }
            frameColor = staticHDR.color(for: units, hevc: hevc, base: color)
            let setTypes = hevc ? [32, 33, 34] : [7, 8]
            var changed = false
            for unit in units {
                if let key = VideoBitstream.parameterSetKey(unit, hevc: hevc), parameterSets[key] != unit { parameterSets[key] = unit; changed = true }
            }
            if changed && setTypes.allSatisfy({ type in parameterSets.keys.contains { $0 >> 16 == type } }) {
                let sourceLength = lengthSize
                configuration = parameterSets.keys.sorted().reduce(into: Data()) { $0.append(contentsOf: [0, 0, 0, 1]); $0.append(parameterSets[$1]!) }
                let next = try CompressedVideoFormat.make(codec: codec, width: width, height: height, configuration: configuration).0
                if let current = self.session, VTDecompressionSessionCanAcceptFormatDescription(current, formatDescription: next) {
                    // Same stream, refreshed/added parameter sets (common mid-GOP on Blu-ray): keep the session and its
                    // reference pictures, just tag following samples with the new description.
                    format = next
                } else {
                    preceding = try drain()
                    invalidate()
                    try create()
                }
                lengthSize = sourceLength
            }
            if codec == AV_CODEC_ID_HEVC {
                hdr = HDR10PlusMetadata.fromHEVC(units, frameSize: CGSize(width: Int(width), height: Int(height)))
                if let dv = color.dolbyVision, let rpu = units.first(where: { (($0.first ?? 0) >> 1) & 63 == 62 }) {
                    if dv.profile == 7 || dv.profile == 8 {
                        do { dovi = try rpuParser.parse(rpu) }
                        catch { NSLog("FuseCore: DV P%d RPU parse failed, falling back to base layer: %@", dv.profile, "\(error)"); dovi = nil }
                    } else {
                        dovi = try rpuParser.parse(rpu)
                    }
                }
                if color.dolbyVision?.profile == 7, elDecoder?.enabled == true, dovi?.isFEL == true {
                    let elUnits = units.compactMap { DoviELDecoder.unwrapUNSPEC63($0) }
                    if !elUnits.isEmpty {
                        condition.lock(); let elGen = generation; condition.unlock()
                        elDecoder?.submit(elUnits: elUnits, pts: pts, duration: duration, generation: elGen)
                    }
                }
                if color.dolbyVision?.profile == 5 && dovi == nil { throw FFError(code: -1, context: "DV P5 frame has no valid RPU") }
            }
            // Metal owns DV reconstruction, so give VT an ordinary HEVC base-layer description.
            data = VideoBitstream.lengthPrefixed(units.filter {
                guard codec == AV_CODEC_ID_HEVC else { return true }
                let naluType = (($0.first ?? 0) >> 1) & 63
                return naluType != 62 && naluType != 63
            })
        }
        var block: CMBlockBuffer?
        var result = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block)
        guard result == noErr, let block else { throw FFError(code: result, context: "VT packet buffer") }
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: duration, preferredTimescale: 90000),
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 90000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?; var size = data.count
        result = CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
        guard result == noErr, let sample else { throw FFError(code: result, context: "VT compressed sample") }
        condition.lock()
        let submissionGeneration = generation
        nextSubmissionID &+= 1
        let id = nextSubmissionID
        pending[id] = pts
        condition.unlock()
        let capturedDovi = dovi; let capturedHDR = hdr; let capturedColor = frameColor
        let capturedCaptions = captions
        result = VTDecompressionSessionDecodeFrame(self.session!, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, timestamp, _ in
            guard let self else { return }
            self.condition.lock(); defer { self.condition.broadcast(); self.condition.unlock() }
            self.pending[id] = nil
            guard submissionGeneration == self.generation else { return }
            if status == kVTVideoDecoderReferenceMissingErr { return }
            if status != noErr { self.failure = FFError(code: status, context: "native VT decode"); return }
            if let image {
                var frameInterlaced = self.streamInterlaced
                var frameFieldOrder = self.streamFieldOrder
                if let fc = CVBufferCopyAttachment(image, kCVImageBufferFieldCountKey, nil) as? NSNumber {
                    if fc.intValue == 2 {
                        frameInterlaced = true
                        if let fd = CVBufferCopyAttachment(image, kCVImageBufferFieldDetailKey, nil) as? String {
                            if fd == (kCVImageBufferFieldDetailTemporalBottomFirst as String)
                                || fd == (kCVImageBufferFieldDetailSpatialFirstLineLate as String) {
                                frameFieldOrder = .bottomFirst
                            } else {
                                frameFieldOrder = .topFirst
                            }
                        } else if frameFieldOrder == .progressive {
                            frameFieldOrder = .topFirst
                        }
                    } else if fc.intValue == 1 && !self.streamInterlaced {
                        frameInterlaced = false
                        frameFieldOrder = .progressive
                    }
                }
                let frame = VideoFrame(pixelBuffer: image, pts: timestamp.isValid ? timestamp.seconds : pts,
                    duration: duration, serial: serial, color: capturedColor, aspect: self.aspect, rotation: self.rotation,
                    dovi: capturedDovi, hdr: capturedHDR, isInterlaced: frameInterlaced, fieldOrder: frameFieldOrder,
                    captionTriplets: capturedCaptions, stereo3D: self.streamStereo3D, stereo3DPacking: self.streamStereo3DPacking)
                self.ready.append((gen: submissionGeneration, frame: frame))
            }
        }
        if result != noErr {
            condition.lock(); pending[id] = nil; condition.broadcast(); condition.unlock()
            if result != kVTVideoDecoderReferenceMissingErr { throw FFError(code: result, context: "VT submit") }
        }
        return preceding + takeReady(drain: false)
    }

    func drain() throws -> [VideoFrame] {
        if let session { VTDecompressionSessionFinishDelayedFrames(session); VTDecompressionSessionWaitForAsynchronousFrames(session) }
        elDecoder?.waitForPending()
        condition.lock(); let error = failure; condition.unlock()
        if let error { throw error }
        return takeReady(drain: true)
    }

    private func takeReady(drain: Bool) -> [VideoFrame] {
        var poppedFrames: [(gen: Int, frame: VideoFrame)] = []
        condition.lock()
        ready.sort { $0.frame.pts < $1.frame.pts }
        while let first = ready.first, drain || ready.count > reorderDepth {
            if !drain, pending.values.contains(where: { $0 < first.frame.pts }) { break }
            poppedFrames.append(ready.removeFirst())
        }
        condition.unlock()

        return poppedFrames.map { entry in
            let popped = entry.frame
            if elDecoder?.enabled == true, popped.nativeDovi?.isFEL == true,
               let el = elDecoder?.takeMatching(pts: popped.pts, generation: entry.gen, tolerance: 0.004, timeoutMs: drain ? 25 : 12),
               let pb = popped.pixelBuffer {
                return VideoFrame(pixelBuffer: pb, pts: popped.pts, duration: popped.duration, serial: popped.serial,
                                  color: popped.color, aspect: popped.sampleAspect, rotation: popped.rotation,
                                  dovi: popped.nativeDovi, hdr: popped.hdr10Plus, elPixelBuffer: el,
                                  isInterlaced: popped.isInterlaced, fieldOrder: popped.fieldOrder,
                                  captionTriplets: popped.captionTriplets, stereo3D: popped.stereo3D, stereo3DPacking: popped.stereo3DPacking)
            }
            return popped
        }
    }
}
