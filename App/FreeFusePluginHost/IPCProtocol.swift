import Foundation

/// 插件 IPC 常量限制（宿主与 `FreeFusePluginHost` 共享）。
enum PluginIPCLimits {
    static let maxScriptBytes = 512 * 1024
    static let maxRequestBodyBytes = 64 * 1024
    static let maxResponseBodyBytes = 1024 * 1024
    static let maxConcurrentRequests = 4
    static let maxRedirectHops = 3
    static let requestTimeoutSeconds: TimeInterval = 15
    static let executionBudgetMs = 500
    static let sigkillGraceMs = 50
    static let maxStdinLineBytes = 2 * 1024 * 1024
    static let maxStdoutLineBytes = 256 * 1024
}

/// 可在宿主与独立 Helper 进程间编解码的轻量 JSON 值类型。
enum PluginIPCValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([PluginIPCValue])
    case dictionary([String: PluginIPCValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([PluginIPCValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: PluginIPCValue].self) {
            self = .dictionary(dict)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported PluginIPCValue")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let arr):
            try container.encode(arr)
        case .dictionary(let dict):
            try container.encode(dict)
        }
    }

    init?(foundationObject value: Any) {
        switch value {
        case let v as PluginIPCValue:
            self = v
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() {
                self = .bool(v.boolValue)
            } else if floor(v.doubleValue) == v.doubleValue,
                      v.doubleValue >= Double(Int.min),
                      v.doubleValue <= Double(Int.max) {
                self = .int(v.intValue)
            } else {
                self = .double(v.doubleValue)
            }
        case let v as Bool:
            self = .bool(v)
        case let v as Int:
            self = .int(v)
        case let v as Int32:
            self = .int(Int(v))
        case let v as Double:
            guard v.isFinite else { return nil }
            self = .double(v)
        case let v as Float:
            guard v.isFinite else { return nil }
            self = .double(Double(v))
        case let v as String:
            self = .string(v)
        case let v as [Any]:
            self = .array(v.compactMap { PluginIPCValue(foundationObject: $0) })
        case let v as [String: Any]:
            var dict: [String: PluginIPCValue] = [:]
            for (k, item) in v {
                if let converted = PluginIPCValue(foundationObject: item) {
                    dict[k] = converted
                }
            }
            self = .dictionary(dict)
        case is NSNull:
            self = .null
        default:
            return nil
        }
    }

    var foundationObject: Any {
        switch self {
        case .null:
            return NSNull()
        case .bool(let v):
            return v
        case .int(let v):
            return v
        case .double(let v):
            return v
        case .string(let v):
            return v
        case .array(let arr):
            return arr.map(\.foundationObject)
        case .dictionary(let dict):
            return dict.mapValues(\.foundationObject)
        }
    }
}

/// 跨进程传递的播放器只读快照。
struct PluginIPCPlayerSnapshot: Codable, Sendable, Equatable {
    struct AudioTrack: Codable, Sendable, Equatable {
        let id: String
        let title: String
        let detail: String
        let index: Int?
    }

    struct SubtitleTrack: Codable, Sendable, Equatable {
        let id: String
        let title: String
        let detail: String
    }

    var isPlaying: Bool = false
    var position: Double = 0
    var duration: Double = 0
    var rate: Double = 1
    var volume: Double = 1
    var title: String = ""
    var audioTracks: [AudioTrack] = []
    var subtitleTracks: [SubtitleTrack] = []
}

/// 跨进程传递的菜单项。
struct PluginIPCMenuItem: Codable, Sendable, Equatable {
    let id: String
    let pluginID: String
    let title: String
}

/// 宿主 -> Helper 的 IPC 请求。
enum PluginHostRequest: Codable, Sendable {
    struct InitializePayload: Codable, Sendable {
        let pluginID: String
        let instanceID: String
        let entryName: String
        let scriptBase64: String
        let approvedPermissions: [String]
        let initialSnapshot: PluginIPCPlayerSnapshot
        let initialSessionID: String?
        let initialWindowID: Int?
        let initialPreferences: [String: PluginIPCValue]
    }

    struct SnapshotPayload: Codable, Sendable {
        let sessionID: String?
        let windowID: Int?
        let snapshot: PluginIPCPlayerSnapshot
    }

    struct EventPayload: Codable, Sendable {
        let seq: Int
        let name: String
        let sessionID: String?
        let windowID: Int?
        let payload: [String: PluginIPCValue]
    }

    struct MenuInvokePayload: Codable, Sendable {
        let seq: Int
        let itemID: String
        let sessionID: String?
        let windowID: Int?
    }

    case initialize(InitializePayload)
    case updateSnapshot(SnapshotPayload)
    case dispatchEvent(EventPayload)
    case invokeMenuItem(MenuInvokePayload)
    case shutdown
}

/// 插件向宿主发起的控制命令。
enum PluginControlAction: Codable, Sendable, Equatable {
    case playPause
    case seek(seconds: Double)
    case setRate(Double)
    case setVolume(Double)
    case skip(forward: Bool)
    case next
    case previous
    case screenshot
    case toggleABLoop
    case selectAudio(index: Int?)
    case selectSubtitle(id: String?)
    case showOSD(symbol: String, text: String)

    /// 该控制命令所需的细粒度权限。
    var requiredPermission: String {
        switch self {
        case .screenshot:
            return "screenshot"
        case .showOSD:
            return "ui"
        case .playPause, .seek, .setRate, .setVolume, .skip, .next, .previous, .toggleABLoop, .selectAudio, .selectSubtitle:
            return "playback.control"
        }
    }

    /// 动作类别键（用于按会话限流/去重）。
    var throttleKind: String {
        switch self {
        case .playPause: return "playPause"
        case .seek: return "seek"
        case .setRate: return "setRate"
        case .setVolume: return "setVolume"
        case .skip: return "skip"
        case .next: return "next"
        case .previous: return "previous"
        case .screenshot: return "screenshot"
        case .toggleABLoop: return "toggleABLoop"
        case .selectAudio: return "selectAudio"
        case .selectSubtitle: return "selectSubtitle"
        case .showOSD: return "showOSD"
        }
    }
}

/// Helper -> 宿主 的 IPC 事件。
enum PluginHostEvent: Codable, Sendable {
    struct ControlPayload: Codable, Sendable {
        let instanceID: String
        let sessionID: String?
        let windowID: Int?
        let action: PluginControlAction
    }

    struct InitializedPayload: Codable, Sendable {
        let ok: Bool
        let menuItems: [PluginIPCMenuItem]
        let error: String?
    }

    struct PreferencePayload: Codable, Sendable {
        let key: String
        let value: PluginIPCValue?
    }

    struct LogPayload: Codable, Sendable {
        let level: String
        let message: String
    }

    case initialized(InitializedPayload)
    case ack(seq: Int)
    case control(ControlPayload)
    case menuUpdated([PluginIPCMenuItem])
    case setPreference(PreferencePayload)
    case log(LogPayload)
    case timerBusy(operation: String)
    case timerIdle(operation: String)
}
