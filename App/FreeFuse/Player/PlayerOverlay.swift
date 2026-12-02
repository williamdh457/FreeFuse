import AppKit
import AVKit
import FuseCore
import IOKit.ps
import SwiftUI

enum PlayerOverlayLayout {
    /// Sleek IINA-style full-height right sidebar width.
    static let sidebarWidth: CGFloat = 280
}

/// IINA 1.5.1-style SwiftUI chrome drawn above `PlayerInteractionView`:
/// overlay gradient titlebar, floating glass OSC dock, top-right OSD, and full-height slide-in right sidebar.
struct PlayerOverlay: View {
    @EnvironmentObject var player: PlayerController

    private var chromeVisible: Bool {
        player.controlsVisible || !player.isPlaying || player.sidebar != .none
    }

    private var sidebarTrailingInset: CGFloat {
        player.sidebar != .none ? PlayerOverlayLayout.sidebarWidth : 0
    }

    var body: some View {
        ZStack {
            if player.isBuffering && player.errorMessage == nil {
                ProgressView().controlSize(.large).tint(.white)
                    .allowsHitTesting(false)
            }

            if let err = player.errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.yellow)
                    Text(err)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 520)
                    if !player.alternatives.isEmpty {
                        Text("改用其他来源").font(.headline).foregroundStyle(.white).padding(.top, 4)
                        ForEach(player.alternatives, id: \.0.id) { pair in
                            Button { player.playAlternative(pair.0) } label: {
                                Label(pair.1, systemImage: "play.fill").frame(minWidth: 260)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                        }
                    }
                    Button("关闭") { player.close() }.keyboardShortcut(.cancelAction)
                }
                .padding(30)
                .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 16))
            }

            VStack(spacing: 0) {
                if chromeVisible {
                    PlayerTitleBar()
                        .transition(.opacity)
                }
                Spacer(minLength: 0)
                HStack(alignment: .bottom) {
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: 10) {
                        if let seg = player.skipSegment {
                            SkipButton(offer: seg)
                                .onHover { player.setHovering("skip", $0) }
                        }
                        if let countdown = player.upNextCountdown, let title = player.upNextTitle {
                            UpNextCard(title: title, seconds: countdown)
                                .onHover { player.setHovering("upnext", $0) }
                        }
                    }
                }
                .padding(.trailing, sidebarTrailingInset + 24)
                .padding(.bottom, player.controlsVisible ? 128 : 28)
            }

            GeometryReader { geo in
                if chromeVisible {
                    let availW = max(240, geo.size.width - (sidebarTrailingInset + 24))
                    let width = min(620, availW)
                    let centre = PlayerControlBar.centre(for: player.dockAnchor, size: geo.size, width: width)
                    PlayerControlBar(size: geo.size, width: width, flipPreviewBelow: centre.y < 210)
                        .position(centre)
                        .transition(.opacity)
                }
            }

            if let osd = player.osd {
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        PlayerOSDView(osd: osd)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 56)
                .padding(.trailing, sidebarTrailingInset + 20)
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            if let toast = player.toast {
                VStack {
                    Text(toast)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(.black.opacity(0.55), in: Capsule())
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.top, 64)
                    Spacer()
                }
                .transition(.opacity)
                .allowsHitTesting(false)
            }

            if player.showHUD {
                HStack {
                    HUDView()
                    Spacer()
                }
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 56)
                .padding(.leading, 20)
                .allowsHitTesting(false)
            }

            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if player.sidebar != .none {
                    PlayerSidebarView()
                        .onHover { player.setHovering("sidebar", $0) }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: player.sidebar)
        }
        .ignoresSafeArea()
        .coordinateSpace(name: "playerRoot")
        .preferredColorScheme(.dark)
    }
}

// MARK: - Overlay Titlebar

private struct PlayerTitleBar: View {
    @EnvironmentObject var player: PlayerController

    var body: some View {
        HStack(spacing: 10) {
            if player.isFullScreen {
                Button { player.close() } label: {
                    Label("关闭", systemImage: "xmark")
                        .font(.system(size: 12.5, weight: .semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.16)))
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 7) {
                    if let b = player.episodeBadge {
                        Text(b.code)
                            .font(.system(size: 11.5, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(.white.opacity(0.14), in: Capsule())
                        if let total = b.total {
                            Text("\(b.episode)/\(total)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.6))
                                .monospacedDigit()
                        }
                    }
                    Text(player.title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let line = secondLine {
                    Text(line)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 12)

            if !player.playMethod.isEmpty && player.playMethod != "DirectPlay" {
                Text(player.playMethod == "Transcode" ? "转码" : player.playMethod)
                    .font(.caption.bold())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.orange.opacity(0.85), in: Capsule())
            }
            if abs(player.rate - 1) >= 0.01 {
                Text(String(format: "%.2g×", player.rate))
                    .font(.caption.bold().monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.white.opacity(0.15), in: Capsule())
            }
            if player.loopA != nil {
                Button { player.clearABLoop() } label: {
                    let text = player.loopB != nil ? "A-B" : "A…"
                    Label(text, systemImage: "repeat")
                        .font(.caption.bold().monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.accent.opacity(0.85), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("点击取消 A-B 循环")
            }
            if let sleepText = player.sleepRemainingText {
                Button { player.cancelSleepTimer() } label: {
                    Label(sleepText, systemImage: "moon.fill")
                        .font(.caption.bold().monospacedDigit())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.indigo.opacity(0.85), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("点击取消睡眠定时")
            }

            if player.isFullScreen && player.prefs.showFullScreenStatus {
                FullScreenStatusView()
            }

            Button { player.toggleFloat() } label: {
                Image(systemName: player.floatOnTop ? "pin.fill" : "pin")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(player.floatOnTop ? Theme.accent : .white.opacity(0.85))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(player.floatOnTop ? 0.16 : 0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("窗口置顶")

            Button { player.perform(.hud) } label: {
                Image(systemName: player.showHUD ? "info.circle.fill" : "info.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(player.showHUD ? Theme.accent : .white.opacity(0.85))
                    .frame(width: 26, height: 26)
                    .background(.white.opacity(player.showHUD ? 0.16 : 0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("播放统计")
        }
        .foregroundStyle(.white)
        .padding(.leading, player.isFullScreen ? 20 : 78)
        .padding(.trailing, player.sidebar != .none ? PlayerOverlayLayout.sidebarWidth + 16 : 16)
        .padding(.top, player.isFullScreen ? 14 : 9)
        .padding(.bottom, 18)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.7), .black.opacity(0.28), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        )
        .onHover { player.setHovering("titlebar", $0) }
    }

    private var secondLine: String? {
        if player.showFileName, let f = player.fileName, !f.isEmpty, f != player.title { return f }
        if player.episodeBadge != nil {
            let tail = player.subtitle.split(separator: "·").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return tail.isEmpty ? nil : tail
        }
        return player.subtitle.isEmpty ? nil : player.subtitle
    }
}

// MARK: - IINA Floating OSC

struct PlayerControlBar: View {
    @EnvironmentObject var player: PlayerController
    let size: CGSize
    let width: CGFloat
    let flipPreviewBelow: Bool
    @State private var grab: CGSize?

    private var maxVolume: Double {
        max(1, player.usesExternalVideoOutput ? 1 : player.prefs.volumeBoost)
    }

    private var volumeIcon: String {
        if player.muted || player.volume <= 0.001 { return "speaker.slash.fill" }
        if player.volume < 0.35 { return "speaker.wave.1.fill" }
        if player.volume < 0.75 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    var body: some View {
        let compact = width < 420
        VStack(spacing: 8) {
            HStack(spacing: compact ? 4 : 8) {
                // Left: Mute + Volume slider
                HStack(spacing: 6) {
                    barButton(volumeIcon, size: compact ? 13 : 14) { player.toggleMute() }
                        .help("静音")
                    if !compact {
                        Slider(
                            value: Binding(
                                get: { player.muted ? 0 : player.volume },
                                set: { player.setVolume($0) }
                            ),
                            in: 0...maxVolume
                        )
                        .controlSize(.mini)
                        .tint(.white)
                        .frame(width: 72)
                    }
                }
                .frame(minWidth: compact ? 26 : 104, alignment: .leading)

                Spacer(minLength: 2)

                // Center: Previous, Gobackward 10s, Play/Pause, Goforward 10s, Next
                HStack(spacing: compact ? 8 : 14) {
                    if !compact {
                        barButton("backward.end.fill", size: 14, enabled: player.hasPrevious || player.canRestartCurrent) {
                            player.previous()
                        }
                        .help("上一个")
                    }
                    barButton("gobackward.10", size: compact ? 13 : 15) { player.skip(false) }
                        .help("后退 10 秒")
                    barButton(player.isPlaying ? "pause.fill" : "play.fill", size: compact ? 19 : 22) {
                        player.togglePlay()
                    }
                    .help(player.isPlaying ? "暂停" : "播放")
                    barButton("goforward.10", size: compact ? 13 : 15) { player.skip(true) }
                        .help("快进 10 秒")
                    if !compact {
                        barButton("forward.end.fill", size: 14, enabled: player.hasNext) {
                            player.next()
                        }
                        .help("下一个")
                    }
                }

                Spacer(minLength: 2)

                // Right: Settings, Playlist/Chapters, PiP, AirPlay, Fullscreen
                HStack(spacing: compact ? 3 : 6) {
                    barButton("gearshape.fill", size: compact ? 13 : 14, active: player.sidebar == .settings) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            player.sidebar = player.sidebar == .settings ? .none : .settings
                        }
                    }
                    .help("设置侧边栏")
                    barButton("list.bullet", size: compact ? 13 : 14, active: player.sidebar == .playlist) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            player.sidebar = player.sidebar == .playlist ? .none : .playlist
                        }
                    }
                    .help("播放列表、章节与书签")
                    if !compact {
                        barButton("pip", size: 14, active: player.pictureInPictureActive) {
                            player.togglePiP()
                        }
                        .help("画中画")
                        RoutePicker(controller: player.airPlay)
                            .frame(width: 22, height: 22)
                            .help("AirPlay")
                    }
                    barButton(player.isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right", size: 13) {
                        player.toggleFullScreen()
                    }
                    .help(player.isFullScreen ? "退出全屏" : "全屏")
                }
                .frame(minWidth: compact ? 78 : 132, alignment: .trailing)
            }

            PlayerScrubber(clock: player.clock, flipPreviewBelow: flipPreviewBelow)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, compact ? 11 : 16)
        .padding(.vertical, compact ? 9 : 11)
        .frame(width: width)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(.black.opacity(0.32))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(.white.opacity(0.14), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.45), radius: 20, y: 6)
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .gesture(drag)
                .onTapGesture(count: 2) { player.resetDock() }
        }
        .onHover { player.setHovering("osc", $0) }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("playerRoot"))
            .onChanged { v in
                let centre = PlayerControlBar.centre(for: player.dockAnchor, size: size, width: width)
                if grab == nil {
                    grab = CGSize(width: v.startLocation.x - centre.x, height: v.startLocation.y - centre.y)
                }
                guard let grab else { return }
                var normX = (v.location.x - grab.width) / max(size.width, 1)
                let normY = (v.location.y - grab.height) / max(size.height, 1)
                if abs(normX - 0.5) * size.width < 18 { normX = 0.5 }
                player.moveDock(to: clamp(CGPoint(x: normX, y: normY)))
            }
            .onEnded { _ in
                grab = nil
                player.commitDock()
            }
    }

    static func centre(for anchor: CGPoint, size: CGSize, width: CGFloat) -> CGPoint {
        let halfW = width / 2 + 16
        let minY: CGFloat = 96
        let maxY: CGFloat = max(minY, size.height - 54)
        let x = min(max(anchor.x * size.width, halfW), max(halfW, size.width - halfW))
        let y = min(max(anchor.y * size.height, minY), maxY)
        return CGPoint(x: x, y: y)
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        let halfW = (width / 2 + 16) / max(size.width, 1)
        let minY = 96 / max(size.height, 1)
        let maxY = max(minY, (size.height - 54) / max(size.height, 1))
        return CGPoint(
            x: min(max(p.x, halfW), max(halfW, 1 - halfW)),
            y: min(max(p.y, minY), maxY)
        )
    }

    private func barButton(_ symbol: String, size: CGFloat = 15, enabled: Bool = true, active: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? "questionmark" : symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(active ? Theme.accent : .white)
                .frame(width: max(24, size + 10), height: max(24, size + 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }
}

// MARK: - Scrubber

struct PlayerScrubber: View {
    @EnvironmentObject var player: PlayerController
    @ObservedObject var clock: PlayerClockModel
    let flipPreviewBelow: Bool
    @State private var hoverX: CGFloat?
    @State private var dragging: Double?
    @State private var previewImage: CGImage?
    @State private var previewTime: Double = 0
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration = 0
    @State private var showRemaining = true

    var body: some View {
        let pos = clock.position
        let dur = clock.duration
        let buf = clock.bufferedSeconds
        HStack(spacing: 10) {
            Text(formatTime(dragging ?? pos))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.9))
                .frame(minWidth: 48, alignment: .trailing)

            GeometryReader { geo in
                let w = max(1, geo.size.width)
                let currentPos = dragging ?? pos
                let frac = dur > 0 ? min(1, max(0, currentPos / dur)) : 0
                let bufferedFrac = dur > 0 ? min(1, max(frac, (currentPos + buf) / dur)) : 0

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.22))
                        .frame(height: 5)
                    if bufferedFrac > frac {
                        Capsule()
                            .fill(.white.opacity(0.36))
                            .frame(width: w * bufferedFrac, height: 5)
                    }
                    Capsule()
                        .fill(.white)
                        .frame(width: w * frac, height: 5)
                    if let hoverX, dur > 0, player.chapters.count > 1 {
                        let hoverT = Double(min(max(0, hoverX), w) / w) * dur
                        if let ch = player.chapters.last(where: { $0.start <= hoverT }) {
                            let sFrac = min(1, max(0, ch.start / dur))
                            let eFrac = min(1, max(sFrac, (ch.end > ch.start ? ch.end : dur) / dur))
                            Capsule()
                                .fill(Theme.accent.opacity(0.45))
                                .frame(width: max(2, w * (eFrac - sFrac)), height: 5)
                                .offset(x: w * sFrac)
                        }
                    }
                    ForEach(player.chapters.dropFirst()) { c in
                        if dur > 0 {
                            Rectangle()
                                .fill(.black.opacity(0.6))
                                .frame(width: 2, height: 5)
                                .offset(x: w * min(1, max(0, c.start / dur)))
                        }
                    }
                    if dur > 0, let a = player.loopA {
                        let aFrac = min(1, max(0, a / dur))
                        if let b = player.loopB, b > a {
                            let bFrac = min(1, max(aFrac, b / dur))
                            Capsule()
                                .fill(Theme.accent.opacity(0.75))
                                .frame(width: max(3, w * (bFrac - aFrac)), height: 5)
                                .offset(x: w * aFrac)
                            Rectangle().fill(.white).frame(width: 2, height: 9).offset(x: w * bFrac - 1)
                        }
                        Rectangle().fill(Theme.accent).frame(width: 2, height: 9).offset(x: w * aFrac - 1)
                    }
                    if dur > 0 {
                        ForEach(player.bookmarks) { bm in
                            Circle()
                                .fill(.yellow)
                                .frame(width: 6, height: 6)
                                .offset(x: w * min(1, max(0, bm.time / dur)) - 3, y: -5)
                        }
                    }
                    Circle()
                        .fill(.white)
                        .frame(width: 13, height: 13)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .offset(x: w * frac - 6.5)
                        .opacity(hoverX != nil || dragging != nil ? 1 : 0)

                    if let x = hoverX ?? dragging.map({ CGFloat($0 / max(1, dur)) * w }) {
                        PreviewBubble(image: previewImage, time: previewTime, chapter: chapterTitle(at: previewTime))
                            .offset(
                                x: min(max(0, x - 100), max(0, w - 200)),
                                y: flipPreviewBelow ? 90 : -100
                            )
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 16)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p):
                        hoverX = p.x
                        let t = Double(min(max(0, p.x), w) / w) * dur
                        requestPreview(t)
                    case .ended:
                        hoverX = nil
                        if dragging == nil { cancelPreview() }
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            let t = Double(min(max(0, v.location.x), w) / w) * dur
                            dragging = t
                            requestPreview(t)
                            player.flashControls()
                        }
                        .onEnded { _ in
                            if let t = dragging { player.seek(to: t) }
                            dragging = nil
                            if hoverX == nil { cancelPreview() }
                        }
                )
            }
            .frame(height: 16)
            .onDisappear { cancelPreview() }

            Button { showRemaining.toggle() } label: {
                let text = showRemaining
                    ? "-" + formatTime(max(0, dur - (dragging ?? pos)))
                    : formatTime(dur)
                Text(text)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))
                    .frame(minWidth: 54, alignment: .leading)
            }
            .buttonStyle(.plain)
            .help("点击切换剩余时间 / 总时长")
        }
    }

    private func chapterTitle(at t: Double) -> String? {
        player.chapters.last(where: { $0.start <= t })?.title
    }

    private func requestPreview(_ time: Double) {
        previewTime = time
        previewGeneration &+= 1
        let generation = previewGeneration
        previewTask?.cancel()
        guard let remote = player.serverTimelinePreview else {
            requestLocalPreview(time, generation: generation)
            return
        }
        previewTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
            let image = await remote.image(atSeconds: time)
            guard !Task.isCancelled, previewGeneration == generation, remote === player.serverTimelinePreview else { return }
            if let image { previewImage = image }
            else { requestLocalPreview(time, generation: generation) }
        }
    }

    private func requestLocalPreview(_ time: Double, generation: Int) {
        guard let generator = player.preview else { return }
        if let image = generator.cached(at: time) {
            previewImage = image
            return
        }
        generator.request(at: time) { image, at in
            Task { @MainActor in
                if generator === player.preview, (previewGeneration == generation || abs(at - previewTime) < 2),
                   hoverX != nil || dragging != nil {
                    previewImage = image
                }
            }
        }
    }

    private func cancelPreview() {
        previewTask?.cancel()
        previewTask = nil
        previewImage = nil
        previewGeneration &+= 1
    }

}

private struct PreviewBubble: View {
    let image: CGImage?
    let time: Double
    let chapter: String?

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let image { Image(decorative: image, scale: 1).resizable().aspectRatio(contentMode: .fill) }
                else { Rectangle().fill(.black.opacity(0.6)) }
            }
            .frame(width: 200, height: 112)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.4)))

            Text([formatTime(time), chapter].compactMap { $0 }.joined(separator: " · "))
                .font(.caption2.bold().monospacedDigit())
                .lineLimit(1)
                .frame(maxWidth: 220)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(.black.opacity(0.65), in: Capsule())
        }
        .frame(width: 200)
    }
}

private struct FullScreenStatusView: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            HStack(spacing: 8) {
                Text(Self.timeFormatter.string(from: ctx.date))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                if let battery = Self.batteryInfo() {
                    HStack(spacing: 3) {
                        Image(systemName: battery.symbol)
                            .font(.system(size: 11.5))
                        Text("\(battery.percent)%")
                            .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    }
                }
            }
            .foregroundStyle(.white.opacity(0.85))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(.white.opacity(0.1), in: Capsule())
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func batteryInfo() -> (percent: Int, symbol: String)? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for ps in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, ps)?.takeUnretainedValue() as? [String: Any],
                  let type = desc[kIOPSTypeKey] as? String, type == kIOPSInternalBatteryType,
                  let capacity = desc[kIOPSCurrentCapacityKey] as? Int else {
                continue
            }
            let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            let plugged = (desc[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            let symbol: String
            if charging || plugged {
                symbol = "battery.100percent.bolt"
            } else if capacity > 75 {
                symbol = "battery.100percent"
            } else if capacity > 50 {
                symbol = "battery.75percent"
            } else if capacity > 25 {
                symbol = "battery.50percent"
            } else {
                symbol = "battery.25percent"
            }
            return (capacity, symbol)
        }
        return nil
    }
}

// MARK: - Top-Right OSD

private struct PlayerOSDView: View {
    let osd: PlayerOSD

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: osd.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                Text(osd.text)
                    .font(.system(size: 13, weight: .medium))
                    .monospacedDigit()
            }
            if let progress = osd.progress {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.2))
                        Capsule().fill(Theme.accent).frame(width: geo.size.width * min(1, max(0, progress)))
                    }
                }
                .frame(height: 3)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(minWidth: 140, maxWidth: 260)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.3)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white.opacity(0.14)))
    }
}

// MARK: - Skip / UpNext / HUD

private struct SkipButton: View {
    @EnvironmentObject var player: PlayerController
    let offer: SkipOffer

    var body: some View {
        HStack(spacing: 8) {
            Button { player.performSkip() } label: {
                TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                    let remaining = offer.autoAt.map { max(0, Int($0.timeIntervalSince(ctx.date).rounded(.up))) } ?? offer.autoRemaining.map { max(0, Int($0.rounded(.up))) }
                    Label(remaining.map { "\(offer.label)（\($0)）" } ?? offer.label, systemImage: "forward.end.alt.fill")
                        .font(.system(size: 14, weight: .semibold)).monospacedDigit()
                        .padding(.horizontal, 16).padding(.vertical, 9)
                }
            }
            .buttonStyle(.plain).foregroundStyle(.white)
            .background(.ultraThinMaterial, in: Capsule()).overlay(Capsule().stroke(.white.opacity(0.3)))
            if offer.autoAt != nil || offer.autoRemaining != nil {
                Button { player.dismissSkip() } label: {
                    Image(systemName: "xmark").font(.system(size: 12, weight: .bold)).frame(width: 32, height: 32)
                }
                .buttonStyle(.plain).foregroundStyle(.white).help("取消自动跳过")
                .background(.ultraThinMaterial, in: Circle()).overlay(Circle().stroke(.white.opacity(0.3)))
            }
        }
    }
}

private struct UpNextCard: View {
    @EnvironmentObject var player: PlayerController
    let title: String
    let seconds: Int

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("接下来播放 · \(seconds) 秒").font(.caption).foregroundStyle(.secondary)
                Text(title).font(.headline).lineLimit(2)
            }
            Button("立即播放") { player.next() }.buttonStyle(.borderedProminent).tint(Theme.accent)
            Button { player.dismissUpNext() } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
        }
        .foregroundStyle(.white).padding(14).frame(maxWidth: 380)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Playback statistics overlay (Infuse PlaybackHUDStatistics, ⌃⌘I).
private struct HUDView: View {
    @EnvironmentObject var player: PlayerController

    var body: some View {
        let s = player.stats
        VStack(alignment: .leading, spacing: 3) {
            row("容器", "\(s.container) · \(s.demuxer)")
            row("视频", s.videoInfo)
            row("解码", "\(s.videoDecoder)\(s.renderPath == "AVSampleBufferDisplayLayer" ? "（系统管理）" : s.hardwareDecoding ? "（硬件）" : "（软件）")\(s.fallbackReason.map { " · \($0)" } ?? "")")
            row("渲染", "\(s.renderPath) · \(s.hdr) · \(s.hdrOutputStatus)")
            row("帧率", String(format: "%.3f fps · 丢帧 %d / %d", s.sourceFPS, s.droppedFrames, s.presentedFrames))
            row("音频", s.audioInfo)
            row("输出", "\(s.audioDevice) · Atmos \(s.atmosStatus)")
            if let a = s.audioOutput {
                row("音频供数", "\(a.mode) · \(a.channels) 声道 · \(a.sampleRate) Hz · \(a.buffersEnqueued) 帧")
                row("空间音频", "\(a.spatialAudioMode) · \(a.spatialAudioRoute)")
                row("音频状态", String(format: "峰值 %.3f · RMS %.3f · 自动清空 %d 次", a.lastPeak, a.lastRMS, a.automaticFlushes))
                if let error = a.error { row("音频错误", error) }
            }
            row("字幕", s.subtitleInfo.isEmpty ? "无" : s.subtitleInfo)
            row("缓冲", String(format: "%.1f 秒 · 重缓冲 %d 次", s.bufferedSeconds, s.bufferReloads))
            if s.networkBytes > 0 { row("网络", networkSummary(s)) }
            if s.cacheMemoryBytes > 0 || s.cacheDiskBytes > 0 {
                row("缓存", "内存 \(formatBytes(s.cacheMemoryBytes)) · 磁盘 \(formatBytes(s.cacheDiskBytes)) · 磁盘命中 \(s.cacheDiskHits)")
            }
            row("播放方式", player.playMethod)
            if !s.videoRouteReason.isEmpty { row("视频路由", s.videoRouteReason) }
            if !s.audioRouteReason.isEmpty { row("音频路由", s.audioRouteReason) }
        }
        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white)
        .padding(12).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 560, alignment: .leading)
    }

    private func networkSummary(_ s: PlaybackStats) -> String {
        var parts = [
            formatBytes(s.networkBytes),
            "\(formatBytes(Int64(s.networkThroughput)))/s",
            "预读 \(formatBytes(s.cacheAhead))",
            "请求 \(s.httpRequests)",
            "重连 \(s.httpReconnects)",
        ]
        if s.httpRateLimits > 0 { parts.append("限速 \(s.httpRateLimits)") }
        if s.cacheReFetches > 0 { parts.append("重下 \(s.cacheReFetches)") }
        return parts.joined(separator: " · ")
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) { Text(k).foregroundStyle(.orange).frame(width: 64, alignment: .leading); Text(v).lineLimit(2) }
    }
}
