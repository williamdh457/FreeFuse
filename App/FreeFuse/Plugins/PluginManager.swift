import AppKit
import Foundation

enum PluginInstallError: LocalizedError {
    case manifestNotFound
    case invalidManifest(String)
    case entryScriptMissing(String)
    case invalidPluginID

    var errorDescription: String? {
        switch self {
        case .manifestNotFound:
            return "所选目录中未找到 manifest.json"
        case .invalidManifest(let detail):
            return "manifest.json 解析失败：\(detail)"
        case .entryScriptMissing(let entry):
            return "插件缺少入口脚本：\(entry)"
        case .invalidPluginID:
            return "插件 ID 无效或包含非法路径字符"
        }
    }
}

/// 插件管理器：负责发现、加载、启停、事件分发、日志环形缓冲与菜单项聚合。
@MainActor
final class PluginManager: ObservableObject {
    struct LoadedPlugin: Identifiable, Equatable {
        let manifest: PluginManifest
        let directory: URL
        var enabled: Bool
        var error: String?

        var id: String { manifest.id }
    }

    static let shared = PluginManager()

    @Published var plugins: [LoadedPlugin] = []
    @Published var menuItems: [PluginMenuItem] = []
    @Published var logs: [PluginLogEntry] = []

    weak var activePlayer: PlayerController?

    private var runtimes: [String: PluginRuntime] = [:]
    private let maxLogEntries = 200
    private let enabledMapKey = "FreeFusePluginEnabledMap"
    private let sampleSeededKey = "FreeFusePluginsSampleSeeded_v1"

    let pluginsDirectory: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        self.pluginsDirectory = appSupport
            .appendingPathComponent("FreeFuse", isDirectory: true)
            .appendingPathComponent("Plugins", isDirectory: true)
        reloadAll()
    }

    // MARK: - Public API

    func reloadAll() {
        for runtime in runtimes.values {
            runtime.teardown()
        }
        runtimes.removeAll()
        menuItems.removeAll()

        ensurePluginsDirectoryExists()
        seedBuiltInSamplesIfNeeded()

        let fm = FileManager.default
        let subdirs = (try? fm.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ))?.filter { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending } ?? []

        let enabledMap = loadEnabledMap()
        var loaded: [LoadedPlugin] = []

        for dir in subdirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifestURL.path) else { continue }

            do {
                let data = try Data(contentsOf: manifestURL)
                let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
                let isEnabled = enabledMap[manifest.id] ?? manifest.defaultEnabled ?? false
                var item = LoadedPlugin(manifest: manifest, directory: dir, enabled: isEnabled, error: nil)

                if isEnabled {
                    do {
                        let runtime = PluginRuntime(manifest: manifest, directory: dir, manager: self)
                        try runtime.start()
                        runtimes[manifest.id] = runtime
                    } catch {
                        item.error = error.localizedDescription
                        appendLog(pluginID: manifest.id, level: "error", message: error.localizedDescription)
                    }
                }
                loaded.append(item)
            } catch {
                appendLog(
                    pluginID: dir.lastPathComponent,
                    level: "error",
                    message: "加载 manifest.json 失败：\(error.localizedDescription)"
                )
            }
        }

        plugins = loaded
        rebuildMenuItems()
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        var map = loadEnabledMap()
        map[id] = enabled
        UserDefaults.standard.set(map, forKey: enabledMapKey)

        guard let index = plugins.firstIndex(where: { $0.id == id }) else {
            reloadAll()
            return
        }

        if !enabled {
            runtimes.removeValue(forKey: id)?.teardown()
            plugins[index].enabled = false
            plugins[index].error = nil
            rebuildMenuItems()
            return
        }

        plugins[index].enabled = true
        plugins[index].error = nil
        runtimes.removeValue(forKey: id)?.teardown()

        let plugin = plugins[index]
        do {
            let runtime = PluginRuntime(manifest: plugin.manifest, directory: plugin.directory, manager: self)
            try runtime.start()
            runtimes[id] = runtime
        } catch {
            plugins[index].error = error.localizedDescription
            appendLog(pluginID: id, level: "error", message: error.localizedDescription)
        }
        rebuildMenuItems()
    }

    func emit(_ event: String, payload: [String: Any] = [:]) {
        for plugin in plugins where plugin.enabled {
            runtimes[plugin.id]?.dispatchEvent(event, payload: payload)
        }
    }

    func triggerMenuItem(id: String) {
        guard let item = menuItems.first(where: { $0.id == id }) else { return }
        runtimes[item.pluginID]?.invokeMenuItem(id: id)
    }

    func clearLogs() {
        logs.removeAll()
    }

    func openPluginsFolder() {
        ensurePluginsDirectoryExists()
        NSWorkspace.shared.open(pluginsDirectory)
    }

    func installPlugin(from folderOrManifestURL: URL) throws {
        ensurePluginsDirectoryExists()
        let fm = FileManager.default

        let isDirectory = (try? folderOrManifestURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let sourceDir = isDirectory ? folderOrManifestURL : folderOrManifestURL.deletingLastPathComponent()
        let manifestURL = isDirectory ? sourceDir.appendingPathComponent("manifest.json") : folderOrManifestURL

        guard fm.fileExists(atPath: manifestURL.path) else {
            throw PluginInstallError.manifestNotFound
        }

        let manifest: PluginManifest
        do {
            let data = try Data(contentsOf: manifestURL)
            manifest = try JSONDecoder().decode(PluginManifest.self, from: data)
        } catch {
            throw PluginInstallError.invalidManifest(error.localizedDescription)
        }

        let cleanID = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty,
              !cleanID.contains("/"),
              !cleanID.contains("\\"),
              !cleanID.contains("..") else {
            throw PluginInstallError.invalidPluginID
        }

        let entryURL = sourceDir.appendingPathComponent(manifest.entry)
        guard fm.fileExists(atPath: entryURL.path) else {
            throw PluginInstallError.entryScriptMissing(manifest.entry)
        }

        let destinationDir = pluginsDirectory.appendingPathComponent(cleanID, isDirectory: true)
        if fm.fileExists(atPath: destinationDir.path) {
            runtimes.removeValue(forKey: cleanID)?.teardown()
            try fm.removeItem(at: destinationDir)
        }
        try fm.copyItem(at: sourceDir, to: destinationDir)

        reloadAll()
    }

    // MARK: - Internal Runtime Callbacks

    func appendLog(pluginID: String, level: String, message: String) {
        let entry = PluginLogEntry(timestamp: Date(), pluginID: pluginID, level: level, message: message)
        logs.append(entry)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    func rebuildMenuItems() {
        var collected: [PluginMenuItem] = []
        for plugin in plugins where plugin.enabled {
            if let items = runtimes[plugin.id]?.registeredMenuItems {
                collected.append(contentsOf: items)
            }
        }
        menuItems = collected
    }

    // MARK: - Private Helpers

    private func loadEnabledMap() -> [String: Bool] {
        UserDefaults.standard.dictionary(forKey: enabledMapKey) as? [String: Bool] ?? [:]
    }

    private func ensurePluginsDirectoryExists() {
        try? FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
    }

    private func seedBuiltInSamplesIfNeeded() {
        let fm = FileManager.default
        let hasSubdirs = (try? fm.contentsOfDirectory(
            at: pluginsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ))?.contains { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true } ?? false

        let alreadySeeded = UserDefaults.standard.bool(forKey: sampleSeededKey)
        guard !alreadySeeded || !hasSubdirs else { return }

        writeSamplePlugin(
            folderName: "auto-speed-by-genre",
            manifest: PluginManifest(
                id: "auto-speed-by-genre",
                name: "按题材自动倍速",
                version: "1.0.0",
                description: "当影片标题包含纪录片、公开课、TED 或教程关键词时，自动切换到 1.25× 倍速。",
                author: "FreeFuse",
                entry: "main.js",
                permissions: ["playback", "osd"],
                defaultEnabled: false
            ),
            script: """
            ff.event.on("fileLoaded", function (info) {
              var title = (info && info.title) ? info.title : ff.core.title();
              if (/documentary|lecture|ted|教程|公开课|纪录片/i.test(title)) {
                ff.core.setRate(1.25);
                ff.osd.show("已自动切换 1.25× 倍速", "gauge.with.needle");
                ff.console.log("自动倍速已触发:", title);
              }
            });
            """
        )

        writeSamplePlugin(
            folderName: "chapter-skip-helper",
            manifest: PluginManifest(
                id: "chapter-skip-helper",
                name: "片头跳过与时间戳助手",
                version: "1.0.0",
                description: "在播放器插件菜单中添加“快进 90 秒（跳过片头）”与“记录当前时间戳到日志”。",
                author: "FreeFuse",
                entry: "main.js",
                permissions: ["playback", "menu", "osd"],
                defaultEnabled: false
            ),
            script: """
            function formatTime(sec) {
              var total = Math.max(0, Math.floor(sec || 0));
              var m = Math.floor(total / 60);
              var s = total % 60;
              return (m < 10 ? "0" : "") + m + ":" + (s < 10 ? "0" : "") + s;
            }

            ff.menu.addItem("skip-intro-90", "快进 90 秒（跳过片头）", function () {
              var target = ff.core.position() + 90;
              ff.core.seek(target);
              ff.osd.show("已快进 90 秒 (" + formatTime(target) + ")", "goforward");
            });

            ff.menu.addItem("log-timestamp", "记录当前时间戳到日志", function () {
              var pos = ff.core.position();
              var title = ff.core.title() || "当前影片";
              var stamp = formatTime(pos);
              ff.console.log("[时间戳]", title, stamp, "(" + pos.toFixed(1) + "s)");
              ff.osd.show("已记录时间戳 " + stamp, "bookmark.fill");
            });
            """
        )

        UserDefaults.standard.set(true, forKey: sampleSeededKey)
    }

    private func writeSamplePlugin(folderName: String, manifest: PluginManifest, script: String) {
        let dir = pluginsDirectory.appendingPathComponent(folderName, isDirectory: true)
        let fm = FileManager.default
        let manifestURL = dir.appendingPathComponent("manifest.json")
        let scriptURL = dir.appendingPathComponent(manifest.entry)

        if fm.fileExists(atPath: manifestURL.path) { return }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(manifest) {
            try? data.write(to: manifestURL, options: .atomic)
        }
        try? script.write(to: scriptURL, atomically: true, encoding: .utf8)
    }
}
