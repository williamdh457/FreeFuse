import AppKit
import AVFoundation
import Combine
import FreeFuseBackend
import FuseCore
import MediaLibrary
import MediaSources
import SwiftUI
import UniformTypeIdentifiers

struct TrackOption: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let source: SubtitleSource?
    let audioIndex: Int?
}

/// Top-left plate: the episode code plus how many episodes the season has (Infuse shows "S4E7"),
/// and the file name for a few seconds after playback starts so it never sits on the picture.
struct EpisodeBadge: Equatable {
    var code: String
    var season: Int
    var episode: Int
    /// Episodes in the same season; nil when the source does not report a count (media servers).
    var total: Int?
}

/// Player window + session driver (Infuse PlaybackController / Playback_ControlsController).
/// One window plays a queue: library items, server items, share files or URLs, with continuous play.
@MainActor
final class PlayerController: NSObject, ObservableObject, NSWindowDelegate {
    unowned let host: PlayerHost
    /// Library-only features (alternatives, episode titles, Up Next) exist only when the library owns the window.
    var model: AppModel? { host as? AppModel }
    var prefs: Preferences {
        get { host.prefs }
        set { objectWillChange.send(); host.prefs = newValue }
    }
    let window: NSWindow
    let videoView = MetalVideoView()
    /// Windowed mode reserves a status strip at the top (like IINA's title bar); full screen gives it back.
    static let statusBarHeight: CGFloat = 30
    private let container = NSView()
    private var overlayHost: NSHostingView<AnyView>?
    private var statusBarHost: NSHostingView<AnyView>?
    private(set) var session: (any PlaybackDriver)?
    var engine: PlayerEngine? { session?.engine }

    // Published UI state
    @Published var title = ""
    @Published var subtitle = ""
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false { didSet { if isPlaying != oldValue { syncWindowButtons() } } }
    @Published var isBuffering = true
    @Published var volume: Double = 1
    @Published var muted = false
    @Published var rate: Double = 1
    @Published var chapters: [Chapter] = []
    @Published var audioOptions: [TrackOption] = []
    @Published var subtitleOptions: [TrackOption] = []
    @Published var selectedAudio: Int?
    @Published var selectedSubtitle: SubtitleSource?
    @Published var subtitlesVisible = true
    @Published var subtitleDelay: Double = 0
    @Published var audioDelay: Double = 0
    @Published var controlsVisible = true { didSet { if controlsVisible != oldValue { syncWindowButtons() } } }
    @Published var showSettings = false
    @Published var showHUD = false
    @Published var stats = PlaybackStats()
    @Published var snapshot: PlaybackSnapshot?
    @Published var errorMessage: String?
    /// After a library item fails to open (disk unplugged mid-way, server down): other copies that can play now.
    @Published var alternatives: [(MediaVersion, String)] = []
    @Published var upNextTitle: String?
    @Published var upNextCountdown: Int?
    @Published var skipSegment: SkipOffer?
    @Published var floatOnTop = false
    @Published var isFullScreen = false
    @Published var gravity: VideoGravity = .fit
    @Published var aspect: AspectOverride = .auto
    @Published var zoom: Double = 1
    @Published var verticalShift: Double = 0
    @Published var upscale: UpscaleMode = .auto
    @Published var ambient: AmbientMode = .off
    @Published var deinterlace: DeinterlaceMode = .bwdif
    @Published var playMethod = ""
    @Published var resumePrompt: Double?
    @Published var hasPrevious = false
    @Published var hasNext = false
    @Published var mediaInfo: MediaInfo?
    /// Episode code / season length for the top-left plate; nil for movies and plain files.
    @Published var episodeBadge: EpisodeBadge?
    /// Name of the file being played (never a stream URL), shown briefly after an episode starts.
    @Published var fileName: String?
    @Published var showFileName = false
    /// Dock centre as a fraction of the window content (0…1). Free placement, remembered across launches.
    @Published var dockAnchor = PlayerController.loadDockAnchor() {
        didSet { PlayerController.saveDockAnchor(dockAnchor) }
    }
    private var fileNameToken = 0
    // Online subtitles / subtitle sync (PlayerController+Subtitles.swift)
    @Published var onlineSubtitles: [OnlineSubtitle] = []
    @Published var onlineStatus: String?
    @Published var onlineBusy = false
    @Published var syncStatus: String?
    @Published var syncBusy = false
    @Published var toast: String?
    /// AirPlay video in progress ("正在通过 AirPlay 播放").
    @Published var airPlayActive = false
    @Published var airPlayNote: String?
    let airPlay = AirPlayVideoController()
    /// The next item should continue on AirPlay (continuous play while casting).
    private var resumeAirPlay = false
    var syncTask: Task<Void, Never>?
    var syncToken: CancellationToken?
    var externalSubtitlePath: String?

    private(set) var current: QueueItem?
    private var queue: [QueueItem] = []
    private var history: [QueueItem] = []
    private var timer: Timer?
    private var hideWork: DispatchWorkItem?
    private var keyMonitor: Any?
    private var pip: MacPiPVideoController?
    private var resumePiP = false
    var pictureInPictureActive: Bool { pip?.isActive == true || pip?.isStarting == true }
    var usesSystemVideoOutput: Bool { externalOutput != nil }
    private var externalOutput: AirPlayVideoController? {
        if let pip, pip.output.isActive || pip.output.isStarting { return pip.output }
        if airPlay.isActive || airPlay.isStarting { return airPlay }
        return nil
    }
    private(set) var preview: PreviewGenerator?
    private var blackouts: [NSWindow] = []
    private var opening = false
    private var dismissedUpNext = false
    /// Segments already skipped or cancelled: no automatic skip again (the button still shows after a seek back).
    private var skipPolicy = SegmentSkipPolicy()
    private var skipCandidates: [SkipCandidate] = []
    private var openToken = 0
    private var tickCount = 0

    /// Subtitle files next to the current file (quick-open windows), listed in the subtitle menu.
    private var sidecars: [URL] = []
    /// Window fully hidden (other window on top, minimised, other Space): the view stops drawing.
    private var presentationSuspended = false

    init(host: PlayerHost) {
        self.host = host
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        airPlay.owner = self
        // Infuse-style chrome: the picture runs edge to edge under a transparent titlebar, so the traffic
        // lights float on the video instead of sitting in a white bar above it.
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden   // the overlay draws the title next to the traffic lights
        window.titlebarSeparatorStyle = .none
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.minSize = NSSize(width: 480, height: 270)
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
        window.setFrameAutosaveName("FreeFusePlayer")
        if window.frame.origin == .zero { window.center() }

        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        videoView.autoresizingMask = [.width, .height]
        container.addSubview(videoView)
        let status = NSHostingView(rootView: AnyView(PlayerStatusBar().environmentObject(self)))
        status.autoresizingMask = [.width, .minYMargin]
        container.addSubview(status)
        statusBarHost = status
        let overlay = NSHostingView(rootView: AnyView(PlayerOverlay().environmentObject(self)))
        overlay.autoresizingMask = [.width, .height]
        container.addSubview(overlay)
        overlayHost = overlay
        window.contentView = container
        layoutChrome()
        applyPreferences(host.prefs)
        #if DEBUG
        // Chrome regression marker: titlebar transparency and whether the content really covers it.
        LaunchMetrics.mark("player-window", detail: "transparent=\(window.titlebarAppearsTransparent) fullSize=\(window.styleMask.contains(.fullSizeContentView)) content=\(Int(container.frame.height))x\(Int(window.frame.height)) appearance=\(window.effectiveAppearance.name.rawValue)")
        #endif

        #if DEBUG
        if ProcessInfo.processInfo.environment["FREEFUSE_SNAPSHOT_DIR"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                guard let self else { return }
                LaunchMetrics.mark("player-frames", detail: "window=\(self.window.frame) container=\(self.container.frame) bar=\(self.statusBarHost?.frame ?? .zero) overlay=\(self.overlayHost?.frame ?? .zero) video=\(self.videoView.frame) content=\(self.window.contentLayoutRect)")
            }
        }
        #endif
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, !(event.window?.firstResponder is NSTextView) else { return event }
            return self.handleKey(event) ? nil : event
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    /// Status strip on top (windowed), video and controls below it; full screen: video fills everything.
    private func layoutChrome() {
        let b = container.bounds
        let bar: CGFloat = isFullScreen ? 0 : Self.statusBarHeight
        statusBarHost?.isHidden = bar == 0
        statusBarHost?.frame = NSRect(x: 0, y: b.height - bar, width: b.width, height: bar)
        let rest = NSRect(x: 0, y: 0, width: b.width, height: max(0, b.height - bar))
        videoView.frame = rest
        overlayHost?.frame = rest
        videoView.setNeedsRedraw()
        #if DEBUG
        if ProcessInfo.processInfo.environment["FREEFUSE_SNAPSHOT_DIR"] != nil {
            LaunchMetrics.mark("player-layout", detail: "container=\(container.frame) bounds=\(container.bounds) bar=\(statusBarHost?.frame ?? .zero) overlay=\(overlayHost?.frame ?? .zero) video=\(videoView.frame) window=\(window.frame) content=\(window.contentLayoutRect) anchor=\(dockAnchor)")
        }
        #endif
    }

    // MARK: Opening

    /// `history` (oldest first) seeds "previous" — e.g. the files before this one in its folder.
    func open(_ item: QueueItem, start: Double?, queue newQueue: [QueueItem], history newHistory: [QueueItem]? = nil) {
        if let newHistory { history = newHistory } else if let current { history.append(current) }
        queue = newQueue
        load(item, start: start)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func load(_ item: QueueItem, start: Double?) {
        openToken += 1
        let token = openToken
        current = item
        opening = true; isBuffering = true; errorMessage = nil; alternatives = []
        upNextTitle = nil; upNextCountdown = nil; dismissedUpNext = false; skipPolicy = SegmentSkipPolicy(); skipCandidates = []; skipSegment = nil
        chapters = []; audioOptions = []; subtitleOptions = []; mediaInfo = nil; resumePrompt = nil
        syncToken?.cancel(); syncTask?.cancel(); syncBusy = false; syncStatus = nil; toast = nil
        onlineSubtitles = []; onlineStatus = nil; onlineBusy = false; externalSubtitlePath = nil; subtitleDelay = 0
        hasPrevious = !history.isEmpty; hasNext = !queue.isEmpty
        let externalPosition = externalOutput?.position; let externalID = externalOutput?.externalPlaybackID; let externalDuration = duration; let externalPaused = externalOutput?.isPaused ?? true
        if airPlay.isActive || airPlay.isStarting || airPlayActive { resumeAirPlay = true; airPlay.abandon(); airPlayActive = false }
        if pictureInPictureActive { resumePiP = true }
        pip?.abandon()
        let old = session; session = nil
        videoView.engine = nil; videoView.onFrame = nil; videoView.overlays = []
        pip = nil; preview = nil
        sidecars = host.sidecarSubtitles(for: item)
        Task {
            if let old {
                if let externalPosition, let externalID { try? await old.updateExternalPlayback(id: externalID, position: externalPosition, duration: externalDuration, paused: externalPaused) }
                try? await old.close()
            }
            guard token == self.openToken else { return }
            await describe(item)
            do {
                let s = try await self.makeSession(item, start: start)
                guard token == self.openToken else { try? await s.close(); return }
                self.session = s
                self.configureEngine(s.engine)
                self.videoView.engine = s.engine
                self.videoView.onFrame = { [weak view = self.videoView] _ in
                    LaunchMetrics.mark("first-frame"); view?.onFrame = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        let st = s.engine.stats
                        LaunchMetrics.mark("decoder", detail: "video=\(st.videoDecoder) hw=\(st.hardwareDecoding) render=\(st.renderPath) route=\(st.videoRouteReason) fallback=\(st.fallbackReason ?? "-") audio=\(st.audioInfo) audioRoute=\(st.audioRouteReason) subtitle=\(st.subtitleInfo) subSource=\(String(describing: s.engine.subtitleSource))")
                    }
                }
                try await s.start(headless: false, muted: false)
                guard token == self.openToken else { try? await s.close(); return }
                self.refreshOverlays()
                if self.presentationSuspended { await self.applyPresentationSuspended() }
                await s.setVolume(Float(self.muted ? 0 : self.volume))
                if self.prefs.defaultSpeed != 1 { await s.setRate(Float(self.prefs.defaultSpeed)); self.rate = self.prefs.defaultSpeed }
                await self.afterStart(s)
                if self.resumePiP { self.resumePiP = false; self.pip?.toggle() }
                else if self.resumeAirPlay { self.resumeAirPlay = false; self.airPlay.begin() }
            } catch {
                guard token == self.openToken else { return }
                self.errorMessage = "无法播放：\(AppModel.describe(error))"
                self.isBuffering = false
                await self.offerAlternatives(after: item, error: error)
            }
            self.opening = false
        }
    }

    /// Re-checks the failed copy's source (grays it out if it is gone) and lists playable copies elsewhere.
    private func offerAlternatives(after item: QueueItem, error: Error) async {
        guard case .library(let ref, let fileID) = item, let model else { return }
        let backend = model.backend, token = openToken, prefer = model.resolvedScope.preferredSourceIDs
        var failed = fileID
        if failed == nil { failed = (try? await backend.playableVersion(of: ref, prefer: prefer))?.file.id }
        if let failed { await backend.reportFailure(fileID: failed) }
        let versions = (try? await backend.store.versions(of: ref, prefer: prefer)) ?? []
        guard token == openToken else { return }
        alternatives = versions.filter { $0.isPlayable && $0.file.id != failed }.prefix(4).map { ($0, "\(model.sourceLabel(for: $0)) · \($0.label)") }
    }

    func playAlternative(_ version: MediaVersion) {
        guard case .library(let ref, _) = current else { return }
        load(.library(ref, fileID: version.file.id), start: nil)
    }

    private func makeSession(_ item: QueueItem, start: Double?) async throws -> any PlaybackDriver {
        try await host.makeSession(item, start: start, options: serverOptions(start: start))
    }

    private func serverOptions(start: Double?) -> ServerPlaybackOptions {
        var o = ServerPlaybackOptions(startTime: start ?? 0)
        switch prefs.transcoding {
        case .original: o.mode = .original
        case .automatic: o.mode = .automatic
        case .q1080: o.mode = .transcode; o.maxBitrate = 8_000_000; o.maxHeight = 1080
        case .q720: o.mode = .transcode; o.maxBitrate = 4_000_000; o.maxHeight = 720
        case .q480: o.mode = .transcode; o.maxBitrate = 1_500_000; o.maxHeight = 480
        }
        return o
    }

    private func describe(_ item: QueueItem) async {
        var badge: EpisodeBadge?
        var file: String?
        switch item {
        case .library(.movie(let id), let fileID):
            let d = try? await model?.store.movieDetail(id: id)
            title = d?.movie.title ?? ""; subtitle = d?.movie.year.map(String.init) ?? ""
            file = await playingFileName(.movie(id), fileID: fileID)
        case .library(.episode(let id), let fileID):
            let e = try? await model?.store.database.reader.read { db -> (Episode, Series, Int)? in
                guard let e = try Episode.fetchOne(db, key: id), let s = try Series.fetchOne(db, key: e.seriesID) else { return nil }
                // Season length for "7 / 10"; a plain COUNT on the local index, no server round trip.
                let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM episode WHERE seriesID = ? AND seasonNumber = ?",
                                             arguments: [e.seriesID, Int64(e.seasonNumber)]) ?? 0
                return (e, s, total)
            }
            title = e?.1.title ?? ""; subtitle = e.map { "\($0.0.code) · \($0.0.title ?? "")" } ?? ""
            // Only show "7 / 10" when the season really has that many episodes here; a partial season
            // (2 sample files of season 4) would otherwise read "7 / 2".
            if let e { badge = EpisodeBadge(code: e.0.code, season: e.0.seasonNumber, episode: e.0.episodeNumber,
                                            total: e.2 >= e.0.episodeNumber ? e.2 : nil) }
            file = await playingFileName(.episode(id), fileID: fileID)
        case .library(.series, _): title = ""; subtitle = ""
        case .server(_, let si):
            title = si.seriesTitle ?? si.title
            subtitle = si.kind == .episode ? String(format: "S%02dE%02d · %@", si.seasonNumber ?? 0, si.episodeNumber ?? 0, si.title) : (si.year.map(String.init) ?? "")
            if si.kind == .episode, let season = si.seasonNumber, let episode = si.episodeNumber {
                // Servers rarely report a season length per item; show the code alone rather than fetch a list.
                badge = EpisodeBadge(code: String(format: "S%02dE%02d", season, episode), season: season, episode: episode, total: nil)
            }
            file = si.versions.first?.name ?? si.title
        case .entry(_, let e): title = e.name; subtitle = ""; file = e.name
        case .url(let u):
            title = u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent; subtitle = ""
            file = title
        }
        episodeBadge = badge
        setFileName(file)
        window.title = subtitle.isEmpty ? title : "\(title) — \(subtitle)"
        if let next = queue.first { upNextTitle = nil; _ = next }
    }

    /// File name of the copy actually playing (never a token URL), for the short-lived line in the plate.
    private func playingFileName(_ ref: MediaItemRef, fileID: Int64?) async -> String? {
        guard let store = model?.store else { return nil }
        if let fileID, let f = try? await store.database.reader.read({ try MediaFile.fetchOne($0, key: fileID) }) {
            return f.fileName
        }
        let versions = (try? await store.versions(of: ref)) ?? []
        return versions.first?.file.fileName
    }

    /// Shows the file name for six seconds, then fades it out so it does not sit on the picture.
    private func setFileName(_ name: String?) {
        fileNameToken += 1
        let token = fileNameToken
        fileName = name
        guard let name, !name.isEmpty else { showFileName = false; return }
        showFileName = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.fileNameToken == token else { return }
            withAnimation(.easeOut(duration: 0.6)) { self.showFileName = false }
        }
    }

    // MARK: Dock position

    private static let dockAnchorKey = "player.dockAnchor"
    private static func loadDockAnchor() -> CGPoint {
        guard let d = UserDefaults.standard.dictionary(forKey: dockAnchorKey),
              let x = d["x"] as? Double, let y = d["y"] as? Double else { return CGPoint(x: 0.5, y: 0.9) }
        return CGPoint(x: x, y: y)
    }
    private static func saveDockAnchor(_ p: CGPoint) {
        UserDefaults.standard.set(["x": Double(p.x), "y": Double(p.y)], forKey: dockAnchorKey)
    }
    /// Free placement inside the window; the view clamps against the dock size before calling this.
    func moveDock(to point: CGPoint) {
        dockAnchor = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }
    func resetDock() { dockAnchor = CGPoint(x: 0.5, y: 0.9) }

    private func configureEngine(_ e: PlayerEngine) {
        e.renderSettings = prefs.renderSettings
        e.audioPassthrough = prefs.audioPassthrough && prefs.dolbyAtmos
        e.setAudioOutputMode(AudioOutputMode(rawValue: prefs.audioOutputMode) ?? .automatic)
        var a = e.audioFilters.settings
        a.lfeMixLevel = prefs.lfeInDownmix ? 0.7071 : 0
        a.normalize = prefs.downmixVolume == "normalized"
        e.setAudioProcessing(a)
        e.subtitles.style = prefs.subtitleStyle
        e.subtitles.visible = subtitlesVisible
    }

    private func afterStart(_ s: any PlaybackDriver) async {
        let e = s.engine
        e.videoDecoder?.deinterlaceMode = deinterlace
        mediaInfo = e.info
        chapters = e.info?.chapters ?? []
        let serverSegments = await s.mediaSegments()
        skipCandidates = SkipCandidate.build(server: serverSegments, chapters: chapters)
        playMethod = await s.playbackSnapshot().playMethod
        // Preview thumbnails from an independent demuxer (Infuse FCLivePreviewGenerator).
        let req = await s.currentPlayable.openRequest()
        preview = PreviewGenerator(url: req.url, options: req.options)
        buildTrackLists()
        autoSelectTracks()
        if MacPiPVideoController.isSupported { pip = MacPiPVideoController(owner: self) }
        updateSkipButton()
        hasPrevious = !history.isEmpty; hasNext = !queue.isEmpty
        if case .external(let path)? = e.subtitleSource { externalSubtitlePath = path }
        autoFetchSubtitlesIfNeeded()
    }

    private func buildTrackLists() {
        guard let info = engine?.info else { return }
        audioOptions = info.audioStreams.map { s in
            TrackOption(id: "a\(s.index)", title: s.title ?? Languages.name(for: s.language ?? "und"),
                        detail: [Languages.name(for: s.language ?? "und"), s.codec.uppercased(), s.channelLayout ?? "\(s.channels)ch"].joined(separator: " · "),
                        source: nil, audioIndex: s.index)
        }
        var subs = info.subtitleStreams.map { s in
            TrackOption(id: "s\(s.index)", title: s.title ?? Languages.name(for: s.language ?? "und"),
                        detail: [Languages.name(for: s.language ?? "und"), s.codec.uppercased(), s.isForced ? "强制" : nil].compactMap { $0 }.joined(separator: " · "),
                        source: .embedded(s.index), audioIndex: nil)
        }
        for url in sidecars.reversed() where engine?.subtitleSource != .external(url.path) {
            subs.insert(TrackOption(id: "x\(url.path)", title: url.lastPathComponent, detail: "外挂 · " + url.pathExtension.uppercased(), source: .external(url.path), audioIndex: nil), at: 0)
        }
        if case .external(let path)? = engine?.subtitleSource {
            subs.insert(TrackOption(id: "x\(path)", title: "外挂字幕", detail: (path as NSString).pathExtension.uppercased(), source: .external(path), audioIndex: nil), at: 0)
        }
        subtitleOptions = subs
        selectedAudio = engine?.tracks.audio
        selectedSubtitle = engine?.subtitleSource
    }

    /// Infuse language preferences: audio by language, subtitles On / Forced Only / Off.
    private func autoSelectTracks() {
        guard let e = engine, let info = e.info else { return }
        let prefs = self.prefs
        if let cur = e.tracks.audio, let curLang = info.streams.first(where: { $0.index == cur })?.language?.lowercased(),
           !prefs.preferredAudioLanguages.contains(where: { curLang.hasPrefix($0) }) {
            for l in prefs.preferredAudioLanguages {
                if let s = info.audioStreams.first(where: { $0.language?.lowercased().hasPrefix(l) == true }) { selectAudio(s.index); break }
            }
        }
        guard e.subtitleSource == nil else { return }
        let streams = info.subtitleStreams
        var pick: StreamInfo?
        switch prefs.subtitleAuto {
        case .off: pick = nil
        case .forcedOnly: pick = streams.first(where: Self.isForcedTrack)
        case .preferred:
            for l in prefs.preferredSubtitleLanguages where pick == nil {
                let candidates = streams.filter { $0.language?.lowercased().hasPrefix(l) == true && !Self.isForcedTrack($0) && !Self.isCommentary($0) }
                pick = candidates.min { Self.subtitleRank($0) < Self.subtitleRank($1) }
            }
            if pick == nil { pick = streams.first(where: \.isDefault) ?? streams.first(where: Self.isForcedTrack) }
        }
        if let pick { selectSubtitle(.embedded(pick.index)) }
    }

    /// Forced flags often live only in the track title ("English forced PGS").
    static func isForcedTrack(_ s: StreamInfo) -> Bool { s.isForced || (s.title ?? "").lowercased().contains("forced") || (s.title ?? "").contains("强制") }
    static func isCommentary(_ s: StreamInfo) -> Bool { (s.title ?? "").lowercased().contains("commentary") || (s.title ?? "").contains("评论") }
    /// Lower is better: full dialogue before SDH, default flag first, text before bitmap (sharper, restylable).
    static func subtitleRank(_ s: StreamInfo) -> (Int, Int, Int, Int) {
        let t = (s.title ?? "").lowercased()
        let sdh = t.contains("sdh") || t.contains("hearing") || t.hasSuffix(" cc") || t.contains("[cc]") || t.contains("听障") ? 1 : 0
        let bitmap = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"].contains(s.codec) ? 1 : 0
        return (sdh, s.isDefault ? 0 : 1, bitmap, s.index)
    }

    // MARK: Tick

    private func tick() async {
        guard let s = session else { return }
        let e = s.engine
        if await s.isClosed {
            let final = await s.playbackSnapshot()
            guard session === s else { return }
            if let failure = final.failureMessage {
                position = final.position; duration = final.duration
                errorMessage = "播放失败：\(failure)"; isPlaying = false; isBuffering = false
                return
            }
            if !opening { await playbackEnded() }
            return
        }
        let snap = await s.playbackSnapshot()
        snapshot = snap
        if let output = externalOutput, let p = output.position {
            position = p; duration = snap.duration; isPlaying = output.isPlaying; isBuffering = output.isBuffering
            if let id = output.externalPlaybackID { try? await s.updateExternalPlayback(id: id, position: p, duration: duration, paused: output.isPaused) }
            updateSkipButton(); return
        }
        position = snap.position; duration = snap.duration
        let st = e.state
        isPlaying = st == .playing
        isBuffering = st == .buffering || st == .opening
        if case .failed(let msg) = st { errorMessage = "播放失败：\(msg)" }
        if showHUD { stats = e.stats }
        tickCount &+= 1
        if tickCount % 25 == 0 {
            let snapshot = e.stats
            if let reason = snapshot.fallbackReason { LaunchMetrics.mark("decoder-fallback", detail: reason) }
            if let audio = snapshot.audioOutput, let data = try? JSONEncoder().encode(audio), let json = String(data: data, encoding: .utf8) {
                LaunchMetrics.mark("audio-output", once: false, detail: json)
            }
        }
        updateSkipButton()
        updateUpNext()
        pip?.invalidatePlaybackState()
    }

    private func updateSkipButton() {
        let candidate = skipCandidates.first { position >= $0.start && position < $0.end - 1 && !skipPolicy.isDismissed($0.segment) }
        let preference = candidate?.kind == .credits ? prefs.skipCredits : prefs.skipIntros
        let mode: SegmentSkipMode
        switch preference { case .off: mode = .off; case .on: mode = .button; case .autoDelay: mode = .autoDelay; case .autoInstant: mode = .autoInstant }
        let decision = skipPolicy.update(candidate?.segment, mode: mode, playing: isPlaying && !isBuffering, now: ProcessInfo.processInfo.systemUptime)
        guard let candidate else { skipSegment = nil; return }
        let label: String
        switch candidate.kind {
        case .credits: label = queue.isEmpty ? "跳过片尾" : "下一集"
        case .recap: label = "跳过前情回顾"
        case .preview: label = "跳过预告"
        case .commercial: label = "跳过广告"
        case .intro: label = "跳过片头"
        }
        switch decision {
        case .hidden: skipSegment = nil
        case .offer(let remaining):
            let autoAt = isPlaying && !isBuffering ? remaining.map { Date().addingTimeInterval($0) } : nil
            skipSegment = SkipOffer(label: label, kind: candidate.kind, start: candidate.start, end: candidate.end,
                                    autoAt: autoAt, autoRemaining: remaining)
        case .skip:
            skipSegment = SkipOffer(label: label, kind: candidate.kind, start: candidate.start, end: candidate.end, autoAt: nil, autoRemaining: nil)
            performSkip()
        }
    }

    func performSkip() {
        guard let seg = skipSegment else { return }
        skipPolicy.markSkipped(MediaSegment(kind: seg.kind, start: seg.start, end: seg.end))
        if seg.kind == .credits && !queue.isEmpty { next() } else { seek(to: seg.end) }
        skipSegment = nil
    }

    func dismissSkip() {
        guard let seg = skipSegment else { return }
        skipPolicy.dismiss(MediaSegment(kind: seg.kind, start: seg.start, end: seg.end))
        skipSegment = nil
    }

    private func updateUpNext() {
        guard prefs.continuousPlay, let next = queue.first, duration > 60, !dismissedUpNext else { upNextTitle = nil; upNextCountdown = nil; return }
        let remaining = duration - position
        if remaining < 25 && remaining > 0 {
            upNextCountdown = Int(remaining.rounded(.up))
            if upNextTitle == nil { Task { upNextTitle = await queueTitle(next) } }
        } else { upNextCountdown = nil; upNextTitle = nil }
    }

    private func queueTitle(_ q: QueueItem) async -> String {
        switch q {
        case .library(.episode(let id), _):
            let e = try? await model?.store.database.reader.read { try Episode.fetchOne($0, key: id) }
            return e.map { "\($0.code) · \($0.title ?? "")" } ?? "下一集"
        case .library(.movie(let id), _): return (try? await model?.store.movieDetail(id: id))?.movie.title ?? "下一部"
        case .server(_, let si): return si.title
        case .entry(_, let e): return e.name
        case .url(let u): return u.lastPathComponent
        default: return "下一个"
        }
    }

    func dismissUpNext() { dismissedUpNext = true; upNextTitle = nil; upNextCountdown = nil }

    private func playbackEnded() async {
        if prefs.continuousPlay, !queue.isEmpty { next(); return }
        if case .library(.episode(let id), _)? = current, prefs.continuousPlay, prefs.autoSelectNext, let model {
            let following = await model.followingEpisodes(after: id)
            if !following.isEmpty { queue = following; next(); return }
        }
        close()
    }

    // MARK: Controls

    func togglePlay() {
        if let output = externalOutput { output.togglePlay(); isPlaying = output.isPlaying; flashControls(); return }
        guard let s = session else { return }
        Task { if s.engine.playbackRequested { try? await s.pause() } else { try? await s.play() }; await tick() }
        flashControls()
    }

    func seek(to t: Double) {
        guard let s = session else { return }
        let target = min(max(0, t), max(0, duration - 0.5))
        position = target
        if let output = externalOutput { output.seek(to: target); return }
        Task { try? await s.seek(to: target) }
    }

    func skip(_ forward: Bool) {
        if prefs.skipMode == .chapters, !chapters.isEmpty { forward ? nextChapter() : prevChapter(); return }
        seek(to: position + (forward ? prefs.forwardSkip : -prefs.backwardSkip))
        flashControls()
    }

    func nextChapter() {
        if let c = chapters.first(where: { $0.start > position + 1 }) { seek(to: c.start) } else { next() }
    }
    func prevChapter() {
        let starts = chapters.map(\.start).filter { $0 < position - 3 }
        seek(to: starts.last ?? 0)
    }

    func next() {
        guard !queue.isEmpty else { close(); return }
        if let current { history.append(current) }
        load(queue.removeFirst(), start: nil)
    }
    func previous() {
        if position > 5 || history.isEmpty { seek(to: 0); return }
        if let current { queue.insert(current, at: 0) }
        load(history.removeLast(), start: nil)
    }

    func setVolume(_ v: Double) {
        volume = min(usesSystemVideoOutput ? 1 : prefs.volumeBoost, max(0, v)); muted = false
        externalOutput?.player.volume = Float(min(1, volume)); externalOutput?.player.isMuted = false
        Task { await session?.setVolume(Float(volume)) }
    }
    func toggleMute() { muted.toggle(); externalOutput?.player.isMuted = muted; Task { await session?.setVolume(Float(muted ? 0 : volume)) } }

    func setRate(_ r: Double) {
        rate = min(4, max(0.25, r))
        externalOutput?.setRate(rate)
        Task { await session?.setRate(Float(rate)) }
    }

    func selectAudio(_ index: Int?) { engine?.selectAudio(index); selectedAudio = index }
    func selectSubtitle(_ src: SubtitleSource?) {
        engine?.selectSubtitle(src); selectedSubtitle = src
        if case .external(let path)? = src { externalSubtitlePath = path }
        if src != nil { subtitlesVisible = true; engine?.subtitles.visible = true }
        refreshOverlays()
    }

    /// The subtitle overlay makes the view redraw on every display refresh, so attach it only while subtitles show.
    func refreshOverlays() {
        guard let e = engine, !presentationSuspended else { videoView.overlays = []; return }
        videoView.overlays = e.subtitleSource != nil && subtitlesVisible ? [e.subtitles] : []
        videoView.setNeedsRedraw()
    }

    func cycleAudio() {
        guard !audioOptions.isEmpty else { return }
        let idx = audioOptions.firstIndex { $0.audioIndex == selectedAudio } ?? -1
        selectAudio(audioOptions[(idx + 1) % audioOptions.count].audioIndex)
    }
    func cycleSubtitle() {
        let opts: [SubtitleSource?] = [nil] + subtitleOptions.map(\.source)
        let idx = opts.firstIndex { $0 == selectedSubtitle } ?? 0
        selectSubtitle(opts[(idx + 1) % opts.count])
    }
    func toggleSubtitles() { subtitlesVisible.toggle(); engine?.subtitles.visible = subtitlesVisible; refreshOverlays() }

    func setSubtitleDelay(_ d: Double) { subtitleDelay = d; engine?.subtitles.delay = d }
    func setAudioDelay(_ d: Double) { audioDelay = d; engine?.setAudioDelay(d) }
    func setSubtitleStyle(_ style: SubtitleStyle) { prefs.subtitleStyle = style; engine?.subtitles.style = style }

    func loadExternalSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectSubtitle(.external(url.path))
        subtitleOptions.insert(TrackOption(id: "x\(url.path)", title: url.lastPathComponent, detail: url.pathExtension.uppercased(), source: .external(url.path), audioIndex: nil), at: 0)
    }

    func loadExternalAudio() {
        let panel = NSOpenPanel()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try engine?.selectExternalAudio(url: url.path); selectedAudio = nil
            audioOptions.append(TrackOption(id: "ext\(url.path)", title: url.lastPathComponent, detail: "外挂音轨", source: nil, audioIndex: -1))
        } catch { errorMessage = "外挂音轨无法打开：\(AppModel.describe(error))" }
    }

    func setGravity(_ g: VideoGravity) { gravity = g; videoView.gravity = g }
    func setAspect(_ a: AspectOverride) { aspect = a; videoView.aspect = a }
    func setZoom(_ z: Double) { zoom = z; videoView.zoom = z }
    func setUpscale(_ u: UpscaleMode) { upscale = u; videoView.upscale = u }
    func setAmbient(_ a: AmbientMode) { ambient = a; videoView.ambient = a }
    func setDeinterlace(_ d: DeinterlaceMode) { deinterlace = d; engine?.videoDecoder?.deinterlaceMode = d }

    func togglePiP() {
        guard !airPlay.isActive, !airPlay.isStarting else { showToast("请先断开 AirPlay，再进入画中画"); return }
        guard let pip else { showToast("当前设备不支持画中画"); return }
        pip.toggle()
    }
    func toggleFullScreen() { window.toggleFullScreen(nil) }
    func toggleFloat() { floatOnTop.toggle(); window.level = floatOnTop ? .floating : .normal }

    func flashControls() {
        controlsVisible = true
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isPlaying, !self.showSettings else { return }
            withAnimation(.easeOut(duration: 0.3)) { self.controlsVisible = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    func applyPreferences(_ p: Preferences) {
        upscale = UpscaleMode(rawValue: p.upscale) ?? .auto; videoView.upscale = upscale
        ambient = AmbientMode(rawValue: p.ambient) ?? .off; videoView.ambient = ambient
        deinterlace = DeinterlaceMode(rawValue: p.deinterlace) ?? .bwdif
        if let e = engine {
            e.setRenderSettings(p.renderSettings)
            e.setAudioOutputMode(AudioOutputMode(rawValue: p.audioOutputMode) ?? .automatic)
            e.subtitles.style = p.subtitleStyle
            e.videoDecoder?.deinterlaceMode = deinterlace
        }
        if volume > p.volumeBoost { setVolume(p.volumeBoost) }
    }

    func exportPlaybackDiagnostics() {
        guard let engine else { return }
        struct Report: Encodable {
            let schemaVersion: Int
            let capturedAt: Date
            let appVersion: String
            let operatingSystem: String
            let position: Double
            let playbackRequested: Bool
            let stats: PlaybackStats
            let videoDisplay: VideoDisplayDiagnostics
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "FreeFuse-playback-diagnostics.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var stats = engine.stats
        // Arbitrary backend error descriptions may contain a resource URL. Export only structured playback facts.
        stats.fallbackReason = nil
        if stats.audioOutput?.error != nil { stats.audioOutput?.error = "audio-output-error" }
        stats.subtitleInfo = stats.subtitleInfo.isEmpty ? "" : "subtitle-active"
        let report = Report(schemaVersion: 2, capturedAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "development",
            operatingSystem: ProcessInfo.processInfo.operatingSystemVersionString,
            position: engine.currentTime, playbackRequested: engine.playbackRequested, stats: stats,
            videoDisplay: videoView.diagnostics)
        do {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(report).write(to: url, options: .atomic)
            showToast("已导出播放诊断")
        } catch { showToast("诊断导出失败：\(error.localizedDescription)") }
    }

    // MARK: Keyboard

    func perform(_ action: HotkeyAction) {
        switch action {
        case .playPause: togglePlay()
        case .stop: close()
        case .skipBack: skip(false)
        case .skipForward: skip(true)
        case .prevChapter: prevChapter()
        case .nextChapter: nextChapter()
        case .prevItem: previous()
        case .nextItem: next()
        case .advancedOptions: withAnimation { showSettings.toggle() }; controlsVisible = true
        case .fullscreen: toggleFullScreen()
        case .exitFullscreen:
            if showSettings { showSettings = false } else if isFullScreen { toggleFullScreen() }
        case .pip: togglePiP()
        case .floatOnTop: toggleFloat()
        case .speedUp: setRate(rate + 0.25)
        case .speedDown: setRate(rate - 0.25)
        case .speedNormal: setRate(1)
        case .volumeUp: setVolume(volume + 0.1)
        case .volumeDown: setVolume(volume - 0.1)
        case .mute: toggleMute()
        case .cycleAudio: cycleAudio()
        case .cycleSubtitle: cycleSubtitle()
        case .toggleSubtitles: toggleSubtitles()
        case .hud: showHUD.toggle(); if showHUD, let e = engine { stats = e.stats }
        }
    }

    /// Opened from TV mode: OK toggles playback, Esc/Back leaves the player (remote semantics).
    var tvMode = false

    private func handleKey(_ event: NSEvent) -> Bool {
        if tvMode {
            switch event.keyCode {
            case 36, 76: togglePlay(); return true
            case 53, 51:
                if showSettings { withAnimation { showSettings = false } } else { close() }
                return true
            default: break
            }
        }
        for action in HotkeyAction.allCases {
            if let combo = prefs.hotkeys[action.rawValue] ?? HotkeyAction.defaults[action.rawValue], combo.matches(event) {
                perform(action); return true
            }
        }
        return false
    }

    // MARK: Window

    func close() { window.close() }

    // MARK: AirPlay

    func airPlayChanged(active: Bool, note: String?) {
        airPlayActive = active; airPlayNote = note
        if active { showToast("正在通过 AirPlay 播放" + (note.map { "（\($0)）" } ?? "") + "。字幕与杜比视界处理在 AirPlay 下不可用。") }
    }

    func externalVideoEnded(at position: Double, finished: Bool, resume: Bool) {
        if finished { resumePiP = !queue.isEmpty; next(); return }
        guard let s = session else { return }
        Task { try? await s.resumeLocalPlayback(at: position, autoplay: resume); guard session === s else { return }; await tick() }
    }

    func airPlayEnded(at position: Double, finished: Bool, resume: Bool = true) {
        airPlayActive = false; airPlayNote = nil
        guard let s = session else { return }
        if finished { resumeAirPlay = !queue.isEmpty; next(); return }
        Task { try? await s.resumeLocalPlayback(at: position, autoplay: resume); guard session === s else { return }; await tick() }
    }

    func windowWillClose(_ notification: Notification) {
        openToken += 1
        timer?.invalidate(); timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }; keyMonitor = nil
        let externalPosition = externalOutput?.position; let externalID = externalOutput?.externalPlaybackID; let externalDuration = duration; let externalPaused = externalOutput?.isPaused ?? true
        pip?.abandon(); pip = nil; resumePiP = false
        airPlay.abandon(); airPlayActive = false; resumeAirPlay = false
        removeBlackouts()
        let s = session; session = nil
        videoView.engine = nil
        Task {
            if let s {
                if let externalPosition, let externalID { try? await s.updateExternalPlayback(id: externalID, position: externalPosition, duration: externalDuration, paused: externalPaused) }
                try? await s.close()
            }
            self.host.playerDidClose(self)
        }
    }

    func windowDidResize(_ notification: Notification) { layoutChrome() }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isFullScreen = true
        layoutChrome()
        if prefs.blankOtherDisplays {
            for screen in NSScreen.screens where screen != window.screen {
                let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
                w.backgroundColor = .black; w.level = .statusBar; w.isReleasedWhenClosed = false
                w.setFrame(screen.frame, display: true); w.orderFrontRegardless()
                blackouts.append(w)
            }
        }
    }
    func windowDidExitFullScreen(_ notification: Notification) { isFullScreen = false; layoutChrome(); removeBlackouts(); syncWindowButtons() }

    /// Traffic lights fade together with the transport controls (they are the windowed close button).
    private func syncWindowButtons() {
        let alpha: CGFloat = controlsVisible || !isPlaying ? 1 : 0
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(b)?.animator().alphaValue = alpha
            }
        }
    }
    private func removeBlackouts() { blackouts.forEach { $0.close() }; blackouts = [] }

    func windowDidChangeScreen(_ notification: Notification) { videoView.setNeedsRedraw() }

    // MARK: Occlusion

    /// Covered, minimised or on another Space: stop drawing (the session keeps the clock/audio going).
    func windowDidChangeOcclusionState(_ notification: Notification) {
        let hidden = !window.occlusionState.contains(.visible)
        guard hidden != presentationSuspended else { return }
        presentationSuspended = hidden
        Task { await applyPresentationSuspended() }
        #if DEBUG
        if let e = engine {
            let before = e.stats.presentedFrames
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                LaunchMetrics.mark("occlusion", once: false, detail: "hidden=\(hidden) presented+2s=\(e.stats.presentedFrames - before) dropped=\(e.stats.droppedFrames)")
            }
        }
        #endif
    }

    private func applyPresentationSuspended() async {
        guard let s = session else { return }
        let suspend = presentationSuspended
        guard await s.setPresentationSuspended(suspend), session === s, suspend == presentationSuspended else { return }
        videoView.engine = suspend ? nil : s.engine
        refreshOverlays()
    }
}


struct SkipOffer: Equatable {
    let label: String
    let kind: MediaSegment.Kind
    let start: Double
    let end: Double
    /// Automatic skip time (自动（延迟）); nil = button only.
    let autoAt: Date?
    let autoRemaining: Double?
}

/// One skippable range, from server markers when available, else from chapter titles.
struct SkipCandidate: Equatable {
    let kind: MediaSegment.Kind
    let start: Double
    let end: Double

    var segment: MediaSegment { MediaSegment(kind: kind, start: start, end: end) }

    static func build(server: [MediaSegment], chapters: [Chapter]) -> [SkipCandidate] {
        let server = MediaSegment.sanitized(server)
        if !server.isEmpty { return server.map { SkipCandidate(kind: $0.kind, start: $0.start, end: $0.end) } }
        let pattern = /(?i)(intro|opening|^op$|recap|previously|片头|前情|credits|ending|^ed$|片尾)/
        return chapters.filter { $0.title.contains(pattern) && $0.end - $0.start >= 1 }.map { c in
            let lower = c.title.lowercased()
            let kind: MediaSegment.Kind = lower.contains("credit") || lower.contains("ending") || lower == "ed" || c.title.contains("片尾") ? .credits
                : (lower.contains("recap") || lower.contains("previously") || c.title.contains("前情") ? .recap : .intro)
            return SkipCandidate(kind: kind, start: c.start, end: c.end)
        }
    }
}
