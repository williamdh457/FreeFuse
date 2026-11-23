import AppKit
import CryptoKit
import Foundation

enum PluginInstallError: LocalizedError {
    case manifestNotFound
    case invalidManifest(String)
    case entryScriptMissing(String)
    case entryScriptOutsideDirectory(String)
    case symlinkEscapeDetected(String)
    case invalidPluginID

    var errorDescription: String? {
        switch self {
        case .manifestNotFound:
            return "所选目录中未找到 manifest.json"
        case .invalidManifest(let detail):
            return "manifest.json 解析失败：\(detail)"
        case .entryScriptMissing(let entry):
            return "插件缺少入口脚本：\(entry)"
        case .entryScriptOutsideDirectory(let entry):
            return "入口脚本路径越界：\(entry)"
        case .symlinkEscapeDetected(let path):
            return "检测到越界符号链接：\(path)"
        case .invalidPluginID:
            return "插件 ID 无效（仅允许 1-64 位字母、数字、点、下划线或连字符）"
        }
    }
}

/// 插件管理器：负责发现、安全校验、权限授权、启停、快照同步、事件分发、日志环形缓冲与菜单项聚合。
@MainActor
final class PluginManager: ObservableObject {
    struct LoadedPlugin: Identifiable, Equatable {
        let manifest: PluginManifest
        let directory: URL
        var enabled: Bool
        var approved: Bool = false
        var entrySHA256: String = ""
        var error: String?

        var id: String { manifest.id }
    }

    static let shared = PluginManager()

    @Published var plugins: [LoadedPlugin] = []
    @Published var menuItems: [PluginMenuItem] = []
    @Published var logs: [PluginLogEntry] = []

    weak var activePlayer: PlayerController?

    private(set) var currentSnapshot = PluginPlayerSnapshot()

    private var runtimes: [String: PluginRuntime] = [:]
    private var runtimeMenuItemsByPlugin: [String: [PluginMenuItem]] = [:]
    private let maxLogEntries = 200
    private let enabledMapKey = "FreeFusePluginEnabledMap"
    private let approvedRecordsKey = "FreeFusePluginApprovedRecords_v1"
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

    // MARK: - Validation Helpers

    nonisolated static func isValidPluginID(_ id: String) -> Bool {
        guard id != ".", id != ".." else { return false }
        return id.range(of: "^[a-zA-Z0-9._-]{1,64}$", options: .regularExpression) != nil
    }

    // MARK: - Public API

    func reloadAll() {
        for runtime in runtimes.values {
            runtime.teardown()
        }
        runtimes.removeAll()
        runtimeMenuItemsByPlugin.removeAll()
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

        var enabledMap = loadEnabledMap()
        var approvedRecords = loadApprovedRecords()
        var enabledMapDirty = false
        var approvedRecordsDirty = false
        var seenIDs = Set<String>()
        var loaded: [LoadedPlugin] = []

        refreshSnapshotFromActivePlayer()

        for dir in subdirs {
            guard PluginRuntime.isStrictlyContained(dir, inside: pluginsDirectory) else {
                appendLog(pluginID: dir.lastPathComponent, level: "error", message: "插件目录存在越界符号链接，已跳过")
                continue
            }

            let manifestURL = dir.appendingPathComponent("manifest.json")
            guard PluginRuntime.isStrictlyContained(manifestURL, inside: dir),
                  fm.fileExists(atPath: manifestURL.resolvingSymlinksInPath().path) else {
                continue
            }

            do {
                let data = try Data(contentsOf: manifestURL.resolvingSymlinksInPath())
                let manifest = try JSONDecoder().decode(PluginManifest.self, from: data)

                guard Self.isValidPluginID(manifest.id) else {
                    appendLog(pluginID: dir.lastPathComponent, level: "error", message: "插件 ID 非法（\(manifest.id)），已跳过")
                    continue
                }

                guard seenIDs.insert(manifest.id).inserted else {
                    appendLog(pluginID: manifest.id, level: "warn", message: "发现重复插件 ID，已跳过目录 \(dir.lastPathComponent)")
                    continue
                }

                let entryURL = dir.appendingPathComponent(manifest.entry)
                guard PluginRuntime.isStrictlyContained(entryURL, inside: dir) else {
                    let item = LoadedPlugin(
                        manifest: manifest,
                        directory: dir,
                        enabled: false,
                        approved: false,
                        entrySHA256: "",
                        error: PluginRuntimeError.entryOutsideDirectory(manifest.entry).localizedDescription
                    )
                    loaded.append(item)
                    appendLog(pluginID: manifest.id, level: "error", message: item.error ?? "入口脚本路径越界")
                    continue
                }

                guard let sha256 = computeSHA256(for: entryURL.resolvingSymlinksInPath()) else {
                    let item = LoadedPlugin(
                        manifest: manifest,
                        directory: dir,
                        enabled: false,
                        approved: false,
                        entrySHA256: "",
                        error: PluginRuntimeError.entryNotFound(manifest.entry).localizedDescription
                    )
                    loaded.append(item)
                    appendLog(pluginID: manifest.id, level: "error", message: item.error ?? "无法读取入口脚本")
                    continue
                }

                let requestedPermissions = manifest.normalizedPermissions
                var isApproved = false
                var approvedPermissions: Set<String> = []

                if let record = approvedRecords[manifest.id] {
                    if record.entrySHA256 == sha256 && record.approvedPermissions.isSuperset(of: requestedPermissions) {
                        isApproved = true
                        approvedPermissions = record.approvedPermissions
                    } else {
                        approvedRecords.removeValue(forKey: manifest.id)
                        approvedRecordsDirty = true
                        if enabledMap[manifest.id] == true {
                            enabledMap[manifest.id] = false
                            enabledMapDirty = true
                        }
                        appendLog(
                            pluginID: manifest.id,
                            level: "warn",
                            message: "插件脚本或请求权限已变更，已撤销授权并禁用"
                        )
                    }
                }

                // 永不根据 manifest.defaultEnabled 自动启用未授权插件
                let isEnabled = isApproved && (enabledMap[manifest.id] == true)
                let item = LoadedPlugin(
                    manifest: manifest,
                    directory: dir,
                    enabled: isEnabled,
                    approved: isApproved,
                    entrySHA256: sha256,
                    error: nil
                )
                loaded.append(item)

                if isEnabled {
                    let runtime = PluginRuntime(
                        manifest: manifest,
                        directory: dir,
                        approvedPermissions: approvedPermissions,
                        manager: self
                    )
                    runtimes[manifest.id] = runtime
                    startRuntime(runtime, forPluginID: manifest.id)
                }
            } catch {
                appendLog(
                    pluginID: dir.lastPathComponent,
                    level: "error",
                    message: "加载 manifest.json 失败：\(error.localizedDescription)"
                )
            }
        }

        if enabledMapDirty {
            saveEnabledMap(enabledMap)
        }
        if approvedRecordsDirty {
            saveApprovedRecords(approvedRecords)
        }

        plugins = loaded
        rebuildMenuItems()
    }

    func approveAndEnable(_ id: String) {
        guard let index = plugins.firstIndex(where: { $0.id == id }) else { return }
        let plugin = plugins[index]
        let entryURL = plugin.directory.appendingPathComponent(plugin.manifest.entry)

        guard PluginRuntime.isStrictlyContained(entryURL, inside: plugin.directory),
              let sha256 = computeSHA256(for: entryURL.resolvingSymlinksInPath()) else {
            plugins[index].enabled = false
            plugins[index].approved = false
            plugins[index].error = PluginRuntimeError.entryUnreadable(plugin.manifest.entry).localizedDescription
            appendLog(pluginID: id, level: "error", message: plugins[index].error ?? "入口脚本校验失败")
            return
        }

        let permissions = plugin.manifest.normalizedPermissions
        var approvedRecords = loadApprovedRecords()
        approvedRecords[id] = ApprovedPluginRecord(
            pluginID: id,
            version: plugin.manifest.version,
            entrySHA256: sha256,
            approvedPermissions: permissions
        )
        saveApprovedRecords(approvedRecords)

        var enabledMap = loadEnabledMap()
        enabledMap[id] = true
        saveEnabledMap(enabledMap)

        plugins[index].approved = true
        plugins[index].entrySHA256 = sha256
        plugins[index].enabled = true
        plugins[index].error = nil

        runtimes.removeValue(forKey: id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: id)
        rebuildMenuItems()

        refreshSnapshotFromActivePlayer()
        let runtime = PluginRuntime(
            manifest: plugin.manifest,
            directory: plugin.directory,
            approvedPermissions: permissions,
            manager: self
        )
        runtimes[id] = runtime
        startRuntime(runtime, forPluginID: id)
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = plugins.firstIndex(where: { $0.id == id }) else {
            reloadAll()
            return
        }

        var enabledMap = loadEnabledMap()

        if !enabled {
            enabledMap[id] = false
            saveEnabledMap(enabledMap)
            runtimes.removeValue(forKey: id)?.teardown()
            runtimeMenuItemsByPlugin.removeValue(forKey: id)
            plugins[index].enabled = false
            plugins[index].error = nil
            rebuildMenuItems()
            return
        }

        let plugin = plugins[index]
        let entryURL = plugin.directory.appendingPathComponent(plugin.manifest.entry)
        let approvedRecords = loadApprovedRecords()

        guard PluginRuntime.isStrictlyContained(entryURL, inside: plugin.directory),
              let sha256 = computeSHA256(for: entryURL.resolvingSymlinksInPath()),
              let record = approvedRecords[id],
              record.entrySHA256 == sha256,
              record.approvedPermissions.isSuperset(of: plugin.manifest.normalizedPermissions) else {
            enabledMap[id] = false
            saveEnabledMap(enabledMap)
            plugins[index].enabled = false
            plugins[index].approved = false
            plugins[index].error = "插件尚未获得权限授权或脚本已变更，请先确认授权"
            appendLog(pluginID: id, level: "warn", message: "未授权插件不可直接启用，请先通过授权确认")
            return
        }

        enabledMap[id] = true
        saveEnabledMap(enabledMap)

        plugins[index].approved = true
        plugins[index].entrySHA256 = sha256
        plugins[index].enabled = true
        plugins[index].error = nil

        runtimes.removeValue(forKey: id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: id)
        rebuildMenuItems()

        refreshSnapshotFromActivePlayer()
        let runtime = PluginRuntime(
            manifest: plugin.manifest,
            directory: plugin.directory,
            approvedPermissions: record.approvedPermissions,
            manager: self
        )
        runtimes[id] = runtime
        startRuntime(runtime, forPluginID: id)
    }

    func updateSnapshot(_ snapshot: PluginPlayerSnapshot) {
        currentSnapshot = snapshot
        for runtime in runtimes.values {
            runtime.updateSnapshot(snapshot)
        }
    }

    func refreshSnapshotFromActivePlayer() {
        guard let player = activePlayer else { return }
        let snapshot = PluginPlayerSnapshot(
            isPlaying: player.isPlaying,
            position: player.position,
            duration: player.duration,
            rate: player.rate,
            volume: player.volume,
            title: player.title,
            audioTracks: player.audioOptions.map {
                PluginPlayerSnapshot.AudioTrack(
                    id: $0.id,
                    title: $0.title,
                    detail: $0.detail,
                    index: $0.audioIndex
                )
            },
            subtitleTracks: player.subtitleOptions.map {
                PluginPlayerSnapshot.SubtitleTrack(
                    id: $0.id,
                    title: $0.title,
                    detail: $0.detail
                )
            }
        )
        updateSnapshot(snapshot)
    }

    func emit(_ event: String, payload: [String: Any] = [:]) {
        refreshSnapshotFromActivePlayer()
        let sendablePayload = PluginSendableValue.convertPayload(payload)
        for plugin in plugins where plugin.enabled {
            runtimes[plugin.id]?.dispatchEvent(event, payload: sendablePayload)
        }
    }

    func triggerMenuItem(id: String) {
        triggerMenuItem(id: id, targetPlayer: nil)
    }

    func triggerMenuItem(id: String, targetPlayer: PlayerController?) {
        if let targetPlayer {
            activePlayer = targetPlayer
        }
        refreshSnapshotFromActivePlayer()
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

        guard Self.isValidPluginID(manifest.id) else {
            throw PluginInstallError.invalidPluginID
        }

        // 在同一卷宗下的隐藏暂存目录中完成拷贝与完整安全校验，再原子替换
        let stagingRoot = pluginsDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        let stagingPluginDir = stagingRoot.appendingPathComponent(manifest.id, isDirectory: true)
        try fm.copyItem(at: sourceDir, to: stagingPluginDir)

        try validateNoSymlinkEscape(in: stagingPluginDir)

        let stagedEntryURL = stagingPluginDir.appendingPathComponent(manifest.entry)
        guard PluginRuntime.isStrictlyContained(stagedEntryURL, inside: stagingPluginDir) else {
            throw PluginInstallError.entryScriptOutsideDirectory(manifest.entry)
        }
        guard fm.fileExists(atPath: stagedEntryURL.resolvingSymlinksInPath().path),
              computeSHA256(for: stagedEntryURL.resolvingSymlinksInPath()) != nil else {
            throw PluginInstallError.entryScriptMissing(manifest.entry)
        }

        // 全部校验通过后才停用旧实例并原子替换
        runtimes.removeValue(forKey: manifest.id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: manifest.id)

        var approvedRecords = loadApprovedRecords()
        approvedRecords.removeValue(forKey: manifest.id)
        saveApprovedRecords(approvedRecords)

        var enabledMap = loadEnabledMap()
        enabledMap[manifest.id] = false
        saveEnabledMap(enabledMap)

        let destinationDir = pluginsDirectory.appendingPathComponent(manifest.id, isDirectory: true)
        if fm.fileExists(atPath: destinationDir.path) {
            _ = try fm.replaceItemAt(
                destinationDir,
                withItemAt: stagingPluginDir,
                backupItemName: nil,
                options: .usingNewMetadataOnly
            )
        } else {
            try fm.moveItem(at: stagingPluginDir, to: destinationDir)
        }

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

    func updateMenuItems(for pluginID: String, items: [PluginMenuItem]) {
        guard runtimes[pluginID] != nil else { return }
        runtimeMenuItemsByPlugin[pluginID] = items
        rebuildMenuItems()
    }

    func disableTimedOutPlugin(_ id: String) {
        runtimes.removeValue(forKey: id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: id)

        var enabledMap = loadEnabledMap()
        enabledMap[id] = false
        saveEnabledMap(enabledMap)

        if let index = plugins.firstIndex(where: { $0.id == id }) {
            plugins[index].enabled = false
            plugins[index].error = PluginRuntimeError.executionTimedOut.localizedDescription
        }
        rebuildMenuItems()
    }

    func rebuildMenuItems() {
        var collected: [PluginMenuItem] = []
        for plugin in plugins where plugin.enabled {
            if let items = runtimeMenuItemsByPlugin[plugin.id] {
                collected.append(contentsOf: items)
            }
        }
        menuItems = collected
    }

    // MARK: - Private Helpers

    private func startRuntime(_ runtime: PluginRuntime, forPluginID id: String) {
        runtime.start(initialSnapshot: currentSnapshot) { [weak self] result in
            guard let self else { return }
            guard self.runtimes[id] === runtime else { return }

            switch result {
            case .success(let items):
                self.runtimeMenuItemsByPlugin[id] = items
                self.rebuildMenuItems()
            case .failure(let error):
                self.runtimes.removeValue(forKey: id)
                self.runtimeMenuItemsByPlugin.removeValue(forKey: id)
                if let index = self.plugins.firstIndex(where: { $0.id == id }) {
                    self.plugins[index].error = error.localizedDescription
                    self.plugins[index].enabled = false
                }
                var enabledMap = self.loadEnabledMap()
                enabledMap[id] = false
                self.saveEnabledMap(enabledMap)
                self.appendLog(pluginID: id, level: "error", message: error.localizedDescription)
                self.rebuildMenuItems()
            }
        }
    }

    private func validateNoSymlinkEscape(in directory: URL) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) else { return }

        for case let itemURL as URL in enumerator {
            guard PluginRuntime.isStrictlyContained(itemURL, inside: directory) else {
                throw PluginInstallError.symlinkEscapeDetected(itemURL.lastPathComponent)
            }
        }
    }

    private func computeSHA256(for fileURL: URL) -> String? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func loadEnabledMap() -> [String: Bool] {
        UserDefaults.standard.dictionary(forKey: enabledMapKey) as? [String: Bool] ?? [:]
    }

    private func saveEnabledMap(_ map: [String: Bool]) {
        UserDefaults.standard.set(map, forKey: enabledMapKey)
    }

    private func loadApprovedRecords() -> [String: ApprovedPluginRecord] {
        guard let data = UserDefaults.standard.data(forKey: approvedRecordsKey) else { return [:] }
        return (try? JSONDecoder().decode([String: ApprovedPluginRecord].self, from: data)) ?? [:]
    }

    private func saveApprovedRecords(_ records: [String: ApprovedPluginRecord]) {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: approvedRecordsKey)
        }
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
