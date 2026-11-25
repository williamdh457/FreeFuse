import Darwin
import Foundation

/// 插件 IPC 常量限制（宿主与 `FreeFusePluginHost` 共享）。
enum PluginIPCLimits {
    static let maxScriptBytes = 512 * 1024
    static let maxRequestBodyBytes = 64 * 1024
    static let maxResponseBodyBytes = 1024 * 1024
    static let maxConcurrentRequests = 4
    static let maxConcurrentDNSLookups = 4
    static let maxRedirectHops = 3
    static let requestTimeoutSeconds: TimeInterval = 15
    static let executionBudgetMs = 500
    static let sigkillGraceMs = 50
    static let maxStdinLineBytes = 2 * 1024 * 1024
    static let maxStdoutLineBytes = 256 * 1024

    // Helper 端 IPC 发送前令牌桶限流，防止单次回调海量创建宿主主线程任务
    static let controlIPCMaxBurst = 20
    static let controlIPCRefillPerSecond: Double = 20
    static let logIPCMaxBurst = 30
    static let logIPCRefillPerSecond: Double = 30
    static let preferenceIPCMaxBurst = 20
    static let preferenceIPCRefillPerSecond: Double = 20
    static let menuIPCMaxBurst = 10
    static let menuIPCRefillPerSecond: Double = 5
    static let menuUpdateCoalesceMs = 50
    static let ipcThrottleNoticeIntervalNs: UInt64 = 1_000_000_000

    // 低频跨事件回路抑制（3 秒滑动窗口内同一插件超过 5 次 seek/播放控制即自动熔断）
    static let crossEventLoopWindowNs: UInt64 = 3_000_000_000
    static let crossEventLoopMaxControls = 5
}

/// 轻量令牌桶限流器（用于 Helper 端 IPC 发送前配额控制）。
struct PluginIPCTokenBucket: Sendable {
    let capacity: Double
    let refillPerSecond: Double
    private var tokens: Double
    private var lastRefillNs: UInt64

    init(
        capacity: Int,
        refillPerSecond: Double,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        self.capacity = max(1, Double(capacity))
        self.refillPerSecond = max(0, refillPerSecond)
        self.tokens = self.capacity
        self.lastRefillNs = nowNs
    }

    mutating func consume(
        cost: Double = 1.0,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        if nowNs > lastRefillNs {
            let elapsedSec = Double(nowNs - lastRefillNs) / 1_000_000_000.0
            tokens = min(capacity, tokens + elapsedSec * refillPerSecond)
            lastRefillNs = nowNs
        }
        guard tokens >= cost else {
            return false
        }
        tokens -= cost
        return true
    }

    /// 返回距离令牌补充至满足 `cost` 所需的等待时间（秒）；若当前已足够则返回 0。
    mutating func secondsUntilAvailable(
        cost: Double = 1.0,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> TimeInterval {
        if nowNs > lastRefillNs {
            let elapsedSec = Double(nowNs - lastRefillNs) / 1_000_000_000.0
            tokens = min(capacity, tokens + elapsedSec * refillPerSecond)
            lastRefillNs = nowNs
        }
        if tokens >= cost {
            return 0
        }
        guard refillPerSecond > 0 else {
            return .infinity
        }
        return (cost - tokens) / refillPerSecond
    }
}

/// 播放代次校验结果（宿主消费插件控制命令前必须通过）。
enum PluginControlEpochDecision: Equatable, Sendable {
    case allow
    case rejectMissingEpoch
    case rejectSessionNotFound
    case rejectStaleEpoch(expected: UUID, actual: UUID)
}

/// 播放代次门控逻辑（供 `PluginManager` 与沙盒测试共享）。
enum PluginPlaybackSessionGate {
    static func validate(
        commandEpoch: UUID?,
        activeSessionEpoch: UUID?
    ) -> PluginControlEpochDecision {
        guard let commandEpoch else {
            return .rejectMissingEpoch
        }
        guard let activeSessionEpoch else {
            return .rejectSessionNotFound
        }
        guard activeSessionEpoch == commandEpoch else {
            return .rejectStaleEpoch(expected: activeSessionEpoch, actual: commandEpoch)
        }
        return .allow
    }
}

/// 事件生产端代次校验（供 `PluginManager.emit(..., expectedEpoch:)` 与沙盒测试共享）。
enum PluginEventEmissionGate {
    static func shouldEmit(
        expectedEpoch: UUID?,
        playerEpoch: UUID?,
        registeredSessionEpoch: UUID?,
        isSessionActive: Bool
    ) -> Bool {
        guard let expectedEpoch else {
            return true
        }
        guard isSessionActive, let playerEpoch else {
            return false
        }
        guard expectedEpoch == playerEpoch else {
            return false
        }
        if let registeredSessionEpoch, registeredSessionEpoch != expectedEpoch {
            return false
        }
        return true
    }
}

/// 低频跨事件回路抑制器：3 秒滑动窗口内同一插件触发超过 5 次 `seek`/播放控制即自动熔断。
struct PluginControlLoopBreaker: Sendable {
    let windowNs: UInt64
    let maxCommandsInWindow: Int
    private var timestamps: [UInt64] = []

    init(
        windowNs: UInt64 = PluginIPCLimits.crossEventLoopWindowNs,
        maxCommandsInWindow: Int = PluginIPCLimits.crossEventLoopMaxControls
    ) {
        self.windowNs = windowNs
        self.maxCommandsInWindow = max(1, maxCommandsInWindow)
    }

    /// 记录一次播放控制命令；返回 `true` 表示超过滑动窗口上限、应立即熔断。
    mutating func recordAndCheckTripped(
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        timestamps.removeAll { nowNs >= $0 && nowNs &- $0 > windowNs }
        timestamps.append(nowNs)
        return timestamps.count > maxCommandsInWindow
    }

    mutating func reset() {
        timestamps.removeAll(keepingCapacity: false)
    }
}

/// 播放控制命令门控决策（先校验 session/epoch，再去重，最后仅对放行的播放控制计入 3 秒熔断器）。
enum PluginControlDispatchDecision: Equatable, Sendable {
    case allow
    case rejectEpoch(PluginControlEpochDecision)
    case deduplicated
    case circuitTripped
}

/// 播放控制门控（供 `PluginManager`/`PluginRuntime` 与沙盒测试共享）。
/// 保证过期 epoch 的被拒绝指令与去重丢弃的指令绝不计入 3 秒滑动窗口熔断器。
enum PluginControlDispatchGate {
    static func evaluate(
        action: PluginControlAction,
        commandEpoch: UUID?,
        activeSessionEpoch: UUID?,
        dedupKey: String,
        dedupWindowNs: UInt64,
        lastActionUptimeByKey: inout [String: UInt64],
        loopBreaker: inout PluginControlLoopBreaker,
        nowNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> PluginControlDispatchDecision {
        let epochDecision = PluginPlaybackSessionGate.validate(
            commandEpoch: commandEpoch,
            activeSessionEpoch: activeSessionEpoch
        )
        guard epochDecision == .allow else {
            return .rejectEpoch(epochDecision)
        }
        if action.throttleKind != "showOSD",
           let last = lastActionUptimeByKey[dedupKey],
           nowNs >= last,
           nowNs &- last < dedupWindowNs {
            return .deduplicated
        }
        lastActionUptimeByKey[dedupKey] = nowNs
        if action.isPlaybackControl, loopBreaker.recordAndCheckTripped(nowNs: nowNs) {
            return .circuitTripped
        }
        return .allow
    }
}

/// 插件实例日志隔离校验（供 `PluginManager.appendLog(pluginID:instanceID:...)` 与沙盒测试共享）。
enum PluginInstanceLogGate {
    static func shouldAccept(
        activeInstanceID: UUID?,
        senderInstanceID: UUID
    ) -> Bool {
        guard let activeInstanceID else { return false }
        return activeInstanceID == senderInstanceID
    }
}

/// 线程安全的子进程退出标记：由 `Process.terminationHandler` 置位，消除延迟 `SIGKILL` 时的 PID 复用风险。
final class PluginProcessExitFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _hasExited = false

    var hasExited: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _hasExited
    }

    func markExited() {
        lock.lock()
        _hasExited = true
        lock.unlock()
    }

    /// 在退出状态锁保护下执行临界区；若子进程已标记退出则直接返回 `false`。
    @discardableResult
    func withUnexitedLock(_ body: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !_hasExited else { return false }
        body()
        return true
    }
}

/// 安全的子进程终止与延迟强杀：在锁保护下联合检查 `!exitFlag.hasExited && proc.isRunning`，绝不使用 `kill(pid, 0)` 或原始 `waitpid`。
enum PluginProcessTermination {
    static func terminateAndForceKill(
        _ proc: Process,
        pid: Int32,
        exitFlag: PluginProcessExitFlag,
        on queue: DispatchQueue,
        graceMs: Int = PluginIPCLimits.sigkillGraceMs,
        killHandler: @escaping @Sendable (Int32, Int32) -> Int32 = { Darwin.kill($0, $1) }
    ) {
        guard pid > 0 else { return }
        let initiated = exitFlag.withUnexitedLock {
            if proc.isRunning {
                proc.terminate()
            }
        }
        guard initiated else { return }

        queue.asyncAfter(deadline: .now() + .milliseconds(graceMs)) {
            exitFlag.withUnexitedLock {
                guard proc.isRunning else { return }
                let currentPID = proc.processIdentifier
                guard currentPID > 0, currentPID == pid else { return }
                _ = killHandler(currentPID, SIGKILL)
            }
        }
    }
}

/// 可在宿主与独立 Helper 进程间编解码的轻量 JSON 值类型。
enum PluginIPCValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([PluginIPCValue])
    case dictionary([String: PluginIPCValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let arr = try? container.decode([PluginIPCValue].self) {
            self = .array(arr)
        } else if let dict = try? container.decode([String: PluginIPCValue].self) {
            self = .dictionary(dict)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported PluginIPCValue")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let arr):
            try container.encode(arr)
        case .dictionary(let dict):
            try container.encode(dict)
        }
    }

    init?(foundationObject value: Any) {
        switch value {
        case let v as PluginIPCValue:
            self = v
        case let v as NSNumber:
            if CFGetTypeID(v) == CFBooleanGetTypeID() {
                self = .bool(v.boolValue)
            } else if floor(v.doubleValue) == v.doubleValue,
                      v.doubleValue >= Double(Int.min),
                      v.doubleValue <= Double(Int.max) {
                self = .int(v.intValue)
            } else {
                self = .double(v.doubleValue)
            }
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
            self = .array(v.compactMap { PluginIPCValue(foundationObject: $0) })
        case let v as [String: Any]:
            var dict: [String: PluginIPCValue] = [:]
            for (k, item) in v {
                if let converted = PluginIPCValue(foundationObject: item) {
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
}

/// 跨进程传递的播放器只读快照。
struct PluginIPCPlayerSnapshot: Codable, Sendable, Equatable {
    struct AudioTrack: Codable, Sendable, Equatable {
        let id: String
        let title: String
        let detail: String
        let index: Int?
    }

    struct SubtitleTrack: Codable, Sendable, Equatable {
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
}

/// 跨进程传递的菜单项。
struct PluginIPCMenuItem: Codable, Sendable, Equatable {
    let id: String
    let pluginID: String
    let title: String
}

enum PluginLANPolicy {
    static func isExactEndpoint(_ value: String) -> Bool {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let port = UInt16(parts[1]), port > 0, String(port) == parts[1] else { return false }
        let address = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        let octets = address.compactMap { part in UInt8(part).flatMap { String($0) == part ? $0 : nil } }
        guard address.count == 4, octets.count == 4 else { return false }
        switch octets[0] {
        case 10, 127: return true
        case 172: return (16...31).contains(octets[1])
        case 192: return octets[1] == 168
        default: return false
        }
    }
}

struct PluginRPCRequest: Codable, Sendable {
    let requestID: String
    let method: String
    let params: [String: PluginIPCValue]

    static let maxPending = 16
    static let maxBytes = 64 * 1024
    static let deadline: TimeInterval = 2

    static func validIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 96 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }

    var valid: Bool {
        Self.validIdentifier(requestID) && Self.validIdentifier(method)
            && ((try? JSONEncoder().encode(params).count) ?? Int.max) <= Self.maxBytes
    }
}

struct PluginRPCResponse: Codable, Sendable {
    let requestID: String
    let result: PluginIPCValue?
    let error: String?
    let ok: Bool?

    init(requestID: String, result: PluginIPCValue? = nil, error: String? = nil) {
        self.requestID = requestID
        self.result = result
        self.error = error
        ok = error == nil
    }
}

enum PluginExtensionKind: String, Codable, Sendable, CaseIterable {
    case source, metadata, subtitle, danmaku, panel

    var permission: String {
        switch self {
        case .source: "source.read"
        case .metadata: "metadata.provide"
        case .subtitle: "subtitle.provide"
        case .danmaku: "danmaku.provide"
        case .panel: "ui.panel"
        }
    }

    var operations: [String] {
        switch self {
        case .source: ["list", "resolve", "read"]
        case .metadata: ["search"]
        case .subtitle: ["search", "download"]
        case .danmaku: ["fetch"]
        case .panel: ["update"]
        }
    }
}

struct PluginExtensionDescriptor: Codable, Sendable, Hashable {
    struct Field: Codable, Sendable, Hashable, Identifiable {
        var id: String { key }
        let key: String
        let label: String
        let type: Kind
        enum Kind: String, Codable, Sendable { case string, boolean, number, secret }
    }

    let kind: PluginExtensionKind
    let id: String
    let title: String
    let operations: [String]
    let fields: [Field]

    func method(_ operation: String) -> String { "ext.\(kind.rawValue).\(id).\(operation)" }

    var valid: Bool {
        id.utf8.count <= 48 && PluginRPCRequest.validIdentifier(id) && !title.isEmpty && title.count <= 100
            && Set(operations).count == operations.count && operations.allSatisfy(kind.operations.contains)
            && (kind == .panel || kind.operations.first.map(operations.contains) == true)
            && fields.count <= 16 && Set(fields.map(\.key)).count == fields.count
            && (kind == .panel || fields.isEmpty)
            && fields.allSatisfy { PluginRPCRequest.validIdentifier($0.key) && !$0.label.isEmpty && $0.label.count <= 100 }
    }
}

/// 宿主 -> Helper 的 IPC 请求。
enum PluginHostRequest: Codable, Sendable {
    struct InitializePayload: Codable, Sendable {
        let pluginID: String
        let instanceID: String
        let entryName: String
        let scriptBase64: String
        let approvedPermissions: [String]
        let initialSnapshot: PluginIPCPlayerSnapshot
        let initialSessionID: UUID?
        let initialPlaybackEpoch: UUID?
        let initialWindowID: Int?
        let initialPreferences: [String: PluginIPCValue]
        var approvedLANEndpoints: [String]? = nil
    }

    struct SnapshotPayload: Codable, Sendable {
        let sessionID: UUID?
        let playbackEpoch: UUID?
        let windowID: Int?
        let snapshot: PluginIPCPlayerSnapshot
    }

    struct EventPayload: Codable, Sendable {
        let seq: Int
        let name: String
        let sessionID: UUID?
        let playbackEpoch: UUID?
        let windowID: Int?
        let payload: [String: PluginIPCValue]
    }

    struct MenuInvokePayload: Codable, Sendable {
        let seq: Int
        let itemID: String
        let sessionID: UUID?
        let playbackEpoch: UUID?
        let windowID: Int?
    }

    case initialize(InitializePayload)
    case updateSnapshot(SnapshotPayload)
    case dispatchEvent(EventPayload)
    case invokeMenuItem(MenuInvokePayload)
    case rpcRequest(PluginRPCRequest)
    case rpcResponse(PluginRPCResponse)
    case rpcCancel(requestID: String)
    case shutdown
}

/// 插件向宿主发起的控制命令。
enum PluginControlAction: Codable, Sendable, Equatable {
    case playPause
    case seek(seconds: Double)
    case setRate(Double)
    case setVolume(Double)
    case skip(forward: Bool)
    case next
    case previous
    case screenshot
    case toggleABLoop
    case selectAudio(index: Int?)
    case selectSubtitle(id: String?)
    case showOSD(symbol: String, text: String)

    /// 该控制命令所需的细粒度权限。
    var requiredPermission: String {
        switch self {
        case .screenshot:
            return "screenshot"
        case .showOSD:
            return "ui"
        case .playPause, .seek, .setRate, .setVolume, .skip, .next, .previous, .toggleABLoop, .selectAudio, .selectSubtitle:
            return "playback.control"
        }
    }

    /// 是否属于 `seek`/播放控制类命令（纳入低频跨事件回路滑动窗口熔断）。
    var isPlaybackControl: Bool {
        requiredPermission == "playback.control"
    }

    /// 动作类别键（用于按会话限流/去重）。
    var throttleKind: String {
        switch self {
        case .playPause: return "playPause"
        case .seek: return "seek"
        case .setRate: return "setRate"
        case .setVolume: return "setVolume"
        case .skip: return "skip"
        case .next: return "next"
        case .previous: return "previous"
        case .screenshot: return "screenshot"
        case .toggleABLoop: return "toggleABLoop"
        case .selectAudio: return "selectAudio"
        case .selectSubtitle: return "selectSubtitle"
        case .showOSD: return "showOSD"
        }
    }
}

/// Helper -> 宿主 的 IPC 事件。
enum PluginHostEvent: Codable, Sendable {
    struct ControlPayload: Codable, Sendable {
        let instanceID: String
        let sessionID: UUID?
        let playbackEpoch: UUID?
        let windowID: Int?
        let action: PluginControlAction
    }

    struct InitializedPayload: Codable, Sendable {
        let ok: Bool
        let menuItems: [PluginIPCMenuItem]
        let error: String?
    }

    struct PreferencePayload: Codable, Sendable {
        let key: String
        let value: PluginIPCValue?
    }

    struct LogPayload: Codable, Sendable {
        let level: String
        let message: String
    }

    case initialized(InitializedPayload)
    case ack(seq: Int)
    case control(ControlPayload)
    case menuUpdated([PluginIPCMenuItem])
    case setPreference(PreferencePayload)
    case log(LogPayload)
    case timerBusy(operation: String)
    case timerIdle(operation: String)
    case rpcRequest(PluginRPCRequest)
    case rpcResponse(PluginRPCResponse)
    case extensions([PluginExtensionDescriptor])
}
