import AppKit
import FreeFuseBackend
import FuseCore
import MediaLibrary
import MediaSources
import SwiftUI

/// Settings window mirroring Infuse 8 macOS tabs:
/// General · Library · Sync · Metadata & Artwork · Collections & Groups · Playback · Audio · Language · Hot Keys · Parental Controls.
struct SettingsView: View {
    @ObservedObject var model = AppModel.shared
    @State private var unlocked = false

    var body: some View {
        Group {
            if model.prefs.parentalEnabled && model.prefs.lockSettings && ParentalLock.passcode != nil && !unlocked {
                PasscodePrompt(title: "设置已被家长控制锁定") { unlocked = true }.frame(width: 520, height: 360)
            } else {
                TabView {
                    GeneralSettings().tabItem { Label("通用", systemImage: "gearshape") }
                    ProfileSettings().tabItem { Label("用户", systemImage: "person.2") }
                    LibrarySettings().tabItem { Label("资料库", systemImage: "books.vertical") }
                    StorageAndCacheSettings().tabItem { Label("存储与缓存", systemImage: "internaldrive") }
                    DownloadSettings().tabItem { Label("下载", systemImage: "arrow.down.circle") }
                    SyncSettings().tabItem { Label("同步", systemImage: "arrow.triangle.2.circlepath") }
                    MetadataSettingsPane().tabItem { Label("元数据与插图", systemImage: "photo.on.rectangle") }
                    CollectionSettings().tabItem { Label("合集与分组", systemImage: "square.stack") }
                    PlaybackSettings().tabItem { Label("播放", systemImage: "play.rectangle") }
                    AudioSettings().tabItem { Label("音频", systemImage: "speaker.wave.2") }
                    LanguageSettings().tabItem { Label("语言", systemImage: "globe") }
                    HotkeySettings().tabItem { Label("快捷键", systemImage: "keyboard") }
                    PluginSettings().tabItem { Label("插件", systemImage: "puzzlepiece.extension") }
                    ParentalSettings().tabItem { Label("家长控制", systemImage: "lock.shield") }
                }
                .frame(width: 740, height: 600)
            }
        }
        .environmentObject(model)
    }
}

private struct ProfileSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var name = ""
    @State private var edit: LibraryProfile?
    @State private var showEditor = false
    @State private var delete: LibraryProfile?
    @State private var showDelete = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Form {
            Section("当前用户") {
                Picker("使用", selection: Binding(get: { model.activeProfileID }, set: { id in
                    perform { try await model.selectProfile(id) }
                })) {
                    ForEach(model.profiles) { profile in
                        if let id = profile.id { Text(profile.name).tag(id) }
                    }
                }
            }
            Section("管理用户") {
                ForEach(model.profiles) { profile in
                    HStack {
                        Text(profile.name)
                        Spacer()
                        Button("重命名") { edit = profile; name = profile.name; showEditor = true }
                        if !profile.isDefault {
                            Button("删除…", role: .destructive) { delete = profile; showDelete = true }
                        }
                    }
                }
                Button("新建用户…") { edit = nil; name = ""; showEditor = true }
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .formStyle(.grouped)
        .disabled(model.changingProfile || busy)
        .alert(edit == nil ? "新建用户" : "重命名用户", isPresented: $showEditor) {
            TextField("名称", text: $name)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let value = name
                if let id = edit?.id { perform { try await model.renameProfile(id, name: value) } }
                else { perform { try await model.createProfile(value) } }
            }
        }
        .confirmationDialog("删除“\(delete?.name ?? "")”？", isPresented: $showDelete, titleVisibility: .visible) {
            Button("删除用户及其个人数据", role: .destructive) {
                if let id = delete?.id { perform { try await model.deleteProfile(id) } }
            }
        } message: {
            Text("该用户的观看记录、收藏和播放列表将被删除。")
        }
    }

    private func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do { try await operation() } catch { self.error = AppModel.describe(error) }
        }
    }
}

private struct GeneralSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var cloudCredentials = false
    var body: some View {
        Form {
            Section("云盘") { Button("云盘开发者凭据…") { cloudCredentials = true } }
            Section("界面") {
                Picker("外观", selection: $model.prefs.theme) { ForEach(AppTheme.allCases, id: \.self) { Text($0.title).tag($0) } }
                Toggle("显示文件名而非标题", isOn: $model.prefs.showFilenames)
                Toggle("海报下方显示标题", isOn: $model.prefs.showPosterTitles)
                Picker("排序方式", selection: $model.prefs.sortOrder) { ForEach(LibrarySortOrder.allCases, id: \.self) { Text($0.title).tag($0) } }
                Toggle("已观看标记", isOn: $model.prefs.watchedIndicators)
                Toggle("隐藏剧透（未看剧集模糊缩略图与简介）", isOn: $model.prefs.hideSpoilers)
                Toggle("文件管理（允许重命名/删除）", isOn: $model.prefs.fileManagement)
            }
            Section("主页") {
                Picker("每日精选", selection: $model.prefs.picksOfTheDay) { ForEach(PicksMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                Toggle("“接下来”列表", isOn: $model.prefs.upNextList)
                Toggle("自动选择下一集", isOn: $model.prefs.autoSelectNext)
                HomeRowEditor()
            }
            Section("在线字幕（OpenSubtitles）") {
                Toggle("缺少偏好语言字幕时自动下载", isOn: $model.prefs.downloadSubtitles)
                OpenSubtitlesAccount()
                Text("下载的字幕若不是与文件完全匹配的版本，会自动按音轨对齐时间轴。API Key 可在 opensubtitles.com › 个人资料 › API consumers 免费申请；登录账号可提高每日下载次数。凭据只保存在钥匙串。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("其他在线字幕源") {
                ForEach(SubtitleSearchProvider.allCases, id: \.self) { provider in
                    SubtitleProviderAccount(provider: provider)
                }
            }
            Section("在线字幕代理") {
                SubtitleProxySettings()
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $cloudCredentials) { CloudCredentialEditor().environmentObject(model) }
    }
}

/// Infuse "Edit Home" (HomeOrderViewControllerMacOS): reorder and hide rows.
private struct HomeRowEditor: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("主页行（拖动排序，取消勾选隐藏）").font(.caption).foregroundStyle(.secondary)
            List {
                ForEach(model.prefs.homeRows) { row in
                    Toggle(row.title, isOn: Binding(
                        get: { !model.prefs.hiddenHomeRows.contains(row) },
                        set: { on in
                            if on { model.prefs.hiddenHomeRows.removeAll { $0 == row } } else { model.prefs.hiddenHomeRows.append(row) }
                        }))
                }
                .onMove { model.prefs.homeRows.move(fromOffsets: $0, toOffset: $1) }
            }
            .frame(height: 190)
        }
    }
}

private struct LibrarySettings: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Section {
                Toggle("在 Spotlight 中搜索资料库", isOn: $model.spotlightEnabled)
                    .help("将电影和剧集的标题、简介与年份加入本机 Spotlight 索引。")
                Toggle("在侧边栏显示资料库", isOn: $model.prefs.showLibrary)
            }
            PlaybackWebhookSettingsView()
            Section("来源") {
                if model.sources.isEmpty { Text("尚未添加来源").foregroundStyle(.secondary) }
                ForEach(model.sources, id: \.id) { s in
                    HStack {
                        Image(systemName: s.symbol).frame(width: 20)
                        VStack(alignment: .leading) {
                            Text(s.displayName)
                            Text(s.kindName).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let phase = model.scanning[s.id] {
                            // 本地文件夹只显示文字进度，不转圈。
                            if s.kind != .local { ProgressView().controlSize(.small) }
                            Text(phase).font(.caption)
                        }
                        AvailabilityDot(state: model.availability[s.id])
                        Toggle(s.kind.isMediaServer ? "在全部中显示" : "在资料库中显示", isOn: Binding(get: { s.includedInLibrary },
                                                       set: { v in Task { if s.kind.isMediaServer { await model.setShowInAll(s.id, v) } else { await model.setLibraryMode(s.id, v) } } }))
                            .toggleStyle(.switch).controlSize(.small)
                    }
                }
            }
            Section {
                HStack {
                    Button("扫描变化") { model.scanAll() }
                    Button("刷新元数据") { model.refreshMetadata() }
                }
            }
            Section("本地磁盘护盘与扫盘") {
                let localSources = model.sources.filter { $0.kind == .local }
                if localSources.isEmpty {
                    Text("添加本地或外接硬盘文件夹后，可在此查看物理介质类型并控制护盘策略。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(localSources, id: \.id) { s in
                        let profile = model.backend.diskProfile(for: s) ?? .internalSSD
                        let protected = model.backend.isDiskProtected(s)
                        HStack(spacing: 10) {
                            Image(systemName: diskSymbol(profile))
                                .foregroundStyle(protected ? Theme.accent : .secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(s.displayName).fontWeight(.medium)
                                    Text(profile.displayName)
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 2)
                                        .background((protected ? Theme.accent : Color.secondary).opacity(0.14), in: Capsule())
                                        .foregroundStyle(protected ? Theme.accent : .secondary)
                                }
                                Text(s.url?.path ?? "")
                                    .font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            }
                            Spacer()
                            Toggle("护盘", isOn: Binding(
                                get: { protected },
                                set: { enabled in
                                    Task {
                                        var opts = s.indexing ?? SourceIndexingOptions()
                                        opts.diskProtection = enabled
                                        if opts.preCacheDetailsExplicit != true {
                                            opts.preCacheDetails = !enabled
                                        }
                                        try? await model.backend.setIndexing(connectionID: s.id, options: opts)
                                        await model.reloadSources()
                                    }
                                }
                            ))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                        }
                    }
                    Text("全部本地磁盘（内置 SSD、外接 SSD、机械硬盘 HDD）默认开启护盘：扫盘不打开视频文件、停用 60 秒轮询并跳过中段抽帧与后台自动扫盘；技术参数在打开详情页或起播时按需补全。外接盘与机械盘在主动探测时额外启用单并发与 I/O 限速。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func diskSymbol(_ profile: DiskProfile) -> String {
        switch profile {
        case .internalSSD: "internaldrive"
        case .externalSSD: "externaldrive.fill"
        case .rotationalHDD: "opticaldisc"
        case .networkMount: "externaldrive.connected.to.line.below"
        }
    }
}

private struct SyncSettings: View {
    var body: some View {
        Form {
            Section("Trakt") {
                LabeledContent("状态", value: "未连接")
                Text("Trakt 同步需要 OAuth 登录，本版本未接入（不会联网登录）。").font(.caption).foregroundStyle(.secondary)
            }
            Section("iCloud") {
                LabeledContent("状态", value: "未启用")
                Text("观看进度与设置的 iCloud 同步需要开发者签名与 CloudKit 容器，本版本保存在本机数据库。").font(.caption).foregroundStyle(.secondary)
            }
            Section("媒体服务器") {
                Text("Emby / Jellyfin / Plex 的播放进度和已观看状态会实时回报给服务器，并在离线时排队重发。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct MetadataSettingsPane: View {
    static let ratingChoices: [(String, String)] = [("personal", "个人评分"), ("douban", "豆瓣"), ("tmdb", "TMDB / TVmaze / 服务器"),
                                                    ("imdb", "IMDb"), ("rottentomatoes", "烂番茄"), ("metacritic", "Metacritic")]
    @EnvironmentObject var model: AppModel
    @State private var tmdbSaved = (try? BackendSecrets().tmdbCredential()) != nil
    @State private var tmdbInput = ""
    @State private var omdbSaved = BackendSecrets().omdbAPIKey() != nil
    @State private var omdbInput = ""
    var body: some View {
        Form {
            Section("元数据") {
                Toggle("联网获取元数据", isOn: $model.prefs.metadataFetching)
                Toggle("优先本地元数据（NFO）", isOn: $model.prefs.preferLocalMetadata)
                Text("关闭时在线资料覆盖 NFO 中的文字，NFO 只补空缺；NFO 里的 TMDB/IMDb 编号仍用于精确匹配。更改对之后识别或刷新的条目生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("评分") {
                Toggle("显示评分", isOn: $model.prefs.showExternalRatings)
                Picker("显示范围", selection: $model.prefs.ratingScope) { ForEach(RatingScope.allCases, id: \.self) { Text($0.title).tag($0) } }
                    .disabled(!model.prefs.showExternalRatings)
                ForEach(Self.ratingChoices, id: \.0) { key, title in
                    Toggle(title, isOn: Binding(get: { model.prefs.ratingSources.contains(key) }, set: { on in
                        model.prefs.ratingSources.removeAll { $0 == key }; if on { model.prefs.ratingSources.append(key) }
                    })).disabled(!model.prefs.showExternalRatings)
                }
            }
            Section("插图") {
                Toggle("优先本地插图（poster.jpg / fanart.jpg）", isOn: $model.prefs.preferLocalArtwork)
                Toggle("优先内嵌插图", isOn: $model.prefs.preferEmbeddedArtwork)
                ArtworkCacheRow()
            }
            Section("TMDB") {
                HStack {
                    SecureField(tmdbSaved ? "已保存在钥匙串（输入新值以替换）" : "API Key 或 Read Access Token", text: $tmdbInput)
                    Button("保存") {
                        try? BackendSecrets().setTMDBCredential(tmdbInput.trimmingCharacters(in: .whitespacesAndNewlines))
                        tmdbSaved = !tmdbInput.isEmpty; tmdbInput = ""; model.applyMetadataSettings()
                    }.disabled(tmdbInput.isEmpty)
                    if tmdbSaved { Button("移除", role: .destructive) { try? BackendSecrets().setTMDBCredential(nil); tmdbSaved = false; model.applyMetadataSettings() } }
                }
                Text("未配置 TMDB 时，电影使用 NFO 与文件名识别，剧集使用 TVmaze。保存后立即用于新的识别；已有条目在刷新元数据或重新扫描后更新。").font(.caption).foregroundStyle(.secondary)
            }
            Section("评分（OMDb）") {
                HStack {
                    SecureField(omdbSaved ? "已保存在钥匙串（输入新值以替换）" : "OMDb API Key", text: $omdbInput)
                    Button("保存") {
                        try? BackendSecrets().setOMDbAPIKey(omdbInput.trimmingCharacters(in: .whitespacesAndNewlines))
                        omdbSaved = !omdbInput.isEmpty; omdbInput = ""
                    }.disabled(omdbInput.isEmpty)
                    if omdbSaved { Button("移除", role: .destructive) { try? BackendSecrets().setOMDbAPIKey(nil); omdbSaved = false } }
                }
                Text("配置后详情页显示 IMDb、烂番茄、Metacritic 评分（omdbapi.com 免费 key，每天 1000 次）。豆瓣评分无需 key。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

private struct CollectionSettings: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Toggle("将系列电影归入合集", isOn: $model.prefs.groupMoviesIntoCollections)
            Toggle("自定义合集", isOn: $model.prefs.customCollections)
            Toggle("智能分组（类型 / 年代）", isOn: $model.prefs.smartGroups)
        }
        .formStyle(.grouped)
    }
}

private struct PlaybackSettings: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Section("通用") {
                Picker("字幕", selection: $model.prefs.subtitleAuto) { ForEach(SubtitleAutoMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                Picker("跳转方式", selection: $model.prefs.skipMode) { ForEach(SkipMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                Picker("快进", selection: $model.prefs.forwardSkip) { ForEach([5.0, 10, 15, 30, 45, 60], id: \.self) { Text("\(Int($0)) 秒").tag($0) } }
                Picker("后退", selection: $model.prefs.backwardSkip) { ForEach([5.0, 10, 15, 30, 45, 60], id: \.self) { Text("\(Int($0)) 秒").tag($0) } }
                Toggle("连续播放", isOn: $model.prefs.continuousPlay)
                Picker("继续播放", selection: $model.prefs.resumeMode) { ForEach(ResumeMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                Picker("流媒体缓存", selection: $model.prefs.streamingCache) {
                    Text("自动").tag("automatic"); Text("有限").tag("limited"); Text("仅内存").tag("memoryOnly"); Text("旧版").tag("legacy")
                }
                Text("切换流媒体缓存模式实时生效，下次播放即启用新策略。选择「仅内存」时，流媒体缓冲与时间轴缩略图均仅驻留内存，播放期零写入本机 SSD。")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("默认速度", selection: $model.prefs.defaultSpeed) { ForEach([0.75, 1, 1.25, 1.5, 2], id: \.self) { Text(String(format: "%.2g×", $0)).tag($0) } }
                Picker("跳过片头", selection: $model.prefs.skipIntros) { ForEach(AutoSkipMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                Picker("跳过片尾", selection: $model.prefs.skipCredits) { ForEach(AutoSkipMode.allCases, id: \.self) { Text($0.title).tag($0) } }
                Text("优先使用服务器标记（Jellyfin 媒体片段、Emby 章节标记、Plex 片头/片尾标记），没有时按章节名称识别。自动（延迟）会倒数 5 秒，可取消。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("视频") {
                Toggle("HDR", isOn: $model.prefs.hdrEnabled)
                Toggle("杜比视界", isOn: $model.prefs.dolbyVision)
                Toggle("杜比视界 P7 FEL 12-bit 完整重建", isOn: $model.prefs.dolbyVisionFEL)
                Toggle("杜比视界 L2/L8 目标显示微调", isOn: $model.prefs.dolbyVisionTrims)
                Picker("HDR 色调映射", selection: $model.prefs.toneMapping) {
                    Text("BT.2390（推荐）").tag("bt2390")
                    Text("Spline（自适应曲线）").tag("spline")
                    Text("Hable").tag("hable")
                    Text("Reinhard").tag("reinhard")
                    Text("裁切").tag("clip")
                }
                Toggle("动态峰值检测（无动态元数据 HDR）", isOn: $model.prefs.dynamicPeakDetection)
                Toggle("自动适配参考模式白点（100 / 203 nit）", isOn: $model.prefs.autoReferenceWhite)
                Toggle("8-bit 输出抖动降噪（消除色带）", isOn: $model.prefs.dithering)
                Picker("二次元画质增强", selection: $model.prefs.animeMode) {
                    ForEach(AnimeEnhancementMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                Picker("轻量降噪", selection: $model.prefs.denoiseLevel) {
                    ForEach(DenoiseLevel.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                Picker("3D 转 2D", selection: $model.prefs.stereo3DMode) {
                    ForEach(Stereo3DMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                Toggle("蓝光 / DVD 交互式光盘菜单", isOn: $model.prefs.discInteractiveMenus)
                Picker("AI 超分", selection: $model.prefs.upscale) { Text("关").tag("off"); Text("自动").tag("auto"); Text("开").tag("on") }
                Picker("环境光模式", selection: $model.prefs.ambient) {
                    Text("关").tag("off"); Text("柔和").tag("subtle"); Text("均衡").tag("balanced"); Text("鲜艳").tag("vivid"); Text("强烈").tag("extreme")
                }
                Picker("去隔行", selection: $model.prefs.deinterlace) { ForEach(DeinterlaceMode.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) } }
                Toggle("硬件解码", isOn: $model.prefs.hardwareDecoding)
                Toggle("全屏时黑屏其他显示器", isOn: $model.prefs.blankOtherDisplays)
                Toggle("全屏时右上角显示时间与电量", isOn: $model.prefs.showFullScreenStatus)
                Toggle("播放结束后自动退出全屏", isOn: $model.prefs.exitFullScreenOnEnd)
                Picker("显示播放统计", selection: $model.prefs.hud) { Text("关").tag(HUDMode.off); Text("简单").tag(HUDMode.simple); Text("完整").tag(HUDMode.full) }
            }
            Section("服务器转码（Emby / Jellyfin / Plex）") {
                Picker("质量", selection: $model.prefs.transcoding) { ForEach(TranscodeQuality.allCases, id: \.self) { Text($0.title).tag($0) } }
            }
            Section("字幕外观") { SubtitleStyleEditor(style: $model.prefs.subtitleStyle) }
        }
        .formStyle(.grouped)
    }
}

private struct SubtitleStyleEditor: View {
    @Binding var style: SubtitleStyle
    var body: some View {
        Picker("字体", selection: $style.fontName) {
            ForEach(["PingFang SC", "Helvetica Neue", "Avenir Next", "Songti SC", "Kaiti SC", "Menlo"], id: \.self) { Text($0).tag($0) }
        }
        Picker("大小", selection: $style.scale) { ForEach([(0.6, "极小"), (0.8, "小"), (1.0, "默认"), (1.25, "大"), (1.5, "更大")], id: \.0) { Text($0.1).tag($0.0) } }
        Picker("背景", selection: $style.background) {
            ForEach(SubtitleStyle.Background.allCases, id: \.self) { b in Text(b == .none ? "无" : b == .opaque ? "不透明" : "\(b.rawValue)%").tag(b) }
        }
        Toggle("粗体", isOn: $style.bold)
        Slider(value: $style.outlineWidth, in: 0...3) { Text("描边") }
        Slider(value: $style.verticalPosition, in: 50...100) { Text("位置") }
        Slider(value: $style.hdrBrightness, in: 0.3...1.5) { Text("HDR 字幕亮度") }
        Toggle("覆盖 ASS/SSA 样式", isOn: $style.overrideASS)
    }
}

private struct AudioSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var outputDevices: [AudioOutputDeviceInfo] = []
    @State private var hardwareWatcher: CoreAudioHardwareControl?

    var body: some View {
        Form {
            Section("输出设备") {
                Picker("音频输出设备", selection: $model.prefs.audioOutputDeviceUID) {
                    Text("跟随系统默认").tag(nil as String?)
                    ForEach(outputDevices) { dev in
                        Text("\(dev.name)（\(dev.outputChannels)ch）").tag(Optional(dev.uid))
                    }
                    if let currentUID = model.prefs.audioOutputDeviceUID,
                       !outputDevices.contains(where: { $0.uid == currentUID }) {
                        Text("已保存设备（当前未连接）").tag(Optional(currentUID))
                    }
                }
                Text("可指定独立 DAC 或外接声卡，在设备断开时自动安全回退至系统默认输出。").font(.caption).foregroundStyle(.secondary)
            }
            Picker("声音输出", selection: $model.prefs.audioOutputMode) {
                ForEach(AudioOutputMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
            }
            Text("自动保留系统支持的多声道与空间音频。耳机无声时可尝试立体声 PCM；多声道 PCM 不保留 Atmos 对象元数据。").font(.caption).foregroundStyle(.secondary)
            Section("空间音频与耳机环绕") {
                let spatialMode = SpatialAudioMode(rawValue: model.prefs.spatialAudioMode) ?? .automatic
                let surroundMode = HeadphoneSurroundMode(rawValue: model.prefs.headphoneSurround) ?? .off
                let caps = SpatialAudioDeviceCapabilities.current(deviceUID: model.prefs.audioOutputDeviceUID)
                Picker("空间音频模式", selection: $model.prefs.spatialAudioMode) {
                    ForEach(SpatialAudioMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                Text("「自动」对齐 macOS 控制中心设置，原生支持多声道空间音频、头部追踪与立体声空间化（含自定义改名的 AirPods / Beats）。")
                    .font(.caption).foregroundStyle(.secondary)
                Text("当前设备路由：\(caps.routeSummary)（\(caps.routeDiagnosticLabel(mode: spatialMode, headphoneSurround: surroundMode))）")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("耳机虚拟环绕", selection: $model.prefs.headphoneSurround) {
                    ForEach(HeadphoneSurroundMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
                Text("为有线或普通立体声耳机提供自然交叉馈送与影院双耳环绕；开启后将自动暂停系统空间音频。")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("声道模式", selection: $model.prefs.channelMixMode) {
                    ForEach(AudioChannelMixMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
                }
            }
            Picker("音量增强", selection: $model.prefs.volumeBoost) { ForEach([1.0, 1.5, 2, 2.5, 3], id: \.self) { Text("最高 \(Int($0 * 100))%").tag($0) } }
            Picker("缩混音量", selection: $model.prefs.downmixVolume) { Text("原始").tag("original"); Text("标准化（防削波）").tag("normalized") }
            Text("多声道缩混至立体声时，“标准化”按矩阵峰值归一化防止爆音；“原始”保留原声道电平并在峰值超限时自动柔限幅。").font(.caption).foregroundStyle(.secondary)
            Toggle("缩混时包含 LFE", isOn: $model.prefs.lfeInDownmix)
            Toggle("响度标准化（−16 LUFS）", isOn: $model.prefs.loudnessNormalize)
            Picker("回放增益（ReplayGain）", selection: $model.prefs.replayGainMode) {
                ForEach(ReplayGainMode.allCases, id: \.self) { Text($0.title).tag($0.rawValue) }
            }
            Toggle("夜间模式（压缩动态范围，降低爆炸声并突出对白）", isOn: $model.prefs.nightMode)
            Toggle("杜比全景声（Atmos）", isOn: $model.prefs.dolbyAtmos)
            Toggle("音频直通（AC3/E-AC3 至支持的设备）", isOn: $model.prefs.audioPassthrough)
            Text("直通取决于当前输出设备的格式能力；不可用时自动解码为 PCM。").font(.caption).foregroundStyle(.secondary)
            Toggle("HDMI TrueHD / DTS-HD 直通（试验）", isOn: $model.prefs.hdmiTrueHDPassthrough)
                .disabled(model.prefs.videoHifiAutoSampleRate)
            Text("macOS 仅与输出设备协商 HDMI 载波格式（Dolby MAT / IEC-60958 HBR / non-mixable LPCM），无法验证功放接收端实际是否支持解码。若出现无声或异响，请关闭此项以自动回退无损 PCM；在部分直通模式下请在功放端调节音量。")
                .font(.caption).foregroundStyle(.secondary)
            Section("音乐播放（Hi-Fi）") {
                Toggle("自动匹配 DAC 硬件采样率（44.1k – 192kHz）", isOn: $model.prefs.hifiAutoSampleRate)
                Toggle("尝试独占硬件模式（Hog Mode）", isOn: $model.prefs.hifiExclusiveMode)
                    .disabled(!model.prefs.hifiAutoSampleRate)
                Text("在纯音乐窗口播放无损音频时，自动切换目标音频输出设备至源文件采样率，关闭窗口后自动恢复。").font(.caption).foregroundStyle(.secondary)
            }
            Section("视频播放（Hi-Fi）") {
                Toggle("自动匹配 DAC 硬件采样率（44.1k – 192kHz）", isOn: $model.prefs.videoHifiAutoSampleRate)
                Toggle("尝试独占硬件模式（Hog Mode）", isOn: $model.prefs.videoHifiExclusiveMode)
                    .disabled(!model.prefs.videoHifiAutoSampleRate)
                Text("在视频窗口播放本地或远程音轨时匹配指定输出设备采样率；关闭播放窗或开启 AirPlay/画中画时自动恢复。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            let watcher = hardwareWatcher ?? CoreAudioHardwareControl()
            watcher.onOutputDevicesChange = { [weak watcher] in
                Task { @MainActor [weak watcher] in
                    guard let watcher else { return }
                    outputDevices = watcher.outputDevices()
                }
            }
            watcher.onDefaultOutputDeviceChange = { [weak watcher] in
                Task { @MainActor [weak watcher] in
                    guard let watcher else { return }
                    outputDevices = watcher.outputDevices()
                }
            }
            hardwareWatcher = watcher
            outputDevices = watcher.outputDevices()
        }
        .onDisappear {
            hardwareWatcher?.onOutputDevicesChange = nil
            hardwareWatcher?.onDefaultOutputDeviceChange = nil
            hardwareWatcher = nil
        }
    }
}

private struct LanguageSettings: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Form {
            Section("音轨语言（按优先顺序，ISO 639 代码，逗号分隔）") {
                TextField("音频", text: Binding(get: { model.prefs.preferredAudioLanguages.joined(separator: ", ") },
                                               set: { model.prefs.preferredAudioLanguages = Self.parse($0) }))
            }
            Section("字幕语言") {
                TextField("字幕", text: Binding(get: { model.prefs.preferredSubtitleLanguages.joined(separator: ", ") },
                                               set: { model.prefs.preferredSubtitleLanguages = Self.parse($0) }))
            }
            Section("元数据") {
                Picker("元数据语言", selection: $model.prefs.metadataLanguage) {
                    Text("简体中文").tag("zh-CN"); Text("繁體中文").tag("zh-TW"); Text("English").tag("en-US"); Text("日本語").tag("ja-JP")
                }
                Picker("插图语言", selection: $model.prefs.artworkLanguage) { Text("自动").tag("auto"); Text("中文").tag("zh"); Text("English").tag("en"); Text("无文字").tag("none") }
            }
        }
        .formStyle(.grouped)
    }
    static func parse(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == "," || $0 == " " }).map { $0.lowercased() }.filter { !$0.isEmpty }
    }
}

private struct HotkeySettings: View {
    @EnvironmentObject var model: AppModel
    @State private var recording: HotkeyAction?
    @State private var monitor: Any?
    var body: some View {
        VStack(alignment: .leading) {
            List {
                ForEach(["播放", "视频", "音频", "字幕"], id: \.self) { group in
                    Section(group) {
                        ForEach(HotkeyAction.allCases.filter { $0.group == group }) { a in
                            HStack {
                                Text(a.title)
                                Spacer()
                                Button(recording == a ? "按下新的快捷键…" : (model.prefs.hotkeys[a.rawValue] ?? HotkeyAction.defaults[a.rawValue])?.display ?? "—") {
                                    record(a)
                                }
                                .buttonStyle(.bordered).foregroundStyle(recording == a ? Theme.accent : .primary)
                            }
                        }
                    }
                }
            }
            HStack { Spacer(); Button("恢复默认") { model.prefs.hotkeys = HotkeyAction.defaults } }.padding()
        }
        .onDisappear { stop() }
    }
    private func record(_ a: HotkeyAction) {
        stop(); recording = a
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in
            if e.keyCode != 53 || !e.modifierFlags.intersection(KeyCombo.relevant).isEmpty {
                let combo = KeyCombo(event: e)
                for (k, v) in model.prefs.hotkeys where v == combo && k != a.rawValue { model.prefs.hotkeys.removeValue(forKey: k) }
                model.prefs.hotkeys[a.rawValue] = combo
            }
            stop(); return nil
        }
    }
    private func stop() { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil; recording = nil }
}

private struct PluginSettings: View {
    @ObservedObject var manager = PluginManager.shared
    @State private var statusText: String?
    @State private var pluginSource: PluginExtensionHandle?
    @State private var lanPlugin: PluginManager.LoadedPlugin?
    @State private var lanText = ""

    var body: some View {
        Form {
            Section("JavaScript 插件（独立进程沙盒 · FreeFusePluginHost）") {
                HStack {
                    Button("全部重载") { manager.reloadAll(); statusText = "已重载全部插件" }
                    Button("安装插件…") { installPlugin() }
                    Button("打开插件目录") { manager.openPluginsFolder() }
                    Spacer()
                    if let statusText { Text(statusText).font(.caption).foregroundStyle(.secondary) }
                }
                Text("每个已启用插件运行在独立可强杀的 FreeFusePluginHost 子进程中（500 ms 超时 SIGKILL、DNS-Pinned HTTPS 隔离，截屏需独立授予 screenshot 权限）。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if manager.plugins.isEmpty {
                    Text("未找到插件").foregroundStyle(.secondary)
                } else {
                    ForEach(manager.plugins, id: \.manifest.id) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.manifest.name).fontWeight(.semibold)
                                        Text("v\(item.manifest.version)").font(.caption).foregroundStyle(.secondary)
                                        if item.enabled, let pid = item.helperPID {
                                            Text("独立进程沙盒 · PID \(pid)")
                                                .font(.caption2)
                                                .foregroundStyle(.green)
                                        } else {
                                            Text("独立进程沙盒 · 未运行")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(item.manifest.description).font(.caption).foregroundStyle(.secondary)
                                    let normalized = item.manifest.normalizedPermissions.sorted()
                                    if !normalized.isEmpty {
                                        Text("申请权限：" + normalized.map { "\(PluginManifest.permissionDisplayName($0)) (\($0))" }.joined(separator: " · "))
                                            .font(.caption2).foregroundStyle(.tertiary)
                                    }
                                    if normalized.contains("screenshot") {
                                        Text("包含独立截屏权限（screenshot）：允许插件触发当前会话窗口截屏")
                                            .font(.caption2).foregroundStyle(.orange)
                                    }
                                    if !item.approved {
                                        Text("需人工授权后方可启用（脚本更新或新增权限会自动撤销旧授权）")
                                            .font(.caption2).foregroundStyle(.orange)
                                    }
                                }
                                Spacer()
                                if !item.approved {
                                    Button("授权并启用") {
                                        manager.approveAndEnable(item.manifest.id)
                                        statusText = "已授权并启用 \(item.manifest.name)"
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                } else {
                                    Toggle("", isOn: Binding(
                                        get: { item.enabled },
                                        set: { manager.setEnabled(item.manifest.id, $0) }
                                    ))
                                    .labelsHidden()
                                    .toggleStyle(.switch)
                                }
                            }
                            if let err = item.error {
                                Text("加载错误：\(err)").font(.caption2).foregroundStyle(.red)
                            }
                            if item.approved, item.manifest.hasPermission("network.lan") {
                                Button("局域网地址…") {
                                    lanText = manager.lanEndpoints(for: item).joined(separator: ", ")
                                    lanPlugin = item
                                }
                            }
                            ForEach(manager.extensions.filter { $0.runtime.manifest.id == item.id }) { plugin in
                                if plugin.descriptor.kind == .source {
                                    Button("浏览\(plugin.title)") { pluginSource = plugin }
                                } else if plugin.descriptor.kind == .panel {
                                    DisclosureGroup(plugin.title) { PluginPanelFields(plugin: plugin) }
                                }
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section("插件控制台日志") {
                HStack {
                    Text("最近 \(manager.logs.count) 条日志").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("清空日志") { manager.clearLogs() }.disabled(manager.logs.isEmpty)
                }
                if manager.logs.isEmpty {
                    Text("暂无输出").font(.caption).foregroundStyle(.tertiary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(manager.logs.suffix(60)) { entry in
                                Text("[\(entry.pluginID)] \(entry.level.uppercased()): \(entry.message)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(entry.level == "error" ? .red : .primary)
                                    .textSelection(.enabled)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 140)
                }
            }
        }
        .sheet(item: $pluginSource) { PluginSourceBrowser(source: $0) }
        .sheet(item: $lanPlugin) { plugin in
            Form {
                TextField("IPv4 地址和端口，逗号分隔", text: $lanText, prompt: Text("127.0.0.1:8080"))
                if let statusText { Text(statusText).foregroundStyle(.secondary) }
                HStack {
                    Button("取消") { lanPlugin = nil }
                    Button("保存") {
                        let values = lanText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        if manager.setLANEndpoints(values, for: plugin.id) { lanPlugin = nil; statusText = "已更新局域网授权" }
                        else { statusText = "请输入有效的私有 IPv4 地址和明确端口，最多 16 个" }
                    }
                }
            }
            .padding(18)
            .frame(width: 460)
        }
        .formStyle(.grouped)
    }

    private func installPlugin() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "选择包含 manifest.json 的插件文件夹或 manifest.json 文件"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try manager.installPlugin(from: url)
            statusText = "安装成功"
        } catch {
            statusText = "安装失败：\(error.localizedDescription)"
        }
    }
}

private struct ParentalSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var hasPasscode = ParentalLock.passcode != nil
    var body: some View {
        Form {
            Toggle("启用家长控制", isOn: Binding(get: { model.prefs.parentalEnabled }, set: { on in
                if on && !hasPasscode { if setPasscode() { model.prefs.parentalEnabled = true } }
                else if !on { if verify() { model.prefs.parentalEnabled = false } }
                else { model.prefs.parentalEnabled = on }
            }))
            if model.prefs.parentalEnabled {
                Toggle("锁定设置", isOn: $model.prefs.lockSettings)
                Toggle("锁定添加来源", isOn: $model.prefs.lockAddFiles)
                Picker("允许的最高分级", selection: $model.prefs.maxContentRating) {
                    ForEach(["G", "PG", "PG-13", "R", "NC-17", "TV-Y", "TV-PG", "TV-14", "TV-MA"], id: \.self) { Text($0).tag($0) }
                }
                Button("修改密码…") { _ = setPasscode() }
                Text("超过分级的影片与剧集会在资料库中隐藏；未分级的内容不受影响。密码保存在钥匙串中。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
    private func setPasscode() -> Bool {
        guard let code = promptText("设置 4 位数字密码", message: "用于解锁设置和受限内容", secure: true),
              code.count >= 4, code.allSatisfy(\.isNumber) else { return false }
        ParentalLock.setPasscode(code); hasPasscode = true; return true
    }
    private func verify() -> Bool {
        guard let code = ParentalLock.passcode else { return true }
        return promptText("输入家长控制密码", message: "", secure: true) == code
    }
}

struct PasscodePrompt: View {
    let title: String
    let onUnlock: () -> Void
    @State private var code = ""
    @State private var wrong = false
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            SecureField("密码", text: $code).frame(width: 160).textFieldStyle(.roundedBorder)
                .onSubmit(check)
            if wrong { Text("密码错误").foregroundStyle(.red).font(.caption) }
            Button("解锁", action: check).keyboardShortcut(.defaultAction)
        }
        .padding(40)
    }
    private func check() {
        if code == ParentalLock.passcode { onUnlock() } else { wrong = true; code = "" }
    }
}

private struct OpenSubtitlesAccount: View {
    @State private var key = ""
    @State private var user = ""
    @State private var password = ""
    @State private var saved = BackendSecrets().openSubtitles()
    var body: some View {
        if let saved {
            LabeledContent("状态", value: saved.username.map { "已配置 · 账号 \($0)" } ?? "已配置 API Key（匿名下载）")
            Button("移除凭据", role: .destructive) { try? BackendSecrets().setOpenSubtitles(apiKey: nil, username: nil, password: nil); self.saved = nil }
        } else {
            SecureField("API Key", text: $key)
            TextField("用户名（可选）", text: $user)
            SecureField("密码（可选）", text: $password)
            Button("保存到钥匙串") {
                try? BackendSecrets().setOpenSubtitles(apiKey: key.trimmingCharacters(in: .whitespacesAndNewlines),
                                                       username: user.isEmpty ? nil : user, password: password.isEmpty ? nil : password)
                saved = BackendSecrets().openSubtitles(); key = ""; password = ""
            }.disabled(key.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}

private struct SubtitleProxySettings: View {
    private typealias Proxy = MediaSources.ProxyConfiguration
    @State private var kind: Proxy.Kind?
    @State private var host = ""
    @State private var port = ""
    @State private var username = ""
    @State private var password = ""
    @State private var status: String?
    @State private var error: String?

    var body: some View {
        Picker("连接方式", selection: $kind) {
            Text("跟随系统设置").tag(nil as Proxy.Kind?)
            Text("HTTP CONNECT").tag(Optional(Proxy.Kind.http))
            Text("SOCKS5").tag(Optional(Proxy.Kind.socks5))
        }
        if let kind {
            TextField("代理主机", text: $host, prompt: Text("127.0.0.1"))
            TextField("代理端口", text: $port, prompt: Text(kind == .http ? "8080" : "1080"))
            TextField("代理用户名（可选）", text: $username)
            if !username.isEmpty { SecureField("代理密码", text: $password) }
        }
        Button("保存字幕代理", action: save)
            .onAppear(perform: load)
        if let status { Text(status).font(.caption).foregroundStyle(.secondary) }
        if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }

    private func load() {
        do {
            let configuration = try BackendSecrets().subtitleProxyConfiguration()
            kind = configuration?.kind
            host = configuration?.host ?? ""
            port = configuration.map { String($0.port) } ?? ""
            username = configuration?.username ?? ""
            status = configuration == nil ? nil : "在线字幕代理已启用"
        } catch {
            self.error = "无法读取已保存的字幕代理"
        }
    }

    private func save() {
        do {
            if let kind {
                guard let port = Int(port), (1...65535).contains(port) else {
                    throw FormError("请填写有效的代理端口")
                }
                let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
                guard user.isEmpty || !password.isEmpty else { throw FormError("请填写代理密码") }
                let configuration = Proxy(kind: kind, host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                          port: port, username: user.isEmpty ? nil : user)
                try BackendSecrets().setSubtitleProxy(configuration, password: password)
                status = "在线字幕代理已启用"
            } else {
                try BackendSecrets().setSubtitleProxy(nil)
                status = "在线字幕跟随系统设置"
            }
            password = ""
            error = nil
        } catch {
            self.error = AppModel.describe(error)
        }
    }
}

private struct SubtitleProviderAccount: View {
    let provider: SubtitleSearchProvider
    @State private var key = ""
    @State private var configured = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent(provider.title, value: configured ? "已配置" : "未配置")
            if configured {
                Button("移除 \(provider.title) 凭据", role: .destructive) { save(nil) }
            } else {
                SecureField("\(provider.title) API Key", text: $key)
                Button("保存到钥匙串") { save(key) }
                    .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .onAppear { configured = BackendSecrets().subtitleAPIKey(for: provider) != nil }
    }

    private func save(_ value: String?) {
        do {
            try BackendSecrets().setSubtitleAPIKey(value, for: provider)
            configured = value != nil
            key = ""
            error = nil
        } catch {
            self.error = "\(provider.title) 凭据无法写入钥匙串"
        }
    }
}

/// 图片缓存占用与清除：只动 App 的远程图片缓存，不删资料库里已下载的海报。
private struct ArtworkCacheRow: View {
    @State private var bytes: Int64?
    @State private var confirming = false
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("图片缓存")
                Text("已用 \(bytes.map(Self.format) ?? "计算中…")，上限 \(Self.format(ArtworkDiskCache.shared.maximumBytes))；超出时自动删除最久未看的图片。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("清除…") { confirming = true }.disabled(bytes == 0)
        }
        .confirmationDialog("清除图片缓存？", isPresented: $confirming) {
            Button("清除", role: .destructive) { Task { await clear() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("服务器海报和横图将在下次浏览时重新下载；服务器离线期间会显示占位图。资料库本地海报不受影响。")
        }
        .task { await refresh() }
    }

    private func refresh() async {
        bytes = await Task.detached(priority: .utility) { ArtworkDiskCache.shared.currentBytes }.value
    }
    private func clear() async {
        await Task.detached(priority: .userInitiated) { ArtworkDiskCache.shared.removeAll() }.value
        try? await AppModel.shared.backend.clearCache(.l1Thumbs)
        ArtworkLoader.shared.clearMemory()
        await refresh()
    }
    private static func format(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: value)
    }
}

private struct StorageAndCacheSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var report: CacheUsageReport?
    @State private var busy = false
    @State private var clearNotice: String?

    var body: some View {
        Form {
            Section("L1 持久展示缓存（海报与元数据 · 不随重启丢失）") {
                Picker("L1 配额上限", selection: $model.prefs.l1CacheQuotaMB) {
                    Text("256 MB").tag(256)
                    Text("512 MB").tag(512)
                    Text("1 GB（默认）").tag(1024)
                    Text("2 GB").tag(2048)
                    Text("4 GB").tag(4096)
                }
                if let report {
                    LabeledContent("总占用", value: "\(fmt(report.l1.usedBytes)) / \(fmt(report.l1.maxBytes))（\(report.l1.fileCount) 项）")
                    LabeledContent("分项明细", value: "缩略图 \(fmt(report.l1.subcategories["thumbs"] ?? 0)) · 海报 \(fmt(report.l1.subcategories["artwork"] ?? 0)) · 抽帧 \(fmt(report.l1.subcategories["generated"] ?? 0))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("清理缩略图") { clear(.l1Thumbs) }
                    Button("清理抽帧图") { clear(.l1Generated) }
                    Button("清理全部 L1", role: .destructive) { clear(.l1All) }
                }
                .disabled(busy)
            }

            Section("L2 热播与预览缓存（≤ 磁盘可用空间 10%）") {
                Picker("L2 配额上限", selection: $model.prefs.l2CacheQuotaMB) {
                    Text("128 MB").tag(128)
                    Text("256 MB").tag(256)
                    Text("512 MB（默认）").tag(512)
                    Text("1 GB").tag(1024)
                    Text("2 GB").tag(2048)
                }
                if let report {
                    LabeledContent("总占用（有效上限）", value: "\(fmt(report.l2.usedBytes)) / \(fmt(report.l2.maxBytes))（\(report.l2.fileCount) 项）")
                    LabeledContent("分项明细", value: "流媒体 \(fmt(report.l2.subcategories["streaming"] ?? 0)) · 时间轴预览 \(fmt(report.l2.subcategories["timelinePreview"] ?? 0))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("清理流媒体缓存") { clear(.l2Streaming) }
                    Button("清理时间轴预览") { clear(.l2TimelinePreview) }
                    Button("清理全部 L2", role: .destructive) { clear(.l2All) }
                }
                .disabled(busy)
                if let clearNotice {
                    Text(clearNotice)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Section("L3 临时辅助缓存（128 MB 上限 · 30 天 TTL）") {
                if let report {
                    LabeledContent("总占用", value: "\(fmt(report.l3.usedBytes)) / \(fmt(report.l3.maxBytes))（\(report.l3.fileCount) 项）")
                    LabeledContent("分项明细", value: "旁挂文件 \(fmt(report.l3.subcategories["sidecars"] ?? 0)) · 在线字幕 \(fmt(report.l3.subcategories["subtitles"] ?? 0))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("清理旁挂缓存") { clear(.l3Sidecars) }
                    Button("清理在线字幕") { clear(.l3Subtitles) }
                    Button("清理全部 L3", role: .destructive) { clear(.l3All) }
                }
                .disabled(busy)
            }

            Section("总览与离线下载") {
                if let report {
                    LabeledContent("三层缓存合计", value: fmt(report.totalCacheBytes))
                    LabeledContent("离线下载已占用", value: fmt(report.downloadsBytes))
                } else {
                    ProgressView().controlSize(.small)
                }
                HStack {
                    Button("刷新统计") { Task { await refresh() } }
                    Button("清理全部三层缓存（保留离线下载）", role: .destructive) { clear(.all) }
                }
                .disabled(busy)
            }
        }
        .formStyle(.grouped)
        .task { await refresh() }
        .onChange(of: model.prefs.l1CacheQuotaMB) { _, _ in Task { try? await Task.sleep(for: .milliseconds(150)); await refresh() } }
        .onChange(of: model.prefs.l2CacheQuotaMB) { _, _ in Task { try? await Task.sleep(for: .milliseconds(150)); await refresh() } }
    }

    private func refresh() async {
        report = await model.backend.cacheUsageReport()
    }

    private func clear(_ category: CacheCategory) {
        busy = true
        clearNotice = nil
        Task {
            defer { busy = false }
            do {
                let result = try await model.backend.clearCache(category)
                if result.skippedActiveStreamingSessions > 0 {
                    clearNotice = "已跳过 \(result.skippedActiveStreamingSessions) 个正在播放的流媒体会话缓存（受租约保护），当前 L2 剩余占用 \(fmt(result.remainingBytes))。"
                }
            } catch {
                clearNotice = "清理失败：\(AppModel.describe(error))"
            }
            if category == .l1All || category == .l1Thumbs || category == .all {
                await Task.detached(priority: .userInitiated) { ArtworkDiskCache.shared.removeAll() }.value
                ArtworkLoader.shared.clearMemory()
            }
            await refresh()
        }
    }

    private func fmt(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

private struct DownloadSettings: View {
    @EnvironmentObject var model: AppModel
    @State private var currentDirectory: URL = DownloadManager.defaultDirectory
    @State private var switchingDirectory = false
    @State private var directoryError: String?
    @State private var directoryAlertError: String?

    private static let speedOptions: [(Double, String)] = [
        (0, "不限速"),
        (2, "2 MB/s"),
        (5, "5 MB/s"),
        (10, "10 MB/s"),
        (25, "25 MB/s"),
        (50, "50 MB/s"),
        (100, "100 MB/s"),
    ]

    var body: some View {
        Form {
            Section("传输与限速") {
                Picker("下载限速", selection: $model.prefs.downloadSpeedLimitMBps) {
                    ForEach(Self.speedOptions, id: \.0) { item in
                        Text(item.1).tag(item.0)
                    }
                }
                Stepper("最大并发下载数：\(model.prefs.downloadMaxConcurrent)", value: $model.prefs.downloadMaxConcurrent, in: 1...4)
            }

            Section("存储目录与离线播放") {
                LabeledContent("当前下载目录", value: currentDirectory.path)
                HStack {
                    Button("更改目录…") { pickDirectory() }
                        .disabled(switchingDirectory)
                    Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([currentDirectory]) }
                    if model.prefs.downloadDirectoryPath != nil {
                        Button("恢复默认") { switchDirectory(to: model.backend.configuration.dataDirectory.appendingPathComponent("Downloads", isDirectory: true), resetPref: true) }
                            .disabled(switchingDirectory)
                    }
                }
                if let directoryError {
                    Text(directoryError).font(.caption).foregroundStyle(.red)
                }
                Toggle("优先播放已下载的离线副本", isOn: $model.prefs.preferOfflinePlayback)
                Text("开启后，存在已完成离线下载的影片或剧集将直接播放本机副本，观看进度与已看状态仍自动同步回原条目与媒体服务器。")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("智能下载（剧集连续观看）") {
                Toggle("自动预下载后续未观看剧集", isOn: $model.prefs.smartDownloadsEnabled)
                Stepper("预下载后续集数：\(model.prefs.smartDownloadsNextEpisodes) 集", value: $model.prefs.smartDownloadsNextEpisodes, in: 1...10)
                    .disabled(!model.prefs.smartDownloadsEnabled)
                Toggle("看完后自动清理本集离线副本", isOn: $model.prefs.smartDownloadsDeleteWatched)
                Text("当非本地剧集播放完成或标记为已观看时，按设定自动预缓存后续未看剧集，并可选自动释放已看剧集的本地空间。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task {
            currentDirectory = model.downloads.directory
        }
        .alert("下载目录切换失败", isPresented: Binding(get: { directoryAlertError != nil }, set: { if !$0 { directoryAlertError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(directoryAlertError ?? "")
        }
    }

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = currentDirectory
        panel.prompt = "选择下载目录"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        switchDirectory(to: url, resetPref: false)
    }

    private func switchDirectory(to url: URL, resetPref: Bool) {
        let hasCompleted = model.downloadItems.contains { $0.state == .completed }
        var moveExisting = false
        if hasCompleted {
            let alert = NSAlert()
            alert.messageText = "迁移已完成下载？"
            alert.informativeText = "是否将当前下载目录中已完成的离线视频和旁挂字幕一并移动到新目录？"
            alert.addButton(withTitle: "移动文件")
            alert.addButton(withTitle: "仅更换目录")
            alert.addButton(withTitle: "取消")
            let resp = alert.runModal()
            if resp == .alertThirdButtonReturn { return }
            moveExisting = (resp == .alertFirstButtonReturn)
        }
        switchingDirectory = true
        directoryError = nil
        Task {
            defer { switchingDirectory = false }
            do {
                try await model.setDownloadDirectory(url, moveCompletedFiles: moveExisting, resetPreferenceToDefault: resetPref)
                currentDirectory = model.downloads.directory
            } catch {
                currentDirectory = model.downloads.directory
                let msg = "切换目录失败：\(AppModel.describe(error))"
                directoryError = msg
                directoryAlertError = msg
            }
        }
    }
}
