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
    public var hdr = "SDR"
    public var renderPath = "Metal"
    public var videoRouteReason = ""
    public var audioRouteReason = ""
    public var audioDevice = ""
    public var audioOutput: AudioOutputDiagnostics?
    public var atmosStatus = "not-requested"
    /// Source format and submitted output path do not certify the physical display mode.
    public var hdrOutputStatus = "unverified"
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
    public private(set) var info: MediaInfo?
    public private(set) var systemVideo: SystemVideoRenderer?
    public private(set) var videoDecoder: VideoDecoder?
    public private(set) var audioDecoder: AudioDecoder?
    public private(set) var audioOutput: AudioOutput?
    /// Separate demuxer when the audio comes from an external file (Infuse 8.5 外挂音轨).
    public private(set) var audioDemuxer: Demuxer?
    public private(set) var externalAudioURL: String?
    public private(set) var tracks = PlayerTracks()
    public let audioFilters = AudioFilterChain()
    public let subtitles = SubtitleOverlay()
    public let secondarySubtitles = SubtitleOverlay()
    public let danmakuOverlay = SubtitleOverlay()
    /// Shared render settings (tone mapping, HDR, Dolby Vision) applied by every presentation surface.
    public var renderSettings = RenderSettings()
    public private(set) var subtitleSource: SubtitleSource?
    public private(set) var secondarySubtitleSource: SubtitleSource?
    public private(set) var danmakuPath: String?
    public var danmakuSettings = DanmakuSettings()
    private var danmakuItems: [DanmakuItem] = []
    /// Last failure from `selectSubtitle` (decoder open, external parse), for UI feedback.
    public private(set) var lastSubtitleError: String?
    public private(set) var lastSecondarySubtitleError: String?
    /// Multichannel PCM goes to the system renderer, which downmixes or spatialises (AirPods) itself.
    public var maxAudioChannels = 8
    /// Send AC-3 / E-AC-3 (Atmos) bitstreams to the system instead of decoding them (Infuse: 直通).
    public var audioPassthrough = true
    public var preserveAudioPitch = true
    public private(set) var audioOutputMode: AudioOutputMode = .automatic
    public private(set) var passthrough: PassthroughAudio?
    public private(set) var audioCapabilities = AudioOutputCapabilities()
    private var compressedAudioRejected = false
    private var audioRouteReason = ""
    private var videoRouteReason = ""
    private var renderPreference: RenderPreference = .automatic
    private var videoOutputCapabilities = VideoOutputCapabilities()
    /// Last capabilities reported by a display host; used by later opens whose request does not name a host.
    private var hostVideoOutput: VideoOutputCapabilities?
    private var requiresComposition = false
    private var postProcessActive = false

    private let control = DispatchQueue(label: "fusecore.engine")
    private let controlKey = DispatchSpecificKey<Bool>()
    private let stateLock = NSLock()
    private var _state: PlayerState = .idle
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
    private var wantsPlay = true
    private var seekGeneration = 0
    private var lastDiscProgramGeneration: UInt64 = 0
    private struct PendingDiscTrackSelection {
        var generation: UInt64
        var audio: Int?
        var subtitle: Int??
    }
    private var pendingDiscTrackSelection: PendingDiscTrackSelection?
    private var bufferReloads = 0
    private var decoderPreference: DecoderPreference = .automatic
    private var fallbackReason: String?
    private var audioRecoveryWork: DispatchWorkItem?
    private var audioRecoveryEpoch = 0
    private var audioNeedsReconfiguration = false
    private var audioRecoveryWindow: (start: TimeInterval, count: Int) = (0, 0)
    public var onStateChange: ((PlayerState) -> Void)?
    public var onEnded: (() -> Void)?

    public init() { control.setSpecific(key: controlKey, value: true); MetalContext.shared.prewarm() }

    private func serialized<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: controlKey) == true { return try work() }
        return try control.sync(execute: work)
    }

    public var state: PlayerState { stateLock.lock(); defer { stateLock.unlock() }; return _state }
    private func setState(_ s: PlayerState) {
        stateLock.lock(); let changed = _state != s; _state = s; stateLock.unlock()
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
    public var playbackRequested: Bool { serialized { wantsPlay } }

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

    public func open(_ req: OpenRequest) throws { try serialized { try _open(req) } }

    private func _open(_ req: OpenRequest) throws {
        close()
        advanceRenderEpoch()
        lastOpenRequest = req
        decoderPreference = req.hardwareDecoding ? req.decoderPreference : .software; fallbackReason = nil
        compressedAudioRejected = false
        audioRecoveryWindow = (ProcessInfo.processInfo.systemUptime, 0)
        renderPreference = req.renderPreference
        videoOutputCapabilities = req.videoOutput.systemLayerAvailable ? req.videoOutput : (hostVideoOutput ?? req.videoOutput)
        requiresComposition = req.requiresVideoComposition
        audioCapabilities = .current(); audioRouteReason = ""; videoRouteReason = ""
        setState(.opening)
        do {
            let d: Demuxer
            if req.options.discInteractiveMenus {
                do {
                    d = try Demuxer(url: req.url, options: req.options)
                } catch let menuError {
                    req.options.source?.cancel()
                    var fallbackOpts = req.options
                    fallbackOpts.discInteractiveMenus = false
                    fallbackOpts.source = nil
                    fallbackOpts.formatHint = nil
                    fallbackReason = "disc-menu-open-fallback: \(menuError)"
                    d = try Demuxer(url: req.url, options: fallbackOpts)
                }
            } else {
                d = try Demuxer(url: req.url, options: req.options)
            }
            demuxer = d; info = d.info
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
                wantsPlay = req.autoplay
                rebuildForDiscProgramSwitch(menu: menu)
                return
            }
            let ctx = d.ctx!
            let v = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            var a = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, v >= 0 ? v : -1, nil, 0)
            if let lang = preferredAudio(d.info, req.preferredAudioLanguages) { a = Int32(lang) }
            if v >= 0, !(d.info.streams[Int(v)].isAttachedPic) {
                tracks.video = Int(v)
                let st = d.info.streams[Int(v)]
                let route = PlaybackPolicy.video(preference: req.renderPreference, codec: st.codec, color: st.color,
                    output: videoOutputCapabilities, hardwareAllowed: decoderPreference != .software,
                    needsComposition: req.subtitle != nil || secondarySubtitleSource != nil || danmakuPath != nil || menu != nil || req.requiresVideoComposition || postProcessActive || renderSettings.requiresMetalComposition || renderSettings.requiresMetalForDolbyVision(st.color.dolbyVision),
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
                    let vd = try VideoDecoder(demuxer: d, streamIndex: Int(v), preferHardware: req.hardwareDecoding, preference: decoderPreference)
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
            if let s = req.subtitle { try? attachSubtitle(s, refresh: false) }
            clock.setTime(req.startTime, running: false)
            wantsPlay = req.autoplay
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
            prerollThenStart(at: req.startTime, generation: seekGeneration)
        } catch {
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
        out.preservePitch = preserveAudioPitch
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
        let codec = d.stream(index).pointee.codecpar.pointee.codec_id
        // passthrough only when no software processing is requested (volume boost needs PCM)
        let name = String(cString: avcodec_get_name(codec))
        let reason = PlaybackPolicy.compressedAudio(codec: name, enabled: audioPassthrough && audioOutputMode == .automatic, rate: clock.playbackRate,
            requiresPCM: audioFilters.settings.requiresPCM, rejected: compressedAudioRejected, capabilities: audioCapabilities)
        if reason == nil,
           let pt = try? PassthroughAudio(demuxer: d, streamIndex: index) {
            passthrough = pt; tracks.audio = index
            audioRouteReason = "system-compressed-decoder; endpoint-atmos-unconfirmed"
            out.attach(passthrough: pt.output)
            return
        }
        audioRouteReason = audioOutputMode == .automatic ? (reason ?? "compressed-format-creation-failed") : "\(audioOutputMode.rawValue)-pcm-requested"
        let ad = try AudioDecoder(demuxer: d, streamIndex: index,
            maxChannels: audioOutputMode == .stereoPCM ? min(2, maxAudioChannels) : maxAudioChannels, filters: audioFilters)
        audioDecoder = ad; tracks.audio = index
        out.attach(ad.output)
    }

    public func close() { serialized { _close() } }

    private func _close() {
        audioRecoveryEpoch += 1; audioRecoveryWork?.cancel(); audioRecoveryWork = nil; audioNeedsReconfiguration = false
        seekGeneration += 1
        lastDiscProgramGeneration = 0
        pendingDiscTrackSelection = nil
        isSeeking = false; bufferReloads = 0
        audioDemuxer?.stop(); audioDemuxer = nil; externalAudioURL = nil
        subtitles.track?.close(); subtitles.track = nil; subtitleSource = nil
        secondarySubtitles.track?.close(); secondarySubtitles.track = nil; secondarySubtitleSource = nil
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
        if state == .ended { seek(to: 0); return }
        if state == .paused { clock.resume(); setState(.playing) }
    }

    public func pause() { serialized { _pause() } }

    private func _pause() {
        wantsPlay = false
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
    public func captureCurrentFrame(includeSubtitles: Bool, display: DisplayCapabilities = .init(headroom: 1, edrAllowed: false)) throws -> CGImage {
        let (frame, time, settings, primary, secondary, danmaku) = serialized {
            (presenter.current, currentTime, renderSettings,
             includeSubtitles ? subtitles : nil,
             includeSubtitles ? secondarySubtitles : nil,
             includeSubtitles ? danmakuOverlay : nil)
        }
        guard let frame else {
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
            if let danmaku, danmaku.visible, danmaku.track != nil {
                danmaku.encodeOverlay(encoder: enc, target: cfg, viewport: size, videoRect: rect, time: time)
            }
        }
    }

    /// Waits (off the caller's thread) until the first frame after a seek/open is decoded, then starts the clock.
    private func prerollThenStart(at t: Double, generation gen: Int, minVideoSerial: Int = 0, minAudioSerial: Int = 0) {
        let deadline = Date().addingTimeInterval(10)
        var firstVideoAt: Date?
        func poll() {
            guard gen == seekGeneration else { return }
            if let failure = audioOutput?.failure { handleAudioOutputFailure(failure); return }
            if let failure = systemVideo?.failure { if !fallbackFromSystemVideo(failure) { fail(failure) }; return }
            if let failure = demuxer?.failure ?? audioDecoder?.failure { fail(failure); return }
            if let failure = videoDecoder?.failure {
                if !fallbackToSoftware(failure) { fail(failure) }; return
            }
            let frame = videoDecoder?.output.peek()
            let hasValidFrame = frame.map { $0.serial >= minVideoSerial } ?? false
            if hasValidFrame && firstVideoAt == nil { firstVideoAt = Date() }
            let videoReady = systemVideo.map { $0.bufferedAhead > 0.05 || $0.reachedEOF } ?? (
                videoDecoder == nil
                || videoDecoder?.output.headIsEOF == true
                || (hasValidFrame && ((videoDecoder?.output.count ?? 0) >= 3
                    || (firstVideoAt.map { Date().timeIntervalSince($0) >= 0.08 } ?? false)))
            )
            let audioReady = (audioDecoder == nil && passthrough == nil)
                || (audioOutput?.bufferedAhead ?? 0) > 0.2 || audioOutput?.reachedEOF == true
                || (audioDecoder?.output.count ?? passthrough?.output.count ?? 0) >= 3
                || demuxer?.reachedEOF == true
            if videoReady && audioReady {
                let start = frame.map { abs($0.pts - t) < 0.5 ? max(t, $0.pts) : $0.pts } ?? t
                _ = presenter.frame(for: start, force: true)
                clock.setTime(start, running: wantsPlay)
                isSeeking = false; setState(wantsPlay ? .playing : .paused)
            } else if Date() >= deadline {
                fail(FFError(code: -1, context: "preroll timed out"))
            } else {
                control.asyncAfter(deadline: .now() + 0.005) { [weak self] in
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
        clock.pause(); old.stop(); demuxer.removeQueue(for: index)
        do {
            let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preferHardware: false)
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
            let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preference: decoderPreference)
            videoDecoder = decoder; presenter.attach(decoder.output); decoder.start()
            fallbackReason = "system video failed: \(error)"; videoRouteReason = "system-runtime-fallback-to-metal"
            seek(to: time); return true
        } catch { return false }
    }

    private func fail(_ error: Error) {
        seekGeneration += 1; isSeeking = false; clock.pause()
        setState(.failed(String(describing: error)))
    }

    private func handleAudioOutputFailure(_ error: Error) {
        if passthrough != nil {
            fallbackReason = String(describing: error); compressedAudioRejected = true
            reconfigureAudio()
        } else { fail(error) }
    }

    /// Called by the presentation surface each vsync (or by headless loops). Handles end of stream.
    private var dropWindow: (start: Date, drops: Int) = (Date(), 0)
    private var skipUntil: Date?

    /// Network underrun handling: pause the clock while queues refill (Infuse shows 缓冲中).
    private func checkBuffering() {
        guard let d = demuxer else { return }
        if state == .playing && !d.reachedEOF {
            let videoStarved = systemVideo.map { $0.bufferedAhead < 0.05 && !$0.reachedEOF }
                ?? (videoDecoder.map { $0.output.count == 0 && d.bufferedSeconds < 0.1 } ?? false)
            let audioStarved = audioOutput.map { $0.bufferedAhead < 0.05 && !(audioOutput?.reachedEOF ?? false) } ?? false
                && (audioDecoder?.output.count ?? passthrough?.output.count ?? 0) == 0
            if videoStarved || audioStarved {
                clock.pause(); bufferReloads += 1; setState(.buffering)
            }
        } else if state == .buffering && wantsPlay && !isSeeking {
            if d.bufferedSeconds >= bufferResumeSeconds || d.reachedEOF { clock.resume(); setState(.playing) }
        }
    }
    public var bufferResumeSeconds: Double = 2
    private var isSeeking = false

    public func tick() { serialized { _tick() } }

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
                try? attachSubtitle(nil, refresh: true)
                return
            }
            if let resolved = resolveDiscSubtitleStreamIndex(rawIndex) {
                try? attachSubtitle(.embedded(resolved), refresh: true)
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
        audioDemuxer?.stop(); audioDemuxer = nil; externalAudioURL = nil
        subtitles.track?.close(); subtitles.track = nil; subtitleSource = nil
        secondarySubtitles.track?.close(); secondarySubtitles.track = nil; secondarySubtitleSource = nil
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
                needsComposition: activeMenu != nil || requiresComposition || postProcessActive || subtitleSource != nil || secondarySubtitleSource != nil || danmakuPath != nil || renderSettings.requiresMetalComposition || renderSettings.requiresMetalForDolbyVision(st.color.dolbyVision),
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
                let vd = try VideoDecoder(demuxer: d, streamIndex: Int(v), preferHardware: req?.hardwareDecoding ?? true, preference: decoderPreference)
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
                try? attachSubtitle(.embedded(resolvedSub), refresh: false)
            } else {
                try? attachSubtitle(nil, refresh: false)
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
            needsComposition: requiresComposition || postProcessActive || subtitleSource != nil || secondarySubtitleSource != nil || danmakuPath != nil || discMenu != nil || renderSettings.requiresMetalComposition || renderSettings.requiresMetalForDolbyVision(st.color.dolbyVision),
            interlaced: st.isInterlaced,
            rotation: st.clockwiseRotation, dolbyVisionEnabled: renderSettings.dolbyVisionEnabled, hdrEnabled: renderSettings.hdrEnabled)
        guard (route.path == .system) != (systemVideo != nil) else { return }
        let position = currentTime; clock.pause()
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
                let decoder = try VideoDecoder(demuxer: demuxer, streamIndex: index, preference: decoderPreference)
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
            self.audioCapabilities = .current()
            if rebuild { self.compressedAudioRejected = false; self.reconfigureAudio() }
            else { self.seek(to: self.currentTime) }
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

    private func _selectSubtitle(_ src: SubtitleSource?) {
        guard src != subtitleSource else { return }
        do { try attachSubtitle(src, refresh: true) }
        catch { lastSubtitleError = "\(error)"; fputs("[FuseCore] subtitle attach failed: \(error)\n", stderr) }
        if src == nil { reconsiderVideoRoute() }
    }

    public func selectSecondarySubtitle(_ src: SubtitleSource?) { serialized { _selectSecondarySubtitle(src) } }

    private func _selectSecondarySubtitle(_ src: SubtitleSource?) {
        guard src != secondarySubtitleSource else { return }
        if let src, src == subtitleSource { return }
        do { try attachSecondarySubtitle(src, refresh: true) }
        catch { lastSecondarySubtitleError = "\(error)"; fputs("[FuseCore] secondary subtitle attach failed: \(error)\n", stderr) }
        if src == nil { reconsiderVideoRoute() }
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
            reconsiderVideoRoute()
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
            reconsiderVideoRoute()
        }
    }

    private func attachSubtitle(_ src: SubtitleSource?, refresh: Bool) throws {
        guard let d = demuxer else { return }
        var changedRenderer = false
        if src != nil, let system = systemVideo, let index = tracks.video {
            system.stop(); systemVideo = nil; d.removeQueue(for: index)
            let decoder = try VideoDecoder(demuxer: d, streamIndex: index, preference: decoderPreference)
            videoDecoder = decoder; presenter.attach(decoder.output); decoder.start(); changedRenderer = true
            videoRouteReason = "subtitle-composition-requires-metal"
        }
        if case .embedded(let old)? = subtitleSource { d.removeQueue(for: old) }
        subtitles.track?.close(); subtitles.track = nil; subtitleSource = nil; tracks.subtitle = nil
        guard let src else { return }
        let track: SubtitleTrack
        switch src {
        case .embedded(let i): track = try SubtitleTrack(demuxer: d, streamIndex: i); tracks.subtitle = i
        case .external(let url): track = try SubtitleTrack(externalURL: url)
        }
        track.ass.setStyle(subtitles.style)
        subtitles.track = track; subtitleSource = src
        // embedded packets before the read-ahead point were discarded: re-read from the current position
        if changedRenderer { seek(to: currentTime) }
        else if refresh, case .embedded = src { seek(to: currentTime) }
    }

    private func attachSecondarySubtitle(_ src: SubtitleSource?, refresh: Bool) throws {
        guard let d = demuxer else { return }
        var changedRenderer = false
        if src != nil, let system = systemVideo, let index = tracks.video {
            system.stop(); systemVideo = nil; d.removeQueue(for: index)
            let decoder = try VideoDecoder(demuxer: d, streamIndex: index, preference: decoderPreference)
            videoDecoder = decoder; presenter.attach(decoder.output); decoder.start(); changedRenderer = true
            videoRouteReason = "subtitle-composition-requires-metal"
        }
        if case .embedded(let old)? = secondarySubtitleSource, subtitleSource != .embedded(old) {
            d.removeQueue(for: old)
        }
        secondarySubtitles.track?.close(); secondarySubtitles.track = nil; secondarySubtitleSource = nil; tracks.secondarySubtitle = nil
        guard let src else { return }
        let track: SubtitleTrack
        switch src {
        case .embedded(let i): track = try SubtitleTrack(demuxer: d, streamIndex: i); tracks.secondarySubtitle = i
        case .external(let url): track = try SubtitleTrack(externalURL: url)
        }
        var st = secondarySubtitles.style
        st.topAligned = true
        secondarySubtitles.style = st
        track.ass.setStyle(st)
        secondarySubtitles.track = track; secondarySubtitleSource = src
        if changedRenderer { seek(to: currentTime) }
        else if refresh, case .embedded = src { seek(to: currentTime) }
    }

    public func setVolume(_ v: Float) { serialized { _setVolume(v) } }

    private func _setVolume(_ v: Float) {
        let v = v.isFinite ? min(3, max(0, v)) : 1
        // 0...3 : up to 1 uses renderer volume, above uses software gain (Infuse 300% boost)
        audioOutput?.volume = min(v, 1)
        audioFilters.gain = max(1, min(v, 3))
        if v > 1, passthrough != nil { reconfigureAudio() }
    }

    public func setAudioProcessing(_ settings: AudioProcessingSettings) {
        serialized {
            audioFilters.settings = settings
            if settings.requiresPCM, passthrough != nil { reconfigureAudio() }
        }
    }

    public func setAudioDelay(_ seconds: Double) { serialized { _setAudioDelay(seconds) } }

    private func _setAudioDelay(_ seconds: Double) {
        audioOutput?.delay = seconds
        seek(to: currentTime)
    }

    // MARK: stats

    public var stats: PlaybackStats { serialized { makeStats() } }
    private func makeStats() -> PlaybackStats {
        var s = PlaybackStats()
        guard let info else { return s }
        s.container = info.formatLongName
        s.demuxer = info.formatName
        if let v = tracks.video {
            let st = info.streams[v]
            s.videoInfo = "\(st.codec.uppercased()) \(st.profile ?? "") \(st.width)×\(st.height) \(st.pixelFormat ?? "")"
            s.sourceFPS = st.frameRate
            s.hdr = presenter.current?.color.hdrLabel ?? st.color.hdrLabel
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
        }
        switch subtitleSource {
        case .embedded(let i)?:
            if let st = info.streams[safe: i] {
                s.subtitleInfo = [st.language, st.title, st.codec.uppercased()].compactMap { $0 }.joined(separator: " · ") + (subtitles.visible ? "" : "（隐藏）")
            }
        case .external(let url)?: s.subtitleInfo = "外挂 · \((url as NSString).lastPathComponent)" + (subtitles.visible ? "" : "（隐藏）")
        case nil: break
        }
        if abs(subtitles.delay) >= 0.001 { s.subtitleInfo += String(format: " · 延迟 %+.2fs", subtitles.delay) }
        s.videoDecoder = systemVideo != nil ? "system sample-buffer decoder" : (videoDecoder?.stats.decoderName ?? "")
        s.renderPath = systemVideo != nil ? "AVSampleBufferDisplayLayer" : "Metal"
        s.hardwareDecoding = videoDecoder?.stats.hardware ?? false
        s.fallbackReason = fallbackReason
        s.videoRouteReason = videoRouteReason; s.audioRouteReason = audioRouteReason
        s.audioDevice = audioCapabilities.deviceName
        s.audioOutput = audioOutput?.diagnostics
        s.atmosStatus = passthrough?.isAtmos == true ? "eac3-joc-submitted; endpoint-unconfirmed" : "not-requested"
        s.droppedFrames = presenter.dropped
        s.presentedFrames = presenter.presented
        s.bufferedSeconds = demuxer?.bufferedSeconds ?? 0
        s.bufferReloads = bufferReloads
        s.networkBytes = demuxer?.input?.source is HTTPSource ? (demuxer?.input?.bytesFetched ?? 0) : 0
        s.networkThroughput = demuxer?.input?.throughput ?? 0
        s.cacheAhead = demuxer?.input?.bufferedAhead ?? 0
        s.bufferReloads = bufferReloads
        return s
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
