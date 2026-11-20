import FuseCore
import SwiftUI

/// Infuse "Advanced Options" panel: dark two pane list. Left = setting groups (Video / Audio / Subtitles),
/// right = the options for the selected setting, current one marked with an orange checkmark.
struct AdvancedOptionsPanel: View {
    @EnvironmentObject var player: PlayerController
    @State private var selection: Setting = .chapters

    enum Setting: String, CaseIterable, Identifiable {
        case chapters, speed, aspect, zoomMode, verticalShift, upscale, ambient, deinterlace, info, output
        case audioTrack, audioOutput, audioDelay, volumeBoost
        case subtitleTrack, onlineSubtitles, subtitleDelay, subtitleSize, subtitlePosition, subtitleBackground, subtitleFont
        var id: String { rawValue }
        var supportsAirPlay: Bool { [.chapters, .speed, .info, .output].contains(self) }
        var group: String {
            switch self {
            case .chapters, .speed, .aspect, .zoomMode, .verticalShift, .upscale, .ambient, .deinterlace, .info: "视频"
            case .audioTrack, .audioOutput, .audioDelay, .volumeBoost: "音频"
            case .output: "输出"
            default: "字幕"
            }
        }
        var title: String {
            switch self {
            case .chapters: "章节"; case .speed: "播放速度"; case .aspect: "宽高比"; case .zoomMode: "缩放"
            case .verticalShift: "垂直偏移"; case .upscale: "AI 超分"; case .ambient: "环境光模式"; case .deinterlace: "去隔行"
            case .info: "媒体信息"; case .output: "输出与画中画"; case .audioTrack: "音轨"; case .audioOutput: "声音输出"; case .audioDelay: "音频延迟"; case .volumeBoost: "音量增强"
            case .subtitleTrack: "字幕轨"; case .onlineSubtitles: "在线字幕"; case .subtitleDelay: "字幕同步"; case .subtitleSize: "字幕大小"
            case .subtitlePosition: "字幕位置"; case .subtitleBackground: "字幕背景"; case .subtitleFont: "字体"
            }
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(["视频", "音频", "字幕", "输出"], id: \.self) { group in
                        Text(group.uppercased()).font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.top, 10)
                        ForEach(Setting.allCases.filter { $0.group == group }) { s in
                            Button { selection = s } label: {
                                HStack {
                                    Text(s.title)
                                    Spacer()
                                    Text(summary(s)).foregroundStyle(.secondary).lineLimit(1)
                                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 7).contentShape(Rectangle())
                                .background(selection == s ? Color.white.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 7))
                            }
                            .buttonStyle(.plain)
                            .disabled(player.usesSystemVideoOutput && !s.supportsAirPlay)
                        }
                    }
                }
                .padding(8)
            }
            .frame(width: 270)
            Divider().overlay(.white.opacity(0.15))
            ScrollView {
                if player.usesSystemVideoOutput && !selection.supportsAirPlay {
                    Text("画中画 / AirPlay 使用默认音轨；本机字幕、画面处理和音频增强暂不可用。").foregroundStyle(.secondary).padding()
                } else { detail.padding(10) }
            }.frame(maxWidth: .infinity)
        }
        .font(.system(size: 13))
        .foregroundStyle(.white)
        .background(Color(white: 0.07).opacity(0.97), in: RoundedRectangle(cornerRadius: 16))
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.12)))
        .shadow(radius: 30)
        .onTapGesture {}   // swallow so the video tap handler does not close it
    }

    private func summary(_ s: Setting) -> String {
        if player.usesSystemVideoOutput && !s.supportsAirPlay { return "系统播放下不可用" }
        switch s {
        case .chapters: return player.chapters.last(where: { $0.start <= player.position })?.title ?? (player.chapters.isEmpty ? "无" : "")
        case .speed: return String(format: "%.2g×", player.rate)
        case .aspect: return player.aspect == .auto ? "自动" : player.aspect.rawValue
        case .zoomMode: return ["fit": "适应", "fill": "填充", "stretch": "拉伸"][player.gravity.rawValue] ?? ""
        case .verticalShift: return player.verticalShift == 0 ? "关" : String(format: "%+.0f%%", player.verticalShift * 100)
        case .upscale: return ["off": "关", "auto": "自动", "on": "开"][player.upscale.rawValue] ?? ""
        case .ambient: return ambientTitle(player.ambient)
        case .deinterlace: return player.deinterlace.rawValue
        case .info: return ""
        case .output:
            if player.airPlayActive { return "AirPlay" }
            if player.pictureInPictureActive { return "画中画" }
            return player.isFullScreen ? "全屏" : ""
        case .audioTrack: return player.audioOptions.first { $0.audioIndex == player.selectedAudio }?.title ?? "—"
        case .audioOutput: return (AudioOutputMode(rawValue: player.prefs.audioOutputMode) ?? .automatic).title
        case .audioDelay: return String(format: "%+.2f 秒", player.audioDelay)
        case .volumeBoost: return "\(Int(player.volume * 100))%"
        case .subtitleTrack: return player.selectedSubtitle == nil ? "关" : (player.subtitleOptions.first { $0.source == player.selectedSubtitle }?.title ?? "开")
        case .subtitleDelay: return player.syncBusy ? "分析中…" : String(format: "%+.2f 秒", player.subtitleDelay)
        case .onlineSubtitles: return player.onlineBusy ? "…" : "OpenSubtitles"
        case .subtitleSize: return "\(Int(player.prefs.subtitleStyle.scale * 100))%"
        case .subtitlePosition: return "\(Int(player.prefs.subtitleStyle.verticalPosition))"
        case .subtitleBackground: return backgroundTitle(player.prefs.subtitleStyle.background)
        case .subtitleFont: return player.prefs.subtitleStyle.fontName
        }
    }

    @ViewBuilder private var detail: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch selection {
            case .chapters:
                if player.chapters.isEmpty { Text("此视频没有章节").foregroundStyle(.secondary).padding() }
                ForEach(player.chapters) { c in
                    option("\(c.title.isEmpty ? "章节 \(c.id + 1)" : c.title)", detail: formatTime(c.start),
                           checked: player.position >= c.start && player.position < c.end) { player.seek(to: c.start) }
                }
            case .speed:
                ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3], id: \.self) { r in
                    option(r == 1 ? "正常" : String(format: "%.2g×", r), checked: abs(player.rate - r) < 0.01) { player.setRate(r) }
                }
            case .aspect:
                ForEach(AspectOverride.allCases, id: \.self) { a in
                    option(aspectTitle(a), checked: player.aspect == a) { player.setAspect(a) }
                }
            case .zoomMode:
                option("适应", checked: player.gravity == .fit) { player.setGravity(.fit) }
                option("填充（裁切黑边）", checked: player.gravity == .fill) { player.setGravity(.fill) }
                option("拉伸", checked: player.gravity == .stretch) { player.setGravity(.stretch) }
                stepper("放大", value: player.zoom, range: 1...2, step: 0.05, format: "%.0f%%", scale: 100) { player.setZoom($0) }
            case .verticalShift:
                stepper("垂直偏移", value: player.verticalShift, range: -1...1, step: 0.1, format: "%+.0f%%", scale: 100) {
                    player.verticalShift = $0; player.videoView.verticalShift = $0
                }
                Text("用于把 2.35:1 等宽银幕画面上移/下移，给字幕留出黑边。").font(.caption).foregroundStyle(.secondary).padding(8)
            case .upscale:
                option("关", checked: player.upscale == .off) { player.setUpscale(.off) }
                option("自动", detail: "仅在低分辨率视频时启用", checked: player.upscale == .auto) { player.setUpscale(.auto) }
                option("开", checked: player.upscale == .on) { player.setUpscale(.on) }
            case .ambient:
                ForEach(AmbientMode.allCases, id: \.self) { a in option(ambientTitle(a), checked: player.ambient == a) { player.setAmbient(a) } }
                Text("在画面四周的黑边中延伸视频的颜色。").font(.caption).foregroundStyle(.secondary).padding(8)
            case .deinterlace:
                ForEach(DeinterlaceMode.allCases, id: \.self) { d in
                    option(["off": "关", "yadif": "YADIF", "bwdif": "BWDIF（高质量）", "linear": "线性"][d.rawValue] ?? d.rawValue,
                           checked: player.deinterlace == d) { player.setDeinterlace(d) }
                }
            case .info: MediaInfoList()
            case .output:
                // Moved here from the dock: the transport bar keeps only scrubber / prev / play / next / settings.
                HStack(spacing: 10) {
                    RoutePicker(controller: player.airPlay).frame(width: 22, height: 22)
                    Text("AirPlay / 隔空播放")
                    Spacer()
                    if player.airPlayActive { Text("正在投放").foregroundStyle(Theme.accent) }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                option("画中画", checked: player.pictureInPictureActive) { player.togglePiP() }
                option(player.isFullScreen ? "退出全屏" : "进入全屏", checked: player.isFullScreen) { player.toggleFullScreen() }
                option("窗口置顶", checked: player.floatOnTop) { player.perform(.floatOnTop) }
            case .audioTrack:
                ForEach(player.audioOptions) { t in
                    option(t.title, detail: t.detail, checked: t.audioIndex == player.selectedAudio) { if let i = t.audioIndex, i >= 0 { player.selectAudio(i) } }
                }
                option("添加外挂音轨…", checked: false) { player.loadExternalAudio() }
            case .audioDelay:
                stepper("音频延迟", value: player.audioDelay, range: -5...5, step: 0.05, format: "%+.2f 秒") { player.setAudioDelay($0) }
            case .audioOutput:
                ForEach(AudioOutputMode.allCases, id: \.self) { mode in
                    option(mode.title, checked: player.prefs.audioOutputMode == mode.rawValue) {
                        player.prefs.audioOutputMode = mode.rawValue
                        player.engine?.setAudioOutputMode(mode)
                    }
                }
                Text("耳机无声时可切换立体声 PCM 作对照。自动模式保留系统支持的空间音频；PCM 模式不保留 Atmos 对象元数据。").font(.caption).foregroundStyle(.secondary).padding(12)
            case .volumeBoost:
                ForEach([1.0, 1.5, 2.0, 2.5, 3.0], id: \.self) { v in
                    option("\(Int(v * 100))%", checked: abs(player.volume - v) < 0.01) {
                        if player.prefs.volumeBoost < v { player.prefs.volumeBoost = v }
                        player.setVolume(v)
                    }
                }
            case .subtitleTrack:
                option("关", checked: player.selectedSubtitle == nil) { player.selectSubtitle(nil) }
                ForEach(player.subtitleOptions) { t in
                    option(t.title, detail: t.detail, checked: t.source == player.selectedSubtitle) { player.selectSubtitle(t.source) }
                }
                option("从文件载入字幕…", checked: false) { player.loadExternalSubtitle() }
                option("在线搜索字幕…", checked: false) { selection = .onlineSubtitles; player.searchOnlineSubtitles() }
                option(player.subtitlesVisible ? "隐藏字幕" : "显示字幕", checked: false) { player.toggleSubtitles() }
            case .subtitleDelay:
                stepper("字幕延迟", value: player.subtitleDelay, range: -30...30, step: 0.1, format: "%+.1f 秒") { player.setSubtitleDelay($0) }
                HStack(spacing: 8) {
                    ForEach([-1.0, -0.5, 0.5, 1.0], id: \.self) { d in
                        Button(String(format: "%+.1f", d)) { player.setSubtitleDelay(player.subtitleDelay + d) }.buttonStyle(.bordered)
                    }
                }.padding(.horizontal, 12)
                Divider().padding(.vertical, 6)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("根据音轨自动同步").font(.body.weight(.semibold))
                        Text("检测对白时间，自动计算字幕偏移（适用于外挂/在线下载的字幕）").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if player.syncBusy {
                        ProgressView().controlSize(.small)
                        Button("取消") { player.cancelSync() }.buttonStyle(.borderless)
                    } else {
                        Button("自动同步") { player.autoSyncSubtitles() }.buttonStyle(.borderedProminent).tint(Theme.accent)
                    }
                }.padding(12)
                if let status = player.syncStatus { Text(status).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12) }
            case .onlineSubtitles:
                HStack {
                    Text("从 OpenSubtitles 搜索当前影片的字幕").foregroundStyle(.secondary)
                    Spacer()
                    if player.onlineBusy { ProgressView().controlSize(.small) }
                    Button("搜索") { player.searchOnlineSubtitles() }.buttonStyle(.borderedProminent).tint(Theme.accent).disabled(player.onlineBusy)
                }.padding(12)
                if let status = player.onlineStatus { Text(status).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 12) }
                ForEach(player.onlineSubtitles.prefix(40)) { sub in
                    option("\(PlayerController.languageName(sub.language)) · \(sub.release.isEmpty ? sub.fileName : sub.release)",
                           detail: [sub.hashMatch ? "✓ 与文件完全匹配" : nil, "下载 \(sub.downloads) 次", sub.hearingImpaired ? "SDH" : nil,
                                    sub.aiTranslated ? "机器翻译" : nil, sub.uploader].compactMap { $0 }.joined(separator: " · "),
                           checked: player.externalSubtitlePath?.hasSuffix("/\(sub.id).srt") == true || player.externalSubtitlePath?.hasSuffix("/\(sub.id).ass") == true) {
                        player.downloadOnlineSubtitle(sub, autoSync: false)
                    }
                }
            case .subtitleSize:
                ForEach([(0.6, "极小"), (0.8, "小"), (1.0, "默认"), (1.25, "大"), (1.5, "更大")], id: \.0) { v, t in
                    option(t, checked: abs(player.prefs.subtitleStyle.scale - v) < 0.01) { var s = player.prefs.subtitleStyle; s.scale = v; player.setSubtitleStyle(s) }
                }
            case .subtitlePosition:
                stepper("位置", value: player.prefs.subtitleStyle.verticalPosition, range: 50...100, step: 5, format: "%.0f") {
                    var s = player.prefs.subtitleStyle; s.verticalPosition = $0; player.setSubtitleStyle(s)
                }
            case .subtitleBackground:
                ForEach(SubtitleStyle.Background.allCases, id: \.self) { b in
                    option(backgroundTitle(b), checked: player.prefs.subtitleStyle.background == b) { var s = player.prefs.subtitleStyle; s.background = b; player.setSubtitleStyle(s) }
                }
            case .subtitleFont:
                ForEach(["PingFang SC", "Helvetica Neue", "Avenir Next", "Songti SC", "Kaiti SC", "Menlo"], id: \.self) { f in
                    option(f, checked: player.prefs.subtitleStyle.fontName == f) { var s = player.prefs.subtitleStyle; s.fontName = f; player.setSubtitleStyle(s) }
                }
                option("粗体", checked: player.prefs.subtitleStyle.bold) { var s = player.prefs.subtitleStyle; s.bold.toggle(); player.setSubtitleStyle(s) }
                option("覆盖 ASS 样式", checked: player.prefs.subtitleStyle.overrideASS) { var s = player.prefs.subtitleStyle; s.overrideASS.toggle(); player.setSubtitleStyle(s) }
            }
        }
    }

    private func option(_ title: String, detail: String? = nil, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                    if let detail, !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if checked { Image(systemName: "checkmark").foregroundStyle(Theme.accent).fontWeight(.bold) }
            }
            .padding(.horizontal, 12).padding(.vertical, 7).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func stepper(_ title: String, value: Double, range: ClosedRange<Double>, step: Double, format: String, scale: Double = 1, set: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button { set(max(range.lowerBound, value - step)) } label: { Image(systemName: "minus.circle.fill").font(.title3) }.buttonStyle(.plain)
            Text(String(format: format, value * scale)).monospacedDigit().frame(minWidth: 70)
            Button { set(min(range.upperBound, value + step)) } label: { Image(systemName: "plus.circle.fill").font(.title3) }.buttonStyle(.plain)
            Button("重置") { set(range.contains(0) ? 0 : range.lowerBound == 1 ? 1 : range.upperBound) }.buttonStyle(.borderless)
        }
        .padding(12)
    }

    private func aspectTitle(_ a: AspectOverride) -> String {
        switch a {
        case .auto: "自动"; case .r4x3: "SDTV 4:3"; case .r16x10: "HDTV 16:10"; case .r16x9: "HDTV 16:9"
        case .r185: "1.85:1"; case .r200: "2.00:1"; case .r21x9: "2.35:1"; case .r239: "2.39:1"; case .r240: "2.40:1"; case .r36x10: "36:10"
        }
    }
    private func ambientTitle(_ a: AmbientMode) -> String {
        ["off": "关", "subtle": "柔和", "balanced": "均衡", "vivid": "鲜艳", "extreme": "强烈"][a.rawValue] ?? a.rawValue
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
                Button("导出播放诊断…") { player.exportPlaybackDiagnostics() }.buttonStyle(.bordered)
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
            .padding(8)
        } else { Text("暂无信息").foregroundStyle(.secondary).padding() }
    }
    private func kv(_ k: String, _ v: String) -> some View {
        VStack(alignment: .leading, spacing: 1) { Text(k).font(.caption).foregroundStyle(.secondary); Text(v).textSelection(.enabled) }
    }
    private func formatBytesRate(_ b: Int64) -> String { b > 0 ? String(format: "%.1f Mbps", Double(b) / 1_000_000) : "—" }
}
