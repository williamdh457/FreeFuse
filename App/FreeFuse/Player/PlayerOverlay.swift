import AppKit
import AVKit
import FuseCore
import SwiftUI

/// SwiftUI chrome drawn above the Metal video layer, laid out like Infuse 8 for macOS:
/// "✕" close top-left, a floating glass transport bar at the bottom center, and the
/// two-pane dark Advanced Options panel (⌘S).
struct PlayerOverlay: View {
    @EnvironmentObject var player: PlayerController
    @State private var hovering = false

    var body: some View {
        ZStack {
            // Click to toggle play, double-click for full screen (Infuse behaviour).
            Color.clear.contentShape(Rectangle())
                .onTapGesture(count: 2) { player.toggleFullScreen() }
                .onTapGesture { if player.showSettings { withAnimation { player.showSettings = false } } else { player.togglePlay() } }

            if player.isBuffering && player.errorMessage == nil {
                ProgressView().controlSize(.large).tint(.white)
            }
            if let err = player.errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 40)).foregroundStyle(.yellow)
                    Text(err).foregroundStyle(.white).multilineTextAlignment(.center).frame(maxWidth: 520)
                    if !player.alternatives.isEmpty {
                        Text("改用其他来源").font(.headline).foregroundStyle(.white).padding(.top, 4)
                        ForEach(player.alternatives, id: \.0.id) { pair in
                            Button { player.playAlternative(pair.0) } label: { Label(pair.1, systemImage: "play.fill").frame(minWidth: 260) }
                                .buttonStyle(.borderedProminent).tint(Theme.accent)
                        }
                    }
                    Button("关闭") { player.close() }.keyboardShortcut(.cancelAction)
                }
                .padding(30).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 16))
            }

            VStack(spacing: 0) {
                // Windowed mode has the persistent status strip above; full screen floats the same info.
                if player.isFullScreen, player.controlsVisible || !player.isPlaying {
                    TopBar().transition(.opacity)
                }
                Spacer()
                HStack(alignment: .bottom) {
                    Spacer()
                    VStack(alignment: .trailing, spacing: 10) {
                        if let seg = player.skipSegment { SkipButton(offer: seg) }
                        if let countdown = player.upNextCountdown, let title = player.upNextTitle { UpNextCard(title: title, seconds: countdown) }
                    }
                }
                .padding(.horizontal, 30).padding(.bottom, player.controlsVisible ? 12 : 40)
            }

            // The transport is a free-floating dock: drag it anywhere in the window (position remembered),
            // double-click its background to bring it back to the default spot.
            GeometryReader { geo in
                if player.controlsVisible || !player.isPlaying {
                    let width = min(560, max(320, geo.size.width - 120))
                    let centre = ControlBar.centre(for: player.dockAnchor, size: geo.size, width: width)
                    ControlBar(size: geo.size, width: width)
                        .position(centre)
                        .transition(.opacity)
                }
            }

            if let toast = player.toast {
                VStack {
                    Text(toast).font(.callout.weight(.medium)).foregroundStyle(.white).padding(.horizontal, 16).padding(.vertical, 9)
                        .background(.black.opacity(0.55), in: Capsule()).background(.ultraThinMaterial, in: Capsule()).padding(.top, 70)
                    Spacer()
                }.transition(.opacity).allowsHitTesting(false)
            }
            if player.showHUD { HStack { HUDView(); Spacer() }.frame(maxHeight: .infinity, alignment: .top).padding(.top, 60).padding(.leading, 20) }

            if player.showSettings {
                // Sized to the window: never covers the transport bar, never wider than the video.
                GeometryReader { geo in
                    AdvancedOptionsPanel()
                        .frame(width: min(640, geo.size.width - 48), height: max(240, min(560, geo.size.height - (player.controlsVisible ? 200 : 110))))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .padding(.top, player.isFullScreen ? 24 : 56).padding(.trailing, 24)
                }
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: player.controlsVisible)
        .onContinuousHover { phase in
            if case .active = phase { player.flashControls() }
        }
        // The picture (and its chrome) runs under the titlebar: no white strip above the video.
        .ignoresSafeArea()
        .coordinateSpace(name: "playerRoot")
        .preferredColorScheme(.dark)
    }
}

private struct TopBar: View {
    @EnvironmentObject var player: PlayerController
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // Full screen hides the traffic lights, so Infuse's "✕ 关闭" capsule appears instead.
            Button { player.close() } label: {
                Label("关闭", systemImage: "xmark").font(.system(size: 13, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 6)
            }
            .buttonStyle(.plain).background(.ultraThinMaterial, in: Capsule())
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    if let b = player.episodeBadge {
                        Text(b.code).font(.system(size: 12, weight: .bold, design: .rounded)).monospacedDigit()
                        if let total = b.total {
                            Text("\(b.episode)/\(total)").font(.system(size: 11, weight: .medium)).foregroundStyle(.white.opacity(0.55)).monospacedDigit()
                        }
                        Text("·").foregroundStyle(.white.opacity(0.3))
                    }
                    Text(player.title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                }
                if let line = secondLine {
                    Text(line).font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55)).lineLimit(1).truncationMode(.middle)
                }
            }
            Spacer()
            if !player.playMethod.isEmpty && player.playMethod != "DirectPlay" {
                Text(player.playMethod == "Transcode" ? "转码" : player.playMethod).font(.caption.bold()).padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.orange.opacity(0.8), in: Capsule())
            }
            if player.rate != 1 { Text(String(format: "%.2g×", player.rate)).font(.caption.bold().monospacedDigit()) }
        }
        .foregroundStyle(.white)
        .padding(.top, 34).padding(.leading, 20).padding(.trailing, 20).padding(.bottom, 30)
        .background(LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom).allowsHitTesting(false))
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

/// Persistent strip at the top of the player window (windowed mode): the traffic lights sit on its left,
/// episode code / title follow, and the file name appears on the right for a few seconds.
struct PlayerStatusBar: View {
    @EnvironmentObject var player: PlayerController
    var body: some View {
        HStack(spacing: 9) {
            if let b = player.episodeBadge {
                Text(b.code).font(.system(size: 11, weight: .bold, design: .rounded)).monospacedDigit()
                if let total = b.total {
                    Text("\(b.episode)/\(total)").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).monospacedDigit()
                }
                Text("·").foregroundStyle(.tertiary)
            }
            Text(player.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            if let episodeTitle {
                Text(episodeTitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 12)
            if player.showFileName, let f = player.fileName, !f.isEmpty, f != player.title {
                Text(f).font(.system(size: 10.5)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
            }
            if player.rate != 1 {
                Text(String(format: "%.2g×", player.rate)).font(.system(size: 10.5).bold().monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.white)
        .padding(.leading, 78).padding(.trailing, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(Color(white: 0.10))
        .overlay(alignment: .bottom) { Rectangle().fill(.red).frame(height: 2) }
        .overlay(alignment: .top) { Rectangle().fill(.green).frame(height: 2) }
    }

    private var episodeTitle: String? {
        if player.episodeBadge != nil {
            let tail = player.subtitle.split(separator: "·").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            return tail.isEmpty ? nil : tail
        }
        return player.subtitle.isEmpty ? nil : player.subtitle
    }
}

/// Floating transport dock: scrubber, previous / play / next, settings. The whole dock can be dragged
/// anywhere in the window; its centre is stored as a fraction of the window size.
struct ControlBar: View {
    @EnvironmentObject var player: PlayerController
    let size: CGSize
    let width: CGFloat
    /// Pointer offset from the dock centre, captured once per drag so the dock follows the cursor 1:1.
    @State private var grab: CGSize?

    var body: some View {
        VStack(spacing: 9) {
            // Grab strip across the dock's top edge: the whole width is draggable, not just the 4 pt bar.
            Capsule().fill(.white.opacity(0.22)).frame(width: 32, height: 4)
                .frame(maxWidth: .infinity)
                .frame(height: 12)
                .contentShape(Rectangle())
                .gesture(drag)
                .onTapGesture(count: 2) { player.resetDock() }
                .help("拖动这个 dock；双击回到默认位置")
            Scrubber()
            ZStack {
                // Transport sits on the dock's centre line; settings hugs the trailing edge.
                HStack(spacing: 38) {
                    barButton("backward.end.fill") { player.previous() }
                    barButton(player.isPlaying ? "pause.fill" : "play.fill", size: 24) { player.togglePlay() }
                    barButton("forward.end.fill") { player.next() }
                }
                HStack {
                    Spacer(minLength: 0)
                    barButton("gearshape.fill") { withAnimation { player.showSettings.toggle() } }
                }
            }
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .frame(width: width)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.12)))
                .shadow(radius: 18)
                .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .gesture(drag)
                .onTapGesture(count: 2) { player.resetDock() }
        }
    }

    /// Dragging the grip or any empty part of the dock moves it; the scrubber keeps its own drag.
    /// The gesture lives in the window's coordinate space: reading it in the dock's own space made the
    /// dock chase its own movement and jitter.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("playerRoot"))
            .onChanged { v in
                let centre = ControlBar.centre(for: player.dockAnchor, size: size, width: width)
                if grab == nil { grab = CGSize(width: v.startLocation.x - centre.x, height: v.startLocation.y - centre.y) }
                guard let grab else { return }
                let target = CGPoint(x: (v.location.x - grab.width) / max(size.width, 1),
                                     y: (v.location.y - grab.height) / max(size.height, 1))
                player.moveDock(to: clamp(target))
            }
            .onEnded { _ in grab = nil }
    }

    /// Where the dock actually sits for an anchor, clamped so the whole dock stays on screen.
    static func centre(for anchor: CGPoint, size: CGSize, width: CGFloat) -> CGPoint {
        let half = width / 2 + 16
        let x = min(max(anchor.x * size.width, half), max(half, size.width - half))
        let y = min(max(anchor.y * size.height, 46), max(46, size.height - 46))
        return CGPoint(x: x, y: y)
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        let half = (width / 2 + 16) / max(size.width, 1)
        let marginY = 60 / max(size.height, 1)
        return CGPoint(x: min(max(p.x, half), max(half, 1 - half)),
                       y: min(max(p.y, marginY), max(marginY, 1 - marginY)))
    }

    private func barButton(_ symbol: String, size: CGFloat = 17, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: NSImage(systemSymbolName: symbol, accessibilityDescription: nil) == nil ? "questionmark" : symbol)
                .font(.system(size: size, weight: .semibold)).frame(width: size + 10, height: size + 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(!enabled).opacity(enabled ? 1 : 0.35)
    }
}

/// Scrub bar with chapter ticks and live preview thumbnails (Infuse FCLivePreview).
struct Scrubber: View {
    @EnvironmentObject var player: PlayerController
    @State private var hoverX: CGFloat?
    @State private var dragging: Double?
    @State private var previewImage: CGImage?
    @State private var previewTime: Double = 0

    var body: some View {
        HStack(spacing: 12) {
            Text(formatTime(dragging ?? player.position)).font(.caption.monospacedDigit()).frame(minWidth: 52, alignment: .trailing)
            GeometryReader { geo in
                let w = geo.size.width
                let frac = player.duration > 0 ? (dragging ?? player.position) / player.duration : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25)).frame(height: 5)
                    Capsule().fill(.white).frame(width: max(0, min(w, w * frac)), height: 5)
                    ForEach(player.chapters.dropFirst()) { c in
                        if player.duration > 0 {
                            Rectangle().fill(.black.opacity(0.6)).frame(width: 2, height: 5).offset(x: w * c.start / player.duration)
                        }
                    }
                    Circle().fill(.white).frame(width: 13, height: 13).offset(x: max(0, min(w, w * frac)) - 6.5)
                        .opacity(hoverX != nil || dragging != nil ? 1 : 0)
                    if let x = hoverX ?? dragging.map({ CGFloat($0 / max(1, player.duration)) * w }) {
                        PreviewBubble(image: previewImage, time: previewTime, chapter: chapterTitle(at: previewTime))
                            .offset(x: min(max(0, x - 100), w - 200), y: -100)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 16).contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let p): hoverX = p.x; requestPreview(Double(p.x / w) * player.duration)
                    case .ended: hoverX = nil
                    }
                }
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        let t = Double(min(max(0, v.location.x), w) / w) * player.duration
                        dragging = t; requestPreview(t); player.flashControls()
                    }
                    .onEnded { _ in if let t = dragging { player.seek(to: t) }; dragging = nil })
            }
            .frame(height: 16)
            Text("-" + formatTime(max(0, player.duration - (dragging ?? player.position)))).font(.caption.monospacedDigit()).frame(minWidth: 58, alignment: .leading)
        }
    }

    private func chapterTitle(at t: Double) -> String? {
        player.chapters.last(where: { $0.start <= t })?.title
    }

    private func requestPreview(_ t: Double) {
        previewTime = t
        guard let gen = player.preview else { return }
        if let img = gen.cached(at: t) { previewImage = img; return }
        gen.request(at: t) { img, at in
            Task { @MainActor in if abs(at - previewTime) < 6 { previewImage = img } }
        }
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
            .frame(width: 200, height: 112).clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.4)))
            Text([formatTime(time), chapter].compactMap { $0 }.joined(separator: " · ")).font(.caption2.bold().monospacedDigit())
                .padding(.horizontal, 6).padding(.vertical, 2).background(.black.opacity(0.6), in: Capsule())
        }
        .frame(width: 200)
    }
}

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
                row("音频状态", String(format: "峰值 %.3f · RMS %.3f · 自动清空 %d 次", a.lastPeak, a.lastRMS, a.automaticFlushes))
                if let error = a.error { row("音频错误", error) }
            }
            row("字幕", s.subtitleInfo.isEmpty ? "无" : s.subtitleInfo)
            row("缓冲", String(format: "%.1f 秒 · 重缓冲 %d 次", s.bufferedSeconds, s.bufferReloads))
            if s.networkBytes > 0 { row("网络", "\(formatBytes(s.networkBytes)) · \(formatBytes(Int64(s.networkThroughput)))/s · 预读 \(formatBytes(s.cacheAhead))") }
            row("播放方式", player.playMethod)
            if !s.videoRouteReason.isEmpty { row("视频路由", s.videoRouteReason) }
            if !s.audioRouteReason.isEmpty { row("音频路由", s.audioRouteReason) }
        }
        .font(.system(size: 11, design: .monospaced)).foregroundStyle(.white)
        .padding(12).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .frame(maxWidth: 560, alignment: .leading)
    }
    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) { Text(k).foregroundStyle(.orange).frame(width: 64, alignment: .leading); Text(v).lineLimit(2) }
    }
}
