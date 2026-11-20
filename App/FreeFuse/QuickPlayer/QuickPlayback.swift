import AppKit
import Combine
import FreeFuseBackend
import FuseCore
import MediaSources

/// IINA-style "just open the file": files from Finder (double-click, Open With, Dock drop) and ⌘O get a light
/// player window that drives FuseCore directly. Nothing here touches `AppModel.shared` / `FreeFuseBackend`, so a
/// cold open never creates the library database, sources, scan scheduler, server notifications or metadata
/// fetchers. The library window loads lazily when the user asks for it (see `MainWindow`).
@MainActor
final class QuickPlayback: PlayerHost {
    static let shared = QuickPlayback()

    private(set) var players: [PlayerController] = []
    private(set) var music: MusicPlayerController?
    private var resized: Set<ObjectIdentifier> = []
    private var observers: [ObjectIdentifier: AnyCancellable] = [:]
    private var cachedPrefs: Preferences?
    /// Something was opened during launch (so the library window is not shown).
    private(set) var hasOpened = false

    // MARK: File types

    static let videoExtensions = MediaFileTypes.video.union(["m4v", "mk3d", "f4v", "asf", "rm", "dv", "mxf", "y4m", "nut", "mpe", "m2v", "evo", "trp", "tp", "m2t", "ogm"])
    static let audioExtensions = MediaFileTypes.audio.union(["aif", "aiff", "aifc", "caf", "dsf", "dff", "wv", "tta", "tak", "mka", "wma", "oga", "spx", "mpc", "mp2", "m4b", "ra", "amr", "au", "snd", "w64", "eac3", "mlp", "thd"])
    static let subtitleExtensions = MediaFileTypes.subtitle

    static func isAudio(_ url: URL) -> Bool { audioExtensions.contains(url.pathExtension.lowercased()) }
    static func isVideo(_ url: URL) -> Bool { videoExtensions.contains(url.pathExtension.lowercased()) }

    // MARK: Opening

    /// Opens files (and folders: their media, natural order). One open event = one window per kind; with a single
    /// file the rest of its folder becomes previous/next, with several files the selection is the queue.
    func open(_ urls: [URL]) {
        hasOpened = true
        var files: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue { files += Self.mediaFiles(in: url) } else { files.append(url) }
        }
        let audio = files.filter(Self.isAudio)
        let video = files.filter { !Self.isAudio($0) }
        if let first = video.first {
            let (history, queue) = video.count == 1 ? Self.neighbours(of: first, kind: Self.isVideo) : ([], Array(video.dropFirst()))
            openVideo(first, history: history, queue: queue)
        }
        if let first = audio.first {
            let (history, queue) = audio.count == 1 ? Self.neighbours(of: first, kind: Self.isAudio) : ([], Array(audio.dropFirst()))
            openMusic(first, history: history, queue: queue)
        }
    }

    /// A URL typed into "打开网址…" (http(s)/m3u8): played without the library; no progress is stored for it.
    func openStream(_ url: URL) {
        hasOpened = true
        openVideo(url, history: [], queue: [])
    }

    private func openVideo(_ url: URL, history: [URL], queue: [URL]) {
        if let existing = players.first(where: { $0.current == .url(url) }) {
            existing.window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let c = PlayerController(host: self)
        c.window.setFrameAutosaveName("")
        if let last = players.last?.window.frame { c.window.setFrameOrigin(NSPoint(x: last.minX + 28, y: last.minY - 28)) }
        else { c.window.setContentSize(NSSize(width: 960, height: 540)); c.window.center() }
        players.append(c)
        let id = ObjectIdentifier(c)
        observers[id] = c.$mediaInfo.compactMap { $0 }.first().sink { [weak self, weak c] info in
            guard let self, let c else { return }
            self.fitWindow(c, to: info)
        }
        c.open(.url(url), start: nil, queue: queue.map { .url($0) }, history: history.map { .url($0) })
        LaunchMetrics.mark("quick-video-window")
    }

    private func openMusic(_ url: URL, history: [URL], queue: [URL]) {
        let m = music ?? MusicPlayerController(host: self)
        music = m
        m.open(url, history: history, queue: queue)
        LaunchMetrics.mark("quick-music-window")
    }

    /// Resizes a new window to the video's shape (≤ 75% of the screen), like IINA. Only for the first file.
    private func fitWindow(_ c: PlayerController, to info: MediaInfo) {
        guard let v = info.videoStreams.first, v.width > 0, v.height > 0, !c.isFullScreen,
              let screen = c.window.screen ?? NSScreen.main else { return }
        let area = screen.visibleFrame
        var size = NSSize(width: Double(v.width), height: Double(v.height))
        // Retina: a 1080p file fits in 1920×1080 points only on large displays; scale to the visible area.
        let scale = min(1, area.width * 0.75 / size.width, area.height * 0.75 / size.height)
        size = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        size.width = max(size.width, c.window.minSize.width); size.height = max(size.height, c.window.minSize.height)
        let old = c.window.frame
        var frame = c.window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: old.midX - frame.width / 2, y: old.midY - frame.height / 2)
        frame.origin.x = min(max(frame.minX, area.minX), area.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, area.minY), area.maxY - frame.height)
        c.window.setFrame(frame, display: true, animate: false)
    }

    // MARK: Folder helpers

    /// Media in a folder (not recursive), Finder order ("Episode 2" before "Episode 10").
    static func mediaFiles(in folder: URL) -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return items.filter { isVideo($0) || isAudio($0) }.sorted(by: naturalOrder)
    }

    static func naturalOrder(_ a: URL, _ b: URL) -> Bool { a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending }

    /// Same-kind files before / after `url` in its folder.
    static func neighbours(of url: URL, kind: (URL) -> Bool) -> (history: [URL], queue: [URL]) {
        let folder = url.deletingLastPathComponent()
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        let siblings = items.filter(kind).sorted(by: naturalOrder)
        guard let i = siblings.firstIndex(where: { $0.standardizedFileURL.path == url.standardizedFileURL.path }) else { return ([], []) }
        return (Array(siblings[..<i]), Array(siblings[(i + 1)...]))
    }

    /// Subtitle files whose name starts with the video's name: "Movie.srt", "Movie.zh.srt", "Movie.chs.ass".
    static func sidecars(for url: URL) -> [URL] {
        guard url.isFileURL else { return [] }
        let stem = url.deletingPathExtension().lastPathComponent.lowercased()
        let items = (try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return items.filter { f in
            let ext = f.pathExtension.lowercased()
            guard subtitleExtensions.contains(ext), ext != "sub" || !FileManager.default.fileExists(atPath: f.deletingPathExtension().appendingPathExtension("idx").path) else { return false }
            let name = f.deletingPathExtension().lastPathComponent.lowercased()
            return name == stem || name.hasPrefix(stem + ".") || name.hasPrefix(stem + "_") || name.hasPrefix(stem + " ")
        }.sorted(by: naturalOrder)
    }

    /// Language tags in a sidecar name after the video name ("movie.zh-cn.forced.srt" → ["zh-cn", "forced"]).
    private static func tags(of sidecar: URL, video: URL) -> [String] {
        let stem = video.deletingPathExtension().lastPathComponent.lowercased()
        let name = sidecar.deletingPathExtension().lastPathComponent.lowercased()
        return name.dropFirst(min(stem.count, name.count)).split(whereSeparator: { "._ []()".contains($0) }).map(String.init)
    }

    /// The sidecar to load automatically, following the subtitle preferences (语言优先、强制字幕、关闭).
    func autoSidecar(for url: URL) -> URL? {
        let all = Self.sidecars(for: url)
        guard !all.isEmpty else { return nil }
        let p = prefs
        let aliases: [String: [String]] = ["zh": ["zh", "chs", "cht", "chi", "zho", "sc", "tc", "gb", "big5", "简体", "繁体", "中文"],
                                           "en": ["en", "eng", "english"], "ja": ["ja", "jp", "jpn"], "ko": ["ko", "kor"]]
        func matches(_ f: URL, _ lang: String) -> Bool {
            let t = Self.tags(of: f, video: url)
            let keys = aliases[String(lang.prefix(2))] ?? [lang]
            return t.contains { tag in tag.hasPrefix(lang) || keys.contains(where: { tag == $0 || tag.hasPrefix($0 + "-") }) }
        }
        func forced(_ f: URL) -> Bool { Self.tags(of: f, video: url).contains { $0 == "forced" || $0 == "强制" } }
        switch p.subtitleAuto {
        case .off: return nil
        case .forcedOnly: return all.first(where: forced)
        case .preferred:
            for lang in p.preferredSubtitleLanguages {
                if let f = all.first(where: { matches($0, lang) && !forced($0) }) { return f }
            }
            return all.first { !forced($0) } ?? all.first
        }
    }

    // MARK: PlayerHost

    var prefs: Preferences {
        get { AppModel.loaded?.prefs ?? cachedPrefs ?? { let p = Preferences.load(); cachedPrefs = p; return p }() }
        set {
            if let m = AppModel.loaded { m.prefs = newValue } else { cachedPrefs = newValue; newValue.save() }
        }
    }

    /// Settings changed in the library's preferences window.
    func applyPreferences(_ p: Preferences) {
        cachedPrefs = p
        for c in players { c.applyPreferences(p) }
    }

    func makeSession(_ item: QueueItem, start: Double?, options: ServerPlaybackOptions) async throws -> any PlaybackDriver {
        guard case .url(let url) = item else { throw BackendError.invalidResource }
        var position = start ?? 0
        if start == nil, prefs.resumeMode != .restart, let saved = QuickProgressStore.shared.position(for: url) { position = saved }
        return LocalPlaybackSession(url: url, start: position, sidecar: autoSidecar(for: url), rememberProgress: true)
    }

    func sidecarSubtitles(for item: QueueItem) -> [URL] {
        guard case .url(let url) = item else { return [] }
        return Self.sidecars(for: url)
    }

    func openSubtitlesClient() -> OpenSubtitlesClient? {
        if let m = AppModel.loaded { return m.backend.openSubtitlesClient() }
        guard let c = BackendSecrets().openSubtitles() else { return nil }
        let cache = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/FreeFuse/QuickPlayer")
        return OpenSubtitlesClient(apiKey: c.apiKey, username: c.username, password: c.password, cacheDirectory: cache)
    }

    func playerDidClose(_ player: PlayerController) {
        players.removeAll { $0 === player }
        observers[ObjectIdentifier(player)] = nil
    }

    func musicDidClose() { music = nil }

    // MARK: Menu routing

    /// Menu bar playback commands go to the player in front: quick windows, the music window or the library's player.
    func perform(_ action: HotkeyAction) {
        let key = NSApp.keyWindow
        if let c = players.first(where: { $0.window === key }) { c.perform(action); return }
        if let m = music, m.window === key { m.perform(action); return }
        if let p = AppModel.loaded?.player { p.perform(action); return }
        if let c = players.last { c.perform(action); return }
        music?.perform(action)
    }
}
