import Foundation
import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

/// Builds the rows for each TV screen from the library store.
@MainActor
enum TVContent {
    struct Built {
        var rows: [TVRow]
        var header: TVHeader?
        var initialRow = 0
        var initialCol = 0
        /// Preferred column per row id (e.g. the next episode in the episode shelf).
        var columnHints: [String: Int] = [:]
    }

    static func build(_ screen: TVScreen, seasonOverride: [Int64: Int], query: String = "") async -> Built {
        let model = AppModel.shared
        let store = model.store
        let scope = model.resolvedScope
        switch screen {
        case .tab(.search):
            let q = query.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { return Built(rows: []) }
            let results = (try? await store.search(q, limit: 60, scope: scope)) ?? []
            let items = results.map { r in
                let src: ArtworkSource = .library(r.ref, url: r.posterURL, path: r.posterPath)
                return TVItem(id: "q-\(r.id)", title: r.title, originalTitle: r.originalTitle, subtitle: r.year.map(String.init),
                              image: src, wash: src,
                              meta: [r.kind == .movie ? "电影" : "电视节目", r.year.map(String.init)].compactMap { $0 }.joined(separator: " · "),
                              action: r.kind == .movie ? .openMovie(r.itemID) : .openSeries(r.itemID))
            }
            return Built(rows: [TVRow(id: "q", title: nil, style: .grid, items: items)])

        case .tab(.settings):
            return Built(rows: settingsRows())

        case .tab(.home):
            return await buildHome(store: store, scope: model.homeScope, prefs: model.prefs)

        case .tab(.movies):
            let sort: MovieSort = switch TVMode.shared.sortOrder {
            case .title: .title
            case .dateAdded: .dateAdded
            case .releaseDate: .releaseDate
            }
            let all = onlineFirst((try? await store.movies(filter: MovieFilter(scope: scope), sort: sort, ascending: TVMode.shared.sortAscending)) ?? [], isOffline: \.isOffline)
            ArtworkLoader.shared.prefetch(all.map(\.movie.posterSource), maxPixel: TVCoverFlowController.artworkMaxPixel)
            let style: TVRowStyle = TVMode.shared.browseStyle == .coverFlow ? .coverflow : .grid
            return Built(rows: [TVRow(id: "mv", title: nil, style: style, items: all.map(movieItem))],
                         initialRow: 0, initialCol: 0)

        case .tab(.shows):
            let order = TVMode.shared.sortOrder
            let asc = TVMode.shared.sortAscending
            var all = (try? await store.allSeries(scope: scope)) ?? []
            all = sortSeries(all, by: order, ascending: asc)
            all = onlineFirst(all, isOffline: \.isOffline)
            ArtworkLoader.shared.prefetch(all.map(\.series.posterSource), maxPixel: TVCoverFlowController.artworkMaxPixel)
            let style: TVRowStyle = TVMode.shared.browseStyle == .coverFlow ? .coverflow : .grid
            return Built(rows: [TVRow(id: "tv", title: nil, style: style, items: all.map(seriesItem))],
                         initialRow: 0, initialCol: 0)

        case .tab(.watchlist):
            let order = TVMode.shared.sortOrder
            let asc = TVMode.shared.sortAscending
            let fetched = (try? await store.watchlist(scope: scope)) ?? []
            let raw = onlineFirst(sortLibraryItems(fetched, by: order, ascending: asc), isOffline: \.isOffline)
            let items = raw.map(item)
            ArtworkLoader.shared.prefetch(items.compactMap(\.image), maxPixel: TVCoverFlowController.artworkMaxPixel)
            let style: TVRowStyle = TVMode.shared.browseStyle == .coverFlow ? .coverflow : .grid
            return Built(rows: [TVRow(id: "wl", title: nil, style: style, items: items)],
                         initialRow: 0, initialCol: 0)

        case .tab(.favorites):
            let order = TVMode.shared.sortOrder
            let asc = TVMode.shared.sortAscending
            let fetched = (try? await store.favorites(scope: scope)) ?? []
            let raw = onlineFirst(sortLibraryItems(fetched, by: order, ascending: asc), isOffline: \.isOffline)
            let items = raw.map(item)
            ArtworkLoader.shared.prefetch(items.compactMap(\.image), maxPixel: TVCoverFlowController.artworkMaxPixel)
            let style: TVRowStyle = TVMode.shared.browseStyle == .coverFlow ? .coverflow : .grid
            return Built(rows: [TVRow(id: "fav", title: nil, style: style, items: items)],
                         initialRow: 0, initialCol: 0)

        case .movie(let id):
            return await movie(id)

        case .series(let id):
            return await series(id, season: seasonOverride[id])
        }
    }

    private static func buildHome(store: LibraryStore, scope: SourceScope, prefs: Preferences) async -> Built {
        async let cwTask = try? store.continueWatching(limit: 20, scope: scope)
        async let wlTask = try? store.watchlist(scope: scope)
        async let rmTask = try? store.recentlyAddedMovies(limit: 20, scope: scope)
        async let rsTask = try? store.recentlyAddedSeries(limit: 20, scope: scope)
        async let dpTask = try? store.dailyPicks(count: 10, scope: scope)
        async let uwTask = try? store.unwatchedMovies(limit: 20, scope: scope)
        async let favTask = try? store.favorites(scope: scope)

        let cw = await cwTask ?? []
        let wl = await wlTask ?? []
        let rm = await rmTask ?? []
        let rs = await rsTask ?? []
        let allPicks = await dpTask ?? []
        let picks = allPicks.filter {
            switch (prefs.picksOfTheDay, $0) {
            case (.movies, .series), (.shows, .movie): false
            default: true
            }
        }
        let uw = await uwTask ?? []
        let fav = await favTask ?? []

        var rows: [TVRow] = []
        var heroCandidates: [(dedupeKey: String, item: TVItem)] = []
        var seenHero = Set<String>()

        func appendHero(_ dedupeKey: String, _ base: TVItem, eyebrow: String) {
            guard heroCandidates.count < 6, !seenHero.contains(dedupeKey) else { return }
            seenHero.insert(dedupeKey)
            var h = base
            h.id = "hero-\(base.id)"
            h.heroBadge = eyebrow
            heroCandidates.append((dedupeKey, h))
        }

        // 1) Prioritize Continue Watching (up to 3) so the user can resume immediately from the Hero.
        for c in cw.prefix(3) {
            let tvItem = item(c)
            let key: String = switch c.content {
            case .movie(let m): "movie-\(m.id ?? 0)"
            case .episode(_, let s): "series-\(s.id ?? 0)"
            }
            appendHero(key, tvItem, eyebrow: c.isUpNext ? "下一集" : "继续观看")
        }
        // 2) Fill remaining Hero slots with backdrop-rich Daily Picks & Recent Additions.
        let pickItems = picks.map { ($0.id, item($0), "每日精选") }
        let recentMovieItems = rm.map { ("movie-\($0.id)", movieItem($0), "最近添加的电影") }
        let recentSeriesItems = rs.map { ("series-\($0.id)", seriesItem($0), "最近更新的剧集") }
        let pool = pickItems + recentMovieItems + recentSeriesItems
        for entry in pool where entry.1.backdrop?.hasContent == true {
            appendHero(entry.0, entry.1, eyebrow: entry.2)
        }
        for entry in pool {
            appendHero(entry.0, entry.1, eyebrow: entry.2)
        }
        if heroCandidates.isEmpty {
            for l in (wl + fav).prefix(6) {
                appendHero(l.id, item(l), eyebrow: "精选推荐")
            }
        }
        if !heroCandidates.isEmpty {
            rows.append(TVRow(id: "hero", title: nil, style: .hero, items: heroCandidates.map(\.item)))
        }

        for homeRow in prefs.visibleHomeRows {
            switch homeRow {
            case .continueWatching:
                if prefs.upNextList, !cw.isEmpty {
                    rows.append(TVRow(id: "cw", title: "继续观看", style: .landscape, items: cw.map(item)))
                }
            case .watchlist:
                if !wl.isEmpty {
                    rows.append(TVRow(id: "wl", title: "稍后观看", style: .poster, items: wl.map(item)))
                }
            case .recentMovies:
                if !rm.isEmpty {
                    rows.append(TVRow(id: "rm", title: "最近添加的电影", style: .poster, items: rm.map(movieItem)))
                }
            case .recentSeries:
                if !rs.isEmpty {
                    rows.append(TVRow(id: "rs", title: "最近更新的剧集", style: .poster, items: rs.map(seriesItem)))
                }
            case .dailyPicks:
                if prefs.picksOfTheDay != .off, !picks.isEmpty {
                    rows.append(TVRow(id: "dp", title: "每日精选", style: .poster, items: picks.map(item)))
                }
            case .unwatchedMovies:
                if !uw.isEmpty {
                    rows.append(TVRow(id: "uw", title: "未观看的电影", style: .poster, items: uw.map(movieItem)))
                }
            case .favorites:
                if !fav.isEmpty {
                    rows.append(TVRow(id: "fav", title: "收藏", style: .poster, items: fav.map(item)))
                }
            case .servers:
                break
            }
        }
        return Built(rows: rows)
    }

    // MARK: Compact Source Dropdown (replaces old sprawling TVSourceBar)

    /// Items for the top-right compact source & view dropdown, ordered by the user's global source priority.
    static func sourceDropdownItems(includeBrowseOptions: Bool) -> (items: [TVItem], utilityStartIndex: Int) {
        let model = AppModel.shared
        var items: [TVItem] = [
            TVItem(id: "scope-all", title: "聚合全部来源", subtitle: "合并展示所有已入库来源",
                   symbol: "square.stack.3d.up", selected: model.scope == .all, action: .scope(.all))
        ]

        var grouped: [UUID: [LibraryScopeEntry]] = [:]
        for entry in model.scopeEntries { grouped[entry.connectionID, default: []].append(entry) }
        let ordered = model.sources.filter(\.includedInLibrary)

        for (idx, source) in ordered.enumerated() {
            let entries = (grouped[source.id] ?? []).filter { !$0.libraryID.isEmpty }.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            let offline = model.availability[source.id]?.isOffline == true
            let priorityHint = idx == 0 ? "首选来源" : "优先级 #\(idx + 1)"
            let statusNote = offline ? "\(priorityHint) · 离线" : priorityHint

            if source.kind.isMediaServer, entries.count > 1 {
                let connScope = LibraryScope.connection(source.id)
                items.append(TVItem(id: "scope-conn-\(source.id)",
                                    title: source.displayName + " · 全部资料库",
                                    subtitle: statusNote,
                                    symbol: source.symbol,
                                    selected: model.scope == connScope,
                                    action: .scope(connScope)))
                for entry in entries {
                    let libScope = LibraryScope.library(source.id, entry.libraryID)
                    items.append(TVItem(id: "scope-\(entry.sourceID)",
                                        title: "    \(entry.name)",
                                        subtitle: source.displayName + (offline ? "（离线）" : ""),
                                        symbol: "folder",
                                        selected: model.scope == libScope,
                                        action: .scope(libScope)))
                }
            } else {
                let connScope = LibraryScope.connection(source.id)
                items.append(TVItem(id: "scope-conn-\(source.id)",
                                    title: source.displayName,
                                    subtitle: statusNote,
                                    symbol: source.symbol,
                                    selected: model.scope == connScope,
                                    action: .scope(connScope)))
            }
        }

        let utilityStart = items.count
        if includeBrowseOptions {
            let tv = TVMode.shared
            items.append(TVItem(id: "browse-style",
                                title: tv.browseStyle == .coverFlow ? "切换为海报墙" : "切换为 3D 封面流",
                                symbol: tv.browseStyle == .coverFlow ? "square.grid.3x2" : "rectangle.stack",
                                action: .toggleBrowseStyle))
            items.append(TVItem(id: "sort-order",
                                title: "排序方式：\(tv.sortOrder.title)",
                                symbol: "arrow.up.arrow.down",
                                action: .toggleSort))
            items.append(TVItem(id: "sort-dir",
                                title: tv.sortAscending ? "排序方向：升序" : "排序方向：降序",
                                symbol: tv.sortAscending ? "arrow.up" : "arrow.down",
                                action: .toggleSortDirection))
        }
        items.append(TVItem(id: "hide-offline",
                            title: model.hideOffline ? "显示离线影片" : "隐藏离线影片",
                            symbol: model.hideOffline ? "eye" : "eye.slash",
                            selected: model.hideOffline,
                            action: .setting("hideOffline")))
        return (items, utilityStart)
    }

    // MARK: Settings

    static func settingsRows() -> [TVRow] {
        let model = AppModel.shared
        let p = model.prefs
        func row(_ id: String, _ title: String, _ value: String, _ symbol: String, _ desc: String, _ action: TVAction) -> TVRow {
            TVRow(id: "set-\(id)", title: nil, style: .setting,
                  items: [TVItem(id: id, title: title, subtitle: value, overview: desc, symbol: symbol, action: action)])
        }
        let remote = RemoteInput.shared.hidAccess ? "已连接" : "未授权输入监控"
        let mic = VoiceDictation.miRemoteHelperRunning() ? "遥控器麦克风" : "Mac 麦克风"
        let topSource = model.sources.first(where: \.includedInLibrary)?.displayName ?? (model.sources.isEmpty ? "未添加" : "未入库")
        return [
            row("sourcePriority", "来源优先级排序", topSource, "list.number",
                "调整媒体来源先后顺序。第 1 位作为默认打开的首选来源，聚合模式下同片多版本也会优先播放靠前的来源。", .openSourcePriority),
            row("browseStyle", "浏览样式", TVMode.shared.browseStyle.title, "rectangle.stack",
                "在经典 iPod 3D 封面流与平面海报墙之间切换（电影、电视节目、收藏与稍后观看通用）。", .setting("browseStyle")),
            row("coverShape", "3D 封面比例", TVMode.shared.coverShape.title, "aspectratio",
                "选择 3D 封面流卡片采用电影海报（2:3）或经典专辑方形（1:1）。", .setting("coverShape")),
            row("sort", "默认排序", p.sortOrder.title, "arrow.up.arrow.down",
                "决定电影与剧集列表的默认排列顺序。", .setting("sort")),
            row("hideOffline", "隐藏离线影片", model.hideOffline ? "开" : "关", "eye.slash",
                "当外接硬盘未连接或服务器离线时，隐藏仅存于离线来源的条目。", .setting("hideOffline")),
            row("ratings", "显示外部评分", p.showExternalRatings ? "开" : "关", "star.bubble",
                "在详情页与翻面卡片上展示 TMDB、IMDb、豆瓣等评分信息。", .setting("ratings")),
            row("spoilers", "防剧透", p.hideSpoilers ? "开" : "关", "theatermasks",
                "自动隐藏未观看剧集的剧情简介并模糊剧照，避免剧透。", .setting("spoilers")),
            row("watched", "已观看标记", p.watchedIndicators ? "开" : "关", "checkmark.circle",
                "在海报与分集列表中显示已看状态和未看集数。", .setting("watched")),
            row("resume", "续播行为", [.ask: "每次询问", .resume: "自动继续", .restart: "从头播放"][p.resumeMode] ?? "", "play.circle",
                "打开看过一半的影片时，决定自动续播、从头播放还是每次询问。", .setting("resume")),
            row("skipIntros", "跳过片头", p.skipIntros.title, "forward.end",
                "自动或手动一键跳过剧集片头。", .setting("skipIntros")),
            row("remote", "遥控器状态", remote, "appletvremote.gen4",
                "蓝牙遥控器 HID 输入监控状态。未授权时主页/返回/菜单键可能无法拦截。", .none),
            row("mic", "语音输入", mic, "mic.fill",
                "按语音键进行听写搜索时使用的麦克风来源。", .none),
            row("exit", "退出 TV 模式", "", "macwindow",
                "关闭 TV 界面并回到桌面窗口（快捷键 ⌃⌘T）。", .exitTV),
        ]
    }

    static func applySetting(_ id: String) {
        let model = AppModel.shared
        switch id {
        case "ratings": model.prefs.showExternalRatings.toggle()
        case "spoilers": model.prefs.hideSpoilers.toggle()
        case "watched": model.prefs.watchedIndicators.toggle()
        case "resume":
            let all = ResumeMode.allCases
            model.prefs.resumeMode = all[((all.firstIndex(of: model.prefs.resumeMode) ?? 0) + 1) % all.count]
        case "sort":
            let all = LibrarySortOrder.allCases
            let next = all[((all.firstIndex(of: model.prefs.sortOrder) ?? 0) + 1) % all.count]
            model.prefs.sortOrder = next
            TVMode.shared.sortOrder = next
        case "browseStyle":
            let all = TVBrowseStyle.allCases
            TVMode.shared.browseStyle = all[((all.firstIndex(of: TVMode.shared.browseStyle) ?? 0) + 1) % all.count]
        case "coverShape":
            let all = TVCoverShape.allCases
            TVMode.shared.coverShape = all[((all.firstIndex(of: TVMode.shared.coverShape) ?? 0) + 1) % all.count]
        case "hideOffline":
            model.hideOffline.toggle()
        case "skipIntros":
            let all = AutoSkipMode.allCases
            model.prefs.skipIntros = all[((all.firstIndex(of: model.prefs.skipIntros) ?? 0) + 1) % all.count]
        default: break
        }
    }

    // MARK: Items

    static func item(_ c: ContinueWatchingItem) -> TVItem {
        let hideSpoilers = AppModel.shared.prefs.hideSpoilers
        let blur = hideSpoilers && c.isUpNext
        switch c.content {
        case .movie(let m):
            return TVItem(id: "cw-m\(m.id ?? 0)", title: m.title, originalTitle: m.originalTitle, subtitle: c.isUpNext ? "下一部" : remaining(c),
                          image: m.heroBackdrop ?? m.posterSource, backdrop: m.heroBackdrop, wash: m.posterSource, logo: m.logo,
                          overview: blur ? nil : m.overview,
                          meta: [m.year.map(String.init), formatRuntime(minutes: m.runtime)].compactMap { $0 }.joined(separator: " · "),
                          ratingText: formatRating(m.rating),
                          heroBadge: c.isUpNext ? "下一部" : "继续观看",
                          progress: c.isUpNext ? nil : c.playback?.progress,
                          isOffline: c.isOffline, blur: blur, dimmed: c.isOffline,
                          action: .play(c.ref, start: nil),
                          detailAction: m.id.map(TVAction.openMovie))
        case .episode(let e, let s):
            return TVItem(id: "cw-e\(e.id ?? 0)", title: s.title, originalTitle: s.originalTitle, subtitle: "S\(e.seasonNumber) • E\(e.episodeNumber)" + (e.title.map { " - \($0)" } ?? ""),
                          image: e.stillSource, backdrop: s.heroBackdrop, wash: s.posterSource, logo: s.logo,
                          overview: blur ? nil : (e.overview ?? s.overview),
                          meta: c.isUpNext ? "下一集" : remaining(c),
                          ratingText: formatRating(s.rating),
                          heroBadge: c.isUpNext ? "下一集" : "继续观看",
                          progress: c.isUpNext ? nil : c.playback?.progress,
                          isOffline: c.isOffline, blur: blur, dimmed: c.isOffline,
                          action: .playEpisode(e.id ?? -1, start: nil),
                          detailAction: s.id.map(TVAction.openSeries))
        }
    }

    static func item(_ l: MediaLibrary.LibraryItem) -> TVItem {
        switch l {
        case .movie(let m): movieItem(m)
        case .series(let s): seriesItem(s)
        }
    }

    static func movieItem(_ m: MovieListItem) -> TVItem {
        var badges: [String] = []
        let res = m.resolution.displayName
        if !res.isEmpty { badges.append(res) }
        if m.hdrType != .sdr { badges.append(m.hdrType.displayName) }
        return TVItem(id: "m\(m.id)", title: m.movie.title, originalTitle: m.movie.originalTitle, subtitle: m.movie.year.map(String.init),
                      image: m.movie.posterSource, backdrop: m.movie.heroBackdrop, wash: m.movie.posterSource, logo: m.movie.logo,
                      overview: m.movie.overview,
                      meta: [m.movie.year.map(String.init), formatRuntime(minutes: m.movie.runtime)].compactMap { $0 }.joined(separator: " · "),
                      badges: badges,
                      ratingText: formatRating(m.movie.rating),
                      progress: m.playback?.progress, watched: m.isWatched, isOffline: m.isOffline, dimmed: m.isOffline,
                      action: .openMovie(m.id),
                      detailAction: .openMovie(m.id))
    }

    static func seriesItem(_ s: SeriesListItem) -> TVItem {
        TVItem(id: "s\(s.id)", title: s.series.title, originalTitle: s.series.originalTitle, subtitle: "\(s.episodeCount) 集",
               image: s.series.posterSource, backdrop: s.series.heroBackdrop, wash: s.series.posterSource, logo: s.series.logo,
               overview: s.series.overview,
               meta: [s.series.year.map(String.init), "\(s.episodeCount) 集"].compactMap { $0 }.joined(separator: " · "),
               ratingText: formatRating(s.series.rating),
               watched: s.isWatched, unwatchedCount: s.unwatchedEpisodeCount, isOffline: s.isOffline, dimmed: s.isOffline,
               action: .openSeries(s.id),
               detailAction: .openSeries(s.id))
    }

    private static func formatRating(_ rating: Double?) -> String? {
        guard let rating, rating > 0 else { return nil }
        return String(format: "%.1f", rating)
    }

    private static func remaining(_ c: ContinueWatchingItem) -> String? {
        guard let p = c.playback, let d = p.duration, d > 0 else { return nil }
        return "剩余 \(formatTime(max(0, d - p.position)))"
    }

    // MARK: Detail screens

    static func movie(_ id: Int64) async -> Built {
        let model = AppModel.shared
        let scope = model.resolvedScope
        _ = await model.backend.enrichPresentation(.movie(id))
        guard let d = try? await model.store.movieDetail(id: id, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority) else { return Built(rows: []) }
        let ref = MediaItemRef.movie(id)
        let resume = d.playback.flatMap { !$0.isWatched && $0.position > 5 ? $0.position : nil }
        var buttons: [TVItem] = [
            TVItem(id: "play", title: resume.map { "继续播放 \(formatTime($0))" } ?? "播放", symbol: "play.fill", action: .play(ref, start: nil)),
        ]
        if resume != nil { buttons.append(TVItem(id: "restart", title: "从头播放", symbol: "arrow.counterclockwise", action: .play(ref, start: 0))) }
        buttons += toggles(ref, watched: d.playback?.isWatched ?? false, watchlisted: d.isWatchlisted, favorite: d.isFavorite,
                           trailer: d.movie.trailerURL.flatMap(URL.init(string:)))
        var rows = [TVRow(id: "buttons", title: nil, style: .buttons, items: buttons)]
        if !d.cast.isEmpty { rows.append(castRow(d.crew.filter { $0.role == .director } + d.cast)) }
        let ratings = await ratings(ref, base: d.movie.rating, source: d.movie.metadataSource)
        let header = TVHeader(title: d.movie.title, logo: d.movie.logo, backdrop: d.movie.heroBackdrop, wash: d.movie.posterSource,
                              heading: d.movie.tagline,
                              meta: [d.movie.year.map(String.init), formatRuntime(minutes: d.movie.runtime), d.genres.prefix(3).joined(separator: "、")]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  "),
                              badges: techBadges(for: d.versions.first(where: \.isPlayable)?.file ?? d.versions.first?.file, full: true),
                              overview: d.movie.overview, ratings: ratings)
        return Built(rows: rows, header: header)
    }

    static func series(_ id: Int64, season override: Int?) async -> Built {
        let model = AppModel.shared
        _ = await model.backend.enrichPresentation(.series(id))
        guard let d = try? await model.store.seriesDetail(id: id) else { return Built(rows: []) }
        let ref = MediaItemRef.series(id)
        let next = await model.nextEpisodeToPlay(seriesID: id)
        let season = override ?? next?.episode.seasonNumber ?? d.seasons.first?.season.seasonNumber ?? 1
        let resume = next?.playback.flatMap { $0.position > 5 && !$0.isWatched ? $0.position : nil }
        let allWatched = d.seasons.allSatisfy { $0.watchedEpisodeCount == $0.episodeCount }
        var buttons: [TVItem] = []
        if let next {
            let code = "S\(next.episode.seasonNumber)E\(next.episode.episodeNumber)"
            buttons.append(TVItem(id: "play", title: resume.map { "继续播放 \(code) · \(formatTime($0))" } ?? "播放 \(code)", symbol: "play.fill",
                                  action: .playEpisode(next.id, start: nil)))
            if resume != nil { buttons.append(TVItem(id: "restart", title: "从头播放", symbol: "arrow.counterclockwise", action: .playEpisode(next.id, start: 0))) }
        }
        buttons += toggles(ref, watched: allWatched, watchlisted: d.isWatchlisted, favorite: d.isFavorite, trailer: d.series.trailerURL.flatMap(URL.init(string:)))
        var rows = [TVRow(id: "buttons", title: nil, style: .buttons, items: buttons)]
        rows.append(TVRow(id: "seasons", title: nil, style: .pills, items: d.seasons.map { s in
            let n = s.season.seasonNumber
            return TVItem(id: "season-\(n)", title: n == 0 ? "特别篇" : "第 \(n) 季", selected: n == season, action: .season(seriesID: id, number: n))
        }))
        let scope = model.resolvedScope
        let episodes = (try? await model.store.episodes(seriesID: id, season: season, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)) ?? []
        let spoil = model.prefs.hideSpoilers
        rows.append(TVRow(id: "episodes-\(season)", title: nil, style: .landscape, items: episodes.map { e in
            let blurred = spoil && !e.isWatched
            let runtime = formatRuntime(minutes: e.episode.runtime) ?? e.versions.first?.file.duration.map(formatTime)
            let epMeta = ["S\(e.episode.seasonNumber)E\(e.episode.episodeNumber)", runtime, e.episode.airDate]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return TVItem(id: "e\(e.id)", title: "\(e.episode.episodeNumber). \(e.episode.title ?? e.episode.code)",
                          subtitle: [runtime, e.isAvailable ? nil : "不可用"].compactMap { $0 }.joined(separator: " · "),
                          image: e.episode.stillSource, backdrop: d.series.heroBackdrop, wash: d.series.posterSource,
                          overview: blurred ? "简介已隐藏（防剧透）" : e.episode.overview,
                          meta: epMeta,
                          badges: techBadges(for: e.versions.first(where: \.isPlayable)?.file ?? e.versions.first?.file, full: false),
                          progress: e.playback?.progress, watched: e.isWatched, isOffline: e.isOffline, blur: blurred,
                          dimmed: !e.isAvailable || e.isOffline,
                          action: e.isAvailable ? .playEpisode(e.id, start: nil) : .none)
        }))
        if !d.cast.isEmpty { rows.append(castRow(d.cast)) }
        let ratings = await ratings(ref, base: d.series.rating, source: d.series.metadataSource, season: season)
        let header = TVHeader(title: d.series.title, logo: d.series.logo, backdrop: d.series.heroBackdrop, wash: d.series.posterSource,
                              heading: next.map { "S\($0.episode.seasonNumber) • E\($0.episode.episodeNumber)" + ($0.episode.title.map { " - \($0)" } ?? "") },
                              meta: [d.series.year.map(String.init), "\(d.seasons.count) 季", d.genres.prefix(2).joined(separator: "、")]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  "),
                              badges: techBadges(for: next?.versions.first(where: \.isPlayable)?.file ?? next?.versions.first?.file, full: false),
                              overview: (spoil && !(next?.isWatched ?? true) && resume == nil) ? d.series.overview : (next?.episode.overview ?? d.series.overview),
                              ratings: ratings)
        let epIndex = episodes.firstIndex { $0.id == next?.id }
        var built = Built(rows: rows, header: header)
        if let epIndex { built.columnHints["episodes-\(season)"] = epIndex }
        return built
    }

    // MARK: Unified Sorting Helpers

    private static func compareTitle(_ a: String, _ b: String, ascending: Bool) -> Bool {
        let cmp = a.localizedStandardCompare(b)
        return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
    }

    private static func releaseKey(date: String?, year: Int?) -> String? {
        if let date, !date.isEmpty { return date }
        return year.map { String(format: "%04d-12-31", $0) }
    }

    private static func compareRelease(_ a: String?, _ b: String?, fallbackTitleA: String, fallbackTitleB: String, ascending: Bool) -> Bool {
        switch (a, b) {
        case let (la?, lb?) where la != lb:
            return ascending ? (la < lb) : (la > lb)
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            return fallbackTitleA.localizedStandardCompare(fallbackTitleB) == .orderedAscending
        }
    }

    private static func sortSeries(_ items: [SeriesListItem], by order: LibrarySortOrder, ascending: Bool) -> [SeriesListItem] {
        items.sorted { lhs, rhs in
            let titleA = lhs.series.sortTitle.isEmpty ? lhs.series.title : lhs.series.sortTitle
            let titleB = rhs.series.sortTitle.isEmpty ? rhs.series.title : rhs.series.sortTitle
            switch order {
            case .title:
                let cmp = titleA.localizedStandardCompare(titleB)
                if cmp != .orderedSame {
                    return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
                }
                let ya = lhs.series.year ?? 0
                let yb = rhs.series.year ?? 0
                if ya != yb { return ascending ? (ya < yb) : (ya > yb) }
                return lhs.id < rhs.id
            case .dateAdded:
                let da = lhs.lastEpisodeAddedAt ?? lhs.series.addedAt
                let db = rhs.lastEpisodeAddedAt ?? rhs.series.addedAt
                if da != db { return ascending ? (da < db) : (da > db) }
                return compareTitle(titleA, titleB, ascending: true)
            case .releaseDate:
                let ra = releaseKey(date: lhs.series.firstAirDate, year: lhs.series.year)
                let rb = releaseKey(date: rhs.series.firstAirDate, year: rhs.series.year)
                return compareRelease(ra, rb, fallbackTitleA: titleA, fallbackTitleB: titleB, ascending: ascending)
            }
        }
    }

    private static func sortLibraryItems(_ items: [MediaLibrary.LibraryItem], by order: LibrarySortOrder, ascending: Bool) -> [MediaLibrary.LibraryItem] {
        func meta(_ item: MediaLibrary.LibraryItem) -> (sortTitle: String, addedAt: Date, release: String?, year: Int) {
            switch item {
            case .movie(let m):
                let st = m.movie.sortTitle.isEmpty ? m.movie.title : m.movie.sortTitle
                return (st, m.movie.addedAt, releaseKey(date: m.movie.releaseDate, year: m.movie.year), m.movie.year ?? 0)
            case .series(let s):
                let st = s.series.sortTitle.isEmpty ? s.series.title : s.series.sortTitle
                return (st, s.lastEpisodeAddedAt ?? s.series.addedAt, releaseKey(date: s.series.firstAirDate, year: s.series.year), s.series.year ?? 0)
            }
        }
        return items.sorted { lhs, rhs in
            let a = meta(lhs)
            let b = meta(rhs)
            switch order {
            case .title:
                let cmp = a.sortTitle.localizedStandardCompare(b.sortTitle)
                if cmp != .orderedSame {
                    return ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
                }
                if a.year != b.year { return ascending ? (a.year < b.year) : (a.year > b.year) }
                return lhs.id < rhs.id
            case .dateAdded:
                if a.addedAt != b.addedAt { return ascending ? (a.addedAt < b.addedAt) : (a.addedAt > b.addedAt) }
                return compareTitle(a.sortTitle, b.sortTitle, ascending: true)
            case .releaseDate:
                return compareRelease(a.release, b.release, fallbackTitleA: a.sortTitle, fallbackTitleB: b.sortTitle, ascending: ascending)
            }
        }
    }

    static func techBadgesPublic(for file: MediaFile?, full: Bool) -> [String] {
        techBadges(for: file, full: full)
    }

    static func ratingsPublic(_ ref: MediaItemRef, base: Double?, source: String?, season: Int? = nil) async -> [HeroRating] {
        await ratings(ref, base: base, source: source, season: season)
    }

    private static func techBadges(for file: MediaFile?, full: Bool) -> [String] {
        guard let f = file else { return [] }
        var b = [ResolutionClass(width: f.width, height: f.height).displayName]
        if let h = f.hdrType, h != .sdr { b.append(h.displayName) }
        if full {
            if let a = f.audioCodec { b.append(a.uppercased()) }
            if let c = f.audioChannels { b.append(c >= 8 ? "7.1" : c >= 6 ? "5.1" : c == 2 ? "立体声" : "\(c)ch") }
        }
        return b
    }

    private static func toggles(_ ref: MediaItemRef, watched: Bool, watchlisted: Bool, favorite: Bool, trailer: URL?) -> [TVItem] {
        var b = [
            TVItem(id: "watched", title: watched ? "已观看" : "标为已观看", symbol: "eye", selected: watched, action: .watched(ref, !watched)),
            TVItem(id: "watchlist", title: watchlisted ? "已在稍后观看" : "稍后观看", symbol: watchlisted ? "bookmark.fill" : "bookmark", selected: watchlisted, action: .watchlist(ref, !watchlisted)),
        ]
        if let trailer { b.append(TVItem(id: "trailer", title: "预告片", symbol: "film", action: .trailer(trailer))) }
        b.append(TVItem(id: "favorite", title: favorite ? "已收藏" : "收藏", symbol: favorite ? "star.fill" : "star", selected: favorite, action: .favorite(ref, !favorite)))
        return b
    }

    private static func castRow(_ cast: [CastEntry]) -> TVRow {
        TVRow(id: "cast", title: "演职人员", style: .poster, items: cast.prefix(20).map { c in
            TVItem(id: "p\(c.person.id ?? 0)-\(c.role.rawValue)", title: c.person.name, subtitle: c.role == .director ? "导演" : c.character,
                   image: .remote(c.person.profileURL.flatMap(URL.init(string:))), action: .none)
        })
    }

    private static func ratings(_ ref: MediaItemRef, base: Double?, source: String?, season: Int? = nil) async -> [HeroRating] {
        let model = AppModel.shared
        let isSeries: Bool = { if case .movie = ref { false } else { true } }()
        guard model.prefs.showsRatings(series: isSeries) else { return [] }
        var b: [HeroRating] = []
        if let r = base, r > 0 {
            let tmdb = (source ?? "").lowercased().contains("tmdb")
            b.append(HeroRating(source: tmdb ? "tmdb" : "tvmaze", value: tmdb ? "\(Int((r * 10).rounded()))%" : String(format: "%.1f", r)))
        }
        var ext: [ExternalRating] = []
        if let q = await model.backend.ratingQuery(for: ref, season: season) { ext = await model.backend.externalRatings(q, sources: Set(model.prefs.ratingSources)) }
        return personalRating(ref) + mergeRatings(base: b, external: ext)
    }
}
