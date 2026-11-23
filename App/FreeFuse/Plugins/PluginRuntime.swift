import Darwin
import Foundation
import JavaScriptCore

enum PluginRuntimeError: LocalizedError {
    case entryNotFound(String)
    case entryOutsideDirectory(String)
    case entryUnreadable(String)
    case contextUnavailable
    case scriptException(String)
    case executionTimedOut

    var errorDescription: String? {
        switch self {
        case .entryNotFound(let entry):
            return "找不到入口脚本：\(entry)"
        case .entryOutsideDirectory(let entry):
            return "入口脚本路径越界或包含非法符号链接：\(entry)"
        case .entryUnreadable(let entry):
            return "无法读取入口脚本：\(entry)"
        case .contextUnavailable:
            return "无法初始化 JavaScript 运行环境"
        case .scriptException(let message):
            return "脚本执行出错：\(message)"
        case .executionTimedOut:
            return "脚本执行超时（超过 500 ms）"
        }
    }
}

/// 单个插件的独立 JavaScriptCore 沙盒运行时（由专用串行队列 `jsQueue` 独占所有 JS 状态）。
final class PluginRuntime: @unchecked Sendable {
    let manifest: PluginManifest
    let directory: URL
    let approvedPermissions: Set<String>

    private weak var manager: PluginManager?
    private let jsQueue: DispatchQueue
    private let watchdogQueue: DispatchQueue
    private let httpResolveQueue: DispatchQueue

    // 仅在 `jsQueue` 上访问
    private var virtualMachine: JSVirtualMachine?
    private var context: JSContext?
    private var isFunctionHelper: JSValue?
    private var eventListeners: [String: [JSValue]] = [:]
    private var menuCallbacks: [String: JSValue] = [:]
    private var registeredMenuItems: [PluginMenuItem] = []
    private var timeouts: [Int: DispatchWorkItem] = [:]
    private var intervals: [Int: DispatchSourceTimer] = [:]
    private var httpCallbacks: [Int: JSValue] = [:]
    private var nextTimerID = 1
    private var nextHTTPCallbackID = 1
    private var isTornDown = false
    private var lastException: String?
    private var playerSnapshot = PluginPlayerSnapshot()
    private var eventRecursionDepth = 0
    private var lastSeekUptimeNs: UInt64 = 0

    // HTTP 会话与代理（每运行时独立实例）
    private var httpSession: URLSession?
    private var httpDelegate: HTTPDelegate?

    // 跨队列快速熔断标志（由 stateLock 保护）
    private let stateLock = NSLock()
    private var atomicStopped = false

    private static let maxEventListeners = 32
    private static let maxMenuItems = 16
    private static let maxTimers = 16
    private static let maxRecursionDepth = 2
    private static let seekDebounceNs: UInt64 = 100_000_000 // 100 ms
    private static let watchdogTimeoutMs = 500

    static let maxRequestBodyBytes = 64 * 1024
    static let maxResponseBodyBytes = 1024 * 1024
    static let maxConcurrentRequests = 4
    static let maxRedirectHops = 3
    static let requestTimeoutSeconds: TimeInterval = 15

    private static let supportedEvents: Set<String> = [
        "fileLoaded", "timeUpdate", "play", "pause", "seek", "ended", "trackChanged"
    ]

    init(
        manifest: PluginManifest,
        directory: URL,
        approvedPermissions: Set<String>,
        manager: PluginManager
    ) {
        self.manifest = manifest
        self.directory = directory
        self.approvedPermissions = approvedPermissions
        self.manager = manager
        self.jsQueue = DispatchQueue(label: "freefuse.plugin.\(manifest.id)", qos: .userInitiated)
        self.watchdogQueue = DispatchQueue(label: "freefuse.plugin.\(manifest.id).watchdog", qos: .utility)
        self.httpResolveQueue = DispatchQueue(label: "freefuse.plugin.\(manifest.id).http-dns", qos: .utility, attributes: .concurrent)
    }

    deinit {
        httpSession?.invalidateAndCancel()
    }

    // MARK: - Lifecycle

    func start(
        initialSnapshot: PluginPlayerSnapshot,
        completion: @escaping @MainActor @Sendable (Result<[PluginMenuItem], Error>) -> Void
    ) {
        jsQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isTornDown, !self.isStoppedAtomically() else {
                Task { @MainActor in completion(.success([])) }
                return
            }

            self.playerSnapshot = initialSnapshot

            do {
                let entryURL = self.directory.appendingPathComponent(self.manifest.entry)
                guard Self.isStrictlyContained(entryURL, inside: self.directory) else {
                    throw PluginRuntimeError.entryOutsideDirectory(self.manifest.entry)
                }
                guard FileManager.default.fileExists(atPath: entryURL.resolvingSymlinksInPath().path) else {
                    throw PluginRuntimeError.entryNotFound(self.manifest.entry)
                }
                guard let script = try? String(contentsOf: entryURL.resolvingSymlinksInPath(), encoding: .utf8) else {
                    throw PluginRuntimeError.entryUnreadable(self.manifest.entry)
                }

                let vm = JSVirtualMachine()
                guard let ctx = JSContext(virtualMachine: vm) else {
                    throw PluginRuntimeError.contextUnavailable
                }
                self.virtualMachine = vm
                self.context = ctx
                self.isFunctionHelper = ctx.evaluateScript("(function(v){return typeof v === 'function'})")

                ctx.exceptionHandler = { [weak self] _, exception in
                    guard let self, !self.isTornDown else { return }
                    let msg = exception?.toString() ?? "未知脚本错误"
                    self.lastException = msg
                    self.log(level: "error", message: msg)
                }

                self.configureHTTPSessionIfNeeded()
                self.injectTimers(into: ctx)
                self.injectFreeFuseAPI(into: ctx)

                self.lastException = nil
                self.withWatchdog(operation: "start") {
                    _ = ctx.evaluateScript(script, withSourceURL: entryURL)
                }

                if self.isStoppedAtomically() {
                    throw PluginRuntimeError.executionTimedOut
                }
                if let err = self.lastException {
                    throw PluginRuntimeError.scriptException(err)
                }

                let items = self.registeredMenuItems
                Task { @MainActor in
                    completion(.success(items))
                }
            } catch {
                self.teardownOnJSQueue()
                Task { @MainActor in
                    completion(.failure(error))
                }
            }
        }
    }

    func updateSnapshot(_ snapshot: PluginPlayerSnapshot) {
        guard !isStoppedAtomically() else { return }
        jsQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.playerSnapshot = snapshot
        }
    }

    func dispatchEvent(_ name: String, payload: [String: PluginSendableValue]) {
        guard !isStoppedAtomically() else { return }
        guard hasPermission("playback.read") else { return }

        jsQueue.async { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard let listeners = self.eventListeners[name], !listeners.isEmpty else { return }
            guard self.eventRecursionDepth < Self.maxRecursionDepth else {
                self.log(level: "warn", message: "事件递归深度超过上限（\(Self.maxRecursionDepth)），已忽略：\(name)")
                return
            }

            self.eventRecursionDepth += 1
            defer { self.eventRecursionDepth -= 1 }

            let foundationPayload = payload.mapValues(\.foundationObject)
            self.withWatchdog(operation: "event:\(name)") {
                for fn in listeners {
                    guard !self.isTornDown, !self.isStoppedAtomically() else { break }
                    _ = fn.call(withArguments: [foundationPayload])
                }
            }
        }
    }

    func invokeMenuItem(id: String) {
        guard !isStoppedAtomically() else { return }
        guard hasPermission("ui") else { return }

        jsQueue.async { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard let callback = self.menuCallbacks[id] else { return }
            guard self.eventRecursionDepth < Self.maxRecursionDepth else {
                self.log(level: "warn", message: "菜单回调递归深度超过上限，已忽略：\(id)")
                return
            }

            self.eventRecursionDepth += 1
            defer { self.eventRecursionDepth -= 1 }

            self.withWatchdog(operation: "menu:\(id)") {
                _ = callback.call(withArguments: [])
            }
        }
    }

    func teardown() {
        markStoppedAtomically()
        jsQueue.async { [weak self] in
            self?.teardownOnJSQueue()
        }
    }

    // MARK: - JSQueue Teardown & Watchdog

    private func teardownOnJSQueue() {
        markStoppedAtomically()
        guard !isTornDown else { return }
        isTornDown = true

        for work in timeouts.values { work.cancel() }
        timeouts.removeAll()

        for timer in intervals.values { timer.cancel() }
        intervals.removeAll()

        httpCallbacks.removeAll()
        httpDelegate?.cancelAll()
        httpSession?.invalidateAndCancel()
        httpSession = nil
        httpDelegate = nil

        eventListeners.removeAll()
        menuCallbacks.removeAll()
        registeredMenuItems.removeAll()
        isFunctionHelper = nil

        context?.exceptionHandler = nil
        context = nil
        virtualMachine = nil
    }

    private func withWatchdog(operation: String, body: () -> Void) {
        let completedLock = NSLock()
        var completed = false

        let watchdogItem = DispatchWorkItem { [weak self] in
            completedLock.lock()
            let alreadyDone = completed
            completedLock.unlock()
            guard !alreadyDone, let self else { return }

            self.markStoppedAtomically()
            self.log(level: "error", message: "插件执行超时（\(operation) 超过 \(Self.watchdogTimeoutMs) ms），已强制停用")
            let pluginID = self.manifest.id
            Task { @MainActor [weak manager = self.manager] in
                manager?.disableTimedOutPlugin(pluginID)
            }
        }

        watchdogQueue.asyncAfter(deadline: .now() + .milliseconds(Self.watchdogTimeoutMs), execute: watchdogItem)
        body()
        completedLock.lock()
        completed = true
        completedLock.unlock()
        watchdogItem.cancel()
    }

    private func isStoppedAtomically() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return atomicStopped
    }

    private func markStoppedAtomically() {
        stateLock.lock()
        atomicStopped = true
        stateLock.unlock()
    }

    private func hasPermission(_ permission: String) -> Bool {
        approvedPermissions.contains(permission)
    }

    // MARK: - API Injection (Always called on jsQueue)

    private func injectFreeFuseAPI(into ctx: JSContext) {
        guard let ff = JSValue(newObjectIn: ctx) else { return }

        ff.setObject(makeCoreObject(in: ctx), forKeyedSubscript: "core" as NSString)
        ff.setObject(makeEventObject(in: ctx), forKeyedSubscript: "event" as NSString)
        ff.setObject(makeOSDObject(in: ctx), forKeyedSubscript: "osd" as NSString)
        ff.setObject(makeMenuObject(in: ctx), forKeyedSubscript: "menu" as NSString)
        ff.setObject(makePreferencesObject(in: ctx), forKeyedSubscript: "preferences" as NSString)
        ff.setObject(makeConsoleObject(in: ctx), forKeyedSubscript: "console" as NSString)

        if hasPermission("network") {
            ff.setObject(makeHTTPObject(in: ctx), forKeyedSubscript: "http" as NSString)
        }

        ctx.setObject(ff, forKeyedSubscript: "ff" as NSString)
    }

    private func makeCoreObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        // 只读属性：要求 playback.read，直接读取 jsQueue 本地快照
        let isPlaying: @convention(block) () -> Bool = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return false }
            guard self.requirePermission("playback.read", action: "读取播放状态") else { return false }
            return self.playerSnapshot.isPlaying
        }
        let position: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return 0 }
            guard self.requirePermission("playback.read", action: "读取播放位置") else { return 0 }
            return self.playerSnapshot.position
        }
        let duration: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return 0 }
            guard self.requirePermission("playback.read", action: "读取视频时长") else { return 0 }
            return self.playerSnapshot.duration
        }
        let rate: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return 1 }
            guard self.requirePermission("playback.read", action: "读取倍速") else { return 1 }
            return self.playerSnapshot.rate
        }
        let volume: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return 1 }
            guard self.requirePermission("playback.read", action: "读取音量") else { return 1 }
            return self.playerSnapshot.volume
        }
        let title: @convention(block) () -> String = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return "" }
            guard self.requirePermission("playback.read", action: "读取影片标题") else { return "" }
            return self.playerSnapshot.title
        }
        let audioTracks: @convention(block) () -> [[String: Any]] = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return [] }
            guard self.requirePermission("playback.read", action: "读取音轨列表") else { return [] }
            return self.playerSnapshot.audioTracks.map { opt in
                var dict: [String: Any] = ["id": opt.id, "title": opt.title, "detail": opt.detail]
                if let idx = opt.index { dict["index"] = idx }
                return dict
            }
        }
        let subtitleTracks: @convention(block) () -> [[String: Any]] = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return [] }
            guard self.requirePermission("playback.read", action: "读取字幕列表") else { return [] }
            return self.playerSnapshot.subtitleTracks.map { opt in
                ["id": opt.id, "title": opt.title, "detail": opt.detail]
            }
        }

        // 控制操作：要求 playback.control，异步派发到 MainActor
        let playPause: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "播放/暂停") else { return }
            self.dispatchPlayerAction { $0.togglePlay() }
        }
        let seek: @convention(block) (Double) -> Void = { [weak self] seconds in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "跳转进度") else { return }
            guard seconds.isFinite else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if self.lastSeekUptimeNs != 0, now &- self.lastSeekUptimeNs < Self.seekDebounceNs {
                return
            }
            self.lastSeekUptimeNs = now
            self.dispatchPlayerAction { $0.seek(to: seconds, showOSD: false) }
        }
        let setRate: @convention(block) (Double) -> Void = { [weak self] newRate in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "设置倍速") else { return }
            guard newRate.isFinite else { return }
            self.dispatchPlayerAction { $0.setRate(newRate) }
        }
        let setVolume: @convention(block) (Double) -> Void = { [weak self] newVol in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "设置音量") else { return }
            guard newVol.isFinite else { return }
            self.dispatchPlayerAction { $0.setVolume(newVol) }
        }
        let skip: @convention(block) (Bool) -> Void = { [weak self] forward in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "快进/快退") else { return }
            self.dispatchPlayerAction { $0.skip(forward) }
        }
        let next: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "下一项") else { return }
            self.dispatchPlayerAction { $0.next() }
        }
        let prev: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "上一项") else { return }
            self.dispatchPlayerAction { $0.previous() }
        }
        let snapshot: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "截取画面") else { return }
            self.dispatchPlayerAction { $0.captureSnapshot(copyOnly: false) }
        }
        let toggleABLoop: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "切换 A-B 循环") else { return }
            self.dispatchPlayerAction { $0.toggleABLoop() }
        }
        let selectAudio: @convention(block) (JSValue) -> Void = { [weak self] value in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "切换音轨") else { return }
            let index: Int? = (value.isNull || value.isUndefined) ? nil : {
                let raw = Int(value.toInt32())
                return raw < 0 ? nil : raw
            }()
            self.dispatchPlayerAction { $0.selectAudio(index) }
        }
        let selectSubtitle: @convention(block) (JSValue) -> Void = { [weak self] value in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.control", action: "切换字幕") else { return }
            let id: String? = (value.isNull || value.isUndefined) ? nil : value.toString()
            self.dispatchPlayerAction { player in
                guard let id, !id.isEmpty, id != "off" else {
                    player.selectSubtitle(nil)
                    return
                }
                if let option = player.subtitleOptions.first(where: { $0.id == id }) {
                    player.selectSubtitle(option.source)
                }
            }
        }

        obj.setObject(unsafeBitCast(isPlaying, to: AnyObject.self), forKeyedSubscript: "isPlaying" as NSString)
        obj.setObject(unsafeBitCast(position, to: AnyObject.self), forKeyedSubscript: "position" as NSString)
        obj.setObject(unsafeBitCast(duration, to: AnyObject.self), forKeyedSubscript: "duration" as NSString)
        obj.setObject(unsafeBitCast(rate, to: AnyObject.self), forKeyedSubscript: "rate" as NSString)
        obj.setObject(unsafeBitCast(volume, to: AnyObject.self), forKeyedSubscript: "volume" as NSString)
        obj.setObject(unsafeBitCast(title, to: AnyObject.self), forKeyedSubscript: "title" as NSString)
        obj.setObject(unsafeBitCast(audioTracks, to: AnyObject.self), forKeyedSubscript: "audioTracks" as NSString)
        obj.setObject(unsafeBitCast(subtitleTracks, to: AnyObject.self), forKeyedSubscript: "subtitleTracks" as NSString)
        obj.setObject(unsafeBitCast(playPause, to: AnyObject.self), forKeyedSubscript: "playPause" as NSString)
        obj.setObject(unsafeBitCast(seek, to: AnyObject.self), forKeyedSubscript: "seek" as NSString)
        obj.setObject(unsafeBitCast(setRate, to: AnyObject.self), forKeyedSubscript: "setRate" as NSString)
        obj.setObject(unsafeBitCast(setVolume, to: AnyObject.self), forKeyedSubscript: "setVolume" as NSString)
        obj.setObject(unsafeBitCast(skip, to: AnyObject.self), forKeyedSubscript: "skip" as NSString)
        obj.setObject(unsafeBitCast(next, to: AnyObject.self), forKeyedSubscript: "next" as NSString)
        obj.setObject(unsafeBitCast(prev, to: AnyObject.self), forKeyedSubscript: "prev" as NSString)
        obj.setObject(unsafeBitCast(snapshot, to: AnyObject.self), forKeyedSubscript: "snapshot" as NSString)
        obj.setObject(unsafeBitCast(toggleABLoop, to: AnyObject.self), forKeyedSubscript: "toggleABLoop" as NSString)
        obj.setObject(unsafeBitCast(selectAudio, to: AnyObject.self), forKeyedSubscript: "selectAudio" as NSString)
        obj.setObject(unsafeBitCast(selectSubtitle, to: AnyObject.self), forKeyedSubscript: "selectSubtitle" as NSString)

        return obj
    }

    private func makeEventObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let on: @convention(block) (String, JSValue) -> Void = { [weak self] name, fn in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("playback.read", action: "监听播放事件") else { return }
            guard self.isCallable(fn) else {
                self.log(level: "warn", message: "ff.event.on 忽略非函数回调：\(name)")
                return
            }
            let totalListeners = self.eventListeners.values.reduce(0) { $0 + $1.count }
            guard totalListeners < Self.maxEventListeners else {
                self.log(level: "warn", message: "事件监听器数量已达上限（\(Self.maxEventListeners)），已忽略：\(name)")
                return
            }
            if !Self.supportedEvents.contains(name) {
                self.log(level: "warn", message: "未识别的事件名：\(name)")
            }
            self.eventListeners[name, default: []].append(fn)
        }
        let off: @convention(block) (String) -> Void = { [weak self] name in
            guard let self, !self.isTornDown else { return }
            self.eventListeners.removeValue(forKey: name)
        }

        obj.setObject(unsafeBitCast(on, to: AnyObject.self), forKeyedSubscript: "on" as NSString)
        obj.setObject(unsafeBitCast(off, to: AnyObject.self), forKeyedSubscript: "off" as NSString)
        return obj
    }

    private func makeOSDObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let show: @convention(block) (String, JSValue) -> Void = { [weak self] text, symbolValue in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("ui", action: "显示 OSD 提示") else { return }
            let rawSymbol = (symbolValue.isNull || symbolValue.isUndefined) ? "" : (symbolValue.toString() ?? "")
            let symbol = rawSymbol.isEmpty ? "puzzlepiece.extension" : rawSymbol
            self.dispatchPlayerAction { $0.showOSD(symbol: symbol, text: text) }
        }

        obj.setObject(unsafeBitCast(show, to: AnyObject.self), forKeyedSubscript: "show" as NSString)
        return obj
    }

    private func makeMenuObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let addItem: @convention(block) (String, String, JSValue) -> Void = { [weak self] itemID, title, callback in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("ui", action: "注册菜单项") else { return }
            let cleanItemID = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanItemID.isEmpty else {
                self.log(level: "warn", message: "菜单项 ID 不能为空")
                return
            }
            guard self.isCallable(callback) else {
                self.log(level: "warn", message: "菜单项缺少有效回调函数：\(cleanItemID)")
                return
            }
            let scopedID = "\(self.manifest.id).\(cleanItemID)"
            guard !self.registeredMenuItems.contains(where: { $0.id == scopedID }) else {
                self.log(level: "warn", message: "拒绝重复注册菜单项 ID：\(cleanItemID)")
                return
            }
            guard self.registeredMenuItems.count < Self.maxMenuItems else {
                self.log(level: "warn", message: "菜单项数量已达上限（\(Self.maxMenuItems)），已忽略：\(cleanItemID)")
                return
            }

            self.menuCallbacks[scopedID] = callback
            self.registeredMenuItems.append(
                PluginMenuItem(id: scopedID, pluginID: self.manifest.id, title: title)
            )
            let items = self.registeredMenuItems
            let pluginID = self.manifest.id
            Task { @MainActor [weak manager = self.manager] in
                manager?.updateMenuItems(for: pluginID, items: items)
            }
        }

        let clearItems: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("ui", action: "清空菜单项") else { return }
            self.menuCallbacks.removeAll()
            self.registeredMenuItems.removeAll()
            let pluginID = self.manifest.id
            Task { @MainActor [weak manager = self.manager] in
                manager?.updateMenuItems(for: pluginID, items: [])
            }
        }

        obj.setObject(unsafeBitCast(addItem, to: AnyObject.self), forKeyedSubscript: "addItem" as NSString)
        obj.setObject(unsafeBitCast(clearItems, to: AnyObject.self), forKeyedSubscript: "clearItems" as NSString)
        return obj
    }

    private func makePreferencesObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }
        let prefix = "FreeFusePluginPrefs.\(manifest.id)."

        let get: @convention(block) (String) -> JSValue? = { [weak self] key in
            guard let self, !self.isTornDown, !self.isStoppedAtomically(), let currentCtx = self.context else { return nil }
            guard self.requirePermission("preferences", action: "读取偏好设置") else {
                return JSValue(undefinedIn: currentCtx)
            }
            guard let value = UserDefaults.standard.object(forKey: prefix + key) else {
                return JSValue(undefinedIn: currentCtx)
            }
            return JSValue(object: value, in: currentCtx)
        }

        let set: @convention(block) (String, JSValue) -> Void = { [weak self] key, value in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("preferences", action: "写入偏好设置") else { return }
            if value.isNull || value.isUndefined {
                UserDefaults.standard.removeObject(forKey: prefix + key)
                return
            }
            if let object = value.toObject(), PropertyListSerialization.propertyList(object, isValidFor: .binary) {
                UserDefaults.standard.set(object, forKey: prefix + key)
            } else {
                self.log(level: "warn", message: "偏好设置值类型不支持持久化：\(key)")
            }
        }

        obj.setObject(unsafeBitCast(get, to: AnyObject.self), forKeyedSubscript: "get" as NSString)
        obj.setObject(unsafeBitCast(set, to: AnyObject.self), forKeyedSubscript: "set" as NSString)
        return obj
    }

    private func makeHTTPObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let get: @convention(block) (String, JSValue) -> Void = { [weak self] urlString, callback in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("network", action: "发起 GET 请求") else { return }
            self.performHTTP(method: "GET", urlString: urlString, body: nil, callback: callback)
        }

        let post: @convention(block) (String, JSValue, JSValue) -> Void = { [weak self] urlString, body, callback in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
            guard self.requirePermission("network", action: "发起 POST 请求") else { return }
            let bodyString = (body.isNull || body.isUndefined) ? nil : body.toString()
            self.performHTTP(method: "POST", urlString: urlString, body: bodyString, callback: callback)
        }

        obj.setObject(unsafeBitCast(get, to: AnyObject.self), forKeyedSubscript: "get" as NSString)
        obj.setObject(unsafeBitCast(post, to: AnyObject.self), forKeyedSubscript: "post" as NSString)
        return obj
    }

    private func makeConsoleObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let logFn: @convention(block) () -> Void = { [weak self] in
            self?.handleConsoleCall(level: "log")
        }
        let warnFn: @convention(block) () -> Void = { [weak self] in
            self?.handleConsoleCall(level: "warn")
        }
        let errorFn: @convention(block) () -> Void = { [weak self] in
            self?.handleConsoleCall(level: "error")
        }

        obj.setObject(unsafeBitCast(logFn, to: AnyObject.self), forKeyedSubscript: "log" as NSString)
        obj.setObject(unsafeBitCast(warnFn, to: AnyObject.self), forKeyedSubscript: "warn" as NSString)
        obj.setObject(unsafeBitCast(errorFn, to: AnyObject.self), forKeyedSubscript: "error" as NSString)
        return obj
    }

    // MARK: - Timers (Dedicated to jsQueue)

    private func injectTimers(into ctx: JSContext) {
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, ms in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return 0 }
            guard self.isCallable(fn) else { return 0 }
            guard self.timeouts.count + self.intervals.count < Self.maxTimers else {
                self.log(level: "warn", message: "定时器数量已达上限（\(Self.maxTimers)）")
                return 0
            }

            let id = self.nextTimerID
            self.nextTimerID += 1
            let delay = ms.isFinite ? max(0, ms) / 1000.0 : 0
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return }
                self.timeouts.removeValue(forKey: id)
                self.withWatchdog(operation: "setTimeout:\(id)") {
                    _ = fn.call(withArguments: [])
                }
            }
            self.timeouts[id] = work
            self.jsQueue.asyncAfter(deadline: .now() + delay, execute: work)
            return id
        }

        let clearTimeoutBlock: @convention(block) (Int) -> Void = { [weak self] id in
            guard let self, !self.isTornDown else { return }
            self.timeouts.removeValue(forKey: id)?.cancel()
        }

        let setIntervalBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, ms in
            guard let self, !self.isTornDown, !self.isStoppedAtomically() else { return 0 }
            guard self.isCallable(fn) else { return 0 }
            guard self.timeouts.count + self.intervals.count < Self.maxTimers else {
                self.log(level: "warn", message: "定时器数量已达上限（\(Self.maxTimers)）")
                return 0
            }

            let id = self.nextTimerID
            self.nextTimerID += 1
            let interval = ms.isFinite ? max(0.01, ms / 1000.0) : 0.01
            let timer = DispatchSource.makeTimerSource(queue: self.jsQueue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                guard let self, !self.isTornDown, !self.isStoppedAtomically() else {
                    self?.intervals.removeValue(forKey: id)?.cancel()
                    return
                }
                self.withWatchdog(operation: "setInterval:\(id)") {
                    _ = fn.call(withArguments: [])
                }
            }
            self.intervals[id] = timer
            timer.resume()
            return id
        }

        let clearIntervalBlock: @convention(block) (Int) -> Void = { [weak self] id in
            guard let self, !self.isTornDown else { return }
            self.intervals.removeValue(forKey: id)?.cancel()
        }

        ctx.setObject(unsafeBitCast(setTimeoutBlock, to: AnyObject.self), forKeyedSubscript: "setTimeout" as NSString)
        ctx.setObject(unsafeBitCast(clearTimeoutBlock, to: AnyObject.self), forKeyedSubscript: "clearTimeout" as NSString)
        ctx.setObject(unsafeBitCast(setIntervalBlock, to: AnyObject.self), forKeyedSubscript: "setInterval" as NSString)
        ctx.setObject(unsafeBitCast(clearIntervalBlock, to: AnyObject.self), forKeyedSubscript: "clearInterval" as NSString)
    }

    // MARK: - Helpers

    private func isCallable(_ value: JSValue) -> Bool {
        guard !value.isNull, !value.isUndefined else { return false }
        return isFunctionHelper?.call(withArguments: [value])?.toBool() == true
    }

    private func requirePermission(_ permission: String, action: String) -> Bool {
        if hasPermission(permission) {
            return true
        }
        log(level: "warn", message: "缺少 \(permission) 权限，无法\(action)")
        return false
    }

    private func dispatchPlayerAction(_ action: @escaping @MainActor (PlayerController) -> Void) {
        Task { @MainActor [weak manager = self.manager] in
            guard let player = manager?.activePlayer else { return }
            action(player)
        }
    }

    private func handleConsoleCall(level: String) {
        guard !isTornDown, !isStoppedAtomically() else { return }
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        let message = args.map { $0.toString() ?? "undefined" }.joined(separator: " ")
        log(level: level, message: message)
    }

    private func log(level: String, message: String) {
        let pluginID = manifest.id
        Task { @MainActor [weak manager = self.manager] in
            manager?.appendLog(pluginID: pluginID, level: level, message: message)
        }
    }

    static func isStrictlyContained(_ childURL: URL, inside parentURL: URL) -> Bool {
        let resolvedParent = parentURL.resolvingSymlinksInPath().standardizedFileURL
        let resolvedChild = childURL.resolvingSymlinksInPath().standardizedFileURL
        let parentPath = resolvedParent.path.hasSuffix("/") ? resolvedParent.path : resolvedParent.path + "/"
        return resolvedChild.path.hasPrefix(parentPath)
    }

    // MARK: - Hardened HTTP (HTTPS-only, SSRF DNS Guard, Redirect & Quota Isolation)

    private func configureHTTPSessionIfNeeded() {
        guard hasPermission("network"), httpSession == nil else { return }
        let delegate = HTTPDelegate()
        let delegateQueue = OperationQueue()
        delegateQueue.name = "freefuse.plugin.\(manifest.id).http-delegate"
        delegateQueue.maxConcurrentOperationCount = 1

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = Self.requestTimeoutSeconds
        config.timeoutIntervalForResource = Self.requestTimeoutSeconds

        self.httpDelegate = delegate
        self.httpSession = URLSession(configuration: config, delegate: delegate, delegateQueue: delegateQueue)
    }

    private func performHTTP(method: String, urlString: String, body: String?, callback: JSValue) {
        guard !isTornDown, !isStoppedAtomically() else { return }
        let hasCallback = isCallable(callback)

        let invokeImmediateError: (String) -> Void = { [weak self] message in
            guard let self, hasCallback, !self.isTornDown, !self.isStoppedAtomically() else { return }
            _ = callback.call(withArguments: [[
                "ok": false,
                "status": 0,
                "body": "",
                "error": message
            ]])
        }

        guard let url = URL(string: urlString),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            invokeImmediateError("仅支持有效的 HTTPS URL")
            return
        }

        let bodyData: Data?
        if let body {
            let data = Data(body.utf8)
            guard data.count <= Self.maxRequestBodyBytes else {
                invokeImmediateError("请求体超过 64 KB 限制")
                return
            }
            bodyData = data
        } else {
            bodyData = nil
        }

        guard let session = httpSession, let delegate = httpDelegate else {
            invokeImmediateError("网络会话未初始化")
            return
        }

        guard delegate.activeRequestCount < Self.maxConcurrentRequests else {
            invokeImmediateError("并发网络请求已达上限（最多 \(Self.maxConcurrentRequests) 个）")
            return
        }

        let callbackID: Int?
        if hasCallback {
            let id = nextHTTPCallbackID
            nextHTTPCallbackID += 1
            httpCallbacks[id] = callback
            callbackID = id
        } else {
            callbackID = nil
        }

        httpResolveQueue.async { [weak self] in
            guard let self else { return }
            if let rejection = SSRFGuard.validateURL(url) {
                self.log(level: "warn", message: "已拦截不安全的网络请求目标：\(host)（\(rejection)）")
                self.deliverHTTPResult(
                    callbackID: callbackID,
                    ok: false,
                    status: 0,
                    body: "",
                    error: "禁止访问本地、内网或不可信目标地址"
                )
                return
            }

            guard !self.isStoppedAtomically() else {
                self.deliverHTTPResult(callbackID: callbackID, ok: false, status: 0, body: "", error: "插件已停用")
                return
            }

            var request = URLRequest(url: url, timeoutInterval: Self.requestTimeoutSeconds)
            request.httpMethod = method
            if let bodyData {
                request.httpBody = bodyData
                request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            }

            let started = delegate.startDataTask(
                session: session,
                request: request
            ) { [weak self] ok, status, responseBody, errorMessage in
                self?.deliverHTTPResult(
                    callbackID: callbackID,
                    ok: ok,
                    status: status,
                    body: responseBody,
                    error: errorMessage
                )
            }

            if !started {
                self.deliverHTTPResult(
                    callbackID: callbackID,
                    ok: false,
                    status: 0,
                    body: "",
                    error: "并发网络请求已达上限（最多 \(Self.maxConcurrentRequests) 个）"
                )
            }
        }
    }

    private func deliverHTTPResult(
        callbackID: Int?,
        ok: Bool,
        status: Int,
        body: String,
        error: String?
    ) {
        jsQueue.async { [weak self] in
            guard let self else { return }
            guard let callbackID, let callback = self.httpCallbacks.removeValue(forKey: callbackID) else { return }
            guard !self.isTornDown, !self.isStoppedAtomically() else { return }

            var result: [String: Any] = [
                "ok": ok,
                "status": status,
                "body": body
            ]
            if let error {
                result["error"] = error
            }
            self.withWatchdog(operation: "httpCallback:\(callbackID)") {
                _ = callback.call(withArguments: [result])
            }
        }
    }
}

// MARK: - SSRF DNS & IP Range Guard

private enum SSRFGuard {
    static func validateURL(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https" else {
            return "仅允许 HTTPS 协议"
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return "缺少目标主机"
        }
        if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".local.") {
            return "禁止访问本地域名"
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var res: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &res)
        defer {
            if let res {
                freeaddrinfo(res)
            }
        }
        guard status == 0, let first = res else {
            return "域名解析失败"
        }

        var cursor: UnsafeMutablePointer<addrinfo>? = first
        var sawAddress = false
        while let info = cursor {
            sawAddress = true
            if let addr = info.pointee.ai_addr {
                switch Int32(info.pointee.ai_family) {
                case AF_INET:
                    let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    let ipv4 = UInt32(bigEndian: sin.sin_addr.s_addr)
                    if isBlockedIPv4(ipv4) {
                        return "目标解析到受限 IPv4 地址"
                    }
                case AF_INET6:
                    let sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                    if isBlockedIPv6(sin6.sin6_addr) {
                        return "目标解析到受限 IPv6 地址"
                    }
                default:
                    return "不支持的网络地址族"
                }
            }
            cursor = info.pointee.ai_next
        }

        return sawAddress ? nil : "未解析到有效网络地址"
    }

    private static func isBlockedIPv4(_ ip: UInt32) -> Bool {
        // 0.0.0.0/8 ("this" network, includes 0.0.0.0)
        if (ip & 0xFF00_0000) == 0x0000_0000 { return true }
        // 10.0.0.0/8 (RFC1918)
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return true }
        // 100.64.0.0/10 (CGNAT)
        if (ip & 0xFFC0_0000) == 0x6440_0000 { return true }
        // 127.0.0.0/8 (Loopback)
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return true }
        // 169.254.0.0/16 (Link-local)
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return true }
        // 172.16.0.0/12 (RFC1918)
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return true }
        // 192.168.0.0/16 (RFC1918)
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return true }
        // 224.0.0.0/4 (Multicast) & 240.0.0.0/4 (Reserved / Broadcast)
        if (ip & 0xE000_0000) == 0xE000_0000 { return true }
        return false
    }

    private static func isBlockedIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        let bytes = withUnsafeBytes(of: &copy) { Array($0) }
        guard bytes.count == 16 else { return true }

        // :: (unspecified) & ::1 (loopback)
        let isFirst15Zero = bytes[0..<15].allSatisfy { $0 == 0 }
        if isFirst15Zero && (bytes[15] == 0 || bytes[15] == 1) {
            return true
        }

        // ::ffff:0:0/96 (IPv4-mapped IPv6)
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isBlockedIPv4(ipv4)
        }

        // fc00::/7 (ULA)
        if (bytes[0] & 0xFE) == 0xFC { return true }
        // fe80::/10 (Link-local)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        // ff00::/8 (Multicast)
        if bytes[0] == 0xFF { return true }

        return false
    }
}

// MARK: - Per-Runtime URLSession Delegate

private final class HTTPDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct TaskState {
        var receivedData = Data()
        var redirectCount = 0
        var rejectionReason: String?
        let completion: @Sendable (Bool, Int, String, String?) -> Void
    }

    private let lock = NSLock()
    private var tasks: [Int: TaskState] = [:]

    var activeRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return tasks.count
    }

    func startDataTask(
        session: URLSession,
        request: URLRequest,
        completion: @escaping @Sendable (Bool, Int, String, String?) -> Void
    ) -> Bool {
        lock.lock()
        guard tasks.count < PluginRuntime.maxConcurrentRequests else {
            lock.unlock()
            return false
        }
        let task = session.dataTask(with: request)
        tasks[task.taskIdentifier] = TaskState(completion: completion)
        lock.unlock()
        task.resume()
        return true
    }

    func cancelAll() {
        lock.lock()
        let pending = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for state in pending {
            state.completion(false, 0, "", "请求已取消")
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        guard var state = tasks[task.taskIdentifier] else {
            lock.unlock()
            completionHandler(nil)
            return
        }
        state.redirectCount += 1
        let redirectCount = state.redirectCount
        tasks[task.taskIdentifier] = state
        lock.unlock()

        if redirectCount > PluginRuntime.maxRedirectHops {
            setRejectionReason("重定向次数超过上限（最多 \(PluginRuntime.maxRedirectHops) 次）", for: task.taskIdentifier)
            completionHandler(nil)
            return
        }

        guard request.url?.scheme?.lowercased() == "https" else {
            setRejectionReason("禁止从 HTTPS 降级重定向到非 HTTPS 地址", for: task.taskIdentifier)
            completionHandler(nil)
            return
        }

        if let ssrfReason = SSRFGuard.validateURL(request.url) {
            setRejectionReason("重定向目标被拦截：\(ssrfReason)", for: task.taskIdentifier)
            completionHandler(nil)
            return
        }

        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if response.expectedContentLength > Int64(PluginRuntime.maxResponseBodyBytes) {
            setRejectionReason("响应体超过 1 MB 限制", for: dataTask.taskIdentifier)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard var state = tasks[dataTask.taskIdentifier] else {
            lock.unlock()
            return
        }
        if state.receivedData.count + data.count > PluginRuntime.maxResponseBodyBytes {
            state.receivedData.removeAll(keepingCapacity: false)
            state.rejectionReason = "响应体超过 1 MB 限制"
            tasks[dataTask.taskIdentifier] = state
            lock.unlock()
            dataTask.cancel()
            return
        }
        state.receivedData.append(data)
        tasks[dataTask.taskIdentifier] = state
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard let state = tasks.removeValue(forKey: task.taskIdentifier) else {
            lock.unlock()
            return
        }
        lock.unlock()

        let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let bodyText = String(data: state.receivedData, encoding: .utf8) ?? ""
        let errMsg = state.rejectionReason ?? error?.localizedDescription
        let ok = (error == nil && state.rejectionReason == nil && (200..<300).contains(status))
        state.completion(ok, status, bodyText, errMsg)
    }

    private func setRejectionReason(_ reason: String, for taskID: Int) {
        lock.lock()
        if var state = tasks[taskID] {
            state.rejectionReason = reason
            tasks[taskID] = state
        }
        lock.unlock()
    }
}
