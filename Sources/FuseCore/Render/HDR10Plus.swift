import CFFmpeg
import Foundation
import simd

/// Single SMPTE 2094-40 processing window.
public struct HDR10PlusWindow: Sendable {
    public let peak: Double
    public let kneeX: Double
    public let kneeY: Double
    public let anchors: [Double]
    public let bounds: SIMD4<Float>
    public let colorSaturationWeight: Float
    public let overlapProcessOption: Int

    public init(peak: Double, kneeX: Double, kneeY: Double, anchors: [Double],
                bounds: SIMD4<Float> = SIMD4(0, 0, 1, 1),
                colorSaturationWeight: Float = 1.0, overlapProcessOption: Int = 0) {
        self.peak = peak
        self.kneeX = kneeX
        self.kneeY = kneeY
        self.anchors = anchors
        self.bounds = bounds
        self.colorSaturationWeight = colorSaturationWeight
        self.overlapProcessOption = overlapProcessOption
    }
}

/// Multi-window SMPTE 2094-40 (HDR10+) dynamic metadata (1–3 processing windows).
public struct HDR10PlusMetadata: Sendable {
    public let windows: [HDR10PlusWindow]

    public var peak: Double { windows.first?.peak ?? 1000 }
    public var kneeX: Double { windows.first?.kneeX ?? 0.5 }
    public var kneeY: Double { windows.first?.kneeY ?? 0.5 }
    public var anchors: [Double] { windows.first?.anchors ?? [] }

    public init(windows: [HDR10PlusWindow]) {
        self.windows = windows
    }

    public init?(validatingWindows windows: [HDR10PlusWindow]) {
        guard !windows.isEmpty else { return nil }
        for w in windows {
            guard w.peak > 0, w.kneeX > 0, w.kneeX < 1, w.kneeY > 0, w.kneeY < 1,
                  w.anchors.count <= 15,
                  w.anchors.allSatisfy({ $0 >= 0 && $0 <= 1 }),
                  zip(w.anchors, w.anchors.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                return nil
            }
        }
        self.windows = windows
    }

    init?(_ metadata: AVDynamicHDRPlus, frameSize: CGSize? = nil) {
        let count = min(3, Int(metadata.num_windows))
        guard count >= 1 else { return nil }
        let rawParams = [metadata.params.0, metadata.params.1, metadata.params.2]
        var parsed: [HDR10PlusWindow] = []
        for idx in 0..<count {
            let window = rawParams[idx]
            guard window.tone_mapping_flag != 0, window.num_bezier_curve_anchors <= 15 else {
                continue
            }
            let peak = max(window.maxscl.0.double, window.maxscl.1.double, window.maxscl.2.double) * 10000
            let kneeX = window.knee_point_x.double
            let kneeY = window.knee_point_y.double
            let anchors = withUnsafeBytes(of: window.bezier_curve_anchors) { bytes in
                (0..<Int(window.num_bezier_curve_anchors)).map {
                    bytes.load(fromByteOffset: $0 * MemoryLayout<AVRational>.stride, as: AVRational.self).double
                }
            }
            guard peak > 0, kneeX > 0, kneeX < 1, kneeY > 0, kneeY < 1,
                  anchors.allSatisfy({ $0 >= 0 && $0 <= 1 }),
                  zip(anchors, anchors.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                continue
            }
            var x0 = Float(window.window_upper_left_corner_x.double)
            var y0 = Float(window.window_upper_left_corner_y.double)
            var x1 = Float(window.window_lower_right_corner_x.double)
            var y1 = Float(window.window_lower_right_corner_y.double)
            if max(x0, y0, x1, y1) > 1.0 {
                if let frameSize, frameSize.width > 0, frameSize.height > 0 {
                    let w = Float(frameSize.width)
                    let h = Float(frameSize.height)
                    x0 = min(1, max(0, x0 / w))
                    y0 = min(1, max(0, y0 / h))
                    x1 = min(1, max(0, x1 / w))
                    y1 = min(1, max(0, y1 / h))
                } else {
                    if parsed.isEmpty { x0 = 0; y0 = 0; x1 = 1; y1 = 1 } else { continue }
                }
            }
            if x1 <= x0 || y1 <= y0 {
                if parsed.isEmpty { x0 = 0; y0 = 0; x1 = 1; y1 = 1 } else { continue }
            }
            let satWeight: Float = window.color_saturation_mapping_flag != 0
                ? Float(window.color_saturation_weight.double)
                : 1.0
            parsed.append(HDR10PlusWindow(
                peak: peak,
                kneeX: kneeX,
                kneeY: kneeY,
                anchors: anchors,
                bounds: SIMD4(x0, y0, x1, y1),
                colorSaturationWeight: satWeight,
                overlapProcessOption: Int(window.overlap_process_option.rawValue)
            ))
        }
        guard !parsed.isEmpty else { return nil }
        self.windows = parsed
    }

    /// De Casteljau evaluation avoids unstable factorial/power coefficients near curve endpoints.
    func mapped(_ normalized: Double) -> Double {
        let x = min(1, max(0, normalized))
        if x <= kneeX { return x * kneeY / kneeX }
        let t = (x - kneeX) / (1 - kneeX)
        var points = [0] + anchors + [1]
        for count in stride(from: points.count - 1, through: 1, by: -1) {
            for i in 0..<count { points[i] = points[i] * (1 - t) + points[i + 1] * t }
        }
        return kneeY + (1 - kneeY) * points[0]
    }

    static func fromHEVC(_ units: [Data], frameSize: CGSize? = nil) -> HDR10PlusMetadata? {
        guard let payload = t35Payload(fromHEVC: units) else { return nil }
        var metadata = AVDynamicHDRPlus()
        let status = payload.dropFirst(6).withContiguousStorageIfAvailable { av_dynamic_hdr_plus_from_t35(&metadata, $0.baseAddress!, $0.count) } ?? -1
        return status >= 0 ? HDR10PlusMetadata(metadata, frameSize: frameSize) : nil
    }

    /// Preserve all processing windows for the system renderer, even when the Metal subset cannot render them.
    static func t35Payload(fromHEVC units: [Data]) -> Data? {
        for unit in units where unit.count > 2 && [39, 40].contains(Int(unit[0] >> 1 & 63)) {
            var bytes: [UInt8] = []; var zeros = 0
            for byte in unit.dropFirst(2) {
                if zeros >= 2 && byte == 3 { zeros = 0; continue }
                bytes.append(byte); zeros = byte == 0 ? zeros + 1 : 0
            }
            var i = 0
            while i + 2 < bytes.count {
                var type = 0, length = 0
                while i < bytes.count && bytes[i] == 255 { type += 255; i += 1 }
                guard i < bytes.count else { break }; type += Int(bytes[i]); i += 1
                while i < bytes.count && bytes[i] == 255 { length += 255; i += 1 }
                guard i < bytes.count else { break }; length += Int(bytes[i]); i += 1
                guard length > 0, length <= bytes.count - i else { break }
                let payload = Array(bytes[i..<i + length]); i += length
                guard type == 4, payload.count > 6, payload.starts(with: [0xB5, 0, 0x3C, 0, 1, 4]) else { continue }
                var metadata = AVDynamicHDRPlus()
                let status = payload.dropFirst(6).withContiguousStorageIfAvailable { av_dynamic_hdr_plus_from_t35(&metadata, $0.baseAddress!, $0.count) } ?? -1
                if status >= 0 { return Data(payload) }
            }
        }
        return nil
    }
}
