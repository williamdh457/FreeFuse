import Foundation
import JavaScriptCore

enum PluginRuntimeError: LocalizedError {
    case entryNotFound(String)
    case entryUnreadable(String)
    case contextUnavailable
    case scriptException(String)

    var errorDescription: String? {
        switch self {
        case .entryNotFound(let entry):
            return "找不到入口脚本：\(entry)"
        case .entryUnreadable(let entry):
            return "无法读取入口脚本：\(entry)"
        case .contextUnavailable:
            return "无法初始化 JavaScript 运行环境"
        case .scriptException(let message):
            return "脚本执行出错：\(message)"
        }
    }
}

/// 单个插件的独立 JavaScriptCore 沙盒运行时。
@MainActor
final class PluginRuntime {
    let manifest: PluginManifest
    let directory: URL

    private weak var manager: PluginManager?
    private var virtualMachine: JSVirtualMachine?
    private var context: JSContext?
    private var eventListeners: [String: [JSValue]] = [:]
    private var menuCallbacks: [String: JSValue] = [:]
    private(set) var registeredMenuItems: [PluginMenuItem] = []
    private var timeouts: [Int: DispatchWorkItem] = [:]
    private var intervals: [Int: Timer] = [:]
    private var nextTimerID = 1
    private var isTornDown = false
    private var lastException: String?

    private static let supportedEvents: Set<String> = [
        "fileLoaded", "timeUpdate", "play", "pause", "seek", "ended", "trackChanged"
    ]

    private static let blockedHosts: Set<String> = [
        "localhost", "127.0.0.1", "::1", "[::1]", "0.0.0.0"
    ]

    init(manifest: PluginManifest, directory: URL, manager: PluginManager) {
        self.manifest = manifest
        self.directory = directory
        self.manager = manager
    }

    func start() throws {
        guard !isTornDown else { return }

        let entryURL = directory.appendingPathComponent(manifest.entry)
        guard FileManager.default.fileExists(atPath: entryURL.path) else {
            throw PluginRuntimeError.entryNotFound(manifest.entry)
        }
        guard let script = try? String(contentsOf: entryURL, encoding: .utf8) else {
            throw PluginRuntimeError.entryUnreadable(manifest.entry)
        }

        let vm = JSVirtualMachine()
        guard let ctx = JSContext(virtualMachine: vm) else {
            throw PluginRuntimeError.contextUnavailable
        }
        self.virtualMachine = vm
        self.context = ctx

        ctx.exceptionHandler = { [weak self] _, exception in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                let msg = exception?.toString() ?? "未知脚本错误"
                self.lastException = msg
                self.log(level: "error", message: msg)
            }
        }

        injectTimers(into: ctx)
        injectFreeFuseAPI(into: ctx)

        lastException = nil
        ctx.evaluateScript(script, withSourceURL: entryURL)
        if let err = lastException {
            throw PluginRuntimeError.scriptException(err)
        }
    }

    func dispatchEvent(_ name: String, payload: [String: Any]) {
        guard !isTornDown, let listeners = eventListeners[name], !listeners.isEmpty else { return }
        for fn in listeners {
            guard !isTornDown else { break }
            _ = fn.call(withArguments: [payload])
        }
    }

    func invokeMenuItem(id: String) {
        guard !isTornDown, let callback = menuCallbacks[id] else { return }
        _ = callback.call(withArguments: [])
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true

        for work in timeouts.values { work.cancel() }
        timeouts.removeAll()

        for timer in intervals.values { timer.invalidate() }
        intervals.removeAll()

        eventListeners.removeAll()
        menuCallbacks.removeAll()
        registeredMenuItems.removeAll()

        context?.exceptionHandler = nil
        context = nil
        virtualMachine = nil
    }

    // MARK: - API Injection

    private func injectFreeFuseAPI(into ctx: JSContext) {
        guard let ff = JSValue(newObjectIn: ctx) else { return }

        ff.setObject(makeCoreObject(in: ctx), forKeyedSubscript: "core" as NSString)
        ff.setObject(makeEventObject(in: ctx), forKeyedSubscript: "event" as NSString)
        ff.setObject(makeOSDObject(in: ctx), forKeyedSubscript: "osd" as NSString)
        ff.setObject(makeMenuObject(in: ctx), forKeyedSubscript: "menu" as NSString)
        ff.setObject(makePreferencesObject(in: ctx), forKeyedSubscript: "preferences" as NSString)
        ff.setObject(makeConsoleObject(in: ctx), forKeyedSubscript: "console" as NSString)

        if manifest.hasPermission("network") {
            ff.setObject(makeHTTPObject(in: ctx), forKeyedSubscript: "http" as NSString)
        }

        ctx.setObject(ff, forKeyedSubscript: "ff" as NSString)
    }

    private func makeCoreObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }
        let allowControl = manifest.hasPermission("playback")

        let isPlaying: @convention(block) () -> Bool = { [weak self] in
            MainActor.assumeIsolated { self?.manager?.activePlayer?.isPlaying ?? false }
        }
        let position: @convention(block) () -> Double = { [weak self] in
            MainActor.assumeIsolated { self?.manager?.activePlayer?.position ?? 0 }
        }
        let duration: @convention(block) () -> Double = { [weak self] in
            MainActor.assumeIsolated { self?.manager?.activePlayer?.duration ?? 0 }
        }
        let rate: @convention(block) () -> Double = { [weak self] in
            MainActor.assumeIsolated { self?.manager?.activePlayer?.rate ?? 1 }
        }
        let volume: @convention(block) () -> Double = { [weak self] in
            MainActor.assumeIsolated { self?.manager?.activePlayer?.volume ?? 1 }
        }
        let title: @convention(block) () -> String = { [weak self] in
            MainActor.assumeIsolated { self?.manager?.activePlayer?.title ?? "" }
        }
        let audioTracks: @convention(block) () -> [[String: Any]] = { [weak self] in
            MainActor.assumeIsolated {
                guard let player = self?.manager?.activePlayer else { return [] }
                return player.audioOptions.map { opt in
                    var dict: [String: Any] = ["id": opt.id, "title": opt.title, "detail": opt.detail]
                    if let idx = opt.audioIndex { dict["index"] = idx }
                    return dict
                }
            }
        }
        let subtitleTracks: @convention(block) () -> [[String: Any]] = { [weak self] in
            MainActor.assumeIsolated {
                guard let player = self?.manager?.activePlayer else { return [] }
                return player.subtitleOptions.map { opt in
                    ["id": opt.id, "title": opt.title, "detail": opt.detail]
                }
            }
        }

        let playPause: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.togglePlay()
            }
        }
        let seek: @convention(block) (Double) -> Void = { [weak self] seconds in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.seek(to: seconds, showOSD: false)
            }
        }
        let setRate: @convention(block) (Double) -> Void = { [weak self] newRate in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.setRate(newRate)
            }
        }
        let setVolume: @convention(block) (Double) -> Void = { [weak self] newVol in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.setVolume(newVol)
            }
        }
        let skip: @convention(block) (Bool) -> Void = { [weak self] forward in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.skip(forward)
            }
        }
        let next: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.next()
            }
        }
        let prev: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.previous()
            }
        }
        let snapshot: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.captureSnapshot(copyOnly: false)
            }
        }
        let toggleABLoop: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                self.manager?.activePlayer?.toggleABLoop()
            }
        }
        let selectAudio: @convention(block) (JSValue) -> Void = { [weak self] value in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                guard let player = self.manager?.activePlayer else { return }
                if value.isNull || value.isUndefined {
                    player.selectAudio(nil)
                } else {
                    let index = Int(value.toInt32())
                    player.selectAudio(index < 0 ? nil : index)
                }
            }
        }
        let selectSubtitle: @convention(block) (JSValue) -> Void = { [weak self] value in
            MainActor.assumeIsolated {
                guard let self, self.checkPlaybackPermission(allowControl) else { return }
                guard let player = self.manager?.activePlayer else { return }
                if value.isNull || value.isUndefined {
                    player.selectSubtitle(nil)
                } else {
                    let id = value.toString() ?? ""
                    if id.isEmpty || id == "off" {
                        player.selectSubtitle(nil)
                    } else if let option = player.subtitleOptions.first(where: { $0.id == id }) {
                        player.selectSubtitle(option.source)
                    }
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
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                guard !fn.isNull, !fn.isUndefined else { return }
                if !Self.supportedEvents.contains(name) {
                    self.log(level: "warn", message: "未识别的事件名：\(name)")
                }
                self.eventListeners[name, default: []].append(fn)
            }
        }
        let off: @convention(block) (String) -> Void = { [weak self] name in
            MainActor.assumeIsolated {
                self?.eventListeners.removeValue(forKey: name)
            }
        }

        obj.setObject(unsafeBitCast(on, to: AnyObject.self), forKeyedSubscript: "on" as NSString)
        obj.setObject(unsafeBitCast(off, to: AnyObject.self), forKeyedSubscript: "off" as NSString)
        return obj
    }

    private func makeOSDObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }
        let allowed = manifest.hasPermission("osd")

        let show: @convention(block) (String, JSValue) -> Void = { [weak self] text, symbolValue in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                guard allowed else {
                    self.log(level: "warn", message: "缺少 osd 权限，无法显示提示")
                    return
                }
                let rawSymbol = (symbolValue.isNull || symbolValue.isUndefined) ? "" : (symbolValue.toString() ?? "")
                let symbol = rawSymbol.isEmpty ? "puzzlepiece.extension" : rawSymbol
                self.manager?.activePlayer?.showOSD(symbol: symbol, text: text)
            }
        }

        obj.setObject(unsafeBitCast(show, to: AnyObject.self), forKeyedSubscript: "show" as NSString)
        return obj
    }

    private func makeMenuObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }
        let allowed = manifest.hasPermission("menu")

        let addItem: @convention(block) (String, String, JSValue) -> Void = { [weak self] itemID, title, callback in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                guard allowed else {
                    self.log(level: "warn", message: "缺少 menu 权限，无法注册菜单项")
                    return
                }
                let scopedID = "\(self.manifest.id).\(itemID)"
                if !callback.isNull, !callback.isUndefined {
                    self.menuCallbacks[scopedID] = callback
                }
                if let existingIndex = self.registeredMenuItems.firstIndex(where: { $0.id == scopedID }) {
                    self.registeredMenuItems[existingIndex] = PluginMenuItem(
                        id: scopedID,
                        pluginID: self.manifest.id,
                        title: title
                    )
                } else {
                    self.registeredMenuItems.append(
                        PluginMenuItem(id: scopedID, pluginID: self.manifest.id, title: title)
                    )
                }
                self.manager?.rebuildMenuItems()
            }
        }

        let clearItems: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                guard allowed else { return }
                self.menuCallbacks.removeAll()
                self.registeredMenuItems.removeAll()
                self.manager?.rebuildMenuItems()
            }
        }

        obj.setObject(unsafeBitCast(addItem, to: AnyObject.self), forKeyedSubscript: "addItem" as NSString)
        obj.setObject(unsafeBitCast(clearItems, to: AnyObject.self), forKeyedSubscript: "clearItems" as NSString)
        return obj
    }

    private func makePreferencesObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }
        let allowed = manifest.hasPermission("preferences")
        let prefix = "FreeFusePluginPrefs.\(manifest.id)."

        let get: @convention(block) (String) -> JSValue? = { [weak self] key in
            MainActor.assumeIsolated {
                guard let self, let currentCtx = self.context else { return nil }
                guard allowed else {
                    self.log(level: "warn", message: "缺少 preferences 权限，无法读取偏好设置")
                    return JSValue(undefinedIn: currentCtx)
                }
                guard let value = UserDefaults.standard.object(forKey: prefix + key) else {
                    return JSValue(undefinedIn: currentCtx)
                }
                return JSValue(object: value, in: currentCtx)
            }
        }

        let set: @convention(block) (String, JSValue) -> Void = { [weak self] key, value in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown else { return }
                guard allowed else {
                    self.log(level: "warn", message: "缺少 preferences 权限，无法写入偏好设置")
                    return
                }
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
        }

        obj.setObject(unsafeBitCast(get, to: AnyObject.self), forKeyedSubscript: "get" as NSString)
        obj.setObject(unsafeBitCast(set, to: AnyObject.self), forKeyedSubscript: "set" as NSString)
        return obj
    }

    private func makeHTTPObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let get: @convention(block) (String, JSValue) -> Void = { [weak self] urlString, callback in
            MainActor.assumeIsolated {
                self?.performHTTP(method: "GET", urlString: urlString, body: nil, callback: callback)
            }
        }

        let post: @convention(block) (String, JSValue, JSValue) -> Void = { [weak self] urlString, body, callback in
            MainActor.assumeIsolated {
                let bodyString = (body.isNull || body.isUndefined) ? nil : body.toString()
                self?.performHTTP(method: "POST", urlString: urlString, body: bodyString, callback: callback)
            }
        }

        obj.setObject(unsafeBitCast(get, to: AnyObject.self), forKeyedSubscript: "get" as NSString)
        obj.setObject(unsafeBitCast(post, to: AnyObject.self), forKeyedSubscript: "post" as NSString)
        return obj
    }

    private func makeConsoleObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let logFn: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleConsoleCall(level: "log")
            }
        }
        let warnFn: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleConsoleCall(level: "warn")
            }
        }
        let errorFn: @convention(block) () -> Void = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleConsoleCall(level: "error")
            }
        }

        obj.setObject(unsafeBitCast(logFn, to: AnyObject.self), forKeyedSubscript: "log" as NSString)
        obj.setObject(unsafeBitCast(warnFn, to: AnyObject.self), forKeyedSubscript: "warn" as NSString)
        obj.setObject(unsafeBitCast(errorFn, to: AnyObject.self), forKeyedSubscript: "error" as NSString)
        return obj
    }

    // MARK: - Timers

    private func injectTimers(into ctx: JSContext) {
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, ms in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown, !fn.isNull, !fn.isUndefined else { return 0 }
                let id = self.nextTimerID
                self.nextTimerID += 1
                let delay = max(0, ms) / 1000.0
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.isTornDown else { return }
                    self.timeouts.removeValue(forKey: id)
                    _ = fn.call(withArguments: [])
                }
                self.timeouts[id] = work
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                return id
            }
        }

        let clearTimeoutBlock: @convention(block) (Int) -> Void = { [weak self] id in
            MainActor.assumeIsolated {
                self?.timeouts.removeValue(forKey: id)?.cancel()
            }
        }

        let setIntervalBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, ms in
            MainActor.assumeIsolated {
                guard let self, !self.isTornDown, !fn.isNull, !fn.isUndefined else { return 0 }
                let id = self.nextTimerID
                self.nextTimerID += 1
                let interval = max(0.01, ms / 1000.0)
                let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] t in
                    MainActor.assumeIsolated {
                        guard let self, !self.isTornDown else {
                            t.invalidate()
                            return
                        }
                        _ = fn.call(withArguments: [])
                    }
                }
                self.intervals[id] = timer
                return id
            }
        }

        let clearIntervalBlock: @convention(block) (Int) -> Void = { [weak self] id in
            MainActor.assumeIsolated {
                self?.intervals.removeValue(forKey: id)?.invalidate()
            }
        }

        ctx.setObject(unsafeBitCast(setTimeoutBlock, to: AnyObject.self), forKeyedSubscript: "setTimeout" as NSString)
        ctx.setObject(unsafeBitCast(clearTimeoutBlock, to: AnyObject.self), forKeyedSubscript: "clearTimeout" as NSString)
        ctx.setObject(unsafeBitCast(setIntervalBlock, to: AnyObject.self), forKeyedSubscript: "setInterval" as NSString)
        ctx.setObject(unsafeBitCast(clearIntervalBlock, to: AnyObject.self), forKeyedSubscript: "clearInterval" as NSString)
    }

    // MARK: - Helpers

    private func checkPlaybackPermission(_ allowed: Bool) -> Bool {
        if !allowed {
            log(level: "warn", message: "缺少 playback 权限，无法执行播放控制")
        }
        return allowed
    }

    private func handleConsoleCall(level: String) {
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        let message = args.map { $0.toString() ?? "undefined" }.joined(separator: " ")
        log(level: level, message: message)
    }

    private func log(level: String, message: String) {
        manager?.appendLog(pluginID: manifest.id, level: level, message: message)
    }

    private func performHTTP(method: String, urlString: String, body: String?, callback: JSValue) {
        guard !isTornDown else { return }

        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            invokeHTTPCallback(callback, result: ["ok": false, "status": 0, "body": "", "error": "无效的 HTTP URL"])
            return
        }

        if Self.blockedHosts.contains(host) || host.hasSuffix(".local") {
            log(level: "warn", message: "已拦截不安全的网络请求目标：\(host)")
            invokeHTTPCallback(callback, result: ["ok": false, "status": 0, "body": "", "error": "禁止访问本地或内网地址"])
            return
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        if let body {
            request.httpBody = body.data(using: .utf8)
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config)

        session.dataTask(with: request) { [weak self] data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let bodyText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let errMsg = error?.localizedDescription
            session.finishTasksAndInvalidate()

            Task { @MainActor [weak self] in
                guard let self, !self.isTornDown else { return }
                var result: [String: Any] = [
                    "ok": error == nil && (200..<300).contains(status),
                    "status": status,
                    "body": bodyText
                ]
                if let errMsg { result["error"] = errMsg }
                self.invokeHTTPCallback(callback, result: result)
            }
        }.resume()
    }

    private func invokeHTTPCallback(_ callback: JSValue, result: [String: Any]) {
        guard !isTornDown, !callback.isNull, !callback.isUndefined else { return }
        _ = callback.call(withArguments: [result])
    }
}
