import CFFmpeg
import CoreVideo
import Metal
import simd
import XCTest
@testable import FuseCore

final class DolbyVisionFullTests: XCTestCase {
    func testDoviTrimPassInterpolationPQDomain() {
        let trims = [
            DoviTrimPass(targetPeakNits: 100, slope: 0.2, offset: -0.1, power: 0.4, chromaWeight: 0.2, saturationGain: 0.1),
            DoviTrimPass(targetPeakNits: 1000, slope: 0.6, offset: 0.3, power: 0.0, chromaWeight: 0.6, saturationGain: 0.5)
        ]
        let below = DoviTrimPass.interpolated(from: trims, targetPeakNits: 50)
        XCTAssertEqual(below?.slope, 0.2)
        let above = DoviTrimPass.interpolated(from: trims, targetPeakNits: 2000)
        XCTAssertEqual(above?.slope, 0.6)

        let pq100 = ColorMath.pqOETF(100)
        let pq1000 = ColorMath.pqOETF(1000)
        let midNits = 400.0
        let pqMid = ColorMath.pqOETF(midNits)
        let expectedT = Float((pqMid - pq100) / (pq1000 - pq100))

        let interp = try! XCTUnwrap(DoviTrimPass.interpolated(from: trims, targetPeakNits: midNits))
        XCTAssertEqual(interp.slope, 0.2 + (0.6 - 0.2) * expectedT, accuracy: 1e-4)
        XCTAssertEqual(interp.offset, -0.1 + (0.3 - (-0.1)) * expectedT, accuracy: 1e-4)
        XCTAssertEqual(interp.power, 0.4 + (0.0 - 0.4) * expectedT, accuracy: 1e-4)
        XCTAssertEqual(interp.chromaWeight, 0.2 + (0.6 - 0.2) * expectedT, accuracy: 1e-4)
    }

    func testDolbyRPUParserL1L2L8AndNLQ() throws {
        let identityCurve: [String: Any] = [
            "pivots": [0, 1023],
            "mapping_idc": "Polynomial",
            "poly_coef_int": [[0, 1, 0]],
            "poly_coef": [[0, 0, 0]]
        ]
        let json: [String: Any] = [
            "header": [
                "coefficient_data_type": 0,
                "coefficient_log2_denom": 10,
                "bl_bit_depth_minus8": 2,
                "el_bit_depth_minus8": 2,
                "disable_residual_flag": false
            ],
            "rpu_data_mapping": [
                "mapping_color_space": 0,
                "curves": [identityCurve, identityCurve, identityCurve],
                "nlq": [
                    "nlq_offset": [512, 512, 512],
                    "vdr_in_max_int": [1, 1, 1],
                    "vdr_in_max": [0, 0, 0],
                    "linear_deadzone_slope_int": [0, 0, 0],
                    "linear_deadzone_slope": [512, 512, 512],
                    "linear_deadzone_threshold_int": [0, 0, 0],
                    "linear_deadzone_threshold": [64, 64, 64]
                ]
            ],
            "vdr_dm_data": [
                "source_max_pq": 3079,
                "source_min_pq": 62,
                "ycc_to_rgb_coef0": 8192, "ycc_to_rgb_coef1": 0, "ycc_to_rgb_coef2": 0,
                "ycc_to_rgb_coef3": 0, "ycc_to_rgb_coef4": 8192, "ycc_to_rgb_coef5": 0,
                "ycc_to_rgb_coef6": 0, "ycc_to_rgb_coef7": 0, "ycc_to_rgb_coef8": 8192,
                "ycc_to_rgb_offset0": 0, "ycc_to_rgb_offset1": 0, "ycc_to_rgb_offset2": 0,
                "rgb_to_lms_coef0": 16384, "rgb_to_lms_coef1": 0, "rgb_to_lms_coef2": 0,
                "rgb_to_lms_coef3": 0, "rgb_to_lms_coef4": 16384, "rgb_to_lms_coef5": 0,
                "rgb_to_lms_coef6": 0, "rgb_to_lms_coef7": 0, "rgb_to_lms_coef8": 16384,
                "cmv29_metadata": [
                    "ext_metadata_blocks": [
                        ["Level1": ["min_pq": 62, "max_pq": 2800, "avg_pq": 1500]],
                        ["Level2": [
                            "target_max_pq": 2081,
                            "trim_slope": 3072,
                            "trim_offset": 1024,
                            "trim_power": 2048,
                            "trim_chroma_weight": 2560,
                            "trim_saturation_gain": 2048,
                            "ms_weight": -1
                        ]]
                    ]
                ],
                "cmv40_metadata": [
                    "ext_metadata_blocks": [
                        ["Level8": [
                            "target_display_index": 1,
                            "trim_slope": 2048,
                            "trim_offset": 2048,
                            "trim_power": 2560,
                            "trim_chroma_weight": 2048,
                            "trim_saturation_gain": 2560,
                            "ms_weight": 2048,
                            "target_mid_contrast": 2304,
                            "clip_trim": 2048
                        ]]
                    ]
                ]
            ]
        ]

        let meta = try DolbyRPUParser.parameters(json)
        XCTAssertTrue(meta.isFEL)
        XCTAssertGreaterThan(meta.l1AvgNits, 0)
        XCTAssertEqual(meta.l1MinNits, ColorMath.pqEOTF(62.0 / 4095.0), accuracy: 1e-4)
        XCTAssertEqual(meta.trims.count, 2)
        XCTAssertEqual(meta.trims[0].slope, 0.5, accuracy: 1e-3)
        XCTAssertEqual(meta.trims[0].offset, -0.5, accuracy: 1e-3)
        XCTAssertEqual(meta.trims[0].msWeight, 0, accuracy: 1e-3)
        XCTAssertEqual(meta.trims[1].targetPeakNits, 600, accuracy: 1e-3)
        XCTAssertEqual(meta.trims[1].power, 0.25, accuracy: 1e-3)
        let nlq = try XCTUnwrap(meta.nlq)
        XCTAssertTrue(nlq.enabled)
        XCTAssertEqual(nlq.elBitDepth, 10)
        XCTAssertEqual(nlq.offsetCode.x, 512.0, accuracy: 1e-3)
        XCTAssertEqual(nlq.vdrInMax.x, 1.0, accuracy: 1e-3)
        XCTAssertEqual(nlq.linearDeadzoneSlope.x, 0.5, accuracy: 1e-3)
        XCTAssertEqual(nlq.linearDeadzoneThreshold.x, 64.0 / 1024.0, accuracy: 1e-3)

        // Backward compatibility when trim & NLQ blocks are absent
        var minimal = json
        var minHeader = minimal["header"] as! [String: Any]
        minHeader.removeValue(forKey: "disable_residual_flag")
        minimal["header"] = minHeader
        var minMap = minimal["rpu_data_mapping"] as! [String: Any]
        minMap.removeValue(forKey: "nlq")
        minimal["rpu_data_mapping"] = minMap
        var minDM = minimal["vdr_dm_data"] as! [String: Any]
        minDM.removeValue(forKey: "cmv29_metadata")
        minDM.removeValue(forKey: "cmv40_metadata")
        minimal["vdr_dm_data"] = minDM
        let minMeta = try DolbyRPUParser.parameters(minimal)
        XCTAssertFalse(minMeta.isFEL)
        XCTAssertNil(minMeta.nlq)
        XCTAssertTrue(minMeta.trims.isEmpty)
    }

    func testHDR10PlusMultiWindowSpatialBlending() throws {
        var raw = AVDynamicHDRPlus()
        raw.num_windows = 2
        raw.params.0.tone_mapping_flag = 1
        raw.params.0.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        raw.params.0.knee_point_x = AVRational(num: 1, den: 2)
        raw.params.0.knee_point_y = AVRational(num: 1, den: 4)
        raw.params.0.num_bezier_curve_anchors = 1
        raw.params.0.bezier_curve_anchors.0 = AVRational(num: 1, den: 4)
        raw.params.0.window_upper_left_corner_x = AVRational(num: 0, den: 1)
        raw.params.0.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        raw.params.0.window_lower_right_corner_x = AVRational(num: 1, den: 1)
        raw.params.0.window_lower_right_corner_y = AVRational(num: 1, den: 1)

        raw.params.1.tone_mapping_flag = 1
        raw.params.1.maxscl = (AVRational(num: 1, den: 10), AVRational(num: 1, den: 10), AVRational(num: 1, den: 10))
        raw.params.1.knee_point_x = AVRational(num: 1, den: 5)
        raw.params.1.knee_point_y = AVRational(num: 4, den: 5)
        raw.params.1.num_bezier_curve_anchors = 1
        raw.params.1.bezier_curve_anchors.0 = AVRational(num: 9, den: 10)
        raw.params.1.window_upper_left_corner_x = AVRational(num: 1, den: 2)
        raw.params.1.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        raw.params.1.window_lower_right_corner_x = AVRational(num: 1, den: 1)
        raw.params.1.window_lower_right_corner_y = AVRational(num: 1, den: 1)

        let hp = try XCTUnwrap(HDR10PlusMetadata(raw))
        XCTAssertEqual(hp.windows.count, 2)
        XCTAssertEqual(hp.windows[1].bounds, SIMD4<Float>(0.5, 0, 1, 1))

        let pb = try make10BitPixelBuffer(width: 64, height: 32, yCode: 600, cbCode: 512, crCode: 512)
        let color = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, fullRange: false, bitDepth: 10)
        let frame = VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: hp)
        let pixels = try renderOffscreen(frame: frame, width: 64, height: 32)
        let leftPixel = pixels[16 * 64 + 16]
        let rightPixel = pixels[16 * 64 + 48]
        XCTAssertGreaterThan(rightPixel.x, leftPixel.x + 0.05)
    }

    func testUnwrapUNSPEC63() {
        let valid = Data([0x7E, 0x01, 0x40, 0x01, 0x0C])
        XCTAssertEqual(DoviELDecoder.unwrapUNSPEC63(valid), Data([0x40, 0x01, 0x0C]))

        let rpu62 = Data([0x7C, 0x01, 0xAA, 0xBB])
        XCTAssertNil(DoviELDecoder.unwrapUNSPEC63(rpu62))

        let tooShort = Data([0x7E, 0x01])
        XCTAssertNil(DoviELDecoder.unwrapUNSPEC63(tooShort))
    }

    func testDoviP7FELOffscreenReconstruction() throws {
        let identityCurve: [String: Any] = [
            "pivots": [0, 1023],
            "mapping_idc": "Polynomial",
            "poly_coef_int": [[0, 1, 0]],
            "poly_coef": [[0, 0, 0]]
        ]
        let json: [String: Any] = [
            "header": [
                "coefficient_data_type": 0,
                "coefficient_log2_denom": 10,
                "bl_bit_depth_minus8": 2,
                "el_bit_depth_minus8": 2,
                "disable_residual_flag": false
            ],
            "rpu_data_mapping": [
                "mapping_color_space": 0,
                "curves": [identityCurve, identityCurve, identityCurve],
                "nlq": [
                    "nlq_offset": [512, 512, 512],
                    "vdr_in_max_int": [0, 0, 0],
                    "vdr_in_max": [256, 256, 256],
                    "linear_deadzone_slope_int": [0, 0, 0],
                    "linear_deadzone_slope": [4, 4, 4],
                    "linear_deadzone_threshold_int": [0, 0, 0],
                    "linear_deadzone_threshold": [64, 64, 64]
                ]
            ],
            "vdr_dm_data": [
                "source_max_pq": 3079,
                "source_min_pq": 62,
                "ycc_to_rgb_coef0": 8192, "ycc_to_rgb_coef1": 0, "ycc_to_rgb_coef2": 0,
                "ycc_to_rgb_coef3": 0, "ycc_to_rgb_coef4": 8192, "ycc_to_rgb_coef5": 0,
                "ycc_to_rgb_coef6": 0, "ycc_to_rgb_coef7": 0, "ycc_to_rgb_coef8": 8192,
                "ycc_to_rgb_offset0": 0, "ycc_to_rgb_offset1": 0, "ycc_to_rgb_offset2": 0,
                "rgb_to_lms_coef0": 16384, "rgb_to_lms_coef1": 0, "rgb_to_lms_coef2": 0,
                "rgb_to_lms_coef3": 0, "rgb_to_lms_coef4": 16384, "rgb_to_lms_coef5": 0,
                "rgb_to_lms_coef6": 0, "rgb_to_lms_coef7": 0, "rgb_to_lms_coef8": 16384
            ]
        ]
        let dovi = try DolbyRPUParser.parameters(json)
        XCTAssertTrue(dovi.isFEL)
        let blPB = try make10BitPixelBuffer(width: 64, height: 32, yCode: 400, cbCode: 512, crCode: 512)
        let elModeratePB = try make10BitPixelBuffer(width: 32, height: 16, yCode: 530, cbCode: 512, crCode: 512)
        let elMaxPB = try make10BitPixelBuffer(width: 32, height: 16, yCode: 900, cbCode: 512, crCode: 512)
        let dvConfig = DolbyVisionConfig(profile: 7, level: 6, rpuPresent: true, elPresent: true, blPresent: true, blSignalCompatibilityID: 1)
        let color = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, fullRange: false, bitDepth: 10, dolbyVision: dvConfig)

        let frameNoEL = VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: dovi, elPixelBuffer: nil)
        let frameModEL = VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: dovi, elPixelBuffer: elModeratePB)
        let frameMaxEL = VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: dovi, elPixelBuffer: elMaxPB)

        let outNoEL = try renderOffscreen(frame: frameNoEL, width: 64, height: 32)
        let outModEL = try renderOffscreen(frame: frameModEL, width: 64, height: 32)
        let outMaxEL = try renderOffscreen(frame: frameMaxEL, width: 64, height: 32)
        let centerNoEL = outNoEL[16 * 64 + 32]
        let centerModEL = outModEL[16 * 64 + 32]
        let centerMaxEL = outMaxEL[16 * 64 + 32]
        XCTAssertGreaterThan(centerModEL.x, centerNoEL.x + 0.01)
        XCTAssertGreaterThan(centerMaxEL.x, centerModEL.x + 0.01)

        // Verify vdrInMax clamp caps residual at vdrInMax (0.25) even at extreme EL code 1020
        let elExtremePB = try make10BitPixelBuffer(width: 32, height: 16, yCode: 1020, cbCode: 512, crCode: 512)
        let frameExtremeEL = VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: dovi, elPixelBuffer: elExtremePB)
        let outExtremeEL = try renderOffscreen(frame: frameExtremeEL, width: 64, height: 32)
        XCTAssertEqual(outExtremeEL[16 * 64 + 32].x, centerMaxEL.x, accuracy: 1e-4)
    }

    func testMELDoesNotActivateFEL() throws {
        let identityCurve: [String: Any] = [
            "pivots": [0, 1023],
            "mapping_idc": "Polynomial",
            "poly_coef_int": [[0, 1, 0]],
            "poly_coef": [[0, 0, 0]]
        ]
        let melJSON: [String: Any] = [
            "header": [
                "coefficient_data_type": 0,
                "coefficient_log2_denom": 10,
                "bl_bit_depth_minus8": 2,
                "el_bit_depth_minus8": 2,
                "disable_residual_flag": false
            ],
            "rpu_data_mapping": [
                "mapping_color_space": 0,
                "curves": [identityCurve, identityCurve, identityCurve],
                "nlq": [
                    "nlq_offset": [512, 512, 512],
                    "vdr_in_max_int": [1, 1, 1],
                    "vdr_in_max": [0, 0, 0],
                    "linear_deadzone_slope_int": [0, 0, 0],
                    "linear_deadzone_slope": [0, 0, 0],
                    "linear_deadzone_threshold_int": [0, 0, 0],
                    "linear_deadzone_threshold": [0, 0, 0]
                ]
            ],
            "vdr_dm_data": [
                "source_max_pq": 3079,
                "source_min_pq": 62,
                "ycc_to_rgb_coef0": 8192, "ycc_to_rgb_coef1": 0, "ycc_to_rgb_coef2": 0,
                "ycc_to_rgb_coef3": 0, "ycc_to_rgb_coef4": 8192, "ycc_to_rgb_coef5": 0,
                "ycc_to_rgb_coef6": 0, "ycc_to_rgb_coef7": 0, "ycc_to_rgb_coef8": 8192,
                "ycc_to_rgb_offset0": 0, "ycc_to_rgb_offset1": 0, "ycc_to_rgb_offset2": 0,
                "rgb_to_lms_coef0": 16384, "rgb_to_lms_coef1": 0, "rgb_to_lms_coef2": 0,
                "rgb_to_lms_coef3": 0, "rgb_to_lms_coef4": 16384, "rgb_to_lms_coef5": 0,
                "rgb_to_lms_coef6": 0, "rgb_to_lms_coef7": 0, "rgb_to_lms_coef8": 16384
            ]
        ]
        let melMeta = try DolbyRPUParser.parameters(melJSON)
        XCTAssertFalse(melMeta.isFEL)
        XCTAssertNil(melMeta.nlq)

        let blPB = try make10BitPixelBuffer(width: 64, height: 32, yCode: 400, cbCode: 512, crCode: 512)
        let elPB = try make10BitPixelBuffer(width: 32, height: 16, yCode: 900, cbCode: 512, crCode: 512)
        let dvConfig = DolbyVisionConfig(profile: 7, level: 6, rpuPresent: true, elPresent: true, blPresent: true, blSignalCompatibilityID: 1)
        let color = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, fullRange: false, bitDepth: 10, dolbyVision: dvConfig)

        let outNoEL = try renderOffscreen(frame: VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: melMeta, elPixelBuffer: nil), width: 64, height: 32)
        let outWithEL = try renderOffscreen(frame: VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: melMeta, elPixelBuffer: elPB), width: 64, height: 32)
        XCTAssertEqual(outWithEL[16 * 64 + 32].x, outNoEL[16 * 64 + 32].x, accuracy: 1e-6)
    }

    func testDoviTrimSamePeakPrefersL8AndNeutralReturnsNil() throws {
        let trims = [
            DoviTrimPass(targetPeakNits: 600, level: 2, slope: 0.1),
            DoviTrimPass(targetPeakNits: 600, level: 8, slope: 0.45),
            DoviTrimPass(targetPeakNits: 1000, level: 2, slope: 0.2)
        ]
        let picked = try XCTUnwrap(DoviTrimPass.interpolated(from: trims, targetPeakNits: 600))
        XCTAssertEqual(picked.level, 8)
        XCTAssertEqual(picked.slope, 0.45, accuracy: 1e-5)

        let neutralTrims = [
            DoviTrimPass(targetPeakNits: 100, level: 2),
            DoviTrimPass(targetPeakNits: 1000, level: 8)
        ]
        XCTAssertNil(DoviTrimPass.interpolated(from: neutralTrims, targetPeakNits: 400))
    }

    func testDoviTrimMsWeightAndClipTrimEffect() throws {
        let identityCurve: [String: Any] = [
            "pivots": [0, 1023],
            "mapping_idc": "Polynomial",
            "poly_coef_int": [[0, 1, 0]],
            "poly_coef": [[0, 0, 0]]
        ]
        let baseJSON: [String: Any] = [
            "header": [
                "coefficient_data_type": 0,
                "coefficient_log2_denom": 10,
                "bl_bit_depth_minus8": 2,
                "el_bit_depth_minus8": 2,
                "disable_residual_flag": true
            ],
            "rpu_data_mapping": [
                "mapping_color_space": 0,
                "curves": [identityCurve, identityCurve, identityCurve]
            ],
            "vdr_dm_data": [
                "source_max_pq": 3079,
                "source_min_pq": 62,
                "ycc_to_rgb_coef0": 8192, "ycc_to_rgb_coef1": 0, "ycc_to_rgb_coef2": 0,
                "ycc_to_rgb_coef3": 0, "ycc_to_rgb_coef4": 8192, "ycc_to_rgb_coef5": 0,
                "ycc_to_rgb_coef6": 0, "ycc_to_rgb_coef7": 0, "ycc_to_rgb_coef8": 8192,
                "ycc_to_rgb_offset0": 0, "ycc_to_rgb_offset1": 0, "ycc_to_rgb_offset2": 0,
                "rgb_to_lms_coef0": 16384, "rgb_to_lms_coef1": 0, "rgb_to_lms_coef2": 0,
                "rgb_to_lms_coef3": 0, "rgb_to_lms_coef4": 16384, "rgb_to_lms_coef5": 0,
                "rgb_to_lms_coef6": 0, "rgb_to_lms_coef7": 0, "rgb_to_lms_coef8": 16384
            ]
        ]
        let baseMeta = try DolbyRPUParser.parameters(baseJSON)
        let trimBase = DoviRenderMetadata(
            shaderBytes: baseMeta.shaderBytes,
            maximumNits: baseMeta.maximumNits,
            minimumNits: baseMeta.minimumNits,
            trims: [DoviTrimPass(targetPeakNits: 400, level: 8, slope: 0.4, msWeight: 0.0, clipTrim: 0.0)]
        )
        let trimMS = DoviRenderMetadata(
            shaderBytes: baseMeta.shaderBytes,
            maximumNits: baseMeta.maximumNits,
            minimumNits: baseMeta.minimumNits,
            trims: [DoviTrimPass(targetPeakNits: 400, level: 8, slope: 0.4, msWeight: 0.9, clipTrim: 0.0)]
        )
        let trimClip = DoviRenderMetadata(
            shaderBytes: baseMeta.shaderBytes,
            maximumNits: baseMeta.maximumNits,
            minimumNits: baseMeta.minimumNits,
            trims: [DoviTrimPass(targetPeakNits: 400, level: 8, slope: 0.4, msWeight: 0.0, clipTrim: -0.9)]
        )

        let pb = try make10BitPixelBuffer(width: 64, height: 32, yCode: 720, cbCode: 650, crCode: 400)
        let dvConfig = DolbyVisionConfig(profile: 8, level: 6, rpuPresent: true, elPresent: false, blPresent: true, blSignalCompatibilityID: 1)
        let color = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, fullRange: false, bitDepth: 10, dolbyVision: dvConfig)

        let outBase = try renderOffscreen(frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: trimBase), width: 64, height: 32)
        let outMS = try renderOffscreen(frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: trimMS), width: 64, height: 32)
        let outClip = try renderOffscreen(frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: trimClip), width: 64, height: 32)

        let pBase = outBase[16 * 64 + 32]
        let pMS = outMS[16 * 64 + 32]
        let pClip = outClip[16 * 64 + 32]
        XCTAssertGreaterThan(abs(pMS.x - pBase.x) + abs(pMS.y - pBase.y) + abs(pMS.z - pBase.z), 0.01)
        XCTAssertLessThan(pClip.x, pBase.x - 0.05)
    }

    // MARK: - Helpers

    private func make10BitPixelBuffer(width: Int, height: Int, yCode: UInt16, cbCode: UInt16, crCode: UInt16) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:]]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attrs as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let buffer = pb else { throw FFError(code: status, context: "CVPixelBufferCreate") }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt16.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) / 2
        let yShifted = yCode << 6
        for row in 0..<height {
            for col in 0..<width { yBase[row * yStride + col] = yShifted }
        }
        let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!.assumingMemoryBound(to: UInt16.self)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) / 2
        let cbShifted = cbCode << 6
        let crShifted = crCode << 6
        for row in 0..<(height / 2) {
            for col in 0..<(width / 2) {
                uvBase[row * uvStride + col * 2] = cbShifted
                uvBase[row * uvStride + col * 2 + 1] = crShifted
            }
        }
        return buffer
    }

    private func renderOffscreen(frame: VideoFrame, width: Int, height: Int) throws -> [SIMD4<Float>] {
        let renderer = VideoRenderer()
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .managed
        let targetTex = try XCTUnwrap(MetalContext.shared.device.makeTexture(descriptor: desc))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = targetTex
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let cmd = try XCTUnwrap(MetalContext.shared.queue.makeCommandBuffer())
        let enc = try XCTUnwrap(cmd.makeRenderCommandEncoder(descriptor: pass))
        let display = DisplayCapabilities(headroom: 4.0, edrAllowed: true)
        let outCfg = renderer.outputConfig(for: frame.color, display: display)
        let keep = try renderer.encode(frame, encoder: enc, target: outCfg, display: display, rect: SIMD4(-1, -1, 1, 1))
        enc.endEncoding()
        let blit = try XCTUnwrap(cmd.makeBlitCommandEncoder())
        blit.synchronize(resource: targetTex)
        blit.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        _ = keep

        var raw = [UInt16](repeating: 0, count: width * height * 4)
        targetTex.getBytes(&raw, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return stride(from: 0, to: raw.count, by: 4).map { i in
            SIMD4(Float(Float16(bitPattern: raw[i])),
                  Float(Float16(bitPattern: raw[i + 1])),
                  Float(Float16(bitPattern: raw[i + 2])),
                  Float(Float16(bitPattern: raw[i + 3])))
        }
    }
}
