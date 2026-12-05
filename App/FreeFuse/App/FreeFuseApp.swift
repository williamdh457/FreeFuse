import AppKit
import CoreSpotlight
import FreeFuseBackend
import FuseCore
import IOKit.hid
import MediaLibrary
import MediaSources
import SwiftUI

@main
struct FreeFuseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    // The library window is an AppKit window created on demand (normal launch, Dock click, menu) — see
    // `MainWindow`. A SwiftUI WindowGroup would be opened by SwiftUI itself when the app is launched to open a
    // file (even with a suppressed launch behavior), which would build AppModel / FreeFuseBackend for nothing.
    var body: some Scene {
        Settings {
            SettingsRoot()
        }
        .commands { FreeFuseCommands() }
    }
}

/// Library window content; touching `AppModel.shared` here is what loads the library.
private struct MainRoot: View {
    @StateObject private var model = AppModel.shared
    var body: some View {
        RootView()
            .environmentObject(model)
            .frame(minWidth: 900, minHeight: 600)
            .tint(Theme.accent)
    }
}

private struct SettingsRoot: View {
    var body: some View { SettingsView().environmentObject(AppModel.shared).tint(Theme.accent) }
}

/// The library window (sidebar + pages), created the first time it is shown and kept for later.
@MainActor
enum MainWindow {
    private static var window: NSWindow?
    private static var remoteStarted = false

    static var isLoaded: Bool { window != nil }

    static func show() {
        let w = window ?? make()
        AppLaunchPolicy.presentWindow(w)
    }

    private static func make() -> NSWindow {
        let hosting = NSHostingController(rootView: MainRoot())
        hosting.sceneBridgingOptions = [.title, .toolbars]
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.contentViewController = hosting
        w.title = "FreeFuse"
        w.toolbarStyle = .unified
        w.tabbingMode = .disallowed
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.fullScreenPrimary, .managed]
        w.setContentSize(NSSize(width: 1280, height: 820))
        w.center()
        w.setFrameAutosaveName("FreeFuseLibrary")
        window = w
        LaunchMetrics.mark("main-window")
        if !remoteStarted {
            remoteStarted = true
            // Remote: route commands to TV mode / the player. HID listening starts right away only when
            // Input Monitoring is already granted (otherwise on first TV mode launch, which asks once).
            RemoteInput.shared.handler = { TVMode.shared.handle($0) }
            if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted { RemoteInput.shared.start() }
        }
        return w
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var backgroundActivity: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if AppLaunchPolicy.suppressesForegroundActivation {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        LaunchMetrics.mark("did-finish-launching", detail: "openedFiles=\(openedFilesAtLaunch)")
        Task { @MainActor in
            if AppLaunchPolicy.isBackgroundTestMode && backgroundActivity == nil {
                backgroundActivity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                    reason: "FreeFuse background verification"
                )
            }
            _ = PluginManager.shared
            AppModel.applyTheme(Preferences.load().theme)
            #if DEBUG
            LaunchMetrics.scheduleSnapshotsIfRequested()
            #endif
            // Headless smoke-test hook: FREEFUSE_AUTOPLAY=/path/to/file plays a file through the library after launch.
            if let path = ProcessInfo.processInfo.environment["FREEFUSE_AUTOPLAY"], !path.isEmpty {
                MainWindow.show()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { AppModel.shared.playURL(URL(fileURLWithPath: path)) }
                return
            }
            // Launched to open files: only their player windows. Otherwise the library window, as before.
            // (NSApplicationLaunchIsDefaultLaunchKey is unreliable: it is also false after `open -a` and when the
            // system restores saved state, so rely on whether a document open event arrived first.)
            if !self.openedFilesAtLaunch && !QuickPlayback.shared.hasOpened { MainWindow.show() }
            if CommandLine.arguments.contains("--tv-demo") {
                TVMode.shared.showDemo()
                return
            }
            #if DEBUG
            // Test hook: open TV mode straight into the target tab for screenshots / remote-free checks.
            if ProcessInfo.processInfo.environment["FREEFUSE_TV"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    TVMode.shared.show()
                    if let raw = ProcessInfo.processInfo.environment["FREEFUSE_TV_START"],
                       let index = Int(raw) {
                        TVMode.shared.pendingCoverIndex = index
                    }
                    if let raw = ProcessInfo.processInfo.environment["FREEFUSE_TV_TAB"],
                       let tab = TVTab(rawValue: raw) {
                        TVMode.shared.select(tab: tab, immediate: true)
                    }
                    if let raw = ProcessInfo.processInfo.environment["FREEFUSE_TV_SHAPE"],
                       let shape = TVCoverShape(rawValue: raw) {
                        TVMode.shared.coverShape = shape
                    }
                    if let raw = ProcessInfo.processInfo.environment["FREEFUSE_TV_KEYS"] {
                        let commands = raw.split(separator: ",").compactMap {
                            RemoteCommand(rawValue: $0.trimmingCharacters(in: .whitespaces))
                        }
                        for (i, command) in commands.enumerated() {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 + Double(i) * 0.18) {
                                Task { @MainActor in TVMode.shared.handle(command) }
                            }
                        }
                    }
                }
            }
            #endif
        }
    }

    /// Set synchronously when Finder / Dock / Open With hands us files; AppKit delivers that before
    /// applicationDidFinishLaunching on a cold launch.
    private var openedFilesAtLaunch = false

    func application(_ application: NSApplication, open urls: [URL]) {
        if urls.contains(where: \.isFileURL) { openedFilesAtLaunch = true }
        Task { @MainActor in
            let files = urls.filter(\.isFileURL)
            if !files.isEmpty { QuickPlayback.shared.open(files) }
            for url in urls where !url.isFileURL {
                guard let link = FreeFuseLink(url) else { continue }
                MainWindow.show()
                AppModel.shared.handleLink(link)
            }
        }
    }

    func application(_ application: NSApplication, continue userActivity: NSUserActivity,
                     restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String else { return false }
        Task { @MainActor in
            guard let ref = LibrarySpotlightIndex.reference(for: identifier) else { return }
            let model = AppModel.shared
            guard model.spotlightEnabled, model.unlocked else { return }
            switch ref {
            case .movie(let id):
                guard (try? await model.store.movieDetail(id: id)) != nil else { return }
                model.navigate(to: .movies, pushing: [.movie(id)])
            case .series(let id):
                guard (try? await model.store.seriesDetail(id: id)) != nil else { return }
                model.navigate(to: .tvShows, pushing: [.series(id)])
            case .episode: return
            }
            MainWindow.show()
        }
        return true
    }

    /// Dock click with no window open: show the library.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { Task { @MainActor in MainWindow.show() } }
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        if let activity = backgroundActivity {
            backgroundActivity = nil
            ProcessInfo.processInfo.endActivity(activity)
        }
    }
}

/// Menu bar mirrors Infuse: Playback / Video / Audio / Subtitles menus with the user's hot keys.
/// Nothing here may touch `AppModel.shared` until a command actually runs (the menu is built at launch).
struct FreeFuseCommands: Commands {
    @MainActor private func run(_ action: HotkeyAction) { QuickPlayback.shared.perform(action) }

    var body: some Commands {
        CommandGroup(after: .appSettings) {
            Button("添加文件…") { MainWindow.show(); AppModel.shared.showAddShare = true }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("扫描变更") { MainWindow.show(); AppModel.shared.scanAll() }.keyboardShortcut("r", modifiers: .command)
            Button("TV 模式（遥控器）") { TVMode.shared.toggle() }.keyboardShortcut("t", modifiers: [.command, .control])
            Button("TV 模式演示") { TVMode.shared.showDemo() }
        }
        CommandGroup(replacing: .newItem) {
            Button("打开文件…") { openFilePanel() }.keyboardShortcut("o")
            Button("打开网址…") {
                if let s = promptText("通过直接 URL 播放", message: "支持 http(s)、本地路径、m3u8"), let u = URL(string: s) {
                    if u.scheme == nil || u.isFileURL { QuickPlayback.shared.open([URL(fileURLWithPath: (s as NSString).expandingTildeInPath)]) }
                    else { QuickPlayback.shared.openStream(u) }
                }
            }
            .keyboardShortcut("u")
            Divider()
            Button("资料库") { MainWindow.show() }.keyboardShortcut("l", modifiers: [.command, .shift])
        }
        CommandMenu("播放") {
            Button("播放 / 暂停") { run(.playPause) }
            Button("停止") { run(.stop) }
            Divider()
            Button("下一个视频") { run(.nextItem) }
            Button("上一个视频") { run(.prevItem) }
            Button("快进") { run(.skipForward) }
            Button("后退") { run(.skipBack) }
            Button("下一帧") { run(.stepForward) }
            Button("上一帧") { run(.stepBackward) }
            Button("下一章") { run(.nextChapter) }
            Button("上一章") { run(.prevChapter) }
            Divider()
            Button("A-B 循环") { run(.toggleABLoop) }
            Button("添加书签") { run(.addBookmark) }.keyboardShortcut("b", modifiers: .command)
            Divider()
            Button("高级选项") { run(.advancedOptions) }.keyboardShortcut("s", modifiers: .command)
        }
        CommandMenu("视频") {
            Button("半倍大小 (50%)") { run(.windowHalf) }.keyboardShortcut("0", modifiers: .command)
            Button("原始大小 (100%)") { run(.windowNormal) }.keyboardShortcut("1", modifiers: .command)
            Button("双倍大小 (200%)") { run(.windowDouble) }.keyboardShortcut("2", modifiers: .command)
            Button("适应屏幕") { run(.windowFitScreen) }.keyboardShortcut("3", modifiers: .command)
            Divider()
            Button("顺时针旋转 90°") { run(.rotateVideo) }.keyboardShortcut("r", modifiers: .command)
            Button("截取画面") { run(.snapshot) }.keyboardShortcut("s", modifiers: [.command, .shift])
            Divider()
            Button("切换全屏") { run(.fullscreen) }
            Button("画中画") { run(.pip) }
            Button("窗口置顶") { run(.floatOnTop) }
            Divider()
            Button("加速") { run(.speedUp) }
            Button("减速") { run(.speedDown) }
            Button("正常速度") { run(.speedNormal) }
            Divider()
            Button("播放统计") { run(.hud) }
        }
        CommandMenu("音频") {
            Button("音量 +") { run(.volumeUp) }
            Button("音量 −") { run(.volumeDown) }
            Button("静音") { run(.mute) }
            Button("切换音轨") { run(.cycleAudio) }
        }
        CommandMenu("字幕") {
            Button("切换字幕轨") { run(.cycleSubtitle) }
            Button("显示 / 隐藏字幕") { run(.toggleSubtitles) }
            Button("显示 / 隐藏弹幕") { run(.toggleDanmaku) }
        }
    }

    /// ⌘O opens in a light player window (IINA-style), not through the library.
    @MainActor private func openFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        if panel.runModal() == .OK, !panel.urls.isEmpty { QuickPlayback.shared.open(panel.urls) }
    }
}

extension AppModel {
    func handleLink(_ link: FreeFuseLink) {
        guard unlocked else { return }
        linkNavigationTask?.cancel()
        linkNavigationTask = nil
        switch link {
        case let .play(url, subtitle, start):
            playURL(url, start: start, subtitle: subtitle)
        case let .search(query):
            searchText = query
            navigate(to: .search, pushing: [])
        case let .movie(tmdbID, shouldPlay):
            linkNavigationTask = Task { [weak self] in
                guard let self, let id = try? await store.movieID(tmdbID: tmdbID),
                      unlocked, !Task.isCancelled else { return }
                navigate(to: .movies, pushing: [.movie(id)])
                if shouldPlay { play(.movie(id)) }
            }
        case let .series(tmdbID, season, episode, shouldPlay):
            linkNavigationTask = Task { [weak self] in
                guard let self, let id = try? await store.seriesID(tmdbID: tmdbID),
                      unlocked, !Task.isCancelled else { return }
                var pages: [Page] = [.series(id)]
                var next: EpisodeListItem?
                if let season {
                    let episodes = (try? await store.episodes(seriesID: id, season: season)) ?? []
                    guard !episodes.isEmpty else { return }
                    pages = [.seriesSeason(id, season)]
                    if let episode {
                        guard let match = episodes.first(where: { $0.episode.episodeNumber == episode }) else { return }
                        pages.append(.episode(match.id))
                        next = match
                    } else if shouldPlay {
                        let available = episodes.filter { ($0.isAvailable && !$0.isOffline) || isDownloaded(episodeID: $0.id) }
                        next = available.first(where: { !$0.isWatched }) ?? available.first
                    }
                } else if shouldPlay {
                    next = await nextEpisodeToPlay(seriesID: id)
                }
                guard unlocked, !Task.isCancelled else { return }
                navigate(to: .tvShows, pushing: pages)
                if shouldPlay, let next {
                    let rest = await followingEpisodes(after: next.id)
                    guard unlocked, !Task.isCancelled else { return }
                    play(.episode(next.id), queue: rest)
                }
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Group {
            if model.unlocked {
                NavigationSplitView {
                    SidebarView().navigationSplitViewColumnWidth(min: 210, ideal: 240, max: 300)
                } detail: {
                    NavigationStack(path: $model.path) {
                        RouteView(route: model.route ?? .home)
                            .navigationDestination(for: Page.self) { PageView(page: $0) }
                    }
                    .hideTopScrollEdgeEffect()
                }
            } else {
                LockView()
            }
        }
        .sheet(isPresented: $model.showAddShare) { AddShareSheet().environmentObject(model) }
        .sheet(item: Binding(get: { model.rematchTarget.map(RematchTarget.init) }, set: { model.rematchTarget = $0?.ref })) {
            RematchSheet(ref: $0.ref).environmentObject(model)
        }
        .confirmationDialog("写入本地 NFO？",
                            isPresented: Binding(get: { model.nfoExportTarget != nil },
                                                 set: { if !$0 { model.nfoExportTarget = nil } }),
                            presenting: model.nfoExportTarget) { target in
            Button("写入") { model.exportNFO(target) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("将当前资料写入本地媒体旁的 NFO，同名文件会被替换。对剧集会同时写入本地分集资料。")
        }
        .alert("出错了", isPresented: Binding(get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } })) {
            Button("好") { model.lastError = nil }
        } message: { Text(model.lastError ?? "") }
        .alert("提示", isPresented: Binding(get: { model.noticeMessage != nil }, set: { if !$0 { model.noticeMessage = nil } })) {
            Button("好") { model.noticeMessage = nil }
        } message: { Text(model.noticeMessage ?? "") }
        .onAppear {
            if let err = model.startupError, model.lastError == nil { model.lastError = err }
        }
        .onChange(of: model.route) { _, _ in
            if model.skipNextPathClear { model.skipNextPathClear = false } else { model.path = [] }
        }
    }
}

struct RematchTarget: Identifiable { let ref: MediaItemRef; var id: String { "\(ref)" } }

/// Parental-control lock screen.
struct LockView: View {
    @EnvironmentObject var model: AppModel
    @State private var code = ""
    @State private var wrong = false
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill").font(.system(size: 48)).foregroundStyle(Theme.accent)
            Text("FreeFuse 已锁定").font(.title.bold())
            SecureField("输入密码", text: $code).frame(width: 220).onSubmit(check)
            if wrong { Text("密码错误").foregroundStyle(.red) }
            Button("解锁", action: check).buttonStyle(.borderedProminent)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func check() { if code == ParentalLock.passcode { model.unlocked = true } else { wrong = true; code = "" } }
}

struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @State private var homeOpen = true
    @State private var libraryOpen = true
    @State private var filesOpen = true

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $model.route) {
                parent("主页", "play", .home, open: $homeOpen)
                if homeOpen {
                    if model.prefs.picksOfTheDay != .off { row("每日精选", "sparkles.rectangle.stack", .picks) }
                    row("最近添加", "clock.arrow.circlepath", .recentlyAdded)
                    if model.prefs.smartGroups { row("电影类型", "square.stack", .genres) }
                    row("未观看", "eye.slash", .unwatched)
                    row("高分电影", "star", .topRated)
                }

                if model.prefs.showLibrary {
                    parent("资料库", "internaldrive", .libraryStatus, open: $libraryOpen).padding(.top, 6)
                    if libraryOpen {
                        row("电影", "film", .movies)
                        row("电视节目", "tv", .tvShows)
                        row("合集", "rectangle.stack", .collections)
                        row("播放列表", "list.bullet.rectangle", .playlists)
                        row("收藏", "star", .favorites)
                        row("稍后观看", "bookmark", .watchlist)
                    }
                }

                parent("文件", "folder", .files, open: $filesOpen).padding(.top, 6)
                if filesOpen {
                    ForEach(model.sources) { s in
                        let offline = model.availability[s.id]?.isOffline == true
                        Button { select(.source(s.id)) } label: {
                            HStack {
                                icon(s.displayName, s.symbol)
                                Spacer()
                                if model.scanning[s.id] != nil, s.kind != .local { ProgressView().controlSize(.mini) }
                                else if offline { Image(systemName: "bolt.horizontal.circle").foregroundStyle(.secondary).font(.system(size: 11)) }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .opacity(offline ? 0.5 : 1)
                        .help(model.availability[s.id].flatMap { if case .offline(let why) = $0 { why } else { nil } } ?? "")
                        .padding(.leading, 16)
                        .tag(Route.source(s.id))
                    }
                    row("下载", "arrow.down.circle", .downloads)
                }
            }
            .listStyle(.sidebar)
            .modifier(SidebarTopBar(search: searchField))
            .contentMargins(.bottom, 16, for: .scrollContent)
            .mask {
                VStack(spacing: 0) {
                    Rectangle().fill(.black)
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 24)
                }
            }

            footer
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索", text: $model.searchText)
                .textFieldStyle(.plain)
                .onSubmit { model.route = .search }
                .onChange(of: model.searchText) { _, v in
                    if !v.isEmpty { model.route = .search }
                    else if model.route == .search { model.route = .home }
                }
            if !model.searchText.isEmpty {
                Button { model.searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.14), lineWidth: 1))
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private var footer: some View {
        HStack {
            SettingsLink {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }.buttonStyle(.borderless).help("设置")
            Button { TVMode.shared.show() } label: {
                Image(systemName: "tv")
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }.buttonStyle(.borderless).help("TV 模式（遥控器）(⌃⌘T)")
            Spacer()
            Button { model.showAddShare = true } label: {
                Image(systemName: "plus")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 26, height: 24)
                    .contentShape(Rectangle())
            }.buttonStyle(.borderless).help("添加文件")
        }
        .padding(.horizontal, 10).padding(.vertical, 10)
    }

    /// Infuse sidebar item: orange line icon, indented under its parent.
    private func row(_ title: String, _ symbol: String, _ route: Route) -> some View {
        Button { select(route) } label: {
            icon(title, symbol).padding(.leading, 16).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).tag(route)
    }

    /// Clicking the already selected destination must also leave its pushed detail page.
    private func select(_ route: Route) { model.path = []; model.route = route }

    private func icon(_ title: String, _ symbol: String) -> some View {
        Label { Text(title).font(.system(size: 13, weight: .medium)) } icon: {
            Image(systemName: symbol).foregroundStyle(Theme.accent).font(.system(size: 13))
        }
    }

    /// Top-level row (主页 / 资料库 / 文件): selectable, with a trailing disclosure chevron.
    private func parent(_ title: String, _ symbol: String, _ route: Route, open: Binding<Bool>) -> some View {
        HStack {
            Button { select(route) } label: {
                Label { Text(title).font(.system(size: 13, weight: .semibold)) } icon: {
                    Image(systemName: symbol).foregroundStyle(Theme.accent).font(.system(size: 13, weight: .semibold))
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain)
            Button { withAnimation(.easeOut(duration: 0.18)) { open.wrappedValue.toggle() } } label: {
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                    .rotationEffect(.degrees(open.wrappedValue ? 0 : -90))
                    .frame(width: 18, height: 18).contentShape(Rectangle())
            }.buttonStyle(.plain)
        }
        .tag(route)
    }

}

struct RouteView: View {
    let route: Route
    @EnvironmentObject private var model: AppModel
    var body: some View {
        switch route {
        case .search: SearchView()
        case .home: HomeView().id(model.activeProfileID)
        case .picks: PicksView()
        case .recentlyAdded: RecentlyAddedView()
        case .genres: GenresView()
        case .unwatched: MoviesView(title: "未观看", preset: .unwatched)
        case .topRated: MoviesView(title: "高分电影", preset: .topRated)
        case .movies: MoviesView(title: "电影", preset: .all)
        case .tvShows: TVShowsView()
        case .collections: CollectionsView()
        case .playlists: PlaylistsView()
        case .favorites: FavoritesView()
        case .watchlist: WatchlistView()
        case .libraryStatus: LibraryStatusView()
        case .files: FilesView()
        case .downloads: DownloadsView()
        case .source(let id): SourceRootView(connectionID: id)
        }
    }
}

struct PageView: View {
    let page: Page
    var body: some View {
        switch page {
        case .movie(let id): MovieDetailView(movieID: id)
        case .series(let id): SeriesDetailView(seriesID: id)
        case .seriesSeason(let id, let season): SeriesDetailView(seriesID: id, initialSeason: season)
        case .episode(let id): EpisodeDetailView(episodeID: id)
        case .collection(let id, let name): CollectionDetailView(collectionID: id, name: name)
        case .playlist(let id, let name): PlaylistDetailView(playlistID: id, name: name)
        case .genre(let g): MoviesView(title: g, preset: .genre(g))
        case .folder(let id, let path): FolderView(connectionID: id, path: path)
        case .fileEntry(let id, let entry): FileEntryView(connectionID: id, entry: entry)
        case .serverLibrary(let id, let lib): ServerLibraryView(connectionID: id, library: lib)
        case .serverItem(let id, let item):
            if item.kind == .episode { ServerEpisodeView(connectionID: id, item: item) } else { ServerItemView(connectionID: id, item: item) }
        case .serverGroup(let id, let group): ServerGroupView(connectionID: id, group: group)
        }
    }
}

private struct SidebarTopBar<Search: View>: ViewModifier {
    let search: Search

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.safeAreaBar(edge: .top) { search }
        } else {
            content.safeAreaInset(edge: .top) { search }
        }
    }
}
