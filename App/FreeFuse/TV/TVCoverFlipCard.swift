import AppKit
import FreeFuseBackend
import MediaLibrary
import SwiftUI

// MARK: - Unified Apple TV+ Cinematic Detail Stage State

/// State for the unified full-bleed Apple TV+ cinematic detail stage (used both when expanding
/// a 3D Cover Flow poster and when opening a movie/series from Home, Poster Grid, or Search).
///
/// Layout hierarchy:
/// - Full-bleed dynamic 16:9 backdrop (crossfades to the selected episode's still when browsing episodes)
/// - Top navigation bar with mouse-friendly "← 返回" capsule
/// - Upper Hero stage: large Clear Logo / 58pt title, dynamic focused-episode preview, ratings, tech badges,
///   synopsis, and big horizontal action buttons
/// - Lower stage: season + inline "详情与演职员" tab strip, switching cleanly in-place between
///   the horizontal 16:9 large episode card shelf and the inline details/cast panel.
@MainActor
final class TVFlippedCardState: ObservableObject {
    enum Kind: Equatable {
        case movie(Int64)
        case series(Int64)

        var isSeries: Bool { if case .series = self { true } else { false } }
    }

    enum LowerTab: Equatable {
        case episodes
        case details
    }

    enum FocusZone: Equatable {
        case actions      // Horizontal Apple TV+ action pills in upper Hero
        case sectionTabs  // Season selector pills + inline "详情与演职员" tab
        case episodes     // Horizontal 16:9 large episode card shelf (series)
        case cast         // Horizontal large cast & crew card shelf (inline details / movie)
    }

    let item: TVItem
    let kind: Kind

    @Published var loading = true
    @Published var isPresented = false
    @Published var lowerTab: LowerTab
    @Published var focusZone: FocusZone = .actions
    @Published var actionIndex = 0
    @Published var sectionTabIndex = 0
    @Published var episodeIndex = 0
    @Published var castIndex = 0

    // Series data
    @Published var seasons: [SeasonListItem] = []
    @Published var selectedSeasonNumber: Int = 1
    @Published var episodes: [EpisodeListItem] = []
    @Published var nextEpisode: EpisodeListItem?

    // Shared detail data
    @Published var movieDetail: MovieDetail?
    @Published var seriesDetail: SeriesDetail?
    @Published var badges: [String] = []
    @Published var ratings: [HeroRating] = []
    @Published var actionButtons: [TVItem] = []

    private var seasonLoadToken = 0

    var seriesID: Int64? { if case .series(let id) = kind { id } else { nil } }
    var movieID: Int64? { if case .movie(let id) = kind { id } else { nil } }

    var displayTitle: String {
        if let t = seriesDetail?.series.title, !t.isEmpty { return t }
        if let t = movieDetail?.movie.title, !t.isEmpty { return t }
        return item.title
    }

    var distinctOriginalTitle: String? {
        let orig = seriesDetail?.series.originalTitle
            ?? movieDetail?.movie.originalTitle
            ?? item.originalTitle
        guard let orig, !orig.isEmpty else { return nil }
        return TVItem(id: "orig", title: displayTitle, originalTitle: orig).distinctOriginalTitle
    }

    var posterSource: ArtworkSource {
        if let s = seriesDetail?.series.posterSource, s.hasContent { return s }
        if let m = movieDetail?.movie.posterSource, m.hasContent { return m }
        return item.image ?? .remote(nil)
    }

    var backdropSource: ArtworkSource? {
        if let b = seriesDetail?.series.heroBackdrop, b.hasContent { return b }
        if let b = movieDetail?.movie.heroBackdrop, b.hasContent { return b }
        if let b = item.backdrop, b.hasContent { return b }
        return posterSource.hasContent ? posterSource : nil
    }

    /// Currently selected episode in the horizontal shelf (series only).
    var selectedEpisode: EpisodeListItem? {
        guard kind.isSeries, episodes.indices.contains(episodeIndex) else { return nil }
        return episodes[episodeIndex]
    }

    /// True when the upper Hero stage should spotlight the currently focused episode.
    var isSpotlightingEpisode: Bool {
        kind.isSeries && lowerTab == .episodes && focusZone == .episodes && selectedEpisode != nil
    }

    /// Full-bleed backdrop source: dynamically tracks the focused episode's 16:9 still while browsing episodes.
    var activeBackdrop: (source: ArtworkSource?, blurred: Bool) {
        if kind.isSeries, lowerTab == .episodes, let ep = selectedEpisode {
            let hideSpoilers = AppModel.shared.prefs.hideSpoilers && !ep.isWatched
            let still = ep.episode.stillSource
            if still.hasContent {
                return (still, hideSpoilers)
            }
        }
        return (backdropSource, false)
    }

    var logoURL: URL? {
        seriesDetail?.series.logo ?? movieDetail?.movie.logo ?? item.logo
    }

    var watchedCountInSeason: Int {
        episodes.filter(\.isWatched).count
    }

    var people: [CastEntry] {
        if let d = movieDetail {
            let directors = d.crew.filter { $0.role == .director }
            return Array((directors + d.cast).prefix(20))
        }
        if let d = seriesDetail {
            return Array(d.cast.prefix(20))
        }
        return []
    }

    /// Number of pills in the lower section bar:
    /// - Series: all seasons + 1 trailing "详情与演职员" tab
    /// - Movie: "演职人员" (if non-empty) + "影片详情与规格"
    var sectionTabCount: Int {
        if kind.isSeries {
            return seasons.count + 1
        }
        return people.isEmpty ? 1 : 2
    }

    var detailsTabIndex: Int {
        kind.isSeries ? seasons.count : (people.isEmpty ? 0 : 1)
    }

    func isEpisodePlayable(_ ep: EpisodeListItem) -> Bool {
        (ep.isAvailable && !ep.isOffline) || AppModel.shared.isDownloaded(episodeID: ep.id)
    }

    init(item: TVItem, kind: Kind) {
        self.item = item
        self.kind = kind
        self.lowerTab = kind.isSeries ? .episodes : .details
        self.focusZone = kind.isSeries ? .episodes : .actions
    }

    func load(seasonOverride: Int? = nil) async {
        let model = AppModel.shared
        let scope = model.resolvedScope
        seasonLoadToken &+= 1
        let token = seasonLoadToken
        loading = true
        switch kind {
        case .series(let id):
            guard let detail = try? await model.store.seriesDetail(id: id) else {
                loading = false
                return
            }
            guard token == seasonLoadToken else { return }
            seriesDetail = detail
            seasons = detail.seasons
            let next = await model.nextEpisodeToPlay(seriesID: id)
            guard token == seasonLoadToken else { return }
            nextEpisode = next
            let targetSeason = seasonOverride ?? next?.episode.seasonNumber ?? detail.seasons.first?.season.seasonNumber ?? 1
            selectedSeasonNumber = targetSeason
            sectionTabIndex = detail.seasons.firstIndex { $0.season.seasonNumber == targetSeason } ?? 0
            let loadedEpisodes = (try? await model.store.episodes(
                seriesID: id,
                season: targetSeason,
                prefer: scope.preferredSourceIDs,
                sourcePriority: scope.sourcePriority
            )) ?? []
            guard token == seasonLoadToken else { return }
            episodes = loadedEpisodes
            if let nextIdx = episodes.firstIndex(where: { $0.id == next?.id }) {
                episodeIndex = nextIdx
            } else {
                episodeIndex = min(episodeIndex, max(0, episodes.count - 1))
            }
            let sampleFile = next?.versions.first(where: \.isPlayable)?.file
                ?? next?.versions.first?.file
                ?? loadedEpisodes.first?.versions.first(where: \.isPlayable)?.file
                ?? loadedEpisodes.first?.versions.first?.file
            badges = TVContent.techBadgesPublic(for: sampleFile, full: true)
            lowerTab = loadedEpisodes.isEmpty ? .details : .episodes
            if lowerTab == .details {
                sectionTabIndex = detailsTabIndex
            }
            buildSeriesActions(detail: detail, next: next)
            focusZone = loadedEpisodes.isEmpty ? .actions : .episodes
            loading = false
            let fetchedRatings = await TVContent.ratingsPublic(
                .series(id),
                base: detail.series.rating,
                source: detail.series.metadataSource,
                season: targetSeason
            )
            if token == seasonLoadToken {
                ratings = fetchedRatings
            }
            Task { [weak self] in
                if await model.backend.enrichPresentation(.series(id)) {
                    await self?.refreshActionsSilently()
                }
            }

        case .movie(let id):
            guard let detail = try? await model.store.movieDetail(
                id: id,
                prefer: scope.preferredSourceIDs,
                sourcePriority: scope.sourcePriority
            ) else {
                loading = false
                return
            }
            guard token == seasonLoadToken else { return }
            movieDetail = detail
            let playable = detail.versions.first(where: \.isPlayable)?.file ?? detail.versions.first?.file
            badges = TVContent.techBadgesPublic(for: playable, full: true)
            sectionTabIndex = 0
            lowerTab = .details
            buildMovieActions(detail: detail)
            focusZone = .actions
            actionIndex = 0
            loading = false
            let fetchedRatings = await TVContent.ratingsPublic(.movie(id), base: detail.movie.rating, source: detail.movie.metadataSource)
            if token == seasonLoadToken {
                ratings = fetchedRatings
            }
            Task { [weak self] in
                if await model.backend.enrichPresentation(.movie(id)) {
                    await self?.refreshActionsSilently()
                }
            }
        }
    }

    func selectSectionTab(at idx: Int, focusContent: Bool = false) {
        let clamped = min(max(0, idx), max(0, sectionTabCount - 1))
        sectionTabIndex = clamped
        if kind.isSeries {
            if clamped == detailsTabIndex {
                lowerTab = .details
                castIndex = min(castIndex, max(0, people.count - 1))
                if focusContent {
                    focusZone = people.isEmpty ? .sectionTabs : .cast
                }
            } else {
                lowerTab = .episodes
                Task {
                    await selectSeason(at: clamped)
                    if focusContent && !episodes.isEmpty {
                        focusZone = .episodes
                    }
                }
            }
        } else {
            lowerTab = .details
            if clamped == 0 && !people.isEmpty {
                castIndex = min(castIndex, max(0, people.count - 1))
                if focusContent { focusZone = .cast }
            }
        }
    }

    func toggleInlineDetails() {
        if kind.isSeries {
            if lowerTab == .details {
                lowerTab = .episodes
                sectionTabIndex = seasons.firstIndex { $0.season.seasonNumber == selectedSeasonNumber } ?? 0
                focusZone = episodes.isEmpty ? .actions : .episodes
            } else {
                lowerTab = .details
                sectionTabIndex = detailsTabIndex
                castIndex = 0
                focusZone = people.isEmpty ? .sectionTabs : .cast
            }
        } else {
            let targetTab = (sectionTabIndex == detailsTabIndex && !people.isEmpty) ? 0 : detailsTabIndex
            sectionTabIndex = targetTab
            if targetTab == 0 && !people.isEmpty {
                focusZone = .cast
            } else {
                focusZone = .sectionTabs
            }
        }
        rebuildActionLabels()
    }

    private func rebuildActionLabels() {
        if let d = seriesDetail {
            buildSeriesActions(detail: d, next: nextEpisode)
        } else if let d = movieDetail {
            buildMovieActions(detail: d)
        }
    }

    func selectSeason(at idx: Int) async {
        guard case .series(let id) = kind, seasons.indices.contains(idx) else { return }
        let number = seasons[idx].season.seasonNumber
        sectionTabIndex = idx
        lowerTab = .episodes
        guard number != selectedSeasonNumber else { return }
        selectedSeasonNumber = number
        seasonLoadToken &+= 1
        let token = seasonLoadToken
        let model = AppModel.shared
        let scope = model.resolvedScope
        let loaded = (try? await model.store.episodes(
            seriesID: id,
            season: number,
            prefer: scope.preferredSourceIDs,
            sourcePriority: scope.sourcePriority
        )) ?? []
        guard token == seasonLoadToken else { return }
        episodes = loaded
        episodeIndex = 0
        if let sampleFile = loaded.first?.versions.first(where: \.isPlayable)?.file ?? loaded.first?.versions.first?.file {
            badges = TVContent.techBadgesPublic(for: sampleFile, full: true)
        }
        if let detail = seriesDetail {
            let fetchedRatings = await TVContent.ratingsPublic(
                .series(id),
                base: detail.series.rating,
                source: detail.series.metadataSource,
                season: number
            )
            if token == seasonLoadToken {
                ratings = fetchedRatings
            }
        }
    }

    /// Silently refreshes detail/episodes/actions without toggling `loading` or resetting focus.
    func refreshActionsSilently() async {
        let model = AppModel.shared
        let scope = model.resolvedScope
        switch kind {
        case .series(let id):
            let currentSeason = selectedSeasonNumber
            let token = seasonLoadToken
            guard let detail = try? await model.store.seriesDetail(id: id) else { return }
            let next = await model.nextEpisodeToPlay(seriesID: id)
            let loadedEpisodes = (try? await model.store.episodes(
                seriesID: id,
                season: currentSeason,
                prefer: scope.preferredSourceIDs,
                sourcePriority: scope.sourcePriority
            )) ?? episodes
            guard token == seasonLoadToken, selectedSeasonNumber == currentSeason else { return }
            seriesDetail = detail
            seasons = detail.seasons
            nextEpisode = next
            episodes = loadedEpisodes
            episodeIndex = min(episodeIndex, max(0, episodes.count - 1))
            let sampleFile = next?.versions.first(where: \.isPlayable)?.file
                ?? next?.versions.first?.file
                ?? loadedEpisodes.first?.versions.first(where: \.isPlayable)?.file
                ?? loadedEpisodes.first?.versions.first?.file
            badges = TVContent.techBadgesPublic(for: sampleFile, full: true)
            buildSeriesActions(detail: detail, next: next)
            let fetchedRatings = await TVContent.ratingsPublic(
                .series(id),
                base: detail.series.rating,
                source: detail.series.metadataSource,
                season: currentSeason
            )
            if token == seasonLoadToken {
                ratings = fetchedRatings
            }

        case .movie(let id):
            guard let detail = try? await model.store.movieDetail(
                id: id,
                prefer: scope.preferredSourceIDs,
                sourcePriority: scope.sourcePriority
            ) else { return }
            movieDetail = detail
            let playable = detail.versions.first(where: \.isPlayable)?.file ?? detail.versions.first?.file
            badges = TVContent.techBadgesPublic(for: playable, full: true)
            buildMovieActions(detail: detail)
            ratings = await TVContent.ratingsPublic(.movie(id), base: detail.movie.rating, source: detail.movie.metadataSource)
        }
    }

    private func buildSeriesActions(detail: SeriesDetail, next: EpisodeListItem?) {
        let ref = MediaItemRef.series(detail.series.id ?? -1)
        let allWatched = !detail.seasons.isEmpty && detail.seasons.allSatisfy { $0.watchedEpisodeCount == $0.episodeCount }
        var buttons: [TVItem] = []
        let targetEp = next ?? episodes.first
        if let targetEp {
            let code = "S\(targetEp.episode.seasonNumber)E\(targetEp.episode.episodeNumber)"
            let resume = targetEp.playback.flatMap { $0.position > 5 && !$0.isWatched ? $0.position : nil }
            if isEpisodePlayable(targetEp) {
                buttons.append(TVItem(
                    id: "flip-play",
                    title: resume != nil ? "续播 \(code)" : "播放 \(code)",
                    symbol: "play.fill",
                    action: .playEpisode(targetEp.id, start: nil)
                ))
            } else {
                buttons.append(TVItem(
                    id: "flip-play",
                    title: targetEp.isOffline ? "来源离线" : "不可用",
                    symbol: "wifi.slash",
                    dimmed: true,
                    action: .none
                ))
            }
        }
        buttons.append(TVItem(
            id: "flip-fav",
            title: detail.isFavorite ? "已收藏" : "收藏",
            symbol: detail.isFavorite ? "star.fill" : "star",
            selected: detail.isFavorite,
            action: .favorite(ref, !detail.isFavorite)
        ))
        buttons.append(TVItem(
            id: "flip-wl",
            title: detail.isWatchlisted ? "已在稍后" : "稍后观看",
            symbol: detail.isWatchlisted ? "bookmark.fill" : "bookmark",
            selected: detail.isWatchlisted,
            action: .watchlist(ref, !detail.isWatchlisted)
        ))
        buttons.append(TVItem(
            id: "flip-watched",
            title: allWatched ? "已看完" : "标为已看",
            symbol: allWatched ? "checkmark.circle.fill" : "eye",
            selected: allWatched,
            action: .watched(ref, !allWatched)
        ))
        if let rawTrailer = detail.series.trailerURL, let url = URL(string: rawTrailer) {
            buttons.append(TVItem(
                id: "flip-trailer",
                title: "预告片",
                symbol: "film",
                action: .trailer(url)
            ))
        }
        buttons.append(TVItem(
            id: "flip-detail",
            title: lowerTab == .details ? "返回分集" : "详情",
            symbol: lowerTab == .details ? "rectangle.stack" : "info.circle",
            selected: lowerTab == .details,
            action: .none // Handled inline without leaving TV detail stage
        ))
        actionButtons = buttons
        actionIndex = min(actionIndex, max(0, buttons.count - 1))
    }

    private func buildMovieActions(detail: MovieDetail) {
        let id = detail.movie.id ?? -1
        let ref = MediaItemRef.movie(id)
        let model = AppModel.shared
        let canPlay = detail.versions.contains(where: \.isPlayable) || model.isDownloaded(movieID: id)
        let hasExistingFiles = detail.versions.contains { !$0.file.isMissing }
        let resume = detail.playback.flatMap { !$0.isWatched && $0.position > 5 ? $0.position : nil }
        let isWatched = detail.playback?.isWatched ?? false
        var buttons: [TVItem] = []
        if canPlay {
            buttons.append(TVItem(
                id: "flip-play",
                title: resume.map { "继续播放 \(formatTime($0))" } ?? "立即播放",
                symbol: "play.fill",
                action: .play(ref, start: nil)
            ))
            if resume != nil {
                buttons.append(TVItem(
                    id: "flip-restart",
                    title: "从头播放",
                    symbol: "arrow.counterclockwise",
                    action: .play(ref, start: 0)
                ))
            }
        } else {
            buttons.append(TVItem(
                id: "flip-play",
                title: hasExistingFiles ? "来源离线" : "不可用",
                symbol: "wifi.slash",
                dimmed: true,
                action: .none
            ))
        }
        buttons.append(TVItem(
            id: "flip-fav",
            title: detail.isFavorite ? "已收藏" : "收藏",
            symbol: detail.isFavorite ? "star.fill" : "star",
            selected: detail.isFavorite,
            action: .favorite(ref, !detail.isFavorite)
        ))
        buttons.append(TVItem(
            id: "flip-wl",
            title: detail.isWatchlisted ? "已在稍后" : "稍后观看",
            symbol: detail.isWatchlisted ? "bookmark.fill" : "bookmark",
            selected: detail.isWatchlisted,
            action: .watchlist(ref, !detail.isWatchlisted)
        ))
        buttons.append(TVItem(
            id: "flip-watched",
            title: isWatched ? "已观看" : "标为已看",
            symbol: isWatched ? "checkmark.circle.fill" : "eye",
            selected: isWatched,
            action: .watched(ref, !isWatched)
        ))
        if let rawTrailer = detail.movie.trailerURL, let url = URL(string: rawTrailer) {
            buttons.append(TVItem(
                id: "flip-trailer",
                title: "预告片",
                symbol: "film",
                action: .trailer(url)
            ))
        }
        buttons.append(TVItem(
            id: "flip-detail",
            title: sectionTabIndex == detailsTabIndex ? "演职人员" : "完整详情",
            symbol: "info.circle",
            selected: sectionTabIndex == detailsTabIndex,
            action: .none // Handled inline without leaving TV detail stage
        ))
        actionButtons = buttons
        actionIndex = min(actionIndex, max(0, buttons.count - 1))
    }

    // MARK: Spatial 2D Remote Navigation (Actions <-> Section Tabs <-> Horizontal Shelves)

    func handle(_ cmd: RemoteCommand, tv: TVMode, onClose: @escaping () -> Void) {
        switch cmd {
        case .back, .menu:
            if kind.isSeries && lowerTab == .details && !episodes.isEmpty {
                toggleInlineDetails()
            } else {
                onClose()
            }
        case .up:
            moveUp()
        case .down:
            moveDown()
        case .left:
            moveLeft()
        case .right:
            moveRight()
        case .select:
            activate(tv: tv)
        case .playPause:
            if focusZone == .episodes, let ep = episodes[safe: episodeIndex], isEpisodePlayable(ep) {
                tv.perform(.playEpisode(ep.id, start: nil))
            } else if let primary = actionButtons.first, !primary.dimmed, primary.action != .none {
                tv.perform(primary.action)
            } else {
                activate(tv: tv)
            }
        default:
            break
        }
    }

    private func moveUp() {
        switch focusZone {
        case .actions:
            break
        case .sectionTabs:
            if !actionButtons.isEmpty {
                focusZone = .actions
            }
        case .episodes, .cast:
            if sectionTabCount > 0 {
                focusZone = .sectionTabs
            } else if !actionButtons.isEmpty {
                focusZone = .actions
            }
        }
    }

    private func moveDown() {
        switch focusZone {
        case .actions:
            if sectionTabCount > 0 {
                focusZone = .sectionTabs
            } else {
                moveIntoLowerShelf()
            }
        case .sectionTabs:
            moveIntoLowerShelf()
        case .episodes, .cast:
            break
        }
    }

    private func moveIntoLowerShelf() {
        if kind.isSeries && lowerTab == .episodes {
            if !episodes.isEmpty {
                focusZone = .episodes
            }
        } else if !people.isEmpty && (kind.isSeries || sectionTabIndex == 0) {
            focusZone = .cast
        }
    }

    private func moveLeft() {
        switch focusZone {
        case .actions:
            if actionIndex > 0 { actionIndex -= 1 }
        case .sectionTabs:
            if sectionTabIndex > 0 {
                selectSectionTab(at: sectionTabIndex - 1)
                rebuildActionLabels()
            }
        case .episodes:
            if episodeIndex > 0 { episodeIndex -= 1 }
        case .cast:
            if castIndex > 0 { castIndex -= 1 }
        }
    }

    private func moveRight() {
        switch focusZone {
        case .actions:
            if actionIndex + 1 < actionButtons.count { actionIndex += 1 }
        case .sectionTabs:
            if sectionTabIndex + 1 < sectionTabCount {
                selectSectionTab(at: sectionTabIndex + 1)
                rebuildActionLabels()
            }
        case .episodes:
            if episodeIndex + 1 < episodes.count { episodeIndex += 1 }
        case .cast:
            if castIndex + 1 < people.count { castIndex += 1 }
        }
    }

    func activateAction(at idx: Int, tv: TVMode) {
        guard let btn = actionButtons[safe: idx] else { return }
        actionIndex = idx
        focusZone = .actions
        if btn.id == "flip-detail" {
            toggleInlineDetails()
            return
        }
        guard !btn.dimmed, btn.action != .none else { return }
        tv.perform(btn.action)
    }

    private func activate(tv: TVMode) {
        switch focusZone {
        case .actions:
            activateAction(at: actionIndex, tv: tv)
        case .sectionTabs:
            selectSectionTab(at: sectionTabIndex, focusContent: true)
            rebuildActionLabels()
        case .episodes:
            guard let ep = episodes[safe: episodeIndex], isEpisodePlayable(ep) else { return }
            tv.perform(.playEpisode(ep.id, start: nil))
        case .cast:
            break
        }
    }
}

// MARK: - Full-Bleed Apple TV+ Cinematic Detail Stage View

/// Full-bleed Apple TV+ cinematic detail stage:
/// - Locks layout frame to `viewportSize` (no nested `GeometryReader`, no `rotation3DEffect` over `NSScrollView`),
///   so presentation blooms smoothly from the exact screen center instead of macOS's bottom-left origin.
/// - Scales all typography to true 10-foot viewing proportions (1.4x–1.9x larger than legacy modal card).
/// - Mouse interaction on episodes: hover only highlights border (never steals selection); 1st click selects
///   and previews episode details/still in the Hero stage; 2nd click enters playback.
struct TVCoverFlipOverlay: View {
    @EnvironmentObject var tv: TVMode
    @EnvironmentObject var model: AppModel
    @ObservedObject var state: TVFlippedCardState
    let scale: CGFloat
    let viewportSize: CGSize
    var onClose: (() -> Void)? = nil

    @State private var palette: PosterPalette = .neutral
    @State private var logoImage: NSImage?
    @State private var hoveredEpisodeID: Int64?
    @State private var hoveredActionID: String?
    @State private var hoveredTabIndex: Int?
    @State private var hoveredBack = false

    private var horizontalInset: CGFloat { 84 * scale }

    private func triggerClose() {
        if let onClose {
            onClose()
        } else {
            tv.closeCoverFlip()
        }
    }

    var body: some View {
        let visible = state.isPresented
        let heroMaxH = max(380 * scale, viewportSize.height * 0.48)

        ZStack(alignment: .topLeading) {
            // 1) Full-bleed dynamic cinematic backdrop (zoom-settles from exact screen center)
            TVDetailFullBackdrop(
                source: state.activeBackdrop.source,
                blurred: state.activeBackdrop.blurred,
                palette: palette,
                viewportSize: viewportSize
            )
            .scaleEffect(visible ? 1.0 : 1.045, anchor: .center)
            .opacity(visible ? 1.0 : 0.0)
            .animation(.easeOut(duration: 0.28), value: visible)

            // 2) Main vertical stage: Top Navigation Bar + Upper Dynamic Hero + Lower Section & Shelf
            VStack(alignment: .leading, spacing: 0) {
                topBar
                    .padding(.horizontal, horizontalInset)
                    .padding(.top, TVTopChrome.topPadding(scale: scale))

                Spacer(minLength: 10 * scale)

                heroStage
                    .frame(maxWidth: .infinity, maxHeight: heroMaxH, alignment: .bottomLeading)
                    .padding(.horizontal, horizontalInset)
                    .padding(.bottom, 22 * scale)

                sectionTabBar
                    .padding(.horizontal, horizontalInset)
                    .padding(.bottom, 12 * scale)

                lowerStage
                    .frame(maxWidth: .infinity, minHeight: lowerStageHeight, maxHeight: lowerStageHeight, alignment: .topLeading)
            }
            .frame(width: viewportSize.width, height: viewportSize.height, alignment: .topLeading)
            .opacity(visible ? 1.0 : 0.0)
            .offset(y: visible ? 0 : 20 * scale)
            .animation(.spring(response: 0.34, dampingFraction: 0.88), value: visible)
        }
        // Lock container frame to viewportSize without blocking inner visual transitions.
        .frame(width: viewportSize.width, height: viewportSize.height)
        .clipped()
        .animation(nil, value: viewportSize)
        .onAppear {
            if let cached = PosterPaletteExtractor.shared.cachedPalette(for: state.posterSource) {
                palette = cached
            }
            // Commit full viewport layout first, then trigger pure visual reveal on next tick.
            DispatchQueue.main.async {
                state.isPresented = true
            }
        }
        .task(id: state.posterSource.key) {
            let extracted = await PosterPaletteExtractor.shared.palette(for: state.posterSource)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                palette = extracted
            }
        }
        .task(id: state.logoURL) {
            logoImage = nil
            guard let url = state.logoURL else { return }
            let loaded = await ArtworkLoader.shared.image(for: .remote(url), maxPixel: 768)
            guard !Task.isCancelled else { return }
            logoImage = loaded
        }
    }

    private var lowerStageHeight: CGFloat {
        // Reserve generous height for the 420×236*s 16:9 shelf + 2-line title/meta + focus scale headroom.
        max(310 * scale, min(viewportSize.height * 0.39, 410 * scale))
    }

    // MARK: Top Bar

    private var topBar: some View {
        HStack(spacing: 16 * scale) {
            Button {
                triggerClose()
            } label: {
                HStack(spacing: 9 * scale) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18 * scale, weight: .bold))
                    Text("返回")
                        .font(.system(size: 21 * scale, weight: .semibold))
                }
                .foregroundStyle(hoveredBack ? .black : .white.opacity(0.92))
                .padding(.horizontal, 22 * scale)
                .padding(.vertical, 11 * scale)
                .background(
                    Capsule().fill(hoveredBack ? Color.white : Color.white.opacity(0.14))
                )
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().stroke(Color.white.opacity(hoveredBack ? 0 : 0.22), lineWidth: 1)
                )
                .scaleEffect(hoveredBack ? 1.04 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hoveredBack)
            }
            .buttonStyle(.plain)
            .onHover { hoveredBack = $0 }
            .help("返回上一页（Esc / 返回键）")

            Spacer()

            // Subtle context pill on top-right
            if state.kind.isSeries, !state.episodes.isEmpty {
                let seasonLabel = state.selectedSeasonNumber == 0 ? "特别篇" : "第 \(state.selectedSeasonNumber) 季"
                Text("\(seasonLabel) · 已看 \(state.watchedCountInSeason) / \(state.episodes.count) 集")
                    .font(.system(size: 18 * scale, weight: .medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .padding(.horizontal, 18 * scale)
                    .padding(.vertical, 9 * scale)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.8))
            }
        }
    }

    // MARK: Upper Dynamic Apple TV+ Hero Stage

    @ViewBuilder private var heroStage: some View {
        if state.loading && state.displayTitle.isEmpty {
            HStack(spacing: 14 * scale) {
                ProgressView().controlSize(.large).tint(.white)
                Text("正在加载详情…")
                    .font(.system(size: 24 * scale, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
            }
        } else if state.isSpotlightingEpisode, let ep = state.selectedEpisode {
            episodeHeroContent(ep)
                .transition(.opacity)
                .animation(.easeOut(duration: 0.18), value: ep.id)
        } else {
            showOrMovieHeroContent
                .transition(.opacity)
        }
    }

    /// Dynamic Hero spotlight when an episode is focused/selected in the horizontal 16:9 shelf.
    private func episodeHeroContent(_ ep: EpisodeListItem) -> some View {
        let playable = state.isEpisodePlayable(ep)
        let spoilerHidden = model.prefs.hideSpoilers && !ep.isWatched
        let runtime = formatRuntime(minutes: ep.episode.runtime) ?? ep.versions.first?.file.duration.map(formatTime)
        let progress = ep.playback?.progress ?? 0
        let inProgress = !ep.isWatched && progress > 0.02 && progress < 0.98
        let file = ep.versions.first(where: \.isPlayable)?.file ?? ep.versions.first?.file
        let epBadges = TVContent.techBadgesPublic(for: file, full: true)
        let epCode = String(format: "S%dE%02d", ep.episode.seasonNumber, ep.episode.episodeNumber)
        let epName = ep.episode.title ?? ep.episode.code

        return VStack(alignment: .leading, spacing: 14 * scale) {
            // Compact show logo / name eyebrow
            HStack(spacing: 14 * scale) {
                if let logoImage {
                    Image(nsImage: logoImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 260 * scale, maxHeight: 54 * scale, alignment: .leading)
                        .shadow(color: .black.opacity(0.55), radius: 10, y: 3)
                } else {
                    Text(state.displayTitle)
                        .font(.system(size: 28 * scale, weight: .bold))
                        .foregroundStyle(.white.opacity(0.84))
                        .lineLimit(1)
                }

                Text(epCode)
                    .font(.system(size: 18 * scale, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12 * scale)
                    .padding(.vertical, 5 * scale)
                    .background(palette.accentStroke.color.opacity(0.32), in: Capsule())
                    .overlay(Capsule().stroke(palette.accentStroke.color.opacity(0.65), lineWidth: 1))
            }

            // Huge focused episode title
            Text(epName)
                .font(.system(size: 40 * scale, weight: .heavy))
                .foregroundStyle(.white)
                .lineLimit(2)
                .minimumScaleFactor(0.75)
                .shadow(color: .black.opacity(0.6), radius: 14, y: 4)
                .frame(maxWidth: 1080 * scale, alignment: .leading)

            // Large metadata + episode specs + status line
            HStack(spacing: 12 * scale) {
                let metaParts = [ep.episode.airDate, runtime].compactMap { $0 }.filter { !$0.isEmpty }
                if !metaParts.isEmpty {
                    Text(metaParts.joined(separator: "  ·  "))
                        .font(.system(size: 21 * scale, weight: .medium))
                        .foregroundStyle(.white.opacity(0.82))
                }

                if !epBadges.isEmpty {
                    HStack(spacing: 8 * scale) {
                        ForEach(epBadges.prefix(4), id: \.self) { badge in
                            TVDetailTechBadge(text: badge, scale: scale)
                        }
                    }
                }

                if !playable {
                    Text(ep.isOffline ? "来源离线" : "不可用")
                        .font(.system(size: 18 * scale, weight: .bold))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 11 * scale)
                        .padding(.vertical, 4 * scale)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                } else if ep.isWatched {
                    HStack(spacing: 5 * scale) {
                        Image(systemName: "checkmark.circle.fill")
                        Text("已观看")
                    }
                    .font(.system(size: 18 * scale, weight: .semibold))
                    .foregroundStyle(Color(red: 0.35, green: 0.88, blue: 0.48))
                } else if inProgress {
                    Text("已看 \(Int((progress * 100).rounded()))%")
                        .font(.system(size: 18 * scale, weight: .bold))
                        .foregroundStyle(Theme.accent)
                }
            }

            // Large 3-line episode synopsis
            let overviewText: String? = spoilerHidden
                ? "剧情简介已隐藏（已开启防剧透，观看后可见）"
                : (ep.episode.overview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? ep.episode.overview
                    : state.seriesDetail?.series.overview)

            if let overviewText, !overviewText.isEmpty {
                Text(overviewText)
                    .font(.system(size: 22 * scale, weight: .regular))
                    .lineSpacing(6 * scale)
                    .foregroundStyle(.white.opacity(0.90))
                    .lineLimit(3)
                    .frame(maxWidth: 1060 * scale, alignment: .leading)
                    .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
            }

            // Inline progress bar if partially watched
            if inProgress {
                HStack(spacing: 14 * scale) {
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.22))
                        Capsule().fill(Theme.accent)
                            .frame(width: max(10 * scale, 260 * scale * progress))
                    }
                    .frame(width: 260 * scale, height: 6 * scale)

                    if let p = ep.playback, let dur = p.duration, dur > 0 {
                        Text("\(formatTime(p.position)) / \(formatTime(dur))")
                            .font(.system(size: 17 * scale, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }

            actionButtonBar
                .padding(.top, 4 * scale)
        }
    }

    /// Primary Show / Movie Hero Stage (when focused on Actions, Section Tabs, Cast, or Movie).
    private var showOrMovieHeroContent: some View {
        VStack(alignment: .leading, spacing: 14 * scale) {
            // Clear Logo or Huge 58pt Heavy Title
            if let logoImage {
                Image(nsImage: logoImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 520 * scale, maxHeight: 112 * scale, alignment: .leading)
                    .shadow(color: .black.opacity(0.60), radius: 16, y: 5)
            } else {
                VStack(alignment: .leading, spacing: 5 * scale) {
                    Text(state.displayTitle)
                        .font(.system(size: 58 * scale, weight: .heavy))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.68)
                        .shadow(color: .black.opacity(0.65), radius: 18, y: 6)
                    if let orig = state.distinctOriginalTitle {
                        Text(orig)
                            .font(.system(size: 22 * scale, weight: .medium))
                            .tracking(0.8)
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                }
            }

            // Ratings + Year/Genre/Runtime + Tech Badges Ribbon
            HStack(spacing: 12 * scale) {
                if !state.ratings.isEmpty {
                    HStack(spacing: 9 * scale) {
                        ForEach(state.ratings.prefix(3), id: \.self) { rating in
                            TVDetailRatingPill(rating: rating, scale: scale)
                        }
                    }
                }

                if !heroFactsText.isEmpty {
                    Text(heroFactsText)
                        .font(.system(size: 22 * scale, weight: .medium))
                        .foregroundStyle(.white.opacity(0.84))
                        .lineLimit(1)
                }

                if !state.badges.isEmpty {
                    HStack(spacing: 8 * scale) {
                        ForEach(state.badges.prefix(4), id: \.self) { badge in
                            TVDetailTechBadge(text: badge, scale: scale)
                        }
                    }
                }
            }

            // Movie Tagline (if any)
            if let tagline = state.movieDetail?.movie.tagline, !tagline.isEmpty {
                Text("“\(tagline)”")
                    .font(.system(size: 21 * scale, weight: .semibold))
                    .italic()
                    .foregroundStyle(palette.accentStroke.color)
                    .lineLimit(1)
            }

            // Large 2–3 line overview
            if let overview = heroOverviewText, !overview.isEmpty {
                Text(overview)
                    .font(.system(size: 22 * scale, weight: .regular))
                    .lineSpacing(6 * scale)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(3)
                    .frame(maxWidth: 1060 * scale, alignment: .leading)
                    .shadow(color: .black.opacity(0.55), radius: 8, y: 2)
            }

            // Movie partial playback progress bar
            if let p = state.movieDetail?.playback, !p.isWatched, p.position > 5, let dur = p.duration, dur > 0 {
                HStack(spacing: 14 * scale) {
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.22))
                        Capsule().fill(Theme.accent)
                            .frame(width: max(10 * scale, 260 * scale * min(1, max(0, p.progress ?? 0))))
                    }
                    .frame(width: 260 * scale, height: 6 * scale)
                    Text("已看到 \(formatTime(p.position)) / \(formatTime(dur))")
                        .font(.system(size: 17 * scale, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.76))
                }
            }

            actionButtonBar
                .padding(.top, 4 * scale)
        }
    }

    private var heroFactsText: String {
        var parts: [String] = []
        if let d = state.seriesDetail {
            if let y = d.series.year { parts.append(String(y)) }
            if !d.seasons.isEmpty { parts.append("\(d.seasons.count) 季") }
            let g = d.genres.prefix(3).joined(separator: " / ")
            if !g.isEmpty { parts.append(g) }
        } else if let d = state.movieDetail {
            if let y = d.movie.year { parts.append(String(y)) }
            if let rt = formatRuntime(minutes: d.movie.runtime) { parts.append(rt) }
            let g = d.genres.prefix(3).joined(separator: " / ")
            if !g.isEmpty { parts.append(g) }
        }
        return parts.joined(separator: "  ·  ")
    }

    private var heroOverviewText: String? {
        if let o = state.seriesDetail?.series.overview, !o.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return o
        }
        if let o = state.movieDetail?.movie.overview, !o.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return o
        }
        return state.item.overview
    }

    // MARK: Horizontal Apple TV+ Action Button Strip

    @ViewBuilder private var actionButtonBar: some View {
        if !state.actionButtons.isEmpty {
            HStack(spacing: 14 * scale) {
                ForEach(Array(state.actionButtons.enumerated()), id: \.element.id) { idx, btn in
                    let isPrimary = idx == 0
                    let focused = state.focusZone == .actions && state.actionIndex == idx
                    let hovered = hoveredActionID == btn.id
                    let disabled = btn.dimmed || (btn.action == .none && btn.id != "flip-detail")

                    Button {
                        state.activateAction(at: idx, tv: tv)
                    } label: {
                        HStack(spacing: 10 * scale) {
                            if let sym = btn.symbol {
                                Image(systemName: sym)
                                    .font(.system(size: (isPrimary ? 21 : 19) * scale, weight: .bold))
                            }
                            Text(btn.title)
                                .font(.system(size: (isPrimary ? 23 : 20) * scale, weight: isPrimary ? .bold : .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(actionForeground(isPrimary: isPrimary, focused: focused, hovered: hovered, selected: btn.selected, disabled: disabled))
                        .padding(.horizontal, (isPrimary ? 32 : 24) * scale)
                        .frame(height: 62 * scale)
                        .background(
                            Capsule().fill(actionBackground(isPrimary: isPrimary, focused: focused, hovered: hovered, selected: btn.selected, disabled: disabled))
                        )
                        .overlay(
                            Capsule().stroke(
                                focused
                                    ? Color.white
                                    : (hovered ? Color.white.opacity(0.48) : (btn.selected && !isPrimary ? Theme.accent.opacity(0.55) : Color.white.opacity(isPrimary ? 0 : 0.18))),
                                lineWidth: focused ? 2.5 : 1.0
                            )
                        )
                        .shadow(color: .black.opacity(focused ? 0.55 : 0.28),
                                radius: focused ? 20 * scale : 10 * scale,
                                y: focused ? 10 * scale : 4 * scale)
                        .scaleEffect(focused && !disabled ? 1.06 : (hovered && !disabled ? 1.02 : 1.0))
                        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: focused)
                        .animation(.easeOut(duration: 0.14), value: hovered)
                    }
                    .buttonStyle(.plain)
                    .onHover { isHovering in
                        if isHovering {
                            hoveredActionID = btn.id
                        } else if hoveredActionID == btn.id {
                            hoveredActionID = nil
                        }
                    }
                }
            }
        }
    }

    private func actionForeground(isPrimary: Bool, focused: Bool, hovered: Bool, selected: Bool, disabled: Bool) -> Color {
        if disabled { return .white.opacity(0.42) }
        if focused { return .black }
        if isPrimary { return hovered ? .black : .black.opacity(0.92) }
        return selected ? Theme.accent : .white.opacity(0.94)
    }

    private func actionBackground(isPrimary: Bool, focused: Bool, hovered: Bool, selected: Bool, disabled: Bool) -> Color {
        if disabled { return focused ? Color.white.opacity(0.28) : Color.white.opacity(0.10) }
        if focused { return Color.white }
        if isPrimary { return hovered ? Color.white : Color.white.opacity(0.90) }
        if selected { return hovered ? Theme.accent.opacity(0.30) : Theme.accent.opacity(0.20) }
        return hovered ? Color.white.opacity(0.24) : Color.white.opacity(0.14)
    }

    // MARK: Section / Season + Inline Details Tab Bar

    private var sectionTabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10 * scale) {
                    if state.kind.isSeries {
                        ForEach(Array(state.seasons.enumerated()), id: \.element.season.seasonNumber) { idx, s in
                            let n = s.season.seasonNumber
                            let title = n == 0 ? "特别篇" : "第 \(n) 季"
                            let selected = state.lowerTab == .episodes && n == state.selectedSeasonNumber
                            let focused = state.focusZone == .sectionTabs && state.sectionTabIndex == idx
                            let hovered = hoveredTabIndex == idx
                            sectionTabPill(title: title, subtitle: "\(s.episodeCount) 集", selected: selected, focused: focused, hovered: hovered)
                                .id("tab-\(idx)")
                                .onHover { hoveredTabIndex = $0 ? idx : (hoveredTabIndex == idx ? nil : hoveredTabIndex) }
                                .onTapGesture {
                                    state.focusZone = .sectionTabs
                                    state.selectSectionTab(at: idx, focusContent: false)
                                }
                        }
                        let detailIdx = state.detailsTabIndex
                        let detailSelected = state.lowerTab == .details
                        let detailFocused = state.focusZone == .sectionTabs && state.sectionTabIndex == detailIdx
                        let detailHovered = hoveredTabIndex == detailIdx
                        sectionTabPill(title: "详情与演职员", subtitle: nil, selected: detailSelected, focused: detailFocused, hovered: detailHovered)
                            .id("tab-\(detailIdx)")
                            .onHover { hoveredTabIndex = $0 ? detailIdx : (hoveredTabIndex == detailIdx ? nil : hoveredTabIndex) }
                            .onTapGesture {
                                state.focusZone = .sectionTabs
                                state.selectSectionTab(at: detailIdx, focusContent: false)
                            }
                    } else {
                        if !state.people.isEmpty {
                            let castSelected = state.sectionTabIndex == 0
                            let castFocused = state.focusZone == .sectionTabs && state.sectionTabIndex == 0
                            sectionTabPill(title: "演职人员", subtitle: "\(state.people.count)", selected: castSelected, focused: castFocused, hovered: hoveredTabIndex == 0)
                                .id("tab-0")
                                .onHover { hoveredTabIndex = $0 ? 0 : (hoveredTabIndex == 0 ? nil : hoveredTabIndex) }
                                .onTapGesture {
                                    state.focusZone = .sectionTabs
                                    state.selectSectionTab(at: 0, focusContent: false)
                                }
                        }
                        let infoIdx = state.detailsTabIndex
                        let infoSelected = state.sectionTabIndex == infoIdx
                        let infoFocused = state.focusZone == .sectionTabs && state.sectionTabIndex == infoIdx
                        sectionTabPill(title: "影片详情与规格", subtitle: nil, selected: infoSelected, focused: infoFocused, hovered: hoveredTabIndex == infoIdx)
                            .id("tab-\(infoIdx)")
                            .onHover { hoveredTabIndex = $0 ? infoIdx : (hoveredTabIndex == infoIdx ? nil : hoveredTabIndex) }
                            .onTapGesture {
                                state.focusZone = .sectionTabs
                                state.selectSectionTab(at: infoIdx, focusContent: false)
                            }
                    }
                }
                .padding(.vertical, 6 * scale)
            }
            .onChange(of: state.sectionTabIndex) { _, idx in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("tab-\(idx)", anchor: .center)
                }
            }
        }
    }

    private func sectionTabPill(title: String, subtitle: String?, selected: Bool, focused: Bool, hovered: Bool) -> some View {
        HStack(spacing: 8 * scale) {
            Text(title)
                .font(.system(size: 22 * scale, weight: (selected || focused) ? .bold : .semibold))
            if let subtitle {
                Text(subtitle)
                    .font(.system(size: 16 * scale, weight: .semibold, design: .rounded))
                    .opacity(focused ? 0.65 : 0.60)
            }
        }
        .foregroundStyle(focused ? .black : .white.opacity(selected ? 1.0 : (hovered ? 0.90 : 0.62)))
        .padding(.horizontal, 22 * scale)
        .padding(.vertical, 10 * scale)
        .background(
            Capsule().fill(
                focused
                    ? Color.white
                    : (selected ? Color.white.opacity(0.22) : (hovered ? Color.white.opacity(0.14) : Color.white.opacity(0.06)))
            )
        )
        .overlay(
            Capsule().stroke(
                focused ? Color.white : (selected ? Color.white.opacity(0.32) : Color.white.opacity(0.12)),
                lineWidth: 1
            )
        )
        .scaleEffect(focused ? 1.05 : 1.0)
        .animation(.easeOut(duration: 0.15), value: focused)
        .contentShape(Capsule())
    }

    // MARK: Lower Stage (Horizontal 16:9 Episode Shelf <-> Inline Details & Cast)

    @ViewBuilder private var lowerStage: some View {
        if state.loading && state.episodes.isEmpty && state.people.isEmpty {
            HStack {
                Spacer()
                ProgressView().controlSize(.large).tint(.white)
                Spacer()
            }
            .frame(maxHeight: .infinity)
        } else if state.kind.isSeries && state.lowerTab == .episodes {
            horizontalEpisodeShelf
                .transition(.opacity)
        } else if !state.kind.isSeries && state.sectionTabIndex == 0 && !state.people.isEmpty {
            horizontalCastShelf
                .transition(.opacity)
        } else {
            inlineDetailsAndCastPanel
                .transition(.opacity)
        }
    }

    // MARK: Horizontal 16:9 Apple TV+ Episode Card Shelf

    @ViewBuilder private var horizontalEpisodeShelf: some View {
        if state.episodes.isEmpty {
            VStack(spacing: 10 * scale) {
                Text("这一季还没有可播放的剧集")
                    .font(.system(size: 24 * scale, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.62))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 28 * scale) {
                        ForEach(Array(state.episodes.enumerated()), id: \.element.id) { idx, ep in
                            let selected = state.focusZone == .episodes && state.episodeIndex == idx
                            let isCurrentTrack = state.episodeIndex == idx
                            let hovered = hoveredEpisodeID == ep.id

                            appleTVEpisodeCard(ep, selected: selected, isCurrentTrack: isCurrentTrack, hovered: hovered)
                                .id(ep.id)
                                .contentShape(Rectangle())
                                // Mouse hover ONLY highlights border lightly; NEVER steals focus/selection.
                                .onHover { isHovering in
                                    if isHovering {
                                        hoveredEpisodeID = ep.id
                                    } else if hoveredEpisodeID == ep.id {
                                        hoveredEpisodeID = nil
                                    }
                                }
                                // Mouse two-step interaction: 1st click selects & previews in Hero, 2nd click plays.
                                .onTapGesture {
                                    if state.focusZone == .episodes && state.episodeIndex == idx {
                                        if state.isEpisodePlayable(ep) {
                                            tv.perform(.playEpisode(ep.id, start: nil))
                                        }
                                    } else {
                                        state.focusZone = .episodes
                                        state.episodeIndex = idx
                                    }
                                }
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.top, 16 * scale)
                    .padding(.bottom, 26 * scale)
                }
                .onChange(of: state.episodeIndex) { _, idx in
                    guard let ep = state.episodes[safe: idx] else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(ep.id, anchor: UnitPoint(x: 0.24, y: 0.5))
                    }
                }
                .onChange(of: state.focusZone) { _, zone in
                    guard zone == .episodes, let ep = state.episodes[safe: state.episodeIndex] else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(ep.id, anchor: UnitPoint(x: 0.24, y: 0.5))
                    }
                }
                .onAppear {
                    if let ep = state.episodes[safe: state.episodeIndex] {
                        proxy.scrollTo(ep.id, anchor: UnitPoint(x: 0.24, y: 0.5))
                    }
                }
            }
        }
    }

    private func appleTVEpisodeCard(_ ep: EpisodeListItem, selected: Bool, isCurrentTrack: Bool, hovered: Bool) -> some View {
        let playable = state.isEpisodePlayable(ep)
        let spoilerHidden = model.prefs.hideSpoilers && !ep.isWatched
        let runtime = formatRuntime(minutes: ep.episode.runtime) ?? ep.versions.first?.file.duration.map(formatTime)
        let progress = ep.playback?.progress ?? 0
        let inProgress = !ep.isWatched && progress > 0.02 && progress < 0.98
        let file = ep.versions.first(where: \.isPlayable)?.file ?? ep.versions.first?.file
        let topBadge = TVContent.techBadgesPublic(for: file, full: false).first

        let cardW = 420 * scale
        let cardH = 236 * scale

        return VStack(alignment: .leading, spacing: 12 * scale) {
            ZStack {
                ArtworkImage(
                    source: ep.episode.stillSource,
                    fallbacks: state.backdropSource.map { [$0] } ?? [],
                    placeholderSymbol: "play.rectangle",
                    blur: spoilerHidden,
                    isOffline: ep.isOffline
                )
                .frame(width: cardW, height: cardH)
                .grayscale(ep.isOffline ? 1 : 0)
                .opacity(playable ? 1.0 : 0.52)

                // Soft bottom scrim for progress bar & badges
                VStack {
                    Spacer()
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 86 * scale)
                }

                // Centered high-contrast Play cue when selected/focused
                if selected && playable {
                    VStack(spacing: 8 * scale) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 24 * scale, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 58 * scale, height: 58 * scale)
                            .background(Color.white.opacity(0.95), in: Circle())
                            .shadow(color: .black.opacity(0.50), radius: 14, y: 5)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.88)))
                }
            }
            .frame(width: cardW, height: cardH)
            .overlay(alignment: .topLeading) {
                HStack(spacing: 6 * scale) {
                    Text(String(format: "E%02d", ep.episode.episodeNumber))
                        .font(.system(size: 15 * scale, weight: .bold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10 * scale)
                        .padding(.vertical, 5 * scale)
                        .background(Color.black.opacity(0.66), in: RoundedRectangle(cornerRadius: 8 * scale, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8 * scale, style: .continuous)
                                .stroke(.white.opacity(0.22), lineWidth: 0.8)
                        )
                    if let topBadge {
                        Text(topBadge)
                            .font(.system(size: 13 * scale, weight: .bold))
                            .foregroundStyle(.white.opacity(0.92))
                            .padding(.horizontal, 8 * scale)
                            .padding(.vertical, 5 * scale)
                            .background(Color.black.opacity(0.58), in: RoundedRectangle(cornerRadius: 8 * scale, style: .continuous))
                    }
                }
                .padding(12 * scale)
            }
            .overlay(alignment: .topTrailing) {
                if model.prefs.watchedIndicators, ep.isWatched {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24 * scale, weight: .bold))
                        .foregroundStyle(.white, Color(red: 0.22, green: 0.78, blue: 0.36))
                        .padding(12 * scale)
                        .shadow(color: .black.opacity(0.55), radius: 6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if !playable {
                    Text(ep.isOffline ? "来源离线" : "不可用")
                        .font(.system(size: 14 * scale, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10 * scale)
                        .padding(.vertical, 4 * scale)
                        .background(Color.orange.opacity(0.85), in: Capsule())
                        .padding(.leading, 12 * scale)
                        .padding(.bottom, 14 * scale)
                } else if selected {
                    Text("再次点击播放")
                        .font(.system(size: 14 * scale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 11 * scale)
                        .padding(.vertical, 4 * scale)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.leading, 12 * scale)
                        .padding(.bottom, inProgress ? 16 * scale : 12 * scale)
                }
            }
            .overlay(alignment: .bottom) {
                if inProgress {
                    ZStack(alignment: .leading) {
                        Rectangle().fill(Color.black.opacity(0.55))
                        Rectangle().fill(Theme.accent)
                            .frame(width: cardW * min(1, max(0, progress)))
                    }
                    .frame(height: 5 * scale)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 18 * scale, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18 * scale, style: .continuous)
                    .stroke(
                        selected
                            ? Color.white
                            : (hovered ? Color.white.opacity(0.45) : (isCurrentTrack ? Color.white.opacity(0.28) : Color.white.opacity(0.14))),
                        lineWidth: selected ? 3.2 * scale : (hovered ? 1.8 * scale : 1.0)
                    )
            )
            .shadow(color: .black.opacity(selected ? 0.72 : 0.36),
                    radius: selected ? 24 * scale : 10 * scale,
                    y: selected ? 14 * scale : 6 * scale)
            .scaleEffect(selected ? 1.055 : 1.0, anchor: .center)
            .zIndex(selected ? 2 : 0)

            // Large readable episode title & metadata beneath 16:9 still
            VStack(alignment: .leading, spacing: 5 * scale) {
                HStack(alignment: .firstTextBaseline, spacing: 8 * scale) {
                    Text("\(ep.episode.episodeNumber). \(ep.episode.title ?? ep.episode.code)")
                        .font(.system(size: 23 * scale, weight: selected ? .bold : .semibold))
                        .foregroundStyle(selected ? .white : .white.opacity(playable ? 0.86 : 0.45))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if let runtime {
                        Text(runtime)
                            .font(.system(size: 17 * scale, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(selected ? 0.78 : 0.54))
                    }
                }

                let subParts: [String] = [
                    ep.episode.airDate,
                    inProgress ? "已看 \(Int((progress * 100).rounded()))%" : (ep.isWatched ? "已观看" : nil)
                ].compactMap { $0 }.filter { !$0.isEmpty }

                if !subParts.isEmpty {
                    Text(subParts.joined(separator: " · "))
                        .font(.system(size: 17 * scale, weight: .regular))
                        .foregroundStyle(inProgress && selected ? Theme.accent : .white.opacity(selected ? 0.72 : 0.50))
                        .lineLimit(1)
                }
            }
            .frame(width: cardW, alignment: .leading)
            .offset(y: selected ? 7 * scale : 0)
        }
        .frame(width: cardW, alignment: .leading)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: selected)
        .animation(.easeOut(duration: 0.14), value: hovered)
    }

    // MARK: Inline Details & Cast Panel (Stays Inside TV Mode — Never Leaves to Legacy Screen)

    private var inlineDetailsAndCastPanel: some View {
        HStack(alignment: .top, spacing: 36 * scale) {
            // Left: Full Synopsis + Complete Metadata & Technical Specs Card
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 18 * scale) {
                    if let fullOverview = heroOverviewText, !fullOverview.isEmpty {
                        VStack(alignment: .leading, spacing: 8 * scale) {
                            Text("剧情简介")
                                .font(.system(size: 18 * scale, weight: .bold))
                                .foregroundStyle(.white.opacity(0.56))
                            Text(fullOverview)
                                .font(.system(size: 21 * scale, weight: .regular))
                                .lineSpacing(6 * scale)
                                .foregroundStyle(.white.opacity(0.92))
                        }
                    }

                    // Structured Info & Tech Specs Grid
                    HStack(alignment: .top, spacing: 28 * scale) {
                        if !state.badges.isEmpty {
                            VStack(alignment: .leading, spacing: 8 * scale) {
                                Text("音视频规格")
                                    .font(.system(size: 17 * scale, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.54))
                                HStack(spacing: 8 * scale) {
                                    ForEach(state.badges, id: \.self) { badge in
                                        TVDetailTechBadge(text: badge, scale: scale)
                                    }
                                }
                            }
                        }

                        if !state.ratings.isEmpty {
                            VStack(alignment: .leading, spacing: 8 * scale) {
                                Text("评分")
                                    .font(.system(size: 17 * scale, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.54))
                                HStack(spacing: 8 * scale) {
                                    ForEach(state.ratings, id: \.self) { r in
                                        TVDetailRatingPill(rating: r, scale: scale)
                                    }
                                }
                            }
                        }

                        if let versionSummary = versionSummaryText {
                            VStack(alignment: .leading, spacing: 8 * scale) {
                                Text("媒体版本")
                                    .font(.system(size: 17 * scale, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.54))
                                Text(versionSummary)
                                    .font(.system(size: 19 * scale, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                            }
                        }
                    }
                }
                .padding(.vertical, 6 * scale)
            }
            .frame(maxWidth: state.people.isEmpty ? 1200 * scale : 720 * scale, maxHeight: .infinity, alignment: .topLeading)

            // Right: Horizontal Cast & Crew Shelf (when present for series inline details)
            if state.kind.isSeries, !state.people.isEmpty {
                VStack(alignment: .leading, spacing: 10 * scale) {
                    Text("演职人员")
                        .font(.system(size: 18 * scale, weight: .bold))
                        .foregroundStyle(.white.opacity(0.56))
                    horizontalCastShelf(edgeInset: 8 * scale)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(.horizontal, horizontalInset)
        .padding(.top, 10 * scale)
        .padding(.bottom, 22 * scale)
    }

    private var versionSummaryText: String? {
        if let m = state.movieDetail {
            let count = m.versions.count
            let playable = m.versions.filter(\.isPlayable).count
            if count > 0 {
                return "\(playable) / \(count) 个可用版本"
            }
        } else if let s = state.seriesDetail {
            let totalEps = s.seasons.reduce(0) { $0 + $1.episodeCount }
            let watchedEps = s.seasons.reduce(0) { $0 + $1.watchedEpisodeCount }
            return "共 \(s.seasons.count) 季 · \(totalEps) 集（已看 \(watchedEps) 集）"
        }
        return nil
    }

    private var horizontalCastShelf: some View {
        horizontalCastShelf(edgeInset: horizontalInset)
    }

    private func horizontalCastShelf(edgeInset: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 22 * scale) {
                    ForEach(Array(state.people.enumerated()), id: \.element.id) { idx, entry in
                        let focused = state.focusZone == .cast && state.castIndex == idx
                        TVDetailCastCard(entry: entry, palette: palette, focused: focused, scale: scale)
                            .id(entry.id)
                            .onTapGesture {
                                state.focusZone = .cast
                                state.castIndex = idx
                            }
                    }
                }
                .padding(.horizontal, edgeInset)
                .padding(.top, 12 * scale)
                .padding(.bottom, 18 * scale)
            }
            .onChange(of: state.castIndex) { _, idx in
                guard let p = state.people[safe: idx] else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(p.id, anchor: UnitPoint(x: 0.28, y: 0.5))
                }
            }
        }
    }
}

// MARK: - Full-Bleed Dynamic Backdrop & 10-Foot Helper Components

private struct TVDetailFullBackdrop: View {
    private struct Target: Equatable {
        let source: ArtworkSource
        let blurred: Bool
        var key: String { "\(blurred ? "blur" : "sharp")-\(source.key)" }
    }

    let source: ArtworkSource?
    let blurred: Bool
    let palette: PosterPalette
    let viewportSize: CGSize

    @State private var displayedImage: NSImage?
    @State private var displayedKey: String?
    @State private var displayedBlurred = false

    private var desired: Target? {
        guard let source, source.hasContent else { return nil }
        return Target(source: source, blurred: blurred)
    }

    private let canvasDark = Color(red: 0.045, green: 0.05, blue: 0.068)

    var body: some View {
        ZStack {
            // Deep atmospheric base subtly tinted by poster palette
            LinearGradient(
                colors: [palette.deepTop.color.opacity(0.65), canvasDark],
                startPoint: .topTrailing,
                endPoint: .bottomLeading
            )

            if let displayedImage {
                Image(nsImage: displayedImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: viewportSize.width, height: viewportSize.height, alignment: .top)
                    .clipped()
                    .blur(radius: displayedBlurred ? 28 : 0)
                    .scaleEffect(displayedBlurred ? 1.06 : 1.0)
                    .opacity(displayedBlurred ? 0.58 : 0.88)
                    .id(displayedKey ?? "detail-bg")
                    .transition(.opacity)
            }

            // Subtle ambient glow from dominant poster hue
            RadialGradient(
                stops: [
                    .init(color: palette.primaryGlow.color.opacity(0.24), location: 0.0),
                    .init(color: .clear, location: 1.0)
                ],
                center: UnitPoint(x: 0.16, y: 0.26),
                startRadius: 10,
                endRadius: max(viewportSize.width, viewportSize.height) * 0.55
            )

            // Left-to-right readability scrim (razor-sharp left text, vivid upper-right still/backdrop)
            LinearGradient(
                stops: [
                    .init(color: canvasDark.opacity(0.92), location: 0.0),
                    .init(color: canvasDark.opacity(0.74), location: 0.34),
                    .init(color: canvasDark.opacity(0.30), location: 0.64),
                    .init(color: canvasDark.opacity(0.10), location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )

            // Bottom-to-top theatrical scrim grounding the horizontal shelf
            LinearGradient(
                stops: [
                    .init(color: canvasDark.opacity(0.45), location: 0.0),
                    .init(color: .clear, location: 0.16),
                    .init(color: canvasDark.opacity(0.22), location: 0.40),
                    .init(color: canvasDark.opacity(0.84), location: 0.64),
                    .init(color: canvasDark.opacity(0.96), location: 0.82),
                    .init(color: canvasDark, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .frame(width: viewportSize.width, height: viewportSize.height)
        .clipped()
        .animation(.easeInOut(duration: 0.36), value: displayedKey)
        .task(id: desired?.key ?? "nil") {
            guard let target = desired else {
                displayedImage = nil
                displayedKey = nil
                displayedBlurred = false
                return
            }
            if displayedImage != nil {
                try? await Task.sleep(nanoseconds: 90_000_000)
                guard !Task.isCancelled else { return }
            }
            let pixel = ArtworkLoader.bucket(for: viewportSize)
            let loaded: NSImage?
            if let cached = ArtworkLoader.shared.cached(target.source, maxPixel: pixel) {
                loaded = cached
            } else {
                loaded = await ArtworkLoader.shared.image(for: target.source, maxPixel: pixel)
            }
            guard !Task.isCancelled else { return }
            if let loaded {
                displayedImage = loaded
                displayedKey = target.key
                displayedBlurred = target.blurred
            }
        }
    }
}

private struct TVDetailTechBadge: View {
    let text: String
    let scale: CGFloat

    var body: some View {
        Text(text)
            .font(.system(size: 16 * scale, weight: .bold))
            .tracking(0.4)
            .foregroundStyle(.white.opacity(0.94))
            .padding(.horizontal, 11 * scale)
            .padding(.vertical, 5 * scale)
            .background(
                RoundedRectangle(cornerRadius: 8 * scale, style: .continuous)
                    .fill(Color.white.opacity(0.14))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8 * scale, style: .continuous)
                    .stroke(Color.white.opacity(0.26), lineWidth: 1)
            )
    }
}

private struct TVDetailRatingPill: View {
    let rating: HeroRating
    let scale: CGFloat

    private var label: String {
        switch rating.source.lowercased() {
        case "imdb": "IMDb"
        case "tmdb": "TMDB"
        case "douban": "豆瓣"
        case "rotten_tomatoes", "rottentomatoes", "rt": "烂番茄"
        case "metacritic": "MC"
        case "tvmaze": "TV"
        case "personal": "我的"
        default: rating.source.uppercased()
        }
    }

    private var dotColor: Color {
        switch rating.source.lowercased() {
        case "imdb": Color(red: 0.96, green: 0.77, blue: 0.09)
        case "tmdb": Color(red: 0.01, green: 0.82, blue: 0.47)
        case "douban": Color(red: 0.26, green: 0.74, blue: 0.34)
        case "rotten_tomatoes", "rottentomatoes", "rt": Color(red: 0.95, green: 0.28, blue: 0.22)
        case "personal": Theme.accent
        default: Color.white.opacity(0.75)
        }
    }

    var body: some View {
        HStack(spacing: 7 * scale) {
            Circle()
                .fill(dotColor)
                .frame(width: 8 * scale, height: 8 * scale)
            Text(label)
                .font(.system(size: 17 * scale, weight: .semibold))
                .foregroundStyle(.white.opacity(0.72))
            Text(rating.value)
                .font(.system(size: 19 * scale, weight: .bold))
                .monospacedDigit()
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 13 * scale)
        .padding(.vertical, 6 * scale)
        .background(
            Capsule().fill(Color.white.opacity(0.12))
        )
        .overlay(
            Capsule().stroke(Color.white.opacity(0.20), lineWidth: 1)
        )
    }
}

private struct TVDetailCastCard: View {
    let entry: CastEntry
    let palette: PosterPalette
    let focused: Bool
    let scale: CGFloat
    @State private var avatar: NSImage?

    private var initials: String {
        let trimmed = entry.person.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "?" }
        let words = trimmed.split(separator: " ")
        if words.count >= 2, let a = words.first?.first, let b = words.last?.first {
            return String([a, b]).uppercased()
        }
        return String(trimmed.prefix(2)).uppercased()
    }

    var body: some View {
        VStack(spacing: 10 * scale) {
            Group {
                if let avatar {
                    Image(nsImage: avatar)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ZStack {
                        palette.primaryGlow.color.opacity(0.45)
                        Text(initials)
                            .font(.system(size: 24 * scale, weight: .bold))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                }
            }
            .frame(width: 104 * scale, height: 104 * scale)
            .clipShape(Circle())
            .overlay(
                Circle().stroke(focused ? Color.white : Color.white.opacity(0.24), lineWidth: focused ? 3 : 1.2)
            )
            .shadow(color: .black.opacity(focused ? 0.55 : 0.35), radius: focused ? 14 : 6, y: 5)

            Text(entry.person.name)
                .font(.system(size: 20 * scale, weight: focused ? .bold : .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)

            Text(entry.role == .director ? "导演" : (entry.character ?? "演员"))
                .font(.system(size: 16 * scale, weight: .regular))
                .foregroundStyle(.white.opacity(focused ? 0.78 : 0.56))
                .lineLimit(1)
        }
        .padding(.horizontal, 14 * scale)
        .padding(.vertical, 16 * scale)
        .frame(width: 176 * scale)
        .background(
            RoundedRectangle(cornerRadius: 18 * scale, style: .continuous)
                .fill(focused ? Color.white.opacity(0.16) : Color.white.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18 * scale, style: .continuous)
                .stroke(focused ? Color.white.opacity(0.85) : Color.white.opacity(0.10), lineWidth: focused ? 2 : 1)
        )
        .scaleEffect(focused ? 1.05 : 1.0)
        .animation(.spring(response: 0.22, dampingFraction: 0.82), value: focused)
        .task(id: entry.person.profileURL) {
            avatar = nil
            guard let raw = entry.person.profileURL, let url = URL(string: raw) else { return }
            let loaded = await ArtworkLoader.shared.image(for: .remote(url), maxPixel: 256)
            guard !Task.isCancelled else { return }
            avatar = loaded
        }
    }
}

// MARK: - iPod Quick-Scroll HUD

/// Subtle translucent iPod Classic-style index pill shown during rapid Cover Flow glides.
struct TVQuickScrollHUD: View {
    let title: String
    let index: Int
    let total: Int
    let visible: Bool
    let scale: CGFloat

    private var badgeChar: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return "#" }
        return String(first).uppercased()
    }

    var body: some View {
        HStack(spacing: 14 * scale) {
            Text(badgeChar)
                .font(.system(size: 32 * scale, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(minWidth: 38 * scale)
            VStack(alignment: .leading, spacing: 2 * scale) {
                Text(title)
                    .font(.system(size: 16 * scale, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
                    .frame(maxWidth: 220 * scale, alignment: .leading)
                Text("\(index + 1) / \(total)")
                    .font(.system(size: 14 * scale, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.58))
            }
        }
        .padding(.horizontal, 22 * scale)
        .padding(.vertical, 12 * scale)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Capsule().fill(Color.black.opacity(0.42)))
        .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 1))
        .shadow(color: .black.opacity(0.45), radius: 16 * scale, y: 8 * scale)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.92)
        .animation(.easeOut(duration: 0.22), value: visible)
        .allowsHitTesting(false)
    }
}
