import AppKit
import AVFoundation
import CoreMedia
import VideoToolbox

/// Public-API capability probe for a window that can host `SystemVideoRenderer.displayLayer`.
/// macOS has no per-format `availableHDRModes`; `AVPlayer.eligibleForHDRPlayback` plus the screen's potential EDR headroom
/// establish generic HDR eligibility only. They do not prove Dolby Vision or HLG output support.
public extension VideoOutputCapabilities {
    static func probe(screen: NSScreen?, systemLayerAvailable: Bool = true) -> VideoOutputCapabilities {
        let headroom = Double((screen ?? NSScreen.main)?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1)
        return evaluate(systemLayerAvailable: systemLayerAvailable, hevcHardware: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC),
                        eligibleForHDR: AVPlayer.eligibleForHDRPlayback, edrHeadroom: headroom)
    }

    /// Pure combination step, separated so the rule can be unit tested without a display.
    static func evaluate(systemLayerAvailable: Bool, hevcHardware: Bool, eligibleForHDR: Bool, edrHeadroom: Double) -> VideoOutputCapabilities {
        let hdr = hevcHardware && eligibleForHDR && edrHeadroom > 1.01
        return VideoOutputCapabilities(systemLayerAvailable: systemLayerAvailable, supportsHDR: hdr, supportsDolbyVision: false,
                                       hdrModes: [], hevcHardwareDecode: hevcHardware, edrHeadroom: edrHeadroom, hdrModesKnown: !hdr)
    }
}
