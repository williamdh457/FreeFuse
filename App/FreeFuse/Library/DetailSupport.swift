import AppKit
import FreeFuseBackend
import MediaLibrary
import MediaSources
import SwiftUI

// Shared pieces of the Infuse PrePlay pages: hero artwork rules, the five round action buttons,
// multi-source ratings, the single-episode page and the person sheet.

extension Movie {
    /// Landscape art only; nil makes the hero draw its empty backdrop instead of a cropped poster.
    var heroBackdrop: ArtworkSource? { backdropURL != nil || backdropPath != nil ? backdropSource : nil }
    var logo: URL? { logoURL.flatMap(URL.init(string:)) }
}
extension Series {
    var heroBackdrop: ArtworkSource? { backdropURL != nil || backdropPath != nil ? backdropSource : nil }
    var logo: URL? { logoURL.flatMap(URL.init(string:)) }
}

/// Library rating first (TMDB / TVmaze), then Douban, IMDb, Rotten Tomatoes, Metacritic.
/// The user's own rating as the first chip (Infuse 评分来源 › 个人).
@MainActor func personalRating(_ ref: MediaItemRef) -> [HeroRating] {
    let model = AppModel.shared
    guard model.prefs.allowsRating("personal"), let v = model.userRatings[ref] else { return [] }
    return [HeroRating(source: "personal", value: String(format: "%g", v / 2))]
}

@MainActor func mergeRatings(base: [HeroRating], external: [ExternalRating]) -> [HeroRating] {
    let order = [RatingSource.douban, RatingSource.imdb, RatingSource.rottenTomatoes, RatingSource.metacritic]
    let ext = external.filter { $0.display != nil }.sorted { (order.firstIndex(of: $0.source) ?? 9) < (order.firstIndex(of: $1.source) ?? 9) }
        .map { HeroRating(source: $0.source, value: $0.display ?? "", url: $0.url.flatMap(URL.init(string:))) }
    let prefs = AppModel.shared.prefs
    return (ext.filter { $0.source == RatingSource.douban } + base + ext.filter { $0.source != RatingSource.douban })
        .filter { prefs.allowsRating($0.source) }
}

/// Infuse's fixed button row: 已观看 · 稍后观看 · 预告片 · 收藏 · 合集/播放列表.
struct HeroActionButtons: View {
    let ref: MediaItemRef
    let watched: Bool
    let isWatchlisted: Bool
    let isFavorite: Bool
    var localTrailer: Extra? = nil
    var onlineTrailer: URL? = nil
    @EnvironmentObject var model: AppModel

    var body: some View {
        let isSeries: Bool = { if case .series = ref { true } else { false } }()
        CircleButton(symbol: "eye", help: watched ? (isSeries ? "全部标为未观看" : "标为未观看") : (isSeries ? "全部标为已观看" : "标为已观看"), active: watched) {
            model.setWatched(ref, !watched)
        }
        // The watchlist lists movies and shows only; an episode page has no bookmark (Infuse does the same).
        if !ref.isEpisode {
            CircleButton(symbol: isWatchlisted ? "bookmark.fill" : "bookmark", help: isWatchlisted ? "移出稍后观看" : "稍后观看", active: isWatchlisted) {
                model.setWatchlisted(ref, !isWatchlisted)
            }
        }
        CircleButton(symbol: "film", help: localTrailer != nil || onlineTrailer != nil ? "预告片" : "没有可用的预告片",
                     enabled: localTrailer != nil || onlineTrailer != nil) {
            if let t = localTrailer {
                Task {
                    do {
                        let p = try await model.backend.resolve(fileID: t.mediaFileID)
                        model.playURL(p.url)
                    } catch {
                        if let url = onlineTrailer { NSWorkspace.shared.open(url) }
                        else { model.lastError = AppModel.describe(error) }
                    }
                }
            } else if let url = onlineTrailer {
                NSWorkspace.shared.open(url)
            }
        }
        let rating = model.userRatings[ref]
        CircleMenu(symbol: rating == nil ? "hand.thumbsup" : "hand.thumbsup.fill",
                   help: rating.map { "我的评分：\(UserRatingText.stars($0))" } ?? "给它评分",
                   active: rating != nil) {
            ForEach([10.0, 9, 8, 7, 6, 5, 4, 3, 2, 1], id: \.self) { v in
                Button { model.setUserRating(ref, v) } label: {
                    Text(UserRatingText.stars(v) + "  " + UserRatingText.caption(v)) + Text(rating == v ? "  ✓" : "")
                }
            }
            if rating != nil { Divider(); Button("清除评分") { model.setUserRating(ref, nil) } }
        }
        .task(id: ref) { await model.loadUserRating(ref) }
        CircleButton(symbol: isFavorite ? "star.fill" : "star", help: isFavorite ? "取消收藏" : "收藏", active: isFavorite) {
            model.setFavorite(ref, !isFavorite)
        }
        CircleMenu(symbol: "plus", help: "添加到稍后观看、收藏、合集或播放列表") {
            Text("添加到")
            AddToMenuContent(ref: ref, isFavorite: isFavorite)
            if case .episode = ref {} else {
                Divider()
                Button("编辑资料 / 重新匹配…") { model.rematchTarget = ref }
            }
        }
    }
}

// MARK: - Episode page

/// Opened from the text under an episode card: episode still as hero, the show's logo, then cast and file info.
struct EpisodeDetailView: View {
    let episodeID: Int64
    @EnvironmentObject var model: AppModel
    @State private var detail: EpisodeDetail?
    @State private var selectedVersion: Int64?
    @State private var versions: [MediaVersion] = []
    @State private var ensuredDetailsFileIDs: Set<Int64> = []
    @State private var probingFileID: Int64? = nil

    var body: some View {
        ScrollView {
            if let d = detail {
                let e = d.item.episode
                let effectiveSelected = effectiveSelectedVersion(d)
                let effectiveSelectedID = effectiveSelected?.file.id
                let currentVer = currentVersion(d)
                let currentFileID = currentVer?.file.id
                let versionDownloaded = model.offlineDownload(for: .episode(episodeID), fileID: currentFileID)
                let activeDL = model.activeDownload(for: .episode(episodeID), fileID: currentFileID)
                let canPlayOffline = effectiveSelectedID != nil
                    ? (versionDownloaded != nil)
                    : (model.offlineDownload(for: .episode(episodeID)) != nil)
                let offline = canPlayOffline
                    ? nil
                    : model.offlineReason(effectiveSelected.map { [$0] } ?? allVersions(d))
                let playableNow = canPlayOffline || d.item.isAvailable
                let resume = d.item.playback.flatMap { !$0.isWatched && $0.position > 5 ? $0.position : nil }
                let loadingTech = currentVer?.isPlayable == true && currentFileID != nil && probingFileID == currentFileID && currentVer?.file.probeState == "deferred"
                VStack(alignment: .leading, spacing: 0) {
                    PrePlayHero(backdrop: e.stillURL != nil ? e.stillSource : d.series.heroBackdrop, wash: d.series.posterSource,
                                logo: d.series.logo, title: d.series.title,
                                heading: "S\(e.seasonNumber) • E\(e.episodeNumber)" + (e.title.map { " - \($0)" } ?? ""),
                                facts: facts(d), badges: badges(d, downloaded: versionDownloaded != nil),
                                loadingBadges: loadingTech,
                                overview: e.overview,
                                ratings: ratings(d),
                                playTitle: !playableNow ? "不可用" : offline ?? (resume == nil ? "播放" : "继续播放"), playDetail: offline == nil ? resume.map(formatTime) : nil,
                                progress: resume.flatMap { r in currentVer?.file.duration.map { r / max($0, 1) } },
                                playDisabled: !playableNow || offline != nil,
                                spoiler: model.prefs.hideSpoilers && !d.item.isWatched && resume == nil,
                                restart: (resume == nil || !playableNow || offline != nil) ? nil : { play(d, start: 0) },
                                play: { if let offline { model.lastError = offline } else if playableNow { play(d, start: nil) } }) {
                        HeroActionButtons(ref: .episode(episodeID), watched: d.item.isWatched, isWatchlisted: d.isWatchlisted, isFavorite: d.isFavorite,
                                          onlineTrailer: d.series.trailerURL.flatMap(URL.init(string:)))
                        let currentNonLocal = currentVer.map { $0.isPlayable && $0.sourceKind != .local } ?? false
                        if versionDownloaded != nil {
                            CircleButton(symbol: "checkmark.circle.fill", help: "该版本已下载（离线可用），点击查看下载", active: true) {
                                model.route = .downloads
                            }
                        } else if activeDL != nil {
                            CircleButton(symbol: "arrow.down.circle.fill", help: "该版本正在下载到本机，点击查看进度", active: true) {
                                model.route = .downloads
                            }
                        } else if currentNonLocal {
                            CircleButton(symbol: "arrow.down.circle", help: "下载当前版本到本机") {
                                model.downloadEpisode(episodeID: episodeID, fileID: currentFileID)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 30) {
                        Button {
                            let seriesID = d.series.id ?? -1
                            let prev = model.path.count >= 2 ? model.path[model.path.count - 2] : nil
                            let prevIsSameSeries: Bool = {
                                switch prev {
                                case .series(let sid): return sid == seriesID
                                case .seriesSeason(let sid, _): return sid == seriesID
                                default: return false
                                }
                            }()
                            if prevIsSameSeries {
                                model.path.removeLast()
                            } else {
                                model.path.append(.series(seriesID))
                            }
                        } label: {
                            Label("前往「\(d.series.title)」全部剧集", systemImage: "rectangle.stack")
                                .font(.system(size: 13, weight: .medium))
                                .padding(.horizontal, 14).padding(.vertical, 7).background(Color.primary.opacity(0.07), in: Capsule())
                        }.buttonStyle(.plain)
                        if visibleVersions(d).count > 1 {
                            VersionPicker(versions: visibleVersions(d), selection: $selectedVersion, isDownloaded: isVersionDownloaded)
                        }
                        if !d.cast.isEmpty { CastRow(cast: d.cast) }
                        if let v = currentVersion(d) { TechInfo(file: v.file, isLoadingDetails: v.isPlayable && v.file.id != nil && probingFileID == v.file.id && v.file.probeState == "deferred") }
                    }
                    .padding(.horizontal, 44).padding(.top, 8).padding(.bottom, 40)
                }
            } else { ProgressView().frame(maxWidth: .infinity, minHeight: 300) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .heroPageChrome()
        .navigationTitle(detail.map { "\($0.series.title) · \($0.item.episode.code)" } ?? "")
        .toolbar {
            if let d = detail {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { model.setFavorite(.episode(episodeID), !d.isFavorite) } label: { Image(systemName: d.isFavorite ? "star.fill" : "star") }
                        .help(d.isFavorite ? "取消收藏" : "收藏")
                    Menu {
                        LibraryItemMenu(ref: .episode(episodeID), watched: d.item.isWatched, isFavorite: d.isFavorite,
                                        canManageFile: allVersions(d).contains(where: \.isPlayable))
                    } label: { Image(systemName: "ellipsis") }
                        .help("更多")
                }
            }
        }
        .task(id: model.refreshToken) {
            let scope = model.resolvedScope
            async let d = try? model.store.episodeDetail(id: episodeID, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
            async let v = (try? model.store.versions(of: .episode(episodeID), prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)) ?? []
            let (loadedDetail, loadedVersions) = await (d, v)
            detail = loadedDetail
            versions = loadedVersions
            if let s = selectedVersion, !loadedVersions.contains(where: { $0.file.id == s && isEffectivelyPlayable($0) }) { selectedVersion = nil }
        }
        .task(id: "\(episodeID)-\(detail.flatMap { currentVersion($0)?.file.id } ?? -1)-\(detail.flatMap { currentVersion($0)?.isPlayable } == true ? 1 : 0)") {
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
                async let refreshedDetail = try? model.store.episodeDetail(id: episodeID, prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
                async let refreshedVersions = try? model.store.versions(of: .episode(episodeID), prefer: scope.preferredSourceIDs, sourcePriority: scope.sourcePriority)
                let (d2, v2) = await (refreshedDetail, refreshedVersions)
                guard !Task.isCancelled else { return }
                if let d2 { detail = d2 }
                if let v2 { versions = v2 }
            }
        }
        .onChange(of: model.downloadItems) { _, _ in
            if let d = detail, selectedVersion != nil, effectiveSelectedVersion(d) == nil {
                selectedVersion = nil
            }
        }
    }

    private func allVersions(_ d: EpisodeDetail) -> [MediaVersion] { versions.isEmpty ? d.item.versions : versions }

    private func isVersionDownloaded(_ v: MediaVersion) -> Bool {
        model.offlineDownload(for: .episode(episodeID), fileID: v.file.id) != nil
    }

    private func isEffectivelyPlayable(_ v: MediaVersion) -> Bool {
        v.isPlayable || isVersionDownloaded(v)
    }

    /// Hide offline copies when at least one online or locally downloaded copy exists.
    private func visibleVersions(_ d: EpisodeDetail) -> [MediaVersion] {
        let all = allVersions(d).filter { !$0.file.isMissing }
        let usable = all.filter(isEffectivelyPlayable)
        return usable.isEmpty ? all : usable
    }

    private func effectiveSelectedVersion(_ d: EpisodeDetail) -> MediaVersion? {
        guard let sid = selectedVersion else { return nil }
        return visibleVersions(d).first { $0.file.id == sid && isEffectivelyPlayable($0) }
    }

    private func currentVersion(_ d: EpisodeDetail) -> MediaVersion? {
        if let explicit = effectiveSelectedVersion(d) { return explicit }
        let all = allVersions(d)
        return all.first(where: isEffectivelyPlayable) ?? all.first { !$0.file.isMissing } ?? all.first
    }

    private func play(_ d: EpisodeDetail, start: Double?) {
        let effectiveSelected = effectiveSelectedVersion(d)
        let currentVer = currentVersion(d)
        let currentFileID = currentVer?.file.id
        let preferredSourceID = currentVer?.file.sourceID
        let download = model.offlineDownload(for: .episode(episodeID), fileID: currentFileID)
            ?? (effectiveSelected == nil ? model.offlineDownload(for: .episode(episodeID)) : nil)
        Task {
            let rest = await model.followingEpisodes(after: episodeID, preferredSourceID: preferredSourceID)
            if let dl = download, !(currentVer?.isPlayable ?? false) {
                model.playDownload(dl, startOverride: start, queue: rest)
            } else {
                model.play(.episode(episodeID), fileID: effectiveSelected?.file.id, startOverride: start, queue: rest)
            }
        }
    }

    private func ratings(_ d: EpisodeDetail) -> [HeroRating] {
        guard model.prefs.showsRatings(series: true) else { return [] }
        var base: [HeroRating] = []
        if model.prefs.allowsRating("tmdb"), let r = d.item.episode.rating, r > 0 {
            base.append(HeroRating(source: "评分", value: String(format: "%.1f", r)))
        }
        return personalRating(.episode(episodeID)) + base
    }

    private func facts(_ d: EpisodeDetail) -> [String] {
        var f: [String] = []
        if let r = formatRuntime(minutes: d.item.episode.runtime) ?? currentVersion(d)?.file.duration.flatMap({ formatRuntime(minutes: max(1, Int($0 / 60))) }) { f.append(r) }
        if let a = d.item.episode.airDate { f.append(a) }
        return f
    }

    private func badges(_ d: EpisodeDetail, downloaded: Bool = false) -> [String] {
        var b: [String] = []
        if downloaded { b.append("已下载（离线可用）") }
        guard let f = currentVersion(d)?.file else { return b }
        if f.width != nil || f.height != nil {
            b.append(ResolutionClass(width: f.width, height: f.height).displayName)
        }
        if let h = f.hdrType, h != .sdr { b.append(h.displayName) }
        if let a = f.audioCodec { b.append(a.uppercased()) }
        return b
    }
}

// MARK: - Person sheet

struct PersonSheet: View {
    let person: Person
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var detail: PersonDetail?
    @State private var loading = true
    @State private var expanded = false

    var body: some View {
        let p = detail?.person ?? person
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundStyle(.secondary) }
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction)
            }
            .padding([.top, .trailing], 14)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    HStack(alignment: .top, spacing: 22) {
                        ArtworkImage(source: .remote(p.profileURL.flatMap(URL.init(string:))), placeholderSymbol: "person.fill")
                            .frame(width: 150, height: 210).clipShape(RoundedRectangle(cornerRadius: 14))
                            .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(p.name).font(.system(size: 28, weight: .heavy))
                            if let b = p.birthday { fact("出生", b + (p.deathday == nil ? age(b).map { "（\($0) 岁）" } ?? "" : "")) }
                            if let d = p.deathday { fact("逝世", d) }
                            if let place = p.birthplace { fact("出生地", place) }
                            if let bio = p.biography, !bio.isEmpty {
                                OverviewText(text: bio, expanded: $expanded, lines: 7).padding(.top, 6)
                            } else if loading {
                                ProgressView().controlSize(.small).padding(.top, 6)
                            } else {
                                Text("暂无简介").foregroundStyle(.secondary).padding(.top, 6)
                            }
                        }
                    }
                    if let works = detail?.libraryWorks, !works.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionHeader(title: "资料库中的作品")
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 16) {
                                    ForEach(works) { item in
                                        Button { open(item) } label: {
                                            switch item {
                                            case .movie(let m): PosterCard(source: m.movie.posterSource, title: m.movie.title, subtitle: m.movie.year.map(String.init))
                                            case .series(let s): PosterCard(source: s.series.posterSource, title: s.series.title, subtitle: s.series.year.map(String.init))
                                            }
                                        }.buttonStyle(.plain)
                                    }
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                    if let online = detail?.onlineWorks, !online.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            SectionHeader(title: "其他作品")
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 14) {
                                    ForEach(online) { w in
                                        VStack(alignment: .leading, spacing: 3) {
                                            ArtworkImage(source: .remote(w.posterURL.flatMap(URL.init(string:))), placeholderSymbol: w.isSeries ? "tv" : "film")
                                                .frame(width: 96, height: 144).clipShape(RoundedRectangle(cornerRadius: 8))
                                            Text(w.title).font(.system(size: 11.5, weight: .semibold)).lineLimit(2)
                                            Text([w.year.map(String.init), w.character].compactMap { $0 }.joined(separator: " · "))
                                                .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2)
                                        }.frame(width: 96, alignment: .leading)
                                    }
                                }.padding(.vertical, 4)
                            }
                        }
                    }
                }
                .padding(.horizontal, 28).padding(.bottom, 28)
            }
        }
        .frame(width: 720, height: 560)
        .task {
            if let id = person.id { detail = await model.backend.personDetail(id: id) }
            loading = false
        }
    }

    private func fact(_ k: String, _ v: String) -> some View {
        HStack(spacing: 8) { Text(k).foregroundStyle(.secondary); Text(v) }.font(.system(size: 13))
    }

    private func age(_ birthday: String) -> Int? {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: birthday) else { return nil }
        return Calendar.current.dateComponents([.year], from: d, to: Date()).year
    }

    private func open(_ item: MediaLibrary.LibraryItem) {
        dismiss()
        switch item {
        case .movie(let m): model.path.append(.movie(m.id))
        case .series(let s): model.path.append(.series(s.id))
        }
    }
}


/// 0–10 personal rating shown as five stars (one point = half a star).
enum UserRatingText {
    static func stars(_ v: Double) -> String {
        let halves = Int((v).rounded())
        return String(repeating: "★", count: halves / 2) + (halves % 2 == 1 ? "½" : "") + String(repeating: "☆", count: (10 - halves) / 2)
    }
    static func caption(_ v: Double) -> String {
        switch v { case 9...: "神作"; case 7..<9: "推荐"; case 5..<7: "还行"; case 3..<5: "较差"; default: "很差" }
    }
}
