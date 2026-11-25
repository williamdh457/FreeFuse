import Foundation

public enum MediaType: String, Sendable { case video, audio, subtitle, attachment, data, unknown }

public enum TransferFunction: String, Sendable { case sdr, pq, hlg, linear, smpte428 }
public enum ColorPrimaries: String, Sendable { case bt709, bt601, bt601PAL, bt2020, p3, dciP3, unknown }
public enum ColorMatrix: String, Sendable { case bt709, bt601, smpte240m, bt2020nc, bt2020c, rgb, unknown }
public enum ChromaLocation: String, Sendable { case unspecified, left, center, topleft, top, bottomleft, bottom }

/// Stereoscopic 3D packing arrangement (full per eye vs half resolution).
public enum Stereo3DPacking: String, Codable, Sendable {
    case automatic
    case half
    case full
}

/// Stereoscopic 3D layout & 3D-to-2D conversion mode.
public enum Stereo3DMode: String, Codable, Sendable, CaseIterable {
    case automatic
    case off
    case sideBySideLeft
    case sideBySideRight
    case topBottomTop
    case topBottomBottom

    public var title: String {
        switch self {
        case .automatic: "自动"
        case .off: "关"
        case .sideBySideLeft: "左右 3D (左眼) 转 2D"
        case .sideBySideRight: "左右 3D (右眼) 转 2D"
        case .topBottomTop: "上下 3D (上眼) 转 2D"
        case .topBottomBottom: "上下 3D (下眼) 转 2D"
        }
    }

    public var isSideBySide: Bool { self == .sideBySideLeft || self == .sideBySideRight }
    public var isTopBottom: Bool { self == .topBottomTop || self == .topBottomBottom }

    /// Parses FFmpeg `AVStereo3D` side data bytes (first 8 bytes: `Int32 type`, `Int32 flags`) and optional filename.
    /// Respects `AV_STEREO3D_FLAG_INVERT` (`1 << 0`) when selecting primary eye.
    public static func detect(sideDataBytes: UnsafeRawBufferPointer? = nil, filename: String? = nil) -> Stereo3DMode {
        if let sideDataBytes, sideDataBytes.count >= 4 {
            let rawType = sideDataBytes.loadUnaligned(fromByteOffset: 0, as: Int32.self)
            let flags = sideDataBytes.count >= 8 ? sideDataBytes.loadUnaligned(fromByteOffset: 4, as: Int32.self) : 0
            let inverted = (flags & 1) != 0 // AV_STEREO3D_FLAG_INVERT
            switch rawType {
            case 1, 5: return inverted ? .sideBySideRight : .sideBySideLeft   // AV_STEREO3D_SIDEBYSIDE / SIDEBYSIDE_QUINCUNX
            case 2: return inverted ? .topBottomBottom : .topBottomTop        // AV_STEREO3D_TOPBOTTOM
            case 0: return .off                                               // AV_STEREO3D_2D
            default: break
            }
        }
        if let filename, !filename.isEmpty {
            let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent.lowercased()
            let sbsPattern = #"(?:^|[\s._\-\[\(])(3d[._-]?sbs|f[._-]?sbs|full[._-]?sbs|h[._-]?sbs|half[._-]?sbs|sbs|side[._-]?by[._-]?side)(?:$|[\s._\-\]\)])"#
            let tabPattern = #"(?:^|[\s._\-\[\(])(3d[._-]?tab|f[._-]?tab|full[._-]?tab|h[._-]?tab|half[._-]?tab|tab|f[._-]?ou|full[._-]?ou|h[._-]?ou|3d[._-]?ou|top[._-]?(?:and[._-]?)?bottom|over[._-]?under)(?:$|[\s._\-\]\)])"#
            if stem.range(of: sbsPattern, options: .regularExpression) != nil {
                return .sideBySideLeft
            }
            if stem.range(of: tabPattern, options: .regularExpression) != nil {
                return .topBottomTop
            }
        }
        return .off
    }

    /// Detects explicit full vs half stereoscopic resolution packing from filename hints.
    public static func detectPacking(filename: String? = nil) -> Stereo3DPacking {
        guard let filename, !filename.isEmpty else { return .automatic }
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent.lowercased()
        let fullPattern = #"(?:^|[\s._\-\[\(])(f[._-]?sbs|fsbs|full[._-]?sbs|f[._-]?tab|ftab|full[._-]?tab|f[._-]?ou|fou|full[._-]?ou)(?:$|[\s._\-\]\)])"#
        if stem.range(of: fullPattern, options: .regularExpression) != nil {
            return .full
        }
        let halfPattern = #"(?:^|[\s._\-\[\(])(h[._-]?sbs|hsbs|half[._-]?sbs|h[._-]?tab|htab|half[._-]?tab|h[._-]?ou|hou|half[._-]?ou)(?:$|[\s._\-\]\)])"#
        if stem.range(of: halfPattern, options: .regularExpression) != nil {
            return .half
        }
        return .automatic
    }
}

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
    public var chromaLocation: ChromaLocation = .unspecified
    public var primariesExplicit = false
    public var rangeExplicit = false
    public var fullRange = false
    public var bitDepth = 8
    public var mastering: MasteringDisplay?
    public var contentLight: ContentLightLevel?
    public var dolbyVision: DolbyVisionConfig?

    public init(primaries: ColorPrimaries = .unknown, transfer: TransferFunction = .sdr, matrix: ColorMatrix = .unknown,
                chromaLocation: ChromaLocation = .unspecified, primariesExplicit: Bool = false,
                rangeExplicit: Bool = false, fullRange: Bool = false, bitDepth: Int = 8, mastering: MasteringDisplay? = nil,
                contentLight: ContentLightLevel? = nil, dolbyVision: DolbyVisionConfig? = nil) {
        self.primaries = primaries
        self.transfer = transfer
        self.matrix = matrix
        self.chromaLocation = chromaLocation
        self.primariesExplicit = primariesExplicit
        self.rangeExplicit = rangeExplicit
        self.fullRange = fullRange
        self.bitDepth = bitDepth
        self.mastering = mastering
        self.contentLight = contentLight
        self.dolbyVision = dolbyVision
    }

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
    public var stereo3D: Stereo3DMode = .off
    public var stereo3DPacking: Stereo3DPacking = .automatic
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
