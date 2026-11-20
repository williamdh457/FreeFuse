import AppKit
import AVFoundation
import AVKit
import FreeFuseBackend
import FuseCore
import SwiftUI

/// AirPlay video (Infuse: FCMPTransmuxingPlayer → FCHLSService → FCAVPlayerController).
/// Our own Metal renderer cannot be sent over AirPlay, so when the user picks an AirPlay video route the
/// current file is remuxed to fMP4 HLS (HLSTransmuxer), served from a LAN HTTP server, and played by an
/// AVPlayer that AirPlay controls. The local engine pauses meanwhile and resumes where AirPlay stopped.
/// Subtitles, Dolby Vision processing and our audio DSP are not available on this path.
@MainActor
final class AirPlayVideoController: NSObject, AVRoutePickerViewDelegate {
    let player = AVPlayer()
    private(set) var isActive = false
    private(set) var isStarting = false
    weak var owner: PlayerController?
    private var relay: HLSRelaySession?
    private var transmuxer: HLSTransmuxer? { relay?.transmuxer }
    private var operation: Task<Void, Never>?
    private var generation = 0
    private var wantsPlayback = false
    private var sourceTimelineOffset: Double = 0
    private(set) var externalPlaybackID: UUID?
    private var timeObserver: Any?
    private var externalObservation: NSKeyValueObservation?
    private var sawExternal = false
    private let localOnly: Bool
    var onReady: (() -> Void)?
    var onPreparationFailed: (() -> Void)?
    var onEnded: ((Double, Bool, Bool) -> Void)?

    init(localOnly: Bool = false) {
        self.localOnly = localOnly
        super.init()
        player.allowsExternalPlayback = !localOnly
        if !localOnly { externalObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] p, _ in
            let on = p.isExternalPlaybackActive
            Task { @MainActor in self?.externalChanged(on) }
        } }
    }

    /// Position on the source timeline while AirPlay plays.
    var position: Double? {
        guard isActive, let t = transmuxer else { return nil }
        let s = player.currentTime().seconds
        return sourceTimelineOffset + (s.isFinite ? t.startTime + s : t.startTime)
    }
    var isPlaying: Bool { player.timeControlStatus == .playing }
    var isPaused: Bool { isStarting ? !wantsPlayback : player.rate == 0 }
    var isBuffering: Bool { player.timeControlStatus == .waitingToPlayAtSpecifiedRate }

    // MARK: Route selection

    nonisolated func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
        Task { @MainActor in
            // Give the route change a moment to land in AVFoundation / CoreAudio.
            try? await Task.sleep(for: .milliseconds(600))
            self.routeMaybeChanged()
        }
    }

    private func routeMaybeChanged() {
        guard owner?.pictureInPictureActive != true else { return }
        let airPlayAudio = AudioOutputCapabilities.current().transport == "airplay"
        if !isActive, !isStarting, player.isExternalPlaybackActive || airPlayAudio { begin() }
        else if isActive, !player.isExternalPlaybackActive, !airPlayAudio, sawExternal { end() }
    }

    private func externalChanged(_ on: Bool) {
        guard player.isExternalPlaybackActive == on else { return } // discard an obsolete KVO delivery
        if on { sawExternal = true; if !isActive, !isStarting { begin() } }
        else if isActive, sawExternal, !isStarting { routeMaybeChanged() }
    }

    // MARK: Session

    func begin() {
        guard !isStarting, !isActive, let owner, let session = owner.session else { return }
        generation += 1; let current = generation
        wantsPlayback = owner.isPlaying
        isStarting = true
        let start = owner.position
        operation = Task { [weak self, weak owner] in
            guard let self, let owner else { return }
            defer { if generation == current { isStarting = false; operation = nil } }
            let request: ExternalPlaybackRequest
            do { request = try await session.externalRequest(at: start) }
            catch {
                owner.showToast("无法准备系统播放：\(error.localizedDescription)"); onPreparationFailed?(); return
            }
            guard !Task.isCancelled, generation == current, owner.session === session else { return }
            try? await session.pause()
            do {
                try await startTransmux(request: request, session: session, generation: current)
                guard !Task.isCancelled, generation == current, owner.session === session else { return }
                isActive = true
                if let onReady { onReady() }
                else { owner.airPlayChanged(active: true, note: transmuxer?.audioIsTranscoded == true ? "音频已转为 AAC 立体声" : nil) }
                if wantsPlayback { player.playImmediately(atRate: Float(owner.rate)) }
            } catch {
                guard generation == current, !Task.isCancelled, owner.session === session else { return }
                stopTransmux()
                if !localOnly { owner.airPlayChanged(active: false, note: nil) }
                owner.showToast("\(localOnly ? "画中画" : "AirPlay") 无法播放此视频：\(error.localizedDescription)")
                if wantsPlayback { try? await session.play() }
                onPreparationFailed?()
            }
        }
    }

    private func startTransmux(request: ExternalPlaybackRequest, session: any PlaybackDriver, generation current: Int) async throws {
        guard let host = localOnly ? "127.0.0.1" : LocalHLSServer.lanIPv4() else { throw URLError(.notConnectedToInternet) }
        let prepared = try await HLSRelaySession.prepare(request: request.request, start: request.startTime, host: host)
        guard !Task.isCancelled, generation == current else { prepared.stop(); throw CancellationError() }
        stopTransmux()
        relay = prepared; sourceTimelineOffset = request.timelineOffset
        let item = AVPlayerItem(url: prepared.url)
        player.replaceCurrentItem(with: item)
        player.volume = Float(owner?.volume ?? 1); player.isMuted = owner?.muted ?? false
        let deadline = Date().addingTimeInterval(15)
        while item.status == .unknown, Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard generation == current else { throw CancellationError() }
        }
        guard item.status == .readyToPlay else { throw item.error ?? URLError(.timedOut) }
        if prepared.initialPlaybackTime > 0.01 {
            let duration = item.duration.seconds
            let offset = duration.isFinite ? min(prepared.initialPlaybackTime, max(0, duration - 0.05)) : prepared.initialPlaybackTime
            let sought = await player.seek(to: CMTime(seconds: offset, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard sought else { throw URLError(.cannotDecodeContentData) }
        }
        guard !Task.isCancelled, generation == current else { throw CancellationError() }
        let relative = player.currentTime().seconds
        externalPlaybackID = try await session.beginExternalPlayback(
            position: request.timelineOffset + prepared.transmuxer.startTime + (relative.isFinite ? relative : prepared.initialPlaybackTime),
            duration: request.duration, paused: !wantsPlayback)
        guard !Task.isCancelled, generation == current else { throw CancellationError() }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.generation == current, let t = self.transmuxer else { return }
                if time.seconds.isFinite { t.updatePlaybackPosition(time.seconds) }
                if let item = self.player.currentItem, item.status == .failed {
                    self.owner?.showToast("系统播放失败：\(item.error?.localizedDescription ?? "未知错误")"); self.end()
                } else if t.isFinished, let d = self.player.currentItem?.duration.seconds, d.isFinite, time.seconds >= d - 0.5 {
                    self.end(finished: true)
                }
            }
        }
    }

    private func stopTransmux() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player.pause(); player.replaceCurrentItem(with: nil)
        relay?.stop(); relay = nil; externalPlaybackID = nil
    }

    /// Seeks restart the transmuxer at the new keyframe (the receiver only ever sees a fresh playlist).
    func seek(to target: Double) {
        guard isActive || isStarting, let owner, let session = owner.session else { return }
        if !isStarting { wantsPlayback = player.rate != 0 }
        let firstStart = !isActive
        operation?.cancel(); generation += 1; let current = generation
        isStarting = true
        operation = Task { [weak self, weak owner] in
            guard let self, let owner else { return }
            defer { if generation == current { isStarting = false; operation = nil } }
            do {
                let request = try await session.externalRequest(at: target)
                try await startTransmux(request: request, session: session, generation: current)
                guard !Task.isCancelled, generation == current, owner.session === session else { return }
                if firstStart {
                    isActive = true
                    if let onReady { onReady() }
                    else { owner.airPlayChanged(active: true, note: transmuxer?.audioIsTranscoded == true ? "音频已转为 AAC 立体声" : nil) }
                }
                if wantsPlayback { player.playImmediately(atRate: Float(owner.rate)) }
            } catch {
                guard generation == current, !Task.isCancelled, owner.session === session else { return }
                owner.showToast("AirPlay 跳转失败：\(error.localizedDescription)"); end()
            }
        }
    }

    func togglePlay() {
        wantsPlayback = isStarting ? !wantsPlayback : player.rate == 0
        if wantsPlayback, isActive { player.playImmediately(atRate: Float(owner?.rate ?? 1)) } else { player.pause() }
    }
    func setRate(_ rate: Double) { if player.rate != 0 { player.rate = Float(rate) } }

    /// Back to the local engine at the AirPlay position.
    func end(finished: Bool = false) {
        guard isActive || isStarting else { return }
        let pos = position ?? owner?.position ?? 0
        let resume = isStarting ? wantsPlayback : player.rate != 0
        operation?.cancel(); operation = nil; generation += 1
        isActive = false; isStarting = false; sawExternal = false
        stopTransmux()
        if let onEnded { onEnded(pos, finished, resume) }
        else { owner?.airPlayEnded(at: pos, finished: finished, resume: resume) }
    }

    /// Drops the AirPlay session without handing the position back (window closing / switching items).
    func abandon() {
        operation?.cancel(); operation = nil; generation += 1
        isActive = false; isStarting = false; sawExternal = false; stopTransmux()
    }
}

/// AirPlay route picker bound to the AirPlay AVPlayer (Infuse shows AirPlay next to PiP).
struct RoutePicker: NSViewRepresentable {
    let controller: AirPlayVideoController
    func makeNSView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.isRoutePickerButtonBordered = false
        v.setRoutePickerButtonColor(.white, for: .normal)
        v.player = controller.player
        v.delegate = controller
        return v
    }
    func updateNSView(_ nsView: AVRoutePickerView, context: Context) {}
}
