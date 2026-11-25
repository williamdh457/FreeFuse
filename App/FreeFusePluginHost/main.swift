import Darwin
import Foundation
import JavaScriptCore

/// 独立可强杀 JS 插件沙盒进程（`FreeFusePluginHost`）。
/// - 绝不读取磁盘脚本：只执行宿主通过 stdin JSON 传入的已校验脚本字节。
/// - 内设 `setrlimit` 资源与内存限制。
/// - 所有网络请求通过 `PinnedHTTPSClient`（DNS-Pinned `NWConnection` HTTPS）。
/// - 宿主可通过 `terminate()` + `SIGKILL` 在 <=600ms 内无条件强杀死循环或恶意脚本。
private final class PluginHostProcess: @unchecked Sendable {
    private let jsQueue = DispatchQueue(label: "freefuse.pluginhost.js", qos: .userInitiated)
    private let writeLock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // 仅在 jsQueue 上访问
    private var pluginID: String = ""
    private var instanceID: String = ""
    private var approvedPermissions: Set<String> = []
    private var virtualMachine: JSVirtualMachine?
    private var context: JSContext?
    private var isFunctionHelper: JSValue?
    private var eventListeners: [String: [JSValue]] = [:]
    private var menuCallbacks: [String: JSValue] = [:]
    private var registeredMenuItems: [PluginIPCMenuItem] = []
    private var timeouts: [Int: DispatchWorkItem] = [:]
    private var intervals: [Int: DispatchSourceTimer] = [:]
    private var httpCallbacks: [Int: JSValue] = [:]
    private var preferencesCache: [String: PluginIPCValue] = [:]
    private var nextTimerID = 1
    private var nextHTTPCallbackID = 1
    private var isShutDown = false
    private var lastException: String?

    private var playerSnapshot = PluginIPCPlayerSnapshot()
    private var activeSessionID: UUID?
    private var activePlaybackEpoch: UUID?
    private var activeWindowID: Int?
    private var eventRecursionDepth = 0
    private var lastSeekUptimeNs: UInt64 = 0

    // 由 writeLock 保护的 Helper 端发送前令牌桶限流（防止单次回调刷屏淹没宿主主线程）
    private var controlBucket = PluginIPCTokenBucket(
        capacity: PluginIPCLimits.controlIPCMaxBurst,
        refillPerSecond: PluginIPCLimits.controlIPCRefillPerSecond
    )
    private var logBucket = PluginIPCTokenBucket(
        capacity: PluginIPCLimits.logIPCMaxBurst,
        refillPerSecond: PluginIPCLimits.logIPCRefillPerSecond
    )
    private var preferenceBucket = PluginIPCTokenBucket(
        capacity: PluginIPCLimits.preferenceIPCMaxBurst,
        refillPerSecond: PluginIPCLimits.preferenceIPCRefillPerSecond
    )
    private var menuBucket = PluginIPCTokenBucket(
        capacity: PluginIPCLimits.menuIPCMaxBurst,
        refillPerSecond: PluginIPCLimits.menuIPCRefillPerSecond
    )
    private var lastControlThrottleNoticeNs: UInt64 = 0
    private var lastLogThrottleNoticeNs: UInt64 = 0
    private var lastPreferenceThrottleNoticeNs: UInt64 = 0
    private var lastMenuThrottleNoticeNs: UInt64 = 0
    private var lastSentMenuItems: [PluginIPCMenuItem]?
    private var pendingMenuFlush = false
    private var pendingMenuSnapshot: [PluginIPCMenuItem]?
    private var pendingMenuFlushWork: DispatchWorkItem?

    // 仅在 jsQueue 上访问：短时间重复 menuUpdated 合并定时器
    private var pendingMenuUpdateWork: DispatchWorkItem?

    private var httpClient: PinnedHTTPSClient?
    private var rpcHandlers: [String: JSValue] = [:]
    private var incomingRPC: [String: UUID] = [:]
    private var outgoingRPC: [String: JSValue] = [:]
    private var registeredExtensions: [PluginExtensionDescriptor] = []
    private var stringify: JSValue?
    private var sigtermSource: DispatchSourceSignal?

    private static let maxEventListeners = 32
    private static let maxMenuItems = 16
    private static let maxTimers = 16
    private static let maxRecursionDepth = 2
    private static let seekDebounceNs: UInt64 = 100_000_000 // 100 ms
    private static let supportedEvents: Set<String> = [
        "fileLoaded", "timeUpdate", "play", "pause", "seek", "ended", "trackChanged"
    ]

    func run() {
        applyResourceLimits()
        installSignalHandlers()

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)

        while true {
            let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                shutdownAndExit()
                return
            }
            if n == 0 {
                // stdin EOF：宿主已关闭管道，立即退出避免孤儿进程
                shutdownAndExit()
                return
            }

            buffer.append(chunk, count: n)
            while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: 0..<newlineIdx)
                buffer.removeSubrange(0...newlineIdx)
                guard !lineData.isEmpty else { continue }
                guard lineData.count <= PluginIPCLimits.maxStdinLineBytes else {
                    send(.log(.init(level: "error", message: "IPC 请求超过最大长度限制，已忽略")))
                    continue
                }
                if let request = try? decoder.decode(PluginHostRequest.self, from: lineData) {
                    handleRequest(request)
                }
            }

            if buffer.count > PluginIPCLimits.maxStdinLineBytes {
                shutdownAndExit()
                return
            }
        }
    }

    /// 优雅处理 SIGTERM：在 `jsQueue` 上清理并退出；若 `jsQueue` 正被恶意死循环阻塞，
    /// 则由宿主 50ms 后的 `SIGKILL` 强杀，避免半清理状态或漏释放资源。
    private func installSignalHandlers() {
        Darwin.signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: jsQueue)
        source.setEventHandler { [weak self] in
            self?.teardownOnJSQueue()
            Darwin._exit(0)
        }
        sigtermSource = source
        source.resume()
    }

    // MARK: - Resource Limits

    private func applyResourceLimits() {
        // 禁止写文件与 core dump（强制沙盒底线，失败直接报错并以非 0 退出）
        applySingleLimit(RLIMIT_FSIZE, name: "RLIMIT_FSIZE", limit: rlimit(rlim_cur: 0, rlim_max: 0), required: true)
        applySingleLimit(RLIMIT_CORE, name: "RLIMIT_CORE", limit: rlimit(rlim_cur: 0, rlim_max: 0), required: true)

        // 限制文件描述符上限（保留 stdin/stdout/stderr + 少量 NWConnection socket；失败直接报错并以非 0 退出）
        applySingleLimit(RLIMIT_NOFILE, name: "RLIMIT_NOFILE", limit: rlimit(rlim_cur: 128, rlim_max: 128), required: true)

        // 限制单进程累计 CPU 时间上限（macOS 上 RLIMIT_RSS 等价于 RLIMIT_AS，XNU 因 JSC Gigacage 虚拟地址空间会返回 EINVAL）
        applySingleLimit(RLIMIT_CPU, name: "RLIMIT_CPU", limit: rlimit(rlim_cur: 300, rlim_max: 300), required: true)
    }

    private func applySingleLimit(_ resource: Int32, name: String, limit: rlimit, required: Bool) {
        var current = rlimit()
        var target = limit
        if getrlimit(resource, &current) == 0 {
            target.rlim_max = min(target.rlim_max, current.rlim_max)
            target.rlim_cur = min(target.rlim_cur, target.rlim_max)
        } else if required {
            let errCode = errno
            let errText = String(cString: strerror(errCode))
            let message = "getrlimit(\(name)) 失败：errno=\(errCode) (\(errText))，终止沙盒进程"
            fputs("[FreeFusePluginHost] \(message)\n", stderr)
            fflush(stderr)
            Darwin._exit(71)
        }
        if setrlimit(resource, &target) != 0 {
            let errCode = errno
            let errText = String(cString: strerror(errCode))
            let message = "setrlimit(\(name)) 失败：errno=\(errCode) (\(errText))"
            fputs("[FreeFusePluginHost] \(message)\n", stderr)
            fflush(stderr)
            if required {
                Darwin._exit(71)
            }
            send(.log(.init(level: "error", message: message)))
        }
    }

    // MARK: - Request Dispatch

    private func handleRequest(_ request: PluginHostRequest) {
        switch request {
        case .shutdown:
            shutdownAndExit()
        case .initialize(let payload):
            jsQueue.async { [weak self] in
                self?.performInitialize(payload)
            }
        case .updateSnapshot(let payload):
            jsQueue.async { [weak self] in
                guard let self, !self.isShutDown else { return }
                self.playerSnapshot = payload.snapshot
                if let sid = payload.sessionID {
                    self.activeSessionID = sid
                }
                if let epoch = payload.playbackEpoch ?? payload.snapshot.playbackEpoch {
                    self.activePlaybackEpoch = epoch
                }
                if let wid = payload.windowID {
                    self.activeWindowID = wid
                }
            }
        case .dispatchEvent(let payload):
            jsQueue.async { [weak self] in
                self?.performDispatchEvent(payload)
            }
        case .invokeMenuItem(let payload):
            jsQueue.async { [weak self] in
                self?.performInvokeMenuItem(payload)
            }
        case .rpcRequest(let request):
            jsQueue.async { [weak self] in self?.performRPC(request) }
        case .rpcResponse(let response):
            jsQueue.async { [weak self] in self?.completeOutgoingRPC(response) }
        case .rpcCancel(let requestID):
            jsQueue.async { [weak self] in self?.incomingRPC.removeValue(forKey: requestID) }
        }
    }

    private func shutdownAndExit() {
        jsQueue.async { [weak self] in
            guard let self else { exit(0) }
            self.teardownOnJSQueue()
            exit(0)
        }
        // 兜底：若 jsQueue 正被死循环阻塞，主读取线程直接退出
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(40)) {
            _exit(0)
        }
    }

    private func teardownOnJSQueue() {
        guard !isShutDown else { return }
        isShutDown = true

        for work in timeouts.values { work.cancel() }
        timeouts.removeAll()

        for timer in intervals.values { timer.cancel() }
        intervals.removeAll()

        pendingMenuUpdateWork?.cancel()
        pendingMenuUpdateWork = nil

        writeLock.lock()
        pendingMenuFlush = false
        pendingMenuSnapshot = nil
        pendingMenuFlushWork?.cancel()
        pendingMenuFlushWork = nil
        writeLock.unlock()

        httpCallbacks.removeAll()
        rpcHandlers.removeAll()
        incomingRPC.removeAll()
        outgoingRPC.removeAll()
        registeredExtensions.removeAll()
        stringify = nil
        httpClient?.cancelAll()
        httpClient = nil

        eventListeners.removeAll()
        menuCallbacks.removeAll()
        registeredMenuItems.removeAll()
        isFunctionHelper = nil
        context?.exceptionHandler = nil
        context = nil
        virtualMachine = nil
    }

    // MARK: - Initialize / Event / Menu

    private func performInitialize(_ payload: PluginHostRequest.InitializePayload) {
        guard !isShutDown else { return }
        guard context == nil else {
            send(.initialized(.init(ok: false, menuItems: [], error: "插件已经初始化")))
            return
        }
        pluginID = payload.pluginID
        instanceID = payload.instanceID
        approvedPermissions = Set(payload.approvedPermissions)
        playerSnapshot = payload.initialSnapshot
        activeSessionID = payload.initialSessionID
        activePlaybackEpoch = payload.initialPlaybackEpoch ?? payload.initialSnapshot.playbackEpoch
        activeWindowID = payload.initialWindowID
        preferencesCache = payload.initialPreferences

        guard let scriptData = Data(base64Encoded: payload.scriptBase64) else {
            send(.initialized(.init(ok: false, menuItems: [], error: "无法解码已校验脚本字节")))
            return
        }
        guard scriptData.count <= PluginIPCLimits.maxScriptBytes else {
            send(.initialized(.init(ok: false, menuItems: [], error: "脚本大小超过 512 KiB 限制")))
            return
        }
        guard let scriptText = String(data: scriptData, encoding: .utf8) else {
            send(.initialized(.init(ok: false, menuItems: [], error: "脚本不是有效的 UTF-8 编码")))
            return
        }

        let vm = JSVirtualMachine()
        guard let ctx = JSContext(virtualMachine: vm) else {
            send(.initialized(.init(ok: false, menuItems: [], error: "无法初始化 JavaScript 运行环境")))
            return
        }
        virtualMachine = vm
        context = ctx
        isFunctionHelper = ctx.evaluateScript("(function(v){return typeof v === 'function'})")
        stringify = ctx.evaluateScript("JSON.stringify.bind(JSON)")

        ctx.exceptionHandler = { [weak self] _, exception in
            guard let self, !self.isShutDown else { return }
            let msg = exception?.toString() ?? "未知脚本错误"
            self.lastException = msg
            self.send(.log(.init(level: "error", message: msg)))
        }

        if hasPermission("network") || hasPermission("network.lan") {
            let lan = hasPermission("network.lan") ? payload.approvedLANEndpoints ?? [] : []
            httpClient = PinnedHTTPSClient(allowsPublicHTTPS: hasPermission("network"), lanEndpoints: lan)
        }

        injectTimers(into: ctx)
        injectFreeFuseAPI(into: ctx)

        lastException = nil
        let sourceURL = URL(string: "freefuse-plugin://\(payload.pluginID)/\(payload.entryName)")
        _ = ctx.evaluateScript(scriptText, withSourceURL: sourceURL)

        if let err = lastException {
            teardownOnJSQueue()
            send(.initialized(.init(ok: false, menuItems: [], error: "脚本执行出错：\(err)")))
            return
        }

        send(.initialized(.init(ok: true, menuItems: registeredMenuItems, error: nil)))
    }

    private func boundedJSON(_ value: JSValue) -> Data? {
        guard let result = stringify?.call(withArguments: [value]), result.isString, let string = result.toString(),
              string.utf8.count <= PluginRPCRequest.maxBytes else { return nil }
        return Data(string.utf8)
    }

    private func performRPC(_ request: PluginRPCRequest) {
        guard !isShutDown, request.valid, incomingRPC[request.requestID] == nil else { return }
        guard let handler = rpcHandlers[request.method] else {
            send(.rpcResponse(.init(requestID: request.requestID, error: "未知 RPC 方法"))); return
        }
        guard incomingRPC.count < PluginRPCRequest.maxPending else {
            send(.rpcResponse(.init(requestID: request.requestID, error: "并发 RPC 已达上限"))); return
        }
        let requestID = request.requestID
        let generation = UUID()
        incomingRPC[requestID] = generation
        let respond: @convention(block) (JSValue) -> Void = { [weak self] value in
            guard let self, self.incomingRPC[requestID] == generation else { return }
            self.incomingRPC[requestID] = nil
            guard let json = self.boundedJSON(value), let result = try? self.decoder.decode(PluginIPCValue.self, from: json) else {
                self.send(.rpcResponse(.init(requestID: requestID, error: "无效或过大的 RPC 结果"))); return
            }
            self.send(.rpcResponse(.init(requestID: requestID, result: result)))
        }
        let operation = "rpc:\(requestID)"
        send(.timerBusy(operation: operation))
        defer { send(.timerIdle(operation: operation)) }
        lastException = nil
        let result = handler.call(withArguments: [request.params.mapValues(\.foundationObject), unsafeBitCast(respond, to: AnyObject.self)])
        if let result, !result.isUndefined {
            if result.isObject, let then = result.forProperty("then"), isCallable(then) {
                let reject: @convention(block) (JSValue) -> Void = { [weak self] _ in
                    guard let self, self.incomingRPC[requestID] == generation else { return }
                    self.incomingRPC[requestID] = nil
                    self.send(.rpcResponse(.init(requestID: requestID, error: "插件执行 RPC 失败")))
                }
                _ = result.invokeMethod("then", withArguments: [unsafeBitCast(respond, to: AnyObject.self), unsafeBitCast(reject, to: AnyObject.self)])
            } else {
                respond(result)
            }
        }
        if lastException != nil, incomingRPC[requestID] == generation {
            incomingRPC[requestID] = nil
            send(.rpcResponse(.init(requestID: requestID, error: "插件执行 RPC 失败")))
        }
        if incomingRPC[requestID] == generation {
            jsQueue.asyncAfter(deadline: .now() + PluginRPCRequest.deadline) { [weak self] in
                guard let self, self.incomingRPC[requestID] == generation else { return }
                self.incomingRPC[requestID] = nil
                self.send(.rpcResponse(.init(requestID: requestID, error: "RPC 超时")))
            }
        }
    }

    private func completeOutgoingRPC(_ response: PluginRPCResponse) {
        guard !isShutDown, let callback = outgoingRPC.removeValue(forKey: response.requestID) else { return }
        let operation = "rpcReply:\(response.requestID)"
        send(.timerBusy(operation: operation))
        defer { send(.timerIdle(operation: operation)) }
        _ = callback.call(withArguments: [response.result?.foundationObject ?? NSNull(), response.error as Any? ?? NSNull()])
    }

    private func performDispatchEvent(_ payload: PluginHostRequest.EventPayload) {
        defer { send(.ack(seq: payload.seq)) }
        guard !isShutDown, hasPermission("playback.read") else { return }
        guard let listeners = eventListeners[payload.name], !listeners.isEmpty else { return }
        guard eventRecursionDepth < Self.maxRecursionDepth else {
            send(.log(.init(level: "warn", message: "事件递归深度超过上限（\(Self.maxRecursionDepth)），已忽略：\(payload.name)")))
            return
        }

        let prevSession = activeSessionID
        let prevEpoch = activePlaybackEpoch
        let prevWindow = activeWindowID
        if let sid = payload.sessionID { activeSessionID = sid }
        if let epoch = payload.playbackEpoch { activePlaybackEpoch = epoch }
        if let wid = payload.windowID { activeWindowID = wid }
        defer {
            activeSessionID = prevSession
            activePlaybackEpoch = prevEpoch
            activeWindowID = prevWindow
        }

        eventRecursionDepth += 1
        defer { eventRecursionDepth -= 1 }

        let foundationPayload = payload.payload.mapValues(\.foundationObject)
        for fn in listeners {
            guard !isShutDown else { break }
            _ = fn.call(withArguments: [foundationPayload])
        }
    }

    private func performInvokeMenuItem(_ payload: PluginHostRequest.MenuInvokePayload) {
        defer { send(.ack(seq: payload.seq)) }
        guard !isShutDown, hasPermission("ui") else { return }
        guard let callback = menuCallbacks[payload.itemID] else { return }
        guard eventRecursionDepth < Self.maxRecursionDepth else {
            send(.log(.init(level: "warn", message: "菜单回调递归深度超过上限，已忽略：\(payload.itemID)")))
            return
        }

        let prevSession = activeSessionID
        let prevEpoch = activePlaybackEpoch
        let prevWindow = activeWindowID
        if let sid = payload.sessionID { activeSessionID = sid }
        if let epoch = payload.playbackEpoch { activePlaybackEpoch = epoch }
        if let wid = payload.windowID { activeWindowID = wid }
        defer {
            activeSessionID = prevSession
            activePlaybackEpoch = prevEpoch
            activeWindowID = prevWindow
        }

        eventRecursionDepth += 1
        defer { eventRecursionDepth -= 1 }

        _ = callback.call(withArguments: [])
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
        ff.setObject(makeRPCObject(in: ctx), forKeyedSubscript: "rpc" as NSString)
        for kind in PluginExtensionKind.allCases where hasPermission(kind.permission) {
            ff.setObject(makeRegistrationObject(kind: kind, in: ctx), forKeyedSubscript: (kind == .panel ? "ui" : kind.rawValue) as NSString)
        }
        if hasPermission("network") || hasPermission("network.lan") {
            ff.setObject(makeHTTPObject(in: ctx), forKeyedSubscript: "http" as NSString)
        }
        ctx.setObject(ff, forKeyedSubscript: "ff" as NSString)
    }

    private func makeRPCObject(in ctx: JSContext) -> JSValue? {
        guard let object = JSValue(newObjectIn: ctx) else { return nil }
        let handle: @convention(block) (String, JSValue) -> Bool = { [weak self] method, handler in
            guard let self, self.rpcHandlers.count < 64, !method.hasPrefix("ext."),
                  PluginRPCRequest.validIdentifier(method), self.rpcHandlers[method] == nil, self.isCallable(handler) else { return false }
            self.rpcHandlers[method] = handler
            return true
        }
        let call: @convention(block) (String, JSValue, JSValue) -> Bool = { [weak self] method, params, callback in
            guard let self, self.outgoingRPC.count < PluginRPCRequest.maxPending, self.isCallable(callback),
                  let json = self.boundedJSON(params), let object = try? self.decoder.decode([String: PluginIPCValue].self, from: json) else { return false }
            let id = UUID().uuidString
            let request = PluginRPCRequest(requestID: id, method: method, params: object)
            guard request.valid else { return false }
            self.outgoingRPC[id] = callback
            self.send(.rpcRequest(request))
            self.jsQueue.asyncAfter(deadline: .now() + PluginRPCRequest.deadline) { [weak self] in
                self?.completeOutgoingRPC(.init(requestID: id, error: "宿主 RPC 超时"))
            }
            return true
        }
        object.setObject(unsafeBitCast(handle, to: AnyObject.self), forKeyedSubscript: "handle" as NSString)
        object.setObject(unsafeBitCast(call, to: AnyObject.self), forKeyedSubscript: "call" as NSString)
        return object
    }

    private func makeRegistrationObject(kind: PluginExtensionKind, in ctx: JSContext) -> JSValue? {
        guard let object = JSValue(newObjectIn: ctx) else { return nil }
        let register: @convention(block) (JSValue) -> Bool = { [weak self] value in
            guard let self, self.registeredExtensions.count < 16,
                  let id = value.forProperty("id"), id.isString, let identifier = id.toString(),
                  let title = value.forProperty(kind == .panel ? "title" : "name"), title.isString,
                  let name = title.toString() else { return false }
            let handlers: [String: JSValue] = Dictionary(uniqueKeysWithValues: kind.operations.compactMap { key in
                guard let handler = value.forProperty(key), self.isCallable(handler) else { return nil }
                return (key, handler)
            })
            var fields: [PluginExtensionDescriptor.Field] = []
            if kind == .panel, let value = value.forProperty("fields"), !value.isUndefined {
                guard let data = self.boundedJSON(value),
                      let parsed = try? self.decoder.decode([PluginExtensionDescriptor.Field].self, from: data) else { return false }
                fields = parsed
            }
            let descriptor = PluginExtensionDescriptor(kind: kind, id: identifier, title: name,
                                                        operations: handlers.keys.sorted(), fields: fields)
            guard descriptor.valid, !self.registeredExtensions.contains(where: { $0.kind == kind && $0.id == identifier }) else { return false }
            for (operation, handler) in handlers { self.rpcHandlers[descriptor.method(operation)] = handler }
            self.registeredExtensions.append(descriptor)
            self.send(.extensions(self.registeredExtensions))
            return true
        }
        object.setObject(unsafeBitCast(register, to: AnyObject.self), forKeyedSubscript: (kind == .panel ? "registerPanel" : "register") as NSString)
        return object
    }

    private func makeCoreObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let isPlaying: @convention(block) () -> Bool = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取播放状态") else { return false }
            return self.playerSnapshot.isPlaying
        }
        let position: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取播放位置") else { return 0 }
            return self.playerSnapshot.position
        }
        let duration: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取视频时长") else { return 0 }
            return self.playerSnapshot.duration
        }
        let rate: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取倍速") else { return 1 }
            return self.playerSnapshot.rate
        }
        let volume: @convention(block) () -> Double = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取音量") else { return 1 }
            return self.playerSnapshot.volume
        }
        let title: @convention(block) () -> String = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取影片标题") else { return "" }
            return self.playerSnapshot.title
        }
        let audioTracks: @convention(block) () -> [[String: Any]] = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取音轨列表") else { return [] }
            return self.playerSnapshot.audioTracks.map { opt in
                var dict: [String: Any] = ["id": opt.id, "title": opt.title, "detail": opt.detail]
                if let idx = opt.index { dict["index"] = idx }
                return dict
            }
        }
        let subtitleTracks: @convention(block) () -> [[String: Any]] = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "读取字幕列表") else { return [] }
            return self.playerSnapshot.subtitleTracks.map { opt in
                ["id": opt.id, "title": opt.title, "detail": opt.detail]
            }
        }

        let playPause: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "播放/暂停") else { return }
            self.sendControl(.playPause)
        }
        let seek: @convention(block) (Double) -> Void = { [weak self] seconds in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "跳转进度") else { return }
            guard seconds.isFinite else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if self.lastSeekUptimeNs != 0, now &- self.lastSeekUptimeNs < Self.seekDebounceNs {
                return
            }
            self.lastSeekUptimeNs = now
            self.sendControl(.seek(seconds: seconds))
        }
        let setRate: @convention(block) (Double) -> Void = { [weak self] newRate in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "设置倍速") else { return }
            guard newRate.isFinite else { return }
            self.sendControl(.setRate(newRate))
        }
        let setVolume: @convention(block) (Double) -> Void = { [weak self] newVol in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "设置音量") else { return }
            guard newVol.isFinite else { return }
            self.sendControl(.setVolume(newVol))
        }
        let skip: @convention(block) (Bool) -> Void = { [weak self] forward in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "快进/快退") else { return }
            self.sendControl(.skip(forward: forward))
        }
        let next: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "下一项") else { return }
            self.sendControl(.next)
        }
        let prev: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "上一项") else { return }
            self.sendControl(.previous)
        }
        // 截屏使用独立 screenshot 权限，不再与 playback.control 共用
        let snapshot: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("screenshot", action: "截取画面") else { return }
            self.sendControl(.screenshot)
        }
        let toggleABLoop: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "切换 A-B 循环") else { return }
            self.sendControl(.toggleABLoop)
        }
        let selectAudio: @convention(block) (JSValue) -> Void = { [weak self] value in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "切换音轨") else { return }
            let index: Int? = (value.isNull || value.isUndefined) ? nil : {
                let raw = Int(value.toInt32())
                return raw < 0 ? nil : raw
            }()
            self.sendControl(.selectAudio(index: index))
        }
        let selectSubtitle: @convention(block) (JSValue) -> Void = { [weak self] value in
            guard let self, !self.isShutDown, self.requirePermission("playback.control", action: "切换字幕") else { return }
            let id: String? = (value.isNull || value.isUndefined) ? nil : value.toString()
            self.sendControl(.selectSubtitle(id: id))
        }

        obj.setObject(unsafeBitCast(isPlaying, to: AnyObject.self), forKeyedSubscript: "isPlaying" as NSString)
        obj.setObject(unsafeBitCast(position, to: AnyObject.self), forKeyedSubscript: "position" as NSString)
        obj.setObject(unsafeBitCast(duration, to: AnyObject.self), forKeyedSubscript: "duration" as NSString)
        obj.setObject(unsafeBitCast(rate, to: AnyObject.self), forKeyedSubscript: "rate" as NSString)
        obj.setObject(unsafeBitCast(volume, to: AnyObject.self), forKeyedSubscript: "volume" as NSString)
        obj.setObject(unsafeBitCast(title, to: AnyObject.self), forKeyedSubscript: "title" as NSString)
        let mediaInfo: @convention(block) () -> [String: Any] = { [weak self] in
            guard let self, self.hasPermission("playback.read") else { return [:] }
            return ["title": self.playerSnapshot.title, "duration": self.playerSnapshot.duration,
                    "audioTrackCount": self.playerSnapshot.audioTracks.count, "subtitleTrackCount": self.playerSnapshot.subtitleTracks.count]
        }
        obj.setObject(unsafeBitCast(mediaInfo, to: AnyObject.self), forKeyedSubscript: "mediaInfo" as NSString)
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
            guard let self, !self.isShutDown, self.requirePermission("playback.read", action: "监听播放事件") else { return }
            guard self.isCallable(fn) else {
                self.send(.log(.init(level: "warn", message: "ff.event.on 忽略非函数回调：\(name)")))
                return
            }
            let total = self.eventListeners.values.reduce(0) { $0 + $1.count }
            guard total < Self.maxEventListeners else {
                self.send(.log(.init(level: "warn", message: "事件监听器数量已达上限（\(Self.maxEventListeners)），已忽略：\(name)")))
                return
            }
            if !Self.supportedEvents.contains(name) {
                self.send(.log(.init(level: "warn", message: "未识别的事件名：\(name)")))
            }
            self.eventListeners[name, default: []].append(fn)
        }
        let off: @convention(block) (String) -> Void = { [weak self] name in
            guard let self, !self.isShutDown else { return }
            self.eventListeners.removeValue(forKey: name)
        }

        obj.setObject(unsafeBitCast(on, to: AnyObject.self), forKeyedSubscript: "on" as NSString)
        obj.setObject(unsafeBitCast(off, to: AnyObject.self), forKeyedSubscript: "off" as NSString)
        return obj
    }

    private func makeOSDObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }
        let show: @convention(block) (String, JSValue) -> Void = { [weak self] text, symbolValue in
            guard let self, !self.isShutDown, self.requirePermission("ui", action: "显示 OSD 提示") else { return }
            let rawSymbol = (symbolValue.isNull || symbolValue.isUndefined) ? "" : (symbolValue.toString() ?? "")
            let symbol = rawSymbol.isEmpty ? "puzzlepiece.extension" : rawSymbol
            self.sendControl(.showOSD(symbol: symbol, text: text))
        }
        obj.setObject(unsafeBitCast(show, to: AnyObject.self), forKeyedSubscript: "show" as NSString)
        return obj
    }

    private func makeMenuObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let addItem: @convention(block) (String, String, JSValue) -> Void = { [weak self] itemID, title, callback in
            guard let self, !self.isShutDown, self.requirePermission("ui", action: "注册菜单项") else { return }
            let cleanID = itemID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanID.isEmpty else {
                self.send(.log(.init(level: "warn", message: "菜单项 ID 不能为空")))
                return
            }
            guard self.isCallable(callback) else {
                self.send(.log(.init(level: "warn", message: "菜单项缺少有效回调函数：\(cleanID)")))
                return
            }
            let scopedID = "\(self.pluginID).\(cleanID)"
            guard !self.registeredMenuItems.contains(where: { $0.id == scopedID }) else {
                self.send(.log(.init(level: "warn", message: "拒绝重复注册菜单项 ID：\(cleanID)")))
                return
            }
            guard self.registeredMenuItems.count < Self.maxMenuItems else {
                self.send(.log(.init(level: "warn", message: "菜单项数量已达上限（\(Self.maxMenuItems)），已忽略：\(cleanID)")))
                return
            }
            self.menuCallbacks[scopedID] = callback
            self.registeredMenuItems.append(PluginIPCMenuItem(id: scopedID, pluginID: self.pluginID, title: title))
            self.scheduleMenuUpdate()
        }

        let clearItems: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.isShutDown, self.requirePermission("ui", action: "清空菜单项") else { return }
            self.menuCallbacks.removeAll()
            self.registeredMenuItems.removeAll()
            self.scheduleMenuUpdate()
        }

        obj.setObject(unsafeBitCast(addItem, to: AnyObject.self), forKeyedSubscript: "addItem" as NSString)
        obj.setObject(unsafeBitCast(clearItems, to: AnyObject.self), forKeyedSubscript: "clearItems" as NSString)
        return obj
    }

    private func makePreferencesObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let get: @convention(block) (String) -> JSValue? = { [weak self] key in
            guard let self, !self.isShutDown, let currentCtx = self.context else { return nil }
            guard self.requirePermission("preferences", action: "读取偏好设置") else {
                return JSValue(undefinedIn: currentCtx)
            }
            guard let value = self.preferencesCache[key] else {
                return JSValue(undefinedIn: currentCtx)
            }
            return JSValue(object: value.foundationObject, in: currentCtx)
        }

        let set: @convention(block) (String, JSValue) -> Void = { [weak self] key, value in
            guard let self, !self.isShutDown, self.requirePermission("preferences", action: "写入偏好设置") else { return }
            if value.isNull || value.isUndefined {
                self.preferencesCache.removeValue(forKey: key)
                self.send(.setPreference(.init(key: key, value: nil)))
                return
            }
            if let object = value.toObject(), let ipcVal = PluginIPCValue(foundationObject: object) {
                self.preferencesCache[key] = ipcVal
                self.send(.setPreference(.init(key: key, value: ipcVal)))
            } else {
                self.send(.log(.init(level: "warn", message: "偏好设置值类型不支持持久化：\(key)")))
            }
        }

        obj.setObject(unsafeBitCast(get, to: AnyObject.self), forKeyedSubscript: "get" as NSString)
        obj.setObject(unsafeBitCast(set, to: AnyObject.self), forKeyedSubscript: "set" as NSString)
        return obj
    }

    private func makeHTTPObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }

        let get: @convention(block) (String, JSValue) -> Void = { [weak self] urlString, callback in
            guard let self, !self.isShutDown else { return }
            self.performHTTP(method: "GET", urlString: urlString, body: nil, callback: callback)
        }
        let post: @convention(block) (String, JSValue, JSValue) -> Void = { [weak self] urlString, body, callback in
            guard let self, !self.isShutDown else { return }
            let bodyString = (body.isNull || body.isUndefined) ? nil : body.toString()
            self.performHTTP(method: "POST", urlString: urlString, body: bodyString, callback: callback)
        }

        let request: @convention(block) (JSValue, JSValue) -> Void = { [weak self] options, callback in
            guard let self, !self.isShutDown else { return }
            guard let url = options.forProperty("url"), url.isString, let urlString = url.toString() else {
                self.deliverHTTPError("缺少有效的请求 URL", callback: callback)
                return
            }
            var headers: [String: String] = [:]
            if let value = options.forProperty("headers"), !value.isUndefined, !value.isNull {
                guard let supplied = value.toDictionary() as? [String: String] else {
                    self.deliverHTTPError("请求头必须由字符串键值组成", callback: callback)
                    return
                }
                headers = supplied
            }
            let methodOption = options.forProperty("method")
            let method = methodOption?.isString == true ? methodOption?.toString() ?? "GET" : "GET"
            let responseOption = options.forProperty("responseType")
            let base64 = responseOption?.isString == true && responseOption?.toString() == "base64"
            let bodyOption = options.forProperty("body")
            let body = bodyOption?.isUndefined == false && bodyOption?.isNull == false ? bodyOption?.toString() : nil
            self.performHTTP(method: method, urlString: urlString, body: body, headers: headers,
                             base64: base64, callback: callback)
        }

        obj.setObject(unsafeBitCast(request, to: AnyObject.self), forKeyedSubscript: "request" as NSString)
        obj.setObject(unsafeBitCast(get, to: AnyObject.self), forKeyedSubscript: "get" as NSString)
        obj.setObject(unsafeBitCast(post, to: AnyObject.self), forKeyedSubscript: "post" as NSString)
        return obj
    }

    private func makeConsoleObject(in ctx: JSContext) -> JSValue? {
        guard let obj = JSValue(newObjectIn: ctx) else { return nil }
        let logFn: @convention(block) () -> Void = { [weak self] in self?.handleConsoleCall(level: "log") }
        let warnFn: @convention(block) () -> Void = { [weak self] in self?.handleConsoleCall(level: "warn") }
        let errorFn: @convention(block) () -> Void = { [weak self] in self?.handleConsoleCall(level: "error") }
        obj.setObject(unsafeBitCast(logFn, to: AnyObject.self), forKeyedSubscript: "log" as NSString)
        obj.setObject(unsafeBitCast(warnFn, to: AnyObject.self), forKeyedSubscript: "warn" as NSString)
        obj.setObject(unsafeBitCast(errorFn, to: AnyObject.self), forKeyedSubscript: "error" as NSString)
        return obj
    }

    // MARK: - Timers

    private func injectTimers(into ctx: JSContext) {
        let setTimeoutBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, ms in
            guard let self, !self.isShutDown, self.isCallable(fn) else { return 0 }
            guard self.timeouts.count + self.intervals.count < Self.maxTimers else {
                self.send(.log(.init(level: "warn", message: "定时器数量已达上限（\(Self.maxTimers)）")))
                return 0
            }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let delay = ms.isFinite ? max(0, ms) / 1000.0 : 0
            let capturedSession = self.activeSessionID
            let capturedEpoch = self.activePlaybackEpoch
            let capturedWindow = self.activeWindowID
            let work = DispatchWorkItem { [weak self] in
                guard let self, !self.isShutDown else { return }
                self.timeouts.removeValue(forKey: id)
                let op = "setTimeout:\(id)"
                self.send(.timerBusy(operation: op))
                let prevSession = self.activeSessionID
                let prevEpoch = self.activePlaybackEpoch
                let prevWindow = self.activeWindowID
                self.activeSessionID = capturedSession
                self.activePlaybackEpoch = capturedEpoch
                self.activeWindowID = capturedWindow
                _ = fn.call(withArguments: [])
                self.activeSessionID = prevSession
                self.activePlaybackEpoch = prevEpoch
                self.activeWindowID = prevWindow
                self.send(.timerIdle(operation: op))
            }
            self.timeouts[id] = work
            self.jsQueue.asyncAfter(deadline: .now() + delay, execute: work)
            return id
        }

        let clearTimeoutBlock: @convention(block) (Int) -> Void = { [weak self] id in
            guard let self, !self.isShutDown else { return }
            self.timeouts.removeValue(forKey: id)?.cancel()
        }

        let setIntervalBlock: @convention(block) (JSValue, Double) -> Int = { [weak self] fn, ms in
            guard let self, !self.isShutDown, self.isCallable(fn) else { return 0 }
            guard self.timeouts.count + self.intervals.count < Self.maxTimers else {
                self.send(.log(.init(level: "warn", message: "定时器数量已达上限（\(Self.maxTimers)）")))
                return 0
            }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let interval = ms.isFinite ? max(0.01, ms / 1000.0) : 0.01
            let capturedSession = self.activeSessionID
            let capturedEpoch = self.activePlaybackEpoch
            let capturedWindow = self.activeWindowID
            let timer = DispatchSource.makeTimerSource(queue: self.jsQueue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in
                guard let self, !self.isShutDown else {
                    self?.intervals.removeValue(forKey: id)?.cancel()
                    return
                }
                let op = "setInterval:\(id)"
                self.send(.timerBusy(operation: op))
                let prevSession = self.activeSessionID
                let prevEpoch = self.activePlaybackEpoch
                let prevWindow = self.activeWindowID
                self.activeSessionID = capturedSession
                self.activePlaybackEpoch = capturedEpoch
                self.activeWindowID = capturedWindow
                _ = fn.call(withArguments: [])
                self.activeSessionID = prevSession
                self.activePlaybackEpoch = prevEpoch
                self.activeWindowID = prevWindow
                self.send(.timerIdle(operation: op))
            }
            self.intervals[id] = timer
            timer.resume()
            return id
        }

        let clearIntervalBlock: @convention(block) (Int) -> Void = { [weak self] id in
            guard let self, !self.isShutDown else { return }
            self.intervals.removeValue(forKey: id)?.cancel()
        }

        ctx.setObject(unsafeBitCast(setTimeoutBlock, to: AnyObject.self), forKeyedSubscript: "setTimeout" as NSString)
        ctx.setObject(unsafeBitCast(clearTimeoutBlock, to: AnyObject.self), forKeyedSubscript: "clearTimeout" as NSString)
        ctx.setObject(unsafeBitCast(setIntervalBlock, to: AnyObject.self), forKeyedSubscript: "setInterval" as NSString)
        ctx.setObject(unsafeBitCast(clearIntervalBlock, to: AnyObject.self), forKeyedSubscript: "clearInterval" as NSString)
    }

    // MARK: - HTTP Bridge

    private func deliverHTTPError(_ error: String, callback: JSValue) {
        guard isCallable(callback) else { return }
        _ = callback.call(withArguments: [["ok": false, "status": 0, "body": "", "error": error]])
    }

    private func performHTTP(method: String, urlString: String, body: String?, headers: [String: String] = [:],
                             base64: Bool = false, callback: JSValue) {
        guard !isShutDown else { return }
        guard let client = httpClient else {
            deliverHTTPError("网络客户端未初始化", callback: callback)
            return
        }

        let callbackID: Int?
        if isCallable(callback) {
            let id = nextHTTPCallbackID
            nextHTTPCallbackID += 1
            httpCallbacks[id] = callback
            callbackID = id
        } else {
            callbackID = nil
        }

        let capturedSession = activeSessionID
        let capturedEpoch = activePlaybackEpoch
        let capturedWindow = activeWindowID

        client.perform(method: method, urlString: urlString, body: body, headers: headers) { [weak self] response in
            guard let self else { return }
            self.jsQueue.async { [weak self] in
                guard let self, !self.isShutDown else { return }
                guard let callbackID, let cb = self.httpCallbacks.removeValue(forKey: callbackID) else { return }

                let invalidText = !base64 && response.rawBody.map { !$0.isEmpty && response.body.isEmpty } == true
                var dict: [String: Any] = [
                    "ok": response.ok && !invalidText,
                    "status": response.status,
                    "body": base64 ? "" : response.body
                ]
                if base64, let raw = response.rawBody { dict["bodyBase64"] = raw.base64EncodedString() }
                if let err = response.error {
                    dict["error"] = err
                } else if invalidText {
                    dict["error"] = "响应不是 UTF-8 文本，请显式请求 Base64"
                }

                let op = "httpCallback:\(callbackID)"
                self.send(.timerBusy(operation: op))
                let prevSession = self.activeSessionID
                let prevEpoch = self.activePlaybackEpoch
                let prevWindow = self.activeWindowID
                self.activeSessionID = capturedSession
                self.activePlaybackEpoch = capturedEpoch
                self.activeWindowID = capturedWindow
                _ = cb.call(withArguments: [dict])
                self.activeSessionID = prevSession
                self.activePlaybackEpoch = prevEpoch
                self.activeWindowID = prevWindow
                self.send(.timerIdle(operation: op))
            }
        }
    }

    // MARK: - Helpers

    private func hasPermission(_ permission: String) -> Bool {
        approvedPermissions.contains(permission)
    }

    private func requirePermission(_ permission: String, action: String) -> Bool {
        if hasPermission(permission) {
            return true
        }
        send(.log(.init(level: "warn", message: "缺少 \(permission) 权限，无法\(action)")))
        return false
    }

    private func isCallable(_ value: JSValue) -> Bool {
        guard !value.isNull, !value.isUndefined else { return false }
        return isFunctionHelper?.call(withArguments: [value])?.toBool() == true
    }

    private func handleConsoleCall(level: String) {
        guard !isShutDown else { return }
        let args = (JSContext.currentArguments() as? [JSValue]) ?? []
        let message = args.map { $0.toString() ?? "undefined" }.joined(separator: " ")
        send(.log(.init(level: level, message: message)))
    }

    private func scheduleMenuUpdate() {
        guard !isShutDown else { return }
        if pendingMenuUpdateWork != nil {
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isShutDown else { return }
            self.pendingMenuUpdateWork = nil
            self.send(.menuUpdated(self.registeredMenuItems))
        }
        pendingMenuUpdateWork = work
        jsQueue.asyncAfter(deadline: .now() + .milliseconds(PluginIPCLimits.menuUpdateCoalesceMs), execute: work)
    }

    private func sendControl(_ action: PluginControlAction) {
        send(.control(.init(
            instanceID: instanceID,
            sessionID: activeSessionID,
            playbackEpoch: activePlaybackEpoch,
            windowID: activeWindowID,
            action: action
        )))
    }

    private func send(_ event: PluginHostEvent) {
        writeLock.lock()
        defer { writeLock.unlock() }

        let now = DispatchTime.now().uptimeNanoseconds
        switch event {
        case .control:
            guard controlBucket.consume(nowNs: now) else {
                if lastControlThrottleNoticeNs == 0 || now &- lastControlThrottleNoticeNs >= PluginIPCLimits.ipcThrottleNoticeIntervalNs {
                    lastControlThrottleNoticeNs = now
                    writeLocked(.log(.init(level: "warn", message: "控制命令发送过快，Helper 端已限流丢弃多余请求")))
                }
                return
            }
        case .log:
            guard logBucket.consume(nowNs: now) else {
                if lastLogThrottleNoticeNs == 0 || now &- lastLogThrottleNoticeNs >= PluginIPCLimits.ipcThrottleNoticeIntervalNs {
                    lastLogThrottleNoticeNs = now
                    writeLocked(.log(.init(level: "warn", message: "日志输出过快，Helper 端已限流丢弃多余日志")))
                }
                return
            }
        case .setPreference:
            guard preferenceBucket.consume(nowNs: now) else {
                if lastPreferenceThrottleNoticeNs == 0 || now &- lastPreferenceThrottleNoticeNs >= PluginIPCLimits.ipcThrottleNoticeIntervalNs {
                    lastPreferenceThrottleNoticeNs = now
                    writeLocked(.log(.init(level: "warn", message: "偏好写入过快，Helper 端已限流丢弃多余请求")))
                }
                return
            }
        case .menuUpdated(let items):
            if lastSentMenuItems == items {
                pendingMenuFlush = false
                pendingMenuSnapshot = nil
                pendingMenuFlushWork?.cancel()
                pendingMenuFlushWork = nil
                return
            }
            guard menuBucket.consume(nowNs: now) else {
                pendingMenuFlush = true
                pendingMenuSnapshot = items
                if lastMenuThrottleNoticeNs == 0 || now &- lastMenuThrottleNoticeNs >= PluginIPCLimits.ipcThrottleNoticeIntervalNs {
                    lastMenuThrottleNoticeNs = now
                    writeLocked(.log(.init(level: "warn", message: "菜单更新过快，Helper 端已限流，待令牌补充后补发最新快照")))
                }
                let waitSeconds = menuBucket.secondsUntilAvailable(nowNs: now)
                scheduleMenuTrailingFlushLocked(after: waitSeconds)
                return
            }
            pendingMenuFlush = false
            pendingMenuSnapshot = nil
            pendingMenuFlushWork?.cancel()
            pendingMenuFlushWork = nil
            lastSentMenuItems = items
        case .initialized(let payload):
            if payload.ok {
                lastSentMenuItems = payload.menuItems
            }
        case .ack, .timerBusy, .timerIdle, .rpcRequest, .rpcResponse, .extensions:
            break
        }

        writeLocked(event)
    }

    /// 必须在持有 `writeLock` 时调用：当菜单更新被限流后，待令牌补充完成即补发最新快照。
    private func scheduleMenuTrailingFlushLocked(after waitSeconds: TimeInterval) {
        guard pendingMenuFlushWork == nil else { return }
        guard waitSeconds.isFinite else { return }
        let delayMs = max(5, Int(ceil(waitSeconds * 1000.0)) + 5)
        let work = DispatchWorkItem { [weak self] in
            self?.flushPendingMenuIfNeeded()
        }
        pendingMenuFlushWork = work
        jsQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    private func flushPendingMenuIfNeeded() {
        guard !isShutDown else { return }
        writeLock.lock()
        defer { writeLock.unlock() }

        pendingMenuFlushWork = nil
        guard pendingMenuFlush, let latestItems = pendingMenuSnapshot else {
            pendingMenuFlush = false
            pendingMenuSnapshot = nil
            return
        }
        if lastSentMenuItems == latestItems {
            pendingMenuFlush = false
            pendingMenuSnapshot = nil
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard menuBucket.consume(nowNs: now) else {
            let waitSeconds = menuBucket.secondsUntilAvailable(nowNs: now)
            scheduleMenuTrailingFlushLocked(after: waitSeconds)
            return
        }
        pendingMenuFlush = false
        pendingMenuSnapshot = nil
        lastSentMenuItems = latestItems
        writeLocked(.menuUpdated(latestItems))
    }

    private func writeLocked(_ event: PluginHostEvent) {
        guard var data = try? encoder.encode(event) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), remaining)
                if written <= 0 { break }
                offset += written
                remaining -= written
            }
        }
    }
}

private let pluginHost = PluginHostProcess()
pluginHost.run()
