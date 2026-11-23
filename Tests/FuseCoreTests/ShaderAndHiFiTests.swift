import CoreAudio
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

        let cbCAS0 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outCAS0 = pipeline.process(
            sourceTexture: sdrSrc,
            targetFormat: .bgra8Unorm_srgb,
            settings: PostProcessSettings(sharpenCAS: true, casStrength: 0.0),
            lumaScale: 1.0,
            colorSpaceMode: 0.0,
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
            lumaScale: 1.0,
            colorSpaceMode: 0.0,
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
            lumaScale: 1.0,
            colorSpaceMode: 0.0,
            commandBuffer: cbAnime
        )
        cbAnime.commit()
        cbAnime.waitUntilCompleted()
        let outAnimePixels = readBGRA8(try copyToShared(outAnime, device: ctx.device, queue: ctx.queue))
        XCTAssertNotEqual(outAnimePixels, sdrPixels, "Anime line enhancement should modify edge pixels")

        // 2. EDR .rgba16Float: CAS strength == 0 is identity; CAS strength > 0 sharpens HDR >1.0; Deband skips 8-bit dither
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
            lumaScale: 3.0,
            colorSpaceMode: 1.0,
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
            lumaScale: 3.0,
            colorSpaceMode: 1.0,
            commandBuffer: cbEDRCAS
        )
        cbEDRCAS.commit()
        cbEDRCAS.waitUntilCompleted()
        let outEDRCASPixels = readRGBA16F(try copyToShared(outEDRCAS, device: ctx.device, queue: ctx.queue))
        let maxSharpDiff = zip(edrPixels, outEDRCASPixels).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(maxSharpDiff, 0.01, "CAS with lumaScale=3.0 must sharpen EDR >1.0 edges without collapsing amp")

        // Flat HDR texture with Deband enabled should not inject 8-bit dither noise when colorSpaceMode == 1.0
        let flatHDR = try makeTestTexture(device: ctx.device, format: .rgba16Float, width: 16, height: 16)
        let flatPixels = (0..<(16 * 16)).flatMap { _ -> [Float] in [2.0, 2.0, 2.0, 1.0] }
        writeRGBA16F(flatHDR, pixels: flatPixels)
        let cbFlatDeband = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let outFlatDeband = pipeline.process(
            sourceTexture: flatHDR,
            targetFormat: .rgba16Float,
            settings: PostProcessSettings(deband: true, debandStrength: 0.8),
            lumaScale: 3.0,
            colorSpaceMode: 1.0,
            commandBuffer: cbFlatDeband
        )
        cbFlatDeband.commit()
        cbFlatDeband.waitUntilCompleted()
        let outFlatPixels = readRGBA16F(try copyToShared(outFlatDeband, device: ctx.device, queue: ctx.queue))
        let maxFlatDiff = zip(flatPixels, outFlatPixels).map { abs($0 - $1) }.max() ?? 0
        XCTAssertLessThan(maxFlatDiff, 1e-3, "8-bit triNoise must be disabled in EDR colorSpaceMode=1.0")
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
        let control = CoreAudioHardwareControl()
        if let info = control.defaultOutputDeviceInfo() {
            XCTAssertFalse(info.name.isEmpty)
            XCTAssertGreaterThan(info.currentRate, 0)
            XCTAssertFalse(info.supportedRanges.isEmpty)
        }
    }

    func testCoreAudioMockHogModeAndDeviceLifecycle() {
        let hal = MockCoreAudioHAL()
        let control = CoreAudioHardwareControl(hal: hal)

        // 1. Consecutive track changes on same device must NOT toggle off Hog mode
        let s1 = control.matchSampleRate(44100, exclusive: true)
        XCTAssertTrue(s1.matched)
        XCTAssertTrue(s1.exclusive)
        XCTAssertEqual(hal.hogOwner, getpid())
        XCTAssertEqual(hal.setHogCallCount, 1)

        let s2 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s2.matched)
        XCTAssertTrue(s2.exclusive)
        XCTAssertEqual(hal.hogOwner, getpid())
        XCTAssertEqual(hal.setHogCallCount, 1, "Must not re-write getpid() when already owning hog mode")

        // 2. External sample rate change must NOT be clobbered on restore
        hal.sampleRate = 88200 // changed externally away from applied 96000
        control.restore()
        XCTAssertEqual(hal.sampleRate, 88200, "External rate change must not be overwritten on restore")
        XCTAssertEqual(hal.hogOwner, -1)

        // 3. Third-party process owner rejection
        hal.sampleRate = 48000
        hal.hogOwner = 99999
        hal.setHogCallCount = 0
        let s3 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s3.matched)
        XCTAssertFalse(s3.exclusive)
        XCTAssertEqual(hal.setHogCallCount, 0)
        XCTAssertEqual(hal.hogOwner, 99999)
        control.restore()

        // 4. Restore failure retention (both rate and hog)
        hal.sampleRate = 48000
        hal.hogOwner = -1
        let s4 = control.matchSampleRate(96000, exclusive: true)
        XCTAssertTrue(s4.matched)
        XCTAssertTrue(s4.exclusive)
        XCTAssertEqual(hal.sampleRate, 96000)
        XCTAssertEqual(hal.hogOwner, getpid())

        hal.failSetRate = true
        hal.failReleaseHog = true
        control.restore()
        XCTAssertEqual(hal.sampleRate, 96000)
        XCTAssertEqual(hal.hogOwner, getpid())

        // Subsequent restore succeeds once HAL stops failing (proving saved state was retained)
        hal.failSetRate = false
        hal.failReleaseHog = false
        control.restore()
        XCTAssertEqual(hal.sampleRate, 48000)
        XCTAssertEqual(hal.hogOwner, -1)

        // 5. Read failure after set must NOT fabricate targetHz
        hal.sampleRate = 48000
        hal.failReadRate = true
        let s5 = control.matchSampleRate(96000, exclusive: false)
        XCTAssertFalse(s5.matched)
        XCTAssertNotEqual(s5.hardwareRateHz, 96000)
        hal.failReadRate = false
        control.restore()

        // 6. Default output device change listener cleans up and notifies
        hal.sampleRate = 48000
        _ = control.matchSampleRate(96000, exclusive: true)
        let deviceChangeExp = expectation(description: "default output device change notification")
        control.onDefaultOutputDeviceChange = {
            deviceChangeExp.fulfill()
        }
        hal.defaultDeviceID = 200
        hal.triggerDefaultDeviceChange()
        wait(for: [deviceChangeExp], timeout: 2.0)
        XCTAssertEqual(hal.hogOwner, -1)
    }
}

private final class MockCoreAudioHAL: CoreAudioHALBackend, @unchecked Sendable {
    var defaultDeviceID: AudioDeviceID = 100
    var sampleRate: Double = 48000
    var supportedRanges: [ClosedRange<Double>] = [44100...44100, 48000...48000, 88200...88200, 96000...96000]
    var hogOwner: pid_t = -1
    var hogSettable = true
    var setHogCallCount = 0
    var failSetRate = false
    var failReadRate = false
    var failReleaseHog = false
    private var listenerHandler: (@Sendable () -> Void)?
    private let token = NSObject()

    func defaultOutputDeviceID() -> AudioDeviceID? { defaultDeviceID }
    func deviceName(for deviceID: AudioDeviceID) -> String? { "Mock DAC \(deviceID)" }
    func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        failReadRate ? nil : sampleRate
    }
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool {
        if failSetRate { return false }
        sampleRate = rate
        return true
    }
    func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] { supportedRanges }
    func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? { hogOwner }
    func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool { hogSettable }
    func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool {
        setHogCallCount += 1
        if pid == -1 && failReleaseHog {
            return false
        }
        hogOwner = pid
        return true
    }
    func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        listenerHandler = handler
        return token
    }
    func removeDefaultOutputDeviceListener(_ token: AnyObject) {
        listenerHandler = nil
    }
    func triggerDefaultDeviceChange() {
        listenerHandler?()
    }
}
