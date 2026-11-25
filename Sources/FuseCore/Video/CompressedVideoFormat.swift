import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation

/// Shared sample-description construction; no decode session is created for the system renderer.
enum CompressedVideoFormat {
    static func colorExtensions(_ color: ColorInfo) -> [CFString: Any] {
        var result: [CFString: Any] = [kCMFormatDescriptionExtension_FullRangeVideo: color.fullRange]
        switch color.primaries {
        case .bt2020: result[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_ITU_R_2020
        case .bt709: result[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_ITU_R_709_2
        case .bt601: result[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_SMPTE_C
        case .bt601PAL: result[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_EBU_3213
        case .p3: result[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_P3_D65
        case .dciP3: result[kCMFormatDescriptionExtension_ColorPrimaries] = kCVImageBufferColorPrimaries_DCI_P3
        default: break
        }
        switch color.transfer {
        case .pq: result[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        case .hlg: result[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        case .sdr: result[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_ITU_R_709_2
        case .linear: result[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_Linear
        case .smpte428: result[kCMFormatDescriptionExtension_TransferFunction] = kCVImageBufferTransferFunction_SMPTE_ST_428_1
        }
        switch color.matrix {
        case .bt2020nc, .bt2020c: result[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_2020
        case .bt709: result[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        case .bt601: result[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case .smpte240m: result[kCMFormatDescriptionExtension_YCbCrMatrix] = kCVImageBufferYCbCrMatrix_SMPTE_240M_1995
        default: break
        }
        return result
    }

    static func nalUnitLengthSize(codec: AVCodecID, configuration: Data) -> (isAnnexB: Bool, lengthSize: Int) {
        let isAnnexB = configuration.first != 1
        guard !isAnnexB else { return (true, 4) }
        if codec == AV_CODEC_ID_H264, configuration.count > 4 {
            return (false, Int(configuration[4] & 3) + 1)
        }
        if codec == AV_CODEC_ID_HEVC, configuration.count > 21 {
            return (false, Int(configuration[21] & 3) + 1)
        }
        return (false, 4)
    }

    static func make(codec: AVCodecID, width: Int32, height: Int32, configuration: Data, color: ColorInfo? = nil) throws -> (CMVideoFormatDescription, Int) {
        var lengthSize = 4
        let type: CMVideoCodecType, atom: String
        switch codec {
        case AV_CODEC_ID_H264: type = kCMVideoCodecType_H264; atom = "avcC"
        case AV_CODEC_ID_HEVC: type = kCMVideoCodecType_HEVC; atom = "hvcC"
        case AV_CODEC_ID_VP9: type = kCMVideoCodecType_VP9; atom = "vpcC"
        case AV_CODEC_ID_AV1: type = kCMVideoCodecType_AV1; atom = "av1C"
        default: throw FFError(code: -1, context: "native VT codec unsupported")
        }
        var desc: CMVideoFormatDescription?
        let status: OSStatus
        if configuration.first == 1 || codec == AV_CODEC_ID_VP9 || codec == AV_CODEC_ID_AV1 {
            lengthSize = nalUnitLengthSize(codec: codec, configuration: configuration).lengthSize
            var normalized = configuration
            if codec == AV_CODEC_ID_H264, normalized.count > 4 { normalized[4] |= 3 }
            if codec == AV_CODEC_ID_HEVC, normalized.count > 21 { normalized[21] |= 3 }
            var extensions = color.map(colorExtensions) ?? [:]
            extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = [atom: normalized]
            status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: type, width: width, height: height,
                                                    extensions: extensions as CFDictionary, formatDescriptionOut: &desc)
        } else {
            let units = try VideoBitstream.nalUnits(configuration, lengthSize: 4)
            let required: Set<Int> = codec == AV_CODEC_ID_H264 ? [7, 8] : [32, 33, 34]
            let present = Set(units.filter { !$0.isEmpty }.map { codec == AV_CODEC_ID_H264 ? Int($0[0] & 31) : Int($0[0] >> 1 & 63) })
            guard required.isSubset(of: present) else { throw FFError(code: -1, context: "missing video parameter sets") }
            let storage = units.map { [UInt8]($0) }
            let allocations = storage.map { unit -> UnsafeMutablePointer<UInt8> in
                let p = UnsafeMutablePointer<UInt8>.allocate(capacity: unit.count); p.initialize(from: unit, count: unit.count); return p
            }
            defer { allocations.forEach { $0.deallocate() } }
            let pointers = allocations.map { UnsafePointer($0) }; let sizes = storage.map(\.count)
            status = pointers.withUnsafeBufferPointer { ps in sizes.withUnsafeBufferPointer { ss in
                if codec == AV_CODEC_ID_H264 {
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                        parameterSetPointers: ps.baseAddress!, parameterSetSizes: ss.baseAddress!, nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
                }
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: pointers.count,
                    parameterSetPointers: ps.baseAddress!, parameterSetSizes: ss.baseAddress!, nalUnitHeaderLength: 4, extensions: color.map { colorExtensions($0) as CFDictionary }, formatDescriptionOut: &desc)
            } }
        }
        guard status == noErr, let desc else { throw FFError(code: status, context: "VT format description") }
        return (desc, lengthSize)
    }
    /// ISO/IEC 14496-15 HEVCDecoderConfigurationRecord built from Annex-B parameter sets (TS/raw streams carry no hvcC).
    /// Profile/tier/level, chroma format and bit depths come from the first SPS; arrays keep VPS, SPS, PPS, then SEI.
    static func hevcConfiguration(fromAnnexB configuration: Data) throws -> Data {
        let units = try VideoBitstream.nalUnits(configuration, lengthSize: 4, annexB: true).filter { $0.count > 2 }
        func type(_ unit: Data) -> Int { Int(unit[unit.startIndex] >> 1 & 63) }
        var groups: [Int: [Data]] = [:]
        for unit in units where [32, 33, 34, 39].contains(type(unit)) {
            if type(unit) != 39, let key = VideoBitstream.parameterSetKey(unit, hevc: true),
               groups[type(unit)]?.contains(where: { VideoBitstream.parameterSetKey($0, hevc: true) == key }) == true { continue }
            groups[type(unit), default: []].append(unit)
        }
        guard let sps = groups[33]?.first, groups[32] != nil, groups[34] != nil else {
            throw FFError(code: -1, context: "missing video parameter sets")
        }
        let info = try HEVCSequenceInfo(sps: sps)
        var out = Data([1, info.profileByte])
        out.append(contentsOf: info.compatibility)
        out.append(contentsOf: info.constraints)
        out.append(info.level)
        out.append(contentsOf: [0xF0, 0x00, 0xFC, 0xFC | UInt8(info.chromaFormat & 3),
                                0xF8 | UInt8(info.bitDepthLuma - 8 & 7), 0xF8 | UInt8(info.bitDepthChroma - 8 & 7), 0, 0])
        out.append(UInt8((info.maxSubLayers & 7) << 3 | (info.temporalIdNested ? 4 : 0) | 3))
        let order = [32, 33, 34, 39].filter { groups[$0] != nil }
        out.append(UInt8(order.count))
        for t in order {
            let list = groups[t]!
            out.append(0x80 | UInt8(t)); out.append(UInt8(list.count >> 8)); out.append(UInt8(list.count & 0xff))
            for unit in list { out.append(UInt8(unit.count >> 8)); out.append(UInt8(unit.count & 0xff)); out.append(unit) }
        }
        return out
    }

    /// 24-byte DOVIDecoderConfigurationRecord ('dvcC') for profiles up to 7, from the stream's DV configuration.
    static func dolbyVisionConfiguration(_ dv: DolbyVisionConfig) -> Data {
        var config = Data(repeating: 0, count: 24)
        config[0] = 1; config[1] = 0
        config[2] = UInt8((dv.profile & 0x7f) << 1 | (dv.level >> 5 & 1))
        config[3] = UInt8((dv.level & 31) << 3 | (dv.rpuPresent ? 4 : 0) | (dv.elPresent ? 2 : 0) | (dv.blPresent ? 1 : 0))
        config[4] = UInt8((dv.blSignalCompatibilityID & 15) << 4)
        return config
    }

    /// System Dolby Vision format description: 'dvh1' with both hvcC and dvcC atoms (Annex-B input gets a built hvcC).
    static func makeDolbyVision(_ dv: DolbyVisionConfig, width: Int32, height: Int32, configuration: Data, color: ColorInfo) throws -> CMVideoFormatDescription {
        var hvcC = configuration.first == 1 ? configuration : try hevcConfiguration(fromAnnexB: configuration)
        if hvcC.count > 21 { hvcC[21] |= 3 }
        var values = colorExtensions(color)
        values[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["hvcC": hvcC, "dvcC": dolbyVisionConfiguration(dv)]
        var desc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_DolbyVisionHEVC,
            width: width, height: height, extensions: values as CFDictionary, formatDescriptionOut: &desc)
        guard status == noErr, let desc else { throw FFError(code: status, context: "system DV format") }
        return desc
    }
}

/// Fields of an HEVC SPS needed for hvcC: profile_tier_level, chroma format and bit depths.
struct HEVCSequenceInfo {
    var profileByte: UInt8 = 0
    var compatibility: [UInt8] = []
    var constraints: [UInt8] = []
    var level: UInt8 = 0
    var maxSubLayers = 1
    var temporalIdNested = false
    var chromaFormat = 1
    var bitDepthLuma = 8
    var bitDepthChroma = 8
    var width = 0, height = 0

    init(sps: Data) throws {
        var rbsp: [UInt8] = []; var zeros = 0
        for byte in sps.dropFirst(2) {
            if zeros >= 2 && byte == 3 { zeros = 0; continue }
            zeros = byte == 0 ? zeros + 1 : 0; rbsp.append(byte)
        }
        var bit = 0
        func bits(_ n: Int) throws -> Int {
            var value = 0
            for _ in 0..<n {
                guard bit / 8 < rbsp.count else { throw FFError(code: -1, context: "truncated HEVC SPS") }
                value = value << 1 | Int(rbsp[bit / 8] >> (7 - UInt8(bit % 8)) & 1); bit += 1
            }
            return value
        }
        func bytes(_ n: Int) throws -> [UInt8] { try (0..<n).map { _ in UInt8(try bits(8)) } }
        func ue() throws -> Int {
            var leading = 0
            while try bits(1) == 0 { leading += 1; if leading > 31 { throw FFError(code: -1, context: "invalid HEVC SPS") } }
            return (1 << leading) - 1 + (try bits(leading))
        }
        _ = try bits(4)                                   // sps_video_parameter_set_id
        let maxSubLayersMinus1 = try bits(3)
        maxSubLayers = maxSubLayersMinus1 + 1
        temporalIdNested = try bits(1) == 1
        profileByte = UInt8(try bits(8))                  // profile_space(2) tier(1) profile_idc(5)
        compatibility = try bytes(4)
        constraints = try bytes(6)
        level = UInt8(try bits(8))
        var profilePresent: [Bool] = [], levelPresent: [Bool] = []
        for _ in 0..<maxSubLayersMinus1 { profilePresent.append(try bits(1) == 1); levelPresent.append(try bits(1) == 1) }
        if maxSubLayersMinus1 > 0 { for _ in maxSubLayersMinus1..<8 { _ = try bits(2) } }
        for i in 0..<maxSubLayersMinus1 {
            if profilePresent[i] { _ = try bits(88) }
            if levelPresent[i] { _ = try bits(8) }
        }
        _ = try ue()                                      // sps_seq_parameter_set_id
        chromaFormat = try ue()
        guard chromaFormat <= 3 else { throw FFError(code: -1, context: "invalid HEVC chroma format") }
        if chromaFormat == 3 { _ = try bits(1) }          // separate_colour_plane_flag
        width = try ue(); height = try ue()
        if try bits(1) == 1 { for _ in 0..<4 { _ = try ue() } }   // conformance window
        bitDepthLuma = try ue() + 8; bitDepthChroma = try ue() + 8
        guard (8...16).contains(bitDepthLuma), (8...16).contains(bitDepthChroma) else { throw FFError(code: -1, context: "invalid HEVC bit depth") }
    }
}
