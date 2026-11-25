import CFFmpeg
import CoreGraphics
import CoreVideo

/// Detects a stable, symmetric letterbox/pillarbox from luma code values before tone mapping.
enum AutoCropDetector {
    static let fullFrame = CGRect(x: 0, y: 0, width: 1, height: 1)

    static func detect(frame: VideoFrame, stereo3D: Stereo3DMode = .off) -> CGRect? {
        // Profile 5 stores IPT components and cannot be measured as YCbCr luma.
        guard frame.color.matrix != .rgb, frame.color.dolbyVision?.profile != 5 else { return nil }
        if let pixelBuffer = frame.pixelBuffer {
            guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2 else { return nil }
            let depth: Int
            let full: Bool
            switch CVPixelBufferGetPixelFormatType(pixelBuffer) {
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange: depth = 8; full = false
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_444YpCbCr8BiPlanarFullRange: depth = 8; full = true
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange: depth = 10; full = false
            case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                 kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
                 kCVPixelFormatType_444YpCbCr10BiPlanarFullRange: depth = 10; full = true
            default: return nil
            }
            guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            return detect(base: base, width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 0),
                          height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 0),
                          stride: CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0),
                          depth: depth, shift: depth > 8 ? 16 - depth : 0, fullRange: full, stereo3D: stereo3D)
        }
        guard let software = frame.frame, let description = av_pix_fmt_desc_get(frame.pixelFormat)?.pointee,
              description.nb_components >= 3,
              description.flags & UInt64(AV_PIX_FMT_FLAG_RGB | AV_PIX_FMT_FLAG_BE | AV_PIX_FMT_FLAG_FLOAT) == 0,
              description.comp.0.plane == 0, description.comp.1.plane != 0, description.comp.2.plane != 0,
              let base = software.ptr.pointee.data_ptr(0) else { return nil }
        let depth = Int(description.comp.0.depth)
        guard description.comp.0.offset == 0, description.comp.0.step == (depth > 8 ? 2 : 1) else { return nil }
        return detect(base: UnsafeRawPointer(base), width: frame.width, height: frame.height,
                      stride: Int(software.ptr.pointee.linesize_at(0)), depth: depth,
                      shift: Int(description.comp.0.shift), fullRange: frame.color.fullRange, stereo3D: stereo3D)
    }

    private static func eyeRegion(width: Int, height: Int, stereo3D: Stereo3DMode) -> (x: Int, y: Int, width: Int, height: Int) {
        switch stereo3D {
        case .sideBySideLeft: return (0, 0, max(1, width / 2), height)
        case .sideBySideRight: return (width / 2, 0, max(1, width - width / 2), height)
        case .topBottomTop: return (0, 0, width, max(1, height / 2))
        case .topBottomBottom: return (0, height / 2, width, max(1, height - height / 2))
        case .automatic, .off: return (0, 0, width, height)
        }
    }

    private static func detect(base: UnsafeRawPointer, width: Int, height: Int, stride: Int,
                               depth: Int, shift: Int, fullRange: Bool, stereo3D: Stereo3DMode) -> CGRect? {
        guard (8...16).contains(depth), (0...(16 - depth)).contains(shift),
              stride >= width * (depth > 8 ? 2 : 1) else { return nil }
        let threshold = (fullRange ? 8 : 24) << (depth - 8)
        let region = eyeRegion(width: width, height: height, stereo3D: stereo3D)
        return detect(width: region.width, height: region.height) { x, y in
            let row = base.advanced(by: (region.y + y) * stride)
            let px = region.x + x
            if depth <= 8 { return Int(row.load(fromByteOffset: px, as: UInt8.self)) <= threshold }
            return Int(row.loadUnaligned(fromByteOffset: px * 2, as: UInt16.self)) >> shift <= threshold
        }
    }

    /// A dark/flat frame is inconclusive. Opposite, differently sized borders are also
    /// inconclusive because scene content often has a dark edge on just one side.
    static func detect(width: Int, height: Int, isBlack: (Int, Int) -> Bool) -> CGRect? {
        guard width >= 64, height >= 64 else { return nil }
        let sampleCount = 24
        var brightCenter = 0
        for i in 1...8 {
            for j in 1...8 where !isBlack(width / 4 + width * i / 18, height / 4 + height * j / 18) {
                brightCenter += 1
            }
        }
        guard brightCenter >= 18 else { return nil }
        func edge(length: Int, cross: Int, sample: (Int, Int) -> Bool) -> Int? {
            // Inspect actual pixel rows/columns, with sparse samples along each row.
            let maximum = length / 4
            for offset in 0..<maximum {
                var nonBlack = 0
                for i in 1...sampleCount {
                    let along = cross / 8 + (cross - cross / 4) * i / (sampleCount + 1)
                    if !sample(offset, along) { nonBlack += 1 }
                    if nonBlack >= 3 { return offset }
                }
            }
            return nil
        }
        let top = edge(length: height, cross: width) { isBlack($1, $0) }
        let bottom = edge(length: height, cross: width) { isBlack($1, height - 1 - $0) }
        let left = edge(length: width, cross: height) { isBlack($0, $1) }
        let right = edge(length: width, cross: height) { isBlack(width - 1 - $0, $1) }
        func paired(_ a: Int?, _ b: Int?, length: Int) -> (Int, Int) {
            guard let a, let b, min(a, b) >= max(4, length / 100),
                  abs(a - b) <= max(4, length / 55) else { return (0, 0) }
            return (a, b)
        }
        let (x0, x1) = paired(left, right, length: width)
        let (y0, y1) = paired(top, bottom, length: height)
        return CGRect(x: CGFloat(x0) / CGFloat(width), y: CGFloat(y0) / CGFloat(height),
                      width: CGFloat(width - x0 - x1) / CGFloat(width),
                      height: CGFloat(height - y0 - y1) / CGFloat(height))
    }
}
