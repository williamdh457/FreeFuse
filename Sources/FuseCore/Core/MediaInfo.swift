import Foundation

public enum MediaType: String, Sendable { case video, audio, subtitle, attachment, data, unknown }

public enum TransferFunction: String, Sendable { case sdr, pq, hlg, linear }
public enum ColorPrimaries: String, Sendable { case bt709, bt601, bt2020, p3, unknown }
public enum ColorMatrix: String, Sendable { case bt709, bt601, bt2020nc, bt2020c, rgb, unknown }

public struct MasteringDisplay: Sendable, Equatable {
    public var minLuminance: Double   // nits
    public var maxLuminance: Double   // nits
}

public struct ContentLightLevel: Sendable, Equatable {
    public var maxCLL: Double
    public var maxFALL: Double
}

public struct DolbyVisionConfig: Sendable, Equatable {
    public var profile: Int
    public var level: Int
    public var rpuPresent: Bool
    public var elPresent: Bool
    public var blPresent: Bool
    public var blSignalCompatibilityID: Int
}

public struct ColorInfo: Sendable, Equatable {
    public var primaries: ColorPrimaries = .unknown
    public var transfer: TransferFunction = .sdr
    public var matrix: ColorMatrix = .unknown
    public var fullRange = false
    public var bitDepth = 8
    public var mastering: MasteringDisplay?
    public var contentLight: ContentLightLevel?
    public var dolbyVision: DolbyVisionConfig?

    public var isHDR: Bool { transfer == .pq || transfer == .hlg || dolbyVision != nil }
    public var hdrLabel: String {
        if let dv = dolbyVision { return "Dolby Vision P\(dv.profile)" }
        switch transfer { case .pq: return "HDR10"; case .hlg: return "HLG"; default: return "SDR" }
    }
}

public struct StreamInfo: Sendable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var type: MediaType
    public var codec: String
    public var codecLongName: String
    public var profile: String?
    public var language: String?
    public var title: String?
    public var isDefault: Bool
    public var isForced: Bool
    public var bitRate: Int64
    // video
    public var width = 0, height = 0
    public var frameRate: Double = 0
    public var sampleAspect: Double = 1
    public var rotation: Double = 0
    public var pixelFormat: String?
    public var isInterlaced = false
    public var color = ColorInfo()

    /// Clockwise rotation in degrees (0, 90, 180, 270) needed to orient the frame upright.
    /// FFmpeg `av_display_rotation_get` returns counterclockwise degrees in [-180, 180].
    public var clockwiseRotation: Int {
        Self.normalizeClockwiseRotation(fromCounterClockwise: rotation)
    }

    public static func normalizeClockwiseRotation(fromCounterClockwise ccw: Double) -> Int {
        guard ccw.isFinite else { return 0 }
        let cw = ((Int((-ccw).rounded()) % 360) + 360) % 360
        switch (cw + 45) / 90 % 4 {
        case 1: return 90
        case 2: return 180
        case 3: return 270
        default: return 0
        }
    }
    // audio
    public var sampleRate = 0
    public var channels = 0
    public var channelLayout: String?
    // attachment
    public var filename: String?
    public var mimeType: String?

    public var displayName: String {
        var parts: [String] = []
        if let t = title, !t.isEmpty { parts.append(t) }
        if let l = language, l != "und" { parts.append(Languages.name(for: l)) }
        switch type {
        case .audio: parts.append("\(codec.uppercased()) \(channelLayout ?? "\(channels)ch")")
        case .subtitle: parts.append(codec.uppercased()); if isForced { parts.append("Forced") }
        case .video: parts.append("\(codec.uppercased()) \(width)×\(height)")
        default: break
        }
        return parts.joined(separator: " · ")
    }
}

public struct Chapter: Sendable, Identifiable {
    public var id: Int
    public var start: Double
    public var end: Double
    public var title: String
}

public struct MediaInfo: Sendable {
    public var url: String
    public var formatName: String
    public var formatLongName: String
    public var duration: Double
    public var bitRate: Int64
    public var title: String?
    public var streams: [StreamInfo]
    public var chapters: [Chapter]

    public var videoStreams: [StreamInfo] { streams.filter { $0.type == .video && !$0.isAttachedPic } }
    public var audioStreams: [StreamInfo] { streams.filter { $0.type == .audio } }
    public var subtitleStreams: [StreamInfo] { streams.filter { $0.type == .subtitle } }
    public var attachments: [StreamInfo] { streams.filter { $0.type == .attachment } }
}

extension StreamInfo {
    public var isAttachedPic: Bool { type == .video && (codec == "mjpeg" || codec == "png") && frameRate == 0 }
}

public enum Languages {
    static let table: [String: String] = [
        "eng": "English", "en": "English", "chi": "中文", "zho": "中文", "zh": "中文", "jpn": "日本語", "ja": "日本語",
        "kor": "한국어", "ko": "한국어", "fre": "Français", "fra": "Français", "fr": "Français", "ger": "Deutsch",
        "deu": "Deutsch", "de": "Deutsch", "spa": "Español", "es": "Español", "ita": "Italiano", "it": "Italiano",
        "rus": "Русский", "ru": "Русский", "por": "Português", "pt": "Português", "cmn": "普通话", "yue": "粤语",
    ]
    public static func name(for code: String) -> String {
        if let n = table[code.lowercased()] { return n }
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }
}
