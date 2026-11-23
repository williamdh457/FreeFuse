import CoreAudio
import Foundation

/// Status report for CoreAudio HAL sample-rate matching and exclusive hog mode.
public struct HiFiOutputStatus: Equatable, Sendable {
    public var deviceName: String
    public var sourceRateHz: Double
    public var hardwareRateHz: Double
    public var matched: Bool
    public var exclusive: Bool
    public var note: String

    public init(
        deviceName: String,
        sourceRateHz: Double,
        hardwareRateHz: Double,
        matched: Bool,
        exclusive: Bool,
        note: String
    ) {
        self.deviceName = deviceName
        self.sourceRateHz = sourceRateHz
        self.hardwareRateHz = hardwareRateHz
        self.matched = matched
        self.exclusive = exclusive
        self.note = note
    }
}

/// Abstraction over CoreAudio HAL calls for dependency injection and deterministic testing.
public protocol CoreAudioHALBackend: AnyObject, Sendable {
    func defaultOutputDeviceID() -> AudioDeviceID?
    func deviceName(for deviceID: AudioDeviceID) -> String?
    func nominalSampleRate(for deviceID: AudioDeviceID) -> Double?
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool
    func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>]
    func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t?
    func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool
    func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool
    func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject?
    func removeDefaultOutputDeviceListener(_ token: AnyObject)
}

/// Default CoreAudio HAL backend backed by system AudioObject APIs.
public final class SystemCoreAudioHAL: CoreAudioHALBackend, @unchecked Sendable {
    private final class ListenerToken {
        let block: AudioObjectPropertyListenerBlock
        let queue: DispatchQueue
        init(block: @escaping AudioObjectPropertyListenerBlock, queue: DispatchQueue) {
            self.block = block
            self.queue = queue
        }
    }

    public init() {}

    public func defaultOutputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyData(sysObj, &addr, 0, nil, &size, &deviceID) == noErr,
              deviceID != kAudioObjectUnknown else {
            return nil
        }
        return deviceID
    }

    public func deviceName(for deviceID: AudioDeviceID) -> String? {
        var nameRef: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &nameRef) == noErr,
              let retained = nameRef?.takeRetainedValue() else {
            return nil
        }
        return retained as String
    }

    public func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr,
              rate.isFinite, rate > 0 else {
            return nil
        }
        return rate
    }

    public func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool {
        var newRate: Float64 = rate
        let size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &addr, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &newRate) == noErr
    }

    public func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyAvailableNominalSampleRates,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr,
              size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioValueRange>.stride
        guard count > 0 else { return [] }
        var ranges = [AudioValueRange](repeating: AudioValueRange(), count: count)
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &ranges) == noErr else {
            return []
        }
        return ranges.compactMap { r in
            guard r.mMinimum.isFinite, r.mMaximum.isFinite, r.mMinimum <= r.mMaximum else {
                return nil
            }
            return r.mMinimum...r.mMaximum
        }
    }

    public func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? {
        var pid: pid_t = -1
        var size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &pid) == noErr else {
            return nil
        }
        return pid
    }

    public func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        return AudioObjectIsPropertySettable(deviceID, &addr, &isSettable) == noErr && isSettable.boolValue
    }

    public func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool {
        var value = pid
        let size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &value) == noErr
    }

    public func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let queue = DispatchQueue.global(qos: .utility)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            handler()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            queue,
            block
        )
        guard status == noErr else { return nil }
        return ListenerToken(block: block, queue: queue)
    }

    public func removeDefaultOutputDeviceListener(_ token: AnyObject) {
        guard let t = token as? ListenerToken else { return }
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            t.queue,
            t.block
        )
    }
}

/// Manages CoreAudio HAL default output sample-rate matching and optional exclusive hog mode.
public final class CoreAudioHardwareControl: @unchecked Sendable {
    public var onDefaultOutputDeviceChange: (@Sendable () -> Void)?

    private let hal: CoreAudioHALBackend
    private let lock = NSLock()
    private var savedRatesByDevice: [AudioDeviceID: (original: Double, applied: Double)] = [:]
    private var ownedHogDevices: Set<AudioDeviceID> = []
    private var defaultDeviceListenerToken: AnyObject?

    internal var managedRateDeviceIDs: Set<AudioDeviceID> {
        lock.lock()
        defer { lock.unlock() }
        return Set(savedRatesByDevice.keys)
    }

    internal var managedHogDeviceIDs: Set<AudioDeviceID> {
        lock.lock()
        defer { lock.unlock() }
        return ownedHogDevices
    }

    public init(hal: CoreAudioHALBackend = SystemCoreAudioHAL()) {
        self.hal = hal
        self.defaultDeviceListenerToken = hal.addDefaultOutputDeviceListener { [weak self] in
            self?.handleDefaultOutputDeviceChanged()
        }
    }

    deinit {
        if let token = defaultDeviceListenerToken {
            hal.removeDefaultOutputDeviceListener(token)
        }
        restore()
    }

    /// Selects the best supported sample rate: exact match within 1 Hz first, then 2x/4x integer multiples.
    public static func bestMatchingSampleRate(
        targetHz: Double,
        supportedRanges: [ClosedRange<Double>]
    ) -> Double? {
        guard targetHz.isFinite, targetHz > 0, !supportedRanges.isEmpty else {
            return nil
        }
        if let exact = findRate(targetHz, in: supportedRanges) {
            return exact
        }
        for mult in [2.0, 4.0] {
            if let scaled = findRate(targetHz * mult, in: supportedRanges) {
                return scaled
            }
        }
        return nil
    }

    private static func findRate(_ rate: Double, in ranges: [ClosedRange<Double>]) -> Double? {
        for range in ranges {
            if range.contains(rate) {
                return rate
            }
            if abs(range.lowerBound - rate) <= 1.0 {
                return range.lowerBound
            }
            if abs(range.upperBound - rate) <= 1.0 {
                return range.upperBound
            }
        }
        return nil
    }

    /// Queries the current default audio output device, its nominal sample rate, and supported rate ranges.
    public func defaultOutputDeviceInfo() -> (
        id: AudioDeviceID,
        name: String,
        currentRate: Double,
        supportedRanges: [ClosedRange<Double>]
    )? {
        guard let deviceID = hal.defaultOutputDeviceID() else {
            return nil
        }
        let name = hal.deviceName(for: deviceID) ?? "默认音频设备"
        let currentRate = hal.nominalSampleRate(for: deviceID) ?? 0
        let ranges = hal.supportedSampleRates(for: deviceID)
        return (deviceID, name, currentRate, ranges)
    }

    /// Reads the current hog mode owner PID on the given device (`-1` means unowned).
    public func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? {
        hal.hogOwnerPID(on: deviceID)
    }

    /// Attempts to match the hardware output sample rate to `targetHz` and optionally acquire exclusive hog mode.
    @discardableResult
    public func matchSampleRate(_ targetHz: Double, exclusive: Bool = false) -> HiFiOutputStatus {
        lock.lock()
        defer { lock.unlock() }

        guard let info = defaultOutputDeviceInfo() else {
            return HiFiOutputStatus(
                deviceName: "未知设备",
                sourceRateHz: targetHz,
                hardwareRateHz: 0,
                matched: false,
                exclusive: false,
                note: "未找到默认音频输出设备"
            )
        }

        // Attempt to restore any previously managed devices other than the current default
        // without clobbering entries that fail to restore.
        restoreDevicesLocked(excluding: info.id)

        var hardwareRate = info.currentRate
        var matched = false
        var notes: [String] = []

        if let desiredRate = Self.bestMatchingSampleRate(
            targetHz: targetHz,
            supportedRanges: info.supportedRanges
        ) {
            if info.currentRate > 0, abs(desiredRate - info.currentRate) <= 1.0 {
                matched = true
                hardwareRate = info.currentRate
                if let existing = savedRatesByDevice[info.id] {
                    if abs(info.currentRate - existing.original) <= 1.0 {
                        savedRatesByDevice.removeValue(forKey: info.id)
                    } else {
                        savedRatesByDevice[info.id] = (original: existing.original, applied: info.currentRate)
                    }
                }
                notes.append("采样率已匹配")
            } else {
                let originalRate = savedRatesByDevice[info.id]?.original ?? (info.currentRate > 0 ? info.currentRate : nil)
                if hal.setNominalSampleRate(desiredRate, on: info.id) {
                    if let actual = hal.nominalSampleRate(for: info.id) {
                        hardwareRate = actual
                        matched = abs(actual - desiredRate) <= 1.0
                        if let orig = originalRate {
                            if abs(actual - orig) <= 1.0 {
                                savedRatesByDevice.removeValue(forKey: info.id)
                            } else {
                                savedRatesByDevice[info.id] = (original: orig, applied: actual)
                            }
                        }
                        notes.append(matched ? "已切换设备采样率" : "设备未确认目标采样率")
                    } else {
                        matched = false
                        if let orig = originalRate {
                            savedRatesByDevice[info.id] = (original: orig, applied: desiredRate)
                        }
                        notes.append("读取设备采样率失败")
                    }
                } else {
                    notes.append("设置设备采样率失败")
                }
            }
        } else {
            notes.append("设备不支持该采样率")
        }

        var exclusiveActive = false
        if exclusive {
            let (acquired, hogNote) = acquireHogModeLocked(on: info.id)
            exclusiveActive = acquired
            notes.append(hogNote)
        } else if ownedHogDevices.contains(info.id) {
            releaseHogModeLocked(on: info.id)
        }

        return HiFiOutputStatus(
            deviceName: info.name,
            sourceRateHz: targetHz,
            hardwareRateHz: hardwareRate,
            matched: matched,
            exclusive: exclusiveActive,
            note: notes.joined(separator: "；")
        )
    }

    /// Restores the original hardware sample rate and releases hog mode on all managed devices.
    public func restore() {
        lock.lock()
        defer { lock.unlock() }
        restoreDevicesLocked(excluding: nil)
    }

    // MARK: - Private HAL Helpers

    private func handleDefaultOutputDeviceChanged() {
        lock.lock()
        let currentDefault = hal.defaultOutputDeviceID()
        restoreDevicesLocked(excluding: currentDefault)
        let cb = onDefaultOutputDeviceChange
        lock.unlock()
        cb?()
    }

    private func restoreDevicesLocked(excluding excludedID: AudioDeviceID?) {
        let hogDevices = Array(ownedHogDevices)
        for devID in hogDevices where devID != excludedID {
            releaseHogModeLocked(on: devID)
        }
        let rateDevices = Array(savedRatesByDevice.keys)
        for devID in rateDevices where devID != excludedID {
            restoreSampleRateLocked(on: devID)
        }
    }

    private func restoreSampleRateLocked(on deviceID: AudioDeviceID) {
        guard let record = savedRatesByDevice[deviceID], record.original > 0 else {
            savedRatesByDevice.removeValue(forKey: deviceID)
            return
        }
        guard let current = hal.nominalSampleRate(for: deviceID) else {
            NSLog("CoreAudioHardwareControl: unable to read sample rate on device %u during restore; retaining saved record", deviceID)
            return
        }
        if abs(current - record.original) <= 1.0 {
            savedRatesByDevice.removeValue(forKey: deviceID)
            return
        }
        if abs(current - record.applied) > 1.0 {
            // External software changed the rate away from what we applied; do not clobber it.
            savedRatesByDevice.removeValue(forKey: deviceID)
            return
        }
        guard hal.setNominalSampleRate(record.original, on: deviceID) else {
            NSLog("CoreAudioHardwareControl: failed to restore sample rate %.1f on device %u", record.original, deviceID)
            return
        }
        guard let after = hal.nominalSampleRate(for: deviceID), abs(after - record.original) <= 1.0 else {
            NSLog("CoreAudioHardwareControl: unconfirmed sample rate restore on device %u; retaining saved record", deviceID)
            return
        }
        savedRatesByDevice.removeValue(forKey: deviceID)
    }

    private func releaseHogModeLocked(on deviceID: AudioDeviceID) {
        guard ownedHogDevices.contains(deviceID) else { return }
        let selfPID = getpid()
        guard let owner = hal.hogOwnerPID(on: deviceID) else {
            NSLog("CoreAudioHardwareControl: unable to read hog owner on device %u during release; retaining lease", deviceID)
            return
        }
        guard owner == selfPID else {
            ownedHogDevices.remove(deviceID)
            return
        }
        guard hal.setHogOwnerPID(-1, on: deviceID) else {
            NSLog("CoreAudioHardwareControl: failed to write -1 to release hog mode on device %u; retaining lease", deviceID)
            return
        }
        guard let after = hal.hogOwnerPID(on: deviceID), after != selfPID else {
            NSLog("CoreAudioHardwareControl: hog release unconfirmed on device %u; retaining lease", deviceID)
            return
        }
        ownedHogDevices.remove(deviceID)
    }

    private func acquireHogModeLocked(on deviceID: AudioDeviceID) -> (active: Bool, note: String) {
        let selfPID = getpid()
        if ownedHogDevices.contains(deviceID) {
            guard let owner = hal.hogOwnerPID(on: deviceID) else {
                return (false, "独占模式状态读取失败，已回退共享模式")
            }
            if owner == selfPID {
                return (true, "已启用独占模式")
            }
            ownedHogDevices.remove(deviceID)
        }

        guard let currentOwner = hal.hogOwnerPID(on: deviceID) else {
            return (false, "独占模式不可用，已回退共享模式")
        }
        if currentOwner == selfPID {
            // Already held by same PID prior to this instance's lease: do not hijack or later release it.
            return (false, "设备已由进程内其他模块独占，未接管")
        }
        if currentOwner != -1 {
            return (false, "独占模式不可用，已回退共享模式")
        }
        guard hal.isHogModeSettable(on: deviceID) else {
            return (false, "独占模式不可用，已回退共享模式")
        }
        guard hal.setHogOwnerPID(selfPID, on: deviceID) else {
            return (false, "独占模式不可用，已回退共享模式")
        }
        guard let confirmedOwner = hal.hogOwnerPID(on: deviceID) else {
            // Driver accepted setHogOwnerPID(selfPID) (noErr) but readback returned nil:
            // conservatively track deviceID so restore()/close still attempts release.
            ownedHogDevices.insert(deviceID)
            NSLog("CoreAudioHardwareControl: hog mode set succeeded on device %u but readback returned nil; retaining lease for cleanup", deviceID)
            return (false, "独占模式状态读取失败，已记录待释放")
        }
        guard confirmedOwner == selfPID else {
            return (false, "独占模式不可用，已回退共享模式")
        }
        ownedHogDevices.insert(deviceID)
        return (true, "已启用独占模式")
    }
}
