import CFFmpeg
import Foundation
import simd

/// Single SMPTE 2094-40 processing window.
public struct HDR10PlusWindow: Sendable, Equatable {
    public let windowIndex: Int
    public let peak: Double
    public let kneeX: Double
    public let kneeY: Double
    public let anchors: [Double]
    public let bounds: SIMD4<Float>
    public let colorSaturationWeight: Float
    public let overlapProcessOption: Int
    /// Normalized ellipse center (x, y) in [0, 1], when an elliptical pixel selector is active.
    public let ellipseCenter: SIMD2<Float>?
    /// Normalized external ellipse semi-axes (rx, ry) in (0, 1], when an elliptical pixel selector is active.
    public let ellipseRadii: SIMD2<Float>?
    /// Clockwise rotation angle of the ellipse in degrees (0...180).
    public let ellipseRotation: Float
    /// Ratio of internal to external semi-major axis in [0, 1] for smooth elliptical feathering.
    public let ellipseInnerRatio: Float

    public init(windowIndex: Int = 0,
                peak: Double, kneeX: Double, kneeY: Double, anchors: [Double],
                bounds: SIMD4<Float> = SIMD4(0, 0, 1, 1),
                colorSaturationWeight: Float = 1.0, overlapProcessOption: Int = 0,
                ellipseCenter: SIMD2<Float>? = nil,
                ellipseRadii: SIMD2<Float>? = nil,
                ellipseRotation: Float = 0,
                ellipseInnerRatio: Float = 0.9) {
        self.windowIndex = windowIndex
        self.peak = peak
        self.kneeX = kneeX
        self.kneeY = kneeY
        self.anchors = anchors
        self.bounds = bounds
        self.colorSaturationWeight = colorSaturationWeight
        self.overlapProcessOption = overlapProcessOption
        self.ellipseCenter = ellipseCenter
        self.ellipseRadii = ellipseRadii
        self.ellipseRotation = ellipseRotation
        self.ellipseInnerRatio = ellipseInnerRatio
    }

    var isValid: Bool {
        guard (0...2).contains(windowIndex),
              peak.isFinite, peak > 0,
              kneeX.isFinite, kneeX > 0, kneeX < 1,
              kneeY.isFinite, kneeY > 0, kneeY < 1,
              anchors.count <= 15,
              anchors.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }),
              zip(anchors, anchors.dropFirst()).allSatisfy({ $0 <= $1 }),
              bounds.x.isFinite, bounds.y.isFinite, bounds.z.isFinite, bounds.w.isFinite,
              bounds.x >= 0, bounds.y >= 0, bounds.z <= 1, bounds.w <= 1,
              bounds.z > bounds.x, bounds.w > bounds.y,
              colorSaturationWeight.isFinite, colorSaturationWeight >= 0,
              ellipseRotation.isFinite, ellipseInnerRatio.isFinite else {
            return false
        }
        if let c = ellipseCenter, let r = ellipseRadii {
            guard c.x.isFinite, c.y.isFinite, r.x.isFinite, r.y.isFinite,
                  r.x > 0, r.y > 0 else { return false }
        } else if ellipseCenter != nil || ellipseRadii != nil {
            return false
        }
        return true
    }
}

/// Multi-window SMPTE 2094-40 (HDR10+) dynamic metadata (1–3 processing windows).
public struct HDR10PlusMetadata: Sendable {
    public enum CoordinateSpace: Sendable {
        /// Coordinates already normalized to [0, 1] (FFmpeg frame side-data convention).
        case normalized
        /// Coordinates in raw pixel units (SMPTE 2094-40 / T.35 SEI convention).
        case pixel
    }

    public let windows: [HDR10PlusWindow]
    /// Targeted system display maximum luminance in nits (SMPTE ST 2094-40, typically 400 nits; 0 if unspecified).
    public let targetedDisplayMaxNits: Double

    /// Global processing window (index 0), if it carries a valid tone-mapping curve.
    public var globalWindow: HDR10PlusWindow? { windows.first(where: { $0.windowIndex == 0 }) }
    /// Whether window 0 provides a global Bezier tone-mapping curve; false means shader falls back to standard tone mapping outside local windows.
    public var hasGlobalCurve: Bool { globalWindow != nil }

    public func window(at index: Int) -> HDR10PlusWindow? {
        windows.first(where: { $0.windowIndex == index })
    }

    public var peak: Double { globalWindow?.peak ?? 1000 }
    public var kneeX: Double { globalWindow?.kneeX ?? 0.5 }
    public var kneeY: Double { globalWindow?.kneeY ?? 0.5 }
    public var anchors: [Double] { globalWindow?.anchors ?? [] }

    public init?(windows: [HDR10PlusWindow], targetedDisplayMaxNits: Double = 0) {
        guard !windows.isEmpty, windows.count <= 3 else { return nil }
        var seenIndices = Set<Int>()
        for w in windows {
            guard w.isValid, seenIndices.insert(w.windowIndex).inserted else { return nil }
        }
        self.windows = windows.sorted { $0.windowIndex < $1.windowIndex }
        self.targetedDisplayMaxNits = (targetedDisplayMaxNits.isFinite && targetedDisplayMaxNits > 0 && targetedDisplayMaxNits <= 10000) ? targetedDisplayMaxNits : 0
    }

    public init?(validatingWindows windows: [HDR10PlusWindow], targetedDisplayMaxNits: Double = 0) {
        self.init(windows: windows, targetedDisplayMaxNits: targetedDisplayMaxNits)
    }

    init?(_ metadata: AVDynamicHDRPlus, frameSize: CGSize? = nil, coordinateSpace: CoordinateSpace = .normalized) {
        let count = min(3, Int(metadata.num_windows))
        guard count >= 1 else { return nil }
        let rawParams = [metadata.params.0, metadata.params.1, metadata.params.2]
        var parsed: [HDR10PlusWindow] = []
        let validFrameSize: CGSize? = frameSize.flatMap { ($0.width > 0 && $0.height > 0) ? $0 : nil }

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
            guard peak.isFinite, peak > 0, kneeX.isFinite, kneeX > 0, kneeX < 1,
                  kneeY.isFinite, kneeY > 0, kneeY < 1,
                  anchors.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }),
                  zip(anchors, anchors.dropFirst()).allSatisfy({ $0 <= $1 }) else {
                continue
            }

            var x0 = Float(window.window_upper_left_corner_x.double)
            var y0 = Float(window.window_upper_left_corner_y.double)
            var x1 = Float(window.window_lower_right_corner_x.double)
            var y1 = Float(window.window_lower_right_corner_y.double)

            let shouldScalePixels: Bool
            switch coordinateSpace {
            case .pixel:
                shouldScalePixels = true
            case .normalized:
                shouldScalePixels = max(x0, y0, x1, y1) > 1.0
            }

            if shouldScalePixels {
                if let size = validFrameSize {
                    let w = Float(size.width)
                    let h = Float(size.height)
                    x0 = min(1, max(0, x0 / w))
                    y0 = min(1, max(0, y0 / h))
                    x1 = min(1, max(0, x1 / w))
                    y1 = min(1, max(0, y1 / h))
                } else {
                    if idx == 0 {
                        x0 = 0; y0 = 0; x1 = 1; y1 = 1
                    } else {
                        continue
                    }
                }
            } else {
                x0 = min(1, max(0, x0))
                y0 = min(1, max(0, y0))
                x1 = min(1, max(0, x1))
                y1 = min(1, max(0, y1))
            }

            if x1 <= x0 || y1 <= y0 {
                if idx == 0 {
                    x0 = 0; y0 = 0; x1 = 1; y1 = 1
                } else {
                    continue
                }
            }

            var ellipseCenter: SIMD2<Float>? = nil
            var ellipseRadii: SIMD2<Float>? = nil
            var ellipseRotation: Float = 0
            var ellipseInnerRatio: Float = 0.9
            if window.semimajor_axis_external_ellipse > 0 && window.semiminor_axis_external_ellipse > 0,
               let size = validFrameSize {
                let w = Float(size.width)
                let h = Float(size.height)
                let cx = min(1, max(0, Float(window.center_of_ellipse_x) / w))
                let cy = min(1, max(0, Float(window.center_of_ellipse_y) / h))
                let rx = Float(window.semimajor_axis_external_ellipse) / w
                let ry = Float(window.semiminor_axis_external_ellipse) / h
                if rx > 0 && ry > 0 {
                    ellipseCenter = SIMD2(cx, cy)
                    ellipseRadii = SIMD2(rx, ry)
                    ellipseRotation = Float(min(180, window.rotation_angle))
                    if window.semimajor_axis_internal_ellipse > 0 {
                        ellipseInnerRatio = min(1, max(0, Float(window.semimajor_axis_internal_ellipse) / Float(window.semimajor_axis_external_ellipse)))
                    }
                }
            }

            let satWeight: Float = window.color_saturation_mapping_flag != 0
                ? Float(window.color_saturation_weight.double)
                : 1.0
            let candidate = HDR10PlusWindow(
                windowIndex: idx,
                peak: peak,
                kneeX: kneeX,
                kneeY: kneeY,
                anchors: anchors,
                bounds: SIMD4(x0, y0, x1, y1),
                colorSaturationWeight: satWeight,
                overlapProcessOption: Int(window.overlap_process_option.rawValue),
                ellipseCenter: ellipseCenter,
                ellipseRadii: ellipseRadii,
                ellipseRotation: ellipseRotation,
                ellipseInnerRatio: ellipseInnerRatio
            )
            if candidate.isValid {
                parsed.append(candidate)
            }
        }
        guard !parsed.isEmpty else { return nil }
        self.windows = parsed
        let rawTarget = metadata.targeted_system_display_maximum_luminance.double
        self.targetedDisplayMaxNits = (rawTarget.isFinite && rawTarget > 0 && rawTarget <= 10000) ? rawTarget : 0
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
        return status >= 0 ? HDR10PlusMetadata(metadata, frameSize: frameSize, coordinateSpace: .pixel) : nil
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
