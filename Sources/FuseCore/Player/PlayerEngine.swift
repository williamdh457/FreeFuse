import CFFmpeg
import CoreGraphics
import CoreMedia
import Foundation

public enum PlayerState: Equatable, Sendable {
    case idle, opening, buffering, playing, paused, ended
    case failed(String)
}

public struct PlayerTracks: Sendable {
    public var video: Int?
    public var audio: Int?
    public var subtitle: Int?
    public var secondarySubtitle: Int?
}

public struct PlaybackStats: Sendable, Codable {
    public init() {}
    public var container = ""
    public var demuxer = ""
    public var videoDecoder = ""
    public var hardwareDecoding = false
    public var fallbackReason: String?
    public var videoInfo = ""
    public var audioInfo = ""
    public var subtitleInfo = ""
    public var sourceFPS: Double = 0
    public var droppedFrames = 0
    public var presentedFrames = 0
    public var bufferedSeconds: Double = 0
    public var bufferReloads = 0
    public var networkBytes: Int64 = 0
    public var networkThroughput: Double = 0
    public var cacheAhead: Int64 = 0
    public var httpRequests = 0
    public var httpReconnects = 0
    public var httpRateLimits = 0
    public var cacheMemoryBytes: Int64 = 0
    public var cacheDiskBytes: Int64 = 0
    public var cacheDiskHits: Int64 = 0
    public var cacheReFetches: Int64 = 0
    public var hdr = "SDR"
    public var renderPath = "Metal"
    public var videoRouteReason = ""
    public var audioRouteReason = ""
    public var audioDevice = ""
    public var audioOutput: AudioOutputDiagnostics?
    public var atmosStatus = "not-requested"
    /// Source format and submitted output path do not certify the physical display mode.
    public var hdrOutputStatus = "unverified"
    public var videoWidth = 0
    public var videoHeight = 0
    public var videoCodec = ""
    public var audioCodec = ""
    public var colorInfo = ""
    public var containerBitrate: Int64 = 0
    public var videoStreamBitrate: Int64 = 0
    public var audioStreamBitrate: Int64 = 0
    public var videoBytesConsumed: Int64 = 0
    public var audioBytesConsumed: Int64 = 0
    public var demuxBytesRead: Int64 = 0
    public var videoBufferedSeconds: Double = 0
    public var audioBufferedSeconds: Double = 0
    public var videoQueueBytes: Int = 0
    public var audioQueueBytes: Int = 0
    public var cacheMemoryLimit: Int64 = 0
    public var cacheDiskLimit: Int64 = 0
    public var cacheMode = ""
    public var isNetworkSource = false
    public var volumePercent = 100
    public var isMuted = false
    public var loudnessNormalized = false

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        container = try c.decodeIfPresent(String.self, forKey: .container) ?? ""
        demuxer = try c.decodeIfPresent(String.self, forKey: .demuxer) ?? ""
        videoDecoder = try c.decodeIfPresent(String.self, forKey: .videoDecoder) ?? ""
        hardwareDecoding = try c.decodeIfPresent(Bool.self, forKey: .hardwareDecoding) ?? false
        fallbackReason = try c.decodeIfPresent(String.self, forKey: .fallbackReason)
        videoInfo = try c.decodeIfPresent(String.self, forKey: .videoInfo) ?? ""
        audioInfo = try c.decodeIfPresent(String.self, forKey: .audioInfo) ?? ""
        subtitleInfo = try c.decodeIfPresent(String.self, forKey: .subtitleInfo) ?? ""
        sourceFPS = try c.decodeIfPresent(Double.self, forKey: .sourceFPS) ?? 0
        droppedFrames = try c.decodeIfPresent(Int.self, forKey: .droppedFrames) ?? 0
        presentedFrames = try c.decodeIfPresent(Int.self, forKey: .presentedFrames) ?? 0
        bufferedSeconds = try c.decodeIfPresent(Double.self, forKey: .bufferedSeconds) ?? 0
        bufferReloads = try c.decodeIfPresent(Int.self, forKey: .bufferReloads) ?? 0
        networkBytes = try c.decodeIfPresent(Int64.self, forKey: .networkBytes) ?? 0
        networkThroughput = try c.decodeIfPresent(Double.self, forKey: .networkThroughput) ?? 0
        cacheAhead = try c.decodeIfPresent(Int64.self, forKey: .cacheAhead) ?? 0
        httpRequests = try c.decodeIfPresent(Int.self, forKey: .httpRequests) ?? 0
        httpReconnects = try c.decodeIfPresent(Int.self, forKey: .httpReconnects) ?? 0
        httpRateLimits = try c.decodeIfPresent(Int.self, forKey: .httpRateLimits) ?? 0
        cacheMemoryBytes = try c.decodeIfPresent(Int64.self, forKey: .cacheMemoryBytes) ?? 0
        cacheDiskBytes = try c.decodeIfPresent(Int64.self, forKey: .cacheDiskBytes) ?? 0
        cacheDiskHits = try c.decodeIfPresent(Int64.self, forKey: .cacheDiskHits) ?? 0
        cacheReFetches = try c.decodeIfPresent(Int64.self, forKey: .cacheReFetches) ?? 0
        hdr = try c.decodeIfPresent(String.self, forKey: .hdr) ?? "SDR"
        renderPath = try c.decodeIfPresent(String.self, forKey: .renderPath) ?? "Metal"
        videoRouteReason = try c.decodeIfPresent(String.self, forKey: .videoRouteReason) ?? ""
        audioRouteReason = try c.decodeIfPresent(String.self, forKey: .audioRouteReason) ?? ""
        audioDevice = try c.decodeIfPresent(String.self, forKey: .audioDevice) ?? ""
        audioOutput = try c.decodeIfPresent(AudioOutputDiagnostics.self, forKey: .audioOutput)
        atmosStatus = try c.decodeIfPresent(String.self, forKey: .atmosStatus) ?? "not-requested"
        hdrOutputStatus = try c.decodeIfPresent(String.self, forKey: .hdrOutputStatus) ?? "unverified"
        videoWidth = try c.decodeIfPresent(Int.self, forKey: .videoWidth) ?? 0
        videoHeight = try c.decodeIfPresent(Int.self, forKey: .videoHeight) ?? 0
        videoCodec = try c.decodeIfPresent(String.self, forKey: .videoCodec) ?? ""
        audioCodec = try c.decodeIfPresent(String.self, forKey: .audioCodec) ?? ""
        colorInfo = try c.decodeIfPresent(String.self, forKey: .colorInfo) ?? ""
        containerBitrate = try c.decodeIfPresent(Int64.self, forKey: .containerBitrate) ?? 0
        videoStreamBitrate = try c.decodeIfPresent(Int64.self, forKey: .videoStreamBitrate) ?? 0
        audioStreamBitrate = try c.decodeIfPresent(Int64.self, forKey: .audioStreamBitrate) ?? 0
        videoBytesConsumed = try c.decodeIfPresent(Int64.self, forKey: .videoBytesConsumed) ?? 0
        audioBytesConsumed = try c.decodeIfPresent(Int64.self, forKey: .audioBytesConsumed) ?? 0
        demuxBytesRead = try c.decodeIfPresent(Int64.self, forKey: .demuxBytesRead) ?? 0
        videoBufferedSeconds = try c.decodeIfPresent(Double.self, forKey: .videoBufferedSeconds) ?? 0
        audioBufferedSeconds = try c.decodeIfPresent(Double.self, forKey: .audioBufferedSeconds) ?? 0
        videoQueueBytes = try c.decodeIfPresent(Int.self, forKey: .videoQueueBytes) ?? 0
        audioQueueBytes = try c.decodeIfPresent(Int.self, forKey: .audioQueueBytes) ?? 0
        cacheMemoryLimit = try c.decodeIfPresent(Int64.self, forKey: .cacheMemoryLimit) ?? 0
        cacheDiskLimit = try c.decodeIfPresent(Int64.self, forKey: .cacheDiskLimit) ?? 0
        cacheMode = try c.decodeIfPresent(String.self, forKey: .cacheMode) ?? ""
        isNetworkSource = try c.decodeIfPresent(Bool.self, forKey: .isNetworkSource) ?? false
        volumePercent = try c.decodeIfPresent(Int.self, forKey: .volumePercent) ?? 100
        isMuted = try c.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false
        loudnessNormalized = try c.decodeIfPresent(Bool.self, forKey: .loudnessNormalized) ?? false
    }
}

/// FuseCore playback engine: demux thread -> decoder threads -> audio renderer / frame presenter, all on one clock.
public final class PlayerEngine: @unchecked Sendable {
    public let clock = MasterClock()
    public let presenter = FramePresenter()
    public private(set) var demuxer: Demuxer?
    private var _discMenu: DiscMenuController?
    public var discMenu: DiscMenuController? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _discMenu
    }
    private var _info: MediaInfo?
    public private(set) var info: MediaInfo? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _info }
        set { stateLock.lock(); _info = newValue; stateLock.unlock() }
    }
    private var _systemVideo: SystemVideoRenderer?
    public var systemVideo: SystemVideoRenderer? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _systemVideo }
        set { stateLock.lock(); _systemVideo = newValue; stateLock.unlock() }
    }
    public private(set) var videoDecoder: VideoDecoder? {
        didSet { videoDecoder?.setClosedCaptions(captionSelection) }
    }
    public private(set) var audioDecoder: AudioDecoder?
    public private(set) var audioOutput: AudioOutput?
    /// Separate demuxer when the audio comes from an external file (Infuse 8.5 外挂音轨).
    public private(set) var audioDemuxer: Demuxer?
    public private(set) var externalAudioURL: String?
    public private(set) var tracks = PlayerTracks()
    public let audioFilters = AudioFilterChain()
    public let subtitles = SubtitleOverlay()
    public let secondarySubtitles: SubtitleOverlay = {
        let overlay = SubtitleOverlay()
        overlay.style.topAligned = true
        return overlay
    }()
    public let danmakuOverlay = SubtitleOverlay()
    public let closedCaptions = SubtitleOverlay()
    private var captionSelection: ClosedCaptionSelection = .off
    private var lastCaptionPresentation = CaptionPresentation.empty
    private var lastCaptionWidescreen = true
    private var lastCaptionFlashVisible = true
    /// Shared render settings (tone mapping, HDR, Dolby Vision) applied by every presentation surface.
    public var renderSettings = RenderSettings()
    private var _subtitleSource: SubtitleSource?
    public var subtitleSource: SubtitleSource? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _subtitleSource }
        set { stateLock.lock(); _subtitleSource = newValue; stateLock.unlock() }
    }
    private var _secondarySubtitleSource: SubtitleSource?
    public var secondarySubtitleSource: SubtitleSource? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _secondarySubtitleSource }
        set { stateLock.lock(); _secondarySubtitleSource = newValue; stateLock.unlock() }
    }
    private var subtitleSelectionGeneration: UInt64 = 0
    private var secondarySubtitleSelectionGeneration: UInt64 = 0
    private var targetSubtitleSource: SubtitleSource?
    private var targetSecondarySubtitleSource: SubtitleSource?
    public private(set) var danmakuPath: String?
    public var danmakuSettings = DanmakuSettings()
    private var danmakuItems: [DanmakuItem] = []
    /// Last failure from `selectSubtitle` (decoder open, external parse), for UI feedback.
    public private(set) var lastSubtitleError: String?
    public private(set) var lastSecondarySubtitleError: String?
    /// Multichannel PCM goes to the system renderer, which downmixes or spatialises (AirPods) itself.
    public var maxAudioChannels = 12
    /// Send AC-3 / E-AC-3 (Atmos) bitstreams to the system instead of decoding them (Infuse: 直通).
    public var audioPassthrough = true
    public private(set) var dolbyAtmosEnabled = true
    public private(set) var spatialAudioMode: SpatialAudioMode = .automatic
    private var hdmiTrueHDEnabled = false
    private var audioVolume: Float = 1
    private var _audioMuted = false
    private var audioMuted: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _audioMuted }
        set { stateLock.lock(); _audioMuted = newValue; stateLock.unlock() }
    }
    private var storedAudioPCMTap: (@Sendable (AudioFrame) -> Void)?
    public var preserveAudioPitch = true
    public private(set) var audioOutputMode: AudioOutputMode = .automatic
    public private(set) var audioOutputDeviceUID: String?
    public private(set) var passthrough: PassthroughAudio?
    public private(set) var audioCapabilities = AudioOutputCapabilities()
    public var onAudioDeviceFallback: ((_ missingUID: String, _ fallbackDeviceName: String) -> Void)?
    private var compressedAudioRejected = false
    private var hdmiTrueHDRejected = false
    private var audioRouteReason = ""
    private var videoRouteReason = ""
    private var renderPreference: RenderPreference = .automatic
    private var videoOutputCapabilities = VideoOutputCapabilities()
    /// Last capabilities reported by a display host; used by later opens whose request does not name a host.
    private var hostVideoOutput: VideoOutputCapabilities?
    private var requiresComposition = false
    private var audioTimingOffset: Double = 0
    private var postProcessActive = false
    private var sdrColorCompositionActive = false

    private let control = DispatchQueue(label: "fusecore.engine")
    private let controlKey = DispatchSpecificKey<Bool>()
    private let stateLock = NSLock()
    private var _state: PlayerState = .idle
    private var playbackActivity: NSObjectProtocol?
    private var tickScheduled = false
    public var initialDeinterlaceMode: DeinterlaceMode = .bwdif
    public var defaultPreferredAudioLanguages: [String] = []
    private var _renderEpoch: UInt64 = 0
    /// Monotonically increases across open/close/seek/disc-program-switch so late GPU completion handlers cannot pollute a newer playback epoch.
    public var renderEpoch: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _renderEpoch
    }
    private func advanceRenderEpoch(resetFEL: Bool = true) {
        stateLock.lock()
        _renderEpoch &+= 1
        if resetFEL { _lastFrameFELApplied = false }
        stateLock.unlock()
    }
    private var _lastFrameFELApplied = false
    /// True only when the most recently rendered Metal frame actually completed P7 FEL EL decode + NLQ reconstruction.
    public var lastFrameFELApplied: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _lastFrameFELApplied
    }
    public func setLastFrameFELApplied(_ applied: Bool) {
        stateLock.lock()
        _lastFrameFELApplied = applied
        stateLock.unlock()
    }
    public func setLastFrameFELApplied(_ applied: Bool, forEpoch epoch: UInt64) {
        stateLock.lock()
        if _renderEpoch == epoch {
            _lastFrameFELApplied = applied
        }
        stateLock.unlock()
    }
    private var lastOpenRequest: OpenRequest?
    private var openGeneration: UInt64 = 0
    private var activeOpenCancellation: CancellationToken?
    private var _wantsPlay = true
    private var wantsPlay: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _wantsPlay }
        set { stateLock.lock(); _wantsPlay = newValue; stateLock.unlock() }
    }
    private var seekGeneration = 0
    public var localPrerollTimeout: TimeInterval = 10
    public var networkPrerollStallTimeout: TimeInterval = 35
    public var networkPrerollHardTimeout: TimeInterval = 90
    private var lastDiscProgramGeneration: UInt64 = 0
    private struct PendingDiscTrackSelection {
        var generation: UInt64
        var audio: Int?
        var subtitle: Int??
    }
    private var pendingDiscTrackSelection: PendingDiscTrackSelection?
    private var bufferReloads = 0
    private var recentRebufferTimestamps: [Date] = []
    private var lastPrerollCompletedAt: Date?
    private var lastRebufferAt: Date?
    private var decoderPreference: DecoderPreference = .automatic
    private var fallbackReason: String?
    private var audioRecoveryWork: DispatchWorkItem?
    private var audioRecoveryEpoch = 0
    private var audioNeedsReconfiguration = false
    private var audioRecoveryWindow: (start: TimeInterval, count: Int) = (0, 0)
    public var onStateChange: ((PlayerState) -> Void)?
    public var onEnded: (() -> Void)?

    public init() { control.setSpecific(key: controlKey, value: true); MetalContext.shared.prewarm() }

    deinit { endPlaybackActivity() }

    private func beginPlaybackActivity() {
        stateLock.lock()
        if playbackActivity == nil {
            playbackActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "FuseCore active playback"
            )
        }
        stateLock.unlock()
    }

    private func endPlaybackActivity() {
        stateLock.lock()
        let activity = playbackActivity
        playbackActivity = nil
        stateLock.unlock()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
    }

    private func serialized<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlKey) == true { return try work() }
        return try control.sync(execute: work)
    }

    public var state: PlayerState { stateLock.lock(); defer { stateLock.unlock() }; return _state }
    private func setState(_ s: PlayerState) {
        stateLock.lock(); let changed = _state != s; _state = s; stateLock.unlock()
        switch s {
        case .playing:
            beginPlaybackActivity()
        case .idle, .paused, .ended, .failed:
            endPlaybackActivity()
        case .opening, .buffering:
            break
        }
        if changed { onStateChange?(s) }
    }

    public var duration: Double { info?.duration ?? 0 }
    public var currentTime: Double {
        if case .idle = state { return 0 }
        if case .ended = state { return duration }
        return max(0, clock.time)
    }
    public var isPlaying: Bool { state == .playing }
    /// User intent survives preroll, buffering and output reconfiguration.
    public var playbackRequested: Bool { wantsPlay }

    // MARK: open / close

    public struct OpenRequest: Sendable {
        public var url: String
        public var options = OpenOptions()
        public var startTime: Double = 0
        public var autoplay = true
        public var preferredAudioLanguages: [String] = []
        public var hardwareDecoding = true
        public var decoderPreference: DecoderPreference = .automatic
        public var renderPreference: RenderPreference = .automatic
        public var videoOutput = VideoOutputCapabilities()
        /// Advanced image processing needs the Metal compositor, even on a native HDR display.
        public var requiresVideoComposition = false
        public var subtitle: SubtitleSource?
        public init(url: String) { self.url = url }
    }

    public func open(_ req: OpenRequest) throws {
        let openCancellation = CancellationToken()
        let externalCancellation = req.options.cancellationToken
        let externalSource = req.options.source
        externalCancellation?.onCancel {
            openCancellation.cancel()
        }
        if let externalSource {
            openCancellation.onCancel {
                externalSource.cancel()
            }
        }

        let gen: UInt64 = serialized {
            _close()
            openGeneration &+= 1
            let currentGen = openGeneration
            activeOpenCancellation = openCancellation
            advanceRenderEpoch()
            lastOpenRequest = req
            decoderPreference = req.hardwareDecoding ? req.decoderPreference : .software
            fallbackReason = nil
            compressedAudioRejected = false
            hdmiTrueHDRejected = false
            audioRecoveryWindow = (ProcessInfo.processInfo.systemUptime, 0)
            renderPreference = req.renderPreference
            videoOutputCapabilities = req.videoOutput.systemLayerAvailable ? req.videoOutput : (hostVideoOutput ?? req.videoOutput)
            requiresComposition = req.requiresVideoComposition
            audioCapabilities = .current(deviceUID: audioOutputDeviceUID)
            audioRouteReason = ""
            videoRouteReason = ""
            checkAndApplyAudioDeviceFallbackLocked()
            wantsPlay = req.autoplay
            setState(.opening)
            return currentGen
        }

        // Build Demuxer outside the serial control queue so slow network probing / avformat_find_stream_info
        // never blocks main-thread controls, state queries, or close().
        var demuxerOptions = req.options
        demuxerOptions.cancellationToken = openCancellation

        let openedDemuxer: Demuxer?
        let openError: Error?
        var menuFallbackReason: String?
        if openCancellation.isCancelled {
            openedDemuxer = nil
            openError = FFError(code: ff_averror(ECANCELED), context: "open cancelled")
        } else {
            do {
                let d: Demuxer
                if demuxerOptions.discInteractiveMenus {
                    do {
                        d = try Demuxer(url: req.url, options: demuxerOptions)
                    } catch let menuError {
                        if openCancellation.isCancelled {
                            throw FFError(code: ff_averror(ECANCELED), context: "open cancelled")
                        }
                        demuxerOptions.source?.cancel()
                        var fallbackOpts = demuxerOptions
                        fallbackOpts.discInteractiveMenus = false
                        fallbackOpts.source = nil
                        fallbackOpts.formatHint = nil
                        menuFallbackReason = "disc-menu-open-fallback: \(menuError)"
                        d = try Demuxer(url: req.url, options: fallbackOpts)
                    }
                } else {
                    d = try Demuxer(url: req.url, options: demuxerOptions)
                }
                openedDemuxer = d
                openError = nil
            } catch {
                openedDemuxer = nil
                openError = error
            }
        }

        var staleDemuxerToStop: Demuxer?
        do {
            try serialized {
                guard openGeneration == gen && !openCancellation.isCancelled else {
                    staleDemuxerToStop = openedDemuxer
                    throw FFError(code: ff_averror(ECANCELED), context: "open cancelled")
                }
                activeOpenCancellation = nil
                if let openError {
                    releaseFailedHDMIOutput()
                    setState(.failed("\(openError)"))
                    throw openError
                }
                guard let d = openedDemuxer else {
                    let err = FFError(code: -1, context: "demuxer unavailable after open")
                    releaseFailedHDMIOutput()
                    setState(.failed("\(err)"))
                    throw err
                }
                if let menuFallbackReason {
                    fallbackReason = menuFallbackReason
                }
                try finishOpenLocked(req, demuxer: d)
            }
        } catch {
            staleDemuxerToStop?.stop()
            throw error
        }
    }

    private func finishOpenLocked(_ req: OpenRequest, demuxer d: Demuxer) throws {
        do {
            demuxer = d; info = d.info
            d.captionPrerollEnabled = (captionSelection != .off)
            d.onSeekCaptionPreroll = { [weak self] items, serial in
                self?.videoDecoder?.ingestCaptionPreroll(items, serial: serial)
            }
            let menu = d.discMenu
            lastDiscProgramGeneration = menu?.programGeneration ?? 0
            pendingDiscTrackSelection = nil
            stateLock.lock(); _discMenu = menu; stateLock.unlock()
            menu?.onProgramChange = { [weak self, weak menu] action in
                self?.control.async { [weak self, weak menu] in
                    guard let self, let menu else { return }
                    self.handleDiscProgramChange(action, from: menu)
                }
            }
            if let menu = menu as? (any DiscMenuController & ByteSource), menu.hasPendingProgramSwitch {
                rebuildForDiscProgramSwitch(menu: menu)
                return
            }
            let ctx = d.ctx!
            let v = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            var a = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, v >= 0 ? v : -1, nil, 0)
            let audioLangs = req.preferredAudioLanguages.isEmpty ? defaultPreferredAudioLanguages : req.preferredAudioLanguages
            if let lang = preferredAudio(d.info, audioLangs) { a = Int32(lang) }
            if v >= 0, !(d.info.streams[Int(v)].isAttachedPic) {
                tracks.video = Int(v)
                let st = d.info.streams[Int(v)]
                let route = PlaybackPolicy.video(preference: renderPreference, codec: st.codec, color: st.color,
                    output: videoOutputCapabilities, hardwareAllowed: decoderPreference != .software,
                    needsComposition: menu != nil || requiresComposition || postProcessActive || captionSelection != .off || (sdrColorCompositionActive && !st.color.isHDR) || renderSettings.requiresMetalComposition(streamStereo3D: st.stereo3D) || renderSettings.requiresMetalForDolbyVision(st.color.dolbyVision),
                    interlaced: st.isInterlaced,
                    rotation: st.clockwiseRotation, dolbyVisionEnabled: renderSettings.dolbyVisionEnabled, hdrEnabled: renderSettings.hdrEnabled)
                videoRouteReason = route.reason
                if route.path == .system {
                    do { systemVideo = try SystemVideoRenderer(demuxer: d, streamIndex: Int(v), clock: clock) }
                    catch {
                        fallbackReason = "system video initialization rejected: \(error)"
                        videoRouteReason = "system-rejected-use-metal"
                    }
                }
                if systemVideo == nil {
                    let vd = try VideoDecoder(demuxer: d, streamIndex: Int(v), preferHardware: req.hardwareDecoding, preference: decoderPreference, deinterlaceMode: initialDeinterlaceMode)
                    vd.dolbyVisionFELEnabled = renderSettings.dolbyVisionFEL
                    videoDecoder = vd; presenter.attach(vd.output)
                }
            }
            if a >= 0 { try startAudio(Int(a)) }
            if let v = tracks.video {
                let st = d.info.streams[v]
                let rot = st.clockwiseRotation
                let sz = (rot == 90 || rot == 270)
                    ? CGSize(width: st.height, height: st.width)
                    : CGSize(width: st.width, height: st.height)
                subtitles.storageSize = sz
                secondarySubtitles.storageSize = sz
                danmakuOverlay.storageSize = CGSize(width: 1920, height: 1080)
            }
            if let s = req.subtitle { _selectSubtitle(s) }
            clock.setTime(req.startTime, running: false)
            videoDecoder?.start(); systemVideo?.start()
            audioDecoder?.start(); passthrough?.start()
            if req.startTime > 0 {
                audioOutput?.flush(serial: 1); passthrough?.setSeekTarget(req.startTime, minSerial: 1)
                systemVideo?.setSeekTarget(req.startTime)
                videoDecoder?.setSeekTarget(req.startTime, minSerial: 1)
                audioDecoder?.setSeekTarget(req.startTime, minSerial: 1)
                d.seek(to: req.startTime)
            }
            d.start()
            let initialSerial = req.startTime > 0 ? 1 : 0
            prerollThenStart(at: req.startTime, generation: seekGeneration, minVideoSerial: initialSerial, minAudioSerial: initialSerial)
        } catch {
            releaseFailedHDMIOutput()
            audioOutput?.detach()
            systemVideo?.stop(); systemVideo = nil
            videoDecoder?.stop(); videoDecoder = nil
            audioDecoder?.stop(); audioDecoder = nil
            passthrough?.stop(); passthrough = nil
            presenter.attach(nil)
            d.stop()
            demuxer = nil; info = nil
            stateLock.lock(); _discMenu?.onProgramChange = nil; _discMenu = nil; stateLock.unlock()
            tracks = PlayerTracks()
            setState(.failed("\(error)"))
            throw error
        }
    }

    private func preferredAudio(_ info: MediaInfo, _ langs: [String]) -> Int? {
        for l in langs { if let s = info.audioStreams.first(where: { $0.language?.lowercased().hasPrefix(l.lowercased()) == true }) { return s.index } }
        return nil
    }

    private func startAudio(_ index: Int, from ext: Demuxer? = nil) throws {
        guard let d = ext ?? demuxer else { return }
        let out = audioOutput ?? AudioOutput(clock: clock)
        out.delay = audioTimingOffset
        out.volume = min(audioVolume, 1)
        out.muted = audioMuted
        out.preservePitch = preserveAudioPitch
        out.outputDeviceUID = audioOutputDeviceUID
        out.spatialAudioMode = spatialAudioMode
        out.headphoneSurroundMode = audioFilters.settings.headphoneSurround
        out.pcmTap = storedAudioPCMTap
        audioOutput = out
        out.onOutputDeviceChange = { [weak self, weak out] in
            self?.control.async { [weak self] in
                guard let self, let out, self.audioOutput === out, self.tracks.audio != nil else { return }
                self.scheduleAudioRecovery(output: out, generation: nil, reason: "audio-device-changed", reconfigure: true)
            }
        }
        out.onRecoveryRequest = { [weak self, weak out] request in
            self?.control.async { [weak self] in
                guard let self, let out, self.audioOutput === out, self.tracks.audio != nil else { return }
                self.scheduleAudioRecovery(output: out, generation: request.generation, reason: request.reason, reconfigure: false)
            }
        }
        let st = d.stream(index)
        let codec = st.pointee.codecpar.pointee.codec_id
        // passthrough only when no software processing is requested (volume boost / active ReplayGain needs PCM)
        let name = String(cString: avcodec_get_name(codec))
        let rg = AudioDecoder.parseReplayGain(stream: st, containerMeta: d.ctx?.pointee.metadata)
        let effectiveReplayGain = abs(rg.effectiveGainDB(for: audioFilters.settings.replayGainMode)) >= 0.05
        let requiresPCM = audioFilters.settings.requiresPCM || effectiveReplayGain
        let parameters = st.pointee.codecpar!
        let isAtmosStream = parameters.pointee.profile == AV_PROFILE_EAC3_DDP_ATMOS || parameters.pointee.profile == AV_PROFILE_TRUEHD_ATMOS
        var hdmiReason: String?
        if audioOutputMode == .automatic, let hdmiCodec = HDMICompressedCodec(codec: codec, profile: parameters.pointee.profile) {
            if !hdmiTrueHDEnabled { hdmiReason = "hdmi-hd-bitstream-disabled" }
            else if !dolbyAtmosEnabled && isAtmosStream { hdmiReason = "dolby-atmos-disabled" }
            else if hdmiTrueHDRejected { hdmiReason = "hdmi-hd-bitstream-rejected-for-session" }
            else if requiresPCM || clock.playbackRate != 1 || audioVolume != 1 || audioMuted || abs(audioTimingOffset) > 0.0001 {
                hdmiReason = "hdmi-hd-bitstream-requires-unmodified-audio"
            } else if !HDMITrueHDFormat.canUseSourceRate(parameters.pointee.sample_rate) {
                hdmiReason = "hdmi-hd-carrier-rate-unsupported"
            } else {
                do {
                    _ = try IEC61937Muxer(parameters: UnsafePointer(parameters))
                    out.prepareHDMIAttachment()
                    let output = try HDMITrueHDOutput(deviceUID: audioOutputDeviceUID, serial: d.queue(for: index).serial, codec: hdmiCodec)
                    let worker = try PassthroughAudio(demuxer: d, streamIndex: index, hdmiOutput: output)
                    passthrough = worker; tracks.audio = index
                    audioRouteReason = hdmiCodec == .dtsHD
                        ? "hdmi-dts-hd-carrier-negotiated (\(output.carrierKind.rawValue); receiver-decode-unverified)"
                        : "hdmi-truehd-mat-carrier-negotiated (\(output.carrierKind.rawValue); receiver-decode-unverified)"
                    out.attach(hdmi: output.ring)
                    return
                } catch {
                    hdmiReason = "hdmi-hd-bitstream-fallback: \(error)"
                    hdmiTrueHDRejected = true
                }
            }
        }
        let reason = PlaybackPolicy.compressedAudio(codec: name, enabled: audioPassthrough && audioOutputMode == .automatic, rate: clock.playbackRate,
            requiresPCM: requiresPCM, rejected: compressedAudioRejected, capabilities: audioCapabilities,
            isAtmos: isAtmosStream, dolbyAtmosEnabled: dolbyAtmosEnabled)
        if reason == nil,
           let pt = try? PassthroughAudio(demuxer: d, streamIndex: index) {
            passthrough = pt; tracks.audio = index
            audioRouteReason = "system-compressed-decoder; endpoint-atmos-unconfirmed"
            out.attach(passthrough: pt.output)
            return
        }
        audioRouteReason = audioOutputMode == .automatic ? (hdmiReason ?? reason ?? "compressed-format-creation-failed") : "\(audioOutputMode.rawValue)-pcm-requested"
        let targetChannels = PlaybackPolicy.targetPCMChannels(
            sourceChannels: Int(parameters.pointee.ch_layout.nb_channels),
            maxChannels: maxAudioChannels,
            outputMode: audioOutputMode,
            spatialAudioMode: spatialAudioMode,
            headphoneSurround: audioFilters.settings.headphoneSurround,
            channelMixMode: audioFilters.settings.channelMixMode
        )
        let ad = try AudioDecoder(demuxer: d, streamIndex: index, maxChannels: targetChannels, filters: audioFilters)
        audioDecoder = ad; tracks.audio = index
        out.attach(ad.output)
    }

    public func close() { serialized { _close() } }

    private func _close() {
        openGeneration &+= 1
        let pendingOpen = activeOpenCancellation
        activeOpenCancellation = nil
        pendingOpen?.cancel()
        endPlaybackActivity()
        audioRecoveryEpoch += 1; audioRecoveryWork?.cancel(); audioRecoveryWork = nil; audioNeedsReconfiguration = false
        seekGeneration += 1
        lastDiscProgramGeneration = 0
        pendingDiscTrackSelection = nil
        isSeeking = false; bufferReloads = 0
        recentRebufferTimestamps.removeAll(); lastPrerollCompletedAt = nil; lastRebufferAt = nil
        audioDemuxer?.stop(); audioDemuxer = nil; externalAudioURL = nil
        subtitles.track?.close(); subtitles.track = nil; subtitleSource = nil
        secondarySubtitles.track?.close(); secondarySubtitles.track = nil; secondarySubtitleSource = nil
        targetSubtitleSource = nil; targetSecondarySubtitleSource = nil
        subtitleSelectionGeneration &+= 1
        secondarySubtitleSelectionGeneration &+= 1
        danmakuOverlay.track?.close(); danmakuOverlay.track = nil; danmakuPath = nil; danmakuItems = []
        audioOutput?.detach()
        systemVideo?.stop(); systemVideo = nil
        demuxer?.stop()
        videoDecoder?.stop(); audioDecoder?.stop(); passthrough?.stop(); passthrough = nil
        clock.pause(); audioOutput?.flush(serial: 0)
        presenter.attach(nil)
        videoDecoder = nil; audioDecoder = nil; demuxer = nil; info = nil; lastOpenRequest = nil
        stateLock.lock(); _discMenu?.onProgramChange = nil; _discMenu = nil; _renderEpoch &+= 1; _lastFrameFELApplied = false; stateLock.unlock()
        tracks = PlayerTracks()
        setState(.idle)
    }

    // MARK: transport

    public func play() { serialized { _play() } }

    private func _play() {
        wantsPlay = true
        if isSeeking { return }
        if state == .ended { seek(to: 0); return }
        if state == .paused { clock.resume(); setState(.playing) }
    }

    public func pause() { serialized { _pause() } }

    private func _pause() {
        wantsPlay = false
        endPlaybackActivity()
        if state == .playing || state == .buffering { clock.pause(); setState(.paused) }
    }

    public func togglePlay() { serialized { _togglePlay() } }

    private func _togglePlay() { isPlaying ? pause() : play() }

    public func setRate(_ r: Float) { serialized { _setRate(r) } }

    private func _setRate(_ r: Float) { guard r.isFinite, r > 0, r <= 4 else { return }
        let changed = clock.playbackRate != r
        clock.setPlaybackRate(r)
        if changed, tracks.audio != nil { reconfigureAudio() }
    }

    /// Accurate seek (decode-and-drop to the exact frame). `precise=false` lands on the keyframe (scrubbing).
    public func seek(to t: Double, precise: Bool = true) { serialized { _seek(to: t, precise: precise) } }

    private func _seek(to t: Double, precise: Bool = true) {
        guard let d = demuxer else { return }
        let target = max(0, min(t, max(0, duration - 0.05)))
        advanceRenderEpoch()
        seekGeneration += 1
        let gen = seekGeneration
        clock.pause()
        let minV = (videoDecoder?.inputSerial ?? systemVideo?.inputSerial ?? 0) + 1
        let minA = (audioDecoder?.inputSerial ?? passthrough?.inputSerial ?? 0) + 1
        systemVideo?.setSeekTarget(target)
        videoDecoder?.setSeekTarget(precise ? target : nil, minSerial: minV)
        audioDecoder?.setSeekTarget(target, minSerial: minA)
        passthrough?.setSeekTarget(target, minSerial: minA)
        audioOutput?.flush(serial: minA)
        clock.setTime(target, running: false)
        presenter.reset()
        d.seek(to: target, precise: precise)
        audioDemuxer?.seek(to: target)
        if state != .opening { setState(.buffering) }
        isSeeking = true
        prerollThenStart(at: target, generation: gen, minVideoSerial: minV, minAudioSerial: minA)
    }

    public func seek(by delta: Double) { serialized { _seek(by: delta) } }

    private func _seek(by delta: Double) { seek(to: currentTime + delta) }

    /// Pauses playback and steps one frame forward or backward.
    public func stepFrame(forward: Bool) { serialized { _stepFrame(forward: forward) } }

    private func _stepFrame(forward: Bool) {
        guard demuxer != nil else { return }
        _pause()
        let fps = tracks.video.flatMap { info?.streams[safe: $0]?.frameRate } ?? 24.0
        let step = 1.0 / max(1.0, fps.isFinite && fps > 0 ? fps : 24.0)
        if forward, videoDecoder != nil, let next = presenter.stepForward() {
            clock.setTime(next.pts, running: false)
            return
        }
        let target = forward ? currentTime + step : max(0, currentTime - step)
        _seek(to: target, precise: true)
    }

    /// Captures the currently presented video frame (with optional subtitle/danmaku overlays) as a CGImage.
    /// Uses isolated overlay clones so offscreen snapshot rendering never races with live display-link drawing,
    /// and decodes a single frame on demand when `AVSampleBufferDisplayLayer` system output is active.
    public func captureCurrentFrame(includeSubtitles: Bool, display: DisplayCapabilities = .init(headroom: 1, edrAllowed: false)) throws -> CGImage {
        let (presentedFrame, time, settings, openReq, videoStreamIdx, primary, secondary, captions, danmaku) = serialized {
            let primaryClone = includeSubtitles ? subtitles.makeSnapshotClone() : nil
            let secondaryClone = includeSubtitles ? secondarySubtitles.makeSnapshotClone() : nil
            let captionsClone = (includeSubtitles && captionSelection != .off) ? closedCaptions.makeSnapshotClone() : nil
            let danmakuClone = includeSubtitles ? danmakuOverlay.makeSnapshotClone() : nil
            if includeSubtitles {
                let mapOverlay: (SubtitleOverlay) -> SubtitleOverlay? = { original in
                    if original === self.subtitles { return primaryClone }
                    if original === self.secondarySubtitles { return secondaryClone }
                    if original === self.closedCaptions { return captionsClone }
                    if original === self.danmakuOverlay { return danmakuClone }
                    return nil
                }
                if let s = secondaryClone {
                    s.stackAbove = secondarySubtitles.stackAbove.flatMap(mapOverlay)
                    s.stackAboveAny = secondarySubtitles.stackAboveAny.compactMap(mapOverlay)
                    s.avoidDrawingOver = secondarySubtitles.avoidDrawingOver.compactMap(mapOverlay)
                }
                if let c = captionsClone {
                    c.stackAbove = closedCaptions.stackAbove.flatMap(mapOverlay)
                    c.stackAboveAny = closedCaptions.stackAboveAny.compactMap(mapOverlay)
                    c.avoidDrawingOver = closedCaptions.avoidDrawingOver.compactMap(mapOverlay)
                }
                if let d = danmakuClone {
                    d.stackAbove = danmakuOverlay.stackAbove.flatMap(mapOverlay)
                    d.stackAboveAny = danmakuOverlay.stackAboveAny.compactMap(mapOverlay)
                    d.avoidDrawingOver = danmakuOverlay.avoidDrawingOver.compactMap(mapOverlay)
                }
            }
            return (presenter.current, currentTime, renderSettings, lastOpenRequest, tracks.video,
                    primaryClone, secondaryClone, captionsClone, danmakuClone)
        }
        let frame: VideoFrame
        if let presentedFrame {
            frame = presentedFrame
        } else if let openReq {
            frame = try Self.decodeSingleSnapshotFrame(request: openReq, videoStreamIndex: videoStreamIdx, at: time)
        } else {
            throw FFError(code: -1, context: "no decoded video frame available for snapshot")
        }
        let offscreen = OffscreenRenderer()
        offscreen.renderer.settings = settings
        let size = offscreen.renderer.effectiveDisplaySize(for: frame)
        return try offscreen.render(frame, display: display, size: size) { enc, cfg in
            let rect = CGRect(origin: .zero, size: size)
            if let primary, primary.visible, primary.track != nil {
                primary.encodeOverlay(encoder: enc, target: cfg, viewport: size, videoRect: rect, time: time)
            }
            if let secondary, secondary.visible, secondary.track != nil {
                secondary.encodeOverlay(encoder: enc, target: cfg, viewport: size, videoRect: rect, time: time)
            }
            if let captions, captions.visible, captions.track != nil {
                captions.encodeOverlay(encoder: enc, target: cfg, viewport: size, videoRect: rect, time: time)
            }
            if let danmaku, danmaku.visible, danmaku.track != nil {
                danmaku.encodeOverlay(encoder: enc, target: cfg, viewport: size, videoRect: rect, time: time)
            }
        }
    }

    private static func decodeSingleSnapshotFrame(request: OpenRequest, videoStreamIndex: Int?, at time: Double) throws -> VideoFrame {
        var opts = request.options
        opts.cacheMB = min(opts.cacheMB, 8)
        opts.discInteractiveMenus = false
        opts.streamingCache = nil
        opts.cancellationToken = nil
        if opts.source != nil {
            let isLocalURL: Bool = {
                if request.url.hasPrefix("/") { return true }
                if let parsed = URL(string: request.url), parsed.isFileURL { return true }
                return false
            }()
            if isLocalURL {
                opts.source = nil
                opts.formatHint = nil
            } else {
                throw FFError(code: ff_averror(ENOTSUP), context: "snapshot fallback cannot reopen non-local custom byte source")
            }
        }
        let d = try Demuxer(url: request.url, options: opts)
        guard let fmt = d.ctx else { throw FFError(code: -1, context: "snapshot demuxer missing context") }
        let idx: Int
        if let v = videoStreamIndex, d.info.streams.indices.contains(v), d.info.streams[v].type == .video {
            idx = v
        } else {
            let best = Int(av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
            guard best >= 0 else { throw FFError(code: -1, context: "no video stream for snapshot") }
            idx = best
        }
        let st = d.stream(idx).pointee
        guard let par = st.codecpar, let codec = avcodec_find_decoder(par.pointee.codec_id) else {
            throw FFError(code: -1, context: "no decoder for snapshot")
        }
        var c = avcodec_alloc_context3(codec)
        guard let ctx = c else { throw FFError(code: ff_averror(ENOMEM), context: "snapshot codec alloc") }
        defer { avcodec_free_context(&c) }
        try check(avcodec_parameters_to_context(ctx, par), "snapshot params")
        ctx.pointee.pkt_timebase = st.time_base
        ctx.pointee.thread_count = 2
        try check(avcodec_open2(ctx, codec, nil), "snapshot codec open")

        let start = fmt.pointee.start_time == AV_NOPTS ? 0 : Double(fmt.pointee.start_time) / Double(AV_TIME_BASE)
        let seekTarget = Int64(max(0, time) * Double(AV_TIME_BASE)) + (fmt.pointee.start_time == AV_NOPTS ? 0 : fmt.pointee.start_time)
        _ = av_seek_frame(fmt, -1, seekTarget, AVSEEK_FLAG_BACKWARD)
        avcodec_flush_buffers(ctx)

        let pkt = av_packet_alloc()!
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        let rawFrame = Frame()
        var bestFrame: Frame?
        var bestPTS: Double = time
        let stInfo = d.info.streams[idx]
        var decoded = 0
        var packetsRead = 0
        var reachedTarget = false
        while decoded < 600, packetsRead < 16_000, av_read_frame(fmt, pkt) >= 0 {
            packetsRead += 1
            defer { av_packet_unref(pkt) }
            guard Int(pkt.pointee.stream_index) == idx else { continue }
            if avcodec_send_packet(ctx, pkt) < 0 { continue }
            while avcodec_receive_frame(ctx, rawFrame.ptr) == 0 {
                decoded += 1
                let ptsRaw = rawFrame.ptr.pointee.best_effort_timestamp
                let pts = (ptsRaw != AV_NOPTS ? Double(ptsRaw) * st.time_base.double - start : time)
                bestFrame = rawFrame.clone()
                bestPTS = pts
                if pts >= time - 0.04 {
                    reachedTarget = true
                    break
                }
            }
            if reachedTarget { break }
        }
        if !reachedTarget, avcodec_send_packet(ctx, nil) >= 0 {
            while decoded < 600, avcodec_receive_frame(ctx, rawFrame.ptr) == 0 {
                decoded += 1
                let ptsRaw = rawFrame.ptr.pointee.best_effort_timestamp
                let pts = (ptsRaw != AV_NOPTS ? Double(ptsRaw) * st.time_base.double - start : time)
                bestFrame = rawFrame.clone()
                bestPTS = pts
                if pts >= time - 0.04 { break }
            }
        }
        guard let chosen = bestFrame else {
            throw FFError(code: -1, context: "no decoded video frame available for snapshot")
        }
        let duration = stInfo.frameRate > 0 ? 1.0 / stInfo.frameRate : (1.0 / 24.0)
        return VideoFrame(frame: chosen, pts: bestPTS, duration: duration, serial: 0,
                          streamColor: stInfo.color, rotation: stInfo.clockwiseRotation,
                          streamStereo3D: stInfo.stereo3D,
                          streamStereo3DPacking: stInfo.stereo3DPacking)
    }

    private func isRemoteNetworkSource(demuxer: Demuxer?) -> Bool {
        guard let d = demuxer else { return false }
        if let input = d.input {
            if input.source is HTTPSource { return true }
            if input.source is BluraySource || input.source is DVDSource || input.source is DiscImageSource {
                return false
            }
            return true
        }
        if d.url.contains("://"), URL(string: d.url)?.isFileURL == false {
            return true
        }
        return false
    }

    private func permanentInputFailure(for d: Demuxer) -> Error? {
        guard let err = d.input?.lastError else { return nil }
        if err as? HTTPSourceError == .resourceChanged { return nil }
        return err
    }

    /// Waits (off the caller's thread) until the first frame after a seek/open is decoded, then starts the clock.
    private func prerollThenStart(at t: Double, generation gen: Int, minVideoSerial: Int = 0, minAudioSerial: Int = 0) {
        let startedAt = Date()
        let isRemote = isRemoteNetworkSource(demuxer: demuxer)
        let localTimeout = max(0.1, localPrerollTimeout)
        let remoteStallTimeout = max(0.1, networkPrerollStallTimeout)
        let remoteHardTimeout = max(remoteStallTimeout, networkPrerollHardTimeout)
        var lastProgressAt = startedAt
        var lastBytesFetched = demuxer?.input?.bytesFetched ?? 0
        var lastDemuxBytes = demuxer?.bytesRead ?? 0
        var lastVideoCount = 0
        var lastAudioCount = 0
        var lastHasValidFrame = false
        var firstVideoAt: Date?
        let fps = tracks.video.flatMap { info?.streams[safe: $0]?.frameRate } ?? 24.0
        let queueCap = videoDecoder?.output.capacity ?? 12
        let videoTarget = min(VideoDecoder.prerollTargetFrames(forFPS: fps), max(3, queueCap - 2))
        func poll() {
            guard gen == seekGeneration, let d = demuxer else { return }
            if let failure = audioOutput?.failure { handleAudioOutputFailure(failure); return }
            if let failure = systemVideo?.failure { if !fallbackFromSystemVideo(failure) { fail(failure) }; return }
            if let failure = d.failure ?? permanentInputFailure(for: d) ?? audioDecoder?.failure { fail(failure); return }
            if let failure = videoDecoder?.failure {
                if !fallbackToSoftware(failure) { fail(failure) }; return
            }
            let now = Date()
            let videoQueue = videoDecoder?.output.preroll(minimumSerial: minVideoSerial)
            let frame = videoQueue?.frame
            let hasValidFrame = frame != nil
            if hasValidFrame && firstVideoAt == nil { firstVideoAt = now }
            let videoReady = systemVideo.map { $0.readyForPreroll(minimumSerial: minVideoSerial, time: t) } ?? (
                videoDecoder == nil
                || videoQueue?.eof == true
                || (hasValidFrame && ((videoQueue?.count ?? 0) >= videoTarget
                    || (d.reachedEOF && (firstVideoAt.map { now.timeIntervalSince($0) >= 0.05 } ?? false))
                    || (firstVideoAt.map { now.timeIntervalSince($0) >= 0.35 } ?? false)))
            )
            let pcmQueue = audioDecoder?.output.preroll(minimumSerial: minAudioSerial)
            let compressedQueue = passthrough?.output.preroll(minimumSerial: minAudioSerial)
            let audioCount = pcmQueue?.count ?? compressedQueue?.count ?? 0
            let audioReady = (audioDecoder == nil && passthrough == nil)
                || audioOutput?.readyForPreroll(minimumSerial: minAudioSerial, time: t) == true
                || audioCount >= 3
                || pcmQueue?.eof == true || compressedQueue?.eof == true
            if videoReady && audioReady {
                let start = frame.map { abs($0.pts - t) < 0.5 ? max(t, $0.pts) : $0.pts } ?? t
                _ = presenter.frame(for: start, force: true)
                clock.setTime(start, running: wantsPlay)
                lastPrerollCompletedAt = Date()
                isSeeking = false; setState(wantsPlay ? .playing : .paused)
                return
            }
            if isRemote {
                let curBytesFetched = d.input?.bytesFetched ?? 0
                let curDemuxBytes = d.bytesRead
                let curVideoCount = videoQueue?.count ?? 0
                if curBytesFetched > lastBytesFetched
                    || curDemuxBytes > lastDemuxBytes
                    || curVideoCount > lastVideoCount
                    || audioCount > lastAudioCount
                    || (hasValidFrame && !lastHasValidFrame) {
                    lastBytesFetched = curBytesFetched
                    lastDemuxBytes = curDemuxBytes
                    lastVideoCount = curVideoCount
                    lastAudioCount = audioCount
                    lastHasValidFrame = hasValidFrame
                    lastProgressAt = now
                }
            }
            let elapsed = now.timeIntervalSince(startedAt)
            let timedOut: Bool = isRemote
                ? (now.timeIntervalSince(lastProgressAt) >= remoteStallTimeout || elapsed >= remoteHardTimeout)
                : (elapsed >= localTimeout)
            if timedOut {
                fail(FFError(code: -1, context: "preroll timed out"))
            } else {
                let interval: TimeInterval = (isRemote && elapsed >= 1.0) ? 0.02 : 0.005
                control.asyncAfter(deadline: .now() + interval) { [weak self] in
                    guard self != nil else { return }; poll()
                }
            }
        }
        control.async { [weak self] in guard self != nil else { return }; poll() }
    }

    private func fallbackToSoftware(_ error: Error) -> Bool {
        guard decoderPreference == .automatic, let old = videoDecoder, old.stats.hardware,
              let demuxer, let index = tracks.video else { return false }
        let time = currentTime
        let deint = old.deinterlaceMode
        clock.pause(); old.stop(); demuxer.removeQueue(for: index)
        do {
            let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preferHardware: false, deinterlaceMode: deint)
            videoDecoder = decoder; presenter.attach(decoder.output); decoder.start()
            fallbackReason = String(describing: error)
            seek(to: time)
            return true
        } catch { return false }
    }

    private func fallbackFromSystemVideo(_ error: Error) -> Bool {
        guard let old = systemVideo, let demuxer, let index = tracks.video else { return false }
        let time = currentTime
        clock.pause(); old.stop(); systemVideo = nil; demuxer.removeQueue(for: index)
        do {
            let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preference: decoderPreference, deinterlaceMode: initialDeinterlaceMode)
            videoDecoder = decoder; presenter.attach(decoder.output); decoder.start()
            fallbackReason = "system video failed: \(error)"; videoRouteReason = "system-runtime-fallback-to-metal"
            seek(to: time); return true
        } catch { return false }
    }

    private func fail(_ error: Error) {
        seekGeneration += 1; isSeeking = false; clock.pause()
        releaseFailedHDMIOutput()
        setState(.failed(String(describing: error)))
    }

    private func releaseFailedHDMIOutput() {
        guard passthrough?.hdmiOutput != nil else { return }
        audioOutput?.detach()
        passthrough?.stop(); passthrough = nil
    }

    private func handleAudioOutputFailure(_ error: Error) {
        if passthrough != nil {
            fallbackReason = String(describing: passthrough?.failure ?? error)
            if passthrough?.hdmiOutput != nil { hdmiTrueHDRejected = true }
            else { compressedAudioRejected = true }
            reconfigureAudio()
        } else { fail(error) }
    }

    /// Called by the presentation surface each vsync (or by headless loops). Handles end of stream.
    private var dropWindow: (start: Date, drops: Int) = (Date(), 0)
    private var skipUntil: Date?

    /// Adaptive rebuffer hysteresis (Infuse-style): scales resume buffer target up when repeated
    /// stalls occur within a short window, bounded safely below the demuxer queue ceiling.
    public static func adaptiveResumeSeconds(base: Double, recentRebuffers: Int, maxDemuxBufferSeconds: Double) -> Double {
        let clampedBase = max(0.25, base)
        let cap = max(clampedBase, maxDemuxBufferSeconds * 0.65)
        let factor: Double
        switch recentRebuffers {
        case ...1: factor = 1.0
        case 2: factor = 1.8
        default: factor = 2.8
        }
        return min(cap, clampedBase * factor)
    }

    public var currentBufferResumeSeconds: Double {
        serialized {
            let maxBuf = demuxer?.maxBufferSeconds ?? 12.0
            let now = Date()
            let activeRecent = recentRebufferTimestamps.filter { now.timeIntervalSince($0) <= 90 }
            return Self.adaptiveResumeSeconds(base: bufferResumeSeconds, recentRebuffers: activeRecent.count, maxDemuxBufferSeconds: maxBuf)
        }
    }

    /// Network underrun handling: pause the clock while queues refill (Infuse shows 缓冲中).
    private func checkBuffering() {
        guard let d = demuxer else { return }
        let now = Date()
        let isRemote = isRemoteNetworkSource(demuxer: d)
        if state == .playing && !d.reachedEOF {
            // Brief grace window right after preroll handoff avoids false-positive rebuffer ticks.
            if let handedOff = lastPrerollCompletedAt, now.timeIntervalSince(handedOff) < 0.25 {
                return
            }
            if let lastStall = lastRebufferAt, now.timeIntervalSince(lastStall) >= 90, !recentRebufferTimestamps.isEmpty {
                recentRebufferTimestamps.removeAll(keepingCapacity: true)
            }
            let demuxBuffered = d.bufferedSeconds
            let videoStarved = systemVideo.map { $0.bufferedAhead < 0.05 && !$0.reachedEOF }
                ?? (videoDecoder.map { $0.output.count == 0 && demuxBuffered < 0.1 } ?? false)
            let audioStarved = audioOutput.map { $0.bufferedAhead < 0.05 && !(audioOutput?.reachedEOF ?? false) } ?? false
                && (audioDecoder?.output.count ?? passthrough?.output.count ?? 0) == 0
                && (!isRemote || demuxBuffered < 0.1)
            if videoStarved || audioStarved {
                clock.pause()
                bufferReloads += 1
                lastRebufferAt = now
                recentRebufferTimestamps.append(now)
                recentRebufferTimestamps.removeAll { now.timeIntervalSince($0) > 90 }
                setState(.buffering)
            }
        } else if state == .buffering && wantsPlay && !isSeeking {
            let activeRecent = recentRebufferTimestamps.filter { now.timeIntervalSince($0) <= 90 }
            let target = isRemote
                ? Self.adaptiveResumeSeconds(
                    base: bufferResumeSeconds,
                    recentRebuffers: activeRecent.count,
                    maxDemuxBufferSeconds: d.maxBufferSeconds
                )
                : min(bufferResumeSeconds, 0.5)
            let resumeBuffered = isRemote ? d.minAVBufferedSeconds : d.bufferedSeconds
            let demuxReady = resumeBuffered >= target || d.reachedEOF
            let videoOutputReady = systemVideo != nil || videoDecoder == nil || (videoDecoder?.output.count ?? 0) > 0 || d.reachedEOF
            if demuxReady && videoOutputReady {
                clock.resume()
                setState(.playing)
            }
        }
    }
    public var bufferResumeSeconds: Double = 2.5
    private var isSeeking = false

    public func tick() { serialized { _tick() } }

    /// Non-blocking tick scheduling for main-thread display links (`CADisplayLink`), coalescing at most one pending run.
    public func scheduleTick() {
        stateLock.lock()
        if tickScheduled {
            stateLock.unlock()
            return
        }
        tickScheduled = true
        stateLock.unlock()
        control.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            self.tickScheduled = false
            self.stateLock.unlock()
            self._tick()
        }
    }

    private func _tick() {
        if let error = systemVideo?.failure { if !fallbackFromSystemVideo(error) { fail(error) }; return }
        if let error = demuxer?.failure ?? audioDecoder?.failure { fail(error); return }
        if let error = videoDecoder?.failure {
            if !fallbackToSoftware(error) { fail(error) }; return
        }
        if let error = audioOutput?.failure {
            handleAudioOutputFailure(error)
            return
        }
        checkBuffering()
        discMenu?.updatePresentationPTS(clock.time)
        guard state == .playing else { return }
        // adaptive frame skipping when a software decoder can't keep up
        if let vd = videoDecoder, !vd.stats.hardware {
            if Date().timeIntervalSince(dropWindow.start) > 1 {
                let recent = presenter.dropped - dropWindow.drops
                dropWindow = (Date(), presenter.dropped)
                if recent > 4 { vd.skipNonReference = true; skipUntil = Date().addingTimeInterval(3) }
                else if let u = skipUntil, Date() > u { vd.skipNonReference = false; skipUntil = nil }
            }
        }
        let vEnd = systemVideo.map { $0.reachedEOF && clock.time >= $0.enqueuedUntil - 0.02 } ?? (videoDecoder == nil || presenter.reachedEOF)
        let aEnd = (audioDecoder == nil && passthrough == nil) || ((audioOutput?.reachedEOF ?? true) && clock.time >= (audioOutput?.enqueuedUntil ?? 0) - 0.02)
        if vEnd && aEnd && demuxer?.reachedEOF == true {
            clock.pause()
            if let menu = discMenu {
                menu.onPlaybackEnded()
                if menu.hasPendingProgramSwitch {
                    setState(.buffering)
                    return
                }
            }
            setState(.ended); onEnded?()
        }
    }

    // MARK: tracks

    /// Called by a display host on attachment/removal or a verified capability change; creates no UI.
    public func updateVideoOutput(_ capabilities: VideoOutputCapabilities) {
        serialized {
            hostVideoOutput = capabilities
            guard capabilities != videoOutputCapabilities else { return }
            videoOutputCapabilities = capabilities; reconsiderVideoRoute()
        }
    }

    public func setRenderSettings(_ settings: RenderSettings) {
        serialized {
            renderSettings = settings
            videoDecoder?.dolbyVisionFELEnabled = settings.dolbyVisionFEL
            reconsiderVideoRoute()
        }
    }

    public func setPostProcessActive(_ active: Bool) {
        serialized {
            guard postProcessActive != active else { return }
            postProcessActive = active
            reconsiderVideoRoute()
        }
    }

    public func setSDRColorCompositionActive(_ active: Bool) {
        serialized {
            guard sdrColorCompositionActive != active else { return }
            sdrColorCompositionActive = active
            reconsiderVideoRoute()
        }
    }

    public func setClosedCaptions(_ selection: ClosedCaptionSelection) {
        serialized {
            guard captionSelection != selection else { return }
            captionSelection = selection
            demuxer?.captionPrerollEnabled = (selection != .off)
            videoDecoder?.setClosedCaptions(selection)
            let before = seekGeneration
            reconsiderVideoRoute()
            if selection != .off, seekGeneration == before, videoDecoder != nil { seek(to: currentTime) }
        }
    }

    /// Called from the presentation surface, once per display tick. The decoder feeds the
    /// caption timeline separately, so captions on skipped video frames are still observed.
    func updateClosedCaptionOverlay(at time: Double, widescreen: Bool) {
        let presentation = videoDecoder?.captionPresentation(at: time) ?? .empty
        let flashVisible = presentation.hasFlashing ? (Int(floor(max(0, time) * 2.0)) % 2 == 0) : true
        guard presentation != lastCaptionPresentation || widescreen != lastCaptionWidescreen || flashVisible != lastCaptionFlashVisible else { return }
        lastCaptionPresentation = presentation
        lastCaptionWidescreen = widescreen
        lastCaptionFlashVisible = flashVisible
        if case .digital = presentation { closedCaptions.honorsEncodedPosition = true }
        else { closedCaptions.honorsEncodedPosition = false }
        if closedCaptions.track == nil {
            guard presentation != .empty else { return }
            closedCaptions.track = SubtitleTrack(assScriptData: Data(Self.captionASSHeader.utf8), label: "CEA")
        }
        guard let track = closedCaptions.track else { return }
        track.ass.flushEvents()
        for event in CaptionASS.events(for: presentation, widescreen: widescreen, flashVisible: flashVisible) {
            // Each event represents the caption state until replaced, not an estimated subtitle duration.
            track.ass.addChunk(Data(event.utf8), startMs: 0, durationMs: Int64.max / 4)
        }
        closedCaptions.invalidatePreparedContent()
    }

    private static let captionASSHeader = """
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 1920
    PlayResY: 1080
    ScaledBorderAndShadow: yes

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Caption,Menlo,54,&H00FFFFFF,&H00FFFFFF,&H00000000,&H20000000,0,0,0,0,100,100,0,0,4,2,1,2,72,72,48,1
    Style: Caption708,Menlo,45,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text

    """

    private func resolveDiscAudioStreamIndex(_ raw: Int) -> Int? {
        guard raw >= 0, raw != 0xfff, let info = demuxer?.info, !info.audioStreams.isEmpty else { return nil }
        if discMenu is BlurayMenuSource {
            if raw >= 1, raw <= info.audioStreams.count {
                return info.audioStreams[raw - 1].index
            }
        } else if raw < info.audioStreams.count {
            return info.audioStreams[raw].index
        }
        if info.audioStreams.contains(where: { $0.index == raw }) {
            return raw
        }
        return nil
    }

    private func resolveDiscSubtitleStreamIndex(_ raw: Int) -> Int? {
        guard raw >= 0, raw != 0xfff, let info = demuxer?.info, !info.subtitleStreams.isEmpty else { return nil }
        if discMenu is BlurayMenuSource {
            if raw >= 1, raw <= info.subtitleStreams.count {
                return info.subtitleStreams[raw - 1].index
            }
        } else if raw < info.subtitleStreams.count {
            return info.subtitleStreams[raw].index
        }
        if info.subtitleStreams.contains(where: { $0.index == raw }) {
            return raw
        }
        return nil
    }

    private func handleDiscProgramChange(_ action: DiscNavigationAction, from menu: DiscMenuController) {
        guard let currentMenu = discMenu, currentMenu === menu else { return }
        switch action {
        case .selectAudio(let rawIndex, let generation):
            if generation < lastDiscProgramGeneration { return }
            if generation > lastDiscProgramGeneration {
                if var pending = pendingDiscTrackSelection, pending.generation == generation {
                    pending.audio = rawIndex
                    pendingDiscTrackSelection = pending
                } else if pendingDiscTrackSelection == nil || generation > pendingDiscTrackSelection!.generation {
                    pendingDiscTrackSelection = PendingDiscTrackSelection(generation: generation, audio: rawIndex, subtitle: nil)
                }
                return
            }
            if generation < menu.programGeneration { return }
            if let resolved = resolveDiscAudioStreamIndex(rawIndex) {
                _selectAudio(resolved)
            }
        case .selectSubtitle(let rawIndex, let generation):
            if generation < lastDiscProgramGeneration { return }
            if generation > lastDiscProgramGeneration {
                let subValue: Int? = (rawIndex == 0xfff) ? nil : rawIndex
                if var pending = pendingDiscTrackSelection, pending.generation == generation {
                    pending.subtitle = .some(subValue)
                    pendingDiscTrackSelection = pending
                } else if pendingDiscTrackSelection == nil || generation > pendingDiscTrackSelection!.generation {
                    pendingDiscTrackSelection = PendingDiscTrackSelection(generation: generation, audio: nil, subtitle: .some(subValue))
                }
                return
            }
            if generation < menu.programGeneration { return }
            guard let rawIndex, rawIndex != 0xfff else {
                _selectSubtitle(nil)
                return
            }
            if let resolved = resolveDiscSubtitleStreamIndex(rawIndex) {
                _selectSubtitle(.embedded(resolved))
            }
        case .programChanged(let generation), .jumpTitle(_, let generation):
            // Ignore stale or duplicate program-switch notifications, as well as events already superseded
            // by a newer generation staged on the disc menu controller.
            guard generation > lastDiscProgramGeneration else { return }
            if let menu = discMenu, generation < menu.programGeneration { return }
            lastDiscProgramGeneration = generation
            if let menu = discMenu as? (any DiscMenuController & ByteSource) {
                rebuildForDiscProgramSwitch(menu: menu)
                return
            }
            // Fallback for non-ByteSource menu controllers
            let wasPlaying = wantsPlay
            clock.pause()
            seekGeneration += 1
            let gen = seekGeneration
            audioOutput?.flush(serial: gen)
            passthrough?.setSeekTarget(0, minSerial: gen)
            systemVideo?.setSeekTarget(0)
            videoDecoder?.setSeekTarget(0, minSerial: gen)
            audioDecoder?.setSeekTarget(0, minSerial: gen)
            demuxer?.seek(to: 0)
            clock.setTime(0, running: false)
            if wasPlaying {
                prerollThenStart(at: 0, generation: gen)
            }
        }
    }

    private func rebuildForDiscProgramSwitch(menu: any DiscMenuController & ByteSource) {
        let wasPlaying = wantsPlay
        let req = lastOpenRequest
        audioRecoveryEpoch += 1; audioRecoveryWork?.cancel(); audioRecoveryWork = nil; audioNeedsReconfiguration = false
        seekGeneration += 1
        let gen = seekGeneration
        isSeeking = false; bufferReloads = 0
        recentRebufferTimestamps.removeAll(); lastPrerollCompletedAt = nil; lastRebufferAt = nil
        audioDemuxer?.stop(); audioDemuxer = nil; externalAudioURL = nil
        subtitles.track?.close(); subtitles.track = nil; subtitleSource = nil
        secondarySubtitles.track?.close(); secondarySubtitles.track = nil; secondarySubtitleSource = nil
        targetSubtitleSource = nil; targetSecondarySubtitleSource = nil
        subtitleSelectionGeneration &+= 1
        secondarySubtitleSelectionGeneration &+= 1
        audioOutput?.detach()
        systemVideo?.stop(); systemVideo = nil
        demuxer?.stop()
        videoDecoder?.stop(); audioDecoder?.stop(); passthrough?.stop(); passthrough = nil
        clock.pause(); audioOutput?.flush(serial: 0)
        presenter.attach(nil); presenter.reset()
        // Release every owner of the old Demuxer so its AVIO is fully closed before mutating activeSource.
        videoDecoder = nil; audioDecoder = nil; demuxer = nil; info = nil
        tracks = PlayerTracks()
        advanceRenderEpoch()
        setState(.buffering)

        // Prepare the retained disc menu source AFTER stopping and releasing the old demuxer so
        // cancellation is cleared, activeSource switches to the new PGC/Title/Menu, and offset resets to 0.
        menu.prepareForProgramSwitch()

        do {
            var opts = req?.options ?? OpenOptions()
            opts.source = menu
            opts.discInteractiveMenus = true
            if opts.formatHint == nil {
                if menu is BlurayMenuSource { opts.formatHint = "mpegts" }
                else if menu is DVDMenuSource { opts.formatHint = "mpeg" }
            }
            let d = try Demuxer(url: req?.url ?? "", options: opts)
            try startRebuiltDiscDemuxer(d, activeMenu: d.discMenu ?? menu, req: req, wasPlaying: wasPlaying, generation: gen)
        } catch {
            // If probing or rebuilding the switched interactive program fails, fall back to standard
            // non-menu main-feature playback (DVDSource / BluraySource) instead of getting stuck in .failed.
            audioOutput?.detach()
            systemVideo?.stop(); systemVideo = nil
            demuxer?.stop()
            videoDecoder?.stop(); audioDecoder?.stop(); passthrough?.stop(); passthrough = nil
            presenter.attach(nil); presenter.reset()
            videoDecoder = nil; audioDecoder = nil; demuxer = nil; info = nil
            tracks = PlayerTracks()
            menu.cancel()
            pendingDiscTrackSelection = nil
            stateLock.lock(); _discMenu?.onProgramChange = nil; _discMenu = nil; stateLock.unlock()
            fallbackReason = "disc-menu-switch-fallback: \(error)"
            guard let req, !req.url.isEmpty else {
                fail(error)
                return
            }
            do {
                var fallbackOpts = req.options
                fallbackOpts.source = nil
                fallbackOpts.discInteractiveMenus = false
                fallbackOpts.formatHint = nil
                let fallbackDemuxer = try Demuxer(url: req.url, options: fallbackOpts)
                try startRebuiltDiscDemuxer(fallbackDemuxer, activeMenu: nil, req: req, wasPlaying: wasPlaying, generation: gen)
            } catch let fallbackError {
                fail(fallbackError)
            }
        }
    }

    private func startRebuiltDiscDemuxer(
        _ d: Demuxer,
        activeMenu: DiscMenuController?,
        req: OpenRequest?,
        wasPlaying: Bool,
        generation gen: Int
    ) throws {
        demuxer = d; info = d.info
        d.captionPrerollEnabled = (captionSelection != .off)
        d.onSeekCaptionPreroll = { [weak self] items, serial in
            self?.videoDecoder?.ingestCaptionPreroll(items, serial: serial)
        }
        stateLock.lock(); _discMenu = activeMenu; stateLock.unlock()
        activeMenu?.onProgramChange = { [weak self, weak activeMenu] action in
            self?.control.async { [weak self, weak activeMenu] in
                guard let self, let activeMenu else { return }
                self.handleDiscProgramChange(action, from: activeMenu)
            }
        }
        let ctx = d.ctx!
        let v = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        var a = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, v >= 0 ? v : -1, nil, 0)
        if let langs = req?.preferredAudioLanguages,
           let lang = preferredAudio(d.info, langs) { a = Int32(lang) }
        var appliedPendingTrackSelection: PendingDiscTrackSelection?
        if let pending = pendingDiscTrackSelection {
            if pending.generation == lastDiscProgramGeneration {
                appliedPendingTrackSelection = pending
                pendingDiscTrackSelection = nil
            } else if pending.generation < lastDiscProgramGeneration {
                pendingDiscTrackSelection = nil
            }
        }
        if let rawAudio = appliedPendingTrackSelection?.audio,
           let resolvedAudio = resolveDiscAudioStreamIndex(rawAudio) {
            a = Int32(resolvedAudio)
        }
        if v >= 0, !(d.info.streams[Int(v)].isAttachedPic) {
            tracks.video = Int(v)
            let st = d.info.streams[Int(v)]
            let route = PlaybackPolicy.video(preference: renderPreference, codec: st.codec, color: st.color,
                output: videoOutputCapabilities, hardwareAllowed: decoderPreference != .software,
                needsComposition: activeMenu != nil || requiresComposition || postProcessActive || captionSelection != .off || (sdrColorCompositionActive && !st.color.isHDR) || renderSettings.requiresMetalComposition(streamStereo3D: st.stereo3D) || renderSettings.requiresMetalForDolbyVision(st.color.dolbyVision),
                interlaced: st.isInterlaced,
                rotation: st.clockwiseRotation, dolbyVisionEnabled: renderSettings.dolbyVisionEnabled, hdrEnabled: renderSettings.hdrEnabled)
            videoRouteReason = route.reason
            if route.path == .system {
                do { systemVideo = try SystemVideoRenderer(demuxer: d, streamIndex: Int(v), clock: clock) }
                catch {
                    fallbackReason = "system video initialization rejected: \(error)"
                    videoRouteReason = "system-rejected-use-metal"
                }
            }
            if systemVideo == nil {
                let vd = try VideoDecoder(demuxer: d, streamIndex: Int(v), preferHardware: req?.hardwareDecoding ?? true, preference: decoderPreference, deinterlaceMode: initialDeinterlaceMode)
                vd.dolbyVisionFELEnabled = renderSettings.dolbyVisionFEL
                videoDecoder = vd; presenter.attach(vd.output)
            }
        }
        if a >= 0 { try startAudio(Int(a)) }
        if let v = tracks.video {
            let st = d.info.streams[v]
            let rot = st.clockwiseRotation
            let sz = (rot == 90 || rot == 270)
                ? CGSize(width: st.height, height: st.width)
                : CGSize(width: st.width, height: st.height)
            subtitles.storageSize = sz
            secondarySubtitles.storageSize = sz
            danmakuOverlay.storageSize = CGSize(width: 1920, height: 1080)
        }
        if let pendingSub = appliedPendingTrackSelection?.subtitle {
            if let rawSub = pendingSub, let resolvedSub = resolveDiscSubtitleStreamIndex(rawSub) {
                _selectSubtitle(.embedded(resolvedSub))
            } else {
                _selectSubtitle(nil)
            }
        }
        clock.setTime(0, running: false)
        wantsPlay = wasPlaying
        videoDecoder?.start(); systemVideo?.start()
        audioDecoder?.start(); passthrough?.start()
        d.start()
        prerollThenStart(at: 0, generation: gen)
    }

    private func reconsiderVideoRoute() {
        guard let demuxer, let index = tracks.video else { return }
        let st = demuxer.info.streams[index]
        let route = PlaybackPolicy.video(preference: renderPreference, codec: st.codec, color: st.color,
            output: videoOutputCapabilities, hardwareAllowed: decoderPreference != .software,
            needsComposition: requiresComposition || postProcessActive || captionSelection != .off || (sdrColorCompositionActive && !st.color.isHDR) || discMenu != nil || renderSettings.requiresMetalComposition(streamStereo3D: st.stereo3D) || renderSettings.requiresMetalForDolbyVision(st.color.dolbyVision),
            interlaced: st.isInterlaced,
            rotation: st.clockwiseRotation, dolbyVisionEnabled: renderSettings.dolbyVisionEnabled, hdrEnabled: renderSettings.hdrEnabled)
        guard (route.path == .system) != (systemVideo != nil) else { return }
        let position = currentTime; clock.pause()
        let deint = videoDecoder?.deinterlaceMode ?? initialDeinterlaceMode
        systemVideo?.stop(); systemVideo = nil; videoDecoder?.stop(); videoDecoder = nil
        presenter.attach(nil); demuxer.removeQueue(for: index)
        videoRouteReason = route.reason
        if route.path == .system {
            do { systemVideo = try SystemVideoRenderer(demuxer: demuxer, streamIndex: index, clock: clock) }
            catch { fallbackReason = "system video initialization rejected: \(error)"; videoRouteReason = "system-rejected-use-metal" }
        }
        do {
            if let systemVideo { systemVideo.start() }
            else {
                let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preference: decoderPreference, deinterlaceMode: deint)
                decoder.dolbyVisionFELEnabled = renderSettings.dolbyVisionFEL
                videoDecoder = decoder; presenter.attach(decoder.output); decoder.start()
            }
            seek(to: position)
        } catch { fail(error) }
    }

    private func reconfigureAudio() {
        if let url = externalAudioURL {
            do { try _selectExternalAudio(url: url) } catch { fail(error) }
        } else { _selectAudio(tracks.audio, force: true) }
    }

    public func setAudioOutputMode(_ mode: AudioOutputMode) { serialized {
        guard mode != audioOutputMode else { return }
        audioOutputMode = mode
        if tracks.audio != nil { reconfigureAudio() }
    } }

    public func setHDMITrueHDPassthrough(_ enabled: Bool) { serialized {
        guard hdmiTrueHDEnabled != enabled else { return }
        hdmiTrueHDEnabled = enabled
        guard let i = tracks.audio, let source = audioDemuxer ?? demuxer else { return }
        let par = source.stream(i).pointee.codecpar.pointee
        guard HDMICompressedCodec(codec: par.codec_id, profile: par.profile) != nil else { return }
        hdmiTrueHDRejected = false
        reconfigureAudio()
    } }

    public func setDolbyAtmosEnabled(_ enabled: Bool) { serialized {
        guard dolbyAtmosEnabled != enabled else { return }
        dolbyAtmosEnabled = enabled
        guard let i = tracks.audio, let source = audioDemuxer ?? demuxer else { return }
        let par = source.stream(i).pointee.codecpar.pointee
        if par.profile == AV_PROFILE_EAC3_DDP_ATMOS || par.profile == AV_PROFILE_TRUEHD_ATMOS {
            reconfigureAudio()
        }
    } }

    public func setSpatialAudioMode(_ mode: SpatialAudioMode) { serialized {
        guard spatialAudioMode != mode else { return }
        spatialAudioMode = mode
        audioOutput?.spatialAudioMode = mode
        if let idx = tracks.audio, let d = audioDemuxer ?? demuxer, passthrough == nil {
            let srcCh = Int(d.stream(idx).pointee.codecpar.pointee.ch_layout.nb_channels)
            if srcCh > 2 && audioOutputMode == .automatic {
                reconfigureAudio()
            }
        }
    } }

    public var spatialAudioCapabilities: SpatialAudioDeviceCapabilities {
        serialized { SpatialAudioDeviceCapabilities.current(deviceUID: audioOutputDeviceUID) }
    }

    public var currentAudioSampleRate: Int? {
        serialized {
            guard let idx = tracks.audio else { return nil }
            return (audioDemuxer?.info ?? info)?.streams[safe: idx]?.sampleRate
        }
    }

    public func setAudioOutputDeviceUID(_ uid: String?) {
        let normalized = (uid?.isEmpty == true) ? nil : uid
        serialized {
            guard normalized != audioOutputDeviceUID else { return }
            audioOutputDeviceUID = normalized
            compressedAudioRejected = false
            hdmiTrueHDRejected = false
            audioRecoveryEpoch += 1
            audioRecoveryWork?.cancel()
            audioRecoveryWork = nil
            audioNeedsReconfiguration = false
            audioCapabilities = .current(deviceUID: normalized)
            checkAndApplyAudioDeviceFallbackLocked()
            if tracks.audio != nil {
                reconfigureAudio()
            } else {
                audioOutput?.outputDeviceUID = audioOutputDeviceUID
            }
        }
    }

    private func checkAndApplyAudioDeviceFallbackLocked() {
        guard let requested = audioOutputDeviceUID else { return }
        if audioCapabilities.deviceUID != requested {
            let fallbackName = audioCapabilities.deviceName
            audioOutputDeviceUID = nil
            audioOutput?.outputDeviceUID = nil
            compressedAudioRejected = false
            let cb = onAudioDeviceFallback
            DispatchQueue.main.async { cb?(requested, fallbackName) }
        }
    }

    public func setPreserveAudioPitch(_ enabled: Bool) { serialized {
        preserveAudioPitch = enabled
        audioOutput?.preservePitch = enabled
    } }

    /// Called only on control. Coalesces the CoreAudio and AVFoundation notifications for the same route event.
    private func scheduleAudioRecovery(output: AudioOutput, generation: Int?, reason: String, reconfigure: Bool) {
        audioRecoveryWork?.cancel(); audioNeedsReconfiguration = audioNeedsReconfiguration || reconfigure
        let epoch = audioRecoveryEpoch
        let work = DispatchWorkItem { [weak self, weak output] in
            guard let self, let output, self.audioRecoveryEpoch == epoch, self.audioOutput === output,
                  self.tracks.audio != nil else { return }
            let rebuild = self.audioNeedsReconfiguration
            self.audioNeedsReconfiguration = false; self.audioRecoveryWork = nil
            if let generation, !rebuild, output.diagnostics.generation != generation { return }
            let now = ProcessInfo.processInfo.systemUptime
            if now - self.audioRecoveryWindow.start > 10 { self.audioRecoveryWindow = (now, 0) }
            self.audioRecoveryWindow.count += 1
            guard self.audioRecoveryWindow.count <= 3 else {
                self.fail(FFError(code: -1, context: "audio output repeatedly reset: \(reason)")); return
            }
            let prevUID = self.audioCapabilities.deviceUID
            self.audioCapabilities = .current(deviceUID: self.audioOutputDeviceUID)
            self.checkAndApplyAudioDeviceFallbackLocked()
            let deviceChanged = prevUID != self.audioCapabilities.deviceUID
            if rebuild {
                self.compressedAudioRejected = false
                if deviceChanged { self.hdmiTrueHDRejected = false }
                self.reconfigureAudio()
            } else {
                self.seek(to: self.currentTime)
            }
        }
        audioRecoveryWork = work
        control.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    public func selectAudio(_ index: Int?) { serialized { _selectAudio(index) } }

    private func _selectAudio(_ index: Int?, force: Bool = false) {
        guard let d = demuxer, force || index != tracks.audio || audioDemuxer != nil || (passthrough != nil && audioFilters.gain > 1) else { return }
        if let index, !d.info.audioStreams.contains(where: { $0.index == index }) { return }
        let t = currentTime
        audioOutput?.detach()
        audioDecoder?.stop(); passthrough?.stop(); passthrough = nil
        if let ad = audioDemuxer { ad.stop(); audioDemuxer = nil; externalAudioURL = nil }
        else if let old = tracks.audio { d.removeQueue(for: old) }
        audioDecoder = nil; tracks.audio = nil
        if let index {
            do { try startAudio(index); audioDecoder?.start(); passthrough?.start() }
            catch { fail(error); return }
        }
        seek(to: t)   // refill all queues from the current position (seamless enough; Infuse does the same)
    }

    /// Plays audio from an external file (same timeline) instead of an embedded track.
    public func selectExternalAudio(url: String) throws { try serialized { try _selectExternalAudio(url: url) } }

    private func _selectExternalAudio(url: String) throws {
        guard demuxer != nil else { return }
        let t = currentTime
        let ext = try Demuxer(url: url)
        guard let a = ext.info.audioStreams.first else { throw FFError(code: -1, context: "no audio in \(url)") }
        audioOutput?.detach(); audioDecoder?.stop(); passthrough?.stop(); passthrough = nil
        if let ad = audioDemuxer { ad.stop() } else if let old = tracks.audio { demuxer?.removeQueue(for: old) }
        audioDecoder = nil; tracks.audio = nil
        audioDemuxer = ext; externalAudioURL = url
        try startAudio(a.index, from: ext)
        audioDecoder?.start(); passthrough?.start()
        ext.start()
        seek(to: t)
    }

    /// Selects a subtitle (embedded stream or external file) or turns subtitles off.
    public func selectSubtitle(_ src: SubtitleSource?) { serialized { _selectSubtitle(src) } }

    /// Prepares the subtitle track off the caller thread (decoding external file / opening codec / fonts)
    /// and atomically attaches it without seeking video/audio or interrupting playback.
    /// `completion` receives `(applied, finalSource, errorMessage)`; `applied == false` means superseded by a newer request.
    public func selectSubtitleAsync(_ src: SubtitleSource?, completion: (@Sendable (Bool, SubtitleSource?, String?) -> Void)? = nil) {
        let context: (demuxer: Demuxer?, style: SubtitleStyle, generation: UInt64, alreadySelected: Bool, current: SubtitleSource?) = serialized {
            subtitleSelectionGeneration &+= 1
            let gen = subtitleSelectionGeneration
            targetSubtitleSource = src
            if let src, src == secondarySubtitleSource || src == targetSecondarySubtitleSource {
                _selectSecondarySubtitle(nil)
            }
            if src == subtitleSource {
                return (nil, subtitles.style, gen, true, subtitleSource)
            }
            guard src != nil else {
                lastSubtitleError = nil
                try? attachSubtitle(nil)
                return (nil, subtitles.style, gen, true, nil)
            }
            return (demuxer, subtitles.style, gen, false, subtitleSource)
        }
        if context.alreadySelected {
            completion?(true, context.current, nil)
            return
        }
        guard let d = context.demuxer, let src else {
            completion?(true, nil, nil)
            return
        }
        let gen = context.generation
        let style = context.style
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let prepared: Result<SubtitleTrack, Error>
            do {
                let track: SubtitleTrack
                switch src {
                case .embedded(let i):
                    track = try SubtitleTrack(demuxer: d, streamIndex: i, attachImmediately: false)
                case .external(let url):
                    track = try SubtitleTrack(externalURL: url, videoURL: d.url)
                }
                track.ass.setStyle(style)
                prepared = .success(track)
            } catch {
                prepared = .failure(error)
            }
            guard let self else {
                if case .success(let track) = prepared { track.close() }
                return
            }
            let outcome: (Bool, SubtitleSource?, String?) = self.serialized {
                guard self.demuxer === d, self.subtitleSelectionGeneration == gen else {
                    if case .success(let track) = prepared { track.close() }
                    return (false, nil, nil)
                }
                switch prepared {
                case .success(let track):
                    if src == self.secondarySubtitleSource || src == self.targetSecondarySubtitleSource {
                        self._selectSecondarySubtitle(nil)
                    }
                    self.lastSubtitleError = nil
                    self.subtitles.track?.close()
                    self.subtitles.track = nil
                    if case .embedded(let i) = src {
                        track.attach(to: d, streamIndex: i)
                        self.tracks.subtitle = i
                    } else {
                        self.tracks.subtitle = nil
                    }
                    track.ass.setStyle(self.subtitles.style)
                    self.subtitles.track = track
                    self.subtitleSource = src
                    return (true, src, nil)
                case .failure(let error):
                    let message = "\(error)"
                    self.lastSubtitleError = message
                    self.targetSubtitleSource = self.subtitleSource
                    if let fallbackPrimary = self.subtitleSource,
                       fallbackPrimary == self.secondarySubtitleSource || fallbackPrimary == self.targetSecondarySubtitleSource {
                        self._selectSecondarySubtitle(nil)
                    }
                    fputs("[FuseCore] subtitle attach failed: \(error)\n", stderr)
                    return (true, self.subtitleSource, message)
                }
            }
            completion?(outcome.0, outcome.1, outcome.2)
        }
    }

    private func _selectSubtitle(_ src: SubtitleSource?) {
        subtitleSelectionGeneration &+= 1
        targetSubtitleSource = src
        if let src, src == secondarySubtitleSource || src == targetSecondarySubtitleSource {
            _selectSecondarySubtitle(nil)
        }
        guard src != subtitleSource else { return }
        lastSubtitleError = nil
        do { try attachSubtitle(src) }
        catch {
            lastSubtitleError = "\(error)"
            targetSubtitleSource = subtitleSource
            if let fallbackPrimary = subtitleSource,
               fallbackPrimary == secondarySubtitleSource || fallbackPrimary == targetSecondarySubtitleSource {
                _selectSecondarySubtitle(nil)
            }
            fputs("[FuseCore] subtitle attach failed: \(error)\n", stderr)
        }
    }

    public func selectSecondarySubtitle(_ src: SubtitleSource?) { serialized { _selectSecondarySubtitle(src) } }

    public func selectSecondarySubtitleAsync(_ src: SubtitleSource?, completion: (@Sendable (Bool, SubtitleSource?, String?) -> Void)? = nil) {
        let context: (demuxer: Demuxer?, style: SubtitleStyle, generation: UInt64, immediate: (applied: Bool, current: SubtitleSource?)?) = serialized {
            if let src, src == targetSubtitleSource {
                return (nil, secondarySubtitles.style, secondarySubtitleSelectionGeneration, (false, secondarySubtitleSource))
            }
            secondarySubtitleSelectionGeneration &+= 1
            let gen = secondarySubtitleSelectionGeneration
            targetSecondarySubtitleSource = src
            if src == secondarySubtitleSource {
                return (nil, secondarySubtitles.style, gen, (true, secondarySubtitleSource))
            }
            guard src != nil else {
                lastSecondarySubtitleError = nil
                try? attachSecondarySubtitle(nil)
                return (nil, secondarySubtitles.style, gen, (true, nil))
            }
            return (demuxer, secondarySubtitles.style, gen, nil)
        }
        if let immediate = context.immediate {
            completion?(immediate.applied, immediate.current, nil)
            return
        }
        guard let d = context.demuxer, let src else {
            completion?(true, nil, nil)
            return
        }
        let gen = context.generation
        let style = context.style
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let prepared: Result<SubtitleTrack, Error>
            do {
                let track: SubtitleTrack
                switch src {
                case .embedded(let i):
                    track = try SubtitleTrack(demuxer: d, streamIndex: i, attachImmediately: false)
                case .external(let url):
                    track = try SubtitleTrack(externalURL: url, videoURL: d.url)
                }
                track.ass.setStyle(style)
                prepared = .success(track)
            } catch {
                prepared = .failure(error)
            }
            guard let self else {
                if case .success(let track) = prepared { track.close() }
                return
            }
            let outcome: (Bool, SubtitleSource?, String?) = self.serialized {
                guard self.demuxer === d, self.secondarySubtitleSelectionGeneration == gen,
                      src != self.targetSubtitleSource else {
                    if case .success(let track) = prepared { track.close() }
                    return (false, nil, nil)
                }
                switch prepared {
                case .success(let track):
                    self.lastSecondarySubtitleError = nil
                    self.secondarySubtitles.track?.close()
                    self.secondarySubtitles.track = nil
                    if case .embedded(let i) = src {
                        track.attach(to: d, streamIndex: i)
                        self.tracks.secondarySubtitle = i
                    } else {
                        self.tracks.secondarySubtitle = nil
                    }
                    track.ass.setStyle(self.secondarySubtitles.style)
                    self.secondarySubtitles.track = track
                    self.secondarySubtitleSource = src
                    return (true, src, nil)
                case .failure(let error):
                    let message = "\(error)"
                    self.lastSecondarySubtitleError = message
                    self.targetSecondarySubtitleSource = self.secondarySubtitleSource
                    fputs("[FuseCore] secondary subtitle attach failed: \(error)\n", stderr)
                    return (true, self.secondarySubtitleSource, message)
                }
            }
            completion?(outcome.0, outcome.1, outcome.2)
        }
    }

    private func _selectSecondarySubtitle(_ src: SubtitleSource?) {
        if let src, src == targetSubtitleSource { return }
        secondarySubtitleSelectionGeneration &+= 1
        targetSecondarySubtitleSource = src
        guard src != secondarySubtitleSource else { return }
        lastSecondarySubtitleError = nil
        do { try attachSecondarySubtitle(src) }
        catch {
            lastSecondarySubtitleError = "\(error)"
            targetSecondarySubtitleSource = secondarySubtitleSource
            fputs("[FuseCore] secondary subtitle attach failed: \(error)\n", stderr)
        }
    }

    /// Decodes the replacement before disturbing the existing selection.
    public func setExternalSubtitleEncoding(_ encoding: SubtitleTextEncoding, secondary: Bool = false) throws {
        try serialized {
            let source = secondary ? secondarySubtitleSource : subtitleSource
            guard case .external(let path)? = source else {
                throw FFError(code: -1, context: "没有选中的外挂字幕")
            }
            let track = try SubtitleTrack(externalURL: path, encoding: encoding, videoURL: demuxer?.url)
            let overlay = secondary ? secondarySubtitles : subtitles
            overlay.track?.close()
            overlay.track = track
            if secondary { lastSecondarySubtitleError = nil } else { lastSubtitleError = nil }
        }
    }

    public func loadDanmaku(url: URL, settings: DanmakuSettings? = nil) throws {
        let data = try Data(contentsOf: url)
        let items = try DanmakuParser.parseXML(data: data)
        serialized {
            if let settings { danmakuSettings = settings }
            danmakuItems = items
            danmakuPath = url.path
            danmakuOverlay.storageSize = CGSize(width: 1920, height: 1080)
            let assData = DanmakuParser.generateASS(items: items, settings: danmakuSettings)
            danmakuOverlay.track?.close()
            danmakuOverlay.track = SubtitleTrack(assScriptData: assData, label: url.lastPathComponent)
        }
    }

    public func reloadDanmaku(settings: DanmakuSettings) {
        serialized {
            danmakuSettings = settings
            guard let path = danmakuPath, !danmakuItems.isEmpty else { return }
            let assData = DanmakuParser.generateASS(items: danmakuItems, settings: settings)
            danmakuOverlay.track?.close()
            danmakuOverlay.track = SubtitleTrack(assScriptData: assData, label: URL(fileURLWithPath: path).lastPathComponent)
        }
    }

    public func clearDanmaku() {
        serialized {
            danmakuOverlay.track?.close()
            danmakuOverlay.track = nil
            danmakuPath = nil
            danmakuItems = []
        }
    }

    private func attachSubtitle(_ src: SubtitleSource?) throws {
        guard let d = demuxer else { return }
        subtitles.track?.close(); subtitles.track = nil; subtitleSource = nil; tracks.subtitle = nil
        guard let src else { return }
        let track: SubtitleTrack
        switch src {
        case .embedded(let i): track = try SubtitleTrack(demuxer: d, streamIndex: i); tracks.subtitle = i
        case .external(let url): track = try SubtitleTrack(externalURL: url, videoURL: d.url)
        }
        track.ass.setStyle(subtitles.style)
        subtitles.track = track; subtitleSource = src
    }

    private func attachSecondarySubtitle(_ src: SubtitleSource?) throws {
        guard let d = demuxer else { return }
        secondarySubtitles.track?.close(); secondarySubtitles.track = nil; secondarySubtitleSource = nil; tracks.secondarySubtitle = nil
        guard let src else { return }
        let track: SubtitleTrack
        switch src {
        case .embedded(let i): track = try SubtitleTrack(demuxer: d, streamIndex: i); tracks.secondarySubtitle = i
        case .external(let url): track = try SubtitleTrack(externalURL: url, videoURL: d.url)
        }
        track.ass.setStyle(secondarySubtitles.style)
        secondarySubtitles.track = track; secondarySubtitleSource = src
    }

    public func setAudioPCMTap(_ tap: (@Sendable (AudioFrame) -> Void)?) {
        serialized {
            storedAudioPCMTap = tap
            audioOutput?.pcmTap = tap
        }
    }

    public var isMuted: Bool { audioMuted }

    public func setMuted(_ muted: Bool) { serialized { _setMuted(muted) } }

    private func _setMuted(_ muted: Bool) {
        audioMuted = muted
        audioOutput?.muted = muted
        if muted && passthrough?.hdmiOutput != nil { reconfigureAudio() }
    }

    public func setVolume(_ v: Float) { serialized { _setVolume(v) } }

    private func _setVolume(_ v: Float) {
        let v = v.isFinite ? min(3, max(0, v)) : 1
        audioVolume = v
        // 0...3 : up to 1 uses renderer volume, above uses software gain (Infuse 300% boost)
        audioOutput?.volume = min(v, 1)
        audioFilters.gain = max(1, min(v, 3))
        if (v > 1 && passthrough != nil) || (v != 1 && passthrough?.hdmiOutput != nil) { reconfigureAudio() }
    }

    public func setAudioProcessing(_ settings: AudioProcessingSettings) {
        serialized {
            let oldSettings = audioFilters.settings
            var needsReconfigure = false
            if let idx = tracks.audio, let d = audioDemuxer ?? demuxer {
                let rg = AudioDecoder.parseReplayGain(stream: d.stream(idx), containerMeta: d.ctx?.pointee.metadata)
                let effectiveReplayGain = abs(rg.effectiveGainDB(for: settings.replayGainMode)) >= 0.05
                let par = d.stream(idx).pointee.codecpar.pointee
                let srcCh = Int(par.ch_layout.nb_channels)
                let oldTarget = PlaybackPolicy.targetPCMChannels(
                    sourceChannels: srcCh, maxChannels: maxAudioChannels, outputMode: audioOutputMode,
                    spatialAudioMode: spatialAudioMode, headphoneSurround: oldSettings.headphoneSurround, channelMixMode: oldSettings.channelMixMode
                )
                let newTarget = PlaybackPolicy.targetPCMChannels(
                    sourceChannels: srcCh, maxChannels: maxAudioChannels, outputMode: audioOutputMode,
                    spatialAudioMode: spatialAudioMode, headphoneSurround: settings.headphoneSurround, channelMixMode: settings.channelMixMode
                )
                let needsPCM = settings.requiresPCM || effectiveReplayGain
                needsReconfigure = (needsPCM && passthrough != nil)
                    || (oldTarget != newTarget && passthrough == nil)
                    || (!needsPCM && passthrough == nil && audioOutputMode == .automatic && audioPassthrough
                        && !compressedAudioRejected && clock.playbackRate == 1
                        && (PassthroughAudio.canPassthrough(codec: par.codec_id)
                            || (hdmiTrueHDEnabled && !hdmiTrueHDRejected && HDMICompressedCodec(codec: par.codec_id, profile: par.profile) != nil)))
            }
            if needsReconfigure {
                // Stop the live AudioDecoder before mutating shared audioFilters.settings so channel-downmix
                // filters are never applied mid-flight with a mismatched channel layout.
                audioOutput?.detach()
                audioDecoder?.stop(); audioDecoder = nil
                passthrough?.stop(); passthrough = nil
                audioFilters.settings = settings
                audioOutput?.headphoneSurroundMode = settings.headphoneSurround
                reconfigureAudio()
            } else {
                audioFilters.settings = settings
                audioOutput?.headphoneSurroundMode = settings.headphoneSurround
            }
        }
    }

    public func setAudioDelay(_ seconds: Double) { serialized { _setAudioDelay(seconds) } }

    private func _setAudioDelay(_ seconds: Double) {
        let offset = seconds.isFinite ? min(30, max(-35, seconds)) : 0
        guard abs(audioTimingOffset - offset) > 0.0001 else { return }
        audioTimingOffset = offset
        if passthrough?.hdmiOutput != nil {
            reconfigureAudio()
            return
        }
        if let audioOutput {
            audioOutput.delay = offset
            seek(to: currentTime)
        }
    }

    // MARK: stats

    public var stats: PlaybackStats { serialized { makeStats() } }
    private func makeStats() -> PlaybackStats {
        var s = PlaybackStats()
        guard let info else { return s }
        s.container = info.formatLongName
        s.demuxer = info.formatName
        s.containerBitrate = info.bitRate
        if let v = tracks.video, let st = info.streams[safe: v] {
            s.videoInfo = "\(st.codec.uppercased()) \(st.profile ?? "") \(st.width)×\(st.height) \(st.pixelFormat ?? "")"
            s.videoWidth = st.width
            s.videoHeight = st.height
            s.videoCodec = st.codec.uppercased()
            s.videoStreamBitrate = st.bitRate
            s.sourceFPS = st.frameRate
            let color = presenter.current?.color ?? st.color
            s.hdr = color.hdrLabel
            var colorParts: [String] = []
            if color.primaries != .unknown { colorParts.append(color.primaries.rawValue.uppercased()) }
            colorParts.append(color.transfer.rawValue.uppercased())
            if color.matrix != .unknown { colorParts.append(color.matrix.rawValue.uppercased()) }
            if color.bitDepth > 0 { colorParts.append("\(color.bitDepth)-bit") }
            s.colorInfo = colorParts.joined(separator: " / ")
            if systemVideo != nil { s.hdrOutputStatus = "original-metadata-submitted; display-output-unverified" }
            else if st.color.dolbyVision?.profile == 7 {
                if !renderSettings.dolbyVisionEnabled {
                    s.hdrOutputStatus = "Metal-DV-disabled"
                } else if lastFrameFELApplied && renderSettings.dolbyVisionFEL {
                    s.hdrOutputStatus = "Metal-DV-P7-FEL-reconstructed"
                } else {
                    s.hdrOutputStatus = "Metal-DV-P7-BL+RPU"
                }
            }
            else if st.color.dolbyVision != nil { s.hdrOutputStatus = renderSettings.hdrEnabled ? "Metal-DV-reconstruction-and-tone-mapping" : "Metal-DV-reconstruction-to-SDR" }
            else { s.hdrOutputStatus = st.color.isHDR && !renderSettings.hdrEnabled ? "Metal-HDR-to-SDR" : "Metal-color-managed" }
        }
        if let a = tracks.audio, let st = (audioDemuxer?.info ?? info).streams[safe: a] {
            s.audioInfo = "\(st.codec.uppercased()) \(st.channelLayout ?? "") \(st.sampleRate) Hz" + (passthrough != nil ? " passthrough" + (passthrough!.isAtmos ? " (Atmos)" : "") : "")
            s.audioCodec = st.codec.uppercased()
            s.audioStreamBitrate = st.bitRate
        }
        func subtitleLabel(_ src: SubtitleSource, visible: Bool) -> String {
            switch src {
            case .embedded(let i):
                if let st = info.streams[safe: i] {
                    return [st.language, st.title, st.codec.uppercased()].compactMap { $0 }.joined(separator: " · ") + (visible ? "" : "（隐藏）")
                }
                return "内嵌 #\(i)"
            case .external(let url):
                return "外挂 · \((url as NSString).lastPathComponent)" + (visible ? "" : "（隐藏）")
            }
        }
        var subParts: [String] = []
        if let primary = subtitleSource { subParts.append(subtitleLabel(primary, visible: subtitles.visible)) }
        if let secondary = secondarySubtitleSource { subParts.append("副：" + subtitleLabel(secondary, visible: secondarySubtitles.visible)) }
        s.subtitleInfo = subParts.joined(separator: " + ")
        if abs(subtitles.delay) >= 0.001 { s.subtitleInfo += String(format: " · 延迟 %+.2fs", subtitles.delay) }
        s.videoDecoder = systemVideo != nil ? "system sample-buffer decoder" : (videoDecoder?.stats.decoderName ?? "")
        s.renderPath = systemVideo != nil ? "AVSampleBufferDisplayLayer" : "Metal"
        s.hardwareDecoding = videoDecoder?.stats.hardware ?? false
        s.fallbackReason = fallbackReason
        s.videoRouteReason = videoRouteReason; s.audioRouteReason = audioRouteReason
        s.audioDevice = audioCapabilities.deviceName
        s.audioOutput = audioOutput?.diagnostics
        s.atmosStatus = passthrough?.hdmiOutput.map { out in
            out.codec == .dtsHD
                ? "dts-hd-hbr-carrier-\(out.carrierKind.rawValue); receiver-decode-unconfirmed"
                : "truehd-mat-carrier-negotiated; endpoint-unconfirmed"
        } ?? (passthrough?.isAtmos == true ? "eac3-joc-submitted; endpoint-unconfirmed" : "not-requested")
        s.droppedFrames = presenter.dropped
        s.presentedFrames = presenter.presented
        s.bufferedSeconds = demuxer?.bufferedSeconds ?? 0
        s.bufferReloads = bufferReloads
        s.volumePercent = Int((audioVolume * 100).rounded())
        s.isMuted = audioMuted
        s.loudnessNormalized = audioFilters.settings.normalize
        if let demuxer {
            let bufStats = demuxer.streamBufferStats(
                videoIndex: tracks.video,
                audioIndex: audioDemuxer == nil ? tracks.audio : nil
            )
            s.videoBufferedSeconds = bufStats.videoBufferedSeconds
            s.videoQueueBytes = bufStats.videoQueueBytes
            s.videoBytesConsumed = bufStats.videoDequeuedBytes
            s.demuxBytesRead = demuxer.totalBytesRead
            if let audioDemuxer {
                let audioStats = audioDemuxer.streamBufferStats(videoIndex: nil, audioIndex: tracks.audio)
                s.audioBufferedSeconds = audioStats.audioBufferedSeconds
                s.audioQueueBytes = audioStats.audioQueueBytes
                s.audioBytesConsumed = audioStats.audioDequeuedBytes
                s.demuxBytesRead += audioDemuxer.totalBytesRead
            } else {
                s.audioBufferedSeconds = bufStats.audioBufferedSeconds
                s.audioQueueBytes = bufStats.audioQueueBytes
                s.audioBytesConsumed = bufStats.audioDequeuedBytes
            }
        }
        if let input = demuxer?.input {
            let snap = input.snapshot
            s.cacheMemoryBytes = snap.memoryBytes
            s.cacheDiskBytes = snap.diskBytes
            s.cacheMemoryLimit = snap.memoryLimit
            s.cacheDiskLimit = snap.diskLimit
            s.cacheMode = snap.mode.rawValue
            s.cacheDiskHits = snap.diskHits
            s.cacheReFetches = snap.reFetches
            s.networkThroughput = snap.throughput
            s.cacheAhead = snap.bufferedAhead
            if let http = input.source as? HTTPSource {
                s.isNetworkSource = true
                s.networkBytes = snap.bytesFetched
                s.httpRequests = http.requestCount
                s.httpReconnects = http.reconnects
                s.httpRateLimits = http.rateLimitCount
            }
        }
        return s
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
