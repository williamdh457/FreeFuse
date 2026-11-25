import AppKit
import AVFoundation
import AVKit
import FuseCore

/// Native macOS PiP uses AVPlayerLayer. Apple's sample-buffer PiP content source is an iOS-only
/// route even though the shared class exists on macOS; a private loopback HLS relay supplies AVPlayer.
@MainActor
final class MacPiPVideoController: NSObject, AVPictureInPictureControllerDelegate {
    let output = AirPlayVideoController(localOnly: true)
    private let anchor = NSView()
    private let playerLayer = AVPlayerLayer()
    private var controller: AVPictureInPictureController?
    private var observation: NSKeyValueObservation?
    private var timeout: Task<Void, Never>?
    private var requested = false
    private var issued = false
    private(set) var isActive = false
    weak var owner: PlayerController?
    static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }
    var isStarting: Bool { requested || output.isStarting }
    var position: Double? { output.position }
    var isPlaying: Bool { output.isPlaying }
    var isBuffering: Bool { output.isBuffering }
    var isPaused: Bool { output.isPaused }
    var externalPlaybackID: UUID? { output.externalPlaybackID }

    init(owner: PlayerController) {
        self.owner = owner
        super.init()
        output.owner = owner
        playerLayer.player = output.player; playerLayer.videoGravity = .resizeAspect
        anchor.wantsLayer = true; anchor.layer = playerLayer
        anchor.autoresizingMask = [.width, .height]
        controller = AVPictureInPictureController(playerLayer: playerLayer)
        controller?.delegate = self
        observation = controller?.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.startWhenReady() }
        }
        output.onReady = { [weak self] in self?.startWhenReady() }
        output.onPreparationFailed = { [weak self] in
            self?.requested = false; self?.issued = false; self?.timeout?.cancel(); self?.timeout = nil; self?.anchor.removeFromSuperview()
        }
        output.onEnded = { [weak self] position, finished, resume in
            guard let self else { return }
            requested = false; issued = false; isActive = false; timeout?.cancel(); timeout = nil
            controller?.stopPictureInPicture(); anchor.removeFromSuperview()
            self.owner?.externalVideoEnded(at: position, finished: finished, resume: resume)
        }
    }

    func toggle() { if requested || isActive { stop() } else { start() } }
    private func start() {
        guard let owner, controller != nil else { return }
        requested = true; issued = false
        anchor.frame = owner.videoView.bounds; anchor.isHidden = false
        owner.videoView.addSubview(anchor, positioned: .below, relativeTo: nil)
        output.begin()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            guard let self, requested, !isActive else { return }
            owner.showToast("当前系统无法启动画中画，已返回窗口播放")
            stop()
        }
    }
    private func startWhenReady() {
        guard requested, !issued, output.isActive, controller?.isPictureInPicturePossible == true else { return }
        issued = true; controller?.startPictureInPicture()
    }
    func stop() {
        requested = false; timeout?.cancel(); timeout = nil
        if isActive { controller?.stopPictureInPicture() } else { output.end() }
    }
    func abandon() {
        requested = false; issued = false; isActive = false; timeout?.cancel(); timeout = nil
        output.abandon(); controller?.stopPictureInPicture(); anchor.removeFromSuperview()
    }
    func togglePlay() { output.togglePlay() }
    func seek(to time: Double) { output.seek(to: time) }
    func setRate(_ rate: Double) { output.setRate(rate) }
    func invalidatePlaybackState() {}

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            self.requested = false; self.isActive = true; self.timeout?.cancel(); self.timeout = nil
            self.anchor.isHidden = true
            self.owner?.showToast("画中画使用默认音轨；本机字幕和画面处理暂不可用")
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in self.isActive = false; self.issued = false; self.output.end() }
    }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in self.owner?.showToast("画中画启动失败：\(error.localizedDescription)"); self.stop() }
    }
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                               restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        Task { @MainActor in
            if AppLaunchPolicy.suppressesForegroundActivation {
                self.owner?.window.orderBack(nil)
            } else {
                self.owner?.window.makeKeyAndOrderFront(nil)
            }
            completionHandler(true)
        }
    }
}
