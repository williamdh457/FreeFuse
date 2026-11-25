import AppKit
import CryptoKit
import Darwin
import Foundation
import MediaSources

enum PluginInstallError: LocalizedError {
    case manifestNotFound
    case invalidManifest(String)
    case entryScriptMissing(String)
    case entryScriptOutsideDirectory(String)
    case entryScriptTooLarge(Int)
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
        case .entryScriptTooLarge(let limit):
            return "入口脚本大小超过上限（\(limit / 1024) KiB）"
        case .symlinkEscapeDetected(let path):
            return "检测到越界符号链接：\(path)"
        case .invalidPluginID:
            return "插件 ID 无效（仅允许 1-64 位字母、数字、点、下划线或连字符）"
        }
    }
}

/// 插件管理器：负责发现、单次字节校验、权限授权、独立进程启停、会话路由、事件限流与菜单项聚合。
@MainActor
final class PluginManager: ObservableObject {
    struct LoadedPlugin: Identifiable, Equatable {
        let manifest: PluginManifest
        let directory: URL
        var enabled: Bool
        var approved: Bool = false
        var entrySHA256: String = ""
        var helperPID: Int32?
        var error: String?

        var id: String { manifest.id }
    }

    private struct PlayerSessionEntry {
        let sessionID: UUID
        var playbackEpoch: UUID
        weak var player: PlayerController?
        /// 若调用方已通过 `registerSession` / `updatePlaybackEpoch` 显式设置代次，
        /// 则紧随其后的 `emit("fileLoaded")` 直接复用该代次，不再二次递增。
        var explicitEpochPendingFileLoaded: Bool = false
    }

    private struct VerifiedScript {
        let data: Data
        let sha256: String
    }

    static let shared = PluginManager()

    @Published var plugins: [LoadedPlugin] = []
    @Published var menuItems: [PluginMenuItem] = []
    @Published var logs: [PluginLogEntry] = []
    @Published private(set) var extensions: [PluginExtensionHandle] = []

    weak var activePlayer: PlayerController? {
        didSet {
            if let player = activePlayer {
                let binding = registerPlayer(player)
                activeSessionID = binding.sessionID
                activePlaybackEpoch = binding.playbackEpoch
                activeWindowID = binding.windowID
            } else {
                activeSessionID = nil
                activePlaybackEpoch = nil
                activeWindowID = nil
            }
        }
    }

    private(set) var currentSnapshot = PluginPlayerSnapshot()

    private var runtimes: [String: PluginRuntime] = [:]
    private var runtimeMenuItemsByPlugin: [String: [PluginMenuItem]] = [:]
    private var runtimeExtensionsByPlugin: [String: [PluginExtensionHandle]] = [:]
    private var sessionsByID: [UUID: PlayerSessionEntry] = [:]
    private var sessionIDByObjectID: [ObjectIdentifier: UUID] = [:]
    private var activeSessionID: UUID?
    private var activePlaybackEpoch: UUID?
    private var activeWindowID: Int?

    // 按 (pluginID, sessionID) 限流与去重，防止异步事件回路
    private var lastControlUptimeByKey: [String: UInt64] = [:]
    private var controlBurstWindowByPluginSession: [String: [UInt64]] = [:]
    private var lastEventUptimeBySessionEvent: [String: UInt64] = [:]

    private let maxLogEntries = 200
    private let enabledMapKey = "FreeFusePluginEnabledMap"
    private let approvedRecordsKey = "FreeFusePluginApprovedRecords_v1"
    private let sampleSeededKey = "FreeFusePluginsSampleSeeded_v1"

    private static let controlDedupWindowNs: UInt64 = 100_000_000 // 100 ms
    private static let controlBurstWindowNs: UInt64 = 1_000_000_000 // 1 s
    private static let maxControlCommandsPerSecond = 25
    private static let eventDedupWindowNs: UInt64 = 50_000_000 // 50 ms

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

    /// 一次性读取并校验入口脚本字节（<= 512 KiB），消除读盘与执行间的 TOCTOU。
    nonisolated static func readVerifiedEntryScript(
        entryURL: URL,
        inside directory: URL,
        maxBytes: Int = PluginIPCLimits.maxScriptBytes
    ) -> Result<(data: Data, sha256: String), PluginRuntimeError> {
        guard PluginRuntime.isStrictlyContained(entryURL, inside: directory) else {
            return .failure(.entryOutsideDirectory(entryURL.lastPathComponent))
        }

        let resolvedPath = entryURL.resolvingSymlinksInPath().path
        let fd = Darwin.open(resolvedPath, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT {
                return .failure(.entryNotFound(entryURL.lastPathComponent))
            }
            return .failure(.entryUnreadable(entryURL.lastPathComponent))
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(.entryUnreadable(entryURL.lastPathComponent))
        }
        if st.st_size > Int64(maxBytes) {
            return .failure(.entryTooLarge(maxBytes))
        }

        var buffer = Data()
        buffer.reserveCapacity(min(Int(st.st_size), maxBytes))
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return .failure(.entryUnreadable(entryURL.lastPathComponent))
            }
            if n == 0 { break }
            if buffer.count + n > maxBytes {
                return .failure(.entryTooLarge(maxBytes))
            }
            buffer.append(chunk, count: n)
        }

        let digest = SHA256.hash(data: buffer)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return .success((buffer, hex))
    }

    // MARK: - Player Session Registry

    /// 注册播放器会话及其初始播放代次 `playbackEpoch`（供 `PlayerController` 显式调用）。
    func registerSession(
        sessionID: UUID,
        playbackEpoch: UUID,
        player: PlayerController,
        snapshot: PluginPlayerSnapshot? = nil
    ) {
        pruneDeadPlayers()
        let objID = ObjectIdentifier(player)
        if let oldSessionID = sessionIDByObjectID[objID], oldSessionID != sessionID {
            sessionsByID.removeValue(forKey: oldSessionID)
        }
        sessionIDByObjectID[objID] = sessionID
        sessionsByID[sessionID] = PlayerSessionEntry(
            sessionID: sessionID,
            playbackEpoch: playbackEpoch,
            player: player,
            explicitEpochPendingFileLoaded: true
        )

        let windowID = player.window.windowNumber
        if activePlayer == nil || activePlayer === player {
            activeSessionID = sessionID
            activePlaybackEpoch = playbackEpoch
            activeWindowID = windowID
        }

        var nextSnapshot = snapshot ?? buildSnapshot(from: player, playbackEpoch: playbackEpoch)
        nextSnapshot.playbackEpoch = playbackEpoch
        updateSnapshot(
            nextSnapshot,
            sessionID: sessionID,
            playbackEpoch: playbackEpoch,
            windowID: windowID
        )
    }

    /// 同一窗口换片时更新播放代次 `playbackEpoch`（供 `PlayerController` 显式调用）。
    /// 换片后旧代次的延迟定时器与 HTTP 回调控制命令将被宿主拒绝。
    func updatePlaybackEpoch(
        sessionID: UUID,
        playbackEpoch: UUID,
        snapshot: PluginPlayerSnapshot? = nil
    ) {
        pruneDeadPlayers()
        let windowID: Int?
        if var entry = sessionsByID[sessionID] {
            entry.playbackEpoch = playbackEpoch
            entry.explicitEpochPendingFileLoaded = true
            sessionsByID[sessionID] = entry
            windowID = entry.player?.window.windowNumber
        } else {
            windowID = (activeSessionID == sessionID) ? activeWindowID : nil
        }

        if activeSessionID == sessionID {
            activePlaybackEpoch = playbackEpoch
        }

        var nextSnapshot: PluginPlayerSnapshot
        if let snapshot {
            nextSnapshot = snapshot
        } else if let player = sessionsByID[sessionID]?.player {
            nextSnapshot = buildSnapshot(from: player, playbackEpoch: playbackEpoch)
        } else {
            nextSnapshot = currentSnapshot
        }
        nextSnapshot.playbackEpoch = playbackEpoch
        updateSnapshot(
            nextSnapshot,
            sessionID: sessionID,
            playbackEpoch: playbackEpoch,
            windowID: windowID
        )
    }

    /// 播放器关闭时注销会话，确保后续延迟控制命令一律拒绝。
    func unregisterSession(sessionID: UUID) {
        if let entry = sessionsByID.removeValue(forKey: sessionID), let player = entry.player {
            let objID = ObjectIdentifier(player)
            if sessionIDByObjectID[objID] == sessionID {
                sessionIDByObjectID.removeValue(forKey: objID)
            }
        }
        if activeSessionID == sessionID {
            activeSessionID = nil
            activePlaybackEpoch = nil
            activeWindowID = nil
        }
    }

    @discardableResult
    func registerPlayer(_ player: PlayerController) -> (sessionID: UUID, playbackEpoch: UUID, windowID: Int) {
        pruneDeadPlayers()
        let objID = ObjectIdentifier(player)
        let sessionID: UUID
        let playbackEpoch: UUID
        if let existingID = sessionIDByObjectID[objID], var existing = sessionsByID[existingID] {
            sessionID = existingID
            playbackEpoch = existing.playbackEpoch
            existing.player = player
            sessionsByID[sessionID] = existing
        } else {
            sessionID = UUID()
            playbackEpoch = UUID()
            sessionIDByObjectID[objID] = sessionID
            sessionsByID[sessionID] = PlayerSessionEntry(
                sessionID: sessionID,
                playbackEpoch: playbackEpoch,
                player: player,
                explicitEpochPendingFileLoaded: false
            )
        }
        return (sessionID, playbackEpoch, player.window.windowNumber)
    }

    private func pruneDeadPlayers() {
        var deadSessions: [UUID] = []
        for (sid, entry) in sessionsByID where entry.player == nil {
            deadSessions.append(sid)
        }
        for sid in deadSessions {
            sessionsByID.removeValue(forKey: sid)
        }
        sessionIDByObjectID = sessionIDByObjectID.filter { sessionsByID[$0.value]?.player != nil }
    }

    private func resolveTargetSession(sessionID: UUID?, windowID: Int?) -> (player: PlayerController, playbackEpoch: UUID)? {
        pruneDeadPlayers()
        if let sessionID {
            guard let entry = sessionsByID[sessionID], let player = entry.player else {
                return nil
            }
            if let windowID, player.window.windowNumber != windowID {
                return nil
            }
            return (player, entry.playbackEpoch)
        }
        if let windowID {
            for entry in sessionsByID.values {
                if let player = entry.player, player.window.windowNumber == windowID {
                    return (player, entry.playbackEpoch)
                }
            }
        }
        // 绝不盲取全局 activePlayer
        return nil
    }

    // MARK: - Public API

    func reloadAll() {
        for runtime in runtimes.values {
            runtime.teardown()
        }
        runtimes.removeAll()
        runtimeMenuItemsByPlugin.removeAll()
        menuItems.removeAll()
        lastControlUptimeByKey.removeAll()
        controlBurstWindowByPluginSession.removeAll()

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
                let verified: VerifiedScript
                switch Self.readVerifiedEntryScript(entryURL: entryURL, inside: dir) {
                case .success(let pair):
                    verified = VerifiedScript(data: pair.data, sha256: pair.sha256)
                case .failure(let err):
                    let item = LoadedPlugin(
                        manifest: manifest,
                        directory: dir,
                        enabled: false,
                        approved: false,
                        entrySHA256: "",
                        helperPID: nil,
                        error: err.localizedDescription
                    )
                    loaded.append(item)
                    appendLog(pluginID: manifest.id, level: "error", message: err.localizedDescription)
                    continue
                }

                let requestedPermissions = manifest.normalizedPermissions
                var isApproved = false
                var approvedPermissions: Set<String> = []

                if let record = approvedRecords[manifest.id] {
                    if record.entrySHA256 == verified.sha256 && record.approvedPermissions.isSuperset(of: requestedPermissions) {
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
                    entrySHA256: verified.sha256,
                    helperPID: nil,
                    error: nil
                )
                loaded.append(item)

                if isEnabled {
                    let runtime = makeRuntime(
                        manifest: manifest,
                        directory: dir,
                        approvedPermissions: approvedPermissions,
                        verifiedScriptData: verified.data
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

        if enabledMapDirty { saveEnabledMap(enabledMap) }
        if approvedRecordsDirty { saveApprovedRecords(approvedRecords) }

        plugins = loaded
        rebuildMenuItems()
    }

    func approveAndEnable(_ id: String) {
        guard let index = plugins.firstIndex(where: { $0.id == id }) else { return }
        let plugin = plugins[index]
        let entryURL = plugin.directory.appendingPathComponent(plugin.manifest.entry)

        let verified: VerifiedScript
        switch Self.readVerifiedEntryScript(entryURL: entryURL, inside: plugin.directory) {
        case .success(let pair):
            verified = VerifiedScript(data: pair.data, sha256: pair.sha256)
        case .failure(let err):
            plugins[index].enabled = false
            plugins[index].approved = false
            plugins[index].helperPID = nil
            plugins[index].error = err.localizedDescription
            appendLog(pluginID: id, level: "error", message: err.localizedDescription)
            return
        }

        let permissions = plugin.manifest.normalizedPermissions
        var approvedRecords = loadApprovedRecords()
        approvedRecords[id] = ApprovedPluginRecord(
            pluginID: id,
            version: plugin.manifest.version,
            entrySHA256: verified.sha256,
            approvedPermissions: permissions
        )
        saveApprovedRecords(approvedRecords)

        var enabledMap = loadEnabledMap()
        enabledMap[id] = true
        saveEnabledMap(enabledMap)

        plugins[index].approved = true
        plugins[index].entrySHA256 = verified.sha256
        plugins[index].enabled = true
        plugins[index].helperPID = nil
        plugins[index].error = nil

        runtimes.removeValue(forKey: id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: id)
        rebuildMenuItems()

        refreshSnapshotFromActivePlayer()
        let runtime = makeRuntime(
            manifest: plugin.manifest,
            directory: plugin.directory,
            approvedPermissions: permissions,
            verifiedScriptData: verified.data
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
            plugins[index].helperPID = nil
            plugins[index].error = nil
            rebuildMenuItems()
            return
        }

        let plugin = plugins[index]
        let entryURL = plugin.directory.appendingPathComponent(plugin.manifest.entry)
        let approvedRecords = loadApprovedRecords()

        let verified: VerifiedScript
        switch Self.readVerifiedEntryScript(entryURL: entryURL, inside: plugin.directory) {
        case .success(let pair):
            verified = VerifiedScript(data: pair.data, sha256: pair.sha256)
        case .failure(let err):
            enabledMap[id] = false
            saveEnabledMap(enabledMap)
            plugins[index].enabled = false
            plugins[index].approved = false
            plugins[index].helperPID = nil
            plugins[index].error = err.localizedDescription
            appendLog(pluginID: id, level: "error", message: err.localizedDescription)
            return
        }

        guard let record = approvedRecords[id],
              record.entrySHA256 == verified.sha256,
              record.approvedPermissions.isSuperset(of: plugin.manifest.normalizedPermissions) else {
            enabledMap[id] = false
            saveEnabledMap(enabledMap)
            plugins[index].enabled = false
            plugins[index].approved = false
            plugins[index].helperPID = nil
            plugins[index].error = "插件尚未获得权限授权或脚本已变更，请先确认授权"
            appendLog(pluginID: id, level: "warn", message: "未授权插件不可直接启用，请先通过授权确认")
            return
        }

        enabledMap[id] = true
        saveEnabledMap(enabledMap)

        plugins[index].approved = true
        plugins[index].entrySHA256 = verified.sha256
        plugins[index].enabled = true
        plugins[index].helperPID = nil
        plugins[index].error = nil

        runtimes.removeValue(forKey: id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: id)
        rebuildMenuItems()

        refreshSnapshotFromActivePlayer()
        let runtime = makeRuntime(
            manifest: plugin.manifest,
            directory: plugin.directory,
            approvedPermissions: record.approvedPermissions,
            verifiedScriptData: verified.data
        )
        runtimes[id] = runtime
        startRuntime(runtime, forPluginID: id)
    }

    func updateSnapshot(_ snapshot: PluginPlayerSnapshot) {
        updateSnapshot(
            snapshot,
            sessionID: activeSessionID,
            playbackEpoch: snapshot.playbackEpoch ?? activePlaybackEpoch,
            windowID: activeWindowID
        )
    }

    func updateSnapshot(
        _ snapshot: PluginPlayerSnapshot,
        sessionID: UUID?,
        playbackEpoch: UUID? = nil,
        windowID: Int?
    ) {
        var resolvedSnapshot = snapshot
        let resolvedEpoch = playbackEpoch ?? snapshot.playbackEpoch
        resolvedSnapshot.playbackEpoch = resolvedEpoch
        currentSnapshot = resolvedSnapshot
        for runtime in runtimes.values {
            runtime.updateSnapshot(
                resolvedSnapshot,
                sessionID: sessionID,
                playbackEpoch: resolvedEpoch,
                windowID: windowID
            )
        }
    }

    func refreshSnapshotFromActivePlayer() {
        guard let player = activePlayer else { return }
        let binding = registerPlayer(player)
        activeSessionID = binding.sessionID
        activePlaybackEpoch = binding.playbackEpoch
        activeWindowID = binding.windowID
        let snapshot = buildSnapshot(from: player, playbackEpoch: binding.playbackEpoch)
        updateSnapshot(
            snapshot,
            sessionID: binding.sessionID,
            playbackEpoch: binding.playbackEpoch,
            windowID: binding.windowID
        )
    }

    private func buildSnapshot(from player: PlayerController, playbackEpoch: UUID?) -> PluginPlayerSnapshot {
        PluginPlayerSnapshot(
            isPlaying: player.isPlaying,
            position: player.position,
            duration: player.duration,
            rate: player.rate,
            volume: player.volume,
            title: player.title,
            playbackEpoch: playbackEpoch,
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
    }

    func emit(_ event: String, payload: [String: Any] = [:]) {
        emit(event, payload: payload, player: activePlayer, expectedEpoch: nil)
    }

    func emit(_ event: String, payload: [String: Any] = [:], player: PlayerController?) {
        emit(event, payload: payload, player: player, expectedEpoch: nil)
    }

    func emit(
        _ event: String,
        payload: [String: Any] = [:],
        player: PlayerController? = nil,
        expectedEpoch: UUID?
    ) {
        if let expectedEpoch {
            pruneDeadPlayers()
            if let player {
                let objID = ObjectIdentifier(player)
                let entry = sessionIDByObjectID[objID].flatMap { sessionsByID[$0] }
                let isActive = (entry?.player === player)
                guard PluginEventEmissionGate.shouldEmit(
                    expectedEpoch: expectedEpoch,
                    playerEpoch: player.playbackEpoch,
                    registeredSessionEpoch: entry?.playbackEpoch,
                    isSessionActive: isActive
                ) else {
                    return
                }
            } else {
                let entry = activeSessionID.flatMap { sessionsByID[$0] }
                let isActive = (entry?.player != nil)
                guard PluginEventEmissionGate.shouldEmit(
                    expectedEpoch: expectedEpoch,
                    playerEpoch: entry?.player?.playbackEpoch ?? activePlaybackEpoch,
                    registeredSessionEpoch: entry?.playbackEpoch ?? activePlaybackEpoch,
                    isSessionActive: isActive
                ) else {
                    return
                }
            }
        }

        let sessionID: UUID?
        let playbackEpoch: UUID?
        let windowID: Int?
        if let player {
            var binding = registerPlayer(player)
            if event == "fileLoaded", var entry = sessionsByID[binding.sessionID] {
                if entry.explicitEpochPendingFileLoaded {
                    entry.explicitEpochPendingFileLoaded = false
                } else {
                    // 同窗口换片兜底：即使调用方未先显式调用 updatePlaybackEpoch，每次 fileLoaded 也会轮换新代次
                    entry.playbackEpoch = UUID()
                }
                sessionsByID[binding.sessionID] = entry
                binding.playbackEpoch = entry.playbackEpoch
                if activeSessionID == binding.sessionID {
                    activePlaybackEpoch = entry.playbackEpoch
                }
            }
            sessionID = binding.sessionID
            playbackEpoch = binding.playbackEpoch
            windowID = binding.windowID
            updateSnapshot(
                buildSnapshot(from: player, playbackEpoch: playbackEpoch),
                sessionID: sessionID,
                playbackEpoch: playbackEpoch,
                windowID: windowID
            )
        } else {
            sessionID = activeSessionID
            playbackEpoch = activePlaybackEpoch
            windowID = activeWindowID
        }

        // 按会话、代次与事件名去重，防止短时间重复事件放大成回路
        if event != "timeUpdate" {
            let dedupKey = "\(sessionID?.uuidString ?? "none"):\(playbackEpoch?.uuidString ?? "none"):\(event)"
            let now = DispatchTime.now().uptimeNanoseconds
            if let prev = lastEventUptimeBySessionEvent[dedupKey], now &- prev < Self.eventDedupWindowNs {
                return
            }
            lastEventUptimeBySessionEvent[dedupKey] = now
        }

        let sendablePayload = PluginSendableValue.convertPayload(payload)
        for plugin in plugins where plugin.enabled {
            runtimes[plugin.id]?.dispatchEvent(
                event,
                payload: sendablePayload,
                sessionID: sessionID,
                playbackEpoch: playbackEpoch,
                windowID: windowID
            )
        }
    }

    func triggerMenuItem(id: String) {
        triggerMenuItem(id: id, targetPlayer: nil)
    }

    func triggerMenuItem(id: String, targetPlayer: PlayerController?) {
        let resolvedPlayer = targetPlayer ?? activePlayer
        let sessionID: UUID?
        let playbackEpoch: UUID?
        let windowID: Int?
        if let resolvedPlayer {
            let binding = registerPlayer(resolvedPlayer)
            sessionID = binding.sessionID
            playbackEpoch = binding.playbackEpoch
            windowID = binding.windowID
            if targetPlayer != nil {
                activePlayer = resolvedPlayer
            }
            updateSnapshot(
                buildSnapshot(from: resolvedPlayer, playbackEpoch: playbackEpoch),
                sessionID: sessionID,
                playbackEpoch: playbackEpoch,
                windowID: windowID
            )
        } else {
            sessionID = activeSessionID
            playbackEpoch = activePlaybackEpoch
            windowID = activeWindowID
        }

        guard let item = menuItems.first(where: { $0.id == id }) else { return }
        runtimes[item.pluginID]?.invokeMenuItem(
            id: id,
            sessionID: sessionID,
            playbackEpoch: playbackEpoch,
            windowID: windowID
        )
    }

    func clearLogs() {
        logs.removeAll()
    }

    func openPluginsFolder() {
        ensurePluginsDirectoryExists()
        NSWorkspace.shared.open(pluginsDirectory)
    }

    /// 原子安装/覆盖插件：先完成暂存拷贝、symlink 校验、脚本字节校验与 `replaceItemAt` 落盘提交，
    /// 磁盘提交成功后再切换内存运行状态与清理旧授权（避免落盘失败导致旧实例/授权被破坏）。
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

        // 1. 在同一卷宗下的隐藏暂存目录中完成拷贝与全部安全校验
        let stagingRoot = pluginsDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingRoot) }

        let stagingPluginDir = stagingRoot.appendingPathComponent(manifest.id, isDirectory: true)
        try fm.copyItem(at: sourceDir, to: stagingPluginDir)

        try validateNoSymlinkEscape(in: stagingPluginDir)

        let stagedEntryURL = stagingPluginDir.appendingPathComponent(manifest.entry)
        switch Self.readVerifiedEntryScript(entryURL: stagedEntryURL, inside: stagingPluginDir) {
        case .success:
            break
        case .failure(.entryOutsideDirectory(let entry)):
            throw PluginInstallError.entryScriptOutsideDirectory(entry)
        case .failure(.entryTooLarge(let limit)):
            throw PluginInstallError.entryScriptTooLarge(limit)
        case .failure:
            throw PluginInstallError.entryScriptMissing(manifest.entry)
        }

        // 2. 先完成磁盘原子替换/提交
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

        // 3. 磁盘提交成功后再切换内存运行状态与清理旧授权
        runtimes.removeValue(forKey: manifest.id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: manifest.id)

        var approvedRecords = loadApprovedRecords()
        approvedRecords.removeValue(forKey: manifest.id)
        saveApprovedRecords(approvedRecords)

        var enabledMap = loadEnabledMap()
        enabledMap[manifest.id] = false
        saveEnabledMap(enabledMap)

        reloadAll()
    }

    // MARK: - Internal Runtime Callbacks (Always @MainActor)

    func handleControlCommand(
        pluginID: String,
        instanceID: UUID,
        payload: PluginHostEvent.ControlPayload
    ) {
        // 1. 复验实例身份、启用状态与运行状态
        guard let runtime = runtimes[pluginID],
              runtime.instanceID == instanceID,
              !runtime.isTornDown,
              plugins.first(where: { $0.id == pluginID })?.enabled == true else {
            return
        }

        // 2. 实时复验授权权限（screenshot 与 playback.control 严格独立）
        let required = payload.action.requiredPermission
        let approvedRecords = loadApprovedRecords()
        guard let record = approvedRecords[pluginID],
              record.approvedPermissions.contains(required),
              runtime.approvedPermissions.contains(required) else {
            appendLog(pluginID: pluginID, level: "warn", message: "宿主复验拒绝未授权操作：缺少 \(required) 权限")
            return
        }

        // 3. 按 sessionID / windowID 路由，先校验 playbackEpoch，再按同代次动作去重，
        //    最后仅对放行的播放控制计入 3 秒滑动窗口熔断器（避免过期 epoch 或重复指令误触熔断）
        let sessionKey = payload.sessionID?.uuidString ?? (payload.windowID.map { "win:\($0)" } ?? "unbound")
        let now = DispatchTime.now().uptimeNanoseconds
        let resolvedTarget = resolveTargetSession(sessionID: payload.sessionID, windowID: payload.windowID)
        let dedupKey = "\(pluginID)|\(sessionKey)|\(payload.playbackEpoch?.uuidString ?? "none")|\(payload.action.throttleKind)"
        let dispatchDecision = runtime.evaluateControlDispatch(
            action: payload.action,
            commandEpoch: payload.playbackEpoch,
            activeSessionEpoch: resolvedTarget?.playbackEpoch,
            dedupKey: dedupKey,
            dedupWindowNs: Self.controlDedupWindowNs,
            lastActionUptimeByKey: &lastControlUptimeByKey,
            nowNs: now
        )
        switch dispatchDecision {
        case .allow:
            break
        case .rejectEpoch(.rejectMissingEpoch):
            appendLog(
                pluginID: pluginID,
                level: "warn",
                message: "拒绝缺少播放代次（playbackEpoch）的控制命令：\(payload.action.throttleKind)"
            )
            return
        case .rejectEpoch(.rejectSessionNotFound):
            appendLog(
                pluginID: pluginID,
                level: "warn",
                message: "拒绝已关闭或无效会话的控制命令：\(payload.action.throttleKind)"
            )
            return
        case .rejectEpoch(.rejectStaleEpoch(let expected, let actual)):
            appendLog(
                pluginID: pluginID,
                level: "warn",
                message: "拒绝旧影片代次控制命令（\(payload.action.throttleKind)）：commandEpoch=\(actual.uuidString) != activeEpoch=\(expected.uuidString)"
            )
            return
        case .rejectEpoch(.allow):
            break
        case .deduplicated:
            return
        case .circuitTripped:
            appendLog(
                pluginID: pluginID,
                instanceID: instanceID,
                level: "error",
                message: "检测到跨事件播放控制回路（3 秒内超过 \(PluginIPCLimits.crossEventLoopMaxControls) 次 \(payload.action.throttleKind)/播放控制），已自动熔断并停用插件"
            )
            runtime.forceKill(reason: .runawayEventLoop)
            disableTimedOutPlugin(pluginID, instanceID: instanceID, error: PluginRuntimeError.runawayEventLoop)
            return
        }

        guard let player = resolvedTarget?.player else {
            return
        }

        // 4. 按会话高频限流，阻断高频异步事件回路
        let burstKey = "\(pluginID)|\(sessionKey)"
        var timestamps = controlBurstWindowByPluginSession[burstKey] ?? []
        timestamps.removeAll { now &- $0 > Self.controlBurstWindowNs }
        timestamps.append(now)
        controlBurstWindowByPluginSession[burstKey] = timestamps
        if timestamps.count > Self.maxControlCommandsPerSecond {
            appendLog(pluginID: pluginID, level: "error", message: "检测到高频异步事件回路（1 秒内超过 \(Self.maxControlCommandsPerSecond) 次控制调用），已强杀并停用")
            runtime.forceKill(reason: .runawayEventLoop)
            disableTimedOutPlugin(pluginID, instanceID: instanceID, error: PluginRuntimeError.runawayEventLoop)
            return
        }

        switch payload.action {
        case .playPause:
            player.togglePlay()
        case .seek(let seconds):
            guard seconds.isFinite else { return }
            player.seek(to: seconds, showOSD: false)
        case .setRate(let rate):
            guard rate.isFinite else { return }
            player.setRate(rate)
        case .setVolume(let volume):
            guard volume.isFinite else { return }
            player.setVolume(volume)
        case .skip(let forward):
            player.skip(forward)
        case .next:
            player.next()
        case .previous:
            player.previous()
        case .screenshot:
            player.captureSnapshot(copyOnly: false)
        case .toggleABLoop:
            player.toggleABLoop()
        case .selectAudio(let index):
            player.selectAudio(index)
        case .selectSubtitle(let id):
            guard let id, !id.isEmpty, id != "off" else {
                player.selectSubtitle(nil)
                return
            }
            if let option = player.subtitleOptions.first(where: { $0.id == id }) {
                player.selectSubtitle(option.source)
            }
        case .showOSD(let symbol, let text):
            player.showOSD(symbol: symbol, text: text)
        }
    }

    func setPreference(for pluginID: String, instanceID: UUID, key: String, value: PluginIPCValue?) {
        guard let runtime = runtimes[pluginID],
              runtime.instanceID == instanceID,
              !runtime.isTornDown,
              runtime.approvedPermissions.contains("preferences") else {
            return
        }
        guard PluginRPCRequest.validIdentifier(key), !Self.isSecretPreference(key),
              ((try? JSONEncoder().encode(value).count) ?? Int.max) <= 16 * 1024 else { return }
        let fullKey = "FreeFusePluginPrefs.\(pluginID).\(key)"
        guard let value else {
            UserDefaults.standard.removeObject(forKey: fullKey)
            return
        }
        let obj = value.foundationObject
        if PropertyListSerialization.propertyList(obj, isValidFor: .binary) {
            UserDefaults.standard.set(obj, forKey: fullKey)
        }
    }

    func appendLog(pluginID: String, instanceID: UUID, level: String, message: String) {
        guard PluginInstanceLogGate.shouldAccept(
            activeInstanceID: runtimes[pluginID]?.instanceID,
            senderInstanceID: instanceID
        ) else {
            return
        }
        appendLog(pluginID: pluginID, level: level, message: message)
    }

    func appendLog(pluginID: String, level: String, message: String) {
        let entry = PluginLogEntry(timestamp: Date(), pluginID: pluginID, level: level, message: message)
        logs.append(entry)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    func updateMenuItems(for pluginID: String, instanceID: UUID, items: [PluginMenuItem]) {
        guard let runtime = runtimes[pluginID],
              runtime.instanceID == instanceID,
              !runtime.isTornDown else {
            return
        }
        runtimeMenuItemsByPlugin[pluginID] = items
        rebuildMenuItems()
    }

    func updateHelperPID(for pluginID: String, instanceID: UUID, pid: Int32) {
        guard let runtime = runtimes[pluginID],
              runtime.instanceID == instanceID,
              !runtime.isTornDown else {
            return
        }
        if let index = plugins.firstIndex(where: { $0.id == pluginID }) {
            plugins[index].helperPID = pid
        }
    }

    func disableTimedOutPlugin(_ id: String, instanceID: UUID, error: PluginRuntimeError = .executionTimedOut) {
        guard runtimes[id]?.instanceID == instanceID else { return }
        runtimes.removeValue(forKey: id)?.teardown()
        runtimeMenuItemsByPlugin.removeValue(forKey: id)

        var enabledMap = loadEnabledMap()
        enabledMap[id] = false
        saveEnabledMap(enabledMap)

        if let index = plugins.firstIndex(where: { $0.id == id }) {
            plugins[index].enabled = false
            plugins[index].helperPID = nil
            plugins[index].error = error.localizedDescription
        }
        rebuildMenuItems()
    }

    func handleHelperExitedUnexpectedly(
        pluginID: String,
        instanceID: UUID,
        status: Int32,
        uncaughtSignal: Bool
    ) {
        guard runtimes[pluginID]?.instanceID == instanceID else { return }
        runtimes.removeValue(forKey: pluginID)
        runtimeMenuItemsByPlugin.removeValue(forKey: pluginID)

        var enabledMap = loadEnabledMap()
        enabledMap[pluginID] = false
        saveEnabledMap(enabledMap)

        let reasonText = uncaughtSignal ? "独立沙盒进程因信号终止（signal=\(status)）" : "独立沙盒进程异常退出（code=\(status)）"
        if let index = plugins.firstIndex(where: { $0.id == pluginID }) {
            plugins[index].enabled = false
            plugins[index].helperPID = nil
            plugins[index].error = reasonText
        }
        appendLog(pluginID: pluginID, level: "error", message: reasonText)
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
        runtimeExtensionsByPlugin = runtimeExtensionsByPlugin.filter { pluginID, entries in
            guard let runtime = runtimes[pluginID], !runtime.isTornDown else { return false }
            return entries.first?.instanceID == runtime.instanceID
        }
        let updated = plugins.filter(\.enabled).flatMap { runtimeExtensionsByPlugin[$0.id] ?? [] }
        let metadataChanged = updated.filter { $0.descriptor.kind == .metadata }
            != extensions.filter { $0.descriptor.kind == .metadata }
        extensions = updated
        if metadataChanged { AppModel.loaded?.applyMetadataSettings() }
    }

    func updateExtensions(_ entries: [PluginExtensionDescriptor], pluginID: String, instanceID: UUID) {
        guard let runtime = runtimes[pluginID], runtime.instanceID == instanceID, !runtime.isTornDown, entries.count <= 16 else { return }
        var seen = Set<PluginExtensionDescriptor>()
        let previous = Set(runtimeExtensionsByPlugin[pluginID] ?? [])
        let handles = entries.filter {
            $0.valid && runtime.approvedPermissions.contains($0.kind.permission) && seen.insert($0).inserted
        }.map { PluginExtensionHandle(runtime: runtime, descriptor: $0) }
        runtimeExtensionsByPlugin[pluginID] = handles
        rebuildMenuItems()
        for handle in handles where handle.descriptor.kind == .panel && !previous.contains(handle) {
            Task { await handle.applySavedPanelValues() }
        }
    }

    func handlePluginRPC(_ request: PluginRPCRequest, pluginID: String, instanceID: UUID) -> PluginRPCResponse {
        guard let runtime = runtimes[pluginID], runtime.instanceID == instanceID, !runtime.isTornDown else {
            return .init(requestID: request.requestID, error: "插件已停用")
        }
        guard request.method == "playback.info", runtime.approvedPermissions.contains("playback.read") else {
            return .init(requestID: request.requestID, error: "未知或未获授权的宿主 RPC 方法")
        }
        refreshSnapshotFromActivePlayer()
        return .init(requestID: request.requestID, result: .dictionary([
            "title": .string(currentSnapshot.title), "duration": .double(currentSnapshot.duration),
            "position": .double(currentSnapshot.position), "isPlaying": .bool(currentSnapshot.isPlaying)
        ]))
    }

    func lanEndpoints(for plugin: LoadedPlugin) -> [String] {
        guard plugin.approved, !plugin.entrySHA256.isEmpty else { return [] }
        return UserDefaults.standard.stringArray(forKey: Self.lanKey(plugin.id, digest: plugin.entrySHA256)) ?? []
    }

    func setLANEndpoints(_ values: [String], for id: String) -> Bool {
        guard let plugin = plugins.first(where: { $0.id == id }), plugin.approved,
              plugin.manifest.hasPermission("network.lan"), !plugin.entrySHA256.isEmpty,
              values.count <= 16, values.allSatisfy(PluginLANPolicy.isExactEndpoint) else { return false }
        UserDefaults.standard.set(Array(Set(values)).sorted(), forKey: Self.lanKey(id, digest: plugin.entrySHA256))
        if plugin.enabled { setEnabled(id, false); setEnabled(id, true) }
        return true
    }

    private static func lanKey(_ id: String, digest: String) -> String { "FreeFusePluginLAN.\(id).\(digest)" }

    static func isSecretPreference(_ key: String) -> Bool {
        let name = key.lowercased().filter(\.isLetter)
        return ["password", "passphrase", "secret", "token", "apikey", "credential"].contains { name.contains($0) }
    }

    // MARK: - Private Helpers

    private func makeRuntime(
        manifest: PluginManifest,
        directory: URL,
        approvedPermissions: Set<String>,
        verifiedScriptData: Data
    ) -> PluginRuntime {
        let prefs = approvedPermissions.contains("preferences")
            ? loadPluginPreferences(for: manifest.id)
            : [:]
        let digest = SHA256.hash(data: verifiedScriptData).map { String(format: "%02x", $0) }.joined()
        let lan = approvedPermissions.contains("network.lan")
            ? UserDefaults.standard.stringArray(forKey: Self.lanKey(manifest.id, digest: digest)) ?? [] : []
        return PluginRuntime(
            manifest: manifest,
            directory: directory,
            approvedPermissions: approvedPermissions,
            verifiedScriptData: verifiedScriptData,
            initialPreferences: prefs,
            approvedLANEndpoints: lan,
            approvalFingerprint: digest,
            manager: self
        )
    }

    private func loadPluginPreferences(for pluginID: String) -> [String: PluginIPCValue] {
        let prefix = "FreeFusePluginPrefs.\(pluginID)."
        var result: [String: PluginIPCValue] = [:]
        for (k, v) in UserDefaults.standard.dictionaryRepresentation() where k.hasPrefix(prefix) {
            let shortKey = String(k.dropFirst(prefix.count))
            guard !Self.isSecretPreference(shortKey) else { continue }
            if let ipcVal = PluginIPCValue(foundationObject: v) {
                result[shortKey] = ipcVal
            }
        }
        return result
    }

    private func startRuntime(_ runtime: PluginRuntime, forPluginID id: String) {
        let instID = runtime.instanceID
        runtime.start(
            initialSnapshot: currentSnapshot,
            sessionID: activeSessionID,
            playbackEpoch: activePlaybackEpoch,
            windowID: activeWindowID
        ) { [weak self] result in
            guard let self else { return }
            guard self.runtimes[id]?.instanceID == instID else { return }

            switch result {
            case .success(let items):
                self.runtimeMenuItemsByPlugin[id] = items
                if let index = self.plugins.firstIndex(where: { $0.id == id }) {
                    self.plugins[index].helperPID = runtime.childPID
                }
                self.rebuildMenuItems()
            case .failure(let error):
                self.runtimes.removeValue(forKey: id)?.teardown()
                self.runtimeMenuItemsByPlugin.removeValue(forKey: id)
                if let index = self.plugins.firstIndex(where: { $0.id == id }) {
                    self.plugins[index].error = error.localizedDescription
                    self.plugins[index].enabled = false
                    self.plugins[index].helperPID = nil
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
