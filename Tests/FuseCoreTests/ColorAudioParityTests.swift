import AudioToolbox
import CFFmpeg
import CoreGraphics
import CoreMedia
import Foundation
import Metal
import simd
import XCTest
@testable import FuseCore

final class ColorAudioParityTests: XCTestCase {

    // MARK: - ColorMath: Primaries, Bradford Adaptation, Luminance Weights, RGB Matrix

    func testBradfordChromaticAdaptationAndExtendedPrimaries() {
        // DCI-P3 (theater white x=0.314, y=0.351) adapted to D65 Display P3 / BT.709 must map neutral white (1,1,1) -> (1,1,1).
        for dst in [ColorPrimaries.p3, .bt709, .bt2020] {
            let m = ColorMath.gamut(from: .dciP3, to: dst)
            let w = m * SIMD3<Double>(1, 1, 1)
            for i in 0..<3 { XCTAssertEqual(w[i], 1.0, accuracy: 1e-5, "DCI-P3 -> \(dst) white mismatch") }
        }
        // BT.601 PAL (BT.470BG) vs BT.601 NTSC (SMPTE 170M) must both preserve D65 white and produce distinct red primaries.
        let ntscTo709 = ColorMath.gamut(from: .bt601, to: .bt709)
        let palTo709 = ColorMath.gamut(from: .bt601PAL, to: .bt709)
        XCTAssertEqual((ntscTo709 * SIMD3<Double>(1, 1, 1)).x, 1.0, accuracy: 1e-6)
        XCTAssertEqual((palTo709 * SIMD3<Double>(1, 1, 1)).x, 1.0, accuracy: 1e-6)
        XCTAssertNotEqual((ntscTo709 * SIMD3<Double>(1, 0, 0)).x, (palTo709 * SIMD3<Double>(1, 0, 0)).x, accuracy: 1e-3)

        // Exact CIE Y luminance coefficients per gamut.
        let l709 = ColorMath.rgbLuminanceCoeffs(.bt709)
        XCTAssertEqual(l709.x, 0.2126, accuracy: 5e-4)
        XCTAssertEqual(l709.y, 0.7152, accuracy: 5e-4)
        XCTAssertEqual(l709.z, 0.0722, accuracy: 5e-4)

        let lP3 = ColorMath.rgbLuminanceCoeffs(.p3)
        XCTAssertEqual(lP3.x, 0.2290, accuracy: 5e-4)
        XCTAssertEqual(lP3.y, 0.6917, accuracy: 5e-4)
        XCTAssertEqual(lP3.z, 0.0793, accuracy: 5e-4)

        let l2020 = ColorMath.rgbLuminanceCoeffs(.bt2020)
        XCTAssertEqual(l2020.x, 0.2627, accuracy: 5e-4)
        XCTAssertEqual(l2020.y, 0.6780, accuracy: 5e-4)
        XCTAssertEqual(l2020.z, 0.0593, accuracy: 5e-4)

        // Limited-range GBRP RGB matrix must map (16,16,16)->(0,0,0), (235,235,235)->(1,1,1) and reorder G,B,R -> R,G,B.
        let limRGB = ColorMath.yuvToRGB(matrix: .rgb, fullRange: false, bitDepth: 8)
        let black = limRGB * SIMD4<Float>(16.0 / 255, 16.0 / 255, 16.0 / 255, 1)
        let white = limRGB * SIMD4<Float>(235.0 / 255, 235.0 / 255, 235.0 / 255, 1)
        let red = limRGB * SIMD4<Float>(16.0 / 255, 16.0 / 255, 235.0 / 255, 1) // G=16, B=16, R=235
        for i in 0..<3 {
            XCTAssertEqual(black[i], 0, accuracy: 1e-4)
            XCTAssertEqual(white[i], 1, accuracy: 1e-4)
        }
        XCTAssertEqual(red.x, 1, accuracy: 1e-4)
        XCTAssertEqual(red.y, 0, accuracy: 1e-4)
        XCTAssertEqual(red.z, 0, accuracy: 1e-4)

        // SMPTE 240M limited-range black & white anchors.
        let m240 = ColorMath.yuvToRGB(matrix: .smpte240m, fullRange: false, bitDepth: 8)
        let b240 = m240 * SIMD4<Float>(16.0 / 255, 128.0 / 255, 128.0 / 255, 1)
        let w240 = m240 * SIMD4<Float>(235.0 / 255, 128.0 / 255, 128.0 / 255, 1)
        for i in 0..<3 {
            XCTAssertEqual(b240[i], 0, accuracy: 1e-4)
            XCTAssertEqual(w240[i], 1, accuracy: 1e-4)
        }
    }

    // MARK: - Software Pixel Format Parity: Planar RGB (GBRP/GBRP10), Packed RGB24, Packed YUYV422

    private func sampleSRGB(_ img: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        var px = [UInt8](repeating: 0, count: 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
        return (Int(px[0]), Int(px[1]), Int(px[2]))
    }

    func testNativePlanarRGBAndPackedRGBRendering() throws {
        let off = OffscreenRenderer()
        off.renderer.settings.dithering = false

        // 1. Planar 8-bit GBRP (zero-copy 3-plane RGB)
        do {
            let f = Frame()
            f.ptr.pointee.width = 32; f.ptr.pointee.height = 32
            f.ptr.pointee.format = AV_PIX_FMT_GBRP.rawValue
            f.ptr.pointee.colorspace = AVCOL_SPC_RGB
            f.ptr.pointee.color_range = AVCOL_RANGE_JPEG
            XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
            let gBase = try XCTUnwrap(f.ptr.pointee.data_ptr(0))
            let bBase = try XCTUnwrap(f.ptr.pointee.data_ptr(1))
            let rBase = try XCTUnwrap(f.ptr.pointee.data_ptr(2))
            for y in 0..<32 {
                for x in 0..<32 {
                    let (r, g, b): (UInt8, UInt8, UInt8) = (y < 16)
                        ? (x < 16 ? (240, 10, 10) : (10, 240, 10))
                        : (x < 16 ? (10, 10, 240) : (230, 230, 230))
                    gBase[y * Int(f.ptr.pointee.linesize_at(0)) + x] = g
                    bBase[y * Int(f.ptr.pointee.linesize_at(1)) + x] = b
                    rBase[y * Int(f.ptr.pointee.linesize_at(2)) + x] = r
                }
            }
            let c = ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .rgb, fullRange: true, bitDepth: 8)
            let img = try off.render(VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c))
            let red = try sampleSRGB(img, x: 8, y: 8)
            let grn = try sampleSRGB(img, x: 24, y: 8)
            let blu = try sampleSRGB(img, x: 8, y: 24)
            let wht = try sampleSRGB(img, x: 24, y: 24)
            XCTAssertEqual(red.r, 240, accuracy: 3); XCTAssertEqual(red.g, 10, accuracy: 3); XCTAssertEqual(red.b, 10, accuracy: 3)
            XCTAssertEqual(grn.r, 10, accuracy: 3); XCTAssertEqual(grn.g, 240, accuracy: 3); XCTAssertEqual(grn.b, 10, accuracy: 3)
            XCTAssertEqual(blu.r, 10, accuracy: 3); XCTAssertEqual(blu.g, 10, accuracy: 3); XCTAssertEqual(blu.b, 240, accuracy: 3)
            XCTAssertEqual(wht.r, 230, accuracy: 3); XCTAssertEqual(wht.g, 230, accuracy: 3); XCTAssertEqual(wht.b, 230, accuracy: 3)
        }

        // 2. Planar 10-bit GBRP10LE (zero-copy 10-bit RGB)
        do {
            let f = Frame()
            f.ptr.pointee.width = 16; f.ptr.pointee.height = 16
            f.ptr.pointee.format = AV_PIX_FMT_GBRP10LE.rawValue
            f.ptr.pointee.colorspace = AVCOL_SPC_RGB
            f.ptr.pointee.color_range = AVCOL_RANGE_JPEG
            XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
            let gBase = try XCTUnwrap(f.ptr.pointee.data_ptr(0))
            let bBase = try XCTUnwrap(f.ptr.pointee.data_ptr(1))
            let rBase = try XCTUnwrap(f.ptr.pointee.data_ptr(2))
            for y in 0..<16 {
                let gRow = gBase.advanced(by: y * Int(f.ptr.pointee.linesize_at(0))).withMemoryRebound(to: UInt16.self, capacity: 16) { $0 }
                let bRow = bBase.advanced(by: y * Int(f.ptr.pointee.linesize_at(1))).withMemoryRebound(to: UInt16.self, capacity: 16) { $0 }
                let rRow = rBase.advanced(by: y * Int(f.ptr.pointee.linesize_at(2))).withMemoryRebound(to: UInt16.self, capacity: 16) { $0 }
                for x in 0..<16 {
                    rRow[x] = x < 8 ? 1023 : 0
                    gRow[x] = x < 8 ? 0 : 1023
                    bRow[x] = 0
                }
            }
            let c = ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .rgb, fullRange: true, bitDepth: 10)
            let img = try off.render(VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c))
            let red = try sampleSRGB(img, x: 4, y: 8)
            let grn = try sampleSRGB(img, x: 12, y: 8)
            XCTAssertGreaterThan(red.r, 250); XCTAssertLessThan(red.g, 5); XCTAssertLessThan(red.b, 5)
            XCTAssertLessThan(grn.r, 5); XCTAssertGreaterThan(grn.g, 250); XCTAssertLessThan(grn.b, 5)
        }

        // 3. Packed RGB24 (converted losslessly via swscale -> GBRP16LE, NOT corrupted via YUV!)
        do {
            let f = Frame()
            f.ptr.pointee.width = 32; f.ptr.pointee.height = 16
            f.ptr.pointee.format = AV_PIX_FMT_RGB24.rawValue
            f.ptr.pointee.colorspace = AVCOL_SPC_RGB
            f.ptr.pointee.color_range = AVCOL_RANGE_JPEG
            XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
            let base = try XCTUnwrap(f.ptr.pointee.data_ptr(0))
            let ls = Int(f.ptr.pointee.linesize_at(0))
            for y in 0..<16 {
                for x in 0..<32 {
                    let p = base.advanced(by: y * ls + x * 3)
                    if x < 16 { p[0] = 240; p[1] = 20; p[2] = 30 } else { p[0] = 20; p[1] = 30; p[2] = 240 }
                }
            }
            let c = ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .rgb, fullRange: true, bitDepth: 8)
            let img = try off.render(VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c))
            let left = try sampleSRGB(img, x: 8, y: 8)
            let right = try sampleSRGB(img, x: 24, y: 8)
            XCTAssertEqual(left.r, 240, accuracy: 3); XCTAssertEqual(left.g, 20, accuracy: 3); XCTAssertEqual(left.b, 30, accuracy: 3)
            XCTAssertEqual(right.r, 20, accuracy: 3); XCTAssertEqual(right.g, 30, accuracy: 3); XCTAssertEqual(right.b, 240, accuracy: 3)
        }
    }

    func testPackedYUYV422HonorsBT709MatrixInSwsConvert() throws {
        let f = Frame()
        f.ptr.pointee.width = 32; f.ptr.pointee.height = 16
        f.ptr.pointee.format = AV_PIX_FMT_YUYV422.rawValue
        f.ptr.pointee.colorspace = AVCOL_SPC_BT709
        f.ptr.pointee.color_primaries = AVCOL_PRI_BT709
        f.ptr.pointee.color_range = AVCOL_RANGE_MPEG
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        // BT.709 limited-range primary red: Y=63, U=102, V=240
        let base = try XCTUnwrap(f.ptr.pointee.data_ptr(0))
        let ls = Int(f.ptr.pointee.linesize_at(0))
        for y in 0..<16 {
            for x in stride(from: 0, to: 32, by: 2) {
                let p = base.advanced(by: y * ls + x * 2)
                p[0] = 63; p[1] = 102; p[2] = 63; p[3] = 240
            }
        }
        let c = ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .bt709, fullRange: false, bitDepth: 8)
        let off = OffscreenRenderer(); off.renderer.settings.dithering = false
        let img = try off.render(VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c))
        let px = try sampleSRGB(img, x: 16, y: 8)
        XCTAssertGreaterThan(px.r, 245)
        XCTAssertLessThan(px.g, 15)
        XCTAssertLessThan(px.b, 15)
    }

    // MARK: - Multi-Screen Gamut & Reference Mode Adaptation

    func testMultiScreenGamutAndReferenceModeAdaptation() {
        let renderer = VideoRenderer()
        let hdr = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, primariesExplicit: true, fullRange: false, bitDepth: 10)

        // 1. SDR Display P3 screen (e.g., MacBook Air / P3 SDR monitor): HDR tone-maps into Display P3, not clamped to sRGB!
        let sdrP3 = DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .p3)
        let cfgSdrP3 = renderer.outputConfig(for: hdr, display: sdrP3)
        XCTAssertEqual(cfgSdrP3.colorSpaceName, CGColorSpace.extendedLinearDisplayP3 as String)
        XCTAssertEqual(cfgSdrP3.primaries, ColorPrimaries.p3)
        XCTAssertFalse(cfgSdrP3.wantsEDR)

        // 2. Classic sRGB SDR monitor: HDR tone-maps into sRGB
        let sdrSRGB = DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .srgb)
        let cfgSdrSRGB = renderer.outputConfig(for: hdr, display: sdrSRGB)
        XCTAssertEqual(cfgSdrSRGB.colorSpaceName, CGColorSpace.extendedLinearSRGB as String)
        XCTAssertEqual(cfgSdrSRGB.primaries, ColorPrimaries.bt709)

        // 3. BT.2020 HDR TV: HDR outputs into extendedLinearITUR_2020
        let tv2020 = DisplayCapabilities(headroom: 4.0, edrAllowed: true, gamut: .bt2020)
        let cfgTV = renderer.outputConfig(for: hdr, display: tv2020)
        XCTAssertEqual(cfgTV.colorSpaceName, CGColorSpace.extendedLinearITUR_2020 as String)
        XCTAssertEqual(cfgTV.primaries, ColorPrimaries.bt2020)
        XCTAssertTrue(cfgTV.wantsEDR)

        // 4. Display P3 SDR video tags as Display P3 on wide-gamut screens
        let p3Sdr = ColorInfo(primaries: .p3, transfer: .sdr, matrix: .bt709, primariesExplicit: true, fullRange: false, bitDepth: 8)
        let cfgP3Sdr = renderer.outputConfig(for: p3Sdr, display: sdrP3)
        XCTAssertEqual(cfgP3Sdr.colorSpaceName, CGColorSpace.displayP3 as String)
        XCTAssertEqual(cfgP3Sdr.primaries, ColorPrimaries.p3)

        // 5. Reference Mode (e.g. XDR 1000-nit Reference Mode, referenceHeadroom = 10.0) uses 100-nit SDR white
        let refDisplay = DisplayCapabilities(headroom: 10.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 10.0)
        let stdDisplay = DisplayCapabilities(headroom: 2.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 0)
        XCTAssertEqual(renderer.settings.effectiveSDRWhiteNits(for: refDisplay), 100.0, accuracy: 1e-6)
        XCTAssertEqual(renderer.settings.effectiveSDRWhiteNits(for: stdDisplay), 203.0, accuracy: 1e-6)
    }

    // MARK: - Spline Tone Mapping, HDR10+ Target Display Adaptation, DV Trim Anchor

    private func makePQRampFrame(nitsValues: [Double], hdr10PlusRaw: AVDynamicHDRPlus? = nil) throws -> VideoFrame {
        let w = nitsValues.count * 4, h = 8
        let f = Frame()
        f.ptr.pointee.width = Int32(w); f.ptr.pointee.height = Int32(h)
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue
        f.ptr.pointee.colorspace = AVCOL_SPC_BT2020_NCL
        f.ptr.pointee.color_primaries = AVCOL_PRI_BT2020
        f.ptr.pointee.color_trc = AVCOL_TRC_SMPTE2084
        f.ptr.pointee.color_range = AVCOL_RANGE_MPEG
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        let yBase = try XCTUnwrap(f.ptr.pointee.data_ptr(0))
        let uBase = try XCTUnwrap(f.ptr.pointee.data_ptr(1))
        let vBase = try XCTUnwrap(f.ptr.pointee.data_ptr(2))
        for y in 0..<h {
            let row = yBase.advanced(by: y * Int(f.ptr.pointee.linesize_at(0))).withMemoryRebound(to: UInt16.self, capacity: w) { $0 }
            for (idx, nits) in nitsValues.enumerated() {
                let pq = ColorMath.pqOETF(nits)
                let code = UInt16((64.0 + pq * 876.0).rounded().clamped(to: 64...940))
                for dx in 0..<4 { row[idx * 4 + dx] = code }
            }
        }
        for y in 0..<(h / 2) {
            let uRow = uBase.advanced(by: y * Int(f.ptr.pointee.linesize_at(1))).withMemoryRebound(to: UInt16.self, capacity: w / 2) { $0 }
            let vRow = vBase.advanced(by: y * Int(f.ptr.pointee.linesize_at(2))).withMemoryRebound(to: UInt16.self, capacity: w / 2) { $0 }
            for x in 0..<(w / 2) { uRow[x] = 512; vRow[x] = 512 }
        }
        if var hp = hdr10PlusRaw {
            let sd = try XCTUnwrap(av_frame_new_side_data(f.ptr, AV_FRAME_DATA_DYNAMIC_HDR_PLUS, MemoryLayout<AVDynamicHDRPlus>.size))
            memcpy(sd.pointee.data, &hp, MemoryLayout<AVDynamicHDRPlus>.size)
        }
        var c = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, primariesExplicit: true, fullRange: false, bitDepth: 10)
        c.mastering = MasteringDisplay(minLuminance: 0.005, maxLuminance: 4000)
        return VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c)
    }

    private func readFloat16Gray(_ img: CGImage, x: Int, y: Int) throws -> Float {
        XCTAssertEqual(img.bitsPerComponent, 16)
        let data = try XCTUnwrap(img.dataProvider?.data as Data?)
        return data.withUnsafeBytes { raw in
            let row = raw.baseAddress!.advanced(by: y * img.bytesPerRow).assumingMemoryBound(to: Float16.self)
            return Float(row[x * 4 + 1]) // green channel for neutral gray
        }
    }

    func testSplineToneMappingMonotonicityAndEDRHeadroomScaling() throws {
        let stops: [Double] = [0, 10, 50, 100, 203, 500, 1000, 2000, 4000]
        let frame = try makePQRampFrame(nitsValues: stops)

        let off = OffscreenRenderer()
        off.renderer.settings.toneMapping = .spline

        let imgSDR = try off.render(frame, display: DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .srgb))
        let imgEDR = try off.render(frame, display: DisplayCapabilities(headroom: 4.0, edrAllowed: true, gamut: .p3))

        var prevSDR: Float = -1
        var prevEDR: Float = -1
        var sdrVals: [Float] = []
        var edrVals: [Float] = []
        for idx in 0..<stops.count {
            let sVal = try readFloat16Gray(imgSDR, x: idx * 4 + 2, y: 4)
            let eVal = try readFloat16Gray(imgEDR, x: idx * 4 + 2, y: 4)
            XCTAssertTrue(sVal.isFinite && eVal.isFinite)
            XCTAssertGreaterThan(sVal, prevSDR, "Spline SDR not monotonic at \(stops[idx]) nits")
            XCTAssertGreaterThan(eVal, prevEDR, "Spline EDR not monotonic at \(stops[idx]) nits")
            prevSDR = sVal; prevEDR = eVal
            sdrVals.append(sVal); edrVals.append(eVal)
        }
        // SDR peak stays bounded at <= 1.02; EDR highlight at 4000 nits clearly exceeds SDR white (1.0) and approaches headroom 4.0.
        XCTAssertLessThan(sdrVals[0], 0.01)
        XCTAssertLessThanOrEqual(sdrVals.last!, 1.02)
        XCTAssertGreaterThan(edrVals.last!, 3.0)
        XCTAssertLessThanOrEqual(edrVals.last!, 4.05)
    }

    func testHDR10PlusTargetedSystemDisplayAdaptation() throws {
        // Author a 1000-nit HDR10+ curve targeted at a 400-nit display (knee compresses highlights strongly for 400-nit target).
        var raw = AVDynamicHDRPlus()
        raw.num_windows = 1
        raw.targeted_system_display_maximum_luminance = AVRational(num: 400, den: 1)
        raw.params.0.tone_mapping_flag = 1
        raw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10)) // 1000 nits
        raw.params.0.knee_point_x = AVRational(num: 3, den: 10)
        raw.params.0.knee_point_y = AVRational(num: 5, den: 10)
        raw.params.0.num_bezier_curve_anchors = 3
        raw.params.0.bezier_curve_anchors.0 = AVRational(num: 65, den: 100)
        raw.params.0.bezier_curve_anchors.1 = AVRational(num: 80, den: 100)
        raw.params.0.bezier_curve_anchors.2 = AVRational(num: 92, den: 100)

        let stops: [Double] = [0, 100, 400, 800, 1000]
        let frame = try makePQRampFrame(nitsValues: stops, hdr10PlusRaw: raw)
        XCTAssertEqual(frame.hdr10Plus?.targetedDisplayMaxNits ?? 0, 400, accuracy: 1e-4)

        let off = OffscreenRenderer()
        // On a 1116-nit EDR display (headroom 5.5 * 203), dstPeak >= srcPeak (1000), so curve adapts to identity:
        // 1000-nit highlight should render near 1000 / 203 ≈ 4.92 linear!
        let imgHighEDR = try off.render(frame, display: DisplayCapabilities(headroom: 5.5, edrAllowed: true, gamut: .p3))
        let peakHighEDR = try readFloat16Gray(imgHighEDR, x: 4 * 4 + 2, y: 4)
        XCTAssertEqual(peakHighEDR, Float(1000.0 / 203.0), accuracy: 0.25)

        // On a 203-nit SDR display (below targetedDisplayMaxNits = 400), curve rolls off smoothly to <= 1.02 without clipping.
        let imgSDR = try off.render(frame, display: DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .srgb))
        let s800 = try readFloat16Gray(imgSDR, x: 3 * 4 + 2, y: 4)
        let s1000 = try readFloat16Gray(imgSDR, x: 4 * 4 + 2, y: 4)
        XCTAssertGreaterThan(s1000, s800)
        XCTAssertLessThanOrEqual(s1000, 1.02)
    }

    func testDolbyVisionTrimInterpolationNeutralAnchorOnHDRDisplay() {
        let sdrTrim = DoviTrimPass(targetPeakNits: 100, slope: 0.25, offset: -0.1, power: 0.2, chromaWeight: 0.1, saturationGain: 0.15)
        // Without sourcePeakNits, legacy API clamps to the only trim.
        XCTAssertNotNil(DoviTrimPass.interpolated(from: [sdrTrim], targetPeakNits: 1000))
        // With sourcePeakNits = 1000, an HDR display at >= 1000 nits must receive identity (nil), NOT the 100-nit SDR trim!
        XCTAssertNil(DoviTrimPass.interpolated(from: [sdrTrim], targetPeakNits: 1000, sourcePeakNits: 1000))
        // Intermediate display (~400 nits) blends smoothly between 100-nit trim and neutral at 1000 nits.
        let mid = DoviTrimPass.interpolated(from: [sdrTrim], targetPeakNits: 400, sourcePeakNits: 1000)
        XCTAssertNotNil(mid)
        if let mid {
            XCTAssertGreaterThan(mid.slope, 0)
            XCTAssertLessThan(mid.slope, sdrTrim.slope)
            XCTAssertLessThan(mid.offset, 0)
            XCTAssertGreaterThan(mid.offset, sdrTrim.offset)
        }
    }

    // MARK: - Chroma Siting, PeakDetector Scene Cut & Hot Pixel Rejection, Subtitle Caching

    func testChromaLocationUVOffsetAndPeakDetectorSceneCut() throws {
        // 4:2:0 LEFT (H.264/HEVC) shifts U/V by +0.5/W horizontally, 0 vertically.
        let left = VideoRenderer.chromaUVOffset(location: .left, matrix: .bt709, fullRange: false,
                                                lumaWidth: 1920, lumaHeight: 1080, chromaWidth: 960, chromaHeight: 540)
        XCTAssertEqual(left.x, 0.5 / 1920.0, accuracy: 1e-7)
        XCTAssertEqual(left.y, 0.0, accuracy: 1e-7)
        // 4:2:0 TOPLEFT (HDR10/DV BT.2020) shifts both X and Y by +0.5/W, +0.5/H.
        let tl = VideoRenderer.chromaUVOffset(location: .topleft, matrix: .bt2020nc, fullRange: false,
                                              lumaWidth: 3840, lumaHeight: 2160, chromaWidth: 1920, chromaHeight: 1080)
        XCTAssertEqual(tl.x, 0.5 / 3840.0, accuracy: 1e-7)
        XCTAssertEqual(tl.y, 0.5 / 2160.0, accuracy: 1e-7)
        // CENTER and 4:4:4 have zero offset.
        XCTAssertEqual(VideoRenderer.chromaUVOffset(location: .center, matrix: .bt709, fullRange: false,
                                                    lumaWidth: 1920, lumaHeight: 1080, chromaWidth: 960, chromaHeight: 540), .zero)
        XCTAssertEqual(VideoRenderer.chromaUVOffset(location: .topleft, matrix: .bt709, fullRange: false,
                                                    lumaWidth: 1920, lumaHeight: 1080, chromaWidth: 1920, chromaHeight: 1080), .zero)

        // PeakDetector on software 10-bit PQ AVFrame: 500-nit frame with 1 isolated 10,000-nit hot pixel -> 99.5th percentile rejects spike.
        let detector = PeakDetector()
        let midFrame = try makePQRampFrame(nitsValues: Array(repeating: 500.0, count: 16))
        // Inject 1 isolated 10,000-nit hot pixel (out of 64*8=512 pixels = 0.2% < 0.5%).
        if let raw = midFrame.frame?.ptr, let yBase = raw.pointee.data_ptr(0) {
            yBase.withMemoryRebound(to: UInt16.self, capacity: 1) { $0[0] = 940 }
        }
        let m1 = try XCTUnwrap(detector.measure(midFrame))
        XCTAssertEqual(m1.peakNits, 500.0, accuracy: 40.0, "Single hot pixel should be rejected by 99.5th percentile")

        // Scene cut to a bright 4000-nit frame: must jump immediately without 8-second IIR lag!
        let brightFrame = try makePQRampFrame(nitsValues: Array(repeating: 4000.0, count: 16))
        let m2 = try XCTUnwrap(detector.measure(brightFrame))
        XCTAssertGreaterThan(m2.peakNits, 3200.0, "Scene cut must immediately snap peak instead of sluggishly smoothing")
        XCTAssertGreaterThan(m2.avgPQ, m1.avgPQ + 0.15)
    }

    func testSubtitleOverlayPrepareIfChangedAvoidsIdleRedraws() {
        let overlay = SubtitleOverlay()
        let viewport = CGSize(width: 1920, height: 1080)
        let rect = CGRect(origin: .zero, size: viewport)
        // Empty track never requests redraws on idle frames.
        XCTAssertFalse(overlay.prepareIfChanged(at: 1.0, viewport: viewport, videoRect: rect))
        XCTAssertFalse(overlay.prepareIfChanged(at: 1.016, viewport: viewport, videoRect: rect))
        XCTAssertFalse(overlay.prepareIfChanged(at: 2.0, viewport: viewport, videoRect: rect))
    }

    // MARK: - Audio: Passthrough Preservation, High-Rate Decimation, Channel Labels, ReplayGain, Downmix Clipping Protection

    func testAudioPassthroughPreservationRateClampChannelLabelsAndReplayGain() throws {
        // 1. Downmix-only parameters must NOT disable compressed Atmos passthrough (requiresPCM remains false).
        var settings = AudioProcessingSettings()
        XCTAssertFalse(settings.requiresPCM)
        settings.lfeMixLevel = 0.7071
        settings.centerMixLevel = 0.5
        settings.surroundMixLevel = 0.5
        settings.normalizeDownmix = true
        XCTAssertFalse(settings.requiresPCM)
        settings.nightMode = true
        XCTAssertTrue(settings.requiresPCM)

        // 2. Sample rate clamping (>384 kHz DSD256/512 integer halving)
        XCTAssertEqual(AudioDecoder.clampOutputSampleRate(48000), 48000)
        XCTAssertEqual(AudioDecoder.clampOutputSampleRate(192000), 192000)
        XCTAssertEqual(AudioDecoder.clampOutputSampleRate(384000), 384000)
        XCTAssertEqual(AudioDecoder.clampOutputSampleRate(705600), 352800)
        XCTAssertEqual(AudioDecoder.clampOutputSampleRate(768000), 384000)

        // 3. Extended height/wide/LFE2 channel layout mapping (no discrete fallback)
        var layout = AVChannelLayout()
        XCTAssertGreaterThanOrEqual(av_channel_layout_from_string(&layout, "FL+FR+FC+LFE+BL+BR+SL+SR+TFL+TFR+TBL+TBR"), 0)
        defer { av_channel_layout_uninit(&layout) }
        let labels = AudioChannelMapping.labels(for: layout)
        XCTAssertEqual(labels.count, 12)
        XCTAssertEqual(labels[8], kAudioChannelLabel_VerticalHeightLeft)
        XCTAssertEqual(labels[9], kAudioChannelLabel_VerticalHeightRight)
        XCTAssertEqual(labels[10], kAudioChannelLabel_TopBackLeft)
        XCTAssertEqual(labels[11], kAudioChannelLabel_TopBackRight)

        // 4. ReplayGain attenuation (-6 dB ≈ 0.5x) and positive boost protection (+12 dB clamped <= 1.0)
        let processor = PCMProcessor()
        let tone = (0..<4800).flatMap { i -> [Float] in
            let s = 0.5 * sin(2 * Float.pi * 440 * Float(i) / 48000)
            return [s, s]
        }
        let inputData = tone.withUnsafeBytes { Data($0) }
        let rgSettings = AudioProcessingSettings()
        let attenOut = try processor.process(inputData, rate: 48000, channels: 2, pts: 0, settings: rgSettings, replayGainDB: -6.0) + processor.finish()
        let attenSamples = attenOut.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        let attenPeak = attenSamples.map(abs).max() ?? 0
        XCTAssertEqual(attenPeak, 0.25, accuracy: 0.03, "-6 dB ReplayGain should halve amplitude")

        let boostOut = try processor.process(inputData, rate: 48000, channels: 2, pts: 0, settings: rgSettings, replayGainDB: 12.0) + processor.finish()
        let boostSamples = boostOut.flatMap { $0.0.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) } }
        let boostPeak = boostSamples.map(abs).max() ?? 0
        XCTAssertLessThanOrEqual(boostPeak, 1.0, "+12 dB ReplayGain must engage soft limiter to avoid clipping")
        XCTAssertGreaterThan(boostPeak, 0.85)
    }

    func testMultichannelDownmixClippingProtection() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ff-downmix-\(UUID().uuidString).flac")
        defer { try? FileManager.default.removeItem(at: tmp) }
        // Generate a hot 5.1 clip (lavfi sine default peak = 0.125; volume=6 -> 0.75/ch; unnormalized stereo sum = 0.75*(1+0.707+0.707) = 1.81 -> severe clipping!)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        proc.standardInput = FileHandle.nullDevice
        proc.arguments = [
            "-nostdin", "-y", "-v", "error",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=0.6",
            "-filter_complex", "[0:a]volume=6.0,asplit=6[c0][c1][c2][c3][c4][c5];[c0][c1][c2][c3][c4][c5]join=inputs=6:channel_layout=5.1:map=0.0-FL|1.0-FR|2.0-FC|3.0-LFE|4.0-BL|5.0-BR",
            "-c:a", "flac", tmp.path
        ]
        try proc.run(); proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw XCTSkip("ffmpeg unavailable") }

        final class TapStats: @unchecked Sendable {
            let lock = NSLock()
            var peak: Float = 0
            var sampleCount = 0
            func record(_ frame: AudioFrame) {
                let vals = frame.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let fp = vals.map(abs).max() ?? 0
                lock.lock(); peak = max(peak, fp); sampleCount += vals.count; lock.unlock()
            }
            func snapshot() -> (Float, Int) { lock.lock(); defer { lock.unlock() }; return (peak, sampleCount) }
        }

        for normalizeDownmix in [true, false] {
            let engine = PlayerEngine(); defer { engine.close() }
            engine.setAudioOutputMode(.stereoPCM)
            var s = AudioProcessingSettings()
            s.normalizeDownmix = normalizeDownmix
            s.limiter = true
            engine.setAudioProcessing(s)
            let stats = TapStats()
            engine.setMuted(true)
            engine.setVolume(0)
            engine.setAudioPCMTap { stats.record($0) }
            var req = PlayerEngine.OpenRequest(url: tmp.path)
            req.autoplay = true
            try engine.open(req)
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                engine.tick()
                if engine.state == .ended || stats.snapshot().1 >= 24000 { break }
                usleep(10_000)
            }
            engine.setAudioPCMTap(nil)
            engine.close()
            let (finalPeak, finalSamples) = stats.snapshot()
            XCTAssertGreaterThan(finalSamples, 4000, "No stereo downmix PCM received (normalize=\(normalizeDownmix))")
            XCTAssertLessThanOrEqual(finalPeak, 1.0, "5.1 -> 2.0 downmix (normalize=\(normalizeDownmix)) clipped at \(finalPeak)")
            XCTAssertGreaterThan(finalPeak, 0.5)
        }
    }

    // MARK: - Codex Audit Regression Vectors (P1/P2/P3 Counterexamples)

    func testSplineContinuityAcrossSourceEqualsDisplayBoundary() throws {
        let stops: [Double] = [0, 50, 200, 500, 1000]
        let frame = try makePQRampFrame(nitsValues: stops)
        // Override mastering peak to exactly 1000 nits
        var c = frame.color
        c.mastering = MasteringDisplay(minLuminance: 0.005, maxLuminance: 1000)
        let f1000 = VideoFrame(frame: frame.frame!.clone(), pts: 0, duration: 1 / 24, serial: 0, streamColor: c)

        let off = OffscreenRenderer()
        off.renderer.settings.toneMapping = .spline
        // S=1000, D=999.999 vs D=1000 vs D=990: 200-nit gray MUST NOT jump to 319 nit!
        let imgExact = try off.render(f1000, display: DisplayCapabilities(headroom: 1000.0 / 203.0, edrAllowed: true, gamut: .p3))
        let imgJustBelow = try off.render(f1000, display: DisplayCapabilities(headroom: 999.999 / 203.0, edrAllowed: true, gamut: .p3))
        let imgNear = try off.render(f1000, display: DisplayCapabilities(headroom: 990.0 / 203.0, edrAllowed: true, gamut: .p3))

        let gExact = try readFloat16Gray(imgExact, x: 2 * 4 + 2, y: 4) * 203.0
        let gBelow = try readFloat16Gray(imgJustBelow, x: 2 * 4 + 2, y: 4) * 203.0
        let gNear = try readFloat16Gray(imgNear, x: 2 * 4 + 2, y: 4) * 203.0
        XCTAssertEqual(gExact, 200.0, accuracy: 8.0)
        XCTAssertEqual(gBelow, gExact, accuracy: 2.0, "Spline jumped across D -> S- boundary")
        XCTAssertEqual(gNear, gExact, accuracy: 8.0, "Spline drifted sharply near D -> S-")
    }

    func testHDR10PlusIntermediateDisplayPeakAndMultiWindowCenter() throws {
        // 1. Intermediate display (600 nits) between targeted (400 nits) and source peak (1000 nits):
        //    1000-nit white MUST reach 600 nits (not dipped to 478 nits!) and 600..1000 nits must not flat-top.
        var raw = AVDynamicHDRPlus()
        raw.num_windows = 1
        raw.targeted_system_display_maximum_luminance = AVRational(num: 400, den: 1)
        raw.params.0.tone_mapping_flag = 1
        raw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        raw.params.0.knee_point_x = AVRational(num: 3, den: 10)
        raw.params.0.knee_point_y = AVRational(num: 5, den: 10)
        raw.params.0.num_bezier_curve_anchors = 3
        raw.params.0.bezier_curve_anchors.0 = AVRational(num: 65, den: 100)
        raw.params.0.bezier_curve_anchors.1 = AVRational(num: 80, den: 100)
        raw.params.0.bezier_curve_anchors.2 = AVRational(num: 92, den: 100)

        let frame = try makePQRampFrame(nitsValues: [0, 300, 600, 800, 1000], hdr10PlusRaw: raw)
        let off = OffscreenRenderer()
        let img600 = try off.render(frame, display: DisplayCapabilities(headroom: 600.0 / 203.0, edrAllowed: true, gamut: .p3))
        let n600 = try readFloat16Gray(img600, x: 2 * 4 + 2, y: 4) * 203.0
        let n800 = try readFloat16Gray(img600, x: 3 * 4 + 2, y: 4) * 203.0
        let n1000 = try readFloat16Gray(img600, x: 4 * 4 + 2, y: 4) * 203.0
        XCTAssertEqual(n1000, 600.0, accuracy: 20.0, "HDR10+ peak dipped below display peak at 600 nits")
        XCTAssertGreaterThan(n800, n600 + 5.0, "HDR10+ flattened 600..800 nits")
        XCTAssertGreaterThan(n1000, n800 + 5.0, "HDR10+ flattened 800..1000 nits")

        // 2. Multi-window weighted-average: at center of local window (w1 == 1), output must equal 100% local window (not 50% global!).
        var mw = AVDynamicHDRPlus()
        mw.num_windows = 2
        mw.params.0.tone_mapping_flag = 1
        mw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        mw.params.0.knee_point_x = AVRational(num: 8, den: 10); mw.params.0.knee_point_y = AVRational(num: 1, den: 10)
        mw.params.0.num_bezier_curve_anchors = 1; mw.params.0.bezier_curve_anchors.0 = AVRational(num: 15, den: 100)
        mw.params.0.window_upper_left_corner_x = AVRational(num: 0, den: 1); mw.params.0.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        mw.params.0.window_lower_right_corner_x = AVRational(num: 1, den: 1); mw.params.0.window_lower_right_corner_y = AVRational(num: 1, den: 1)

        mw.params.1.tone_mapping_flag = 1
        mw.params.1.overlap_process_option = AV_HDR_PLUS_OVERLAP_PROCESS_WEIGHTED_AVERAGING
        mw.params.1.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        mw.params.1.knee_point_x = AVRational(num: 2, den: 10); mw.params.1.knee_point_y = AVRational(num: 9, den: 10)
        mw.params.1.num_bezier_curve_anchors = 1; mw.params.1.bezier_curve_anchors.0 = AVRational(num: 95, den: 100)
        mw.params.1.window_upper_left_corner_x = AVRational(num: 0, den: 1); mw.params.1.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        mw.params.1.window_lower_right_corner_x = AVRational(num: 1, den: 1); mw.params.1.window_lower_right_corner_y = AVRational(num: 1, den: 1)

        // Compare full-frame local window against single-window equivalent using same curve as window 1
        var singleLocal = AVDynamicHDRPlus()
        singleLocal.num_windows = 1
        singleLocal.params.0 = mw.params.1
        let fMW = try makePQRampFrame(nitsValues: Array(repeating: 400.0, count: 8), hdr10PlusRaw: mw)
        let fSingle = try makePQRampFrame(nitsValues: Array(repeating: 400.0, count: 8), hdr10PlusRaw: singleLocal)
        let imgMW = try off.render(fMW, display: DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .srgb))
        let imgSingle = try off.render(fSingle, display: DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .srgb))
        let centerMW = try readFloat16Gray(imgMW, x: 16, y: 4)
        let centerSingle = try readFloat16Gray(imgSingle, x: 16, y: 4)
        XCTAssertEqual(centerMW, centerSingle, accuracy: 0.02, "Weighted-average local window center must not be diluted 50% by global curve")
    }

    func testDolbyVisionOfficialL8PresetTableAndCinemaExclusion() throws {
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 1)?.peakNits, 100)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 1)?.primaries, .bt709)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 27)?.peakNits, 600)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 27)?.primaries, .p3)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 48)?.peakNits, 1000)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 48)?.primaries, .p3)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 37)?.peakNits, 2000)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 42)?.peakNits, 108)
        XCTAssertEqual(DoviTrimPass.presetTarget(forDisplayIndex: 42)?.isCinema, true)
        XCTAssertNil(DoviTrimPass.presetTarget(forDisplayIndex: 99))

        // Parser skips cinema preset 42 and unknown index 99, while mapping index 1 -> 100 nits BT.709 and 48 -> 1000 nits P3.
        let idCurve: [String: Any] = ["pivots": [0, 1023], "mapping_idc": "Polynomial", "poly_coef_int": [[0, 1, 0]], "poly_coef": [[0, 0, 0]]]
        let json: [String: Any] = [
            "header": ["coefficient_data_type": 0, "coefficient_log2_denom": 10, "bl_bit_depth_minus8": 2, "disable_residual_flag": true],
            "rpu_data_mapping": ["mapping_color_space": 0, "curves": [idCurve, idCurve, idCurve]],
            "vdr_dm_data": [
                "source_max_pq": 3696, "source_min_pq": 62,
                "ycc_to_rgb_coef0": 8192, "ycc_to_rgb_coef4": 8192, "ycc_to_rgb_coef8": 8192,
                "rgb_to_lms_coef0": 16384, "rgb_to_lms_coef4": 16384, "rgb_to_lms_coef8": 16384,
                "cmv40_metadata": ["ext_metadata_blocks": [
                    ["Level8": ["target_display_index": 1, "trim_slope": 2560, "trim_offset": 2048, "trim_power": 2048, "trim_chroma_weight": 2048, "trim_saturation_gain": 2048, "ms_weight": 2048, "target_mid_contrast": 2048, "clip_trim": 2048]],
                    ["Level8": ["target_display_index": 42, "trim_slope": 3072, "trim_offset": 2048, "trim_power": 2048, "trim_chroma_weight": 2048, "trim_saturation_gain": 2048, "ms_weight": 2048, "target_mid_contrast": 2048, "clip_trim": 2048]],
                    ["Level8": ["target_display_index": 48, "trim_slope": 2100, "trim_offset": 2048, "trim_power": 2048, "trim_chroma_weight": 2048, "trim_saturation_gain": 2048, "ms_weight": 2048, "target_mid_contrast": 2048, "clip_trim": 2048]],
                    ["Level8": ["target_display_index": 99, "trim_slope": 3072, "trim_offset": 2048, "trim_power": 2048, "trim_chroma_weight": 2048, "trim_saturation_gain": 2048, "ms_weight": 2048, "target_mid_contrast": 2048, "clip_trim": 2048]],
                ]]
            ]
        ]
        let parsed = try DolbyRPUParser.parameters(json)
        XCTAssertEqual(parsed.trims.count, 2)
        XCTAssertEqual(parsed.trims[0].targetPeakNits, 100, accuracy: 0.1)
        XCTAssertEqual(parsed.trims[0].targetPrimaries, .bt709)
        XCTAssertEqual(parsed.trims[1].targetPeakNits, 1000, accuracy: 0.1)
        XCTAssertEqual(parsed.trims[1].targetPrimaries, .p3)
    }

    func testLinearTransferLimitedRGBFloatRGBAndBT2020CL() throws {
        let off = OffscreenRenderer(); off.renderer.settings.dithering = false

        // 1. Linear SDR gray 0.5 -> sRGB ~0.735 (187/255), NOT 128!
        do {
            let f = Frame()
            f.ptr.pointee.width = 16; f.ptr.pointee.height = 16
            f.ptr.pointee.format = AV_PIX_FMT_GBRPF32LE.rawValue
            f.ptr.pointee.colorspace = AVCOL_SPC_RGB
            f.ptr.pointee.color_trc = AVCOL_TRC_LINEAR
            f.ptr.pointee.color_range = AVCOL_RANGE_JPEG
            XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
            for p in 0..<3 {
                let base = try XCTUnwrap(f.ptr.pointee.data_ptr(p))
                let ls = Int(f.ptr.pointee.linesize_at(p))
                for y in 0..<16 {
                    let row = base.advanced(by: y * ls).withMemoryRebound(to: Float.self, capacity: 16) { $0 }
                    for x in 0..<16 { row[x] = 0.5 }
                }
            }
            let c = ColorInfo(primaries: .bt709, transfer: .linear, matrix: .rgb, primariesExplicit: true, rangeExplicit: true, fullRange: true, bitDepth: 32)
            let img = try off.render(VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c))
            let px = try sampleSRGB(img, x: 8, y: 8)
            XCTAssertEqual(px.r, 187, accuracy: 3, "Linear 0.5 + GBRPF32LE must render to sRGB ~187/255")
            XCTAssertEqual(px.g, 187, accuracy: 3)
            XCTAssertEqual(px.b, 187, accuracy: 3)
        }

        // 2. Limited-range packed RGB24 (16..235) must preserve limited range (16 -> 0, 235 -> 255).
        do {
            let f = Frame()
            f.ptr.pointee.width = 16; f.ptr.pointee.height = 16
            f.ptr.pointee.format = AV_PIX_FMT_RGB24.rawValue
            f.ptr.pointee.colorspace = AVCOL_SPC_RGB
            f.ptr.pointee.color_range = AVCOL_RANGE_MPEG
            XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
            let base = try XCTUnwrap(f.ptr.pointee.data_ptr(0))
            let ls = Int(f.ptr.pointee.linesize_at(0))
            for y in 0..<16 {
                for x in 0..<16 {
                    let p = base.advanced(by: y * ls + x * 3)
                    let v: UInt8 = x < 8 ? 16 : 235
                    p[0] = v; p[1] = v; p[2] = v
                }
            }
            let c = ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .rgb, rangeExplicit: true, fullRange: false, bitDepth: 8)
            let img = try off.render(VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c))
            let blk = try sampleSRGB(img, x: 4, y: 8)
            let wht = try sampleSRGB(img, x: 12, y: 8)
            XCTAssertLessThanOrEqual(blk.r, 2, "Limited-range RGB24 black (16) should map to 0")
            XCTAssertGreaterThanOrEqual(wht.r, 253, "Limited-range RGB24 white (235) should map to 255")
        }

        // 3. BT.2020 Constant Luminance (.bt2020c) uses dedicated CL decode (Cb = -0.25 -> B'-Yc' = -0.4851 vs NCL -0.47035).
        do {
            let f = Frame()
            f.ptr.pointee.width = 16; f.ptr.pointee.height = 16
            f.ptr.pointee.format = AV_PIX_FMT_YUV444P.rawValue
            f.ptr.pointee.colorspace = AVCOL_SPC_BT2020_CL
            f.ptr.pointee.color_primaries = AVCOL_PRI_BT2020
            f.ptr.pointee.color_range = AVCOL_RANGE_JPEG
            XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
            for p in 0..<3 {
                let base = try XCTUnwrap(f.ptr.pointee.data_ptr(p))
                let ls = Int(f.ptr.pointee.linesize_at(p))
                let val: UInt8 = p == 0 ? 180 : (p == 1 ? 64 : 128) // Yc'≈0.706, Cbc'≈-0.25, Crc'=0
                for y in 0..<16 { base.advanced(by: y * ls).initialize(repeating: val, count: 16) }
            }
            let cCL = ColorInfo(primaries: .bt2020, transfer: .sdr, matrix: .bt2020c, primariesExplicit: true, rangeExplicit: true, fullRange: true, bitDepth: 8)
            let cNCL = ColorInfo(primaries: .bt2020, transfer: .sdr, matrix: .bt2020nc, primariesExplicit: true, rangeExplicit: true, fullRange: true, bitDepth: 8)
            let fNCL = f.clone()
            fNCL.ptr.pointee.colorspace = AVCOL_SPC_BT2020_NCL
            let imgCL = try off.render(VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: cCL))
            let imgNCL = try off.render(VideoFrame(frame: fNCL, pts: 0, duration: 1 / 24, serial: 0, streamColor: cNCL))
            // Read native BGRA8 BT.2020 output directly (avoids sRGB gamut clipping on wide-gamut yellow):
            // at Yc'=180/255, Cbc'≈-0.25, CL uses -0.4851 (~56/255) while NCL uses -0.47035 (~60/255).
            let rawCL = try XCTUnwrap(imgCL.dataProvider?.data as Data?)
            let rawNCL = try XCTUnwrap(imgNCL.dataProvider?.data as Data?)
            let offPx = 8 * imgCL.bytesPerRow + 8 * 4
            let bCL = Int(rawCL[offPx])       // B channel in BGRA8
            let bNCL = Int(rawNCL[offPx])
            XCTAssertGreaterThan(bCL, 40)
            XCTAssertGreaterThan(bNCL, bCL + 2, "BT.2020 CL (B'=\(bCL)) must decode lower B' than BT.2020 NCL (B'=\(bNCL))")
        }
    }

    func testOddWidthChromaSitingPeakCachingAndSubtitleRevision() throws {
        // Odd width W=5, chroma C=3, left-sited: luma cols 0,2,4 must map to chroma centers 0.5/3, 1.5/3, 2.5/3!
        let xf = VideoRenderer.chromaUVTransform(location: .left, matrix: .bt709, fullRange: false,
                                                 lumaWidth: 5, lumaHeight: 4, chromaWidth: 3, chromaHeight: 2)
        for (lumaCol, expectedChromaCol) in [(0, 0.0), (2, 1.0), (4, 2.0)] {
            let u = (Float(lumaCol) + 0.5) / 5.0
            let uc = u * xf.z + xf.x
            let chromaIdx = uc * 3.0 - 0.5
            XCTAssertEqual(Double(chromaIdx), expectedChromaCol, accuracy: 1e-5, "Odd-width chroma siting mismatch at col \(lumaCol)")
        }

        // PeakDetector deduplication: repeated calls on same VideoFrame return exact cached result.
        let detector = PeakDetector()
        let f1 = try makePQRampFrame(nitsValues: Array(repeating: 1000.0, count: 8))
        let f2 = try makePQRampFrame(nitsValues: Array(repeating: 500.0, count: 8))
        _ = detector.measure(f1)
        let first = try XCTUnwrap(detector.measure(f2))
        let second = try XCTUnwrap(detector.measure(f2))
        XCTAssertEqual(first, second, "Repeated measure() on the same frame must not re-advance IIR smoothing")

        // SubtitleOverlay revision: skipped draw (no markPresented) keeps returning true until committed!
        let overlay = SubtitleOverlay()
        let vp = CGSize(width: 1920, height: 1080), rect = CGRect(origin: .zero, size: vp)
        overlay.visible = false // sets stateDirty = true
        XCTAssertTrue(overlay.prepareIfChanged(at: 1.0, viewport: vp, videoRect: rect))
        // Simulate nextDrawable() == nil (markPresented NOT called): next tick must still demand redraw!
        XCTAssertTrue(overlay.prepareIfChanged(at: 1.016, viewport: vp, videoRect: rect))
        overlay.markPresented()
        XCTAssertFalse(overlay.prepareIfChanged(at: 1.033, viewport: vp, videoRect: rect))
    }

    func testEAC3VariablePacketParsingCoreMediaDurationReplayGainPeakAnd512Labels() throws {
        // 1. Synthesize E-AC-3 syncframe headers for 1/2/3/6 blocks (256/512/768/1536 samples) + dependent Atmos substream (strmtyp=1).
        func makeEAC3Frame(strmtyp: UInt8, fscod: UInt8, numblkscod: UInt8, frmsizWords: Int = 8) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: (frmsizWords + 1) * 2)
            bytes[0] = 0x0B; bytes[1] = 0x77
            bytes[2] = ((strmtyp & 0x03) << 6) | UInt8((frmsizWords >> 8) & 0x07)
            bytes[3] = UInt8(frmsizWords & 0xFF)
            bytes[4] = ((fscod & 0x03) << 6) | ((numblkscod & 0x03) << 4)
            bytes[5] = 16 << 3 // bsid = 16 (E-AC-3)
            return bytes
        }
        for (code, expected): (UInt8, UInt32) in [(0, 256), (1, 512), (2, 768), (3, 1536)] {
            var pkt = makeEAC3Frame(strmtyp: 0, fscod: 0, numblkscod: code)
            // Append a dependent Atmos JOC substream (strmtyp=1) — must NOT double-count samples!
            pkt += makeEAC3Frame(strmtyp: 1, fscod: 0, numblkscod: code)
            let got = pkt.withUnsafeBufferPointer { PassthroughAudio.parseEAC3PacketFrameCount($0.baseAddress!, length: $0.count) }
            XCTAssertEqual(got, expected, "E-AC-3 numblkscod=\(code) + dependent substream should parse to \(expected) samples")
        }

        // 2. Verify Core Media honors 256-sample E-AC-3 duration when ASBD mFramesPerPacket == 0.
        var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatEnhancedAC3, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
                                               mChannelsPerFrame: 6, mBitsPerChannel: 0, mReserved: 0)
        var fd: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                                      magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd), noErr)
        var block: CMBlockBuffer?
        let pktBytes = makeEAC3Frame(strmtyp: 0, fscod: 0, numblkscod: 0)
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: pktBytes.count, blockAllocator: nil,
                                                          customBlockSource: nil, offsetToData: 0, dataLength: pktBytes.count, flags: 0, blockBufferOut: &block), noErr)
        var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 256, mDataByteSize: UInt32(pktBytes.count))
        var sb: CMSampleBuffer?
        XCTAssertEqual(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: try XCTUnwrap(block), formatDescription: try XCTUnwrap(fd), sampleCount: 1,
                                                                            presentationTimeStamp: CMTime(value: 0, timescale: 48000),
                                                                            packetDescriptions: &desc, sampleBufferOut: &sb), noErr)
        let durSec = CMSampleBufferGetDuration(try XCTUnwrap(sb)).seconds
        XCTAssertEqual(durSec, 256.0 / 48000.0, accuracy: 1e-6, "Core Media must report 256/48000s (5.33ms), not 32ms")

        // 3. Peak-safe ReplayGain capping: +6 dB with peak=0.9 caps at -20*log10(0.9) ≈ +0.915 dB so output never clips!
        let rg = AudioReplayGainInfo(trackGainDB: 6.0, albumGainDB: -4.0, trackPeak: 0.9, albumPeak: 0.8)
        XCTAssertEqual(rg.effectiveGainDB(for: .track), -20.0 * log10(0.9), accuracy: 1e-4)
        XCTAssertEqual(rg.effectiveGainDB(for: .album), -4.0, accuracy: 1e-4)

        // 4. 5.1.2 (8 channels, NO side surround) maps BL/BR to LeftSurround/RightSurround, NOT RearSurround!
        var layout512 = AVChannelLayout()
        XCTAssertGreaterThanOrEqual(av_channel_layout_from_string(&layout512, "FL+FR+FC+LFE+BL+BR+TFL+TFR"), 0)
        defer { av_channel_layout_uninit(&layout512) }
        let labels512 = AudioChannelMapping.labels(for: layout512)
        XCTAssertEqual(labels512[4], kAudioChannelLabel_LeftSurround)
        XCTAssertEqual(labels512[5], kAudioChannelLabel_RightSurround)
        XCTAssertEqual(labels512[6], kAudioChannelLabel_VerticalHeightLeft)
        XCTAssertEqual(labels512[7], kAudioChannelLabel_VerticalHeightRight)
    }

    // MARK: - Apple Native EDR (CAEDRMetadata), SDR-Laptop Dark-Scene Adaptation, Black-Anchored HDR EQ & DV Trim Domain

    private func renderFloat16Direct(_ frame: VideoFrame, renderer: VideoRenderer, target: OutputConfig, display: DisplayCapabilities) throws -> [Float] {
        let ctx = MetalContext.shared
        let w = frame.width, h = frame.height
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]; td.storageMode = .shared
        let tex = try XCTUnwrap(ctx.device.makeTexture(descriptor: td))
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = tex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rp.colorAttachments[0].storeAction = .store
        let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let enc = try XCTUnwrap(cb.makeRenderCommandEncoder(descriptor: rp))
        let keep = try renderer.encode(frame, encoder: enc, target: target, display: display, rect: SIMD4(-1, -1, 1, 1))
        enc.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        _ = keep
        var raw = [Float16](repeating: 0, count: w * h * 4)
        tex.getBytes(&raw, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        return raw.map(Float.init)
    }

    func testAppleEDROutputConfigAndUnTonemappedLinearNits() throws {
        // P3-1: Verify exact Swift/MSL Uniforms & DoviHDR10ExtUniforms struct layouts.
        XCTAssertEqual(MemoryLayout<VideoRenderer.Uniforms>.alignment, 16)
        XCTAssertEqual(MemoryLayout<VideoRenderer.Uniforms>.stride, 352)
        XCTAssertEqual(MemoryLayout<VideoRenderer.DoviHDR10ExtUniforms>.alignment, 16)
        XCTAssertEqual(MemoryLayout<VideoRenderer.DoviHDR10ExtUniforms>.stride, 416)

        let renderer = VideoRenderer()
        renderer.settings.toneMapping = .appleEDR
        renderer.settings.hdrDisplayAdaptation = .balanced

        var hdr = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, primariesExplicit: true, fullRange: false, bitDepth: 10)
        hdr.mastering = MasteringDisplay(minLuminance: 0.005, maxLuminance: 4000)
        hdr.contentLight = ContentLightLevel(maxCLL: 1200, maxFALL: 150)

        let mba = DisplayCapabilities(headroom: 1.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 0, potentialHeadroom: 2.0)
        let cfgLive = renderer.outputConfig(for: hdr, display: mba, supportsSystemEDRMetadata: true)
        XCTAssertEqual(cfgLive.pixelFormat, .rgba16Float)
        XCTAssertEqual(cfgLive.colorSpaceName, CGColorSpace.extendedLinearITUR_2020 as String)
        XCTAssertTrue(cfgLive.wantsEDR)
        // P1-1: Mastering display luminance (4000) and CLLI (1200/150) are preserved separately without conflating them.
        XCTAssertEqual(cfgLive.edrMetadata, .hdr10(minLuminance: 0.005, maxLuminance: 4000, maxCLL: 1200, maxFALL: 150, opticalOutputScale: 100.0))

        // P1-2: Reference displays (`referenceHeadroom > 0`, including 1.0 and 10.0) ALWAYS disable system CAEDRMetadata.
        let ref1 = DisplayCapabilities(headroom: 2.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 1.0, potentialHeadroom: 2.0)
        let ref10 = DisplayCapabilities(headroom: 16.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 10.0, potentialHeadroom: 16.0)
        XCTAssertNil(renderer.outputConfig(for: hdr, display: ref1, supportsSystemEDRMetadata: true).edrMetadata)
        XCTAssertNil(renderer.outputConfig(for: hdr, display: ref10, supportsSystemEDRMetadata: true).edrMetadata)

        // Offscreen (supportsSystemEDRMetadata = false) and pure SDR monitors (edrAllowed = false) must NOT attach edrMetadata.
        XCTAssertNil(renderer.outputConfig(for: hdr, display: mba, supportsSystemEDRMetadata: false).edrMetadata)
        let pureSDR = DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .srgb, potentialHeadroom: 1.0)
        XCTAssertNil(renderer.outputConfig(for: hdr, display: pureSDR, supportsSystemEDRMetadata: true).edrMetadata)

        // P1-1: Even when mastering metadata is 1000 nits, Apple EDR must NOT pre-clip 1200 or 4000 nit signals before WindowServer!
        var hdr1000 = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, primariesExplicit: true, fullRange: false, bitDepth: 10)
        hdr1000.mastering = MasteringDisplay(minLuminance: 0.005, maxLuminance: 1000)
        let cfg1000 = renderer.outputConfig(for: hdr1000, display: mba, supportsSystemEDRMetadata: true)
        let stops: [Double] = [0, 10, 100, 1200, 4000]
        let frame = try makePQRampFrame(nitsValues: stops)
        let raw = try renderFloat16Direct(frame, renderer: renderer, target: cfg1000, display: mba)
        let w = frame.width
        func green(_ idx: Int) -> Float { raw[(4 * w + idx * 4 + 2) * 4 + 1] }
        XCTAssertLessThan(green(0), 0.001)
        XCTAssertEqual(green(1), 0.10, accuracy: 0.015)
        XCTAssertEqual(green(2), 1.00, accuracy: 0.04)
        XCTAssertEqual(green(3), 12.0, accuracy: 0.45, "1200 nits must NOT be pre-clipped to 10.0 on 1000-nit mastering")
        XCTAssertEqual(green(4), 40.0, accuracy: 1.2, "4000 nits must remain distinct from 1200 nits into WindowServer")

        // P1-4: Plain HLG uses CAEDRMetadata.hlg and outputs exact Apple 0...12 scene-linear values (0.5->1.0, 0.75->3.1796, 1.0->12.0).
        let hlgColor = ColorInfo(primaries: .bt2020, transfer: .hlg, matrix: .bt2020nc, primariesExplicit: true, fullRange: false, bitDepth: 10)
        let cfgHLG = renderer.outputConfig(for: hlgColor, display: mba, supportsSystemEDRMetadata: true)
        XCTAssertEqual(cfgHLG.edrMetadata, .hlg)
        let fHLG = Frame()
        fHLG.ptr.pointee.width = 16; fHLG.ptr.pointee.height = 8
        fHLG.ptr.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue
        fHLG.ptr.pointee.colorspace = AVCOL_SPC_BT2020_NCL
        fHLG.ptr.pointee.color_primaries = AVCOL_PRI_BT2020
        fHLG.ptr.pointee.color_trc = AVCOL_TRC_ARIB_STD_B67
        fHLG.ptr.pointee.color_range = AVCOL_RANGE_MPEG
        XCTAssertEqual(av_frame_get_buffer(fHLG.ptr, 0), 0)
        let hlgStops: [Double] = [0.0, 0.5, 0.75, 1.0]
        let yBase = try XCTUnwrap(fHLG.ptr.pointee.data_ptr(0))
        let uBase = try XCTUnwrap(fHLG.ptr.pointee.data_ptr(1))
        let vBase = try XCTUnwrap(fHLG.ptr.pointee.data_ptr(2))
        for y in 0..<8 {
            let row = yBase.advanced(by: y * Int(fHLG.ptr.pointee.linesize_at(0))).withMemoryRebound(to: UInt16.self, capacity: 16) { $0 }
            for (idx, e) in hlgStops.enumerated() {
                let code = UInt16((64.0 + e * 876.0).rounded())
                for dx in 0..<4 { row[idx * 4 + dx] = code }
            }
        }
        for y in 0..<4 {
            let uRow = uBase.advanced(by: y * Int(fHLG.ptr.pointee.linesize_at(1))).withMemoryRebound(to: UInt16.self, capacity: 8) { $0 }
            let vRow = vBase.advanced(by: y * Int(fHLG.ptr.pointee.linesize_at(2))).withMemoryRebound(to: UInt16.self, capacity: 8) { $0 }
            for x in 0..<8 { uRow[x] = 512; vRow[x] = 512 }
        }
        let hlgFrame = VideoFrame(frame: fHLG, pts: 0, duration: 1 / 24, serial: 0, streamColor: hlgColor)
        let hlgRaw = try renderFloat16Direct(hlgFrame, renderer: renderer, target: cfgHLG, display: mba)
        func hlgG(_ idx: Int) -> Float { hlgRaw[(4 * 16 + idx * 4 + 2) * 4 + 1] }
        XCTAssertLessThan(hlgG(0), 0.002)
        XCTAssertEqual(hlgG(1), 1.0, accuracy: 0.04)
        XCTAssertEqual(hlgG(2), 3.1796, accuracy: 0.08)
        XCTAssertEqual(hlgG(3), 12.0, accuracy: 0.25)

        // P1-3: Active HDR10+ frame yields edrMetadata == nil so ST 2094-40 Bezier curves execute in self-contained Metal pass.
        var hpRaw = AVDynamicHDRPlus()
        hpRaw.num_windows = 1
        hpRaw.params.0.tone_mapping_flag = 1
        hpRaw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        hpRaw.params.0.knee_point_x = AVRational(num: 3, den: 10)
        hpRaw.params.0.knee_point_y = AVRational(num: 5, den: 10)
        let hpFrame = try makePQRampFrame(nitsValues: [0, 100, 600, 1000], hdr10PlusRaw: hpRaw)
        XCTAssertNil(renderer.outputConfig(for: hpFrame, display: mba, supportsSystemEDRMetadata: true).edrMetadata)

        // Explicit darkRoomBoost lifts dark shadows while keeping pure black 0 and highlights bounded <= 100.0 (10,000 nits).
        renderer.settings.hdrDisplayAdaptation = .darkRoomBoost
        let boosted = try renderFloat16Direct(frame, renderer: renderer, target: cfgLive, display: mba)
        func greenBoost(_ idx: Int) -> Float { boosted[(4 * w + idx * 4 + 2) * 4 + 1] }
        XCTAssertLessThan(greenBoost(0), 0.001, "Pure black must stay 0 under HDR darkRoomBoost")
        XCTAssertGreaterThan(greenBoost(1), green(1) * 1.6, "10-nit dark scene must lift clearly under darkRoomBoost")
        XCTAssertLessThanOrEqual(greenBoost(4), 100.1)
    }

    func testSDRLaptopHDRAdaptationReferenceModeYieldAndDarkPeakFloor() throws {
        var settings = RenderSettings()
        settings.hdrDisplayAdaptation = .balanced
        let mba = DisplayCapabilities(headroom: 1.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 0, potentialHeadroom: 2.0)
        let xdr = DisplayCapabilities(headroom: 4.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 0, potentialHeadroom: 16.0)
        let refMode = DisplayCapabilities(headroom: 10.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 10.0, potentialHeadroom: 16.0)

        XCTAssertEqual(settings.effectiveHDRWhiteNits(for: mba), 145.0, accuracy: 0.5)
        XCTAssertEqual(settings.effectiveHDRShadowLift(for: mba), 0.20, accuracy: 1e-4)
        XCTAssertEqual(settings.effectiveHDRWhiteNits(for: xdr), 203.0, accuracy: 0.5)
        XCTAssertEqual(settings.effectiveHDRShadowLift(for: xdr), 0.0, accuracy: 1e-4)

        // Reference Mode yields automatic darkRoomBoost back to calibrated 100-nit white with zero auto shadow lift.
        settings.hdrDisplayAdaptation = .darkRoomBoost
        XCTAssertEqual(settings.effectiveHDRWhiteNits(for: refMode), 100.0, accuracy: 1e-4)
        XCTAssertEqual(settings.effectiveHDRShadowLift(for: refMode), 0.0, accuracy: 1e-4)

        // P1-2: Reference headroom cap must still hold even when autoReferenceWhite is turned off!
        let offRefCap = OffscreenRenderer()
        offRefCap.renderer.settings.autoReferenceWhite = false
        let capFrame = try makePQRampFrame(nitsValues: [0, 100, 1000, 4000])
        let capDisplay = DisplayCapabilities(headroom: 16.0, edrAllowed: true, gamut: .p3, referenceHeadroom: 4.0, potentialHeadroom: 16.0)
        let capImg = try offRefCap.render(capFrame, display: capDisplay)
        let capPeak = try readFloat16Gray(capImg, x: 3 * 4 + 2, y: 4)
        XCTAssertLessThanOrEqual(capPeak, 4.05, "Reference Display headroom cap must remain enforced even if autoReferenceWhite is false")

        // PeakDetector honors lower floorNits (e.g. 145 nits) instead of clamping dark frames to 203 nits.
        let darkFrame = try makePQRampFrame(nitsValues: Array(repeating: 120.0, count: 16))
        let detector = PeakDetector()
        let m145 = try XCTUnwrap(detector.measure(darkFrame, hlgPeakNits: 1000, floorNits: 145.0))
        XCTAssertEqual(m145.peakNits, 145.0, accuracy: 2.0)
        let m100 = try XCTUnwrap(detector.measure(darkFrame, hlgPeakNits: 1000, floorNits: 100.0))
        XCTAssertEqual(m100.peakNits, 120.0, accuracy: 8.0)

        // Render dark 4000-nit HDR10 ramp on SDR display: balanced + spline + dynamic peak lifts 2/10-nit detail over static BT.2390 while keeping black=0.
        let stops: [Double] = [0, 2, 10, 30, 100, 400]
        let ramp = try makePQRampFrame(nitsValues: stops)
        let sdrDisplay = DisplayCapabilities(headroom: 1.0, edrAllowed: false, gamut: .p3, potentialHeadroom: 1.0)

        let offRef = OffscreenRenderer()
        offRef.renderer.settings.toneMapping = .bt2390
        offRef.renderer.settings.dynamicPeakDetection = false
        offRef.renderer.settings.hdrDisplayAdaptation = .reference
        let imgRef = try offRef.render(ramp, display: sdrDisplay)

        let offNew = OffscreenRenderer()
        offNew.renderer.settings.toneMapping = .spline
        offNew.renderer.settings.dynamicPeakDetection = true
        offNew.renderer.settings.hdrDisplayAdaptation = .balanced
        let imgNew = try offNew.render(ramp, display: sdrDisplay)

        let ref0 = try readFloat16Gray(imgRef, x: 2, y: 4)
        let new0 = try readFloat16Gray(imgNew, x: 2, y: 4)
        let ref2 = try readFloat16Gray(imgRef, x: 1 * 4 + 2, y: 4)
        let new2 = try readFloat16Gray(imgNew, x: 1 * 4 + 2, y: 4)
        let ref10 = try readFloat16Gray(imgRef, x: 2 * 4 + 2, y: 4)
        let new10 = try readFloat16Gray(imgNew, x: 2 * 4 + 2, y: 4)
        XCTAssertLessThan(ref0, 0.002)
        XCTAssertLessThan(new0, 0.002, "Balanced SDR-laptop adaptation must keep pure black anchored at 0")
        XCTAssertGreaterThan(new2, ref2 * 1.4, "2-nit shadow must become clearly more legible")
        XCTAssertGreaterThan(new10, ref10 * 1.3, "10-nit night face must become clearly more legible")
        var prev: Float = -1
        for idx in 0..<stops.count {
            let v = try readFloat16Gray(imgNew, x: idx * 4 + 2, y: 4)
            XCTAssertGreaterThan(v, prev, "Adapted curve must remain strictly monotonic")
            prev = v
        }
    }

    func testHDREqualizerBrightnessBlackAnchoredContrastIndependentAndNoPeakDip() throws {
        let stops: [Double] = [0, 10, 100, 400, 4000]
        let frame = try makePQRampFrame(nitsValues: stops)
        let display = DisplayCapabilities(headroom: 2.0, edrAllowed: true, gamut: .p3, potentialHeadroom: 2.0)

        let offBase = OffscreenRenderer()
        let imgBase = try offBase.render(frame, display: display)

        // P2-5: Positive brightness (+0.16 EV -> gain ~1.25x) must NEVER dip peak below headroom 2.0!
        let offBright = OffscreenRenderer()
        offBright.renderer.settings.equalizer.brightness = 0.25 // +0.5 EV (~1.414x)
        let imgBright = try offBright.render(frame, display: display)

        let b0 = try readFloat16Gray(imgBright, x: 2, y: 4)
        let base10 = try readFloat16Gray(imgBase, x: 1 * 4 + 2, y: 4)
        let bright10 = try readFloat16Gray(imgBright, x: 1 * 4 + 2, y: 4)
        let basePeak = try readFloat16Gray(imgBase, x: 4 * 4 + 2, y: 4)
        let brightPeak = try readFloat16Gray(imgBright, x: 4 * 4 + 2, y: 4)

        XCTAssertLessThan(b0, 0.001, "HDR brightness boost must keep pure black at 0 (no milky gray fog)")
        XCTAssertEqual(bright10 / max(base10, 1e-5), pow(2.0, 0.5), accuracy: 0.08)
        XCTAssertGreaterThanOrEqual(brightPeak, basePeak - 0.02, "Positive HDR exposure must not dip the peak highlight downward")
        XCTAssertLessThanOrEqual(brightPeak, 2.05)

        // P1-5: HDR contrast = 0.5 and 1.5 MUST keep pure black at 0 and keep 100-nit response independent of display ceiling!
        let offLowC = OffscreenRenderer()
        offLowC.renderer.settings.equalizer.contrast = 0.5
        let imgLowC2 = try offLowC.render(frame, display: display)
        let imgLowC8 = try offLowC.render(frame, display: DisplayCapabilities(headroom: 8.0, edrAllowed: true, gamut: .p3, potentialHeadroom: 16.0))
        XCTAssertLessThan(try readFloat16Gray(imgLowC2, x: 2, y: 4), 0.001, "HDR contrast=0.5 must NOT lift pure black")
        XCTAssertLessThan(try readFloat16Gray(imgLowC8, x: 2, y: 4), 0.001, "HDR contrast=0.5 at high headroom must NOT lift pure black")
        let c100_hr2 = try readFloat16Gray(imgLowC2, x: 2 * 4 + 2, y: 4)
        let c100_hr8 = try readFloat16Gray(imgLowC8, x: 2 * 4 + 2, y: 4)
        XCTAssertEqual(c100_hr2, c100_hr8, accuracy: 0.05, "HDR contrast midtone response must not be dominated by display headroom / mastering peak")

        let offHighC = OffscreenRenderer()
        offHighC.renderer.settings.equalizer.contrast = 1.5
        let imgHighC = try offHighC.render(frame, display: display)
        XCTAssertLessThan(try readFloat16Gray(imgHighC, x: 2, y: 4), 0.001)
        XCTAssertGreaterThan(try readFloat16Gray(imgHighC, x: 1 * 4 + 2, y: 4), 0.01, "HDR contrast=1.5 must not crush 10-nit shadows to zero")

        // Negative brightness near 0- must smoothly scale down without jumping at 0.85 * maxOut.
        let offDim = OffscreenRenderer()
        offDim.renderer.settings.equalizer.brightness = -0.05
        let imgDim = try offDim.render(frame, display: display)
        let dimPeak = try readFloat16Gray(imgDim, x: 4 * 4 + 2, y: 4)
        XCTAssertLessThan(dimPeak, basePeak)
        XCTAssertGreaterThan(dimPeak, basePeak * 0.85)
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double { min(range.upperBound, max(range.lowerBound, self)) }
}
