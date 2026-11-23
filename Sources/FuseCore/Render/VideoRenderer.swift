import CFFmpeg
import CoreGraphics
import CoreVideo
import Foundation
import Metal
import simd

public enum ToneMapping: Int32, Sendable, CaseIterable { case clip = 0, bt2390 = 1, hable = 2, reinhard = 3 }

/// What the presentation surface can do.
public struct DisplayCapabilities: Sendable {
    /// Current EDR headroom (1.0 = SDR only).
    public var headroom: Double = 1
    /// Whether the display/surface can use EDR, independent of its momentary headroom.
    public var edrAllowed: Bool
    public init(headroom: Double = 1, edrAllowed: Bool? = nil) {
        self.headroom = headroom.isFinite ? max(1, headroom) : 1
        self.edrAllowed = edrAllowed ?? (self.headroom > 1.01)
    }
}

/// Layer configuration chosen for a frame.
public struct OutputConfig: Equatable, Sendable {
    public var pixelFormat: MTLPixelFormat
    public var colorSpaceName: String
    public var wantsEDR: Bool
    public static func == (a: OutputConfig, b: OutputConfig) -> Bool {
        a.pixelFormat == b.pixelFormat && a.wantsEDR == b.wantsEDR && a.colorSpaceName == b.colorSpaceName
    }
    public var colorSpace: CGColorSpace { CGColorSpace(name: colorSpaceName as CFString)! }
}

public enum VideoScaling: String, Sendable, Codable { case linear, lanczos }

public struct VideoEqualizer: Equatable, Sendable, Codable {
    public var brightness: Float = 0     // -0.5 ... 0.5
    public var contrast: Float = 1       // 0.5 ... 1.5
    public var saturation: Float = 1     // 0.0 ... 2.0
    public var gamma: Float = 1          // 0.5 ... 2.0
    public var hue: Float = 0            // -180 ... 180 degrees

    public init(brightness: Float = 0, contrast: Float = 1, saturation: Float = 1, gamma: Float = 1, hue: Float = 0) {
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
        self.gamma = gamma
        self.hue = hue
    }

    public var isIdentity: Bool {
        abs(brightness) < 1e-4 && abs(contrast - 1) < 1e-4 && abs(saturation - 1) < 1e-4 && abs(gamma - 1) < 1e-4 && abs(hue) < 1e-2
    }
}

public struct RenderSettings: Sendable {
    public var toneMapping: ToneMapping = .bt2390
    public var sdrWhiteNits: Double = 203
    public var hdrEnabled = true
    public var hlgPeakNits: Double = 1000
    /// Apply Dolby Vision RPU reshaping (P5 needs it to look right; P8 falls back to its HDR10 base layer when off).
    public var scaling: VideoScaling = .linear
    public var dynamicPeakDetection = false
    public var dolbyVisionEnabled = true
    public var dolbyVisionFEL = true
    public var dolbyVisionTrims = true
    public var userRotation: Int = 0
    public var flipHorizontal = false
    public var flipVertical = false
    public var equalizer = VideoEqualizer()
    public init() {}

    public var normalizedUserRotation: Int {
        let m = ((userRotation % 360) + 360) % 360
        switch m {
        case 90, 180, 270: return m
        default: return 0
        }
    }

    public var requiresMetalComposition: Bool {
        normalizedUserRotation != 0 || flipHorizontal || flipVertical || !equalizer.isIdentity
    }

    /// Whether Dolby Vision playback requires the Metal renderer (for Profile 7 FEL reconstruction
    /// or L2/L8 target display trims) rather than the compressed system display layer.
    public func requiresMetalForDolbyVision(_ dv: DolbyVisionConfig?) -> Bool {
        guard let dv, dolbyVisionEnabled else { return false }
        if dolbyVisionTrims { return true }
        if dolbyVisionFEL && dv.profile == 7 { return true }
        return false
    }

    /// Convenience flag indicating any advanced Dolby Vision Metal feature (FEL or Target Trims) is enabled.
    public var usesDolbyVisionMetalFeatures: Bool {
        dolbyVisionEnabled && (dolbyVisionFEL || dolbyVisionTrims)
    }
}

/// Converts decoded frames to RGB on the GPU: zero-copy VideoToolbox buffers or uploaded software planes.
public final class VideoRenderer: @unchecked Sendable {
    let ctx = MetalContext.shared
    private let peakDetector = PeakDetector()
    private var textureCache: CVMetalTextureCache?
    private var swPool: [[MTLTexture]] = []
    private var swPoolKey = ""
    private var swIndex = 0
    private var swsCtx: UnsafeMutablePointer<SwsContext>?
    private var swsFrame: Frame?
    public var settings = RenderSettings()
    /// True only when the most recently encoded call actually completed EL decode, texture upload, and valid NLQ composition.
    public private(set) var lastEncodeFELApplied: Bool = false
    /// Backward-compatible alias for `lastEncodeFELApplied`.
    public var lastFrameFELApplied: Bool { lastEncodeFELApplied }

    public init() {
        CVMetalTextureCacheCreate(nil, nil, ctx.device, nil, &textureCache)
    }
    deinit { sws_freeContext(swsCtx) }

    /// Decide the output surface for this frame on this display.
    public func outputConfig(for color: ColorInfo, display: DisplayCapabilities, forceSDR: Bool = false) -> OutputConfig {
        if color.isHDR && (forceSDR || !settings.hdrEnabled) {
            // tone-mapped SDR into an sRGB-encoding target (PiP / thumbnails)
            return OutputConfig(pixelFormat: .bgra8Unorm_srgb, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false)
        }
        if color.isHDR && settings.hdrEnabled {
            // Current headroom can drop to 1 during the EDR ramp or at high brightness.
            // Keep a capable layer opted in; only the tone-mapping ceiling follows current headroom.
            let edr = display.edrAllowed
            // EDR: map into Display P3 (what XDR/EDR panels show); SDR panels: tone + gamut map into BT.709.
            return OutputConfig(pixelFormat: .rgba16Float,
                                colorSpaceName: (edr ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.extendedLinearSRGB) as String,
                                wantsEDR: edr)
        }
        // SDR passthrough: the shader emits the source's gamma-encoded R'G'B' unchanged. Tag the layer with the
        // source primaries but the sRGB transfer, so ColorSync shows the signal as-is on a ~2.2 display (the Infuse /
        // IINA / mpv convention). The ITU-R 709/2020 tags make ColorSync decode with ~2.4 (BT.1886) and re-encode for
        // the display, which measured 117 -> 109 mid-grey and 16 -> 4 shadows: the "FreeFuse looks darker" bug.
        let cs = (color.primaries == .bt2020 ? CGColorSpace.itur_2020_sRGBGamma : CGColorSpace.sRGB) as String
        return OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: cs, wantsEDR: false)
    }

    static let zeroDovi = Data(count: 3520)   // sizeof(DoviParams) in video.metal

    struct VideoVertexParams {
        var rect: SIMD4<Float>
        var rotation: Int32
        var flipH: Int32 = 0
        var flipV: Int32 = 0
        var pad2: Int32 = 0
    }

    struct Uniforms {
        var yuv: simd_float4x4
        var gamut: simd_float4x4
        var p0: SIMD4<Float>
        var p1: SIMD4<Float>
        var p2: SIMD4<Float>
        var hdrKnee: SIMD4<Float> = .zero
        var hdrAnchors: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero)
        var eq0: SIMD4<Float> = SIMD4(0, 1, 1, 1)
        var eq1: SIMD4<Float> = SIMD4(1, 0, 0, 0)
    }

    struct DoviHDR10ExtUniforms {
        var elParams: SIMD4<Float> = .zero
        var nlqOffset: SIMD4<Float> = .zero
        var nlqVdrInMax: SIMD4<Float> = .zero
        var nlqDzSlope: SIMD4<Float> = .zero
        var nlqDzThresh: SIMD4<Float> = .zero
        var trim0: SIMD4<Float> = .zero
        var trim1: SIMD4<Float> = .zero
        var trim2: SIMD4<Float> = .zero
        var hdr10pMeta: SIMD4<Float> = .zero
        var hdr10pWinPeaks: SIMD4<Float> = .zero
        var hdr10pWin1Bounds: SIMD4<Float> = .zero
        var hdr10pWin1Knee: SIMD4<Float> = .zero
        var hdr10pWin1Anchors: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero)
        var hdr10pWin1Ellipse: SIMD4<Float> = .zero
        var hdr10pWin1EllipseRot: SIMD4<Float> = .zero
        var hdr10pWin2Bounds: SIMD4<Float> = .zero
        var hdr10pWin2Knee: SIMD4<Float> = .zero
        var hdr10pWin2Anchors: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero, .zero)
        var hdr10pWin2Ellipse: SIMD4<Float> = .zero
        var hdr10pWin2EllipseRot: SIMD4<Float> = .zero
    }

    public func effectiveRotation(for frame: VideoFrame) -> Int {
        ((frame.rotation + settings.normalizedUserRotation) % 360 + 360) % 360
    }

    public func effectiveDisplaySize(for frame: VideoFrame) -> CGSize {
        let base = frame.displaySize
        let userRot = settings.normalizedUserRotation
        return (userRot == 90 || userRot == 270) ? CGSize(width: base.height, height: base.width) : base
    }

    /// Encodes the frame into `pass` (already begun) covering `rect` (NDC x0,y0,x1,y1).
    /// Returns textures that must stay alive until the command buffer completes.
    public func encode(_ frame: VideoFrame, encoder enc: MTLRenderCommandEncoder, target: OutputConfig,
                       display: DisplayCapabilities, rect: SIMD4<Float>) throws -> [Any] {
        try encodeStatus(frame, encoder: enc, target: target, display: display, rect: rect).keep
    }

    /// Encodes the frame into `pass` (already begun) covering `rect` (NDC x0,y0,x1,y1),
    /// returning both retained resources and whether a draw was actually encoded.
    public func encodeStatus(_ frame: VideoFrame, encoder enc: MTLRenderCommandEncoder, target: OutputConfig,
                             display: DisplayCapabilities, rect: SIMD4<Float>) throws -> (keep: [Any], didEncode: Bool) {
        lastEncodeFELApplied = false
        guard let (textures, baseKeep, bitDepth, msbAligned, planar) = makeTextures(frame) else { return ([], false) }
        var keep = baseKeep
        let c = frame.color
        let isHDR = c.isHDR && settings.hdrEnabled
        let mode: Int32
        // P5 has no conventional HDR10 base: its IPT reshaping remains mandatory even for SDR output.
        let reconstructDovi = settings.dolbyVisionEnabled || c.dolbyVision?.profile == 5
        let dovi = reconstructDovi ? frame.doviMetadata : nil
        var doviMeta: DoviRenderMetadata? = reconstructDovi ? frame.nativeDovi : nil
        if let dovi { doviMeta = DoviParams.renderMetadata(from: dovi) }
        let doviBytes = doviMeta?.shaderBytes
        let doviPeak = doviMeta.map { ($0.maximumNits, $0.minimumNits) }
        if doviBytes != nil && c.isHDR { mode = 4 }
        else if !isHDR && target.pixelFormat == .bgra8Unorm { mode = 0 }
        else if c.transfer == .pq || (c.dolbyVision != nil && c.transfer != .hlg) { mode = 1 }
        else if c.transfer == .hlg { mode = 2 }
        else { mode = 3 }
        let sdrWhite = settings.sdrWhiteNits
        var srcPeak: Double = c.transfer == .hlg ? settings.hlgPeakNits : 1000
        if let m = c.mastering, m.maxLuminance > 0 { srcPeak = m.maxLuminance }
        if let cl = c.contentLight, cl.maxCLL > 100 { srcPeak = min(srcPeak, cl.maxCLL) }
        if settings.dynamicPeakDetection, let peak = peakDetector.measure(frame) { srcPeak = peak }
        if let d = frame.dynamicPeak, d > 100 {
            if frame.hdr10Plus == nil || frame.hdr10Plus?.hasGlobalCurve == true {
                srcPeak = d
            }
        }
        // Source black is passed as 0 (no BT.2390 black-point mapping): the display black level is unknown (dstMin = 0),
        // and mapping mastering-min (or the 0.005-nit default) to 0 crushed shadows (0.25 -> 0.19 nit) only when tone
        // mapping was active, so the same shadows changed with the EDR headroom (≈14% at 1 nit between headroom 4 and 8).
        let srcMin: Double = 0
        if let (mx, _) = doviPeak, mx > 100 { srcPeak = mx }
        let dstPeak = target.wantsEDR ? max(sdrWhite, sdrWhite * display.headroom) : sdrWhite
        let outPrimaries: ColorPrimaries = target.pixelFormat == .bgra8Unorm ? c.primaries : (target.wantsEDR ? .p3 : .bt709)
        let texScale: Double = bitDepth > 8 ? (msbAligned ? 65535.0 / Double(((1 << bitDepth) - 1) << (16 - bitDepth)) : 65535.0 / Double((1 << bitDepth) - 1)) : 1
        let eq = settings.equalizer
        let eqActive: Float = eq.isIdentity ? 0 : 1
        let hueRad = eq.hue * Float.pi / 180.0
        var u = Uniforms(
            yuv: ColorMath.yuvToRGB(matrix: c.matrix, fullRange: c.fullRange, bitDepth: bitDepth),
            gamut: ColorMath.float4x4(ColorMath.gamut(from: c.primaries == .unknown ? .bt709 : c.primaries, to: outPrimaries)),
            p0: SIMD4(Float(texScale), Float(srcPeak), Float(srcMin), Float(dstPeak)),
            p1: SIMD4(0, Float(sdrWhite), Float(settings.hlgPeakNits), Float(sdrWhite)),
            p2: SIMD4(0, settings.scaling == .lanczos ? 1 : 0, 0, 0),
            eq0: SIMD4(min(0.5, max(-0.5, eq.brightness)), min(1.5, max(0.5, eq.contrast)), min(2.0, max(0.0, eq.saturation)), min(2.0, max(0.5, eq.gamma))),
            eq1: SIMD4(cos(hueRad), sin(hueRad), eqActive, 0))
        var ext = DoviHDR10ExtUniforms()
        if let hdr = frame.hdr10Plus, doviBytes == nil {
            func packAnchors(_ list: [Double]) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
                let a = list.map(Float.init) + [Float](repeating: 0, count: max(0, 16 - list.count))
                return (SIMD4(a[0], a[1], a[2], a[3]), SIMD4(a[4], a[5], a[6], a[7]),
                        SIMD4(a[8], a[9], a[10], a[11]), SIMD4(a[12], a[13], a[14], a[15]))
            }
            func packEllipse(_ w: HDR10PlusWindow) -> (SIMD4<Float>, SIMD4<Float>) {
                guard let c = w.ellipseCenter, let r = w.ellipseRadii, r.x > 0, r.y > 0 else { return (.zero, .zero) }
                let rad = w.ellipseRotation * Float.pi / 180.0
                return (SIMD4(c.x, c.y, r.x, r.y), SIMD4(cos(rad), sin(rad), min(1, max(0, w.ellipseInnerRatio)), 0))
            }
            let w0 = hdr.window(at: 0)
            let w1 = hdr.window(at: 1)
            let w2 = hdr.window(at: 2)
            if let w0 {
                u.hdrKnee = SIMD4(Float(w0.kneeX), Float(w0.kneeY), Float(w0.anchors.count), 1)
                u.hdrAnchors = packAnchors(w0.anchors)
            } else {
                u.hdrKnee = .zero
            }
            let mask = (w0 != nil ? 1 : 0) | (w1 != nil ? 2 : 0) | (w2 != nil ? 4 : 0)
            ext.hdr10pMeta = SIMD4(
                Float(mask),
                Float(w1?.overlapProcessOption ?? 0),
                Float(w2?.overlapProcessOption ?? 0),
                w0?.colorSaturationWeight ?? 1.0
            )
            let frameAspect: Float = (frame.width > 0 && frame.height > 0) ? Float(frame.width) / Float(frame.height) : 1.0
            ext.hdr10pWinPeaks = SIMD4(Float(w0?.peak ?? 0), Float(w1?.peak ?? 0), Float(w2?.peak ?? 0), frameAspect)
            if let w1 {
                ext.hdr10pWin1Bounds = w1.bounds
                ext.hdr10pWin1Knee = SIMD4(Float(w1.kneeX), Float(w1.kneeY), Float(w1.anchors.count), w1.colorSaturationWeight)
                ext.hdr10pWin1Anchors = packAnchors(w1.anchors)
                let (ell, rot) = packEllipse(w1)
                ext.hdr10pWin1Ellipse = ell
                ext.hdr10pWin1EllipseRot = rot
            }
            if let w2 {
                ext.hdr10pWin2Bounds = w2.bounds
                ext.hdr10pWin2Knee = SIMD4(Float(w2.kneeX), Float(w2.kneeY), Float(w2.anchors.count), w2.colorSaturationWeight)
                ext.hdr10pWin2Anchors = packAnchors(w2.anchors)
                let (ell, rot) = packEllipse(w2)
                ext.hdr10pWin2Ellipse = ell
                ext.hdr10pWin2EllipseRot = rot
            }
        }
        var felApplied = false
        var elTextures: [MTLTexture] = [textures[0], textures[min(1, textures.count - 1)]]
        if mode == 4, reconstructDovi, doviBytes != nil, settings.dolbyVisionFEL,
           doviMeta?.isFEL == true,
           let nlq = doviMeta?.nlq, nlq.enabled,
           (nlq.vdrInMax.x > 0 || nlq.vdrInMax.y > 0 || nlq.vdrInMax.z > 0),
           (nlq.linearDeadzoneSlope.x > 0 || nlq.linearDeadzoneSlope.y > 0 || nlq.linearDeadzoneSlope.z > 0 ||
            nlq.linearDeadzoneThreshold.x > 0 || nlq.linearDeadzoneThreshold.y > 0 || nlq.linearDeadzoneThreshold.z > 0),
           let elPB = frame.elPixelBuffer,
           let (elTex, elKeep, elBits, elMsb, _) = hwTextures(elPB), elTex.count >= 2 {
            let elScale: Float = elBits > 8
                ? Float(elMsb ? 65535.0 / Double(((1 << elBits) - 1) << (16 - elBits)) : 65535.0 / Double((1 << elBits) - 1))
                : 1.0
            let elMax = Float((1 << max(8, nlq.elBitDepth)) - 1)
            ext.elParams = SIMD4(1.0, elScale, elMax, 0)
            ext.nlqOffset = SIMD4(nlq.offsetCode, 0)
            ext.nlqVdrInMax = SIMD4(nlq.vdrInMax, 0)
            ext.nlqDzSlope = SIMD4(nlq.linearDeadzoneSlope, 0)
            ext.nlqDzThresh = SIMD4(nlq.linearDeadzoneThreshold, 0)
            elTextures = [elTex[0], elTex[1]]
            keep.append(contentsOf: elKeep)
            felApplied = true
        }
        if reconstructDovi, doviBytes != nil, settings.dolbyVisionTrims,
           let doviMeta, !doviMeta.trims.isEmpty,
           let trim = DoviTrimPass.interpolated(from: doviMeta.trims, targetPeakNits: dstPeak,
                                                targetPrimaries: outPrimaries, targetMinNits: 0),
           !trim.isNeutral {
            ext.trim0 = SIMD4(1.0, trim.slope, trim.offset, trim.power)
            ext.trim1 = SIMD4(trim.chromaWeight, trim.saturationGain, trim.msWeight, trim.midContrast)
            let l1MinPQ = Float(ColorMath.pqOETF(max(0, doviMeta.l1MinNits)))
            let l1AvgPQ = Float(doviMeta.l1AvgNits > 0 ? ColorMath.pqOETF(doviMeta.l1AvgNits) : 0)
            let l1MaxPQ = Float(ColorMath.pqOETF(max(1, doviMeta.maximumNits)))
            ext.trim2 = SIMD4(trim.clipTrim, l1MinPQ, l1AvgPQ, l1MaxPQ)
        }
        let pipe = try ctx.videoPipeline(.init(planar: planar, mode: mode, tonemap: settings.toneMapping.rawValue, ambient: false, format: target.pixelFormat))
        enc.setRenderPipelineState(pipe)
        var vp = VideoVertexParams(rect: rect, rotation: Int32(effectiveRotation(for: frame)), flipH: settings.flipHorizontal ? 1 : 0, flipV: settings.flipVertical ? 1 : 0)
        enc.setVertexBytes(&vp, length: MemoryLayout<VideoVertexParams>.stride, index: 0)
        for (i, t) in textures.enumerated() { enc.setFragmentTexture(t, index: i) }
        enc.setFragmentTexture(elTextures[0], index: 3)
        enc.setFragmentTexture(elTextures[1], index: 4)
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        if let doviBytes {
            doviBytes.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        } else {
            VideoRenderer.zeroDovi.withUnsafeBytes { enc.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
        }
        enc.setFragmentBytes(&ext, length: MemoryLayout<DoviHDR10ExtUniforms>.stride, index: 2)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        lastEncodeFELApplied = felApplied
        return (keep, true)
    }

    // MARK: textures

    private func makeTextures(_ f: VideoFrame) -> (tex: [MTLTexture], keep: [Any], bits: Int, msb: Bool, planar: Bool)? {
        if let pb = f.pixelBuffer { return hwTextures(pb) }
        return swTextures(f)
    }

    private func hwTextures(_ pb: CVPixelBuffer) -> ([MTLTexture], [Any], Int, Bool, Bool)? {
        guard let cache = textureCache else { return nil }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let tenBit: Set<OSType> = [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                                   kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                                   kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange]
        let sixteen: Set<OSType> = [0x73763136 /* sv16 */]
        let deep = tenBit.contains(fmt) || sixteen.contains(fmt)
        let bits = tenBit.contains(fmt) ? 10 : (sixteen.contains(fmt) ? 16 : 8)
        var tex: [MTLTexture] = [], keep: [Any] = [pb]
        for plane in 0..<2 {
            let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
            let pf: MTLPixelFormat = plane == 0 ? (deep ? .r16Unorm : .r8Unorm) : (deep ? .rg16Unorm : .rg8Unorm)
            var cvt: CVMetalTexture?
            guard CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, pf, w, h, plane, &cvt) == kCVReturnSuccess,
                  let cvt, let t = CVMetalTextureGetTexture(cvt) else { return nil }
            tex.append(t); keep.append(cvt)
        }
        return (tex, keep, bits, true, false)
    }

    private func swTextures(_ vf: VideoFrame) -> ([MTLTexture], [Any], Int, Bool, Bool)? {
        guard let ownedFrame = vf.frame else { return nil }
        var f = ownedFrame.ptr
        var pixfmt = AVPixelFormat(f.pointee.format)
        guard var desc = av_pix_fmt_desc_get(pixfmt) else { return nil }
        let isPlanarYUV = desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_PLANAR) != 0 && desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_RGB) == 0
            && desc.pointee.nb_components == 3 && desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_BE) == 0
        let isNV = pixfmt == AV_PIX_FMT_NV12 || pixfmt == AV_PIX_FMT_P010LE || pixfmt == AV_PIX_FMT_P016LE
        if !(isPlanarYUV || isNV) {
            // convert anything else (RGB, packed YUV, paletted...) to yuv444p16
            guard let conv = convertSW(f) else { return nil }
            f = conv; pixfmt = AV_PIX_FMT_YUV444P16LE; desc = av_pix_fmt_desc_get(pixfmt)!
        }
        let depth = Int(desc.pointee.comp.0.depth)
        let deep = depth > 8
        let planes = isNV ? 2 : 3
        let w = Int(f.pointee.width), h = Int(f.pointee.height)
        let cw = -((-w) >> Int(desc.pointee.log2_chroma_w)), ch = -((-h) >> Int(desc.pointee.log2_chroma_h))
        let key = "\(w)x\(h)-\(pixfmt.rawValue)"
        if key != swPoolKey {
            swPool = (0..<3).map { _ in
                (0..<planes).map { p in
                    let pf: MTLPixelFormat = isNV && p == 1 ? (deep ? .rg16Unorm : .rg8Unorm) : (deep ? .r16Unorm : .r8Unorm)
                    let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pf, width: p == 0 ? w : cw, height: p == 0 ? h : ch, mipmapped: false)
                    d.storageMode = .shared; d.usage = .shaderRead
                    return ctx.device.makeTexture(descriptor: d)!
                }
            }
            swPoolKey = key
        }
        swIndex = (swIndex + 1) % swPool.count
        let set = swPool[swIndex]
        for p in 0..<planes {
            let t = set[p]
            guard let data = f.pointee.data_ptr(p) else { continue }
            t.replace(region: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0, withBytes: data,
                      bytesPerRow: Int(f.pointee.linesize_at(p)))
        }
        let msb = pixfmt == AV_PIX_FMT_P010LE || pixfmt == AV_PIX_FMT_P016LE
        return (set, [ownedFrame], depth, msb, !isNV)
    }

    private func convertSW(_ f: UnsafeMutablePointer<AVFrame>) -> UnsafeMutablePointer<AVFrame>? {
        let w = f.pointee.width, h = f.pointee.height
        swsCtx = sws_getCachedContext(swsCtx, w, h, AVPixelFormat(f.pointee.format), w, h, AV_PIX_FMT_YUV444P16LE,
                                      Int32(SWS_BICUBIC.rawValue), nil, nil, nil)
        if swsFrame == nil || swsFrame!.ptr.pointee.width != w || swsFrame!.ptr.pointee.height != h {
            let fr = Frame()
            fr.ptr.pointee.width = w; fr.ptr.pointee.height = h; fr.ptr.pointee.format = AV_PIX_FMT_YUV444P16LE.rawValue
            av_frame_get_buffer(fr.ptr, 0)
            swsFrame = fr
        }
        let dst = swsFrame!.ptr
        _ = withUnsafePointer(to: &f.pointee.data) { sp in
            withUnsafePointer(to: &f.pointee.linesize) { sl in
                withUnsafeMutablePointer(to: &dst.pointee.data) { dp in
                    withUnsafeMutablePointer(to: &dst.pointee.linesize) { dl in
                        sws_scale(swsCtx,
                                  UnsafeRawPointer(sp).assumingMemoryBound(to: UnsafePointer<UInt8>?.self),
                                  UnsafeRawPointer(sl).assumingMemoryBound(to: Int32.self), 0, h,
                                  UnsafeMutableRawPointer(dp).assumingMemoryBound(to: UnsafeMutablePointer<UInt8>?.self),
                                  UnsafeMutableRawPointer(dl).assumingMemoryBound(to: Int32.self))
                    }
                }
            }
        }
        return dst
    }
}

extension AVFrame {
    func data_ptr(_ i: Int) -> UnsafeMutablePointer<UInt8>? {
        withUnsafeBytes(of: data) { $0.load(fromByteOffset: i * MemoryLayout<UnsafeMutablePointer<UInt8>?>.stride, as: UnsafeMutablePointer<UInt8>?.self) }
    }
    func linesize_at(_ i: Int) -> Int32 {
        withUnsafeBytes(of: linesize) { $0.load(fromByteOffset: i * 4, as: Int32.self) }
    }
}
