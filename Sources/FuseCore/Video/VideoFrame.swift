import CFFmpeg
import CoreVideo
import Foundation

public enum VideoFieldOrder: Sendable, Equatable {
    case progressive
    case topFirst
    case bottomFirst
}

public final class VideoFrame: @unchecked Sendable {
    private let nativeBuffer: CVPixelBuffer?
    public let elPixelBuffer: CVPixelBuffer?
    public let nativeDovi: DoviRenderMetadata?
    public let frame: Frame?
    public let pts: Double
    public let duration: Double
    public let serial: Int
    public let color: ColorInfo
    public let width: Int
    public let height: Int
    public let sampleAspect: Double
    public let rotation: Int
    public let pixelFormat: AVPixelFormat
    public let isHardware: Bool
    /// Per-frame HDR10+ / dynamic peak if present (nits).
    public let dynamicPeak: Double?
    public let hdr10Plus: HDR10PlusMetadata?
    /// Retained AVDOVIMetadata blob when the stream carries Dolby Vision RPUs.
    public let doviMetadata: UnsafePointer<AVDOVIMetadata>?
    public let isInterlaced: Bool
    public let fieldOrder: VideoFieldOrder
    public let stereo3D: Stereo3DMode
    public let stereo3DPacking: Stereo3DPacking
    let captionTriplets: Data?

    init(frame: Frame, pts: Double, duration: Double, serial: Int, streamColor: ColorInfo, rotation: Int = 0, streamStereo3D: Stereo3DMode = .off, streamStereo3DPacking: Stereo3DPacking = .automatic) {
        nativeBuffer = nil; elPixelBuffer = nil; nativeDovi = nil
        captionTriplets = nil
        self.frame = frame
        self.pts = pts; self.duration = duration; self.serial = serial
        self.rotation = rotation
        self.stereo3DPacking = streamStereo3DPacking
        let f = frame.ptr.pointee
        width = Int(f.width); height = Int(f.height)
        sampleAspect = f.sample_aspect_ratio.num > 0 ? f.sample_aspect_ratio.double : 1
        pixelFormat = AVPixelFormat(f.format)
        isHardware = pixelFormat == AV_PIX_FMT_VIDEOTOOLBOX
        let interlaced = f.flags & AV_FRAME_FLAG_INTERLACED != 0
        isInterlaced = interlaced
        if interlaced {
            fieldOrder = (f.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST != 0) ? .topFirst : .bottomFirst
        } else {
            fieldOrder = .progressive
        }
        if let sd = av_frame_get_side_data(frame.ptr, AV_FRAME_DATA_STEREO3D), let raw = sd.pointee.data {
            let detected = Stereo3DMode.detect(sideDataBytes: UnsafeRawBufferPointer(start: UnsafeRawPointer(raw), count: Int(sd.pointee.size)))
            self.stereo3D = detected != .off ? detected : streamStereo3D
        } else {
            self.stereo3D = streamStereo3D
        }
        var c = streamColor
        // frame-level color info overrides container info (including explicit SDR overrides)
        switch f.color_trc {
        case AVCOL_TRC_SMPTE2084: c.transfer = .pq
        case AVCOL_TRC_ARIB_STD_B67: c.transfer = .hlg
        case AVCOL_TRC_LINEAR: c.transfer = .linear
        case AVCOL_TRC_SMPTE428: c.transfer = .smpte428
        case AVCOL_TRC_BT709, AVCOL_TRC_IEC61966_2_1, AVCOL_TRC_SMPTE170M, AVCOL_TRC_SMPTE240M,
             AVCOL_TRC_GAMMA22, AVCOL_TRC_GAMMA28, AVCOL_TRC_BT2020_10, AVCOL_TRC_BT2020_12:
            c.transfer = .sdr
        default: break
        }
        switch f.color_primaries {
        case AVCOL_PRI_BT2020: c.primaries = .bt2020; c.primariesExplicit = true
        case AVCOL_PRI_BT709: c.primaries = .bt709; c.primariesExplicit = true
        case AVCOL_PRI_SMPTE170M, AVCOL_PRI_SMPTE240M: c.primaries = .bt601; c.primariesExplicit = true
        case AVCOL_PRI_BT470BG: c.primaries = .bt601PAL; c.primariesExplicit = true
        case AVCOL_PRI_SMPTE432: c.primaries = .p3; c.primariesExplicit = true
        case AVCOL_PRI_SMPTE431: c.primaries = .dciP3; c.primariesExplicit = true
        default: break
        }
        switch f.colorspace {
        case AVCOL_SPC_BT2020_NCL: c.matrix = .bt2020nc
        case AVCOL_SPC_BT2020_CL: c.matrix = .bt2020c
        case AVCOL_SPC_BT709: c.matrix = .bt709
        case AVCOL_SPC_SMPTE170M, AVCOL_SPC_BT470BG: c.matrix = .bt601
        case AVCOL_SPC_SMPTE240M: c.matrix = .smpte240m
        case AVCOL_SPC_RGB: c.matrix = .rgb
        default: break
        }
        if f.color_range == AVCOL_RANGE_JPEG { c.fullRange = true; c.rangeExplicit = true }
        else if f.color_range == AVCOL_RANGE_MPEG { c.fullRange = false; c.rangeExplicit = true }
        if c.matrix == .rgb && !c.rangeExplicit { c.fullRange = true }
        let frameChroma = ChromaLocation.from(f.chroma_location)
        if frameChroma != .unspecified { c.chromaLocation = frameChroma }
        if let sd = av_frame_get_side_data(frame.ptr, AV_FRAME_DATA_MASTERING_DISPLAY_METADATA) {
            let md = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVMasteringDisplayMetadata.self).pointee
            if md.has_luminance != 0 { c.mastering = MasteringDisplay(minLuminance: md.min_luminance.double, maxLuminance: md.max_luminance.double) }
        }
        if let sd = av_frame_get_side_data(frame.ptr, AV_FRAME_DATA_CONTENT_LIGHT_LEVEL) {
            let cl = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVContentLightMetadata.self).pointee
            c.contentLight = ContentLightLevel(maxCLL: Double(cl.MaxCLL), maxFALL: Double(cl.MaxFALL))
        }
        var dynamicCurve: HDR10PlusMetadata?
        var dyn: Double?
        if let sd = av_frame_get_side_data(frame.ptr, AV_FRAME_DATA_DYNAMIC_HDR_PLUS) {
            let hp = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVDynamicHDRPlus.self).pointee
            dynamicCurve = HDR10PlusMetadata(hp, frameSize: CGSize(width: width, height: height))
            if hp.num_windows > 0 {
                let p = hp.params.0
                // maxscl is relative to 10000 nits (libplacebo convention)
                let m = max(p.maxscl.0.double, p.maxscl.1.double, p.maxscl.2.double) * 10000
                if m > 0 { dyn = m }
            }
        }
        dynamicPeak = dyn; hdr10Plus = dynamicCurve
        if let sd = av_frame_get_side_data(frame.ptr, AV_FRAME_DATA_DOVI_METADATA) {
            doviMetadata = UnsafeRawPointer(sd.pointee.data).assumingMemoryBound(to: AVDOVIMetadata.self)
        } else { doviMetadata = nil }
        if c.matrix == .unknown { c.matrix = height > 576 || width > 1024 ? .bt709 : .bt601 }
        if c.primaries == .unknown { c.primaries = c.matrix == .bt2020nc ? .bt2020 : (height > 576 ? .bt709 : .bt601) }
        if let desc = av_pix_fmt_desc_get(isHardware ? AVPixelFormat(f.format) : pixelFormat), !isHardware {
            c.bitDepth = Int(desc.pointee.comp.0.depth)
        }
        if let dv = c.dolbyVision {
            c.primaries = .bt2020; c.matrix = .bt2020nc
            c.transfer = dv.blSignalCompatibilityID == 4 ? .hlg : .pq
        }
        color = c
    }

    init(pixelBuffer: CVPixelBuffer, pts: Double, duration: Double, serial: Int, color: ColorInfo, aspect: Double, rotation: Int = 0, dovi: DoviRenderMetadata?, hdr: HDR10PlusMetadata? = nil, elPixelBuffer: CVPixelBuffer? = nil, isInterlaced: Bool = false, fieldOrder: VideoFieldOrder = .progressive,
         captionTriplets: Data? = nil, stereo3D: Stereo3DMode = .off, stereo3DPacking: Stereo3DPacking = .automatic) {
        nativeBuffer = pixelBuffer; self.elPixelBuffer = elPixelBuffer; nativeDovi = dovi; frame = nil
        self.pts = pts; self.duration = duration; self.serial = serial; self.color = color
        width = CVPixelBufferGetWidth(pixelBuffer); height = CVPixelBufferGetHeight(pixelBuffer)
        sampleAspect = aspect; self.rotation = rotation; pixelFormat = AV_PIX_FMT_VIDEOTOOLBOX; isHardware = true
        hdr10Plus = hdr
        dynamicPeak = dovi?.maximumNits ?? hdr?.peak; doviMetadata = nil
        self.isInterlaced = isInterlaced
        self.fieldOrder = isInterlaced ? (fieldOrder == .progressive ? .topFirst : fieldOrder) : .progressive
        self.stereo3D = stereo3D
        self.stereo3DPacking = stereo3DPacking
        self.captionTriplets = captionTriplets
    }

    public var pixelBuffer: CVPixelBuffer? {
        if let nativeBuffer { return nativeBuffer }
        guard isHardware, let raw = frame?.ptr.pointee.data.3 else { return nil }
        return Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(raw)).takeUnretainedValue()
    }

    public var unrotatedDisplaySize: CGSize {
        CGSize(width: Double(width) * sampleAspect, height: Double(height))
    }

    public var displaySize: CGSize {
        let base = unrotatedDisplaySize
        return (rotation == 90 || rotation == 270) ? CGSize(width: base.height, height: base.width) : base
    }
}
