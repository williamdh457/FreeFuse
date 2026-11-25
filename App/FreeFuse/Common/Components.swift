import AppKit
import MediaLibrary
import MediaSources
import SwiftUI

enum Theme {
    /// Infuse orange.
    static let accent = Color(red: 0.97, green: 0.53, blue: 0.18)
    static let posterWidth: CGFloat = 150
    static let landscapeWidth: CGFloat = 260
    static let pagePadding: CGFloat = 28
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "--:--" }
    let s = Int(t.rounded(.down)); let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func formatRuntime(minutes: Int?) -> String? {
    guard let m = minutes, m > 0 else { return nil }
    return m >= 60 ? "\(m / 60) 小时 \(m % 60) 分钟" : "\(m) 分钟"
}

/// Compact total duration for playlist cards and headers ("6 小时 12 分", "45 分钟").
func formatTotalDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0 分钟" }
    let minutes = max(1, Int((seconds / 60).rounded()))
    if minutes >= 60 {
        let remainder = minutes % 60
        return remainder > 0 ? "\(minutes / 60) 小时 \(remainder) 分" : "\(minutes / 60) 小时"
    }
    return "\(minutes) 分钟"
}

func formatBytes(_ b: Int64?) -> String {
    guard let b else { return "" }
    return ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

/// Thin progress bar under a poster / still (Infuse orange).
struct ProgressStrip: View {
    let progress: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.black.opacity(0.45))
                Capsule().fill(Theme.accent).frame(width: max(4, g.size.width * min(1, max(0, progress))))
            }
        }.frame(height: 4)
    }
}

/// Watched check / unwatched-count corner badge.
struct WatchBadge: View {
    var watched: Bool
    var unwatchedCount: Int? = nil
    var body: some View {
        if watched {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 18)).symbolRenderingMode(.palette)
                .foregroundStyle(.white, Theme.accent).shadow(radius: 2).padding(6)
        } else if let n = unwatchedCount, n > 0 {
            Text("\(n)").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.accent, in: Capsule()).padding(6)
        }
    }
}

struct TechBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold)).padding(.horizontal, 5).padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary, lineWidth: 1)).foregroundStyle(.secondary)
    }
}

/// Frosted dark badge for items whose copies are offline or missing in the selected source.
struct OfflineBadge: View {
    var text: String = "离线"
    var symbol: String = "wifi.slash"
    var reason: String? = nil
    var body: some View {
        Label(text, systemImage: symbol).labelStyle(.titleAndIcon)
            .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 8).padding(.vertical, 3.5)
            .background {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(.black.opacity(0.45))
            }
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            .padding(8)
            .help(reason ?? "")
    }
}

extension View {
    /// Low-saturation darkened look for offline / unavailable artwork (never washes out to pale white in Light Mode).
    func offlineStyle(_ offline: Bool, badgeText: String = "离线", badgeSymbol: String = "wifi.slash", reason: String? = nil) -> some View {
        self.saturation(offline ? 0.25 : 1)
            .overlay {
                if offline {
                    Color.black.opacity(0.28).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if offline { OfflineBadge(text: badgeText, symbol: badgeSymbol, reason: reason) }
            }
    }
}

/// Stably places online items before offline items while preserving relative order inside each group.
func onlineFirst<T>(_ items: [T], isOffline: (T) -> Bool) -> [T] {
    var online: [T] = []
    var offline: [T] = []
    online.reserveCapacity(items.count)
    for item in items {
        if isOffline(item) { offline.append(item) } else { online.append(item) }
    }
    return online + offline
}

/// 2:3 poster card used across grids and shelves.
struct PosterCard: View {
    let source: ArtworkSource
    var fallbacks: [ArtworkSource] = []
    let title: String
    var subtitle: String? = nil
    var watched = false
    var unwatchedCount: Int? = nil
    var progress: Double? = nil
    var offline = false
    var width: CGFloat = Theme.posterWidth
    @EnvironmentObject var model: AppModel
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topTrailing) {
                ArtworkImage(source: source, fallbacks: fallbacks, placeholderTitle: title, isOffline: offline)
                    .frame(width: width, height: width * 1.5)
                    .overlay(alignment: .bottom) {
                        if let p = progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) }
                    }
                if model.prefs.watchedIndicators { WatchBadge(watched: watched, unwatchedCount: unwatchedCount) }
            }
            .offlineStyle(offline)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: .black.opacity(hover ? 0.3 : 0.12), radius: hover ? 12 : 5, y: 3)
            .scaleEffect(hover ? 1.03 : 1)
            .animation(.easeOut(duration: 0.15), value: hover)
            .padding(.bottom, 3)
            if model.prefs.showPosterTitles {
                Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if let subtitle { Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1) }
            }
        }
        .frame(width: width)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// 16:9 card for Continue Watching / episodes / server video items.
struct LandscapeCard: View {
    let source: ArtworkSource
    var fallbacks: [ArtworkSource] = []
    let title: String
    var subtitle: String? = nil
    var progress: Double? = nil
    var blur = false
    var badge: String? = nil
    var offline = false
    var width: CGFloat = Theme.landscapeWidth
    /// When set, the image and the text become separate targets (Infuse: image plays, title opens details).
    var onPlay: (() -> Void)? = nil
    var onInfo: (() -> Void)? = nil
    @State private var hover = false
    @State private var hoverText = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            image
                .modifier(TapIfSet(action: offline ? (onInfo ?? onPlay) : onPlay))
                .onHover { if onPlay != nil || onInfo == nil { hover = $0 } }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if let subtitle { Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(hoverText && onInfo != nil ? 0.7 : 1)
            .onHover { hoverText = $0; if onPlay == nil && onInfo == nil { hover = $0 } }
            .modifier(TapIfSet(action: onInfo))
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var image: some View {
            ArtworkImage(source: source, fallbacks: fallbacks, placeholderSymbol: "play.rectangle",
                         placeholderTitle: title, blur: blur, isOffline: offline)
                .frame(width: width, height: width * 9 / 16)
                .overlay(alignment: .bottom) { if let p = progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) } }
                .overlay(alignment: .topLeading) {
                    if let badge, !offline { Text(badge).font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3).background(Theme.accent, in: Capsule()).padding(10) }
                }
                .offlineStyle(offline)
                .overlay { if hover && !offline { Image(systemName: "play.fill").font(.system(size: 28)).foregroundStyle(.white).shadow(color: .black.opacity(0.5), radius: 6) } }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(hover ? 0.28 : 0.12), radius: hover ? 12 : 5, y: 3)
                .scaleEffect(hover ? 1.02 : 1)
                .animation(.easeOut(duration: 0.15), value: hover)
                .padding(.bottom, 4)
                .contentShape(Rectangle())
    }
}

/// Adds a tap action only when one is given, so an enclosing Button keeps working otherwise.
struct TapIfSet: ViewModifier {
    let action: (() -> Void)?
    func body(content: Content) -> some View {
        if let action { content.onTapGesture(perform: action) } else { content }
    }
}

/// Horizontal shelf with an Infuse section header ("收藏 ……… 查看全部").
struct Shelf<Content: View>: View {
    let title: String?
    var action: (() -> Void)? = nil
    /// Home uses 28; detail pages line up with their 44pt content column.
    var horizontalPadding: CGFloat = Theme.pagePadding
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                SectionHeader(title: title, action: action).padding(.horizontal, horizontalPadding)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 20) { content }.padding(.horizontal, horizontalPadding).padding(.vertical, 8)
            }
        }
    }
}

/// Grid of posters (Infuse 海报墙).
struct PosterGrid<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    var minWidth: CGFloat = Theme.posterWidth
    @ViewBuilder var cell: (Item) -> Cell
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth, maximum: minWidth + 30), spacing: 24, alignment: .top)], alignment: .leading, spacing: 28) {
            ForEach(items) { cell($0) }
        }.padding(.horizontal, Theme.pagePadding).padding(.vertical, 20)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    var message: String? = nil
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 64, weight: .regular)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 26, weight: .bold))
            if let message { Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(40)
    }
}

/// Rounded white group box like Infuse's settings cards.
struct CardGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Context menu for movies / series / episodes (Infuse 长按菜单)。
struct LibraryItemMenu: View {
    let ref: MediaItemRef
    let watched: Bool
    var isFavorite: Bool = false
    /// Playlist rows add their own queue-aware play actions and hide these.
    var showsPlayback: Bool = true
    var canManageFile: Bool = true
    var isOffline: Bool = false
    var fileID: Int64? = nil
    var onRemoveFromCollection: (() -> Void)? = nil
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel

    private var hasManageableSource: Bool {
        model.sources.contains { s in
            !s.kind.isMediaServer && s.kind != .upnp && s.kind != .cloud && model.availability[s.id]?.isOffline != true
        }
    }

    var body: some View {
        if showsPlayback {
            if case .series(let seriesID) = ref {
                Button("播放") {
                    Task {
                        if let next = await model.nextEpisodeToPlay(seriesID: seriesID) {
                            let queue = await model.followingEpisodes(after: next.id)
                            model.play(.episode(next.id), queue: queue)
                        }
                    }
                }
                Button("从头播放") {
                    Task {
                        if let next = await model.nextEpisodeToPlay(seriesID: seriesID) {
                            let queue = await model.followingEpisodes(after: next.id)
                            model.play(.episode(next.id), startOverride: 0, queue: queue)
                        }
                    }
                }
                Divider()
            } else {
                Button("播放") {
                    if case .episode(let episodeID) = ref {
                        Task {
                            let queue = await model.followingEpisodes(after: episodeID)
                            model.play(ref, queue: queue)
                        }
                    } else {
                        model.play(ref)
                    }
                }
                Button("从头播放") {
                    if case .episode(let episodeID) = ref {
                        Task {
                            let queue = await model.followingEpisodes(after: episodeID)
                            model.play(ref, startOverride: 0, queue: queue)
                        }
                    } else {
                        model.play(ref, startOverride: 0)
                    }
                }
                Divider()
            }
        }
        Button(watched ? "标为未观看" : "标为已观看") { model.setWatched(ref, !watched) }
        Divider()
        AddToMenuContent(ref: ref, isFavorite: isFavorite)
        if case .episode = ref {} else {
            Divider()
            Button("编辑资料 / 重新匹配…") { model.rematchTarget = ref }
        }
        if !isOffline, model.sources.contains(where: { $0.kind == .local }) {
            Button("写入本地 NFO…") { model.nfoExportTarget = ref }
        }
        if onMoveUp != nil || onMoveDown != nil {
            Divider()
            if let onMoveUp { Button("上移", action: onMoveUp) }
            if let onMoveDown { Button("下移", action: onMoveDown) }
        }
        if let onRemoveFromContinueWatching {
            Divider()
            Button("从继续观看移除", role: .destructive, action: onRemoveFromContinueWatching)
        }
        if let onRemoveFromCollection {
            Divider()
            Button("从合集移除", role: .destructive, action: onRemoveFromCollection)
        }
        if isOffline {
            Divider()
            Button("重新检测来源连接") { model.refreshAvailability() }
            if !model.hideOffline {
                Button("隐藏离线影片") { model.hideOffline = true }
            }
        }
        if model.prefs.fileManagement, !ref.isSeries, canManageFile, hasManageableSource {
            Divider()
            Button("重命名文件…") { Task { await model.manageLibraryFile(ref, fileID: fileID, delete: false) } }
            Button("删除文件…", role: .destructive) { Task { await model.manageLibraryFile(ref, fileID: fileID, delete: true) } }
        }
    }
}

/// Shared "添加到…" items: 稍后观看 / 收藏 toggles, custom collections (checked = already in, click removes), playlists.
/// Used by the detail pages' "+" button and by every right-click menu.
struct AddToMenuContent: View {
    let ref: MediaItemRef
    var isFavorite: Bool
    @EnvironmentObject var model: AppModel

    var body: some View {
        if !ref.isEpisode {
            Toggle(isOn: Binding(get: { model.watchlistRefs.contains(ref) }, set: { model.setWatchlisted(ref, $0) })) {
                Label("稍后观看", systemImage: "bookmark")
            }
        }
        Toggle(isOn: Binding(get: { isFavorite }, set: { model.setFavorite(ref, $0) })) {
            Label("收藏", systemImage: "star")
        }
        if !ref.isEpisode, model.prefs.customCollections {
            Menu {
                ForEach(model.customCollectionTargets, id: \.id) { c in
                    if let id = c.id {
                        Toggle(c.name, isOn: Binding(get: { model.isInCollection(ref, id) }, set: { _ in model.toggleCollection(ref, id) }))
                    }
                }
                if !model.customCollectionTargets.isEmpty { Divider() }
                Button("新建合集…") { model.promptNewCollection(adding: ref) }
            } label: { Label("合集", systemImage: "square.stack") }
        }
        Menu {
            ForEach(model.playlists, id: \.id) { p in
                if let id = p.id { Button(p.name) { model.addToPlaylist(ref, id) } }
            }
            if !model.playlists.isEmpty { Divider() }
            Button("新建播放列表…") { model.promptNewPlaylist(adding: ref) }
        } label: { Label(ref.isSeries ? "播放列表（全部剧集）" : "播放列表", systemImage: "list.bullet") }
    }
}

extension MediaItemRef { var isEpisode: Bool { if case .episode = self { true } else { false } } }

extension MediaItemRef { var isSeries: Bool { if case .series = self { true } else { false } } }

/// Simple text prompt (NSAlert with a field).
@MainActor
func promptText(_ title: String, message: String = "", initial: String = "", secure: Bool = false) -> String? {
    let alert = NSAlert()
    alert.messageText = title; alert.informativeText = message
    alert.addButton(withTitle: "好"); alert.addButton(withTitle: "取消")
    let field: NSTextField = secure ? NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)) : NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = initial
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let v = field.stringValue.trimmingCharacters(in: .whitespaces)
    return v.isEmpty ? nil : v
}

extension SourceConfiguration {
    var symbol: String {
        switch kind {
        case .local: "externaldrive"
        case .smb: "server.rack"
        case .webdav: "globe"
        case .ftp: "arrow.up.arrow.down.square"
        case .sftp: "lock.shield"
        case .alist: "list.bullet.rectangle"
        case .upnp: "tv.and.mediabox"
        case .nfs: "externaldrive.connected.to.line.below"
        case .cloud: "cloud"
        case .jellyfin: "j.square"
        case .emby: "e.square"
        case .plex: "p.square"
        case .fnos: "f.square"
        case .zspace: "z.square"
        }
    }
    var kindName: String {
        switch kind {
        case .local: "本地文件夹"; case .smb: "SMB"; case .webdav: "WebDAV"; case .ftp: "FTP"; case .upnp: "UPnP/DLNA"; case .nfs: "NFS"
        case .sftp: "SFTP"; case .alist: "AList / OpenList"
        case .jellyfin: "Jellyfin"; case .emby: "Emby"; case .plex: "Plex"; case .fnos: "飞牛影视"; case .zspace: "极空间"
        case .cloud: cloudProvider?.displayName ?? "云盘"
        }
    }
}
