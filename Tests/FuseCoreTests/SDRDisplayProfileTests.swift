import CoreGraphics
import Foundation
import XCTest
@testable import FuseCore

final class SDRDisplayProfileTests: XCTestCase {
    func testProfilesValidateAndCreateColorSyncConversion() throws {
        let sRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let data = try XCTUnwrap(sRGB.copyICCData()) as Data
        let display = try SDRDisplayProfileStore.colorSpace(from: data)
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        XCTAssertNotNil(CGColorConversionInfo(src: p3, dst: display))
        let gray = try XCTUnwrap(CGColor(colorSpace: p3, components: [0.45, 0.45, 0.45, 1]))
        let converted = try XCTUnwrap(gray.converted(to: display, intent: .relativeColorimetric, options: nil))
        let rgb = try XCTUnwrap(converted.components)
        XCTAssertEqual(rgb[0], rgb[1], accuracy: 0.005)
        XCTAssertEqual(rgb[1], rgb[2], accuracy: 0.005)
    }

    func testRejectsNonDisplayAndMismatchedSizeAndPersistsCopy() throws {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let original = try XCTUnwrap(colorSpace.copyICCData()) as Data
        var wrongClass = original
        wrongClass.replaceSubrange(12..<16, with: "prtr".utf8)
        XCTAssertThrowsError(try SDRDisplayProfileStore.colorSpace(from: wrongClass))
        XCTAssertThrowsError(try SDRDisplayProfileStore.colorSpace(from: original + Data([0])))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("Calibrated.icm")
        try original.write(to: file)
        let store = SDRDisplayProfileStore(directory: folder.appendingPathComponent("managed"))
        let selection = try store.importFile(at: file)
        XCTAssertEqual(selection.name, "Calibrated")
        try FileManager.default.removeItem(at: file)
        XCTAssertEqual(try store.load(selection).model, .rgb)
        XCTAssertThrowsError(try store.load(.init(id: "../Invalid", name: "Invalid")))
    }

    func testProfilePassSupportsSRGBPixelFormatAndDisplayP3() throws {
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = MetalContext.shared
        let pass = try SDRDisplayProfilePass(space: p3, context: ctx)
        for fmt in [MTLPixelFormat.bgra8Unorm, MTLPixelFormat.bgra8Unorm_srgb] {
            for cs in [CGColorSpace.sRGB, CGColorSpace.displayP3, CGColorSpace.itur_2020_sRGBGamma] {
                let cfg = OutputConfig(pixelFormat: fmt, colorSpaceName: cs as String, wantsEDR: false)
                let prepared = try XCTUnwrap(pass.prepare(config: cfg, width: 32, height: 32, device: ctx.device))
                let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].texture = prepared.1
                rpd.colorAttachments[0].loadAction = .clear
                rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.5, 0.25, 0.1, 1)
                rpd.colorAttachments[0].storeAction = .store
                cb.makeRenderCommandEncoder(descriptor: rpd)?.endEncoding()
                pass.encode(conversion: prepared.0, source: prepared.1, destination: prepared.2, commandBuffer: cb)
                cb.commit()
                cb.waitUntilCompleted()
                XCTAssertEqual(cb.status, .completed)
            }
        }
        if case .failed = pass.prepareResult(config: OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false), width: 9000, height: 32, device: ctx.device) {
            // expected diagnostic failure for oversized surface
        } else {
            XCTFail("Expected .failed outcome for oversized ICC pass surface")
        }
    }
}
