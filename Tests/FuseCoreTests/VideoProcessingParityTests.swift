import CFFmpeg
import CoreGraphics
import Metal
import XCTest
@testable import FuseCore

final class VideoProcessingParityTests: XCTestCase {
    private func makeRGBABufferFrame(width: Int, height: Int, fill: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> VideoFrame {
        let f = Frame()
        f.ptr.pointee.width = Int32(width)
        f.ptr.pointee.height = Int32(height)
        f.ptr.pointee.format = AV_PIX_FMT_GBRP.rawValue
        f.ptr.pointee.color_primaries = AVCOL_PRI_BT709
        f.ptr.pointee.color_trc = AVCOL_TRC_BT709
        f.ptr.pointee.colorspace = AVCOL_SPC_RGB
        f.ptr.pointee.color_range = AVCOL_RANGE_JPEG
        try check(av_frame_get_buffer(f.ptr, 0), "alloc gbrp test frame")
        let ls0 = Int(f.ptr.pointee.linesize.0)
        let ls1 = Int(f.ptr.pointee.linesize.1)
        let ls2 = Int(f.ptr.pointee.linesize.2)
        // GBRP plane 0 = G, plane 1 = B, plane 2 = R
        let pG = f.ptr.pointee.data.0!
        let pB = f.ptr.pointee.data.1!
        let pR = f.ptr.pointee.data.2!
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = fill(x, y)
                pG[y * ls0 + x] = g
                pB[y * ls1 + x] = b
                pR[y * ls2 + x] = r
            }
        }
        return VideoFrame(frame: f, pts: 0, duration: 1.0 / 24.0, serial: 0, streamColor: ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .rgb, fullRange: true, bitDepth: 8))
    }

    private func makeYUV420BufferFrame(width: Int, height: Int, fillY: (Int, Int) -> UInt8) throws -> VideoFrame {
        let f = Frame()
        f.ptr.pointee.width = Int32(width)
        f.ptr.pointee.height = Int32(height)
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        f.ptr.pointee.color_primaries = AVCOL_PRI_BT709
        f.ptr.pointee.color_trc = AVCOL_TRC_BT709
        f.ptr.pointee.colorspace = AVCOL_SPC_BT709
        f.ptr.pointee.color_range = AVCOL_RANGE_MPEG
        try check(av_frame_get_buffer(f.ptr, 0), "alloc yuv420p test frame")
        let lsY = Int(f.ptr.pointee.linesize.0)
        let pY = f.ptr.pointee.data.0!
        for y in 0..<height {
            for x in 0..<width { pY[y * lsY + x] = fillY(x, y) }
        }
        let lsU = Int(f.ptr.pointee.linesize.1), lsV = Int(f.ptr.pointee.linesize.2)
        let pU = f.ptr.pointee.data.1!, pV = f.ptr.pointee.data.2!
        for y in 0..<(height / 2) {
            memset(pU.advanced(by: y * lsU), 128, width / 2)
            memset(pV.advanced(by: y * lsV), 128, width / 2)
        }
        return VideoFrame(frame: f, pts: 0, duration: 1.0 / 24.0, serial: 0, streamColor: ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .bt709, fullRange: false, bitDepth: 8))
    }

    private func samplePixel(_ image: CGImage, x: Int, y: Int) throws -> (UInt8, UInt8, UInt8) {
        let data = try XCTUnwrap(image.dataProvider?.data) as Data
        let bpp = image.bitsPerPixel / 8
        let offset = y * image.bytesPerRow + x * bpp
        // BGRA little-endian (noneSkipFirst | byteOrder32Little -> B, G, R, X)
        return (data[offset + 2], data[offset + 1], data[offset])
    }

    func testVideoCropInsetsNormalizationAndPanComposition() throws {
        let excessive = VideoCropInsets(top: 0.7, bottom: 0.7, left: 0.6, right: 0.6).normalized
        XCTAssertEqual(excessive.left + excessive.right, 0.9, accuracy: 1e-6)
        XCTAssertEqual(excessive.top + excessive.bottom, 0.9, accuracy: 1e-6)
        XCTAssertTrue(VideoCropInsets.zero.isZero)

        var rs = RenderSettings()
        XCTAssertFalse(rs.requiresMetalComposition(streamStereo3D: .off))
        XCTAssertTrue(rs.requiresMetalComposition(streamStereo3D: .sideBySideLeft))
        rs.cropInsets = VideoCropInsets(top: 0.5, bottom: 0, left: 0.5, right: 0)
        XCTAssertTrue(rs.requiresMetalComposition)

        // 64x64 frame: top-left = Red, top-right = Green, bottom-left = Blue, bottom-right = White
        let frame = try makeRGBABufferFrame(width: 64, height: 64) { x, y in
            if x < 32 && y < 32 { return (240, 10, 10) }
            if x >= 32 && y < 32 { return (10, 240, 10) }
            if x < 32 && y >= 32 { return (10, 10, 240) }
            return (240, 240, 240)
        }
        let off = OffscreenRenderer()
        off.renderer.settings.cropInsets = VideoCropInsets(top: 0.5, bottom: 0, left: 0.5, right: 0)
        let croppedSize = off.renderer.effectiveDisplaySize(for: frame)
        XCTAssertEqual(croppedSize.width, 32, accuracy: 0.5)
        XCTAssertEqual(croppedSize.height, 32, accuracy: 0.5)
        let cropped = try off.render(frame)
        let px = try samplePixel(cropped, x: 16, y: 16)
        XCTAssertGreaterThan(px.0, 200)
        XCTAssertGreaterThan(px.1, 200)
        XCTAssertGreaterThan(px.2, 200)

        // Pan shifts the rendered image into the viewport leaving clear black margin on opposite side.
        off.renderer.settings.cropInsets = .zero
        off.renderer.settings.panOffset = CGPoint(x: 0.5, y: 0)
        let panned = try off.render(frame)
        let leftEdge = try samplePixel(panned, x: 2, y: 16)
        XCTAssertLessThan(leftEdge.0, 5)
        XCTAssertLessThan(leftEdge.1, 5)
        XCTAssertLessThan(leftEdge.2, 5)
    }

    func testStereo3DFilenameAndSideDataDetectionAnd2DRendering() throws {
        XCTAssertEqual(Stereo3DMode.detect(filename: "/Movies/Avatar.2009.3D.HSBS.mkv"), .sideBySideLeft)
        XCTAssertEqual(Stereo3DMode.detect(filename: "/Movies/Gravity.Half-TAB.1080p.mp4"), .topBottomTop)
        XCTAssertEqual(Stereo3DMode.detect(filename: "/Movies/Demo_Over_Under.mkv"), .topBottomTop)
        XCTAssertEqual(Stereo3DMode.detect(filename: "/Movies/The.Stable.Table.2024.mkv"), .off)
        XCTAssertEqual(Stereo3DMode.detect(filename: "/Movies/Subtitles.Demo.mp4"), .off)

        let sbsSideData: [Int32] = [1, 0] // AV_STEREO3D_SIDEBYSIDE
        sbsSideData.withUnsafeBytes { raw in
            XCTAssertEqual(Stereo3DMode.detect(sideDataBytes: raw), .sideBySideLeft)
        }
        let tabSideData: [Int32] = [2, 0] // AV_STEREO3D_TOPBOTTOM
        tabSideData.withUnsafeBytes { raw in
            XCTAssertEqual(Stereo3DMode.detect(sideDataBytes: raw), .topBottomTop)
        }

        // Half-SBS 128x72 (16:9): left = Red, right = Blue -> 3D->2D SBS keeps 16:9 display size and outputs pure Red.
        let sbsFrame = try makeRGBABufferFrame(width: 128, height: 72) { x, _ in
            x < 64 ? (240, 10, 10) : (10, 10, 240)
        }
        let off = OffscreenRenderer()
        off.renderer.settings.stereo3DMode = .sideBySideLeft
        XCTAssertEqual(off.renderer.effectiveDisplaySize(for: sbsFrame).width, 128, accuracy: 0.5)
        let sbsImg = try off.render(sbsFrame)
        let sbsRightSide = try samplePixel(sbsImg, x: 110, y: 36)
        XCTAssertGreaterThan(sbsRightSide.0, 200)
        XCTAssertLessThan(sbsRightSide.2, 30)

        // Full-SBS 256x72 (>= 2.5 aspect) halves display width to 128x72.
        let fullSBS = try makeRGBABufferFrame(width: 256, height: 72) { x, _ in
            x < 128 ? (240, 10, 10) : (10, 10, 240)
        }
        XCTAssertEqual(off.renderer.effectiveDisplaySize(for: fullSBS).width, 128, accuracy: 0.5)

        // Half-TAB 128x72: top = Green, bottom = Blue -> .topBottomTop outputs pure Green.
        let tabFrame = try makeRGBABufferFrame(width: 128, height: 72) { _, y in
            y < 36 ? (10, 240, 10) : (10, 10, 240)
        }
        off.renderer.settings.stereo3DMode = .topBottomTop
        let tabImg = try off.render(tabFrame)
        let tabBottomSide = try samplePixel(tabImg, x: 64, y: 60)
        XCTAssertGreaterThan(tabBottomSide.1, 200)
        XCTAssertLessThan(tabBottomSide.2, 30)
    }

    func testEdgePreservingSpatialDenoiseSmoothsFlatNoiseAndPreservesStepEdge() throws {
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)
        let w = 64, h = 64
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        td.usage = [.shaderRead, .renderTarget]
        td.storageMode = .shared
        let srcTex = try XCTUnwrap(ctx.device.makeTexture(descriptor: td))
        let outTex = try XCTUnwrap(ctx.device.makeTexture(descriptor: td))

        // Left half: noisy dark gray around 60 +/- 10. Right half: clean bright step at 230.
        var bytes = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let val: UInt8
                if x < 32 {
                    let jitter: Int = ((x + y) % 2 == 0) ? 10 : -10
                    val = UInt8(60 + jitter)
                } else {
                    val = 230
                }
                let idx = (y * w + x) * 4
                bytes[idx] = val; bytes[idx + 1] = val; bytes[idx + 2] = val; bytes[idx + 3] = 255
            }
        }
        bytes.withUnsafeBytes {
            srcTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: w * 4)
        }

        func run(_ level: DenoiseLevel) throws -> (flatStdDev: Double, edgeContrast: Double) {
            let settings = PostProcessSettings(denoiseLevel: level)
            XCTAssertEqual(settings.isActive, level != .off)
            let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            let resTex = pipeline.process(sourceTexture: srcTex, targetFormat: .bgra8Unorm, settings: settings, commandBuffer: cb)
            let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
            blit.copy(from: resTex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: w, height: h, depth: 1), to: outTex, destinationSlice: 0, destinationLevel: 0,
                      destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
            blit.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()

            var outBytes = [UInt8](repeating: 0, count: w * h * 4)
            outTex.getBytes(&outBytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            var leftVals: [Double] = []
            for y in 8..<(h - 8) {
                for x in 8..<26 {
                    leftVals.append(Double(outBytes[(y * w + x) * 4]))
                }
            }
            let mean = leftVals.reduce(0, +) / Double(leftVals.count)
            let variance = leftVals.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(leftVals.count)
            let leftEdge = Double(outBytes[(32 * w + 31) * 4])
            let rightEdge = Double(outBytes[(32 * w + 32) * 4])
            return (sqrt(variance), rightEdge - leftEdge)
        }

        let offStats = try run(.off)
        let lowStats = try run(.low)
        let highStats = try run(.high)
        XCTAssertGreaterThan(offStats.flatStdDev, 9.0)
        XCTAssertLessThan(lowStats.flatStdDev, offStats.flatStdDev)
        XCTAssertLessThan(highStats.flatStdDev, lowStats.flatStdDev)
        XCTAssertGreaterThan(highStats.edgeContrast, 150.0, "Edge-preserving denoise must not blur sharp edges")

        // Verify Codable backward compatibility without denoiseLevel key
        let legacyJSON = Data("{\"animeMode\":\"fast\",\"deband\":true}".utf8)
        let decoded = try JSONDecoder().decode(PostProcessSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.denoiseLevel, .off)
        XCTAssertEqual(decoded.animeMode, .fast)
    }

    func testStereo3DInvertFlagFullTabAspectPerEyeAutoCropAndPanSign() throws {
        // AV_STEREO3D_FLAG_INVERT (bit 0) selects right eye for SBS and bottom eye for TAB
        let invSBS: [Int32] = [1, 1]
        invSBS.withUnsafeBytes { XCTAssertEqual(Stereo3DMode.detect(sideDataBytes: $0), .sideBySideRight) }
        let invTAB: [Int32] = [2, 1]
        invTAB.withUnsafeBytes { XCTAssertEqual(Stereo3DMode.detect(sideDataBytes: $0), .topBottomBottom) }

        // Full-TAB 2.40:1 (1920x1600, raw aspect 1.20) must halve height to 1920x800; 1920x1080 Half-TAB stays 1920x1080
        let off = OffscreenRenderer()
        off.renderer.settings.stereo3DMode = .topBottomTop
        let fullTAB = try makeRGBABufferFrame(width: 192, height: 160) { _, y in y < 80 ? (240, 10, 10) : (10, 10, 240) }
        let fullTABSize = off.renderer.effectiveDisplaySize(for: fullTAB)
        XCTAssertEqual(fullTABSize.width, 192, accuracy: 0.5)
        XCTAssertEqual(fullTABSize.height, 80, accuracy: 0.5)

        let halfTAB = try makeRGBABufferFrame(width: 192, height: 108) { _, y in y < 54 ? (240, 10, 10) : (10, 10, 240) }
        let halfTABSize = off.renderer.effectiveDisplaySize(for: halfTAB)
        XCTAssertEqual(halfTABSize.width, 192, accuracy: 0.5)
        XCTAssertEqual(halfTABSize.height, 108, accuracy: 0.5)

        // Inverted SBS rendering samples the right half (blue) instead of left half (red)
        off.renderer.settings.stereo3DMode = .sideBySideRight
        let invSBSFrame = try makeRGBABufferFrame(width: 128, height: 72) { x, _ in x < 64 ? (240, 10, 10) : (10, 10, 240) }
        let invImg = try off.render(invSBSFrame)
        let invPx = try samplePixel(invImg, x: 32, y: 36)
        XCTAssertGreaterThan(invPx.2, 200)
        XCTAssertLessThan(invPx.0, 30)

        // Per-eye auto-crop measures the active eye region in eye-local [0..1] space and keeps UV inside left eye [0..0.5]
        let sbsBars = try makeYUV420BufferFrame(width: 256, height: 128) { x, y in
            let localX = x % 128
            let isBorder = localX < 16 || localX >= 112 || y < 16 || y >= 112
            return isBorder ? 16 : 200
        }
        let eyeCrop = try XCTUnwrap(AutoCropDetector.detect(frame: sbsBars, stereo3D: .sideBySideLeft))
        XCTAssertEqual(eyeCrop.minX, 16.0 / 128.0, accuracy: 0.02)
        XCTAssertEqual(eyeCrop.width, 96.0 / 128.0, accuracy: 0.02)
        off.renderer.sourceCrop = eyeCrop
        off.renderer.settings.stereo3DMode = .sideBySideLeft
        let finalUV = off.renderer.resolvedSourceUV(for: sbsBars)
        XCTAssertLessThanOrEqual(finalUV.maxX, 0.5 + 1e-6)
        XCTAssertEqual(finalUV.minX, 16.0 / 256.0, accuracy: 0.02)
        XCTAssertEqual(finalUV.width, 96.0 / 256.0, accuracy: 0.02)

        // Pan direction stays consistent (+X moves right, +Y moves up) at both zoom=1 and zoom=2
        let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.zoom = 1.0
        view.renderer.settings.panOffset = .zero
        let r1Zero = view.fitRect(content: CGSize(width: 160, height: 90), in: CGSize(width: 400, height: 300))
        view.renderer.settings.panOffset = CGPoint(x: 0.5, y: 0.5)
        let r1Pos = view.fitRect(content: CGSize(width: 160, height: 90), in: CGSize(width: 400, height: 300))
        XCTAssertGreaterThan(r1Pos.minX, r1Zero.minX)
        XCTAssertGreaterThan(r1Pos.minY, r1Zero.minY)

        view.zoom = 2.5
        view.renderer.settings.panOffset = .zero
        let r2Zero = view.fitRect(content: CGSize(width: 160, height: 90), in: CGSize(width: 400, height: 300))
        view.renderer.settings.panOffset = CGPoint(x: 0.5, y: 0.5)
        let r2Pos = view.fitRect(content: CGSize(width: 160, height: 90), in: CGSize(width: 400, height: 300))
        XCTAssertGreaterThan(r2Pos.minX, r2Zero.minX)
        XCTAssertGreaterThan(r2Pos.minY, r2Zero.minY)

        // Exact-fit 16:9 frame (width == viewport width, height == viewport height) still shifts horizontally & vertically
        view.zoom = 1.0
        view.renderer.settings.panOffset = .zero
        view.horizontalShift = 0
        view.verticalShift = 0
        let rFitZero = view.fitRect(content: CGSize(width: 400, height: 225), in: CGSize(width: 400, height: 225))
        view.horizontalShift = 0.5
        view.verticalShift = 0.5
        let rFitShifted = view.fitRect(content: CGSize(width: 400, height: 225), in: CGSize(width: 400, height: 225))
        XCTAssertGreaterThan(rFitShifted.minX, rFitZero.minX + 10)
        XCTAssertGreaterThan(rFitShifted.minY, rFitZero.minY + 5)

        // Rotated 3D SBS (coded 384x108 with 90° container rotation) must halve coded width FIRST -> 108x192, not 54x384
        let fRot = Frame()
        fRot.ptr.pointee.width = 384
        fRot.ptr.pointee.height = 108
        fRot.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        try check(av_frame_get_buffer(fRot.ptr, 0), "alloc rotated 3d frame")
        let rotatedSBS = VideoFrame(frame: fRot, pts: 0, duration: 1.0 / 24.0, serial: 0,
                                    streamColor: ColorInfo(primaries: .bt709, transfer: .sdr, matrix: .bt709, fullRange: false, bitDepth: 8),
                                    rotation: 90, streamStereo3D: .sideBySideLeft)
        off.renderer.sourceCrop = AutoCropDetector.fullFrame
        off.renderer.settings.stereo3DMode = .automatic
        let rotSize = off.renderer.effectiveDisplaySize(for: rotatedSBS)
        XCTAssertEqual(rotSize.width, 108, accuracy: 0.5)
        XCTAssertEqual(rotSize.height, 192, accuracy: 0.5)
    }

    func testShaderPipelineClearPostProcessErrorOnReset() throws {
        let ctx = MetalContext.shared
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 8, height: 8, mipmapped: false)
        desc.usage = [.shaderRead]
        let srcTex = try XCTUnwrap(ctx.device.makeTexture(descriptor: desc))

        let pipeline = ShaderPipeline(context: ctx)
        var reported: [String?] = []
        pipeline.onPostProcessErrorChange = { reported.append($0) }

        pipeline.reportPostProcessError("simulated post-process pipeline failure")
        XCTAssertEqual(pipeline.lastPostProcessError, "simulated post-process pipeline failure")
        XCTAssertEqual(reported.last ?? nil, "simulated post-process pipeline failure")

        pipeline.clearPostProcessErrorIfNeeded()
        XCTAssertNil(pipeline.lastPostProcessError)
        XCTAssertNil(reported.last ?? "unexpected")

        pipeline.reportPostProcessError("second post-process error")
        XCTAssertEqual(pipeline.lastPostProcessError, "second post-process error")

        let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let untouched = pipeline.process(
            sourceTexture: srcTex,
            targetFormat: .bgra8Unorm,
            settings: PostProcessSettings(),
            commandBuffer: cb
        )
        cb.commit()
        XCTAssertTrue(untouched === srcTex)
        XCTAssertNil(pipeline.lastPostProcessError)
        XCTAssertNil(reported.last ?? "unexpected")
    }
}
