import AppKit
import AVFoundation
import Combine
import FreeFuseBackend
import FuseCore
import MediaLibrary
import MediaSources
import SwiftUI
import UniformTypeIdentifiers

enum SubtitleOrigin: String, Equatable, CaseIterable {
    case embedded = "视频内嵌字幕"
    case externalImported = "外部导入字幕"
    case autoDownloaded = "自动下载字幕"
}

struct TrackOption: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let source: SubtitleSource?
    let audioIndex: Int?
    var origin: SubtitleOrigin? = nil
}

enum PlayerSidebarMode: Equatable {
    case none, settings, playlist
}

/// High-frequency playback clock isolated from `PlayerController.objectWillChange` so
/// 5 Hz position ticks only redraw the scrubber / active chapter / bookmark label instead
/// of invalidating the entire overlay and sidebar `ScrollView`.
@MainActor
final class PlayerClockModel: ObservableObject {
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var bufferedSeconds: Double = 0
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

    // High-frequency clock isolated from PlayerController's main objectWillChange stream.
    let clock = PlayerClockModel()

    // Published UI state
    @Published var title = ""
    @Published var subtitle = ""
    var position: Double {
        get { clock.position }
        set {
            if abs(clock.position - newValue) > 1e-4 {
                clock.position = newValue
            }
            let restartable = newValue > 5
            if canRestartCurrent != restartable {
                canRestartCurrent = restartable
            }
        }
    }
    var duration: Double {
        get { clock.duration }
        set {
            if abs(clock.duration - newValue) > 1e-4 {
                clock.duration = newValue
            }
        }
    }
    @Published private(set) var canRestartCurrent = false
    @Published var isPlaying = false {
        didSet {
            if isPlaying != oldValue {
                syncWindowButtons()
                if isPlaying {
                    ensureBackgroundActivity()
                    flashControls()
                } else {
                    if !AppLaunchPolicy.isBackgroundTestMode { endBackgroundActivity() }
                    if !controlsVisible { controlsVisible = true }
                    hideWork?.cancel()
                }
                NowPlayingCoordinator.shared.update(from: self, force: true)
            }
        }
    }
    @Published var isBuffering = true
    @Published var volume: Double = 1
    @Published var muted = false
    @Published var rate: Double = 1
    private var holdSpeed: (id: UUID, epoch: UUID, restoreRate: Double)?
    private var rateUpdate: Task<Void, Never>?
    private var memoryProfileID = ProfilePreferences.currentID
    private let displayRefreshMatcher = DisplayRefreshRateMatcher()
    @Published private(set) var matchedDisplayRefreshHz: Double?
    @Published private(set) var wirelessAudioCompensation: Double = 0
    @Published var chapters: [Chapter] = []
    @Published var audioOptions: [TrackOption] = []
    @Published var subtitleOptions: [TrackOption] = []
    @Published var selectedAudio: Int?
    @Published var selectedSubtitle: SubtitleSource?
    @Published var selectedSecondarySubtitle: SubtitleSource?
    @Published var secondarySubtitleEnabled = false
    @Published var secondarySubtitleAtBottom = false
    private var lastSecondarySubtitle: SubtitleSource?
    private var primarySubtitleRequestID: UInt64 = 0
    private var secondarySubtitleRequestID: UInt64 = 0
    private var downloadedSubtitlePaths: Set<String> = []
    private var lastAppliedPrefs: Preferences?
    @Published private(set) var primarySubtitleEncoding: SubtitleTextEncoding = .auto
    @Published private(set) var secondarySubtitleEncoding: SubtitleTextEncoding = .auto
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
    @Published var cropInsets: VideoCropInsets = .zero
    @Published var stereo3DMode: Stereo3DMode = .automatic
    @Published var videoEqualizer = VideoEqualizer()
    @Published var audioEqualizer = AudioEqualizer()
    @Published var preserveAudioPitch = true
    @Published var postProcess = PostProcessSettings()
    @Published private(set) var colorLUTError: String?
    @Published private(set) var colorLUTImporting = false
    @Published private(set) var displayProfileError: String?
    @Published private(set) var displayProfileImporting = false
    @Published private(set) var postProcessError: String?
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
    var isHoveringSidebar: Bool { hoveredRegions.contains("sidebar") }
    @Published var osd: PlayerOSD?
    @Published var playlistItems: [PlaylistEntryItem] = []
    @Published var showHUD = false
    @Published var stats = PlaybackStats()
    @Published var statsHistory = PlaybackStatsHistory()
    var snapshot: PlaybackSnapshot?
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
    @Published var horizontalShift: Double = 0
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
    @Published var providerSubtitles: [ProviderSubtitle] = []
    @Published var selectedProviderSubtitleID: String?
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
    private(set) var serverTimelinePreview: ServerTimelinePreview?
    private var blackouts: [NSWindow] = []
    private var opening = false
    private var pendingOpenSeek: Double?
    private var dismissedUpNext = false
    /// Segments already skipped or cancelled: no automatic skip again (the button still shows after a seek back).
    private var skipPolicy = SegmentSkipPolicy()
    private var skipCandidates: [SkipCandidate] = []
    private var openToken = 0
    private var tickCount = 0
    private var hoveredRegions: Set<String> = []
    private var osdToken = 0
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

    @Published var audioOutputDevices: [AudioOutputDeviceInfo] = []
    @Published var selectedAudioDeviceUID: String?
    @Published var videoHiFiStatus: HiFiOutputStatus?
    @Published var spatialAudioCapabilities = SpatialAudioDeviceCapabilities.current()
    let audioHardwareControl = CoreAudioHardwareControl()
    private(set) var coverArtwork: CGImage?
    private var coverArtworkKey: String?
    private var isWindowClosed = false

    let sessionID = UUID()
    private(set) var playbackEpoch = UUID()
    /// Subtitle files next to the current file (quick-open windows), listed in the subtitle menu.
    private var sidecars: [URL] = []
    /// Window fully hidden (other window on top, minimised, other Space): the view stops drawing.
    private var presentationSuspended = false
    private var lastObservedOcclusionHidden: Bool?
    private var backgroundActivity: NSObjectProtocol?

    private func ensureBackgroundActivity() {
        guard backgroundActivity == nil else { return }
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "FreeFuse playback & background verification"
        )
    }

    private func endBackgroundActivity() {
        guard let activity = backgroundActivity else { return }
        backgroundActivity = nil
        ProcessInfo.processInfo.endActivity(activity)
    }

    deinit {
        if let activity = backgroundActivity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    init(host: PlayerHost) {
        self.host = host
        self.volume = host.prefs.volume
        self.audioEqualizer = host.prefs.audioEqualizer
        self.preserveAudioPitch = host.prefs.preserveAudioPitch
        self.postProcess = host.prefs.postProcessSettings
        self.stereo3DMode = Stereo3DMode(rawValue: host.prefs.stereo3DMode) ?? .automatic
        self.selectedAudioDeviceUID = host.prefs.audioOutputDeviceUID
        self.subtitlesVisible = host.prefs.defaultShowSubtitles
        self.secondarySubtitleEnabled = host.prefs.defaultEnableSecondarySubtitle
        self.secondarySubtitleAtBottom = host.prefs.secondarySubtitleAtBottom
        let initialSize: NSSize = {
            var w: CGFloat = 1280
            var h: CGFloat = 720
            if let visible = NSScreen.main?.visibleFrame {
                let scale = min(1.0, (visible.width * 0.9) / w, (visible.height * 0.9) / h)
                w = max(480, (w * scale).rounded())
                h = max(270, (h * scale).rounded())
            }
            return NSSize(width: w, height: h)
        }()
        window = NSWindow(contentRect: NSRect(origin: .zero, size: initialSize),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        bindAudioHardwareCallbacks()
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
        videoView.onPostProcessErrorChange = { [weak self] err in
            self?.postProcessError = err
        }
        videoView.onCustomShaderStateChange = { [weak self] err in
            self?.customShaderError = err
        }
        videoView.onColorLUTStateChange = { [weak self] active, error in
            self?.colorLUTError = error
            self?.syncSDRColorComposition()
        }
        videoView.onDisplayProfileStateChange = { [weak self] error in
            self?.displayProfileError = error
            self?.syncSDRColorComposition()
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
        MetalContext.shared.prewarm()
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
        if AppLaunchPolicy.isBackgroundTestMode {
            ensureBackgroundActivity()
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
        isWindowClosed = false
        if let newHistory { history = newHistory } else if let current { history.append(current) }
        queue = newQueue
        load(item, start: start)
        NowPlayingCoordinator.shared.activate(self)
        AppLaunchPolicy.presentWindow(window)
    }

    private func load(_ item: QueueItem, start: Double?) {
        let owner = ProfilePreferences.currentID
        memoryProfileID = owner
        openToken += 1
        let token = openToken
        let capturedEpoch = UUID()
        playbackEpoch = capturedEpoch
        holdSpeed = nil
        rateUpdate?.cancel()
        rate = 1
        PluginManager.shared.updatePlaybackEpoch(sessionID: sessionID, playbackEpoch: capturedEpoch)
        isUsingSystemVideoLayer = false
        current = item
        coverArtwork = nil
        coverArtworkKey = nil
        opening = true; pendingOpenSeek = nil; isBuffering = true; errorMessage = nil; postProcessError = nil; customShaderError = nil; alternatives = []
        upNextTitle = nil; upNextCountdown = nil; dismissedUpNext = false; skipPolicy = SegmentSkipPolicy(); skipCandidates = []; skipSegment = nil
        chapters = []; audioOptions = []; subtitleOptions = []; mediaInfo = nil
        stats = PlaybackStats()
        statsHistory.reset()
        updateDisplayRefreshRate()
        aspect = .auto; videoView.aspect = .auto
        let defaultGravity = VideoGravity(rawValue: prefs.defaultVideoGravity) ?? .fit
        gravity = defaultGravity; videoView.gravity = defaultGravity
        zoom = 1; videoView.zoom = 1
        verticalShift = 0; videoView.verticalShift = 0
        horizontalShift = 0; videoView.horizontalShift = 0
        userRotation = 0; flipHorizontal = false; flipVertical = false
        cropInsets = .zero
        stereo3DMode = Stereo3DMode(rawValue: prefs.stereo3DMode) ?? .automatic
        postProcess = prefs.postProcessSettings
        videoEqualizer = VideoEqualizer()
        loopA = nil; loopB = nil; bookmarks = []
        selectedSubtitle = nil; selectedSecondarySubtitle = nil; lastSecondarySubtitle = nil
        primarySubtitleRequestID &+= 1; secondarySubtitleRequestID &+= 1
        downloadedSubtitlePaths.removeAll()
        subtitlesVisible = prefs.defaultShowSubtitles
        secondarySubtitleEnabled = prefs.defaultEnableSecondarySubtitle
        secondarySubtitleAtBottom = prefs.secondarySubtitleAtBottom
        danmakuPath = nil; danmakuVisible = true; availableSidecarDanmaku = nil
        primarySubtitleEncoding = .auto; secondarySubtitleEncoding = .auto
        discMenu = nil; isInDiscMenu = false
        syncToken?.cancel(); syncTask?.cancel(); syncBusy = false; syncStatus = nil; toast = nil
        onlineSubtitles = []; providerSubtitles = []; selectedProviderSubtitleID = nil
        onlineStatus = nil; onlineBusy = false; externalSubtitlePath = nil; subtitleDelay = 0; audioDelay = 0
        currentSeriesID = nil; closeAfterExitFullScreen = false
        hasPrevious = !history.isEmpty; hasNext = !queue.isEmpty
        refreshPlaylistItems()
        let externalPosition = externalOutput?.position; let externalID = externalOutput?.externalPlaybackID; let externalDuration = duration; let externalPaused = externalOutput?.isPaused ?? true
        if airPlay.isActive || airPlay.isStarting || airPlayActive { resumeAirPlay = true; airPlay.abandon(); airPlayActive = false }
        if pictureInPictureActive { resumePiP = true }
        pip?.abandon()
        let old = session; session = nil
        videoView.engine = nil; videoView.onFrame = nil; videoView.overlays = []
        pip = nil; preview = nil; serverTimelinePreview = nil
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
                let effectiveStart = self.pendingOpenSeek ?? start
                self.pendingOpenSeek = nil
                let s = try await self.makeSession(item, start: effectiveStart, profileID: owner)
                guard token == self.openToken && capturedEpoch == self.playbackEpoch else { try? await s.close(); return }
                self.session = s
                self.configureEngine(s.engine)
                self.videoView.engine = s.engine
                self.videoView.onFrame = { [weak win = self.window, weak view = self.videoView] _ in
                    let diag = view?.diagnostics
                    let vis = win?.isVisible ?? diag?.windowIsVisible ?? false
                    let occ = win?.occlusionState.rawValue ?? diag?.windowOcclusionStateRaw ?? 0
                    LaunchMetrics.mark(
                        "first-frame",
                        detail: String(
                            format: "visible=%@ occlusion=0x%lx headroom=%.2f potential=%.2f ref=%.2f edr=%@",
                            "\(vis)", occ, diag?.currentHeadroom ?? 1.0, diag?.potentialHeadroom ?? 1.0,
                            diag?.referenceHeadroom ?? 0.0, "\(diag?.metalSurfaceRequestsEDR ?? false)"
                        )
                    )
                    view?.onFrame = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak win, weak view] in
                        let diag2 = view?.diagnostics
                        let dVis = win?.isVisible ?? diag2?.windowIsVisible ?? false
                        let dOcc = win?.occlusionState.rawValue ?? diag2?.windowOcclusionStateRaw ?? 0
                        Task.detached(priority: .utility) {
                            let st = s.engine.stats
                            LaunchMetrics.mark(
                                "decoder",
                                detail: "video=\(st.videoDecoder) hw=\(st.hardwareDecoding) render=\(st.renderPath) route=\(st.videoRouteReason) fallback=\(st.fallbackReason ?? "-") visible=\(dVis) occlusion=0x\(String(dOcc, radix: 16)) headroom=\(String(format: "%.2f", diag2?.currentHeadroom ?? 1.0)) potential=\(String(format: "%.2f", diag2?.potentialHeadroom ?? 1.0)) ref=\(String(format: "%.2f", diag2?.referenceHeadroom ?? 0.0)) edr=\(diag2?.metalSurfaceRequestsEDR ?? false) audio=\(st.audioInfo) audioRoute=\(st.audioRouteReason) subtitle=\(st.subtitleInfo) subSource=\(String(describing: s.engine.subtitleSource))"
                            )
                        }
                    }
                }
                if let backendSession = s as? BackendPlaybackSession {
                    await backendSession.setDiscInteractiveMenus(self.prefs.discInteractiveMenus)
                }
                try await s.start(headless: false, muted: false)
                guard token == self.openToken && capturedEpoch == self.playbackEpoch && self.session === s else { try? await s.close(); return }
                self.mediaInfo = s.engine.info
                if self.duration <= 0, s.engine.duration > 0 { self.duration = s.engine.duration }
                if let pending = self.pendingOpenSeek {
                    self.pendingOpenSeek = nil
                    let clamped = min(max(0, pending), max(0, (s.engine.duration > 0 ? s.engine.duration : self.duration) - 0.5))
                    self.position = clamped
                    try? await s.seek(to: clamped)
                }
                self.updateWindowAspect(resizeToFit: true)
                self.refreshOverlays()
                if self.presentationSuspended && !AppLaunchPolicy.isBackgroundTestMode { await self.applyPresentationSuspended() }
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
        guard case .library(let ref, let fileID, _) = item, let model else { return }
        let backend = model.backend, token = openToken, prefer = model.resolvedScope.preferredSourceIDs
        var failed = fileID
        if failed == nil { failed = (try? await backend.playableVersion(of: ref, prefer: prefer))?.file.id }
        if let failed { await backend.reportFailure(fileID: failed) }
        let versions = (try? await backend.store.versions(of: ref, prefer: prefer, sourcePriority: model.resolvedScope.sourcePriority)) ?? []
        guard token == openToken else { return }
        alternatives = versions.filter { $0.isPlayable && $0.file.id != failed }.prefix(4).map { ($0, "\(model.sourceLabel(for: $0)) · \($0.label)") }
    }

    func playAlternative(_ version: MediaVersion) {
        guard case .library(let ref, _, _) = current else { return }
        load(.library(ref, fileID: version.file.id, preferredSourceID: version.file.sourceID), start: nil)
    }

    private func makeSession(_ item: QueueItem, start: Double?, profileID: Int64) async throws -> any PlaybackDriver {
        try await host.makeSession(item, start: start, options: serverOptions(start: start), profileID: profileID)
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
        let libraryTarget: (MediaItemRef, Int64?, Int64?, String?)? = switch item {
        case .library(let ref, let fileID, let preferredSourceID): (ref, fileID, preferredSourceID, nil)
        case .download(let d):
            if let ref = d.libraryRef {
                switch ref {
                case .movie(let id): (.movie(id), d.sourceFileID, nil, d.fileName)
                case .episode(let id): (.episode(id), d.sourceFileID, nil, d.fileName)
                }
            } else {
                nil
            }
        default: nil
        }
        if let (ref, fileID, preferredSourceID, fallbackName) = libraryTarget {
            switch ref {
            case .movie(let id):
                let prefer: Set<Int64>? = preferredSourceID.map { [$0] } ?? model?.resolvedScope.preferredSourceIDs
                let priority = model?.resolvedScope.sourcePriority ?? []
                let d = try? await model?.store.movieDetail(id: id, prefer: prefer, sourcePriority: priority)
                title = d?.movie.title ?? (fallbackName ?? "")
                subtitle = d?.movie.year.map(String.init) ?? (fallbackName != nil ? "离线下载" : "")
                file = await playingFileName(.movie(id), fileID: fileID, preferredSourceID: preferredSourceID) ?? fallbackName
            case .episode(let id):
                let e = try? await model?.store.database.reader.read { db -> (Episode, Series, Int)? in
                    guard let e = try Episode.fetchOne(db, key: id), let s = try Series.fetchOne(db, key: e.seriesID) else { return nil }
                    // Season length for "7 / 10"; a plain COUNT on the local index, no server round trip.
                    let total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM episode WHERE seriesID = ? AND seasonNumber = ?",
                                                 arguments: [e.seriesID, Int64(e.seasonNumber)]) ?? 0
                    return (e, s, total)
                }
                title = e?.1.title ?? (fallbackName ?? "")
                subtitle = e.map { "\($0.0.code) · \($0.0.title ?? "")" } ?? (fallbackName != nil ? "离线下载" : "")
                currentSeriesID = e?.1.id
                // Only show "7 / 10" when the season really has that many episodes here; a partial season
                // (2 sample files of season 4) would otherwise read "7 / 2".
                if let e { badge = EpisodeBadge(code: e.0.code, season: e.0.seasonNumber, episode: e.0.episodeNumber,
                                                total: e.2 >= e.0.episodeNumber ? e.2 : nil) }
                file = await playingFileName(.episode(id), fileID: fileID, preferredSourceID: preferredSourceID) ?? fallbackName
            case .series:
                title = fallbackName ?? ""; subtitle = ""
                file = fallbackName
            }
        } else {
            switch item {
            case .server(_, let si):
                title = si.seriesTitle ?? si.title
                subtitle = si.kind == .episode ? String(format: "S%02dE%02d · %@", si.seasonNumber ?? 0, si.episodeNumber ?? 0, si.title) : (si.year.map(String.init) ?? "")
                if si.kind == .episode, let season = si.seasonNumber, let episode = si.episodeNumber {
                    // Servers rarely report a season length per item; show the code alone rather than fetch a list.
                    badge = EpisodeBadge(code: String(format: "S%02dE%02d", season, episode), season: season, episode: episode, total: nil)
                }
                file = si.versions.first?.name ?? si.title
            case .entry(_, let e): title = e.name; subtitle = ""; file = e.name
            case .plugin(_, let e): title = e.name; subtitle = ""; file = e.name
            case .url(let u, _):
                title = u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent; subtitle = ""
                file = title
            case .download(let d):
                title = d.fileName; subtitle = "离线下载"; file = d.fileName
            case .library:
                break
            }
        }
        episodeBadge = badge
        setFileName(file)
        window.title = subtitle.isEmpty ? title : "\(title) — \(subtitle)"
        refreshPlaylistItems()
        NowPlayingCoordinator.shared.update(from: self, force: true)
        loadNowPlayingArtwork(for: item)
    }

    private func loadNowPlayingArtwork(for item: QueueItem) {
        // Strict QuickPlayback cold-start isolation: never touch ArtworkLoader.shared (which accesses AppModel.shared) when model == nil.
        guard let model else { return }
        let capturedToken = openToken
        let capturedEpoch = playbackEpoch
        Task { @MainActor [weak self] in
            guard let self else { return }
            var sources: [ArtworkSource] = []
            let resolvedArtworkRef: MediaItemRef? = switch item {
            case .library(let ref, _, _): ref
            case .download(let d):
                switch d.libraryRef {
                case .movie(let id): .movie(id)
                case .episode(let id): .episode(id)
                case nil: nil
                }
            default: nil
            }
            if let ref = resolvedArtworkRef {
                switch ref {
                case .movie(let id):
                    if let d = try? await model.store.movieDetail(id: id) {
                        sources = [d.movie.posterSource, d.movie.backdropSource]
                    }
                case .episode(let id):
                    let pair = try? await model.store.database.reader.read { db -> (Episode, Series)? in
                        guard let e = try Episode.fetchOne(db, key: id),
                              let s = try Series.fetchOne(db, key: e.seriesID) else { return nil }
                        return (e, s)
                    }
                    if let pair {
                        sources = [pair.1.posterSource, pair.0.stillSource, pair.1.backdropSource]
                    }
                case .series:
                    break
                }
            } else if case .server(let connectionID, let si) = item,
                      let url = si.posterURL ?? si.backdropURL {
                sources = [.server(url, connectionID: connectionID)]
            }
            guard !sources.isEmpty,
                  let image = await ArtworkLoader.shared.image(for: sources, maxPixel: 512),
                  let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  self.openToken == capturedToken,
                  self.playbackEpoch == capturedEpoch else {
                return
            }
            self.coverArtwork = cgImage
            self.coverArtworkKey = sources.map(\.key).joined(separator: "|")
            NowPlayingCoordinator.shared.update(from: self, force: true)
        }
    }

    /// File name of the copy actually playing (never a token URL), for the short-lived line in the plate.
    private func playingFileName(_ ref: MediaItemRef, fileID: Int64?, preferredSourceID: Int64? = nil) async -> String? {
        guard let model else { return nil }
        if let fileID, let f = try? await model.store.database.reader.read({ try MediaFile.fetchOne($0, key: fileID) }) {
            if duration <= 0, let d = f.duration, d > 0 { duration = d }
            return f.fileName
        }
        let prefer: Set<Int64>? = preferredSourceID.map { [$0] } ?? model.resolvedScope.preferredSourceIDs
        let versions = (try? await model.store.versions(of: ref, prefer: prefer, sourcePriority: model.resolvedScope.sourcePriority)) ?? []
        let chosen = versions.first(where: \.isPlayable) ?? versions.first
        if duration <= 0, let d = chosen?.file.duration, d > 0 { duration = d }
        return chosen?.file.fileName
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
        upscale == .on || ambient != .off || postProcess.hasGeneralPasses || videoView.autoCrop || horizontalShift != 0
    }

    private func syncPostProcessActive(to targetEngine: PlayerEngine? = nil) {
        if !postProcess.hasGeneralPasses { postProcessError = nil }
        (targetEngine ?? engine)?.setPostProcessActive(needsMetalPostProcessing)
    }

    private func configureEngine(_ e: PlayerEngine) {
        videoView.autoCrop = prefs.autoCropVideo
        e.initialDeinterlaceMode = deinterlace
        var audioLangs = prefs.preferredAudioLanguages
        if let item = current,
           let rememberedLang = PlaybackMemory.shared.trackMemory(forKey: PlaybackMemory.shared.trackScopeKey(for: item, seriesID: currentSeriesID, profileID: memoryProfileID))?.audio?.language,
           !rememberedLang.isEmpty {
            audioLangs.removeAll { $0.caseInsensitiveCompare(rememberedLang) == .orderedSame }
            audioLangs.insert(rememberedLang, at: 0)
        }
        e.defaultPreferredAudioLanguages = audioLangs
        var rs = prefs.renderSettings
        rs.userRotation = userRotation
        rs.flipHorizontal = flipHorizontal
        rs.flipVertical = flipVertical
        rs.cropInsets = cropInsets
        rs.stereo3DMode = stereo3DMode
        rs.equalizer = videoEqualizer
        e.renderSettings = rs
        e.audioPassthrough = prefs.audioPassthrough
        e.setDolbyAtmosEnabled(prefs.dolbyAtmos)
        e.setHDMITrueHDPassthrough(prefs.hdmiTrueHDPassthrough && !prefs.videoHifiAutoSampleRate)
        e.setVolume(Float(muted ? 0 : volume))
        e.setPreserveAudioPitch(prefs.preserveAudioPitch)
        e.setAudioOutputMode(AudioOutputMode(rawValue: prefs.audioOutputMode) ?? .automatic)
        e.setSpatialAudioMode(SpatialAudioMode(rawValue: prefs.spatialAudioMode) ?? .automatic)
        e.onAudioDeviceFallback = { [weak self] missingUID, fallbackName in
            Task { @MainActor [weak self] in
                self?.handleAudioDeviceFallback(missingUID: missingUID, fallbackName: fallbackName)
            }
        }
        e.setAudioOutputDeviceUID(prefs.audioOutputDeviceUID)
        var a = e.audioFilters.settings
        a.lfeMixLevel = prefs.lfeInDownmix ? 0.7071 : 0
        a.normalizeDownmix = prefs.downmixVolume == "normalized"
        a.normalize = prefs.loudnessNormalize
        a.replayGainMode = ReplayGainMode(rawValue: prefs.replayGainMode) ?? .off
        a.nightMode = prefs.nightMode
        a.headphoneSurround = HeadphoneSurroundMode(rawValue: prefs.headphoneSurround) ?? .off
        a.channelMixMode = AudioChannelMixMode(rawValue: prefs.channelMixMode) ?? .normal
        a.equalizer = prefs.audioEqualizer
        a.centerBoostDB = prefs.centerBoostDB
        e.setAudioProcessing(a)
        applySubtitleStyles(to: e, preferences: prefs)
        e.subtitles.visible = subtitlesVisible
        e.secondarySubtitles.visible = subtitlesVisible
        e.closedCaptions.visible = subtitlesVisible
        e.danmakuSettings = prefs.danmakuSettings
        e.danmakuOverlay.visible = danmakuVisible
        e.setClosedCaptions(prefs.closedCaptionSelection)
        videoView.postProcess = postProcess
        syncPostProcessActive(to: e)
        syncSDRColorComposition(to: e)
    }

    private func afterStart(_ s: any PlaybackDriver, expectedToken: Int, expectedEpoch: UUID) async {
        guard expectedToken == openToken && expectedEpoch == playbackEpoch && session === s else { return }
        let capturedEpoch = expectedEpoch
        let capturedToken = expectedToken
        let e = s.engine
        if e.videoDecoder?.deinterlaceMode != deinterlace {
            e.videoDecoder?.deinterlaceMode = deinterlace
        }
        mediaInfo = e.info
        updateDisplayRefreshRate()
        chapters = e.info?.chapters ?? []
        discMenu = e.discMenu
        syncDiscOverlayTransform()
        isInDiscMenu = e.discMenu?.isInMenu ?? false
        isUsingSystemVideoLayer = (e.systemVideo != nil)
        PluginManager.shared.registerSession(sessionID: sessionID, playbackEpoch: capturedEpoch, player: self)
        PluginManager.shared.activePlayer = self
        async let serverSegmentsTask = s.mediaSegments()
        async let snapshotTask = s.playbackSnapshot()
        async let openRequestTask = s.currentPlayable.openRequest()
        async let serverPreviewTask = s.makeTimelinePreview()
        let (serverSegments, snapshot, req, serverPreview) = await (
            serverSegmentsTask, snapshotTask, openRequestTask, serverPreviewTask
        )
        guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
        skipCandidates = SkipCandidate.build(server: serverSegments, chapters: chapters)
        playMethod = snapshot.playMethod
        // Preview thumbnails from an independent demuxer (Infuse FCLivePreviewGenerator).
        serverTimelinePreview = serverPreview
        preview = PreviewGenerator(url: req.url, options: req.options)
        buildTrackLists()
        restoreViewMemory()
        refreshWirelessAudioCompensation()
        if let item = current {
            bookmarks = PlaybackMemory.shared.bookmarks(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID))
            if case .url(let u, _) = item, u.isFileURL {
                let xml = u.deletingPathExtension().appendingPathExtension("xml")
                Task.detached(priority: .utility) { [weak self] in
                    guard FileManager.default.fileExists(atPath: xml.path) else { return }
                    await MainActor.run { [weak self] in
                        guard let self, self.playbackEpoch == capturedEpoch, self.openToken == capturedToken else { return }
                        self.availableSidecarDanmaku = xml
                    }
                }
            }
        }
        autoSelectTracks()
        let loadedTitle = title
        let loadedDuration = e.duration
        Task { @MainActor [weak self] in
            guard let self, self.playbackEpoch == capturedEpoch, self.openToken == capturedToken else { return }
            PluginManager.shared.emit("fileLoaded", payload: ["title": loadedTitle, "duration": loadedDuration], player: self, expectedEpoch: capturedEpoch)
        }
        if MacPiPVideoController.isSupported { pip = MacPiPVideoController(owner: self) }
        updateSkipButton()
        hasPrevious = !history.isEmpty; hasNext = !queue.isEmpty
        if case .external(let path)? = e.subtitleSource { externalSubtitlePath = path }
        refreshAudioDevices()
        applyVideoHiFiIfNeeded()
        NowPlayingCoordinator.shared.activate(self)
        NowPlayingCoordinator.shared.update(from: self, force: true)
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
                        source: .embedded(s.index), audioIndex: nil, origin: .embedded)
        }
        for url in sidecars.reversed() where engine?.subtitleSource != .external(url.path) {
            subs.insert(TrackOption(id: "x\(url.path)", title: url.lastPathComponent, detail: "外部导入 · " + url.pathExtension.uppercased(),
                                    source: .external(url.path), audioIndex: nil, origin: .externalImported), at: 0)
        }
        if case .external(let path)? = engine?.subtitleSource {
            let name = URL(fileURLWithPath: path).lastPathComponent
            let origin = classifyExternalSubtitleOrigin(path: path)
            subs.removeAll { $0.source == .external(path) }
            subs.insert(TrackOption(id: "x\(path)", title: name,
                                    detail: (origin == .autoDownloaded ? "自动下载 · " : "外部导入 · ") + (path as NSString).pathExtension.uppercased(),
                                    source: .external(path), audioIndex: nil,
                                    origin: origin), at: 0)
        }
        subtitleOptions = subs
        selectedAudio = engine?.tracks.audio
        selectedSubtitle = engine?.subtitleSource
    }

    private static func normalizedSubtitlePath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
    }

    func markDownloadedSubtitle(path: String) {
        downloadedSubtitlePaths.insert(Self.normalizedSubtitlePath(path))
    }

    func classifyExternalSubtitleOrigin(path: String) -> SubtitleOrigin {
        let lower = Self.normalizedSubtitlePath(path)
        if downloadedSubtitlePaths.contains(lower) { return .autoDownloaded }
        var roots: [URL] = [CacheGovernance.defaultL3Directory.appendingPathComponent("subtitles", isDirectory: true)]
        if let custom = model?.backend.cacheGovernance.l3SubtitlesDirectory {
            roots.insert(custom, at: 0)
        }
        for root in roots {
            let prefix = root.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
            let prefixWithSlash = prefix.hasSuffix("/") ? prefix : prefix + "/"
            guard lower.hasPrefix(prefixWithSlash), !lower.contains("/reader-sidecars/") else { continue }
            let rel = String(lower.dropFirst(prefixWithSlash.count))
            // AdditionalSubtitleSearch stores under assrt/ or subdl/; OpenSubtitlesClient stores <numeric-id>.<ext>.
            if rel.hasPrefix("assrt/") || rel.hasPrefix("subdl/") { return .autoDownloaded }
            let base = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            if !base.isEmpty && base.allSatisfy(\.isNumber) { return .autoDownloaded }
        }
        return .externalImported
    }

    func subtitleOptions(for origin: SubtitleOrigin) -> [TrackOption] {
        subtitleOptions.filter { $0.origin == origin }
    }

    var currentSubtitleSummary: String {
        if !subtitlesVisible { return "已隐藏" }
        var parts: [String] = []
        if let selectedSubtitle {
            parts.append(subtitleOptions.first { $0.source == selectedSubtitle }?.title ?? "主字幕")
        }
        if secondarySubtitleEnabled, let selectedSecondarySubtitle {
            let sec = subtitleOptions.first { $0.source == selectedSecondarySubtitle }?.title ?? "第二字幕"
            parts.append("副：\(sec)")
        }
        if prefs.closedCaptionSelection != .off {
            parts.append(prefs.closedCaptionSelection.title)
        }
        return parts.isEmpty ? "关" : parts.joined(separator: " + ")
    }

    /// Infuse language preferences: per-series/per-item remembered tracks first, then global language preferences.
    private func autoSelectTracks() {
        guard let e = engine, let info = e.info else { return }
        let prefs = self.prefs
        let trackMem = current.flatMap { PlaybackMemory.shared.trackMemory(forKey: PlaybackMemory.shared.trackScopeKey(for: $0, seriesID: currentSeriesID, profileID: memoryProfileID)) }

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

        let streams = info.subtitleStreams
        var effectivePrimary: SubtitleSource? = e.subtitleSource
        if effectivePrimary == nil {
            if let rememberedSub = trackMem?.subtitle,
               let matched = PlaybackMemory.shared.matchSubtitle(rememberedSub, in: streams, sidecars: sidecars) {
                if let source = matched {
                    effectivePrimary = source
                    if case .external(let path) = source {
                        externalSubtitlePath = path
                        if !subtitleOptions.contains(where: { $0.source == source }) {
                            let origin = classifyExternalSubtitleOrigin(path: path)
                            let url = URL(fileURLWithPath: path)
                            subtitleOptions.insert(
                                TrackOption(id: "x\(path)", title: url.lastPathComponent,
                                            detail: (origin == .autoDownloaded ? "自动下载 · " : "外部导入 · ") + url.pathExtension.uppercased(),
                                            source: source, audioIndex: nil, origin: origin),
                                at: 0
                            )
                        }
                    }
                    primarySubtitleRequestID &+= 1
                    let reqID = primarySubtitleRequestID
                    let capturedEpoch = playbackEpoch
                    selectedSubtitle = source
                    e.subtitles.visible = subtitlesVisible
                    refreshOverlays()
                    e.selectSubtitleAsync(source) { [weak self] applied, finalSource, _ in
                        Task { @MainActor [weak self] in
                            guard let self, applied, self.playbackEpoch == capturedEpoch, self.engine === e,
                                  self.primarySubtitleRequestID == reqID else { return }
                            self.selectedSubtitle = finalSource
                            if case .external(let path)? = finalSource { self.externalSubtitlePath = path }
                            else { self.externalSubtitlePath = nil }
                            self.refreshOverlays()
                        }
                    }
                }
            } else {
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
                    effectivePrimary = src
                    primarySubtitleRequestID &+= 1
                    let reqID = primarySubtitleRequestID
                    let capturedEpoch = playbackEpoch
                    selectedSubtitle = src
                    e.subtitles.visible = subtitlesVisible
                    refreshOverlays()
                    e.selectSubtitleAsync(src) { [weak self] applied, finalSource, _ in
                        Task { @MainActor [weak self] in
                            guard let self, applied, self.playbackEpoch == capturedEpoch, self.engine === e,
                                  self.primarySubtitleRequestID == reqID else { return }
                            self.selectedSubtitle = finalSource
                            self.refreshOverlays()
                        }
                    }
                }
            }
        }

        if prefs.defaultEnableSecondarySubtitle,
           prefs.subtitleAuto != .off,
           effectivePrimary != nil,
           secondarySubtitleEnabled,
           e.secondarySubtitleSource == nil,
           selectedSecondarySubtitle == nil,
           let secondarySrc = pickDefaultSecondarySubtitle(streams: streams, primary: effectivePrimary, preferences: prefs) {
            secondarySubtitleRequestID &+= 1
            let reqID = secondarySubtitleRequestID
            let capturedEpoch = playbackEpoch
            selectedSecondarySubtitle = secondarySrc
            e.secondarySubtitles.visible = subtitlesVisible
            refreshOverlays()
            e.selectSecondarySubtitleAsync(secondarySrc) { [weak self] applied, finalSource, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackEpoch == capturedEpoch, self.engine === e,
                          self.secondarySubtitleRequestID == reqID else { return }
                    guard applied else {
                        self.selectedSecondarySubtitle = e.secondarySubtitleSource
                        self.refreshOverlays()
                        return
                    }
                    self.selectedSecondarySubtitle = finalSource
                    self.lastSecondarySubtitle = finalSource
                    self.refreshOverlays()
                }
            }
        }
    }

    private func pickDefaultSecondarySubtitle(streams: [StreamInfo], primary: SubtitleSource?, preferences: Preferences) -> SubtitleSource? {
        let eligible = streams.filter { .embedded($0.index) != primary && !Self.isForcedTrack($0) && !Self.isCommentary($0) }
        let primaryLang: String? = {
            guard case .embedded(let idx)? = primary else { return nil }
            return streams.first(where: { $0.index == idx })?.language?.lowercased()
        }()
        func matchesLanguage(_ stream: StreamInfo, _ pref: String) -> Bool {
            stream.language?.lowercased().hasPrefix(pref.lowercased()) == true
        }
        func sameLanguageGroup(_ lang: String, _ pref: String) -> Bool {
            let p = pref.lowercased()
            let zhSet: Set<String> = ["zh", "chi", "zho", "chs", "sc", "cht", "tc", "cmn"]
            if zhSet.contains(p) && zhSet.contains(where: { lang.hasPrefix($0) }) { return true }
            let langBase = String(lang.prefix(3))
            return lang.hasPrefix(p) || p.hasPrefix(langBase)
        }
        if let primaryLang {
            for l in preferences.preferredSubtitleLanguages where !sameLanguageGroup(primaryLang, l) {
                let candidates = eligible.filter { matchesLanguage($0, l) }
                if let best = candidates.min(by: { Self.subtitleRank($0) < Self.subtitleRank($1) }) {
                    return .embedded(best.index)
                }
            }
        }
        for l in preferences.preferredSubtitleLanguages {
            let candidates = eligible.filter { matchesLanguage($0, l) }
            if let best = candidates.min(by: { Self.subtitleRank($0) < Self.subtitleRank($1) }) {
                return .embedded(best.index)
            }
        }
        if let best = eligible.min(by: { Self.subtitleRank($0) < Self.subtitleRank($1) }) {
            return .embedded(best.index)
        }
        if let sidecar = sidecars.first(where: { .external($0.path) != primary }) {
            return .external(sidecar.path)
        }
        return nil
    }

    private func restoreViewMemory() {
        guard let item = current,
              let vm = PlaybackMemory.shared.viewMemory(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) else { return }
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
        if let hs = vm.horizontalShift {
            horizontalShift = min(1, max(-1, hs)); videoView.horizontalShift = horizontalShift
            syncPostProcessActive()
        }
        if let sd = vm.subtitleDelay {
            subtitleDelay = sd; engine?.subtitles.delay = sd
        }
        if let ad = vm.audioDelay {
            audioDelay = ad
        }
        if let rot = vm.userRotation { userRotation = ((rot % 360) + 360) % 360 }
        if let fh = vm.flipHorizontal { flipHorizontal = fh }
        if let fv = vm.flipVertical { flipVertical = fv }
        if let crop = vm.cropInsets { cropInsets = crop.normalized }
        if let s3dRaw = vm.stereo3DMode, let s3d = Stereo3DMode(rawValue: s3dRaw) { stereo3DMode = s3d }
        if userRotation != 0 || flipHorizontal || flipVertical || !cropInsets.isZero || stereo3DMode != (Stereo3DMode(rawValue: prefs.stereo3DMode) ?? .automatic) {
            syncRenderSettings()
        }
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
            position = p; duration = snap.duration
            if isPlaying != output.isPlaying { isPlaying = output.isPlaying }
            if isBuffering != output.isBuffering { isBuffering = output.isBuffering }
            if let id = output.externalPlaybackID {
                try? await s.updateExternalPlayback(id: id, position: p, duration: duration, paused: output.isPaused)
                guard capturedEpoch == playbackEpoch && capturedToken == openToken && session === s else { return }
            }
            updateSkipButton()
            NowPlayingCoordinator.shared.update(from: self, force: false)
            return
        }
        position = snap.position; duration = snap.duration
        let st = e.state
        let nowPlaying = st == .playing
        let nowBuffering = st == .buffering || st == .opening
        if isPlaying != nowPlaying { isPlaying = nowPlaying }
        if isBuffering != nowBuffering { isBuffering = nowBuffering }
        if case .failed(let msg) = st, errorMessage != "播放失败：\(msg)" { errorMessage = "播放失败：\(msg)" }
        tickCount &+= 1
        let needMetrics = (tickCount % 25 == 0)
        if showHUD || needMetrics {
            Task.detached(priority: .utility) { [weak self, weak e] in
                guard let e else { return }
                let st = e.stats
                if needMetrics {
                    if let reason = st.fallbackReason { LaunchMetrics.mark("decoder-fallback", detail: reason) }
                    if let audio = st.audioOutput, let data = try? JSONEncoder().encode(audio), let json = String(data: data, encoding: .utf8) {
                        LaunchMetrics.mark("audio-output", once: false, detail: json)
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self, self.playbackEpoch == capturedEpoch, self.openToken == capturedToken else { return }
                    if abs(self.clock.bufferedSeconds - st.bufferedSeconds) > 0.25 {
                        self.clock.bufferedSeconds = st.bufferedSeconds
                    }
                    if self.showHUD {
                        self.stats = st
                        self.statsHistory.record(
                            st,
                            playbackPosition: self.position,
                            isPlaying: self.isPlaying,
                            now: ProcessInfo.processInfo.systemUptime
                        )
                    }
                }
            }
        }
        updateSkipButton()
        updateUpNext()
        checkABLoop()
        checkSleepTimer()
        if let dm = discMenu, isInDiscMenu != dm.isInMenu { isInDiscMenu = dm.isInMenu }
        let usingSystemLayer = (e.systemVideo != nil)
        if isUsingSystemVideoLayer != usingSystemLayer { isUsingSystemVideoLayer = usingSystemLayer }
        if tickCount % 5 == 0 {
            PluginManager.shared.emit("timeUpdate", payload: ["position": position, "duration": duration], player: self, expectedEpoch: capturedEpoch)
        }
        pip?.invalidatePlaybackState()
        NowPlayingCoordinator.shared.update(from: self, force: false)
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
        case .library(.episode(let id), _, _):
            let e = try? await model?.store.database.reader.read { try Episode.fetchOne($0, key: id) }
            return e.map { "\($0.code) · \($0.title ?? "")" } ?? "下一集"
        case .library(.movie(let id), _, _): return (try? await model?.store.movieDetail(id: id))?.movie.title ?? "下一部"
        case .server(_, let si): return si.title
        case .entry(_, let e): return e.name
        case .plugin(_, let e): return e.name
        case .url(let u, _): return u.lastPathComponent
        case .download(let d): return d.fileName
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
        if case .library(.episode(let id), _, let preferredSourceID)? = current, prefs.continuousPlay, prefs.autoSelectNext, let model {
            let following = await model.followingEpisodes(after: id, preferredSourceID: preferredSourceID)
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

    func play() {
        if let output = externalOutput {
            if output.isPaused {
                output.togglePlay()
                isPlaying = output.isPlaying
                flashControls()
            }
            NowPlayingCoordinator.shared.update(from: self, force: true)
            return
        }
        guard let s = session, !opening else { return }
        guard !s.engine.playbackRequested else {
            if !isPlaying { isPlaying = true }
            NowPlayingCoordinator.shared.update(from: self, force: true)
            return
        }
        Task { try? await s.play(); await tick() }
        PluginManager.shared.emit("play", player: self)
        flashControls()
        NowPlayingCoordinator.shared.update(from: self, force: true)
    }

    func pause() {
        if let output = externalOutput {
            if !output.isPaused {
                output.togglePlay()
                isPlaying = output.isPlaying
            }
            NowPlayingCoordinator.shared.update(from: self, force: true)
            return
        }
        guard let s = session, !opening else { return }
        guard s.engine.playbackRequested else {
            if isPlaying { isPlaying = false }
            NowPlayingCoordinator.shared.update(from: self, force: true)
            return
        }
        Task { try? await s.pause(); await tick() }
        PluginManager.shared.emit("pause", player: self)
        NowPlayingCoordinator.shared.update(from: self, force: true)
    }

    func togglePlay() {
        if let output = externalOutput { output.togglePlay(); isPlaying = output.isPlaying; flashControls(); NowPlayingCoordinator.shared.update(from: self, force: true); return }
        guard let s = session, !opening else { return }
        let willPlay = !s.engine.playbackRequested
        Task { if willPlay { try? await s.play() } else { try? await s.pause() }; await tick() }
        PluginManager.shared.emit(willPlay ? "play" : "pause", player: self)
        flashControls()
        NowPlayingCoordinator.shared.update(from: self, force: true)
    }

    func seek(to t: Double, showOSD: Bool = false) {
        let target = duration > 0 ? min(max(0, t), max(0, duration - 0.5)) : max(0, t)
        let prevPosition = position
        position = target
        if showOSD {
            let progress = duration > 0 ? target / duration : nil
            self.showOSD(symbol: target >= prevPosition ? "goforward" : "gobackward", text: formatTime(target), progress: progress)
        }
        if let output = externalOutput {
            output.seek(to: target)
            PluginManager.shared.emit("seek", payload: ["position": target], player: self)
            NowPlayingCoordinator.shared.update(from: self, force: true)
            return
        }
        guard let s = session else {
            // Still creating session during open: remember where the user dragged and jump there right after start.
            if opening { pendingOpenSeek = target }
            return
        }
        if opening && s.engine.info == nil {
            pendingOpenSeek = target
            return
        }
        pendingOpenSeek = nil
        Task { try? await s.seek(to: target) }
        PluginManager.shared.emit("seek", payload: ["position": target], player: self)
        NowPlayingCoordinator.shared.update(from: self, force: true)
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
        holdSpeed = nil
        applyRate(r)
    }

    func beginHoldSpeed() -> UUID? {
        guard let session, !opening, session.engine.playbackRequested, externalOutput == nil, !isInDiscMenu else { return nil }
        let id = UUID()
        holdSpeed = (id, playbackEpoch, rate)
        applyRate(prefs.holdPlaybackSpeed == 3 ? 3 : 2)
        return id
    }

    func endHoldSpeed(_ id: UUID) {
        guard let holdSpeed, holdSpeed.id == id else { return }
        self.holdSpeed = nil
        guard holdSpeed.epoch == playbackEpoch else { return }
        applyRate(holdSpeed.restoreRate)
    }

    private func applyRate(_ requestedRate: Double) {
        let next = requestedRate.isFinite ? min(4, max(0.25, requestedRate)) : 1
        rate = next
        externalOutput?.setRate(next)
        let previous = rateUpdate
        let target = session
        let epoch = playbackEpoch
        rateUpdate = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self, let target, self.session === target, self.playbackEpoch == epoch else { return }
            await target.setRate(Float(next))
        }
        showOSD(symbol: "gauge.with.needle", text: abs(rate - 1) < 0.01 ? "正常速度 (1×)" : String(format: "速度 %.2g×", rate))
        NowPlayingCoordinator.shared.update(from: self, force: true)
    }

    func selectAudio(_ index: Int?) {
        engine?.selectAudio(index); selectedAudio = index
        applyVideoHiFiIfNeeded()
        if !applyingMemory, let item = current, let index,
           let streams = engine?.info?.audioStreams,
           let relIdx = streams.firstIndex(where: { $0.index == index }) {
            let s = streams[relIdx]
            let key = PlaybackMemory.shared.trackScopeKey(for: item, seriesID: currentSeriesID, profileID: memoryProfileID)
            PlaybackMemory.shared.recordAudio(RememberedAudio(language: s.language, title: s.title, channels: s.channels, relativeIndex: relIdx), forKey: key)
        }
        let name = audioOptions.first { $0.audioIndex == index }?.title ?? "默认"
        showOSD(symbol: "waveform", text: "音轨：\(name)")
        PluginManager.shared.emit("trackChanged", payload: ["kind": "audio", "title": name], player: self)
    }
    func selectSubtitle(_ src: SubtitleSource?, onApplied: (@MainActor (Bool, String?) -> Void)? = nil) {
        let changed = src != selectedSubtitle
        if changed {
            primarySubtitleEncoding = .auto
            selectedProviderSubtitleID = nil
        }
        primarySubtitleRequestID &+= 1
        let reqID = primarySubtitleRequestID
        selectedSubtitle = src
        if let src, src == selectedSecondarySubtitle {
            selectedSecondarySubtitle = nil
            secondarySubtitleEncoding = .auto
        }
        if case .external(let path)? = src { externalSubtitlePath = path }
        else { externalSubtitlePath = nil }
        if src != nil {
            subtitlesVisible = true
            engine?.subtitles.visible = true
            engine?.secondarySubtitles.visible = true
            engine?.closedCaptions.visible = true
        }
        refreshOverlays()

        let capturedEpoch = playbackEpoch
        let targetEngine = engine
        let shouldRecordMemory = !applyingMemory
        let itemForMemory = current
        let seriesForMemory = currentSeriesID
        let profileForMemory = memoryProfileID
        targetEngine?.selectSubtitleAsync(src) { [weak self] applied, finalSource, error in
            Task { @MainActor [weak self] in
                guard let self, applied, self.playbackEpoch == capturedEpoch, self.engine === targetEngine,
                      self.primarySubtitleRequestID == reqID else { return }
                self.selectedSubtitle = finalSource
                if self.selectedSecondarySubtitle != targetEngine?.secondarySubtitleSource {
                    self.selectedSecondarySubtitle = targetEngine?.secondarySubtitleSource
                    self.secondarySubtitleEncoding = .auto
                }
                if case .external(let path)? = finalSource { self.externalSubtitlePath = path }
                else { self.externalSubtitlePath = nil }
                self.refreshOverlays()
                if let error, src != nil {
                    self.showOSD(symbol: "exclamationmark.triangle", text: "字幕加载失败：\(error)")
                    onApplied?(false, error)
                    return
                }
                if shouldRecordMemory, let item = itemForMemory {
                    let key = PlaybackMemory.shared.trackScopeKey(for: item, seriesID: seriesForMemory, profileID: profileForMemory)
                    switch finalSource {
                    case nil:
                        PlaybackMemory.shared.recordSubtitle(.off, forKey: key)
                    case .external(let path)?:
                        PlaybackMemory.shared.recordSubtitle(.external(path: path), forKey: key)
                    case .embedded(let idx)?:
                        if let streams = targetEngine?.info?.subtitleStreams,
                           let relIdx = streams.firstIndex(where: { $0.index == idx }) {
                            let s = streams[relIdx]
                            PlaybackMemory.shared.recordSubtitle(.embedded(language: s.language, title: s.title, forced: Self.isForcedTrack(s), sdh: PlaybackMemory.isSDH(s), relativeIndex: relIdx), forKey: key)
                        }
                    }
                }
                if let finalSource {
                    let name = self.subtitleOptions.first { $0.source == finalSource }?.title ?? "已开启"
                    self.showOSD(symbol: "captions.bubble.fill", text: "字幕：\(name)")
                    PluginManager.shared.emit("trackChanged", payload: ["kind": "subtitle", "title": name], player: self)
                } else {
                    self.showOSD(symbol: "captions.bubble", text: "字幕：关")
                    PluginManager.shared.emit("trackChanged", payload: ["kind": "subtitle", "title": "off"], player: self)
                }
                onApplied?(true, nil)
            }
        }
    }

    func refreshOverlays() {
        guard let e = engine, !presentationSuspended else { videoView.overlays = []; return }
        var list: [VideoOverlayRenderer] = []
        if e.subtitleSource != nil && subtitlesVisible { list.append(e.subtitles) }
        if secondarySubtitleEnabled && e.secondarySubtitleSource != nil && subtitlesVisible { list.append(e.secondarySubtitles) }
        e.secondarySubtitles.stackAbove = (secondarySubtitleAtBottom && e.subtitleSource != nil && subtitlesVisible) ? e.subtitles : nil
        e.secondarySubtitles.stackAboveAny = []
        if prefs.closedCaptionSelection != .off && subtitlesVisible {
            var ccStack: [SubtitleOverlay] = []
            if e.subtitleSource != nil { ccStack.append(e.subtitles) }
            if secondarySubtitleAtBottom && secondarySubtitleEnabled && e.secondarySubtitleSource != nil {
                ccStack.append(e.secondarySubtitles)
            }
            e.closedCaptions.stackAbove = nil
            e.closedCaptions.stackAboveAny = ccStack
            list.append(e.closedCaptions)
        }
        e.danmakuOverlay.avoidDrawingOver = prefs.danmakuSettings.avoidSubtitles ? list.compactMap { $0 as? SubtitleOverlay } : []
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
        let next = !subtitlesVisible
        subtitlesVisible = next
        engine?.subtitles.visible = next
        engine?.secondarySubtitles.visible = next
        engine?.closedCaptions.visible = next
        if next && selectedSubtitle == nil && (!secondarySubtitleEnabled || selectedSecondarySubtitle == nil) && prefs.closedCaptionSelection == .off {
            if let first = subtitleOptions.first?.source {
                selectSubtitle(first)
                return
            }
            refreshOverlays()
            showOSD(symbol: "captions.bubble", text: "显示字幕（暂无可用轨）")
            return
        }
        refreshOverlays()
        showOSD(symbol: subtitlesVisible ? "captions.bubble.fill" : "captions.bubble", text: subtitlesVisible ? "显示字幕" : "隐藏字幕")
    }

    func setSubtitleDelay(_ d: Double) {
        subtitleDelay = d; engine?.subtitles.delay = d
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.subtitleDelay = d }
        }
        showOSD(symbol: "captions.bubble", text: String(format: "字幕延迟：%+.1f 秒", d))
    }
    func setAudioDelay(_ d: Double) {
        audioDelay = d
        refreshWirelessAudioCompensation()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.audioDelay = d }
        }
    }

    func setCompensateWirelessAudioLatency(_ enabled: Bool) {
        prefs.compensateWirelessAudioLatency = enabled
        refreshWirelessAudioCompensation()
    }

    func refreshWirelessAudioCompensation() {
        let offset: Double
        if prefs.compensateWirelessAudioLatency, !AppLaunchPolicy.isBackgroundTestMode, !usesExternalVideoOutput,
           let device = audioHardwareControl.outputDeviceInfo(forUID: selectedAudioDeviceUID) {
            offset = device.wirelessSyncCompensation
        } else {
            offset = 0
        }
        wirelessAudioCompensation = offset
        engine?.setAudioDelay(audioDelay - offset)
    }

    func setDisplayRefreshMatching(_ enabled: Bool) {
        prefs.matchDisplayRefreshRate = enabled
        updateDisplayRefreshRate()
    }

    private func updateDisplayRefreshRate() {
        guard prefs.matchDisplayRefreshRate, isFullScreen, !isWindowClosed,
              !AppLaunchPolicy.isBackgroundTestMode, !usesExternalVideoOutput,
              let fps = mediaInfo?.videoStreams.first(where: { !$0.isAttachedPic })?.frameRate,
              fps.isFinite, fps > 0, let screen = window.screen,
              let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            displayRefreshMatcher.restore()
            matchedDisplayRefreshHz = nil
            videoView.preferredPlaybackCadence = nil
            return
        }
        videoView.preferredPlaybackCadence = fps
        matchedDisplayRefreshHz = displayRefreshMatcher.match(display: id.uint32Value, contentFPS: fps)
    }
    func setSubtitleStyle(_ style: SubtitleStyle) {
        prefs.subtitleStyle = style
        if let engine { applySubtitleStyles(to: engine, preferences: prefs) }
        refreshOverlays()
    }

    func setClosedCaptionSelection(_ selection: ClosedCaptionSelection) {
        prefs.closedCaptionSelection = selection
        engine?.setClosedCaptions(selection)
        if selection != .off && !subtitlesVisible { toggleSubtitles() }
        refreshOverlays()
    }

    func setSecondarySubtitleEnabled(_ enabled: Bool) {
        guard secondarySubtitleEnabled != enabled else { return }
        secondarySubtitleEnabled = enabled
        if !applyingMemory {
            var p = prefs
            p.defaultEnableSecondarySubtitle = enabled
            prefs = p
        }
        if enabled {
            if let last = lastSecondarySubtitle, last != selectedSubtitle {
                selectSecondarySubtitle(last)
            } else {
                refreshOverlays()
            }
        } else {
            let preserved = selectedSecondarySubtitle
            selectSecondarySubtitle(nil, clearRemembered: false)
            lastSecondarySubtitle = preserved
        }
    }

    func setSecondarySubtitleLayout(atBottom: Bool? = nil, spacing: Double? = nil) {
        var preferences = prefs
        var prefsChanged = false
        if let atBottom {
            secondarySubtitleAtBottom = atBottom
            if !applyingMemory && preferences.secondarySubtitleAtBottom != atBottom {
                preferences.secondarySubtitleAtBottom = atBottom
                prefsChanged = true
            }
        }
        if let spacing {
            let clamped = min(30, max(0, spacing))
            if preferences.secondarySubtitleSpacing != clamped {
                preferences.secondarySubtitleSpacing = clamped
                prefsChanged = true
            }
        }
        if prefsChanged { prefs = preferences }
        if let engine { applySubtitleStyles(to: engine, preferences: preferences) }
        refreshOverlays()
    }

    func setCenterBoostDB(_ value: Double) {
        let clamped = min(12, max(0, value))
        var p = prefs
        if p.centerBoostDB != clamped {
            p.centerBoostDB = clamped
            prefs = p
        }
        if let e = engine {
            var s = e.audioFilters.settings
            s.centerBoostDB = clamped
            e.setAudioProcessing(s)
        }
        objectWillChange.send()
    }

    private func applySubtitleStyles(to engine: PlayerEngine, preferences: Preferences) {
        var primary = preferences.subtitleStyle
        primary.topAligned = false
        engine.subtitles.style = primary
        var secondary = preferences.subtitleStyle
        secondary.topAligned = !secondarySubtitleAtBottom
        if !secondary.topAligned {
            secondary.verticalPosition = max(0, secondary.verticalPosition - preferences.secondarySubtitleSpacing)
            secondary.bitmapVerticalOffset += preferences.secondarySubtitleSpacing / 100
        }
        engine.secondarySubtitles.style = secondary
    }

    func saveVideoDefaults() {
        var p = prefs
        p.defaultSpeed = (rate * 100).rounded() / 100
        p.defaultVideoGravity = gravity.rawValue
        p.defaultShowSubtitles = subtitlesVisible
        p.upscale = upscale.rawValue
        p.ambient = ambient.rawValue
        p.deinterlace = deinterlace.rawValue
        p.stereo3DMode = stereo3DMode.rawValue
        p.animeMode = postProcess.animeMode.rawValue
        p.denoiseLevel = postProcess.denoiseLevel.rawValue
        p.deband = postProcess.deband
        p.debandStrength = Double(postProcess.debandStrength)
        p.sharpenCAS = postProcess.sharpenCAS
        p.casStrength = Double(postProcess.casStrength)
        prefs = p
        showToast("已将当前视频设置保存为默认模式")
    }

    func saveAudioDefaults() {
        var p = prefs
        p.volume = min(max(0, volume), max(1, p.volumeBoost))
        p.audioOutputDeviceUID = selectedAudioDeviceUID
        p.preserveAudioPitch = preserveAudioPitch
        p.audioEqualizer = audioEqualizer
        p.centerBoostDB = engine?.audioFilters.settings.centerBoostDB ?? p.centerBoostDB
        prefs = p
        showToast("已将当前音频设置保存为默认模式")
    }

    func saveSubtitleDefaults() {
        var p = prefs
        p.defaultShowSubtitles = subtitlesVisible
        p.defaultEnableSecondarySubtitle = secondarySubtitleEnabled
        p.secondarySubtitleAtBottom = secondarySubtitleAtBottom
        prefs = p
        showToast("已将当前字幕设置保存为默认模式")
    }

    func setExternalSubtitleEncoding(_ encoding: SubtitleTextEncoding, secondary: Bool) {
        do {
            guard let engine else { return }
            try engine.setExternalSubtitleEncoding(encoding, secondary: secondary)
            if secondary { secondarySubtitleEncoding = encoding } else { primarySubtitleEncoding = encoding }
            refreshOverlays()
        } catch {
            showToast("字幕编码切换失败：\(AppModel.describe(error))")
        }
    }

    func selectSecondarySubtitle(_ src: SubtitleSource?, clearRemembered: Bool = true) {
        if let src, src == selectedSubtitle {
            showToast("第二字幕不能与主字幕相同")
            return
        }
        if src != selectedSecondarySubtitle { secondarySubtitleEncoding = .auto }
        secondarySubtitleRequestID &+= 1
        let reqID = secondarySubtitleRequestID
        selectedSecondarySubtitle = src
        if src != nil {
            secondarySubtitleEnabled = true
            subtitlesVisible = true
            engine?.subtitles.visible = true
            engine?.secondarySubtitles.visible = true
            engine?.closedCaptions.visible = true
        } else if clearRemembered {
            lastSecondarySubtitle = nil
        }
        refreshOverlays()

        let capturedEpoch = playbackEpoch
        let targetEngine = engine
        targetEngine?.selectSecondarySubtitleAsync(src) { [weak self] applied, finalSource, error in
            Task { @MainActor [weak self] in
                guard let self, self.playbackEpoch == capturedEpoch, self.engine === targetEngine,
                      self.secondarySubtitleRequestID == reqID else { return }
                guard applied else {
                    self.selectedSecondarySubtitle = targetEngine?.secondarySubtitleSource ?? finalSource
                    self.refreshOverlays()
                    return
                }
                self.selectedSecondarySubtitle = finalSource
                if src != nil {
                    self.lastSecondarySubtitle = finalSource
                }
                self.refreshOverlays()
                if let error, src != nil {
                    self.showOSD(symbol: "exclamationmark.triangle", text: "第二字幕加载失败：\(error)")
                } else if let finalSource {
                    let name = self.subtitleOptions.first { $0.source == finalSource }?.title ?? "已开启"
                    self.showOSD(symbol: "captions.bubble.fill", text: "第二字幕：\(name)")
                    PluginManager.shared.emit("trackChanged", payload: ["kind": "secondarySubtitle", "title": name], player: self)
                } else {
                    self.showOSD(symbol: "captions.bubble", text: "第二字幕：关")
                    PluginManager.shared.emit("trackChanged", payload: ["kind": "secondarySubtitle", "title": "off"], player: self)
                }
            }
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
            subtitleOptions.insert(TrackOption(id: "x\(url.path)", title: url.lastPathComponent, detail: "外部导入 · " + url.pathExtension.uppercased(),
                                               source: src, audioIndex: nil, origin: .externalImported), at: 0)
        }
        secondarySubtitleEnabled = true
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
        subtitleOptions.insert(TrackOption(id: "x\(url.path)", title: url.lastPathComponent, detail: "外部导入 · " + url.pathExtension.uppercased(),
                                           source: src, audioIndex: nil, origin: .externalImported), at: 0)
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
            applyVideoHiFiIfNeeded()
            showOSD(symbol: "waveform", text: "外挂音轨：\(url.lastPathComponent)")
        } catch {
            errorMessage = "外挂音轨无法打开：\(AppModel.describe(error))"
        }
    }

    func setGravity(_ g: VideoGravity) {
        gravity = g; videoView.gravity = g
        if !applyingMemory {
            if prefs.defaultVideoGravity != g.rawValue {
                var p = prefs
                p.defaultVideoGravity = g.rawValue
                prefs = p
            }
            if let item = current {
                PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.gravity = g.rawValue }
            }
        }
    }
    func setAspect(_ a: AspectOverride) {
        aspect = a; videoView.aspect = a
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.aspect = a.rawValue }
        }
        updateWindowAspect(resizeToFit: true)
        showOSD(symbol: "aspectratio", text: "宽高比：\(a == .auto ? "自动" : a.rawValue)")
    }
    func setZoom(_ z: Double, showOSD osd: Bool = false) {
        let clamped = min(2.5, max(1.0, z))
        zoom = clamped; videoView.zoom = clamped
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.zoom = clamped }
        }
        if osd {
            showOSD(symbol: "magnifyingglass", text: "缩放 \(Int((clamped * 100).rounded()))%", progress: (clamped - 1.0) / 1.5)
        }
    }
    func setVerticalShift(_ v: Double) {
        let clamped = min(1.0, max(-1.0, v))
        verticalShift = clamped; videoView.verticalShift = clamped
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.verticalShift = clamped }
        }
    }
    func setHorizontalShift(_ value: Double) {
        let next = value.isFinite ? min(1, max(-1, value)) : 0
        horizontalShift = next
        videoView.horizontalShift = next
        syncPostProcessActive()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.horizontalShift = next }
        }
    }

    func setAutoCrop(_ enabled: Bool) {
        prefs.autoCropVideo = enabled
        videoView.autoCrop = enabled
        syncPostProcessActive()
    }
    func setUpscale(_ u: UpscaleMode) {
        upscale = u; videoView.upscale = u
        if !applyingMemory && prefs.upscale != u.rawValue {
            var p = prefs; p.upscale = u.rawValue; prefs = p
        }
        syncPostProcessActive()
    }
    func setAmbient(_ a: AmbientMode) {
        ambient = a; videoView.ambient = a
        if !applyingMemory && prefs.ambient != a.rawValue {
            var p = prefs; p.ambient = a.rawValue; prefs = p
        }
        syncPostProcessActive()
    }
    func setDeinterlace(_ d: DeinterlaceMode) {
        deinterlace = d; engine?.videoDecoder?.deinterlaceMode = d
        if !applyingMemory && prefs.deinterlace != d.rawValue {
            var p = prefs; p.deinterlace = d.rawValue; prefs = p
        }
    }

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

    func importColorLUT() {
        guard !colorLUTImporting else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if let type = UTType(filenameExtension: "cube") { panel.allowedContentTypes = [type] }
        panel.message = "选择 SDR sRGB 调色用的 .cube 文件"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        colorLUTImporting = true
        colorLUTError = nil
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try CubeLUTStore.applicationStore.importFile(at: file) }
            }.value
            guard let self, !self.isWindowClosed else { return }
            self.colorLUTImporting = false
            switch result {
            case .success(let selection):
                var next = self.prefs
                next.colorLUT = selection
                next.colorLUTAmount = 1
                let unchanged = self.postProcess.colorLUT == selection
                self.prefs = next
                self.applyLUTPreferences(next)
                if unchanged { self.videoView.reloadSelectedColorLUT() }
            case .failure(let error):
                self.colorLUTError = error.localizedDescription
            }
        }
    }

    func clearColorLUT() {
        guard !colorLUTImporting else { return }
        var next = prefs
        next.colorLUT = nil
        next.colorLUTAmount = 1
        prefs = next
        applyLUTPreferences(next)
        colorLUTError = nil
    }

    func setColorLUTAmount(_ amount: Double) {
        guard amount.isFinite else { return }
        var next = prefs
        next.colorLUTAmount = min(1, max(0, amount))
        prefs = next
        applyLUTPreferences(next)
    }

    private func applyLUTPreferences(_ preferences: Preferences) {
        let selection = preferences.postProcessSettings
        guard postProcess.colorLUT != selection.colorLUT || postProcess.colorLUTAmount != selection.colorLUTAmount ||
              videoView.postProcess.colorLUT != selection.colorLUT else { return }
        postProcess.colorLUT = selection.colorLUT
        postProcess.colorLUTAmount = selection.colorLUTAmount
        videoView.postProcess = postProcess
    }

    private func syncSDRColorComposition(to target: PlayerEngine? = nil) {
        (target ?? engine)?.setSDRColorCompositionActive(videoView.hasActiveColorLUT || videoView.hasActiveDisplayProfile)
    }

    func importSDRDisplayProfile() {
        guard !displayProfileImporting else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        let allowed = ["icc", "icm"].compactMap { UTType(filenameExtension: $0) }
        if !allowed.isEmpty { panel.allowedContentTypes = allowed }
        panel.message = "选择 RGB 显示设备的 ICC/ICM 配置"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        displayProfileImporting = true
        displayProfileError = nil
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try SDRDisplayProfileStore.applicationStore.importFile(at: file) }
            }.value
            guard let self, !self.isWindowClosed else { return }
            displayProfileImporting = false
            switch result {
            case .success(let profile):
                let unchanged = videoView.displayProfile == profile
                prefs.sdrDisplayProfile = profile
                videoView.displayProfile = profile
                if unchanged { videoView.reloadSelectedDisplayProfile() }
            case .failure(let error):
                displayProfileError = error.localizedDescription
            }
        }
    }

    func clearSDRDisplayProfile() {
        guard !displayProfileImporting else { return }
        prefs.sdrDisplayProfile = nil
        videoView.displayProfile = nil
        displayProfileError = nil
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

    func syncRenderSettings() {
        syncDiscOverlayTransform()
        guard let e = engine else { videoView.setNeedsRedraw(); return }
        var rs = prefs.renderSettings
        rs.userRotation = userRotation
        rs.flipHorizontal = flipHorizontal
        rs.flipVertical = flipVertical
        rs.cropInsets = cropInsets
        rs.stereo3DMode = stereo3DMode
        rs.equalizer = videoEqualizer
        e.setRenderSettings(rs)
        videoView.setNeedsRedraw()
    }

    func setCropInsets(_ insets: VideoCropInsets) {
        let normalized = insets.normalized
        cropInsets = normalized
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) {
                $0.cropInsets = normalized.isZero ? nil : normalized
            }
        }
    }

    func resetCropInsets() {
        setCropInsets(.zero)
        showOSD(symbol: "crop", text: "已重置裁切")
    }

    func setStereo3DMode(_ mode: Stereo3DMode) {
        stereo3DMode = mode
        var p = prefs; p.stereo3DMode = mode.rawValue; prefs = p
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) {
                $0.stereo3DMode = mode.rawValue
            }
        }
        showOSD(symbol: "view.3d", text: "3D 转 2D：\(mode.title)")
    }

    func setDenoiseLevel(_ level: DenoiseLevel) {
        postProcess.denoiseLevel = level
        var p = prefs; p.denoiseLevel = level.rawValue; prefs = p
        videoView.postProcess = postProcess
        syncPostProcessActive()
        showOSD(symbol: "sparkles", text: "轻量降噪：\(level.title)")
    }

    func setSpatialAudioMode(_ mode: SpatialAudioMode) {
        var p = prefs; p.spatialAudioMode = mode.rawValue; prefs = p
        engine?.setSpatialAudioMode(mode)
        refreshSpatialAudioCapabilities()
        showOSD(symbol: "spatial.audio", text: "空间音频：\(mode.title)")
    }

    func setHeadphoneSurround(_ mode: HeadphoneSurroundMode) {
        var p = prefs; p.headphoneSurround = mode.rawValue; prefs = p
        if let e = engine {
            var a = e.audioFilters.settings
            a.headphoneSurround = mode
            e.setAudioProcessing(a)
        }
        refreshSpatialAudioCapabilities()
        showOSD(symbol: "headphones", text: "耳机虚拟环绕：\(mode.title)")
    }

    func setChannelMixMode(_ mode: AudioChannelMixMode) {
        var p = prefs; p.channelMixMode = mode.rawValue; prefs = p
        if let e = engine {
            var a = e.audioFilters.settings
            a.channelMixMode = mode
            e.setAudioProcessing(a)
        }
        showOSD(symbol: "speaker.wave.2", text: "声道模式：\(mode.title)")
    }

    func setDolbyAtmosEnabled(_ enabled: Bool) {
        var p = prefs; p.dolbyAtmos = enabled; prefs = p
        engine?.setDolbyAtmosEnabled(enabled)
        showOSD(symbol: "hifispeaker.2.fill", text: enabled ? "杜比全景声：开" : "杜比全景声：关")
    }

    func setAudioPassthroughEnabled(_ enabled: Bool) {
        var p = prefs; p.audioPassthrough = enabled; prefs = p
        engine?.audioPassthrough = enabled
        showOSD(symbol: "waveform.path", text: enabled ? "音频直通：开" : "音频直通：关")
    }

    func setHDMITrueHDPassthroughEnabled(_ enabled: Bool) {
        var p = prefs; p.hdmiTrueHDPassthrough = enabled; prefs = p
        engine?.setHDMITrueHDPassthrough(enabled && !p.videoHifiAutoSampleRate)
        showOSD(symbol: "cable.connector", text: enabled ? "HDMI TrueHD / DTS-HD 直通：开" : "HDMI TrueHD / DTS-HD 直通：关")
    }

    func rotateVideoClockwise() {
        userRotation = (userRotation + 90) % 360
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.userRotation = userRotation }
        }
        updateWindowAspect(resizeToFit: true)
        showOSD(symbol: "rotate.right", text: "画面旋转：\(userRotation)°")
    }

    func toggleFlipHorizontal() {
        flipHorizontal.toggle()
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.flipHorizontal = flipHorizontal }
        }
        showOSD(symbol: "arrow.left.and.right.righttriangle.left.righttriangle.right", text: flipHorizontal ? "水平翻转：开" : "水平翻转：关")
    }

    func toggleFlipVertical() {
        flipVertical.toggle()
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) { $0.flipVertical = flipVertical }
        }
        showOSD(symbol: "arrow.up.and.down.righttriangle.up.righttriangle.down", text: flipVertical ? "垂直翻转：开" : "垂直翻转：关")
    }

    func resetVideoGeometry() {
        userRotation = 0; flipHorizontal = false; flipVertical = false
        syncRenderSettings()
        if !applyingMemory, let item = current {
            PlaybackMemory.shared.updateView(forKey: PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)) {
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

    func setHDRDisplayAdaptation(_ mode: HDRDisplayAdaptation) {
        var p = prefs
        p.hdrDisplayAdaptation = mode.rawValue
        prefs = p
        syncRenderSettings()
        showOSD(symbol: "sun.max", text: "HDR 适配：\(mode.title)")
    }

    func setHDRBrightnessEV(_ ev: Double) {
        var p = prefs
        p.hdrBrightnessEV = ev.isFinite ? min(1.5, max(-1.0, ev)) : 0
        prefs = p
        syncRenderSettings()
    }

    func setHDRShadowLift(_ lift: Double) {
        var p = prefs
        p.hdrShadowLift = lift.isFinite ? min(1.0, max(0.0, lift)) : 0
        prefs = p
        syncRenderSettings()
    }

    func resetHDRTuning() {
        var p = prefs
        p.hdrDisplayAdaptation = HDRDisplayAdaptation.balanced.rawValue
        p.hdrBrightnessEV = 0
        p.hdrShadowLift = 0
        prefs = p
        syncRenderSettings()
        showOSD(symbol: "sun.max", text: "已重置 HDR 亮度与暗部")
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
        let key = PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)
        let defaultNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (defaultNote?.isEmpty == false ? defaultNote! : "书签 \(formatTime(position))")
        let bm = PlaybackBookmark(time: position, note: label)
        PlaybackMemory.shared.addBookmark(bm, forKey: key)
        bookmarks = PlaybackMemory.shared.bookmarks(forKey: key)
        showOSD(symbol: "bookmark.fill", text: "已添加书签：\(formatTime(position))")
    }

    func removeBookmark(id: UUID) {
        guard let item = current else { return }
        let key = PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)
        PlaybackMemory.shared.removeBookmark(id: id, forKey: key)
        bookmarks = PlaybackMemory.shared.bookmarks(forKey: key)
    }

    func renameBookmark(id: UUID, note: String) {
        guard let item = current else { return }
        let key = PlaybackMemory.shared.itemKey(for: item, profileID: memoryProfileID)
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
        if !pictureInPictureActive {
            releaseVideoHiFi()
            displayRefreshMatcher.restore()
        }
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
            if !controlsVisible { controlsVisible = true }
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
        if !controlsVisible { controlsVisible = true }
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
        case .plugin(_, let e): return e.name
        case .url(let u, _): return u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent
        case .download(let d): return d.fileName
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

    func updateWindowAspect(resizeToFit: Bool) {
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
        let currentContent = window.contentRect(forFrameRect: window.frame).size
        let area = max(minSize.width * minSize.height, currentContent.width * currentContent.height)
        var h = sqrt(area / ar)
        var w = h * ar
        if w > visible.width { w = visible.width; h = w / ar }
        if h > visible.height { h = visible.height; w = h * ar }
        if w < minSize.width { w = minSize.width; h = w / ar }
        if h < minSize.height { h = minSize.height; w = h * ar }
        let targetContentSize = NSSize(width: w.rounded(), height: h.rounded())
        let oldFrame = window.frame
        var newFrame = window.frameRect(forContentRect: NSRect(origin: .zero, size: targetContentSize))
        newFrame.origin = NSPoint(x: oldFrame.midX - newFrame.width / 2, y: oldFrame.midY - newFrame.height / 2)
        newFrame.origin.x = min(max(newFrame.minX, visible.minX), visible.maxX - newFrame.width)
        newFrame.origin.y = min(max(newFrame.minY, visible.minY), visible.maxY - newFrame.height)
        if abs(newFrame.width - oldFrame.width) > 1.0 || abs(newFrame.height - oldFrame.height) > 1.0
            || abs(newFrame.minX - oldFrame.minX) > 1.0 || abs(newFrame.minY - oldFrame.minY) > 1.0 {
            window.setFrame(newFrame, display: true, animate: true)
        }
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
        let prev = lastAppliedPrefs
        objectWillChange.send()
        applyLUTPreferences(p)
        postProcess.denoiseLevel = DenoiseLevel(rawValue: p.denoiseLevel) ?? .off
        postProcess.animeMode = AnimeEnhancementMode(rawValue: p.animeMode) ?? .off
        postProcess.deband = p.deband
        postProcess.debandStrength = Float(p.debandStrength)
        postProcess.sharpenCAS = p.sharpenCAS
        postProcess.casStrength = Float(p.casStrength)
        videoView.postProcess = postProcess
        videoView.autoCrop = p.autoCropVideo
        videoView.displayProfile = p.sdrDisplayProfile
        upscale = UpscaleMode(rawValue: p.upscale) ?? .auto; videoView.upscale = upscale
        ambient = AmbientMode(rawValue: p.ambient) ?? .off; videoView.ambient = ambient
        deinterlace = DeinterlaceMode(rawValue: p.deinterlace) ?? .bwdif
        if prev?.matchDisplayRefreshRate != p.matchDisplayRefreshRate {
            updateDisplayRefreshRate()
        }
        if prev == nil || prev?.audioEqualizer != p.audioEqualizer {
            audioEqualizer = p.audioEqualizer
        }
        if prev == nil || prev?.preserveAudioPitch != p.preserveAudioPitch {
            preserveAudioPitch = p.preserveAudioPitch
        }
        if prev == nil || prev?.secondarySubtitleAtBottom != p.secondarySubtitleAtBottom {
            secondarySubtitleAtBottom = p.secondarySubtitleAtBottom
        }
        let hasPerItemStereo = current.flatMap {
            PlaybackMemory.shared.viewMemory(forKey: PlaybackMemory.shared.itemKey(for: $0, profileID: memoryProfileID))?.stereo3DMode
        } != nil
        if !hasPerItemStereo {
            stereo3DMode = Stereo3DMode(rawValue: p.stereo3DMode) ?? .automatic
        }
        syncPostProcessActive()
        let normalizedUID = (p.audioOutputDeviceUID?.isEmpty == true) ? nil : p.audioOutputDeviceUID
        selectedAudioDeviceUID = normalizedUID
        if let e = engine {
            var rs = p.renderSettings
            rs.userRotation = userRotation
            rs.flipHorizontal = flipHorizontal
            rs.flipVertical = flipVertical
            rs.cropInsets = cropInsets
            rs.stereo3DMode = stereo3DMode
            rs.equalizer = videoEqualizer
            e.setRenderSettings(rs)
            e.videoDecoder?.deinterlaceMode = deinterlace
            e.setAudioOutputMode(AudioOutputMode(rawValue: p.audioOutputMode) ?? .automatic)
            e.setSpatialAudioMode(SpatialAudioMode(rawValue: p.spatialAudioMode) ?? .automatic)
            e.setAudioOutputDeviceUID(normalizedUID)
            e.audioPassthrough = p.audioPassthrough
            e.setDolbyAtmosEnabled(p.dolbyAtmos)
            e.setHDMITrueHDPassthrough(p.hdmiTrueHDPassthrough && !p.videoHifiAutoSampleRate)
            if prev == nil || prev?.preserveAudioPitch != p.preserveAudioPitch {
                e.setPreserveAudioPitch(p.preserveAudioPitch)
            }
            var a = e.audioFilters.settings
            a.lfeMixLevel = p.lfeInDownmix ? 0.7071 : 0
            a.normalizeDownmix = p.downmixVolume == "normalized"
            a.normalize = p.loudnessNormalize
            a.replayGainMode = ReplayGainMode(rawValue: p.replayGainMode) ?? .off
            a.nightMode = p.nightMode
            a.headphoneSurround = HeadphoneSurroundMode(rawValue: p.headphoneSurround) ?? .off
            a.channelMixMode = AudioChannelMixMode(rawValue: p.channelMixMode) ?? .normal
            a.equalizer = audioEqualizer
            if prev == nil || prev?.centerBoostDB != p.centerBoostDB {
                a.centerBoostDB = p.centerBoostDB
            }
            e.setAudioProcessing(a)
            applySubtitleStyles(to: e, preferences: p)
            e.setClosedCaptions(p.closedCaptionSelection)
            refreshOverlays()
            e.videoDecoder?.deinterlaceMode = deinterlace
        }
        refreshSpatialAudioCapabilities()
        if volume > p.volumeBoost { setVolume(p.volumeBoost) }
        if session != nil {
            applyVideoHiFiIfNeeded()
        }
        lastAppliedPrefs = p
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
            if showHUD, let e = engine {
                let capturedEpoch = playbackEpoch
                Task.detached(priority: .utility) { [weak self, weak e] in
                    guard let e else { return }
                    let st = e.stats
                    await MainActor.run { [weak self] in
                        guard let self, self.playbackEpoch == capturedEpoch, self.showHUD else { return }
                        self.stats = st
                        self.statsHistory.record(
                            st,
                            playbackPosition: self.position,
                            isPlaying: self.isPlaying,
                            now: ProcessInfo.processInfo.systemUptime
                        )
                    }
                }
            }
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
        updateDisplayRefreshRate()
        if active {
            releaseVideoHiFi()
            showToast("正在通过 AirPlay 播放" + (note.map { "（\($0)）" } ?? "") + "。字幕与杜比视界处理在 AirPlay 下不可用。")
        } else {
            applyVideoHiFiIfNeeded()
        }
        NowPlayingCoordinator.shared.update(from: self, force: true)
    }

    func externalVideoEnded(at position: Double, finished: Bool, resume: Bool) {
        if finished { resumePiP = !queue.isEmpty; next(); return }
        guard let s = session else { return }
        Task {
            try? await s.resumeLocalPlayback(at: position, autoplay: resume)
            guard session === s else { return }
            applyVideoHiFiIfNeeded()
            updateDisplayRefreshRate()
            await tick()
            NowPlayingCoordinator.shared.update(from: self, force: true)
        }
    }

    func airPlayEnded(at position: Double, finished: Bool, resume: Bool = true) {
        airPlayActive = false; airPlayNote = nil
        guard let s = session else { return }
        if finished { resumeAirPlay = !queue.isEmpty; next(); return }
        Task {
            try? await s.resumeLocalPlayback(at: position, autoplay: resume)
            guard session === s else { return }
            applyVideoHiFiIfNeeded()
            updateDisplayRefreshRate()
            await tick()
            NowPlayingCoordinator.shared.update(from: self, force: true)
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        PluginManager.shared.activePlayer = self
        NowPlayingCoordinator.shared.activate(self)
    }

    func windowWillClose(_ notification: Notification) {
        isWindowClosed = true
        updateDisplayRefreshRate()
        NowPlayingCoordinator.shared.deactivate(self)
        releaseVideoHiFi()
        PluginManager.shared.unregisterSession(sessionID: sessionID)
        if PluginManager.shared.activePlayer === self {
            PluginManager.shared.activePlayer = nil
        }
        host.playerDidClose(self)
        openToken += 1
        endBackgroundActivity()
        timer?.invalidate(); timer = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }; keyMonitor = nil
        let externalPosition = externalOutput?.position; let externalID = externalOutput?.externalPlaybackID; let externalDuration = duration; let externalPaused = externalOutput?.isPaused ?? true
        pip?.abandon(); pip = nil; resumePiP = false
        airPlay.abandon(); airPlayActive = false; resumeAirPlay = false
        removeBlackouts()
        let s = session; session = nil
        videoView.engine = nil
        if let s {
            Task.detached(priority: .userInitiated) {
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
        updateDisplayRefreshRate()
        layoutChrome()
        syncWindowButtons()
        if prefs.blankOtherDisplays {
            for screen in NSScreen.screens where screen != window.screen {
                let w = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false, screen: screen)
                w.backgroundColor = .black; w.level = .statusBar; w.isReleasedWhenClosed = false
                w.setFrame(screen.frame, display: true)
                if AppLaunchPolicy.suppressesForegroundActivation { w.orderBack(nil) } else { w.orderFrontRegardless() }
                blackouts.append(w)
            }
        }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        isFullScreen = false
        updateDisplayRefreshRate()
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

    func windowDidChangeScreen(_ notification: Notification) {
        updateDisplayRefreshRate()
        videoView.updateDisplayLinkCadence()
        videoView.setNeedsRedraw()
    }

    // MARK: Occlusion

    /// Covered, minimised or on another Space: stop drawing (the session keeps the clock/audio going).
    func windowDidChangeOcclusionState(_ notification: Notification) {
        let hidden = !window.occlusionState.contains(.visible)
        let effectiveSuspend = hidden && !AppLaunchPolicy.isBackgroundTestMode
        if lastObservedOcclusionHidden != hidden {
            lastObservedOcclusionHidden = hidden
            let diag = videoView.diagnostics
            LaunchMetrics.mark(
                "occlusion",
                once: false,
                detail: String(
                    format: "hidden=%@ visible=%@ occlusion=0x%lx suspended=%@ headroom=%.2f potential=%.2f ref=%.2f edr=%@",
                    "\(hidden)", "\(window.isVisible)", window.occlusionState.rawValue, "\(effectiveSuspend)",
                    diag.currentHeadroom, diag.potentialHeadroom, diag.referenceHeadroom,
                    "\(diag.metalSurfaceRequestsEDR ?? false)"
                )
            )
            #if DEBUG
            if let e = engine {
                Task.detached(priority: .utility) { [weak self, weak e] in
                    guard let before = e?.stats.presentedFrames else { return }
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled, let st = e?.stats else { return }
                    guard let snap = await MainActor.run(body: { [weak self] () -> (Bool, UInt, Double, Double, Double, Bool)? in
                        guard let self else { return nil }
                        let d2 = self.videoView.diagnostics
                        return (
                            self.window.isVisible,
                            self.window.occlusionState.rawValue,
                            d2.currentHeadroom,
                            d2.potentialHeadroom,
                            d2.referenceHeadroom,
                            d2.metalSurfaceRequestsEDR ?? false
                        )
                    }) else { return }
                    LaunchMetrics.mark(
                        "occlusion-stats",
                        once: false,
                        detail: String(
                            format: "hidden=%@ visible=%@ occlusion=0x%lx presented+2s=%d dropped=%d headroom=%.2f potential=%.2f ref=%.2f edr=%@",
                            "\(hidden)", "\(snap.0)", snap.1, st.presentedFrames - before, st.droppedFrames,
                            snap.2, snap.3, snap.4, "\(snap.5)"
                        )
                    )
                }
            }
            #endif
        }
        guard effectiveSuspend != presentationSuspended else { return }
        presentationSuspended = effectiveSuspend
        Task { await applyPresentationSuspended() }
    }

    private func applyPresentationSuspended() async {
        guard let s = session else { return }
        if AppLaunchPolicy.isBackgroundTestMode {
            if presentationSuspended { presentationSuspended = false }
            if videoView.engine !== s.engine { videoView.engine = s.engine }
            refreshOverlays()
            return
        }
        let suspend = presentationSuspended
        guard await s.setPresentationSuspended(suspend), session === s, suspend == presentationSuspended else { return }
        videoView.engine = suspend ? nil : s.engine
        refreshOverlays()
    }
}

extension PlayerController: NowPlayingControllable {
    var isNowPlayingValid: Bool {
        !isWindowClosed && current != nil && errorMessage == nil
    }

    func makeNowPlayingMetadata() -> NowPlayingMetadata? {
        guard isNowPlayingValid, let item = current else { return nil }
        let isEpisodeItem: Bool = {
            if episodeBadge != nil { return true }
            switch item {
            case .library(.episode, _, _): return true
            case .server(_, let si): return si.kind == .episode
            default: return false
            }
        }()
        let resolvedTitle = title.isEmpty ? (fileName ?? "FreeFuse") : title
        return NowPlayingMetadata(
            mediaType: .video,
            isEpisode: isEpisodeItem,
            title: resolvedTitle,
            artist: subtitle.isEmpty ? nil : subtitle,
            albumTitle: nil,
            duration: duration,
            elapsedTime: position,
            playbackRate: rate,
            defaultPlaybackRate: 1.0,
            isPlaying: isPlaying,
            canSeek: duration > 0 && session != nil,
            canGoNext: hasNext || (loopMode == .all && !history.isEmpty),
            canGoPrevious: hasPrevious || position > 5,
            skipForwardInterval: prefs.forwardSkip,
            skipBackwardInterval: prefs.backwardSkip,
            supportedPlaybackRates: [0.5, 1.0, 1.25, 1.5, 2.0],
            artworkImage: coverArtwork,
            artworkKey: coverArtworkKey
        )
    }

    func handleNowPlayingCommand(_ command: NowPlayingRemoteCommand) -> NowPlayingCommandResult {
        switch command {
        case .play:
            guard session != nil else { return .noActionableItem }
            play()
            return .success
        case .pause:
            guard session != nil else { return .noActionableItem }
            pause()
            return .success
        case .togglePlayPause:
            guard session != nil else { return .noActionableItem }
            togglePlay()
            return .success
        case .stop:
            close()
            return .success
        case .nextTrack:
            guard hasNext || (loopMode == .all && !history.isEmpty) else { return .noActionableItem }
            next()
            return .success
        case .previousTrack:
            guard hasPrevious || position > 5 || (session != nil && duration > 0) else { return .noActionableItem }
            previous()
            return .success
        case .skipForward(let interval):
            guard session != nil else { return .noActionableItem }
            let step = interval > 0 ? interval : prefs.forwardSkip
            seek(to: position + step, showOSD: true)
            return .success
        case .skipBackward(let interval):
            guard session != nil else { return .noActionableItem }
            let step = interval > 0 ? interval : prefs.backwardSkip
            seek(to: position - step, showOSD: true)
            return .success
        case .changePlaybackPosition(let targetPosition):
            guard session != nil else { return .noActionableItem }
            seek(to: targetPosition, showOSD: false)
            return .success
        case .changePlaybackRate(let newRate):
            guard session != nil, newRate.isFinite, newRate > 0 else { return .commandFailed }
            setRate(newRate)
            return .success
        }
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
