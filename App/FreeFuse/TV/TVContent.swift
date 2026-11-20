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
            var rows = [keyboardRow()]
            let q = query.trimmingCharacters(in: .whitespaces)
            if !q.isEmpty {
                let results = (try? await store.search(q, limit: 60, scope: scope)) ?? []
                rows += grid(results.map { r in
                    TVItem(id: "q-\(r.id)", title: r.title, subtitle: r.year.map(String.init),
                           image: .library(r.ref, url: r.posterURL, path: r.posterPath),
                           meta: [r.kind == .movie ? "电影" : "电视节目", r.year.map(String.init)].compactMap { $0 }.joined(separator: " · "),
                           action: r.kind == .movie ? .openMovie(r.itemID) : .openSeries(r.itemID))
                }, id: "q")
            }
            return Built(rows: rows)
        case .tab(.settings):
            return Built(rows: settingsRows())
        case .tab(.home):
            var rows: [TVRow] = []
            let cw = (try? await store.continueWatching(limit: 20, scope: scope)) ?? []
            if !cw.isEmpty { rows.append(TVRow(id: "cw", title: "继续观看", style: .landscape, items: cw.map(item))) }
            let wl = (try? await store.watchlist(scope: scope)) ?? []
            if !wl.isEmpty { rows.append(TVRow(id: "wl", title: "稍后观看", style: .poster, items: wl.map(item))) }
            let rm = (try? await store.recentlyAddedMovies(limit: 20, scope: scope)) ?? []
            if !rm.isEmpty { rows.append(TVRow(id: "rm", title: "最近添加的电影", style: .poster, items: rm.map(movieItem))) }
            let rs = (try? await store.recentlyAddedSeries(limit: 20, scope: scope)) ?? []
            if !rs.isEmpty { rows.append(TVRow(id: "rs", title: "最近更新的剧集", style: .poster, items: rs.map(seriesItem))) }
            let fav = (try? await store.favorites(scope: scope)) ?? []
            if !fav.isEmpty { rows.append(TVRow(id: "fav", title: "收藏", style: .poster, items: fav.map(item))) }
            return Built(rows: rows)
        case .tab(.movies):
            // The movie wall is the iPod-style cover flow; the source pills above it narrow the scope.
            let all = (try? await store.movies(filter: MovieFilter(scope: scope), sort: .title, ascending: true)) ?? []
            return Built(rows: [sourceRow(),
                                TVRow(id: "mv", title: nil, style: .coverflow, items: all.map(movieItem))],
                         initialRow: 1, initialCol: 0)
        case .tab(.shows):
            let all = (try? await store.allSeries(scope: scope)) ?? []
            return Built(rows: grid(all.map(seriesItem), id: "tv"))
        case .tab(.watchlist):
            return Built(rows: grid(((try? await store.watchlist(scope: scope)) ?? []).map(item), id: "wl"))
        case .tab(.favorites):
            return Built(rows: grid(((try? await store.favorites(scope: scope)) ?? []).map(item), id: "fav"))
        case .movie(let id):
            return await movie(id)
        case .series(let id):
            return await series(id, season: seasonOverride[id])
        }
    }

    // MARK: Source pills

    /// "全部来源" plus one pill per library / share. The same `LibraryScope` the desktop switcher
    /// writes, so choosing a source in TV mode is the same state the rest of the app sees.
    static func sourceRow() -> TVRow {
        let model = AppModel.shared
        var items: [TVItem] = [
            TVItem(id: "scope-all", title: "全部来源", symbol: "square.stack.3d.up",
                   selected: model.scope == .all, action: .scope(.all))
        ]

        // Group the library rows by connection so a multi-library server also gets an "all libraries"
        // choice. Shares and cloud drives have a single entry.
        var grouped: [UUID: [LibraryScopeEntry]] = [:]
        for entry in model.scopeEntries { grouped[entry.connectionID, default: []].append(entry) }
        let ordered = model.sources.filter { grouped[$0.id] != nil }

        for source in ordered {
            let entries = (grouped[source.id] ?? []).sorted { $0.name < $1.name }
            let offline = model.availability[source.id]?.isOffline == true
            let suffix = offline ? "（离线）" : ""
            if source.kind.isMediaServer, entries.count > 1 {
                let scope = LibraryScope.connection(source.id)
                items.append(TVItem(id: "scope-conn-\(source.id)", title: source.displayName + " · 全部" + suffix,
                                   symbol: source.symbol, selected: model.scope == scope, action: .scope(scope)))
                for entry in entries {
                    let scope = LibraryScope.library(source.id, entry.libraryID)
                    items.append(TVItem(id: "scope-\(entry.sourceID)", title: entry.name + suffix,
                                       symbol: "folder", selected: model.scope == scope, action: .scope(scope)))
                }
            } else {
                let scope = LibraryScope.connection(source.id)
                items.append(TVItem(id: "scope-conn-\(source.id)", title: source.displayName + suffix,
                                   symbol: source.symbol, selected: model.scope == scope, action: .scope(scope)))
            }
        }
        return TVRow(id: "sources", title: nil, style: .pills, items: items)
    }

    // MARK: Search keyboard / settings

    /// tvOS-style single-row keyboard: voice first, then letters, digits and editing keys.
    static func keyboardRow() -> TVRow {
        var keys = [TVItem(id: "k-voice", title: "语音", symbol: "mic.fill", action: .voice)]
        keys += "abcdefghijklmnopqrstuvwxyz0123456789".map { c in TVItem(id: "k-\(c)", title: String(c), action: .key(String(c))) }
        keys += [TVItem(id: "k-space", title: "空格", symbol: "space", action: .key(" ")),
                 TVItem(id: "k-del", title: "删除", symbol: "delete.left", action: .backspace),
                 TVItem(id: "k-clear", title: "清空", symbol: "xmark", action: .clearQuery)]
        return TVRow(id: "keys", title: nil, style: .keys, items: keys)
    }

    static func settingsRows() -> [TVRow] {
        let p = AppModel.shared.prefs
        func row(_ id: String, _ title: String, _ value: String, _ action: TVAction) -> TVRow {
            TVRow(id: "set-\(id)", title: nil, style: .setting, items: [TVItem(id: id, title: title, subtitle: value, action: action)])
        }
        let remote = RemoteInput.shared.hidAccess ? "已连接" : "未授权输入监控（主页/返回/菜单键不可用）"
        let mic = VoiceDictation.miRemoteHelperRunning() ? "遥控器麦克风（MiRemote）" : "Mac 麦克风（MiRemote 未运行）"
        return [
            row("ratings", "显示外部评分", p.showExternalRatings ? "开" : "关", .setting("ratings")),
            row("spoilers", "防剧透（隐藏未看剧集简介）", p.hideSpoilers ? "开" : "关", .setting("spoilers")),
            row("watched", "显示已观看标记", p.watchedIndicators ? "开" : "关", .setting("watched")),
            row("resume", "打开看过一半的视频", [.ask: "每次询问", .resume: "自动继续", .restart: "从头播放"][p.resumeMode] ?? "", .setting("resume")),
            row("shape", "电影封面形状", TVMode.shared.coverShape.title, .setting("shape")),
            row("remote", "遥控器", remote, .none),
            row("mic", "语音输入", mic, .none),
            row("exit", "退出 TV 模式", "", .exitTV),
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
        case "shape":
            let all = TVCoverShape.allCases
            TVMode.shared.coverShape = all[((all.firstIndex(of: TVMode.shared.coverShape) ?? 0) + 1) % all.count]
        default: break
        }
    }

    // MARK: Items

    static func item(_ c: ContinueWatchingItem) -> TVItem {
        switch c.content {
        case .movie(let m):
            return TVItem(id: "cw-m\(m.id ?? 0)", title: m.title, subtitle: c.isUpNext ? "下一部" : remaining(c),
                          image: m.heroBackdrop ?? m.posterSource, backdrop: m.heroBackdrop, logo: m.logo, overview: m.overview,
                          meta: m.year.map(String.init), progress: c.isUpNext ? nil : c.playback?.progress, action: .play(c.ref, start: nil))
        case .episode(let e, let s):
            return TVItem(id: "cw-e\(e.id ?? 0)", title: s.title, subtitle: "S\(e.seasonNumber) • E\(e.episodeNumber)" + (e.title.map { " - \($0)" } ?? ""),
                          image: e.stillSource, backdrop: s.heroBackdrop, logo: s.logo, overview: e.overview,
                          meta: c.isUpNext ? "下一集" : remaining(c), progress: c.isUpNext ? nil : c.playback?.progress,
                          action: .playEpisode(e.id ?? -1, start: nil))
        }
    }

    static func item(_ l: MediaLibrary.LibraryItem) -> TVItem {
        switch l {
        case .movie(let m): movieItem(m)
        case .series(let s): seriesItem(s)
        }
    }

    static func movieItem(_ m: MovieListItem) -> TVItem {
            TVItem(id: "m\(m.id)", title: m.movie.title, subtitle: m.movie.year.map(String.init), image: m.movie.posterSource,
                          backdrop: m.movie.heroBackdrop, logo: m.movie.logo, overview: m.movie.overview,
                          meta: [m.movie.year.map(String.init), formatRuntime(minutes: m.movie.runtime)].compactMap { $0 }.joined(separator: " · "),
                          progress: m.playback?.progress, action: .openMovie(m.id))
    }

    static func seriesItem(_ s: SeriesListItem) -> TVItem {
            TVItem(id: "s\(s.id)", title: s.series.title, subtitle: "\(s.episodeCount) 集", image: s.series.posterSource,
                          backdrop: s.series.heroBackdrop, logo: s.series.logo, overview: s.series.overview,
                          meta: [s.series.year.map(String.init), "\(s.episodeCount) 集"].compactMap { $0 }.joined(separator: " · "),
                          action: .openSeries(s.id))
    }

    static func grid(_ items: [TVItem], id: String, columns: Int = 6) -> [TVRow] {
        stride(from: 0, to: items.count, by: columns).map { i in
            TVRow(id: "\(id)-\(i)", title: nil, style: .poster, items: Array(items[i..<min(i + columns, items.count)]))
        }
    }

    private static func remaining(_ c: ContinueWatchingItem) -> String? {
        guard let p = c.playback, let d = p.duration, d > 0 else { return nil }
        return "剩余 \(formatTime(max(0, d - p.position)))"
    }

    // MARK: Detail screens

    static func movie(_ id: Int64) async -> Built {
        let backend = AppModel.shared.backend
        _ = await backend.enrichPresentation(.movie(id))
        guard let d = try? await AppModel.shared.store.movieDetail(id: id) else { return Built(rows: []) }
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
        let header = TVHeader(title: d.movie.title, logo: d.movie.logo, backdrop: d.movie.heroBackdrop, heading: d.movie.tagline,
                              meta: [d.movie.year.map(String.init), formatRuntime(minutes: d.movie.runtime), d.genres.prefix(3).joined(separator: "、")]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  "),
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
        let episodes = (try? await model.store.episodes(seriesID: id, season: season)) ?? []
        let spoil = model.prefs.hideSpoilers
        rows.append(TVRow(id: "episodes-\(season)", title: nil, style: .landscape, items: episodes.map { e in
            TVItem(id: "e\(e.id)", title: "\(e.episode.episodeNumber). \(e.episode.title ?? e.episode.code)",
                   subtitle: [formatRuntime(minutes: e.episode.runtime) ?? e.versions.first?.file.duration.map(formatTime), e.isAvailable ? nil : "不可用"]
                    .compactMap { $0 }.joined(separator: " · "),
                   image: e.episode.stillSource, backdrop: d.series.heroBackdrop, overview: spoil && !e.isWatched ? "简介已隐藏（防剧透）" : e.episode.overview,
                   progress: e.playback?.progress, dimmed: !e.isAvailable, action: e.isAvailable ? .playEpisode(e.id, start: nil) : .none)
        }))
        if !d.cast.isEmpty { rows.append(castRow(d.cast)) }
        let ratings = await ratings(ref, base: d.series.rating, source: d.series.metadataSource, season: season)
        let header = TVHeader(title: d.series.title, logo: d.series.logo, backdrop: d.series.heroBackdrop,
                              heading: next.map { "S\($0.episode.seasonNumber) • E\($0.episode.episodeNumber)" + ($0.episode.title.map { " - \($0)" } ?? "") },
                              meta: [d.series.year.map(String.init), "\(d.seasons.count) 季", d.genres.prefix(2).joined(separator: "、")]
                                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  "),
                              overview: (spoil && !(next?.isWatched ?? true) && resume == nil) ? d.series.overview : (next?.episode.overview ?? d.series.overview),
                              ratings: ratings)
        let epIndex = episodes.firstIndex { $0.id == next?.id }
        var built = Built(rows: rows, header: header)
        if let epIndex { built.columnHints["episodes-\(season)"] = epIndex }
        return built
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
        return mergeRatings(base: b, external: ext)
    }
}

