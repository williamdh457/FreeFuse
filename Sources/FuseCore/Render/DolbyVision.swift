import CFFmpeg
import Foundation
import simd

/// GPU parameter block for Dolby Vision RPU reconstruction (profiles 5 / 8.x, single layer).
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
}
