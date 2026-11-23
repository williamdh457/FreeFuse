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

        // L1 (min_pq, max_pq, avg_pq), L2 & L8 trims + L10 target display descriptors
        struct L10Target {
            let maxNits: Double
            let minNits: Double
            let primaries: ColorPrimaries
        }
        var l1MinNits = minimum
        var l1AvgNits = 0.0
        var l1MaxNits: Double?
        var trims: [DoviTrimPass] = []
        var l10Targets: [Int: L10Target] = [:]

        func normalizeTrim(_ dict: [String: Any], _ key: String) -> Float {
            guard let n = dict[key] as? NSNumber else { return 0 }
            let v = n.doubleValue
            if v < 0 && key == "ms_weight" { return 0 }
            if floor(v) != v && abs(v) <= 2.0 { return Float(v) }
            if v > 4095.0 { return Float((v - 32768.0) / 32768.0) }
            return Float((v - 2048.0) / 2048.0)
        }

        func parsePrimaries(_ value: Any?) -> ColorPrimaries {
            if let num = value as? NSNumber {
                return DoviTrimPass.primaries(fromDoviIndex: num.intValue)
            }
            if let str = (value as? String)?.uppercased() {
                if str.contains("2020") { return .bt2020 }
                if str.contains("709") { return .bt709 }
                if str.contains("P3") { return .p3 }
            }
            return .unknown
        }

        func collectExtBlocks(_ node: Any?) {
            if let dict = node as? [String: Any] {
                if let l10 = dict["Level10"] as? [String: Any],
                   let idx = (l10["target_display_index"] as? NSNumber)?.intValue,
                   let pq = (l10["target_max_pq"] as? NSNumber)?.doubleValue, pq > 0 {
                    let maxNits = ColorMath.pqEOTF(pq / 4095.0)
                    let minPQ = (l10["target_min_pq"] as? NSNumber)?.doubleValue ?? 0
                    let minNits = minPQ > 0 ? ColorMath.pqEOTF(minPQ / 4095.0) : 0
                    let primaries = parsePrimaries(l10["target_primary_index"])
                    l10Targets[idx] = L10Target(maxNits: maxNits, minNits: minNits, primaries: primaries)
                }
                for key in dict.keys.sorted() { collectExtBlocks(dict[key]) }
            } else if let arr = node as? [Any] {
                for v in arr { collectExtBlocks(v) }
            }
        }
        collectExtBlocks(color)

        let l8DefaultNits: [Int: Double] = [
            0: 100, 1: 600, 2: 1000, 3: 2000, 4: 4000, 5: 300, 6: 500, 7: 800,
            16: 100, 18: 600, 21: 1000, 27: 2000, 28: 4000, 37: 100, 38: 600, 42: 1000, 48: 1000, 49: 600
        ]
        func parseExtBlocks(_ node: Any?) {
            if let dict = node as? [String: Any] {
                if let l1 = dict["Level1"] as? [String: Any] {
                    if let maxPQ = (l1["max_pq"] as? NSNumber)?.doubleValue, maxPQ > 0 { l1MaxNits = ColorMath.pqEOTF(maxPQ / 4095.0) }
                    if let minPQ = (l1["min_pq"] as? NSNumber)?.doubleValue, minPQ > 0 { l1MinNits = ColorMath.pqEOTF(minPQ / 4095.0) }
                    if let avgPQ = (l1["avg_pq"] as? NSNumber)?.doubleValue, avgPQ > 0 { l1AvgNits = ColorMath.pqEOTF(avgPQ / 4095.0) }
                }
                if let l2 = dict["Level2"] as? [String: Any],
                   let targetPQ = (l2["target_max_pq"] as? NSNumber)?.doubleValue, targetPQ > 0 {
                    let targetNits = ColorMath.pqEOTF(targetPQ / 4095.0)
                    trims.append(DoviTrimPass(
                        targetPeakNits: targetNits,
                        targetMinNits: 0,
                        targetPrimaries: .unknown,
                        level: 2,
                        slope: normalizeTrim(l2, "trim_slope"),
                        offset: normalizeTrim(l2, "trim_offset"),
                        power: normalizeTrim(l2, "trim_power"),
                        chromaWeight: normalizeTrim(l2, "trim_chroma_weight"),
                        saturationGain: normalizeTrim(l2, "trim_saturation_gain"),
                        msWeight: normalizeTrim(l2, "ms_weight")
                    ))
                }
                if let l8 = dict["Level8"] as? [String: Any] {
                    let idx = (l8["target_display_index"] as? NSNumber)?.intValue ?? 0
                    let l10 = l10Targets[idx]
                    let targetNits = (l8["target_max_pq"] as? NSNumber).map { ColorMath.pqEOTF($0.doubleValue / 4095.0) }
                        ?? l10?.maxNits ?? l8DefaultNits[idx] ?? 100.0
                    let targetMin = l10?.minNits ?? 0
                    let targetPrimaries = l10?.primaries ?? DoviTrimPass.defaultL8Primaries(forDisplayIndex: idx)
                    trims.append(DoviTrimPass(
                        targetPeakNits: targetNits,
                        targetMinNits: targetMin,
                        targetPrimaries: targetPrimaries,
                        level: 8,
                        slope: normalizeTrim(l8, "trim_slope"),
                        offset: normalizeTrim(l8, "trim_offset"),
                        power: normalizeTrim(l8, "trim_power"),
                        chromaWeight: normalizeTrim(l8, "trim_chroma_weight"),
                        saturationGain: normalizeTrim(l8, "trim_saturation_gain"),
                        msWeight: normalizeTrim(l8, "ms_weight"),
                        midContrast: normalizeTrim(l8, "target_mid_contrast"),
                        clipTrim: normalizeTrim(l8, "clip_trim")
                    ))
                }
                for key in dict.keys.sorted() { parseExtBlocks(dict[key]) }
            } else if let arr = node as? [Any] {
                for v in arr { parseExtBlocks(v) }
            }
        }
        parseExtBlocks(color)

        // NLQ / FEL extraction
        let disableResidual = (header["disable_residual_flag"] as? Bool) ?? (number(header, "disable_residual_flag") != 0)
        let elBitDepth = max(8, Int(number(header, "el_bit_depth_minus8")) + 8)
        let nlqMethodIsLinearDZ: Bool
        if let methodStr = mapping["nlq_method_idc"] as? String {
            let upper = methodStr.uppercased()
            nlqMethodIsLinearDZ = upper == "LINEAR_DZ" || upper == "LINEARDEADZONE"
        } else if let methodNum = mapping["nlq_method_idc"] as? NSNumber {
            nlqMethodIsLinearDZ = methodNum.intValue == 0
        } else {
            nlqMethodIsLinearDZ = true
        }
        var nlqParams: DoviNLQParams?
        if let nlqDict = mapping["nlq"] as? [String: Any] {
            func vec3(_ intKey: String, _ fracKey: String) -> SIMD3<Float> {
                let ints = nlqDict[intKey] as? [NSNumber]
                let fracs = nlqDict[fracKey] as? [NSNumber]
                return SIMD3<Float>(
                    Float((ints?[safe: 0]?.doubleValue ?? 0) + (fracs?[safe: 0]?.doubleValue ?? 0) / denominator),
                    Float((ints?[safe: 1]?.doubleValue ?? 0) + (fracs?[safe: 1]?.doubleValue ?? 0) / denominator),
                    Float((ints?[safe: 2]?.doubleValue ?? 0) + (fracs?[safe: 2]?.doubleValue ?? 0) / denominator)
                )
            }
            let offsets = nlqDict["nlq_offset"] as? [NSNumber]
            let offVec = SIMD3<Float>(
                Float(offsets?[safe: 0]?.doubleValue ?? 0),
                Float(offsets?[safe: 1]?.doubleValue ?? 0),
                Float(offsets?[safe: 2]?.doubleValue ?? 0)
            )
            nlqParams = DoviNLQParams(
                enabled: !disableResidual,
                elBitDepth: elBitDepth,
                offsetCode: offVec,
                vdrInMax: vec3("vdr_in_max_int", "vdr_in_max"),
                linearDeadzoneSlope: vec3("linear_deadzone_slope_int", "linear_deadzone_slope"),
                linearDeadzoneThreshold: vec3("linear_deadzone_threshold_int", "linear_deadzone_threshold")
            )
        } else if let nlqArr = mapping["nlq"] as? [[String: Any]], nlqArr.count == 3 {
            func comp(_ c: Int, _ intKey: String, _ fracKey: String) -> Float {
                Float(number(nlqArr[c], intKey) + number(nlqArr[c], fracKey) / denominator)
            }
            nlqParams = DoviNLQParams(
                enabled: !disableResidual,
                elBitDepth: elBitDepth,
                offsetCode: SIMD3(Float(number(nlqArr[0], "nlq_offset")), Float(number(nlqArr[1], "nlq_offset")), Float(number(nlqArr[2], "nlq_offset"))),
                vdrInMax: SIMD3(comp(0, "vdr_in_max_int", "vdr_in_max"), comp(1, "vdr_in_max_int", "vdr_in_max"), comp(2, "vdr_in_max_int", "vdr_in_max")),
                linearDeadzoneSlope: SIMD3(comp(0, "linear_deadzone_slope_int", "linear_deadzone_slope"), comp(1, "linear_deadzone_slope_int", "linear_deadzone_slope"), comp(2, "linear_deadzone_slope_int", "linear_deadzone_slope")),
                linearDeadzoneThreshold: SIMD3(comp(0, "linear_deadzone_threshold_int", "linear_deadzone_threshold"), comp(1, "linear_deadzone_threshold_int", "linear_deadzone_threshold"), comp(2, "linear_deadzone_threshold_int", "linear_deadzone_threshold"))
            )
        }
        let hasValidNLQ: Bool
        if let p = nlqParams {
            let hasVdrMax = p.vdrInMax.x > 0 || p.vdrInMax.y > 0 || p.vdrInMax.z > 0
            let hasDz = p.linearDeadzoneSlope.x > 0 || p.linearDeadzoneSlope.y > 0 || p.linearDeadzoneSlope.z > 0 ||
                        p.linearDeadzoneThreshold.x > 0 || p.linearDeadzoneThreshold.y > 0 || p.linearDeadzoneThreshold.z > 0
            hasValidNLQ = hasVdrMax && hasDz
        } else {
            hasValidNLQ = false
        }
        let isFEL = !disableResidual && nlqMethodIsLinearDZ && hasValidNLQ
        if !isFEL { nlqParams = nil }
        let resolvedMax = min(maximum, l1MaxNits ?? dynamicPeak(color) ?? maximum)
        return DoviRenderMetadata(
            shaderBytes: bytes,
            maximumNits: resolvedMax,
            minimumNits: minimum,
            l1MinNits: l1MinNits,
            l1AvgNits: l1AvgNits,
            trims: trims,
            nlq: nlqParams,
            isFEL: isFEL
        )
    }
}
