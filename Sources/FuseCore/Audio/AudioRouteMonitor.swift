import CoreAudio
import Foundation

final class AudioRouteMonitor {
    private var defaultAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private var devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    private let queue = DispatchQueue(label: "fusecore.audio.route")
    private var defaultListener: AudioObjectPropertyListenerBlock!
    private var devicesListener: AudioObjectPropertyListenerBlock!
    private var deviceListener: AudioObjectPropertyListenerBlock!
    private var device = AudioDeviceID(0)
    private var targetDeviceUID: String?
    private let onChange: () -> Void
    private let deviceProperties: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
        (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput),
        (kAudioDevicePropertyPreferredChannelLayout, kAudioDevicePropertyScopeOutput),
        (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal),
        (kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal)
    ]

    init(targetDeviceUID: String? = nil, onChange: @escaping () -> Void) {
        self.targetDeviceUID = targetDeviceUID?.isEmpty == true ? nil : targetDeviceUID
        self.onChange = onChange
        defaultListener = { [weak self] _, _ in
            self?.handleDefaultDeviceChanged()
        }
        devicesListener = { [weak self] _, _ in
            self?.handleDeviceListChanged()
        }
        deviceListener = { [weak self] _, _ in
            self?.onChange()
        }
        watchTargetDevice()
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, queue, defaultListener)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, queue, devicesListener)
    }

    func setTargetDeviceUID(_ uid: String?) {
        let normalized = uid?.isEmpty == true ? nil : uid
        queue.async { [weak self] in
            guard let self, self.targetDeviceUID != normalized else { return }
            self.targetDeviceUID = normalized
            self.watchTargetDevice()
        }
    }

    private func handleDefaultDeviceChanged() {
        let previousDevice = device
        if targetDeviceUID == nil {
            watchTargetDevice()
            onChange()
            return
        }
        // An explicit non-default UID is targeted: ignore system default switches unless the targeted device changed/vanished.
        let resolved = resolveTargetDevice()
        if resolved != previousDevice {
            watchTargetDevice()
            onChange()
        }
    }

    private func handleDeviceListChanged() {
        let previousDevice = device
        let resolved = resolveTargetDevice()
        if resolved != previousDevice {
            watchTargetDevice()
            onChange()
        }
    }

    private func resolveTargetDevice() -> AudioDeviceID {
        if let uid = targetDeviceUID {
            return Self.findAliveOutputDevice(uid: uid) ?? 0
        }
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defID = AudioDeviceID(0)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, 0, nil, &size, &defID) == noErr else {
            return 0
        }
        return defID
    }

    private func watchTargetDevice() {
        removeDeviceListeners()
        let resolved = resolveTargetDevice()
        guard resolved != 0 else { return }
        device = resolved
        for (selector, scope) in deviceProperties {
            var property = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(device, &property, queue, deviceListener)
        }
    }

    private func removeDeviceListeners() {
        guard device != 0 else { return }
        for (selector, scope) in deviceProperties {
            var property = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(device, &property, queue, deviceListener)
        }
        device = 0
    }

    private static func findAliveOutputDevice(uid: String) -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sysObj, &addr, 0, nil, &size) == noErr, size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.stride
        guard count > 0 else { return nil }
        var devices = [AudioDeviceID](repeating: AudioDeviceID(0), count: count)
        guard AudioObjectGetPropertyData(sysObj, &addr, 0, nil, &size, &devices) == noErr else { return nil }
        for id in devices where id != 0 {
            var uidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfUID: Unmanaged<CFString>?
            var uidSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &uidAddr, 0, nil, &uidSize, &cfUID) == noErr,
                  let devUID = cfUID?.takeRetainedValue() as String?,
                  devUID == uid else { continue }
            var aliveAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsAlive,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            if AudioObjectHasProperty(id, &aliveAddr) {
                var alive: UInt32 = 0
                var aliveSize = UInt32(MemoryLayout<UInt32>.size)
                guard AudioObjectGetPropertyData(id, &aliveAddr, 0, nil, &aliveSize, &alive) == noErr, alive != 0 else {
                    continue
                }
            }
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize) == noErr,
                  streamSize >= MemoryLayout<AudioBufferList>.size else { continue }
            let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(streamSize), alignment: MemoryLayout<AudioBufferList>.alignment)
            defer { raw.deallocate() }
            guard AudioObjectGetPropertyData(id, &streamAddr, 0, nil, &streamSize, raw) == noErr else { continue }
            let channels = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
                .reduce(0) { $0 + Int($1.mNumberChannels) }
            if channels > 0 {
                return id
            }
        }
        return nil
    }

    deinit {
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, queue, defaultListener)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &devicesAddress, queue, devicesListener)
        // Queue work retains the monitor only while using it. The final release can occur on that queue.
        removeDeviceListeners()
    }
}
