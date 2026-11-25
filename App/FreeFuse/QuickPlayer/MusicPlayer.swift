import AppKit
import CFFmpeg
import FuseCore
import SwiftUI

/// Tags and embedded cover of an audio file, read with libavformat's header parse only (no stream probing, no decode).
struct AudioTags: Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var year: String?
    var track: String?
    var genre: String?
    /// "FLAC · 96 kHz · 24 bit · 立体声"
    var format = ""
    var sampleRate: Int32 = 0
    var duration: Double = 0
    var cover: Data?

    static func read(_ url: URL) -> AudioTags {
        var tags = AudioTags()
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&ctx, url.path, nil, nil) == 0, let fmt = ctx else { return tags.withFolderCover(url) }
        defer { avformat_close_input(&ctx) }
        let bestVideo = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let bestAudio = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, bestVideo >= 0 ? bestVideo : -1, nil, 0)
        // Some demuxers (FLAC, Ogg) only fill sample rate / channels / duration after probing a few packets.
        let needsProbe = fmt.pointee.duration <= 0 || (0..<Int(fmt.pointee.nb_streams)).contains { i in
            guard let par = fmt.pointee.streams[i]?.pointee.codecpar.pointee else { return false }
            return par.codec_type == AVMEDIA_TYPE_AUDIO && (par.sample_rate == 0 || par.ch_layout.nb_channels == 0)
        }
        if needsProbe {
            fmt.pointee.max_analyze_duration = 500_000
            fmt.pointee.probesize = 1 << 20
            _ = avformat_find_stream_info(fmt, nil)
        }
        let selectedAudio = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, bestVideo >= 0 ? bestVideo : -1, nil, 0)
        let targetAudioIndex = selectedAudio >= 0 ? Int(selectedAudio) : (bestAudio >= 0 ? Int(bestAudio) : nil)
        var meta = dictionary(fmt.pointee.metadata)
        if fmt.pointee.duration > 0 { tags.duration = Double(fmt.pointee.duration) / Double(AV_TIME_BASE) }
        for i in 0..<Int(fmt.pointee.nb_streams) {
            guard let st = fmt.pointee.streams[i] else { continue }
            let par = st.pointee.codecpar.pointee
            if st.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0, tags.cover == nil {
                let pkt = st.pointee.attached_pic
                if let data = pkt.data, pkt.size > 0 { tags.cover = Data(bytes: data, count: Int(pkt.size)) }
            } else if par.codec_type == AVMEDIA_TYPE_AUDIO,
                      (targetAudioIndex == nil ? tags.format.isEmpty : i == targetAudioIndex) {
                // Ogg / Opus keep Vorbis comments on the stream.
                for (k, v) in dictionary(st.pointee.metadata) where meta[k] == nil { meta[k] = v }
                var parts = [codecName(String(cString: avcodec_get_name(par.codec_id)))]
                if par.sample_rate > 0 {
                    tags.sampleRate = par.sample_rate
                    let khz = Double(par.sample_rate) / 1000
                    parts.append(khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz))
                }
                let bits = par.bits_per_raw_sample > 0 ? par.bits_per_raw_sample : 0
                if bits > 0 { parts.append("\(bits) bit") }
                else if par.bit_rate > 0 { parts.append("\(par.bit_rate / 1000) kbps") }
                else if fmt.pointee.bit_rate > 0, ["MP3", "AAC", "Opus", "Vorbis"].contains(parts[0]) { parts.append("\(fmt.pointee.bit_rate / 1000) kbps") }
                let ch = par.ch_layout.nb_channels
                parts.append(ch == 1 ? "单声道" : ch == 2 ? "立体声" : "\(ch) 声道")
                tags.format = parts.joined(separator: " · ")
            }
        }
        tags.title = meta["title"]; tags.artist = meta["artist"] ?? meta["album_artist"] ?? meta["performer"]
        tags.album = meta["album"]; tags.genre = meta["genre"]
        tags.year = (meta["date"] ?? meta["year"]).map { String($0.prefix(4)) }
        tags.track = meta["track"]
        return tags.cover == nil ? tags.withFolderCover(url) : tags
    }

    /// Full stream-info probe fallback when lightweight header read could not determine the preferred audio sample rate.
    static func probePreferredAudioSampleRate(_ url: URL) -> Int32 {
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&ctx, url.path, nil, nil) == 0, let fmt = ctx else { return 0 }
        defer { avformat_close_input(&ctx) }
        _ = avformat_find_stream_info(fmt, nil)
        let bestVideo = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let bestAudio = av_find_best_stream(fmt, AVMEDIA_TYPE_AUDIO, -1, bestVideo >= 0 ? bestVideo : -1, nil, 0)
        if bestAudio >= 0, let st = fmt.pointee.streams[Int(bestAudio)] {
            return st.pointee.codecpar.pointee.sample_rate
        }
        for i in 0..<Int(fmt.pointee.nb_streams) {
            guard let par = fmt.pointee.streams[i]?.pointee.codecpar.pointee,
                  par.codec_type == AVMEDIA_TYPE_AUDIO,
                  par.sample_rate > 0 else { continue }
            return par.sample_rate
        }
        return 0
    }

    private static func dictionary(_ dict: OpaquePointer?) -> [String: String] {
        var out: [String: String] = [:]
        var entry: UnsafeMutablePointer<AVDictionaryEntry>?
        while let e = av_dict_get(dict, "", entry, AV_DICT_IGNORE_SUFFIX) {
            let value = String(cString: e.pointee.value).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { out[String(cString: e.pointee.key).lowercased()] = value }
            entry = e
        }
        return out
    }

    private static func codecName(_ name: String) -> String {
        switch name {
        case "flac": "FLAC"; case "alac": "ALAC"; case "mp3", "mp3float": "MP3"; case "aac": "AAC"; case "opus": "Opus"
        case "vorbis": "Vorbis"; case "ape": "APE"; case "wavpack": "WavPack"; case "tta": "TTA"; case "ac3": "AC-3"; case "eac3": "E-AC-3"
        case "truehd": "TrueHD"; case "dts": "DTS"
        case let n where n.hasPrefix("pcm_"): "PCM"
        case let n where n.hasPrefix("dsd_"): "DSD"
        default: name.uppercased()
        }
    }

    /// cover.jpg / folder.jpg / front.jpg next to the file (album folders without embedded art).
    private func withFolderCover(_ url: URL) -> AudioTags {
        var t = self
        let dir = url.deletingLastPathComponent()
        for name in ["cover", "folder", "front", "album", "Cover", "Folder", "Front", "AlbumArt"] {
            for ext in ["jpg", "jpeg", "png"] {
                let f = dir.appendingPathComponent("\(name).\(ext)")
                if let d = try? Data(contentsOf: f, options: .mappedIfSafe), d.count < 20 << 20 { t.cover = d; return t }
            }
        }
        return t
    }
}

/// Small music window for audio files opened from Finder: cover, tags, progress, volume, previous / next in the
/// folder. Plays through the engine's current audio output (Hi-Fi output can plug in later).
@MainActor
final class MusicPlayerController: NSObject, ObservableObject, NSWindowDelegate {
    unowned let host: QuickPlayback
    let window: NSWindow

    @Published var title = ""
    @Published var artist = ""
    @Published var album = ""
    @Published var format = ""
    @Published var cover: NSImage?
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false {
        didSet {
            if isPlaying != oldValue {
                if isPlaying {
                    ensureBackgroundActivity()
                } else if !AppLaunchPolicy.isBackgroundTestMode {
                    endBackgroundActivity()
                }
                NowPlayingCoordinator.shared.update(from: self, force: true)
            }
        }
    }
    @Published var volume: Double = UserDefaults.standard.object(forKey: "quick.musicVolume") as? Double ?? 1
    @Published var muted = false
    @Published var hasPrevious = false
    @Published var hasNext = false
    @Published var errorMessage: String?
    @Published var hifiStatus: HiFiOutputStatus?
    @Published var audioRouteLabel = ""
    @Published var audioRouteDetail = ""

    private let hardwareControl = CoreAudioHardwareControl()
    nonisolated(unsafe) private var defaultsObserver: NSObjectProtocol?
    private var lastHiFiPrefs: (autoSampleRate: Bool, exclusiveMode: Bool, replayGainMode: String, equalizer: AudioEqualizer, deviceUID: String?) = {
        let p = Preferences.load()
        return (p.hifiAutoSampleRate, p.hifiExclusiveMode, p.replayGainMode, p.audioEqualizer, p.audioOutputDeviceUID)
    }()

    private(set) var current: URL?
    private var queue: [URL] = []
    private var history: [URL] = []
    private var session: LocalPlaybackSession?
    private var timer: Timer?
    private var keyMonitor: Any?
    private var token = 0
    private var opening = false
    private var isWindowClosed = false
    private var coverCGImage: CGImage?
    nonisolated(unsafe) private var backgroundActivity: NSObjectProtocol?

    private func ensureBackgroundActivity() {
        guard backgroundActivity == nil else { return }
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "FreeFuse music playback & background verification"
        )
    }

    private func endBackgroundActivity() {
        guard let activity = backgroundActivity else { return }
        backgroundActivity = nil
        ProcessInfo.processInfo.endActivity(activity)
    }

    init(host: QuickPlayback) {
        self.host = host
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 520),
                          styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("FreeFuseMusic")
        if window.frame.origin == .zero { window.center() }
        window.contentView = NSHostingView(rootView: MusicPlayerView().environmentObject(self))
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.handleKey(event) ? nil : event
        }
        hardwareControl.onDefaultOutputDeviceChange = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshHiFiForCurrentSession()
            }
        }
        hardwareControl.onOutputDevicesChange = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshHiFiForCurrentSession()
            }
        }
        hardwareControl.onTargetDeviceUnavailable = { [weak self] missingUID in
            Task { @MainActor [weak self] in
                self?.handleMusicAudioDeviceFallback(missingUID: missingUID, fallbackName: self?.hardwareControl.defaultOutputDeviceInfo()?.name ?? "系统默认")
            }
        }
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: UserDefaults.standard,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handlePreferencesChanged()
            }
        }
        if AppLaunchPolicy.isBackgroundTestMode {
            ensureBackgroundActivity()
        }
    }

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        if let activity = backgroundActivity {
            backgroundActivity = nil
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    func open(_ url: URL, history newHistory: [URL], queue newQueue: [URL]) {
        isWindowClosed = false
        history = newHistory; queue = newQueue
        load(url)
        NowPlayingCoordinator.shared.activate(self)
        AppLaunchPolicy.presentWindow(window)
    }

    private func load(_ url: URL, autoplay: Bool = true) {
        token += 1; let token = token
        current = url; opening = true; errorMessage = nil
        hasPrevious = !history.isEmpty; hasNext = !queue.isEmpty
        title = url.deletingPathExtension().lastPathComponent; artist = ""; album = ""; format = ""; cover = nil; coverCGImage = nil
        position = 0; duration = 0
        window.title = title
        let old = session; session = nil
        Task { await self.performLoad(url: url, token: token, autoplay: autoplay, closing: old) }
    }

    private func performLoad(url: URL, token: Int, autoplay: Bool, closing old: LocalPlaybackSession?) async {
            if let old { await old.close() }
            let tags = await Task.detached(priority: .userInitiated) { AudioTags.read(url) }.value
            guard token == self.token else { return }
            self.apply(tags)
            #if DEBUG
            LaunchMetrics.mark("music-tags", once: false, detail: "title=\(tags.title ?? "-") artist=\(tags.artist ?? "-") album=\(self.album) format=\(tags.format) cover=\(tags.cover?.count ?? 0)B duration=\(Int(tags.duration)) queue=\(self.queue.count) history=\(self.history.count)")
            #endif
            // Resume only long files (audiobooks, podcasts, live sets); songs start from the top.
            let saved = tags.duration >= 600 ? QuickProgressStore.shared.position(for: url) ?? 0 : 0
            let fallbackSampleRate = tags.sampleRate
            let initialPrefs = Preferences.load()
            let s = LocalPlaybackSession(url: url, start: saved, sidecar: nil, rememberProgress: tags.duration >= 600, drainsFrames: true)
            do {
                try await s.start(headless: true, muted: false, beforeOpen: { [weak self] engine in
                    var ap = engine.audioFilters.settings
                    ap.replayGainMode = ReplayGainMode(rawValue: initialPrefs.replayGainMode) ?? .off
                    ap.equalizer = initialPrefs.audioEqualizer
                    engine.setAudioProcessing(ap)
                    engine.onAudioDeviceFallback = { missingUID, fallbackName in
                        Task { @MainActor [weak self] in
                            self?.handleMusicAudioDeviceFallback(missingUID: missingUID, fallbackName: fallbackName)
                        }
                    }
                    engine.setAudioOutputDeviceUID(initialPrefs.audioOutputDeviceUID)
                }) { [weak self] engine in
                    guard let self, token == self.token else { return }
                    let prefs = Preferences.load()
                    self.lastHiFiPrefs = (prefs.hifiAutoSampleRate, prefs.hifiExclusiveMode, prefs.replayGainMode, prefs.audioEqualizer, prefs.audioOutputDeviceUID)
                    let selectedIdx = engine.tracks.audio
                    let streamRate = engine.info?.audioStreams.first(where: { $0.index == selectedIdx })?.sampleRate
                        ?? engine.info?.audioStreams.first?.sampleRate
                    let actualRate = streamRate.map { Int($0) } ?? Int(fallbackSampleRate)
                    if prefs.hifiAutoSampleRate, actualRate > 0 {
                        let status = self.hardwareControl.matchSampleRate(
                            Double(actualRate),
                            deviceUID: prefs.audioOutputDeviceUID,
                            exclusive: prefs.hifiExclusiveMode
                        )
                        self.hifiStatus = status
                        if status.fellBackToDefault, let requestedUID = prefs.audioOutputDeviceUID {
                            self.handleMusicAudioDeviceFallback(missingUID: requestedUID, fallbackName: status.deviceName)
                        }
                    } else {
                        self.hardwareControl.restore()
                        self.hifiStatus = nil
                    }
                }
                guard token == self.token else { await s.close(); return }
                self.session = s
                self.updateAudioRouteDisplay(for: s)
                await s.setVolume(Float(self.muted ? 0 : self.volume))
                if !autoplay { try? await s.pause() }
                self.isPlaying = s.engine.playbackRequested
                self.startTimer()
                NowPlayingCoordinator.shared.activate(self)
                NowPlayingCoordinator.shared.update(from: self, force: true)
                LaunchMetrics.mark("audio-playing")
            } catch {
                guard token == self.token else { return }
                self.hardwareControl.restore()
                self.hifiStatus = nil
                self.audioRouteLabel = ""
                self.audioRouteDetail = ""
                self.isPlaying = false
                self.errorMessage = "无法播放：\(AppModel.describe(error))"
                NowPlayingCoordinator.shared.update(from: self, force: true)
            }
            self.opening = false
    }

    private func apply(_ tags: AudioTags) {
        if let t = tags.title { title = t }
        artist = tags.artist ?? ""
        album = [tags.album, tags.year].compactMap { $0 }.joined(separator: " · ")
        format = tags.format
        duration = tags.duration
        let img = tags.cover.flatMap(NSImage.init(data:))
        cover = img
        coverCGImage = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        window.title = artist.isEmpty ? title : "\(title) — \(artist)"
        NowPlayingCoordinator.shared.update(from: self, force: true)
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        timer?.tolerance = 0.1
    }

    private func tick() async {
        guard let s = session else { return }
        if await s.isClosed {
            guard !opening, session === s else { return }
            let final = await s.playbackSnapshot()
            guard session === s else { return }
            session = nil
            if let failure = final.failureMessage {
                hardwareControl.restore()
                hifiStatus = nil
                audioRouteLabel = ""
                audioRouteDetail = ""
                errorMessage = "播放失败：\(failure)"; isPlaying = false; position = final.position
                timer?.invalidate(); timer = nil
                NowPlayingCoordinator.shared.update(from: self, force: true)
                return
            }
            if !queue.isEmpty {
                next()
            } else {
                hardwareControl.restore()
                hifiStatus = nil
                audioRouteLabel = ""
                audioRouteDetail = ""
                isPlaying = false; position = 0; timer?.invalidate(); timer = nil
                NowPlayingCoordinator.shared.update(from: self, force: true)
            }
            return
        }
        // Keep position, playing state, Now Playing and debug telemetry synced even while occluded or minimized.
        let snap = await s.playbackSnapshot()
        guard session === s else { return }
        position = snap.position
        if snap.duration > 0 { duration = snap.duration }
        isPlaying = s.engine.playbackRequested
        if window.occlusionState.contains(.visible) {
            updateAudioRouteDisplay(for: s)
        }
        NowPlayingCoordinator.shared.update(from: self, force: false)
        #if DEBUG
        if position > 3 { LaunchMetrics.mark("music-position-3s", detail: "playing=\(isPlaying) \(s.engine.stats.audioInfo) route=\(s.engine.stats.audioRouteReason)") }
        #endif
    }

    // MARK: Controls

    func play() {
        guard let s = session else {
            if let current { load(current, autoplay: true) }
            return
        }
        guard !s.engine.playbackRequested else {
            if !isPlaying { isPlaying = true }
            NowPlayingCoordinator.shared.update(from: self, force: true)
            return
        }
        Task<Void, Never> { @MainActor in
            try? await s.play()
            isPlaying = s.engine.playbackRequested
            NowPlayingCoordinator.shared.update(from: self, force: true)
        }
    }

    func pause() {
        guard let s = session else { return }
        guard s.engine.playbackRequested else {
            if isPlaying { isPlaying = false }
            NowPlayingCoordinator.shared.update(from: self, force: true)
            return
        }
        Task<Void, Never> { @MainActor in
            try? await s.pause()
            isPlaying = s.engine.playbackRequested
            NowPlayingCoordinator.shared.update(from: self, force: true)
        }
    }

    func togglePlay() {
        guard let s = session else { if let current { load(current) }; return }
        Task<Void, Never> { @MainActor in
            if s.engine.playbackRequested { try? await s.pause() } else { try? await s.play() }
            isPlaying = s.engine.playbackRequested
            NowPlayingCoordinator.shared.update(from: self, force: true)
        }
    }

    func seek(to t: Double) {
        guard let s = session else { return }
        let target = min(max(0, t), max(0, duration - 0.25))
        position = target
        NowPlayingCoordinator.shared.update(from: self, force: true)
        Task<Void, Never> { @MainActor in
            try? await s.seek(to: target)
            NowPlayingCoordinator.shared.update(from: self, force: true)
        }
    }

    func next() {
        guard !queue.isEmpty else { return }
        if let current { history.append(current) }
        load(queue.removeFirst())
    }

    func previous() {
        let livePosition = max(position, session?.engine.currentTime ?? 0)
        if livePosition > 3 || history.isEmpty { seek(to: 0); return }
        if let current { queue.insert(current, at: 0) }
        load(history.removeLast())
    }

    func setVolume(_ v: Double) {
        volume = min(1, max(0, v)); muted = false
        UserDefaults.standard.set(volume, forKey: "quick.musicVolume")
        Task<Void, Never> { @MainActor in await session?.setVolume(Float(volume)) }
    }

    func toggleMute() { muted.toggle(); Task { await session?.setVolume(Float(muted ? 0 : volume)) } }

    func perform(_ action: HotkeyAction) {
        switch action {
        case .playPause: togglePlay()
        case .stop: window.close()
        case .skipForward, .nextChapter: seek(to: position + 10)
        case .skipBack, .prevChapter: seek(to: position - 10)
        case .nextItem: next()
        case .prevItem: previous()
        case .volumeUp: setVolume(volume + 0.05)
        case .volumeDown: setVolume(volume - 0.05)
        case .mute: toggleMute()
        default: break
        }
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 49: togglePlay()                 // space
        case 123: seek(to: position - 5)      // ←
        case 124: seek(to: position + 5)      // →
        case 126: setVolume(volume + 0.05)    // ↑
        case 125: setVolume(volume - 0.05)    // ↓
        default: return false
        }
        return true
    }

    private func handlePreferencesChanged() {
        let prefs = Preferences.load()
        let current = (autoSampleRate: prefs.hifiAutoSampleRate, exclusiveMode: prefs.hifiExclusiveMode, replayGainMode: prefs.replayGainMode, equalizer: prefs.audioEqualizer, deviceUID: prefs.audioOutputDeviceUID)
        guard current != lastHiFiPrefs else { return }
        let deviceChanged = current.deviceUID != lastHiFiPrefs.deviceUID
        lastHiFiPrefs = current
        if let s = session {
            var ap = s.engine.audioFilters.settings
            ap.replayGainMode = ReplayGainMode(rawValue: prefs.replayGainMode) ?? .off
            ap.equalizer = prefs.audioEqualizer
            s.engine.setAudioProcessing(ap)
            if deviceChanged {
                s.engine.setAudioOutputDeviceUID(prefs.audioOutputDeviceUID)
            }
        }
        refreshHiFiForCurrentSession()
    }

    private func refreshHiFiForCurrentSession() {
        guard let s = session else {
            hardwareControl.restore()
            hifiStatus = nil
            audioRouteLabel = ""
            audioRouteDetail = ""
            return
        }
        let prefs = Preferences.load()
        lastHiFiPrefs = (prefs.hifiAutoSampleRate, prefs.hifiExclusiveMode, prefs.replayGainMode, prefs.audioEqualizer, prefs.audioOutputDeviceUID)
        let selectedIdx = s.engine.tracks.audio
        let actualRate = s.engine.info?.audioStreams.first(where: { $0.index == selectedIdx })?.sampleRate
            ?? s.engine.info?.audioStreams.first?.sampleRate
        if prefs.hifiAutoSampleRate, let rate = actualRate, rate > 0 {
            let status = hardwareControl.matchSampleRate(
                Double(rate),
                deviceUID: prefs.audioOutputDeviceUID,
                exclusive: prefs.hifiExclusiveMode
            )
            hifiStatus = status
            if status.fellBackToDefault, let requestedUID = prefs.audioOutputDeviceUID {
                handleMusicAudioDeviceFallback(missingUID: requestedUID, fallbackName: status.deviceName)
            }
        } else {
            hardwareControl.restore()
            hifiStatus = nil
        }
        updateAudioRouteDisplay(for: s)
    }

    private func handleMusicAudioDeviceFallback(missingUID: String, fallbackName: String) {
        var prefs = Preferences.load()
        guard prefs.audioOutputDeviceUID == missingUID else { return }
        prefs.audioOutputDeviceUID = nil
        prefs.save()
        lastHiFiPrefs.deviceUID = nil
        session?.engine.setAudioOutputDeviceUID(nil)
        refreshHiFiForCurrentSession()
    }

    private func updateAudioRouteDisplay(for session: LocalPlaybackSession) {
        let reason = session.engine.stats.audioRouteReason
        let prefs = Preferences.load()
        let deviceName = hifiStatus?.deviceName
            ?? hardwareControl.outputDeviceInfo(forUID: prefs.audioOutputDeviceUID)?.name
            ?? hardwareControl.defaultOutputDeviceInfo()?.name
            ?? "默认输出"
        let routeKind: String
        if reason.contains("system-compressed-decoder") {
            routeKind = "系统压缩直通"
        } else {
            routeKind = "系统 PCM"
        }
        let nextLabel = "\(deviceName) · \(routeKind)"
        let nextDetail = reason.isEmpty ? "当前音频输出设备：\(deviceName)" : "\(deviceName)（\(reason)）"
        if audioRouteLabel != nextLabel { audioRouteLabel = nextLabel }
        if audioRouteDetail != nextDetail { audioRouteDetail = nextDetail }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        NowPlayingCoordinator.shared.activate(self)
    }

    func windowWillClose(_ notification: Notification) {
        isWindowClosed = true
        NowPlayingCoordinator.shared.deactivate(self)
        token += 1
        endBackgroundActivity()
        timer?.invalidate(); timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }; keyMonitor = nil
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }; defaultsObserver = nil
        let s = session; session = nil
        s?.engine.close()
        hardwareControl.restore()
        hifiStatus = nil
        audioRouteLabel = ""
        audioRouteDetail = ""
        Task<Void, Never> { @MainActor in await s?.close() }
        host.musicDidClose()
    }
}

extension MusicPlayerController: NowPlayingControllable {
    var isNowPlayingValid: Bool {
        !isWindowClosed && current != nil && errorMessage == nil
    }

    func makeNowPlayingMetadata() -> NowPlayingMetadata? {
        guard isNowPlayingValid, let current else { return nil }
        let resolvedTitle = title.isEmpty ? current.deletingPathExtension().lastPathComponent : title
        return NowPlayingMetadata(
            mediaType: .music,
            isEpisode: false,
            title: resolvedTitle,
            artist: artist.isEmpty ? nil : artist,
            albumTitle: album.isEmpty ? nil : album,
            duration: duration,
            elapsedTime: position,
            playbackRate: 1.0,
            defaultPlaybackRate: 1.0,
            isPlaying: isPlaying,
            canSeek: duration > 0 && session != nil,
            canGoNext: !queue.isEmpty,
            canGoPrevious: !history.isEmpty || position > 3,
            skipForwardInterval: 10,
            skipBackwardInterval: 10,
            supportedPlaybackRates: [1.0],
            artworkImage: coverCGImage,
            artworkKey: current.standardizedFileURL.path
        )
    }

    func handleNowPlayingCommand(_ command: NowPlayingRemoteCommand) -> NowPlayingCommandResult {
        switch command {
        case .play:
            guard current != nil else { return .noActionableItem }
            play()
            return .success
        case .pause:
            guard session != nil else { return .noActionableItem }
            pause()
            return .success
        case .togglePlayPause:
            guard current != nil else { return .noActionableItem }
            togglePlay()
            return .success
        case .stop:
            window.close()
            return .success
        case .nextTrack:
            guard !queue.isEmpty else { return .noActionableItem }
            next()
            return .success
        case .previousTrack:
            let livePosition = max(position, session?.engine.currentTime ?? 0)
            guard !history.isEmpty || livePosition > 3 || (session != nil && duration > 0) else { return .noActionableItem }
            previous()
            return .success
        case .skipForward(let interval):
            guard session != nil else { return .noActionableItem }
            let step = interval > 0 ? interval : 10
            seek(to: position + step)
            return .success
        case .skipBackward(let interval):
            guard session != nil else { return .noActionableItem }
            let step = interval > 0 ? interval : 10
            seek(to: position - step)
            return .success
        case .changePlaybackPosition(let targetPosition):
            guard session != nil else { return .noActionableItem }
            seek(to: targetPosition)
            return .success
        case .changePlaybackRate:
            return .commandFailed
        }
    }
}

struct MusicPlayerView: View {
    @EnvironmentObject var player: MusicPlayerController
    @State private var scrub: Double?

    var body: some View {
        VStack(spacing: 14) {
            artwork
                .frame(width: 272, height: 272)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 14, y: 6)
                .padding(.top, 34)
            VStack(spacing: 3) {
                Text(player.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                if !player.artist.isEmpty { Text(player.artist).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1) }
                if !player.album.isEmpty { Text(player.album).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1) }
                if !player.format.isEmpty { Text(player.format).font(.system(size: 10.5, weight: .medium)).foregroundStyle(.tertiary).padding(.top, 2) }
                if player.hifiStatus != nil || !player.audioRouteLabel.isEmpty {
                    VStack(spacing: 4) {
                        if let hifi = player.hifiStatus {
                            let khz = hifi.hardwareRateHz / 1000.0
                            let rateText = khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz)
                            let modeText = hifi.exclusive ? "独占" : "共享"
                            let matchText: String = {
                                guard hifi.matched else { return "未匹配" }
                                if abs(hifi.hardwareRateHz - hifi.sourceRateHz) <= 1.0 {
                                    return "精确"
                                }
                                let mult = hifi.sourceRateHz > 0 ? max(1, Int((hifi.hardwareRateHz / hifi.sourceRateHz).rounded())) : 1
                                return "\(mult)×整数倍"
                            }()
                            Label("硬件标称 · \(rateText) · \(matchText) · \(modeText)", systemImage: "hifispeaker.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(.white.opacity(0.12), in: Capsule())
                                .help(hifi.note)
                        }
                        if !player.audioRouteLabel.isEmpty {
                            Label("输出路由 · \(player.audioRouteLabel)", systemImage: "speaker.wave.2.fill")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(.white.opacity(0.08), in: Capsule())
                                .help(player.audioRouteDetail)
                        }
                    }
                    .padding(.top, 3)
                }
            }
            .frame(maxWidth: .infinity).padding(.horizontal, 20)
            if let e = player.errorMessage { Text(e).font(.caption).foregroundStyle(.red).lineLimit(2).padding(.horizontal, 20) }
            VStack(spacing: 2) {
                Slider(value: Binding(get: { scrub ?? player.position }, set: { scrub = $0 }),
                       in: 0...max(1, player.duration)) { editing in
                    if !editing, let s = scrub { player.seek(to: s); scrub = nil }
                }
                .controlSize(.small)
                HStack {
                    Text(Self.time(scrub ?? player.position)); Spacer(); Text("-" + Self.time(max(0, player.duration - (scrub ?? player.position))))
                }.font(.system(size: 10.5).monospacedDigit()).foregroundStyle(.secondary)
            }.padding(.horizontal, 22)
            HStack(spacing: 34) {
                button("backward.fill", 18) { player.previous() }
                button(player.isPlaying ? "pause.fill" : "play.fill", 28) { player.togglePlay() }
                button("forward.fill", 18) { player.next() }.disabled(!player.hasNext).opacity(player.hasNext ? 1 : 0.35)
            }
            HStack(spacing: 8) {
                Button { player.toggleMute() } label: {
                    Image(systemName: player.muted || player.volume == 0 ? "speaker.slash.fill" : "speaker.fill").frame(width: 16)
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                Slider(value: Binding(get: { player.muted ? 0 : player.volume }, set: { player.setVolume($0) }), in: 0...1).controlSize(.mini)
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary).font(.system(size: 11))
            }.padding(.horizontal, 26).padding(.bottom, 18)
        }
        .frame(width: 320)
        .background {
            ZStack {
                if let c = player.cover { Image(nsImage: c).resizable().scaledToFill().blur(radius: 50).opacity(0.55) }
                Rectangle().fill(.regularMaterial)
            }.ignoresSafeArea()
        }
    }

    @ViewBuilder private var artwork: some View {
        if let c = player.cover { Image(nsImage: c).resizable().scaledToFill() }
        else {
            ZStack {
                LinearGradient(colors: [Color(white: 0.32), Color(white: 0.18)], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note").font(.system(size: 72, weight: .light)).foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    private func button(_ symbol: String, _ size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: size)).frame(width: 40, height: 36).contentShape(Rectangle()) }
            .buttonStyle(.plain)
    }

    static func time(_ t: Double) -> String {
        guard t.isFinite else { return "0:00" }
        let s = Int(t.rounded(.down))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }
}
