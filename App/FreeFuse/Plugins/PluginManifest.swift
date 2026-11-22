import Foundation

/// 插件清单（对应插件目录下的 `manifest.json`）。
struct PluginManifest: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    let version: String
    let description: String
    let author: String
    let entry: String
    let permissions: [String]
    let defaultEnabled: Bool?

    func hasPermission(_ permission: String) -> Bool {
        permissions.contains(permission)
    }
}

/// 插件向播放器菜单注册的菜单项。
struct PluginMenuItem: Identifiable, Equatable {
    /// 作用域 ID：`<pluginID>.<itemID>`
    let id: String
    let pluginID: String
    let title: String
}

/// 插件运行日志条目。
struct PluginLogEntry: Identifiable, Equatable {
    let id = UUID()
    let timestamp: Date
    let pluginID: String
    let level: String
    let message: String
}
