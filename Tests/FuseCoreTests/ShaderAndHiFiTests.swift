import CFFmpeg
import CoreAudio
import CoreGraphics
import Metal
import XCTest
@testable import FuseCore

final class ShaderAndHiFiTests: XCTestCase {
    private func makeTestTexture(
        device: MTLDevice,
        format: MTLPixelFormat,
        width: Int = 64,
        height: Int = 64
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead, .renderTarget]
        desc.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: desc))
    }

    func testPostProcessSettingsBackwardCompatibleDecoding() throws {
        let emptyJSON = Data("{}".utf8)
        let decodedEmpty = try JSONDecoder().decode(PostProcessSettings.self, from: emptyJSON)
        XCTAssertEqual(decodedEmpty.animeMode, .off)
        XCTAssertFalse(decodedEmpty.deband)
        XCTAssertEqual(decodedEmpty.debandStrength, 0.5, accuracy: 0.001)
        XCTAssertFalse(decodedEmpty.sharpenCAS)
        XCTAssertEqual(decodedEmpty.casStrength, 0.4, accuracy: 0.001)
        XCTAssertNil(decodedEmpty.customShaderPath)
        XCTAssertFalse(decodedEmpty.isActive)

        let partialJSON = Data(#"{"animeMode":"hq","deband":true}"#.utf8)
        let decodedPartial = try JSONDecoder().decode(PostProcessSettings.self, from: partialJSON)
        XCTAssertEqual(decodedPartial.animeMode, .hq)
        XCTAssertTrue(decodedPartial.deband)
        XCTAssertTrue(decodedPartial.isActive)
        XCTAssertEqual(AnimeEnhancementMode.off.title, "关")
        XCTAssertEqual(AnimeEnhancementMode.fast.title, "二次元线条增强（快速）")
        XCTAssertEqual(AnimeEnhancementMode.hq.title, "二次元线条增强（高画质）")
    }

    private func writeBGRA8(_ tex: MTLTexture, pixels: [UInt8]) {
        let region = MTLRegionMake2D(0, 0, tex.width, tex.height)
        pixels.withUnsafeBytes { ptr in
            tex.replace(region: region, mipmapLevel: 0, withBytes: ptr.baseAddress!, bytesPerRow: tex.width * 4)
        }
    }

    private func readBGRA8(_ tex: MTLTexture) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: tex.width * tex.height * 4)
        let region = MTLRegionMake2D(0, 0, tex.width, tex.height)
        out.withUnsafeMutableBytes { ptr in
            tex.getBytes(ptr.baseAddress!, bytesPerRow: tex.width * 4, from: region, mipmapLevel: 0)
        }
        return out
    }

    private func writeRGBA16F(_ tex: MTLTexture, pixels: [Float]) {
        let halfs = pixels.map { Float16($0) }
        let region = MTLRegionMake2D(0, 0, tex.width, tex.height)
        halfs.withUnsafeBytes { ptr in
            tex.replace(region: region, mipmapLevel: 0, withBytes: ptr.baseAddress!, bytesPerRow: tex.width * 8)
        }
    }

    private func readRGBA16F(_ tex: MTLTexture) -> [Float] {
        var halfs = [Float16](repeating: 0, count: tex.width * tex.height * 4)
        let region = MTLRegionMake2D(0, 0, tex.width, tex.height)
        halfs.withUnsafeMutableBytes { ptr in
            tex.getBytes(ptr.baseAddress!, bytesPerRow: tex.width * 8, from: region, mipmapLevel: 0)
        }
        return halfs.map { Float($0) }
    }

    private func copyToShared(_ src: MTLTexture, device: MTLDevice, queue: MTLCommandQueue) throws -> MTLTexture {
        let shared = try makeTestTexture(device: device, format: src.pixelFormat, width: src.width, height: src.height)
        let cb = try XCTUnwrap(queue.makeCommandBuffer())
        let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
        blit.copy(
            from: src, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: src.width, height: src.height, depth: 1),
            to: shared, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0)
        )
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        return shared
    }

    func testShaderPipelineOffscreenFormatsAndModes() throws {
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)

        for format in [MTLPixelFormat.bgra8Unorm, .bgra8Unorm_srgb, .rgba16Float] {
            let src = try makeTestTexture(device: ctx.device, format: format)

            // Inactive returns source directly
            let cb0 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            let out0 = pipeline.process(sourceTexture: src, targetFormat: format, settings: PostProcessSettings(), commandBuffer: cb0)
            cb0.commit()
            cb0.waitUntilCompleted()
            XCTAssertTrue(out0 === src)

            // Anime4K Fast
            let cbFast = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            let outFast = pipeline.process(
                sourceTexture: src,
                targetFormat: format,
                settings: PostProcessSettings(animeMode: .fast),
                commandBuffer: cbFast
            )
            cbFast.commit()
            cbFast.waitUntilCompleted()
            XCTAssertEqual(cbFast.status, .completed)
            XCTAssertFalse(outFast === src)
            XCTAssertEqual(outFast.width, src.width)
            XCTAssertEqual(outFast.height, src.height)
            XCTAssertEqual(outFast.pixelFormat, format)

            // Anime4K HQ + Deband + CAS
            let cbHQ = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            let outHQ = pipeline.process(
                sourceTexture: src,
                targetFormat: format,
                settings: PostProcessSettings(
                    animeMode: .hq,
                    deband: true,
                    debandStrength: 0.6,
                    sharpenCAS: true,
                    casStrength: 0.5
                ),
                commandBuffer: cbHQ
            )
            cbHQ.commit()
            cbHQ.waitUntilCompleted()
            XCTAssertEqual(cbHQ.status, .completed)
            XCTAssertFalse(outHQ === src)

            // renderToDrawable blit check
            let dst = try makeTestTexture(device: ctx.device, format: format)
            let cbBlit = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = dst
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].storeAction = .store
            let enc = try XCTUnwrap(cbBlit.makeRenderCommandEncoder(descriptor: rpd))
            let blitted = pipeline.renderToDrawable(texture: outHQ, encoder: enc, format: format, rect: SIMD4<Float>(-1, -1, 1, 1))
            XCTAssertTrue(blitted)
            enc.endEncoding()
            cbBlit.commit()
            cbBlit.waitUntilCompleted()
            XCTAssertEqual(cbBlit.status, .completed)
        }
    }

    func testShaderPipelinePixelBehaviorSDRAndEDR() throws {
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)
        let w = 32, h = 32

        // 1. SDR .bgra8Unorm_srgb: CAS strength == 0 is exact identity; Deband & Anime4K produce pixel delta
        let sdrSrc = try makeTestTexture(device: ctx.device, format: .bgra8Unorm_srgb, width: w, height: h)
        var sdrPixels = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let v: UInt8 = (x == w / 2) ? 30 : UInt8(60 + (x / 4) * 12)
                sdrPixels[idx + 0] = v
                sdrPixels[idx + 1] = v
                sdrPixels[idx + 2] = v
                sdrPixels[idx + 3] = 255
            }
        }
        writeBGRA8(sdrSrc, pixels: sdrPixels)

        let sdrSpace = PostWorkingSpace(lumaScale: 1.0, isLinear: true, gamutMode: 0.0)

        let cbCAS0 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outCAS0 = pipeline.process(
            sourceTexture: sdrSrc,
            targetFormat: .bgra8Unorm_srgb,
            settings: PostProcessSettings(sharpenCAS: true, casStrength: 0.0),
            workingSpace: sdrSpace,
            commandBuffer: cbCAS0
        )
        cbCAS0.commit()
        cbCAS0.waitUntilCompleted()
        let outCAS0Pixels = readBGRA8(try copyToShared(outCAS0, device: ctx.device, queue: ctx.queue))
        XCTAssertEqual(outCAS0Pixels, sdrPixels, "CAS with strength=0 must be exact identity in .bgra8Unorm_srgb")

        let cbDeband = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outDeband = pipeline.process(
            sourceTexture: sdrSrc,
            targetFormat: .bgra8Unorm_srgb,
            settings: PostProcessSettings(deband: true, debandStrength: 0.8),
            workingSpace: sdrSpace,
            commandBuffer: cbDeband
        )
        cbDeband.commit()
        cbDeband.waitUntilCompleted()
        let outDebandPixels = readBGRA8(try copyToShared(outDeband, device: ctx.device, queue: ctx.queue))
        XCTAssertNotEqual(outDebandPixels, sdrPixels, "Deband should modify banded SDR pixels")

        let cbAnime = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outAnime = pipeline.process(
            sourceTexture: sdrSrc,
            targetFormat: .bgra8Unorm_srgb,
            settings: PostProcessSettings(animeMode: .fast),
            workingSpace: sdrSpace,
            commandBuffer: cbAnime
        )
        cbAnime.commit()
        cbAnime.waitUntilCompleted()
        let outAnimePixels = readBGRA8(try copyToShared(outAnime, device: ctx.device, queue: ctx.queue))
        XCTAssertNotEqual(outAnimePixels, sdrPixels, "Anime line enhancement should modify edge pixels")

        // 2. EDR .rgba16Float: CAS strength == 0 is identity; CAS strength > 0 sharpens HDR >1.0; Deband skips 8-bit dither
        let edrSpace = PostWorkingSpace(lumaScale: 3.0, isLinear: true, gamutMode: 1.0)
        let edrSrc = try makeTestTexture(device: ctx.device, format: .rgba16Float, width: w, height: h)
        var edrPixels = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                let v: Float = (x < w / 2) ? 1.2 : ((x == w / 2) ? 1.6 : 2.6)
                edrPixels[idx + 0] = v
                edrPixels[idx + 1] = v
                edrPixels[idx + 2] = v
                edrPixels[idx + 3] = 1.0
            }
        }
        writeRGBA16F(edrSrc, pixels: edrPixels)

        let cbEDRCAS0 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outEDRCAS0 = pipeline.process(
            sourceTexture: edrSrc,
            targetFormat: .rgba16Float,
            settings: PostProcessSettings(sharpenCAS: true, casStrength: 0.0),
            workingSpace: edrSpace,
            commandBuffer: cbEDRCAS0
        )
        cbEDRCAS0.commit()
        cbEDRCAS0.waitUntilCompleted()
        let outEDRCAS0Pixels = readRGBA16F(try copyToShared(outEDRCAS0, device: ctx.device, queue: ctx.queue))
        let maxZeroDiff = zip(edrPixels, outEDRCAS0Pixels).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(maxZeroDiff, 1e-3, "CAS strength=0 must be identity in EDR .rgba16Float")

        let cbEDRCAS = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outEDRCAS = pipeline.process(
            sourceTexture: edrSrc,
            targetFormat: .rgba16Float,
            settings: PostProcessSettings(sharpenCAS: true, casStrength: 0.8),
            workingSpace: edrSpace,
            commandBuffer: cbEDRCAS
        )
        cbEDRCAS.commit()
        cbEDRCAS.waitUntilCompleted()
        let outEDRCASPixels = readRGBA16F(try copyToShared(outEDRCAS, device: ctx.device, queue: ctx.queue))
        let maxSharpDiff = zip(edrPixels, outEDRCASPixels).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(maxSharpDiff, 0.01, "CAS with lumaScale=3.0 must sharpen EDR >1.0 edges without collapsing amp")

        // Flat HDR texture with Deband enabled should not inject 8-bit dither noise when isLinear == true
        let flatHDR = try makeTestTexture(device: ctx.device, format: .rgba16Float, width: 16, height: 16)
        let flatPixels = (0..<(16 * 16)).flatMap { _ -> [Float] in [2.0, 2.0, 2.0, 1.0] }
        writeRGBA16F(flatHDR, pixels: flatPixels)
        let cbFlatDeband = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outFlatDeband = pipeline.process(
            sourceTexture: flatHDR,
            targetFormat: .rgba16Float,
            settings: PostProcessSettings(deband: true, debandStrength: 0.8),
            workingSpace: edrSpace,
            commandBuffer: cbFlatDeband
        )
        cbFlatDeband.commit()
        cbFlatDeband.waitUntilCompleted()
        let outFlatPixels = readRGBA16F(try copyToShared(outFlatDeband, device: ctx.device, queue: ctx.queue))
        let maxFlatDiff = zip(flatPixels, outFlatPixels).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(maxFlatDiff, 1e-3, "8-bit triNoise must be disabled in linear working space")
    }

    func testShaderPipelineRGBA16FloatSRGBvsP3PixelBehavior() throws {
        // 1. Verify OutputConfig -> PostWorkingSpace mapping across all 4 surface configs
        let cfg16fSRGB = OutputConfig(pixelFormat: .rgba16Float, colorSpaceName: CGColorSpace.extendedLinearSRGB as String, wantsEDR: false)
        let cfg16fP3 = OutputConfig(pixelFormat: .rgba16Float, colorSpaceName: CGColorSpace.extendedLinearDisplayP3 as String, wantsEDR: true)
        let cfg8sRGB = OutputConfig(pixelFormat: .bgra8Unorm_srgb, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false)
        let cfg8Unorm = OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false)

        let ws16fSRGB = PostWorkingSpace.from(outputConfig: cfg16fSRGB, displayHeadroom: 3.0)
        XCTAssertEqual(ws16fSRGB, PostWorkingSpace(lumaScale: 1.0, isLinear: true, gamutMode: 0.0))

        let ws16fP3 = PostWorkingSpace.from(outputConfig: cfg16fP3, displayHeadroom: 3.0)
        XCTAssertEqual(ws16fP3, PostWorkingSpace(lumaScale: 3.0, isLinear: true, gamutMode: 1.0))

        let ws8sRGB = PostWorkingSpace.from(outputConfig: cfg8sRGB, displayHeadroom: 2.0)
        XCTAssertEqual(ws8sRGB, PostWorkingSpace(lumaScale: 1.0, isLinear: true, gamutMode: 0.0))

        let ws8Unorm = PostWorkingSpace.from(outputConfig: cfg8Unorm, displayHeadroom: 2.0)
        XCTAssertEqual(ws8Unorm, PostWorkingSpace(lumaScale: 1.0, isLinear: false, gamutMode: 0.0))

        // 2. Pixel assertion: .rgba16Float with BT.709 (extendedLinearSRGB) vs Display P3 (extendedLinearDisplayP3)
        // Construct a red/green edge that is nearly isoluminant in BT.709 (R=1.0 -> Y709=0.2126 vs G=0.2973 -> Y709=0.2126),
        // while in P3 R=1.0 -> YP3=0.228975 vs G=0.2973 -> YP3=0.20565 (distinct luminance gradient).
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)
        let w = 32, h = 32
        let src = try makeTestTexture(device: ctx.device, format: .rgba16Float, width: w, height: h)
        var pixels = [Float](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                if x < w / 2 {
                    pixels[idx + 0] = 1.0
                    pixels[idx + 1] = 0.0
                    pixels[idx + 2] = 0.0
                } else {
                    pixels[idx + 0] = 0.0
                    pixels[idx + 1] = 0.2973
                    pixels[idx + 2] = 0.0
                }
                pixels[idx + 3] = 1.0
            }
        }
        writeRGBA16F(src, pixels: pixels)

        let settings = PostProcessSettings(animeMode: .fast)

        let cbSRGB = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outSRGB = pipeline.process(
            sourceTexture: src,
            targetFormat: .rgba16Float,
            settings: settings,
            workingSpace: PostWorkingSpace(lumaScale: 1.0, isLinear: true, gamutMode: 0.0),
            commandBuffer: cbSRGB
        )
        cbSRGB.commit()
        cbSRGB.waitUntilCompleted()
        let outSRGBPixels = readRGBA16F(try copyToShared(outSRGB, device: ctx.device, queue: ctx.queue))

        let cbP3 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outP3 = pipeline.process(
            sourceTexture: src,
            targetFormat: .rgba16Float,
            settings: settings,
            workingSpace: PostWorkingSpace(lumaScale: 1.0, isLinear: true, gamutMode: 1.0),
            commandBuffer: cbP3
        )
        cbP3.commit()
        cbP3.waitUntilCompleted()
        let outP3Pixels = readRGBA16F(try copyToShared(outP3, device: ctx.device, queue: ctx.queue))

        let maxGamutDiff = zip(outSRGBPixels, outP3Pixels).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(maxGamutDiff, 1e-3, ".rgba16Float extendedLinearSRGB vs extendedLinearDisplayP3 must produce distinct luma-driven pixels")
    }

    func testCustomMetalShaderValidAndInvalidFallback() throws {
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)
        let w = 16, h = 16
        let src = try makeTestTexture(device: ctx.device, format: .bgra8Unorm, width: w, height: h)
        let srcPixels = (0..<(w * h)).flatMap { _ -> [UInt8] in [200, 200, 200, 255] }
        writeBGRA8(src, pixels: srcPixels)

        let tmpDir = FileManager.default.temporaryDirectory
        let shaderURL = tmpDir.appendingPathComponent("ff_test_custom_\(UUID().uuidString).metal")
        defer { try? FileManager.default.removeItem(at: shaderURL) }

        let validSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VSOut { float4 pos [[position]]; float2 uv; };
        fragment float4 customPostFragment(VSOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
            float3 c = tex.sample(s, in.uv).rgb;
            return float4(c * 0.5, 1.0);
        }
        """
        try validSource.write(to: shaderURL, atomically: true, encoding: .utf8)

        let compiledExp = expectation(description: "custom shader initial compile")
        let errorExp = expectation(description: "custom shader compile error preserves last valid pipeline")
        var phase = 0
        pipeline.onCustomShaderStateChange = { err in
            if phase == 0, err == nil {
                phase = 1
                compiledExp.fulfill()
            } else if phase == 1, err != nil {
                phase = 2
                errorExp.fulfill()
            }
        }

        // First call initiates background watch & compile without blocking render thread
        let cbInit = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        _ = pipeline.process(
            sourceTexture: src,
            targetFormat: .bgra8Unorm,
            settings: PostProcessSettings(customShaderPath: shaderURL.path),
            commandBuffer: cbInit
        )
        cbInit.commit()
        cbInit.waitUntilCompleted()

        wait(for: [compiledExp], timeout: 5.0)

        let cb1 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let out1 = pipeline.process(
            sourceTexture: src,
            targetFormat: .bgra8Unorm,
            settings: PostProcessSettings(customShaderPath: shaderURL.path),
            commandBuffer: cb1
        )
        cb1.commit()
        cb1.waitUntilCompleted()
        XCTAssertEqual(cb1.status, .completed)
        XCTAssertNil(pipeline.lastCustomShaderError)
        XCTAssertFalse(out1 === src)
        let out1Pixels = readBGRA8(try copyToShared(out1, device: ctx.device, queue: ctx.queue))
        XCTAssertLessThan(abs(Int(out1Pixels[0]) - 100), 3)

        // Overwrite with invalid Metal syntax; watcher debounces (150ms) and preserves last valid pipeline
        let invalidSource = "this is not valid metal shader code !!!"
        try invalidSource.write(to: shaderURL, atomically: true, encoding: .utf8)

        wait(for: [errorExp], timeout: 5.0)

        let cb2 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let out2 = pipeline.process(
            sourceTexture: src,
            targetFormat: .bgra8Unorm,
            settings: PostProcessSettings(customShaderPath: shaderURL.path),
            commandBuffer: cb2
        )
        cb2.commit()
        cb2.waitUntilCompleted()
        XCTAssertNotNil(pipeline.lastCustomShaderError)
        XCTAssertFalse(out2 === src, "Compile error must preserve last valid cachedCustomPipeline")
        let out2Pixels = readBGRA8(try copyToShared(out2, device: ctx.device, queue: ctx.queue))
        XCTAssertLessThan(abs(Int(out2Pixels[0]) - 100), 3)
    }

    func testCustomShaderClearStopsWatcherImmediately() throws {
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)
        let src = try makeTestTexture(device: ctx.device, format: .bgra8Unorm, width: 16, height: 16)

        let tmpDir = FileManager.default.temporaryDirectory
        let shaderURL = tmpDir.appendingPathComponent("ff_test_clear_\(UUID().uuidString).metal")
        defer { try? FileManager.default.removeItem(at: shaderURL) }

        let validSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VSOut { float4 pos [[position]]; float2 uv; };
        fragment float4 customPostFragment(VSOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
            return tex.sample(s, in.uv);
        }
        """
        try validSource.write(to: shaderURL, atomically: true, encoding: .utf8)

        let compiledExp = expectation(description: "initial compile before clear")
        var postClearCallbackCount = 0
        var cleared = false
        pipeline.onCustomShaderStateChange = { err in
            if !cleared, err == nil {
                compiledExp.fulfill()
            } else if cleared {
                postClearCallbackCount += 1
            }
        }

        let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        _ = pipeline.process(
            sourceTexture: src,
            targetFormat: .bgra8Unorm,
            settings: PostProcessSettings(customShaderPath: shaderURL.path),
            commandBuffer: cb
        )
        cb.commit()
        cb.waitUntilCompleted()
        wait(for: [compiledExp], timeout: 5.0)

        XCTAssertTrue(pipeline.hasActiveCustomShaderWatcher, "Watcher should be active after custom shader setup")
        let genBefore = pipeline.currentCompileGeneration

        cleared = true
        pipeline.clearCustomShader()

        XCTAssertGreaterThan(pipeline.currentCompileGeneration, genBefore, "clearCustomShader must increment compileGeneration")
        XCTAssertFalse(pipeline.hasActiveCustomShaderWatcher, "clearCustomShader must stop DispatchSource watchers immediately")
        XCTAssertNil(pipeline.lastCustomShaderError)

        // Mutate the file after clearing and verify no watcher event triggers recompilation
        try "invalid metal code after clear !!!".write(to: shaderURL, atomically: true, encoding: .utf8)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        XCTAssertEqual(postClearCallbackCount, 0, "Cleared watcher must not recompile on subsequent file edits")
        XCTAssertFalse(pipeline.hasActiveCustomShaderWatcher)
    }

    func testCoreAudioBestMatchingSampleRate() {
        let standardRanges: [ClosedRange<Double>] = [
            44100...44100,
            48000...48000,
            96000...96000,
        ]
        XCTAssertEqual(
            CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 48000, supportedRanges: standardRanges),
            48000
        )
        XCTAssertEqual(
            CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 48000.4, supportedRanges: standardRanges),
            48000
        )
        XCTAssertEqual(
            CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 44100, supportedRanges: [88200...88200, 96000...96000]),
            88200
        )
        XCTAssertEqual(
            CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 44100, supportedRanges: [176400...176400]),
            176400
        )
        XCTAssertNil(
            CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 44100, supportedRanges: [48000...48000])
        )
        XCTAssertNil(
            CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 48000, supportedRanges: [])
        )
        XCTAssertNil(
            CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 0, supportedRanges: standardRanges)
        )
    }

    func testCoreAudioDefaultOutputDeviceReadOnlyQuery() {
        // Strictly read-only HAL probe on local machine (never unmute, never play sound, never write HAL properties)
        let control = CoreAudioHardwareControl()
        if let info = control.defaultOutputDeviceInfo() {
            XCTAssertFalse(info.name.isEmpty)
            XCTAssertGreaterThan(info.currentRate, 0)
            XCTAssertFalse(info.supportedRanges.isEmpty)
            let rateSupported = info.supportedRanges.contains { range in
                range.contains(info.currentRate)
                    || abs(range.lowerBound - info.currentRate) <= 1.0
                    || abs(range.upperBound - info.currentRate) <= 1.0
            }
            XCTAssertTrue(rateSupported, "Current nominal rate \(info.currentRate) should be within reported supported ranges")
            if let hogOwner = control.hogOwnerPID(on: info.id) {
                XCTAssertTrue(hogOwner == -1 || hogOwner > 0, "Hog owner PID must be -1 (unowned) or a valid positive PID")
            }
        }
        XCTAssertTrue(control.managedRateDeviceIDs.isEmpty)
        XCTAssertTrue(control.managedHogDeviceIDs.isEmpty)
    }

    func testCoreAudioMockHogModeAndDeviceLifecycle() {
        let hal = MockCoreAudioHAL()
        let control = CoreAudioHardwareControl(hal: hal)

        // 1. Consecutive track changes on same device must NOT toggle off Hog mode
        let s1 = control.matchSampleRate(44100, exclusive: true)
        XCTAssertTrue(s1.matched)
        XCTAssertTrue(s1.exclusive)
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())
        XCTAssertEqual(hal.setHogCallCount, 1)

        let s2 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s2.matched)
        XCTAssertTrue(s2.exclusive)
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())
        XCTAssertEqual(hal.setHogCallCount, 1, "Must not re-write getpid() when already owning hog mode")

        // 2. External sample rate change must NOT be clobbered on restore
        hal.setRate(88200, for: 100) // changed externally away from applied 96000
        control.restore()
        XCTAssertEqual(hal.rate(for: 100), 88200, "External rate change must not be overwritten on restore")
        XCTAssertEqual(hal.hogOwner(for: 100), -1)

        // 3. Third-party process owner rejection
        hal.setRate(48000, for: 100)
        hal.setHogOwner(99999, for: 100)
        hal.setHogCallCount = 0
        let s3 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s3.matched)
        XCTAssertFalse(s3.exclusive)
        XCTAssertEqual(hal.setHogCallCount, 0)
        XCTAssertEqual(hal.hogOwner(for: 100), 99999)
        control.restore()

        // 4. Restore failure retention (both rate and hog)
        hal.setRate(48000, for: 100)
        hal.setHogOwner(-1, for: 100)
        let s4 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s4.matched)
        XCTAssertTrue(s4.exclusive)
        XCTAssertEqual(hal.rate(for: 100), 96000)
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())

        hal.failSetRateDevices.insert(100)
        hal.failReleaseHogDevices.insert(100)
        control.restore()
        XCTAssertEqual(hal.rate(for: 100), 96000)
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())

        // Subsequent restore succeeds once HAL stops failing (proving saved state was retained)
        hal.failSetRateDevices.remove(100)
        hal.failReleaseHogDevices.remove(100)
        control.restore()
        XCTAssertEqual(hal.rate(for: 100), 48000)
        XCTAssertEqual(hal.hogOwner(for: 100), -1)

        // 5. Read failure after set must NOT fabricate targetHz
        hal.setRate(48000, for: 100)
        hal.failReadRateDevices.insert(100)
        let s5 = control.matchSampleRate(96000, exclusive: false)
        XCTAssertFalse(s5.matched)
        XCTAssertNotEqual(s5.hardwareRateHz, 96000)
        hal.failReadRateDevices.remove(100)
        control.restore()

        // 6. Default output device change listener cleans up and notifies
        hal.setRate(48000, for: 100)
        _ = control.matchSampleRate(96000, exclusive: true)
        let deviceChangeExp = expectation(description: "default output device change notification")
        control.onDefaultOutputDeviceChange = {
            deviceChangeExp.fulfill()
        }
        hal.defaultDeviceID = 200
        hal.triggerDefaultDeviceChange()
        wait(for: [deviceChangeExp], timeout: 2.0)
        XCTAssertEqual(hal.hogOwner(for: 100), -1)
        XCTAssertEqual(hal.rate(for: 100), 48000)
    }

    func testCoreAudioMultiDeviceSwitchAndRestore() {
        let hal = MockCoreAudioHAL()
        hal.setRate(48000, for: 100)
        hal.setHogOwner(-1, for: 100)
        hal.setRate(44100, for: 200)
        hal.setHogOwner(-1, for: 200)

        let control = CoreAudioHardwareControl(hal: hal)

        // Already-matching rate must NOT be added to managedRateDeviceIDs
        let alreadyMatched = control.matchSampleRate(48000, exclusive: false)
        XCTAssertTrue(alreadyMatched.matched)
        XCTAssertTrue(control.managedRateDeviceIDs.isEmpty, "Unmodified device rate must not be tracked for restore")

        // Modify device 100: 48000 -> 96000 + hog
        let s1 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s1.matched)
        XCTAssertTrue(s1.exclusive)
        XCTAssertEqual(hal.rate(for: 100), 96000)
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())
        XCTAssertEqual(control.managedRateDeviceIDs, [100])
        XCTAssertEqual(control.managedHogDeviceIDs, [100])

        // Device 100 transiently fails restore when switching default to Device 200
        hal.failSetRateDevices.insert(100)
        hal.failReleaseHogDevices.insert(100)
        hal.defaultDeviceID = 200
        hal.triggerDefaultDeviceChange()

        // Switch & match Device 200: 44100 -> 88200 + hog; must NOT overwrite Device 100's un-restored records!
        let s2 = control.matchSampleRate(88200, exclusive: true)
        XCTAssertTrue(s2.matched)
        XCTAssertTrue(s2.exclusive)
        XCTAssertEqual(hal.rate(for: 200), 88200)
        XCTAssertEqual(hal.hogOwner(for: 200), getpid())
        XCTAssertEqual(control.managedRateDeviceIDs, [100, 200])
        XCTAssertEqual(control.managedHogDeviceIDs, [100, 200])

        // Nil sample rate readback on Device 200 during restore must retain its saved rate record
        hal.failReadRateDevices.insert(200)
        control.restore()
        XCTAssertTrue(control.managedRateDeviceIDs.contains(200), "Nil rate readback during restore must retain saved record")
        XCTAssertTrue(control.managedRateDeviceIDs.contains(100), "Failed Device 100 rate restore must be retained")
        XCTAssertTrue(control.managedHogDeviceIDs.contains(100), "Failed Device 100 hog release must be retained")
        XCTAssertFalse(control.managedHogDeviceIDs.contains(200), "Device 200 hog should have released")

        // Once HAL recovers on both devices, restore() cleanly restores both Device 100 and Device 200
        hal.failSetRateDevices.remove(100)
        hal.failReleaseHogDevices.remove(100)
        hal.failReadRateDevices.remove(200)
        control.restore()

        XCTAssertEqual(hal.rate(for: 100), 48000)
        XCTAssertEqual(hal.hogOwner(for: 100), -1)
        XCTAssertEqual(hal.rate(for: 200), 44100)
        XCTAssertEqual(hal.hogOwner(for: 200), -1)
        XCTAssertTrue(control.managedRateDeviceIDs.isEmpty)
        XCTAssertTrue(control.managedHogDeviceIDs.isEmpty)
    }

    func testCoreAudioHogReleaseNilReadbackRetainsLease() {
        let hal = MockCoreAudioHAL()
        let control = CoreAudioHardwareControl(hal: hal)

        let s = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s.exclusive)
        XCTAssertEqual(control.managedHogDeviceIDs, [100])
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())

        // Simulate setHogOwnerPID(-1) returning true while post-release hogOwnerPID readback returns nil
        // (and hardware actually did not release).
        hal.nilReadbackAfterReleaseHogDevices.insert(100)
        hal.ignoreReleaseWriteDevices.insert(100)
        control.restore()
        XCTAssertEqual(control.managedHogDeviceIDs, [100], "Nil hogOwnerPID readback after release must retain lease in ownedHogDevices")
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())

        // Once HAL readback & release recover, subsequent restore releases the retained lease
        hal.nilReadbackAfterReleaseHogDevices.remove(100)
        hal.ignoreReleaseWriteDevices.remove(100)
        control.restore()
        XCTAssertTrue(control.managedHogDeviceIDs.isEmpty)
        XCTAssertEqual(hal.hogOwner(for: 100), -1)
    }

    func testCoreAudioExternalSamePIDHogNotHijacked() {
        let hal = MockCoreAudioHAL()
        // Pre-owned by same PID before this CoreAudioHardwareControl instance ever acquires a lease
        hal.setHogOwner(getpid(), for: 100)
        hal.setHogCallCount = 0

        let control = CoreAudioHardwareControl(hal: hal)
        let s1 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s1.matched)
        XCTAssertFalse(s1.exclusive, "Pre-existing same-PID hog must not be hijacked as this instance's lease")
        XCTAssertEqual(hal.setHogCallCount, 0)
        XCTAssertTrue(control.managedHogDeviceIDs.isEmpty)
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())

        // Disabling exclusive or calling restore() must NEVER release the external same-PID hog
        _ = control.matchSampleRate(96000, exclusive: false)
        control.restore()
        XCTAssertEqual(hal.setHogCallCount, 0)
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())
    }

    func testShaderPipelineBT2020GamutMode2AndWorkingSpaceMapping() throws {
        let cfg8BT2020 = OutputConfig(
            pixelFormat: .bgra8Unorm,
            colorSpaceName: CGColorSpace.itur_2020_sRGBGamma as String,
            wantsEDR: false
        )
        let ws8BT2020 = PostWorkingSpace.from(outputConfig: cfg8BT2020, displayHeadroom: 2.0)
        XCTAssertEqual(ws8BT2020, PostWorkingSpace(lumaScale: 1.0, isLinear: false, gamutMode: 2.0))

        // Pixel assertion in encoded .bgra8Unorm: red/green edge isoluminant in BT.709
        // (R=200 -> Y709=42.52 vs G=59 -> Y709=42.20), while in BT.2020 R=200 -> Y2020=52.54 vs G=59 -> Y2020=40.00.
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)
        let w = 32, h = 32
        let src = try makeTestTexture(device: ctx.device, format: .bgra8Unorm, width: w, height: h)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                if x < w / 2 {
                    pixels[idx + 0] = 0   // B
                    pixels[idx + 1] = 0   // G
                    pixels[idx + 2] = 200 // R
                } else {
                    pixels[idx + 0] = 0   // B
                    pixels[idx + 1] = 59  // G
                    pixels[idx + 2] = 0   // R
                }
                pixels[idx + 3] = 255
            }
        }
        writeBGRA8(src, pixels: pixels)

        let settings = PostProcessSettings(animeMode: .fast)

        let cb709 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let out709 = pipeline.process(
            sourceTexture: src,
            targetFormat: .bgra8Unorm,
            settings: settings,
            workingSpace: PostWorkingSpace(lumaScale: 1.0, isLinear: false, gamutMode: 0.0),
            commandBuffer: cb709
        )
        cb709.commit()
        cb709.waitUntilCompleted()
        let pixels709 = readBGRA8(try copyToShared(out709, device: ctx.device, queue: ctx.queue))

        let cb2020 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let out2020 = pipeline.process(
            sourceTexture: src,
            targetFormat: .bgra8Unorm,
            settings: settings,
            workingSpace: PostWorkingSpace(lumaScale: 1.0, isLinear: false, gamutMode: 2.0),
            commandBuffer: cb2020
        )
        cb2020.commit()
        cb2020.waitUntilCompleted()
        let pixels2020 = readBGRA8(try copyToShared(out2020, device: ctx.device, queue: ctx.queue))

        let maxDiff = zip(pixels709, pixels2020).map { abs(Int($0) - Int($1)) }.max() ?? 0
        XCTAssertGreaterThan(maxDiff, 0, ".bgra8Unorm BT.2020 gamutMode=2 must produce distinct luma-driven pixels vs BT.709")
    }

    func testCoreAudioHogAcquireNilReadbackRetainsLeaseForCleanup() {
        let hal = MockCoreAudioHAL()
        hal.nilReadbackAfterAcquireHogDevices.insert(100)
        let control = CoreAudioHardwareControl(hal: hal)

        let s = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s.matched)
        XCTAssertFalse(s.exclusive, "Nil readback after acquire must not claim verified exclusive mode")
        XCTAssertEqual(control.managedHogDeviceIDs, [100], "Nil readback after successful setHogOwnerPID(selfPID) must still track device for cleanup")
        XCTAssertEqual(hal.hogOwner(for: 100), getpid())

        // Subsequent restore once readback is available must release the conservatively retained lease
        hal.nilReadbackAfterAcquireHogDevices.remove(100)
        control.restore()
        XCTAssertTrue(control.managedHogDeviceIDs.isEmpty)
        XCTAssertEqual(hal.hogOwner(for: 100), -1)
    }

    func testVideoEnhancerSkipsMetalFXWhenEncodeDoesNotDraw() throws {
        let ctx = MetalContext.shared
        let renderer = VideoRenderer()
        let enhancer = VideoEnhancer()
        // Non-zero 64x64 frame with invalid pixel format (AV_PIX_FMT_NONE) so VideoEnhancer.upscale
        // passes the sw/sh > 0 guard and actually exercises the pre-render encodeStatus !didEncode branch.
        let invalidAV = Frame()
        invalidAV.ptr.pointee.width = 64
        invalidAV.ptr.pointee.height = 64
        invalidAV.ptr.pointee.format = AV_PIX_FMT_NONE.rawValue
        let invalidFrame = VideoFrame(frame: invalidAV, pts: 0, duration: 1 / 24.0, serial: 1, streamColor: ColorInfo())
        XCTAssertEqual(renderer.effectiveDisplaySize(for: invalidFrame), CGSize(width: 64, height: 64))

        let cfg = OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false)
        let caps = DisplayCapabilities(headroom: 1.0, edrAllowed: false)

        let dst = try makeTestTexture(device: ctx.device, format: .bgra8Unorm, width: 64, height: 64)
        let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())

        var keep: [Any] = []
        let upTex = enhancer.upscale(invalidFrame, renderer: renderer, cfg: cfg, caps: caps, target: CGSize(width: 128, height: 128), cb: cb, keep: &keep)
        XCTAssertNil(upTex, "VideoEnhancer.upscale must return nil when non-zero frame pre-render didEncode == false")
        XCTAssertTrue(keep.isEmpty)
        XCTAssertFalse(renderer.lastEncodeFELApplied)

        let ambTex = enhancer.ambientSource(invalidFrame, renderer: renderer, cfg: cfg, caps: caps, cb: cb, keep: &keep)
        XCTAssertNil(ambTex, "VideoEnhancer.ambientSource must return nil when pre-render didEncode == false")

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = dst
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        let enc = try XCTUnwrap(cb.makeRenderCommandEncoder(descriptor: rpd))
        let status = try renderer.encodeStatus(invalidFrame, encoder: enc, target: cfg, display: caps, rect: SIMD4(-1, -1, 1, 1))
        XCTAssertFalse(status.didEncode)
        XCTAssertTrue(status.keep.isEmpty)
        XCTAssertFalse(renderer.lastEncodeFELApplied)

        // Verify VideoEnhancer.drawTexture returns true on valid pipeline and false when pipeline creation fails.
        let sampleTex = try makeTestTexture(device: ctx.device, format: .bgra8Unorm, width: 32, height: 32)
        XCTAssertTrue(
            enhancer.drawTexture(sampleTex, encoder: enc, format: .bgra8Unorm, rect: SIMD4(-1, -1, 1, 1), gain: 1.0),
            "drawTexture must return true when overlayPipeline succeeds"
        )
        XCTAssertFalse(
            enhancer.drawTexture(sampleTex, encoder: enc, format: .invalid, rect: SIMD4(-1, -1, 1, 1), gain: 1.0),
            "drawTexture must return false for .invalid pixel format"
        )
        enhancer.overlayPipelineProvider = { _ in throw NSError(domain: "Test", code: 1) }
        XCTAssertFalse(
            enhancer.drawTexture(sampleTex, encoder: enc, format: .bgra8Unorm, rect: SIMD4(-1, -1, 1, 1), gain: 1.0),
            "drawTexture must return false when overlayPipeline creation throws"
        )
        enhancer.overlayPipelineProvider = nil
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(cb.status, .completed)
    }

    func testCoreAudioMockOutputDevicesFiltersInputOnlyAndDeadDevices() {
        let hal = MockCoreAudioHAL()
        hal.deviceIDs = [100, 200, 300, 400]
        hal.uids = [100: "uid-built-in", 200: "uid-usb-dac", 300: "uid-mic", 400: "uid-dead-dac"]
        hal.names = [100: "Built-in Speakers", 200: "USB DAC", 300: "Studio Mic", 400: "Dead DAC"]
        hal.outputChannels = [100: 2, 200: 2, 300: 0, 400: 2]
        hal.aliveDevices = [100, 200, 300]
        hal.transports = [100: "built-in", 200: "usb"]
        hal.latencies = [100: 0.005, 200: 0.012]

        let control = CoreAudioHardwareControl(hal: hal)
        let devices = control.outputDevices()
        XCTAssertEqual(devices.map(\.uid), ["uid-built-in", "uid-usb-dac"])
        XCTAssertEqual(devices.first?.isDefault, true)
        XCTAssertEqual(devices.last?.transportType, "usb")
        XCTAssertEqual(devices.last?.latencySeconds ?? 0, 0.012, accuracy: 1e-6)
        XCTAssertNil(control.outputDeviceInfo(forUID: "uid-mic"))
        XCTAssertNil(control.outputDeviceInfo(forUID: "uid-dead-dac"))
        XCTAssertEqual(control.outputDeviceInfo(forUID: nil)?.uid, "uid-built-in")

        // Empty UID on default device normalizes to "default-<id>"
        hal.uids[100] = ""
        XCTAssertEqual(control.outputDeviceInfo(forUID: nil)?.uid, "default-100")
    }

    func testCoreAudioMockMatchSampleRateByDeviceUIDAndFallback() {
        let hal = MockCoreAudioHAL()
        hal.deviceIDs = [100, 200]
        hal.uids = [100: "uid-default", 200: "uid-dac"]
        hal.names = [100: "System Speakers", 200: "Reference DAC"]
        hal.setRate(48000, for: 100)
        hal.setRate(44100, for: 200)

        let control = CoreAudioHardwareControl(hal: hal)
        let status = control.matchSampleRate(96000, deviceUID: "uid-dac", exclusive: true)
        XCTAssertTrue(status.matched)
        XCTAssertTrue(status.exclusive)
        XCTAssertFalse(status.fellBackToDefault)
        XCTAssertEqual(status.deviceUID, "uid-dac")
        XCTAssertEqual(hal.rate(for: 200), 96000)
        XCTAssertEqual(hal.hogOwner(for: 200), getpid())
        XCTAssertEqual(hal.rate(for: 100), 48000, "Default device must remain untouched when targeting explicit UID")
        XCTAssertEqual(hal.hogOwner(for: 100), -1)

        // Missing UID falls back to default device
        let fallback = control.matchSampleRate(48000, deviceUID: "uid-missing", exclusive: false)
        XCTAssertTrue(fallback.fellBackToDefault)
        XCTAssertEqual(fallback.deviceUID, "uid-default")
        XCTAssertEqual(hal.rate(for: 200), 44100)
        XCTAssertEqual(hal.hogOwner(for: 200), -1)
    }

    func testCoreAudioMockDefaultDeviceChangePreservesLockedNonDefaultUIDLease() {
        let hal = MockCoreAudioHAL()
        hal.deviceIDs = [100, 200, 300]
        hal.uids = [100: "uid-default", 200: "uid-usb-dac", 300: "uid-bt"]
        hal.setRate(48000, for: 100)
        hal.setRate(44100, for: 200)
        hal.setRate(48000, for: 300)

        let control = CoreAudioHardwareControl(hal: hal)
        let s = control.matchSampleRate(96000, deviceUID: "uid-usb-dac", exclusive: true)
        XCTAssertTrue(s.matched)
        XCTAssertTrue(s.exclusive)
        XCTAssertEqual(control.managedRateDeviceIDs, [200])
        XCTAssertEqual(control.managedHogDeviceIDs, [200])

        // System default changes from 100 -> 300 (e.g. Bluetooth connected), while USB DAC 200 is still alive.
        hal.defaultDeviceID = 300
        hal.triggerDefaultDeviceChange()

        XCTAssertEqual(hal.rate(for: 200), 96000, "System default switch must not release locked non-default UID sample rate")
        XCTAssertEqual(hal.hogOwner(for: 200), getpid(), "System default switch must not release locked non-default UID hog lease")
        XCTAssertEqual(control.managedRateDeviceIDs, [200])
        XCTAssertEqual(control.managedHogDeviceIDs, [200])

        control.restore()
        XCTAssertEqual(hal.rate(for: 200), 44100)
        XCTAssertEqual(hal.hogOwner(for: 200), -1)
    }

    func testCoreAudioMockNoFallbackDeviceRestoresPreviousLease() {
        let hal = MockCoreAudioHAL()
        let control = CoreAudioHardwareControl(hal: hal)
        XCTAssertTrue(control.matchSampleRate(96000, deviceUID: "mock-uid-200", exclusive: true).exclusive)

        hal.defaultDeviceID = nil
        let missing = control.matchSampleRate(96000, deviceUID: "unavailable-device", exclusive: true)
        XCTAssertFalse(missing.matched)
        XCTAssertEqual(hal.rate(for: 200), 44100)
        XCTAssertEqual(hal.hogOwner(for: 200), -1)
        XCTAssertTrue(control.managedRateDeviceIDs.isEmpty)
        XCTAssertTrue(control.managedHogDeviceIDs.isEmpty)
    }

    func testCoreAudioMockDeviceDisconnectCleansLeaseAndNotifiesUnavailable() {
        let hal = MockCoreAudioHAL()
        hal.deviceIDs = [100, 200]
        hal.uids = [100: "uid-default", 200: "uid-usb-dac"]
        hal.setRate(44100, for: 200)

        let control = CoreAudioHardwareControl(hal: hal)
        _ = control.matchSampleRate(96000, deviceUID: "uid-usb-dac", exclusive: true)
        XCTAssertEqual(control.managedRateDeviceIDs, [200])
        XCTAssertEqual(control.managedHogDeviceIDs, [200])

        let unavailExp = expectation(description: "unavailable device callback")
        var observedMissingUID: String?
        control.onTargetDeviceUnavailable = { uid in
            observedMissingUID = uid
            unavailExp.fulfill()
        }

        // Unplug USB DAC 200
        hal.aliveDevices.remove(200)
        hal.deviceIDs.removeAll { $0 == 200 }
        hal.triggerDeviceListChange()

        wait(for: [unavailExp], timeout: 2.0)
        XCTAssertEqual(observedMissingUID, "uid-usb-dac")
        XCTAssertTrue(control.managedRateDeviceIDs.isEmpty, "Dead device lease must be cleaned up")
        XCTAssertTrue(control.managedHogDeviceIDs.isEmpty, "Dead device hog lease must be cleaned up")
    }
}

private final class MockCoreAudioHAL: CoreAudioHALBackend, @unchecked Sendable {
    var defaultDeviceID: AudioDeviceID? = 100
    var deviceIDs: [AudioDeviceID] = [100, 200]
    var uids: [AudioDeviceID: String] = [100: "mock-uid-100", 200: "mock-uid-200"]
    var names: [AudioDeviceID: String] = [:]
    var outputChannels: [AudioDeviceID: Int] = [100: 2, 200: 2]
    var transports: [AudioDeviceID: String] = [100: "built-in", 200: "usb"]
    var aliveDevices: Set<AudioDeviceID> = [100, 200]
    var latencies: [AudioDeviceID: Double] = [100: 0.004, 200: 0.010]
    var sampleRates: [AudioDeviceID: Double] = [100: 48000, 200: 44100]
    var supportedRanges: [ClosedRange<Double>] = [44100...44100, 48000...48000, 88200...88200, 96000...96000]
    var hogOwners: [AudioDeviceID: pid_t] = [100: -1, 200: -1]
    var hogSettable = true
    var setHogCallCount = 0
    var failSetRateDevices: Set<AudioDeviceID> = []
    var failReadRateDevices: Set<AudioDeviceID> = []
    var failReleaseHogDevices: Set<AudioDeviceID> = []
    var ignoreReleaseWriteDevices: Set<AudioDeviceID> = []
    var nilReadbackAfterAcquireHogDevices: Set<AudioDeviceID> = []
    var nilReadbackAfterReleaseHogDevices: Set<AudioDeviceID> = []
    private var pendingNilHogReadback: Set<AudioDeviceID> = []
    private var listenerHandler: (@Sendable () -> Void)?
    private var deviceListHandler: (@Sendable () -> Void)?
    private var aliveHandlers: [AudioDeviceID: @Sendable () -> Void] = [:]
    private let token = NSObject()
    private let listToken = NSObject()

    func rate(for deviceID: AudioDeviceID) -> Double { sampleRates[deviceID] ?? 48000 }
    func setRate(_ rate: Double, for deviceID: AudioDeviceID) { sampleRates[deviceID] = rate }
    func hogOwner(for deviceID: AudioDeviceID) -> pid_t { hogOwners[deviceID] ?? -1 }
    func setHogOwner(_ pid: pid_t, for deviceID: AudioDeviceID) { hogOwners[deviceID] = pid }

    func defaultOutputDeviceID() -> AudioDeviceID? { defaultDeviceID }
    func allDeviceIDs() -> [AudioDeviceID] { deviceIDs }
    func deviceUID(for deviceID: AudioDeviceID) -> String? { uids[deviceID] }
    func deviceName(for deviceID: AudioDeviceID) -> String? { names[deviceID] ?? "Mock DAC \(deviceID)" }
    func outputChannelCount(for deviceID: AudioDeviceID) -> Int { outputChannels[deviceID] ?? 2 }
    func transportType(for deviceID: AudioDeviceID) -> String { transports[deviceID] ?? "other" }
    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool { aliveDevices.contains(deviceID) }
    func outputLatencySeconds(for deviceID: AudioDeviceID) -> Double { latencies[deviceID] ?? 0 }
    func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        failReadRateDevices.contains(deviceID) ? nil : rate(for: deviceID)
    }
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool {
        if failSetRateDevices.contains(deviceID) { return false }
        sampleRates[deviceID] = rate
        return true
    }
    func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] { supportedRanges }
    func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? {
        if pendingNilHogReadback.remove(deviceID) != nil {
            return nil
        }
        return hogOwner(for: deviceID)
    }
    func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool { hogSettable }
    func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool {
        setHogCallCount += 1
        if pid == -1 && failReleaseHogDevices.contains(deviceID) {
            return false
        }
        if pid != -1 && nilReadbackAfterAcquireHogDevices.contains(deviceID) {
            pendingNilHogReadback.insert(deviceID)
        }
        if pid == -1 && nilReadbackAfterReleaseHogDevices.contains(deviceID) {
            pendingNilHogReadback.insert(deviceID)
        }
        if pid == -1 && ignoreReleaseWriteDevices.contains(deviceID) {
            return true
        }
        hogOwners[deviceID] = pid
        return true
    }
    func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        listenerHandler = handler
        return token
    }
    func removeDefaultOutputDeviceListener(_ token: AnyObject) {
        listenerHandler = nil
    }
    func addDeviceListListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        deviceListHandler = handler
        return listToken
    }
    func removeDeviceListListener(_ token: AnyObject) {
        deviceListHandler = nil
    }
    func addDeviceAliveListener(for deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> AnyObject? {
        aliveHandlers[deviceID] = handler
        return NSNumber(value: deviceID)
    }
    func removeDeviceAliveListener(_ token: AnyObject, from deviceID: AudioDeviceID) {
        aliveHandlers.removeValue(forKey: deviceID)
    }
    func triggerDefaultDeviceChange() {
        listenerHandler?()
    }
    func triggerDeviceListChange() {
        deviceListHandler?()
    }
    func triggerDeviceAliveChange(for deviceID: AudioDeviceID) {
        aliveHandlers[deviceID]?()
    }
}
