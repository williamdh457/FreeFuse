import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

/// Infuse PrePlayback page for a movie: backdrop, poster, facts, Play / Resume, versions, cast, extras, tech info.
struct MovieDetailView: View {
    let movieID: Int64
    @EnvironmentObject var model: AppModel
    @State private var detail: MovieDetail?
    @State private var selectedVersion: Int64?
    /// Every copy across disks/servers, sorted for the current source scope.
    @State private var versions: [MediaVersion] = []
    @State private var external: [ExternalRating] = []

    var body: some View {
        ScrollView {
            if let d = detail {
                VStack(alignment: .leading, spacing: 0) {
                    let resume = d.playback.flatMap { !$0.isWatched && $0.position > 5 ? $0.position : nil }
                    let offline = model.offlineReason(allVersions(d))
                    PrePlayHero(backdrop: d.movie.heroBackdrop, wash: d.movie.posterSource, logo: d.movie.logo,
                                title: d.movie.title,
                                heading: d.movie.tagline,
                                facts: facts(d), badges: badges(d),
                                overview: d.movie.overview, ratings: ratings(d),
                                playTitle: offline ?? (resume == nil ? "播放" : "继续播放"), playDetail: offline == nil ? resume.map(formatTime) : nil,
                                progress: resume.flatMap { r in currentVersion(d)?.file.duration.map { r / max($0, 1) } },
                                restart: resume == nil || offline != nil ? nil : { model.play(.movie(movieID), fileID: selectedVersion, startOverride: 0) },
                                play: { if let offline { model.lastError = offline + "。接回硬盘或恢复连接后即可播放。" } else { model.play(.movie(movieID), fileID: selectedVersion) } }) {
                        actions(d, resuming: resume != nil)
                    }
                    VStack(alignment: .leading, spacing: 30) {
                        if allVersions(d).count > 1 { VersionPicker(versions: allVersions(d), selection: $selectedVersion) }
                        if !d.cast.isEmpty { CastRow(cast: d.crew.filter { $0.role == .director } + d.cast) }
                        if !d.extras.isEmpty { ExtrasRow(extras: d.extras) }
                        if !shownCollections(d.collections).isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                SectionHeader(title: "所属合集")
                                HStack(spacing: 8) {
                                    ForEach(shownCollections(d.collections), id: \.id) { c in
                                        Button { model.path.append(.collection(c.id!, c.name)) } label: {
                                            Label(c.name, systemImage: "square.stack").font(.system(size: 13, weight: .medium))
                                                .padding(.horizontal, 12).padding(.vertical, 6).background(Color.primary.opacity(0.07), in: Capsule())
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                        if let v = currentVersion(d) { TechInfo(file: v.file) }
                    }
                    .padding(.horizontal, 44).padding(.top, 8).padding(.bottom, 40)
                }
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 300) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle(detail?.movie.title ?? "")
        .toolbar {
            if let d = detail {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { model.setFavorite(.movie(movieID), !d.isFavorite) } label: { Image(systemName: d.isFavorite ? "bookmark.fill" : "bookmark") }
                        .help(d.isFavorite ? "取消收藏" : "收藏")
                    Menu { LibraryItemMenu(ref: .movie(movieID), watched: d.playback?.isWatched ?? false, isFavorite: d.isFavorite) } label: { Image(systemName: "ellipsis") }
                        .help("更多")
                }
            }
        }
        .task(id: model.refreshToken) {
            detail = try? await model.store.movieDetail(id: movieID)
            versions = (try? await model.store.versions(of: .movie(movieID), prefer: model.resolvedScope.preferredSourceIDs)) ?? []
            if let s = selectedVersion, !versions.contains(where: { $0.file.id == s && $0.isPlayable }) { selectedVersion = nil }
        }
        .task(id: movieID) {
            if await model.backend.enrichPresentation(.movie(movieID)) { detail = try? await model.store.movieDetail(id: movieID) }
            if model.prefs.showsRatings(series: false), let q = await model.backend.ratingQuery(for: .movie(movieID)) { external = await model.backend.externalRatings(q, sources: Set(model.prefs.ratingSources)) }
        }
    }

    private func allVersions(_ d: MovieDetail) -> [MediaVersion] { versions.isEmpty ? d.versions : versions }

    private func currentVersion(_ d: MovieDetail) -> MediaVersion? {
        let all = allVersions(d)
        return all.first { $0.file.id == selectedVersion } ?? all.first(where: \.isPlayable) ?? all.first { !$0.file.isMissing } ?? all.first
    }

    private func facts(_ d: MovieDetail) -> [String] {
        var f: [String] = []
        if let y = d.movie.year { f.append(String(y)) }
        if let r = formatRuntime(minutes: d.movie.runtime) ?? currentVersion(d)?.file.duration.map({ formatRuntime(minutes: Int($0 / 60)) ?? "" }) { if !r.isEmpty { f.append(r) } }
        if !d.genres.isEmpty { f.append(d.genres.prefix(3).joined(separator: "、")) }
        return f
    }

    private func ratings(_ d: MovieDetail) -> [HeroRating] {
        guard model.prefs.showsRatings(series: false) else { return [] }
        var base: [HeroRating] = []
        if let r = d.movie.rating, r > 0 {
            let src = (d.movie.metadataSource ?? "tmdb").lowercased().contains("tvmaze") ? "tvmaze" : "tmdb"
            base.append(HeroRating(source: src, value: src == "tmdb" ? "\(Int((r * 10).rounded()))%" : String(format: "%.1f", r),
                                   url: src == "tmdb" ? d.movie.tmdbID.flatMap { URL(string: "https://www.themoviedb.org/movie/\($0)") } : nil))
        }
        return personalRating(.movie(movieID)) + mergeRatings(base: base, external: external)
    }

    private func badges(_ d: MovieDetail) -> [String] {
        guard let f = currentVersion(d)?.file else { return [] }
        var b: [String] = []
        b.append(ResolutionClass(width: f.width, height: f.height).displayName)
        if let h = f.hdrType, h != .sdr { b.append(h.displayName) }
        if let a = f.audioCodec { b.append(a.uppercased()) }
        if let c = f.audioChannels { b.append(c >= 8 ? "7.1" : c >= 6 ? "5.1" : c == 2 ? "立体声" : "\(c)ch") }
        return b
    }

    @ViewBuilder private func actions(_ d: MovieDetail, resuming: Bool) -> some View {
        let watched = d.playback?.isWatched ?? false
        HeroActionButtons(ref: .movie(movieID), watched: watched, isWatchlisted: d.isWatchlisted, isFavorite: d.isFavorite,
                          localTrailer: d.extras.first(where: { $0.kind == .trailer }), onlineTrailer: d.movie.trailerURL.flatMap(URL.init(string:)))
    }

    private func playExtra(_ e: Extra) {
        Task {
            if let playable = try? await model.backend.resolve(fileID: e.mediaFileID) { model.playURL(playable.url) }
        }
    }
}

struct CastRow: View {
    let cast: [CastEntry]
    @State private var selected: Person?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "演职人员")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(cast) { c in
                        Button { selected = c.person } label: {
                            CastTile(name: c.person.name, role: c.role == .director ? "导演" : c.character,
                                     imageURL: c.person.profileURL.flatMap(URL.init(string:)))
                        }
                        .buttonStyle(.plain)
                    }
                }.padding(.vertical, 2)
            }
        }
        .sheet(item: $selected) { p in PersonSheet(person: p) }
    }
}

struct ExtrasRow: View {
    let extras: [Extra]
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(title: "花絮与附加内容")
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 16) {
                    ForEach(extras, id: \.id) { e in
                        Button {
                            Task { if let p = try? await model.backend.resolve(fileID: e.mediaFileID) { model.playURL(p.url) } }
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.07)).frame(width: 240, height: 135)
                                    .overlay(Image(systemName: "play.fill").font(.system(size: 24)).foregroundStyle(.secondary))
                                Text(e.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                Text(Self.kindName(e.kind)).font(.system(size: 11)).foregroundStyle(.secondary)
                            }.frame(width: 240)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }
    static func kindName(_ k: ExtraKind) -> String {
        switch k {
        case .trailer: "预告片"; case .featurette: "特辑"; case .behindTheScenes: "幕后花絮"; case .deletedScene: "删减片段"
        case .interview: "采访"; case .scene: "片段"; case .short: "短片"; case .other: "其他"
        }
    }
}

struct TechInfo: View {
    let file: MediaFile
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "文件信息")
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                row("文件", file.fileName)
                row("容器", file.container?.uppercased())
                row("视频", [file.videoCodec?.uppercased(), file.width.flatMap { w in file.height.map { "\(w)×\($0)" } }, file.hdrType?.displayName].compactMap { $0 }.joined(separator: " · "))
                row("音频", [file.audioCodec?.uppercased(), file.audioChannels.map { "\($0) 声道" }].compactMap { $0 }.joined(separator: " · "))
                row("码率", file.bitRate.map { String(format: "%.1f Mbps", Double($0) / 1_000_000) })
                row("时长", file.duration.map(formatTime))
                row("大小", formatBytes(file.size))
            }
            .font(.system(size: 13))
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 12))
        }
    }
    @ViewBuilder private func row(_ k: String, _ v: String?) -> some View {
        if let v, !v.isEmpty { GridRow { Text(k).foregroundStyle(.secondary); Text(v).textSelection(.enabled) } }
    }
}

/// TV show page (Infuse): hero focused on the next episode, season pills, episode shelf, cast.
extension MovieDetailView {
    func shownCollections(_ list: [MediaLibrary.Collection]) -> [MediaLibrary.Collection] {
        list.filter { $0.tmdbCollectionID != nil ? model.prefs.groupMoviesIntoCollections : model.prefs.customCollections }
    }
}

struct SeriesDetailView: View {
    let seriesID: Int64
    @EnvironmentObject var model: AppModel
    @State private var detail: SeriesDetail?
    @State private var season: Int?
    @State private var episodes: [EpisodeListItem] = []
    @State private var next: EpisodeListItem?
    @State private var external: [ExternalRating] = []

    var body: some View {
        ScrollView {
            if let d = detail {
                VStack(alignment: .leading, spacing: 0) {
                    hero(d)
                    VStack(alignment: .leading, spacing: 30) {
                        VStack(alignment: .leading, spacing: 14) {
                            seasonBar(d)
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 18) {
                                        ForEach(episodes) { e in episodeCard(e).id(e.id) }
                                    }.padding(.vertical, 6).padding(.horizontal, 2)
                                }
                                .onChange(of: episodes) { _, eps in
                                    if let n = next, eps.contains(where: { $0.id == n.id }) { proxy.scrollTo(n.id, anchor: .leading) }
                                }
                            }
                        }
                        if !d.cast.isEmpty { CastRow(cast: d.cast) }
                    }
                    .padding(.horizontal, 44).padding(.top, 8).padding(.bottom, 40)
                }
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 300) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle(detail?.series.title ?? "")
        .toolbar {
            if let d = detail {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { model.setFavorite(.series(seriesID), !d.isFavorite) } label: { Image(systemName: d.isFavorite ? "bookmark.fill" : "bookmark") }
                        .help(d.isFavorite ? "取消收藏" : "收藏")
                    Menu { LibraryItemMenu(ref: .series(seriesID), watched: false, isFavorite: d.isFavorite) } label: { Image(systemName: "ellipsis") }
                        .help("更多")
                }
            }
        }
        .task(id: model.refreshToken) {
            detail = try? await model.store.seriesDetail(id: seriesID)
            next = await model.nextEpisodeToPlay(seriesID: seriesID)
            if season == nil { season = next?.episode.seasonNumber ?? detail?.seasons.first?.season.seasonNumber }
            await loadEpisodes()
        }
        .onChange(of: season) { _, _ in Task { await loadEpisodes() } }
        .task(id: seriesID) {
            if await model.backend.enrichPresentation(.series(seriesID)) { detail = try? await model.store.seriesDetail(id: seriesID) }
        }
        .task(id: "\(seriesID)-\(season ?? -1)") {
            // Douban rates every season separately: follow the season pill.
            guard model.prefs.showsRatings(series: true), let season else { return }
            if let q = await model.backend.ratingQuery(for: .series(seriesID), season: season) { external = await model.backend.externalRatings(q, sources: Set(model.prefs.ratingSources)) }
        }
    }

    @ViewBuilder private func hero(_ d: SeriesDetail) -> some View {
        let allWatched = d.seasons.allSatisfy { $0.watchedEpisodeCount == $0.episodeCount }
        let resume = next?.playback.flatMap { $0.position > 5 && !$0.isWatched ? $0.position : nil }
        let duration = next?.versions.first?.file.duration
        let offline = next == nil && episodes.contains(where: \.isOffline) ? model.offlineReason(episodes.flatMap(\.versions)) : nil
        PrePlayHero(backdrop: d.series.heroBackdrop, wash: d.series.posterSource, logo: d.series.logo, title: d.series.title,
                    heading: next.map { "S\($0.episode.seasonNumber) • E\($0.episode.episodeNumber)" + ($0.episode.title.map { " - \($0)" } ?? "") },
                    facts: heroFacts(d), badges: heroBadges(),
                    overview: next?.episode.overview ?? d.series.overview,
                    ratings: ratings(d),
                    playTitle: offline ?? (resume == nil ? "播放" : "继续播放"), playDetail: resume.map(formatTime),
                    progress: resume.flatMap { r in duration.map { r / max($0, 1) } },
                    spoiler: model.prefs.hideSpoilers && next?.episode.overview != nil && !(next?.isWatched ?? true) && resume == nil,
                    restart: next.flatMap { n in resume == nil ? nil : { model.play(.episode(n.id), startOverride: 0) } },
                    play: { if let next { playEpisode(next, in: episodes) } else if let offline { model.lastError = offline } }) {
            HeroActionButtons(ref: .series(seriesID), watched: allWatched, isWatchlisted: d.isWatchlisted, isFavorite: d.isFavorite,
                              localTrailer: d.extras.first(where: { $0.kind == .trailer }), onlineTrailer: d.series.trailerURL.flatMap(URL.init(string:)))
        }
    }

    private func heroFacts(_ d: SeriesDetail) -> [String] {
        var f: [String] = []
        if let n = next {
            if let r = formatRuntime(minutes: n.episode.runtime) ?? n.versions.first?.file.duration.flatMap({ formatRuntime(minutes: max(1, Int($0 / 60))) }) { f.append(r) }
            if let a = n.episode.airDate { f.append(a) }
        } else {
            if let y = d.series.year { f.append(String(y)) }
            f.append("\(d.seasons.count) 季")
        }
        if !d.genres.isEmpty { f.append(d.genres.prefix(2).joined(separator: "、")) }
        return f
    }

    private func heroBadges() -> [String] {
        guard let f = next?.versions.first?.file else { return [] }
        var b = [ResolutionClass(width: f.width, height: f.height).displayName]
        if let h = f.hdrType, h != .sdr { b.append(h.displayName) }
        return b
    }

    private func ratings(_ d: SeriesDetail) -> [HeroRating] {
        guard model.prefs.showsRatings(series: true) else { return [] }
        var base: [HeroRating] = []
        if let r = d.series.rating, r > 0 {
            let tmdb = (d.series.metadataSource ?? "").lowercased().contains("tmdb")
            base.append(HeroRating(source: tmdb ? "tmdb" : "tvmaze", value: tmdb ? "\(Int((r * 10).rounded()))%" : String(format: "%.1f", r),
                                   url: tmdb ? d.series.tmdbID.flatMap { URL(string: "https://www.themoviedb.org/tv/\($0)") }
                                             : d.series.tvmazeID.flatMap { URL(string: "https://www.tvmaze.com/shows/\($0)") }))
        }
        return personalRating(.series(seriesID)) + mergeRatings(base: base, external: external)
    }

    private func loadEpisodes() async {
        guard let season else { return }
        episodes = (try? await model.store.episodes(seriesID: seriesID, season: season)) ?? []
    }

    private func playEpisode(_ e: EpisodeListItem, in list: [EpisodeListItem]) {
        let rest = list.drop(while: { $0.id != e.id }).dropFirst().filter { $0.isAvailable && !$0.isOffline }.map { QueueItem.library(.episode($0.id), fileID: nil) }
        model.play(.episode(e.id), queue: rest)
    }

    private func episodeCard(_ e: EpisodeListItem) -> some View {
        EpisodeCard(still: e.episode.stillSource, number: e.episode.episodeNumber, title: e.episode.title ?? e.episode.code,
                    meta: [formatRuntime(minutes: e.episode.runtime) ?? e.versions.first?.file.duration.map(formatTime), e.episode.airDate].compactMap { $0 }.joined(separator: " · "),
                    overview: e.episode.overview, progress: e.playback?.progress, watched: e.isWatched, available: e.isAvailable, offline: e.isOffline,
                    spoiler: model.prefs.hideSpoilers && !e.isWatched, isNext: e.id == next?.id,
                    onPlay: { playEpisode(e, in: episodes) }, onInfo: { model.path.append(.episode(e.id)) })
        .contextMenu { LibraryItemMenu(ref: .episode(e.id), watched: e.isWatched) }
    }

    private func seasonBar(_ d: SeriesDetail) -> some View {
        HStack(spacing: 12) {
            PillPicker(options: d.seasons.map { ($0.season.seasonNumber, $0.season.seasonNumber == 0 ? "特别篇" : "第 \($0.season.seasonNumber) 季") }, selection: $season)
                .contextMenu {
                    if let season {
                        Button("本季标为已观看") { Task { try? await model.store.setSeasonWatched(seriesID: seriesID, season: season, watched: true); model.bump() } }
                        Button("本季标为未观看") { Task { try? await model.store.setSeasonWatched(seriesID: seriesID, season: season, watched: false); model.bump() } }
                    }
                }
            Spacer()
            if let s = d.seasons.first(where: { $0.season.seasonNumber == season }) {
                Text("\(s.watchedEpisodeCount)/\(s.episodeCount) 已观看").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }
}

struct EpisodeRow: View {
    let item: EpisodeListItem
    let allEpisodes: [EpisodeListItem]
    @EnvironmentObject var model: AppModel
    @State private var hover = false

    var body: some View {
        let spoiler = model.prefs.hideSpoilers && !item.isWatched
        Button {
            guard item.isAvailable && !item.isOffline else { return }
            let rest = allEpisodes.drop(while: { $0.id != item.id }).dropFirst().filter { $0.isAvailable && !$0.isOffline }.map { QueueItem.library(.episode($0.id), fileID: nil) }
            model.play(.episode(item.id), queue: rest)
        } label: {
            HStack(alignment: .top, spacing: 18) {
                ZStack(alignment: .topTrailing) {
                    ArtworkImage(source: item.episode.stillSource, placeholderSymbol: "play.rectangle", blur: spoiler)
                        .frame(width: 230, height: 130).clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(alignment: .bottom) { if let p = item.playback?.progress, p > 0.01, p < 0.99 { ProgressStrip(progress: p).padding(8) } }
                        .overlay { if hover && item.isAvailable { Image(systemName: "play.circle.fill").font(.system(size: 38)).foregroundStyle(.white) } }
                    if model.prefs.watchedIndicators { WatchBadge(watched: item.isWatched) }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("\(item.episode.episodeNumber). \(item.episode.title ?? item.episode.code)").font(.headline)
                        if !item.isAvailable { Text("不可用").font(.caption).foregroundStyle(.red) }
                        else if item.isOffline { Text("离线").font(.caption).foregroundStyle(.secondary) }
                    }
                    Text([item.episode.airDate, formatRuntime(minutes: item.episode.runtime) ?? item.versions.first?.file.duration.map(formatTime)].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    if let o = item.episode.overview, !o.isEmpty {
                        Text(spoiler ? "简介已隐藏（防剧透）" : o).font(.callout).foregroundStyle(spoiler ? .tertiary : .secondary).lineLimit(3)
                    }
                }
                Spacer()
            }.padding(.vertical, 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .contextMenu { LibraryItemMenu(ref: .episode(item.id), watched: item.isWatched) }
    }
}

/// Manual match correction (Infuse 编辑资料 › 重新匹配)。
struct RematchSheet: View {
    let ref: MediaItemRef
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var query = ""
    @State private var year = ""
    @State private var candidates: [MetadataCandidate] = []
    @State private var searching = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("编辑资料").font(.title2.bold())
            HStack {
                TextField("片名", text: $query).onSubmit(search)
                TextField("年份", text: $year).frame(width: 80)
                Button("搜索", action: search).keyboardShortcut(.defaultAction)
            }
            if searching { ProgressView() }
            if let message { Text(message).foregroundStyle(.secondary) }
            List(candidates) { c in
                Button { apply(c) } label: {
                    HStack(spacing: 10) {
                        ArtworkImage(source: .remote(c.posterURL)).frame(width: 40, height: 60).clipShape(RoundedRectangle(cornerRadius: 4))
                        VStack(alignment: .leading) {
                            Text(c.title + (c.year.map { " (\($0))" } ?? "")).font(.headline)
                            Text(c.provider.uppercased()).font(.caption).foregroundStyle(.secondary)
                            if let o = c.overview { Text(o).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
                        }
                    }
                }.buttonStyle(.plain)
            }.frame(minHeight: 260)
            HStack {
                Button("刷新资料") { Task { await refresh(); dismiss() } }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 560, height: 480)
        .task {
            switch ref {
            case .movie(let id): let d = try? await model.store.movieDetail(id: id); query = d?.movie.title ?? ""; year = d?.movie.year.map(String.init) ?? ""
            case .series(let id): let d = try? await model.store.seriesDetail(id: id); query = d?.series.title ?? ""
            case .episode: break
            }
        }
    }

    private func search() {
        searching = true; message = nil
        Task {
            let kind: MetadataKind = { if case .movie = ref { return .movie } else { return .series } }()
            candidates = await model.backend.metadata.searchCandidates(query, kind: kind, year: Int(year))
            if candidates.isEmpty { message = "没有找到候选结果（电影需要 TMDB API Key；剧集使用 TVmaze）。" }
            searching = false
        }
    }
    private func apply(_ c: MetadataCandidate) {
        Task {
            do { try await model.backend.metadata.apply(c, to: ref); model.bump(); dismiss() }
            catch { message = "应用失败：\(AppModel.describe(error))" }
        }
    }
    private func refresh() async {
        switch ref {
        case .movie(let id): _ = try? await model.backend.metadata.refreshMovie(id: id)
        case .series(let id): _ = try? await model.backend.metadata.refreshSeries(id: id)
        case .episode: break
        }
        model.bump()
    }
}
