import AppKit
import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

/// Infuse "Files": saved shares with status, Add Files button, grid/list toggle.
struct FilesView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("filesGrid2") private var grid = true
    @State private var authorizingSource: SourceConfiguration?

    var body: some View {
        Group {
            if model.sources.isEmpty {
                // 空状态里直接给 Finder 选择入口，省掉先开面板再点“本地文件夹”的两步。
                VStack(spacing: 14) {
                    Image(systemName: "folder.badge.plus").font(.system(size: 64)).foregroundStyle(.secondary)
                    Text("还没有文件来源").font(.system(size: 26, weight: .bold))
                    Text("用 Finder 选一个文件夹扫描进资料库，或者连接 SMB / WebDAV / Plex / Emby / Jellyfin。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 460)
                    Button { model.pickLocalFolders() } label: { Label("选择文件夹…", systemImage: "folder.badge.plus") }
                        .buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).padding(40)
            } else if grid {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 200, maximum: 260), spacing: 22, alignment: .top)], alignment: .leading, spacing: 24) {
                        ForEach(model.sources) { s in
                            Button { model.route = .source(s.id) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    SourceTile(source: s).aspectRatio(1.9, contentMode: .fit)
                                        .offlineStyle(model.availability[s.id]?.isOffline == true)
                                        .overlay(alignment: .bottomTrailing) {
                                            // 本地文件夹扫描很快，不画转圈（网格里也没有放文字的位置）。
                                            if model.scanning[s.id] != nil, s.kind != .local { ProgressView().controlSize(.small).tint(.white).padding(10) }
                                        }
                                        .padding(.bottom, 4)
                                    Text(s.displayName).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                    Text(subtitle(s)).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }.buttonStyle(.plain).contextMenu { sourceMenu(s) }
                        }
                    }.padding(.horizontal, Theme.pagePadding).padding(.vertical, 20)
                }
            } else {
                List {
                    ForEach(model.sources) { s in
                        Button { model.route = .source(s.id) } label: {
                            HStack(spacing: 14) {
                                SourceTile(source: s, compact: true).frame(width: 84, height: 48)
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) { Text(s.displayName).font(.headline); AvailabilityDot(state: model.availability[s.id]) }
                                    Text(subtitle(s)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                // 本地文件夹只显示文字进度，不转圈。
                                if let m = model.scanning[s.id] {
                                    if s.kind != .local { ProgressView().controlSize(.small) }
                                    Text(m).font(.caption).foregroundStyle(.secondary)
                                }
                            }.padding(.vertical, 4).contentShape(Rectangle())
                        }.buttonStyle(.plain).contextMenu { sourceMenu(s) }
                    }
                    .onMove { from, to in Task { try? await model.backend.registry.move(fromOffsets: from, toOffset: to); await model.reloadSources() } }
                }
            }
        }
        .navigationTitle("文件")
        .sheet(item: $authorizingSource) { source in
            if let provider = source.cloudProvider {
                CloudShareForm(provider: provider, back: { authorizingSource = nil }, done: { authorizingSource = nil }, existingID: source.id)
                    .environmentObject(model).frame(width: 580, height: 520)
            }
        }
        .toolbar {
            Button { grid.toggle() } label: { Image(systemName: grid ? "list.bullet" : "square.grid.2x2") }.help("切换视图")
            Button { model.pickLocalFolders() } label: { Label("添加文件夹", systemImage: "folder.badge.plus") }
                .help("选择一个文件夹扫描进资料库")
            Button { model.showAddShare = true } label: { Text("添加文件").padding(.horizontal, 6) }.buttonStyle(.borderedProminent)
        }
    }

    private func subtitle(_ s: SourceConfiguration) -> String {
        var parts = [s.kindName]
        if let u = s.url, s.kind != .local { parts.append(u.host() ?? u.absoluteString) } else if let u = s.url { parts.append(u.path) }
        if let h = s.host { parts.append(h) }
        if s.kind.isMediaServer { parts.append(s.indexing?.libraryMode == true ? "资料库模式" : s.includedInLibrary ? "直连模式 · 在全部中显示" : "直连模式") }
        if case .offline(let why) = model.availability[s.id] { parts.append(why) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func sourceMenu(_ s: SourceConfiguration) -> some View {
        if s.kind == .cloud { Button("重新授权…") { authorizingSource = s } }
        if s.includedInLibrary { Button("扫描变更") { model.scan(s.id) } }
        if !s.kind.isMediaServer {
            Button(s.includedInLibrary ? "不在资料库中显示" : "在资料库中显示") { Task { await model.setLibraryMode(s.id, !s.includedInLibrary) } }
        }
        if s.kind.isMediaServer {
            Button(s.indexing?.libraryMode == true ? "切换为直连模式" : "切换为资料库模式") { Task { await model.setLibraryMode(s.id, !(s.indexing?.libraryMode ?? false)) } }
            Button(s.includedInLibrary ? "不在“全部”中显示" : "在“全部”中显示") { Task { await model.setShowInAll(s.id, !s.includedInLibrary) } }
        }
        Button("只看此来源") { model.scope = .connection(s.id); model.route = .home }.disabled(!s.includedInLibrary)
        Button("重新检测连接") { Task { await model.backend.refreshAvailability(connectionID: s.id) } }
        Toggle("自动扫描变更", isOn: Binding(get: { s.indexing?.autoScan != false }, set: { v in
            Task { var o = s.indexing ?? SourceIndexingOptions(); o.autoScan = v; try? await model.backend.setIndexing(connectionID: s.id, options: o); await model.reloadSources() }
        }))
        Button("重命名…") {
            if let n = promptText("重命名", initial: s.displayName) { Task { var c = s; c.displayName = n; try? await model.backend.registry.update(c); await model.reloadSources() } }
        }
        Divider()
        Button("移除", role: .destructive) {
            let a = NSAlert(); a.messageText = "移除“\(s.displayName)”？"; a.informativeText = "只移除连接与资料库索引，不会删除服务器或磁盘上的文件。"
            a.addButton(withTitle: "移除"); a.addButton(withTitle: "取消")
            if a.runModal() == .alertFirstButtonReturn { Task { await model.removeSource(s.id) } }
        }
    }
}

/// One folder-browser row: tinted icon tile, name, size · date, chevron for folders.
struct FolderRow: View {
    let entry: SourceEntry
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(entry.isDirectory ? Theme.accent.opacity(0.14) : Color.primary.opacity(0.06))
                    .frame(width: 44, height: 44)
                    .overlay(Image(systemName: entry.isDirectory ? "folder.fill" : "play.rectangle.fill")
                        .font(.system(size: 19)).foregroundStyle(entry.isDirectory ? Theme.accent : .secondary))
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if !entry.isDirectory {
                        Text([formatBytes(entry.size), entry.modified.map { $0.formatted(date: .abbreviated, time: .omitted) }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(hover ? Theme.accent : Color.secondary.opacity(0.6))
            }
            .padding(.vertical, 8).padding(.horizontal, 8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(hover ? 0.05 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Coloured share tile (Infuse draws each server type as a gradient card with its mark).
struct SourceTile: View {
    let source: SourceConfiguration
    var compact = false
    @State private var hover = false

    var body: some View {
        let (a, b) = Self.colors(source.kind)
        RoundedRectangle(cornerRadius: compact ? 9 : 12, style: .continuous)
            .fill(LinearGradient(colors: [a, b], startPoint: .topLeading, endPoint: .bottomTrailing))
            .overlay {
                Image(systemName: Self.mark(source.kind))
                    .font(.system(size: compact ? 20 : 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.85))
                    .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
            }
            .shadow(color: .black.opacity(hover ? 0.25 : 0.1), radius: hover ? 10 : 4, y: 2)
            .scaleEffect(hover && !compact ? 1.02 : 1)
            .animation(.easeOut(duration: 0.15), value: hover)
            .onHover { hover = $0 }
    }

    static func mark(_ k: MediaSources.SourceKind) -> String {
        switch k {
        case .local: "internaldrive"
        case .smb: "server.rack"
        case .webdav: "globe"
        case .ftp: "arrow.up.arrow.down"
        case .upnp: "tv.and.mediabox"
        case .nfs: "externaldrive.connected.to.line.below"
        case .cloud: "cloud.fill"
        case .jellyfin, .emby: "play.diamond"
        case .plex: "chevron.right.2"
        case .fnos, .zspace: "play.tv"
        }
    }

    static func colors(_ k: MediaSources.SourceKind) -> (Color, Color) {
        switch k {
        case .local: (Color(red: 0.45, green: 0.47, blue: 0.52), Color(red: 0.28, green: 0.29, blue: 0.33))
        case .smb: (Color(red: 0.20, green: 0.55, blue: 0.95), Color(red: 0.10, green: 0.33, blue: 0.75))
        case .webdav: (Color(red: 0.13, green: 0.70, blue: 0.67), Color(red: 0.05, green: 0.46, blue: 0.50))
        case .ftp: (Color(red: 0.30, green: 0.62, blue: 0.98), Color(red: 0.16, green: 0.40, blue: 0.80))
        case .upnp: (Color(red: 0.95, green: 0.40, blue: 0.62), Color(red: 0.72, green: 0.20, blue: 0.45))
        case .nfs: (Color(red: 0.20, green: 0.72, blue: 0.80), Color(red: 0.08, green: 0.48, blue: 0.58))
        case .cloud: (Color(red: 0.30, green: 0.65, blue: 0.95), Color(red: 0.25, green: 0.35, blue: 0.75))
        case .jellyfin: (Color(red: 0.67, green: 0.36, blue: 0.95), Color(red: 0.15, green: 0.55, blue: 0.90))
        case .emby: (Color(red: 0.32, green: 0.75, blue: 0.33), Color(red: 0.12, green: 0.52, blue: 0.20))
        case .plex: (Color(red: 0.20, green: 0.20, blue: 0.22), Color(red: 0.08, green: 0.08, blue: 0.09))
        case .fnos: (Color(red: 0.18, green: 0.52, blue: 0.96), Color(red: 0.10, green: 0.30, blue: 0.70))
        case .zspace: (Color(red: 0.14, green: 0.68, blue: 0.88), Color(red: 0.08, green: 0.42, blue: 0.65))
        }
    }
}

struct SourceRootView: View {
    let connectionID: UUID
    @EnvironmentObject var model: AppModel
    var body: some View {
        if let s = model.source(connectionID) {
            if s.kind.isMediaServer { ServerHomeView(source: s).id(connectionID) } else { FolderView(connectionID: connectionID, path: "/").id(connectionID) }
        } else { EmptyState(symbol: "questionmark.folder", title: "来源已移除") }
    }
}

/// Directory browser for local / SMB / WebDAV shares (Infuse 文件浏览)。
struct FolderView: View {
    let connectionID: UUID
    let path: String
    @EnvironmentObject var model: AppModel
    @State private var entries: [SourceEntry] = []
    @State private var error: String?
    @State private var loading = true
    @State private var caps: FreeFuseBackend.FileCapabilities?

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).padding(.vertical, 12) }
                ForEach(entries, id: \.path) { e in
                    FolderRow(entry: e) { open(e) }
                        .contextMenu {
                            if e.isVideo {
                                Button("查看介绍") { model.openEntryPage(connectionID, e) }
                                Button("播放") { model.playEntry(connectionID, e, siblings: entries) }
                                if model.source(connectionID)?.kind != .local { Button("下载到本机") { model.download(connectionID, e) } }
                            }
                            if e.isDirectory { Button("从资料库排除此文件夹") { exclude(e) } }
                            if model.prefs.fileManagement, caps != nil {
                                Divider()
                                Button("重命名…") { Task { if await model.renameEntry(connectionID, e) != nil { await load() } } }
                                Button(caps?.deletionIsPermanent == true ? "删除…" : "移到废纸篓…", role: .destructive) {
                                    Task { if await model.deleteEntry(connectionID, e) { await load() } }
                                }
                            }
                        }
                    Divider().padding(.leading, 58)
                }
            }
            .padding(.horizontal, Theme.pagePadding).padding(.vertical, 12)
        }
        .overlay {
            if loading {
                // 本地文件夹几乎瞬时读完，不画转圈（打开目录时只会闪一下）；空文件夹仍然给提示。
                if !isLocal { ProgressView() }
            } else if entries.isEmpty && error == nil { EmptyState(symbol: "folder", title: "空文件夹") }
        }
        .navigationTitle(path == "/" ? (model.source(connectionID)?.displayName ?? "") : (path as NSString).lastPathComponent)
        .toolbar {
            if path == "/" { Button { model.scan(connectionID) } label: { Label("扫描", systemImage: "arrow.triangle.2.circlepath") }.help("扫描到资料库") }
        }
        .task(id: "\(connectionID.uuidString):\(path)") { await load() }
    }

    /// 本地文件夹：读取很快，界面上不显示加载转圈。
    private var isLocal: Bool { model.source(connectionID)?.kind == .local }

    private func load() async {
        loading = true; defer { loading = false }
        caps = await model.backend.fileCapabilities(connectionID: connectionID)
        do {
            let list = try await model.backend.browse(connectionID: connectionID, path: path)
            // Infuse lists folders and videos only; sidecar subtitles / artwork / NFO stay hidden.
            entries = list.filter { !$0.name.hasPrefix(".") && ($0.isDirectory || $0.isVideo) }.sorted { a, b in a.isDirectory != b.isDirectory ? a.isDirectory : a.name.localizedStandardCompare(b.name) == .orderedAscending }
            error = nil
        } catch { self.error = AppModel.describe(error) }
    }

    private func open(_ e: SourceEntry) {
        if e.isDirectory { model.path.append(.folder(connectionID, e.path)) }
        // A video opens its episode / movie page first; that page's Play button starts playback.
        else if e.isVideo { model.openEntryPage(connectionID, e) }
    }

    private func exclude(_ e: SourceEntry) {
        Task {
            var o = model.source(connectionID)?.indexing ?? SourceIndexingOptions()
            o.excludedPaths.append(e.path)
            try? await model.backend.setIndexing(connectionID: connectionID, options: o)
            await model.reloadSources()
        }
    }
}

// MARK: - A file with no library item

/// 文件 › a video the library has no movie / episode for (source not indexed, not scanned yet, or an extra).
/// It gets a page of its own so a click on a file never jumps straight into playback; Play starts it here.
struct FileEntryView: View {
    let connectionID: UUID
    let entry: SourceEntry
    @EnvironmentObject var model: AppModel
    @State private var siblings: [SourceEntry] = []
    /// Set when a scan links the file while its page is open.
    @State private var matched: MediaItemRef?

    private var parsed: ParsedMedia { FilenameParser.parse(path: entry.path) }
    private var sourceName: String { model.source(connectionID)?.displayName ?? "" }
    private var title: String {
        let parsedTitle = parsed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return parsedTitle.isEmpty ? (entry.name as NSString).deletingPathExtension : parsedTitle
    }
    private var parentPath: String {
        let parent = (entry.path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PrePlayHero(backdrop: nil, title: title, heading: heading, facts: facts, badges: badges,
                            overview: summary, playTitle: "播放", play: play) {
                    if let matched {
                        CircleButton(symbol: "info.circle", help: "打开资料库介绍页") { model.openLibraryPage(matched) }
                    }
                }
                VStack(alignment: .leading, spacing: 26) {
                    if let matched {
                        Button { model.openLibraryPage(matched) } label: {
                            Label("已在资料库中匹配，打开介绍页", systemImage: "info.circle")
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 14).padding(.vertical, 7)
                                .background(Color.primary.opacity(0.07), in: Capsule())
                        }.buttonStyle(.plain)
                    }
                    fileInfo
                }
                .padding(.horizontal, 44).padding(.top, 8).padding(.bottom, 40)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle(entry.name)
        .task(id: entry.path) {
            matched = await model.backend.libraryItem(connectionID: connectionID, entry: entry)
            if let list = try? await model.backend.browse(connectionID: connectionID, path: parentPath) {
                siblings = list.filter { $0.isVideo && !$0.name.hasPrefix(".") }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
        .task(id: model.refreshToken) {
            matched = await model.backend.libraryItem(connectionID: connectionID, entry: entry)
        }
    }

    private var heading: String? {
        if let season = parsed.season, let episode = parsed.episode {
            var text = "S\(season) • E\(episode)"
            if let t = parsed.episodeTitle, !t.isEmpty { text += " - \(t)" }
            return text
        }
        return parsed.year.map(String.init)
    }

    private var facts: [String] {
        [formatBytes(entry.size), entry.modified.map { $0.formatted(date: .abbreviated, time: .omitted) }, parsed.resolution]
            .compactMap { $0 }.filter { !$0.isEmpty }
    }

    private var badges: [String] {
        var list: [String] = []
        let ext = entry.fileExtension.uppercased()
        if !ext.isEmpty { list.append(ext) }
        if parsed.kind == .extra { list.append("花絮") }
        return list
    }

    private var summary: String {
        let from = sourceName.isEmpty ? "" : "来自「\(sourceName)」。"
        if matched != nil {
            return from + "这个文件已经匹配到资料库中的条目，打开介绍页可以查看简介、季集信息和其他版本。"
        }
        return from + "资料库里还没有这个文件对应的电影或剧集，所以这里只显示文件信息；从这里播放不会记录进度。"
    }

    private var fileInfo: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "文件信息")
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                row("文件", entry.name)
                row("位置", entry.path)
                row("来源", sourceName)
                row("大小", formatBytes(entry.size))
                row("修改时间", entry.modified?.formatted(date: .abbreviated, time: .shortened))
                row("分辨率", parsed.resolution)
                row("类型", parsed.kind == .episode ? "剧集文件" : parsed.kind == .extra ? "花絮" : "影片")
            }
            .font(.system(size: 13))
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder private func row(_ key: String, _ value: String?) -> some View {
        if let value, !value.isEmpty { GridRow { Text(key).foregroundStyle(.secondary); Text(value).textSelection(.enabled) } }
    }

    /// Same folder order as the file list, so the queue continues with the next episode.
    private func play() { model.playEntry(connectionID, entry, siblings: siblings) }
}

// MARK: - Media servers (Direct Mode)

/// Server landing page: libraries, Continue Watching, collections, playlists (Infuse Direct Mode)。
struct ServerHomeView: View {
    let source: SourceConfiguration
    @EnvironmentObject var model: AppModel
    @State private var libraries: [ServerLibraryInfo] = []
    @State private var resume: [ServerItem] = []
    @State private var collections: [ServerGroup] = []
    @State private var playlists: [ServerGroup] = []
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).padding(28) }
                if source.indexing?.libraryMode == true {
                    Label("资料库模式：内容已合并进“资料库”分类，这里仍可直接浏览服务器。", systemImage: "info.circle").foregroundStyle(.secondary).padding(.horizontal, 28)
                } else if source.includedInLibrary {
                    Label("直连模式：标题、版本和封面已同步进“全部”（不缓存视频），这里按服务器原样浏览。", systemImage: "info.circle").foregroundStyle(.secondary).padding(.horizontal, 28)
                }
                if !resume.isEmpty {
                    Shelf(title: nil) { ForEach(resume) { ServerItemCard(connectionID: source.id, item: $0, landscape: true, width: 380) } }
                }
                if !libraries.isEmpty {
                    SectionHeader(title: "媒体库").padding(.horizontal, Theme.pagePadding)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230, maximum: 300), spacing: 20, alignment: .top)], alignment: .leading, spacing: 20) {
                        ForEach(libraries) { lib in
                            Button { model.path.append(.serverLibrary(source.id, lib)) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    ArtworkImage(source: .remote(lib.imageURL), placeholderSymbol: lib.kind == .shows ? "tv" : "film")
                                        .aspectRatio(16 / 9, contentMode: .fit)
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .shadow(color: .black.opacity(0.12), radius: 5, y: 3)
                                    Text(lib.name).font(.system(size: 12.5, weight: .semibold))
                                }
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 28)
                }
                if !collections.isEmpty {
                    Shelf(title: "合集") { ForEach(collections) { g in groupCard(g) } }
                }
                if !playlists.isEmpty {
                    Shelf(title: "播放列表") { ForEach(playlists) { g in groupCard(g) } }
                }
            }.padding(.vertical, 20)
        }
        .navigationTitle(source.displayName)
        .navigationSubtitle(source.indexing?.libraryMode == true ? "资料库模式" : "直连模式")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                // Toolbar items drop a Toggle's label, leaving a bare capsule: show the text explicitly.
                HStack(spacing: 6) {
                    Text("资料库模式").font(.callout).foregroundStyle(.secondary)
                    Toggle("资料库模式", isOn: Binding(get: { source.indexing?.libraryMode == true }, set: { v in Task { await model.setLibraryMode(source.id, v) } }))
                        .toggleStyle(.switch).controlSize(.small).labelsHidden()
                }
                .padding(.horizontal, 6)
                .help("直连模式按需读取服务器；资料库模式把服务器内容并入统一资料库")
            }
        }
        .task(id: "\(source.id.uuidString):\(model.refreshToken)") { await load() }
    }

    private func groupCard(_ g: ServerGroup) -> some View {
        Button { model.path.append(.serverGroup(source.id, g)) } label: {
            PosterCard(source: .remote(g.posterURL), title: g.title)
        }.buttonStyle(.plain)
    }

    private func load() async {
        do {
            let server = try await model.backend.server(connectionID: source.id)
            libraries = try await server.libraries()
            resume = (try? await server.continueWatching(limit: 20)) ?? []
            collections = (try? await server.groups(kind: .collection)) ?? []
            playlists = (try? await server.groups(kind: .playlist)) ?? []
            error = nil
        } catch { self.error = "无法连接服务器：\(AppModel.describe(error))" }
    }
}

struct ServerLibraryView: View {
    let connectionID: UUID
    let library: ServerLibraryInfo
    @EnvironmentObject var model: AppModel
    @State private var items: [ServerItem] = []
    @State private var error: String?
    @State private var loading = false
    @State private var exhausted = false

    var body: some View {
        ScrollView {
            if let error { Text(error).foregroundStyle(.red).padding() }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.posterWidth, maximum: 180), spacing: 22, alignment: .top)], spacing: 26) {
                ForEach(items) { item in
                    ServerItemCard(connectionID: connectionID, item: item)
                        .onAppear { if item.id == items.last?.id { Task { await loadMore() } } }
                }
            }.padding(28)
            if loading { ProgressView().padding() }
        }
        .navigationTitle(library.name)
        .navigationSubtitle("\(items.count) 项")
        .task { await loadMore() }
    }

    /// Paged loading — Direct Mode never pulls the whole library at once.
    private func loadMore() async {
        guard !exhausted, !loading else { return }
        loading = true; defer { loading = false }
        do {
            let server = try await model.backend.server(connectionID: connectionID)
            let page = try await server.items(in: library, offset: items.count, limit: 100)
            let known = Set(items.map(\.id))
            let added = page.filter { !known.contains($0.id) }
            items += added
            ArtworkLoader.shared.prefetch(added.map { .remote($0.posterURL) })
            if page.count < 100 { exhausted = true }
        } catch { self.error = AppModel.describe(error); exhausted = true }
    }
}

struct ServerGroupView: View {
    let connectionID: UUID
    let group: ServerGroup
    @EnvironmentObject var model: AppModel
    @State private var items: [ServerItem] = []
    var body: some View {
        ScrollView { PosterGrid(items: items) { ServerItemCard(connectionID: connectionID, item: $0) } }
            .navigationTitle(group.title)
            .task {
                guard let server = try? await model.backend.server(connectionID: connectionID) else { return }
                items = (try? await server.items(in: group, offset: 0, limit: 200)) ?? []
            }
    }
}

/// Poster/landscape card for a server item; playable items play, shows/seasons open.
struct ServerItemCard: View {
    let connectionID: UUID
    let item: ServerItem
    var landscape = false
    var width: CGFloat = Theme.landscapeWidth
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if (landscape || item.kind == .episode) && item.isPlayable {
                // Infuse: the picture plays, the title underneath opens the show / movie page.
                LandscapeCard(source: .remote(item.backdropURL ?? item.posterURL), title: item.seriesTitle ?? item.title,
                              subtitle: subtitle, progress: progress, width: width,
                              onPlay: { model.playServer(connectionID, item) }, onInfo: openInfo)
            } else {
                Button(action: open) {
                    if landscape || item.kind == .episode {
                        LandscapeCard(source: .remote(item.backdropURL ?? item.posterURL), title: item.seriesTitle ?? item.title,
                                      subtitle: subtitle, progress: progress, width: width)
                    } else {
                        PosterCard(source: .remote(item.posterURL), title: item.title, subtitle: item.year.map(String.init),
                                   watched: item.isPlayed, unwatchedCount: item.unplayedCount, progress: progress)
                    }
                }
                .buttonStyle(.plain)
            }
        }
        .contextMenu {
            if item.isPlayable {
                Button("播放") { model.playServer(connectionID, item) }
                Button("从头播放") { model.playServer(connectionID, item, startOverride: 0) }
            }
            Button(item.isPlayed ? "标为未观看" : "标为已观看") {
                Task { try? await model.backend.server(connectionID: connectionID).setPlayed(!item.isPlayed, itemID: item.id); model.bump() }
            }
        }
    }

    private var progress: Double? {
        guard let d = item.duration, d > 0, item.playbackPosition > 0, !item.isPlayed || landscape else { return nil }
        return item.playbackPosition / d
    }
    private var subtitle: String? {
        if item.kind == .episode, let s = item.seasonNumber, let e = item.episodeNumber { return "S\(s) • E\(e) - " + item.title }
        return item.year.map(String.init)
    }
    private func open() {
        if item.isPlayable && item.kind != .movie { model.playServer(connectionID, item) } else { model.path.append(.serverItem(connectionID, item)) }
    }
    private func openInfo() {
        guard item.kind == .episode, let sid = item.seriesID else { model.path.append(.serverItem(connectionID, item)); return }
        Task {
            if let show = try? await model.backend.server(connectionID: connectionID).item(id: sid) { model.path.append(.serverItem(connectionID, show)) }
        }
    }
}

/// Show / season / folder page on a server (seasons → episodes).
struct ServerItemView: View {
    let connectionID: UUID
    let item: ServerItem
    @EnvironmentObject var model: AppModel
    @State private var seasons: [ServerItem] = []
    @State private var season: ServerItem?
    @State private var episodes: [ServerItem] = []
    @State private var external: [ExternalRating] = []
    /// The synced library item for the target, with every copy across disks / servers.
    @State private var libraryRef: MediaItemRef?
    /// What "添加到…" acts on: the synced movie, or the show (not the next episode) on a show / season page.
    @State private var addRef: MediaItemRef?
    @State private var addFavorite = false
    @State private var versions: [MediaVersion] = []
    @State private var selectedVersion: Int64?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                let target = nextEpisode
                let resuming = target.map { !$0.isPlayed && $0.playbackPosition > 5 } ?? false
                PrePlayHero(backdrop: item.backdropURL.map { .remote($0) }, wash: .remote(item.posterURL), title: item.seriesTitle ?? item.title,
                            heading: target.flatMap { e in
                                let code = [e.seasonNumber.map { "S\($0)" }, e.episodeNumber.map { "E\($0)" }].compactMap { $0 }.joined(separator: " • ")
                                return code.isEmpty ? nil : code + " - " + e.title
                            },
                            facts: facts(target), badges: target.flatMap(badge).map { [$0] } ?? [],
                            overview: target?.overview ?? item.overview,
                            ratings: model.prefs.showsRatings(series: item.kind == .show) ? mergeRatings(base: item.rating.map { [HeroRating(source: "评分", value: String(format: "%.1f", $0))] } ?? [], external: external) : [],
                            playTitle: resuming ? "继续播放" : "播放", playDetail: resuming ? target.map { formatTime($0.playbackPosition) } : nil,
                            progress: resuming ? target.flatMap { e in e.duration.map { e.playbackPosition / max($0, 1) } } : nil,
                            restart: resuming ? { if let target { play(target, start: 0) } } : nil,
                            play: { if let target { play(target) } }) {
                    if let target {
                        CircleButton(symbol: "eye", help: target.isPlayed ? "本集标为未观看" : "本集标为已观看", active: target.isPlayed) {
                            Task { try? await model.backend.server(connectionID: connectionID).setPlayed(!target.isPlayed, itemID: target.id); await loadEpisodes() }
                        }
                    }
                    if let addRef {
                        CircleMenu(symbol: "plus", help: "添加到稍后观看、收藏、合集或播放列表") {
                            Text("添加到")
                            AddToMenuContent(ref: addRef, isFavorite: addFavorite)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 14) {
                    if versions.count > 1 { VersionPicker(versions: versions, selection: $selectedVersion).padding(.bottom, 10) }
                    if seasons.count > 0 {
                        HStack {
                            PillPicker(options: seasons.map { ($0.id, $0.title) }, selection: Binding(get: { season?.id }, set: { id in season = seasons.first { $0.id == id } }))
                            Spacer()
                        }
                    }
                    if !episodes.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 18) {
                                ForEach(episodes) { e in
                                    EpisodeCard(still: .remote(e.posterURL ?? e.backdropURL), number: e.episodeNumber, title: e.title,
                                                meta: e.duration.map(formatTime), overview: e.overview,
                                                progress: e.isPlayed ? nil : e.duration.flatMap { d in e.playbackPosition > 0 ? e.playbackPosition / d : nil },
                                                watched: e.isPlayed, spoiler: model.prefs.hideSpoilers && !e.isPlayed, isNext: e.id == target?.id,
                                                onPlay: { play(e) }, onInfo: { model.path.append(.serverItem(connectionID, e)) })
                                    .contextMenu {
                                        Button("从头播放") { play(e, start: 0) }
                                        Button(e.isPlayed ? "标为未观看" : "标为已观看") {
                                            Task { try? await model.backend.server(connectionID: connectionID).setPlayed(!e.isPlayed, itemID: e.id); await loadEpisodes() }
                                        }
                                    }
                                }
                            }.padding(.vertical, 6).padding(.horizontal, 2)
                        }
                    }
                    if item.kind == .movie || item.kind == .video,
                       let v = versions.first(where: { $0.file.id == selectedVersion }) ?? versions.first {
                        TechInfo(file: v.file)
                    }
                }
                .padding(.horizontal, 44).padding(.top, 8).padding(.bottom, 40)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle(item.title)
        .task(id: "\(item.id)-\(model.refreshToken)") {
            guard let server = try? await model.backend.server(connectionID: connectionID) else { return }
            switch item.kind {
            case .show:
                seasons = (try? await server.seasons(ofShow: item.id)) ?? []
                if season == nil || !seasons.contains(where: { $0.id == season?.id }) {
                    season = seasons.first(where: { ($0.unplayedCount ?? 0) > 0 }) ?? seasons.first
                }
            case .season:
                if season == nil { season = item }
            case .movie, .episode, .video:
                break
            default:
                episodes = (try? await server.items(in: ServerLibraryInfo(id: item.id, name: item.title, kind: .mixed), offset: 0, limit: 200)) ?? []
            }
            await loadEpisodes()
        }
        .onChange(of: season) { _, _ in Task { await loadEpisodes() } }
        .task(id: "\(nextEpisode?.id ?? "")-\(model.refreshToken)") {
            guard let target = nextEpisode, let ref = try? await model.backend.libraryItem(connectionID: connectionID, serverItemID: target.id) else {
                libraryRef = nil; addRef = nil; versions = []; return
            }
            libraryRef = ref
            var add = ref
            if case .episode(let eid) = ref, item.kind == .show || item.kind == .season,
               let sid = try? await model.store.episodeDetail(id: eid)?.series.id { add = .series(sid) }
            addRef = add
            addFavorite = (try? await model.store.isFavorite(add)) ?? false
            versions = (try? await model.store.versions(of: ref)) ?? []
            // Default to this server's copy; the picker offers the others.
            let entries = Set(model.scopeEntries.filter { $0.connectionID == connectionID }.map(\.sourceID))
            if selectedVersion == nil || !versions.contains(where: { $0.file.id == selectedVersion }) {
                selectedVersion = versions.first { entries.contains($0.file.sourceID) && $0.isPlayable }?.file.id
            }
        }
        .task(id: "\(item.id)-\(season?.seasonNumber ?? -1)") {
            guard model.prefs.showsRatings(series: item.kind == .show), item.kind == .movie || item.kind == .show else { return }
            let isShow = item.kind == .show
            let subject = (item.imdbID.map { "imdb:\($0)" } ?? "server:\(connectionID):\(item.id)") + (isShow ? "#s\(season?.seasonNumber ?? 1)" : "")
            let q = RatingQuery(imdbID: item.imdbID, titles: [item.title], year: item.year, isSeries: isShow,
                                season: isShow ? (season?.seasonNumber ?? 1) : nil, subject: subject)
            external = await model.backend.externalRatings(q, sources: Set(model.prefs.ratingSources))
        }
    }

    /// In-progress episode first, then the first unwatched one (Infuse "Up Next").
    private var nextEpisode: ServerItem? {
        if item.isPlayable { return item }
        // Several half-watched episodes: resume the one played most recently.
        let inProgress = episodes.filter { !$0.isPlayed && $0.playbackPosition > 5 }
        if let e = inProgress.max(by: { ($0.lastPlayedAt ?? .distantPast) < ($1.lastPlayedAt ?? .distantPast) }) { return e }
        // Otherwise the first unwatched episode after the last one watched.
        if let last = episodes.lastIndex(where: \.isPlayed), let e = episodes[(last + 1)...].first(where: { !$0.isPlayed }) { return e }
        return episodes.first { !$0.isPlayed } ?? episodes.first
    }
    private func facts(_ e: ServerItem?) -> [String] {
        var f: [String] = []
        if let e {
            if let d = e.duration { f.append(formatRuntime(minutes: max(1, Int(d / 60))) ?? "") }
            if let p = e.premiereDate { f.append(p.formatted(date: .abbreviated, time: .omitted)) }
        } else if let y = item.year { f.append(String(y)) }
        if let r = item.officialRating { f.append(r) }
        if !item.genres.isEmpty { f.append(item.genres.prefix(2).joined(separator: "、")) }
        return f.filter { !$0.isEmpty }
    }
    private func badge(_ e: ServerItem) -> String? {
        guard let v = e.versions.first, let w = v.width else { return nil }
        return w >= 3200 ? "4K" : w >= 1900 ? "1080p" : w >= 1200 ? "720p" : "SD"
    }
    private func code(_ e: ServerItem) -> String {
        if let s = e.seasonNumber, let n = e.episodeNumber { return String(format: "S%02dE%02d", s, n) }
        return e.title
    }
    private func loadEpisodes() async {
        guard let season, let server = try? await model.backend.server(connectionID: connectionID) else { return }
        episodes = (try? await server.episodes(ofShow: season.seriesID ?? item.id, season: season.id)) ?? []
    }
    private func play(_ e: ServerItem, start: Double? = nil) {
        if e.id == item.id && item.isPlayable {
            if let libraryRef, let selectedVersion {
                model.play(libraryRef, fileID: selectedVersion, startOverride: start)
            } else {
                model.playServer(connectionID, e, startOverride: start)
            }
            return
        }
        let rest = episodes.drop(while: { $0.id != e.id }).dropFirst().map { QueueItem.server(connectionID, $0) }
        if let libraryRef, let selectedVersion, e.id == nextEpisode?.id {
            model.play(libraryRef, fileID: selectedVersion, startOverride: start, queue: Array(rest))
        } else {
            model.playServer(connectionID, e, startOverride: start, queue: Array(rest))
        }
    }
}

// MARK: - Downloads

struct DownloadsView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        Group {
            if model.downloadItems.isEmpty {
                EmptyState(symbol: "arrow.down.circle", title: "没有下载任务", message: "在网络共享的视频上右键 › 下载到本机，即可离线观看。")
            } else {
                List {
                    ForEach(model.downloadItems) { d in
                        HStack(spacing: 12) {
                            Image(systemName: d.state.isFinished ? "checkmark.circle.fill" : "arrow.down.circle").foregroundStyle(Theme.accent).font(.title2)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(d.fileName).lineLimit(1)
                                if let f = d.fractionCompleted, !d.state.isFinished { ProgressView(value: f) }
                                Text("\(formatBytes(d.bytesReceived)) / \(formatBytes(d.totalBytes)) · \(stateText(d.state))").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            if let url = d.localURL, d.state.isFinished {
                                Button("播放") { model.playURL(url) }
                                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }.buttonStyle(.borderless)
                            } else if d.state == .downloading || d.state == .queued {
                                Button { Task { await model.downloads.pause(id: d.id) } } label: { Image(systemName: "pause.circle") }.buttonStyle(.borderless)
                            } else {
                                Button { Task { await model.downloads.resume(id: d.id) } } label: { Image(systemName: "play.circle") }.buttonStyle(.borderless)
                            }
                            Button { Task { await model.downloads.cancel(id: d.id); await model.downloads.remove(id: d.id); model.downloadItems = await model.downloads.items } } label: { Image(systemName: "xmark.circle") }.buttonStyle(.borderless)
                        }.padding(.vertical, 4)
                    }
                }
            }
        }
        .navigationTitle("下载")
        .task { model.downloadItems = await model.downloads.items }
    }

    private func stateText(_ state: DownloadItem.State) -> String {
        switch state {
        case .queued: "等待中"
        case .downloading: "下载中"
        case .paused: "已暂停"
        case .completed: "已完成"
        case .failed(let msg): "失败：\(msg)"
        }
    }
}
