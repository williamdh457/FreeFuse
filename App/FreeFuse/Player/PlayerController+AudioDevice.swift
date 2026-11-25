import Foundation
import FuseCore

@MainActor
extension PlayerController {
    func bindAudioHardwareCallbacks() {
        audioHardwareControl.onDefaultOutputDeviceChange = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleAudioDevicesChanged()
            }
        }
        audioHardwareControl.onOutputDevicesChange = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleAudioDevicesChanged()
            }
        }
        audioHardwareControl.onTargetDeviceUnavailable = { [weak self] missingUID in
            Task { @MainActor [weak self] in
                self?.handleAudioDeviceUnavailable(missingUID: missingUID)
            }
        }
    }

    func refreshAudioDevices() {
        audioOutputDevices = audioHardwareControl.outputDevices()
        refreshSpatialAudioCapabilities()
    }

    func refreshSpatialAudioCapabilities() {
        let uid = selectedAudioDeviceUID
        spatialAudioCapabilities = engine?.spatialAudioCapabilities ?? SpatialAudioDeviceCapabilities.current(deviceUID: uid)
    }

    func selectAudioOutputDevice(_ uid: String?) {
        let normalized = (uid?.isEmpty == true) ? nil : uid
        selectedAudioDeviceUID = normalized
        if prefs.audioOutputDeviceUID != normalized {
            var p = prefs
            p.audioOutputDeviceUID = normalized
            prefs = p
        }
        engine?.setAudioOutputDeviceUID(normalized)
        refreshSpatialAudioCapabilities()
        applyVideoHiFiIfNeeded()
        if let normalized {
            let name = audioOutputDevices.first(where: { $0.uid == normalized })?.name
                ?? audioHardwareControl.outputDeviceInfo(forUID: normalized)?.name
                ?? "指定音频设备"
            showOSD(symbol: "hifispeaker.fill", text: "音频输出：\(name)")
        } else {
            showOSD(symbol: "speaker.wave.2.fill", text: "音频输出：跟随系统默认")
        }
    }

    func setVideoHiFiAutoSampleRate(_ enabled: Bool) {
        var p = prefs
        p.videoHifiAutoSampleRate = enabled
        if !enabled { p.videoHifiExclusiveMode = false }
        prefs = p
        applyVideoHiFiIfNeeded()
        showOSD(symbol: "hifispeaker.fill", text: enabled ? "硬件采样率匹配：开" : "硬件采样率匹配：关")
    }

    func setVideoHiFiExclusiveMode(_ enabled: Bool) {
        var p = prefs
        p.videoHifiExclusiveMode = enabled
        prefs = p
        applyVideoHiFiIfNeeded()
        showOSD(symbol: "lock.shield.fill", text: enabled ? "独占硬件模式：开" : "独占硬件模式：关")
    }

    func applyVideoHiFiIfNeeded() {
        defer { refreshWirelessAudioCompensation() }
        guard !usesExternalVideoOutput, let e = engine, prefs.videoHifiAutoSampleRate else {
            releaseVideoHiFi()
            return
        }
        let sampleRate = e.currentAudioSampleRate ?? e.info?.audioStreams.first?.sampleRate
        guard let rate = sampleRate, rate > 0 else {
            releaseVideoHiFi()
            return
        }
        let requestedUID = selectedAudioDeviceUID
        let status = audioHardwareControl.matchSampleRate(
            Double(rate),
            deviceUID: requestedUID,
            exclusive: prefs.videoHifiExclusiveMode
        )
        videoHiFiStatus = status
        if status.fellBackToDefault, let requestedUID {
            handleAudioDeviceFallback(missingUID: requestedUID, fallbackName: status.deviceName)
        }
    }

    func releaseVideoHiFi() {
        audioHardwareControl.restore()
        videoHiFiStatus = nil
    }

    func handleAudioDevicesChanged() {
        refreshAudioDevices()
        guard !usesExternalVideoOutput else { return }
        applyVideoHiFiIfNeeded()
    }

    func handleAudioDeviceUnavailable(missingUID: String) {
        let fallbackName = audioHardwareControl.defaultOutputDeviceInfo()?.name ?? "系统默认"
        handleAudioDeviceFallback(missingUID: missingUID, fallbackName: fallbackName)
    }

    func handleAudioDeviceFallback(missingUID: String, fallbackName: String) {
        guard selectedAudioDeviceUID == missingUID || prefs.audioOutputDeviceUID == missingUID else { return }
        selectedAudioDeviceUID = nil
        if prefs.audioOutputDeviceUID != nil {
            var p = prefs
            p.audioOutputDeviceUID = nil
            prefs = p
        }
        engine?.setAudioOutputDeviceUID(nil)
        refreshAudioDevices()
        applyVideoHiFiIfNeeded()
        showToast("音频设备已断开，已切回系统默认：\(fallbackName)")
    }

    static func audioTransportDisplayName(_ transport: String) -> String {
        switch transport {
        case "built-in": return "内置"
        case "usb": return "USB"
        case "hdmi": return "HDMI"
        case "displayport": return "DisplayPort"
        case "bluetooth", "bluetooth-le": return "蓝牙"
        case "airplay": return "AirPlay"
        case "virtual": return "虚拟"
        case "aggregate": return "聚合"
        default: return "音频设备"
        }
    }
}
