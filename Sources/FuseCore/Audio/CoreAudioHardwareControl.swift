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

/// Manages CoreAudio HAL default output sample-rate matching and optional exclusive hog mode.
public final class CoreAudioHardwareControl: @unchecked Sendable {
    private let lock = NSLock()
    private var savedDeviceID: AudioDeviceID?
    private var savedSampleRate: Double?
    private var hogDeviceID: AudioDeviceID?

    public init() {}

    deinit {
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

        let name = deviceName(for: deviceID) ?? "默认音频设备"
        let currentRate = nominalSampleRate(for: deviceID) ?? 0
        let ranges = supportedSampleRates(for: deviceID)
        return (deviceID, name, currentRate, ranges)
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

        if savedDeviceID == nil {
            savedDeviceID = info.id
            savedSampleRate = info.currentRate
        } else if savedDeviceID != info.id {
            restoreLocked()
            savedDeviceID = info.id
            savedSampleRate = info.currentRate
        }

        var hardwareRate = info.currentRate
        var matched = false
        var notes: [String] = []

        if let desiredRate = Self.bestMatchingSampleRate(
            targetHz: targetHz,
            supportedRanges: info.supportedRanges
        ) {
            if abs(desiredRate - info.currentRate) <= 1.0 {
                matched = true
                hardwareRate = info.currentRate
                notes.append("采样率已匹配")
            } else if setNominalSampleRate(desiredRate, on: info.id) {
                hardwareRate = nominalSampleRate(for: info.id) ?? desiredRate
                matched = abs(hardwareRate - desiredRate) <= 1.0
                notes.append(matched ? "已切换设备采样率" : "设备未确认目标采样率")
            } else {
                notes.append("设置设备采样率失败")
            }
        } else {
            notes.append("设备不支持该采样率")
        }

        var exclusiveActive = false
        if exclusive {
            if acquireHogMode(on: info.id) {
                hogDeviceID = info.id
                exclusiveActive = true
                notes.append("已启用独占模式")
            } else {
                notes.append("独占模式不可用，已回退共享模式")
            }
        } else if hogDeviceID != nil {
            releaseHogModeLocked()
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

    /// Restores the original hardware sample rate and releases hog mode if acquired.
    public func restore() {
        lock.lock()
        defer { lock.unlock() }
        restoreLocked()
    }

    // MARK: - Private HAL Helpers

    private func restoreLocked() {
        releaseHogModeLocked()
        if let devID = savedDeviceID, let origRate = savedSampleRate, origRate > 0 {
            if let current = nominalSampleRate(for: devID), abs(current - origRate) > 1.0 {
                _ = setNominalSampleRate(origRate, on: devID)
            }
        }
        savedDeviceID = nil
        savedSampleRate = nil
    }

    private func releaseHogModeLocked() {
        guard let devID = hogDeviceID else { return }
        var pid: pid_t = -1
        let size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(devID, &addr, 0, nil, size, &pid)
        hogDeviceID = nil
    }

    private func acquireHogMode(on deviceID: AudioDeviceID) -> Bool {
        var pid = getpid()
        let size = UInt32(MemoryLayout<pid_t>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyHogMode,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isSettable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(deviceID, &addr, &isSettable) == noErr,
              isSettable.boolValue else {
            return false
        }
        return AudioObjectSetPropertyData(deviceID, &addr, 0, nil, size, &pid) == noErr
    }

    private func deviceName(for deviceID: AudioDeviceID) -> String? {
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

    private func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? {
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &rate) == noErr else {
            return nil
        }
        return rate
    }

    private func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool {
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

    private func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] {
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
}
