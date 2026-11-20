import CoreGraphics
import Foundation
import simd

enum ColorMath {
    struct Primaries { var r: SIMD2<Double>; var g: SIMD2<Double>; var b: SIMD2<Double>; var w: SIMD2<Double> }
    static let d65 = SIMD2(0.3127, 0.3290)
    static let bt709 = Primaries(r: [0.64, 0.33], g: [0.30, 0.60], b: [0.15, 0.06], w: d65)
    static let bt601 = Primaries(r: [0.630, 0.340], g: [0.310, 0.595], b: [0.155, 0.070], w: d65)
    static let bt2020 = Primaries(r: [0.708, 0.292], g: [0.170, 0.797], b: [0.131, 0.046], w: d65)
    static let p3 = Primaries(r: [0.680, 0.320], g: [0.265, 0.690], b: [0.150, 0.060], w: d65)

    static func primaries(_ p: ColorPrimaries) -> Primaries {
        switch p { case .bt2020: return bt2020; case .bt601: return bt601; case .p3: return p3; default: return bt709 }
    }

    static func rgbToXYZ(_ p: Primaries) -> simd_double3x3 {
        func xyz(_ c: SIMD2<Double>) -> SIMD3<Double> { [c.x / c.y, 1, (1 - c.x - c.y) / c.y] }
        let m = simd_double3x3(columns: (xyz(p.r), xyz(p.g), xyz(p.b)))
        let s = m.inverse * xyz(p.w)
        return simd_double3x3(columns: (m.columns.0 * s.x, m.columns.1 * s.y, m.columns.2 * s.z))
    }

    static func gamut(from src: ColorPrimaries, to dst: ColorPrimaries) -> simd_double3x3 {
        if src == dst { return matrix_identity_double3x3 }
        return rgbToXYZ(primaries(dst)).inverse * rgbToXYZ(primaries(src))
    }

    static func lumaCoeffs(_ m: ColorMatrix) -> (kr: Double, kb: Double) {
        switch m {
        case .bt601: return (0.299, 0.114)
        case .bt2020nc, .bt2020c: return (0.2627, 0.0593)
        default: return (0.2126, 0.0722)
        }
    }

    /// Affine matrix mapping code-normalised texel (Y, Cb, Cr in [0,1] = code/(2^bits-1)) to R'G'B'.
    static func yuvToRGB(matrix: ColorMatrix, fullRange: Bool, bitDepth: Int) -> simd_float4x4 {
        let maxCode = Double((1 << bitDepth) - 1)
        let sh = Double(1 << (bitDepth - 8))
        let (ys, yo, cs, co): (Double, Double, Double, Double)
        if fullRange {
            ys = 1; yo = 0; cs = 1; co = Double(1 << (bitDepth - 1)) / maxCode
        } else {
            ys = maxCode / (219 * sh); yo = 16 * sh / (219 * sh)
            cs = maxCode / (224 * sh); co = 128 * sh / maxCode
        }
        if matrix == .rgb {  // GBR planes: Y=G, Cb=B, Cr=R
            let c0 = SIMD4<Float>(0, 1, 0, 0), c1 = SIMD4<Float>(0, 0, 1, 0), c2 = SIMD4<Float>(1, 0, 0, 0)
            return simd_float4x4(columns: (c0, c1, c2, SIMD4(0, 0, 0, 1)))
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
