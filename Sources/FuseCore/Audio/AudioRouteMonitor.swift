import CoreAudio
import Foundation

final class AudioRouteMonitor {
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    private let queue = DispatchQueue(label: "fusecore.audio.route")
    private var listener: AudioObjectPropertyListenerBlock!
    private var deviceListener: AudioObjectPropertyListenerBlock!
    private var device = AudioDeviceID(0)
    private let onChange: () -> Void
    private let deviceProperties: [(AudioObjectPropertySelector, AudioObjectPropertyScope)] = [
        (kAudioDevicePropertyStreamConfiguration, kAudioDevicePropertyScopeOutput),
        (kAudioDevicePropertyPreferredChannelLayout, kAudioDevicePropertyScopeOutput),
        (kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal)
    ]
    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        listener = { [weak self] _, _ in self?.watchCurrentDevice(); self?.onChange() }
        deviceListener = { [weak self] _, _ in self?.onChange() }
        watchCurrentDevice()
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
    }
    private func watchCurrentDevice() {
        removeDeviceListeners()
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr, device != 0 else { return }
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
    deinit {
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, listener)
        removeDeviceListeners()
    }
}
