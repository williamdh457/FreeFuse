import AppKit
import Foundation
import FreeFuseBackend
import FuseCore
import MediaLibrary
import MediaSources
import SwiftUI

/// Sidebar destinations (Infuse: Home ▸ Picks / Recently Added / Genres / Unwatched / Top Rated, Library, Files).
enum Route: Hashable {
    case search, home, picks, recentlyAdded, genres, unwatched, topRated
    case movies, tvShows, collections, playlists, favorites, watchlist, libraryStatus
    case files, downloads, source(UUID)
}

/// Pushed pages inside a sidebar destination.
enum Page: Hashable {
    case movie(Int64)
    case series(Int64)
    case episode(Int64)
    case collection(Int64, String)
    case playlist(Int64, String)
    case genre(String)
    case folder(UUID, String)
    /// A video in 文件 that the library has no movie / episode for: its own page, still with a Play button.
    case fileEntry(UUID, SourceEntry)
    case serverLibrary(UUID, ServerLibraryInfo)
    case serverItem(UUID, ServerItem)
    case serverGroup(UUID, ServerGroup)
}

/// One playable thing in the player queue.
enum QueueItem: Hashable {
    case library(MediaItemRef, fileID: Int64?)
    case server(UUID, ServerItem)
    case entry(UUID, SourceEntry)
    case url(URL)
}

@MainActor
final class AppModel: ObservableObject {
    /// Created on first use only: opening a file from Finder never touches it (see QuickPlayback).
    static let shared = AppModel()
    /// The library model if something already created it; never creates it.
    private(set) static var loaded: AppModel?

    let backend: FreeFuseBackend
    let downloads: DownloadManager
    @Published var prefs = Preferences.load() { didSet { if prefs != oldValue { prefs.save(); applyPrefs(oldValue) } } }
    @Published var sources: [SourceConfiguration] = []
    @Published var route: Route? = .home
    @Published var path: [Page] = []
    @Published var searchText = ""
    /// Bumped whenever library contents change (scan, watched state, playback progress).
    @Published var refreshToken = 0
    @Published var scanning: [UUID: String] = [:]
    @Published var refreshingMetadata = false
    @Published var lastError: String?
    @Published var noticeMessage: String?
    @Published var showAddShare = false
    @Published var unlocked = true
    @Published var downloadItems: [DownloadItem] = []
    @Published var collections: [MediaLibrary.Collection] = []
    @Published var playlists: [Playlist] = []
    /// Watchlist / collection membership, for the check marks in "添加到…" menus.
    @Published var watchlistRefs: Set<MediaItemRef> = []
    @Published var collectionMembers: [Int64: Set<MediaItemRef>] = [:]
    @Published var rematchTarget: MediaItemRef?
    /// Personal ratings of items shown on screen (loaded lazily by detail pages).
    @Published var userRatings: [MediaItemRef: Double] = [:]
    @Published var counts: LibraryCounts?
    /// Top-right source switcher (persisted). Changing it re-resolves the source rows and reloads every page.
    @Published var scope: LibraryScope = AppModel.loadScope() {
        didSet { guard scope != oldValue else { return }; Self.saveScope(scope); Task { await resolveScope() } }
    }
    @Published var hideOffline = UserDefaults.standard.bool(forKey: "library.hideOffline") {
        didSet { guard hideOffline != oldValue else { return }; UserDefaults.standard.set(hideOffline, forKey: "library.hideOffline"); Task { await resolveScope() } }
    }
    /// What list queries use: the scope's source rows + offline filter + version preference.
    @Published private(set) var resolvedScope = SourceScope.all
    @Published private(set) var scopeEntries: [LibraryScopeEntry] = []
    @Published private(set) var availability: [UUID: SourceAvailability] = [:]

    private(set) var player: PlayerController?
    let startupError: String?

    private init() {
        let env = ProcessInfo.processInfo.environment
        var config = BackendConfiguration()
        if let dir = env["FREEFUSE_DATA_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
            config.dataDirectory = url; config.cacheDirectory = url.appendingPathComponent("cache")
        }
        try? FileManager.default.createDirectory(at: config.dataDirectory, withIntermediateDirectories: true)
        config.onlineMetadata = env["FREEFUSE_OFFLINE"] == nil
        config.metadataSettings = Preferences.load().metadataSettings
        config.streamingCache.mode = StreamingCacheConfiguration.Mode(rawValue: Preferences.load().streamingCache) ?? .automatic
        config.streamingCache.directory = config.cacheDirectory.appendingPathComponent("streaming")
        var err: String?
        let backend: FreeFuseBackend
        do { backend = try FreeFuseBackend(configuration: config) }
        catch {
            err = "媒体库数据库无法打开：\(error)"
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuse-fallback-\(UUID().uuidString)")
            config.dataDirectory = tmp; config.cacheDirectory = tmp.appendingPathComponent("cache")
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            backend = try! FreeFuseBackend(configuration: config)
        }
        self.backend = backend
        LaunchMetrics.mark("backend-created")
        startupError = err
        downloads = DownloadManager(directory: config.dataDirectory.appendingPathComponent("Downloads"))
        unlocked = !prefs.parentalEnabled || ParentalLock.passcode == nil
        Self.loaded = self
        Task { await bootstrap() }
    }

    var store: LibraryStore { backend.store }

    private func bootstrap() async {
        await reloadSources()
        await reloadGroups()
        await resolveScope()
        Task { [weak self] in
            guard let self else { return }
            for await event in await self.backend.availabilityEvents() { self.availabilityChanged(event) }
        }
        try? await backend.start()
        Task { [weak self] in
            guard let self else { return }
            for await _ in await self.downloads.updates() { self.downloadItems = await self.downloads.items }
        }
        downloadItems = await downloads.items
        #if DEBUG
        await seedTestSources()
        #endif
    }

    #if DEBUG
    /// Test hook (Debug builds only): FREEFUSE_SEED_SOURCES="kind|name|location|user|libraryMode;..." with the
    /// shared password in FREEFUSE_SEED_PASSWORD. Passwords go straight to the Keychain via addSource,
    /// never into sources.json. Sources whose name already exists are skipped.
    private func seedTestSources() async {
        let env = ProcessInfo.processInfo.environment
        guard let spec = env["FREEFUSE_SEED_SOURCES"], !spec.isEmpty else { return }
        let password = env["FREEFUSE_SEED_PASSWORD"]
        for entry in spec.split(separator: ";") {
            let f = entry.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3, !sources.contains(where: { $0.displayName == f[1] }) else { continue }
            let user = f.count > 3 && !f[3].isEmpty ? f[3] : nil
            let lib = f.count > 4 ? f[4] == "1" : true
            var config: SourceConfiguration?
            switch f[0] {
            case "local": config = .local(URL(fileURLWithPath: f[2]), name: f[1])
            case "smb":
                if let u = URL(string: f[2]), let host = u.host() {
                    config = .smb(host: host, port: u.port, share: u.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")), username: user, name: f[1])
                }
            case "webdav": config = URL(string: f[2]).map { .webdav($0, username: user, name: f[1]) }
            case "ftp": config = URL(string: f[2]).map { .ftp($0, username: user, name: f[1]) }
            case "jellyfin", "emby": config = URL(string: f[2]).map { .jellyfin($0, username: user ?? "", emby: f[0] == "emby", name: f[1]) }
            default: break
            }
            guard let config else { continue }
            do { try await addSource(config, password: user == nil ? nil : password, token: nil, libraryMode: lib) }
            catch { NSLog("seed source \(f[1]) failed: \(error)") }
        }
    }
    #endif

    private func applyPrefs(_ old: Preferences) {
        if prefs.theme != old.theme { applyTheme() }
        player?.applyPreferences(prefs)
        QuickPlayback.shared.applyPreferences(prefs)
        if prefs.metadataSettings != old.metadataSettings { applyMetadataSettings() }
        if prefs.groupMoviesIntoCollections != old.groupMoviesIntoCollections || prefs.customCollections != old.customCollections
            || prefs.smartGroups != old.smartGroups || prefs.ratingSources != old.ratingSources || prefs.ratingScope != old.ratingScope { refreshToken += 1 }
        if prefs.hideSpoilers != old.hideSpoilers || prefs.watchedIndicators != old.watchedIndicators || prefs.picksOfTheDay != old.picksOfTheDay
            || prefs.sortOrder != old.sortOrder || prefs.showPosterTitles != old.showPosterTitles || prefs.showFilenames != old.showFilenames { refreshToken += 1 }
    }

    // MARK: Personal rating

    func loadUserRating(_ ref: MediaItemRef) async {
        userRatings[ref] = await backend.userRating(ref)
    }

    func setUserRating(_ ref: MediaItemRef, _ value: Double?) {
        userRatings[ref] = value
        Task {
            do { try await backend.setUserRating(ref, value) }
            catch { lastError = "评分保存失败：" + Self.describe(error) }
        }
    }

    // MARK: File management (设置 › 通用 › 文件管理)

    /// Asks for a new name and renames on the source; the library keeps metadata and watch state.
    func renameEntry(_ connectionID: UUID, _ entry: SourceEntry) async -> SourceEntry? {
        guard prefs.fileManagement, let name = promptText("重命名", message: entry.name, initial: entry.name), name != entry.name else { return nil }
        do { let renamed = try await backend.renameFile(connectionID: connectionID, entry: entry, to: name); bump(); return renamed }
        catch { lastError = "重命名失败：" + Self.describe(error); return nil }
    }

    /// Confirms, then deletes (Trash where the protocol has one). Returns true when the entry is gone.
    func deleteEntry(_ connectionID: UUID, _ entry: SourceEntry) async -> Bool {
        guard prefs.fileManagement, let caps = await backend.fileCapabilities(connectionID: connectionID) else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = caps.deletionIsPermanent ? "永久删除“\(entry.name)”？" : "将“\(entry.name)”移到废纸篓？"
        alert.informativeText = (entry.isDirectory ? "文件夹内的全部内容都会被删除。" : "")
            + (caps.deletionIsPermanent ? "此来源没有废纸篓，删除后无法恢复。" : "可以在废纸篓中恢复。")
        alert.addButton(withTitle: caps.deletionIsPermanent ? "永久删除" : "移到废纸篓").hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        do { try await backend.deleteFile(connectionID: connectionID, entry: entry); bump(); return true }
        catch { lastError = "删除失败：" + Self.describe(error); return false }
    }

    /// Library item → its (first playable) file on a share. Server items have no file operations.
    func manageLibraryFile(_ ref: MediaItemRef, delete: Bool) async {
        let versions = (try? await store.versions(of: ref)) ?? []
        for v in versions where v.isPlayable {
            guard let id = v.file.id, let loc = try? await backend.fileLocation(fileID: id),
                  await backend.fileCapabilities(connectionID: loc.connectionID) != nil else { continue }
            if delete { _ = await deleteEntry(loc.connectionID, loc.entry) } else { _ = await renameEntry(loc.connectionID, loc.entry) }
            return
        }
        lastError = "此条目的文件所在来源不支持文件管理（媒体服务器或离线来源）。"
    }

    /// Live-applies metadata switches / languages (and a new TMDB key) to the backend; FREEFUSE_OFFLINE still wins.
    func applyMetadataSettings() {
        var settings = prefs.metadataSettings
        if ProcessInfo.processInfo.environment["FREEFUSE_OFFLINE"] != nil { settings.onlineMetadata = false }
        Task { await backend.apply(metadataSettings: settings) }
    }

    func applyTheme() { Self.applyTheme(prefs.theme) }

    /// Usable before (or without) the library model.
    static func applyTheme(_ theme: AppTheme) {
        switch theme {
        case .system: NSApp.appearance = nil
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        }
    }

    func bump() { refreshToken += 1; Task { await reloadGroups() } }

    /// Collections the settings allow to show (自动合集 / 自定义合集 switches).
    var visibleCollections: [MediaLibrary.Collection] {
        collections.filter { $0.tmdbCollectionID != nil ? prefs.groupMoviesIntoCollections : prefs.customCollections }
    }
    /// Targets for "添加到合集"; empty (menu hidden) when custom collections are turned off.
    var customCollectionTargets: [MediaLibrary.Collection] {
        prefs.customCollections ? collections.filter { $0.tmdbCollectionID == nil } : []
    }

    func reloadGroups() async {
        collections = (try? await store.collections()) ?? []
        playlists = (try? await store.playlists()) ?? []
        watchlistRefs = (try? await store.watchlistRefs()) ?? []
        collectionMembers = (try? await store.collectionMemberships()) ?? [:]
        counts = try? await store.counts()
    }

    func promptNewCollection(adding ref: MediaItemRef? = nil) {
        guard let name = promptText("新建合集", message: "输入合集名称") else { return }
        Task {
            if let c = try? await store.createCollection(name: name), let ref, let id = c.id { try? await store.addToCollection(ref, collectionID: id) }
            bump()
        }
    }

    func promptNewPlaylist(adding ref: MediaItemRef? = nil) {
        guard let name = promptText("新建播放列表", message: "输入播放列表名称") else { return }
        Task {
            if let p = try? await store.createPlaylist(name: name), let ref, let id = p.id { try? await store.addToPlaylist(ref, playlistID: id) }
            bump()
        }
    }

    // MARK: Scope / availability

    private static func loadScope() -> LibraryScope {
        UserDefaults.standard.data(forKey: "library.scope").flatMap { try? JSONDecoder().decode(LibraryScope.self, from: $0) } ?? .all
    }
    private static func saveScope(_ scope: LibraryScope) {
        UserDefaults.standard.set(try? JSONEncoder().encode(scope), forKey: "library.scope")
    }

    func resolveScope() async {
        scopeEntries = (try? await backend.scopeEntries()) ?? []
        if let id = scope.connectionID, source(id) == nil { scope = .all; return } // removed source
        resolvedScope = (try? await backend.sourceScope(for: scope, hideOffline: hideOffline)) ?? SourceScope(hideOffline: hideOffline)
        refreshToken += 1
    }

    private func availabilityChanged(_ event: SourceAvailabilityEvent) {
        let old = availability[event.connectionID]
        availability[event.connectionID] = event.availability
        // Only a real flip re-renders the library (gray ↔ normal); the first check of each source is silent.
        if let old, old != .unknown, old.isOnline != event.availability.isOnline {
            refreshToken += 1
            Task { await reloadSources() } // a relocated disk may have a new root
        }
    }

    /// Whether a connection belongs to the current switcher selection.
    func scopeIncludes(_ connection: UUID) -> Bool { scope.connectionID.map { $0 == connection } ?? true }

    /// "全部来源" / "移动硬盘" / "Emby · 电影".
    var scopeTitle: String {
        switch scope {
        case .all: return ""
        case .connection(let id): return source(id)?.displayName ?? ""
        case .library(let id, let lib):
            let name = scopeEntries.first { $0.connectionID == id && $0.libraryID == lib }?.name
            return [source(id)?.displayName, name].compactMap { $0 }.joined(separator: " · ")
        }
    }
    func scopeSubtitle(_ base: String) -> String { scopeTitle.isEmpty ? base : "\(scopeTitle) · \(base)" }

    /// Where a version lives: "移动硬盘" / "Emby · 电影".
    func sourceLabel(for version: MediaVersion) -> String {
        guard let entry = scopeEntries.first(where: { $0.sourceID == version.file.sourceID }), let config = source(entry.connectionID) else {
            return version.sourceName
        }
        if config.kind.isMediaServer, !entry.libraryID.isEmpty, entry.name != config.displayName { return "\(config.displayName) · \(entry.name)" }
        return config.displayName
    }
    func symbol(for version: MediaVersion) -> String {
        scopeEntries.first { $0.sourceID == version.file.sourceID }.flatMap { source($0.connectionID)?.symbol } ?? "film"
    }

    /// Text for the Play capsule when nothing can play right now.
    func offlineReason(_ versions: [MediaVersion]) -> String? {
        guard !versions.contains(where: \.isPlayable), let v = versions.first(where: { !$0.file.isMissing }) else { return nil }
        return "来源离线：\(sourceLabel(for: v))"
    }

    // MARK: Sources

    func reloadSources() async { sources = await backend.registry.configurations }

    func source(_ id: UUID) -> SourceConfiguration? { sources.first { $0.id == id } }

    // MARK: 添加本地文件夹

    /// 上次在 Finder 选择界面里用过的目录（只存路径）。
    private static let localPickerDirectoryKey = "localPicker.lastDirectory"

    /// 用 Finder 的选择界面挑一个或多个文件夹，逐个加入资料库并立即扫描。
    /// 添加文件面板和文件页的“添加文件夹”都走这里，只保留一份 NSOpenPanel 代码。
    func pickLocalFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "添加并扫描"
        panel.message = "选择要扫描进资料库的文件夹"
        if let last = UserDefaults.standard.string(forKey: Self.localPickerDirectoryKey) {
            panel.directoryURL = URL(fileURLWithPath: last)
        }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let urls = panel.urls
        // 多选时只记第一个文件夹的父目录，下次从同一处开始。
        if let parent = urls.first?.deletingLastPathComponent() {
            UserDefaults.standard.set(parent.path, forKey: Self.localPickerDirectoryKey)
        }
        Task { await addLocalFolders(urls) }
    }

    /// 逐个加入选中的文件夹：已在资料库中的同路径来源跳过，失败的记下来，最后合成一条摘要写进 `lastError`。
    private func addLocalFolders(_ urls: [URL]) async {
        var skipped = 0
        var failures: [String] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            if sources.contains(where: { $0.kind == .local && $0.url?.standardizedFileURL.path == path }) {
                skipped += 1
                continue
            }
            do { try await addSource(.local(url), password: nil, token: nil, libraryMode: true) }
            catch { failures.append("\(url.lastPathComponent)（\(Self.describe(error))）") }
        }
        if !failures.isEmpty {
            var notes = failures
            if skipped > 0 { notes.insert("已跳过 \(skipped) 个已在资料库中的文件夹", at: 0) }
            lastError = "\(failures.count) 个文件夹添加失败：\(notes.joined(separator: "；"))"
        } else if skipped > 0 {
            noticeMessage = "已跳过 \(skipped) 个已在资料库中的文件夹"
        }
    }

    /// Adds a share / server. Media servers start in Direct Mode unless `libraryMode` is set (Infuse 默认 Direct Mode)。
    func addSource(_ config: SourceConfiguration, password: String?, token: String?, libraryMode: Bool, showInAll: Bool = true, autoScan: Bool = true) async throws {
        var config = config
        // Servers: Library Mode. Shares: Infuse "Show in Library" (default on).
        // Direct Mode servers still sync lightly (titles/versions/posters, never video) so they appear in "全部".
        config.indexing = config.kind.isMediaServer ? SourceIndexingOptions(libraryMode: libraryMode, showInLibrary: showInAll) : SourceIndexingOptions(showInLibrary: libraryMode)
        try await backend.addSource(config, password: password, token: token)
        // Verify like Infuse's "Add" (connects first); a failed share is not kept.
        do { try await backend.registry.source(id: config.id).testConnection() }
        catch { try? await backend.removeSource(connectionID: config.id); await reloadSources(); throw error }
        try await backend.setIndexing(connectionID: config.id, options: config.indexing ?? SourceIndexingOptions())
        await reloadSources()
        await resolveScope()
        if autoScan && config.includedInLibrary { scan(config.id) }
    }

    func removeSource(_ id: UUID) async {
        do { try await backend.removeSource(connectionID: id) } catch { lastError = "删除来源失败：\(error)" }
        await reloadSources(); bump()
        if case .source(id) = route { route = .files }
        await resolveScope()
    }

    func setLibraryMode(_ id: UUID, _ on: Bool) async {
        guard var options = source(id)?.indexing ?? SourceIndexingOptions() as SourceIndexingOptions? else { return }
        if source(id)?.kind.isMediaServer == true { options.libraryMode = on } else { options.showInLibrary = on }
        do { try await backend.setIndexing(connectionID: id, options: options) } catch { lastError = "\(error)" }
        await reloadSources()
        if source(id)?.includedInLibrary == true { scan(id) } else { bump() }
    }

    /// Media servers: whether their (light or full) sync shows up in "全部".
    func setShowInAll(_ id: UUID, _ on: Bool) async {
        var options = source(id)?.indexing ?? SourceIndexingOptions()
        options.showInLibrary = on
        if !on { options.libraryMode = false }
        do { try await backend.setIndexing(connectionID: id, options: options) } catch { lastError = "\(error)" }
        await reloadSources()
        if on { scan(id) } else { bump() }
        await resolveScope()
    }

    func scan(_ id: UUID) {
        guard scanning[id] == nil else { return }
        scanning[id] = "正在扫描…"
        Task {
            do {
                let summary = try await backend.scan(connectionID: id) { progress in
                    Task { @MainActor in AppModel.shared.scanning[id] = "\(Self.phaseName(progress.phase)) \(progress.processed)/\(max(progress.total, progress.processed))" }
                }
                _ = summary
            } catch { lastError = "扫描失败（\(source(id)?.displayName ?? "")）：\(Self.describe(error))" }
            scanning[id] = nil; bump()
            await resolveScope() // new library rows (server libraries) appear in the switcher
        }
    }

    func scanAll() { for s in sources where s.includedInLibrary && availability[s.id]?.isOffline != true { scan(s.id) } }

    func refreshMetadata() {
        guard !refreshingMetadata else { return }
        refreshingMetadata = true
        Task {
            defer { refreshingMetadata = false }
            _ = await backend.metadata.refreshAll()
            bump()
        }
    }

    // MARK: Library actions

    func setWatched(_ ref: MediaItemRef, _ watched: Bool) {
        Task {
            do { try await store.setWatched(ref, watched: watched) } catch { lastError = "\(error)" }
            bump()
        }
    }

    func setFavorite(_ ref: MediaItemRef, _ on: Bool) {
        Task { try? await store.setFavorite(ref, on); bump() }
    }

    func setWatchlisted(_ ref: MediaItemRef, _ on: Bool) {
        if on { watchlistRefs.insert(ref) } else { watchlistRefs.remove(ref) }
        Task { try? await store.setWatchlisted(ref, on); bump() }
    }

    func isInCollection(_ ref: MediaItemRef, _ collectionID: Int64) -> Bool { collectionMembers[collectionID]?.contains(ref) ?? false }

    /// Adds to / removes from a custom collection (a checked menu item removes).
    func toggleCollection(_ ref: MediaItemRef, _ collectionID: Int64) {
        let remove = isInCollection(ref, collectionID)
        if remove { collectionMembers[collectionID]?.remove(ref) } else { collectionMembers[collectionID, default: []].insert(ref) }
        Task {
            do {
                if remove { try await store.removeFromCollection(ref, collectionID: collectionID) }
                else { try await store.addToCollection(ref, collectionID: collectionID) }
            } catch { lastError = "合集更新失败：" + Self.describe(error) }
            bump()
        }
    }

    func addToPlaylist(_ ref: MediaItemRef, _ playlistID: Int64) {
        Task {
            do { try await store.addToPlaylist(ref, playlistID: playlistID) }
            catch { lastError = "加入播放列表失败：" + Self.describe(error) }
            bump()
        }
    }

    // MARK: Playback

    /// Starts playback of a library item. `startOverride` 0 = from the beginning, nil = resume (per settings).
    func play(_ ref: MediaItemRef, fileID: Int64? = nil, startOverride: Double? = nil, queue: [QueueItem] = []) {
        var start = startOverride
        if start == nil, prefs.resumeMode == .restart { start = 0 }
        openPlayer(.library(ref, fileID: fileID), start: start, queue: queue)
    }

    /// Plays a playlist in its own order: skips missing / offline entries and queues the rest
    /// behind the chosen starting point. `shuffled` ignores `from` and plays a shuffled copy.
    func playPlaylist(_ entries: [PlaylistEntry], from entry: PlaylistEntry? = nil,
                      shuffled: Bool = false, startOverride: Double? = nil) {
        var list = entries.filter { $0.isAvailable && !$0.isOffline }
        guard !list.isEmpty else {
            lastError = "播放列表中没有可播放的内容。"
            return
        }
        if shuffled { list.shuffle() }
        let start: PlaylistEntry
        if !shuffled, let entry, let match = list.first(where: { $0.id == entry.id }) {
            start = match
        } else {
            start = list[0]
        }
        let index = list.firstIndex(where: { $0.id == start.id }) ?? 0
        let queue = list.dropFirst(index + 1).map { QueueItem.library($0.ref, fileID: nil) }
        play(start.ref, startOverride: startOverride, queue: Array(queue))
    }

    func playServer(_ connection: UUID, _ item: ServerItem, startOverride: Double? = nil, queue: [QueueItem] = []) {
        openPlayer(.server(connection, item), start: startOverride, queue: queue)
    }

    func playEntry(_ connection: UUID, _ entry: SourceEntry, siblings: [SourceEntry] = []) {
        let videos = siblings.filter(\.isVideo)
        let queue = videos.drop(while: { $0.path != entry.path }).dropFirst().map { QueueItem.entry(connection, $0) }
        openPlayer(.entry(connection, entry), start: 0, queue: Array(queue))
    }

    /// 文件 › clicking a video: open the page for the movie / episode it belongs to and let the page's
    /// Play button start it (Infuse plays straight away; here the first click shows the intro).
    /// Files the library has not linked yet (excluded source, not scanned, extras) get their own page.
    func openEntryPage(_ connection: UUID, _ entry: SourceEntry) {
        Task {
            let page: Page
            if let ref = await backend.libraryItem(connectionID: connection, entry: entry) {
                page = Self.page(for: ref)
            } else {
                page = .fileEntry(connection, entry)
            }
            // A double click resolves twice; never push the same page twice.
            guard path.last != page else { return }
            path.append(page)
        }
    }

    /// Push the library page that describes a movie / show / episode.
    func openLibraryPage(_ ref: MediaItemRef) {
        let page = Self.page(for: ref)
        guard path.last != page else { return }
        path.append(page)
    }

    private static func page(for ref: MediaItemRef) -> Page {
        switch ref {
        case .movie(let id): return .movie(id)
        case .series(let id): return .series(id)
        case .episode(let id): return .episode(id)
        }
    }

    func playURL(_ url: URL, start: Double = 0) { openPlayer(.url(url), start: start, queue: []) }

    private func openPlayer(_ item: QueueItem, start: Double?, queue: [QueueItem]) {
        if player == nil { player = PlayerController(host: self) }
        player?.open(item, start: start, queue: queue)
    }

    var skipNextPathClear = false

    func navigate(to target: Route, pushing pages: [Page]) {
        if route != target { skipNextPathClear = true }
        route = target
        path = pages
    }

    func playerDidClose(_ closed: PlayerController? = nil) {
        if let closed, player !== closed { return }
        player = nil; bump()
        if TVMode.shared.isActive { TVMode.shared.playerClosed() }
        else if MainWindow.isLoaded { MainWindow.show() }
    }

    /// Episodes after `episodeID` in the same series (season order), for continuous play / Up Next.
    func followingEpisodes(after episodeID: Int64) async -> [QueueItem] {
        guard let all = try? await allEpisodes(ofEpisode: episodeID) else { return [] }
        guard let idx = all.firstIndex(where: { $0.id == episodeID }) else { return [] }
        return all[(idx + 1)...].filter { $0.isAvailable && !$0.isOffline }.map { .library(.episode($0.id), fileID: nil) }
    }

    func allEpisodes(ofEpisode episodeID: Int64) async throws -> [EpisodeListItem] {
        guard let ep = try await store.database.reader.read({ try Episode.fetchOne($0, key: episodeID) }) else { return [] }
        var result: [EpisodeListItem] = []
        for season in try await store.seasons(seriesID: ep.seriesID) {
            result += try await store.episodes(seriesID: ep.seriesID, season: season.season.seasonNumber)
        }
        return result
    }

    /// First unwatched (or in-progress) episode of a series — Infuse 的“播放”按钮行为。
    func nextEpisodeToPlay(seriesID: Int64) async -> EpisodeListItem? {
        guard let seasons = try? await store.seasons(seriesID: seriesID) else { return nil }
        var first: EpisodeListItem?
        for s in seasons.sorted(by: { ($0.season.seasonNumber == 0 ? 999 : $0.season.seasonNumber) < ($1.season.seasonNumber == 0 ? 999 : $1.season.seasonNumber) }) {
            for e in (try? await store.episodes(seriesID: seriesID, season: s.season.seasonNumber)) ?? [] where e.isAvailable && !e.isOffline {
                if first == nil { first = e }
                if !e.isWatched { return e }
            }
        }
        return first
    }

    // MARK: Downloads

    func download(_ connection: UUID, _ entry: SourceEntry) {
        Task {
            do {
                let playable = try await backend.registry.source(id: connection).playable(for: entry)
                _ = await downloads.enqueue(playable, fileName: entry.name)
                downloadItems = await downloads.items
            } catch { lastError = "无法下载：\(Self.describe(error))" }
        }
    }

    nonisolated static func phaseName(_ p: ScanProgress.Phase) -> String {
        switch p {
        case .enumerating: "正在遍历"; case .probing: "正在分析"; case .linking: "正在整理"
        case .metadata: "正在获取资料"; case .finished: "完成"; case .failed: "失败"
        }
    }

    static func describe(_ error: Error) -> String {
        if case BackendError.sourceOffline(let why) = error { return why.isEmpty ? "来源离线" : "来源离线（\(why)）" }
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return String(describing: error)
    }
}

/// Parental controls: app / settings lock with a passcode in the Keychain (Infuse: 家长控制 › 访问锁)。
enum ParentalLock {
    static var passcode: String? { Secrets.get("parental.passcode") }
    static func setPasscode(_ code: String?) { Secrets.set("parental.passcode", code) }
}
