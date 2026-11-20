import CFFmpeg
import Foundation

/// Single processing window; multiple windows and reserved saturation transforms deliberately fall back to HDR10.
public struct HDR10PlusMetadata: Sendable {
    public let peak: Double
    public let kneeX: Double
    public let kneeY: Double
    public let anchors: [Double]

    init?(_ metadata: AVDynamicHDRPlus) {
        let window = metadata.params.0
        guard metadata.num_windows == 1, window.tone_mapping_flag != 0, window.color_saturation_mapping_flag == 0,
              window.num_bezier_curve_anchors <= 15 else { return nil }
        peak = max(window.maxscl.0.double, window.maxscl.1.double, window.maxscl.2.double) * 10000
        kneeX = window.knee_point_x.double; kneeY = window.knee_point_y.double
        anchors = withUnsafeBytes(of: window.bezier_curve_anchors) { bytes in
            (0..<Int(window.num_bezier_curve_anchors)).map { bytes.load(fromByteOffset: $0 * MemoryLayout<AVRational>.stride, as: AVRational.self).double }
        }
        guard peak > 0, kneeX > 0, kneeX < 1, kneeY > 0, kneeY < 1,
              anchors.allSatisfy({ $0 >= 0 && $0 <= 1 }), zip(anchors, anchors.dropFirst()).allSatisfy({ $0 <= $1 }) else { return nil }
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

    static func fromHEVC(_ units: [Data]) -> HDR10PlusMetadata? {
        guard let payload = t35Payload(fromHEVC: units) else { return nil }
        var metadata = AVDynamicHDRPlus()
        let status = payload.dropFirst(6).withContiguousStorageIfAvailable { av_dynamic_hdr_plus_from_t35(&metadata, $0.baseAddress!, $0.count) } ?? -1
        return status >= 0 ? HDR10PlusMetadata(metadata) : nil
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
