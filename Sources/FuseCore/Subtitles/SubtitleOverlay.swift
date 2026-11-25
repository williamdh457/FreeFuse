import CoreGraphics
import Foundation
import Metal
import simd

/// Composites the active subtitle track over the video (libass atlas or bitmap rects), HDR-aware.
public final class SubtitleOverlay: VideoOverlayRenderer, @unchecked Sendable {
    struct Quad { var rect: SIMD4<Float>; var uv: SIMD4<Float>; var color: SIMD4<Float> }
    struct Uniforms { var gamut: simd_float4x4; var p: SIMD4<Float> }

    public var track: SubtitleTrack? {
        didSet { track?.ass.setStyle(style); lastKey = ""; lastPreparedMs = Int64.min; quads = []; lastBitmapID = nil; stateDirty = true }
    }
    public var delay: Double = 0 { didSet { if delay != oldValue { lastPreparedMs = Int64.min; stateDirty = true } } }
    public var visible = true { didSet { if visible != oldValue { stateDirty = true } } }
    public var style = SubtitleStyle() {
        didSet { track?.ass.setStyle(style); lastKey = ""; lastPreparedMs = Int64.min; stateDirty = true }
    }
    public var storageSize = CGSize(width: 1920, height: 1080) {
        didSet { if storageSize != oldValue { lastKey = ""; lastPreparedMs = Int64.min; stateDirty = true } }
    }
    /// All referenced overlays must be encoded earlier in the same pass.
    public weak var stackAbove: SubtitleOverlay?
    var honorsEncodedPosition = false
    public var avoidDrawingOver: [SubtitleOverlay] = []
    private var drawnBounds: CGRect = .null
    private let ctx = MetalContext.shared
    private var atlas: MTLTexture?
    private var quads: [Quad] = []
    private var lastKey = ""
    private var lastPreparedMs: Int64 = Int64.min
    private var bitmapTextures: [MTLTexture] = []
    private var bitmapQuads: [Quad] = []
    private var lastBitmapID: UInt64?
    private var stateDirty = false
    private var hadPresentedContent = false
    private var preparedRevision: UInt64 = 0
    private var presentedRevision: UInt64 = 0

    public init() {}

    func invalidatePreparedContent() {
        lastPreparedMs = Int64.min
        stateDirty = true
    }

    /// Marks the currently prepared subtitle revision as committed to a drawable.
    /// Keeps pending redraw alive if a frame skipped drawing (e.g. `nextDrawable() == nil`).
    public func markPresented() {
        presentedRevision = preparedRevision
    }

    /// Checks whether the subtitle overlay needs a redraw at `time` without forcing unnecessary full-frame redraws
    /// on 60/120 Hz displays during static or empty subtitle periods.
    public func prepareIfChanged(at time: Double, viewport: CGSize, videoRect: CGRect) -> Bool {
        if !visible || track == nil {
            if hadPresentedContent || stateDirty {
                preparedRevision &+= 1
                stateDirty = false
            }
            return preparedRevision != presentedRevision
        }
        guard let track else { return preparedRevision != presentedRevision }
        let t = time - delay
        if track.isBitmap {
            let sub = track.bitmap(at: t)
            let key = "\(viewport)\(videoRect)"
            if stateDirty || sub?.id != lastBitmapID || (sub != nil && key != lastKey) {
                preparedRevision &+= 1
                stateDirty = false
            }
            return preparedRevision != presentedRevision
        }
        let fw = Int(videoRect.width.rounded()), fh = Int(videoRect.height.rounded())
        guard fw > 0, fh > 0 else { return preparedRevision != presentedRevision }
        let ms = Int64(t * 1000)
        let key = "\(fw)x\(fh)-\(viewport.width)x\(viewport.height)-\(videoRect.origin.x),\(videoRect.origin.y)"
        var didChange = stateDirty || key != lastKey
        track.ass.render(ms: ms, frameWidth: fw, frameHeight: fh,
                         storageWidth: Int(storageSize.width), storageHeight: Int(storageSize.height)) { images, changed in
            if changed != 0 || key != lastKey || stateDirty {
                lastKey = key
                rebuild(images, viewport: viewport, videoRect: videoRect)
                didChange = true
            }
            lastPreparedMs = ms
        }
        if didChange {
            preparedRevision &+= 1
            stateDirty = false
        }
        return preparedRevision != presentedRevision
    }

    public func encodeOverlay(encoder: MTLRenderCommandEncoder, target: OutputConfig, viewport: CGSize, videoRect: CGRect, time: Double) {
        drawnBounds = .null
        guard visible, let track else {
            hadPresentedContent = false
            return
        }
        let t = time - delay
        let linear = target.pixelFormat != .bgra8Unorm          // rgba16Float (HDR) or *_srgb (tone-mapped SDR)
        // hdrBrightness only applies on EDR output (keeps subtitles below HDR highlights). On an SDR panel the HDR video is
        // tone-mapped so reference white = 1.0; dimming subtitles there made them look grey next to SDR playback (ΔE 4.7).
        let gain: Float = target.wantsEDR ? Float(style.hdrBrightness) : 1
        let targetPrimaries = target.primaries
        let sdrGamutConvert: Float = (!linear && targetPrimaries != .bt709) ? 1 : 0
        var u = Uniforms(gamut: ColorMath.float4x4(ColorMath.gamut(from: .bt709, to: targetPrimaries)),
                         p: SIMD4(linear ? 1 : 0, gain, sdrGamutConvert, 0))
        if track.isBitmap {
            drawBitmap(track: track, t: t, encoder: encoder, target: target, viewport: viewport, videoRect: videoRect, u: &u)
            return
        }
        let fw = Int(videoRect.width.rounded()), fh = Int(videoRect.height.rounded())
        let ms = Int64(t * 1000)
        let key = "\(fw)x\(fh)-\(viewport.width)x\(viewport.height)-\(videoRect.origin.x),\(videoRect.origin.y)"
        if ms != lastPreparedMs || key != lastKey || stateDirty {
            track.ass.render(ms: ms, frameWidth: fw, frameHeight: fh,
                             storageWidth: Int(storageSize.width), storageHeight: Int(storageSize.height)) { images, changed in
                if changed != 0 || key != lastKey || stateDirty {
                    lastKey = key
                    rebuild(images, viewport: viewport, videoRect: videoRect)
                }
                lastPreparedMs = ms
            }
            stateDirty = false
        }
        hadPresentedContent = !quads.isEmpty
        guard !quads.isEmpty, let atlas, let pipe = try? ctx.overlayPipeline(format: target.pixelFormat, vertex: "subVertex", fragment: "subAlphaFragment") else { return }
        encoder.setRenderPipelineState(pipe)
        let layout = position(quads, viewport: viewport, videoRect: videoRect, avoidOverlap: true)
        guard !layout.isEmpty else { return }
        let uploaded = layout.withUnsafeBytes { bytes -> Bool in
            // Complex ASS scripts can produce hundreds of glyph/outline rectangles.
            // Metal's setVertexBytes is limited to 4 KiB; larger batches need a real buffer.
            if bytes.count <= 4096 { encoder.setVertexBytes(bytes.baseAddress!, length: bytes.count, index: 0); return true }
            guard let buffer = ctx.device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared) else { return false }
            encoder.setVertexBuffer(buffer, offset: 0, index: 0); return true
        }
        guard uploaded else { return }
        encoder.setFragmentTexture(atlas, index: 0)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: layout.count)
    }

    private func position(_ source: [Quad], viewport: CGSize, videoRect: CGRect, avoidOverlap: Bool = false) -> [Quad] {
        guard !source.isEmpty, viewport.width > 0, viewport.height > 0 else { return [] }
        func rect(_ q: Quad) -> CGRect {
            let r = q.rect
            return CGRect(x: CGFloat(r.x + 1) * viewport.width / 2, y: CGFloat(r.y + 1) * viewport.height / 2,
                          width: CGFloat(r.z - r.x) * viewport.width / 2, height: CGFloat(r.w - r.y) * viewport.height / 2)
        }
        var result = source
        var bounds = CGRect.null
        for q in result { bounds = bounds.union(rect(q)) }
        if !honorsEncodedPosition, let other = stackAbove?.drawnBounds, !other.isNull, bounds.intersects(other) {
            let shift = min(max(0, videoRect.maxY - bounds.maxY),
                            max(0, other.maxY - bounds.minY + videoRect.height * 0.012))
            let ndcShift = Float(2 * shift / viewport.height)
            for i in result.indices { result[i].rect += SIMD4(0, ndcShift, 0, ndcShift) }
            bounds = bounds.offsetBy(dx: 0, dy: shift)
        }
        if avoidOverlap && !avoidDrawingOver.isEmpty {
            let padding = videoRect.height * 0.01
            let blocked = avoidDrawingOver.map(\.drawnBounds).filter { !$0.isNull }.map {
                $0.insetBy(dx: -padding, dy: -padding)
            }
            if !blocked.isEmpty {
                result.removeAll { q in blocked.contains { $0.intersects(rect(q)) } }
            }
        }
        drawnBounds = bounds
        return result
    }

    /// Shelf-packs all libass bitmaps of this frame into one R8 atlas and builds instanced quads.
    private func rebuild(_ images: [AssBitmap], viewport: CGSize, videoRect: CGRect) {
        quads.removeAll(keepingCapacity: true)
        guard !images.isEmpty else { return }
        var size = atlas?.width ?? 1024
        func pack(_ size: Int) -> [(Int, Int)]? {
            var x = 0, y = 0, rowH = 0, out: [(Int, Int)] = []
            for im in images {
                if x + im.w + 1 > size { x = 0; y += rowH + 1; rowH = 0 }
                if y + im.h + 1 > size || im.w + 1 > size { return nil }
                out.append((x, y)); x += im.w + 1; rowH = max(rowH, im.h)
            }
            return out
        }
        var placement = pack(size)
        while placement == nil && size < 8192 { size *= 2; placement = pack(size) }
        guard let placement else { return }
        do { // The previous atlas may still be referenced by an in-flight GPU command buffer.
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: size, height: size, mipmapped: false)
            d.storageMode = .shared; d.usage = .shaderRead
            atlas = ctx.device.makeTexture(descriptor: d)
        }
        guard let atlas else { return }
        let W = Double(viewport.width), H = Double(viewport.height), fs = Float(size)
        for (im, (ax, ay)) in zip(images, placement) {
            atlas.replace(region: MTLRegionMake2D(ax, ay, im.w, im.h), mipmapLevel: 0, withBytes: im.bitmap, bytesPerRow: im.stride)
            // libass coords: top-left origin inside video rect; drawable NDC: bottom-left origin
            let x0 = Double(videoRect.minX) + Double(im.x), x1 = x0 + Double(im.w)
            let yTop = Double(videoRect.maxY) - Double(im.y), yBot = yTop - Double(im.h)
            let c = im.color
            let color = SIMD4<Float>(Float((c >> 24) & 0xFF) / 255, Float((c >> 16) & 0xFF) / 255, Float((c >> 8) & 0xFF) / 255, Float(255 - (c & 0xFF)) / 255)
            quads.append(Quad(rect: SIMD4(Float(x0 / W * 2 - 1), Float(yBot / H * 2 - 1), Float(x1 / W * 2 - 1), Float(yTop / H * 2 - 1)),
                              uv: SIMD4(Float(ax) / fs, Float(ay) / fs, Float(ax + im.w) / fs, Float(ay + im.h) / fs), color: color))
        }
    }

    private func drawBitmap(track: SubtitleTrack, t: Double, encoder: MTLRenderCommandEncoder, target: OutputConfig, viewport: CGSize, videoRect: CGRect, u: inout Uniforms) {
        guard let sub = track.bitmap(at: t) else {
            lastBitmapID = nil
            hadPresentedContent = false
            return
        }
        if sub.id != lastBitmapID || lastKey != "\(viewport)\(videoRect)" {
            lastBitmapID = sub.id; lastKey = "\(viewport)\(videoRect)"
            bitmapTextures = []; bitmapQuads = []
            let W = Double(viewport.width), H = Double(viewport.height)
            for (r, position) in sub.positionedRects(in: videoRect, style: style) {
                let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: r.w, height: r.h, mipmapped: false)
                d.storageMode = .shared
                guard let tex = ctx.device.makeTexture(descriptor: d) else { continue }
                let rgba = r.rgba
                guard rgba.count == r.w * r.h * 4 else { continue }
                rgba.withUnsafeBytes { tex.replace(region: MTLRegionMake2D(0, 0, r.w, r.h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: r.w * 4) }
                let x0 = Double(position.minX), x1 = Double(position.maxX)
                let yTop = Double(position.maxY), yBot = Double(position.minY)
                bitmapTextures.append(tex)
                bitmapQuads.append(Quad(rect: SIMD4(Float(x0 / W * 2 - 1), Float(yBot / H * 2 - 1), Float(x1 / W * 2 - 1), Float(yTop / H * 2 - 1)),
                                        uv: SIMD4(0, 0, 1, 1), color: SIMD4(1, 1, 1, 1)))
            }
        }
        hadPresentedContent = !bitmapQuads.isEmpty
        guard let pipe = try? ctx.overlayPipeline(format: target.pixelFormat, vertex: "subVertex", fragment: "subRGBAFragment") else { return }
        encoder.setRenderPipelineState(pipe)
        encoder.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        let positioned = position(bitmapQuads, viewport: viewport, videoRect: videoRect)
        for (tex, q) in zip(bitmapTextures, positioned) {
            var qq = q
            encoder.setVertexBytes(&qq, length: MemoryLayout<Quad>.stride, index: 0)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
    }
}
