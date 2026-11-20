import AVFoundation
import CoreAudio
import Foundation
import Speech

/// Voice search for TV mode. Speech is recognised by macOS (Speech framework, Chinese first).
/// Audio comes from the Xiaomi remote when the MiRemote helper is running and feeding its
/// "MiRemoteV 2ch" virtual device; otherwise from the system default microphone.
@MainActor
final class VoiceDictation: ObservableObject {
    static let shared = VoiceDictation()

    enum State: Equatable { case idle, listening(source: String), failed(String) }
    @Published private(set) var state: State = .idle
    @Published private(set) var transcript = ""

    private var engine: AVAudioEngine?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var silenceTimer: Timer?
    private var onFinish: ((String) -> Void)?

    var isListening: Bool { if case .listening = state { true } else { false } }

    func toggle(onPartial: @escaping (String) -> Void, onFinish: @escaping (String) -> Void) {
        if isListening { stop() } else { start(onPartial: onPartial, onFinish: onFinish) }
    }

    func start(onPartial: @escaping (String) -> Void, onFinish: @escaping (String) -> Void) {
        stop(deliver: false)
        transcript = ""
        self.onFinish = onFinish
        SFSpeechRecognizer.requestAuthorization { status in
            Task { @MainActor in
                guard status == .authorized else { self.state = .failed("语音识别未授权（系统设置 › 隐私与安全性 › 语音识别）"); return }
                AVCaptureDevice.requestAccess(for: .audio) { ok in
                    Task { @MainActor in
                        guard ok else { self.state = .failed("麦克风未授权（系统设置 › 隐私与安全性 › 麦克风）"); return }
                        self.begin(onPartial: onPartial)
                    }
                }
            }
        }
    }

    private func begin(onPartial: @escaping (String) -> Void) {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")) ?? SFSpeechRecognizer(), recognizer.isAvailable else {
            state = .failed("当前无法使用语音识别"); return
        }
        let engine = AVAudioEngine()
        var sourceName = "Mac 麦克风"
        if let remote = Self.remoteInputDevice() {
            var dev = remote
            let input = engine.inputNode
            if let unit = input.audioUnit,
               AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr {
                sourceName = "遥控器麦克风"
            }
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .search
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { state = .failed("没有可用的麦克风"); return }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
        do { engine.prepare(); try engine.start() } catch {
            state = .failed("麦克风无法启动：\(error.localizedDescription)"); return
        }
        self.engine = engine
        self.request = request
        state = .listening(source: sourceName)
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self else { return }
                if let result {
                    self.transcript = Self.clean(result.bestTranscription.formattedString)
                    onPartial(self.transcript)
                    self.armSilenceTimer()
                    if result.isFinal { self.stop() }
                } else if error != nil, self.isListening {
                    self.stop()
                }
            }
        }
        // Nothing heard at all: give up after 8 s.
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in Task { @MainActor in self?.stop() } }
    }

    /// Stops 1.5 s after the last recognised word.
    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in Task { @MainActor in self?.stop() } }
    }

    func stop(deliver: Bool = true) {
        silenceTimer?.invalidate(); silenceTimer = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop(); engine = nil
        request?.endAudio(); request = nil
        task?.cancel(); task = nil
        if isListening { state = .idle }
        if deliver, let f = onFinish { onFinish = nil; f(transcript) }
    }

    func dismissError() { if case .failed = state { state = .idle } }

    /// Search wants the words, not the sentence punctuation dictation adds.
    static func clean(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "。，,.！？!? ").union(.whitespacesAndNewlines))
    }

    /// "MiRemoteV 2ch" input — only when the MiRemote helper that feeds it is alive.
    static func remoteInputDevice() -> AudioDeviceID? {
        guard miRemoteHelperRunning() else { return nil }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return nil }
        for id in ids {
            var nameAddr = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var name: Unmanaged<CFString>?
            var nsize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nsize, &name) == noErr,
               let n = name?.takeRetainedValue() as String?, n.localizedCaseInsensitiveContains("MiRemote") {
                return id
            }
        }
        return nil
    }

    static func miRemoteHelperRunning() -> Bool {
        let lock = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MiRemote/miremote.lock")
        guard let data = try? Data(contentsOf: lock),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pid = (obj["pid"] as? NSNumber)?.int32Value, pid > 0 else { return false }
        return kill(pid, 0) == 0
    }
}
