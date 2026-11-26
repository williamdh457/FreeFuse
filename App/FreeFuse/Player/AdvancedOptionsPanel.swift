import FuseCore
import SwiftUI

typealias AdvancedOptionsPanel = PlayerSidebarView

/// IINA-style 320pt translucent slide-in right sidebar for Quick Settings (Video / Audio / Subtitles)
/// and Playlist / Chapters.
struct PlayerSidebarView: View {
    @EnvironmentObject var player: PlayerController
    @ObservedObject private var plugins = PluginManager.shared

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

    @State private var settingsTab: SettingsTab = .video
    @State private var playlistTab: PlaylistTab = .playlist
    @State private var showMediaInfo = false
    @State private var showOnlineSubs = false
    @State private var showVideoEQ = false
    @State private var showCrop = false
    @State private var showAudioEQ = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(.white.opacity(0.12))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if player.sidebar == .settings {
                        if player.usesExternalVideoOutput && settingsTab != .video {
                            Text("画中画 / AirPlay 下仅支持基础播放与部分视频/输出控制。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                        switch settingsTab {
                        case .video: videoSettings
                        case .audio: audioSettings
                        case .subtitles: subtitleSettings
                        case .plugins:
                            ForEach(plugins.extensions.filter { [.subtitle, .danmaku, .panel].contains($0.descriptor.kind) }) { plugin in
                                section(plugin.title) { PluginPlaybackExtensions(plugin: plugin).id(player.playbackEpoch) }
                            }
                        }
                    } else if player.sidebar == .playlist {
                        switch playlistTab {
                        case .playlist: playlistContent
                        case .chapters: chaptersContent
                        case .bookmarks: bookmarksContent
                        }
                    }
                }
                .padding(14)
            }
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .font(.system(size: 12.5))
        .foregroundStyle(.white)
        .background(.ultraThinMaterial)
        .background(.black.opacity(0.45))
        .overlay(alignment: .leading) {
            Rectangle().fill(.white.opacity(0.12)).frame(width: 1)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            if player.sidebar == .settings {
                Picker("", selection: $settingsTab) {
                    ForEach(SettingsTab.allCases.filter { tab in
                        tab != .plugins || settingsTab == .plugins || plugins.extensions.contains { [.subtitle, .danmaku, .panel].contains($0.descriptor.kind) }
                    }, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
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
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 24, height: 24)
                    .background(.white.opacity(0.1), in: Circle())
            }
            .buttonStyle(.plain)
            .help("关闭侧边栏")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    // MARK: - Video Settings

    @ViewBuilder
    private var videoSettings: some View {
        section("播放速度") {
            sliderRow(
                title: "速度",
                valueText: abs(player.rate - 1) < 0.01 ? "1.0×" : String(format: "%.2g×", player.rate),
                value: Binding(get: { player.rate }, set: { player.setRate($0) }),
                range: 0.25...4.0,
                step: 0.05
            )
            pillGrid([0.5, 1.0, 1.25, 1.5, 2.0], columns: 5) { r in
                pill(r == 1 ? "1×" : String(format: "%.2g×", r), selected: abs(player.rate - r) < 0.01) {
                    player.setRate(r)
                }
            }
            Picker("长按画面", selection: Binding(
                get: { player.prefs.holdPlaybackSpeed == 3 ? 3 : 2 },
                set: { player.prefs.holdPlaybackSpeed = $0 }
            )) {
                Text("2×").tag(2)
                Text("3×").tag(3)
            }
            .pickerStyle(.segmented)
        }

        section("宽高比") {
            pillGrid(AspectOverride.allCases, columns: 3) { a in
                pill(aspectTitle(a), selected: player.aspect == a) { player.setAspect(a) }
            }
        }

        section("画面填充与几何") {
            Toggle("自动裁切黑边", isOn: Binding(get: { player.prefs.autoCropVideo }, set: { player.setAutoCrop($0) }))
            Toggle("全屏匹配刷新率", isOn: Binding(get: { player.prefs.matchDisplayRefreshRate },
                                                      set: { player.setDisplayRefreshMatching($0) }))
                .help("外接显示器使用支持的刷新率，退出全屏后恢复")
            if let hz = player.matchedDisplayRefreshHz {
                Text(String(format: "当前匹配 %.3f Hz", hz)).font(.caption).foregroundStyle(.secondary)
            }
            pillGrid(VideoGravity.allCases, columns: 3) { g in
                pill(gravityTitle(g), selected: player.gravity == g) { player.setGravity(g) }
            }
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
                valueText: String(format: "%+.0f%%", player.horizontalShift * 100),
                value: Binding(get: { player.horizontalShift }, set: { player.setHorizontalShift($0) }),
                range: -1...1, step: 0.05,
                reset: player.horizontalShift != 0 ? { player.setHorizontalShift(0) } : nil
            )
            HStack(spacing: 5) {
                pill("旋转 \(player.userRotation)°", selected: player.userRotation != 0) { player.rotateVideoClockwise() }
                pill("水平翻转", selected: player.flipHorizontal) { player.toggleFlipHorizontal() }
                pill("垂直翻转", selected: player.flipVertical) { player.toggleFlipVertical() }
                if player.userRotation != 0 || player.flipHorizontal || player.flipVertical {
                    pill("重置", selected: false) { player.resetVideoGeometry() }
                }
            }
            DisclosureGroup("自由裁切（上 / 下 / 左 / 右）", isExpanded: $showCrop) {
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
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                }
                .padding(.top, 6)
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)
        }

        DisclosureGroup("画面调色", isExpanded: $showVideoEQ) {
            VStack(spacing: 8) {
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
                    Button("重置全部调色") { player.resetVideoEqualizer() }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            .padding(.top, 6)
        }
        .font(.system(size: 12.5, weight: .semibold))

        section("窗口大小") {
            HStack(spacing: 6) {
                pill("50%", selected: false) { player.resizeWindow(scale: 0.5) }
                pill("100%", selected: false) { player.resizeWindow(scale: 1.0) }
                pill("200%", selected: false) { player.resizeWindow(scale: 2.0) }
                pill("适应屏幕", selected: false) { player.fitWindowToScreen() }
            }
        }

        section("色彩与画质") {
            VStack(alignment: .leading, spacing: 6) {
                Text("色调映射").font(.caption).foregroundStyle(.secondary)
                pillGrid(["bt2390", "spline", "hable", "reinhard", "clip"], columns: 3) { mode in
                    pill(toneMappingTitle(mode), selected: player.prefs.toneMapping == mode) {
                        var p = player.prefs
                        p.toneMapping = mode
                        player.prefs = p
                        player.syncRenderSettings()
                    }
                }
            }
            Toggle("动态峰值检测", isOn: Binding(
                get: { player.prefs.dynamicPeakDetection },
                set: {
                    var p = player.prefs; p.dynamicPeakDetection = $0; player.prefs = p
                    player.syncRenderSettings()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle("启用 HDR 输出", isOn: Binding(
                get: { player.prefs.hdrEnabled },
                set: {
                    var p = player.prefs; p.hdrEnabled = $0; player.prefs = p
                    player.syncRenderSettings()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle("杜比视界映射", isOn: Binding(
                get: { player.prefs.dolbyVision },
                set: {
                    var p = player.prefs; p.dolbyVision = $0; player.prefs = p
                    player.syncRenderSettings()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)

            if player.usesExternalVideoOutput {
                Text("当前处于画中画 / AirPlay 系统视频输出，杜比视界 P7 FEL 重建与 L2/L8 目标显示微调暂不可用。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if player.usesSystemVideoOutput {
                Text("当前由系统视频层直出；开启以下选项将自动切回 Metal 管线。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            Toggle("杜比视界 P7 FEL 增强层合成（实验性）", isOn: Binding(
                get: { player.prefs.dolbyVisionFEL },
                set: {
                    var p = player.prefs; p.dolbyVisionFEL = $0; player.prefs = p
                    player.syncRenderSettings()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(player.usesExternalVideoOutput)

            Toggle("杜比视界 L2/L8 目标显示微调", isOn: Binding(
                get: { player.prefs.dolbyVisionTrims },
                set: {
                    var p = player.prefs; p.dolbyVisionTrims = $0; player.prefs = p
                    player.syncRenderSettings()
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(player.usesExternalVideoOutput)

            VStack(alignment: .leading, spacing: 6) {
                Text("AI 超分 (MetalFX)").font(.caption).foregroundStyle(.secondary)
                pillGrid(UpscaleMode.allCases, columns: 3) { u in
                    pill(upscaleTitle(u), selected: player.upscale == u) { player.setUpscale(u) }
                }
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)

            VStack(alignment: .leading, spacing: 6) {
                Text("环境光模式").font(.caption).foregroundStyle(.secondary)
                pillGrid(AmbientMode.allCases, columns: 3) { a in
                    pill(ambientTitle(a), selected: player.ambient == a) { player.setAmbient(a) }
                }
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)

            VStack(alignment: .leading, spacing: 6) {
                Text("去隔行").font(.caption).foregroundStyle(.secondary)
                pillGrid(DeinterlaceMode.allCases, columns: 4) { d in
                    pill(deinterlaceTitle(d), selected: player.deinterlace == d) { player.setDeinterlace(d) }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("3D 转 2D").font(.caption).foregroundStyle(.secondary)
                pillGrid(Stereo3DMode.allCases, columns: 2) { mode in
                    pill(mode.title, selected: player.stereo3DMode == mode) { player.setStereo3DMode(mode) }
                }
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)
        }

        section("二次元画质增强（可开关）") {
            if player.usesExternalVideoOutput {
                Text("当前处于画中画 / AirPlay 系统视频输出，二次元画质增强暂不可用。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if player.usesSystemVideoOutput {
                Text("当前由系统视频层直出；开启以下选项将自动切回 Metal 管线。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            pillGrid(AnimeEnhancementMode.allCases, columns: 3) { mode in
                pill(mode.title, selected: player.postProcess.animeMode == mode) {
                    player.setAnimeMode(mode)
                }
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)
            Text("开启后将切换至 Metal 后处理管线，实时执行线条增强与降噪去振铃；可随时关闭恢复原片。")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }

        section("画质后处理与自定义着色器") {
            if player.usesExternalVideoOutput {
                Text("当前处于画中画 / AirPlay 系统视频输出，Metal 后处理（二次元增强、去色带、锐化、自定义着色器）暂不可用。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            } else if player.usesSystemVideoOutput {
                Text("当前由系统视频层直出；开启以下选项将自动切回 Metal 管线。")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("轻量空间降噪").font(.caption).foregroundStyle(.secondary)
                pillGrid(DenoiseLevel.allCases, columns: 4) { level in
                    pill(level.title, selected: player.postProcess.denoiseLevel == level) {
                        player.setDenoiseLevel(level)
                    }
                }
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)
            Toggle("去色带 (Deband)", isOn: Binding(
                get: { player.postProcess.deband },
                set: { player.setDeband($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(player.usesExternalVideoOutput)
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
                .disabled(player.usesExternalVideoOutput)
            }
            Toggle("自研对比度自适应锐化 (CAS)", isOn: Binding(
                get: { player.postProcess.sharpenCAS },
                set: { player.setSharpenCAS($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(player.usesExternalVideoOutput)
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
                .disabled(player.usesExternalVideoOutput)
            }
            Text("自研 Metal 局部对比度自适应锐化滤镜，零强度严格透传。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                pill(player.postProcess.customShaderPath == nil ? "载入 .metal 着色器…" : "更换着色器…", selected: player.postProcess.customShaderPath != nil) {
                    player.pickCustomShader()
                }
                if player.postProcess.customShaderPath != nil {
                    pill("清除", selected: false) { player.clearCustomShader() }
                }
            }
            .disabled(player.usesExternalVideoOutput)
            .opacity(player.usesExternalVideoOutput ? 0.5 : 1)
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
            Text("用于本机 SDR 片源，输入和输出均采用 sRGB。HDR、画中画和 AirPlay 播放时自动跳过。")
                .font(.caption2).foregroundStyle(.secondary)
                .help("在 FreeFuse 色彩转换之后、提交系统显示之前应用。超出 LUT 输入范围的颜色按边界值调色，并保留超出的部分。")
            if let error = player.colorLUTError {
                Text(error).font(.caption2).foregroundStyle(.red)
            }
        }

        section("SDR 显示 ICC") {
            HStack(spacing: 6) {
                pill(player.prefs.sdrDisplayProfile == nil ? "导入 ICC/ICM…" : "更换显示配置…", selected: false) {
                    player.importSDRDisplayProfile()
                }
                if player.prefs.sdrDisplayProfile != nil {
                    pill("恢复系统默认", selected: false) { player.clearSDRDisplayProfile() }
                }
                if player.displayProfileImporting { ProgressView().controlSize(.small) }
            }
            .disabled(player.displayProfileImporting)
            if let profile = player.prefs.sdrDisplayProfile { Text(profile.name).font(.caption).lineLimit(1) }
            Text("使用 ColorSync 的 RGB 显示变换。仅用于本机 SDR 播放，系统显示器配置保持原状。")
                .font(.caption2).foregroundStyle(.secondary)
            if let error = player.displayProfileError ?? player.videoView.displayProfileError {
                Text(error).font(.caption2).foregroundStyle(.red)
            }
        }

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

        section("输出") {
            HStack(spacing: 6) {
                pill(player.floatOnTop ? "已置顶" : "窗口置顶", selected: player.floatOnTop) { player.toggleFloat() }
                pill("画中画", selected: player.pictureInPictureActive) { player.togglePiP() }
                pill(player.isFullScreen ? "退出全屏" : "全屏", selected: player.isFullScreen) { player.toggleFullScreen() }
            }
            HStack(spacing: 8) {
                RoutePicker(controller: player.airPlay).frame(width: 22, height: 22)
                Text("AirPlay / 隔空播放")
                Spacer()
                if player.airPlayActive { Text("正在投放").font(.caption).foregroundStyle(Theme.accent) }
            }
            .padding(.top, 2)
        }

        section("实用工具") {
            HStack(spacing: 6) {
                pill("截图", selected: false) { player.captureSnapshot() }
                pill("复制帧", selected: false) { player.captureSnapshot(copyOnly: true) }
                pill("上一帧", selected: false) { player.stepFrame(forward: false) }
                pill("下一帧", selected: false) { player.stepFrame(forward: true) }
            }
            HStack(spacing: 6) {
                let abLabel = player.loopA == nil ? "设 A-B 起点" : (player.loopB == nil ? "设 B 点" : "关闭 A-B")
                pill(abLabel, selected: player.loopA != nil) { player.toggleABLoop() }
                pill("加书签", selected: false) { player.addBookmark() }
                Menu {
                    Button("关闭") { player.cancelSleepTimer() }
                    Divider()
                    Button("15 分钟后暂停") { player.setSleepTimer(minutes: 15) }
                    Button("30 分钟后暂停") { player.setSleepTimer(minutes: 30) }
                    Button("45 分钟后暂停") { player.setSleepTimer(minutes: 45) }
                    Button("60 分钟后暂停") { player.setSleepTimer(minutes: 60) }
                    Button("本集结束后暂停") { player.setSleepTimer(minutes: nil) }
                } label: {
                    Text(player.sleepRemainingText.map { "定时 \($0)" } ?? "睡眠定时")
                        .font(.caption.weight(player.sleepTimer != .off ? .semibold : .regular))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 4)
                        .background(player.sleepTimer != .off ? Theme.accent.opacity(0.85) : .white.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .menuStyle(.borderlessButton)
            }
        }

        DisclosureGroup("媒体信息与诊断", isExpanded: $showMediaInfo) {
            MediaInfoList()
                .padding(.top, 6)
        }
        .font(.system(size: 12.5, weight: .semibold))
    }

    // MARK: - Audio Settings

    @ViewBuilder
    private var audioSettings: some View {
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
        }

        section("音频延迟") {
            Toggle("自动补偿无线设备延迟", isOn: Binding(
                get: { player.prefs.compensateWirelessAudioLatency },
                set: { player.setCompensateWirelessAudioLatency($0) }
            ))
            if player.wirelessAudioCompensation > 0 {
                Text(String(format: "设备报告 %.0f 毫秒", player.wirelessAudioCompensation * 1000))
                    .font(.caption).foregroundStyle(.secondary)
            }
            sliderRow(
                title: "延迟",
                valueText: String(format: "%+.2f 秒", player.audioDelay),
                value: Binding(get: { player.audioDelay }, set: { player.setAudioDelay($0) }),
                range: -5...5,
                step: 0.05,
                reset: player.audioDelay != 0 ? { player.setAudioDelay(0) } : nil
            )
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
                Toggle("自动匹配硬件采样率", isOn: Binding(
                    get: { player.prefs.videoHifiAutoSampleRate },
                    set: { player.setVideoHiFiAutoSampleRate($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                Toggle("独占硬件模式（Hog Mode）", isOn: Binding(
                    get: { player.prefs.videoHifiExclusiveMode },
                    set: { player.setVideoHiFiExclusiveMode($0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!player.prefs.videoHifiAutoSampleRate)
                if let hifi = player.videoHiFiStatus {
                    let khz = hifi.hardwareRateHz / 1000.0
                    let rateText = khz == khz.rounded() ? "\(Int(khz)) kHz" : String(format: "%.1f kHz", khz)
                    let modeText = hifi.exclusive ? "独占" : "共享"
                    let matchText: String = {
                        guard hifi.matched else { return "未匹配" }
                        if abs(hifi.hardwareRateHz - hifi.sourceRateHz) <= 1.0 {
                            return "精确"
                        }
                        let mult = hifi.sourceRateHz > 0 ? max(1, Int((hifi.hardwareRateHz / hifi.sourceRateHz).rounded())) : 1
                        return "\(mult)×整数倍"
                    }()
                    Label("硬件标称 · \(rateText) · \(matchText) · \(modeText)", systemImage: "hifispeaker.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.1), in: Capsule())
                        .help(hifi.note)
                }
            }
        }

        section("声音输出模式") {
            VStack(spacing: 4) {
                ForEach(AudioOutputMode.allCases, id: \.self) { mode in
                    trackRow(mode.title, detail: nil, checked: player.prefs.audioOutputMode == mode.rawValue) {
                        player.prefs.audioOutputMode = mode.rawValue
                        player.engine?.setAudioOutputMode(mode)
                    }
                }
            }
        }

        section("空间音频与直通") {
            let spatialMode = SpatialAudioMode(rawValue: player.prefs.spatialAudioMode) ?? .automatic
            let surroundMode = HeadphoneSurroundMode(rawValue: player.prefs.headphoneSurround) ?? .off
            let channelMode = AudioChannelMixMode(rawValue: player.prefs.channelMixMode) ?? .normal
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
            Text("「自动」对齐 macOS 控制中心，原生支持多声道空间音频、头部追踪与立体声空间化（含自定义改名的 AirPods / Beats）。")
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

            Toggle("杜比全景声（Atmos）", isOn: Binding(
                get: { player.prefs.dolbyAtmos },
                set: { player.setDolbyAtmosEnabled($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(player.usesExternalVideoOutput)

            Toggle("HDMI TrueHD / DTS-HD 直通", isOn: Binding(
                get: { player.prefs.hdmiTrueHDPassthrough },
                set: { player.setHDMITrueHDPassthroughEnabled($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(player.usesExternalVideoOutput || player.prefs.videoHifiAutoSampleRate)
        }

        section("音频处理") {
            let boostDB = player.engine?.audioFilters.settings.centerBoostDB ?? 0
            sliderRow(
                title: "对白增强",
                valueText: boostDB == 0 ? "关" : String(format: "+%.1f dB", boostDB),
                value: Binding(
                    get: { player.engine?.audioFilters.settings.centerBoostDB ?? 0 },
                    set: { val in
                        guard let e = player.engine else { return }
                        var s = e.audioFilters.settings
                        s.centerBoostDB = val
                        e.setAudioProcessing(s)
                        player.objectWillChange.send()
                    }
                ),
                range: 0...12,
                step: 0.5,
                reset: boostDB != 0 ? {
                    guard let e = player.engine else { return }
                    var s = e.audioFilters.settings; s.centerBoostDB = 0; e.setAudioProcessing(s)
                    player.objectWillChange.send()
                } : nil
            )
            Toggle("缩混防削波标准化", isOn: Binding(
                get: { player.engine?.audioFilters.settings.normalizeDownmix ?? (player.prefs.downmixVolume == "normalized") },
                set: { val in
                    var p = player.prefs; p.downmixVolume = val ? "normalized" : "original"; player.prefs = p
                    if let e = player.engine {
                        var s = e.audioFilters.settings
                        s.normalizeDownmix = val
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
            VStack(alignment: .leading, spacing: 5) {
                Text("回放增益（ReplayGain）").font(.caption).foregroundStyle(.secondary)
                pillGrid(ReplayGainMode.allCases, columns: 3) { mode in
                    pill(mode.title, selected: player.prefs.replayGainMode == mode.rawValue) {
                        var p = player.prefs; p.replayGainMode = mode.rawValue; player.prefs = p
                        if let e = player.engine {
                            var s = e.audioFilters.settings
                            s.replayGainMode = mode
                            e.setAudioProcessing(s)
                        }
                        player.objectWillChange.send()
                    }
                }
            }
            Toggle("夜间模式（压缩动态范围）", isOn: Binding(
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

            Toggle("变速不变调", isOn: Binding(
                get: { player.preserveAudioPitch },
                set: { player.setPreserveAudioPitch($0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
        }

        DisclosureGroup("10 段音频均衡器", isExpanded: $showAudioEQ) {
            VStack(alignment: .leading, spacing: 8) {
                pillGrid(AudioEqualizer.Preset.allCases, columns: 3) { preset in
                    let active = player.audioEqualizer == AudioEqualizer(preset: preset)
                    pill(preset.title, selected: active) { player.applyAudioEQPreset(preset) }
                }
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
            .padding(.top, 6)
        }
        .font(.system(size: 12.5, weight: .semibold))
    }

    // MARK: - Subtitle Settings

    @ViewBuilder
    private var subtitleSettings: some View {
        section("字幕轨") {
            Toggle("显示字幕", isOn: Binding(
                get: { player.subtitlesVisible },
                set: { val in if val != player.subtitlesVisible { player.toggleSubtitles() } }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            Picker("视频内嵌闭路字幕", selection: Binding(
                get: { player.prefs.closedCaptionSelection },
                set: { player.setClosedCaptionSelection($0) }
            )) {
                ForEach(ClosedCaptionSelection.allCases, id: \.self) { Text($0.title).tag($0) }
            }

            VStack(spacing: 4) {
                trackRow("关", detail: nil, checked: player.selectedSubtitle == nil) {
                    player.selectSubtitle(nil)
                }
                ForEach(player.subtitleOptions) { t in
                    trackRow(t.title, detail: t.detail, checked: t.source == player.selectedSubtitle) {
                        player.selectSubtitle(t.source)
                    }
                }
                Button { player.loadExternalSubtitle() } label: {
                    Label("从文件载入字幕…", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                if case .external? = player.selectedSubtitle, player.engine?.subtitles.track?.isBitmap == false {
                    subtitleEncodingPicker(secondary: false)
                }
            }
        }

        section("第二字幕") {
            VStack(spacing: 4) {
                trackRow("关", detail: nil, checked: player.selectedSecondarySubtitle == nil) {
                    player.selectSecondarySubtitle(nil)
                }
                ForEach(player.subtitleOptions.filter { $0.source != player.selectedSubtitle }) { t in
                    trackRow(t.title, detail: t.detail, checked: t.source == player.selectedSecondarySubtitle) {
                        player.selectSecondarySubtitle(t.source)
                    }
                }
                Button { player.loadExternalSecondarySubtitle() } label: {
                    Label("载入第二外挂字幕…", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                if case .external? = player.selectedSecondarySubtitle, player.engine?.secondarySubtitles.track?.isBitmap == false {
                    subtitleEncodingPicker(secondary: true)
                }
                Picker("位置", selection: Binding(
                    get: { player.prefs.secondarySubtitleAtBottom },
                    set: { player.setSecondarySubtitleLayout(atBottom: $0) }
                )) {
                    Text("底部双行").tag(true)
                    Text("顶部").tag(false)
                }
                .pickerStyle(.segmented)
                if player.prefs.secondarySubtitleAtBottom {
                    sliderRow(title: "第二字幕抬升",
                              valueText: "\(Int(player.prefs.secondarySubtitleSpacing))%",
                              value: Binding(get: { player.prefs.secondarySubtitleSpacing },
                                             set: { player.setSecondarySubtitleLayout(spacing: $0) }),
                              range: 0...30, step: 1)
                }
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

        section("弹幕（本地 XML）") {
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
            }
        }

        DisclosureGroup("在线字幕", isExpanded: $showOnlineSubs) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if player.onlineBusy { ProgressView().controlSize(.small) }
                    Button("搜索字幕") { player.searchOnlineSubtitles() }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        .disabled(player.onlineBusy)
                    Spacer()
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
            .padding(.top, 6)
        }
        .font(.system(size: 12.5, weight: .semibold))

        section("字幕同步") {
            sliderRow(
                title: "延迟",
                valueText: String(format: "%+.1f 秒", player.subtitleDelay),
                value: Binding(get: { player.subtitleDelay }, set: { player.setSubtitleDelay($0) }),
                range: -30...30,
                step: 0.1,
                reset: player.subtitleDelay != 0 ? { player.setSubtitleDelay(0) } : nil
            )
            HStack(spacing: 6) {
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
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                }
                Spacer()
            }
            if let status = player.syncStatus {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }

        section("字幕样式") {
            VStack(alignment: .leading, spacing: 6) {
                Text("大小").font(.caption).foregroundStyle(.secondary)
                pillGrid([(0.6, "极小"), (0.8, "小"), (1.0, "默认"), (1.25, "大"), (1.5, "更大")], columns: 5) { item in
                    pill(item.1, selected: abs(player.prefs.subtitleStyle.scale - item.0) < 0.01) {
                        var s = player.prefs.subtitleStyle; s.scale = item.0; player.setSubtitleStyle(s)
                    }
                }
            }
            sliderRow(
                title: "垂直位置",
                valueText: "\(Int(player.prefs.subtitleStyle.verticalPosition))",
                value: Binding(
                    get: { player.prefs.subtitleStyle.verticalPosition },
                    set: { var s = player.prefs.subtitleStyle; s.verticalPosition = $0; player.setSubtitleStyle(s) }
                ),
                range: 50...100,
                step: 1
            )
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
                range: 0.2...1.0,
                step: 0.05
            )
        }
    }

    private func subtitleEncodingPicker(secondary: Bool) -> some View {
        Picker("字符编码", selection: Binding(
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
        Button { player.addBookmark() } label: {
            Label("添加当前时间书签 (\(formatTime(player.position)))", systemImage: "bookmark.fill")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Theme.accent.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)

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
            VStack(spacing: 4) {
                ForEach(player.chapters) { c in
                    let active = player.position >= c.start && player.position < c.end
                    Button { player.seek(to: c.start, showOSD: true) } label: {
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

    // MARK: - UI Helpers

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.bold())
                .foregroundStyle(.white.opacity(0.6))
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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
    private func toneMappingTitle(_ m: String) -> String {
        switch m { case "bt2390": "BT.2390"; case "spline": "Spline"; case "hable": "Hable"; case "reinhard": "Reinhard"; case "clip": "裁切"; default: m }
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
            .padding(6)
        } else {
            Text("暂无信息").foregroundStyle(.secondary).padding(6)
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
