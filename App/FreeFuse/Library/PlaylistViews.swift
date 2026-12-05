import AppKit
import MediaLibrary
import SwiftUI

// Playlists got the same visual language as Home and the movie / show pages:
// the index is a wall of artwork collages, the detail page is a cinematic hero,
// a Continue Watching shelf and an ordered, draggable queue.

// MARK: - Artwork / labels

extension PlaylistEntry {
    /// Portrait poster for the index card fan: the movie poster, or the show poster for an episode.
    var cardSource: ArtworkSource {
        switch ref {
        case .movie:
            return .library(ref, url: posterURL, path: posterPath)
        case .episode:
            if let seriesID {
                return .library(.series(seriesID), url: posterURL, path: posterPath)
            }
            return .remote(posterURL.flatMap(URL.init(string:)))
        case .series:
            return .library(ref, url: posterURL, path: posterPath)
        }
    }

    /// 16:9 still / backdrop for continue cards, rows and the hero.
    var landscapeSource: ArtworkSource {
        switch ref {
        case .episode:
            if let stillURL { return .library(ref, url: stillURL, path: nil) }
            if backdropURL != nil || backdropPath != nil { return .backdrop(url: backdropURL, path: backdropPath) }
            return cardSource
        case .movie:
            if backdropURL != nil || backdropPath != nil { return .backdrop(url: backdropURL, path: backdropPath) }
            return cardSource
        case .series:
            return cardSource
        }
    }

    /// Ordered fallback chain for 16:9 landscape cards (still → backdrop → poster).
    var landscapeFallbacks: [ArtworkSource] {
        var out: [ArtworkSource] = []
        if backdropURL != nil || backdropPath != nil {
            let bd: ArtworkSource = .backdrop(url: backdropURL, path: backdropPath)
            if bd != landscapeSource { out.append(bd) }
        }
        if cardSource != landscapeSource { out.append(cardSource) }
        return out
    }

    /// Full-bleed hero art. A movie without a real backdrop uses its poster as the blurred wash instead.
    var heroBackdrop: ArtworkSource? {
        switch ref {
        case .episode:
            if let stillURL { return .library(ref, url: stillURL, path: nil) }
            if backdropURL != nil || backdropPath != nil { return .backdrop(url: backdropURL, path: backdropPath) }
            return nil
        case .movie:
            guard backdropURL != nil || backdropPath != nil else { return nil }
            return .backdrop(url: backdropURL, path: backdropPath)
        case .series:
            return nil
        }
    }

    /// "S2 • E5" from "S02E05".
    var shortCode: String? {
        guard let code = episodeCode, code.hasPrefix("S"),
              let e = code.firstIndex(of: "E") else { return nil }
        let season = code[code.index(after: code.startIndex)..<e]
        let episode = code[code.index(after: e)...]
        guard let s = Int(season), let n = Int(episode) else { return code }
        return "S\(s) • E\(n)"
    }

    /// An episode without its own title uses the show name, not the code twice.
    var rowTitle: String {
        if let code = episodeCode, title == code { return seriesTitle ?? title }
        return title
    }

    /// Compact runtime + resolution / HDR line for a queue row.
    var metaText: String {
        var parts: [String] = []
        if let runtime, runtime > 0 {
            parts.append(formatTotalDuration(Double(runtime) * 60))
        } else if let duration, duration > 0 {
            parts.append(formatTotalDuration(duration))
        }
        if let resolution { parts.append(resolution.displayName) }
        if let hdrType, hdrType != .sdr { parts.append(hdrType.displayName) }
        return parts.joined(separator: " · ")
    }

    var remainingText: String? {
        remaining.map { "剩余 " + formatTime($0) }
    }

    /// Where tapping the text goes.
    var page: Page {
        switch ref {
        case .movie(let id): .movie(id)
        case .series(let id): .series(id)
        case .episode(let id): .episode(id)
        }
    }
}

extension PlaylistSummary {
    var countText: String {
        guard entryCount > 0 else { return "空播放列表" }
        var parts = ["\(entryCount) 项"]
        if inProgressCount > 0 { parts.append("\(inProgressCount) 项在播") }
        if let totalDuration { parts.append(formatTotalDuration(totalDuration)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Index

struct PlaylistsView: View {
    @EnvironmentObject var model: AppModel
    @State private var summaries: [PlaylistSummary] = []
    @State private var loaded = false

    private let columns = [GridItem(.adaptive(minimum: 320, maximum: 420), spacing: 20, alignment: .top)]

    var body: some View {
        ScrollView {
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, minHeight: 320)
            } else if summaries.isEmpty {
                emptyState
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("我的播放列表").font(.system(size: 22, weight: .bold))
                        Spacer()
                        Text("\(summaries.count) 个").font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.top, 24)
                    LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
                        ForEach(summaries) { summary in PlaylistCard(summary: summary) }
                        NewPlaylistCard()
                    }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.top, 14)
                    .padding(.bottom, 30)
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("播放列表")
        .navigationSubtitle(loaded ? "\(summaries.count) 个播放列表" : "")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.promptNewPlaylist() } label: { Label("新建播放列表", systemImage: "plus") }
            }
        }
        .task(id: model.refreshToken) { await load() }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "list.bullet.rectangle.portrait")
                .font(.system(size: 58, weight: .regular)).foregroundStyle(Theme.accent.opacity(0.85))
            Text("还没有播放列表").font(.system(size: 26, weight: .bold))
            Text("把想看的电影和剧集按自己的顺序排好，随时接着看。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            Button { model.promptNewPlaylist() } label: { Label("新建播放列表", systemImage: "plus") }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 4)
        }
        .frame(maxWidth: .infinity, minHeight: 460)
        .padding(40)
    }

    private func load() async {
        do { summaries = try await model.store.playlistSummaries() }
        catch {
            summaries = []
            model.lastError = "无法读取播放列表：" + AppModel.describe(error)
        }
        loaded = true
        ArtworkLoader.shared.prefetch(summaries.flatMap { $0.previews.map(\.cardSource) })
    }
}

private struct PlaylistCard: View {
    let summary: PlaylistSummary
    @EnvironmentObject var model: AppModel
    @State private var hover = false

    private var previewSources: [ArtworkSource] {
        var seen = Set<ArtworkSource>()
        return summary.previews.map(\.cardSource).filter { seen.insert($0).inserted }
    }
    private var wash: ArtworkSource? { previewSources.first }

    var body: some View {
        Button { model.path.append(.playlist(summary.id, summary.playlist.name)) } label: {
            ZStack(alignment: .bottomLeading) {
                background
                PlaylistPosterFan(sources: previewSources, hover: hover).padding(.bottom, 30)
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.35),
                    .init(color: .black.opacity(0.25), location: 0.60),
                    .init(color: .black.opacity(0.86), location: 1.0),
                ], startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 3) {
                    Text(summary.playlist.name)
                        .font(.system(size: 18, weight: .bold)).foregroundStyle(.white)
                        .lineLimit(1)
                    Text(summary.countText)
                        .font(.system(size: 12)).foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                if summary.inProgressCount > 0 {
                    Text("在播 \(summary.inProgressCount)")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Theme.accent, in: Capsule())
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                if hover {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.28), lineWidth: 0.5))
                        .padding(14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .transition(.opacity)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(hover ? 0.28 : 0.15), radius: hover ? 16 : 8, y: 4)
            .scaleEffect(hover ? 1.02 : 1)
            .animation(.easeOut(duration: 0.16), value: hover)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel("\(summary.playlist.name)，\(summary.countText)")
        .contextMenu { menu }
    }

    @ViewBuilder private var background: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.16), Color(white: 0.25)], startPoint: .top, endPoint: .bottom)
            if let wash {
                ArtworkImage(source: wash, placeholderSymbol: "film")
                    .blur(radius: 40).opacity(0.55).saturation(1.2)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var menu: some View {
        Button("播放全部") { playAll() }.disabled(summary.entryCount == 0)
        Button("随机播放") { playAll(shuffled: true) }.disabled(summary.entryCount == 0)
        Divider()
        Button("重命名…") {
            PlaylistActions.rename(id: summary.id, currentName: summary.playlist.name, model: model)
        }
        Button("删除播放列表", role: .destructive) {
            PlaylistActions.confirmDelete(id: summary.id, name: summary.playlist.name, model: model)
        }
    }

    private func playAll(shuffled: Bool = false) {
        Task {
            do {
                let entries = try await model.store.playlistEntries(playlistID: summary.id)
                model.playPlaylist(entries, shuffled: shuffled)
            } catch { model.lastError = "无法读取播放列表：" + AppModel.describe(error) }
        }
    }
}

private struct PlaylistPosterFan: View {
    let sources: [ArtworkSource]
    var hover: Bool

    var body: some View {
        GeometryReader { geo in
            let items = Array(sources.prefix(3))
            let width = geo.size.width
            let posterWidth = min(86, max(62, width * 0.22))
            let posterHeight = posterWidth * 1.5
            let spread = width * (items.count <= 1 ? 0 : 0.16)
            let center = (CGFloat(items.count) - 1) / 2
            ZStack {
                // A one-show playlist still reads as a stack of artwork, not a lonely poster.
                if items.count == 1, let only = items.first {
                    ForEach([-1.0, 1.0], id: \.self) { direction in
                        ArtworkImage(source: only, placeholderSymbol: "film")
                            .frame(width: posterWidth, height: posterHeight)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(.white.opacity(0.10), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.3), radius: 6, y: 3)
                            .rotationEffect(.degrees(direction * 5))
                            .offset(x: direction * 7, y: 4)
                            .opacity(0.62)
                    }
                }
                ForEach(Array(items.enumerated()), id: \.offset) { index, source in
                    let offset = CGFloat(index) - center
                    ArtworkImage(source: source, placeholderSymbol: "film")
                        .frame(width: posterWidth, height: posterHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(.white.opacity(0.12), lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                        .rotationEffect(.degrees(Double(offset) * (hover ? 9 : 7)))
                        .offset(x: offset * spread * (hover ? 1.12 : 1), y: abs(offset) * 6)
                }
            }
            .frame(width: width, height: geo.size.height)
            .animation(.spring(response: 0.3, dampingFraction: 0.78), value: hover)
        }
    }
}

private struct NewPlaylistCard: View {
    @EnvironmentObject var model: AppModel
    @State private var hover = false

    var body: some View {
        Button { model.promptNewPlaylist() } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.primary.opacity(hover ? 0.05 : 0.025))
                VStack(spacing: 10) {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(Color.primary.opacity(0.06), in: Circle())
                    Text("新建播放列表").font(.system(size: 15, weight: .semibold))
                    Text("把想看的排成自己的顺序").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(hover ? Theme.accent.opacity(0.6) : Color.secondary.opacity(0.3),
                              style: StrokeStyle(lineWidth: 1.5, dash: [6, 6])))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel("新建播放列表")
    }
}

// MARK: - Detail

struct PlaylistDetailView: View {
    let playlistID: Int64
    let name: String
    @EnvironmentObject var model: AppModel
    @State private var entries: [PlaylistEntry] = []
    @State private var loaded = false
    @State private var dragging: PlaylistEntry?
    @State private var dragOrigin: Int?

    private var currentName: String {
        model.playlists.first { $0.id == playlistID }?.name ?? name
    }
    private var exists: Bool { model.playlists.contains { $0.id == playlistID } }

    private var inProgressEntries: [PlaylistEntry] {
        entries.filter(\.isInProgress).sorted {
            let a = $0.lastPlayedAt ?? .distantPast
            let b = $1.lastPlayedAt ?? .distantPast
            return a == b ? $0.item.position < $1.item.position : a > b
        }
    }
    private var inProgressCount: Int { inProgressEntries.count }

    private var totalDuration: Double? {
        let known = entries.compactMap(\.duration)
        return known.isEmpty ? nil : known.reduce(0, +)
    }

    private var orderSummary: String {
        var parts = ["\(entries.count) 项"]
        if inProgressCount > 0 { parts.append("\(inProgressCount) 项在播") }
        if let totalDuration { parts.append("共 " + formatTotalDuration(totalDuration)) }
        return parts.joined(separator: " · ")
    }

    /// Most recent playable in-progress entry; otherwise the first playable entry; otherwise the first entry.
    private var heroFeatured: PlaylistEntry? {
        if let firstPlayable = entries.first(where: { model.isPlayable($0) }) {
            let inProgress = entries.filter { model.isPlayable($0) && $0.isInProgress }.sorted {
                let a = $0.lastPlayedAt ?? .distantPast
                let b = $1.lastPlayedAt ?? .distantPast
                return a == b ? $0.item.position < $1.item.position : a > b
            }
            return inProgress.first ?? firstPlayable
        }
        return entries.first
    }

    var body: some View {
        ScrollView {
            if !loaded {
                ProgressView().frame(maxWidth: .infinity, minHeight: 320)
            } else if !exists {
                notFound
            } else if entries.isEmpty {
                emptyContent
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    hero
                    if !inProgressEntries.isEmpty { continueShelf }
                    orderSection
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .heroPageChrome()
        .navigationTitle(currentName)
        .navigationSubtitle(loaded ? (entries.isEmpty ? "空播放列表" : "\(entries.count) 项") : "")
        .toolbar {
            if exists {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { model.playPlaylist(entries) } label: { Image(systemName: "play.fill") }
                        .help("播放全部").disabled(entries.isEmpty)
                    Menu { playlistMenu() } label: { Image(systemName: "ellipsis") }.help("更多")
                }
            }
        }
        .task(id: model.refreshToken) { await load() }
    }

    // MARK: Hero

    @ViewBuilder private var hero: some View {
        if let featured = heroFeatured {
            let resuming = featured.isInProgress
            let playable = model.isPlayable(featured)
            let resumeDetail: String? = (playable && resuming && featured.position > 0) ? formatTime(featured.position) : nil
            let heroProgress: Double? = (playable && resuming) ? (featured.progress ?? 0.06) : nil
            let restart: (() -> Void)? = (playable && resuming)
                ? { model.playPlaylist(entries, from: featured, startOverride: 0) } : nil
            PrePlayHero(
                backdrop: featured.heroBackdrop,
                wash: featured.cardSource,
                title: currentName,
                heading: heroHeading(featured),
                facts: heroFacts,
                badges: heroBadges(featured),
                overview: heroOverview(featured),
                ratings: [],
                playTitle: !playable ? "不可用" : resuming ? "继续播放" : "播放全部",
                playDetail: resumeDetail,
                progress: heroProgress,
                playDisabled: !playable,
                spoiler: model.prefs.hideSpoilers && !featured.isWatched && !resuming,
                restart: restart,
                play: {
                    if playable {
                        if resuming { model.playPlaylist(entries, from: featured) }
                        else { model.playPlaylist(entries) }
                    } else {
                        model.lastError = "播放列表中没有可播放的内容。"
                    }
                }) {
                CircleButton(symbol: "shuffle", help: "随机播放") {
                    model.playPlaylist(entries, shuffled: true)
                }
                CircleMenu(symbol: "ellipsis", help: "更多") { playlistMenu() }
            }
        }
    }

    private func heroHeading(_ entry: PlaylistEntry) -> String? {
        if let code = entry.episodeCode {
            if entry.title == code { return code }
            return code + " - " + entry.title
        }
        return entry.title
    }

    private var heroFacts: [String] {
        var facts = ["\(entries.count) 项"]
        if inProgressCount > 0 { facts.append("\(inProgressCount) 项在播") }
        if let totalDuration { facts.append("共 " + formatTotalDuration(totalDuration)) }
        if entries.allSatisfy({ $0.isWatched }) { facts.append("已全部看完") }
        return facts
    }

    private func heroBadges(_ entry: PlaylistEntry) -> [String] {
        var badges: [String] = []
        if let resolution = entry.resolution { badges.append(resolution.displayName) }
        if let hdr = entry.hdrType, hdr != .sdr { badges.append(hdr.displayName) }
        return badges
    }

    private func heroOverview(_ featured: PlaylistEntry) -> String? {
        if featured.isInProgress, let overview = featured.overview, !overview.isEmpty {
            return overview
        }
        if entries.count == 1 { return featured.overview }
        var seen = Set<String>()
        let names = entries.compactMap { entry -> String? in
            let name = entry.seriesTitle ?? entry.rowTitle
            return seen.insert(name).inserted ? name : nil
        }.prefix(5)
        guard let first = names.first else { return nil }
        if names.count == 1, entries.count > 1 {
            return "包含 \(first) 的 \(entries.count) 项"
        }
        let more = entries.count > names.count ? " 等 \(entries.count) 项" : ""
        return "包含 " + names.joined(separator: "、") + more
    }

    // MARK: Continue Watching

    private var continueShelf: some View {
        Shelf(title: "继续观看", horizontalPadding: 44) {
            ForEach(inProgressEntries) { entry in
                PlaylistContinueCard(entry: entry, entries: entries) { remove(entry) }
            }
        }
        .padding(.top, 10)
    }

    // MARK: Ordered queue

    private var orderSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("播放顺序").font(.system(size: 17, weight: .bold))
                Spacer()
                Text(orderSummary).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            LazyVStack(spacing: 8) {
                ForEach(Array(entries.enumerated()), id: \.element.id) { pair in
                    let index = pair.offset
                    let entry = pair.element
                    PlaylistEntryRow(
                        index: index, entry: entry, isDragging: dragging?.id == entry.id,
                        onPlay: { play(entry) },
                        onPlayFromStart: { model.playPlaylist(entries, from: entry, startOverride: 0) },
                        onInfo: { model.path.append(entry.page) },
                        onRemove: { remove(entry) },
                        onMoveUp: index > 0 ? { move(from: index, to: index - 1) } : nil,
                        onMoveDown: index < entries.count - 1 ? { move(from: index, to: index + 1) } : nil,
                        onDrag: {
                            dragging = entry
                            dragOrigin = index
                            return NSItemProvider(object: String(entry.id) as NSString)
                        })
                    .onDrop(of: [.text], delegate: PlaylistDropDelegate(
                        target: entry, entries: $entries, dragging: $dragging,
                        dragOrigin: $dragOrigin, onDrop: { from, to in move(from: from, to: to) }))
                }
            }
        }
        .padding(.horizontal, 44)
        .padding(.top, 26)
        .padding(.bottom, 40)
        .onHover { _ in
            if dragging != nil {
                dragging = nil
                dragOrigin = nil
            }
        }
    }

    // MARK: Empty / missing

    private var emptyContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlaylistEmptyHeader(name: currentName)
            VStack(spacing: 14) {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 52, weight: .regular)).foregroundStyle(.secondary)
                Text("还没有内容").font(.system(size: 22, weight: .bold))
                Text("在影片或剧集上右键 › 添加到播放列表 › \(currentName)")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 460)
                Button { model.route = .movies; model.path = [] } label: {
                    Label("去资料库", systemImage: "film")
                }
                .buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 64).padding(.horizontal, 44)
        }
    }

    private var notFound: some View {
        VStack(spacing: 14) {
            Image(systemName: "questionmark.folder").font(.system(size: 52)).foregroundStyle(.secondary)
            Text("播放列表不存在").font(.system(size: 22, weight: .bold))
            Text("它可能已经在别处被删除。").foregroundStyle(.secondary)
            Button("返回播放列表") { if !model.path.isEmpty { model.path.removeLast() } }
                .buttonStyle(.borderedProminent).controlSize(.large)
        }
        .frame(maxWidth: .infinity, minHeight: 420)
    }

    // MARK: Actions

    @ViewBuilder private func playlistMenu() -> some View {
        Button("播放全部") { model.playPlaylist(entries) }.disabled(entries.isEmpty)
        Button("随机播放") { model.playPlaylist(entries, shuffled: true) }.disabled(entries.isEmpty)
        Divider()
        Button("重命名…") { PlaylistActions.rename(id: playlistID, currentName: currentName, model: model) }
        Button("删除播放列表", role: .destructive) {
            PlaylistActions.confirmDelete(id: playlistID, name: currentName, model: model) {
                if !model.path.isEmpty { model.path.removeLast() }
            }
        }
    }

    private func play(_ entry: PlaylistEntry) {
        guard model.isPlayable(entry) else {
            model.lastError = "此项当前不可播放。"
            return
        }
        model.playPlaylist(entries, from: entry)
    }

    private func remove(_ entry: PlaylistEntry) {
        Task {
            do { try await model.store.removePlaylistEntry(id: entry.id); model.bump() }
            catch { model.lastError = "从播放列表移除失败：" + AppModel.describe(error) }
        }
    }

    private func move(from: Int, to: Int) {
        guard from != to else { return }
        Task {
            do { try await model.store.movePlaylistEntry(playlistID: playlistID, from: from, to: to); model.bump() }
            catch {
                model.lastError = "调整顺序失败：" + AppModel.describe(error)
                await load()
            }
        }
    }

    private func load() async {
        do { entries = try await model.store.playlistEntries(playlistID: playlistID) }
        catch {
            entries = []
            model.lastError = "无法读取播放列表：" + AppModel.describe(error)
        }
        loaded = true
        ArtworkLoader.shared.prefetch(entries.prefix(60).flatMap { [$0.cardSource, $0.landscapeSource] })
    }
}

// MARK: - Continue card

private struct PlaylistContinueCard: View {
    let entry: PlaylistEntry
    let entries: [PlaylistEntry]
    var onRemove: () -> Void
    @EnvironmentObject var model: AppModel
    var width: CGFloat = 380

    private var title: String { entry.seriesTitle ?? entry.rowTitle }
    private var subtitle: String {
        var parts: [String] = []
        if let code = entry.shortCode { parts.append(code) }
        if entry.episodeCode != nil, entry.title != entry.episodeCode { parts.append(entry.title) }
        if let remaining = entry.remainingText { parts.append(remaining) }
        if parts.isEmpty, let sub = entry.subtitle { parts.append(sub) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let playable = model.isPlayable(entry)
        let effectiveOffline = !playable
        LandscapeCard(source: entry.landscapeSource, fallbacks: entry.landscapeFallbacks, title: title, subtitle: subtitle,
                      progress: entry.progress, offline: effectiveOffline, width: width,
                      onPlay: { play() }, onInfo: { model.path.append(entry.page) })
            .contextMenu {
                Button("从头播放") { model.playPlaylist(entries, from: entry, startOverride: 0) }
                    .disabled(effectiveOffline)
                Button("从播放列表移除", role: .destructive, action: onRemove)
                Divider()
                LibraryItemMenu(ref: entry.ref, watched: entry.isWatched,
                                isFavorite: entry.isFavorite, showsPlayback: false, isOffline: effectiveOffline)
            }
    }

    private func play() {
        guard model.isPlayable(entry) else {
            model.lastError = "此项当前不可播放。"
            return
        }
        model.playPlaylist(entries, from: entry)
    }
}

// MARK: - Queue row

private struct PlaylistEntryRow: View {
    let index: Int
    let entry: PlaylistEntry
    var isDragging = false
    let onPlay: () -> Void
    let onPlayFromStart: () -> Void
    let onInfo: () -> Void
    let onRemove: () -> Void
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    let onDrag: () -> NSItemProvider
    @EnvironmentObject var model: AppModel
    @State private var hover = false

    private var blur: Bool {
        model.prefs.hideSpoilers && !entry.isWatched && !entry.isInProgress
    }

    var body: some View {
        HStack(spacing: 14) {
            Text(String(format: "%02d", index + 1))
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 26, alignment: .trailing)
            thumbnail
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.rowTitle)
                    .font(.system(size: 15, weight: .semibold)).lineLimit(1)
                if let subtitle = entry.subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 8) {
                    if !entry.metaText.isEmpty {
                        Text(entry.metaText).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if entry.isInProgress, let remaining = entry.remainingText {
                        Text(remaining).font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent)
                    } else if entry.isWatched {
                        Text("已看完").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if !entry.isAvailable {
                        Text("不可用").font(.system(size: 11, weight: .semibold)).foregroundStyle(.red)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { onInfo() }
            if entry.isWatched {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 15)).foregroundStyle(Theme.accent)
            }
            dragHandle
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.primary.opacity(hover ? 0.06 : 0.035)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
        .opacity(isDragging ? 0.55 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hover = $0 }
        .contextMenu { menu }
    }

    private var playable: Bool {
        model.isPlayable(entry)
    }

    private var thumbnail: some View {
        let effectiveOffline = !playable
        return ArtworkImage(source: entry.landscapeSource, fallbacks: entry.landscapeFallbacks,
                            placeholderSymbol: "play.rectangle", placeholderTitle: entry.seriesTitle ?? entry.rowTitle,
                            blur: blur, isOffline: effectiveOffline)
            .frame(width: 176, height: 99)
            .overlay(alignment: .bottom) {
                if let p = entry.progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) }
            }
            .overlay {
                if hover && playable {
                    Image(systemName: "play.fill").font(.system(size: 24))
                        .foregroundStyle(.white).shadow(color: .black.opacity(0.5), radius: 5)
                }
            }
            .offlineStyle(effectiveOffline,
                          badgeText: entry.isAvailable ? "离线" : "不可用",
                          badgeSymbol: entry.isAvailable ? "wifi.slash" : "exclamationmark.triangle")
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture { if playable { onPlay() } }
    }

    private var dragHandle: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(hover ? Color.secondary : Color.secondary.opacity(0.45))
            .frame(width: 28, height: 44)
            .contentShape(Rectangle())
            .onDrag(onDrag)
            .help("拖动排序")
    }

    @ViewBuilder private var menu: some View {
        let effectiveOffline = !playable
        Button("播放", action: onPlay).disabled(effectiveOffline)
        Button("从头播放", action: onPlayFromStart).disabled(effectiveOffline)
        Divider()
        Button("前往详情", action: onInfo)
        Divider()
        Button("从播放列表移除", role: .destructive, action: onRemove)
        if let onMoveUp { Button("上移", action: onMoveUp) }
        if let onMoveDown { Button("下移", action: onMoveDown) }
        Divider()
        LibraryItemMenu(ref: entry.ref, watched: entry.isWatched,
                        isFavorite: entry.isFavorite, showsPlayback: false, isOffline: effectiveOffline)
    }
}

private struct PlaylistDropDelegate: DropDelegate {
    let target: PlaylistEntry
    @Binding var entries: [PlaylistEntry]
    @Binding var dragging: PlaylistEntry?
    @Binding var dragOrigin: Int?
    let onDrop: (Int, Int) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging.id != target.id,
              let from = entries.firstIndex(where: { $0.id == dragging.id }),
              let to = entries.firstIndex(where: { $0.id == target.id }) else { return }
        withAnimation(.easeOut(duration: 0.15)) {
            entries.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        defer {
            self.dragging = nil
            self.dragOrigin = nil
        }
        guard let dragging, let origin = dragOrigin,
              let final = entries.firstIndex(where: { $0.id == dragging.id }) else { return false }
        onDrop(origin, final)
        return true
    }
}

// MARK: - Shared pieces

private struct PlaylistEmptyHeader: View {
    let name: String
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(colors: [Color(white: 0.16), Color(white: 0.28)], startPoint: .top, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 6) {
                Text(name).font(.system(size: 44, weight: .heavy)).tracking(-0.6)
                    .foregroundStyle(.white).lineLimit(2).minimumScaleFactor(0.6)
                Text("空播放列表").font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(0.7))
            }
            .padding(.horizontal, 44).padding(.bottom, 28)
        }
        .frame(height: 260)
        .clipped()
    }
}

@MainActor
private enum PlaylistActions {
    static func rename(id: Int64, currentName: String, model: AppModel) {
        guard let name = promptText("重命名播放列表", initial: currentName), name != currentName else { return }
        Task {
            do { try await model.store.renamePlaylist(id: id, name: name); model.bump() }
            catch { model.lastError = "重命名失败：" + AppModel.describe(error) }
        }
    }

    static func confirmDelete(id: Int64, name: String, model: AppModel, onDeleted: (() -> Void)? = nil) {
        let alert = NSAlert()
        alert.messageText = "删除播放列表“\(name)”？"
        alert.informativeText = "只会删除这个列表，不会删除影片文件。"
        alert.addButton(withTitle: "删除").hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task {
            do { try await model.store.deletePlaylist(id: id); model.bump(); onDeleted?() }
            catch { model.lastError = "删除失败：" + AppModel.describe(error) }
        }
    }
}
