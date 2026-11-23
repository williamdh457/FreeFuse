import CFFmpeg
import CoreVideo
import Foundation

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

    init(frame: Frame, pts: Double, duration: Double, serial: Int, streamColor: ColorInfo, rotation: Int = 0) {
        nativeBuffer = nil; elPixelBuffer = nil; nativeDovi = nil
        self.frame = frame
        self.pts = pts; self.duration = duration; self.serial = serial
        self.rotation = rotation
        let f = frame.ptr.pointee
        width = Int(f.width); height = Int(f.height)
        sampleAspect = f.sample_aspect_ratio.num > 0 ? f.sample_aspect_ratio.double : 1
        pixelFormat = AVPixelFormat(f.format)
        isHardware = pixelFormat == AV_PIX_FMT_VIDEOTOOLBOX
        isInterlaced = f.flags & AV_FRAME_FLAG_INTERLACED != 0
        var c = streamColor
        // frame-level color info overrides container info
        if f.color_trc == AVCOL_TRC_SMPTE2084 { c.transfer = .pq }
        else if f.color_trc == AVCOL_TRC_ARIB_STD_B67 { c.transfer = .hlg }
        if f.color_primaries == AVCOL_PRI_BT2020 { c.primaries = .bt2020 }
        else if f.color_primaries == AVCOL_PRI_BT709 { c.primaries = .bt709 }
        if f.colorspace == AVCOL_SPC_BT2020_NCL { c.matrix = .bt2020nc }
        else if f.colorspace == AVCOL_SPC_BT709 { c.matrix = .bt709 }
        else if f.colorspace == AVCOL_SPC_SMPTE170M || f.colorspace == AVCOL_SPC_BT470BG { c.matrix = .bt601 }
        if f.color_range == AVCOL_RANGE_JPEG { c.fullRange = true } else if f.color_range == AVCOL_RANGE_MPEG { c.fullRange = false }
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

    init(pixelBuffer: CVPixelBuffer, pts: Double, duration: Double, serial: Int, color: ColorInfo, aspect: Double, rotation: Int = 0, dovi: DoviRenderMetadata?, hdr: HDR10PlusMetadata? = nil, elPixelBuffer: CVPixelBuffer? = nil) {
        nativeBuffer = pixelBuffer; self.elPixelBuffer = elPixelBuffer; nativeDovi = dovi; frame = nil
        self.pts = pts; self.duration = duration; self.serial = serial; self.color = color
        width = CVPixelBufferGetWidth(pixelBuffer); height = CVPixelBufferGetHeight(pixelBuffer)
        sampleAspect = aspect; self.rotation = rotation; pixelFormat = AV_PIX_FMT_VIDEOTOOLBOX; isHardware = true
        hdr10Plus = hdr
        dynamicPeak = dovi?.maximumNits ?? hdr?.peak; doviMetadata = nil; isInterlaced = false
    }

    public var pixelBuffer: CVPixelBuffer? {
        if let nativeBuffer { return nativeBuffer }
        guard isHardware, let raw = frame?.ptr.pointee.data.3 else { return nil }
        return Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(raw)).takeUnretainedValue()
    }

    public var displaySize: CGSize {
        let w = Double(width) * sampleAspect
        let h = Double(height)
        return (rotation == 90 || rotation == 270) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }
}
