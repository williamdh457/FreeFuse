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
    @State private var probingFileID: Int64? = nil

    var body: some View {
        ScrollView {
            if let d = detail {
                VStack(alignment: .leading, spacing: 0) {
                    let resume = d.playback.flatMap { !$0.isWatched && $0.position > 5 ? $0.position : nil }
                    let effectiveSelected = effectiveSelectedVersion(d)
                    let effectiveSelectedID = effectiveSelected?.file.id
                    let currentVer = currentVersion(d)
                    let currentFileID = currentVer?.file.id
                    let versionDownloaded = model.offlineDownload(for: .movie(movieID), fileID: currentFileID)
                    let canPlayOffline = effectiveSelectedID != nil
                        ? (versionDownloaded != nil)
                        : (model.offlineDownload(for: .movie(movieID)) != nil)
                    let offline = canPlayOffline
                        ? nil
                        : model.offlineReason(effectiveSelected.map { [$0] } ?? allVersions(d))
                    let playableNow = canPlayOffline || allVersions(d).contains(where: { !$0.file.isMissing })
                    let loadingTech = currentVer?.isPlayable == true && currentFileID != nil && probingFileID == currentFileID && currentVer?.file.probeState == "deferred"
                    PrePlayHero(backdrop: d.movie.heroBackdrop, wash: d.movie.posterSource, logo: d.movie.logo,
                                title: d.movie.title,
                                heading: d.movie.tagline,
                                facts: facts(d), badges: badges(d, downloaded: versionDownloaded != nil),
                                loadingBadges: loadingTech,
                                overview: d.movie.overview, ratings: ratings(d),
                                playTitle: !playableNow ? "不可用" : offline ?? (resume == nil ? "播放" : "继续播放"),
                                playDetail: (playableNow && offline == nil) ? resume.map(formatTime) : nil,
                                progress: resume.flatMap { r in currentVer?.file.duration.map { r / max($0, 1) } },
                                playDisabled: !playableNow || offline != nil,
                                restart: (resume == nil || !playableNow || offline != nil) ? nil : { playMovie(d, start: 0) },
                                play: { if let offline { model.lastError = offline + "。接回硬盘或恢复连接后即可播放。" } else if playableNow { playMovie(d, start: nil) } }) {
                        actions(d)
                    }
                    VStack(alignment: .leading, spacing: 30) {
                        if visibleVersions(d).count > 1 {
                            VersionPicker(versions: visibleVersions(d), selection: $selectedVersion, isDownloaded: isVersionDownloaded)
                        }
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
                        if let v = currentVersion(d) { TechInfo(file: v.file, isLoadingDetails: v.isPlayable && v.file.id != nil && probingFileID == v.file.id && v.file.probeState == "deferred") }
                    }
                    .padding(.horizontal, 44).padding(.top, 8).padding(.bottom, 40)
                }
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 300) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .heroPageChrome()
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
            let scope = model.resolvedScope
            async let d = try? model.store.movieDetail(id: movieID, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
            async let v = (try? model.store.versions(of: .movie(movieID), prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)) ?? []
            let (loadedDetail, loadedVersions) = await (d, v)
            detail = loadedDetail
            versions = loadedVersions
            if let s = selectedVersion, !loadedVersions.contains(where: { $0.file.id == s && isEffectivelyPlayable($0) }) { selectedVersion = nil }
        }
        .task(id: movieID) {
            if await model.backend.enrichPresentation(.movie(movieID)) {
                let scope = model.resolvedScope
                detail = try? await model.store.movieDetail(id: movieID, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
            }
        }
        .task(id: "\(movieID)-\(detail.flatMap { currentVersion($0)?.file.id } ?? -1)-\(detail.flatMap { currentVersion($0)?.isPlayable } == true ? 1 : 0)") {
            guard let d = detail, let ver = currentVersion(d), ver.isPlayable,
                  let fid = ver.file.id, ver.file.probeState == "deferred",
                  !ensuredDetailsFileIDs.contains(fid) else { return }
            let indicatorTask = Task {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                probingFileID = fid
            }
            defer {
                indicatorTask.cancel()
                if probingFileID == fid { probingFileID = nil }
            }
            let result = try? await model.backend.ensureTechnicalDetails(fileID: fid)
            guard !Task.isCancelled else { return }
            ensuredDetailsFileIDs.insert(fid)
            if result != nil {
                let scope = model.resolvedScope
                async let refreshedDetail = try? model.store.movieDetail(id: movieID, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
                async let refreshedVersions = try? model.store.versions(of: .movie(movieID), prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
                let (d2, v2) = await (refreshedDetail, refreshedVersions)
                guard !Task.isCancelled else { return }
                if let d2 { detail = d2 }
                if let v2 { versions = v2 }
            }
        }
        .task(id: "\(movieID)-\(model.prefs.showExternalRatings)-\(model.prefs.ratingSources.joined(separator: ","))") {
            if model.prefs.showsRatings(series: false), let q = await model.backend.ratingQuery(for: .movie(movieID)) { external = await model.backend.externalRatings(q, sources: Set(model.prefs.ratingSources)) }
        }
        .onChange(of: model.downloadItems) { _, _ in
            if let d = detail, selectedVersion != nil, effectiveSelectedVersion(d) == nil {
                selectedVersion = nil
            }
        }
    }

    private func allVersions(_ d: MovieDetail) -> [MediaVersion] { versions.isEmpty ? d.versions : versions }

    private func isVersionDownloaded(_ v: MediaVersion) -> Bool {
        model.offlineDownload(for: .movie(movieID), fileID: v.file.id) != nil
    }

    private func isEffectivelyPlayable(_ v: MediaVersion) -> Bool {
        v.isPlayable || isVersionDownloaded(v)
    }

    /// Hide offline copies when at least one online or locally downloaded copy exists.
    private func visibleVersions(_ d: MovieDetail) -> [MediaVersion] {
        let all = allVersions(d).filter { !$0.file.isMissing }
        let usable = all.filter(isEffectivelyPlayable)
        return usable.isEmpty ? all : usable
    }

    private func effectiveSelectedVersion(_ d: MovieDetail) -> MediaVersion? {
        guard let sid = selectedVersion else { return nil }
        return visibleVersions(d).first { $0.file.id == sid && isEffectivelyPlayable($0) }
    }

    private func currentVersion(_ d: MovieDetail) -> MediaVersion? {
        if let explicit = effectiveSelectedVersion(d) { return explicit }
        let all = allVersions(d)
        return all.first(where: isEffectivelyPlayable) ?? all.first { !$0.file.isMissing } ?? all.first
    }

    private func playMovie(_ d: MovieDetail, start: Double?) {
        let effectiveSelected = effectiveSelectedVersion(d)
        let currentVer = currentVersion(d)
        let currentFileID = currentVer?.file.id
        let download = model.offlineDownload(for: .movie(movieID), fileID: currentFileID)
            ?? (effectiveSelected == nil ? model.offlineDownload(for: .movie(movieID)) : nil)
        if let dl = download, !(currentVer?.isPlayable ?? false) {
            model.playDownload(dl, startOverride: start)
        } else {
            model.play(.movie(movieID), fileID: effectiveSelected?.file.id, startOverride: start)
        }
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
        if f.width != nil || f.height != nil {
            b.append(ResolutionClass(width: f.width, height: f.height).displayName)
        }
        if let h = f.hdrType, h != .sdr { b.append(h.displayName) }
        if let a = f.audioCodec { b.append(a.uppercased()) }
        if let c = f.audioChannels { b.append(c >= 8 ? "7.1" : c >= 6 ? "5.1" : c == 2 ? "立体声" : "\(c)ch") }
        return b
    }

    @ViewBuilder private func actions(_ d: MovieDetail) -> some View {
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
    var isLoadingDetails = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "文件信息")
            Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
                row("文件", file.fileName)
                row("容器", file.container?.uppercased())
                let resolution = file.width.flatMap { w in file.height.map { "\(w)×\($0)" } }
                let hdrDisplay: String? = {
                    guard let hdr = file.hdrType else { return nil }
                    if file.probeState == "deferred" { return nil }
                    if hdr == .sdr && file.videoCodec == nil && resolution == nil { return nil }
                    return hdr.displayName
                }()
                let videoSpec = [file.videoCodec?.uppercased(), resolution, hdrDisplay].compactMap { $0 }.joined(separator: " · ")
                let audioSpec = [file.audioCodec?.uppercased(), file.audioChannels.map { "\($0) 声道" }].compactMap { $0 }.joined(separator: " · ")
                if !videoSpec.isEmpty {
                    row("视频", videoSpec)
                } else if isLoadingDetails {
                    GridRow { Text("视频").foregroundStyle(.secondary); SubtleSpecBar(width: 140) }
                }
                if !audioSpec.isEmpty {
                    row("音频", audioSpec)
                } else if isLoadingDetails {
                    GridRow { Text("音频").foregroundStyle(.secondary); SubtleSpecBar(width: 96) }
                }
                row("码率", file.bitRate.map { String(format: "%.1f Mbps", Double($0) / 1_000_000) })
                row("时长", file.duration.map(formatTime))
                row("大小", formatBytes(file.size))
            }
            .animation(.easeInOut(duration: 0.25), value: isLoadingDetails)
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
    @State private var probingFileID: Int64? = nil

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
        let priorityMap: [Int64: Int] = {
            var map: [Int64: Int] = [:]
            for (idx, sid) in model.resolvedScope.sourcePriority.enumerated() where map[sid] == nil {
                map[sid] = idx
            }
            return map
        }()
        let all = counts.compactMap { sid, count -> SeasonSourceSummary? in
            guard let m = meta[sid] else { return nil }
            return SeasonSourceSummary(id: sid, name: m.name, symbol: m.symbol, episodeCount: count, isOnline: m.online)
        }.sorted { a, b in
            if a.isOnline != b.isOnline { return a.isOnline }
            let pa = priorityMap[a.id] ?? Int.max
            let pb = priorityMap[b.id] ?? Int.max
            if pa != pb { return pa < pb }
            if a.episodeCount != b.episodeCount { return a.episodeCount > b.episodeCount }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        // Hide offline sources whenever at least one online source exists for this season.
        let online = all.filter(\.isOnline)
        return online.isEmpty ? all : online
    }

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
        .heroPageChrome()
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
            async let dTask = try? model.store.seriesDetail(id: seriesID)
            async let nTask = model.nextEpisodeToPlay(seriesID: seriesID)
            let (loadedDetail, loadedNext) = await (dTask, nTask)
            guard !Task.isCancelled else { return }
            let targetSeason = season ?? loadedNext?.episode.seasonNumber ?? loadedDetail?.seasons.first?.season.seasonNumber
            let loadedEpisodes: [EpisodeListItem]?
            if let s = targetSeason {
                let scope = model.resolvedScope
                loadedEpisodes = (try? await model.store.episodes(seriesID: seriesID, season: s, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)) ?? []
            } else {
                loadedEpisodes = nil
            }
            guard !Task.isCancelled else { return }
            detail = loadedDetail
            next = loadedNext
            if season == nil {
                season = targetSeason
                if let loadedEpisodes { episodes = loadedEpisodes }
            } else if season == targetSeason, let loadedEpisodes {
                episodes = loadedEpisodes
            }
        }
        .task(id: season) {
            await loadEpisodes()
        }
        .task(id: seriesID) {
            async let presentationUpdated = model.backend.enrichPresentation(.series(seriesID))
            async let episodesBackfilled = model.backend.ensureSeriesEpisodeMetadataIfNeeded(seriesID: seriesID)
            let (pres, epMeta) = await (presentationUpdated, episodesBackfilled)
            guard !Task.isCancelled else { return }
            if epMeta {
                model.bump()
            } else if pres {
                detail = try? await model.store.seriesDetail(id: seriesID)
            }
        }
        .task(id: "\(seriesID)-\(season ?? -1)-\(model.prefs.showExternalRatings)-\(model.prefs.ratingSources.joined(separator: ","))") {
            // Douban rates every season separately: follow the season pill.
            guard model.prefs.showsRatings(series: true), let season else { return }
            if let q = await model.backend.ratingQuery(for: .series(seriesID), season: season) { external = await model.backend.externalRatings(q, sources: Set(model.prefs.ratingSources)) }
        }
        .task(id: "\(seriesID)-\(heroPreferredVersion().display?.file.id ?? -1)-\(heroPreferredVersion().display?.isPlayable == true ? 1 : 0)") {
            guard let ver = heroPreferredVersion().display, ver.isPlayable,
                  let fid = ver.file.id, ver.file.probeState == "deferred",
                  !ensuredDetailsFileIDs.contains(fid) else { return }
            let indicatorTask = Task {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                probingFileID = fid
            }
            defer {
                indicatorTask.cancel()
                if probingFileID == fid { probingFileID = nil }
            }
            let result = try? await model.backend.ensureTechnicalDetails(fileID: fid)
            guard !Task.isCancelled else { return }
            ensuredDetailsFileIDs.insert(fid)
            if result != nil {
                if let s = season {
                    let scope = model.resolvedScope
                    let refreshed = try? await model.store.episodes(seriesID: seriesID, season: s, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
                    guard !Task.isCancelled else { return }
                    if season == s, let refreshed {
                        episodes = refreshed
                    }
                }
                let refreshedNext = await model.nextEpisodeToPlay(seriesID: seriesID)
                guard !Task.isCancelled else { return }
                if let refreshedNext { next = refreshedNext }
            }
        }
    }

    /// Active source filter; automatically falls back to `nil` (aggregated) whenever the source
    /// switcher is hidden (≤ 1 online source or all offline) or the selected source is absent.
    private var effectiveSourceID: Int64? {
        guard let sid = selectedSourceID else { return nil }
        let sources = seasonSources
        guard sources.count >= 2, sources.contains(where: \.isOnline),
              sources.contains(where: { $0.id == sid }) else { return nil }
        return sid
    }

    private func heroPreferredVersion() -> (scoped: MediaVersion?, display: MediaVersion?, missingInSource: Bool) {
        guard let n = next else { return (nil, nil, false) }
        let available = n.versions.filter { !$0.file.isMissing }
        if let sid = effectiveSourceID {
            let scoped = available.filter { $0.file.sourceID == sid }
            if scoped.isEmpty && !available.isEmpty {
                return (nil, defaultVersion(for: n, scopedVersions: available), true)
            }
            let ver = defaultVersion(for: n, scopedVersions: scoped)
            return (ver, ver, false)
        }
        let ver = defaultVersion(for: n, scopedVersions: available)
        return (ver, ver, false)
    }

    private func allWatched(_ d: SeriesDetail) -> Bool {
        !d.seasons.isEmpty && d.seasons.allSatisfy { $0.watchedEpisodeCount == $0.episodeCount }
    }

    private func defaultVersion(for e: EpisodeListItem, scopedVersions: [MediaVersion]) -> MediaVersion? {
        if effectiveSourceID == nil, let preferred = model.resolvedScope.preferredSourceIDs,
           let match = scopedVersions.first(where: { $0.isPlayable && preferred.contains($0.file.sourceID) }) {
            return match
        }
        if effectiveSourceID == nil, !model.resolvedScope.sourcePriority.isEmpty {
            let playable = scopedVersions.filter(\.isPlayable)
            for sid in model.resolvedScope.sourcePriority {
                if let match = playable.first(where: { $0.file.sourceID == sid }) {
                    return match
                }
            }
        }
        return scopedVersions.first(where: \.isPlayable) ?? scopedVersions.first
    }

    @ViewBuilder private func hero(_ d: SeriesDetail) -> some View {
        let watchedAll = allWatched(d)
        let resume = next?.playback.flatMap { $0.position > 5 && !$0.isWatched ? $0.position : nil }
        let resolved = heroPreferredVersion()
        let preferredVersion = resolved.scoped
        let displayVersion = resolved.display
        let nextMissingInSource = resolved.missingInSource
        let duration = displayVersion?.file.duration
        let nextDownload = next.flatMap { model.offlineDownload(for: .episode($0.id)) }
        let nextDownloaded = nextDownload != nil
        let nextBlockedBySource = nextMissingInSource && !nextDownloaded
        let useNextOfflineDownload = nextDownload != nil && (nextMissingInSource || !(displayVersion?.isPlayable ?? false) || (effectiveSourceID != nil && !(preferredVersion?.isPlayable ?? false)))
        let offline = (!nextDownloaded && next == nil && episodes.contains(where: \.isOffline)) ? model.offlineReason(episodes.flatMap(\.versions)) : nil
        let loadingTech = displayVersion?.isPlayable == true && displayVersion?.file.id != nil && probingFileID == displayVersion?.file.id && displayVersion?.file.probeState == "deferred"
        let playTitle: String = {
            if nextBlockedBySource { return "此来源无此集" }
            if nextMissingInSource && nextDownloaded { return resume == nil ? "播放（已下载）" : "继续播放" }
            return offline ?? (resume == nil ? "播放" : "继续播放")
        }()
        let playDisabled = next == nil || offline != nil || nextBlockedBySource
        PrePlayHero(backdrop: d.series.heroBackdrop, wash: d.series.posterSource, logo: d.series.logo, title: d.series.title,
                    heading: next.map { "S\($0.episode.seasonNumber) • E\($0.episode.episodeNumber)" + ($0.episode.title.map { " - \($0)" } ?? "") },
                    facts: heroFacts(d, version: displayVersion), badges: heroBadges(version: displayVersion, downloaded: nextDownloaded),
                    loadingBadges: loadingTech,
                    overview: next?.episode.overview ?? d.series.overview,
                    ratings: ratings(d),
                    playTitle: playTitle, playDetail: nextBlockedBySource ? nil : resume.map(formatTime),
                    progress: resume.flatMap { r in duration.map { r / max($0, 1) } },
                    playDisabled: playDisabled,
                    spoiler: model.prefs.hideSpoilers && next?.episode.overview != nil && !(next?.isWatched ?? true) && resume == nil,
                    restart: next.flatMap { n in
                        (resume == nil || nextBlockedBySource) ? nil : {
                            if useNextOfflineDownload, let dl = nextDownload {
                                playDownloadedEpisode(n, download: dl, start: 0)
                            } else {
                                playEpisode(n, explicitVersion: (effectiveSourceID != nil && !nextMissingInSource) ? preferredVersion : nil, start: 0)
                            }
                        }
                    },
                    play: {
                        guard !nextBlockedBySource else { return }
                        if let next {
                            if useNextOfflineDownload, let dl = nextDownload {
                                playDownloadedEpisode(next, download: dl)
                            } else {
                                playEpisode(next, explicitVersion: (effectiveSourceID != nil && !nextMissingInSource) ? preferredVersion : nil)
                            }
                        } else if let offline { model.lastError = offline }
                    },
                    playAccessory: { sourceSwitcherButton }) {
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
        if f.width != nil || f.height != nil {
            b.append(ResolutionClass(width: f.width, height: f.height).displayName)
        }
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
        guard let targetSeason = season else { return }
        let scope = model.resolvedScope
        let loaded = (try? await model.store.episodes(seriesID: seriesID, season: targetSeason, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)) ?? []
        guard !Task.isCancelled, season == targetSeason else { return }
        episodes = loaded
    }

    private func playEpisode(_ e: EpisodeListItem, explicitVersion: MediaVersion? = nil, start: Double? = nil) {
        let preferredSourceID = explicitVersion?.file.sourceID ?? effectiveSourceID
        let explicitFileID: Int64? = explicitVersion?.file.id
            ?? (effectiveSourceID.flatMap { sid in e.versions.first(where: { $0.file.sourceID == sid && $0.isPlayable })?.file.id })
        Task {
            let rest = await model.followingEpisodes(after: e.id, preferredSourceID: preferredSourceID)
            model.play(.episode(e.id), fileID: explicitFileID, preferredSourceID: preferredSourceID,
                       startOverride: start, queue: rest)
        }
    }

    private func playDownloadedEpisode(_ e: EpisodeListItem, download: DownloadItem, start: Double? = nil) {
        let preferredSourceID = effectiveSourceID
        Task {
            let rest = await model.followingEpisodes(after: e.id, preferredSourceID: preferredSourceID)
            model.playDownload(download, startOverride: start, queue: rest)
        }
    }

    /// 50×50 frosted round dropdown beside PlayCapsule; hidden when ≤ 1 online source is available.
    @ViewBuilder
    private var sourceSwitcherButton: some View {
        let sources = seasonSources
        if sources.count >= 2, sources.contains(where: \.isOnline) {
            let active = effectiveSourceID.flatMap { sid in sources.first(where: { $0.id == sid }) }
            PlayAccessoryCircleMenu(
                symbol: active?.symbol ?? "square.stack.3d.up",
                help: active.map { "来源：\($0.name)（点击切换）" } ?? "来源：全部（聚合）（点击切换）",
                active: active != nil
            ) {
                Button { selectedSourceID = nil } label: {
                    Label("全部（聚合） · \(episodes.count) 集",
                          systemImage: effectiveSourceID == nil ? "checkmark" : "square.stack.3d.up")
                }
                Divider()
                ForEach(sources) { src in
                    Button { selectedSourceID = src.id } label: {
                        Label("\(src.name) · \(src.episodeCount) 集",
                              systemImage: effectiveSourceID == src.id ? "checkmark" : src.symbol)
                    }
                }
            }
        }
    }

    private func episodeCard(_ e: EpisodeListItem, series: Series) -> some View {
        let allVersions = e.versions.filter { !$0.file.isMissing }
        let onlineVersions = allVersions.filter(\.isPlayable)
        let visibleVersions = onlineVersions.isEmpty ? allVersions : onlineVersions
        let scopedVersions = effectiveSourceID.map { sid in visibleVersions.filter { $0.file.sourceID == sid } } ?? visibleVersions
        let missingInSource = effectiveSourceID != nil && !visibleVersions.isEmpty && scopedVersions.isEmpty
        let activeVersion = defaultVersion(for: e, scopedVersions: scopedVersions)
        let epDownload = model.offlineDownload(for: .episode(e.id))
        let epDownloaded = epDownload != nil
        let epHasNonLocal = allVersions.contains { $0.isPlayable && $0.sourceKind != .local }
        let cardOffline: Bool = {
            if epDownloaded { return false }
            if missingInSource { return false }
            if effectiveSourceID != nil { return !allVersions.isEmpty && !(activeVersion?.isPlayable ?? false) }
            return e.isOffline
        }()
        let cardMissingInSource = missingInSource && !epDownloaded
        let canManage = !missingInSource && !cardOffline && model.canManageFile(for: activeVersion)

        return EpisodeCard(still: e.episode.stillSource, fallbacks: [series.backdropSource, series.posterSource],
                           number: e.episode.episodeNumber, title: e.episode.title ?? e.episode.code,
                           placeholderTitle: series.title,
                           meta: [formatRuntime(minutes: e.episode.runtime) ?? activeVersion?.file.duration.map(formatTime), e.episode.airDate].compactMap { $0 }.joined(separator: " · "),
                           overview: e.episode.overview, progress: e.playback?.progress, watched: e.isWatched,
                           available: e.isAvailable || epDownloaded, offline: cardOffline, missingInSource: cardMissingInSource,
                           spoiler: model.prefs.hideSpoilers && !e.isWatched, isNext: e.id == next?.id,
                           onOpen: { model.path.append(.episode(e.id)) }) {
            VStack(alignment: .leading, spacing: 4) {
                if epDownloaded {
                    Label("已下载（离线可用）", systemImage: "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                }
                if cardMissingInSource {
                    episodeMissingSourceFooter(e, allVersions: visibleVersions)
                }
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
            if visibleVersions.count > 1 {
                Menu("选择来源播放") {
                    ForEach(visibleVersions) { v in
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
    private func episodeMissingSourceFooter(_ e: EpisodeListItem, allVersions: [MediaVersion]) -> some View {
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
