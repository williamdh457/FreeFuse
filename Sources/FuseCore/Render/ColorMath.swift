import CoreGraphics
import Foundation
import simd

enum ColorMath {
    struct Primaries { var r: SIMD2<Double>; var g: SIMD2<Double>; var b: SIMD2<Double>; var w: SIMD2<Double> }
    static let d65 = SIMD2(0.3127, 0.3290)
    static let dciWhite = SIMD2(0.3140, 0.3510)
    static let bt709 = Primaries(r: [0.640, 0.330], g: [0.300, 0.600], b: [0.150, 0.060], w: d65)
    static let bt601 = Primaries(r: [0.630, 0.340], g: [0.310, 0.595], b: [0.155, 0.070], w: d65)
    static let bt601PAL = Primaries(r: [0.640, 0.330], g: [0.290, 0.600], b: [0.150, 0.060], w: d65)
    static let bt2020 = Primaries(r: [0.708, 0.292], g: [0.170, 0.797], b: [0.131, 0.046], w: d65)
    static let p3 = Primaries(r: [0.680, 0.320], g: [0.265, 0.690], b: [0.150, 0.060], w: d65)
    static let dciP3 = Primaries(r: [0.680, 0.320], g: [0.265, 0.690], b: [0.150, 0.060], w: dciWhite)

    static func primaries(_ p: ColorPrimaries) -> Primaries {
        switch p {
        case .bt2020: return bt2020
        case .bt601: return bt601
        case .bt601PAL: return bt601PAL
        case .p3: return p3
        case .dciP3: return dciP3
        default: return bt709
        }
    }

    private static func xyToXYZ(_ c: SIMD2<Double>) -> SIMD3<Double> {
        [c.x / c.y, 1, (1 - c.x - c.y) / c.y]
    }

    static func rgbToXYZ(_ p: Primaries) -> simd_double3x3 {
        let m = simd_double3x3(columns: (xyToXYZ(p.r), xyToXYZ(p.g), xyToXYZ(p.b)))
        let s = m.inverse * xyToXYZ(p.w)
        return simd_double3x3(columns: (m.columns.0 * s.x, m.columns.1 * s.y, m.columns.2 * s.z))
    }

    /// Bradford chromatic adaptation matrix between two CIE xy white points (used e.g. for DCI-P3 -> D65).
    static func bradfordAdapt(from srcW: SIMD2<Double>, to dstW: SIMD2<Double>) -> simd_double3x3 {
        if abs(srcW.x - dstW.x) < 1e-9 && abs(srcW.y - dstW.y) < 1e-9 { return matrix_identity_double3x3 }
        let mBradford = simd_double3x3(rows: [
            SIMD3( 0.8951,  0.2664, -0.1614),
            SIMD3(-0.7502,  1.7135,  0.0367),
            SIMD3( 0.0389, -0.0685,  1.0296)
        ])
        let srcCone = mBradford * xyToXYZ(srcW)
        let dstCone = mBradford * xyToXYZ(dstW)
        let diag = simd_double3x3(diagonal: SIMD3(dstCone.x / srcCone.x, dstCone.y / srcCone.y, dstCone.z / srcCone.z))
        return mBradford.inverse * diag * mBradford
    }

    static func gamut(from src: ColorPrimaries, to dst: ColorPrimaries) -> simd_double3x3 {
        let s = src == .unknown ? .bt709 : src
        let d = dst == .unknown ? .bt709 : dst
        if s == d { return matrix_identity_double3x3 }
        let sp = primaries(s), dp = primaries(d)
        let adapt = bradfordAdapt(from: sp.w, to: dp.w)
        return rgbToXYZ(dp).inverse * adapt * rgbToXYZ(sp)
    }

    /// Linear RGB -> CIE Y luminance weights for the given primaries (exact second row of `rgbToXYZ`).
    static func rgbLuminanceCoeffs(_ p: ColorPrimaries) -> SIMD3<Float> {
        let m = rgbToXYZ(primaries(p))
        return SIMD3(Float(m.columns.0.y), Float(m.columns.1.y), Float(m.columns.2.y))
    }

    static func lumaCoeffs(_ m: ColorMatrix) -> (kr: Double, kb: Double) {
        switch m {
        case .bt601: return (0.299, 0.114)
        case .smpte240m: return (0.212, 0.087)
        case .bt2020nc, .bt2020c: return (0.2627, 0.0593)
        default: return (0.2126, 0.0722)
        }
    }

    /// Affine matrix mapping code-normalised texel (Y, Cb, Cr in [0,1] = code/(2^bits-1)) to R'G'B'.
    static func yuvToRGB(matrix: ColorMatrix, fullRange: Bool, bitDepth: Int) -> simd_float4x4 {
        let maxCode = Double((1 << bitDepth) - 1)
        let sh = Double(1 << max(0, bitDepth - 8))
        let (ys, yo, cs, co): (Double, Double, Double, Double)
        if fullRange {
            ys = 1; yo = 0; cs = 1; co = Double(1 << max(0, bitDepth - 1)) / maxCode
        } else {
            ys = maxCode / (219 * sh); yo = 16 * sh / (219 * sh)
            cs = maxCode / (224 * sh); co = 128 * sh / maxCode
        }
        if matrix == .rgb {  // GBR planes: plane0=G, plane1=B, plane2=R (supports both full and limited RGB range)
            let s = Float(ys), o = Float(-yo)
            let c0 = SIMD4<Float>(0, s, 0, 0)
            let c1 = SIMD4<Float>(0, 0, s, 0)
            let c2 = SIMD4<Float>(s, 0, 0, 0)
            return simd_float4x4(columns: (c0, c1, c2, SIMD4(o, o, o, 1)))
        }
        if matrix == .bt2020c {
            // Unpacks raw texels into normalized (Yc' in [0,1], Cbc' in [-0.5,0.5], Crc' in [-0.5,0.5]) for ITU-R BT.2020 CL decode in shader.
            return simd_float4x4(columns: (
                SIMD4<Float>(Float(ys), 0, 0, 0),
                SIMD4<Float>(0, Float(cs), 0, 0),
                SIMD4<Float>(0, 0, Float(cs), 0),
                SIMD4<Float>(Float(-yo), Float(-cs * co), Float(-cs * co), 1)
            ))
        }
        let (kr, kb) = lumaCoeffs(matrix)
        let kg = 1 - kr - kb
        // R'G'B' = M * (Y', Cb, Cr)
        let crR = 2 * (1 - kr), cbB = 2 * (1 - kb)
        let cbG = -2 * kb * (1 - kb) / kg, crG = -2 * kr * (1 - kr) / kg
        // Y' = ys * y - yo ; Cb = cs * (cb - co)
        let yCol = SIMD3<Double>(1, 1, 1) * ys
        let cbCol = SIMD3<Double>(0, cbG, cbB) * cs
        let crCol = SIMD3<Double>(crR, crG, 0) * cs
        let off = -SIMD3<Double>(1, 1, 1) * yo - SIMD3<Double>(0, cbG, cbB) * cs * co - SIMD3<Double>(crR, crG, 0) * cs * co
        func f(_ v: SIMD3<Double>, _ w: Float) -> SIMD4<Float> { SIMD4(Float(v.x), Float(v.y), Float(v.z), w) }
        return simd_float4x4(columns: (f(yCol, 0), f(cbCol, 0), f(crCol, 0), f(off, 1)))
    }

    static func float4x4(_ m: simd_double3x3) -> simd_float4x4 {
        func c(_ v: SIMD3<Double>) -> SIMD4<Float> { SIMD4(Float(v.x), Float(v.y), Float(v.z), 0) }
        return simd_float4x4(columns: (c(m.columns.0), c(m.columns.1), c(m.columns.2), SIMD4(0, 0, 0, 1)))
    }

    // CPU references (used by unit tests)
    static func pqEOTF(_ e: Double) -> Double {
        let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
        let p = pow(max(e, 0), 1 / m2)
        return 10000 * pow(max(p - c1, 0) / (c2 - c3 * p), 1 / m1)
    }
    static func pqOETF(_ nits: Double) -> Double {
        let m1 = 2610.0 / 16384, m2 = 2523.0 / 4096 * 128, c1 = 3424.0 / 4096, c2 = 2413.0 / 4096 * 32, c3 = 2392.0 / 4096 * 32
        let y = pow(max(nits, 0) / 10000, m1)
        return pow((c1 + c2 * y) / (1 + c3 * y), m2)
    }
}
