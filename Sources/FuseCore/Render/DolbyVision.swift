import CFFmpeg
import Foundation
import simd

/// Per-target-display Dolby Vision L2/L8 trim parameters (normalized, 0 = neutral).
public struct DoviTrimPass: Equatable, Sendable {
    public let targetPeakNits: Double
    public let targetMinNits: Double
    public let targetPrimaries: ColorPrimaries
    public let level: Int
    public let slope: Float
    public let offset: Float
    public let power: Float
    public let chromaWeight: Float
    public let saturationGain: Float
    public let msWeight: Float
    public let midContrast: Float
    public let clipTrim: Float

    public init(targetPeakNits: Double, targetMinNits: Double = 0, targetPrimaries: ColorPrimaries = .unknown,
                level: Int = 2, slope: Float = 0, offset: Float = 0, power: Float = 0,
                chromaWeight: Float = 0, saturationGain: Float = 0, msWeight: Float = 0,
                midContrast: Float = 0, clipTrim: Float = 0) {
        self.targetPeakNits = targetPeakNits
        self.targetMinNits = targetMinNits
        self.targetPrimaries = targetPrimaries
        self.level = level
        self.slope = slope
        self.offset = offset
        self.power = power
        self.chromaWeight = chromaWeight
        self.saturationGain = saturationGain
        self.msWeight = msWeight
        self.midContrast = midContrast
        self.clipTrim = clipTrim
    }

    public var isNeutral: Bool {
        abs(slope) < 1e-5 && abs(offset) < 1e-5 && abs(power) < 1e-5 &&
        abs(chromaWeight) < 1e-5 && abs(saturationGain) < 1e-5 &&
        abs(msWeight) < 1e-5 && abs(midContrast) < 1e-5 && abs(clipTrim) < 1e-5
    }

    /// Maps Dolby Vision L9/L10 primary index to `ColorPrimaries`.
    static func primaries(fromDoviIndex index: Int) -> ColorPrimaries {
        switch index {
        case 0, 3, 4: return .p3
        case 1: return .bt709
        case 2: return .bt2020
        default: return .unknown
        }
    }

    /// Official CMv4.0 L8 `target_display_index` presets verified against `quietvoid/dovi_tool` 2.3.4
    /// (`level8.rs::trim_target_nits`, `level10.rs::PRESET_TARGET_DISPLAYS`, `cmv4_2_xml_510.xml`).
    struct L8PresetTarget: Equatable, Sendable {
        let peakNits: Double
        let minNits: Double
        let primaries: ColorPrimaries
        let isCinema: Bool
    }

    static func presetTarget(forDisplayIndex index: Int) -> L8PresetTarget? {
        switch index {
        case 1:  return L8PresetTarget(peakNits: 100,  minNits: 0.005, primaries: .bt709,  isCinema: false)
        case 16: return L8PresetTarget(peakNits: 48,   minNits: 0.005, primaries: .dciP3,  isCinema: true)
        case 18: return L8PresetTarget(peakNits: 48,   minNits: 0.005, primaries: .p3,     isCinema: true)
        case 21: return L8PresetTarget(peakNits: 48,   minNits: 0.005, primaries: .p3,     isCinema: true)
        case 24: return L8PresetTarget(peakNits: 300,  minNits: 0,     primaries: .p3,     isCinema: false)
        case 25: return L8PresetTarget(peakNits: 300,  minNits: 0,     primaries: .bt2020, isCinema: false)
        case 27: return L8PresetTarget(peakNits: 600,  minNits: 0,     primaries: .p3,     isCinema: false)
        case 28: return L8PresetTarget(peakNits: 600,  minNits: 0,     primaries: .bt2020, isCinema: false)
        case 37: return L8PresetTarget(peakNits: 2000, minNits: 0,     primaries: .p3,     isCinema: false)
        case 38: return L8PresetTarget(peakNits: 2000, minNits: 0,     primaries: .bt2020, isCinema: false)
        case 42: return L8PresetTarget(peakNits: 108,  minNits: 0.005, primaries: .p3,     isCinema: true)
        case 48: return L8PresetTarget(peakNits: 1000, minNits: 0,     primaries: .p3,     isCinema: false)
        case 49: return L8PresetTarget(peakNits: 1000, minNits: 0,     primaries: .bt2020, isCinema: false)
        default: return nil
        }
    }

    static func defaultL8Primaries(forDisplayIndex index: Int) -> ColorPrimaries {
        presetTarget(forDisplayIndex: index)?.primaries ?? .unknown
    }

    /// PQ-domain linear interpolation across trim levels sorted by `targetPeakNits`.
    /// When multiple trims share the same target peak (within 0.5 nits), prefers:
    /// 1) matching `targetPrimaries` (when specified), 2) L8 over L2, 3) closest `targetMinNits`.
    /// When `sourcePeakNits` (the mastering display peak) is supplied and exceeds the highest explicit
    /// trim target, an implicit neutral anchor is inserted at `sourcePeakNits` per Dolby Vision CM v2.9/v4.0
    /// so HDR displays do not inherit 100-nit SDR trims.
    /// Returns `nil` when the resolved trim is neutral.
    public static func interpolated(from trims: [DoviTrimPass], targetPeakNits: Double,
                                    targetPrimaries: ColorPrimaries = .unknown,
                                    targetMinNits: Double = 0,
                                    sourcePeakNits: Double? = nil) -> DoviTrimPass? {
        guard !trims.isEmpty else { return nil }
        func isBetterSamePeak(_ candidate: DoviTrimPass, than current: DoviTrimPass) -> Bool {
            if targetPrimaries != .unknown {
                func primaryRank(_ p: ColorPrimaries) -> Int {
                    if p == targetPrimaries { return 2 }
                    if p == .unknown { return 1 }
                    return 0
                }
                let rc = primaryRank(candidate.targetPrimaries)
                let re = primaryRank(current.targetPrimaries)
                if rc != re { return rc > re }
            }
            let lc = candidate.level == 8 ? 1 : 0
            let le = current.level == 8 ? 1 : 0
            if lc != le { return lc > le }
            let dc = abs(candidate.targetMinNits - targetMinNits)
            let de = abs(current.targetMinNits - targetMinNits)
            if abs(dc - de) > 1e-6 { return dc < de }
            return false
        }
        var deduped: [DoviTrimPass] = []
        for trim in trims.sorted(by: { $0.targetPeakNits < $1.targetPeakNits }) {
            if let last = deduped.last, abs(last.targetPeakNits - trim.targetPeakNits) < 0.5 {
                if isBetterSamePeak(trim, than: last) {
                    deduped[deduped.count - 1] = trim
                }
            } else {
                deduped.append(trim)
            }
        }
        if let masterPeak = sourcePeakNits, masterPeak.isFinite, masterPeak > 0,
           let highest = deduped.last, masterPeak > highest.targetPeakNits + 1.0 {
            deduped.append(DoviTrimPass(targetPeakNits: masterPeak, targetMinNits: targetMinNits, targetPrimaries: targetPrimaries, level: highest.level))
        }
        let result: DoviTrimPass
        if targetPeakNits <= deduped[0].targetPeakNits {
            result = deduped[0]
        } else if targetPeakNits >= deduped[deduped.count - 1].targetPeakNits {
            result = deduped[deduped.count - 1]
        } else {
            var matched = deduped[deduped.count - 1]
            for i in 0..<(deduped.count - 1) {
                let lo = deduped[i], hi = deduped[i + 1]
                if targetPeakNits >= lo.targetPeakNits && targetPeakNits <= hi.targetPeakNits {
                    let pqLo = ColorMath.pqOETF(lo.targetPeakNits)
                    let pqHi = ColorMath.pqOETF(hi.targetPeakNits)
                    let pqT = ColorMath.pqOETF(targetPeakNits)
                    let t = Float(max(0, min(1, (pqT - pqLo) / max(1e-9, pqHi - pqLo))))
                    func lerp(_ a: Float, _ b: Float) -> Float { a + (b - a) * t }
                    let resolvedPrimaries = lo.targetPrimaries == hi.targetPrimaries
                        ? lo.targetPrimaries
                        : (targetPrimaries != .unknown ? targetPrimaries : lo.targetPrimaries)
                    matched = DoviTrimPass(
                        targetPeakNits: targetPeakNits,
                        targetMinNits: lo.targetMinNits + (hi.targetMinNits - lo.targetMinNits) * Double(t),
                        targetPrimaries: resolvedPrimaries,
                        level: max(lo.level, hi.level),
                        slope: lerp(lo.slope, hi.slope),
                        offset: lerp(lo.offset, hi.offset),
                        power: lerp(lo.power, hi.power),
                        chromaWeight: lerp(lo.chromaWeight, hi.chromaWeight),
                        saturationGain: lerp(lo.saturationGain, hi.saturationGain),
                        msWeight: lerp(lo.msWeight, hi.msWeight),
                        midContrast: lerp(lo.midContrast, hi.midContrast),
                        clipTrim: lerp(lo.clipTrim, hi.clipTrim)
                    )
                    break
                }
            }
            result = matched
        }
        return result.isNeutral ? nil : result
    }
}

/// Non-linear inverse quantization parameters for Profile 7 FEL enhancement layer reconstruction.
public struct DoviNLQParams: Equatable, Sendable {
    public let enabled: Bool
    public let elBitDepth: Int
    public let offsetCode: SIMD3<Float>
    public let vdrInMax: SIMD3<Float>
    public let linearDeadzoneSlope: SIMD3<Float>
    public let linearDeadzoneThreshold: SIMD3<Float>

    public init(enabled: Bool, elBitDepth: Int = 10, offsetCode: SIMD3<Float>, vdrInMax: SIMD3<Float>,
                linearDeadzoneSlope: SIMD3<Float> = .zero, linearDeadzoneThreshold: SIMD3<Float> = .zero) {
        self.enabled = enabled
        self.elBitDepth = elBitDepth
        self.offsetCode = offsetCode
        self.vdrInMax = vdrInMax
        self.linearDeadzoneSlope = linearDeadzoneSlope
        self.linearDeadzoneThreshold = linearDeadzoneThreshold
    }
}

public struct DoviRenderMetadata: Sendable {
    public let shaderBytes: Data
    public let maximumNits: Double
    /// Static mastering display maximum luminance from `source_max_pq` (used to anchor L2/L8 trim interpolation).
    public let sourceMaxNits: Double
    public let minimumNits: Double
    public let l1MinNits: Double
    public let l1AvgNits: Double
    public let trims: [DoviTrimPass]
    public let nlq: DoviNLQParams?
    public let isFEL: Bool

    public init(shaderBytes: Data, maximumNits: Double, minimumNits: Double,
                sourceMaxNits: Double? = nil,
                l1MinNits: Double = 0, l1AvgNits: Double = 0,
                trims: [DoviTrimPass] = [], nlq: DoviNLQParams? = nil, isFEL: Bool = false) {
        self.shaderBytes = shaderBytes
        self.maximumNits = maximumNits
        self.sourceMaxNits = sourceMaxNits ?? maximumNits
        self.minimumNits = minimumNits
        self.l1MinNits = l1MinNits
        self.l1AvgNits = l1AvgNits
        self.trims = trims
        self.nlq = nlq
        self.isFEL = isFEL
    }
}

/// GPU parameter block for Dolby Vision RPU reconstruction (profiles 5 / 7 / 8.x).
/// Layout must match `DoviParams` in video.metal (all float4-aligned, < 4 KB for setFragmentBytes).
struct DoviComponent {
    var pivots: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) = (.zero, .zero, .zero)   // up to 9 pivots (normalised)
    var header: SIMD4<Float> = .zero                                                 // x = numPieces
    var method: (SIMD4<Float>, SIMD4<Float>) = (.zero, .zero)                        // 0 poly, 1 mmr per piece
    var poly: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) =
        (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)                     // c0,c1,c2
    var mmrHead: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) =
        (.zero, .zero, .zero, .zero, .zero, .zero, .zero, .zero)                     // order, constant
    var mmr: [SIMD4<Float>] = []                                                      // 8 pieces * 6 float4 (21 coefs + pad)
}

struct DoviParams {
    var ycc2rgb: simd_float4x4
    var offset: SIMD4<Float>
    var lms2rgb: simd_float4x4          // BT.2020 RGB from DV LMS (HPE, no crosstalk) * rgb_to_lms
    var peak: SIMD4<Float>              // x = source max nits, y = source min nits

    /// Serialised bytes in shader layout: header (3 matrices + 2 vec4) then 3 components.
    static func bytes(from md: UnsafePointer<AVDOVIMetadata>) -> (Data, maxNits: Double, minNits: Double) {
        let hdr = av_dovi_get_header(md).pointee
        let map = av_dovi_get_mapping(md).pointee
        let col = av_dovi_get_color(md).pointee
        let denom = Float(pow(2.0, Double(hdr.coef_log2_denom)))
        let blMax = Float((1 << Int(hdr.bl_bit_depth)) - 1)

        func rationals<T>(_ tuple: T, _ n: Int) -> [Double] {
            withUnsafeBytes(of: tuple) { raw in (0..<n).map { raw.load(fromByteOffset: $0 * 8, as: AVRational.self).double } }
        }
        let y2r = rationals(col.ycc_to_rgb_matrix, 9), off = rationals(col.ycc_to_rgb_offset, 3), r2l = rationals(col.rgb_to_lms_matrix, 9)
        // row-major 3x3 -> simd (column-major)
        func m3(_ a: [Double]) -> simd_double3x3 { simd_double3x3(rows: [SIMD3(a[0], a[1], a[2]), SIMD3(a[3], a[4], a[5]), SIMD3(a[6], a[7], a[8])]) }
        let lmsFrom2020 = hpe * ColorMath.rgbToXYZ(ColorMath.bt2020)
        let lms2rgb = lmsFrom2020.inverse * m3(r2l)
        if ProcessInfo.processInfo.environment["FC_DOVI"] != nil {
            NSLog("dovi hdr bl=%d denom=%d ycc2rgb=%@ off=%@ rgb2lms=%@ maxpq=%d minpq=%d mapcs=%d", Int(hdr.bl_bit_depth), Int(hdr.coef_log2_denom), "\(y2r)", "\(off)", "\(r2l)", Int(col.source_max_pq), Int(col.source_min_pq), Int(map.mapping_color_space))
            withUnsafeBytes(of: map.curves) { raw in
                for c in 0..<3 {
                    let cv = raw.load(fromByteOffset: c * MemoryLayout<AVDOVIReshapingCurve>.stride, as: AVDOVIReshapingCurve.self)
                    let piv = withUnsafeBytes(of: cv.pivots) { p in (0..<Int(cv.num_pivots)).map { p.load(fromByteOffset: $0 * 2, as: UInt16.self) } }
                    let m = withUnsafeBytes(of: cv.mapping_idc) { p in (0..<8).map { p.load(fromByteOffset: $0 * 4, as: UInt32.self) } }
                    let pc = withUnsafeBytes(of: cv.poly_coef) { p in (0..<6).map { p.load(fromByteOffset: $0 * 8, as: Int64.self) } }
                    NSLog("curve %d pivots=%@ methods=%@ poly0..1=%@ mmrOrder0=%d", c, "\(piv)", "\(m)", "\(pc)", Int(withUnsafeBytes(of: cv.mmr_order) { $0[0] }))
                }
            }
        }
        let maxNits = ColorMath.pqEOTF(Double(col.source_max_pq) / 4095)
        let minNits = ColorMath.pqEOTF(Double(col.source_min_pq) / 4095)

        var out = Data()
        func put(_ v: SIMD4<Float>) { withUnsafeBytes(of: v) { out.append(contentsOf: $0) } }
        func putM(_ m: simd_double3x3) {
            for c in 0..<3 { put(SIMD4(Float(m[c].x), Float(m[c].y), Float(m[c].z), 0)) }
            put(SIMD4(0, 0, 0, 1))
        }
        putM(m3(y2r))
        put(SIMD4(Float(off[0]), Float(off[1]), Float(off[2]), 0))
        putM(lms2rgb)
        put(SIMD4(Float(maxNits), Float(minNits), 0, 0))

        withUnsafeBytes(of: map.curves) { raw in
            for c in 0..<3 {
                let curve = raw.load(fromByteOffset: c * MemoryLayout<AVDOVIReshapingCurve>.stride, as: AVDOVIReshapingCurve.self)
                let n = Int(curve.num_pivots)
                let piv = withUnsafeBytes(of: curve.pivots) { p in (0..<9).map { $0 < n ? Float(p.load(fromByteOffset: $0 * 2, as: UInt16.self)) / blMax : 1 } }
                put(SIMD4(piv[0], piv[1], piv[2], piv[3])); put(SIMD4(piv[4], piv[5], piv[6], piv[7])); put(SIMD4(piv[8], 0, 0, 0))
                put(SIMD4(Float(max(0, n - 1)), 0, 0, 0))
                let methods = withUnsafeBytes(of: curve.mapping_idc) { p in (0..<8).map { Float(p.load(fromByteOffset: $0 * 4, as: UInt32.self)) } }
                put(SIMD4(methods[0], methods[1], methods[2], methods[3])); put(SIMD4(methods[4], methods[5], methods[6], methods[7]))
                withUnsafeBytes(of: curve.poly_coef) { p in
                    for i in 0..<8 {
                        let c0 = Float(p.load(fromByteOffset: (i * 3 + 0) * 8, as: Int64.self)) / denom
                        let c1 = Float(p.load(fromByteOffset: (i * 3 + 1) * 8, as: Int64.self)) / denom
                        let c2 = Float(p.load(fromByteOffset: (i * 3 + 2) * 8, as: Int64.self)) / denom
                        put(SIMD4(c0, c1, c2, 0))
                    }
                }
                let orders = withUnsafeBytes(of: curve.mmr_order) { p in (0..<8).map { Float(p[$0]) } }
                withUnsafeBytes(of: curve.mmr_constant) { p in
                    for i in 0..<8 { put(SIMD4(orders[i], Float(p.load(fromByteOffset: i * 8, as: Int64.self)) / denom, 0, 0)) }
                }
                withUnsafeBytes(of: curve.mmr_coef) { p in
                    for i in 0..<8 {
                        var coefs = [Float](repeating: 0, count: 24)
                        for o in 0..<3 { for k in 0..<7 { coefs[o * 8 + k] = Float(p.load(fromByteOffset: ((i * 3 + o) * 7 + k) * 8, as: Int64.self)) / denom } }
                        for q in 0..<6 { put(SIMD4(coefs[q * 4], coefs[q * 4 + 1], coefs[q * 4 + 2], coefs[q * 4 + 3])) }
                    }
                }
            }
        }
        return (out, maxNits, minNits)
    }

    /// Hunt-Pointer-Estevez XYZ->LMS (D65 normalised), as used by Dolby's IPT-PQ / BT.2100 without crosstalk.
    static let hpe = simd_double3x3(rows: [SIMD3(0.40024, 0.70760, -0.08081), SIMD3(-0.22630, 1.16532, 0.04570), SIMD3(0, 0, 0.91822)])

    /// Per-frame L1 brightness (max PQ) when present: better tone-mapping target than the static source max.
    static func frameMaxNits(_ md: UnsafePointer<AVDOVIMetadata>) -> Double? {
        guard let l1 = av_dovi_find_level(md, 1) else { return nil }
        let maxPQ = l1.pointee.l1.max_pq
        return maxPQ > 0 ? ColorMath.pqEOTF(Double(maxPQ) / 4095) : nil
    }

    /// Extract full `DoviRenderMetadata` (shader bytes, L1 min/avg/max, L2/L8 trims, and NLQ/FEL info) from FFmpeg `AVDOVIMetadata`.
    static func renderMetadata(from md: UnsafePointer<AVDOVIMetadata>) -> DoviRenderMetadata {
        let (shaderBytes, staticMax, staticMin) = bytes(from: md)
        let hdr = av_dovi_get_header(md).pointee
        let map = av_dovi_get_mapping(md).pointee
        let denom = pow(2.0, Double(hdr.coef_log2_denom))

        var l1Max: Double?
        var l1Min = staticMin
        var l1Avg = 0.0
        if let l1 = av_dovi_find_level(md, 1) {
            if l1.pointee.l1.max_pq > 0 { l1Max = ColorMath.pqEOTF(Double(l1.pointee.l1.max_pq) / 4095.0) }
            if l1.pointee.l1.min_pq > 0 { l1Min = ColorMath.pqEOTF(Double(l1.pointee.l1.min_pq) / 4095.0) }
            if l1.pointee.l1.avg_pq > 0 { l1Avg = ColorMath.pqEOTF(Double(l1.pointee.l1.avg_pq) / 4095.0) }
        }

        func norm12(_ v: UInt16) -> Float { Float((Double(v) - 2048.0) / 2048.0) }
        func normMS(_ v: Int16) -> Float { v < 0 ? 0 : Float((Double(v) - 2048.0) / 2048.0) }
        struct L10Target {
            let maxNits: Double
            let minNits: Double
            let primaries: ColorPrimaries
        }
        var l10Targets: [UInt8: L10Target] = [:]
        var trims: [DoviTrimPass] = []
        let count = Int(md.pointee.num_ext_blocks)
        for i in 0..<count {
            let ext = av_dovi_get_ext(md, Int32(i)).pointee
            if ext.level == 10 && ext.l10.target_max_pq > 0 {
                let maxNits = ColorMath.pqEOTF(Double(ext.l10.target_max_pq) / 4095.0)
                let minNits = ext.l10.target_min_pq > 0 ? ColorMath.pqEOTF(Double(ext.l10.target_min_pq) / 4095.0) : 0
                let primaries = DoviTrimPass.primaries(fromDoviIndex: Int(ext.l10.target_primary_index))
                l10Targets[ext.l10.target_display_index] = L10Target(maxNits: maxNits, minNits: minNits, primaries: primaries)
            }
        }
        for i in 0..<count {
            let ext = av_dovi_get_ext(md, Int32(i)).pointee
            if ext.level == 2 {
                let targetNits = ColorMath.pqEOTF(Double(ext.l2.target_max_pq) / 4095.0)
                if targetNits > 0 {
                    trims.append(DoviTrimPass(
                        targetPeakNits: targetNits,
                        targetMinNits: 0,
                        targetPrimaries: .unknown,
                        level: 2,
                        slope: norm12(ext.l2.trim_slope),
                        offset: norm12(ext.l2.trim_offset),
                        power: norm12(ext.l2.trim_power),
                        chromaWeight: norm12(ext.l2.trim_chroma_weight),
                        saturationGain: norm12(ext.l2.trim_saturation_gain),
                        msWeight: normMS(ext.l2.ms_weight)
                    ))
                }
            } else if ext.level == 8 {
                let idx = Int(ext.l8.target_display_index)
                let l10 = l10Targets[ext.l8.target_display_index]
                let preset = DoviTrimPass.presetTarget(forDisplayIndex: idx)
                // Skip cinema-only presets (48/108-nit DCI theater) and unknown indices without L10 on consumer displays.
                if l10 == nil {
                    guard let preset, !preset.isCinema else { continue }
                }
                let targetNits = l10?.maxNits ?? preset!.peakNits
                let targetMin = l10?.minNits ?? preset?.minNits ?? 0
                let targetPrimaries = l10?.primaries ?? preset?.primaries ?? .unknown
                trims.append(DoviTrimPass(
                    targetPeakNits: targetNits,
                    targetMinNits: targetMin,
                    targetPrimaries: targetPrimaries,
                    level: 8,
                    slope: norm12(ext.l8.trim_slope),
                    offset: norm12(ext.l8.trim_offset),
                    power: norm12(ext.l8.trim_power),
                    chromaWeight: norm12(ext.l8.trim_chroma_weight),
                    saturationGain: norm12(ext.l8.trim_saturation_gain),
                    msWeight: norm12(ext.l8.ms_weight),
                    midContrast: norm12(ext.l8.target_mid_contrast),
                    clipTrim: norm12(ext.l8.clip_trim)
                ))
            }
        }

        let n0 = map.nlq.0, n1 = map.nlq.1, n2 = map.nlq.2
        let elBits = hdr.el_bit_depth >= 8 ? Int(hdr.el_bit_depth) : 10
        let offsetCode = SIMD3<Float>(Float(n0.nlq_offset), Float(n1.nlq_offset), Float(n2.nlq_offset))
        let vdrInMax = SIMD3<Float>(Float(Double(n0.vdr_in_max) / denom), Float(Double(n1.vdr_in_max) / denom), Float(Double(n2.vdr_in_max) / denom))
        let dzSlope = SIMD3<Float>(Float(Double(n0.linear_deadzone_slope) / denom), Float(Double(n1.linear_deadzone_slope) / denom), Float(Double(n2.linear_deadzone_slope) / denom))
        let dzThresh = SIMD3<Float>(Float(Double(n0.linear_deadzone_threshold) / denom), Float(Double(n1.linear_deadzone_threshold) / denom), Float(Double(n2.linear_deadzone_threshold) / denom))
        let hasVdrMax = vdrInMax.x > 0 || vdrInMax.y > 0 || vdrInMax.z > 0
        let hasDz = dzSlope.x > 0 || dzSlope.y > 0 || dzSlope.z > 0 || dzThresh.x > 0 || dzThresh.y > 0 || dzThresh.z > 0
        let isFEL = hdr.disable_residual_flag == 0 && map.nlq_method_idc == AV_DOVI_NLQ_LINEAR_DZ && hasVdrMax && hasDz
        let nlqParams: DoviNLQParams? = isFEL ? DoviNLQParams(
            enabled: true,
            elBitDepth: elBits,
            offsetCode: offsetCode,
            vdrInMax: vdrInMax,
            linearDeadzoneSlope: dzSlope,
            linearDeadzoneThreshold: dzThresh
        ) : nil
        return DoviRenderMetadata(
            shaderBytes: shaderBytes,
            maximumNits: l1Max.map { min($0, staticMax) } ?? staticMax,
            minimumNits: staticMin,
            sourceMaxNits: staticMax,
            l1MinNits: l1Min,
            l1AvgNits: l1Avg,
            trims: trims,
            nlq: nlqParams,
            isFEL: isFEL
        )
    }
}
