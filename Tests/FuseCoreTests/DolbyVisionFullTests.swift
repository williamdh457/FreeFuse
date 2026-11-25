import CDoviBridge
import CFFmpeg
import CoreVideo
import Metal
import QuartzCore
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
                            "target_display_index": 27,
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

        let outBase = try renderOffscreen(frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: trimBase), width: 64, height: 32, headroom: 2.0)
        let outMS = try renderOffscreen(frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: trimMS), width: 64, height: 32, headroom: 2.0)
        let outClip = try renderOffscreen(frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: trimClip), width: 64, height: 32, headroom: 2.0)

        let pBase = outBase[16 * 64 + 32]
        let pMS = outMS[16 * 64 + 32]
        let pClip = outClip[16 * 64 + 32]
        XCTAssertGreaterThan(abs(pMS.x - pBase.x) + abs(pMS.y - pBase.y) + abs(pMS.z - pBase.z), 0.01)
        XCTAssertLessThan(pClip.x, pBase.x - 0.05)
    }

    func testHDR10PlusLocalWindowWithoutGlobalCurveDoesNotAffectOutsidePixelsAndSupportsEllipse() throws {
        // Window 0 has tone_mapping_flag == 0; only window 1 (right half) has an aggressive curve.
        var raw = AVDynamicHDRPlus()
        raw.num_windows = 2
        raw.params.0.tone_mapping_flag = 0
        raw.params.1.tone_mapping_flag = 1
        raw.params.1.maxscl = (AVRational(num: 2, den: 5), AVRational(num: 2, den: 5), AVRational(num: 2, den: 5)) // 4000 nits
        raw.params.1.knee_point_x = AVRational(num: 1, den: 10)
        raw.params.1.knee_point_y = AVRational(num: 9, den: 10)
        raw.params.1.num_bezier_curve_anchors = 1
        raw.params.1.bezier_curve_anchors.0 = AVRational(num: 95, den: 100)
        raw.params.1.window_upper_left_corner_x = AVRational(num: 1, den: 2)
        raw.params.1.window_upper_left_corner_y = AVRational(num: 0, den: 1)
        raw.params.1.window_lower_right_corner_x = AVRational(num: 1, den: 1)
        raw.params.1.window_lower_right_corner_y = AVRational(num: 1, den: 1)

        let hp = try XCTUnwrap(HDR10PlusMetadata(raw))
        XCTAssertFalse(hp.hasGlobalCurve)
        XCTAssertNil(hp.globalWindow)
        XCTAssertEqual(hp.window(at: 1)?.windowIndex, 1)

        let pb = try make10BitPixelBuffer(width: 64, height: 32, yCode: 600, cbCode: 512, crCode: 512)
        let color = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, fullRange: false, bitDepth: 10,
                              mastering: MasteringDisplay(minLuminance: 0.005, maxLuminance: 2000))
        let baselineFrame = VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: nil)
        let localFrame = VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: hp)

        let baselinePixels = try renderOffscreen(frame: baselineFrame, width: 64, height: 32)
        let localPixels = try renderOffscreen(frame: localFrame, width: 64, height: 32)

        // Left half (x = 16, uv.x = 0.25) is strictly outside window 1 -> must match standard BT.2390 baseline identically!
        let baseLeft = baselinePixels[16 * 64 + 16]
        let localLeft = localPixels[16 * 64 + 16]
        XCTAssertEqual(localLeft.x, baseLeft.x, accuracy: 1e-5)
        XCTAssertEqual(localLeft.y, baseLeft.y, accuracy: 1e-5)
        XCTAssertEqual(localLeft.z, baseLeft.z, accuracy: 1e-5)

        // Right half (x = 48, uv.x = 0.75) is inside window 1 -> must differ significantly from baseline
        let baseRight = baselinePixels[16 * 64 + 48]
        let localRight = localPixels[16 * 64 + 48]
        XCTAssertGreaterThan(abs(localRight.x - baseRight.x), 0.1)

        // Elliptical mask inside window 1: center (0.75, 0.5), radii (0.15, 0.25)
        let ellipseWin = HDR10PlusWindow(
            windowIndex: 1, peak: 4000, kneeX: 0.1, kneeY: 0.9, anchors: [0.95],
            bounds: SIMD4(0.5, 0.0, 1.0, 1.0),
            ellipseCenter: SIMD2(0.75, 0.5),
            ellipseRadii: SIMD2(0.15, 0.25),
            ellipseRotation: 30,
            ellipseInnerRatio: 0.7
        )
        let ellipseMeta = try XCTUnwrap(HDR10PlusMetadata(windows: [ellipseWin]))
        let ellipseFrame = VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: ellipseMeta)
        let ellipsePixels = try renderOffscreen(frame: ellipseFrame, width: 64, height: 32)

        // Corner of window 1 bounding box (x = 36, y = 2, uv = (0.57, 0.08)) is outside the ellipse -> matches baseline
        let baseCorner = baselinePixels[2 * 64 + 36]
        let ellCorner = ellipsePixels[2 * 64 + 36]
        XCTAssertEqual(ellCorner.x, baseCorner.x, accuracy: 1e-5)
        // Center of ellipse (x = 48, y = 16, uv = (0.75, 0.5)) -> affected by local curve
        let ellCenter = ellipsePixels[16 * 64 + 48]
        XCTAssertGreaterThan(abs(ellCenter.x - baseRight.x), 0.1)
    }

    func testHDR10Plus16x9RotatedEllipseAndOverlapPixelIsolation() throws {
        // 16:9 non-square frame (160 x 90, aspect = 16/9).
        // Window 1: centered at (80, 45) px -> uv (0.5, 0.5), major semi-axis = 36 px (rx = 36/160 = 0.225),
        // minor semi-axis = 12 px (ry = 12/90 = 0.1333), rotated 90 degrees clockwise so major axis is VERTICAL
        // (y in [9, 81]) and minor axis is HORIZONTAL (x in [68, 92]).
        let w = 160, h = 90
        let pb = try make10BitPixelBuffer(width: w, height: h, yCode: 600, cbCode: 512, crCode: 512)
        let color = ColorInfo(
            primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, fullRange: false, bitDepth: 10,
            mastering: MasteringDisplay(minLuminance: 0.005, maxLuminance: 2000)
        )
        let baselineFrame = VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: nil)
        let baselinePixels = try renderOffscreen(frame: baselineFrame, width: w, height: h)

        // Bright local curve for window 1 (90-deg rotated ellipse)
        let win1 = HDR10PlusWindow(
            windowIndex: 1, peak: 4000, kneeX: 0.1, kneeY: 0.9, anchors: [0.95],
            bounds: SIMD4(0.0, 0.0, 1.0, 1.0),
            overlapProcessOption: 1,
            ellipseCenter: SIMD2(0.5, 0.5),
            ellipseRadii: SIMD2(36.0 / Float(w), 12.0 / Float(h)),
            ellipseRotation: 90,
            ellipseInnerRatio: 0.9
        )
        let metaSingle = try XCTUnwrap(HDR10PlusMetadata(windows: [win1]))
        let singlePixels = try renderOffscreen(
            frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: metaSingle),
            width: w, height: h
        )

        // Point A: (80, 72) -> dy = +27 px along rotated major axis (36 px): MUST be inside ellipse!
        // (Without aspect-ratio correction, normalized dy=0.3 > rx=0.225 would falsely classify it as outside.)
        let baseA = baselinePixels[72 * w + 80]
        let singleA = singlePixels[72 * w + 80]
        XCTAssertGreaterThan(abs(singleA.x - baseA.x), 0.1, "Pixel along 90-deg rotated major axis on 16:9 frame must be inside ellipse")

        // Point B: (100, 45) -> dx = +20 px along rotated minor axis (12 px): MUST be outside ellipse!
        // (Without aspect-ratio correction, normalized dx=0.125 < ry=0.1333 would falsely classify it as inside.)
        let baseB = baselinePixels[45 * w + 100]
        let singleB = singlePixels[45 * w + 100]
        XCTAssertEqual(singleB.x, baseB.x, accuracy: 1e-5, "Pixel outside 90-deg rotated minor axis on 16:9 frame must match baseline")
        XCTAssertEqual(singleB.y, baseB.y, accuracy: 1e-5)
        XCTAssertEqual(singleB.z, baseB.z, accuracy: 1e-5)

        // Now add overlapping Window 2 (darker curve) covering x in [0.45, 0.95], y in [0.0, 1.0]
        // and verify both overlapProcessOption == 0 (weighted average) and overlapProcessOption == 1 (layering).
        let win2Avg = HDR10PlusWindow(
            windowIndex: 2, peak: 4000, kneeX: 0.7, kneeY: 0.1, anchors: [0.15],
            bounds: SIMD4(0.45, 0.0, 0.95, 1.0),
            overlapProcessOption: 0
        )
        let win2Layer = HDR10PlusWindow(
            windowIndex: 2, peak: 4000, kneeX: 0.7, kneeY: 0.1, anchors: [0.15],
            bounds: SIMD4(0.45, 0.0, 0.95, 1.0),
            overlapProcessOption: 1
        )
        let avgPixels = try renderOffscreen(
            frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: try XCTUnwrap(HDR10PlusMetadata(windows: [win1, win2Avg]))),
            width: w, height: h
        )
        let layerPixels = try renderOffscreen(
            frame: VideoFrame(pixelBuffer: pb, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: nil, hdr: try XCTUnwrap(HDR10PlusMetadata(windows: [win1, win2Layer]))),
            width: w, height: h
        )

        // Overlap pixel (80, 45) (uv=(0.5, 0.5), inside both win1 rotated ellipse and win2 rect):
        // layering (win2 overrides win1) must be darker than weighted average (blend of win1 + win2),
        // which in turn must be darker than win1 alone.
        let pSingleCenter = singlePixels[45 * w + 80].x
        let pAvgCenter = avgPixels[45 * w + 80].x
        let pLayerCenter = layerPixels[45 * w + 80].x
        XCTAssertGreaterThan(pSingleCenter, pAvgCenter + 0.05)
        XCTAssertGreaterThan(pAvgCenter, pLayerCenter + 0.05)

        // Outside both windows: (16, 45) (uv=(0.1, 0.5)) must match baseline identically
        let baseOutside = baselinePixels[45 * w + 16]
        let avgOutside = avgPixels[45 * w + 16]
        let layerOutside = layerPixels[45 * w + 16]
        XCTAssertEqual(avgOutside.x, baseOutside.x, accuracy: 1e-5)
        XCTAssertEqual(layerOutside.x, baseOutside.x, accuracy: 1e-5)
    }

    func testDoviTrimL10PrimariesMinNitsSelectionAndRoutingHelpers() throws {
        // Same peak (600 nits) with different primaries: must match targetPrimaries
        let trims = [
            DoviTrimPass(targetPeakNits: 600, targetMinNits: 0.005, targetPrimaries: .bt2020, level: 8, slope: 0.2),
            DoviTrimPass(targetPeakNits: 600, targetMinNits: 0.005, targetPrimaries: .p3, level: 8, slope: 0.55)
        ]
        let p3Pick = try XCTUnwrap(DoviTrimPass.interpolated(from: trims, targetPeakNits: 600, targetPrimaries: .p3, targetMinNits: 0))
        XCTAssertEqual(p3Pick.targetPrimaries, .p3)
        XCTAssertEqual(p3Pick.slope, 0.55, accuracy: 1e-5)
        let bt2020Pick = try XCTUnwrap(DoviTrimPass.interpolated(from: trims, targetPeakNits: 600, targetPrimaries: .bt2020, targetMinNits: 0))
        XCTAssertEqual(bt2020Pick.targetPrimaries, .bt2020)
        XCTAssertEqual(bt2020Pick.slope, 0.2, accuracy: 1e-5)

        // Same peak + same primaries, different targetMinNits: closer black level wins
        let blackTrims = [
            DoviTrimPass(targetPeakNits: 100, targetMinNits: 0.05, targetPrimaries: .bt709, level: 8, slope: 0.15),
            DoviTrimPass(targetPeakNits: 100, targetMinNits: 0.001, targetPrimaries: .bt709, level: 8, slope: 0.40)
        ]
        let darkPick = try XCTUnwrap(DoviTrimPass.interpolated(from: blackTrims, targetPeakNits: 100, targetPrimaries: .bt709, targetMinNits: 0.0005))
        XCTAssertEqual(darkPick.slope, 0.40, accuracy: 1e-5)
        let brightPick = try XCTUnwrap(DoviTrimPass.interpolated(from: blackTrims, targetPeakNits: 100, targetPrimaries: .bt709, targetMinNits: 0.045))
        XCTAssertEqual(brightPick.slope, 0.15, accuracy: 1e-5)

        // RenderSettings routing coordination helpers
        var settings = RenderSettings()
        let p7 = DolbyVisionConfig(profile: 7, level: 6, rpuPresent: true, elPresent: true, blPresent: true, blSignalCompatibilityID: 1)
        let p8 = DolbyVisionConfig(profile: 8, level: 6, rpuPresent: true, elPresent: false, blPresent: true, blSignalCompatibilityID: 1)
        XCTAssertTrue(settings.usesDolbyVisionMetalFeatures)
        XCTAssertTrue(settings.requiresMetalForDolbyVision(p7))
        XCTAssertTrue(settings.requiresMetalForDolbyVision(p8))
        XCTAssertFalse(settings.requiresMetalForDolbyVision(nil))
        settings.dolbyVisionTrims = false
        XCTAssertTrue(settings.requiresMetalForDolbyVision(p7))
        XCTAssertFalse(settings.requiresMetalForDolbyVision(p8))
        settings.dolbyVisionFEL = false
        XCTAssertFalse(settings.usesDolbyVisionMetalFeatures)
        XCTAssertFalse(settings.requiresMetalForDolbyVision(p7))
    }

    func testDoviELDecoderResetPreservesParameterSetsAndPairsByGeneration() throws {
        let el = DoviELDecoder(blWidth: 1920, blHeight: 1080)
        // Minimal valid HEVC VPS (32), SPS (33), PPS (34) NAL units for parameterSetKey parsing
        let vps = Data([UInt8(32 << 1), 0x01, 0x0C, 0x01, 0xFF, 0xFF])
        let sps = Data([UInt8(33 << 1), 0x01, 0x01, 0x01, 0x60, 0x00])
        let pps = Data([UInt8(34 << 1), 0x01, 0xC1, 0x72, 0xB4, 0x62])
        el.submit(elUnits: [vps, sps, pps], pts: 0, duration: 1 / 24.0, generation: 1)
        XCTAssertEqual(el.cachedParameterSetCount, 3)

        // reset() (seek) must preserve parameterSets while advancing generation
        let genBefore = el.currentGeneration
        el.reset()
        XCTAssertEqual(el.cachedParameterSetCount, 3)
        XCTAssertGreaterThan(el.currentGeneration, genBefore)

        // Strict (generation, pts) pairing
        let pb1 = try make10BitPixelBuffer(width: 16, height: 16, yCode: 400, cbCode: 512, crCode: 512)
        let pb2 = try make10BitPixelBuffer(width: 16, height: 16, yCode: 700, cbCode: 512, crCode: 512)
        el.storeDecodedBufferForTesting(pb1, pts: 2.0, generation: 2)
        el.storeDecodedBufferForTesting(pb2, pts: 2.0, generation: 3)

        XCTAssertNil(el.takeMatching(pts: 2.0, generation: 4, tolerance: 0.004, timeoutMs: 0))
        // Note: gen 4 pruned older gens; re-seed and verify exact gen 3 match returns pb2 (not pb1)
        el.storeDecodedBufferForTesting(pb1, pts: 2.0, generation: 2)
        el.storeDecodedBufferForTesting(pb2, pts: 2.0, generation: 3)
        let matched = try XCTUnwrap(el.takeMatching(pts: 2.0, generation: 3, tolerance: 0.004, timeoutMs: 0))
        XCTAssertTrue(matched === pb2)

        // invalidate() (stream switch / close) must clear parameterSets
        el.invalidate()
        XCTAssertEqual(el.cachedParameterSetCount, 0)
    }

    func testDoviP7FELAndMELPixelExactAgainstLibplaceboReference() throws {
        // Independent libplacebo / ETSI GS CCM 001 LINEAR_DZ reference implementation
        func libplaceboReferencePixel(
            blCode: SIMD3<Double>,
            elCode: SIMD3<Double>,
            isFEL: Bool,
            nlqOffset: SIMD3<Double>,
            vdrInMax: SIMD3<Double>,
            dzSlope: SIMD3<Double>,
            dzThresh: SIMD3<Double>,
            dstPeak: Double,
            sdrWhite: Double
        ) -> SIMD3<Float> {
            // Identity polynomial reshaping: r = bl / 1023
            var r = blCode / 1023.0
            if isFEL {
                for c in 0..<3 {
                    let dq = elCode[c] - nlqOffset[c]
                    if abs(dq) > 1e-3 {
                        let sign: Double = dq > 0 ? 1.0 : -1.0
                        let mag = max(abs(dq) - 0.5, 0.0) * dzSlope[c] + dzThresh[c]
                        let residual = sign * min(mag, vdrInMax[c])
                        r[c] = min(1.0, max(0.0, r[c] + residual))
                    }
                }
            }
            // Identity ycc_to_rgb (offset 0) -> PQ EOTF -> lms2rgb (hpe * rgbToXYZ(bt2020))^-1 * I
            let lmsNits = SIMD3<Double>(
                ColorMath.pqEOTF(min(1.0, max(0.0, r.x))),
                ColorMath.pqEOTF(min(1.0, max(0.0, r.y))),
                ColorMath.pqEOTF(min(1.0, max(0.0, r.z)))
            )
            let lmsFrom2020 = DoviParams.hpe * ColorMath.rgbToXYZ(ColorMath.bt2020)
            let rgb2020Nits = max(lmsFrom2020.inverse * lmsNits, SIMD3<Double>(repeating: 0))
            // Tone mapping = .clip -> min(rgb, dstPeak)
            let clipped = SIMD3<Double>(min(rgb2020Nits.x, dstPeak), min(rgb2020Nits.y, dstPeak), min(rgb2020Nits.z, dstPeak))
            // Gamut BT.2020 -> Display P3 + gamut_compress + divide by sdrWhite
            var p3 = ColorMath.gamut(from: .bt2020, to: .p3) * clipped
            let y = simd_dot(p3, SIMD3(0.2126, 0.7152, 0.0722))
            if y > 0 {
                let mn = min(p3.x, min(p3.y, p3.z))
                if mn < 0 { p3 = SIMD3(repeating: y) + (p3 - SIMD3(repeating: y)) * (y / (y - mn)) }
                let mx = max(p3.x, max(p3.y, p3.z))
                if mx > dstPeak {
                    let scaled = p3 * (dstPeak / mx)
                    let ys = simd_dot(scaled, SIMD3(0.2126, 0.7152, 0.0722))
                    let desat = SIMD3(repeating: ys) + (scaled - SIMD3(repeating: ys)) * 0.85
                    p3 = scaled * 0.5 + desat * 0.5
                }
            }
            p3 = SIMD3(min(dstPeak, max(0, p3.x)), min(dstPeak, max(0, p3.y)), min(dstPeak, max(0, p3.z)))
            return SIMD3<Float>(Float(p3.x / sdrWhite), Float(p3.y / sdrWhite), Float(p3.z / sdrWhite))
        }

        let identityCurve: [String: Any] = [
            "pivots": [0, 1023],
            "mapping_idc": "Polynomial",
            "poly_coef_int": [[0, 1, 0]],
            "poly_coef": [[0, 0, 0]]
        ]
        let felJSON: [String: Any] = [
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
                    "linear_deadzone_threshold": [32, 32, 32]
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
        let felMeta = try DolbyRPUParser.parameters(felJSON)
        XCTAssertTrue(felMeta.isFEL)

        var melJSON = felJSON
        var melMap = melJSON["rpu_data_mapping"] as! [String: Any]
        melMap["nlq"] = [
            "nlq_offset": [512, 512, 512],
            "vdr_in_max_int": [1, 1, 1], "vdr_in_max": [0, 0, 0],
            "linear_deadzone_slope_int": [0, 0, 0], "linear_deadzone_slope": [0, 0, 0],
            "linear_deadzone_threshold_int": [0, 0, 0], "linear_deadzone_threshold": [0, 0, 0]
        ]
        melJSON["rpu_data_mapping"] = melMap
        let melMeta = try DolbyRPUParser.parameters(melJSON)
        XCTAssertFalse(melMeta.isFEL)

        let blCode = SIMD3<Double>(450, 450, 450)
        let blPB = try make10BitPixelBuffer(width: 32, height: 16, yCode: 450, cbCode: 450, crCode: 450)
        let dvConfig = DolbyVisionConfig(profile: 7, level: 6, rpuPresent: true, elPresent: true, blPresent: true, blSignalCompatibilityID: 1)
        let color = ColorInfo(primaries: .bt2020, transfer: .pq, matrix: .bt2020nc, fullRange: false, bitDepth: 10, dolbyVision: dvConfig)

        let renderer = VideoRenderer()
        renderer.settings.toneMapping = .clip
        renderer.settings.dolbyVisionTrims = false
        let dstPeak = renderer.settings.sdrWhiteNits * 4.0

        // Test positive, negative, zero (deadzone), and clamped EL residuals for FEL, plus MEL
        let cases: [(name: String, meta: DoviRenderMetadata, elY: UInt16, expectFEL: Bool)] = [
            ("FEL positive", felMeta, 530, true),
            ("FEL negative", felMeta, 490, true),
            ("FEL zero deadzone", felMeta, 512, true),
            ("FEL clamped vdrInMax", felMeta, 900, true),
            ("MEL zero residual", melMeta, 900, false)
        ]
        for c in cases {
            let elPB = try make10BitPixelBuffer(width: 16, height: 8, yCode: c.elY, cbCode: c.elY, crCode: c.elY)
            let frame = VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: c.meta, elPixelBuffer: elPB)
            let pixels = try renderOffscreen(frame: frame, width: 32, height: 16, renderer: renderer)
            XCTAssertEqual(renderer.lastFrameFELApplied, c.expectFEL, "lastFrameFELApplied mismatch for \(c.name)")
            let gpu = pixels[8 * 32 + 16]
            let ref = libplaceboReferencePixel(
                blCode: blCode,
                elCode: SIMD3<Double>(repeating: Double(c.elY)),
                isFEL: c.expectFEL,
                nlqOffset: SIMD3<Double>(512, 512, 512),
                vdrInMax: SIMD3<Double>(repeating: 256.0 / 1024.0),
                dzSlope: SIMD3<Double>(repeating: 4.0 / 1024.0),
                dzThresh: SIMD3<Double>(repeating: 32.0 / 1024.0),
                dstPeak: dstPeak,
                sdrWhite: renderer.settings.sdrWhiteNits
            )
            XCTAssertEqual(gpu.x, ref.x, accuracy: 1e-3, "R mismatch for \(c.name): gpu=\(gpu.x) ref=\(ref.x)")
            XCTAssertEqual(gpu.y, ref.y, accuracy: 1e-3, "G mismatch for \(c.name): gpu=\(gpu.y) ref=\(ref.y)")
            XCTAssertEqual(gpu.z, ref.z, accuracy: 1e-3, "B mismatch for \(c.name): gpu=\(gpu.z) ref=\(ref.z)")
        }

        // Verify lastFrameFELApplied drops back to false when EL is nil or setting is off
        let frameNoEL = VideoFrame(pixelBuffer: blPB, pts: 0, duration: 1 / 24.0, serial: 1, color: color, aspect: 1, dovi: felMeta, elPixelBuffer: nil)
        _ = try renderOffscreen(frame: frameNoEL, width: 32, height: 16, renderer: renderer)
        XCTAssertFalse(renderer.lastFrameFELApplied)
    }

    func testRealDolbyVisionSamplesP5AndP81RPUAndOffscreenPixels() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let samples: [(name: String, path: String, expectedProfile: Int)] = [
            ("DV P5", root.appendingPathComponent("Samples/DolbyVision/Test Jellyfin 1080p DV P5.mp4").path, 5),
            ("DV P8.1", root.appendingPathComponent("Samples/DolbyVision/Test Jellyfin 1080p DV P8.1.mp4").path, 8)
        ]

        for sample in samples {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sample.path), "Missing local sample: \(sample.path)")
            let demuxer = try Demuxer(url: sample.path)
            let vIdx = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
            XCTAssertEqual(demuxer.info.streams[vIdx].color.dolbyVision?.profile, sample.expectedProfile, "\(sample.name) profile mismatch")

            let decoder = try NativeVTDecoder(demuxer: demuxer, streamIndex: vIdx)
            defer { decoder.invalidate() }

            var decodedFrame: VideoFrame?
            let pkt = Packet()
            var packetsRead = 0
            while decodedFrame == nil && packetsRead < 120 {
                guard av_read_frame(demuxer.ctx, pkt.ptr) >= 0 else { break }
                defer { av_packet_unref(pkt.ptr) }
                packetsRead += 1
                guard Int(pkt.ptr.pointee.stream_index) == vIdx else { continue }
                let frames = try decoder.submit(pkt, serial: 1)
                if let first = frames.first(where: { $0.nativeDovi != nil }) {
                    decodedFrame = first
                    break
                }
            }
            if decodedFrame == nil {
                decodedFrame = try decoder.drain().first(where: { $0.nativeDovi != nil })
            }

            let frame = try XCTUnwrap(decodedFrame, "Failed to decode DV frame with RPU from \(sample.name)")
            let dovi = try XCTUnwrap(frame.nativeDovi, "\(sample.name) missing parsed RPU metadata")
            XCTAssertEqual(dovi.shaderBytes.count, 3520, "\(sample.name) invalid DoviParams size")
            XCTAssertGreaterThan(dovi.maximumNits, 100.0, "\(sample.name) invalid maximumNits")
            XCTAssertFalse(dovi.isFEL, "\(sample.name) should not report FEL")

            let renderer = VideoRenderer()
            let pixels = try renderOffscreen(frame: frame, width: 128, height: 72, renderer: renderer)
            XCTAssertFalse(renderer.lastFrameFELApplied, "\(sample.name) must not claim FEL applied")
            XCTAssertEqual(pixels.count, 128 * 72)

            var maxLuma: Float = 0
            for px in pixels {
                XCTAssertTrue(px.x.isFinite && px.y.isFinite && px.z.isFinite, "\(sample.name) produced non-finite pixel")
                XCTAssertGreaterThanOrEqual(px.x, -1e-4)
                XCTAssertGreaterThanOrEqual(px.y, -1e-4)
                XCTAssertGreaterThanOrEqual(px.z, -1e-4)
                maxLuma = max(maxLuma, max(px.x, max(px.y, px.z)))
            }
            XCTAssertGreaterThan(maxLuma, 0.05, "\(sample.name) rendered frame unexpectedly black")
        }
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

    private func renderOffscreen(frame: VideoFrame, width: Int, height: Int, renderer: VideoRenderer? = nil, headroom: Double = 4.0) throws -> [SIMD4<Float>] {
        let renderer = renderer ?? VideoRenderer()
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
        let display = DisplayCapabilities(headroom: headroom, edrAllowed: headroom > 1.01)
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

    func testZeroJSONRPUMatchesJSONPathAndThroughput() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let samples = [
            root.appendingPathComponent("Samples/DolbyVision/Test Jellyfin 1080p DV P5.mp4").path,
            root.appendingPathComponent("Samples/DolbyVision/Test Jellyfin 1080p DV P8.1.mp4").path
        ]
        for path in samples {
            try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "Missing sample: \(path)")
            let demuxer = try Demuxer(url: path)
            let vIdx = try XCTUnwrap(demuxer.info.videoStreams.first?.index)
            let st = demuxer.stream(vIdx).pointee
            let extradata = st.codecpar.pointee.extradata.map { Data(bytes: $0, count: Int(st.codecpar.pointee.extradata_size)) } ?? Data()
            var lengthSize = 4
            if extradata.first == 1, extradata.count > 21 { lengthSize = Int(extradata[21] & 3) + 1 }
            let annexB = extradata.first != 1

            var rpus: [Data] = []
            let pkt = Packet()
            while rpus.count < 180 && av_read_frame(demuxer.ctx, pkt.ptr) >= 0 {
                defer { av_packet_unref(pkt.ptr) }
                guard Int(pkt.ptr.pointee.stream_index) == vIdx, let raw = pkt.ptr.pointee.data, pkt.ptr.pointee.size > 0 else { continue }
                let data = Data(bytes: raw, count: Int(pkt.ptr.pointee.size))
                let units = try VideoBitstream.nalUnits(data, lengthSize: lengthSize, annexB: annexB)
                if let rpu = units.first(where: { (($0.first ?? 0) >> 1) & 63 == 62 }) {
                    rpus.append(rpu)
                }
            }
            XCTAssertEqual(rpus.count, 180, "Expected 180 RPU NALUs in \(path)")

            let fastParser = DolbyRPUParser()
            let jsonCtx = ff_dovi_create()
            defer { ff_dovi_destroy(jsonCtx) }

            var fastResults: [DoviRenderMetadata] = []
            fastResults.reserveCapacity(rpus.count)
            let t0 = CFAbsoluteTimeGetCurrent()
            for rpu in rpus {
                fastResults.append(try fastParser.parse(rpu))
            }
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            XCTAssertLessThan(elapsedMs, 150.0, "180-frame RPU parse took \(elapsedMs)ms (>150ms budget) for \(path)")

            for (idx, rpu) in rpus.enumerated() {
                let text = rpu.withUnsafeBytes { ff_dovi_parse(jsonCtx, $0.bindMemory(to: UInt8.self).baseAddress, rpu.count) }
                let cStr = try XCTUnwrap(text)
                defer { ff_dovi_free(cStr) }
                let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(String(cString: cStr).utf8)) as? [String: Any])
                let expected = try DolbyRPUParser.parameters(obj)
                let actual = fastResults[idx]

                XCTAssertEqual(actual.shaderBytes.count, expected.shaderBytes.count)
                let aFloats = actual.shaderBytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let eFloats = expected.shaderBytes.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                for fIdx in aFloats.indices {
                    XCTAssertEqual(aFloats[fIdx], eFloats[fIdx], accuracy: 1e-5, "Frame \(idx) float \(fIdx) mismatch")
                }
                XCTAssertEqual(actual.maximumNits, expected.maximumNits, accuracy: 1e-6)
                XCTAssertEqual(actual.minimumNits, expected.minimumNits, accuracy: 1e-6)
                XCTAssertEqual(actual.sourceMaxNits, expected.sourceMaxNits, accuracy: 1e-6)
                XCTAssertEqual(actual.l1MinNits, expected.l1MinNits, accuracy: 1e-6)
                XCTAssertEqual(actual.l1AvgNits, expected.l1AvgNits, accuracy: 1e-6)
                XCTAssertEqual(actual.trims, expected.trims)
                XCTAssertEqual(actual.isFEL, expected.isFEL)
            }
        }
    }

    func test60FPSDVAndH264ColdStartAndEarlyDropBudget() throws {
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "FreeFuse 60fps DV and H264 cold start regression test"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        XCTAssertGreaterThanOrEqual(VideoDecoder.prerollTargetFrames(forFPS: 60), 12)
        XCTAssertEqual(VideoDecoder.prerollTargetFrames(forFPS: 24), 6)

        MetalContext.shared.prewarmSync()
        let offscreen = OffscreenRenderer()
        let display = DisplayCapabilities(headroom: 4.0, edrAllowed: true, gamut: .p3)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let paths = [
            root.appendingPathComponent("Samples/DolbyVision/Test Jellyfin 1080p DV P5.mp4").path,
            root.appendingPathComponent("Samples/DolbyVision/Test Jellyfin 1080p DV P8.1.mp4").path,
            root.appendingPathComponent("Samples/Engine/avsync.mp4").path
        ]

        for path in paths {
            try XCTSkipUnless(FileManager.default.fileExists(atPath: path), "Missing sample: \(path)")
            let engine = PlayerEngine()
            defer { engine.close() }
            engine.renderSettings.dolbyVisionTrims = true
            offscreen.renderer.settings = engine.renderSettings
            var req = PlayerEngine.OpenRequest(url: path)
            req.autoplay = true
            req.renderPreference = .metal
            req.decoderPreference = .nativeVT
            req.videoOutput = VideoOutputCapabilities(systemLayerAvailable: false, supportsHDR: true, supportsDolbyVision: true)

            let openStart = CFAbsoluteTimeGetCurrent()
            try engine.open(req)
            let cap = try XCTUnwrap(engine.videoDecoder?.output.capacity)
            XCTAssertGreaterThanOrEqual(cap, 24, "60fps queue capacity too small for \(path): \(cap)")

            let deadline = Date().addingTimeInterval(2.5)
            while engine.state != .playing, Date() < deadline {
                if case .failed(let msg) = engine.state { XCTFail("Open failed: \(msg)"); return }
                usleep(2000)
            }
            let openElapsed = CFAbsoluteTimeGetCurrent() - openStart
            XCTAssertEqual(engine.state, .playing, "Failed to reach .playing for \(path)")
            XCTAssertLessThan(openElapsed, 1.5, "Cold start took too long (\(openElapsed)s) for \(path)")
            XCTAssertTrue(engine.stats.hardwareDecoding)

            var sampledFrames: [VideoFrame] = []
            var dropEvents: [String] = []
            let loopDone = DispatchSemaphore(value: 0)
            var pipelineError: Error?
            let displayThread = Thread {
                pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
                var tbInfo = mach_timebase_info_data_t()
                mach_timebase_info(&tbInfo)
                let startTicks = mach_absolute_time()
                let nsPerStep = 1_000_000_000.0 / 60.0
                let loopStart = CACurrentMediaTime()
                var lastDropped = 0
                for step in 0..<240 {
                    let targetNs = Double(step) * nsPerStep
                    let deltaTicks = UInt64((targetNs * Double(tbInfo.denom)) / Double(tbInfo.numer))
                    let targetTicks = startTicks + deltaTicks
                    if mach_absolute_time() < targetTicks {
                        mach_wait_until(targetTicks)
                    }
                    let t = engine.clock.time
                    let (frame, changed) = engine.presenter.frame(for: t, force: false, tolerance: 0.0075)
                    let curDropped = engine.presenter.dropped
                    if curDropped != lastDropped {
                        dropEvents.append(String(
                            format: "step=%d wall=%.3f clock=%.3f presented=%d dropped=%d q=%d",
                            step, CACurrentMediaTime() - loopStart, t,
                            engine.presenter.presented, curDropped, engine.videoDecoder?.output.count ?? -1
                        ))
                        lastDropped = curDropped
                    }
                    engine.scheduleTick()
                    if let frame, (changed && (step == 0 || step % 30 == 0)) {
                        do {
                            let pipe = try MetalContext.shared.videoPipeline(.init(
                                planar: false,
                                mode: frame.nativeDovi != nil ? 4 : (frame.color.isHDR ? 1 : 0),
                                tonemap: engine.renderSettings.toneMapping.rawValue,
                                ambient: false,
                                format: frame.color.isHDR ? .rgba16Float : .bgra8Unorm
                            ))
                            XCTAssertNotNil(pipe)
                            sampledFrames.append(frame)
                        } catch {
                            pipelineError = error
                            break
                        }
                    }
                    if t >= 3.02 && engine.presenter.presented >= 180 {
                        break
                    }
                }
                loopDone.signal()
            }
            displayThread.qualityOfService = .userInteractive
            displayThread.threadPriority = 1.0
            displayThread.start()
            loopDone.wait()
            if let pipelineError { throw pipelineError }
            XCTAssertFalse(sampledFrames.isEmpty)
            for frame in sampledFrames {
                _ = try offscreen.render(frame, display: display, size: CGSize(width: 128, height: 72))
            }
            XCTAssertGreaterThanOrEqual(engine.presenter.presented, 175, "Too few presented frames on \(path): \(engine.presenter.presented)")
            XCTAssertLessThanOrEqual(engine.presenter.dropped, 2, "60fps early playback dropped frames on \(path): \(engine.presenter.dropped) (\(dropEvents.joined(separator: "; ")))")
        }
    }
}
