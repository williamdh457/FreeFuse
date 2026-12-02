import AppKit
import FuseCore
import SwiftUI

typealias AdvancedOptionsPanel = PlayerSidebarView

/// Infuse-clean + IINA-full-height translucent slide-in right sidebar for Quick Settings
/// (Video / Audio / Subtitles with drill-down subpages) and Playlist / Chapters / Bookmarks.
struct PlayerSidebarView: View {
    @EnvironmentObject var player: PlayerController
    @ObservedObject private var plugins = PluginManager.shared
    @Environment(\.openSettings) private var openSettings

    enum SettingsTab: String, CaseIterable {
        case video = "视频"
        case audio = "音频"
        case subtitles = "字幕"
        case plugins = "插件"
    }

    enum PlaylistTab: String, CaseIterable {
        case playlist = "播放列表"
        case chapters = "章节"
        case bookmarks = "书签"
    }

    enum SettingsSubpage: Equatable {
        case geometry
        case color
        case enhance
        case mediaInfo
        case audioEQ
        case audioAdvanced
        case subtitleStyle
        case danmaku

        var title: String {
            switch self {
            case .geometry: "画面几何与裁切"
            case .color: "画面调色"
            case .enhance: "画质增强与滤镜"
            case .mediaInfo: "媒体信息与诊断"
            case .audioEQ: "10 段音频均衡器"
            case .audioAdvanced: "输出设备与高级音频"
            case .subtitleStyle: "字幕样式与外观"
            case .danmaku: "弹幕（本地 XML）"
            }
        }

        var parentTab: SettingsTab {
            switch self {
            case .geometry, .color, .enhance, .mediaInfo: .video
            case .audioEQ, .audioAdvanced: .audio
            case .subtitleStyle, .danmaku: .subtitles
            }
        }
    }

    @State private var settingsTab: SettingsTab = .video
    @State private var playlistTab: PlaylistTab = .playlist
    @State private var activeSubpage: SettingsSubpage?

    private static let scrollTopAnchor = "sidebarTopAnchor"

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(.white.opacity(0.12)).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear
                            .frame(height: 0)
                            .id(Self.scrollTopAnchor)
                        if player.sidebar == .settings {
                            if player.usesExternalVideoOutput && settingsTab != .video && activeSubpage == nil {
                                Text("画中画 / AirPlay 下仅支持基础播放与部分视频/输出控制。")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                                    .padding(.top, 10)
                            }
                            if let subpage = activeSubpage {
                                subpageContent(subpage)
                            } else {
                                switch settingsTab {
                                case .video: videoMainView
                                case .audio: audioMainView
                                case .subtitles: subtitleMainView
                                case .plugins:
                                    ForEach(plugins.extensions.filter { [.subtitle, .danmaku, .panel].contains($0.descriptor.kind) }) { plugin in
                                        section(plugin.title) { PluginPlaybackExtensions(plugin: plugin).id(player.playbackEpoch) }
                                    }
                                }
                            }
                        } else if player.sidebar == .playlist {
                            VStack(alignment: .leading, spacing: 10) {
                                switch playlistTab {
                                case .playlist: playlistContent
                                case .chapters: chaptersContent
                                case .bookmarks: bookmarksContent
                                }
                            }
                            .padding(.top, 10)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 24)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: settingsTab) { _, _ in
                    activeSubpage = nil
                    proxy.scrollTo(Self.scrollTopAnchor, anchor: .top)
                }
                .onChange(of: activeSubpage) { _, _ in
                    proxy.scrollTo(Self.scrollTopAnchor, anchor: .top)
                }
                .onChange(of: playlistTab) { _, _ in
                    proxy.scrollTo(Self.scrollTopAnchor, anchor: .top)
                }
                .onChange(of: player.sidebar) { _, _ in
                    activeSubpage = nil
                    proxy.scrollTo(Self.scrollTopAnchor, anchor: .top)
                }
            }
        }
        .frame(width: PlayerOverlayLayout.sidebarWidth)
        .frame(maxHeight: .infinity)
        .font(.system(size: 12.5))
        .foregroundStyle(.white)
        .background(.ultraThinMaterial)
        .background(.black.opacity(0.48))
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.14)).frame(width: 1)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            if player.sidebar == .settings {
                if let subpage = activeSubpage {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { activeSubpage = nil }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                            Text(subpage.parentTab.rawValue)
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(Theme.accent)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    Text(subpage.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)
                } else {
                    Picker("", selection: $settingsTab) {
                        ForEach(SettingsTab.allCases.filter { tab in
                            tab != .plugins || settingsTab == .plugins || plugins.extensions.contains { [.subtitle, .danmaku, .panel].contains($0.descriptor.kind) }
                        }, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            } else {
                Picker("", selection: $playlistTab) {
                    ForEach(PlaylistTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { player.sidebar = .none }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 22, height: 22)
                    .background(.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
            .help("关闭侧边栏")
        }
        .padding(.horizontal, 12)
        .padding(.top, player.isFullScreen ? 14 : 10)
        .padding(.bottom, 10)
    }

    // MARK: - Subpage Router

    @ViewBuilder
    private func subpageContent(_ subpage: SettingsSubpage) -> some View {
        switch subpage {
        case .geometry: geometrySubpage
        case .color: colorSubpage
        case .enhance: enhanceSubpage
        case .mediaInfo: mediaInfoSubpage
        case .audioEQ: audioEQSubpage
        case .audioAdvanced: audioAdvancedSubpage
        case .subtitleStyle: subtitleStyleSubpage
        case .danmaku: danmakuSubpage
        }
    }

    // MARK: - Video Main Screen (Infuse-clean)

    private var geometrySummary: String? {
        var parts: [String] = []
        if abs(player.zoom - 1) > 0.001 { parts.append("\(Int((player.zoom * 100).rounded()))%") }
        if player.userRotation != 0 { parts.append("\(player.userRotation)°") }
        if player.flipHorizontal || player.flipVertical { parts.append("翻转") }
        if !player.cropInsets.isZero { parts.append("裁切") }
        if abs(player.verticalShift) > 0.001 || abs(player.horizontalShift) > 0.001 { parts.append("偏移") }
        return parts.isEmpty ? nil : parts.prefix(2).joined(separator: " · ")
    }

    private var enhanceSummary: String? {
        var parts: [String] = []
        if player.postProcess.animeMode != .off { parts.append(player.postProcess.animeMode.title) }
        if player.upscale == .on { parts.append("超分") }
        if player.ambient != .off { parts.append("环境光") }
        if player.postProcess.deband { parts.append("去色带") }
        if player.postProcess.sharpenCAS { parts.append("锐化") }
        if player.postProcess.denoiseLevel != .off { parts.append("降噪") }
        if player.postProcess.colorLUT != nil { parts.append("LUT") }
        if player.postProcess.customShaderPath != nil { parts.append("着色器") }
        if player.stereo3DMode != .automatic { parts.append("3D") }
        return parts.isEmpty ? nil : parts.prefix(2).joined(separator: " · ")
    }

    private var activeVideoStream: StreamInfo? {
        guard let streams = player.mediaInfo?.streams else { return nil }
        if let idx = player.engine?.tracks.video, streams.indices.contains(idx) {
            return streams[idx]
        }
        return streams.first(where: { $0.type == .video && !$0.isAttachedPic })
    }

    private var isCurrentVideoHDR: Bool {
        activeVideoStream?.color.isHDR == true
    }

    private var colorSummary: String? {
        var parts: [String] = []
        if isCurrentVideoHDR && !player.usesExternalVideoOutput {
            if player.prefs.hdrDisplayAdaptationValue == .darkRoomBoost { parts.append("暗场增强") }
            if abs(player.prefs.hdrBrightnessEV) > 1e-4 { parts.append(String(format: "%+.1fEV", player.prefs.hdrBrightnessEV)) }
            if player.prefs.hdrShadowLift > 1e-4 { parts.append("暗部+\(Int((player.prefs.hdrShadowLift * 100).rounded()))%") }
        }
        if !player.videoEqualizer.isIdentity { parts.append("已调色") }
        return parts.isEmpty ? nil : parts.prefix(2).joined(separator: " · ")
    }

    private var mediaInfoSummary: String? {
        guard let v = activeVideoStream else {
            return nil
        }
        let res = v.width >= 3800 ? "4K" : (v.width >= 1900 ? "1080p" : "\(v.height)p")
        let hdr = v.color.hdrLabel
        if !hdr.isEmpty && hdr != "SDR" {
            return "\(res) · \(hdr)"
        }
        return res
    }

    @ViewBuilder
    private var videoMainView: some View {
        if let dm = player.discMenu, dm.hasInteractiveMenus {
            section("光盘交互菜单") {
                HStack(spacing: 6) {
                    pill("主菜单", selected: player.isInDiscMenu) { player.openDiscTopMenu() }
                    pill("弹出菜单", selected: false) { player.openDiscPopupMenu() }
                    pill("返回", selected: false) { player.sendDiscMenuKey(.back) }
                }
                HStack(spacing: 6) {
                    pill("←", selected: false) { player.sendDiscMenuKey(.left) }
                    pill("↑", selected: false) { player.sendDiscMenuKey(.up) }
                    pill("确定", selected: false) { player.sendDiscMenuKey(.activate) }
                    pill("↓", selected: false) { player.sendDiscMenuKey(.down) }
                    pill("→", selected: false) { player.sendDiscMenuKey(.right) }
                }
                if !dm.menuStatusText.isEmpty {
                    Text(dm.menuStatusText).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }

        section("播放速度") {
            pillGrid([0.5, 1.0, 1.25, 1.5, 2.0], columns: 5) { r in
                pill(r == 1 ? "1×" : String(format: "%.2g×", r), selected: abs(player.rate - r) < 0.01) {
                    player.setRate(r)
                }
            }
            sliderRow(
                title: "细调",
                valueText: abs(player.rate - 1) < 0.01 ? "1.0×" : String(format: "%.2g×", player.rate),
                value: Binding(get: { player.rate }, set: { player.setRate($0) }),
                range: 0.25...4.0,
                step: 0.05,
                reset: abs(player.rate - 1) > 0.01 ? { player.setRate(1.0) } : nil
            )
        }

        section("画面缩放与比例") {
            pillGrid(VideoGravity.allCases, columns: 3) { g in
                pill(gravityTitle(g), selected: player.gravity == g) { player.setGravity(g) }
            }
            pillGrid(AspectOverride.allCases, columns: 3) { a in
                pill(aspectTitle(a), selected: player.aspect == a) { player.setAspect(a) }
            }
        }

        section("画质与输出") {
            VStack(alignment: .leading, spacing: 5) {
                Text("去隔行").font(.caption).foregroundStyle(.secondary)
                pillGrid(DeinterlaceMode.allCases, columns: 4) { d in
                    pill(deinterlaceTitle(d), selected: player.deinterlace == d) { player.setDeinterlace(d) }
                }
            }

            Toggle("HDR 输出", isOn: Binding(
                get: { player.prefs.hdrEnabled },
                set: {
                    var p = player.prefs; p.hdrEnabled = $0; player.prefs = p
                    player.syncRenderSettings()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle("杜比视界", isOn: Binding(
                get: { player.prefs.dolbyVision },
                set: {
                    var p = player.prefs; p.dolbyVision = $0; player.prefs = p
                    player.syncRenderSettings()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            if isCurrentVideoHDR {
                VStack(alignment: .leading, spacing: 5) {
                    Text("HDR 暗场适配").font(.caption).foregroundStyle(.secondary)
                    pillGrid(HDRDisplayAdaptation.allCases, columns: 3) { mode in
                        pill(mode.title, selected: player.prefs.hdrDisplayAdaptationValue == mode) {
                            player.setHDRDisplayAdaptation(mode)
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                pill(player.floatOnTop ? "已置顶" : "置顶", selected: player.floatOnTop) { player.toggleFloat() }
                pill("画中画", selected: player.pictureInPictureActive) { player.togglePiP() }
                pill(player.isFullScreen ? "退出全屏" : "全屏", selected: player.isFullScreen) { player.toggleFullScreen() }
                RoutePicker(controller: player.airPlay)
                    .frame(width: 26, height: 24)
                    .background(player.airPlayActive ? Theme.accent.opacity(0.35) : .white.opacity(0.1),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help("AirPlay / 隔空播放")
            }
        }

        subpageListSection {
            subpageRow("画面几何与裁切", detail: geometrySummary, destination: .geometry)
            subpageRow("画面调色", detail: colorSummary, destination: .color)
            subpageRow("画质增强与滤镜", detail: enhanceSummary, destination: .enhance)
            subpageRow("媒体信息与诊断", detail: mediaInfoSummary, destination: .mediaInfo, highlightDetail: false)
        }

        openGlobalSettingsButton("打开全局「视频」偏好设置…", category: .video)
    }

    // MARK: - Video Subpages

    @ViewBuilder
    private var geometrySubpage: some View {
        section("缩放与位移") {
            sliderRow(
                title: "缩放",
                valueText: "\(Int((player.zoom * 100).rounded()))%",
                value: Binding(get: { player.zoom }, set: { player.setZoom($0) }),
                range: 1.0...2.5,
                step: 0.05,
                reset: player.zoom != 1 ? { player.setZoom(1) } : nil
            )
            sliderRow(
                title: "垂直偏移",
                valueText: player.verticalShift == 0 ? "0%" : String(format: "%+.0f%%", player.verticalShift * 100),
                value: Binding(get: { player.verticalShift }, set: { player.setVerticalShift($0) }),
                range: -1.0...1.0,
                step: 0.05,
                reset: player.verticalShift != 0 ? { player.setVerticalShift(0) } : nil
            )
            sliderRow(
                title: "水平偏移",
                valueText: player.horizontalShift == 0 ? "0%" : String(format: "%+.0f%%", player.horizontalShift * 100),
                value: Binding(get: { player.horizontalShift }, set: { player.setHorizontalShift($0) }),
                range: -1...1,
                step: 0.05,
                reset: player.horizontalShift != 0 ? { player.setHorizontalShift(0) } : nil
            )
        }

        section("旋转与翻转") {
            HStack(spacing: 5) {
                pill("旋转 \(player.userRotation)°", selected: player.userRotation != 0) { player.rotateVideoClockwise() }
                pill("水平翻转", selected: player.flipHorizontal) { player.toggleFlipHorizontal() }
                pill("垂直翻转", selected: player.flipVertical) { player.toggleFlipVertical() }
            }
            if player.userRotation != 0 || player.flipHorizontal || player.flipVertical {
                Button("重置旋转与翻转") { player.resetVideoGeometry() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }

        section("自由裁切（上 / 下 / 左 / 右）") {
            VStack(spacing: 8) {
                cropSlider(title: "上边缘", value: Binding(
                    get: { player.cropInsets.top },
                    set: { var c = player.cropInsets; c.top = $0; player.setCropInsets(c) }
                ))
                cropSlider(title: "下边缘", value: Binding(
                    get: { player.cropInsets.bottom },
                    set: { var c = player.cropInsets; c.bottom = $0; player.setCropInsets(c) }
                ))
                cropSlider(title: "左边缘", value: Binding(
                    get: { player.cropInsets.left },
                    set: { var c = player.cropInsets; c.left = $0; player.setCropInsets(c) }
                ))
                cropSlider(title: "右边缘", value: Binding(
                    get: { player.cropInsets.right },
                    set: { var c = player.cropInsets; c.right = $0; player.setCropInsets(c) }
                ))
                if !player.cropInsets.isZero {
                    Button("重置自由裁切") { player.resetCropInsets() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)
        }

        section("窗口大小") {
            HStack(spacing: 6) {
                pill("50%", selected: false) { player.resizeWindow(scale: 0.5) }
                pill("100%", selected: false) { player.resizeWindow(scale: 1.0) }
                pill("200%", selected: false) { player.resizeWindow(scale: 2.0) }
                pill("适应屏幕", selected: false) { player.fitWindowToScreen() }
            }
        }
    }

    @ViewBuilder
    private var colorSubpage: some View {
        section("HDR 亮度与暗部（持久记忆）") {
            VStack(alignment: .leading, spacing: 5) {
                Text("HDR 暗场适配").font(.caption).foregroundStyle(.secondary)
                pillGrid(HDRDisplayAdaptation.allCases, columns: 3) { mode in
                    pill(mode.title, selected: player.prefs.hdrDisplayAdaptationValue == mode) {
                        player.setHDRDisplayAdaptation(mode)
                    }
                }
            }
            sliderRow(
                title: "HDR 亮度增益",
                valueText: String(format: "%+.2f EV", player.prefs.hdrBrightnessEV),
                value: Binding(get: { player.prefs.hdrBrightnessEV }, set: { player.setHDRBrightnessEV($0) }),
                range: -1.0...1.5, step: 0.05,
                reset: abs(player.prefs.hdrBrightnessEV) > 1e-4 ? { player.setHDRBrightnessEV(0) } : nil
            )
            sliderRow(
                title: "暗部细节提升",
                valueText: "\(Int((player.prefs.hdrShadowLift * 100).rounded()))%",
                value: Binding(get: { player.prefs.hdrShadowLift }, set: { player.setHDRShadowLift($0) }),
                range: 0.0...1.0, step: 0.05,
                reset: player.prefs.hdrShadowLift > 1e-4 ? { player.setHDRShadowLift(0) } : nil
            )
            if player.prefs.hdrDisplayAdaptationValue != .balanced || abs(player.prefs.hdrBrightnessEV) > 1e-4 || player.prefs.hdrShadowLift > 1e-4 {
                Button("重置 HDR 亮度与暗部") { player.resetHDRTuning() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Text("锚定纯黑不发灰，跨集自动记忆；仅影响 HDR / 杜比视界片源。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        section("实时画面调色") {
            sliderRow(
                title: "亮度",
                valueText: String(format: "%+.2f", player.videoEqualizer.brightness),
                value: Binding(get: { Double(player.videoEqualizer.brightness) }, set: { var eq = player.videoEqualizer; eq.brightness = Float($0); player.setVideoEqualizer(eq) }),
                range: -0.5...0.5, step: 0.02,
                reset: abs(player.videoEqualizer.brightness) > 1e-4 ? { var eq = player.videoEqualizer; eq.brightness = 0; player.setVideoEqualizer(eq) } : nil
            )
            sliderRow(
                title: "对比度",
                valueText: String(format: "%.2f", player.videoEqualizer.contrast),
                value: Binding(get: { Double(player.videoEqualizer.contrast) }, set: { var eq = player.videoEqualizer; eq.contrast = Float($0); player.setVideoEqualizer(eq) }),
                range: 0.5...1.5, step: 0.02,
                reset: abs(player.videoEqualizer.contrast - 1) > 1e-4 ? { var eq = player.videoEqualizer; eq.contrast = 1; player.setVideoEqualizer(eq) } : nil
            )
            sliderRow(
                title: "饱和度",
                valueText: String(format: "%.2f", player.videoEqualizer.saturation),
                value: Binding(get: { Double(player.videoEqualizer.saturation) }, set: { var eq = player.videoEqualizer; eq.saturation = Float($0); player.setVideoEqualizer(eq) }),
                range: 0.0...2.0, step: 0.05,
                reset: abs(player.videoEqualizer.saturation - 1) > 1e-4 ? { var eq = player.videoEqualizer; eq.saturation = 1; player.setVideoEqualizer(eq) } : nil
            )
            sliderRow(
                title: "伽马",
                valueText: String(format: "%.2f", player.videoEqualizer.gamma),
                value: Binding(get: { Double(player.videoEqualizer.gamma) }, set: { var eq = player.videoEqualizer; eq.gamma = Float($0); player.setVideoEqualizer(eq) }),
                range: 0.5...2.0, step: 0.05,
                reset: abs(player.videoEqualizer.gamma - 1) > 1e-4 ? { var eq = player.videoEqualizer; eq.gamma = 1; player.setVideoEqualizer(eq) } : nil
            )
            sliderRow(
                title: "色调",
                valueText: String(format: "%+.0f°", player.videoEqualizer.hue),
                value: Binding(get: { Double(player.videoEqualizer.hue) }, set: { var eq = player.videoEqualizer; eq.hue = Float($0); player.setVideoEqualizer(eq) }),
                range: -180...180, step: 5,
                reset: abs(player.videoEqualizer.hue) > 1e-2 ? { var eq = player.videoEqualizer; eq.hue = 0; player.setVideoEqualizer(eq) } : nil
            )
            if !player.videoEqualizer.isIdentity {
                Button("重置全部调色") { player.resetVideoEqualizer() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var enhanceSubpage: some View {
        if player.usesExternalVideoOutput {
            Text("当前处于画中画 / AirPlay 系统视频输出，Metal 画质增强、后处理与 3D 转 2D 暂不可用。")
                .font(.caption2)
                .foregroundStyle(.orange)
                .padding(.top, 10)
        } else if player.usesSystemVideoOutput {
            Text("当前由系统视频层直出；开启以下 Metal 画质增强或滤镜时将自动切回 Metal 管线。")
                .font(.caption2)
                .foregroundStyle(.orange)
                .padding(.top, 10)
        }

        section("AI 超分与环境光") {
            VStack(alignment: .leading, spacing: 5) {
                Text("AI 超分 (MetalFX)").font(.caption).foregroundStyle(.secondary)
                pillGrid(UpscaleMode.allCases, columns: 3) { u in
                    pill(upscaleTitle(u), selected: player.upscale == u) { player.setUpscale(u) }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("环境光模式").font(.caption).foregroundStyle(.secondary)
                pillGrid(AmbientMode.allCases, columns: 3) { a in
                    pill(ambientTitle(a), selected: player.ambient == a) { player.setAmbient(a) }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("3D 转 2D").font(.caption).foregroundStyle(.secondary)
                pillGrid(Stereo3DMode.allCases, columns: 2) { mode in
                    pill(mode.title, selected: player.stereo3DMode == mode) { player.setStereo3DMode(mode) }
                }
            }
        }
        .disabled(player.usesExternalVideoOutput)
        .opacity(player.usesExternalVideoOutput ? 0.5 : 1)

        section("二次元画质增强") {
            pillGrid(AnimeEnhancementMode.allCases, columns: 3) { mode in
                pill(mode.title, selected: player.postProcess.animeMode == mode) {
                    player.setAnimeMode(mode)
                }
            }
            Text("实时线条增强与降噪去振铃，可随时关闭恢复原片。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .disabled(player.usesExternalVideoOutput)
        .opacity(player.usesExternalVideoOutput ? 0.5 : 1)

        section("后处理与自定义着色器") {
            VStack(alignment: .leading, spacing: 5) {
                Text("轻量空间降噪").font(.caption).foregroundStyle(.secondary)
                pillGrid(DenoiseLevel.allCases, columns: 4) { level in
                    pill(level.title, selected: player.postProcess.denoiseLevel == level) {
                        player.setDenoiseLevel(level)
                    }
                }
            }

            Toggle("去色带 (Deband)", isOn: Binding(
                get: { player.postProcess.deband },
                set: { player.setDeband($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            if player.postProcess.deband {
                sliderRow(
                    title: "去色带强度",
                    valueText: "\(Int((player.postProcess.debandStrength * 100).rounded()))%",
                    value: Binding(
                        get: { Double(player.postProcess.debandStrength) },
                        set: { player.setDeband(true, strength: Float($0)) }
                    ),
                    range: 0.1...1.0, step: 0.05
                )
            }

            Toggle("自研对比度自适应锐化 (CAS)", isOn: Binding(
                get: { player.postProcess.sharpenCAS },
                set: { player.setSharpenCAS($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            if player.postProcess.sharpenCAS {
                sliderRow(
                    title: "自研 CAS 锐化强度",
                    valueText: "\(Int((player.postProcess.casStrength * 100).rounded()))%",
                    value: Binding(
                        get: { Double(player.postProcess.casStrength) },
                        set: { player.setSharpenCAS(true, strength: Float($0)) }
                    ),
                    range: 0.1...1.0, step: 0.05
                )
            }

            HStack(spacing: 6) {
                pill(player.postProcess.customShaderPath == nil ? "载入 .metal 着色器…" : "更换着色器…",
                     selected: player.postProcess.customShaderPath != nil) {
                    player.pickCustomShader()
                }
                if player.postProcess.customShaderPath != nil {
                    pill("清除", selected: false) { player.clearCustomShader() }
                }
            }
            if let path = player.postProcess.customShaderPath {
                Text((path as NSString).lastPathComponent).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if let err = player.customShaderError ?? player.videoView.lastCustomShaderError {
                Text("着色器错误：\(err)").font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
            if player.postProcess.hasGeneralPasses, let err = player.postProcessError ?? player.videoView.lastPostProcessError {
                Text("后处理错误：\(err)").font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
        }
        .disabled(player.usesExternalVideoOutput)
        .opacity(player.usesExternalVideoOutput ? 0.5 : 1)

        section("3D LUT 调色") {
            HStack(spacing: 6) {
                pill(player.postProcess.colorLUT == nil ? "导入 .cube…" : "更换 .cube…", selected: false) {
                    player.importColorLUT()
                }
                if player.postProcess.colorLUT != nil {
                    pill("清除", selected: false) { player.clearColorLUT() }
                }
                if player.colorLUTImporting { ProgressView().controlSize(.small) }
            }
            .disabled(player.colorLUTImporting)
            if let selection = player.postProcess.colorLUT {
                Text(selection.name).font(.caption).lineLimit(1)
                sliderRow(title: "调色强度",
                          valueText: "\(Int((player.postProcess.colorLUTAmount * 100).rounded()))%",
                          value: Binding(get: { Double(player.postProcess.colorLUTAmount) },
                                         set: { player.setColorLUTAmount($0) }),
                          range: 0...1, step: 0.05)
            }
            Text("仅用于本机 SDR 片源；HDR、画中画和 AirPlay 时自动跳过。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let error = player.colorLUTError {
                Text(error).font(.caption2).foregroundStyle(.red)
            }
        }

        openGlobalSettingsButton("更多 HDR 映射 / FEL / ICC 设置…", category: .video)
    }

    @ViewBuilder
    private var mediaInfoSubpage: some View {
        section("实时播放统计") {
            Toggle("在画面左上角显示统计浮窗（快捷键 I）", isOn: Binding(
                get: { player.showHUD },
                set: { on in if on != player.showHUD { player.perform(.hud) } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        section("流信息与诊断") {
            MediaInfoList()
        }
    }

    // MARK: - Audio Main Screen (Infuse-clean)

    private var audioEQSummary: String? {
        guard !player.audioEqualizer.isFlat else { return nil }
        if let preset = AudioEqualizer.Preset.allCases.first(where: { AudioEqualizer(preset: $0) == player.audioEqualizer }) {
            return preset.title
        }
        return "自定义"
    }

    private var audioAdvancedSummary: String? {
        if let uid = player.selectedAudioDeviceUID,
           let dev = player.audioOutputDevices.first(where: { $0.uid == uid }) {
            return dev.name
        }
        let surround = HeadphoneSurroundMode(rawValue: player.prefs.headphoneSurround) ?? .off
        if surround != .off { return surround.title }
        if (player.engine?.audioFilters.settings.centerBoostDB ?? 0) > 0.05 { return "对白增强" }
        return nil
    }

    @ViewBuilder
    private var audioMainView: some View {
        section("音轨") {
            VStack(spacing: 4) {
                ForEach(player.audioOptions) { t in
                    trackRow(t.title, detail: t.detail, checked: t.audioIndex == player.selectedAudio) {
                        if let i = t.audioIndex, i >= 0 { player.selectAudio(i) }
                    }
                }
                Button { player.loadExternalAudio() } label: {
                    Label("添加外挂音轨…", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }

        section("音频延迟") {
            sliderRow(
                title: "同步偏移",
                valueText: abs(player.audioDelay) < 0.005 ? "0 ms" : String(format: "%+.0f ms", player.audioDelay * 1000),
                value: Binding(get: { player.audioDelay }, set: { player.setAudioDelay($0) }),
                range: -5...5,
                step: 0.05,
                reset: abs(player.audioDelay) > 0.005 ? { player.setAudioDelay(0) } : nil
            )
            HStack(spacing: 5) {
                pill("-50 ms", selected: false) { player.setAudioDelay(player.audioDelay - 0.05) }
                pill("归零", selected: abs(player.audioDelay) < 0.005) { player.setAudioDelay(0) }
                pill("+50 ms", selected: false) { player.setAudioDelay(player.audioDelay + 0.05) }
            }
            if player.wirelessAudioCompensation > 0 {
                Text(String(format: "已自动补偿无线延迟 %.0f ms", player.wirelessAudioCompensation * 1000))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }

        section("常用音效") {
            Toggle("夜间模式（压低爆炸声 · 突出人声）", isOn: Binding(
                get: { player.engine?.audioFilters.settings.nightMode ?? player.prefs.nightMode },
                set: { val in
                    var p = player.prefs; p.nightMode = val; player.prefs = p
                    if let e = player.engine {
                        var s = e.audioFilters.settings
                        s.nightMode = val
                        e.setAudioProcessing(s)
                    }
                    player.objectWillChange.send()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle("响度标准化（−16 LUFS）", isOn: Binding(
                get: { player.engine?.audioFilters.settings.normalize ?? player.prefs.loudnessNormalize },
                set: { val in
                    var p = player.prefs; p.loudnessNormalize = val; player.prefs = p
                    if let e = player.engine {
                        var s = e.audioFilters.settings
                        s.normalize = val
                        e.setAudioProcessing(s)
                    }
                    player.objectWillChange.send()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
        }

        subpageListSection {
            subpageRow("10 段音频均衡器", detail: audioEQSummary, destination: .audioEQ)
            subpageRow("输出设备与高级音频", detail: audioAdvancedSummary, destination: .audioAdvanced)
        }

        openGlobalSettingsButton("打开全局「音频」偏好设置…", category: .audio)
    }

    // MARK: - Audio Subpages

    @ViewBuilder
    private var audioEQSubpage: some View {
        section("音效预设") {
            pillGrid(AudioEqualizer.Preset.allCases, columns: 3) { preset in
                let active = player.audioEqualizer == AudioEqualizer(preset: preset)
                pill(preset.title, selected: active) { player.applyAudioEQPreset(preset) }
            }
        }

        section("10 频段调节") {
            ForEach(0..<10, id: \.self) { idx in
                let db = player.audioEqualizer.normalizedBands[idx]
                sliderRow(
                    title: "\(AudioEqualizer.bandLabels[idx]) Hz",
                    valueText: String(format: "%+.1f dB", db),
                    value: Binding(
                        get: { player.audioEqualizer.normalizedBands[idx] },
                        set: { val in
                            var eq = player.audioEqualizer
                            var bands = eq.normalizedBands
                            bands[idx] = val
                            eq.bands = bands
                            player.setAudioEqualizer(eq)
                        }
                    ),
                    range: -12...12,
                    step: 0.5
                )
            }
            if !player.audioEqualizer.isFlat {
                Button("重置为平坦") { player.applyAudioEQPreset(.flat) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var audioAdvancedSubpage: some View {
        section("音量与增强") {
            let maxVol = max(1.0, player.usesExternalVideoOutput ? 1.0 : player.prefs.volumeBoost)
            sliderRow(
                title: "音量",
                valueText: "\(Int((player.volume * 100).rounded()))%",
                value: Binding(get: { player.volume }, set: { player.setVolume($0) }),
                range: 0...maxVol,
                step: 0.05
            )
            pillGrid([1.0, 1.5, 2.0, 2.5, 3.0], columns: 5) { v in
                pill("\(Int(v * 100))%", selected: abs(player.volume - v) < 0.02) {
                    if player.prefs.volumeBoost < v { player.prefs.volumeBoost = v }
                    player.setVolume(v)
                }
            }
            let boostDB = player.engine?.audioFilters.settings.centerBoostDB ?? player.prefs.centerBoostDB
            sliderRow(
                title: "对白增强",
                valueText: boostDB == 0 ? "关" : String(format: "+%.1f dB", boostDB),
                value: Binding(
                    get: { player.engine?.audioFilters.settings.centerBoostDB ?? player.prefs.centerBoostDB },
                    set: { player.setCenterBoostDB($0) }
                ),
                range: 0...12,
                step: 0.5,
                reset: boostDB != 0 ? { player.setCenterBoostDB(0) } : nil
            )
            Toggle("变速不变调", isOn: Binding(
                get: { player.preserveAudioPitch },
                set: { player.setPreserveAudioPitch($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
        }

        section("音频输出设备") {
            if player.usesExternalVideoOutput {
                Text("画中画 / AirPlay 下由系统管理音频输出")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 4) {
                    trackRow("跟随系统默认", detail: nil, checked: player.selectedAudioDeviceUID == nil) {
                        player.selectAudioOutputDevice(nil)
                    }
                    ForEach(player.audioOutputDevices) { dev in
                        let khz = dev.currentSampleRate > 0 ? dev.currentSampleRate / 1000.0 : 0
                        let rateStr = khz == 0 ? "—" : (khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz))
                        let detail = [
                            PlayerController.audioTransportDisplayName(dev.transportType),
                            "\(dev.outputChannels)ch",
                            rateStr,
                            dev.isDefault ? "默认" : nil
                        ].compactMap { $0 }.joined(separator: " · ")
                        trackRow(dev.name, detail: detail, checked: player.selectedAudioDeviceUID == dev.uid) {
                            player.selectAudioOutputDevice(dev.uid)
                        }
                    }
                }
            }
        }

        section("声音输出与空间音频") {
            let spatialMode = SpatialAudioMode(rawValue: player.prefs.spatialAudioMode) ?? .automatic
            let surroundMode = HeadphoneSurroundMode(rawValue: player.prefs.headphoneSurround) ?? .off
            let channelMode = AudioChannelMixMode(rawValue: player.prefs.channelMixMode) ?? .normal

            VStack(spacing: 4) {
                ForEach(AudioOutputMode.allCases, id: \.self) { mode in
                    trackRow(mode.title, detail: nil, checked: player.prefs.audioOutputMode == mode.rawValue) {
                        player.prefs.audioOutputMode = mode.rawValue
                        player.engine?.setAudioOutputMode(mode)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("空间音频").font(.caption).foregroundStyle(.secondary)
                pillGrid(SpatialAudioMode.allCases, columns: 2) { mode in
                    pill(mode.title, selected: spatialMode == mode) {
                        player.setSpatialAudioMode(mode)
                    }
                }
            }
            .disabled(player.usesExternalVideoOutput)

            Text(spatialRouteHint(caps: player.spatialAudioCapabilities, mode: spatialMode, surround: surroundMode))
                .font(.caption2)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 5) {
                Text("耳机虚拟环绕").font(.caption).foregroundStyle(.secondary)
                pillGrid(HeadphoneSurroundMode.allCases, columns: 3) { mode in
                    pill(mode.title, selected: surroundMode == mode) {
                        player.setHeadphoneSurround(mode)
                    }
                }
            }
            .disabled(player.usesExternalVideoOutput)

            VStack(alignment: .leading, spacing: 5) {
                Text("声道模式").font(.caption).foregroundStyle(.secondary)
                pillGrid(AudioChannelMixMode.allCases, columns: 3) { mode in
                    pill(mode.title, selected: channelMode == mode) {
                        player.setChannelMixMode(mode)
                    }
                }
            }
            .disabled(player.usesExternalVideoOutput)
        }

        openGlobalSettingsButton("更多直通 / Hi-Fi DAC / 缩混设置…", category: .audio)
    }

    // MARK: - Subtitles Main Screen (Infuse-clean)

    private var subtitleStyleSummary: String? {
        if player.prefs.closedCaptionSelection != .off { return "CC" }
        if player.prefs.subtitleStyle != SubtitleStyle() { return "已自定义" }
        return nil
    }

    private var danmakuSummary: String? {
        if player.danmakuPath != nil {
            return player.danmakuVisible ? "开" : "已隐藏"
        }
        return player.availableSidecarDanmaku != nil ? "有同名文件" : nil
    }

    @ViewBuilder
    private func groupedSubtitleTracks(
        excluding excluded: SubtitleSource? = nil,
        selected: SubtitleSource?,
        onSelect: @escaping (SubtitleSource?) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            trackRow("关", detail: nil, checked: selected == nil) {
                onSelect(nil)
            }
            ForEach(SubtitleOrigin.allCases, id: \.self) { origin in
                let items = player.subtitleOptions(for: origin).filter { $0.source != excluded }
                if !items.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(origin.rawValue)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.5))
                            .padding(.top, 2)
                        ForEach(items) { t in
                            trackRow(t.title, detail: t.detail, checked: t.source == selected) {
                                onSelect(t.source)
                            }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var subtitleMainView: some View {
        section("主字幕（底部）") {
            Toggle("显示字幕", isOn: Binding(
                get: { player.subtitlesVisible },
                set: { val in if val != player.subtitlesVisible { player.toggleSubtitles() } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            groupedSubtitleTracks(selected: player.selectedSubtitle) { src in
                player.selectSubtitle(src)
            }
        }

        section("第二字幕") {
            Toggle("开启第二字幕", isOn: Binding(
                get: { player.secondarySubtitleEnabled },
                set: { player.setSecondarySubtitleEnabled($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            if player.secondarySubtitleEnabled {
                Picker("显示位置", selection: Binding(
                    get: { player.secondarySubtitleAtBottom },
                    set: { player.setSecondarySubtitleLayout(atBottom: $0) }
                )) {
                    Text("顶部（推荐）").tag(false)
                    Text("底部双行").tag(true)
                }
                .pickerStyle(.segmented)

                groupedSubtitleTracks(excluding: player.selectedSubtitle, selected: player.selectedSecondarySubtitle) { src in
                    player.selectSecondarySubtitle(src)
                }

                Button { player.loadExternalSecondarySubtitle() } label: {
                    Label("载入第二外挂字幕…", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }

        section("获取字幕") {
            HStack(spacing: 6) {
                Button { player.searchOnlineSubtitles() } label: {
                    HStack(spacing: 4) {
                        if player.onlineBusy {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "magnifyingglass").font(.caption)
                        }
                        Text("在线获取…").font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(Theme.accent.opacity(0.24), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(Theme.accent.opacity(0.4), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .disabled(player.onlineBusy)

                Button { player.loadExternalSubtitle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.badge.plus").font(.caption)
                        Text("载入外挂…").font(.caption.weight(.medium)).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
            }

            if let status = player.onlineStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            ForEach(player.onlineSubtitles.prefix(25)) { sub in
                trackRow(
                    "\(PlayerController.languageName(sub.language)) · \(sub.release.isEmpty ? sub.fileName : sub.release)",
                    detail: ["OpenSubtitles", sub.hashMatch ? "✓ 匹配" : nil, "下载 \(sub.downloads)", sub.hearingImpaired ? "SDH" : nil].compactMap { $0 }.joined(separator: " · "),
                    checked: player.externalSubtitlePath?.hasSuffix("/\(sub.id).srt") == true || player.externalSubtitlePath?.hasSuffix("/\(sub.id).ass") == true
                ) {
                    player.downloadOnlineSubtitle(sub, autoSync: false)
                }
            }
            ForEach(player.providerSubtitles.prefix(35)) { sub in
                trackRow(sub.fileName ?? sub.title,
                         detail: [sub.provider.title, sub.language, sub.hearingImpaired ? "SDH" : nil].compactMap { $0 }.joined(separator: " · "),
                         checked: player.selectedProviderSubtitleID == sub.id) {
                    player.downloadProviderSubtitle(sub)
                }
            }
        }

        section("字幕同步") {
            sliderRow(
                title: "时间偏移",
                valueText: String(format: "%+.1f 秒", player.subtitleDelay),
                value: Binding(get: { player.subtitleDelay }, set: { player.setSubtitleDelay($0) }),
                range: -30...30,
                step: 0.1,
                reset: abs(player.subtitleDelay) > 0.05 ? { player.setSubtitleDelay(0) } : nil
            )
            HStack(spacing: 5) {
                ForEach([-1.0, -0.5, 0.5, 1.0], id: \.self) { d in
                    pill(String(format: "%+.1f", d), selected: false) {
                        player.setSubtitleDelay(player.subtitleDelay + d)
                    }
                }
            }
            HStack {
                if player.syncBusy {
                    ProgressView().controlSize(.small)
                    Button("取消") { player.cancelSync() }.buttonStyle(.borderless)
                } else {
                    Button("根据音轨自动同步") { player.autoSyncSubtitles() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                Spacer()
            }
            if let status = player.syncStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }

        subpageListSection {
            subpageRow("字幕样式与外观", detail: subtitleStyleSummary, destination: .subtitleStyle)
            subpageRow("弹幕（本地 XML）", detail: danmakuSummary, destination: .danmaku)
        }

        openGlobalSettingsButton("打开全局「字幕与语言」设置…", category: .subtitles)
    }

    // MARK: - Subtitles Subpages

    @ViewBuilder
    private var subtitleStyleSubpage: some View {
        section("字幕外观（自动同步保存）") {
            VStack(alignment: .leading, spacing: 6) {
                Text("字号").font(.caption).foregroundStyle(.secondary)
                pillGrid([(0.6, "极小"), (0.8, "小"), (1.0, "默认"), (1.25, "大"), (1.5, "更大")], columns: 5) { item in
                    pill(item.1, selected: abs(player.prefs.subtitleStyle.scale - item.0) < 0.01) {
                        var s = player.prefs.subtitleStyle; s.scale = item.0; player.setSubtitleStyle(s)
                    }
                }
            }
            sliderRow(
                title: "主字幕垂直位置",
                valueText: "\(Int(player.prefs.subtitleStyle.verticalPosition))",
                value: Binding(
                    get: { player.prefs.subtitleStyle.verticalPosition },
                    set: { var s = player.prefs.subtitleStyle; s.verticalPosition = $0; player.setSubtitleStyle(s) }
                ),
                range: 50...100,
                step: 1
            )
            if player.secondarySubtitleEnabled && player.secondarySubtitleAtBottom {
                sliderRow(title: "第二字幕抬升间距",
                          valueText: "\(Int(player.prefs.secondarySubtitleSpacing))%",
                          value: Binding(get: { player.prefs.secondarySubtitleSpacing },
                                         set: { player.setSecondarySubtitleLayout(spacing: $0) }),
                          range: 0...30, step: 1)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("背景").font(.caption).foregroundStyle(.secondary)
                pillGrid(SubtitleStyle.Background.allCases, columns: 5) { b in
                    pill(backgroundTitle(b), selected: player.prefs.subtitleStyle.background == b) {
                        var s = player.prefs.subtitleStyle; s.background = b; player.setSubtitleStyle(s)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("字体").font(.caption).foregroundStyle(.secondary)
                pillGrid(["PingFang SC", "Helvetica Neue", "Avenir Next", "Songti SC", "Kaiti SC", "Menlo"], columns: 2) { f in
                    pill(f, selected: player.prefs.subtitleStyle.fontName == f) {
                        var s = player.prefs.subtitleStyle; s.fontName = f; player.setSubtitleStyle(s)
                    }
                }
            }
            Toggle("粗体", isOn: Binding(
                get: { player.prefs.subtitleStyle.bold },
                set: { var s = player.prefs.subtitleStyle; s.bold = $0; player.setSubtitleStyle(s) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle("覆盖 ASS 样式", isOn: Binding(
                get: { player.prefs.subtitleStyle.overrideASS },
                set: { var s = player.prefs.subtitleStyle; s.overrideASS = $0; player.setSubtitleStyle(s) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            sliderRow(
                title: "HDR 亮度",
                valueText: "\(Int((player.prefs.subtitleStyle.hdrBrightness * 100).rounded()))%",
                value: Binding(
                    get: { player.prefs.subtitleStyle.hdrBrightness },
                    set: { var s = player.prefs.subtitleStyle; s.hdrBrightness = $0; player.setSubtitleStyle(s) }
                ),
                range: 0.2...1.2,
                step: 0.05
            )
        }

        if (player.selectedSubtitle.flatMap { if case .external = $0 { return true } else { return false } } == true && player.engine?.subtitles.track?.isBitmap == false)
            || (player.selectedSecondarySubtitle.flatMap { if case .external = $0 { return true } else { return false } } == true && player.engine?.secondarySubtitles.track?.isBitmap == false) {
            section("外挂字幕字符编码") {
                if case .external? = player.selectedSubtitle, player.engine?.subtitles.track?.isBitmap == false {
                    subtitleEncodingPicker(title: "主字幕编码", secondary: false)
                }
                if case .external? = player.selectedSecondarySubtitle, player.engine?.secondarySubtitles.track?.isBitmap == false {
                    subtitleEncodingPicker(title: "第二字幕编码", secondary: true)
                }
            }
        }

        section("视频内嵌闭路字幕 (CC)") {
            Picker("闭路字幕", selection: Binding(
                get: { player.prefs.closedCaptionSelection },
                set: { player.setClosedCaptionSelection($0) }
            )) {
                ForEach(ClosedCaptionSelection.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        }

        if player.engine?.subtitles.track?.isBitmap == true || player.engine?.secondarySubtitles.track?.isBitmap == true {
            section("位图字幕") {
                Toggle("仅显示强制字幕", isOn: Binding(
                    get: { player.prefs.subtitleStyle.forcedBitmapsOnly },
                    set: { var s = player.prefs.subtitleStyle; s.forcedBitmapsOnly = $0; player.setSubtitleStyle(s) }
                ))
                sliderRow(title: "垂直偏移",
                          valueText: String(format: "%+.0f%%", player.prefs.subtitleStyle.bitmapVerticalOffset * 100),
                          value: Binding(get: { player.prefs.subtitleStyle.bitmapVerticalOffset },
                                         set: { var s = player.prefs.subtitleStyle; s.bitmapVerticalOffset = $0; player.setSubtitleStyle(s) }),
                          range: -0.4...0.4, step: 0.01)
                sliderRow(title: "缩放",
                          valueText: String(format: "%.0f%%", player.prefs.subtitleStyle.bitmapScale * 100),
                          value: Binding(get: { player.prefs.subtitleStyle.bitmapScale },
                                         set: { var s = player.prefs.subtitleStyle; s.bitmapScale = $0; player.setSubtitleStyle(s) }),
                          range: 0.5...2, step: 0.05)
            }
        }
    }

    @ViewBuilder
    private var danmakuSubpage: some View {
        section("本地 XML 弹幕") {
            HStack(spacing: 6) {
                pill(player.danmakuPath == nil ? "载入 XML…" : "更换 XML…", selected: false) { player.loadDanmaku() }
                if player.danmakuPath != nil {
                    pill(player.danmakuVisible ? "隐藏弹幕" : "显示弹幕", selected: player.danmakuVisible) { player.toggleDanmaku() }
                    pill("清除", selected: false) { player.clearDanmaku() }
                } else if let sidecar = player.availableSidecarDanmaku {
                    pill("一键载入同名弹幕", selected: false) { player.loadDanmaku(url: sidecar) }
                }
            }
            if player.danmakuPath != nil {
                Toggle("避让字幕", isOn: Binding(
                    get: { player.prefs.danmakuSettings.avoidSubtitles },
                    set: { var s = player.prefs.danmakuSettings; s.avoidSubtitles = $0; player.updateDanmakuSettings(s) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                sliderRow(
                    title: "透明度",
                    valueText: "\(Int((player.prefs.danmakuSettings.opacity * 100).rounded()))%",
                    value: Binding(
                        get: { player.prefs.danmakuSettings.opacity },
                        set: { var s = player.prefs.danmakuSettings; s.opacity = $0; player.updateDanmakuSettings(s) }
                    ),
                    range: 0.2...1.0, step: 0.05
                )
                sliderRow(
                    title: "字号缩放",
                    valueText: String(format: "%.1f×", player.prefs.danmakuSettings.fontScale),
                    value: Binding(
                        get: { player.prefs.danmakuSettings.fontScale },
                        set: { var s = player.prefs.danmakuSettings; s.fontScale = $0; player.updateDanmakuSettings(s) }
                    ),
                    range: 0.6...1.6, step: 0.1
                )
                VStack(alignment: .leading, spacing: 5) {
                    Text("显示区域").font(.caption).foregroundStyle(.secondary)
                    pillGrid([(0.25, "1/4 屏"), (0.5, "半屏"), (0.75, "3/4 屏"), (1.0, "全屏")], columns: 4) { item in
                        pill(item.1, selected: abs(player.prefs.danmakuSettings.screenArea - item.0) < 0.05) {
                            var s = player.prefs.danmakuSettings; s.screenArea = item.0; player.updateDanmakuSettings(s)
                        }
                    }
                }
                sliderRow(
                    title: "滚屏时长",
                    valueText: "\(Int(player.prefs.danmakuSettings.scrollDuration)) 秒",
                    value: Binding(
                        get: { player.prefs.danmakuSettings.scrollDuration },
                        set: { var s = player.prefs.danmakuSettings; s.scrollDuration = $0; player.updateDanmakuSettings(s) }
                    ),
                    range: 6...16, step: 1
                )
            } else {
                Text("支持将 Bilibili 格式 .xml 弹幕文件直接拖入播放窗口，或放置同名 .xml 在视频旁。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func subtitleEncodingPicker(title: String = "字符编码", secondary: Bool) -> some View {
        Picker(title, selection: Binding(
            get: { secondary ? player.secondarySubtitleEncoding : player.primarySubtitleEncoding },
            set: { player.setExternalSubtitleEncoding($0, secondary: secondary) }
        )) {
            ForEach(SubtitleTextEncoding.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }

    // MARK: - Playlist & Chapters

    @ViewBuilder
    private var playlistContent: some View {
        HStack(spacing: 6) {
            pill(player.loopMode.title, selected: player.loopMode != .off) { player.cycleLoopMode() }
            pill(player.shuffleMode ? "随机：开" : "随机：关", selected: player.shuffleMode) { player.toggleShuffle() }
        }
        if player.playlistItems.isEmpty {
            Text("播放列表为空")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 24)
        } else {
            VStack(spacing: 4) {
                ForEach(player.playlistItems) { item in
                    Button { player.jumpToPlaylistItem(at: item.id) } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.isCurrent ? "play.fill" : "film")
                                .font(.caption)
                                .foregroundStyle(item.isCurrent ? Theme.accent : .secondary)
                                .frame(width: 14)
                            Text(item.title)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(item.isCurrent ? Theme.accent.opacity(0.22) : .white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private var bookmarksContent: some View {
        AddBookmarkNowButton(clock: player.clock) { player.addBookmark() }

        if player.bookmarks.isEmpty {
            Text("暂无书签，按 ⌘B 可快速标记")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 24)
        } else {
            VStack(spacing: 4) {
                ForEach(player.bookmarks) { bm in
                    HStack(spacing: 6) {
                        Button { player.jumpToBookmark(bm) } label: {
                            HStack(spacing: 8) {
                                Text(formatTime(bm.time))
                                    .font(.caption.monospacedDigit().bold())
                                    .foregroundStyle(.yellow)
                                Text(bm.note)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 4)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button { player.removeBookmark(id: bm.id) } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("删除书签")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    @ViewBuilder
    private var chaptersContent: some View {
        if player.chapters.isEmpty {
            Text("此视频没有章节")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 24)
        } else {
            ChapterListView(chapters: player.chapters, clock: player.clock) { start in
                player.seek(to: start, showOSD: true)
            }
        }
    }

    // MARK: - UI Helpers

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.55))
            content()
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
        }
    }

    private func subpageListSection<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("更多调节")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.45))
                .padding(.bottom, 4)
            content()
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.08)).frame(height: 1)
        }
    }

    private func subpageRow(
        _ title: String,
        detail: String?,
        destination: SettingsSubpage,
        highlightDetail: Bool = true
    ) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.16)) { activeSubpage = destination }
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.white.opacity(0.92))
                Spacer(minLength: 4)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(highlightDetail ? Theme.accent : .white.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.4))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func openGlobalSettingsButton(_ title: String, category: SettingsCategory) -> some View {
        Button {
            SettingsNavigation.shared.selectedCategory = category
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "gearshape")
                    .font(.caption)
                Text(title)
                    .font(.caption.weight(.medium))
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.55))
            }
            .foregroundStyle(.white.opacity(0.78))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
    }

    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        reset: (() -> Void)? = nil
    ) -> some View {
        VStack(spacing: 4) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(valueText).font(.caption.monospacedDigit())
                if let reset {
                    Button("重置", action: reset)
                        .font(.caption2)
                        .buttonStyle(.borderless)
                        .foregroundStyle(Theme.accent)
                }
            }
            Slider(value: value, in: range, step: step)
                .controlSize(.small)
                .tint(Theme.accent)
        }
    }

    private func cropSlider(title: String, value: Binding<Double>) -> some View {
        sliderRow(
            title: title,
            valueText: "\(Int((value.wrappedValue * 100).rounded()))%",
            value: value,
            range: 0...0.45,
            step: 0.01,
            reset: value.wrappedValue > 1e-4 ? { value.wrappedValue = 0 } : nil
        )
    }

    private func spatialRouteHint(
        caps: SpatialAudioDeviceCapabilities,
        mode: SpatialAudioMode,
        surround: HeadphoneSurroundMode
    ) -> String {
        if surround != .off {
            return "当前设备：\(caps.deviceName) · 已启用软件耳机虚拟环绕，Apple 空间音频已自动让路"
        }
        let runtimeRoute = player.stats.audioOutput?.spatialAudioRoute
        let routeSuffix = (runtimeRoute?.isEmpty == false) ? "（\(runtimeRoute!)）" : ""
        return "当前设备：\(caps.routeSummary)\(routeSuffix)"
    }

    private func pillGrid<Data: RandomAccessCollection, Content: View>(
        _ data: Data,
        columns: Int,
        @ViewBuilder content: @escaping (Data.Element) -> Content
    ) -> some View {
        let items = Array(data)
        let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
        return VStack(spacing: 5) {
            ForEach(0..<rows.count, id: \.self) { r in
                HStack(spacing: 5) {
                    ForEach(0..<rows[r].count, id: \.self) { c in
                        content(rows[r][c])
                    }
                }
            }
        }
    }

    private func pill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 5)
                .padding(.horizontal, 4)
                .background(selected ? Theme.accent.opacity(0.85) : .white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func trackRow(_ title: String, detail: String?, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    if let detail, !detail.isEmpty {
                        Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if checked {
                    Image(systemName: "checkmark")
                        .font(.caption.bold())
                        .foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(checked ? .white.opacity(0.12) : .white.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func aspectTitle(_ a: AspectOverride) -> String {
        a == .auto ? "自动" : a.rawValue
    }
    private func gravityTitle(_ g: VideoGravity) -> String {
        switch g { case .fit: "适应"; case .fill: "填充"; case .stretch: "拉伸" }
    }
    private func upscaleTitle(_ u: UpscaleMode) -> String {
        switch u { case .off: "关"; case .auto: "自动"; case .on: "开" }
    }
    private func ambientTitle(_ a: AmbientMode) -> String {
        ["off": "关", "subtle": "柔和", "balanced": "均衡", "vivid": "鲜艳", "extreme": "强烈"][a.rawValue] ?? a.rawValue
    }
    private func deinterlaceTitle(_ d: DeinterlaceMode) -> String {
        ["off": "关", "yadif": "YADIF", "bwdif": "BWDIF", "linear": "线性"][d.rawValue] ?? d.rawValue
    }
    private func backgroundTitle(_ b: SubtitleStyle.Background) -> String {
        switch b { case .none: "无"; case .p25: "25%"; case .p50: "50%"; case .p75: "75%"; case .opaque: "不透明" }
    }
}

private struct MediaInfoList: View {
    @EnvironmentObject var player: PlayerController

    var body: some View {
        if let info = player.mediaInfo {
            VStack(alignment: .leading, spacing: 8) {
                kv("容器", "\(info.formatLongName) · \(formatBytesRate(info.bitRate))")
                kv("时长", formatTime(info.duration))
                Button("导出播放诊断…") { player.exportPlaybackDiagnostics() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                ForEach(info.streams) { s in
                    switch s.type {
                    case .video where !s.isAttachedPic:
                        kv("视频 #\(s.index)", "\(s.codec.uppercased()) \(s.profile ?? "") · \(s.width)×\(s.height) · \(String(format: "%.3f", s.frameRate)) fps · \(s.color.hdrLabel) · \(s.color.bitDepth)-bit")
                    case .audio:
                        kv("音频 #\(s.index)", "\(s.displayName) · \(s.sampleRate / 1000) kHz")
                    case .subtitle:
                        kv("字幕 #\(s.index)", s.displayName)
                    default: EmptyView()
                    }
                }
            }
            .padding(2)
        } else {
            Text("暂无信息").foregroundStyle(.secondary).padding(2)
        }
    }

    private func kv(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).font(.caption).foregroundStyle(.secondary)
            Text(v).font(.caption2).textSelection(.enabled)
        }
    }

    private func formatBytesRate(_ b: Int64) -> String {
        b > 0 ? String(format: "%.1f Mbps", Double(b) / 1_000_000) : "—"
    }
}

private struct AddBookmarkNowButton: View {
    @ObservedObject var clock: PlayerClockModel
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("添加当前时间书签 (\(formatTime(clock.position)))", systemImage: "bookmark.fill")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Theme.accent.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }
}

private struct ChapterListView: View {
    let chapters: [Chapter]
    @ObservedObject var clock: PlayerClockModel
    let onSelect: (Double) -> Void

    var body: some View {
        let pos = clock.position
        VStack(spacing: 4) {
            ForEach(chapters) { c in
                let active = pos >= c.start && pos < c.end
                Button { onSelect(c.start) } label: {
                    HStack(spacing: 8) {
                        Text(c.title.isEmpty ? "章节 \(c.id + 1)" : c.title)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Spacer(minLength: 4)
                        Text(formatTime(c.start))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if active {
                            Image(systemName: "checkmark")
                                .font(.caption.bold())
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(active ? Theme.accent.opacity(0.2) : .white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
