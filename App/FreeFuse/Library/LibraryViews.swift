import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI
import UniformTypeIdentifiers

/// Quick toolbar menu to customize poster wall density, badges, titles, and (on Home) spotlight banner.
struct PosterViewOptionsMenu: View {
    var includeHomeOptions = false
    @EnvironmentObject var model: AppModel

    var body: some View {
        Menu {
            Picker("海报尺寸", selection: $model.prefs.posterSize) {
                ForEach(PosterSize.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Picker("评分与画质角标", selection: $model.prefs.posterBadges) {
                ForEach(PosterBadgeStyle.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Divider()
            Toggle("海报下方显示标题", isOn: $model.prefs.showPosterTitles)
            Toggle("悬停快捷播放按钮", isOn: $model.prefs.showPosterQuickPlay)
            if includeHomeOptions {
                Divider()
                Toggle("顶部精选横幅（Hero）", isOn: $model.prefs.showHomeHero)
                if model.prefs.showHomeHero {
                    Toggle("横幅自动轮播", isOn: $model.prefs.homeHeroAutoRotate)
                }
                Picker("每日精选样式", selection: $model.prefs.dailyPicksStyle) {
                    ForEach(DailyPicksStyle.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
        } label: {
            Label("视图选项", systemImage: "square.grid.2x2")
        }
        .help("自定义海报墙外观")
    }
}

enum MoviePreset: Hashable { case all, unwatched, topRated, genre(String) }

/// Movie poster wall with sort + filter (Infuse: 分类、筛选、排序)。
struct MoviesView: View {
    let title: String
    let preset: MoviePreset
    @EnvironmentObject var model: AppModel
    @State private var items: [MovieListItem] = []
    @State private var tiles: [MovieWallTile] = []
    @State private var genres: [String] = []
    @State private var filter = MovieFilter()
    @State private var sort: LibrarySortOrder?
    @State private var ascending = true
    @State private var loaded = false

    var body: some View {
        ScrollView {
            if loaded && tiles.isEmpty {
                if filter != MovieFilter() || model.hideOffline {
                    VStack(spacing: 12) {
                        EmptyState(symbol: "line.3.horizontal.decrease.circle", title: "无匹配结果", message: "当前筛选条件下没有符合的电影。")
                        Button("清除筛选") { filter = MovieFilter(); model.hideOffline = false }.buttonStyle(.borderedProminent)
                    }
                } else {
                    EmptyState(symbol: "film", title: "没有电影", message: "添加含电影的文件夹或服务器后会显示在这里。")
                }
            } else {
                PosterGrid(items: tiles) { tile in
                    switch tile {
                    case .movie(let item): MovieTile(item: item)
                    case .collection(let c, let count):
                        Button { if let id = c.id { model.path.append(.collection(id, c.name)) } } label: {
                            PosterCard(source: .remote(c.posterURL.flatMap(URL.init(string:))), title: c.name, subtitle: "\(count) 部电影")
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        .navigationTitle(title)
        .navigationSubtitle(loaded ? "\(items.count) 部电影" : "")
        .toolbar { toolbar }
        .scopeToolbar()
        .task(id: TaskKey(token: model.refreshToken, filter: filter, sort: sort ?? model.prefs.sortOrder, ascending: ascending)) { await load() }
    }

    struct TaskKey: Hashable { let token: Int; let filter: MovieFilter; let sort: LibrarySortOrder; let ascending: Bool }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            if preset != .topRated {
                Menu {
                    Picker("排序", selection: Binding(get: { sort ?? model.prefs.sortOrder }, set: { newSort in
                        sort = newSort
                        ascending = (newSort == .title)
                    })) {
                        ForEach(LibrarySortOrder.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Toggle("升序", isOn: $ascending)
                } label: { Label("排序", systemImage: "arrow.up.arrow.down") }
            }
            Menu {
                if model.prefs.smartGroups, preset.isGenre == false {
                    Picker("类型", selection: $filter.genre) {
                        Text("全部").tag(String?.none)
                        ForEach(genres, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                }
                if model.prefs.smartGroups {
                    Picker("年代", selection: $filter.decade) {
                        Text("全部").tag(Decade?.none)
                        ForEach(Decade.allCases, id: \.self) { Text($0.displayName).tag(Decade?.some($0)) }
                    }
                }
                Picker("评分", selection: $filter.rating) {
                    Text("全部").tag(RatingBand?.none)
                    ForEach(RatingBand.allCases, id: \.self) { Text($0.displayName).tag(RatingBand?.some($0)) }
                }
                Picker("分辨率", selection: $filter.resolution) {
                    Text("全部").tag(ResolutionClass?.none)
                    ForEach(ResolutionClass.allCases, id: \.self) { Text($0.displayName).tag(ResolutionClass?.some($0)) }
                }
                if preset != .unwatched {
                    Picker("观看状态", selection: $filter.watched) {
                        Text("全部").tag(WatchedFilter.all); Text("已观看").tag(WatchedFilter.watched); Text("未观看").tag(WatchedFilter.unwatched)
                    }
                }
                Divider()
                Toggle("隐藏离线影片", isOn: $model.hideOffline)
                Button("清除筛选") { filter = MovieFilter() }
            } label: { Label("筛选", systemImage: "line.3.horizontal.decrease.circle") }
            PosterViewOptionsMenu()
        }
    }

    private func load() async {
        var f = filter
        f.scope = model.resolvedScope
        switch preset {
        case .unwatched: f.watched = .unwatched
        case .genre(let g): f.genre = g
        default: break
        }
        let s: MovieSort = switch sort ?? model.prefs.sortOrder { case .title: .title; case .dateAdded: .dateAdded; case .releaseDate: .releaseDate }
        var list = (try? await model.store.movies(filter: f, sort: s, ascending: ascending)) ?? []
        if preset == .topRated { list = list.filter { ($0.movie.rating ?? 0) > 0 }.sorted { ($0.movie.rating ?? 0) > ($1.movie.rating ?? 0) } }
        list = onlineFirst(list, isOffline: \.isOffline)
        items = list
        tiles = await groupedTiles(list)
        ArtworkLoader.shared.prefetch(tiles.map(\.artworkSource))
        genres = (try? await model.store.movieGenres()) ?? []
        loaded = true
    }

    /// Infuse "将系列电影归入合集": the unfiltered wall shows one card per TMDB collection (≥2 movies present).
    private func groupedTiles(_ list: [MovieListItem]) async -> [MovieWallTile] {
        guard model.prefs.groupMoviesIntoCollections, preset == .all, filter == MovieFilter() else { return list.map(MovieWallTile.movie) }
        let membership = (try? await model.store.automaticCollections(for: list.compactMap(\.movie.id))) ?? [:]
        guard !membership.isEmpty else { return list.map(MovieWallTile.movie) }
        var counts: [Int64: Int] = [:]; membership.values.forEach { counts[$0.id!, default: 0] += 1 }
        var emitted = Set<Int64>(); var out: [MovieWallTile] = []
        for item in list {
            if let id = item.movie.id, let c = membership[id] {
                if emitted.insert(c.id!).inserted { out.append(.collection(c, counts[c.id!] ?? 0)) }
            } else { out.append(.movie(item)) }
        }
        return out
    }
}

enum MovieWallTile: Identifiable {
    case movie(MovieListItem)
    case collection(MediaLibrary.Collection, Int)
    var id: String {
        switch self { case .movie(let m): "m\(m.id)"; case .collection(let c, _): "c\(c.id ?? 0)" }
    }
}

extension MovieWallTile {
    var artworkSource: ArtworkSource {
        switch self {
        case .movie(let m): m.movie.posterSource
        case .collection(let c, _): .remote(c.posterURL.flatMap(URL.init(string:)))
        }
    }
}

extension MoviePreset { var isGenre: Bool { if case .genre = self { true } else { false } } }

struct TVShowsView: View {
    @EnvironmentObject var model: AppModel
    @State private var items: [SeriesListItem] = []
    @State private var loaded = false
    @State private var watched: WatchedFilter = .all

    var body: some View {
        ScrollView {
            if loaded && items.isEmpty {
                EmptyState(symbol: "tv", title: "没有电视节目", message: "剧集按“剧名/Season 01/剧名.S01E01”整理即可自动识别。")
            } else if loaded && filtered.isEmpty {
                EmptyState(symbol: "tv", title: "没有符合条件的剧集", message: "当前筛选下没有电视节目。")
            } else {
                PosterGrid(items: filtered) { SeriesTile(item: $0) }
            }
        }
        .navigationTitle("电视节目")
        .navigationSubtitle(loaded ? "\(filtered.count) 部剧集" : "")
        .scopeToolbar()
        .toolbar {
            // Infuse centres its All / Synced switch in the toolbar.
            ToolbarItem(placement: .principal) {
                Picker("观看状态", selection: $watched) {
                    Text("全部").tag(WatchedFilter.all); Text("未看完").tag(WatchedFilter.unwatched); Text("已看完").tag(WatchedFilter.watched)
                }.pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            ToolbarItem(placement: .primaryAction) {
                PosterViewOptionsMenu()
            }
        }
        .task(id: "\(model.refreshToken)-\(String(describing: model.prefs.sortOrder))") {
            var list = (try? await model.store.allSeries(scope: model.resolvedScope)) ?? []
            switch model.prefs.sortOrder {
            case .dateAdded: list.sort { ($0.lastEpisodeAddedAt ?? .distantPast) > ($1.lastEpisodeAddedAt ?? .distantPast) }
            case .releaseDate: list.sort { ($0.series.year ?? 0) > ($1.series.year ?? 0) }
            case .title: break
            }
            list = onlineFirst(list, isOffline: \.isOffline)
            items = list; loaded = true
            ArtworkLoader.shared.prefetch(list.map(\.series.posterSource))
        }
    }

    private var filtered: [SeriesListItem] {
        switch watched {
        case .all: items
        case .watched: items.filter(\.isWatched)
        case .unwatched: items.filter { !$0.isWatched }
        }
    }
}

struct PicksView: View {
    @EnvironmentObject var model: AppModel
    @State private var items: [MediaLibrary.LibraryItem] = []
    @State private var seedOffset = 0
    @State private var loaded = false
    var body: some View {
        ScrollView {
            if loaded && items.isEmpty {
                EmptyState(symbol: "sparkles", title: "暂无每日精选",
                           message: model.prefs.picksOfTheDay == .off ? "每日精选已在设置中关闭。" : (model.prefs.picksExcludeWatched ? "当前没有可推荐的未观看影片。" : "当前来源下还没有可推荐的影片。"))
            } else {
                PosterGrid(items: items) { LibraryItemTile(item: $0) }
            }
        }
        .navigationTitle("每日精选")
        .navigationSubtitle(model.prefs.picksExcludeWatched ? "每天随机推荐最多 20 部未看完的影片" : "每天随机推荐最多 20 部影片")
        .scopeToolbar()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.prefs.picksOfTheDay != .off {
                    Button { seedOffset += 1 } label: { Label("换一批", systemImage: "arrow.clockwise") }
                        .help("重新随机抽取一批精选影片")
                }
                PosterViewOptionsMenu()
            }
        }
        .task(id: "\(model.refreshToken)-\(model.prefs.picksOfTheDay.rawValue)-\(model.prefs.picksExcludeWatched)-\(seedOffset)") {
            guard model.prefs.picksOfTheDay != .off else { items = []; loaded = true; return }
            let all = (try? await model.store.dailyPicks(count: 20, scope: model.resolvedScope,
                                                         kind: model.prefs.picksOfTheDay.queryKind,
                                                         excludeWatched: model.prefs.picksExcludeWatched,
                                                         seedOffset: seedOffset)) ?? []
            items = onlineFirst(all, isOffline: \.isOffline)
            loaded = true
        }
    }
}

struct RecentlyAddedView: View {
    @EnvironmentObject var model: AppModel
    @State private var movies: [MovieListItem] = []
    @State private var series: [SeriesListItem] = []
    @State private var loaded = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if !movies.isEmpty { Shelf(title: "电影") { ForEach(movies) { MovieTile(item: $0) } } }
                if !series.isEmpty { Shelf(title: "电视节目") { ForEach(series) { SeriesTile(item: $0) } } }
                if loaded && movies.isEmpty && series.isEmpty { EmptyState(symbol: "clock", title: "暂无新内容") }
            }.padding(.vertical, 20)
        }
        .navigationTitle("最近添加")
        .scopeToolbar()
        .task(id: model.refreshToken) {
            movies = onlineFirst((try? await model.store.recentlyAddedMovies(limit: 40, scope: model.resolvedScope)) ?? [], isOffline: \.isOffline)
            series = onlineFirst((try? await model.store.recentlyAddedSeries(limit: 40, scope: model.resolvedScope)) ?? [], isOffline: \.isOffline)
            loaded = true
        }
    }
}

struct GenresView: View {
    @EnvironmentObject var model: AppModel
    @State private var genres: [String] = []
    @State private var loaded = false
    var body: some View {
        ScrollView {
            if loaded && genres.isEmpty {
                EmptyState(symbol: "square.stack", title: "没有类型信息", message: "联网获取资料（TMDB）或 NFO 中的类型会显示在这里。")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 16)], spacing: 16) {
                    ForEach(genres, id: \.self) { g in
                        Button { model.path.append(.genre(g)) } label: {
                            Text(g).font(.title3.bold()).frame(maxWidth: .infinity, minHeight: 90)
                                .background(LinearGradient(colors: [Theme.accent.opacity(0.85), Theme.accent.opacity(0.45)], startPoint: .topLeading, endPoint: .bottomTrailing),
                                            in: RoundedRectangle(cornerRadius: 12))
                                .foregroundStyle(.white)
                        }.buttonStyle(.plain)
                    }
                }.padding(28)
            }
        }
        .navigationTitle("电影类型")
        .scopeToolbar()
        .task(id: model.refreshToken) { genres = (try? await model.store.movieGenres()) ?? []; loaded = true }
    }
}

struct FavoritesView: View {
    @EnvironmentObject var model: AppModel
    @State private var items: [MediaLibrary.LibraryItem] = []
    @State private var loaded = false
    var body: some View {
        ScrollView {
            if loaded && items.isEmpty {
                EmptyState(symbol: "star", title: "没有收藏", message: "在影片右键菜单或详情页点 ★ 加入收藏。")
            } else {
                PosterGrid(items: items) { LibraryItemTile(item: $0) }
            }
        }
        .navigationTitle("收藏")
        .scopeToolbar()
        .task(id: model.refreshToken) {
            items = onlineFirst((try? await model.store.favorites(scope: model.resolvedScope)) ?? [], isOffline: \.isOffline)
            loaded = true
        }
    }
}

struct WatchlistView: View {
    @EnvironmentObject var model: AppModel
    @State private var items: [MediaLibrary.LibraryItem] = []
    @State private var loaded = false
    var body: some View {
        ScrollView {
            if loaded && items.isEmpty {
                EmptyState(symbol: "bookmark", title: "稍后观看为空", message: "在详情页点书签按钮，把想看的电影和剧集放到这里。")
            } else {
                PosterGrid(items: items) { LibraryItemTile(item: $0) }
            }
        }
        .navigationTitle("稍后观看")
        .scopeToolbar()
        .task(id: model.refreshToken) {
            items = onlineFirst((try? await model.store.watchlist(scope: model.resolvedScope)) ?? [], isOffline: \.isOffline)
            loaded = true
        }
    }
}

struct CollectionsView: View {
    @EnvironmentObject var model: AppModel
    private var emptyMessage: String {
        switch (model.prefs.groupMoviesIntoCollections, model.prefs.customCollections) {
        case (true, true): "TMDB 系列电影会自动成为合集，也可以自己新建。"
        case (true, false): "TMDB 系列电影会自动成为合集。自定义合集已在设置中关闭。"
        case (false, true): "自动合集已在设置中关闭，可以自己新建合集。"
        case (false, false): "自动合集与自定义合集都已在设置中关闭。"
        }
    }
    var body: some View {
        ScrollView {
            if model.visibleCollections.isEmpty {
                EmptyState(symbol: "rectangle.stack", title: "没有合集", message: emptyMessage)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Theme.posterWidth, maximum: 180), spacing: 22)], spacing: 26) {
                    ForEach(model.visibleCollections, id: \.id) { c in
                        if let id = c.id {
                            Button { model.path.append(.collection(id, c.name)) } label: {
                                PosterCard(source: .remote(c.posterURL.flatMap(URL.init(string:))), title: c.name, subtitle: c.overview)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button("重命名…") { if let n = promptText("重命名合集", initial: c.name) { Task { try? await model.store.updateCollection(id: id, name: n); model.bump() } } }
                                Button("删除合集", role: .destructive) {
                                    let alert = NSAlert()
                                    alert.messageText = "删除合集“\(c.name)”？"
                                    alert.informativeText = "只会删除这个合集，不会删除影片文件。"
                                    alert.addButton(withTitle: "删除").hasDestructiveAction = true
                                    alert.addButton(withTitle: "取消")
                                    if alert.runModal() == .alertFirstButtonReturn {
                                        Task { try? await model.store.deleteCollection(id: id); model.bump() }
                                    }
                                }
                            }
                        }
                    }
                }.padding(28)
            }
        }
        .navigationTitle("合集")
        .toolbar {
            if model.prefs.customCollections {
                Button { model.promptNewCollection() } label: { Label("新建合集", systemImage: "plus") }
            }
        }
        .task { await model.reloadGroups() }
    }
}

struct CollectionDetailView: View {
    let collectionID: Int64
    let name: String
    @EnvironmentObject var model: AppModel
    @State private var items: [MediaLibrary.LibraryItem] = []
    @State private var loaded = false
    @State private var sortOrder: CollectionSortOrder = .releaseDate
    @State private var ascending = true
    @State private var hasLoadedSort = false
    @State private var isServerManaged = false
    @State private var dragging: MediaLibrary.LibraryItem?
    @State private var dragOriginItems: [MediaLibrary.LibraryItem]?
    @State private var listReorderMode = false

    private struct TaskKey: Hashable {
        let token: Int
        let sortOrder: CollectionSortOrder
        let ascending: Bool
        let scope: SourceScope
    }

    private var canReorder: Bool {
        !isServerManaged && sortOrder == .manual && items.count > 1
    }

    private var playableMovies: [MovieListItem] {
        items.compactMap { item in
            if case .movie(let m) = item, (!m.isOffline || model.isDownloaded(movieID: m.id)) { return m }
            return nil
        }
    }

    private func sortLabel(_ order: CollectionSortOrder) -> String {
        switch order {
        case .releaseDate: "上映日期"
        case .manual: "手动顺序"
        case .title: "标题"
        }
    }

    var body: some View {
        Group {
            if listReorderMode && canReorder {
                List {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        HStack(spacing: 12) {
                            Text(String(format: "%02d", index + 1))
                                .font(.system(size: 12, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, alignment: .trailing)
                            Text(item.title).font(.headline).lineLimit(1)
                            if item.isOffline && !model.hasOfflineCopy(for: item.ref) {
                                Text("离线").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { moveItem(from: index, to: index - 1) } label: { Image(systemName: "arrow.up") }
                                .buttonStyle(.borderless).disabled(index == 0)
                            Button { moveItem(from: index, to: index + 1) } label: { Image(systemName: "arrow.down") }
                                .buttonStyle(.borderless).disabled(index == items.count - 1)
                        }
                        .padding(.vertical, 4)
                    }
                    .onMove { from, to in
                        let previous = items
                        items.move(fromOffsets: from, toOffset: to)
                        commitOrder(previous: previous)
                    }
                }
            } else {
                ScrollView {
                    if loaded && items.isEmpty {
                        EmptyState(symbol: "rectangle.stack", title: "合集为空", message: "在影片右键菜单或详情页“+”按钮中添加到此合集。")
                    } else {
                        PosterGrid(items: items) { item in
                            let idx = items.firstIndex(where: { $0.id == item.id })
                            let tile = LibraryItemTile(
                                item: item,
                                onRemoveFromCollection: isServerManaged ? nil : {
                                    Task { try? await model.store.removeFromCollection(item.ref, collectionID: collectionID); model.bump() }
                                },
                                onMoveUp: (canReorder && (idx ?? 0) > 0) ? { moveItem(from: idx!, to: idx! - 1) } : nil,
                                onMoveDown: (canReorder && idx != nil && idx! < items.count - 1) ? { moveItem(from: idx!, to: idx! + 1) } : nil
                            )
                            if canReorder {
                                tile
                                    .opacity(dragging?.id == item.id ? 0.55 : 1)
                                    .onDrag {
                                        dragging = item
                                        dragOriginItems = items
                                        return NSItemProvider(object: item.id as NSString)
                                    }
                                    .onDrop(of: [.text], delegate: CollectionDropDelegate(
                                        target: item,
                                        items: $items,
                                        dragging: $dragging,
                                        onCommit: {
                                            let previous = dragOriginItems ?? items
                                            dragOriginItems = nil
                                            commitOrder(previous: previous)
                                        }
                                    ))
                            } else {
                                tile
                            }
                        }
                        .onHover { _ in
                            if dragging != nil {
                                dragging = nil
                                dragOriginItems = nil
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(name)
        .toolbar {
            ToolbarItemGroup {
                Menu {
                    Picker("排序", selection: Binding(
                        get: { sortOrder },
                        set: { newOrder in
                            sortOrder = newOrder
                            if newOrder != .manual { listReorderMode = false }
                            Task {
                                try? await model.store.setCollectionSortOrder(id: collectionID, sortOrder: newOrder)
                                model.bump()
                            }
                        }
                    )) {
                        ForEach(CollectionSortOrder.allCases, id: \.self) { order in
                            Text(sortLabel(order)).tag(order)
                        }
                    }
                    if sortOrder != .manual {
                        Divider()
                        Toggle("升序", isOn: $ascending)
                    }
                } label: { Label("排序", systemImage: "arrow.up.arrow.down") }
                if canReorder {
                    Button { listReorderMode.toggle() } label: {
                        Label(listReorderMode ? "完成排序" : "调整顺序", systemImage: listReorderMode ? "checkmark" : "arrow.up.and.down.text.horizontal")
                    }
                }
                Button {
                    if let first = playableMovies.first {
                        model.play(.movie(first.id), queue: playableMovies.dropFirst().map { .library(.movie($0.id), fileID: nil) })
                    }
                } label: { Label("全部播放", systemImage: "play.fill") }
                .disabled(playableMovies.isEmpty)
            }
        }
        .scopeToolbar()
        .task(id: TaskKey(token: model.refreshToken, sortOrder: sortOrder, ascending: ascending, scope: model.resolvedScope)) {
            await load()
        }
    }

    private func load() async {
        let meta = try? await model.store.collection(id: collectionID)
        isServerManaged = (try? await model.store.isServerManagedCollection(id: collectionID)) ?? false
        if !hasLoadedSort {
            let initial = meta?.effectiveSortOrder ?? .manual
            hasLoadedSort = true
            if sortOrder != initial {
                sortOrder = initial
                return
            }
        }
        items = (try? await model.store.collectionItems(collectionID: collectionID, sortOrder: sortOrder, ascending: ascending, scope: model.resolvedScope)) ?? []
        loaded = true
    }

    private func moveItem(from: Int, to: Int) {
        guard items.indices.contains(from), items.indices.contains(to), from != to else { return }
        let previous = items
        let item = items.remove(at: from)
        items.insert(item, at: to)
        commitOrder(previous: previous)
    }

    private func commitOrder(previous: [MediaLibrary.LibraryItem]) {
        let refs = items.map(\.ref)
        Task {
            do {
                try await model.store.reorderCollectionItems(collectionID: collectionID, orderedRefs: refs)
                model.bump()
            } catch {
                items = previous
                model.lastError = "调整顺序失败：" + AppModel.describe(error)
            }
        }
    }
}

private struct CollectionDropDelegate: DropDelegate {
    let target: MediaLibrary.LibraryItem
    @Binding var items: [MediaLibrary.LibraryItem]
    @Binding var dragging: MediaLibrary.LibraryItem?
    let onCommit: () -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging.id != target.id,
              let from = items.firstIndex(where: { $0.id == dragging.id }),
              let to = items.firstIndex(where: { $0.id == target.id }) else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            items.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { self.dragging = nil }
        onCommit()
        return true
    }
}

/// Global search: library (FTS) + Direct Mode servers.
struct SearchView: View {
    @EnvironmentObject var model: AppModel
    @State private var results: [SearchResult] = []
    @State private var serverResults: [(SourceConfiguration, [ServerItem])] = []
    @State private var searching = false

    private struct SearchTaskKey: Hashable {
        let text: String
        let token: Int
        let scope: SourceScope
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if model.searchText.isEmpty { EmptyState(symbol: "magnifyingglass", title: "搜索", message: "在左上角输入片名、剧名或演员。") }
                else if searching && results.isEmpty && serverResults.isEmpty { ProgressView().frame(maxWidth: .infinity, minHeight: 200) }
                else if !searching && results.isEmpty && serverResults.isEmpty { EmptyState(symbol: "magnifyingglass", title: "无结果", message: "没有找到“\(model.searchText)”。") }
                if !results.isEmpty {
                    Text("资料库").font(.title3.bold()).padding(.horizontal, 28)
                    PosterGrid(items: results) { r in
                        Button { model.path.append(r.kind == .movie ? .movie(r.itemID) : .series(r.itemID)) } label: {
                            PosterCard(source: .library(r.ref, url: r.posterURL, path: r.posterPath), title: r.title, subtitle: r.year.map(String.init))
                        }.buttonStyle(.plain)
                        .contextMenu { LibraryItemMenu(ref: r.ref, watched: false, canManageFile: !r.ref.isSeries) }
                    }
                }
                ForEach(serverResults, id: \.0.id) { pair in
                    Shelf(title: pair.0.displayName) { ForEach(pair.1) { ServerItemCard(connectionID: pair.0.id, item: $0) } }
                }
            }.padding(.vertical, 20)
        }
        .navigationTitle(model.searchText.isEmpty ? "搜索" : "“\(model.searchText)”")
        .scopeToolbar()
        .task(id: SearchTaskKey(text: model.searchText, token: model.refreshToken, scope: model.resolvedScope)) {
            let text = model.searchText
            guard !text.isEmpty else { results = []; serverResults = []; searching = false; return }
            searching = true
            defer { searching = false }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            results = (try? await model.store.search(text, scope: model.resolvedScope)) ?? []
            var rows: [(SourceConfiguration, [ServerItem])] = []
            // Synced servers are already in the library results; only browse-only ones are searched live.
            for s in model.sources where s.kind.isMediaServer && !s.includedInLibrary && model.scopeIncludes(s.id) && model.availability[s.id]?.isOffline != true {
                if let server = try? await model.backend.server(connectionID: s.id), let items = try? await server.search(text, limit: 30), !items.isEmpty { rows.append((s, items)) }
            }
            guard !Task.isCancelled else { return }
            serverResults = rows
        }
    }
}

/// Infuse "Library" page: counts, per-source indexing mode, Show Library, Scan / Refresh, Unidentified files.
struct LibraryStatusView: View {
    @EnvironmentObject var model: AppModel
    @State private var jobs: [ScanJob] = []
    @State private var showUnidentified = false
    @State private var unidentified: [UnidentifiedFileItem] = []
    @State private var matchingUnmatched = false

    private struct StatusTaskKey: Hashable {
        let token: Int
        let scope: SourceScope
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Picker("视图", selection: $showUnidentified) {
                    Text("概览").tag(false)
                    Text("未识别文件 (\(unidentified.count))").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if showUnidentified {
                    unidentifiedContent
                } else {
                    overviewContent
                }
            }
            .frame(maxWidth: showUnidentified ? 820 : 620).padding(40).frame(maxWidth: .infinity)
        }
        .navigationTitle("资料库")
        .scopeToolbar()
        .task(id: StatusTaskKey(token: model.refreshToken, scope: model.resolvedScope)) {
            await model.reloadGroups()
            jobs = (try? await model.backend.jobs()) ?? []
            unidentified = (try? await model.store.unidentifiedFiles(scope: model.resolvedScope)) ?? []
        }
    }

    @ViewBuilder private var overviewContent: some View {
        HStack(spacing: 14) {
            countTile(model.counts?.movies ?? 0, "电影")
            countTile(model.counts?.episodes ?? 0, "剧集分集")
            countTile(model.counts?.extras ?? 0, "其他")
            Button { showUnidentified = true } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(unidentified.count)")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundStyle(unidentified.isEmpty ? Theme.accent : .orange)
                    HStack(spacing: 4) {
                        Text("未识别").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .help("查看待手动匹配的未识别文件")
        }
        ForEach(model.sources) { s in
            VStack(alignment: .leading, spacing: 6) {
                Text(s.displayName).font(.callout).foregroundStyle(.secondary)
                CardGroup {
                    HStack {
                        AvailabilityDot(state: model.availability[s.id])
                        Label(s.kindName, systemImage: s.symbol)
                        if case .offline(let why) = model.availability[s.id] { Text(why).foregroundStyle(.secondary) }
                        Spacer()
                        if let msg = model.scanning[s.id] {
                            // 本地文件夹只显示文字进度，不转圈。
                            if s.kind != .local { ProgressView().controlSize(.small) }
                            Text(msg).foregroundStyle(.secondary)
                        } else {
                            if !s.kind.isMediaServer { Text(lastJob(s.id)).foregroundStyle(.secondary) }
                            if s.kind.isMediaServer {
                                Toggle("在全部中显示", isOn: Binding(get: { s.includedInLibrary }, set: { v in Task { await model.setShowInAll(s.id, v) } }))
                                    .toggleStyle(.switch).controlSize(.small)
                                Toggle("资料库模式", isOn: Binding(get: { s.indexing?.libraryMode == true }, set: { v in Task { await model.setLibraryMode(s.id, v) } }))
                                    .toggleStyle(.switch).controlSize(.small)
                            } else {
                                Toggle("在资料库中显示", isOn: Binding(get: { s.includedInLibrary }, set: { v in Task { await model.setLibraryMode(s.id, v) } }))
                                    .toggleStyle(.switch).controlSize(.small)
                            }
                        }
                    }.padding(12)
                }
            }
        }
        CardGroup { Toggle("显示资料库", isOn: $model.prefs.showLibrary).padding(12) }
        HStack(spacing: 24) {
            Button { model.pickLocalFolders() } label: { Label("添加本地文件夹…", systemImage: "folder.badge.plus") }
            Button { model.scanAll() } label: { Label("扫描变更", systemImage: "magnifyingglass") }
            Button { model.refreshMetadata() } label: { Label("刷新资料", systemImage: "arrow.clockwise") }
            Button { Task { let n = (try? await model.store.purgeMissingFiles()) ?? 0; model.noticeMessage = "已清理 \(n) 个丢失的文件记录"; model.bump() } } label: { Label("清理丢失项", systemImage: "trash") }
        }.buttonStyle(.borderless).foregroundStyle(Theme.accent)
        if let missing = model.counts?.missingFiles, missing > 0 { Text("\(missing) 个文件已从来源中删除（离线来源的文件不计入，接回后自动恢复）").foregroundStyle(.secondary) }
    }

    @ViewBuilder private var unidentifiedContent: some View {
        HStack(spacing: 12) {
            Text(unidentified.isEmpty ? "没有未识别文件" : "共 \(unidentified.count) 个未识别或待匹配文件")
                .font(.headline)
            Spacer()
            if matchingUnmatched {
                ProgressView().controlSize(.small)
            }
            Button {
                guard !matchingUnmatched else { return }
                matchingUnmatched = true
                Task {
                    defer { matchingUnmatched = false }
                    _ = await model.backend.metadata.refreshUnmatched()
                    model.bump()
                }
            } label: {
                Label("批量自动识别", systemImage: "wand.and.stars")
            }
            .disabled(matchingUnmatched || unidentified.isEmpty)
            Button { model.scanAll() } label: { Label("扫描变更", systemImage: "arrow.clockwise") }
        }

        if unidentified.isEmpty {
            EmptyState(symbol: "checkmark.seal", title: "全部已识别",
                       message: "当前来源范围内的所有视频文件都已匹配资料库元数据。")
        } else {
            CardGroup {
                ForEach(Array(unidentified.enumerated()), id: \.element.id) { index, item in
                    if index > 0 { Divider().padding(.leading, 14) }
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.file.fileName).font(.system(size: 13.5, weight: .semibold)).lineLimit(1)
                            Text(item.file.path).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                            HStack(spacing: 8) {
                                Text(item.sourceName).font(.caption).foregroundStyle(.secondary)
                                if item.isOffline {
                                    Text("离线").font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6).padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.18), in: Capsule())
                                }
                                Text(statusBadge(for: item)).font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Theme.accent.opacity(0.14), in: Capsule())
                                    .foregroundStyle(Theme.accent)
                            }
                        }
                        Spacer()
                        Button("手动匹配…") { openRematch(for: item) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        if item.targetRef != nil {
                            Button("重新刮削") { rescrape(item) }
                                .controlSize(.small)
                        }
                        if let itemRef = item.itemRef {
                            Button("详情") { model.openLibraryPage(itemRef) }
                                .controlSize(.small)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func statusBadge(for item: UnidentifiedFileItem) -> String {
        switch item.targetRef {
        case .movie:
            return "电影 · \(item.linkedTitle ?? item.file.fileName)"
        case .series:
            let base = "剧集 · \(item.linkedTitle ?? item.file.fileName)"
            if let s = item.seasonNumber, let e = item.episodeNumber {
                return base + String(format: " S%02dE%02d", s, e)
            }
            return base
        case .episode, nil:
            return "未链接文件"
        }
    }

    private func openRematch(for item: UnidentifiedFileItem) {
        if let target = item.targetRef {
            model.rematchTarget = target
            return
        }
        guard let fileID = item.file.id else { return }
        Task {
            do {
                let ref = try await model.store.ensureLink(forFileID: fileID, as: .movie)
                model.rematchTarget = ref
                model.bump()
            } catch {
                model.lastError = "创建匹配目标失败：" + AppModel.describe(error)
            }
        }
    }

    private func rescrape(_ item: UnidentifiedFileItem) {
        guard let target = item.targetRef else { return }
        Task {
            do {
                switch target {
                case .movie(let id): _ = try await model.backend.metadata.refreshMovie(id: id)
                case .series(let id): _ = try await model.backend.metadata.refreshSeries(id: id)
                case .episode: break
                }
                model.bump()
            } catch {
                model.lastError = "重新刮削失败：" + AppModel.describe(error)
            }
        }
    }

    private func lastJob(_ id: UUID) -> String {
        guard let j = jobs.first(where: { $0.connectionID == id }) else { return "尚未扫描" }
        return ["finished": "已完成扫描", "failed": "上次扫描失败", "cancelled": "已取消", "interrupted": "已中断", "running": "扫描中"][j.state] ?? j.state
    }

    private func countTile(_ n: Int, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(n)").font(.system(size: 26, weight: .bold)).foregroundStyle(Theme.accent)
            Text(label).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}
