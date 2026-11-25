import AudioToolbox
import CoreAudio
import Foundation

public enum AudioOutputMode: String, Codable, Sendable, CaseIterable {
    case automatic, stereoPCM = "stereo", multichannelPCM = "multichannel"
}

public enum CapabilitySupport: String, Codable, Sendable { case unknown, supported, unsupported }

/// HDR formats the system reports it can play to an attached display (bit values follow AVPlayerHDRMode).
public struct HDRModes: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }
    public static let hlg = HDRModes(rawValue: 1)
    public static let hdr10 = HDRModes(rawValue: 2)
    public static let dolbyVision = HDRModes(rawValue: 4)
    public static let all: HDRModes = [.hlg, .hdr10, .dolbyVision]
}

/// A display host supplies these facts; a headless decoder cannot infer the attached display's capabilities.
/// `supportsHDR` means "device and display can show HDR" (the gate before any system-layer decision);
/// `hdrModes` is what the system reports per format; `hevcHardwareDecode` comes from VideoToolbox.
public struct VideoOutputCapabilities: Sendable, Equatable {
    public var systemLayerAvailable: Bool
    public var supportsHDR: Bool
    public var supportsDolbyVision: Bool
    public var hdrModes: HDRModes
    /// False when the platform only exposes generic HDR/EDR eligibility, rather than per-format support.
    public var hdrModesKnown: Bool
    public var hevcHardwareDecode: Bool
    /// Potential EDR headroom of the hosting screen (1 = SDR only).
    public var edrHeadroom: Double
    public init(systemLayerAvailable: Bool = false, supportsHDR: Bool = false, supportsDolbyVision: Bool = false,
                hdrModes: HDRModes? = nil, hevcHardwareDecode: Bool = true, edrHeadroom: Double = 1, hdrModesKnown: Bool = true) {
        self.systemLayerAvailable = systemLayerAvailable; self.supportsHDR = supportsHDR; self.supportsDolbyVision = supportsDolbyVision
        self.hdrModes = hdrModes ?? (supportsHDR ? (supportsDolbyVision ? .all : [.hlg, .hdr10]) : [])
        self.hevcHardwareDecode = hevcHardwareDecode; self.edrHeadroom = edrHeadroom
        self.hdrModesKnown = hdrModesKnown
    }

    public func support(for mode: HDRModes) -> CapabilitySupport {
        guard supportsHDR else { return .unsupported }
        guard hdrModesKnown else { return .unknown }
        return hdrModes.contains(mode) ? .supported : .unsupported
    }
}

public struct VideoRouteDecision: Sendable, Equatable {
    public let path: RenderPreference
    public let reason: String
}

/// Dynamic-range class of a stream, used to decide whether the system display layer is worth using.
public enum VideoDynamicRange: String, Sendable { case sdr, hdr, dolbyVision }

/// Policy is separate from decoder creation so unsupported paths can be rejected before consuming packets.
///
/// Automatic routing (see docs/local-infuse-engine.md section 9): only HEVC goes to the system layer, and only when the
/// device/display can show HDR; non-HLG content goes there when its dynamic range is not SDR (HDR10/HDR10+/DV P5/P8.1);
/// HLG goes there for DV 8.4 or when the system reports HLG support. Everything else — SDR in particular — stays on Metal.
public enum PlaybackPolicy {
    public static func dynamicRange(_ color: ColorInfo) -> VideoDynamicRange {
        if let dv = color.dolbyVision, dv.profile == 5 || (dv.profile == 8 && (color.transfer == .pq || color.transfer == .hlg)) {
            return .dolbyVision
        }
        // 8-bit 4:2:0 is treated as SDR whatever its tags say.
        guard color.bitDepth > 8 else { return .sdr }
        return color.transfer == .pq || color.transfer == .hlg ? .hdr : .sdr
    }

    public static func video(preference: RenderPreference, codec: String, color: ColorInfo, output: VideoOutputCapabilities,
                             hardwareAllowed: Bool, needsComposition: Bool, interlaced: Bool = false,
                             rotation: Int = 0, dolbyVisionEnabled: Bool = true, hdrEnabled: Bool = true) -> VideoRouteDecision {
        if !hardwareAllowed { return .init(path: .metal, reason: "software-decoding-requested") }
        if needsComposition { return .init(path: .metal, reason: "custom-composition-required") }
        if preference == .metal { return .init(path: .metal, reason: "metal-requested") }
        if !hdrEnabled && color.isHDR { return .init(path: .metal, reason: "hdr-to-sdr-requested") }
        if color.matrix == .bt2020c { return .init(path: .metal, reason: "bt2020-cl-metal") }
        if let dv = color.dolbyVision {
            guard [5, 8].contains(dv.profile), dv.blPresent, !dv.elPresent else {
                return .init(path: .metal, reason: "unsupported-native-dv-profile")
            }
            if !dolbyVisionEnabled { return .init(path: .metal, reason: dv.profile == 8 ? "dv-disabled-use-base-layer" : "dv-disabled-metal-reshape") }
        }
        if preference == .system { return .init(path: .system, reason: "system-requested-preflight-required") }
        guard codec == "hevc" else { return .init(path: .metal, reason: "system-layer-hevc-only") }
        if interlaced { return .init(path: .metal, reason: "interlaced-source-metal") }
        if rotation != 0 { return .init(path: .metal, reason: "rotated-source-metal") }
        guard output.systemLayerAvailable else { return .init(path: .metal, reason: "system-display-host-unavailable") }
        guard output.hevcHardwareDecode else { return .init(path: .metal, reason: "no-hevc-hardware-decoder") }
        guard output.supportsHDR else { return .init(path: .metal, reason: "display-without-hdr-metal-tonemap") }
        let range = dynamicRange(color)
        if range == .dolbyVision, output.support(for: .dolbyVision) != .supported {
            return .init(path: .metal, reason: output.support(for: .dolbyVision) == .unknown
                ? "dv-output-capability-unknown-metal-reconstruction" : "dv-output-unsupported-metal-reconstruction")
        }
        if color.transfer != .hlg {
            switch range {
            case .sdr: return .init(path: .metal, reason: "sdr-metal-color-management")
            case .hdr: return .init(path: .system, reason: output.support(for: .hdr10) == .unknown ? "system-hdr-output-unverified" : "native-hdr-display")
            case .dolbyVision: return .init(path: .system, reason: "native-dolby-vision-display")
            }
        }
        if color.dolbyVision?.blSignalCompatibilityID == 4, range != .sdr {
            return .init(path: .system, reason: "native-dv-hlg-compatible")
        }
        if output.hdrModes.contains(.hlg), range != .sdr { return .init(path: .system, reason: "native-hlg-reported") }
        return .init(path: .metal, reason: "hlg-not-reported-metal")
    }

    public static func compressedAudio(codec: String, enabled: Bool, rate: Float, requiresPCM: Bool,
                                       rejected: Bool, capabilities: AudioOutputCapabilities,
                                       isAtmos: Bool = false, dolbyAtmosEnabled: Bool = true) -> String? {
        guard enabled else { return "compressed-audio-disabled" }
        if isAtmos && !dolbyAtmosEnabled { return "dolby-atmos-disabled" }
        guard rate == 1 else { return "rate-change-requires-pcm" }
        guard !requiresPCM else { return "audio-processing-requires-pcm" }
        guard !rejected else { return "system-compressed-audio-rejected" }
        guard codec == "ac3" || codec == "eac3" else { return "codec-requires-pcm" }
        guard capabilities.systemDecoders.contains(codec) else { return "system-audio-decoder-unavailable" }
        return nil
    }

    public static func targetPCMChannels(
        sourceChannels: Int,
        maxChannels: Int,
        outputMode: AudioOutputMode,
        spatialAudioMode: SpatialAudioMode,
        headphoneSurround: HeadphoneSurroundMode,
        channelMixMode: AudioChannelMixMode
    ) -> Int {
        let safeSource = max(1, sourceChannels)
        if outputMode == .stereoPCM || headphoneSurround != .off || (channelMixMode != .normal && safeSource > 2) {
            return min(2, max(1, maxChannels))
        }
        if outputMode == .automatic && spatialAudioMode != .off {
            return max(maxChannels, min(12, safeSource))
        }
        return maxChannels
    }
}

/// Decoder capability is distinct from confirmed Atmos output. CoreAudio exposes no general AVR Atmos verdict.
public struct AudioOutputCapabilities: Sendable, Equatable {
    public var deviceUID: String?
    public var deviceName: String
    public var deviceChannels: Int
    public var sampleRate: Double
    public var transport: String
    public var systemDecoders: Set<String>
    public init(deviceUID: String? = nil, deviceName: String = "Unknown", deviceChannels: Int = 0,
                sampleRate: Double = 0, transport: String = "unknown", systemDecoders: Set<String> = []) {
        self.deviceUID = deviceUID; self.deviceName = deviceName; self.deviceChannels = deviceChannels
        self.sampleRate = sampleRate; self.transport = transport; self.systemDecoders = systemDecoders
    }

    public static func current(deviceUID: String? = nil) -> Self {
        var result = Self()
        let normalizedUID = (deviceUID?.isEmpty == true) ? nil : deviceUID
        let device = resolveAudioDeviceID(forUID: normalizedUID)
        if device != 0 {
            func string(_ selector: AudioObjectPropertySelector) -> String? {
                var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                var value: Unmanaged<CFString>?; var bytes = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                guard AudioObjectGetPropertyData(device, &address, 0, nil, &bytes, &value) == noErr else { return nil }
                return value?.takeRetainedValue() as String?
            }
            var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var size = UInt32(MemoryLayout<Double>.size)
            result.deviceUID = string(kAudioDevicePropertyDeviceUID)
            result.deviceName = string(kAudioObjectPropertyName) ?? "Unknown"
            _ = AudioObjectGetPropertyData(device, &property, 0, nil, &size, &result.sampleRate)
            property.mSelector = kAudioDevicePropertyTransportType
            var transport = UInt32(0); size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(device, &property, 0, nil, &size, &transport) == noErr {
                result.transport = [kAudioDeviceTransportTypeBuiltIn: "built-in", kAudioDeviceTransportTypeHDMI: "hdmi",
                    kAudioDeviceTransportTypeDisplayPort: "displayport", kAudioDeviceTransportTypeBluetooth: "bluetooth",
                    kAudioDeviceTransportTypeBluetoothLE: "bluetooth-le", kAudioDeviceTransportTypeUSB: "usb",
                    kAudioDeviceTransportTypeAirPlay: "airplay" ][transport] ?? "other"
            }
            property.mSelector = kAudioDevicePropertyStreamConfiguration; property.mScope = kAudioDevicePropertyScopeOutput
            if AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr, size >= MemoryLayout<AudioBufferList>.size {
                let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
                defer { raw.deallocate() }
                if AudioObjectGetPropertyData(device, &property, 0, nil, &size, raw) == noErr {
                    result.deviceChannels = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
                        .reduce(0) { $0 + Int($1.mNumberChannels) }
                }
            }
        }
        var decoderBytes = UInt32(0)
        if AudioFormatGetPropertyInfo(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &decoderBytes) == noErr {
            var formats = [AudioFormatID](repeating: 0, count: Int(decoderBytes) / MemoryLayout<AudioFormatID>.size)
            if AudioFormatGetProperty(kAudioFormatProperty_DecodeFormatIDs, 0, nil, &decoderBytes, &formats) == noErr {
                if formats.contains(kAudioFormatAC3) { result.systemDecoders.insert("ac3") }
                if formats.contains(kAudioFormatEnhancedAC3) { result.systemDecoders.insert("eac3") }
            }
        }
        return result
    }

    private static func resolveAudioDeviceID(forUID uid: String?) -> AudioDeviceID {
        if let uid {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var size: UInt32 = 0
            let sysObj = AudioObjectID(kAudioObjectSystemObject)
            if AudioObjectGetPropertyDataSize(sysObj, &addr, 0, nil, &size) == noErr, size > 0 {
                let count = Int(size) / MemoryLayout<AudioDeviceID>.stride
                var devices = [AudioDeviceID](repeating: AudioDeviceID(0), count: count)
                if AudioObjectGetPropertyData(sysObj, &addr, 0, nil, &size, &devices) == noErr {
                    for id in devices where id != 0 {
                        var uidAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                        var value: Unmanaged<CFString>?; var bytes = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                        guard AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &bytes, &value) == noErr,
                              let devUID = value?.takeRetainedValue() as String?, devUID == uid else { continue }
                        var aliveAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive,
                            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
                        if AudioObjectHasProperty(id, &aliveAddr) {
                            var alive: UInt32 = 0; var aliveBytes = UInt32(MemoryLayout<UInt32>.size)
                            guard AudioObjectGetPropertyData(id, &aliveAddr, 0, nil, &aliveBytes, &alive) == noErr, alive != 0 else {
                                continue
                            }
                        }
                        var streamAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                            mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
                        var streamSize: UInt32 = 0
                        if AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize) == noErr,
                           streamSize >= MemoryLayout<AudioBufferList>.size {
                            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(streamSize), alignment: MemoryLayout<AudioBufferList>.alignment)
                            defer { raw.deallocate() }
                            if AudioObjectGetPropertyData(id, &streamAddr, 0, nil, &streamSize, raw) == noErr {
                                let channels = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
                                    .reduce(0) { $0 + Int($1.mNumberChannels) }
                                if channels > 0 { return id }
                            }
                        }
                    }
                }
            }
        }
        var property = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0); var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &property, 0, nil, &size, &device)
        return device
    }
}
