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
    @State private var picksSeedOffset = 0
    @State private var loaded = false
    @State private var viewportSize: CGSize = .zero

    var body: some View {
        let slides = heroSlides
        let showsHero = model.prefs.showHomeHero && !slides.isEmpty
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if showsHero {
                    HomeHeroBanner(slides: slides, viewportSize: viewportSize)
                        .padding(.horizontal, Theme.pagePadding)
                        .padding(.top, 8)
                }
                VStack(alignment: .leading, spacing: 32) {
                    ForEach(model.prefs.visibleHomeRows) { row in rowView(row) }
                    if loaded && model.prefs.visibleHomeRows.isEmpty && !showsHero {
                        EmptyState(symbol: "rectangle.3.group", title: "主页行已全部隐藏",
                                   message: "可以在“设置 › 通用 › 主页”中重新开启要显示的内容。")
                    } else if loaded && isEmpty {
                        EmptyState(symbol: "play.square.stack", title: "欢迎使用 FreeFuse",
                                   message: "添加本地文件夹、SMB、WebDAV，或连接 Plex / Emby / Jellyfin，影片会自动整理成海报墙。")
                        HStack { Spacer(); Button("添加文件") { model.showAddShare = true }.buttonStyle(.borderedProminent).controlSize(.large); Spacer() }
                    }
                }
                .padding(.top, showsHero ? 0 : 16)
                .padding(.bottom, 34)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { viewportSize = $0 }
        .hideTopScrollEdgeEffect()
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("主页")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !model.sources.isEmpty {
                    Button { model.scanAll() } label: {
                        if !model.scanning.isEmpty {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("扫描变更", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(!model.scanning.isEmpty)
                    .help("扫描所有已启用来源的新增或变更影片 (⌘R)")
                }
                PosterViewOptionsMenu(includeHomeOptions: true)
                ScopeMenu()
            }
        }
        .task(id: "\(model.refreshToken)-\(model.prefs.picksOfTheDay.rawValue)-\(model.prefs.picksExcludeWatched)") { await load() }
    }

    private var heroSlides: [HomeHeroSlide] {
        var result: [HomeHeroSlide] = []
        var seen = Set<String>()
        func append(_ slide: HomeHeroSlide) {
            guard result.count < 6, seen.insert(slide.id).inserted else { return }
            result.append(slide)
        }
        for item in picks where !item.isOffline {
            switch item {
            case .movie(let m) where m.movie.heroBackdrop != nil:
                append(HomeHeroSlide(content: .movie(m)))
            case .series(let s) where s.series.heroBackdrop != nil:
                append(HomeHeroSlide(content: .series(s)))
            default: break
            }
        }
        for m in recentMovies where !m.isOffline && m.movie.heroBackdrop != nil {
            append(HomeHeroSlide(content: .movie(m)))
        }
        for s in recentSeries where !s.isOffline && s.series.heroBackdrop != nil {
            append(HomeHeroSlide(content: .series(s)))
        }
        return result
    }

    private var isEmpty: Bool {
        continueItems.isEmpty && recentMovies.isEmpty && recentSeries.isEmpty && unwatched.isEmpty && picks.isEmpty && favorites.isEmpty && watchlist.isEmpty && serverRows.isEmpty
    }

    @ViewBuilder private func rowView(_ row: HomeRow) -> some View {
        switch row {
        case .continueWatching:
            if model.prefs.upNextList, !continueItems.isEmpty {
                // Infuse: when Hero is off, the first row is untitled with large landscape cards;
                // when Hero is on, give it a clear section header so the hierarchy reads naturally.
                Shelf(title: model.prefs.showHomeHero && !heroSlides.isEmpty ? "继续观看" : nil) {
                    ForEach(continueItems) { item in
                        ContinueCard(item: item, isFavorite: favorites.contains { $0.ref == item.ref }, width: 356) {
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
                Shelf(title: "每日精选", action: { model.route = .picks }, onRefresh: { refreshPicks() }) {
                    if model.prefs.dailyPicksStyle == .landscape {
                        ForEach(picks) { FeaturedPickCard(item: $0) }
                    } else {
                        ForEach(picks) { LibraryItemTile(item: $0) }
                    }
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
        async let p = model.prefs.picksOfTheDay == .off
            ? nil
            : (try? store.dailyPicks(count: 20, scope: scope, kind: model.prefs.picksOfTheDay.queryKind,
                                     excludeWatched: model.prefs.picksExcludeWatched, seedOffset: picksSeedOffset))
        async let f = try? store.favorites(scope: scope)
        continueItems = await c ?? []
        recentMovies = await rm ?? []
        recentSeries = await rs ?? []
        unwatched = await uw ?? []
        picks = await p ?? []
        favorites = await f ?? []
        watchlist = (try? await store.watchlist(scope: scope)) ?? []
        loaded = true
        // Warm Hero slides + first 8 online Continue Watching cards into the disk tier (< 1.5 MB total, 0 offline traffic).
        let heroWarm = heroSlides.prefix(3).map(\.backdrop)
        let warmSources: [ArtworkSource] = heroWarm + continueItems.filter { !$0.isOffline }.prefix(8).map { item in
            switch item.content {
            case .movie(let m): m.backdropURL != nil || m.backdropPath != nil ? m.backdropSource : m.posterSource
            case .episode(let e, _): e.stillSource
            }
        }
        if !warmSources.isEmpty {
            ArtworkLoader.shared.prefetch(warmSources, decodeFirst: 8, maxPixel: 1280, maxDiskWarm: 11)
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

    private func refreshPicks() {
        guard model.prefs.picksOfTheDay != .off else { return }
        picksSeedOffset += 1
        let offset = picksSeedOffset
        let scope = model.homeScope
        let kind = model.prefs.picksOfTheDay.queryKind
        let excludeWatched = model.prefs.picksExcludeWatched
        Task {
            let next = (try? await model.store.dailyPicks(count: 20, scope: scope, kind: kind, excludeWatched: excludeWatched, seedOffset: offset)) ?? []
            withAnimation(.easeInOut(duration: 0.2)) { picks = next }
        }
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
                       watched: item.isWatched, progress: item.playback?.progress,
                       rating: item.movie.rating,
                       specBadge: primarySpecBadge(resolution: item.resolution, hdrType: item.hdrType),
                       offline: effectiveOffline,
                       onQuickPlay: effectiveOffline ? nil : { model.play(.movie(item.id)) })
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
                       unwatchedCount: item.unwatchedEpisodeCount,
                       rating: item.series.rating,
                       offline: item.isOffline,
                       onQuickPlay: item.isOffline ? nil : {
                           Task {
                               if let next = await model.nextEpisodeToPlay(seriesID: item.id) {
                                   let queue = await model.followingEpisodes(after: next.id)
                                   model.play(.episode(next.id), queue: queue)
                               } else {
                                   model.path.append(.series(item.id))
                               }
                           }
                       })
        }
        .buttonStyle(.plain)
        .contextMenu { LibraryItemMenu(ref: .series(item.id), watched: item.isWatched, isFavorite: item.isFavorite, canManageFile: false, isOffline: item.isOffline, onRemoveFromCollection: onRemoveFromCollection, onMoveUp: onMoveUp, onMoveDown: onMoveDown) }
    }
}

/// 16:9 backdrop spotlight card used in "每日精选" when `dailyPicksStyle == .landscape` to break vertical-poster monotony.
struct FeaturedPickCard: View {
    let item: MediaLibrary.LibraryItem
    @EnvironmentObject var model: AppModel

    var body: some View {
        switch item {
        case .movie(let m):
            let effectiveOffline = m.isOffline && !model.isDownloaded(movieID: m.id)
            let subtitle = [m.movie.year.map(String.init), formatRuntime(minutes: m.movie.runtime)].compactMap { $0 }.joined(separator: " · ")
            LandscapeCard(
                source: m.movie.backdropSource,
                fallbacks: [m.movie.posterSource],
                title: m.movie.title,
                subtitle: subtitle.isEmpty ? nil : subtitle,
                progress: m.playback?.progress,
                rating: m.movie.rating,
                specBadge: primarySpecBadge(resolution: m.resolution, hdrType: m.hdrType),
                offline: effectiveOffline,
                width: 316,
                onPlay: { model.play(.movie(m.id)) },
                onInfo: { model.path.append(.movie(m.id)) }
            )
            .contextMenu { LibraryItemMenu(ref: .movie(m.id), watched: m.isWatched, isFavorite: m.isFavorite, canManageFile: !m.isOffline, isOffline: effectiveOffline) }
        case .series(let s):
            let subtitle = [s.series.year.map(String.init), "\(s.episodeCount) 集"].compactMap { $0 }.joined(separator: " · ")
            LandscapeCard(
                source: s.series.backdropSource,
                fallbacks: [s.series.posterSource],
                title: s.series.title,
                subtitle: subtitle,
                rating: s.series.rating,
                offline: s.isOffline,
                width: 316,
                onPlay: {
                    Task {
                        if let next = await model.nextEpisodeToPlay(seriesID: s.id) {
                            let queue = await model.followingEpisodes(after: next.id)
                            model.play(.episode(next.id), queue: queue)
                        } else {
                            model.path.append(.series(s.id))
                        }
                    }
                },
                onInfo: { model.path.append(.series(s.id)) }
            )
            .contextMenu { LibraryItemMenu(ref: .series(s.id), watched: s.isWatched, isFavorite: s.isFavorite, canManageFile: false, isOffline: s.isOffline) }
        }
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
