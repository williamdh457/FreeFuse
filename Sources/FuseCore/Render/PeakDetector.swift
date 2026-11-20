import CoreVideo
import Foundation
import simd

/// Optional sparse measurement on decoded, CPU-readable surfaces. Metadata (DV/HDR10+) takes precedence.
final class PeakDetector {
    private var serial = -1
    private var count = 0
    private var peak: Double?
    func measure(_ frame: VideoFrame) -> Double? {
        guard frame.color.isHDR, frame.color.dolbyVision == nil, let buffer = frame.pixelBuffer,
              CVPixelBufferGetPlaneCount(buffer) == 2 else { return nil }
        if frame.serial != serial { serial = frame.serial; peak = nil; count = 0 }
        count += 1
        if count % 12 != 1 { return peak }
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return peak }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0), let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return peak }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0), uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let deep = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let matrix = ColorMath.yuvToRGB(matrix: frame.color.matrix, fullRange: frame.color.fullRange, bitDepth: deep ? 10 : 8)
        func sample(_ pointer: UnsafeMutableRawPointer, _ offset: Int) -> Float {
            deep ? Float(pointer.load(fromByteOffset: offset * 2, as: UInt16.self) >> 6) / 1023 : Float(pointer.load(fromByteOffset: offset, as: UInt8.self)) / 255
        }
        var measured = 0.0
        for row in stride(from: 0, to: height, by: max(1, height / 36)) {
            for column in stride(from: 0, to: width, by: max(1, width / 64)) {
                let yRow = y.advanced(by: row * yStride), uvRow = uv.advanced(by: (row / 2) * uvStride)
                let rgb = matrix * SIMD4(sample(yRow, column), sample(uvRow, (column / 2) * 2), sample(uvRow, (column / 2) * 2 + 1), 1)
                let encoded = min(1, max(0, Double(max(rgb.x, rgb.y, rgb.z))))
                if frame.color.transfer == .pq { measured = max(measured, ColorMath.pqEOTF(encoded)) }
            }
        }
        if measured > 0 { peak = max(203, peak.map { max(measured, $0 * 0.9) } ?? measured) }
        return peak
    }
}
