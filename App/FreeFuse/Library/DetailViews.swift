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
    @State private var ensuredDetailsFileIDs: Set<Int64> = []

    var body: some View {
        ScrollView {
            if let d = detail {
                VStack(alignment: .leading, spacing: 0) {
                    let resume = d.playback.flatMap { !$0.isWatched && $0.position > 5 ? $0.position : nil }
                    let currentVer = currentVersion(d)
                    let currentFileID = currentVer?.file.id
                    let versionDownloaded = model.offlineDownload(for: .movie(movieID), fileID: currentFileID)
                    let canPlayOffline = selectedVersion != nil
                        ? (versionDownloaded != nil)
                        : (model.offlineDownload(for: .movie(movieID)) != nil)
                    let offline = canPlayOffline
                        ? nil
                        : model.offlineReason(selectedVersion != nil ? (currentVer.map { [$0] } ?? []) : allVersions(d))
                    PrePlayHero(backdrop: d.movie.heroBackdrop, wash: d.movie.posterSource, logo: d.movie.logo,
                                title: d.movie.title,
                                heading: d.movie.tagline,
                                facts: facts(d), badges: badges(d, downloaded: versionDownloaded != nil),
                                overview: d.movie.overview, ratings: ratings(d),
                                playTitle: offline ?? (resume == nil ? "播放" : "继续播放"), playDetail: offline == nil ? resume.map(formatTime) : nil,
                                progress: resume.flatMap { r in currentVer?.file.duration.map { r / max($0, 1) } },
                                playDisabled: offline != nil,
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
                    Button { model.setFavorite(.movie(movieID), !d.isFavorite) } label: { Image(systemName: d.isFavorite ? "star.fill" : "star") }
                        .help(d.isFavorite ? "取消收藏" : "收藏")
                    Menu {
                        let currentVer = currentVersion(d)
                        let currentFileID = currentVer?.file.id
                        let currentNonLocal = currentVer.map { $0.isPlayable && $0.sourceKind != .local } ?? false
                        let currentDownloaded = model.offlineDownload(for: .movie(movieID), fileID: currentFileID) != nil
                        if currentNonLocal, !currentDownloaded {
                            Button("下载到本机") { model.downloadMovie(movieID: movieID, fileID: currentFileID) }
                            Divider()
                        }
                        LibraryItemMenu(ref: .movie(movieID), watched: d.playback?.isWatched ?? false, isFavorite: d.isFavorite, canManageFile: allVersions(d).contains(where: \.isPlayable))
                    } label: { Image(systemName: "ellipsis") }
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
        }
        .task(id: "\(movieID)-\(selectedVersion ?? -1)-\(detail?.movie.id ?? -1)") {
            guard let d = detail, let file = currentVersion(d)?.file, let fid = file.id,
                  file.probeState == "deferred", !ensuredDetailsFileIDs.contains(fid) else { return }
            ensuredDetailsFileIDs.insert(fid)
            if (try? await model.backend.ensureTechnicalDetails(fileID: fid)) != nil {
                detail = try? await model.store.movieDetail(id: movieID)
                versions = (try? await model.store.versions(of: .movie(movieID), prefer: model.resolvedScope.preferredSourceIDs)) ?? []
            }
        }
        .task(id: "\(movieID)-\(model.prefs.showExternalRatings)-\(model.prefs.ratingSources.joined(separator: ","))") {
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

    private func badges(_ d: MovieDetail, downloaded: Bool = false) -> [String] {
        var b: [String] = []
        if downloaded { b.append("已下载（离线可用）") }
        guard let f = currentVersion(d)?.file else { return b }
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
        let currentVer = currentVersion(d)
        let currentFileID = currentVer?.file.id
        let downloaded = model.offlineDownload(for: .movie(movieID), fileID: currentFileID)
        let activeDL = model.activeDownload(for: .movie(movieID), fileID: currentFileID)
        let currentNonLocal = currentVer.map { $0.isPlayable && $0.sourceKind != .local } ?? false
        if downloaded != nil {
            CircleButton(symbol: "checkmark.circle.fill", help: "该版本已下载（离线可用），点击查看下载", active: true) {
                model.route = .downloads
            }
        } else if activeDL != nil {
            CircleButton(symbol: "arrow.down.circle.fill", help: "该版本正在下载到本机，点击查看进度", active: true) {
                model.route = .downloads
            }
        } else if currentNonLocal {
            CircleButton(symbol: "arrow.down.circle", help: "下载当前版本到本机") {
                model.downloadMovie(movieID: movieID, fileID: currentFileID)
            }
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
    /// `nil` = 全部（聚合）；non-nil = 聚焦本季中的单个来源（仍显示全季，缺失集提示切源或切回聚合）。
    @State private var selectedSourceID: Int64? = nil
    @State private var ensuredDetailsFileIDs: Set<Int64> = []

    init(seriesID: Int64, initialSeason: Int? = nil) {
        self.seriesID = seriesID
        _season = State(initialValue: initialSeason)
    }

    private struct SeasonSourceSummary: Identifiable, Hashable {
        let id: Int64
        let name: String
        let symbol: String
        let episodeCount: Int
        let isOnline: Bool
    }

    private var seasonSources: [SeasonSourceSummary] {
        var counts: [Int64: Int] = [:]
        var meta: [Int64: (name: String, symbol: String, online: Bool)] = [:]
        for e in episodes {
            var seenInEp = Set<Int64>()
            for v in e.versions where !v.file.isMissing {
                let sid = v.file.sourceID
                if seenInEp.insert(sid).inserted { counts[sid, default: 0] += 1 }
                if let existing = meta[sid] {
                    if v.isPlayable && !existing.online {
                        meta[sid] = (existing.name, existing.symbol, true)
                    }
                } else {
                    meta[sid] = (model.sourceLabel(for: v), model.symbol(for: v), v.isPlayable)
                }
            }
        }
        return counts.compactMap { sid, count in
            guard let m = meta[sid] else { return nil }
            return SeasonSourceSummary(id: sid, name: m.name, symbol: m.symbol, episodeCount: count, isOnline: m.online)
        }.sorted { a, b in
            if a.isOnline != b.isOnline { return a.isOnline }
            if a.episodeCount != b.episodeCount { return a.episodeCount > b.episodeCount }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            if let d = detail {
                VStack(alignment: .leading, spacing: 0) {
                    hero(d)
                    VStack(alignment: .leading, spacing: 30) {
                        VStack(alignment: .leading, spacing: 14) {
                            seasonBar(d)
                            if seasonSources.count >= 2 {
                                sourceBar
                            }
                            ScrollViewReader { proxy in
                                ScrollView(.horizontal, showsIndicators: false) {
                                    LazyHStack(alignment: .top, spacing: 18) {
                                        ForEach(episodes) { e in episodeCard(e, series: d.series).id(e.id) }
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
                    Button { model.setFavorite(.series(seriesID), !d.isFavorite) } label: { Image(systemName: d.isFavorite ? "star.fill" : "star") }
                        .help(d.isFavorite ? "取消收藏" : "收藏")
                    Menu { LibraryItemMenu(ref: .series(seriesID), watched: allWatched(d), isFavorite: d.isFavorite, canManageFile: false, isOffline: next == nil && episodes.contains(where: \.isOffline)) } label: { Image(systemName: "ellipsis") }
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
        .task(id: "\(seriesID)-\(season ?? -1)-\(model.prefs.showExternalRatings)-\(model.prefs.ratingSources.joined(separator: ","))") {
            // Douban rates every season separately: follow the season pill.
            guard model.prefs.showsRatings(series: true), let season else { return }
            if let q = await model.backend.ratingQuery(for: .series(seriesID), season: season) { external = await model.backend.externalRatings(q, sources: Set(model.prefs.ratingSources)) }
        }
    }

    private func allWatched(_ d: SeriesDetail) -> Bool {
        !d.seasons.isEmpty && d.seasons.allSatisfy { $0.watchedEpisodeCount == $0.episodeCount }
    }

    private func defaultVersion(for e: EpisodeListItem, scopedVersions: [MediaVersion]) -> MediaVersion? {
        if selectedSourceID == nil, let preferred = model.resolvedScope.preferredSourceIDs,
           let match = scopedVersions.first(where: { $0.isPlayable && preferred.contains($0.file.sourceID) }) {
            return match
        }
        return scopedVersions.first(where: \.isPlayable) ?? scopedVersions.first
    }

    @ViewBuilder private func hero(_ d: SeriesDetail) -> some View {
        let watchedAll = allWatched(d)
        let resume = next?.playback.flatMap { $0.position > 5 && !$0.isWatched ? $0.position : nil }
        let preferredVersion = next.flatMap { n in
            let available = n.versions.filter { !$0.file.isMissing }
            let scoped = selectedSourceID.map { sid in available.filter { $0.file.sourceID == sid } } ?? available
            return defaultVersion(for: n, scopedVersions: scoped)
        }
        let duration = preferredVersion?.file.duration
        let nextDownloaded = next.map { model.isDownloaded(episodeID: $0.id) } ?? false
        let offline = (!nextDownloaded && next == nil && episodes.contains(where: \.isOffline)) ? model.offlineReason(episodes.flatMap(\.versions)) : nil
        PrePlayHero(backdrop: d.series.heroBackdrop, wash: d.series.posterSource, logo: d.series.logo, title: d.series.title,
                    heading: next.map { "S\($0.episode.seasonNumber) • E\($0.episode.episodeNumber)" + ($0.episode.title.map { " - \($0)" } ?? "") },
                    facts: heroFacts(d, version: preferredVersion), badges: heroBadges(version: preferredVersion, downloaded: nextDownloaded),
                    overview: next?.episode.overview ?? d.series.overview,
                    ratings: ratings(d),
                    playTitle: offline ?? (resume == nil ? "播放" : "继续播放"), playDetail: resume.map(formatTime),
                    progress: resume.flatMap { r in duration.map { r / max($0, 1) } },
                    playDisabled: next == nil || offline != nil,
                    spoiler: model.prefs.hideSpoilers && next?.episode.overview != nil && !(next?.isWatched ?? true) && resume == nil,
                    restart: next.flatMap { n in resume == nil ? nil : { playEpisode(n, explicitVersion: selectedSourceID != nil ? preferredVersion : nil, start: 0) } },
                    play: { if let next { playEpisode(next, explicitVersion: selectedSourceID != nil ? preferredVersion : nil) } else if let offline { model.lastError = offline } }) {
            HeroActionButtons(ref: .series(seriesID), watched: watchedAll, isWatchlisted: d.isWatchlisted, isFavorite: d.isFavorite,
                              localTrailer: d.extras.first(where: { $0.kind == .trailer }), onlineTrailer: d.series.trailerURL.flatMap(URL.init(string:)))
        }
    }

    private func heroFacts(_ d: SeriesDetail, version: MediaVersion?) -> [String] {
        var f: [String] = []
        if let n = next {
            if let r = formatRuntime(minutes: n.episode.runtime) ?? version?.file.duration.flatMap({ formatRuntime(minutes: max(1, Int($0 / 60))) }) { f.append(r) }
            if let a = n.episode.airDate { f.append(a) }
        } else {
            if let y = d.series.year { f.append(String(y)) }
            f.append("\(d.seasons.count) 季")
        }
        if !d.genres.isEmpty { f.append(d.genres.prefix(2).joined(separator: "、")) }
        return f
    }

    private func heroBadges(version: MediaVersion?, downloaded: Bool = false) -> [String] {
        var b: [String] = []
        if downloaded { b.append("已下载（离线可用）") }
        guard let f = version?.file else { return b }
        b.append(ResolutionClass(width: f.width, height: f.height).displayName)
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
        if let sid = selectedSourceID, !seasonSources.contains(where: { $0.id == sid }) {
            selectedSourceID = nil
        }
        if let file = next?.versions.first(where: { !$0.file.isMissing })?.file,
           let fid = file.id,
           file.probeState == "deferred",
           !ensuredDetailsFileIDs.contains(fid) {
            ensuredDetailsFileIDs.insert(fid)
            if (try? await model.backend.ensureTechnicalDetails(fileID: fid)) != nil {
                episodes = (try? await model.store.episodes(seriesID: seriesID, season: season)) ?? episodes
                next = await model.nextEpisodeToPlay(seriesID: seriesID)
            }
        }
    }

    private func playEpisode(_ e: EpisodeListItem, explicitVersion: MediaVersion? = nil, start: Double? = nil) {
        let preferredSourceID = explicitVersion?.file.sourceID ?? selectedSourceID
        let explicitFileID: Int64? = explicitVersion?.file.id
            ?? (selectedSourceID.flatMap { sid in e.versions.first(where: { $0.file.sourceID == sid && $0.isPlayable })?.file.id })
        Task {
            let rest = await model.followingEpisodes(after: e.id, preferredSourceID: preferredSourceID)
            model.play(.episode(e.id), fileID: explicitFileID, preferredSourceID: preferredSourceID,
                       startOverride: start, queue: rest)
        }
    }

    private var sourceBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                sourcePill(title: "全部（聚合）", count: episodes.count, symbol: "square.stack.3d.up",
                           online: nil, selected: selectedSourceID == nil) {
                    selectedSourceID = nil
                }
                ForEach(seasonSources) { src in
                    sourcePill(title: src.isOnline ? src.name : "\(src.name)（离线）", count: src.episodeCount,
                               symbol: src.symbol, online: src.isOnline, selected: selectedSourceID == src.id) {
                        selectedSourceID = src.id
                    }
                }
            }.padding(.vertical, 2)
        }
    }

    private func sourcePill(title: String, count: Int, symbol: String, online: Bool?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let online {
                    Circle().fill(online ? Color.green : Color.secondary.opacity(0.6)).frame(width: 6, height: 6)
                }
                Image(systemName: symbol).font(.system(size: 11, weight: .medium))
                Text(title).font(.system(size: 12, weight: selected ? .semibold : .medium)).lineLimit(1)
                Text("\(count)集").font(.system(size: 11)).foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.85)) : AnyShapeStyle(.secondary))
            }
            .padding(.horizontal, 11).padding(.vertical, 5.5)
            .foregroundStyle(selected ? .white : .primary)
            .background(selected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Color.primary.opacity(0.06)), in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? Color.clear : Color.primary.opacity(0.08), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
    }

    private func episodeCard(_ e: EpisodeListItem, series: Series) -> some View {
        let allVersions = e.versions.filter { !$0.file.isMissing }
        let scopedVersions = selectedSourceID.map { sid in allVersions.filter { $0.file.sourceID == sid } } ?? allVersions
        let missingInSource = selectedSourceID != nil && !allVersions.isEmpty && scopedVersions.isEmpty
        let activeVersion = defaultVersion(for: e, scopedVersions: scopedVersions)
        let epDownloaded = model.isDownloaded(episodeID: e.id)
        let epHasNonLocal = allVersions.contains { $0.isPlayable && $0.sourceKind != .local }
        let cardOffline: Bool = {
            if epDownloaded { return false }
            if missingInSource { return false }
            if selectedSourceID != nil { return !allVersions.isEmpty && !(activeVersion?.isPlayable ?? false) }
            return e.isOffline
        }()
        let multiSourceSeason = seasonSources.count >= 2
        let canManage = !missingInSource && !cardOffline && model.canManageFile(for: activeVersion)

        return EpisodeCard(still: e.episode.stillSource, fallbacks: [series.backdropSource, series.posterSource],
                           number: e.episode.episodeNumber, title: e.episode.title ?? e.episode.code,
                           placeholderTitle: series.title,
                           meta: [formatRuntime(minutes: e.episode.runtime) ?? activeVersion?.file.duration.map(formatTime), e.episode.airDate].compactMap { $0 }.joined(separator: " · "),
                           overview: e.episode.overview, progress: e.playback?.progress, watched: e.isWatched,
                           available: e.isAvailable, offline: cardOffline, missingInSource: missingInSource,
                           spoiler: model.prefs.hideSpoilers && !e.isWatched, isNext: e.id == next?.id,
                           onPlay: {
                               if epDownloaded {
                                   playEpisode(e)
                               } else if selectedSourceID != nil {
                                   if let v = activeVersion, v.isPlayable { playEpisode(e, explicitVersion: v) }
                                   else { model.path.append(.episode(e.id)) }
                               } else if !e.isOffline {
                                   playEpisode(e)
                               } else {
                                   model.path.append(.episode(e.id))
                               }
                           },
                           onInfo: { model.path.append(.episode(e.id)) }) {
            VStack(alignment: .leading, spacing: 4) {
                if epDownloaded {
                    Label("已下载（离线可用）", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                episodeSourceFooter(e, allVersions: allVersions, scopedVersions: scopedVersions,
                                    activeVersion: activeVersion, missingInSource: missingInSource,
                                    multiSourceSeason: multiSourceSeason)
            }
        }
        .contextMenu {
            if epHasNonLocal {
                if epDownloaded {
                    Label("已下载（离线可用）", systemImage: "checkmark.circle.fill")
                    Button("查看下载管理") { model.route = .downloads }
                } else {
                    Button("下载到本机") { model.downloadEpisode(episodeID: e.id) }
                }
                Divider()
            }
            if allVersions.count > 1 {
                Menu("选择来源播放") {
                    ForEach(allVersions) { v in
                        Button { playEpisode(e, explicitVersion: v) } label: {
                            Label(versionMenuTitle(v), systemImage: model.symbol(for: v))
                        }
                        .disabled(!v.isPlayable)
                    }
                }
                Divider()
            }
            if missingInSource {
                Button("切回全部来源（聚合）") { selectedSourceID = nil }
                Divider()
            }
            LibraryItemMenu(ref: .episode(e.id), watched: e.isWatched,
                            canManageFile: canManage, isOffline: cardOffline,
                            fileID: canManage ? activeVersion?.file.id : nil)
        }
    }

    @ViewBuilder
    private func episodeSourceFooter(_ e: EpisodeListItem, allVersions: [MediaVersion], scopedVersions: [MediaVersion],
                                     activeVersion: MediaVersion?, missingInSource: Bool, multiSourceSeason: Bool) -> some View {
        if missingInSource {
            let otherPlayable = allVersions.filter(\.isPlayable)
            HStack(spacing: 6) {
                if otherPlayable.count == 1, let alt = otherPlayable.first {
                    Button { playEpisode(e, explicitVersion: alt) } label: {
                        Label("去 \(model.sourceLabel(for: alt)) 播放", systemImage: "play.fill")
                            .font(.system(size: 11, weight: .semibold)).lineLimit(1)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Theme.accent.opacity(0.16), in: Capsule())
                            .foregroundStyle(Theme.accent)
                    }.buttonStyle(.plain)
                } else if otherPlayable.count > 1 {
                    Menu {
                        ForEach(otherPlayable) { v in
                            Button { playEpisode(e, explicitVersion: v) } label: {
                                Label(versionMenuTitle(v), systemImage: model.symbol(for: v))
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.triangle.branch").font(.system(size: 10, weight: .semibold))
                            Text("切换来源播放 (\(otherPlayable.count))").font(.system(size: 11, weight: .semibold)).lineLimit(1)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Theme.accent.opacity(0.16), in: Capsule())
                        .foregroundStyle(Theme.accent)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                } else {
                    Text("其他来源均离线").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Button { selectedSourceID = nil } label: {
                    Text("切回聚合")
                        .font(.system(size: 11, weight: .medium))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                        .foregroundStyle(.secondary)
                }.buttonStyle(.plain)
            }
            .padding(.top, 2)
        } else if let primary = activeVersion, (selectedSourceID == nil && (multiSourceSeason || allVersions.count > 1)) || scopedVersions.count > 1 {
            let choices = selectedSourceID == nil ? allVersions : scopedVersions
            if choices.count > 1 {
                Menu {
                    ForEach(choices) { v in
                        Button { playEpisode(e, explicitVersion: v) } label: {
                            Label(versionMenuTitle(v), systemImage: model.symbol(for: v))
                        }
                        .disabled(!v.isPlayable)
                    }
                    Divider()
                    Button("查看所有版本与文件信息…") { model.path.append(.episode(e.id)) }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: model.symbol(for: primary)).font(.system(size: 10)).foregroundStyle(Theme.accent)
                        Text("\(model.sourceLabel(for: primary)) · \(model.versionQuality(primary))")
                            .font(.system(size: 11, weight: .medium)).lineLimit(1)
                        Text("+\(choices.count - 1)")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.accent)
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .padding(.top, 2)
            } else {
                HStack(spacing: 4) {
                    Image(systemName: model.symbol(for: primary)).font(.system(size: 10))
                        .foregroundStyle(primary.isPlayable ? Theme.accent : .secondary)
                    Text("\(model.sourceLabel(for: primary)) · \(model.versionQuality(primary))")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.horizontal, 8).padding(.vertical, 3.5)
                .background(Color.primary.opacity(0.05), in: Capsule())
                .padding(.top, 2)
            }
        }
    }

    private func versionMenuTitle(_ v: MediaVersion) -> String {
        var parts = [model.sourceLabel(for: v), model.versionQuality(v)]
        if v.file.size > 0 { parts.append(formatBytes(v.file.size)) }
        if !v.isPlayable { parts.append("离线") }
        return parts.joined(separator: " · ")
    }

    private func seasonBar(_ d: SeriesDetail) -> some View {
        let nonLocalEpisodes = episodes.filter { ep in
            ep.versions.contains { $0.isPlayable && $0.sourceKind != .local }
        }
        let allSeasonDownloaded = !nonLocalEpisodes.isEmpty && nonLocalEpisodes.allSatisfy { model.isDownloaded(episodeID: $0.id) }
        return HStack(spacing: 12) {
            PillPicker(options: d.seasons.map { ($0.season.seasonNumber, $0.season.seasonNumber == 0 ? "特别篇" : "第 \($0.season.seasonNumber) 季") }, selection: $season)
                .contextMenu {
                    if let season {
                        if !nonLocalEpisodes.isEmpty && !allSeasonDownloaded {
                            Button("下载整季") { model.downloadSeason(seriesID: seriesID, season: season) }
                            Divider()
                        }
                        Button("本季标为已观看") { Task { try? await model.store.setSeasonWatched(seriesID: seriesID, season: season, watched: true); model.bump() } }
                        Button("本季标为未观看") { Task { try? await model.store.setSeasonWatched(seriesID: seriesID, season: season, watched: false); model.bump() } }
                    }
                }
            if let season, !nonLocalEpisodes.isEmpty {
                if allSeasonDownloaded {
                    Button { model.route = .downloads } label: {
                        Label("本季已离线", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 11).padding(.vertical, 5.5)
                            .background(Theme.accent.opacity(0.14), in: Capsule())
                            .foregroundStyle(Theme.accent)
                    }.buttonStyle(.plain)
                } else {
                    Button { model.downloadSeason(seriesID: seriesID, season: season) } label: {
                        Label("下载整季", systemImage: "arrow.down.circle")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 11).padding(.vertical, 5.5)
                            .background(Color.primary.opacity(0.07), in: Capsule())
                    }.buttonStyle(.plain)
                }
            }
            Spacer()
            if let s = d.seasons.first(where: { $0.season.seasonNumber == season }) {
                Text("\(s.watchedEpisodeCount)/\(s.episodeCount) 已观看").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
    }
}

/// Manual match correction (Infuse 编辑资料 › 重新匹配)。
struct RematchSheet: View {
    let ref: MediaItemRef
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) var dismiss
    @State private var activeRef: MediaItemRef?
    @State private var kind: MetadataKind = .movie
    @State private var query = ""
    @State private var year = ""
    @State private var candidates: [MetadataCandidate] = []
    @State private var searching = false
    @State private var message: String?

    private var currentRef: MediaItemRef { activeRef ?? ref }

    private var currentKind: MetadataKind {
        if case .movie = currentRef { return .movie }
        return .series
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("编辑资料").font(.title2.bold())
                Spacer()
                Picker("类型", selection: $kind) {
                    Text("电影").tag(MetadataKind.movie)
                    Text("剧集").tag(MetadataKind.series)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            HStack {
                TextField(kind == .movie ? "片名" : "剧名", text: $query).onSubmit(search)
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
            case .movie(let id):
                activeRef = ref
                kind = .movie
                let d = try? await model.store.movieDetail(id: id)
                query = d?.movie.title ?? ""
                year = d?.movie.year.map(String.init) ?? ""
            case .series(let id):
                activeRef = ref
                kind = .series
                let d = try? await model.store.seriesDetail(id: id)
                query = d?.series.title ?? ""
                year = d?.series.year.map(String.init) ?? ""
            case .episode(let id):
                kind = .series
                let d = try? await model.store.episodeDetail(id: id)
                if let sid = d?.series.id {
                    activeRef = .series(sid)
                } else {
                    activeRef = ref
                }
                query = d?.series.title ?? ""
                year = d?.series.year.map(String.init) ?? ""
            }
        }
        .onChange(of: kind) { _, _ in
            candidates = []
            message = nil
        }
    }

    private func search() {
        searching = true; message = nil
        Task {
            candidates = await model.backend.metadata.searchCandidates(query, kind: kind, year: Int(year))
            if candidates.isEmpty { message = "没有找到候选结果（电影需要 TMDB API Key；剧集可使用 Bangumi 或 TVmaze）。" }
            searching = false
        }
    }
    private func apply(_ c: MetadataCandidate) {
        Task {
            do {
                let baseRef = currentRef
                let target: MediaItemRef
                let needsReclassify: Bool
                if case .episode = baseRef {
                    needsReclassify = true
                } else {
                    needsReclassify = kind != currentKind
                }
                if needsReclassify {
                    target = try await model.store.reclassify(baseRef, to: kind)
                    activeRef = target
                    model.bump()
                } else {
                    target = baseRef
                }
                try await model.backend.metadata.apply(c, to: target)
                model.bump()
                dismiss()
            } catch {
                message = "应用失败：\(AppModel.describe(error))"
            }
        }
    }
    private func refresh() async {
        switch currentRef {
        case .movie(let id): _ = try? await model.backend.metadata.refreshMovie(id: id)
        case .series(let id): _ = try? await model.backend.metadata.refreshSeries(id: id)
        case .episode(let id):
            if let sid = try? await model.store.episodeDetail(id: id)?.series.id {
                _ = try? await model.backend.metadata.refreshSeries(id: sid)
            }
        }
        model.bump()
    }
}
