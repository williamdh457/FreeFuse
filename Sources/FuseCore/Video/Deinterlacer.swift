import CFFmpeg
import CoreVideo
import Foundation
import Metal

public enum DeinterlaceMode: String, Sendable, CaseIterable {
    case off, yadif, bwdif, linear
}

/// Pure-Metal GPU YADIF compute deinterlacer operating directly on VideoToolbox `CVPixelBuffer`s
/// via `CVMetalTextureCache` + `CVPixelBufferPool` (zero CPU readback).
/// Used for VideoToolbox hardware frames so they stay on the GPU and avoid Homebrew FFmpeg 9.0.2's
/// `vf_yadif_videotoolbox.m` autorelease-vs-objc_release crash bug.
private final class MetalYadifDeinterlacer {
    private struct YadifParams {
        var width: UInt32
        var height: UInt32
        var parity: UInt32
        var isSecond: UInt32
        var skipSpatial: UInt32
    }

    private struct QueuedFrame {
        let pb: CVPixelBuffer
        let pts: Double
        let duration: Double
        let tff: Bool
    }

    private struct PoolKey: Hashable {
        let width: Int
        let height: Int
        let format: OSType
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct YadifParams {
        uint width;
        uint height;
        uint parity;
        uint isSecond;
        uint skipSpatial;
    };

    static inline float4 readClamped(texture2d<float, access::read> tex, int x, int y, int w, int h) {
        uint cx = uint(clamp(x, 0, w - 1));
        uint cy = uint(clamp(y, 0, h - 1));
        return tex.read(uint2(cx, cy));
    }

    static inline float scoreForOffset(
        texture2d<float, access::read> curTex,
        int x, int y, int w, int h, int d
    ) {
        float4 s0 = abs(readClamped(curTex, x - 1 + d, y - 1, w, h) - readClamped(curTex, x - 1 - d, y + 1, w, h));
        float4 s1 = abs(readClamped(curTex, x     + d, y - 1, w, h) - readClamped(curTex, x     - d, y + 1, w, h));
        float4 s2 = abs(readClamped(curTex, x + 1 + d, y - 1, w, h) - readClamped(curTex, x + 1 - d, y + 1, w, h));
        float4 sum = s0 + s1 + s2;
        return sum.x + sum.y + sum.z;
    }

    kernel void yadif_deinterlace(
        texture2d<float, access::read>  prevTex [[texture(0)]],
        texture2d<float, access::read>  curTex  [[texture(1)]],
        texture2d<float, access::read>  nextTex [[texture(2)]],
        texture2d<float, access::write> dstTex  [[texture(3)]],
        constant YadifParams &p [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= p.width || gid.y >= p.height) { return; }
        int x = int(gid.x);
        int y = int(gid.y);
        int w = int(p.width);
        int h = int(p.height);

        if ((uint(y) & 1u) == (p.parity & 1u)) {
            dstTex.write(curTex.read(gid), gid);
            return;
        }

        float4 c = readClamped(curTex, x, y - 1, w, h);
        float4 e = readClamped(curTex, x, y + 1, w, h);
        float4 spatialPred = 0.5f * (c + e);

        if (p.skipSpatial == 0u) {
            float bestScore = scoreForOffset(curTex, x, y, w, h, 0) - (1.0f / 255.0f);
            float scoreM1 = scoreForOffset(curTex, x, y, w, h, -1);
            if (scoreM1 < bestScore) {
                bestScore = scoreM1;
                spatialPred = 0.5f * (readClamped(curTex, x - 1, y - 1, w, h) + readClamped(curTex, x + 1, y + 1, w, h));
                float scoreM2 = scoreForOffset(curTex, x, y, w, h, -2);
                if (scoreM2 < bestScore) {
                    bestScore = scoreM2;
                    spatialPred = 0.5f * (readClamped(curTex, x - 2, y - 1, w, h) + readClamped(curTex, x + 2, y + 1, w, h));
                }
            }
            float scoreP1 = scoreForOffset(curTex, x, y, w, h, 1);
            if (scoreP1 < bestScore) {
                bestScore = scoreP1;
                spatialPred = 0.5f * (readClamped(curTex, x + 1, y - 1, w, h) + readClamped(curTex, x - 1, y + 1, w, h));
                float scoreP2 = scoreForOffset(curTex, x, y, w, h, 2);
                if (scoreP2 < bestScore) {
                    spatialPred = 0.5f * (readClamped(curTex, x + 2, y - 1, w, h) + readClamped(curTex, x - 2, y + 1, w, h));
                }
            }
        }

        texture2d<float, access::read> p2Tex = (p.isSecond == 0u) ? prevTex : curTex;
        texture2d<float, access::read> n2Tex = (p.isSecond == 0u) ? curTex  : nextTex;

        float4 d0 = readClamped(p2Tex, x, y, w, h);
        float4 d1 = readClamped(n2Tex, x, y, w, h);
        float4 d = 0.5f * (d0 + d1);
        float4 diff0 = abs(d0 - d1);
        float4 diff1 = 0.5f * (abs(readClamped(prevTex, x, y - 1, w, h) - c) +
                               abs(readClamped(prevTex, x, y + 1, w, h) - e));
        float4 diff2 = 0.5f * (abs(c - readClamped(nextTex, x, y - 1, w, h)) +
                               abs(e - readClamped(nextTex, x, y + 1, w, h)));
        float4 diff = max(0.5f * diff0, max(diff1, diff2));

        float4 b = 0.5f * (readClamped(p2Tex, x, y - 1, w, h) + readClamped(n2Tex, x, y - 1, w, h));
        float4 f = 0.5f * (readClamped(p2Tex, x, y + 1, w, h) + readClamped(n2Tex, x, y + 1, w, h));
        float4 maxv = max(d - e, max(d - c, min(b - c, f - e)));
        float4 minv = min(d - e, min(d - c, max(b - c, f - e)));
        diff = max(diff, max(minv, -maxv));

        dstTex.write(clamp(spatialPred, d - diff, d + diff), gid);
    }
    """

    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var texCache: CVMetalTextureCache?
    private var pools: [PoolKey: CVPixelBufferPool] = [:]
    private var prevFrame: QueuedFrame?
    private var curFrame: QueuedFrame?

    init?() {
        let dev = MetalContext.shared.device
        guard let q = dev.makeCommandQueue(),
              let lib = try? dev.makeLibrary(source: Self.shaderSource, options: nil),
              let fn = lib.makeFunction(name: "yadif_deinterlace"),
              let pso = try? dev.makeComputePipelineState(function: fn) else {
            return nil
        }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache) == kCVReturnSuccess,
              let cache else {
            return nil
        }
        self.device = dev
        self.queue = q
        self.pipeline = pso
        self.texCache = cache
    }

    deinit {
        if let texCache { CVMetalTextureCacheFlush(texCache, 0) }
    }

    static func supports(_ pb: CVPixelBuffer) -> Bool {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_32BGRA:
            return true
        default:
            return false
        }
    }

    func reset() {
        prevFrame = nil
        curFrame = nil
        if let texCache { CVMetalTextureCacheFlush(texCache, 0) }
    }

    func process(pb: CVPixelBuffer, pts: Double, duration: Double, tff: Bool, fieldRate: Bool) -> [(pb: CVPixelBuffer, pts: Double, duration: Double)]? {
        guard Self.supports(pb) else { return nil }
        let next = QueuedFrame(pb: pb, pts: pts, duration: duration, tff: tff)
        guard let cur = curFrame else {
            // 1-frame lookahead: hold the first frame until the second frame arrives.
            curFrame = next
            return []
        }
        let prev = prevFrame ?? cur
        let out = emit(prev: prev, cur: cur, next: next, fieldRate: fieldRate)
        prevFrame = cur
        curFrame = next
        return out
    }

    func flush(fieldRate: Bool) -> [(pb: CVPixelBuffer, pts: Double, duration: Double)] {
        guard let cur = curFrame else { return [] }
        let prev = prevFrame ?? cur
        let out = emit(prev: prev, cur: cur, next: cur, fieldRate: fieldRate) ?? []
        prevFrame = nil
        curFrame = nil
        if let texCache { CVMetalTextureCacheFlush(texCache, 0) }
        return out
    }

    private func emit(prev: QueuedFrame, cur: QueuedFrame, next: QueuedFrame, fieldRate: Bool) -> [(pb: CVPixelBuffer, pts: Double, duration: Double)]? {
        let fmt = CVPixelBufferGetPixelFormatType(cur.pb)
        let w = CVPixelBufferGetWidth(cur.pb)
        let h = CVPixelBufferGetHeight(cur.pb)
        guard let texCache,
              let planes = planeFormats(for: fmt, planeCount: CVPixelBufferGetPlaneCount(cur.pb)),
              let cmd = queue.makeCommandBuffer() else {
            return nil
        }

        let passes: [(parity: UInt32, isSecond: UInt32, pts: Double, duration: Double)]
        let firstParity: UInt32 = cur.tff ? 0 : 1
        if fieldRate {
            let half = max(0.0, cur.duration) * 0.5
            passes = [
                (firstParity, 0, cur.pts, half),
                (firstParity ^ 1, 1, cur.pts + half, half)
            ]
        } else {
            passes = [(firstParity, 0, cur.pts, cur.duration)]
        }

        var results: [(pb: CVPixelBuffer, pts: Double, duration: Double)] = []
        results.reserveCapacity(passes.count)
        var keptMetalTextures: [CVMetalTexture] = []
        keptMetalTextures.reserveCapacity(planes.count * (3 + passes.count))

        for pass in passes {
            guard let outPB = allocateOutputBuffer(width: w, height: h, format: fmt, template: cur.pb) else {
                return nil
            }
            for (planeIdx, mtlFmt) in planes.enumerated() {
                let pw = CVPixelBufferGetPlaneCount(cur.pb) > 0 ? CVPixelBufferGetWidthOfPlane(cur.pb, planeIdx) : w
                let ph = CVPixelBufferGetPlaneCount(cur.pb) > 0 ? CVPixelBufferGetHeightOfPlane(cur.pb, planeIdx) : h
                guard let prevCV = makeTexture(cache: texCache, pb: prev.pb, format: mtlFmt, width: pw, height: ph, plane: planeIdx),
                      let curCV = makeTexture(cache: texCache, pb: cur.pb, format: mtlFmt, width: pw, height: ph, plane: planeIdx),
                      let nextCV = makeTexture(cache: texCache, pb: next.pb, format: mtlFmt, width: pw, height: ph, plane: planeIdx),
                      let dstCV = makeTexture(cache: texCache, pb: outPB, format: mtlFmt, width: pw, height: ph, plane: planeIdx),
                      let prevTex = CVMetalTextureGetTexture(prevCV),
                      let curTex = CVMetalTextureGetTexture(curCV),
                      let nextTex = CVMetalTextureGetTexture(nextCV),
                      let dstTex = CVMetalTextureGetTexture(dstCV),
                      let enc = cmd.makeComputeCommandEncoder() else {
                    return nil
                }
                keptMetalTextures.append(contentsOf: [prevCV, curCV, nextCV, dstCV])
                var params = YadifParams(
                    width: UInt32(pw),
                    height: UInt32(ph),
                    parity: pass.parity,
                    isSecond: pass.isSecond,
                    skipSpatial: 0
                )
                enc.setComputePipelineState(pipeline)
                enc.setTexture(prevTex, index: 0)
                enc.setTexture(curTex, index: 1)
                enc.setTexture(nextTex, index: 2)
                enc.setTexture(dstTex, index: 3)
                enc.setBytes(&params, length: MemoryLayout<YadifParams>.size, index: 0)
                let tw = min(16, pipeline.threadExecutionWidth)
                let th = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / max(1, tw)))
                let tg = MTLSize(width: tw, height: th, depth: 1)
                let grid = MTLSize(width: pw, height: ph, depth: 1)
                enc.dispatchThreads(grid, threadsPerThreadgroup: tg)
                enc.endEncoding()
            }
            results.append((pb: outPB, pts: pass.pts, duration: pass.duration))
        }

        cmd.commit()
        cmd.waitUntilCompleted()
        keptMetalTextures.removeAll()
        return cmd.status == .completed ? results : nil
    }

    private func planeFormats(for fmt: OSType, planeCount: Int) -> [MTLPixelFormat]? {
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
            return planeCount == 2 ? [.r8Unorm, .rg8Unorm] : nil
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
            return planeCount == 2 ? [.r16Unorm, .rg16Unorm] : nil
        case kCVPixelFormatType_32BGRA:
            return [.bgra8Unorm]
        default:
            return nil
        }
    }

    private func makeTexture(
        cache: CVMetalTextureCache,
        pb: CVPixelBuffer,
        format: MTLPixelFormat,
        width: Int,
        height: Int,
        plane: Int
    ) -> CVMetalTexture? {
        var tex: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pb, nil, format, width, height, plane, &tex
        ) == kCVReturnSuccess else {
            return nil
        }
        return tex
    }

    private func allocateOutputBuffer(width: Int, height: Int, format: OSType, template: CVPixelBuffer) -> CVPixelBuffer? {
        let key = PoolKey(width: width, height: height, format: format)
        let pool: CVPixelBufferPool
        if let existing = pools[key] {
            pool = existing
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            var created: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &created) == kCVReturnSuccess,
                  let created else {
                return nil
            }
            pools[key] = created
            pool = created
        }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess,
              let out else {
            return nil
        }
        CVBufferPropagateAttachments(template, out)
        CVBufferRemoveAttachment(out, kCVImageBufferFieldCountKey)
        CVBufferRemoveAttachment(out, kCVImageBufferFieldDetailKey)
        return out
    }
}

/// libavfilter deinterlacer (Infuse: FCFFmpegDeinterlacer). Software frames use bwdif/yadif;
/// VideoToolbox frames use our zero-copy Metal YADIF compute pipeline so they never leave the GPU.
/// Field rate output (send_field) doubles 50i -> 50p, like Infuse's high quality modes.
final class Deinterlacer {
    private var graph: UnsafeMutablePointer<AVFilterGraph>?
    private var src: UnsafeMutablePointer<AVFilterContext>?
    private var sink: UnsafeMutablePointer<AVFilterContext>?
    private var hwDevice: UnsafeMutablePointer<AVBufferRef>?
    private var hwFramesCtx: UnsafeMutablePointer<AVBufferRef>?
    private var hwFramesKey = ""
    private var key = ""
    private var pendingTemplates: [(pts: Double, duration: Double, template: VideoFrame)] = []
    private lazy var metalYadif: MetalYadifDeinterlacer? = MetalYadifDeinterlacer()
    let mode: DeinterlaceMode
    let timeBase: AVRational

    init(mode: DeinterlaceMode, timeBase: AVRational) { self.mode = mode; self.timeBase = timeBase }
    deinit {
        avfilter_graph_free(&graph)
        av_buffer_unref(&hwFramesCtx)
        av_buffer_unref(&hwDevice)
    }

    /// Returns deinterlaced frames (0, 1 or 2) or the input frame when it is progressive / unsupported.
    func process(_ f: Frame) -> [Frame] {
        autoreleasepool {
            let fp = f.ptr.pointee
            guard mode != .off, fp.flags & AV_FRAME_FLAG_INTERLACED != 0 else { return [f.clone()] }
            let hw = AVPixelFormat(fp.format) == AV_PIX_FMT_VIDEOTOOLBOX
            if hw, let rawPB = fp.data.3, let metalYadif {
                let pb = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(rawPB)).takeUnretainedValue()
                let tb = timeBase.double
                let pts = fp.pts != AV_NOPTS ? Double(fp.pts) * tb : 0
                let dur = fp.duration > 0 ? Double(fp.duration) * tb : (1.0 / 30.0)
                let tff = (fp.flags & AV_FRAME_FLAG_TOP_FIELD_FIRST) != 0
                if let outPBs = metalYadif.process(pb: pb, pts: pts, duration: dur, tff: tff, fieldRate: mode != .linear) {
                    return outPBs.map { wrapOutputPixelBuffer($0.pb, pts: $0.pts, duration: $0.duration, template: f) }
                }
            }
            let swFrame: Frame
            if hw {
                let transferred = Frame()
                guard av_hwframe_transfer_data(transferred.ptr, f.ptr, 0) >= 0 else { return [f.clone()] }
                av_frame_copy_props(transferred.ptr, f.ptr)
                swFrame = transferred
            } else {
                swFrame = f
            }
            let sp = swFrame.ptr.pointee
            let k = "\(sp.width)x\(sp.height)-\(sp.format)-0-false"
            if k != key || graph == nil {
                guard build(swFrame, hw: false) else { return [f.clone()] }
                key = k
            }
            guard av_buffersrc_add_frame_flags(src, swFrame.ptr, Int32(AV_BUFFERSRC_FLAG_KEEP_REF)) >= 0 else { return [f.clone()] }
            guard let sink else { return [f.clone()] }
            return drainSink(sink)
        }
    }

    /// Drains any delayed lookahead frame(s) buffered inside the filter graph at EOF.
    func flush() -> [Frame] {
        autoreleasepool {
            guard mode != .off else { return [] }
            if let metalYadif {
                let tail = metalYadif.flush(fieldRate: mode != .linear)
                if !tail.isEmpty {
                    return tail.map { wrapOutputPixelBuffer($0.pb, pts: $0.pts, duration: $0.duration, template: nil) }
                }
            }
            guard graph != nil, let src, let sink else { return [] }
            guard av_buffersrc_add_frame_flags(src, nil, 0) >= 0 else { return [] }
            return drainSink(sink)
        }
    }

    /// Deinterlaces a native VideoToolbox `VideoFrame` via Metal YADIF while preserving
    /// frame metadata across the 1-frame lookahead delay.
    func process(videoFrame vf: VideoFrame) -> [VideoFrame] {
        autoreleasepool {
            guard mode != .off, vf.isInterlaced, let pb = vf.pixelBuffer else { return [vf] }
            pendingTemplates.append((pts: vf.pts, duration: vf.duration, template: vf))
            if pendingTemplates.count > 16 {
                pendingTemplates.removeFirst(pendingTemplates.count - 16)
            }
            if let metalYadif,
               let outPBs = metalYadif.process(
                   pb: pb,
                   pts: vf.pts,
                   duration: vf.duration,
                   tff: vf.fieldOrder != .bottomFirst,
                   fieldRate: mode != .linear
               ) {
                return outPBs.compactMap { entry in
                    guard let tpl = matchTemplate(forPTS: entry.pts) else { return nil }
                    let defaultDur = tpl.duration / (mode == .linear ? 1.0 : 2.0)
                    let dur = entry.duration > 0 ? entry.duration : defaultDur
                    return VideoFrame(
                        pixelBuffer: entry.pb,
                        pts: entry.pts,
                        duration: dur,
                        serial: tpl.serial,
                        color: tpl.color,
                        aspect: tpl.sampleAspect,
                        rotation: tpl.rotation,
                        dovi: tpl.nativeDovi,
                        hdr: tpl.hdr10Plus,
                        elPixelBuffer: tpl.elPixelBuffer,
                        isInterlaced: false,
                        fieldOrder: .progressive
                    )
                }
            }
            // Fallback for pixel formats not handled by MetalYadifDeinterlacer: transfer to SW bwdif/yadif.
            let inFrame = wrapPixelBuffer(pb, vf: vf)
            let outFrames = process(inFrame)
            if outFrames.count == 1 && (outFrames[0].ptr.pointee.flags & AV_FRAME_FLAG_INTERLACED) != 0 {
                if !pendingTemplates.isEmpty { pendingTemplates.removeLast() }
                return [vf]
            }
            return mapVideoFrames(outFrames, fallbackDuration: vf.duration)
        }
    }

    /// Drains lookahead frames for the native VideoToolbox path at EOF and resets graph state.
    func flushVideoFrames() -> [VideoFrame] {
        autoreleasepool {
            guard mode != .off else {
                reset()
                return []
            }
            let fallbackDur = pendingTemplates.last?.duration ?? (1.0 / 30.0)
            if let metalYadif {
                let tail = metalYadif.flush(fieldRate: mode != .linear)
                if !tail.isEmpty {
                    let mapped = tail.compactMap { entry -> VideoFrame? in
                        guard let tpl = matchTemplate(forPTS: entry.pts) else { return nil }
                        let defaultDur = (tpl.duration > 0 ? tpl.duration : fallbackDur) / (mode == .linear ? 1.0 : 2.0)
                        let dur = entry.duration > 0 ? entry.duration : defaultDur
                        return VideoFrame(
                            pixelBuffer: entry.pb,
                            pts: entry.pts,
                            duration: dur,
                            serial: tpl.serial,
                            color: tpl.color,
                            aspect: tpl.sampleAspect,
                            rotation: tpl.rotation,
                            dovi: tpl.nativeDovi,
                            hdr: tpl.hdr10Plus,
                            elPixelBuffer: tpl.elPixelBuffer,
                            isInterlaced: false,
                            fieldOrder: .progressive
                        )
                    }
                    reset()
                    return mapped
                }
            }
            let outFrames = flush()
            let mapped = mapVideoFrames(outFrames, fallbackDuration: fallbackDur)
            reset()
            return mapped
        }
    }

    func reset() {
        autoreleasepool {
            metalYadif?.reset()
            avfilter_graph_free(&graph)
            src = nil
            sink = nil
            key = ""
            pendingTemplates.removeAll()
        }
    }

    private func pixelBufferFormat(from f: Frame) -> OSType {
        guard let raw = f.ptr.pointee.data.3 else { return 0 }
        let pb = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(raw)).takeUnretainedValue()
        return CVPixelBufferGetPixelFormatType(pb)
    }

    private func ensuredHWFramesCtx(for f: Frame) -> UnsafeMutablePointer<AVBufferRef>? {
        let fp = f.ptr.pointee
        let cvFmt = pixelBufferFormat(from: f)
        var swFmt = cvFmt != 0 ? av_map_videotoolbox_format_to_pixfmt(cvFmt) : AV_PIX_FMT_NV12
        if swFmt == AV_PIX_FMT_NONE { swFmt = AV_PIX_FMT_NV12 }
        let fk = "\(fp.width)x\(fp.height)-\(swFmt.rawValue)"
        if fk == hwFramesKey, let hwFramesCtx { return hwFramesCtx }
        if hwDevice == nil {
            var dev: UnsafeMutablePointer<AVBufferRef>?
            guard av_hwdevice_ctx_create(&dev, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0, let dev else { return nil }
            hwDevice = dev
        }
        guard let hwDevice else { return nil }
        var ref = av_hwframe_ctx_alloc(hwDevice)
        guard let fctxRef = ref else { return nil }
        let framesCtx = UnsafeMutableRawPointer(fctxRef.pointee.data).assumingMemoryBound(to: AVHWFramesContext.self)
        framesCtx.pointee.format = AV_PIX_FMT_VIDEOTOOLBOX
        framesCtx.pointee.sw_format = swFmt
        framesCtx.pointee.width = fp.width
        framesCtx.pointee.height = fp.height
        guard av_hwframe_ctx_init(fctxRef) >= 0 else {
            av_buffer_unref(&ref)
            return nil
        }
        av_buffer_unref(&hwFramesCtx)
        hwFramesCtx = fctxRef
        hwFramesKey = fk
        return hwFramesCtx
    }

    private func wrapOutputPixelBuffer(_ pb: CVPixelBuffer, pts: Double, duration: Double, template: Frame?) -> Frame {
        let f = Frame()
        let p = f.ptr
        if let template {
            av_frame_copy_props(p, template.ptr)
        }
        p.pointee.format = AV_PIX_FMT_VIDEOTOOLBOX.rawValue
        p.pointee.width = Int32(CVPixelBufferGetWidth(pb))
        p.pointee.height = Int32(CVPixelBufferGetHeight(pb))
        let tbScale = Double(timeBase.den) / Double(max(1, timeBase.num))
        p.pointee.pts = Int64((pts * tbScale).rounded())
        p.pointee.best_effort_timestamp = p.pointee.pts
        p.pointee.duration = Int64((max(0, duration) * tbScale).rounded())
        p.pointee.flags &= ~AV_FRAME_FLAG_INTERLACED
        p.pointee.flags &= ~AV_FRAME_FLAG_TOP_FIELD_FIRST
        let retained = Unmanaged.passRetained(pb).toOpaque()
        let dataPtr = retained.assumingMemoryBound(to: UInt8.self)
        if let bufRef = av_buffer_create(dataPtr, 0, { _, data in
            guard let data else { return }
            Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(data)).release()
        }, nil, 0) {
            p.pointee.data.3 = dataPtr
            p.pointee.buf.0 = bufRef
        } else {
            Unmanaged<CVPixelBuffer>.fromOpaque(retained).release()
        }
        if let hwf = ensuredHWFramesCtx(for: f) {
            p.pointee.hw_frames_ctx = av_buffer_ref(hwf)
        }
        return f
    }

    private func wrapPixelBuffer(_ pb: CVPixelBuffer, vf: VideoFrame) -> Frame {
        let f = Frame()
        let p = f.ptr
        p.pointee.format = AV_PIX_FMT_VIDEOTOOLBOX.rawValue
        p.pointee.width = Int32(vf.width)
        p.pointee.height = Int32(vf.height)
        let tbScale = Double(timeBase.den) / Double(max(1, timeBase.num))
        p.pointee.pts = Int64((vf.pts * tbScale).rounded())
        p.pointee.best_effort_timestamp = p.pointee.pts
        p.pointee.duration = Int64((max(0, vf.duration) * tbScale).rounded())
        let sar = vf.sampleAspect > 0 ? vf.sampleAspect : 1.0
        p.pointee.sample_aspect_ratio = av_d2q(sar, 100_000)
        p.pointee.flags |= AV_FRAME_FLAG_INTERLACED
        if vf.fieldOrder == .topFirst {
            p.pointee.flags |= AV_FRAME_FLAG_TOP_FIELD_FIRST
        }
        let retained = Unmanaged.passRetained(pb).toOpaque()
        let dataPtr = retained.assumingMemoryBound(to: UInt8.self)
        if let bufRef = av_buffer_create(dataPtr, 0, { _, data in
            guard let data else { return }
            Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(data)).release()
        }, nil, 0) {
            p.pointee.data.3 = dataPtr
            p.pointee.buf.0 = bufRef
        } else {
            Unmanaged<CVPixelBuffer>.fromOpaque(retained).release()
        }
        if let hwf = ensuredHWFramesCtx(for: f) {
            p.pointee.hw_frames_ctx = av_buffer_ref(hwf)
        }
        return f
    }

    private func matchTemplate(forPTS outPTS: Double) -> VideoFrame? {
        guard !pendingTemplates.isEmpty else { return nil }
        // `send_field` emits fields at `inPTS` and `inPTS + dur/2`. Pick the latest template whose PTS <= outPTS + 2ms.
        var matchedIdx: Int?
        for (i, entry) in pendingTemplates.enumerated() {
            if entry.pts <= outPTS + 0.002 {
                matchedIdx = i
            }
        }
        let idx = matchedIdx ?? 0
        let tpl = pendingTemplates[idx].template
        // Prune templates strictly older than the matched one once we've moved past them.
        if idx > 0 {
            pendingTemplates.removeFirst(idx)
        }
        return tpl
    }

    private func mapVideoFrames(_ outFrames: [Frame], fallbackDuration: Double) -> [VideoFrame] {
        var result: [VideoFrame] = []
        result.reserveCapacity(outFrames.count)
        let tbDouble = timeBase.double
        for o in outFrames {
            let op = o.ptr.pointee
            let outPTS = op.pts != AV_NOPTS ? Double(op.pts) * tbDouble : (pendingTemplates.first?.pts ?? 0)
            let tpl = matchTemplate(forPTS: outPTS)
            let rawDur = op.duration > 0 ? Double(op.duration) * tbDouble : 0
            let defaultDur = (tpl?.duration ?? fallbackDuration) / (mode == .linear ? 1.0 : 2.0)
            let outDur = rawDur > 0 ? rawDur : defaultDur
            guard let tpl else { continue }
            if let rawOut = op.data.3, AVPixelFormat(op.format) == AV_PIX_FMT_VIDEOTOOLBOX {
                let outPB = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(rawOut)).takeUnretainedValue()
                result.append(VideoFrame(
                    pixelBuffer: outPB,
                    pts: outPTS,
                    duration: outDur,
                    serial: tpl.serial,
                    color: tpl.color,
                    aspect: tpl.sampleAspect,
                    rotation: tpl.rotation,
                    dovi: tpl.nativeDovi,
                    hdr: tpl.hdr10Plus,
                    elPixelBuffer: tpl.elPixelBuffer,
                    isInterlaced: false,
                    fieldOrder: .progressive
                ))
            } else {
                o.ptr.pointee.flags &= ~AV_FRAME_FLAG_INTERLACED
                o.ptr.pointee.flags &= ~AV_FRAME_FLAG_TOP_FIELD_FIRST
                result.append(VideoFrame(
                    frame: o,
                    pts: outPTS,
                    duration: outDur,
                    serial: tpl.serial,
                    streamColor: tpl.color,
                    rotation: tpl.rotation
                ))
            }
        }
        return result
    }

    private func drainSink(_ sink: UnsafeMutablePointer<AVFilterContext>) -> [Frame] {
        var out: [Frame] = []
        let stb = av_buffersink_get_time_base(sink)
        while true {
            let o = Frame()
            if av_buffersink_get_frame(sink, o.ptr) < 0 { break }
            o.ptr.pointee.flags &= ~AV_FRAME_FLAG_INTERLACED
            o.ptr.pointee.flags &= ~AV_FRAME_FLAG_TOP_FIELD_FIRST
            // field-rate output uses a halved time base: map back to the stream time base
            if o.ptr.pointee.pts != AV_NOPTS { o.ptr.pointee.pts = av_rescale_q(o.ptr.pointee.pts, stb, timeBase) }
            o.ptr.pointee.best_effort_timestamp = o.ptr.pointee.pts
            if o.ptr.pointee.duration > 0 { o.ptr.pointee.duration = av_rescale_q(o.ptr.pointee.duration, stb, timeBase) }
            out.append(o)
        }
        return out
    }

    private func build(_ f: Frame, hw: Bool) -> Bool {
        avfilter_graph_free(&graph)
        src = nil
        sink = nil
        graph = avfilter_graph_alloc()
        guard let g = graph,
              let bufferFilter = avfilter_get_by_name("buffer"),
              let newSrc = avfilter_graph_alloc_filter(g, bufferFilter, "in"),
              let par = av_buffersrc_parameters_alloc() else {
            avfilter_graph_free(&graph)
            return false
        }
        defer { av_free(par) }
        let fp = f.ptr.pointee
        let swFmt = hw ? AV_PIX_FMT_VIDEOTOOLBOX : AVPixelFormat(fp.format)
        par.pointee.format = swFmt.rawValue
        par.pointee.width = fp.width
        par.pointee.height = fp.height
        par.pointee.time_base = timeBase
        par.pointee.sample_aspect_ratio = AVRational(num: max(1, fp.sample_aspect_ratio.num), den: max(1, fp.sample_aspect_ratio.den))
        if hw {
            guard let hwf = fp.hw_frames_ctx ?? ensuredHWFramesCtx(for: f) else {
                avfilter_graph_free(&graph)
                return false
            }
            par.pointee.hw_frames_ctx = hwf
        }
        guard av_buffersrc_parameters_set(newSrc, par) >= 0,
              avfilter_init_str(newSrc, nil) >= 0 else {
            avfilter_graph_free(&graph)
            return false
        }
        src = newSrc
        guard avfilter_graph_create_filter(&sink, avfilter_get_by_name("buffersink"), "out", nil, nil, g) >= 0 else {
            avfilter_graph_free(&graph)
            src = nil
            return false
        }
        let filterName: String
        switch (mode, hw) {
        case (.linear, true):  filterName = "yadif_videotoolbox=mode=send_frame:parity=auto:deint=interlaced"
        case (_, true):        filterName = "yadif_videotoolbox=mode=send_field:parity=auto:deint=interlaced"
        case (.bwdif, false):  filterName = "bwdif=mode=send_field:parity=auto:deint=interlaced"
        case (.linear, false): filterName = "yadif=mode=send_frame:parity=auto:deint=interlaced"
        default:               filterName = "yadif=mode=send_field:parity=auto:deint=interlaced"
        }
        var inputs = avfilter_inout_alloc(), outputs = avfilter_inout_alloc()
        outputs!.pointee.name = av_strdup("in"); outputs!.pointee.filter_ctx = src; outputs!.pointee.pad_idx = 0; outputs!.pointee.next = nil
        inputs!.pointee.name = av_strdup("out"); inputs!.pointee.filter_ctx = sink; inputs!.pointee.pad_idx = 0; inputs!.pointee.next = nil
        defer { avfilter_inout_free(&inputs); avfilter_inout_free(&outputs) }
        guard avfilter_graph_parse_ptr(g, filterName, &inputs, &outputs, nil) >= 0,
              avfilter_graph_config(g, nil) >= 0 else {
            avfilter_graph_free(&graph)
            src = nil
            sink = nil
            return false
        }
        return true
    }
}
