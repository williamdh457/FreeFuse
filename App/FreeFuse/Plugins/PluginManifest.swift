import Foundation

/// 插件清单（对应插件目录下的 `manifest.json`）。
struct PluginManifest: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: String
    let description: String
    let author: String
    let entry: String
    let permissions: [String]
    let defaultEnabled: Bool?

    static let supportedPermissions: Set<String> = [
        "playback.read",
        "playback.control",
        "network",
        "ui",
        "preferences"
    ]

    /// 将旧版粗粒度权限（如 `playback`、`osd`、`menu`）映射为细粒度权限集合。
    var normalizedPermissions: Set<String> {
        var result = Set<String>()
        for raw in permissions {
            switch raw {
            case "playback":
                result.insert("playback.read")
                result.insert("playback.control")
            case "osd", "menu":
                result.insert("ui")
            default:
                result.insert(raw)
            }
        }
        return result
    }

    func hasPermission(_ permission: String) -> Bool {
        normalizedPermissions.contains(permission)
    }
}

/// 用户明确授权的插件记录（按脚本 SHA-256 与权限集合绑定）。
struct ApprovedPluginRecord: Codable, Equatable, Sendable {
    let pluginID: String
    let version: String
    let entrySHA256: String
    let approvedPermissions: Set<String>
}

/// 跨线程传递的播放器只读快照（避免 JS 线程同步阻塞 MainActor）。
struct PluginPlayerSnapshot: Sendable, Equatable {
    struct AudioTrack: Sendable, Equatable {
        let id: String
        let title: String
        let detail: String
        let index: Int?
    }

    struct SubtitleTrack: Sendable, Equatable {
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

/// 可安全跨队列传递的轻量值类型（禁止跨队列传递 `JSValue`）。
enum PluginSendableValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([PluginSendableValue])
    case dictionary([String: PluginSendableValue])

    init?(any value: Any) {
        switch value {
        case let v as PluginSendableValue:
            self = v
        case let v as Bool:
            self = .bool(v)
        case let v as Int:
            self = .int(v)
        case let v as Int32:
            self = .int(Int(v))
        case let v as Double:
            self = .double(v)
        case let v as Float:
            self = .double(Double(v))
        case let v as String:
            self = .string(v)
        case let v as [Any]:
            self = .array(v.compactMap { PluginSendableValue(any: $0) })
        case let v as [String: Any]:
            var dict: [String: PluginSendableValue] = [:]
            for (k, item) in v {
                if let converted = PluginSendableValue(any: item) {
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

    static func convertPayload(_ payload: [String: Any]) -> [String: PluginSendableValue] {
        var result: [String: PluginSendableValue] = [:]
        for (key, value) in payload {
            if let converted = PluginSendableValue(any: value) {
                result[key] = converted
            }
        }
        return result
    }
}

/// 插件向播放器菜单注册的菜单项。
struct PluginMenuItem: Identifiable, Equatable, Sendable {
    /// 作用域 ID：`<pluginID>.<itemID>`
    let id: String
    let pluginID: String
    let title: String
}

/// 插件运行日志条目。
struct PluginLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let pluginID: String
    let level: String
    let message: String
}
