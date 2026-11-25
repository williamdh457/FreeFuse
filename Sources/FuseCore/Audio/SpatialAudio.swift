import AVFoundation
import CoreAudio
import Foundation

/// Apple Spatial Audio mode for AVSampleBufferAudioRenderer (aligned with Infuse 8 behavior).
public enum SpatialAudioMode: String, Codable, Sendable, CaseIterable {
    case automatic
    case multichannelAndStereo
    case multichannelOnly
    case off

    public var title: String {
        switch self {
        case .automatic: "自动"
        case .multichannelAndStereo: "多声道与立体声"
        case .multichannelOnly: "仅多声道"
        case .off: "关闭"
        }
    }

    /// Static AVAudioSpatializationFormats mapping independent of connected device capabilities.
    public var defaultSpatializationFormats: AVAudioSpatializationFormats {
        switch self {
        case .automatic, .multichannelOnly: .multichannel
        case .multichannelAndStereo: .monoStereoAndMultichannel
        case .off: []
        }
    }

    /// Resolves effective AVAudioSpatializationFormats for the active device and software binaural mode.
    public func allowedSpatializationFormats(
        for capabilities: SpatialAudioDeviceCapabilities,
        headphoneSurround: HeadphoneSurroundMode = .off
    ) -> AVAudioSpatializationFormats {
        guard headphoneSurround == .off else { return [] }
        switch self {
        case .off:
            return []
        case .multichannelOnly:
            return .multichannel
        case .multichannelAndStereo:
            return .monoStereoAndMultichannel
        case .automatic:
            return capabilities.supportsSpatialAudio ? .multichannel : []
        }
    }
}

/// Software virtual surround / crossfeed modes for wired or non-spatial headphones.
public enum HeadphoneSurroundMode: String, Codable, Sendable, CaseIterable {
    case off
    case naturalCrossfeed
    case cinemaBinaural

    public var title: String {
        switch self {
        case .off: "关"
        case .naturalCrossfeed: "自然交叉馈送"
        case .cinemaBinaural: "影院双耳环绕"
        }
    }
}

/// Channel routing / separation mode for stereo, mono, and dual-language tracks.
public enum AudioChannelMixMode: String, Codable, Sendable, CaseIterable {
    case normal
    case mono
    case leftOnly
    case rightOnly
    case swapLR

    public var title: String {
        switch self {
        case .normal: "立体声 / 原声道"
        case .mono: "单声道"
        case .leftOnly: "仅左声道"
        case .rightOnly: "仅右声道"
        case .swapLR: "左右互换"
        }
    }
}

/// Describes the current CoreAudio output device's Apple Spatial Audio and head-tracking suitability.
public struct SpatialAudioDeviceCapabilities: Sendable, Equatable, Codable {
    public var deviceUID: String?
    public var deviceName: String
    public var transport: String
    public var outputChannels: Int
    public var isAppleSpatialHeadphones: Bool
    public var isBluetoothHeadphones: Bool
    public var isWiredHeadphones: Bool
    public var isBuiltInSpeakers: Bool
    public var supportsSpatialAudio: Bool
    public var supportsHeadTracking: Bool
    public var routeSummary: String

    public init(
        deviceUID: String? = nil,
        deviceName: String = "Unknown",
        transport: String = "unknown",
        outputChannels: Int = 0,
        isAppleSpatialHeadphones: Bool = false,
        isBluetoothHeadphones: Bool = false,
        isWiredHeadphones: Bool = false,
        isBuiltInSpeakers: Bool = false,
        supportsSpatialAudio: Bool = false,
        supportsHeadTracking: Bool = false,
        routeSummary: String = "未知音频设备"
    ) {
        self.deviceUID = deviceUID
        self.deviceName = deviceName
        self.transport = transport
        self.outputChannels = outputChannels
        self.isAppleSpatialHeadphones = isAppleSpatialHeadphones
        self.isBluetoothHeadphones = isBluetoothHeadphones
        self.isWiredHeadphones = isWiredHeadphones
        self.isBuiltInSpeakers = isBuiltInSpeakers
        self.supportsSpatialAudio = supportsSpatialAudio
        self.supportsHeadTracking = supportsHeadTracking
        self.routeSummary = routeSummary
    }

    public static func from(capabilities: AudioOutputCapabilities, isWiredHeadphones: Bool = false) -> Self {
        let lower = capabilities.deviceName.lowercased()
        let isBluetooth = capabilities.transport == "bluetooth" || capabilities.transport == "bluetooth-le"
        let isAppleName = lower.contains("airpods") || lower.contains("beats")
        let isAppleSpatialHeadphones = isBluetooth && isAppleName
        let isBuiltIn = capabilities.transport == "built-in"
        let isHeadphoneName = lower.contains("headphone") || lower.contains("earphone") || lower.contains("耳机")
        let wiredPhones = (isBuiltIn && (isWiredHeadphones || isHeadphoneName))
            || (!isBluetooth && isHeadphoneName && capabilities.transport != "hdmi" && capabilities.transport != "displayport")
        let builtInSpeakers = isBuiltIn && !wiredPhones
        let supportsSpatial = isAppleSpatialHeadphones || builtInSpeakers || wiredPhones
        // macOS exposes no public API to read Control Center head-tracking toggle state or verify third-party firmware;
        // this only reflects whether the route is an Apple wireless headphone candidate managed by the system.
        let supportsHeadTracking = isAppleSpatialHeadphones
        let summary: String
        if isAppleSpatialHeadphones {
            summary = "Apple 无线耳机（空间音频/头部追踪由系统控制）"
        } else if isBluetooth {
            summary = "蓝牙耳机（可配合软件虚拟环绕）"
        } else if builtInSpeakers {
            summary = "Mac 内建扬声器（支持系统空间音频）"
        } else if wiredPhones {
            summary = "有线耳机（可选系统空间音频或软件虚拟环绕）"
        } else if ["hdmi", "displayport"].contains(capabilities.transport) {
            summary = "HDMI / DisplayPort 数字音频输出"
        } else if capabilities.transport == "airplay" {
            summary = "AirPlay 音频输出"
        } else if capabilities.transport == "usb" {
            summary = "USB 音频设备（可开启耳机虚拟环绕）"
        } else {
            summary = capabilities.deviceName
        }
        return Self(
            deviceUID: capabilities.deviceUID,
            deviceName: capabilities.deviceName,
            transport: capabilities.transport,
            outputChannels: capabilities.deviceChannels,
            isAppleSpatialHeadphones: isAppleSpatialHeadphones,
            isBluetoothHeadphones: isBluetooth,
            isWiredHeadphones: wiredPhones,
            isBuiltInSpeakers: builtInSpeakers,
            supportsSpatialAudio: supportsSpatial,
            supportsHeadTracking: supportsHeadTracking,
            routeSummary: summary
        )
    }

    public static func current(deviceUID: String? = nil) -> Self {
        let caps = AudioOutputCapabilities.current(deviceUID: deviceUID)
        let wired = detectBuiltInWiredHeadphones(deviceUID: caps.deviceUID)
        return from(capabilities: caps, isWiredHeadphones: wired)
    }

    public func routeDiagnosticLabel(
        mode: SpatialAudioMode,
        headphoneSurround: HeadphoneSurroundMode = .off,
        rendererMode: String = "pcm",
        channels: Int = 0
    ) -> String {
        if rendererMode == "hdmi-truehd-mat" || rendererMode == "hdmi-dts-hd" {
            return "hdmi-bitstream"
        }
        if headphoneSurround != .off {
            return "disabled-for-binaural-\(headphoneSurround.rawValue)"
        }
        let formats = mode.allowedSpatializationFormats(for: self, headphoneSurround: headphoneSurround)
        if formats.isEmpty {
            return mode == .off ? "off" : "device-not-spatial (\(transport))"
        }
        if rendererMode == "system-compressed" {
            return isAppleSpatialHeadphones
                ? "apple-bt-system-compressed (system-managed)"
                : "spatial-system-compressed (\(transport))"
        }
        let allowsStereo = formats.contains(.monoAndStereo)
        let multichannelTag = channels > 2 ? "multichannel-\(channels)ch" : (allowsStereo ? "stereo-spatialized" : "stereo-unspatialized")
        if !allowsStereo && channels <= 2 {
            return isAppleSpatialHeadphones
                ? "apple-bt-multichannel-ready (\(multichannelTag); system-managed)"
                : "spatial-multichannel-ready (\(multichannelTag); system-managed)"
        }
        if allowsStereo && formats.contains(.multichannel) {
            return isAppleSpatialHeadphones
                ? "apple-bt-all-ready (\(multichannelTag); system-managed)"
                : "spatial-all-ready (\(multichannelTag); system-managed)"
        }
        return isAppleSpatialHeadphones
            ? "apple-bt-multichannel (\(multichannelTag); system-managed)"
            : "spatial-multichannel (\(multichannelTag); system-managed)"
    }

    private static func detectBuiltInWiredHeadphones(deviceUID: String?) -> Bool {
        let hal = SystemCoreAudioHAL()
        let device: AudioDeviceID?
        if let uid = deviceUID, !uid.isEmpty {
            device = hal.allDeviceIDs().first { hal.deviceUID(for: $0) == uid }
        } else {
            device = hal.defaultOutputDeviceID()
        }
        guard let device, hal.transportType(for: device) == "built-in" else { return false }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(device, &addr) else { return false }
        var source: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &source) == noErr else { return false }
        // 'hdpn' = 0x6864706E (headphones), 'ispk' = 0x6973706B (internal speakers)
        return source == 0x6864706E
    }
}
