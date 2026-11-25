import Darwin
import Foundation

private final class PluginRPCCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

enum PluginRuntimeError: LocalizedError {
    case entryNotFound(String)
    case entryOutsideDirectory(String)
    case entryUnreadable(String)
    case entryTooLarge(Int)
    case helperBinaryMissing
    case helperLaunchFailed(String)
    case scriptException(String)
    case executionTimedOut
    case runawayEventLoop

    var errorDescription: String? {
        switch self {
        case .entryNotFound(let entry):
            return "找不到入口脚本：\(entry)"
        case .entryOutsideDirectory(let entry):
            return "入口脚本路径越界或包含非法符号链接：\(entry)"
        case .entryUnreadable(let entry):
            return "无法读取入口脚本：\(entry)"
        case .entryTooLarge(let limit):
            return "入口脚本大小超过上限（\(limit / 1024) KiB）"
        case .helperBinaryMissing:
            return "未找到独立插件沙盒进程（FreeFusePluginHost）"
        case .helperLaunchFailed(let detail):
            return "无法启动独立插件沙盒进程：\(detail)"
        case .scriptException(let message):
            return "脚本执行出错：\(message)"
        case .executionTimedOut:
            return "脚本执行超时（超过 500 ms，已 SIGKILL 强杀子进程）"
        case .runawayEventLoop:
            return "检测到异步事件回路（已强制终止并停用插件）"
        }
    }
}

/// 单个插件的宿主侧运行时控制器：管理一个独立可强杀的 `FreeFusePluginHost` 子进程。
/// - 单份已校验脚本字节通过 stdin JSON 传入子进程，绝不二次读盘。
/// - 每次回调/初始化均受 500ms 预算看门狗保护，超时后 `terminate()` + 50ms `SIGKILL` 强杀并立即撤销宿主能力。
final class PluginRuntime: @unchecked Sendable {
    let instanceID = UUID()
    let manifest: PluginManifest
    let directory: URL
    let approvedPermissions: Set<String>
    let approvalFingerprint: String

    private let verifiedScriptData: Data
    private let initialPreferences: [String: PluginIPCValue]
    private let approvedLANEndpoints: [String]
    private weak var manager: PluginManager?

    private let ioQueue: DispatchQueue
    private let watchdogQueue: DispatchQueue
    private let stateLock = NSLock()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    // 由 stateLock 保护
    private var _isTornDown = false
    private var _childPID: Int32?
    private var process: Process?
    private var processExitFlag: PluginProcessExitFlag?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var watchdogs: [String: DispatchWorkItem] = [:]
    private var startCompletion: (@MainActor @Sendable (Result<[PluginMenuItem], Error>) -> Void)?
    private var nextSeq = 1
    private var controlLoopBreaker = PluginControlLoopBreaker()

    // 仅在 ioQueue 上访问
    private var stdoutBuffer = Data()
    private var pendingRPC: [String: CheckedContinuation<PluginIPCValue?, Never>] = [:]
    private var pluginRequestBudget = PluginIPCTokenBucket(capacity: 16, refillPerSecond: 8)

    var isTornDown: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isTornDown
    }

    var childPID: Int32? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _childPID
    }

    init(
        manifest: PluginManifest,
        directory: URL,
        approvedPermissions: Set<String>,
        verifiedScriptData: Data,
        initialPreferences: [String: PluginIPCValue],
        approvedLANEndpoints: [String] = [],
        approvalFingerprint: String = "",
        manager: PluginManager
    ) {
        self.manifest = manifest
        self.directory = directory
        self.approvedPermissions = approvedPermissions
        self.approvalFingerprint = approvalFingerprint
        self.verifiedScriptData = verifiedScriptData
        self.initialPreferences = initialPreferences
        self.approvedLANEndpoints = approvedLANEndpoints
        self.manager = manager
        self.ioQueue = DispatchQueue(label: "freefuse.plugin.host.\(manifest.id).io", qos: .userInitiated)
        self.watchdogQueue = DispatchQueue(label: "freefuse.plugin.host.\(manifest.id).watchdog", qos: .utility)
    }

    deinit {
        teardown()
    }

    // MARK: - Helper Binary Discovery

    static func locateHelperBinary() -> URL? {
        if let macOSDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            let candidate = macOSDir.appendingPathComponent("FreeFusePluginHost")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        if let aux = Bundle.main.url(forAuxiliaryExecutable: "FreeFusePluginHost"),
           FileManager.default.isExecutableFile(atPath: aux.path) {
            return aux
        }
        return nil
    }

    // MARK: - Lifecycle

    func start(
        initialSnapshot: PluginPlayerSnapshot,
        sessionID: UUID? = nil,
        playbackEpoch: UUID? = nil,
        windowID: Int? = nil,
        completion: @escaping @MainActor @Sendable (Result<[PluginMenuItem], Error>) -> Void
    ) {
        ioQueue.async { [weak self] in
            guard let self else { return }
            guard !self.isTornDown else {
                Task { @MainActor in completion(.success([])) }
                return
            }

            guard self.verifiedScriptData.count <= PluginIPCLimits.maxScriptBytes else {
                self.teardown()
                Task { @MainActor in
                    completion(.failure(PluginRuntimeError.entryTooLarge(PluginIPCLimits.maxScriptBytes)))
                }
                return
            }

            guard let helperURL = Self.locateHelperBinary() else {
                self.teardown()
                Task { @MainActor in
                    completion(.failure(PluginRuntimeError.helperBinaryMissing))
                }
                return
            }

            let proc = Process()
            proc.executableURL = helperURL
            proc.environment = [:] // 最小化隔离环境，不泄露宿主环境变量

            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let capturedInstanceID = self.instanceID
            let capturedPluginID = self.manifest.id
            let exitFlag = PluginProcessExitFlag()

            outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                self?.ioQueue.async { [weak self] in
                    self?.consumeStdoutData(data)
                }
            }

            proc.terminationHandler = { [weak self] terminatedProc in
                exitFlag.markExited()
                guard let self else { return }
                let wasTornDown = self.isTornDown
                let status = terminatedProc.terminationStatus
                let reason = terminatedProc.terminationReason
                self.cleanupAfterExit()
                if !wasTornDown {
                    let pendingStart = self.takeStartCompletion()
                    if let pendingStart {
                        Task { @MainActor in
                            pendingStart(.failure(PluginRuntimeError.helperLaunchFailed("子进程异常退出（code=\(status)）")))
                        }
                    } else {
                        Task { @MainActor [weak manager = self.manager] in
                            manager?.handleHelperExitedUnexpectedly(
                                pluginID: capturedPluginID,
                                instanceID: capturedInstanceID,
                                status: status,
                                uncaughtSignal: reason == .uncaughtSignal
                            )
                        }
                    }
                }
            }

            do {
                try proc.run()
            } catch {
                exitFlag.markExited()
                outPipe.fileHandleForReading.readabilityHandler = nil
                try? inPipe.fileHandleForWriting.close()
                try? outPipe.fileHandleForReading.close()
                try? errPipe.fileHandleForReading.close()
                self.teardown()
                Task { @MainActor in
                    completion(.failure(PluginRuntimeError.helperLaunchFailed(error.localizedDescription)))
                }
                return
            }

            let pid = proc.processIdentifier
            self.stateLock.lock()
            if self._isTornDown {
                self.stateLock.unlock()
                outPipe.fileHandleForReading.readabilityHandler = nil
                PluginProcessTermination.terminateAndForceKill(proc, pid: pid, exitFlag: exitFlag, on: self.watchdogQueue)
                Task { @MainActor in completion(.success([])) }
                return
            }
            self.process = proc
            self.processExitFlag = exitFlag
            self._childPID = pid
            self.stdinPipe = inPipe
            self.stdoutPipe = outPipe
            self.stderrPipe = errPipe
            self.startCompletion = completion
            self.stateLock.unlock()

            Task { @MainActor [weak manager = self.manager] in
                manager?.updateHelperPID(for: capturedPluginID, instanceID: capturedInstanceID, pid: pid)
            }

            self.armWatchdog(key: "init", operation: "initialize")

            let initRequest = PluginHostRequest.initialize(.init(
                pluginID: self.manifest.id,
                instanceID: self.instanceID.uuidString,
                entryName: self.manifest.entry,
                scriptBase64: self.verifiedScriptData.base64EncodedString(),
                approvedPermissions: Array(self.approvedPermissions),
                initialSnapshot: initialSnapshot.ipcSnapshot,
                initialSessionID: sessionID,
                initialPlaybackEpoch: playbackEpoch ?? initialSnapshot.playbackEpoch,
                initialWindowID: windowID,
                initialPreferences: self.initialPreferences,
                approvedLANEndpoints: self.approvedLANEndpoints
            ))
            self.sendRequestOnIOQueue(initRequest)
        }
    }

    func call(_ method: String, params: [String: PluginIPCValue]) async -> PluginIPCValue? {
        let request = PluginRPCRequest(requestID: UUID().uuidString, method: method, params: params)
        guard request.valid, !isTornDown else { return nil }
        let cancelled = PluginRPCCancellation()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                ioQueue.async {
                    guard !cancelled.isCancelled, !self.isTornDown, self.pendingRPC.count < PluginRPCRequest.maxPending else {
                        continuation.resume(returning: nil); return
                    }
                    self.pendingRPC[request.requestID] = continuation
                    self.sendRequestOnIOQueue(.rpcRequest(request))
                    self.ioQueue.asyncAfter(deadline: .now() + PluginRPCRequest.deadline) { [weak self] in
                        self?.endRPC(request.requestID)
                    }
                }
            }
        } onCancel: {
            cancelled.cancel()
            self.ioQueue.async { self.endRPC(request.requestID) }
        }
    }

    private func endRPC(_ id: String) {
        guard let continuation = pendingRPC.removeValue(forKey: id) else { return }
        sendRequestOnIOQueue(.rpcCancel(requestID: id))
        continuation.resume(returning: nil)
    }

    private func drainRPC() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let tasks = self.pendingRPC.values
            self.pendingRPC.removeAll()
            for task in tasks { task.resume(returning: nil) }
        }
    }

    func updateSnapshot(
        _ snapshot: PluginPlayerSnapshot,
        sessionID: UUID? = nil,
        playbackEpoch: UUID? = nil,
        windowID: Int? = nil
    ) {
        guard !isTornDown else { return }
        ioQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.sendRequestOnIOQueue(.updateSnapshot(.init(
                sessionID: sessionID,
                playbackEpoch: playbackEpoch ?? snapshot.playbackEpoch,
                windowID: windowID,
                snapshot: snapshot.ipcSnapshot
            )))
        }
    }

    func dispatchEvent(
        _ name: String,
        payload: [String: PluginSendableValue],
        sessionID: UUID? = nil,
        playbackEpoch: UUID? = nil,
        windowID: Int? = nil
    ) {
        guard !isTornDown else { return }
        guard approvedPermissions.contains("playback.read") else { return }
        ioQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            let seq = self.allocateSeq()
            self.armWatchdog(key: "seq:\(seq)", operation: "event:\(name)")
            self.sendRequestOnIOQueue(.dispatchEvent(.init(
                seq: seq,
                name: name,
                sessionID: sessionID,
                playbackEpoch: playbackEpoch,
                windowID: windowID,
                payload: payload.mapValues(\.ipcValue)
            )))
        }
    }

    func invokeMenuItem(
        id: String,
        sessionID: UUID? = nil,
        playbackEpoch: UUID? = nil,
        windowID: Int? = nil
    ) {
        guard !isTornDown else { return }
        guard approvedPermissions.contains("ui") else { return }
        ioQueue.async { [weak self] in
            guard let self, !self.isTornDown else { return }
            let seq = self.allocateSeq()
            self.armWatchdog(key: "seq:\(seq)", operation: "menu:\(id)")
            self.sendRequestOnIOQueue(.invokeMenuItem(.init(
                seq: seq,
                itemID: id,
                sessionID: sessionID,
                playbackEpoch: playbackEpoch,
                windowID: windowID
            )))
        }
    }

    /// 非阻塞立即停用：撤销宿主能力、关闭管道、`terminate()` 并在 50ms 后 `SIGKILL` 强杀。
    func teardown() {
        let (proc, pid, exitFlag, inP, outP, errP, pendingWatchdogs, pendingStart) = detachResourcesForTeardown()
        drainRPC()
        for work in pendingWatchdogs { work.cancel() }
        outP?.fileHandleForReading.readabilityHandler = nil
        try? inP?.fileHandleForWriting.close()
        try? outP?.fileHandleForReading.close()
        try? errP?.fileHandleForReading.close()

        if let pendingStart {
            Task { @MainActor in pendingStart(.success([])) }
        }
        if let proc, let pid, let exitFlag {
            PluginProcessTermination.terminateAndForceKill(proc, pid: pid, exitFlag: exitFlag, on: watchdogQueue)
        }
    }

    /// 因超时或异步回路强杀子进程。
    func forceKill(reason: PluginRuntimeError) {
        let (proc, pid, exitFlag, inP, outP, errP, pendingWatchdogs, pendingStart) = detachResourcesForTeardown()
        drainRPC()
        for work in pendingWatchdogs { work.cancel() }
        outP?.fileHandleForReading.readabilityHandler = nil
        try? inP?.fileHandleForWriting.close()
        try? outP?.fileHandleForReading.close()
        try? errP?.fileHandleForReading.close()

        if let proc, let pid, let exitFlag {
            PluginProcessTermination.terminateAndForceKill(proc, pid: pid, exitFlag: exitFlag, on: watchdogQueue)
        }

        if let pendingStart {
            Task { @MainActor in pendingStart(.failure(reason)) }
        }
    }

    // MARK: - Process Termination & Watchdog

    private func armWatchdog(key: String, operation: String) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isTornDown else { return }
            self.forceKill(reason: .executionTimedOut)
            let pluginID = self.manifest.id
            let instID = self.instanceID
            Task { @MainActor [weak manager = self.manager] in
                manager?.appendLog(
                    pluginID: pluginID,
                    instanceID: instID,
                    level: "error",
                    message: "插件执行超时（\(operation) 超过 \(PluginIPCLimits.executionBudgetMs) ms），已发送 SIGKILL 强杀子进程"
                )
                manager?.disableTimedOutPlugin(pluginID, instanceID: instID, error: PluginRuntimeError.executionTimedOut)
            }
        }

        stateLock.lock()
        guard !_isTornDown else {
            stateLock.unlock()
            return
        }
        watchdogs[key]?.cancel()
        watchdogs[key] = work
        stateLock.unlock()

        watchdogQueue.asyncAfter(
            deadline: .now() + .milliseconds(PluginIPCLimits.executionBudgetMs),
            execute: work
        )
    }

    private func cancelWatchdog(key: String) {
        stateLock.lock()
        let work = watchdogs.removeValue(forKey: key)
        stateLock.unlock()
        work?.cancel()
    }

    /// 在完成 session/epoch 校验与同代次动作去重之后，仅对放行的播放控制计入 3 秒滑动窗口熔断器。
    func evaluateControlDispatch(
        action: PluginControlAction,
        commandEpoch: UUID?,
        activeSessionEpoch: UUID?,
        dedupKey: String,
        dedupWindowNs: UInt64,
        lastActionUptimeByKey: inout [String: UInt64],
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> PluginControlDispatchDecision {
        stateLock.lock()
        defer { stateLock.unlock() }
        return PluginControlDispatchGate.evaluate(
            action: action,
            commandEpoch: commandEpoch,
            activeSessionEpoch: activeSessionEpoch,
            dedupKey: dedupKey,
            dedupWindowNs: dedupWindowNs,
            lastActionUptimeByKey: &lastActionUptimeByKey,
            loopBreaker: &controlLoopBreaker,
            nowNs: nowNs
        )
    }

    private func allocateSeq() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        let val = nextSeq
        nextSeq += 1
        return val
    }

    private func takeStartCompletion() -> (@MainActor @Sendable (Result<[PluginMenuItem], Error>) -> Void)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let c = startCompletion
        startCompletion = nil
        return c
    }

    private func detachResourcesForTeardown() -> (
        Process?,
        Int32?,
        PluginProcessExitFlag?,
        Pipe?,
        Pipe?,
        Pipe?,
        [DispatchWorkItem],
        (@MainActor @Sendable (Result<[PluginMenuItem], Error>) -> Void)?
    ) {
        stateLock.lock()
        defer { stateLock.unlock() }
        _isTornDown = true
        let proc = process
        let pid = _childPID
        let exitFlag = processExitFlag
        let inP = stdinPipe
        let outP = stdoutPipe
        let errP = stderrPipe
        let items = Array(watchdogs.values)
        let pendingStart = startCompletion

        process = nil
        processExitFlag = nil
        _childPID = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
        watchdogs.removeAll()
        startCompletion = nil
        controlLoopBreaker.reset()
        return (proc, pid, exitFlag, inP, outP, errP, items, pendingStart)
    }

    private func cleanupAfterExit() {
        stateLock.lock()
        _isTornDown = true
        let items = Array(watchdogs.values)
        watchdogs.removeAll()
        let outP = stdoutPipe
        let inP = stdinPipe
        let errP = stderrPipe
        stdoutPipe = nil
        stdinPipe = nil
        stderrPipe = nil
        process = nil
        processExitFlag = nil
        _childPID = nil
        stateLock.unlock()

        drainRPC()
        for work in items { work.cancel() }
        outP?.fileHandleForReading.readabilityHandler = nil
        try? inP?.fileHandleForWriting.close()
        try? outP?.fileHandleForReading.close()
        try? errP?.fileHandleForReading.close()
    }

    // MARK: - IPC I/O (Always on ioQueue)

    private func sendRequestOnIOQueue(_ request: PluginHostRequest) {
        stateLock.lock()
        guard !_isTornDown, let handle = stdinPipe?.fileHandleForWriting else {
            stateLock.unlock()
            return
        }
        stateLock.unlock()

        guard var data = try? encoder.encode(request) else { return }
        data.append(0x0A)
        do {
            try handle.write(contentsOf: data)
        } catch {
            // 管道已关闭，子进程可能已退出
        }
    }

    private func consumeStdoutData(_ data: Data) {
        guard !isTornDown else { return }
        stdoutBuffer.append(data)

        while let newlineIdx = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer.subdata(in: 0..<newlineIdx)
            stdoutBuffer.removeSubrange(0...newlineIdx)
            guard !lineData.isEmpty else { continue }
            guard lineData.count <= PluginIPCLimits.maxStdoutLineBytes else {
                continue
            }
            if let event = try? decoder.decode(PluginHostEvent.self, from: lineData) {
                handleHelperEvent(event)
            }
        }

        if stdoutBuffer.count > PluginIPCLimits.maxStdoutLineBytes {
            stdoutBuffer.removeAll(keepingCapacity: false)
            forceKill(reason: .scriptException("子进程输出超过 IPC 缓冲区上限"))
        }
    }

    private func handleHelperEvent(_ event: PluginHostEvent) {
        guard !isTornDown else { return }
        let pluginID = manifest.id
        let instID = instanceID

        switch event {
        case .initialized(let payload):
            cancelWatchdog(key: "init")
            let completion = takeStartCompletion()
            if payload.ok {
                let items = payload.menuItems.map(PluginMenuItem.init(ipcItem:))
                if let completion {
                    Task { @MainActor in completion(.success(items)) }
                }
            } else {
                let message = payload.error ?? "插件初始化失败"
                teardown()
                if let completion {
                    Task { @MainActor in completion(.failure(PluginRuntimeError.scriptException(message))) }
                }
            }

        case .ack(let seq):
            cancelWatchdog(key: "seq:\(seq)")

        case .timerBusy(let op):
            armWatchdog(key: "timer:\(op)", operation: op)

        case .timerIdle(let op):
            cancelWatchdog(key: "timer:\(op)")

        case .control(let payload):
            guard payload.instanceID == instID.uuidString else { return }
            guard approvedPermissions.contains(payload.action.requiredPermission) else { return }
            Task { @MainActor [weak manager = self.manager] in
                manager?.handleControlCommand(pluginID: pluginID, instanceID: instID, payload: payload)
            }

        case .menuUpdated(let ipcItems):
            guard approvedPermissions.contains("ui") else { return }
            let items = ipcItems.map(PluginMenuItem.init(ipcItem:))
            Task { @MainActor [weak manager = self.manager] in
                manager?.updateMenuItems(for: pluginID, instanceID: instID, items: items)
            }

        case .setPreference(let pref):
            guard approvedPermissions.contains("preferences") else { return }
            Task { @MainActor [weak manager = self.manager] in
                manager?.setPreference(for: pluginID, instanceID: instID, key: pref.key, value: pref.value)
            }

        case .rpcResponse(let response):
            let value = response.error == nil && ((try? encoder.encode(response).count) ?? Int.max) <= PluginRPCRequest.maxBytes + 256
                ? response.result : nil
            pendingRPC.removeValue(forKey: response.requestID)?.resume(returning: value)

        case .rpcRequest(let request):
            guard request.valid, pluginRequestBudget.consume(nowNs: DispatchTime.now().uptimeNanoseconds) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let response = self.manager?.handlePluginRPC(request, pluginID: pluginID, instanceID: instID)
                    ?? PluginRPCResponse(requestID: request.requestID, error: "插件已停用")
                self.ioQueue.async { self.sendRequestOnIOQueue(.rpcResponse(response)) }
            }

        case .extensions(let entries):
            Task { @MainActor [weak manager = self.manager] in
                manager?.updateExtensions(entries, pluginID: pluginID, instanceID: instID)
            }

        case .log(let logPayload):
            Task { @MainActor [weak manager = self.manager] in
                manager?.appendLog(
                    pluginID: pluginID,
                    instanceID: instID,
                    level: logPayload.level,
                    message: logPayload.message
                )
            }
        }
    }

    // MARK: - Path Containment Guard

    static func isStrictlyContained(_ childURL: URL, inside parentURL: URL) -> Bool {
        let resolvedParent = parentURL.resolvingSymlinksInPath().standardizedFileURL
        let resolvedChild = childURL.resolvingSymlinksInPath().standardizedFileURL
        let parentPath = resolvedParent.path.hasSuffix("/") ? resolvedParent.path : resolvedParent.path + "/"
        return resolvedChild.path.hasPrefix(parentPath)
    }
}
