import CFFmpeg
import CoreGraphics
import CoreVideo
import Foundation
import Metal
import simd

public enum ToneMapping: Int32, Sendable, CaseIterable {
    case clip = 0, bt2390 = 1, hable = 2, reinhard = 3, spline = 4, appleEDR = 5
}

/// CoreAnimation EDR metadata attached to `CAMetalLayer` when delegating final display tone mapping
/// and ambient/backlight adaptation to macOS WindowServer (`CAEDRMetadata`, Apple public API).
public enum SystemEDRMetadata: Equatable, Sendable {
    /// Display-referred linear BT.2020 nits scaled by `opticalOutputScale` (`1.0` = `100 nits` diffuse white).
    /// Carries static mastering display luminance and optional CLLI (`maxCLL` / `maxFALL`) separately without conflating them.
    case hdr10(minLuminance: Float, maxLuminance: Float, maxCLL: UInt16?, maxFALL: UInt16?, opticalOutputScale: Float)
    /// Scene-referred HLG linear BT.2020 scaled to Apple's `0...12` convention (`0.5 -> 1.0`, `0.75 -> 3.1796`, `1.0 -> 12.0`).
    /// macOS applies the display-referred HLG OOTF and ambient viewing adaptation natively.
    case hlg
}

/// HDR display brightness & shadow adaptation profile for SDR / low-headroom screens (e.g. MacBook Air LCD).
/// Automatically yields to Apple XDR Reference Mode (`referenceHeadroom > 1.01`).
public enum HDRDisplayAdaptation: String, Sendable, CaseIterable, Codable {
    /// Strict studio reference white (203 nits, or 100 nits in Reference Mode) with zero shadow lift.
    case reference
    /// Automatically adapts reference white (~145 nits) and gentle black-anchored shadow lift on non-XDR / low-headroom
    /// displays (`potentialHeadroom <= 2.2`), while staying neutral on true HDR/XDR displays (`potentialHeadroom > 2.2`).
    case balanced
    /// Stronger brightness (~110 nits white) and shadow recovery for very dark HDR masters in lit rooms / SDR laptops.
    case darkRoomBoost

    public var title: String {
        switch self {
        case .reference: "标准参考"
        case .balanced: "均衡自适应"
        case .darkRoomBoost: "暗场增强"
        }
    }
}

/// Physical color gamut capability of the target display surface.
public enum DisplayGamut: String, Sendable, Equatable, Codable {
    case srgb, p3, bt2020

    public var colorPrimaries: ColorPrimaries {
        switch self {
        case .srgb: return .bt709
        case .p3: return .p3
        case .bt2020: return .bt2020
        }
    }
}

/// What the presentation surface can do.
public struct DisplayCapabilities: Sendable, Equatable {
    /// Current EDR headroom (1.0 = SDR only).
    public var headroom: Double = 1
    /// Maximum potential EDR headroom of the screen (e.g. 1.0 SDR monitor, 2.0 MacBook Air LCD, 16.0 MacBook Pro XDR).
    public var potentialHeadroom: Double = 1
    /// Whether the display/surface can use EDR, independent of its momentary headroom.
    public var edrAllowed: Bool
    /// Target display color gamut (sRGB / Display P3 / BT.2020).
    public var gamut: DisplayGamut
    /// Non-zero when macOS Reference Mode is active (e.g. 10.0 for 1000-nit XDR Reference Mode at 100-nit SDR white).
    public var referenceHeadroom: Double = 0

    public init(headroom: Double = 1, edrAllowed: Bool? = nil, gamut: DisplayGamut? = nil,
                referenceHeadroom: Double = 0, potentialHeadroom: Double? = nil) {
        self.headroom = headroom.isFinite ? max(1, headroom) : 1
        let edr = edrAllowed ?? (self.headroom > 1.01)
        self.edrAllowed = edr
        if let p = potentialHeadroom, p.isFinite {
            self.potentialHeadroom = max(self.headroom, max(1, p))
        } else {
            self.potentialHeadroom = edr ? max(self.headroom, 2.0) : max(self.headroom, 1.0)
        }
        self.gamut = gamut ?? (edr ? .p3 : .srgb)
        self.referenceHeadroom = (referenceHeadroom.isFinite && referenceHeadroom > 0) ? referenceHeadroom : 0
    }
}

/// Layer configuration chosen for a frame.
public struct OutputConfig: Equatable, Sendable {
    public var pixelFormat: MTLPixelFormat
    public var colorSpaceName: String
    public var wantsEDR: Bool
    public var edrMetadata: SystemEDRMetadata?

    public init(pixelFormat: MTLPixelFormat, colorSpaceName: String, wantsEDR: Bool, edrMetadata: SystemEDRMetadata? = nil) {
        self.pixelFormat = pixelFormat
        self.colorSpaceName = colorSpaceName
        self.wantsEDR = wantsEDR
        self.edrMetadata = edrMetadata
    }

    public static func == (a: OutputConfig, b: OutputConfig) -> Bool {
        a.pixelFormat == b.pixelFormat && a.wantsEDR == b.wantsEDR
            && a.colorSpaceName == b.colorSpaceName && a.edrMetadata == b.edrMetadata
    }
    public var colorSpace: CGColorSpace { CGColorSpace(name: colorSpaceName as CFString)! }

    /// Canonical output primaries matching `colorSpaceName`.
    public var primaries: ColorPrimaries {
        if colorSpaceName == (CGColorSpace.extendedLinearITUR_2020 as String)
            || colorSpaceName == (CGColorSpace.itur_2020_sRGBGamma as String)
            || colorSpaceName == (CGColorSpace.itur_2020 as String)
            || colorSpaceName == (CGColorSpace.extendedITUR_2020 as String) {
            return .bt2020
        }
        if colorSpaceName == (CGColorSpace.extendedLinearDisplayP3 as String)
            || colorSpaceName == (CGColorSpace.displayP3 as String)
            || colorSpaceName == (CGColorSpace.extendedDisplayP3 as String) {
            return .p3
        }
        return .bt709
    }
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

public struct VideoCropInsets: Equatable, Sendable, Codable {
    public var top: Double
    public var bottom: Double
    public var left: Double
    public var right: Double

    public static let zero = VideoCropInsets()

    public init(top: Double = 0, bottom: Double = 0, left: Double = 0, right: Double = 0) {
        self.top = top
        self.bottom = bottom
        self.left = left
        self.right = right
    }

    public var normalized: VideoCropInsets {
        func clamp(_ v: Double) -> Double { v.isFinite ? min(0.9, max(0, v)) : 0 }
        var t = clamp(top), b = clamp(bottom), l = clamp(left), r = clamp(right)
        if l + r > 0.9 {
            let scale = 0.9 / (l + r)
            l *= scale; r *= scale
        }
        if t + b > 0.9 {
            let scale = 0.9 / (t + b)
            t *= scale; b *= scale
        }
        return VideoCropInsets(top: t, bottom: b, left: l, right: r)
    }

    public var isZero: Bool {
        let n = normalized
        return n.top < 1e-4 && n.bottom < 1e-4 && n.left < 1e-4 && n.right < 1e-4
    }
}

public struct RenderSettings: Sendable {
    public var toneMapping: ToneMapping = .bt2390
    public var sdrWhiteNits: Double = 203
    /// Automatically align SDR reference white to 100 nits when macOS Reference Mode is active (`referenceHeadroom > 1.01`).
    public var autoReferenceWhite = true
    /// HDR display adaptation profile for SDR / low-headroom laptop screens (default `.reference` in FuseCore for deterministic CLI/tests).
    public var hdrDisplayAdaptation: HDRDisplayAdaptation = .reference
    /// Manual HDR exposure adjustment in EV stops (`-1.0 ... +1.5`, 0 = neutral). Adjusts effective HDR diffuse white without lifting pure black.
    public var hdrBrightnessEV: Float = 0
    /// Manual black-anchored PQ shadow lift (`0.0 ... 1.0`, 0 = neutral) for dark HDR scenes.
    public var hdrShadowLift: Float = 0
    public var hdrEnabled = true
    public var hlgPeakNits: Double = 1000
    /// Apply Dolby Vision RPU reshaping (P5 needs it to look right; P8 falls back to its HDR10 base layer when off).
    public var scaling: VideoScaling = .linear
    public var dynamicPeakDetection = false
    /// Zero-mean TPDF dithering when quantizing >8-bit or processed video to 8-bit targets.
    public var dithering = true
    public var dolbyVisionEnabled = true
    public var dolbyVisionFEL = true
    public var dolbyVisionTrims = true
    public var userRotation: Int = 0
    public var flipHorizontal = false
    public var flipVertical = false
    public var cropInsets: VideoCropInsets = .zero
    public var panOffset: CGPoint = .zero
    public var stereo3DMode: Stereo3DMode = .automatic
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
            || toneMapping == .spline || toneMapping == .appleEDR || dynamicPeakDetection
            || hdrDisplayAdaptation != .reference || abs(hdrBrightnessEV) > 1e-4 || hdrShadowLift > 1e-4
            || !cropInsets.isZero || abs(panOffset.x) > 1e-4 || abs(panOffset.y) > 1e-4
            || (stereo3DMode != .off && stereo3DMode != .automatic)
    }

    public func requiresMetalComposition(streamStereo3D: Stereo3DMode) -> Bool {
        requiresMetalComposition || (stereo3DMode == .automatic && streamStereo3D != .off)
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

    /// Effective SDR reference white in nits for the current display (100 nits when Reference Mode is active
    /// and `autoReferenceWhite` is enabled, otherwise `sdrWhiteNits`).
    /// Per Apple's Reference Display documentation, any non-zero `referenceHeadroom > 0` identifies a Reference Mode.
    public func effectiveSDRWhiteNits(for display: DisplayCapabilities) -> Double {
        if autoReferenceWhite && display.referenceHeadroom > 0 {
            return 100.0
        }
        return sdrWhiteNits.isFinite && sdrWhiteNits > 10 ? sdrWhiteNits : 203.0
    }

    /// Effective HDR diffuse white in nits after applying display adaptation (MacBook Air / SDR LCD) and manual `hdrBrightnessEV`.
    /// Yields automatic adaptation in Apple XDR Reference Mode (`referenceHeadroom > 0`).
    public func effectiveHDRWhiteNits(for display: DisplayCapabilities) -> Double {
        let base = effectiveSDRWhiteNits(for: display)
        let inReferenceMode = display.referenceHeadroom > 0
        var adapted = base
        if !inReferenceMode {
            switch hdrDisplayAdaptation {
            case .reference:
                break
            case .balanced:
                // Smooth transition across low-headroom panels (1.0..2.2 -> 145/203, 2.2..3.0 -> smoothly to 1.0)
                // so MacBook Air / SDR monitors gain legibility without a discontinuous jump at 2.20.
                let t = min(1.0, max(0.0, (display.potentialHeadroom - 2.0) / 1.0))
                let smooth = t * t * (3.0 - 2.0 * t)
                let scale = (145.0 / 203.0) + (1.0 - 145.0 / 203.0) * smooth
                adapted = base * scale
            case .darkRoomBoost:
                adapted = base * (110.0 / 203.0)
            }
        }
        let ev = hdrBrightnessEV.isFinite ? Double(min(1.5, max(-1.0, hdrBrightnessEV))) : 0.0
        let scaled = adapted * pow(2.0, -ev)
        return min(400.0, max(50.0, scaled))
    }

    /// Effective black-anchored PQ shadow lift `[0, 1]` for HDR content on the current display.
    public func effectiveHDRShadowLift(for display: DisplayCapabilities) -> Float {
        let inReferenceMode = display.referenceHeadroom > 0
        var autoLift: Float = 0
        if !inReferenceMode {
            switch hdrDisplayAdaptation {
            case .reference:
                autoLift = 0
            case .balanced:
                let t = Float(min(1.0, max(0.0, (display.potentialHeadroom - 2.0) / 1.0)))
                let smooth = t * t * (3.0 - 2.0 * t)
                autoLift = 0.20 * (1.0 - smooth)
            case .darkRoomBoost:
                autoLift = 0.45
            }
        }
        let manual = hdrShadowLift.isFinite ? min(1.0, max(0.0, hdrShadowLift)) : 0
        return min(1.0, max(0.0, autoLift + manual))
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
    private var swsDstFormat: AVPixelFormat = AV_PIX_FMT_NONE
    public var settings = RenderSettings()
    /// True only when the most recently encoded call actually completed EL decode, texture upload, and valid NLQ composition.
    public private(set) var lastEncodeFELApplied: Bool = false
    /// Backward-compatible alias for `lastEncodeFELApplied`.
    public var lastFrameFELApplied: Bool { lastEncodeFELApplied }

    public init() {
        CVMetalTextureCacheCreate(nil, nil, ctx.device, nil, &textureCache)
    }
    deinit { sws_freeContext(swsCtx) }

    /// Frame-aware overload of `outputConfig`:
    /// - Inspects Dolby Vision static mastering peak when container HDR10 mastering metadata is absent (only when DV reconstruction is active).
    /// - Yields `CAEDRMetadata` back to self-contained Metal tone mapping when active HDR10+ curves or active DV L2/L8 trims must execute,
    ///   or when the display is in Apple Reference Mode (`referenceHeadroom > 0`).
    /// - Distinguishes reconstructed DV P8.4 (display-referred linear nits -> `.hdr10`) from plain HLG (scene-referred -> `.hlg`).
    public func outputConfig(for frame: VideoFrame, display: DisplayCapabilities, forceSDR: Bool = false,
                             supportsSystemEDRMetadata: Bool = false) -> OutputConfig {
        var color = frame.color
        let reconstructDovi = settings.dolbyVisionEnabled || color.dolbyVision?.profile == 5
        let hasActiveDoviRPU = reconstructDovi && color.isHDR && (frame.nativeDovi != nil || frame.doviMetadata != nil)
        let hasActiveDoviTrims: Bool = {
            guard hasActiveDoviRPU, settings.dolbyVisionTrims else { return false }
            if let dv = frame.nativeDovi { return !dv.trims.isEmpty }
            if let md = frame.doviMetadata {
                let count = Int(md.pointee.num_ext_blocks)
                for i in 0..<count {
                    let level = av_dovi_get_ext(md, Int32(i)).pointee.level
                    if level == 2 || level == 8 { return true }
                }
            }
            return false
        }()
        let hasActiveHDR10Plus = (frame.hdr10Plus != nil) && !hasActiveDoviRPU
        if hasActiveDoviRPU {
            // Reconstructed Dolby Vision outputs display-referred linear BT.2020 nits (even for P8.4 HLG base layer).
            if color.transfer == .hlg { color.transfer = .pq }
            if color.mastering == nil {
                if let dv = frame.nativeDovi, dv.sourceMaxNits.isFinite, dv.sourceMaxNits >= 100 {
                    let minLum = dv.minimumNits.isFinite ? max(0, dv.minimumNits) : 0.005
                    color.mastering = MasteringDisplay(minLuminance: minLum, maxLuminance: dv.sourceMaxNits)
                } else if let md = frame.doviMetadata {
                    let col = av_dovi_get_color(md).pointee
                    let maxNits = ColorMath.pqEOTF(Double(col.source_max_pq) / 4095.0)
                    let minNits = ColorMath.pqEOTF(Double(col.source_min_pq) / 4095.0)
                    if maxNits.isFinite, maxNits >= 100 {
                        color.mastering = MasteringDisplay(minLuminance: minNits.isFinite ? max(0, minNits) : 0.005, maxLuminance: maxNits)
                    }
                }
            }
        }
        // When active HDR10+ dynamic Bezier curves or DV L2/L8 creative trims are enabled, run a single authoritative
        // self-contained Metal tone-mapping pass (edrMetadata = nil) instead of silently bypassing those curves.
        let allowSystemEDR = supportsSystemEDRMetadata && !hasActiveHDR10Plus && !hasActiveDoviTrims
        return outputConfig(for: color, display: display, forceSDR: forceSDR, supportsSystemEDRMetadata: allowSystemEDR)
    }

    /// Decide the output surface for this frame on this display.
    /// Pass `supportsSystemEDRMetadata: true` only when presenting on a live `CAMetalLayer` that supports `CAEDRMetadata`.
    public func outputConfig(for color: ColorInfo, display: DisplayCapabilities, forceSDR: Bool = false,
                             supportsSystemEDRMetadata: Bool = false) -> OutputConfig {
        if color.isHDR && (forceSDR || !settings.hdrEnabled) {
            // tone-mapped SDR into an sRGB-encoding target (PiP / thumbnails / forced SDR)
            return OutputConfig(pixelFormat: .bgra8Unorm_srgb, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false)
        }
        if color.isHDR && settings.hdrEnabled {
            let edr = display.edrAllowed
            // Per Apple's Reference Display guide, any Reference Mode (`referenceHeadroom > 0`) must disable
            // system tone-mapping metadata and run deterministic reference-bounded tone mapping.
            let isReferenceDisplay = display.referenceHeadroom > 0
            if settings.toneMapping == .appleEDR && edr && supportsSystemEDRMetadata && !isReferenceDisplay {
                if color.transfer == .hlg {
                    // Scene-referred HLG linear BT.2020 (0...12); macOS applies display-referred OOTF & ambient adaptation.
                    return OutputConfig(
                        pixelFormat: .rgba16Float,
                        colorSpaceName: CGColorSpace.extendedLinearITUR_2020 as String,
                        wantsEDR: true,
                        edrMetadata: .hlg
                    )
                }
                // Static HDR10 MDCV luminance and CLLI (maxCLL / maxFALL) are carried separately without conflating them.
                let rawMin = color.mastering?.minLuminance ?? 0.005
                let minNits = Float(rawMin.isFinite ? min(5.0, max(0.0, rawMin)) : 0.005)
                let rawMax = color.mastering?.maxLuminance ?? 1000.0
                let maxNits = Float(rawMax.isFinite ? min(10000.0, max(100.0, rawMax)) : 1000.0)
                let cll: UInt16? = {
                    guard let v = color.contentLight?.maxCLL, v.isFinite, v >= 1 else { return nil }
                    return UInt16(min(10000.0, v.rounded()))
                }()
                let fall: UInt16? = {
                    guard let v = color.contentLight?.maxFALL, v.isFinite, v >= 1 else { return nil }
                    return UInt16(min(10000.0, v.rounded()))
                }()
                return OutputConfig(
                    pixelFormat: .rgba16Float,
                    colorSpaceName: CGColorSpace.extendedLinearITUR_2020 as String,
                    wantsEDR: true,
                    edrMetadata: .hdr10(minLuminance: minNits, maxLuminance: maxNits, maxCLL: cll, maxFALL: fall, opticalOutputScale: 100.0)
                )
            }
            // Current headroom can drop to 1 during the EDR ramp or at high brightness.
            // Keep a capable layer opted in; only the tone-mapping ceiling follows current headroom.
            // Target primaries adapt to the physical screen gamut (sRGB / Display P3 / BT.2020)
            // so even SDR wide-gamut displays (e.g. MacBook Air / P3 monitors) retain full P3 color volume.
            let csName: CFString
            switch display.gamut {
            case .bt2020: csName = CGColorSpace.extendedLinearITUR_2020
            case .p3: csName = CGColorSpace.extendedLinearDisplayP3
            case .srgb: csName = CGColorSpace.extendedLinearSRGB
            }
            return OutputConfig(pixelFormat: .rgba16Float,
                                colorSpaceName: csName as String,
                                wantsEDR: edr)
        }
        // SDR passthrough/gamut-managed output: tag with sRGB-like ~2.2 transfer (Infuse / IINA / mpv convention)
        // matching source primaries where ColorSync has an exact tag (sRGB, Display P3, BT.2020 sRGB-gamma).
        // Explicit DCI-P3 converts to Display P3 on wide-gamut displays (or sRGB on sRGB displays);
        // explicit BT.601 NTSC/PAL converts to sRGB in shader.
        let csName: CFString
        switch color.primaries {
        case .bt2020:
            csName = CGColorSpace.itur_2020_sRGBGamma
        case .p3:
            csName = CGColorSpace.displayP3
        case .dciP3:
            csName = (display.gamut == .srgb) ? CGColorSpace.sRGB : CGColorSpace.displayP3
        default:
            csName = CGColorSpace.sRGB
        }
        return OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: csName as String, wantsEDR: false)
    }

    static let zeroDovi = Data(count: 3520)   // sizeof(DoviParams) in video.metal

    struct VideoVertexParams {
        var rect: SIMD4<Float>
        var rotation: Int32
        var flipH: Int32 = 0
        var flipV: Int32 = 0
        var pad2: Int32 = 0
        var sourceUV = SIMD4<Float>(0, 0, 1, 1)
    }

    var sourceCrop = AutoCropDetector.fullFrame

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
        var chroma: SIMD4<Float> = SIMD4(0, 0, 1, 1)
        var srcLuma: SIMD4<Float> = SIMD4(0.212639, 0.715169, 0.072192, 0)
        var outLuma: SIMD4<Float> = SIMD4(0.212639, 0.715169, 0.072192, 0)
        var hdrOpt: SIMD4<Float> = .zero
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

    public func resolvedStereo3DMode(for frame: VideoFrame) -> Stereo3DMode {
        switch settings.stereo3DMode {
        case .automatic: return frame.stereo3D
        case .off, .sideBySideLeft, .sideBySideRight, .topBottomTop, .topBottomBottom: return settings.stereo3DMode
        }
    }

    func resolvedSourceUV(for frame: VideoFrame) -> CGRect {
        let eyeUV: CGRect
        switch resolvedStereo3DMode(for: frame) {
        case .sideBySideLeft:
            eyeUV = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        case .sideBySideRight:
            eyeUV = CGRect(x: 0.5, y: 0, width: 0.5, height: 1)
        case .topBottomTop:
            eyeUV = CGRect(x: 0, y: 0, width: 1, height: 0.5)
        case .topBottomBottom:
            eyeUV = CGRect(x: 0, y: 0.5, width: 1, height: 0.5)
        case .automatic, .off:
            eyeUV = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        // Apply per-eye auto-crop (normalized in active eye space) before manual crop insets.
        let uv = CGRect(
            x: eyeUV.minX + sourceCrop.minX * eyeUV.width,
            y: eyeUV.minY + sourceCrop.minY * eyeUV.height,
            width: sourceCrop.width * eyeUV.width,
            height: sourceCrop.height * eyeUV.height
        )
        let crop = settings.cropInsets.normalized
        let x = uv.minX + crop.left * uv.width
        let y = uv.minY + crop.top * uv.height
        let w = uv.width * max(0.05, 1.0 - crop.left - crop.right)
        let h = uv.height * max(0.05, 1.0 - crop.top - crop.bottom)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public func effectiveDisplaySize(for frame: VideoFrame) -> CGSize {
        var coded = frame.unrotatedDisplaySize
        let stereo = resolvedStereo3DMode(for: frame)
        let sar = frame.sampleAspect.isFinite && frame.sampleAspect > 0 ? frame.sampleAspect : 1.0
        let rawAspect = coded.width / max(1, coded.height)
        switch stereo {
        case .sideBySideLeft, .sideBySideRight:
            let shouldHalve: Bool
            switch frame.stereo3DPacking {
            case .full: shouldHalve = true
            case .half: shouldHalve = sar >= 1.8
            case .automatic: shouldHalve = sar >= 1.8 || rawAspect >= 2.65
            }
            if shouldHalve { coded.width *= 0.5 }
        case .topBottomTop, .topBottomBottom:
            let shouldHalve: Bool
            switch frame.stereo3DPacking {
            case .full: shouldHalve = true
            case .half: shouldHalve = sar <= 0.6
            case .automatic: shouldHalve = sar <= 0.6 || rawAspect <= 1.25
            }
            if shouldHalve { coded.height *= 0.5 }
        case .automatic, .off:
            break
        }
        let crop = settings.cropInsets.normalized
        let fracX = sourceCrop.width * max(0.05, 1.0 - crop.left - crop.right)
        let fracY = sourceCrop.height * max(0.05, 1.0 - crop.top - crop.bottom)
        let croppedCoded = CGSize(width: coded.width * fracX, height: coded.height * fracY)
        let rotated = effectiveRotation(for: frame) == 90 || effectiveRotation(for: frame) == 270
        return rotated ? CGSize(width: croppedCoded.height, height: croppedCoded.width) : croppedCoded
    }

    /// Computes exact normalized UV transform `(offset.x, offset.y, scale.x, scale.y)` for `AVChromaLocation`
    /// chroma siting given luma and chroma plane dimensions (exact for both even and odd dimensions).
    static func chromaUVTransform(location: ChromaLocation, matrix: ColorMatrix, fullRange: Bool,
                                  lumaWidth: Int, lumaHeight: Int, chromaWidth: Int, chromaHeight: Int) -> SIMD4<Float> {
        guard matrix != .rgb, lumaWidth > 0, lumaHeight > 0, chromaWidth > 0, chromaHeight > 0 else {
            return SIMD4(0, 0, 1, 1)
        }
        let subX = chromaWidth < lumaWidth
        let subY = chromaHeight < lumaHeight
        guard subX || subY else { return SIMD4(0, 0, 1, 1) }
        let effective: ChromaLocation
        if location != .unspecified {
            effective = location
        } else if fullRange && matrix == .bt601 {
            // MJPEG / JPEG convention is center-sited.
            effective = .center
        } else {
            // MPEG-2 / H.264 / HEVC / libplacebo default for subsampled YCbCr is left-sited.
            effective = .left
        }
        // Integer subsampling factors (2 for 4:2:0 / 4:2:2, 4 for 4:1:1).
        let factorX = subX ? max(2, (lumaWidth + chromaWidth - 1) / chromaWidth) : 1
        let factorY = subY ? max(2, (lumaHeight + chromaHeight - 1) / chromaHeight) : 1
        let sx: Float = subX ? Float(lumaWidth) / Float(factorX * chromaWidth) : 1.0
        let sy: Float = subY ? Float(lumaHeight) / Float(factorY * chromaHeight) : 1.0
        // Position of chroma sample j relative to luma sample indices: j = (i - phase) / factor.
        // Texel center u = (i + 0.5) / W -> u_c = (j + 0.5) / C = u * (W / (factor*C)) + (0.5 - (0.5 + phase) / factor) / C.
        var phaseX: Float = 0.5 * Float(factorX - 1) // center-sited default
        var phaseY: Float = 0.5 * Float(factorY - 1)
        switch effective {
        case .left:
            phaseX = 0.0
        case .topleft:
            phaseX = 0.0; phaseY = 0.0
        case .top:
            phaseY = 0.0
        case .bottomleft:
            phaseX = 0.0; phaseY = Float(factorY - 1)
        case .bottom:
            phaseY = Float(factorY - 1)
        case .center, .unspecified:
            break
        }
        let ox: Float = subX ? (0.5 - (0.5 + phaseX) / Float(factorX)) / Float(chromaWidth) : 0.0
        let oy: Float = subY ? (0.5 - (0.5 + phaseY) / Float(factorY)) / Float(chromaHeight) : 0.0
        return SIMD4(ox, oy, sx, sy)
    }

    static func chromaUVOffset(location: ChromaLocation, matrix: ColorMatrix, fullRange: Bool,
                               lumaWidth: Int, lumaHeight: Int, chromaWidth: Int, chromaHeight: Int) -> SIMD2<Float> {
        let xf = chromaUVTransform(location: location, matrix: matrix, fullRange: fullRange,
                                   lumaWidth: lumaWidth, lumaHeight: lumaHeight, chromaWidth: chromaWidth, chromaHeight: chromaHeight)
        return SIMD2(xf.x, xf.y)
    }

    /// Encodes the frame into `pass` (already begun) covering `rect` (NDC x0,y0,x1,y1).
    /// Returns textures that must stay alive until the command buffer completes.
    public func encode(_ frame: VideoFrame, encoder enc: MTLRenderCommandEncoder, target: OutputConfig,
                       display: DisplayCapabilities, rect: SIMD4<Float>) throws -> [Any] {
        try encodeStatus(frame, encoder: enc, target: target, display: display, rect: rect).keep
    }

    /// Encodes the frame into `pass` (already begun) covering `rect` (NDC x0,y0,x1,y1),
    /// returning both retained resources and whether a draw was actually encoded.
    /// Pass `allowDynamicPeakUpdate: false` for auxiliary passes (e.g. ambient glow) so they do not perturb main `PeakDetector` state.
    public func encodeStatus(_ frame: VideoFrame, encoder enc: MTLRenderCommandEncoder, target: OutputConfig,
                             display: DisplayCapabilities, rect: SIMD4<Float>,
                             allowDynamicPeakUpdate: Bool = true) throws -> (keep: [Any], didEncode: Bool) {
        lastEncodeFELApplied = false
        guard let upload = makeTextures(frame) else { return ([], false) }
        let textures = upload.tex
        var keep = upload.keep
        let bitDepth = upload.bits
        let msbAligned = upload.msb
        let planar = upload.planar
        let c = frame.color
        let effectiveMatrix = upload.matrixOverride ?? c.matrix
        let effectiveFullRange = upload.fullRangeOverride ?? c.fullRange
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
        let isHDRMode = (mode == 1 || mode == 2 || mode == 4)
        let isReferenceDisplay = display.referenceHeadroom > 0
        // System CAEDRMetadata mode requires HDR enabled, live EDR target, and non-reference display.
        let systemEDRKind: SystemEDRMetadata? = {
            guard isHDRMode, settings.hdrEnabled, target.wantsEDR, !isReferenceDisplay else { return nil }
            guard let meta = target.edrMetadata else { return nil }
            if case .hlg = meta, mode != 2 { return nil }
            return meta
        }()
        let usesSystemEDR = systemEDRKind != nil
        let isSystemHLG: Bool = {
            if case .hlg = systemEDRKind { return true }
            return false
        }()
        let baseSDRWhite = settings.effectiveSDRWhiteNits(for: display)
        let displayWhite: Double
        let shadowLift: Float
        let hdrLinearGain: Float
        if let meta = systemEDRKind {
            switch meta {
            case .hlg:
                // Apple CAEDRMetadata.hlg expects scene-referred linear values in 0...12 (0.5 -> 1.0, 0.75 -> 3.1796, 1.0 -> 12.0).
                displayWhite = 1.0
            case let .hdr10(_, _, _, _, scale):
                displayWhite = Double(scale)
            }
            let autoEV: Double = (!isReferenceDisplay && settings.hdrDisplayAdaptation == .darkRoomBoost) ? 0.5 : 0.0
            let manualEV = settings.hdrBrightnessEV.isFinite ? Double(min(1.5, max(-1.0, settings.hdrBrightnessEV))) : 0.0
            hdrLinearGain = Float(pow(2.0, min(1.5, max(-1.0, autoEV + manualEV))))
            let autoLift: Float = (!isReferenceDisplay && settings.hdrDisplayAdaptation == .darkRoomBoost) ? 0.35 : 0.0
            let manualLift = settings.hdrShadowLift.isFinite ? min(1.0, max(0.0, settings.hdrShadowLift)) : 0
            shadowLift = min(1.0, max(0.0, autoLift + manualLift))
        } else {
            displayWhite = isHDRMode
                ? settings.effectiveHDRWhiteNits(for: display)
                : baseSDRWhite
            shadowLift = isHDRMode ? settings.effectiveHDRShadowLift(for: display) : 0
            hdrLinearGain = 1.0
        }
        var srcPeak: Double = c.transfer == .hlg ? settings.hlgPeakNits : 1000
        if let m = c.mastering, m.maxLuminance > 0 { srcPeak = m.maxLuminance }
        if let cl = c.contentLight, cl.maxCLL >= 10 { srcPeak = min(srcPeak, cl.maxCLL) }
        var sceneAvgPQ: Float = 0
        if !usesSystemEDR, allowDynamicPeakUpdate, settings.dynamicPeakDetection,
           let measurement = peakDetector.measure(frame, hlgPeakNits: settings.hlgPeakNits, floorNits: displayWhite) {
            srcPeak = measurement.peakNits
            sceneAvgPQ = Float(measurement.avgPQ)
        }
        // Only apply RPU-sourced dynamicPeak when DV reconstruction is enabled (or when frame has HDR10+ dynamic metadata).
        if let d = frame.dynamicPeak, d >= 10 {
            let allowDynamicPeak = (frame.hdr10Plus != nil && frame.hdr10Plus?.hasGlobalCurve == true) || (frame.hdr10Plus == nil && reconstructDovi)
            if allowDynamicPeak {
                srcPeak = d
            }
        }
        // Source black is passed as 0 (no BT.2390 black-point mapping): the display black level is unknown (dstMin = 0),
        // avoiding headroom-dependent shadow crushing.
        let srcMin: Double = 0
        if let (mx, _) = doviPeak, mx >= 10 { srcPeak = mx }
        if let doviMeta, doviMeta.l1AvgNits > 0, sceneAvgPQ <= 0 {
            sceneAvgPQ = Float(ColorMath.pqOETF(doviMeta.l1AvgNits))
        }
        // Always cap effective headroom at `referenceHeadroom` on Reference Displays (`referenceHeadroom > 0`),
        // independent of the `autoReferenceWhite` preference.
        let effectiveHeadroom = isReferenceDisplay
            ? min(display.headroom, display.referenceHeadroom)
            : display.headroom
        let dstPeak: Double
        if isSystemHLG {
            dstPeak = 12.0
        } else if usesSystemEDR {
            // Preserve the full legal PQ signal range (up to 10,000 nits) into WindowServer without pre-clipping to masteringMax.
            dstPeak = 10000.0
        } else {
            dstPeak = target.wantsEDR ? max(displayWhite, displayWhite * effectiveHeadroom) : displayWhite
        }
        let effectiveTonemap: ToneMapping = {
            if usesSystemEDR { return .appleEDR }
            // Offscreen, Reference Mode, active HDR10+/DV trims, or pure SDR monitor: fall back from appleEDR to adaptive Spline.
            return settings.toneMapping == .appleEDR ? .spline : settings.toneMapping
        }()
        let srcPrimaries: ColorPrimaries = c.primaries == .unknown ? .bt709 : c.primaries
        let outPrimaries: ColorPrimaries = target.primaries
        let sdrNeedsGamutConvert: Bool = mode == 0 && c.primariesExplicit && (srcPrimaries == .bt601 || srcPrimaries == .bt601PAL || srcPrimaries == .dciP3) && srcPrimaries != outPrimaries
        let srcTransferCode: Float
        switch c.transfer {
        case .linear: srcTransferCode = 1
        case .smpte428: srcTransferCode = 2
        default: srcTransferCode = 0
        }
        let texScale: Double = bitDepth > 8 ? (upload.isFloat ? 1.0 : (msbAligned ? 65535.0 / Double(((1 << bitDepth) - 1) << (16 - bitDepth)) : 65535.0 / Double((1 << bitDepth) - 1))) : 1
        let eq = settings.equalizer
        let eqActive: Float = eq.isIdentity ? 0 : 1
        let hueRad = eq.hue * Float.pi / 180.0
        let chromaXform = Self.chromaUVTransform(
            location: c.chromaLocation,
            matrix: effectiveMatrix,
            fullRange: effectiveFullRange,
            lumaWidth: textures[0].width,
            lumaHeight: textures[0].height,
            chromaWidth: textures[min(1, textures.count - 1)].width,
            chromaHeight: textures[min(1, textures.count - 1)].height
        )
        let srcLuma = ColorMath.rgbLuminanceCoeffs(srcPrimaries)
        let outLuma = ColorMath.rgbLuminanceCoeffs(outPrimaries)
        let decodeFlags: Float = Float((effectiveMatrix == .bt2020c ? 1 : 0) | (srcPrimaries == .bt2020 ? 2 : 0))
        // Enable zero-mean TPDF dithering when writing >8-bit or color/tone-mapped content into an 8-bit surface;
        // keep 8-bit SDR passthrough bit-exact.
        let is8BitTarget = target.pixelFormat == .bgra8Unorm || target.pixelFormat == .bgra8Unorm_srgb
        let shouldDither = settings.dithering && is8BitTarget && (bitDepth > 8 || mode != 0 || sdrNeedsGamutConvert || srcTransferCode != 0 || !eq.isIdentity)
        let ditherScale: Float = shouldDither ? (1.0 / 255.0) : 0.0
        let hdr10pTargetDisplayNits = Float((frame.hdr10Plus != nil && doviBytes == nil) ? (frame.hdr10Plus?.targetedDisplayMaxNits ?? 0) : 0)
        var u = Uniforms(
            yuv: ColorMath.yuvToRGB(matrix: effectiveMatrix, fullRange: effectiveFullRange, bitDepth: upload.isFloat ? 8 : bitDepth),
            gamut: ColorMath.float4x4(ColorMath.gamut(from: srcPrimaries, to: outPrimaries)),
            p0: SIMD4(Float(texScale), Float(srcPeak), Float(srcMin), Float(dstPeak)),
            p1: SIMD4(0, Float(displayWhite), Float(settings.hlgPeakNits), Float(displayWhite)),
            p2: SIMD4(ditherScale, settings.scaling == .lanczos ? 1 : 0, sceneAvgPQ, hdr10pTargetDisplayNits),
            eq0: SIMD4(min(0.5, max(-0.5, eq.brightness)), min(1.5, max(0.5, eq.contrast)), min(2.0, max(0.0, eq.saturation)), min(2.0, max(0.5, eq.gamma))),
            eq1: SIMD4(cos(hueRad), sin(hueRad), eqActive, sdrNeedsGamutConvert ? 1 : 0),
            chroma: chromaXform,
            srcLuma: SIMD4(srcLuma.x, srcLuma.y, srcLuma.z, decodeFlags),
            outLuma: SIMD4(outLuma.x, outLuma.y, outLuma.z, srcTransferCode),
            hdrOpt: SIMD4(shadowLift, hdrLinearGain, isSystemHLG ? 1 : 0, 0))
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
           let elUpload = hwTextures(elPB), elUpload.tex.count >= 2 {
            let elScale: Float = elUpload.bits > 8
                ? Float(elUpload.msb ? 65535.0 / Double(((1 << elUpload.bits) - 1) << (16 - elUpload.bits)) : 65535.0 / Double((1 << elUpload.bits) - 1))
                : 1.0
            let elMax = Float((1 << max(8, nlq.elBitDepth)) - 1)
            ext.elParams = SIMD4(1.0, elScale, elMax, 0)
            ext.nlqOffset = SIMD4(nlq.offsetCode, 0)
            ext.nlqVdrInMax = SIMD4(nlq.vdrInMax, 0)
            ext.nlqDzSlope = SIMD4(nlq.linearDeadzoneSlope, 0)
            ext.nlqDzThresh = SIMD4(nlq.linearDeadzoneThreshold, 0)
            elTextures = [elUpload.tex[0], elUpload.tex[1]]
            keep.append(contentsOf: elUpload.keep)
            felApplied = true
        }
        // Decouple Dolby Vision creative trim selection from user exposure EV by targeting the calibrated display peak.
        let trimTargetPeak = target.wantsEDR ? max(baseSDRWhite, baseSDRWhite * effectiveHeadroom) : baseSDRWhite
        if !usesSystemEDR, reconstructDovi, doviBytes != nil, settings.dolbyVisionTrims,
           let doviMeta, !doviMeta.trims.isEmpty,
           let trim = DoviTrimPass.interpolated(from: doviMeta.trims, targetPeakNits: trimTargetPeak,
                                                targetPrimaries: outPrimaries, targetMinNits: 0,
                                                sourcePeakNits: doviMeta.sourceMaxNits),
           !trim.isNeutral {
            ext.trim0 = SIMD4(1.0, trim.slope, trim.offset, trim.power)
            ext.trim1 = SIMD4(trim.chromaWeight, trim.saturationGain, trim.msWeight, trim.midContrast)
            let l1MinPQ = Float(ColorMath.pqOETF(max(0, doviMeta.l1MinNits)))
            let l1AvgPQ = Float(doviMeta.l1AvgNits > 0 ? ColorMath.pqOETF(doviMeta.l1AvgNits) : 0)
            let l1MaxPQ = Float(ColorMath.pqOETF(max(1, doviMeta.maximumNits)))
            ext.trim2 = SIMD4(trim.clipTrim, l1MinPQ, l1AvgPQ, l1MaxPQ)
        }
        let pipe = try ctx.videoPipeline(.init(planar: planar, mode: mode, tonemap: effectiveTonemap.rawValue, ambient: false, format: target.pixelFormat))
        enc.setRenderPipelineState(pipe)
        let uv = resolvedSourceUV(for: frame)
        var vp = VideoVertexParams(rect: rect, rotation: Int32(effectiveRotation(for: frame)), flipH: settings.flipHorizontal ? 1 : 0, flipV: settings.flipVertical ? 1 : 0,
                                   sourceUV: SIMD4(Float(uv.minX), Float(uv.minY), Float(uv.width), Float(uv.height)))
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

    private struct TextureUpload {
        var tex: [MTLTexture]
        var keep: [Any]
        var bits: Int
        var msb: Bool
        var planar: Bool
        var isFloat: Bool = false
        var matrixOverride: ColorMatrix? = nil
        var fullRangeOverride: Bool? = nil
    }

    private func makeTextures(_ f: VideoFrame) -> TextureUpload? {
        if let pb = f.pixelBuffer { return hwTextures(pb) }
        return swTextures(f)
    }

    private func hwTextures(_ pb: CVPixelBuffer) -> TextureUpload? {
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
        return TextureUpload(tex: tex, keep: keep, bits: bits, msb: true, planar: false)
    }

    private func swTextures(_ vf: VideoFrame) -> TextureUpload? {
        guard let ownedFrame = vf.frame else { return nil }
        var f = ownedFrame.ptr
        var pixfmt = AVPixelFormat(f.pointee.format)
        guard var desc = av_pix_fmt_desc_get(pixfmt) else { return nil }
        let isRGBFormat = desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_RGB) != 0
        let isLittleEndian = desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_BE) == 0
        let isFloatFmt = desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_FLOAT) != 0
        // Require 3 distinct planes (excludes NV21/NV16 where chroma shares plane 1), zero bit-shift/offset, and positive linesize.
        let distinct3Planes = desc.pointee.nb_components == 3
            && desc.pointee.comp.0.plane != desc.pointee.comp.1.plane
            && desc.pointee.comp.1.plane != desc.pointee.comp.2.plane
            && desc.pointee.comp.0.plane != desc.pointee.comp.2.plane
            && desc.pointee.comp.0.shift == 0 && desc.pointee.comp.1.shift == 0 && desc.pointee.comp.2.shift == 0
            && desc.pointee.comp.0.offset == 0 && desc.pointee.comp.1.offset == 0 && desc.pointee.comp.2.offset == 0
        let positiveStrides3 = f.pointee.linesize_at(0) > 0 && f.pointee.linesize_at(1) > 0 && f.pointee.linesize_at(2) > 0
        let positiveStrides2 = f.pointee.linesize_at(0) > 0 && f.pointee.linesize_at(1) > 0
        let isPlanar3Int = desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_PLANAR) != 0 && distinct3Planes && isLittleEndian && !isFloatFmt && positiveStrides3
        let isPlanarRGBFloat = pixfmt == AV_PIX_FMT_GBRPF32LE && positiveStrides3
        let isPlanarYUV = isPlanar3Int && !isRGBFormat
        let isPlanarRGB = (isPlanar3Int && isRGBFormat) || isPlanarRGBFloat
        let isNV = (pixfmt == AV_PIX_FMT_NV12 || pixfmt == AV_PIX_FMT_P010LE || pixfmt == AV_PIX_FMT_P016LE) && positiveStrides2
        var matrixOverride: ColorMatrix? = isPlanarRGB ? .rgb : nil
        var fullRangeOverride: Bool? = isPlanarRGBFloat ? true : nil
        var uploadFloat = isPlanarRGBFloat
        if !(isPlanarYUV || isPlanarRGB || isNV) {
            if isRGBFormat {
                // Convert packed/alpha/BE/float RGB (RGB24, RGBA, BGRA, RGB48, ProRes 4444 RGB...) losslessly to GBRP16LE.
                // Preserve source range semantics: swscale preserves limited RGB (16..235 -> 4096..60160) without expanding it.
                guard let conv = convertSW(f, dstFormat: AV_PIX_FMT_GBRP16LE, color: vf.color) else { return nil }
                f = conv; pixfmt = AV_PIX_FMT_GBRP16LE; desc = av_pix_fmt_desc_get(pixfmt)!
                matrixOverride = .rgb
                fullRangeOverride = vf.color.rangeExplicit ? vf.color.fullRange : true
                uploadFloat = false
            } else {
                // Convert packed/BE/alpha/NV21/negative-stride YUV to YUV444P16LE preserving source colorspace & range.
                guard let conv = convertSW(f, dstFormat: AV_PIX_FMT_YUV444P16LE, color: vf.color) else { return nil }
                f = conv; pixfmt = AV_PIX_FMT_YUV444P16LE; desc = av_pix_fmt_desc_get(pixfmt)!
                uploadFloat = false
                if vf.color.matrix == .rgb || vf.color.matrix == .unknown {
                    matrixOverride = f.pointee.height > 576 || f.pointee.width > 1024 ? .bt709 : .bt601
                }
            }
        }
        let depth = Int(desc.pointee.comp.0.depth)
        let deep = depth > 8
        let planes = isNV ? 2 : 3
        let w = Int(f.pointee.width), h = Int(f.pointee.height)
        guard w > 0, h > 0 else { return nil }
        for p in 0..<planes {
            guard f.pointee.data_ptr(p) != nil, f.pointee.linesize_at(p) > 0 else { return nil }
        }
        let cw = -((-w) >> Int(desc.pointee.log2_chroma_w)), ch = -((-h) >> Int(desc.pointee.log2_chroma_h))
        let key = "\(w)x\(h)-\(pixfmt.rawValue)"
        if key != swPoolKey {
            swPool = (0..<3).map { _ in
                (0..<planes).map { p in
                    let pf: MTLPixelFormat
                    if uploadFloat {
                        pf = .r32Float
                    } else if isNV && p == 1 {
                        pf = deep ? .rg16Unorm : .rg8Unorm
                    } else {
                        pf = deep ? .r16Unorm : .r8Unorm
                    }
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
            guard let data = f.pointee.data_ptr(p) else { return nil }
            t.replace(region: MTLRegionMake2D(0, 0, t.width, t.height), mipmapLevel: 0, withBytes: data,
                      bytesPerRow: Int(f.pointee.linesize_at(p)))
        }
        let msb = pixfmt == AV_PIX_FMT_P010LE || pixfmt == AV_PIX_FMT_P016LE
        return TextureUpload(tex: set, keep: [ownedFrame], bits: depth, msb: msb, planar: !isNV, isFloat: uploadFloat,
                             matrixOverride: matrixOverride, fullRangeOverride: fullRangeOverride)
    }

    private func convertSW(_ f: UnsafeMutablePointer<AVFrame>, dstFormat: AVPixelFormat, color: ColorInfo) -> UnsafeMutablePointer<AVFrame>? {
        let w = f.pointee.width, h = f.pointee.height
        guard w > 0, h > 0 else { return nil }
        let flags = Int32(SWS_BICUBIC.rawValue | SWS_ACCURATE_RND.rawValue | SWS_FULL_CHR_H_INT.rawValue)
        swsCtx = sws_getCachedContext(swsCtx, w, h, AVPixelFormat(f.pointee.format), w, h, dstFormat, flags, nil, nil, nil)
        guard let swsCtx else { return nil }
        if dstFormat == AV_PIX_FMT_YUV444P16LE {
            let csCode: Int32
            switch color.matrix {
            case .bt2020nc, .bt2020c: csCode = SWS_CS_BT2020
            case .bt709: csCode = SWS_CS_ITU709
            case .smpte240m: csCode = SWS_CS_SMPTE240M
            case .bt601: csCode = SWS_CS_ITU601
            default: csCode = (h > 576 || w > 1024) ? SWS_CS_ITU709 : SWS_CS_ITU601
            }
            let rangeFlag: Int32 = color.fullRange ? 1 : 0
            if let coeff = sws_getCoefficients(csCode) {
                _ = sws_setColorspaceDetails(swsCtx, coeff, rangeFlag, coeff, rangeFlag, 0, 1 << 16, 1 << 16)
            }
        }
        if swsFrame == nil || swsFrame!.ptr.pointee.width != w || swsFrame!.ptr.pointee.height != h || swsDstFormat != dstFormat {
            let fr = Frame()
            fr.ptr.pointee.width = w; fr.ptr.pointee.height = h; fr.ptr.pointee.format = dstFormat.rawValue
            guard av_frame_get_buffer(fr.ptr, 0) >= 0 else { return nil }
            swsFrame = fr
            swsDstFormat = dstFormat
        }
        let dst = swsFrame!.ptr
        let scaledRows = withUnsafePointer(to: &f.pointee.data) { sp in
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
        guard scaledRows == h else { return nil }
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
