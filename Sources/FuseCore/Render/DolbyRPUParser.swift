import CDoviBridge
import Foundation
import simd

/// Stateful RPU parser; the returned immutable shader data owns everything needed by a reordered VT frame.
final class DolbyRPUParser {
    private var context = ff_dovi_create()
    deinit { ff_dovi_destroy(context) }
    func reset() { ff_dovi_destroy(context); context = ff_dovi_create() }

    func parse(_ nalu: Data) throws -> DoviRenderMetadata {
        let text = nalu.withUnsafeBytes { ff_dovi_parse(context, $0.bindMemory(to: UInt8.self).baseAddress, nalu.count) }
        guard let text else { throw FFError(code: -1, context: "RPU parser unavailable") }
        defer { ff_dovi_free(text) }
        guard let object = try JSONSerialization.jsonObject(with: Data(String(cString: text).utf8)) as? [String: Any] else {
            throw FFError(code: -1, context: "invalid RPU parser output")
        }
        if let error = object["error"] as? String { throw FFError(code: -1, context: "RPU: \(error)") }
        return try Self.parameters(object)
    }

    static func parameters(_ object: [String: Any]) throws -> DoviRenderMetadata {
        guard let header = object["header"] as? [String: Any], let mapping = object["rpu_data_mapping"] as? [String: Any],
              let color = object["vdr_dm_data"] as? [String: Any], let curves = mapping["curves"] as? [[String: Any]], curves.count == 3 else {
            throw FFError(code: -1, context: "incomplete RPU")
        }
        func number(_ object: [String: Any], _ key: String) -> Double { (object[key] as? NSNumber)?.doubleValue ?? 0 }
        let exponent = number(header, "coefficient_log2_denom")
        guard number(header, "coefficient_data_type") == 0, exponent >= 0, exponent <= 32,
              number(mapping, "mapping_color_space") == 0 else { throw FFError(code: -1, context: "unsupported RPU mapping") }
        let denominator = pow(2, exponent)
        let maxCode = pow(2, number(header, "bl_bit_depth_minus8") + 8) - 1
        func matrix(_ prefix: String, denominator: Double) -> simd_double3x3 {
            let a = (0..<9).map { number(color, "\(prefix)\($0)") / denominator }
            return simd_double3x3(rows: [SIMD3(a[0], a[1], a[2]), SIMD3(a[3], a[4], a[5]), SIMD3(a[6], a[7], a[8])])
        }
        var bytes = Data()
        func put(_ values: [Float]) { for i in stride(from: 0, to: values.count, by: 4) {
            var v = SIMD4(values[i], values[i + 1], values[i + 2], values[i + 3]); withUnsafeBytes(of: &v) { bytes.append(contentsOf: $0) }
        } }
        func putMatrix(_ matrix: simd_double3x3) {
            for c in 0..<3 { put([Float(matrix[c].x), Float(matrix[c].y), Float(matrix[c].z), 0]) }; put([0, 0, 0, 1])
        }
        putMatrix(matrix("ycc_to_rgb_coef", denominator: 8192))
        put((0..<3).map { Float(number(color, "ycc_to_rgb_offset\($0)") / 268435456) } + [0])
        let lmsFrom2020 = DoviParams.hpe * ColorMath.rgbToXYZ(ColorMath.bt2020)
        putMatrix(lmsFrom2020.inverse * matrix("rgb_to_lms_coef", denominator: 16384))
        let maximum = ColorMath.pqEOTF(number(color, "source_max_pq") / 4095)
        let minimum = ColorMath.pqEOTF(number(color, "source_min_pq") / 4095)
        put([Float(maximum), Float(minimum), 0, 0])
        func array(_ value: Any?) -> [Any] { value as? [Any] ?? [] }
        func at(_ value: Any?, _ indices: Int...) -> Double {
            var v = value
            for index in indices { let a = array(v); v = a.indices.contains(index) ? a[index] : nil }
            return (v as? NSNumber)?.doubleValue ?? 0
        }
        for curve in curves {
            let pivots = (curve["pivots"] as? [NSNumber] ?? []).map(\.doubleValue)
            guard (2...9).contains(pivots.count) else { throw FFError(code: -1, context: "invalid RPU pivots") }
            var p = [Float](repeating: 1, count: 9) + [0, 0, 0]; var sum = 0.0
            for i in pivots.indices { sum += pivots[i]; p[i] = Float(sum / maxCode) }
            guard sum <= maxCode else { throw FFError(code: -1, context: "RPU pivot overflow") }
            put(p); put([Float(pivots.count - 1), 0, 0, 0])
            let mmr = curve["mapping_idc"] as? String == "MMR"
            put((0..<8).map { mmr && $0 < pivots.count - 1 ? 1 : 0 })
            for i in 0..<8 {
                put((0..<3).map { Float(at(curve["poly_coef_int"], i, $0) + at(curve["poly_coef"], i, $0) / denominator) } + [0])
            }
            for i in 0..<8 {
                put([Float(mmr && i < pivots.count - 1 ? at(curve["mmr_order_minus1"], i) + 1 : 0), Float(at(curve["mmr_constant_int"], i) + at(curve["mmr_constant"], i) / denominator), 0, 0])
            }
            for i in 0..<8 { for order in 0..<3 {
                put((0..<7).map { Float(at(curve["mmr_coef_int"], i, order, $0) + at(curve["mmr_coef"], i, order, $0) / denominator) } + [0])
            } }
        }
        func dynamicPeak(_ value: Any) -> Double? {
            if let d = value as? [String: Any] {
                if let n = d["max_pq"] as? NSNumber { return ColorMath.pqEOTF(n.doubleValue / 4095) }
                for v in d.values { if let peak = dynamicPeak(v) { return peak } }
            } else if let a = value as? [Any] { for v in a { if let peak = dynamicPeak(v) { return peak } } }
            return nil
        }
        return DoviRenderMetadata(shaderBytes: bytes, maximumNits: min(maximum, dynamicPeak(color) ?? maximum), minimumNits: minimum)
    }
}
