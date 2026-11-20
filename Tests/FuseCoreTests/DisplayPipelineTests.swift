import CFFmpeg
import CoreGraphics
import Metal
import XCTest
@testable import FuseCore

final class DisplayPipelineTests: XCTestCase {
    private func gray(_ code: UInt8) throws -> VideoFrame {
        let f = Frame()
        f.ptr.pointee.width = 64; f.ptr.pointee.height = 64
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        for p in 0..<3 {
            let h = p == 0 ? 64 : 32, w = p == 0 ? 64 : 32
            let base = try XCTUnwrap(f.ptr.pointee.data_ptr(p))
            for y in 0..<h { base.advanced(by: y * Int(f.ptr.pointee.linesize_at(p))).initialize(repeating: p == 0 ? code : 128, count: w) }
        }
        var c = ColorInfo(); c.primaries = .bt709; c.matrix = .bt709; c.fullRange = true
        return VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c)
    }

    func testSpatialUpscalingPreservesFlatGray() throws {
        guard VideoEnhancer.supported else { throw XCTSkip("MetalFX unavailable") }
        let ctx = MetalContext.shared
        let renderer = VideoRenderer(), enhancer = VideoEnhancer()
        for code: UInt8 in [16, 64, 128, 192, 235] {
            let frame = try gray(code), caps = DisplayCapabilities(headroom: 1)
            let cfg = renderer.outputConfig(for: frame.color, display: caps)
            let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            var keep: [Any] = []
            let texture = try XCTUnwrap(enhancer.upscale(frame, renderer: renderer, cfg: cfg, caps: caps,
                                                       target: CGSize(width: 128, height: 128), cb: cb, keep: &keep))
            let buffer = try XCTUnwrap(ctx.device.makeBuffer(length: 128 * 128 * 4, options: .storageModeShared))
            let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 128, height: 128, depth: 1), to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: 128 * 4, destinationBytesPerImage: 128 * 128 * 4)
            blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            XCTAssertNil(cb.error)
            let bytes = buffer.contents().assumingMemoryBound(to: UInt8.self)
            for channel in 0..<3 {
                XCTAssertEqual(Int(bytes[(64 * 128 + 64) * 4 + channel]), Int(code), accuracy: 2,
                               "MetalFX changed uniform gray \(code)")
            }
            withExtendedLifetime(keep) {}
        }
    }

    func testEDRSurfaceSurvivesTemporaryUnitHeadroom() {
        let renderer = VideoRenderer()
        var c = ColorInfo(); c.transfer = .pq; c.primaries = .bt2020
        // A capable display can temporarily report current headroom 1 (brightness / EDR ramp).
        // Keep the surface/color space stable while adapting the pixels to the current range.
        let normal = renderer.outputConfig(for: c, display: .init(headroom: 2, edrAllowed: true))
        let limited = renderer.outputConfig(for: c, display: .init(headroom: 1, edrAllowed: true))
        XCTAssertEqual(normal, limited)
        XCTAssertTrue(limited.wantsEDR)
        XCTAssertFalse(renderer.outputConfig(for: c, display: .init(headroom: 1, edrAllowed: false)).wantsEDR)
    }
}
