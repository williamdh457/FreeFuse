import CoreGraphics
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

/// Renders a frame through the full pipeline into an offscreen texture (CLI, previews, PiP burn-in).
public final class OffscreenRenderer {
    let ctx = MetalContext.shared
    public let renderer = VideoRenderer()
    public init() {}

    public func render(_ frame: VideoFrame, display: DisplayCapabilities = .init(headroom: 1), size: CGSize? = nil,
                       overlay: ((MTLRenderCommandEncoder, OutputConfig) -> Void)? = nil) throws -> CGImage {
        let cfg = renderer.outputConfig(for: frame.color, display: display)
        let ds = size ?? renderer.effectiveDisplaySize(for: frame)
        let w = Int(ds.width.rounded()), h = Int(ds.height.rounded())
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: cfg.pixelFormat, width: w, height: h, mipmapped: false)
        d.usage = [.renderTarget, .shaderRead]; d.storageMode = .shared
        let tex = ctx.device.makeTexture(descriptor: d)!
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = tex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        rp.colorAttachments[0].storeAction = .store
        let cb = ctx.queue.makeCommandBuffer()!
        let enc = cb.makeRenderCommandEncoder(descriptor: rp)!
        let dx = Float(min(1, max(-1, renderer.settings.panOffset.x.isFinite ? renderer.settings.panOffset.x : 0))) * 0.5
        let dy = Float(min(1, max(-1, renderer.settings.panOffset.y.isFinite ? renderer.settings.panOffset.y : 0))) * 0.5
        let keep = try renderer.encode(frame, encoder: enc, target: cfg, display: display, rect: SIMD4(-1 + dx, -1 + dy, 1 + dx, 1 + dy))
        overlay?(enc, cfg)
        enc.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        _ = keep
        return try Self.image(from: tex, config: cfg)
    }

    static func image(from tex: MTLTexture, config: OutputConfig) throws -> CGImage {
        let w = tex.width, h = tex.height
        let bpp = config.pixelFormat == .rgba16Float ? 8 : 4
        var bytes = [UInt8](repeating: 0, count: w * h * bpp)
        tex.getBytes(&bytes, bytesPerRow: w * bpp, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        let info: CGBitmapInfo = config.pixelFormat == .rgba16Float
            ? CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder16Little.rawValue)
            : CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        let provider = CGDataProvider(data: Data(bytes) as CFData)!
        guard let img = CGImage(width: w, height: h, bitsPerComponent: bpp == 8 ? 16 : 8, bitsPerPixel: bpp * 8, bytesPerRow: w * bpp,
                                space: config.colorSpace, bitmapInfo: info, provider: provider, decode: nil,
                                shouldInterpolate: false, intent: .defaultIntent) else {
            throw NSError(domain: "FuseCore", code: 3, userInfo: [NSLocalizedDescriptionKey: "CGImage failed"])
        }
        return img
    }

    /// Writes an 8-bit PNG. SDR output is written untouched (raw code values, tagged);
    /// float output is colour-converted to sRGB by CoreGraphics.
    public static func writePNG(_ img: CGImage, to url: URL) throws {
        var out = img
        if img.bitsPerComponent != 8 {
            let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
            let c = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            c.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            out = c.makeImage()!
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, out, nil)
        CGImageDestinationFinalize(dest)
    }
}
