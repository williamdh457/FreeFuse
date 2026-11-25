import CDoviBridge
import Foundation
import simd

/// Stateful RPU parser; the returned immutable shader data owns everything needed by a reordered VT frame.
final class DolbyRPUParser {
    private var context = ff_dovi_create()
    private var rawRpu = FF_DoviParsedRpu()
    private var errBuffer = [CChar](repeating: 0, count: 256)

    deinit { ff_dovi_destroy(context) }
    func reset() { ff_dovi_destroy(context); context = ff_dovi_create() }

    func parse(_ nalu: Data) throws -> DoviRenderMetadata {
        errBuffer[0] = 0
        let status = nalu.withUnsafeBytes { ptr -> Int32 in
            let base = ptr.bindMemory(to: UInt8.self).baseAddress
            return ff_dovi_parse_raw(context, base, nalu.count, &rawRpu, &errBuffer, errBuffer.count)
        }
        guard status == 0 else {
            let msg = errBuffer[0] != 0 ? String(cString: errBuffer) : "RPU parser failed"
            throw FFError(code: -1, context: "RPU: \(msg)")
        }
        return try Self.buildMetadata(from: rawRpu)
    }

    private static func buildMetadata(from raw: FF_DoviParsedRpu) throws -> DoviRenderMetadata {
        let exponent = Double(raw.coefficient_log2_denom)
        guard raw.coefficient_data_type == 0, exponent >= 0, exponent <= 32,
              raw.mapping_color_space == 0 else {
            throw FFError(code: -1, context: "unsupported RPU mapping")
        }
        let denominator = pow(2.0, exponent)
        let maxCode = pow(2.0, Double(raw.bl_bit_depth_minus8) + 8.0) - 1.0

        @inline(__always)
        func simdMatrix3x3<T>(_ tuple: T, denominator: Double) -> simd_double3x3 {
            withUnsafeBytes(of: tuple) { buf in
                let p = buf.bindMemory(to: Int16.self)
                return simd_double3x3(rows: [
                    SIMD3(Double(p[0]) / denominator, Double(p[1]) / denominator, Double(p[2]) / denominator),
                    SIMD3(Double(p[3]) / denominator, Double(p[4]) / denominator, Double(p[5]) / denominator),
                    SIMD3(Double(p[6]) / denominator, Double(p[7]) / denominator, Double(p[8]) / denominator)
                ])
            }
        }

        let maximum = ColorMath.pqEOTF(Double(raw.source_max_pq) / 4095.0)
        let minimum = ColorMath.pqEOTF(Double(raw.source_min_pq) / 4095.0)

        var bytes = Data(count: 3520)
        var validationError: FFError?
        bytes.withUnsafeMutableBytes { rawOut in
            let vecs = rawOut.bindMemory(to: SIMD4<Float>.self)
            var idx = 0
            @inline(__always)
            func emit(_ v: SIMD4<Float>) {
                vecs[idx] = v
                idx += 1
            }
            @inline(__always)
            func emitMatrix(_ m: simd_double3x3) {
                for c in 0..<3 {
                    emit(SIMD4(Float(m[c].x), Float(m[c].y), Float(m[c].z), 0))
                }
                emit(SIMD4(0, 0, 0, 1))
            }

            emitMatrix(simdMatrix3x3(raw.ycc_to_rgb_coef, denominator: 8192.0))
            emit(SIMD4(
                Float(Double(raw.ycc_to_rgb_offset.0) / 268435456.0),
                Float(Double(raw.ycc_to_rgb_offset.1) / 268435456.0),
                Float(Double(raw.ycc_to_rgb_offset.2) / 268435456.0),
                0
            ))
            let lmsFrom2020 = DoviParams.hpe * ColorMath.rgbToXYZ(ColorMath.bt2020)
            emitMatrix(lmsFrom2020.inverse * simdMatrix3x3(raw.rgb_to_lms_coef, denominator: 16384.0))
            emit(SIMD4(Float(maximum), Float(minimum), 0, 0))

            withUnsafeBytes(of: raw.curves) { curvesBuf in
                let curvesPtr = curvesBuf.bindMemory(to: FF_DoviCurve.self)
                for c in 0..<3 {
                    let curve = curvesPtr[c]
                    let n = Int(curve.num_pivots)
                    guard (2...9).contains(n) else {
                        validationError = FFError(code: -1, context: "invalid RPU pivots")
                        return
                    }
                    var p = (Float(1), Float(1), Float(1), Float(1), Float(1), Float(1), Float(1), Float(1), Float(1))
                    var sum = 0.0
                    withUnsafeBytes(of: curve.pivots) { pivBuf in
                        let piv = pivBuf.bindMemory(to: UInt16.self)
                        withUnsafeMutableBytes(of: &p) { pBuf in
                            let pf = pBuf.bindMemory(to: Float.self)
                            for i in 0..<n {
                                sum += Double(piv[i])
                                pf[i] = Float(sum / maxCode)
                            }
                        }
                    }
                    guard sum <= maxCode else {
                        validationError = FFError(code: -1, context: "RPU pivot overflow")
                        return
                    }
                    emit(SIMD4(p.0, p.1, p.2, p.3))
                    emit(SIMD4(p.4, p.5, p.6, p.7))
                    emit(SIMD4(p.8, 0, 0, 0))
                    emit(SIMD4(Float(n - 1), 0, 0, 0))

                    let isMMR = curve.mapping_idc == 1
                    @inline(__always)
                    func methodVal(_ piece: Int) -> Float { (isMMR && piece < n - 1) ? 1 : 0 }
                    emit(SIMD4(methodVal(0), methodVal(1), methodVal(2), methodVal(3)))
                    emit(SIMD4(methodVal(4), methodVal(5), methodVal(6), methodVal(7)))

                    withUnsafeBytes(of: curve.poly_coef_int) { intBuf in
                        withUnsafeBytes(of: curve.poly_coef) { fracBuf in
                            let ints = intBuf.bindMemory(to: Int64.self)
                            let fracs = fracBuf.bindMemory(to: UInt64.self)
                            for i in 0..<8 {
                                let base = i * 3
                                let c0 = Float(Double(ints[base + 0]) + Double(fracs[base + 0]) / denominator)
                                let c1 = Float(Double(ints[base + 1]) + Double(fracs[base + 1]) / denominator)
                                let c2 = Float(Double(ints[base + 2]) + Double(fracs[base + 2]) / denominator)
                                emit(SIMD4(c0, c1, c2, 0))
                            }
                        }
                    }

                    withUnsafeBytes(of: curve.mmr_order_minus1) { ordBuf in
                        withUnsafeBytes(of: curve.mmr_constant_int) { cIntBuf in
                            withUnsafeBytes(of: curve.mmr_constant) { cFracBuf in
                                let ords = ordBuf.bindMemory(to: UInt8.self)
                                let cInts = cIntBuf.bindMemory(to: Int64.self)
                                let cFracs = cFracBuf.bindMemory(to: UInt64.self)
                                for i in 0..<8 {
                                    let ord: Float = (isMMR && i < n - 1) ? Float(ords[i]) + 1 : 0
                                    let cst = Float(Double(cInts[i]) + Double(cFracs[i]) / denominator)
                                    emit(SIMD4(ord, cst, 0, 0))
                                }
                            }
                        }
                    }

                    withUnsafeBytes(of: curve.mmr_coef_int) { mIntBuf in
                        withUnsafeBytes(of: curve.mmr_coef) { mFracBuf in
                            let mInts = mIntBuf.bindMemory(to: Int64.self)
                            let mFracs = mFracBuf.bindMemory(to: UInt64.self)
                            for i in 0..<8 {
                                for order in 0..<3 {
                                    let base = (i * 3 + order) * 7
                                    let v0 = Float(Double(mInts[base + 0]) + Double(mFracs[base + 0]) / denominator)
                                    let v1 = Float(Double(mInts[base + 1]) + Double(mFracs[base + 1]) / denominator)
                                    let v2 = Float(Double(mInts[base + 2]) + Double(mFracs[base + 2]) / denominator)
                                    let v3 = Float(Double(mInts[base + 3]) + Double(mFracs[base + 3]) / denominator)
                                    let v4 = Float(Double(mInts[base + 4]) + Double(mFracs[base + 4]) / denominator)
                                    let v5 = Float(Double(mInts[base + 5]) + Double(mFracs[base + 5]) / denominator)
                                    let v6 = Float(Double(mInts[base + 6]) + Double(mFracs[base + 6]) / denominator)
                                    emit(SIMD4(v0, v1, v2, v3))
                                    emit(SIMD4(v4, v5, v6, 0))
                                }
                            }
                        }
                    }
                }
            }
        }
        if let validationError { throw validationError }

        let l1MinNits = (raw.has_l1 && raw.l1_min_pq > 0) ? ColorMath.pqEOTF(Double(raw.l1_min_pq) / 4095.0) : minimum
        let l1AvgNits = (raw.has_l1 && raw.l1_avg_pq > 0) ? ColorMath.pqEOTF(Double(raw.l1_avg_pq) / 4095.0) : 0.0
        let l1MaxNits: Double? = (raw.has_l1 && raw.l1_max_pq > 0) ? ColorMath.pqEOTF(Double(raw.l1_max_pq) / 4095.0) : nil

        struct L10Target {
            let maxNits: Double
            let minNits: Double
            let primaries: ColorPrimaries
        }
        var l10Targets: [Int: L10Target] = [:]
        let l10Count = min(Int(raw.l10_count), Int(FF_DOVI_MAX_L10))
        if l10Count > 0 {
            withUnsafeBytes(of: raw.l10) { buf in
                let ptr = buf.bindMemory(to: FF_DoviLevel10.self)
                for i in 0..<l10Count {
                    let b = ptr[i]
                    guard b.target_max_pq > 0 else { continue }
                    let maxNits = ColorMath.pqEOTF(Double(b.target_max_pq) / 4095.0)
                    let minNits = b.target_min_pq > 0 ? ColorMath.pqEOTF(Double(b.target_min_pq) / 4095.0) : 0
                    let primaries = DoviTrimPass.primaries(fromDoviIndex: Int(b.target_primary_index))
                    l10Targets[Int(b.target_display_index)] = L10Target(maxNits: maxNits, minNits: minNits, primaries: primaries)
                }
            }
        }

        @inline(__always)
        func normU16(_ v: UInt16) -> Float { Float((Double(v) - 2048.0) / 2048.0) }
        @inline(__always)
        func normMS(_ v: Int16) -> Float { v < 0 ? 0 : Float((Double(v) - 2048.0) / 2048.0) }

        var trims: [DoviTrimPass] = []
        let l2Count = min(Int(raw.l2_count), Int(FF_DOVI_MAX_L2))
        let l8Count = min(Int(raw.l8_count), Int(FF_DOVI_MAX_L8))
        trims.reserveCapacity(l2Count + l8Count)

        if l2Count > 0 {
            withUnsafeBytes(of: raw.l2) { buf in
                let ptr = buf.bindMemory(to: FF_DoviLevel2.self)
                for i in 0..<l2Count {
                    let b = ptr[i]
                    guard b.target_max_pq > 0 else { continue }
                    trims.append(DoviTrimPass(
                        targetPeakNits: ColorMath.pqEOTF(Double(b.target_max_pq) / 4095.0),
                        targetMinNits: 0,
                        targetPrimaries: .unknown,
                        level: 2,
                        slope: normU16(b.trim_slope),
                        offset: normU16(b.trim_offset),
                        power: normU16(b.trim_power),
                        chromaWeight: normU16(b.trim_chroma_weight),
                        saturationGain: normU16(b.trim_saturation_gain),
                        msWeight: normMS(b.ms_weight)
                    ))
                }
            }
        }

        if l8Count > 0 {
            withUnsafeBytes(of: raw.l8) { buf in
                let ptr = buf.bindMemory(to: FF_DoviLevel8.self)
                for i in 0..<l8Count {
                    let b = ptr[i]
                    let idx = Int(b.target_display_index)
                    let l10 = l10Targets[idx]
                    let preset = DoviTrimPass.presetTarget(forDisplayIndex: idx)
                    let targetNits: Double
                    if let l10 {
                        targetNits = l10.maxNits
                    } else if let preset, !preset.isCinema {
                        targetNits = preset.peakNits
                    } else {
                        continue
                    }
                    trims.append(DoviTrimPass(
                        targetPeakNits: targetNits,
                        targetMinNits: l10?.minNits ?? preset?.minNits ?? 0,
                        targetPrimaries: l10?.primaries ?? preset?.primaries ?? .unknown,
                        level: 8,
                        slope: normU16(b.trim_slope),
                        offset: normU16(b.trim_offset),
                        power: normU16(b.trim_power),
                        chromaWeight: normU16(b.trim_chroma_weight),
                        saturationGain: normU16(b.trim_saturation_gain),
                        msWeight: normU16(b.ms_weight),
                        midContrast: normU16(b.target_mid_contrast),
                        clipTrim: normU16(b.clip_trim)
                    ))
                }
            }
        }

        let disableResidual = raw.disable_residual_flag
        let elBitDepth = max(8, Int(raw.el_bit_depth_minus8) + 8)
        let nlqMethodIsLinearDZ = raw.nlq_method_idc == 0 || raw.nlq_method_idc == -1
        var nlqParams: DoviNLQParams?
        if raw.has_nlq {
            let offVec = SIMD3<Float>(Float(raw.nlq_offset.0), Float(raw.nlq_offset.1), Float(raw.nlq_offset.2))
            let vdrInMax = SIMD3<Float>(
                Float(Double(raw.vdr_in_max_int.0) + Double(raw.vdr_in_max.0) / denominator),
                Float(Double(raw.vdr_in_max_int.1) + Double(raw.vdr_in_max.1) / denominator),
                Float(Double(raw.vdr_in_max_int.2) + Double(raw.vdr_in_max.2) / denominator)
            )
            let dzSlope = SIMD3<Float>(
                Float(Double(raw.linear_deadzone_slope_int.0) + Double(raw.linear_deadzone_slope.0) / denominator),
                Float(Double(raw.linear_deadzone_slope_int.1) + Double(raw.linear_deadzone_slope.1) / denominator),
                Float(Double(raw.linear_deadzone_slope_int.2) + Double(raw.linear_deadzone_slope.2) / denominator)
            )
            let dzThresh = SIMD3<Float>(
                Float(Double(raw.linear_deadzone_threshold_int.0) + Double(raw.linear_deadzone_threshold.0) / denominator),
                Float(Double(raw.linear_deadzone_threshold_int.1) + Double(raw.linear_deadzone_threshold.1) / denominator),
                Float(Double(raw.linear_deadzone_threshold_int.2) + Double(raw.linear_deadzone_threshold.2) / denominator)
            )
            nlqParams = DoviNLQParams(
                enabled: !disableResidual,
                elBitDepth: elBitDepth,
                offsetCode: offVec,
                vdrInMax: vdrInMax,
                linearDeadzoneSlope: dzSlope,
                linearDeadzoneThreshold: dzThresh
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

        let resolvedMax = min(maximum, l1MaxNits ?? maximum)
        return DoviRenderMetadata(
            shaderBytes: bytes,
            maximumNits: resolvedMax,
            minimumNits: minimum,
            sourceMaxNits: maximum,
            l1MinNits: l1MinNits,
            l1AvgNits: l1AvgNits,
            trims: trims,
            nlq: nlqParams,
            isFEL: isFEL
        )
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
                    let idx = (l8["target_display_index"] as? NSNumber)?.intValue ?? -1
                    let l10 = l10Targets[idx]
                    let preset = DoviTrimPass.presetTarget(forDisplayIndex: idx)
                    let explicitNits = (l8["target_max_pq"] as? NSNumber).map { ColorMath.pqEOTF($0.doubleValue / 4095.0) }
                    let resolvedNits: Double?
                    if let explicitNits, explicitNits > 0 {
                        resolvedNits = explicitNits
                    } else if let l10 {
                        resolvedNits = l10.maxNits
                    } else if let preset, !preset.isCinema {
                        resolvedNits = preset.peakNits
                    } else {
                        resolvedNits = nil
                    }
                    if let targetNits = resolvedNits {
                        let targetMin = l10?.minNits ?? preset?.minNits ?? 0
                        let targetPrimaries = l10?.primaries ?? preset?.primaries ?? .unknown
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
            sourceMaxNits: maximum,
            l1MinNits: l1MinNits,
            l1AvgNits: l1AvgNits,
            trims: trims,
            nlq: nlqParams,
            isFEL: isFEL
        )
    }
}
