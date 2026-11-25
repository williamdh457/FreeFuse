import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

/// Infuse 主页: hero banner + Continue Watching / Up Next + recently added + picks + favorites + Direct Mode servers.
struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var continueItems: [ContinueWatchingItem] = []
    @State private var recentMovies: [MovieListItem] = []
    @State private var recentSeries: [SeriesListItem] = []
    @State private var unwatched: [MovieListItem] = []
    @State private var picks: [MediaLibrary.LibraryItem] = []
    @State private var favorites: [MediaLibrary.LibraryItem] = []
    @State private var watchlist: [MediaLibrary.LibraryItem] = []
    @State private var serverRows: [(SourceConfiguration, [ServerItem])] = []
    @State private var loaded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                ForEach(model.prefs.visibleHomeRows) { row in rowView(row) }
                if loaded && model.prefs.visibleHomeRows.isEmpty {
                    EmptyState(symbol: "rectangle.3.group", title: "主页行已全部隐藏",
                               message: "可以在“设置 › 通用 › 主页行”中重新开启要显示的内容。")
                } else if loaded && isEmpty {
                    EmptyState(symbol: "play.square.stack", title: "欢迎使用 FreeFuse",
                               message: "添加本地文件夹、SMB、WebDAV，或连接 Plex / Emby / Jellyfin，影片会自动整理成海报墙。")
                    HStack { Spacer(); Button("添加文件") { model.showAddShare = true }.buttonStyle(.borderedProminent).controlSize(.large); Spacer() }
                }
            }.padding(.top, 14).padding(.bottom, 30)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("主页")
        .navigationSubtitle(model.scopeTitle)
        .toolbar { ToolbarItem(placement: .primaryAction) { ScopeMenu() } }
        .task(id: model.refreshToken) { await load() }
    }

    private var isEmpty: Bool {
        continueItems.isEmpty && recentMovies.isEmpty && recentSeries.isEmpty && unwatched.isEmpty && picks.isEmpty && favorites.isEmpty && watchlist.isEmpty && serverRows.isEmpty
    }

    @ViewBuilder private func rowView(_ row: HomeRow) -> some View {
        switch row {
        case .continueWatching:
            if model.prefs.upNextList, !continueItems.isEmpty {
                // Infuse: the first row is untitled, with large landscape cards.
                Shelf(title: nil) {
                    ForEach(continueItems) { item in
                        ContinueCard(item: item, isFavorite: favorites.contains { $0.ref == item.ref }, width: 380) {
                            removeFromContinueWatching(item)
                        }
                    }
                }
            }
        case .recentMovies:
            if !recentMovies.isEmpty {
                Shelf(title: "最近添加的电影", action: { model.route = .recentlyAdded }) {
                    ForEach(recentMovies) { MovieTile(item: $0) }
                }
            }
        case .recentSeries:
            if !recentSeries.isEmpty {
                Shelf(title: "最近更新的剧集", action: { model.route = .tvShows }) {
                    ForEach(recentSeries) { SeriesTile(item: $0) }
                }
            }
        case .dailyPicks:
            if model.prefs.picksOfTheDay != .off, !picks.isEmpty {
                Shelf(title: "每日精选", action: { model.route = .picks }) {
                    ForEach(picks) { LibraryItemTile(item: $0) }
                }
            }
        case .unwatchedMovies:
            if !unwatched.isEmpty {
                Shelf(title: "未观看的电影", action: { model.route = .unwatched }) { ForEach(unwatched) { MovieTile(item: $0) } }
            }
        case .watchlist:
            if !watchlist.isEmpty {
                Shelf(title: "稍后观看", action: { model.route = .watchlist }) { ForEach(watchlist) { LibraryItemTile(item: $0) } }
            }
        case .favorites:
            if !favorites.isEmpty {
                Shelf(title: "收藏", action: { model.route = .favorites }) { ForEach(favorites) { LibraryItemTile(item: $0) } }
            }
        case .servers:
            if model.usesServerWatchState {
                ForEach(serverRows, id: \.0.id) { pair in
                    Shelf(title: "继续观看 · \(pair.0.displayName)", action: { model.route = .source(pair.0.id) }) {
                        ForEach(pair.1) { ServerItemCard(connectionID: pair.0.id, item: $0, landscape: true) }
                    }
                }
            }
        }
    }

    private func load() async {
        let store = model.store, scope = model.homeScope
        async let c = try? store.continueWatching(limit: 20, scope: scope)
        async let rm = try? store.recentlyAddedMovies(limit: 20, scope: scope)
        async let rs = try? store.recentlyAddedSeries(limit: 20, scope: scope)
        async let uw = try? store.unwatchedMovies(limit: 20, scope: scope)
        async let p = try? store.dailyPicks(count: 10, scope: scope)
        async let f = try? store.favorites(scope: scope)
        continueItems = await c ?? []
        recentMovies = await rm ?? []
        recentSeries = await rs ?? []
        unwatched = await uw ?? []
        let allPicks = await p ?? []
        picks = allPicks.filter {
            switch (model.prefs.picksOfTheDay, $0) {
            case (.movies, .series), (.shows, .movie): false
            default: true
            }
        }
        favorites = await f ?? []
        watchlist = (try? await store.watchlist(scope: scope)) ?? []
        loaded = true
        // Warm only the first 8 online Continue Watching cards into the 300 MB disk tier (< 1 MB total, 0 offline traffic).
        let warmSources: [ArtworkSource] = continueItems.filter { !$0.isOffline }.prefix(8).map { item in
            switch item.content {
            case .movie(let m): m.backdropURL != nil || m.backdropPath != nil ? m.backdropSource : m.posterSource
            case .episode(let e, _): e.stillSource
            }
        }
        if !warmSources.isEmpty {
            ArtworkLoader.shared.prefetch(warmSources, decodeFirst: 8, maxPixel: 768, maxDiskWarm: 8)
        }
        // Browse-only servers (not shown in "全部") contribute their own Continue Watching; synced ones are already
        // merged into the unified row above.
        var rows: [(SourceConfiguration, [ServerItem])] = []
        for s in model.sources where model.usesServerWatchState && s.kind.isMediaServer && !s.includedInLibrary && model.scopeIncludes(s.id) && model.availability[s.id]?.isOffline != true {
            if let server = try? await model.backend.server(connectionID: s.id),
               let items = try? await server.continueWatching(limit: 20), !items.isEmpty { rows.append((s, items)) }
        }
        serverRows = rows
    }

    private func removeFromContinueWatching(_ item: ContinueWatchingItem) {
        let owner = model.activeProfileID
        let previous = continueItems
        continueItems.removeAll { $0.id == item.id }
        Task {
            do {
                try await model.store.removeFromContinueWatching(item.ref, profileID: owner)
                model.bump()
            } catch {
                if owner == model.activeProfileID { continueItems = previous }
                model.lastError = "从继续观看移除失败：" + AppModel.describe(error)
            }
        }
    }
}

struct ContinueCard: View {
    let item: ContinueWatchingItem
    var isFavorite: Bool = false
    var width: CGFloat = Theme.landscapeWidth
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel

    var body: some View {
        let effectiveOffline = item.isOffline && !model.hasOfflineCopy(for: item.ref)
        Group {
            switch item.content {
            case .movie(let m):
                LandscapeCard(source: m.backdropSource, fallbacks: [m.posterSource], title: m.title,
                              subtitle: remaining, progress: item.playback?.progress, badge: item.isUpNext ? "下一部" : nil, offline: effectiveOffline, width: width,
                              onPlay: { model.play(item.ref) }, onInfo: { model.path.append(.movie(m.id ?? -1)) })
            case .episode(let e, let s):
                LandscapeCard(source: e.stillSource, fallbacks: [s.backdropSource, s.posterSource], title: s.title, subtitle: "S\(e.seasonNumber) • E\(e.episodeNumber)" + (e.title.map { " - \($0)" } ?? ""),
                              progress: item.isUpNext ? nil : item.playback?.progress,
                              blur: model.prefs.hideSpoilers && item.isUpNext, badge: item.isUpNext ? "下一集" : nil, offline: effectiveOffline, width: width,
                              onPlay: { Task { if let eid = e.id { let q = await model.followingEpisodes(after: eid); model.play(item.ref, queue: q) } else { model.play(item.ref) } } },
                              onInfo: { model.path.append(.series(s.id ?? -1)) })
            }
        }
        .contextMenu {
            switch item.content {
            case .movie(let m): Button("前往电影") { model.path.append(.movie(m.id ?? -1)) }
            case .episode(_, let s): Button("前往剧集") { model.path.append(.series(s.id ?? -1)) }
            }
            LibraryItemMenu(ref: item.ref, watched: item.playback?.isWatched ?? false, isFavorite: isFavorite, canManageFile: !item.isOffline, isOffline: effectiveOffline, onRemoveFromContinueWatching: onRemoveFromContinueWatching)
        }
    }

    private var remaining: String? {
        guard let p = item.playback, let d = p.duration, d > 0 else { return nil }
        return "剩余 \(formatTime(max(0, d - p.position)))"
    }
}

struct MovieTile: View {
    let item: MovieListItem
    var onRemoveFromCollection: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel
    var body: some View {
        let effectiveOffline = item.isOffline && !model.isDownloaded(movieID: item.id)
        Button { model.path.append(.movie(item.id)) } label: {
            PosterCard(source: item.movie.posterSource, title: item.movie.title,
                       subtitle: item.movie.year.map(String.init),
                       watched: item.isWatched, progress: item.playback?.progress, offline: effectiveOffline)
        }
        .buttonStyle(.plain)
        .contextMenu { LibraryItemMenu(ref: .movie(item.id), watched: item.isWatched, isFavorite: item.isFavorite, canManageFile: !item.isOffline, isOffline: effectiveOffline, onRemoveFromCollection: onRemoveFromCollection, onMoveUp: onMoveUp, onMoveDown: onMoveDown) }
    }
}

struct SeriesTile: View {
    let item: SeriesListItem
    var onRemoveFromCollection: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel
    var body: some View {
        Button { model.path.append(.series(item.id)) } label: {
            PosterCard(source: item.series.posterSource, title: item.series.title,
                       subtitle: "\(item.episodeCount) 集", watched: item.isWatched,
                       unwatchedCount: item.unwatchedEpisodeCount, offline: item.isOffline)
        }
        .buttonStyle(.plain)
        .contextMenu { LibraryItemMenu(ref: .series(item.id), watched: item.isWatched, isFavorite: item.isFavorite, canManageFile: false, isOffline: item.isOffline, onRemoveFromCollection: onRemoveFromCollection, onMoveUp: onMoveUp, onMoveDown: onMoveDown) }
    }
}

struct LibraryItemTile: View {
    let item: MediaLibrary.LibraryItem
    var onRemoveFromCollection: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    var body: some View {
        switch item {
        case .movie(let m): MovieTile(item: m, onRemoveFromCollection: onRemoveFromCollection, onMoveUp: onMoveUp, onMoveDown: onMoveDown)
        case .series(let s): SeriesTile(item: s, onRemoveFromCollection: onRemoveFromCollection, onMoveUp: onMoveUp, onMoveDown: onMoveDown)
        }
    }
}
