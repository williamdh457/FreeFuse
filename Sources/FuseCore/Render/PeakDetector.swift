import CFFmpeg
import CoreVideo
import Foundation
import simd

/// Scene-aware dynamic HDR luminance measurement (aligned with libplacebo peak detection):
/// supports both hardware CVPixelBuffer and software AVFrame surfaces, rejects isolated hot pixels
/// via 99.5th percentile peak, computes PQ-domain scene average for adaptive spline curves,
/// and resets smoothing immediately on scene cuts to prevent brightness pumping.
struct PeakMeasurement: Sendable, Equatable {
    var peakNits: Double
    var avgPQ: Double
}

final class PeakDetector {
    private var serial = -1
    private var smoothedPeak: Double?
    private var smoothedAvgPQ: Double?
    private var lastFrameAvgPQ: Double?
    private var lastPTS: Double = -1
    private var lastFrameID: ObjectIdentifier?
    private var lastHlgPeakNits: Double = 1000
    private var lastFloorNits: Double = 203
    private var lastResult: PeakMeasurement?

    /// Logarithmic/PQ-domain scene-cut threshold (~0.08 PQ ≈ 1.5–2 stops sudden average shift).
    private let sceneCutThreshold: Double = 0.08
    /// Frame-rate-independent exponential decay time constant (seconds) for downward peak relaxation within a shot.
    private let decayTauSeconds: Double = 0.50

    func reset() {
        serial = -1
        smoothedPeak = nil
        smoothedAvgPQ = nil
        lastFrameAvgPQ = nil
        lastPTS = -1
        lastFrameID = nil
        lastResult = nil
    }

    func measure(_ frame: VideoFrame, hlgPeakNits: Double = 1000, floorNits: Double = 203.0) -> PeakMeasurement? {
        guard frame.color.isHDR, frame.color.dolbyVision == nil else {
            lastFrameID = nil
            lastResult = nil
            return nil
        }
        let safeHLG = hlgPeakNits.isFinite && hlgPeakNits > 10 ? hlgPeakNits : 1000
        let safeFloor = floorNits.isFinite && floorNits >= 50 ? floorNits : 203.0
        let frameID = ObjectIdentifier(frame)
        if frameID == lastFrameID, abs(safeHLG - lastHlgPeakNits) < 1e-3, abs(safeFloor - lastFloorNits) < 1e-3, let cached = lastResult {
            return cached
        }
        let dt: Double
        if frame.serial != serial || abs(safeHLG - lastHlgPeakNits) >= 1e-3 || abs(safeFloor - lastFloorNits) >= 1e-3 || (lastPTS >= 0 && abs(frame.pts - lastPTS) > 0.5) {
            serial = frame.serial
            smoothedPeak = nil
            smoothedAvgPQ = nil
            lastFrameAvgPQ = nil
            dt = 0
        } else {
            dt = lastPTS >= 0 ? max(0, min(0.5, frame.pts - lastPTS)) : 0
        }

        let samples: [Double]
        if let buffer = frame.pixelBuffer {
            samples = sampleHardware(buffer, color: frame.color, hlgPeakNits: safeHLG)
        } else if let avFrame = frame.frame {
            samples = sampleSoftware(avFrame.ptr, color: frame.color, hlgPeakNits: safeHLG)
        } else {
            lastFrameID = nil
            lastResult = nil
            return smoothedPeak.map { PeakMeasurement(peakNits: $0, avgPQ: smoothedAvgPQ ?? 0) }
        }

        guard !samples.isEmpty else {
            lastFrameID = nil
            lastResult = nil
            return smoothedPeak.map { PeakMeasurement(peakNits: $0, avgPQ: smoothedAvgPQ ?? 0) }
        }

        let avgPQ = samples.reduce(0, +) / Double(samples.count)
        let sorted = samples.sorted()
        // 99.9th percentile on the 48x27 grid rejects 1-2 isolated hot pixels without inflating
        // from single-pixel impulse spikes, while preserving real small speculars (~0.2% of frame).
        let p999Index = sorted.count > 1
            ? min(sorted.count - 2, Int(Double(sorted.count - 1) * 0.999))
            : 0
        let p999Nits = ColorMath.pqEOTF(sorted[p999Index])
        let framePeakNits = max(safeFloor, p999Nits)

        let sceneCut = lastFrameAvgPQ.map { abs(avgPQ - $0) >= sceneCutThreshold } ?? true
        lastFrameAvgPQ = avgPQ

        if sceneCut || smoothedPeak == nil {
            smoothedPeak = framePeakNits
            smoothedAvgPQ = avgPQ
        } else {
            // Rise immediately when a new highlight appears inside a shot so emerging speculars never clip;
            // decay smoothly using a frame-rate-independent PTS time constant so 24fps and 60fps behave identically.
            let alpha = dt > 1e-4 ? exp(-dt / decayTauSeconds) : exp(-(1.0 / 24.0) / decayTauSeconds)
            let prevPeak = smoothedPeak!
            let nextPeak = framePeakNits > prevPeak
                ? framePeakNits
                : prevPeak * alpha + framePeakNits * (1.0 - alpha)
            smoothedPeak = max(safeFloor, nextPeak)
            let prevAvg = smoothedAvgPQ ?? avgPQ
            smoothedAvgPQ = prevAvg * alpha + avgPQ * (1.0 - alpha)
        }
        let result = PeakMeasurement(peakNits: smoothedPeak!, avgPQ: smoothedAvgPQ ?? avgPQ)
        // Atomically commit cache key + result only after a valid measurement.
        lastPTS = frame.pts
        lastFrameID = frameID
        lastHlgPeakNits = safeHLG
        lastFloorNits = safeFloor
        lastResult = result
        return result
    }

    private func sampleHardware(_ buffer: CVPixelBuffer, color: ColorInfo, hlgPeakNits: Double) -> [Double] {
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return [] }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let yPtr = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let uvPtr = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return [] }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let uvWidth = CVPixelBufferGetWidthOfPlane(buffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
        guard width > 0, height > 0, uvWidth > 0, uvHeight > 0 else { return [] }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let fmt = CVPixelBufferGetPixelFormatType(buffer)
        let tenBit: Set<OSType> = [
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange
        ]
        let is10 = tenBit.contains(fmt)
        let is16 = fmt == 0x73763136
        let bitDepth = is10 ? 10 : (is16 ? 16 : 8)
        let sampleMatrix: ColorMatrix = color.matrix == .bt2020c ? .bt2020nc : color.matrix
        let matrix = ColorMath.yuvToRGB(matrix: sampleMatrix, fullRange: color.fullRange, bitDepth: bitDepth)
        let rowStep = max(1, height / 27)
        let colStep = max(1, width / 48)
        var out: [Double] = []
        out.reserveCapacity(1400)

        func readPlane(_ ptr: UnsafeMutableRawPointer, _ index: Int) -> Float {
            if is10 { return Float(ptr.load(fromByteOffset: index * 2, as: UInt16.self) >> 6) / 1023.0 }
            if is16 { return Float(ptr.load(fromByteOffset: index * 2, as: UInt16.self)) / 65535.0 }
            return Float(ptr.load(fromByteOffset: index, as: UInt8.self)) / 255.0
        }

        for row in stride(from: rowStep / 2, to: height, by: rowStep) {
            let yRow = yPtr.advanced(by: row * yStride)
            let cRow = min(uvHeight - 1, (row * uvHeight) / height)
            let uvRow = uvPtr.advanced(by: cRow * uvStride)
            for col in stride(from: colStep / 2, to: width, by: colStep) {
                let cCol = min(uvWidth - 1, (col * uvWidth) / width)
                let y = readPlane(yRow, col)
                let u = readPlane(uvRow, cCol * 2)
                let v = readPlane(uvRow, cCol * 2 + 1)
                let rgb = matrix * SIMD4(y, u, v, 1)
                if let pqVal = toPQValue(SIMD3(rgb.x, rgb.y, rgb.z), color: color, hlgPeakNits: hlgPeakNits) {
                    out.append(pqVal)
                }
            }
        }
        return out
    }

    private func sampleSoftware(_ ptr: UnsafeMutablePointer<AVFrame>, color: ColorInfo, hlgPeakNits: Double) -> [Double] {
        let f = ptr.pointee
        let pixfmt = AVPixelFormat(f.format)
        guard let desc = av_pix_fmt_desc_get(pixfmt),
              desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_BE) == 0,
              desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_FLOAT) == 0,
              f.width > 0, f.height > 0 else { return [] }
        let distinct3 = desc.pointee.nb_components == 3
            && desc.pointee.comp.0.plane != desc.pointee.comp.1.plane
            && desc.pointee.comp.1.plane != desc.pointee.comp.2.plane
            && desc.pointee.comp.0.plane != desc.pointee.comp.2.plane
        let isPlanarYUV = desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_PLANAR) != 0
            && desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_RGB) == 0
            && distinct3
        let isNV = pixfmt == AV_PIX_FMT_NV12 || pixfmt == AV_PIX_FMT_P010LE || pixfmt == AV_PIX_FMT_P016LE
        guard isPlanarYUV || isNV else { return [] }
        let depth = Int(desc.pointee.comp.0.depth)
        let msb = pixfmt == AV_PIX_FMT_P010LE || pixfmt == AV_PIX_FMT_P016LE
        let maxCode = Float((1 << depth) - 1)
        let shift = msb ? (16 - depth) : 0
        let w = Int(f.width), h = Int(f.height)
        let cw = max(1, -((-w) >> Int(desc.pointee.log2_chroma_w)))
        let ch = max(1, -((-h) >> Int(desc.pointee.log2_chroma_h)))
        guard let p0 = f.data_ptr(0), let p1 = f.data_ptr(1) else { return [] }
        let p2 = isNV ? nil : f.data_ptr(2)
        if !isNV && p2 == nil { return [] }
        let ls0 = Int(f.linesize_at(0)), ls1 = Int(f.linesize_at(1)), ls2 = isNV ? 0 : Int(f.linesize_at(2))
        guard ls0 > 0, ls1 > 0, (isNV || ls2 > 0) else { return [] }
        let sampleMatrix: ColorMatrix = color.matrix == .bt2020c ? .bt2020nc : color.matrix
        let matrix = ColorMath.yuvToRGB(matrix: sampleMatrix, fullRange: color.fullRange, bitDepth: depth)

        func readSample(_ base: UnsafeMutablePointer<UInt8>, _ offset: Int) -> Float {
            if depth > 8 {
                let raw = UnsafeRawPointer(base).load(fromByteOffset: offset * 2, as: UInt16.self)
                return Float(raw >> shift) / maxCode
            }
            return Float(base[offset]) / 255.0
        }

        let rowStep = max(1, h / 27)
        let colStep = max(1, w / 48)
        var out: [Double] = []
        out.reserveCapacity(1400)
        for row in stride(from: rowStep / 2, to: h, by: rowStep) {
            let yRow = p0.advanced(by: row * ls0)
            let cRow = min(ch - 1, (row * ch) / h)
            let uRow = p1.advanced(by: cRow * ls1)
            let vRow = p2?.advanced(by: cRow * ls2)
            for col in stride(from: colStep / 2, to: w, by: colStep) {
                let cCol = min(cw - 1, (col * cw) / w)
                let y = readSample(yRow, col)
                let u: Float
                let v: Float
                if isNV {
                    u = readSample(uRow, cCol * 2)
                    v = readSample(uRow, cCol * 2 + 1)
                } else {
                    u = readSample(uRow, cCol)
                    v = readSample(vRow!, cCol)
                }
                let rgb = matrix * SIMD4(y, u, v, 1)
                if let pqVal = toPQValue(SIMD3(rgb.x, rgb.y, rgb.z), color: color, hlgPeakNits: hlgPeakNits) {
                    out.append(pqVal)
                }
            }
        }
        return out
    }

    private func toPQValue(_ rgb: SIMD3<Float>, color: ColorInfo, hlgPeakNits: Double) -> Double? {
        let r = min(1.0, max(0.0, Double(rgb.x)))
        let g = min(1.0, max(0.0, Double(rgb.y)))
        let b = min(1.0, max(0.0, Double(rgb.z)))
        if color.transfer == .pq {
            return max(r, max(g, b))
        }
        if color.transfer == .hlg {
            func hlgInv(_ e: Double) -> Double {
                e <= 0.5 ? (e * e / 3.0) : ((exp((e - 0.55991073) / 0.17883277) + 0.28466892) / 12.0)
            }
            let sr = hlgInv(r), sg = hlgInv(g), sb = hlgInv(b)
            // Share exact primary & BT.2100 HLG OOTF model (lw + system gamma) with VideoRenderer/video.metal.
            let effPrimaries: ColorPrimaries = color.primaries == .unknown ? .bt709 : color.primaries
            let w = ColorMath.rgbLuminanceCoeffs(effPrimaries)
            let ys = max(0.0, sr * Double(w.x) + sg * Double(w.y) + sb * Double(w.z))
            let lw = max(1.0, hlgPeakNits)
            let gamma = 1.2 + 0.42 * log10(lw / 1000.0)
            let scale = ys > 0 ? lw * pow(ys, gamma - 1.0) : 0.0
            let maxNits = max(sr, max(sg, sb)) * scale
            return ColorMath.pqOETF(maxNits)
        }
        return nil
    }
}
