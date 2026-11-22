import XCTest
import Metal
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
        XCTAssertEqual(AnimeEnhancementMode.fast.title, "Anime4K 快速")
        XCTAssertEqual(AnimeEnhancementMode.hq.title, "Anime4K 高画质")
    }

    func testShaderPipelineOffscreenFormatsAndModes() throws {
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)

        for format in [MTLPixelFormat.bgra8Unorm, .rgba16Float] {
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
            pipeline.renderToDrawable(texture: outHQ, encoder: enc, format: format, rect: SIMD4<Float>(-1, -1, 1, 1))
            enc.endEncoding()
            cbBlit.commit()
            cbBlit.waitUntilCompleted()
            XCTAssertEqual(cbBlit.status, .completed)
        }
    }

    func testCustomMetalShaderValidAndInvalidFallback() throws {
        let ctx = MetalContext.shared
        let pipeline = ShaderPipeline(context: ctx)
        let src = try makeTestTexture(device: ctx.device, format: .bgra8Unorm)

        let tmpDir = FileManager.default.temporaryDirectory
        let shaderURL = tmpDir.appendingPathComponent("ff_test_custom_\(UUID().uuidString).metal")
        defer { try? FileManager.default.removeItem(at: shaderURL) }

        let validSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VSOut { float4 pos [[position]]; float2 uv; };
        fragment float4 customPostFragment(VSOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
            float3 c = tex.sample(s, in.uv).rgb;
            return float4(c * 0.9, 1.0);
        }
        """
        try validSource.write(to: shaderURL, atomically: true, encoding: .utf8)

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

        // Overwrite with invalid Metal syntax and bump mtime so hot-reload triggers
        let invalidSource = "this is not valid metal shader code !!!"
        try invalidSource.write(to: shaderURL, atomically: true, encoding: .utf8)
        let future = Date().addingTimeInterval(2)
        try FileManager.default.setAttributes([.modificationDate: future], ofItemAtPath: shaderURL.path)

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
        XCTAssertTrue(out2 === src)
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
}
