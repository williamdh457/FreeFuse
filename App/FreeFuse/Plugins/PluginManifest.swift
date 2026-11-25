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
        "screenshot",
        "network",
        "network.lan",
        "source.read",
        "metadata.provide",
        "subtitle.provide",
        "danmaku.provide",
        "ui.panel",
        "ui",
        "preferences"
    ]

    /// 将旧版粗粒度权限（如 `playback`、`osd`、`menu`）映射为细粒度权限集合。
    /// 注意：`screenshot` 为独立敏感权限，永不随 `playback` 或 `playback.control` 隐式授予。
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

    static func permissionDisplayName(_ permission: String) -> String {
        switch permission {
        case "playback.read": return "播放状态读取"
        case "playback.control": return "播放控制"
        case "screenshot": return "画面截屏（独立权限）"
        case "network": return "HTTPS 网络访问"
        case "network.lan": return "访问单独授权的局域网地址"
        case "source.read": return "提供只读媒体来源"
        case "metadata.provide": return "提供元数据"
        case "subtitle.provide": return "提供字幕"
        case "danmaku.provide": return "提供弹幕"
        case "ui.panel": return "显示插件侧栏"
        case "ui": return "界面与菜单"
        case "preferences": return "偏好存储"
        default: return permission
        }
    }
}

/// 用户明确授权的插件记录（按脚本 SHA-256 与权限集合绑定）。
struct ApprovedPluginRecord: Codable, Equatable, Sendable {
    let pluginID: String
    let version: String
    let entrySHA256: String
    let approvedPermissions: Set<String>
}

/// 跨线程/跨进程传递的播放器只读快照。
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
    var playbackEpoch: UUID? = nil
    var audioTracks: [AudioTrack] = []
    var subtitleTracks: [SubtitleTrack] = []

    var ipcSnapshot: PluginIPCPlayerSnapshot {
        PluginIPCPlayerSnapshot(
            isPlaying: isPlaying,
            position: position,
            duration: duration,
            rate: rate,
            volume: volume,
            title: title,
            playbackEpoch: playbackEpoch,
            audioTracks: audioTracks.map {
                PluginIPCPlayerSnapshot.AudioTrack(id: $0.id, title: $0.title, detail: $0.detail, index: $0.index)
            },
            subtitleTracks: subtitleTracks.map {
                PluginIPCPlayerSnapshot.SubtitleTrack(id: $0.id, title: $0.title, detail: $0.detail)
            }
        )
    }
}

/// 可安全跨队列/跨进程传递的轻量值类型（禁止跨队列传递 `JSValue`）。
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
            guard v.isFinite else { return nil }
            self = .double(v)
        case let v as Float:
            guard v.isFinite else { return nil }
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

    var ipcValue: PluginIPCValue {
        switch self {
        case .null: return .null
        case .bool(let v): return .bool(v)
        case .int(let v): return .int(v)
        case .double(let v): return .double(v)
        case .string(let v): return .string(v)
        case .array(let arr): return .array(arr.map(\.ipcValue))
        case .dictionary(let dict): return .dictionary(dict.mapValues(\.ipcValue))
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

    init(id: String, pluginID: String, title: String) {
        self.id = id
        self.pluginID = pluginID
        self.title = title
    }

    init(ipcItem: PluginIPCMenuItem) {
        self.id = ipcItem.id
        self.pluginID = ipcItem.pluginID
        self.title = ipcItem.title
    }
}

/// 插件运行日志条目。
struct PluginLogEntry: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let pluginID: String
    let level: String
    let message: String
}
