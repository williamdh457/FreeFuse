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
    case seriesSeason(Int64, Int)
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
    case library(MediaItemRef, fileID: Int64?, preferredSourceID: Int64? = nil)
    case server(UUID, ServerItem)
    case entry(UUID, SourceEntry)
    case plugin(PluginExtensionHandle, PluginExtensionHandle.Entry)
    case url(URL, subtitle: URL? = nil)
    case download(DownloadItem)
}

@MainActor
final class AppModel: ObservableObject {
    /// Created on first use only: opening a file from Finder never touches it (see QuickPlayback).
    static let shared = AppModel()
    /// The library model if something already created it; never creates it.
    private(set) static var loaded: AppModel?

    let backend: FreeFuseBackend
    let downloads: DownloadManager
    @Published var prefs = Preferences.load() { didSet { if prefs != oldValue { ProfilePreferences.save(prefs, id: activeProfileID); applyPrefs(oldValue) } } }
    @Published private(set) var activeProfileID = LibraryProfile.defaultID
    @Published private(set) var profiles: [LibraryProfile] = []
    @Published private(set) var changingProfile = false
    private var profileGeneration = 0
    @Published var sources: [SourceConfiguration] = []
    @Published var route: Route? = .home
    @Published var path: [Page] = []
    @Published var searchText = ""
    /// Bumped whenever library contents change (scan, watched state, playback progress).
    @Published var refreshToken = 0
    @Published var scanning: [UUID: String] = [:]
    /// Newly added cloud source ID that shows an inline post-import scan guide in its folder view.
    @Published var cloudScanGuideSourceID: UUID?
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
    @Published var nfoExportTarget: MediaItemRef?
    /// Personal ratings of items shown on screen (loaded lazily by detail pages).
    @Published var userRatings: [MediaItemRef: Double] = [:]
    @Published var counts: LibraryCounts?
    /// Top-right source switcher (persisted once the user explicitly picks one). Changing it re-resolves the source rows and reloads every page.
    @Published var scope: LibraryScope = .all {
        didSet {
            guard scope != oldValue else { return }
            if !applyingAutoScope {
                Self.saveScope(scope)
                hasSavedScope = true
                Task { await resolveScope() }
            }
        }
    }
    private var hasSavedScope = false
    private var applyingAutoScope = false
    private var scopeGeneration = 0
    @Published var hideOffline = UserDefaults.standard.bool(forKey: "library.hideOffline") {
        didSet { guard hideOffline != oldValue else { return }; UserDefaults.standard.set(hideOffline, forKey: "library.hideOffline"); Task { await resolveScope() } }
    }
    /// What list queries use: the scope's source rows + offline filter + version preference.
    @Published private(set) var resolvedScope = SourceScope.all
    @Published private(set) var scopeEntries: [LibraryScopeEntry] = []
    @Published private(set) var availability: [UUID: SourceAvailability] = [:]

    @Published var spotlightEnabled = UserDefaults.standard.bool(forKey: "library.spotlightEnabled") {
        didSet {
            guard spotlightEnabled != oldValue else { return }
            UserDefaults.standard.set(spotlightEnabled, forKey: "library.spotlightEnabled")
            scheduleSpotlightRefresh()
        }
    }
    private lazy var spotlightIndex = LibrarySpotlightIndex()
    private var spotlightTask: Task<Void, Never>?
    var linkNavigationTask: Task<Void, Never>?

    private(set) var player: PlayerController?
    private var editingSourceProxy: UUID?
    private var preparingSourceDownloads: [UUID: Int] = [:]
    private var cacheSyncTask: Task<Void, Never>?
    let startupError: String?

    private init() {
        let env = ProcessInfo.processInfo.environment
        var config = BackendConfiguration()
        let initialPrefs = Preferences.load()
        let customDataDir = !(env["FREEFUSE_DATA_DIR"] ?? "").isEmpty
        if let dir = env["FREEFUSE_DATA_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath)
            config.dataDirectory = url; config.cacheDirectory = url.appendingPathComponent("cache")
        }
        try? FileManager.default.createDirectory(at: config.dataDirectory, withIntermediateDirectories: true)
        config.onlineMetadata = env["FREEFUSE_OFFLINE"] == nil
        config.metadataSettings = initialPrefs.metadataSettings
        config.streamingCache.mode = StreamingCacheConfiguration.Mode(rawValue: initialPrefs.streamingCache) ?? .automatic
        config.streamingCache.diskMB = initialPrefs.l2CacheQuotaMB
        config.streamingCache.directory = config.cacheDirectory.appendingPathComponent("WarmCache/streaming")
        let defaultDownloadsURL = config.dataDirectory.appendingPathComponent("Downloads")
        let resolvedDownloadsURL: URL = {
            if !customDataDir, let customPath = initialPrefs.downloadDirectoryPath, !customPath.isEmpty {
                return URL(fileURLWithPath: customPath, isDirectory: true)
            }
            return defaultDownloadsURL
        }()
        config.downloadsDirectory = resolvedDownloadsURL
        var err: String?
        let backend: FreeFuseBackend
        do { backend = try FreeFuseBackend(configuration: config) }
        catch {
            err = "媒体库数据库无法打开：\(error)"
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuse-fallback-\(UUID().uuidString)")
            config.dataDirectory = tmp; config.cacheDirectory = tmp.appendingPathComponent("cache")
            config.downloadsDirectory = tmp.appendingPathComponent("Downloads")
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            backend = try! FreeFuseBackend(configuration: config)
        }
        self.backend = backend
        LaunchMetrics.mark("backend-created")
        startupError = err
        let initialSpeedLimit: Int64? = initialPrefs.downloadSpeedLimitMBps > 0
            ? Int64(initialPrefs.downloadSpeedLimitMBps * 1_048_576) : nil
        downloads = backend.makeDownloadManager(
            directory: backend.configuration.downloadsDirectory ?? defaultDownloadsURL,
            maxConcurrent: initialPrefs.downloadMaxConcurrent,
            speedLimitBytesPerSecond: initialSpeedLimit,
            keychain: KeychainStore(service: "com.freefuse.downloads")
        )
        let profileID = (try? backend.store.activeProfileAtStartup()) ?? LibraryProfile.defaultID
        activeProfileID = profileID
        if err == nil { ProfilePreferences.select(profileID) }
        let loadedPrefs = ProfilePreferences.load(profileID)
        prefs = loadedPrefs
        let backendRef = backend
        ArtworkDiskCache.shared.configure(
            directory: backend.cacheGovernance.l1ThumbsDirectory,
            maximumBytes: max(32 << 20, Int64(loadedPrefs.l1CacheQuotaMB) << 19),
            onWrite: { [weak backendRef] in
                guard let backendRef else { return }
                Task { await backendRef.recordL1ThumbnailWrite() }
            }
        )
        unlocked = !prefs.parentalEnabled || ParentalLock.passcode == nil
        if let saved = Self.loadPersistedScope() {
            applyingAutoScope = true
            scope = saved
            applyingAutoScope = false
            hasSavedScope = true
        }
        Self.loaded = self
        Task { await bootstrap() }
    }

    var store: LibraryStore { backend.store }

    private func bootstrap() async {
        await backend.setPreferOfflinePlayback(prefs.preferOfflinePlayback)
        profiles = (try? await store.profiles()) ?? []
        let smartPolicy = SmartDownloadsPolicy(
            enabled: prefs.smartDownloadsEnabled,
            prefetchNextEpisodes: prefs.smartDownloadsNextEpisodes,
            deleteWatchedAfterCompletion: prefs.smartDownloadsDeleteWatched
        )
        await backend.attachDownloadManager(downloads, smartPolicy: smartPolicy)
        scheduleCacheSettingsSync()
        await cacheSyncTask?.value
        await downloads.setMaxConcurrent(prefs.downloadMaxConcurrent)
        let bps: Int64? = prefs.downloadSpeedLimitMBps > 0 ? Int64(prefs.downloadSpeedLimitMBps * 1_048_576) : nil
        await downloads.setSpeedLimitBytesPerSecond(bps)
        applyMetadataSettings()
        await reloadSources()
        await reloadGroups()
        await resolveScope()
        scheduleSpotlightRefresh()
        Task { [weak self] in
            guard let self else { return }
            for await event in await self.backend.availabilityEvents() { self.availabilityChanged(event) }
        }
        if !AppLaunchPolicy.isBackgroundTestMode,
           let saved = try? PlaybackWebhookSettings.storedEndpoint(), let endpoint = URL(string: saved) {
            await backend.configureWebhook(endpoint)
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
        if prefs.streamingCache != old.streamingCache
            || prefs.l1CacheQuotaMB != old.l1CacheQuotaMB
            || prefs.l2CacheQuotaMB != old.l2CacheQuotaMB {
            scheduleCacheSettingsSync()
        }
        if prefs.preferOfflinePlayback != old.preferOfflinePlayback {
            let preferOffline = prefs.preferOfflinePlayback
            Task { await backend.setPreferOfflinePlayback(preferOffline) }
        }
        if prefs.downloadMaxConcurrent != old.downloadMaxConcurrent {
            let maxC = prefs.downloadMaxConcurrent
            Task { await downloads.setMaxConcurrent(maxC) }
        }
        if prefs.downloadSpeedLimitMBps != old.downloadSpeedLimitMBps {
            let bps: Int64? = prefs.downloadSpeedLimitMBps > 0 ? Int64(prefs.downloadSpeedLimitMBps * 1_048_576) : nil
            Task { await downloads.setSpeedLimitBytesPerSecond(bps) }
        }
        if prefs.smartDownloadsEnabled != old.smartDownloadsEnabled
            || prefs.smartDownloadsNextEpisodes != old.smartDownloadsNextEpisodes
            || prefs.smartDownloadsDeleteWatched != old.smartDownloadsDeleteWatched {
            let policy = SmartDownloadsPolicy(
                enabled: prefs.smartDownloadsEnabled,
                prefetchNextEpisodes: prefs.smartDownloadsNextEpisodes,
                deleteWatchedAfterCompletion: prefs.smartDownloadsDeleteWatched
            )
            Task { await backend.smartDownloads?.updatePolicy(policy) }
        }
    }

    private func scheduleCacheSettingsSync() {
        let previous = cacheSyncTask
        previous?.cancel()
        cacheSyncTask = Task { [weak self] in
            _ = await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.syncCacheSettingsNow()
        }
    }

    private func syncCacheSettingsNow() async {
        let mode = StreamingCacheConfiguration.Mode(rawValue: prefs.streamingCache) ?? .automatic
        let l1 = Int64(prefs.l1CacheQuotaMB) << 20
        let l2 = Int64(prefs.l2CacheQuotaMB) << 20
        let l2MB = prefs.l2CacheQuotaMB
        await backend.setCacheQuotas(l1MaxBytes: l1, l2MaxBytes: l2)
        guard !Task.isCancelled else { return }
        var cfg = await backend.currentStreamingCacheConfiguration()
        guard !Task.isCancelled else { return }
        cfg.mode = mode
        if mode == .automatic || mode == .limited {
            cfg.diskMB = l2MB
        }
        await backend.updateStreamingCache(cfg)
        guard !Task.isCancelled else { return }
        let l1Budget = await backend.l1ThumbsBudgetBytes()
        guard !Task.isCancelled else { return }
        ArtworkDiskCache.shared.setMaximumBytes(l1Budget)
    }

    // MARK: Personal rating

    func loadUserRating(_ ref: MediaItemRef) async {
        let owner = activeProfileID
        let value = try? await store.userRating(ref, profileID: owner)
        if activeProfileID == owner, !changingProfile { userRatings[ref] = value }
    }

    func setUserRating(_ ref: MediaItemRef, _ value: Double?) {
        let owner = activeProfileID
        userRatings[ref] = value
        Task {
            do { try await backend.setUserRating(ref, value, profileID: owner) }
            catch { lastError = "评分保存失败：" + Self.describe(error) }
        }
    }

    func createProfile(_ name: String) async throws {
        _ = try await store.createProfile(name: name)
        profiles = try await store.profiles()
    }

    func renameProfile(_ id: Int64, name: String) async throws {
        try await store.renameProfile(id: id, name: name)
        profiles = try await store.profiles()
    }

    func selectProfile(_ id: Int64) async throws {
        guard !changingProfile, id != activeProfileID else { return }
        changingProfile = true
        defer { changingProfile = false }
        try await store.switchProfile(id: id)
        await profileDidChange(to: id)
    }

    func deleteProfile(_ id: Int64) async throws {
        guard !changingProfile else { return }
        changingProfile = true
        defer { changingProfile = false }
        try await store.deleteProfile(id: id)
        ProfilePreferences.remove(id)
        QuickProgressStore.shared.removeProfile(id)
        PlaybackMemory.shared.removeProfile(id)
        if activeProfileID == id { await profileDidChange(to: LibraryProfile.defaultID) }
        profiles = try await store.profiles()
    }

    private func profileDidChange(to id: Int64) async {
        profileGeneration += 1
        activeProfileID = id
        ProfilePreferences.select(id)
        prefs = ProfilePreferences.load(id)
        userRatings.removeAll()
        watchlistRefs.removeAll()
        playlists.removeAll()
        path.removeAll()
        route = .home
        refreshToken += 1
        await reloadGroups()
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

    /// Whether a specific version sits on a currently online, file-manageable share (never media servers / UPnP / cloud).
    func canManageFile(for version: MediaVersion?) -> Bool {
        guard let version, version.isPlayable else { return false }
        guard let entry = scopeEntries.first(where: { $0.sourceID == version.file.sourceID }),
              let config = source(entry.connectionID) else { return false }
        return !config.kind.isMediaServer && config.kind != .upnp && config.kind != .cloud && availability[config.id]?.isOffline != true
    }

    /// Library item → its file on a share. When `fileID` is given, only that exact copy is eligible
    /// (never falling back to a copy on another source). Server items have no file operations.
    func manageLibraryFile(_ ref: MediaItemRef, fileID: Int64? = nil, delete: Bool) async {
        let versions = (try? await store.versions(of: ref, prefer: resolvedScope.preferredSourceIDs, sourcePriority: resolvedScope.sourcePriority)) ?? []
        let candidates: [MediaVersion]
        if let fileID {
            candidates = versions.filter { $0.file.id == fileID && $0.isPlayable }
        } else if let scopedIDs = resolvedScope.sourceIDs {
            candidates = versions.filter { $0.isPlayable && scopedIDs.contains($0.file.sourceID) }
        } else {
            candidates = versions.filter(\.isPlayable)
        }
        for v in candidates {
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
        let providers = PluginManager.shared.extensions.filter { $0.descriptor.kind == .metadata }.map(PluginMetadataProvider.init)
        Task { await backend.apply(metadataSettings: settings, additionalProviders: providers) }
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

    func bump() {
        refreshToken += 1
        Task { await reloadGroups() }
        if spotlightEnabled { scheduleSpotlightRefresh() }
    }

    private func scheduleSpotlightRefresh() {
        guard !AppLaunchPolicy.isBackgroundTestMode else { return }
        let previous = spotlightTask
        previous?.cancel()
        spotlightTask = Task { [weak self] in
            do {
                await previous?.value
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(450))
                try Task.checkCancellation()
                guard let self else { return }
                try await self.spotlightIndex.update(store: self.store, enabled: self.spotlightEnabled)
            } catch is CancellationError {
            } catch {
                NSLog("FreeFuse Spotlight update failed")
            }
        }
    }

    /// Collections the settings allow to show (自动合集 / 自定义合集 switches).
    var visibleCollections: [MediaLibrary.Collection] {
        collections.filter { $0.tmdbCollectionID != nil ? prefs.groupMoviesIntoCollections : prefs.customCollections }
    }
    /// Targets for "添加到合集"; empty (menu hidden) when custom collections are turned off.
    var customCollectionTargets: [MediaLibrary.Collection] {
        prefs.customCollections ? collections.filter { $0.tmdbCollectionID == nil } : []
    }

    func reloadGroups() async {
        let generation = profileGeneration
        let newCollections = (try? await store.collections()) ?? []
        let newPlaylists = (try? await store.playlists()) ?? []
        let newWatchlist = (try? await store.watchlistRefs()) ?? []
        let newMembers = (try? await store.collectionMemberships()) ?? [:]
        let newCounts = try? await store.counts()
        guard profileGeneration == generation else { return }
        collections = newCollections
        playlists = newPlaylists
        watchlistRefs = newWatchlist
        collectionMembers = newMembers
        counts = newCounts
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

    private static let scopeDefaultsKey = "library.scope"

    private static func loadPersistedScope() -> LibraryScope? {
        UserDefaults.standard.data(forKey: scopeDefaultsKey)
            .flatMap { try? JSONDecoder().decode(LibraryScope.self, from: $0) }
    }

    private static func saveScope(_ scope: LibraryScope) {
        UserDefaults.standard.set(try? JSONEncoder().encode(scope), forKey: scopeDefaultsKey)
    }

    /// Defaults to aggregating all online library sources (`.all`) so newly added library sources
    /// appear on Home immediately, while preserving any explicitly saved single-source selection.
    func preferredDefaultScope() -> LibraryScope {
        .all
    }

    private func setAutoScope(_ newScope: LibraryScope) {
        guard scope != newScope else { return }
        applyingAutoScope = true
        scope = newScope
        applyingAutoScope = false
    }

    private func isScopeValid(_ candidate: LibraryScope, entries: [LibraryScopeEntry]) -> Bool {
        switch candidate {
        case .all:
            return true
        case .connection(let id):
            return source(id)?.includedInLibrary == true
        case .library(let id, let lib):
            guard source(id)?.includedInLibrary == true else { return false }
            return entries.isEmpty || entries.contains { $0.connectionID == id && $0.libraryID == lib }
        }
    }

    func resolveScope() async {
        scopeGeneration &+= 1
        let gen = scopeGeneration
        let entries = (try? await backend.scopeEntries()) ?? []
        guard gen == scopeGeneration else { return }
        scopeEntries = entries

        if !isScopeValid(scope, entries: entries) {
            hasSavedScope = false
            UserDefaults.standard.removeObject(forKey: Self.scopeDefaultsKey)
            setAutoScope(preferredDefaultScope())
        } else if !hasSavedScope {
            let auto = preferredDefaultScope()
            if scope != auto { setAutoScope(auto) }
        }

        let resolved = (try? await backend.sourceScope(for: scope, hideOffline: hideOffline)) ?? SourceScope(hideOffline: hideOffline)
        guard gen == scopeGeneration else { return }
        resolvedScope = resolved
        refreshToken += 1
    }

    private func availabilityChanged(_ event: SourceAvailabilityEvent) {
        let old = availability[event.connectionID]
        let wasSelectedOffline = isSelectedScopeOffline
        availability[event.connectionID] = event.availability
        let nowSelectedOffline = isSelectedScopeOffline
        syncOfflineArtworkHosts()
        // Re-render when reachability flips OR when the first check reveals a persisted selected scope is offline
        // (so Home switches from `hideOffline: true` to showing the explicitly selected offline source).
        let onlineFlipped = old != nil && old != .unknown && old?.isOnline != event.availability.isOnline
        if !hasSavedScope {
            let desired = preferredDefaultScope()
            if desired != scope {
                setAutoScope(desired)
                Task {
                    if onlineFlipped { await reloadSources() }
                    await resolveScope()
                }
                return
            }
        }
        if onlineFlipped || wasSelectedOffline != nowSelectedOffline {
            refreshToken += 1
            if onlineFlipped {
                Task {
                    await reloadSources() // a relocated disk may have a new root
                    await resolveScope()
                }
            }
        }
    }

    /// Feeds only URL prefixes where EVERY configured source under that prefix is offline and no online/unknown
    /// source shares a subpath, so reverse-proxied or multi-account sources on the same host are never blocked.
    private func syncOfflineArtworkHosts() {
        struct PrefixEntry { let origin: String; let path: String; let offline: Bool }
        let entries: [PrefixEntry] = sources.compactMap { s in
            guard let url = s.url, url.scheme?.hasPrefix("http") == true else { return nil }
            let offline = availability[s.id]?.isOffline == true
            return PrefixEntry(origin: ArtworkHostHealth.origin(url), path: ArtworkHostHealth.normalizedPath(url), offline: offline)
        }
        var blocked: [(origin: String, path: String)] = []
        var seen = Set<String>()
        for entry in entries where entry.offline {
            let key = "\(entry.origin)|\(entry.path)"
            guard seen.insert(key).inserted else { continue }
            let hasNonOfflineOverlap = entries.contains { other in
                guard !other.offline, other.origin == entry.origin else { return false }
                if entry.path.isEmpty { return true }
                if other.path.isEmpty { return true }
                return other.path == entry.path
                    || other.path.hasPrefix(entry.path + "/")
                    || entry.path.hasPrefix(other.path + "/")
            }
            if !hasNonOfflineOverlap {
                blocked.append((entry.origin, entry.path))
            }
        }
        ArtworkHostHealth.shared.syncOfflinePrefixes(blocked)
    }

    /// True when the user explicitly switched the top-right scope switcher to a currently offline source.
    var isSelectedScopeOffline: Bool {
        guard let id = scope.connectionID else { return false }
        return availability[id]?.isOffline == true
    }

    /// Home hides pure-offline items in aggregated / online views to keep the landing page clean,
    /// while still showing them when the user explicitly selects an offline source in `ScopeMenu`.
    var homeScope: SourceScope {
        if isSelectedScopeOffline { return resolvedScope }
        return SourceScope(sourceIDs: resolvedScope.sourceIDs, hideOffline: true,
                           preferredSourceIDs: resolvedScope.preferredSourceIDs,
                           sourcePriority: resolvedScope.sourcePriority)
    }

    func refreshAvailability() {
        Task {
            await backend.refreshAvailability()
            syncOfflineArtworkHosts()
            bump()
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

    /// Compact quality string for source selector pills & menus ("4K DV", "1080p", etc.).
    func versionQuality(_ version: MediaVersion) -> String {
        let f = version.file
        var parts = [ResolutionClass(width: f.width, height: f.height).displayName]
        if let h = f.hdrType, h != .sdr { parts.append(h.displayName) }
        return parts.joined(separator: " ")
    }

    /// Text for the Play capsule when nothing can play right now.
    func offlineReason(_ versions: [MediaVersion]) -> String? {
        guard !versions.contains(where: \.isPlayable), let v = versions.first(where: { !$0.file.isMissing }) else { return nil }
        return "来源离线：\(sourceLabel(for: v))"
    }

    // MARK: Sources

    func reloadSources() async {
        sources = await backend.registry.configurations
        syncOfflineArtworkHosts()
    }

    private var reorderTask: Task<Void, Never>?

    private func enqueueReorder(_ operation: @escaping @MainActor () async throws -> Void) async {
        let previous = reorderTask
        let next = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            do {
                try await operation()
                await self.reloadSources()
                await self.resolveScope()
            } catch {
                self.lastError = "调整来源顺序失败：" + Self.describe(error)
            }
        }
        reorderTask = next
        await next.value
    }

    /// Reorders saved sources (index 0 = highest priority) and refreshes scope/version priority.
    func moveSources(fromOffsets: IndexSet, toOffset: Int) async {
        await enqueueReorder { [backend] in
            try await backend.registry.move(fromOffsets: fromOffsets, toOffset: toOffset)
        }
    }

    func moveSource(_ id: UUID, delta: Int) async {
        await enqueueReorder { [backend] in
            try await backend.registry.move(id: id, delta: delta)
        }
    }

    func pinSourceToTop(_ id: UUID) async {
        await enqueueReorder { [backend] in
            try await backend.registry.pinToTop(id: id)
        }
    }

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
    func addSource(_ config: SourceConfiguration, password: String?, token: String?, libraryMode: Bool,
                   showInAll: Bool = true, autoScan: Bool = true, proxyPassword: String? = nil) async throws {
        var config = config
        // Servers: Library Mode. Shares: Infuse "Show in Library" (default on).
        // Direct Mode servers still sync lightly (titles/versions/posters, never video) so they appear in "全部".
        config.indexing = config.kind.isMediaServer ? SourceIndexingOptions(libraryMode: libraryMode, showInLibrary: showInAll) : SourceIndexingOptions(showInLibrary: libraryMode)
        try await backend.addSource(config, password: password, token: token, proxyPassword: proxyPassword)
        // Verify like Infuse's "Add" (connects first); a failed share is not kept.
        do { try await backend.registry.source(id: config.id).testConnection() }
        catch { try? await backend.removeSource(connectionID: config.id); await reloadSources(); throw error }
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

    func updateSourceProxy(_ id: UUID, proxy: MediaSources.ProxyConfiguration?, password: String?) async throws {
        guard editingSourceProxy == nil else { throw FormError("正在保存来源代理") }
        guard player == nil else { throw FormError("请先关闭资料库播放器，再更改来源代理") }
        editingSourceProxy = id
        defer { editingSourceProxy = nil }
        guard preparingSourceDownloads[id, default: 0] == 0,
              try await !downloads.hasUnfinishedDownloads(from: id) else {
            throw FormError("请先完成或取消此来源的下载，再更改来源代理")
        }
        await ArtworkLoader.shared.cancelRouteReads()
        try await backend.setSourceProxy(connectionID: id, proxy: proxy, password: password)
        await reloadSources()
        bump()
    }

    func setLibraryMode(_ id: UUID, _ on: Bool) async {
        guard var options = source(id)?.indexing ?? SourceIndexingOptions() as SourceIndexingOptions? else { return }
        if source(id)?.kind.isMediaServer == true { options.libraryMode = on } else { options.showInLibrary = on }
        do { try await backend.setIndexing(connectionID: id, options: options) } catch { lastError = "\(error)" }
        await reloadSources()
        await resolveScope()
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

    func exportNFO(_ ref: MediaItemRef) {
        Task {
            do {
                let url = try await store.exportNFO(for: ref)
                noticeMessage = "已写入资料文件：\(url.path)"
            } catch {
                lastError = AppModel.describe(error)
            }
        }
    }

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
        let owner = activeProfileID
        Task {
            do { try await store.setWatched(ref, watched: watched, profileID: owner) } catch { lastError = "\(error)" }
            if watched, case .episode(let episodeID) = ref {
                _ = try? await backend.smartDownloads?.evaluateAfterPlayback(episodeID: episodeID, isWatched: true, profileID: owner)
                downloadItems = await downloads.items
            }
            bump()
        }
    }

    func setFavorite(_ ref: MediaItemRef, _ on: Bool) {
        let owner = activeProfileID
        Task { try? await store.setFavorite(ref, on, profileID: owner); bump() }
    }

    func setWatchlisted(_ ref: MediaItemRef, _ on: Bool) {
        let owner = activeProfileID
        if on { watchlistRefs.insert(ref) } else { watchlistRefs.remove(ref) }
        Task { try? await store.setWatchlisted(ref, on, profileID: owner); bump() }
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
    func play(_ ref: MediaItemRef, fileID: Int64? = nil, preferredSourceID: Int64? = nil,
              startOverride: Double? = nil, queue: [QueueItem] = []) {
        var start = startOverride
        if start == nil, prefs.resumeMode == .restart { start = 0 }
        openPlayer(.library(ref, fileID: fileID, preferredSourceID: preferredSourceID), start: start, queue: queue)
    }

    func isPlayable(_ entry: PlaylistEntry) -> Bool {
        (entry.isAvailable && !entry.isOffline) || hasOfflineCopy(for: entry.ref)
    }

    /// Plays a playlist in its own order: skips missing / offline entries and queues the rest
    /// behind the chosen starting point. `shuffled` ignores `from` and plays a shuffled copy.
    func playPlaylist(_ entries: [PlaylistEntry], from entry: PlaylistEntry? = nil,
                      shuffled: Bool = false, startOverride: Double? = nil) {
        var list = entries.filter { isPlayable($0) }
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
        let safeQueue = queue.map { item in
            if case .server(let id, let target) = item { return QueueItem.server(id, serverItemForProfile(target)) }
            return item
        }
        openPlayer(.server(connection, serverItemForProfile(item)), start: startOverride, queue: safeQueue)
    }

    var usesServerWatchState: Bool { activeProfileID == LibraryProfile.defaultID }

    func serverItemForProfile(_ item: ServerItem) -> ServerItem {
        guard !usesServerWatchState else { return item }
        var clean = item
        clean.isPlayed = false
        clean.playbackPosition = 0
        clean.playCount = 0
        clean.lastPlayedAt = nil
        clean.unplayedCount = nil
        return clean
    }

    func markServerPlayed(_ item: ServerItem, connectionID: UUID) async {
        guard usesServerWatchState, !changingProfile else { return }
        try? await backend.server(connectionID: connectionID).setPlayed(!item.isPlayed, itemID: item.id)
        bump()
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

    func playURL(_ url: URL, start: Double = 0, subtitle: URL? = nil) {
        openPlayer(.url(url, subtitle: subtitle), start: start, queue: [])
    }

    func playDownload(_ item: DownloadItem, startOverride: Double? = nil, queue: [QueueItem] = []) {
        var start = startOverride
        if start == nil, prefs.resumeMode == .restart { start = 0 }
        openPlayer(.download(item), start: start, queue: queue)
    }

    func playPluginEntry(_ entry: PluginExtensionHandle.Entry, source: PluginExtensionHandle) {
        openPlayer(.plugin(source, entry), start: 0, queue: [])
    }

    private func openPlayer(_ item: QueueItem, start: Double?, queue: [QueueItem]) {
        guard editingSourceProxy == nil else {
            lastError = "来源代理正在保存，请稍后播放"
            return
        }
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
    /// Stores the source preference on each queued item rather than pre-locking a `fileID`, so playback
    /// dynamically resolves a playable copy at transition time (and falls back seamlessly if that source goes offline).
    func followingEpisodes(after episodeID: Int64, preferredSourceID: Int64? = nil) async -> [QueueItem] {
        guard let all = try? await allEpisodes(ofEpisode: episodeID) else { return [] }
        guard let idx = all.firstIndex(where: { $0.id == episodeID }) else { return [] }
        return all[(idx + 1)...].filter { ($0.isAvailable && !$0.isOffline) || isDownloaded(episodeID: $0.id) }.map { ep in
            .library(.episode(ep.id), fileID: nil, preferredSourceID: preferredSourceID)
        }
    }

    func allEpisodes(ofEpisode episodeID: Int64) async throws -> [EpisodeListItem] {
        guard let ep = try await store.database.reader.read({ try Episode.fetchOne($0, key: episodeID) }) else { return [] }
        let scope = resolvedScope
        var result: [EpisodeListItem] = []
        for season in try await store.seasons(seriesID: ep.seriesID) {
            result += try await store.episodes(seriesID: ep.seriesID, season: season.season.seasonNumber,
                                               prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
        }
        return result
    }

    /// First unwatched (or in-progress) episode of a series — Infuse 的“播放”按钮行为。
    func nextEpisodeToPlay(seriesID: Int64) async -> EpisodeListItem? {
        guard let seasons = try? await store.seasons(seriesID: seriesID) else { return nil }
        let scope = resolvedScope
        var first: EpisodeListItem?
        for s in seasons.sorted(by: { ($0.season.seasonNumber == 0 ? 999 : $0.season.seasonNumber) < ($1.season.seasonNumber == 0 ? 999 : $1.season.seasonNumber) }) {
            for e in (try? await store.episodes(seriesID: seriesID, season: s.season.seasonNumber,
                                                prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)) ?? []
            where (e.isAvailable && !e.isOffline) || isDownloaded(episodeID: e.id) {
                if first == nil { first = e }
                if !e.isWatched { return e }
            }
        }
        return first
    }

    // MARK: Downloads

    func offlineDownload(for ref: DownloadOrigin.LibraryRef, fileID: Int64? = nil) -> DownloadItem? {
        downloadItems.last { item in
            guard item.state == .completed, item.libraryRef == ref, let url = item.localURL else { return false }
            if let fileID, item.sourceFileID != fileID { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
    }

    func activeDownload(for ref: DownloadOrigin.LibraryRef, fileID: Int64? = nil) -> DownloadItem? {
        downloadItems.last { item in
            guard !item.state.isFinished, item.libraryRef == ref else { return false }
            if let fileID, item.sourceFileID != fileID { return false }
            return true
        }
    }

    func hasOfflineCopy(for ref: MediaItemRef) -> Bool {
        switch ref {
        case .movie(let id): isDownloaded(movieID: id)
        case .episode(let id): isDownloaded(episodeID: id)
        case .series: false
        }
    }

    func isDownloaded(movieID: Int64, fileID: Int64? = nil) -> Bool {
        offlineDownload(for: .movie(movieID), fileID: fileID) != nil
    }
    func isDownloaded(episodeID: Int64, fileID: Int64? = nil) -> Bool {
        offlineDownload(for: .episode(episodeID), fileID: fileID) != nil
    }

    func isDownloaded(serverItemID: String, connectionID: UUID) -> Bool {
        let prefix = "\(connectionID.uuidString)|\(serverItemID)|"
        return downloadItems.contains { item in
            guard item.state == .completed, let key = item.serverItemKey, let url = item.localURL else { return false }
            return key.hasPrefix(prefix) && FileManager.default.fileExists(atPath: url.path)
        }
    }

    func download(_ connection: UUID, _ entry: SourceEntry) {
        let backend = backend
        enqueueDownload(connection) {
            try await backend.prepareFileDownload(connectionID: connection, entry: entry)
        }
    }

    func downloadServer(_ connection: UUID, _ item: ServerItem, versionID: String? = nil) {
        let backend = backend
        enqueueDownload(connection) {
            try await backend.prepareServerDownload(connectionID: connection, itemID: item.id, versionID: versionID)
        }
    }

    func downloadMovie(movieID: Int64, fileID: Int64? = nil) {
        downloadLibraryItem(.movie(movieID), downloadRef: .movie(movieID), fileID: fileID)
    }

    func downloadEpisode(episodeID: Int64, fileID: Int64? = nil) {
        downloadLibraryItem(.episode(episodeID), downloadRef: .episode(episodeID), fileID: fileID)
    }

    private func downloadLibraryItem(_ ref: MediaItemRef, downloadRef: DownloadOrigin.LibraryRef, fileID: Int64?) {
        let backend = backend
        let store = store
        let prefer = resolvedScope.preferredSourceIDs
        let priority = resolvedScope.sourcePriority
        let isServerSource = { (cid: UUID) -> Bool in
            self.sources.first(where: { $0.id == cid })?.kind.isMediaServer ?? false
        }
        Task {
            do {
                let versions = try await store.versions(of: ref, prefer: prefer, sourcePriority: priority)
                let candidate: MediaVersion? = if let fileID {
                    versions.first { $0.file.id == fileID && $0.isPlayable && $0.sourceKind != .local }
                } else {
                    versions.first { $0.isPlayable && $0.sourceKind != .local }
                }
                guard let version = candidate, let fid = version.file.id else {
                    lastError = "没有可供离线下载的非本地版本"
                    return
                }
                let prepared: PreparedSourceDownload
                if let url = URL(string: version.file.url),
                   url.scheme == "freefuse",
                   let host = url.host,
                   let connectionID = UUID(uuidString: host),
                   (isServerSource(connectionID) || [.emby, .jellyfin, .plex].contains(version.sourceKind)) {
                    let rawPath = version.file.path
                    let itemID: String
                    let versionID: String?
                    if let slash = rawPath.lastIndex(of: "/") {
                        itemID = String(rawPath[..<slash])
                        let v = String(rawPath[rawPath.index(after: slash)...])
                        versionID = v.isEmpty ? nil : v
                    } else {
                        itemID = rawPath
                        versionID = nil
                    }
                    let p = try await backend.prepareServerDownload(
                        connectionID: connectionID,
                        itemID: itemID,
                        versionID: versionID,
                        libraryRef: downloadRef
                    )
                    prepared = PreparedSourceDownload(playable: p.playable, origin: p.origin, sourceFileID: fid)
                } else if let url = URL(string: version.file.url),
                          url.scheme == "freefuse",
                          let host = url.host,
                          let connectionID = UUID(uuidString: host) {
                    let entry = SourceEntry(
                        name: version.file.fileName,
                        isDirectory: false,
                        size: version.file.size,
                        modified: version.file.modifiedAt,
                        path: SourcePath.normalize(url.path)
                    )
                    let p = try await backend.prepareFileDownload(connectionID: connectionID, entry: entry, libraryRef: downloadRef)
                    prepared = PreparedSourceDownload(playable: p.playable, origin: p.origin, sourceFileID: fid)
                } else {
                    lastError = "无法解析离线下载来源"
                    return
                }
                let (_, inserted) = await downloads.enqueueIfNew(
                    prepared.playable,
                    fileName: prepared.origin.entry.name,
                    origin: prepared.origin,
                    libraryRef: downloadRef,
                    sourceFileID: prepared.sourceFileID
                )
                downloadItems = await downloads.items
                noticeMessage = inserted
                    ? "已加入下载队列：\(prepared.origin.entry.name)"
                    : "该版本已在下载队列或已离线完成：\(prepared.origin.entry.name)"
            } catch {
                lastError = "无法下载：\(Self.describe(error))"
            }
        }
    }

    private func enqueuePreparedDownloads(_ list: [PreparedSourceDownload]) async -> (added: Int, skippedDuplicates: Int) {
        var added = 0
        var skipped = 0
        for item in list {
            let (_, inserted) = await downloads.enqueueIfNew(
                item.playable,
                fileName: item.origin.entry.name,
                origin: item.origin,
                libraryRef: item.origin.libraryRef,
                sourceFileID: item.sourceFileID
            )
            if inserted { added += 1 } else { skipped += 1 }
        }
        return (added, skipped)
    }

    func downloadSeason(seriesID: Int64, season: Int) {
        let backend = backend
        let downloads = downloads
        Task {
            do {
                let list = try await backend.prepareSeasonDownloads(seriesID: seriesID, season: season, downloads: downloads)
                guard !list.isEmpty else {
                    noticeMessage = "本季所有非本地剧集均已下载或暂无可下载副本"
                    return
                }
                let counts = await enqueuePreparedDownloads(list)
                downloadItems = await downloads.items
                if counts.added == 0 {
                    noticeMessage = "本季所有非本地剧集均已在下载队列或已离线完成"
                } else if counts.skippedDuplicates > 0 {
                    noticeMessage = "已添加 \(counts.added) 集到下载队列（已跳过 \(counts.skippedDuplicates) 个重复任务）"
                } else {
                    noticeMessage = "已添加 \(counts.added) 集到下载队列"
                }
            } catch {
                lastError = "整季下载失败：\(Self.describe(error))"
            }
        }
    }

    func downloadServerSeason(connectionID: UUID, showID: String, seasonID: String?) {
        let backend = backend
        let downloads = downloads
        Task {
            do {
                let list = try await backend.prepareServerSeasonDownloads(
                    connectionID: connectionID,
                    showID: showID,
                    seasonID: seasonID,
                    downloads: downloads
                )
                guard !list.isEmpty else {
                    noticeMessage = "本季剧集均已下载或暂无可下载副本"
                    return
                }
                let counts = await enqueuePreparedDownloads(list)
                downloadItems = await downloads.items
                if counts.added == 0 {
                    noticeMessage = "本季剧集均已在下载队列或已离线完成"
                } else if counts.skippedDuplicates > 0 {
                    noticeMessage = "已添加 \(counts.added) 集到下载队列（已跳过 \(counts.skippedDuplicates) 个重复任务）"
                } else {
                    noticeMessage = "已添加 \(counts.added) 集到下载队列"
                }
            } catch {
                lastError = "整季下载失败：\(Self.describe(error))"
            }
        }
    }

    func downloadFolder(connectionID: UUID, path: String) {
        let backend = backend
        let downloads = downloads
        Task {
            do {
                let report = try await backend.prepareFolderDownloadsReport(connectionID: connectionID, path: path, downloads: downloads)
                var truncationNotes: [String] = []
                if report.truncatedByLimit { truncationNotes.append("已达单次最多 200 个视频上限") }
                if report.truncatedByDepth { truncationNotes.append("已达最大目录深度（6 层）上限") }
                let counts = await enqueuePreparedDownloads(report.items)
                downloadItems = await downloads.items
                let totalSkipped = report.skippedExistingCount + counts.skippedDuplicates
                var detailNotes: [String] = []
                if totalSkipped > 0 { detailNotes.append("已跳过 \(totalSkipped) 个已有/重复任务") }
                detailNotes.append(contentsOf: truncationNotes)
                if !truncationNotes.isEmpty {
                    detailNotes.append("共扫描 \(report.discoveredVideoCount) 个候选视频")
                }
                let detailSuffix = detailNotes.isEmpty ? "" : "（\(detailNotes.joined(separator: "，"))）"
                if counts.added == 0 {
                    noticeMessage = (totalSkipped > 0 || !truncationNotes.isEmpty)
                        ? "文件夹内没有新加入的下载任务\(detailSuffix)"
                        : "该文件夹内没有新的可下载视频"
                } else {
                    noticeMessage = "已添加 \(counts.added) 个视频到下载队列\(detailSuffix)"
                }
            } catch {
                lastError = "文件夹下载失败：\(Self.describe(error))"
            }
        }
    }

    func setDownloadDirectory(_ url: URL, moveCompletedFiles: Bool, resetPreferenceToDefault: Bool = false) async throws {
        try await downloads.setDirectory(url, moveCompletedFiles: moveCompletedFiles)
        await backend.cacheGovernance.setDownloadsDirectory(url)
        prefs.downloadDirectoryPath = resetPreferenceToDefault ? nil : url.path
        downloadItems = await downloads.items
    }

    private func enqueueDownload(_ connection: UUID, prepare: @escaping @Sendable () async throws -> PreparedSourceDownload) {
        guard editingSourceProxy != connection else {
            lastError = "来源代理正在保存，请稍后下载"
            return
        }
        preparingSourceDownloads[connection, default: 0] += 1
        Task {
            defer {
                if let count = preparingSourceDownloads[connection], count > 1 {
                    preparingSourceDownloads[connection] = count - 1
                } else {
                    preparingSourceDownloads[connection] = nil
                }
            }
            do {
                let download = try await prepare()
                let (_, inserted) = await downloads.enqueueIfNew(
                    download.playable,
                    fileName: download.origin.entry.name,
                    origin: download.origin,
                    libraryRef: download.origin.libraryRef,
                    sourceFileID: download.sourceFileID
                )
                downloadItems = await downloads.items
                if !inserted {
                    noticeMessage = "已在下载队列或已离线完成：\(download.origin.entry.name)"
                }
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
