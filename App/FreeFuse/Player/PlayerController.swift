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

enum PlayerSidebarMode: Equatable {
    case none, settings, playlist
}

struct PlayerOSD: Equatable {
    let symbol: String
    let text: String
    let progress: Double?
}

struct PlaylistEntryItem: Identifiable, Equatable {
    let id: Int
    let title: String
    let isCurrent: Bool
}

/// Top-left plate: the episode code plus how many episodes the season has (Infuse shows "S4E7"),
/// and the file name for a few seconds after playback starts so it never sits on the picture.
enum SleepTimerMode: Equatable {
    case off
    case until(Date)
    case afterCurrent
}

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
    private let container = NSView()
    private let interactionView = PlayerInteractionView()
    private var overlayHost: NSHostingView<AnyView>?
    private(set) var session: (any PlaybackDriver)?
    var engine: PlayerEngine? { session?.engine }

    // Published UI state
    @Published var title = ""
    @Published var subtitle = ""
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var isPlaying = false {
        didSet {
            if isPlaying != oldValue {
                syncWindowButtons()
                if isPlaying { flashControls() }
                else { controlsVisible = true; hideWork?.cancel() }
            }
        }
    }
    @Published var isBuffering = true
    @Published var volume: Double = 1
    @Published var muted = false
    @Published var rate: Double = 1
    @Published var chapters: [Chapter] = []
    @Published var audioOptions: [TrackOption] = []
    @Published var subtitleOptions: [TrackOption] = []
    @Published var selectedAudio: Int?
    @Published var selectedSubtitle: SubtitleSource?
    @Published var selectedSecondarySubtitle: SubtitleSource?
    @Published var subtitlesVisible = true
    @Published var danmakuPath: String?
    @Published var danmakuVisible = true
    @Published var availableSidecarDanmaku: URL?
    @Published var subtitleDelay: Double = 0
    @Published var audioDelay: Double = 0
    @Published var loopA: Double?
    @Published var loopB: Double?
    @Published var loopMode: PlaylistLoopMode = .off
    @Published var shuffleMode = false
    @Published var bookmarks: [PlaybackBookmark] = []
    @Published var sleepTimer: SleepTimerMode = .off
    @Published var sleepRemainingText: String?
    @Published var userRotation: Int = 0
    @Published var flipHorizontal = false
    @Published var flipVertical = false
    @Published var videoEqualizer = VideoEqualizer()
    @Published var audioEqualizer = AudioEqualizer()
    @Published var preserveAudioPitch = true
    @Published var postProcess = PostProcessSettings()
    @Published var customShaderError: String?
    @Published var discMenu: DiscMenuController?
    @Published var isInDiscMenu = false
    @Published var controlsVisible = true { didSet { if controlsVisible != oldValue { syncWindowButtons() } } }
    @Published var sidebar: PlayerSidebarMode = .none {
        didSet {
            if sidebar != oldValue {
                syncWindowButtons()
                if sidebar == .none { flashControls() } else { hideWork?.cancel() }
            }
        }
    }
    var showSettings: Bool {
        get { sidebar == .settings }
        set { sidebar = newValue ? .settings : .none }
    }
    @Published var isHoveringControls = false
    @Published var osd: PlayerOSD?
    @Published var playlistItems: [PlaylistEntryItem] = []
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
    @Published var hasPrevious = false
    @Published var hasNext = false
    @Published var mediaInfo: MediaInfo?
    /// Episode code / season length for the top-left plate; nil for movies and plain files.
    @Published var episodeBadge: EpisodeBadge?
    /// Name of the file being played (never a stream URL), shown briefly after an episode starts.
    @Published var fileName: String?
    @Published var showFileName = false
    /// Dock centre as a fraction of the window content (0…1). Free placement, remembered across launches.
    @Published var dockAnchor = PlayerController.loadDockAnchor()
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
    @Published private(set) var isUsingSystemVideoLayer = false
    var pictureInPictureActive: Bool { pip?.isActive == true || pip?.isStarting == true }
    var usesExternalVideoOutput: Bool { externalOutput != nil }
    var usesSystemVideoOutput: Bool { externalOutput != nil || isUsingSystemVideoLayer || engine?.systemVideo != nil }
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
    private var hoveredRegions: Set<String> = []
    private var osdToken = 0
    private var hasSizedForVideo = false
    private var currentSeriesID: Int64?
    private var applyingMemory = false
    private var closeAfterExitFullScreen = false
    var isMouseInsideWindow = false {
        didSet {
            if isMouseInsideWindow != oldValue {
                if !isMouseInsideWindow { hideWork?.cancel() } else { flashControls() }
            }
        }
    }

    let sessionID = UUID()
    private(set) var playbackEpoch = UUID()
    /// Subtitle files next to the current file (quick-open windows), listed in the subtitle menu.
    private var sidecars: [URL] = []
    /// Window fully hidden (other window on top, minimised, other Space): the view stops drawing.
    private var presentationSuspended = false

    init(host: PlayerHost) {
        self.host = host
        self.volume = host.prefs.volume
        self.audioEqualizer = host.prefs.audioEqualizer
        self.preserveAudioPitch = host.prefs.preserveAudioPitch
        self.postProcess = host.prefs.postProcessSettings
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 720),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        PluginManager.shared.registerSession(sessionID: sessionID, playbackEpoch: playbackEpoch, player: self)
        PluginManager.shared.activePlayer = self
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
        if window.frame.origin == .zero { window.center() }

        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        videoView.autoresizingMask = [.width, .height]
        container.addSubview(videoView)
        videoView.onPostProcessActiveChange = { [weak self] _ in
            self?.syncPostProcessActive()
        }
        videoView.onCustomShaderStateChange = { [weak self] err in
            self?.customShaderError = err
        }
        interactionView.player = self
        interactionView.autoresizingMask = [.width, .height]
        container.addSubview(interactionView)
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

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window, !(event.window?.firstResponder is NSTextView) else { return event }
            return self.handleKey(event) ? nil : event
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
    }

    /// Video fills the entire content view in both windowed and full-screen modes; titlebar floats above it.
    private func layoutChrome() {
        let b = container.bounds
        videoView.frame = b
        interactionView.frame = b
        overlayHost?.frame = b
        videoView.setNeedsRedraw()
        #if DEBUG
        if ProcessInfo.processInfo.environment["FREEFUSE_SNAPSHOT_DIR"] != nil {
            LaunchMetrics.mark("player-layout", detail: "container=\(container.frame) bounds=\(container.bounds) overlay=\(overlayHost?.frame ?? .zero) video=\(videoView.frame) window=\(window.frame) anchor=\(dockAnchor)")
        }
        #endif
    }

    // MARK: Opening

    /// `history` (oldest first) seeds "previous" — e.g. the files before this one in its folder.
    func open(_ item: QueueItem, start: Double?, queue newQueue: [QueueItem], history newHistory: [QueueItem]? = nil) {
        if let newHistory { history = newHistory } else if let current { history.append(current) }
        queue = newQueue
        load(item, start: start)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func load(_ item: QueueItem, start: Double?) {
        openToken += 1
        let token = openToken
        let capturedEpoch = UUID()
        playbackEpoch = capturedEpoch
        PluginManager.shared.updatePlaybackEpoch(sessionID: sessionID, playbackEpoch: capturedEpoch)
        isUsingSystemVideoLayer = false
        current = item
        opening = true; isBuffering = true; errorMessage = nil; alternatives = []
        upNextTitle = nil; upNextCountdown = nil; dismissedUpNext = false; skipPolicy = SegmentSkipPolicy(); skipCandidates = []; skipSegment = nil
        chapters = []; audioOptions = []; subtitleOptions = []; mediaInfo = nil
        aspect = .auto; videoView.aspect = .auto
        gravity = .fit; videoView.gravity = .fit
        zoom = 1; videoView.zoom = 1
        verticalShift = 0; videoView.verticalShift = 0
        userRotation = 0; flipHorizontal = false; flipVertical = false; videoEqualizer = VideoEqualizer()
        loopA = nil; loopB = nil; bookmarks = []
        selectedSecondarySubtitle = nil; danmakuPath = nil; danmakuVisible = true; availableSidecarDanmaku = nil
        discMenu = nil; isInDiscMenu = false
        syncToken?.cancel(); syncTask?.cancel(); syncBusy = false; syncStatus = nil; toast = nil
        onlineSubtitles = []; onlineStatus = nil; onlineBusy = false; externalSubtitlePath = nil; subtitleDelay = 0; audioDelay = 0
        currentSeriesID = nil; closeAfterExitFullScreen = false
        hasPrevious = !history.isEmpty; hasNext = !queue.isEmpty
        refreshPlaylistItems()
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
            guard token == self.openToken && capturedEpoch == self.playbackEpoch else { return }
            await describe(item)
            guard token == self.openToken && capturedEpoch == self.playbackEpoch else { return }
            do {
                let s = try await self.makeSession(item, start: start)
                guard token == self.openToken && capturedEpoch == self.playbackEpoch else { try? await s.close(); return }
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
                if let backendSession = s as? BackendPlaybackSession {
                    await backendSession.setDiscInteractiveMenus(self.prefs.discInteractiveMenus)
                }
                try await s.start(headless: false, muted: false)
                guard token == self.openToken && capturedEpoch == self.playbackEpoch && self.session === s else { try? await s.close(); return }
                self.refreshOverlays()
                if self.presentationSuspended { await self.applyPresentationSuspended() }
                await s.setVolume(Float(self.muted ? 0 : self.volume))
                if self.prefs.defaultSpeed != 1 {
                    guard token == self.openToken && capturedEpoch == self.playbackEpoch && self.session === s else { try? await s.close(); return }
                    await s.setRate(Float(self.prefs.defaultSpeed))
                    guard token == self.openToken && capturedEpoch == self.playbackEpoch && self.session === s else { try? await s.close(); return }
                    self.rate = self.prefs.defaultSpeed
                }
                guard token == self.openToken && capturedEpoch == self.playbackEpoch && self.session === s else { try? await s.close(); return }
                await self.afterStart(s, expectedToken: token, expectedEpoch: capturedEpoch)
                guard token == self.openToken && capturedEpoch == self.playbackEpoch && self.session === s else { return }
                if self.resumePiP { self.resumePiP = false; self.pip?.toggle() }
                else if self.resumeAirPlay { self.resumeAirPlay = false; self.airPlay.begin() }
            } catch {
                guard token == self.openToken && capturedEpoch == self.playbackEpoch else { return }
                self.errorMessage = "无法播放：\(AppModel.describe(error))"
                self.isBuffering = false
                await self.offerAlternatives(after: item, error: error)
            }
            if token == self.openToken && capturedEpoch == self.playbackEpoch {
                self.opening = false
            }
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
            currentSeriesID = e?.1.id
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
        refreshPlaylistItems()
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
    /// Called on every drag change: memory only, no UserDefaults write per frame.
    func moveDock(to point: CGPoint) {
        dockAnchor = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }

    /// Persist once the drag ends.
    func commitDock() { PlayerController.saveDockAnchor(dockAnchor) }

    func resetDock() {
        dockAnchor = CGPoint(x: 0.5, y: 0.9)
        PlayerController.saveDockAnchor(dockAnchor)
    }

    private var needsMetalPostProcessing: Bool {
        upscale == .on || ambient != .off || postProcess.isActive
    }

    private func syncPostProcessActive(to targetEngine: PlayerEngine? = nil) {
        (targetEngine ?? engine)?.setPostProcessActive(needsMetalPostProcessing)
    }

    private func configureEngine(_ e: PlayerEngine) {
        var rs = prefs.renderSettings
        rs.userRotation = userRotation
        rs.flipHorizontal = flipHorizontal
        rs.flipVertical = flipVertical
        rs.equalizer = videoEqualizer
        e.renderSettings = rs
        e.audioPassthrough = prefs.audioPassthrough && prefs.dolbyAtmos
        e.setPreserveAudioPitch(prefs.preserveAudioPitch)
        e.setAudioOutputMode(AudioOutputMode(rawValue: prefs.audioOutputMode) ?? .automatic)
        var a = e.audioFilters.settings
        a.lfeMixLevel = prefs.lfeInDownmix ? 0.7071 : 0
        a.normalize = prefs.downmixVolume == "normalized"
        a.nightMode = prefs.nightMode
        a.equalizer = prefs.audioEqualizer
        e.setAudioProcessing(a)
        e.subtitles.style = prefs.subtitleStyle
        e.subtitles.visible = subtitlesVisible
        var secStyle = prefs.subtitleStyle
        secStyle.topAligned = true
        e.secondarySubtitles.style = secStyle
        e.secondarySubtitles.visible = subtitlesVisible
        e.danmakuSettings = prefs.danmakuSettings
        e.danmakuOverlay.visible = danmakuVisible
        videoView.postProcess = postProcess
        syncPostProcessActive(to: e)
    }

    private func afterStart(_ s: any PlaybackDriver, expectedToken: Int, expectedEpoch: UUID) async {
        guard expectedToken == openToken && expectedEpoch == playbackEpoch && session === s else { return }
        let capturedEpoch = expectedEpoch
        let capturedToken = expectedToken
        let e = s.engine
        e.videoDecoder?.deinterlaceMode = deinterlace
        mediaInfo = e.info
        chapters = e.info?.chapters ?? []
        discMenu = e.discMenu
        syncDiscOverlayTransform()
        isInDiscMenu = e.discMenu?.isInMenu ?? false
        isUsingSystemVideoLayer = (e.systemVideo != nil)
        PluginManager.shared.registerSession(sessionID: sessionID, playbackEpoch: capturedEpoch, player: self)
        PluginManager.shared.activePlayer = self
        let serverSegments = await s.mediaSegments()
        guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
        skipCandidates = SkipCandidate.build(server: serverSegments, chapters: chapters)
        let method = await s.playbackSnapshot().playMethod
        guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
        playMethod = method
        // Preview thumbnails from an independent demuxer (Infuse FCLivePreviewGenerator).
        let req = await s.currentPlayable.openRequest()
        guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
        preview = PreviewGenerator(url: req.url, options: req.options)
        buildTrackLists()
        restoreViewMemory()
        if let item = current {
            bookmarks = PlaybackMemory.shared.bookmarks(forKey: PlaybackMemory.shared.itemKey(for: item))
            if case .url(let u) = item, u.isFileURL {
                let xml = u.deletingPathExtension().appendingPathExtension("xml")
                if FileManager.default.fileExists(atPath: xml.path) { availableSidecarDanmaku = xml }
            }
        }
        autoSelectTracks()
        PluginManager.shared.emit("fileLoaded", payload: ["title": title, "duration": e.duration], player: self, expectedEpoch: capturedEpoch)
        if MacPiPVideoController.isSupported { pip = MacPiPVideoController(owner: self) }
        updateSkipButton()
        hasPrevious = !history.isEmpty; hasNext = !queue.isEmpty
        if case .external(let path)? = e.subtitleSource { externalSubtitlePath = path }
        autoFetchSubtitlesIfNeeded()
        let initial = !hasSizedForVideo
        hasSizedForVideo = true
        updateWindowAspect(resizeToFit: true, isInitialOpen: initial)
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
            let name = URL(fileURLWithPath: path).lastPathComponent
            subs.removeAll { $0.source == .external(path) }
            subs.insert(TrackOption(id: "x\(path)", title: name, detail: "外挂 · " + (path as NSString).pathExtension.uppercased(), source: .external(path), audioIndex: nil), at: 0)
        }
        subtitleOptions = subs
        selectedAudio = engine?.tracks.audio
        selectedSubtitle = engine?.subtitleSource
    }

    /// Infuse language preferences: per-series/per-item remembered tracks first, then global language preferences.
    private func autoSelectTracks() {
        guard let e = engine, let info = e.info else { return }
        let prefs = self.prefs
        let trackMem = current.flatMap { PlaybackMemory.shared.trackMemory(forKey: PlaybackMemory.shared.trackScopeKey(for: $0, seriesID: currentSeriesID)) }

        if let rememberedAudio = trackMem?.audio,
           let matched = PlaybackMemory.shared.matchAudio(rememberedAudio, in: info.audioStreams) {
            if matched.index != e.tracks.audio {
                e.selectAudio(matched.index)
                selectedAudio = matched.index
            }
        } else if let cur = e.tracks.audio, let curLang = info.streams.first(where: { $0.index == cur })?.language?.lowercased(),
                  !prefs.preferredAudioLanguages.contains(where: { curLang.hasPrefix($0) }) {
            for l in prefs.preferredAudioLanguages {
                if let s = info.audioStreams.first(where: { $0.language?.lowercased().hasPrefix(l) == true }) {
                    e.selectAudio(s.index)
                    selectedAudio = s.index
                    break
                }
            }
        }

        guard e.subtitleSource == nil else { return }
        let streams = info.subtitleStreams
        if let rememberedSub = trackMem?.subtitle,
           let matched = PlaybackMemory.shared.matchSubtitle(rememberedSub, in: streams, sidecars: sidecars) {
            if let source = matched {
                e.selectSubtitle(source)
                selectedSubtitle = source
                if case .external(let path) = source { externalSubtitlePath = path }
                subtitlesVisible = true; e.subtitles.visible = true
                refreshOverlays()
            }
            return
        }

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
        if let pick {
            let src = SubtitleSource.embedded(pick.index)
            e.selectSubtitle(src)
            selectedSubtitle = src
            subtitlesVisible = true; e.subtitles.visible = true
            refreshOverlays()
        }
    }

    private func restoreViewMemory() {
        guard let item = current,
              let vm = PlaybackMemory.shared.viewMemory(forKey: PlaybackMemory.shared.itemKey(for: item)) else { return }
        applyingMemory = true
        defer { applyingMemory = false }
        if let aRaw = vm.aspect, let a = AspectOverride(rawValue: aRaw) {
            aspect = a; videoView.aspect = a
        }
        if let gRaw = vm.gravity, let g = VideoGravity(rawValue: gRaw) {
            gravity = g; videoView.gravity = g
        }
        if let z = vm.zoom {
            let clamped = min(2.5, max(1.0, z))
            zoom = clamped; videoView.zoom = clamped
        }
        if let vs = vm.verticalShift {
            let clamped = min(1.0, max(-1.0, vs))
            verticalShift = clamped; videoView.verticalShift = clamped
        }
        if let sd = vm.subtitleDelay {
            subtitleDelay = sd; engine?.subtitles.delay = sd
        }
        if let ad = vm.audioDelay {
            audioDelay = ad; engine?.setAudioDelay(ad)
        }
        if let rot = vm.userRotation { userRotation = ((rot % 360) + 360) % 360 }
        if let fh = vm.flipHorizontal { flipHorizontal = fh }
        if let fv = vm.flipVertical { flipVertical = fv }
        if userRotation != 0 || flipHorizontal || flipVertical { syncRenderSettings() }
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
        let capturedEpoch = playbackEpoch
        let capturedToken = openToken
        let e = s.engine
        if await s.isClosed {
            let final = await s.playbackSnapshot()
            guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
            if let failure = final.failureMessage {
                position = final.position; duration = final.duration
                errorMessage = "播放失败：\(failure)"; isPlaying = false; isBuffering = false
                return
            }
            if !opening { await playbackEnded(expectedEpoch: capturedEpoch) }
            return
        }
        let snap = await s.playbackSnapshot()
        guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
        snapshot = snap
        if let output = externalOutput, let p = output.position {
            position = p; duration = snap.duration; isPlaying = output.isPlaying; isBuffering = output.isBuffering
            if let id = output.externalPlaybackID {
                try? await s.updateExternalPlayback(id: id, position: p, duration: duration, paused: output.isPaused)
                guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
            }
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
        checkABLoop()
        checkSleepTimer()
        if let dm = discMenu { isInDiscMenu = dm.isInMenu }
        let usingSystemLayer = (e.systemVideo != nil)
        if isUsingSystemVideoLayer != usingSystemLayer { isUsingSystemVideoLayer = usingSystemLayer }
        if tickCount % 5 == 0 {
            PluginManager.shared.emit("timeUpdate", payload: ["position": position, "duration": duration], player: self, expectedEpoch: capturedEpoch)
        }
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

    private func playbackEnded(expectedEpoch: UUID? = nil) async {
        let capturedToken = openToken
        let capturedEpoch = expectedEpoch ?? playbackEpoch
        guard capturedToken == openToken && capturedEpoch == playbackEpoch else { return }
        PluginManager.shared.emit("ended", player: self, expectedEpoch: capturedEpoch)
        if sleepTimer == .afterCurrent {
            sleepTimer = .off; sleepRemainingText = nil
            showToast("睡眠定时：本集结束，已暂停播放")
            if isFullScreen && prefs.exitFullScreenOnEnd {
                closeAfterExitFullScreen = true
                window.toggleFullScreen(nil)
            }
            return
        }
        if loopMode == .single {
            if let s = session {
                try? await s.seek(to: 0)
                guard capturedToken == openToken && capturedEpoch == playbackEpoch && session === s else { return }
                try? await s.play()
            }
            return
        }
        if prefs.continuousPlay, !queue.isEmpty { next(); return }
        if case .library(.episode(let id), _)? = current, prefs.continuousPlay, prefs.autoSelectNext, let model {
            let following = await model.followingEpisodes(after: id)
            guard capturedToken == openToken && capturedEpoch == playbackEpoch else { return }
            if !following.isEmpty { queue = following; next(); return }
        }
        guard capturedToken == openToken && capturedEpoch == playbackEpoch else { return }
        if loopMode == .all, !history.isEmpty {
            let all = history + (current.map { [$0] } ?? [])
            history = []
            queue = Array(all.dropFirst())
            if let first = all.first { load(first, start: nil); return }
        }
        if isFullScreen && prefs.exitFullScreenOnEnd {
            closeAfterExitFullScreen = true
            window.toggleFullScreen(nil)
            return
        }
        close()
    }

    // MARK: Controls

    func togglePlay() {
        if let output = externalOutput { output.togglePlay(); isPlaying = output.isPlaying; flashControls(); return }
        guard let s = session else { return }
        let willPlay = !s.engine.playbackRequested
        Task { if willPlay { try? await s.play() } else { try? await s.pause() }; await tick() }
        PluginManager.shared.emit(willPlay ? "play" : "pause", player: self)
        flashControls()
    }

    func seek(to t: Double, showOSD: Bool = false) {
        guard let s = session else { return }
        let target = min(max(0, t), max(0, duration - 0.5))
        position = target
        if showOSD {
            let progress = duration > 0 ? target / duration : nil
            self.showOSD(symbol: target >= position ? "goforward" : "gobackward", text: formatTime(target), progress: progress)
        }
        if let output = externalOutput {
            output.seek(to: target)
        } else {
            Task { try? await s.seek(to: target) }
        }
        PluginManager.shared.emit("seek", payload: ["position": target], player: self)
    }

    func skip(_ forward: Bool) {
        if prefs.skipMode == .chapters, !chapters.isEmpty { forward ? nextChapter() : prevChapter(); return }
        let target = min(max(0, position + (forward ? prefs.forwardSkip : -prefs.backwardSkip)), max(0, duration - 0.5))
        seek(to: target)
        showOSD(symbol: forward ? "goforward.10" : "gobackward.10", text: formatTime(target), progress: duration > 0 ? target / duration : nil)
        flashControls()
    }

    func nextChapter() {
        if let c = chapters.first(where: { $0.start > position + 1 }) { seek(to: c.start, showOSD: true) } else { next() }
    }
    func prevChapter() {
        let starts = chapters.map(\.start).filter { $0 < position - 3 }
        seek(to: starts.last ?? 0, showOSD: true)
    }

    func next() {
        if queue.isEmpty {
            if loopMode == .all, !history.isEmpty {
                let all = history + (current.map { [$0] } ?? [])
                history = []
                queue = Array(all.dropFirst())
                if let first = all.first { load(first, start: nil); return }
            }
            showOSD(symbol: "forward.end", text: "已是最后一项"); return
        }
        if let current { history.append(current) }
        let pickIdx = shuffleMode ? Int.random(in: 0..<queue.count) : 0
        load(queue.remove(at: pickIdx), start: nil)
    }
    func previous() {
        if position > 5 || history.isEmpty { seek(to: 0, showOSD: true); return }
        if let current { queue.insert(current, at: 0) }
        load(history.removeLast(), start: nil)
    }

    func setVolume(_ v: Double) {
        volume = min(usesExternalVideoOutput ? 1 : prefs.volumeBoost, max(0, v)); muted = false
        if prefs.volume != volume { prefs.volume = volume }
        externalOutput?.player.volume = Float(min(1, volume)); externalOutput?.player.isMuted = false
        Task { await session?.setVolume(Float(volume)) }
        let symbol = volume == 0 ? "speaker.slash.fill" : (volume < 0.35 ? "speaker.wave.1.fill" : (volume < 0.7 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"))
        showOSD(symbol: symbol, text: "音量 \(Int((volume * 100).rounded()))%", progress: min(1, volume / max(1, prefs.volumeBoost)))
    }
    func toggleMute() {
        muted.toggle()
        externalOutput?.player.isMuted = muted
        Task { await session?.setVolume(Float(muted ? 0 : volume)) }
        showOSD(symbol: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", text: muted ? "已静音" : "取消静音 · \(Int((volume * 100).rounded()))%")
    }

    func setRate(_ r: Double) {
        rate = min(4, max(0.25, r))
        externalOutput?.setRate(rate)
        Task { await session?.setRate(Float(rate)) }
        showOSD(symbol: "gauge.with.needle", text: abs(rate - 1) < 0.01 ? "正常速度 (1×)" : String(format: "速度 %.2g×", rate))
    }

    func selectAudio(_ index: Int?) {
        engine?.selectAudio(index); selectedAudio = index
        if !applyingMemory, let item = current, let index,
           let streams = engine?.info?.audioStreams,
           let relIdx = streams.firstIndex(where: { $0.index == index }) {
            let s = streams[relIdx]
            let key = PlaybackMemory.shared.trackScopeKey(for: item, seriesID: currentSeriesID)
            PlaybackMemory.shared.recordAudio(RememberedAudio(language: s.language, title: s.title, channels: s.channels, relativeIndex: relIdx), forKey: key)
        }
        let name = audioOptions.first { $0.audioIndex == index }?.title ?? "默认"
        showOSD(symbol: "waveform", text: "音轨：\(name)")
        PluginManager.shared.emit("trackChanged", payload: ["kind": "audio", "title": name], player: self)
    }
    func selectSubtitle(_ src: SubtitleSource?) {
        engine?.selectSubtitle(src); selectedSubtitle = src
        if case .external(let path)? = src { externalSubtitlePath = path }
        if src != nil { subtitlesVisible = true; engine?.subtitles.visible = true }
        refreshOverlays()
        if !applyingMemory, let item = current {
            let key = PlaybackMemory.shared.trackScopeKey(for: item, seriesID: currentSeriesID)
            switch src {
            case nil:
                PlaybackMemory.shared.recordSubtitle(.off, forKey: key)
            case .external(let path)?:
                PlaybackMemory.shared.recordSubtitle(.external(path: path), forKey: key)
            case .embedded(let idx)?:
                if let streams = engine?.info?.subtitleStreams,
                   let relIdx = streams.firstIndex(where: { $0.index == idx }) {
                    let s = streams[relIdx]
                    PlaybackMemory.shared.recordSubtitle(.embedded(language: s.language, title: s.title, forced: Self.isForcedTrack(s), sdh: PlaybackMemory.isSDH(s), relativeIndex: relIdx), forKey: key)
                }
            }
        }
        if let err = engine?.lastSubtitleError, src != nil {
            showOSD(symbol: "exclamationmark.triangle", text: "字幕加载失败：\(err)")
        } else if let src {
            let name = subtitleOptions.first { $0.source == src }?.title ?? "已开启"
            showOSD(symbol: "captions.bubble.fill", text: "字幕：\(name)")
            PluginManager.shared.emit("trackChanged", payload: ["kind": "subtitle", "title": name], player: self)
        } else {
            showOSD(symbol: "captions.bubble", text: "字幕：关")
            PluginManager.shared.emit("trackChanged", payload: ["kind": "subtitle", "title": "off"], player: self)
        }
    }

    /// The subtitle overlay makes the view redraw on every display refresh, so attach it only while subtitles/danmaku show.
    func refreshOverlays() {
        guard let e = engine, !presentationSuspended else { videoView.overlays = []; return }
        var list: [VideoOverlayRenderer] = []
        if e.subtitleSource != nil && subtitlesVisible { list.append(e.subtitles) }
        if e.secondarySubtitleSource != nil && subtitlesVisible { list.append(e.secondarySubtitles) }
        if e.danmakuPath != nil && danmakuVisible { list.append(e.danmakuOverlay) }
        if let dm = e.discMenu { list.append(dm.overlay) }
        videoView.overlays = list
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
    func toggleSubtitles() {
        subtitlesVisible.toggle()
        engine?.subtitles.visible = subtitlesVisible
        engine?.secondarySubtitles.visible = subtitlesVisible
        refreshOverlays()
        showOSD(symbol: subtitlesVisible ? "captions.bubble.fill" : "captions.bubble", text: subtitlesVisible ? "显示字幕" : "隐藏字幕")
    }

    func setSubtitleDelay(_ d: Double) {
        subtitleDelay = d; engine?.subtitles.delay = d
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.subtitleDelay = d }
        }
        showOSD(symbol: "captions.bubble", text: String(format: "字幕延迟：%+.1f 秒", d))
    }
    func setAudioDelay(_ d: Double) {
        audioDelay = d; engine?.setAudioDelay(d)
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.audioDelay = d }
        }
    }
    func setSubtitleStyle(_ style: SubtitleStyle) {
        prefs.subtitleStyle = style
        engine?.subtitles.style = style
        var sec = style
        sec.topAligned = true
        engine?.secondarySubtitles.style = sec
    }

    func selectSecondarySubtitle(_ src: SubtitleSource?) {
        if let src, src == selectedSubtitle {
            showToast("第二字幕不能与主字幕相同")
            return
        }
        engine?.selectSecondarySubtitle(src)
        selectedSecondarySubtitle = src
        if src != nil {
            subtitlesVisible = true
            engine?.subtitles.visible = true
            engine?.secondarySubtitles.visible = true
        }
        refreshOverlays()
        if let err = engine?.lastSecondarySubtitleError, src != nil {
            showOSD(symbol: "exclamationmark.triangle", text: "第二字幕加载失败：\(err)")
        } else if let src {
            let name = subtitleOptions.first { $0.source == src }?.title ?? "已开启"
            showOSD(symbol: "captions.bubble.fill", text: "第二字幕：\(name)")
            PluginManager.shared.emit("trackChanged", payload: ["kind": "secondarySubtitle", "title": name], player: self)
        } else {
            showOSD(symbol: "captions.bubble", text: "第二字幕：关")
            PluginManager.shared.emit("trackChanged", payload: ["kind": "secondarySubtitle", "title": "off"], player: self)
        }
    }

    func loadExternalSecondarySubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadExternalSecondarySubtitle(url: url)
    }

    func loadExternalSecondarySubtitle(url: URL) {
        let src = SubtitleSource.external(url.path)
        if !subtitleOptions.contains(where: { $0.source == src }) {
            subtitleOptions.insert(TrackOption(id: "x\(url.path)", title: url.lastPathComponent, detail: "外挂 · " + url.pathExtension.uppercased(), source: src, audioIndex: nil), at: 0)
        }
        selectSecondarySubtitle(src)
    }

    // MARK: - Danmaku

    func loadDanmaku() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.xml]
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadDanmaku(url: url)
    }

    func loadDanmaku(url: URL) {
        do {
            try engine?.loadDanmaku(url: url, settings: prefs.danmakuSettings)
            danmakuPath = url.path
            danmakuVisible = true
            engine?.danmakuOverlay.visible = true
            refreshOverlays()
            showOSD(symbol: "text.bubble.fill", text: "已载入弹幕：\(url.lastPathComponent)")
        } catch {
            showToast("弹幕加载失败：\(error.localizedDescription)")
        }
    }

    func toggleDanmaku() {
        guard danmakuPath != nil else {
            if let sidecar = availableSidecarDanmaku { loadDanmaku(url: sidecar); return }
            showOSD(symbol: "text.bubble", text: "未载入弹幕"); return
        }
        danmakuVisible.toggle()
        engine?.danmakuOverlay.visible = danmakuVisible
        refreshOverlays()
        showOSD(symbol: danmakuVisible ? "text.bubble.fill" : "text.bubble", text: danmakuVisible ? "显示弹幕" : "隐藏弹幕")
    }

    func clearDanmaku() {
        engine?.clearDanmaku()
        danmakuPath = nil
        refreshOverlays()
        showOSD(symbol: "text.bubble", text: "已清除弹幕")
    }

    func updateDanmakuSettings(_ settings: DanmakuSettings) {
        prefs.danmakuSettings = settings
        engine?.reloadDanmaku(settings: settings)
        refreshOverlays()
    }

    func loadExternalSubtitle() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        panel.canChooseFiles = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadExternalSubtitle(url: url)
    }

    func loadExternalSubtitle(url: URL) {
        let src = SubtitleSource.external(url.path)
        subtitleOptions.removeAll { $0.source == src }
        subtitleOptions.insert(TrackOption(id: "x\(url.path)", title: url.lastPathComponent, detail: "外挂 · " + url.pathExtension.uppercased(), source: src, audioIndex: nil), at: 0)
        selectSubtitle(src)
    }

    func loadExternalAudio() {
        let panel = NSOpenPanel()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        loadExternalAudio(url: url)
    }

    func loadExternalAudio(url: URL) {
        do {
            try engine?.selectExternalAudio(url: url.path)
            selectedAudio = -1
            audioOptions.removeAll { $0.audioIndex == -1 }
            audioOptions.append(TrackOption(id: "ext\(url.path)", title: url.lastPathComponent, detail: "外挂音轨", source: nil, audioIndex: -1))
            showOSD(symbol: "waveform", text: "外挂音轨：\(url.lastPathComponent)")
        } catch {
            errorMessage = "外挂音轨无法打开：\(AppModel.describe(error))"
        }
    }

    func setGravity(_ g: VideoGravity) {
        gravity = g; videoView.gravity = g
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.gravity = g.rawValue }
        }
    }
    func setAspect(_ a: AspectOverride) {
        aspect = a; videoView.aspect = a
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.aspect = a.rawValue }
        }
        updateWindowAspect(resizeToFit: true)
        showOSD(symbol: "aspectratio", text: "宽高比：\(a == .auto ? "自动" : a.rawValue)")
    }
    func setZoom(_ z: Double, showOSD osd: Bool = false) {
        let clamped = min(2.5, max(1.0, z))
        zoom = clamped; videoView.zoom = clamped
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.zoom = clamped }
        }
        if osd {
            showOSD(symbol: "magnifyingglass", text: "缩放 \(Int((clamped * 100).rounded()))%", progress: (clamped - 1.0) / 1.5)
        }
    }
    func setVerticalShift(_ v: Double) {
        let clamped = min(1.0, max(-1.0, v))
        verticalShift = clamped; videoView.verticalShift = clamped
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.verticalShift = clamped }
        }
    }
    func setUpscale(_ u: UpscaleMode) { upscale = u; videoView.upscale = u; syncPostProcessActive() }
    func setAmbient(_ a: AmbientMode) { ambient = a; videoView.ambient = a; syncPostProcessActive() }
    func setDeinterlace(_ d: DeinterlaceMode) { deinterlace = d; engine?.videoDecoder?.deinterlaceMode = d }

    // MARK: - Anime4K / Post-Processing / Custom Metal Shaders

    func setAnimeMode(_ mode: AnimeEnhancementMode) {
        postProcess.animeMode = mode
        var p = prefs; p.animeMode = mode.rawValue; prefs = p
        videoView.postProcess = postProcess
        syncPostProcessActive()
        showOSD(symbol: "sparkles.tv", text: "二次元画质增强：\(mode.title)")
    }

    func setDeband(_ enabled: Bool, strength: Float? = nil) {
        postProcess.deband = enabled
        if let strength { postProcess.debandStrength = strength }
        var p = prefs; p.deband = enabled; p.debandStrength = Double(postProcess.debandStrength); prefs = p
        videoView.postProcess = postProcess
        syncPostProcessActive()
    }

    func setSharpenCAS(_ enabled: Bool, strength: Float? = nil) {
        postProcess.sharpenCAS = enabled
        if let strength { postProcess.casStrength = strength }
        var p = prefs; p.sharpenCAS = enabled; p.casStrength = Double(postProcess.casStrength); prefs = p
        videoView.postProcess = postProcess
        syncPostProcessActive()
    }

    func pickCustomShader() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = []
        panel.allowsOtherFileTypes = true
        panel.canChooseFiles = true
        panel.message = "选择自定义 Metal 后处理着色器（需包含 customPostFragment）"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        postProcess.customShaderPath = url.path
        var p = prefs; p.customShaderPath = url.path; prefs = p
        videoView.postProcess = postProcess
        syncPostProcessActive()
        showOSD(symbol: "wand.and.stars", text: "已挂载着色器：\(url.lastPathComponent)")
    }

    func clearCustomShader() {
        postProcess.customShaderPath = nil
        var p = prefs; p.customShaderPath = nil; prefs = p
        videoView.postProcess = postProcess
        syncPostProcessActive()
        showOSD(symbol: "wand.and.stars", text: "已移除自定义着色器")
    }

    // MARK: - Disc Interactive Menus (Blu-ray / DVD)

    func sendDiscMenuKey(_ key: DiscMenuKey) {
        guard let dm = discMenu else { return }
        dm.sendKey(key)
        isInDiscMenu = dm.isInMenu
        videoView.setNeedsRedraw()
    }

    func discMenuMouseMoved(normalized point: CGPoint) {
        guard let dm = discMenu, dm.isInMenu else { return }
        dm.mouseMoved(normalizedX: Double(point.x), normalizedY: Double(point.y))
        videoView.setNeedsRedraw()
    }

    func discMenuMouseClicked(normalized point: CGPoint) {
        guard let dm = discMenu, dm.isInMenu else { return }
        dm.mouseClicked(normalizedX: Double(point.x), normalizedY: Double(point.y))
        isInDiscMenu = dm.isInMenu
        videoView.setNeedsRedraw()
    }

    func openDiscTopMenu() {
        guard let dm = discMenu else { return }
        dm.openTopMenu()
        isInDiscMenu = dm.isInMenu
        videoView.setNeedsRedraw()
        showOSD(symbol: "opticaldisc", text: "打开光盘主菜单")
    }

    func openDiscPopupMenu() {
        guard let dm = discMenu else { return }
        dm.openPopupMenu()
        isInDiscMenu = dm.isInMenu
        videoView.setNeedsRedraw()
        showOSD(symbol: "opticaldisc", text: "切换光盘弹出菜单")
    }

    // MARK: - Video Equalizer, Rotation & Flip

    private func syncDiscOverlayTransform() {
        discMenu?.overlay.transform = DiscOverlayTransform(
            rotation: userRotation,
            flipH: flipHorizontal,
            flipV: flipVertical
        )
    }

    private func syncRenderSettings() {
        syncDiscOverlayTransform()
        guard let e = engine else { videoView.setNeedsRedraw(); return }
        var rs = prefs.renderSettings
        rs.userRotation = userRotation
        rs.flipHorizontal = flipHorizontal
        rs.flipVertical = flipVertical
        rs.equalizer = videoEqualizer
        e.setRenderSettings(rs)
        videoView.setNeedsRedraw()
    }

    func rotateVideoClockwise() {
        userRotation = (userRotation + 90) % 360
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.userRotation = userRotation }
        }
        updateWindowAspect(resizeToFit: true)
        showOSD(symbol: "rotate.right", text: "画面旋转：\(userRotation)°")
    }

    func toggleFlipHorizontal() {
        flipHorizontal.toggle()
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.flipHorizontal = flipHorizontal }
        }
        showOSD(symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", text: flipHorizontal ? "水平翻转：开" : "水平翻转：关")
    }

    func toggleFlipVertical() {
        flipVertical.toggle()
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) { $0.flipVertical = flipVertical }
        }
        showOSD(symbol: "arrow.up.and.down.righttriangle.up.righttriangle.down", text: flipVertical ? "垂直翻转：开" : "垂直翻转：关")
    }

    func resetVideoGeometry() {
        userRotation = 0; flipHorizontal = false; flipVertical = false
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item)) {
                $0.userRotation = 0; $0.flipHorizontal = false; $0.flipVertical = false
            }
        }
        updateWindowAspect(resizeToFit: true)
        showOSD(symbol: "arrow.counterclockwise", text: "已重置旋转与翻转")
    }

    func setVideoEqualizer(_ eq: VideoEqualizer) {
        videoEqualizer = eq
        syncRenderSettings()
    }

    func resetVideoEqualizer() {
        videoEqualizer = VideoEqualizer()
        syncRenderSettings()
        showOSD(symbol: "slider.horizontal.3", text: "已重置画面调色")
    }

    // MARK: - Audio EQ & Pitch

    func setAudioEqualizer(_ eq: AudioEqualizer) {
        audioEqualizer = eq
        var p = prefs; p.audioEqualizer = eq; prefs = p
        if let e = engine {
            var s = e.audioFilters.settings
            s.equalizer = eq
            e.setAudioProcessing(s)
        }
    }

    func applyAudioEQPreset(_ preset: AudioEqualizer.Preset) {
        setAudioEqualizer(AudioEqualizer(preset: preset))
        showOSD(symbol: "slider.vertical.3", text: "音效预设：\(preset.title)")
    }

    func setPreserveAudioPitch(_ enabled: Bool) {
        preserveAudioPitch = enabled
        var p = prefs; p.preserveAudioPitch = enabled; prefs = p
        engine?.setPreserveAudioPitch(enabled)
        showOSD(symbol: "tuningfork", text: enabled ? "变速不变调：开" : "变速不变调：关")
    }

    // MARK: - Snapshot & Frame Step

    func captureSnapshot(copyOnly: Bool = false) {
        guard let engine else { return }
        let includeSubs = prefs.snapshotIncludeSubtitles
        let copyToo = copyOnly || prefs.snapshotCopyToClipboard
        let safeTitle = (title.isEmpty ? "FreeFuse" : title)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let tStr = formatTime(position).replacingOccurrences(of: ":", with: "-")
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let image = try engine.captureCurrentFrame(includeSubtitles: includeSubs)
                var savedURL: URL?
                if !copyOnly {
                    let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                        ?? FileManager.default.temporaryDirectory
                    let fileURL = desktop.appendingPathComponent("FreeFuse_\(safeTitle)_\(tStr).png")
                    try OffscreenRenderer.writePNG(image, to: fileURL)
                    savedURL = fileURL
                }
                await MainActor.run {
                    guard let self else { return }
                    if copyToo {
                        let rep = NSBitmapImageRep(cgImage: image)
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        if let png = rep.representation(using: .png, properties: [:]) {
                            pb.setData(png, forType: .png)
                        }
                        pb.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
                    }
                    if copyOnly {
                        self.showOSD(symbol: "doc.on.doc", text: "已复制当前帧到剪贴板")
                    } else if let savedURL {
                        self.showOSD(symbol: "camera.fill", text: "已截图：\(savedURL.lastPathComponent)")
                    }
                }
            } catch {
                await MainActor.run {
                    self?.showToast("截图失败：当前路径不支持抓帧或暂无解码画面")
                }
            }
        }
    }

    func stepFrame(forward: Bool) {
        guard let engine else { return }
        engine.stepFrame(forward: forward)
        position = engine.currentTime
        isPlaying = false
        showOSD(symbol: forward ? "forward.frame.fill" : "backward.frame.fill", text: forward ? "下一帧" : "上一帧")
    }

    // MARK: - A-B Loop, Loop Mode, Shuffle

    func toggleABLoop() {
        if loopA == nil {
            loopA = position
            showOSD(symbol: "repeat.circle", text: "A-B 循环起点：\(formatTime(position))")
        } else if loopB == nil {
            let a = loopA ?? 0
            if position <= a + 0.2 {
                showToast("终点 B 需大于起点 A")
                return
            }
            loopB = position
            showOSD(symbol: "repeat.circle.fill", text: "A-B 循环：\(formatTime(a)) → \(formatTime(position))")
        } else {
            clearABLoop()
        }
    }

    func clearABLoop() {
        loopA = nil; loopB = nil
        showOSD(symbol: "repeat.circle", text: "已关闭 A-B 循环")
    }

    private func checkABLoop() {
        guard isPlaying, let a = loopA, let b = loopB, b > a + 0.1, position >= b else { return }
        seek(to: a)
    }

    func cycleLoopMode() {
        let all = PlaylistLoopMode.allCases
        let idx = all.firstIndex(of: loopMode) ?? 0
        loopMode = all[(idx + 1) % all.count]
        showOSD(symbol: loopMode.icon, text: "循环模式：\(loopMode.title)")
    }

    func toggleShuffle() {
        shuffleMode.toggle()
        showOSD(symbol: "shuffle", text: shuffleMode ? "随机播放：开" : "随机播放：关")
    }

    // MARK: - Bookmarks

    func addBookmark(note: String? = nil) {
        guard let item = current else { return }
        let key = PlaybackMemory.shared.itemKey(for: item)
        let defaultNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (defaultNote?.isEmpty == false ? defaultNote! : "书签 \(formatTime(position))")
        let bm = PlaybackBookmark(time: position, note: label)
        PlaybackMemory.shared.addBookmark(bm, forKey: key)
        bookmarks = PlaybackMemory.shared.bookmarks(forKey: key)
        showOSD(symbol: "bookmark.fill", text: "已添加书签：\(formatTime(position))")
    }

    func removeBookmark(id: UUID) {
        guard let item = current else { return }
        let key = PlaybackMemory.shared.itemKey(for: item)
        PlaybackMemory.shared.removeBookmark(id: id, forKey: key)
        bookmarks = PlaybackMemory.shared.bookmarks(forKey: key)
    }

    func renameBookmark(id: UUID, note: String) {
        guard let item = current else { return }
        let key = PlaybackMemory.shared.itemKey(for: item)
        PlaybackMemory.shared.updateBookmarkNote(id: id, note: note, forKey: key)
        bookmarks = PlaybackMemory.shared.bookmarks(forKey: key)
    }

    func jumpToBookmark(_ bm: PlaybackBookmark) {
        seek(to: bm.time, showOSD: true)
    }

    // MARK: - Sleep Timer

    func setSleepTimer(minutes: Int?) {
        if let minutes, minutes > 0 {
            let target = Date().addingTimeInterval(Double(minutes * 60))
            sleepTimer = .until(target)
            updateSleepRemainingText(until: target)
            showOSD(symbol: "moon.fill", text: "睡眠定时：\(minutes) 分钟后暂停")
        } else {
            sleepTimer = .afterCurrent
            sleepRemainingText = "本集结束"
            showOSD(symbol: "moon.fill", text: "睡眠定时：本集结束后暂停")
        }
    }

    func cancelSleepTimer() {
        sleepTimer = .off
        sleepRemainingText = nil
        showOSD(symbol: "moon", text: "已取消睡眠定时")
    }

    private func updateSleepRemainingText(until target: Date) {
        let rem = max(0, Int(ceil(target.timeIntervalSinceNow)))
        let m = rem / 60, s = rem % 60
        sleepRemainingText = m > 0 ? String(format: "%d:%02d", m, s) : "\(s)s"
    }

    private func checkSleepTimer() {
        guard case .until(let target) = sleepTimer else { return }
        if Date() >= target {
            sleepTimer = .off
            sleepRemainingText = nil
            if isPlaying { togglePlay() }
            showToast("睡眠定时器已到，已暂停播放")
        } else {
            updateSleepRemainingText(until: target)
        }
    }

    func togglePiP() {
        guard !airPlay.isActive, !airPlay.isStarting else { showToast("请先断开 AirPlay，再进入画中画"); return }
        guard let pip else { showToast("当前设备不支持画中画"); return }
        pip.toggle()
    }
    func toggleFullScreen() { window.toggleFullScreen(nil) }
    func toggleFloat() {
        floatOnTop.toggle()
        window.level = floatOnTop ? .floating : .normal
        showOSD(symbol: floatOnTop ? "pin.fill" : "pin.slash", text: floatOnTop ? "窗口置顶：开" : "窗口置顶：关")
    }

    func setHovering(_ region: String, _ active: Bool) {
        if active { hoveredRegions.insert(region) } else { hoveredRegions.remove(region) }
        let hovering = !hoveredRegions.isEmpty
        if isHoveringControls != hovering { isHoveringControls = hovering }
        if hovering {
            controlsVisible = true
            hideWork?.cancel()
        } else {
            flashControls()
        }
    }

    func showOSD(symbol: String, text: String, progress: Double? = nil) {
        osdToken += 1
        let token = osdToken
        withAnimation(.easeOut(duration: 0.12)) {
            osd = PlayerOSD(symbol: symbol, text: text, progress: progress)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, self.osdToken == token else { return }
            withAnimation(.easeOut(duration: 0.25)) { self.osd = nil }
        }
    }

    func flashControls() {
        controlsVisible = true
        hideWork?.cancel()
        guard isPlaying, !isHoveringControls, sidebar == .none, isMouseInsideWindow else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isPlaying, !self.isHoveringControls, self.sidebar == .none, self.isMouseInsideWindow else { return }
            withAnimation(.easeOut(duration: 0.3)) { self.controlsVisible = false }
            if self.window.isKeyWindow && NSApp.isActive {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    // MARK: - Playlist

    func refreshPlaylistItems() {
        let all: [(QueueItem, Bool)] = history.map { ($0, false) } + (current.map { [($0, true)] } ?? []) + queue.map { ($0, false) }
        playlistItems = all.enumerated().map { idx, pair in
            PlaylistEntryItem(id: idx, title: quickItemTitle(pair.0, isCurrent: pair.1), isCurrent: pair.1)
        }
        Task {
            var resolved: [PlaylistEntryItem] = []
            for (idx, pair) in all.enumerated() {
                let name = pair.1 && !self.title.isEmpty ? self.title : await queueTitle(pair.0)
                resolved.append(PlaylistEntryItem(id: idx, title: name, isCurrent: pair.1))
            }
            if resolved.count == self.playlistItems.count { self.playlistItems = resolved }
        }
    }

    private func quickItemTitle(_ q: QueueItem, isCurrent: Bool) -> String {
        if isCurrent && !title.isEmpty { return title }
        switch q {
        case .server(_, let si): return si.title
        case .entry(_, let e): return e.name
        case .url(let u): return u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent
        case .library: return "媒体项目"
        }
    }

    func jumpToPlaylistItem(at index: Int) {
        if index < history.count {
            let target = history[index]
            let tailHistory = Array(history[(index + 1)...])
            let newQueue = tailHistory + (current.map { [$0] } ?? []) + queue
            history = Array(history[..<index])
            queue = newQueue
            load(target, start: nil)
        } else if index == history.count {
            return
        } else {
            let qIdx = index - history.count - (current == nil ? 0 : 1)
            guard qIdx >= 0, qIdx < queue.count else { return }
            let target = queue[qIdx]
            if let current { history.append(current) }
            history.append(contentsOf: queue[..<qIdx])
            queue = Array(queue[(qIdx + 1)...])
            load(target, start: nil)
        }
    }

    // MARK: - Window Geometry & Aspect Locking

    func videoDisplaySize() -> CGSize? {
        guard let info = engine?.info else { return nil }
        let stream: StreamInfo? = engine?.tracks.video.flatMap { idx in
            info.videoStreams.first(where: { $0.index == idx })
        } ?? info.videoStreams.first
        guard let v = stream, v.width > 0, v.height > 0 else { return nil }
        let sar = v.sampleAspect > 0 ? v.sampleAspect : 1
        let rot = (v.clockwiseRotation + userRotation) % 360
        let baseW = Double(v.width) * sar
        let baseH = Double(v.height)
        let rawW = (rot == 90 || rot == 270) ? baseH : baseW
        let rawH = (rot == 90 || rot == 270) ? baseW : baseH
        if aspect != .auto, let ratio = aspect.ratio {
            return CGSize(width: rawH * ratio, height: rawH)
        }
        return CGSize(width: rawW, height: rawH)
    }

    func updateWindowAspect(resizeToFit: Bool, isInitialOpen: Bool = false) {
        guard !isFullScreen, let displaySize = videoDisplaySize(),
              displaySize.width > 0, displaySize.height > 0 else { return }
        window.contentAspectRatio = displaySize
        let ar = displaySize.width / displaySize.height
        let minSize: NSSize = ar >= 1
            ? NSSize(width: max(360, (300 * ar).rounded()), height: 300)
            : NSSize(width: 300, height: max(360, (300 / ar).rounded()))
        window.contentMinSize = minSize

        guard resizeToFit, let screen = window.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let targetContentSize: NSSize
        if isInitialOpen {
            let scale = min(1.0, (visible.width * 0.75) / displaySize.width, (visible.height * 0.75) / displaySize.height)
            let w = max(minSize.width, (displaySize.width * scale).rounded())
            let h = max(minSize.height, (displaySize.height * scale).rounded())
            targetContentSize = NSSize(width: w, height: h)
        } else {
            let currentContent = window.contentRect(forFrameRect: window.frame).size
            let area = max(minSize.width * minSize.height, currentContent.width * currentContent.height)
            var h = sqrt(area / ar)
            var w = h * ar
            if w > visible.width { w = visible.width; h = w / ar }
            if h > visible.height { h = visible.height; w = h * ar }
            if w < minSize.width { w = minSize.width; h = w / ar }
            if h < minSize.height { h = minSize.height; w = h * ar }
            targetContentSize = NSSize(width: w.rounded(), height: h.rounded())
        }
        let oldFrame = window.frame
        var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize))
        newFrame.origin = NSPoint(x: oldFrame.midX - newFrame.width / 2, y: oldFrame.midY - newFrame.height / 2)
        newFrame.origin.x = min(max(newFrame.minX, visible.minX), visible.maxX - newFrame.width)
        newFrame.origin.y = min(max(newFrame.minY, visible.minY), visible.maxY - newFrame.height)
        window.setFrame(newFrame, display: true, animate: !isInitialOpen)
    }

    func resizeWindow(scale: Double) {
        if isFullScreen { toggleFullScreen() }
        guard let displaySize = videoDisplaySize(),
              let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let minSize = window.contentMinSize
        var w = max(minSize.width, (displaySize.width * scale).rounded())
        var h = max(minSize.height, (displaySize.height * scale).rounded())
        let ar = displaySize.width / displaySize.height
        if w > visible.width { w = visible.width; h = (w / ar).rounded() }
        if h > visible.height { h = visible.height; w = (h * ar).rounded() }
        let oldFrame = window.frame
        var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: w, height: h)))
        newFrame.origin = NSPoint(x: oldFrame.midX - newFrame.width / 2, y: oldFrame.midY - newFrame.height / 2)
        newFrame.origin.x = min(max(newFrame.minX, visible.minX), visible.maxX - newFrame.width)
        newFrame.origin.y = min(max(newFrame.minY, visible.minY), visible.maxY - newFrame.height)
        window.setFrame(newFrame, display: true, animate: true)
        showOSD(symbol: "arrow.up.left.and.arrow.down.right", text: "窗口大小：\(Int((scale * 100).rounded()))%")
    }

    func fitWindowToScreen() {
        if isFullScreen { toggleFullScreen() }
        let target = windowWillUseStandardFrame(window, defaultFrame: window.frame)
        window.setFrame(target, display: true, animate: true)
        showOSD(symbol: "rectangle.inset.filled", text: "适应屏幕")
    }

    func applyPreferences(_ p: Preferences) {
        upscale = UpscaleMode(rawValue: p.upscale) ?? .auto; videoView.upscale = upscale
        ambient = AmbientMode(rawValue: p.ambient) ?? .off; videoView.ambient = ambient
        deinterlace = DeinterlaceMode(rawValue: p.deinterlace) ?? .bwdif
        syncPostProcessActive()
        if let e = engine {
            e.setRenderSettings(p.renderSettings)
            e.setAudioOutputMode(AudioOutputMode(rawValue: p.audioOutputMode) ?? .automatic)
            var a = e.audioFilters.settings
            a.lfeMixLevel = p.lfeInDownmix ? 0.7071 : 0
            a.normalize = p.downmixVolume == "normalized"
            a.nightMode = p.nightMode
            e.setAudioProcessing(a)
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
        case .stepBackward: stepFrame(forward: false)
        case .stepForward: stepFrame(forward: true)
        case .prevChapter: prevChapter()
        case .nextChapter: nextChapter()
        case .prevItem: previous()
        case .nextItem: next()
        case .advancedOptions: withAnimation(.easeInOut(duration: 0.2)) { sidebar = sidebar == .settings ? .none : .settings }; controlsVisible = true
        case .toggleABLoop: toggleABLoop()
        case .addBookmark: addBookmark()
        case .fullscreen: toggleFullScreen()
        case .exitFullscreen:
            if sidebar != .none { withAnimation(.easeInOut(duration: 0.2)) { sidebar = .none } } else if isFullScreen { toggleFullScreen() }
        case .pip: togglePiP()
        case .floatOnTop: toggleFloat()
        case .windowHalf: resizeWindow(scale: 0.5)
        case .windowNormal: resizeWindow(scale: 1.0)
        case .windowDouble: resizeWindow(scale: 2.0)
        case .windowFitScreen: fitWindowToScreen()
        case .rotateVideo: rotateVideoClockwise()
        case .snapshot: captureSnapshot()
        case .speedUp: setRate(rate + 0.25)
        case .speedDown: setRate(rate - 0.25)
        case .speedNormal: setRate(1)
        case .volumeUp: setVolume(volume + 0.1)
        case .volumeDown: setVolume(volume - 0.1)
        case .mute: toggleMute()
        case .cycleAudio: cycleAudio()
        case .cycleSubtitle: cycleSubtitle()
        case .toggleSubtitles: toggleSubtitles()
        case .toggleDanmaku: toggleDanmaku()
        case .hud:
            showHUD.toggle()
            if showHUD, let e = engine { stats = e.stats }
            showOSD(symbol: "info.circle", text: showHUD ? "播放统计：开" : "播放统计：关")
        }
    }

    /// Opened from TV mode: OK toggles playback, Esc/Back leaves the player (remote semantics).
    var tvMode = false

    private func handleKey(_ event: NSEvent) -> Bool {
        if isInDiscMenu {
            switch event.keyCode {
            case 126: sendDiscMenuKey(.up); return true
            case 125: sendDiscMenuKey(.down); return true
            case 123: sendDiscMenuKey(.left); return true
            case 124: sendDiscMenuKey(.right); return true
            case 36, 76: sendDiscMenuKey(.activate); return true
            case 53: sendDiscMenuKey(.back); return true
            case 46: sendDiscMenuKey(.menu); return true
            default: break
            }
        }
        if tvMode {
            switch event.keyCode {
            case 36, 76: togglePlay(); return true
            case 53, 51:
                if sidebar != .none { withAnimation(.easeInOut(duration: 0.2)) { sidebar = .none } } else { close() }
                return true
            default: break
            }
        }
        for action in HotkeyAction.allCases {
            if let combo = prefs.hotkeys[action.rawValue] ?? HotkeyAction.defaults[action.rawValue], combo.matches(event) {
                perform(action); return true
            }
        }
        if event.modifierFlags.intersection(KeyCombo.relevant).isEmpty,
           let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "f": toggleFullScreen(); return true
            case "[": perform(.speedDown); return true
            case "]": perform(.speedUp); return true
            case "\\": perform(.speedNormal); return true
            case "j": skip(false); return true
            case "l": skip(true); return true
            case "k": togglePlay(); return true
            case "z": setSubtitleDelay(subtitleDelay - 0.1); return true
            case "x": setSubtitleDelay(subtitleDelay + 0.1); return true
            case "a": cycleAudio(); return true
            case "s": cycleSubtitle(); return true
            case "v": toggleSubtitles(); return true
            case "i": perform(.hud); return true
            default: break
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

    func windowDidBecomeKey(_ notification: Notification) {
        PluginManager.shared.activePlayer = self
    }

    func windowWillClose(_ notification: Notification) {
        PluginManager.shared.unregisterSession(sessionID: sessionID)
        if PluginManager.shared.activePlayer === self {
            PluginManager.shared.activePlayer = nil
        }
        host.playerDidClose(self)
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
        }
    }

    func windowDidResize(_ notification: Notification) { layoutChrome() }

    func windowWillEnterFullScreen(_ notification: Notification) {
        window.resizeIncrements = NSSize(width: 1, height: 1)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        isFullScreen = true
        layoutChrome()
        syncWindowButtons()
        if prefs.blankOtherDisplays {
            for screen in NSScreen.screens where screen != window.screen {
                let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
                w.backgroundColor = .black; w.level = .statusBar; w.isReleasedWhenClosed = false
                w.setFrame(screen.frame, display: true); w.orderFrontRegardless()
                blackouts.append(w)
            }
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isFullScreen = false
        layoutChrome()
        removeBlackouts()
        syncWindowButtons()
        updateWindowAspect(resizeToFit: false)
        if closeAfterExitFullScreen {
            closeAfterExitFullScreen = false
            close()
        }
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame newFrame: NSRect) -> NSRect {
        guard let displaySize = videoDisplaySize(), displaySize.width > 0, displaySize.height > 0,
              let visible = (window.screen ?? NSScreen.main)?.visibleFrame else {
            return newFrame
        }
        let scale = min(visible.width / displaySize.width, visible.height / displaySize.height)
        let contentSize = NSSize(width: (displaySize.width * scale).rounded(),
                                 height: (displaySize.height * scale).rounded())
        var rect = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
        rect.origin = NSPoint(x: visible.midX - rect.width / 2, y: visible.midY - rect.height / 2)
        return rect
    }

    /// Traffic lights fade together with the overlay titlebar.
    private func syncWindowButtons() {
        let chromeVisible = controlsVisible || !isPlaying || sidebar != .none
        let alpha: CGFloat = isFullScreen ? 0 : (chromeVisible ? 1 : 0)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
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
