import AppKit
import SwiftUI

// Ten-foot UI modelled on Infuse for Apple TV: dark full-bleed artwork of the focused item,
// title / logo + facts + overview in the upper half, big shelves or 2D poster grids below.

struct TVRootView: View {
    @EnvironmentObject var tv: TVMode

    var body: some View {
        GeometryReader { geo in
            let s = max(0.6, min(geo.size.width / 1920, geo.size.height / 1080))   // scale for smaller screens
            ZStack(alignment: .topLeading) {
                TVBackground(source: tv.header?.backdrop ?? tv.infoItem?.backdrop,
                             wash: tv.header?.wash ?? tv.infoItem?.wash,
                             ambient: tv.isGridTab || tv.isCoverFlowScreen)
                if tv.isCoverFlowScreen {
                    TVCoverFlowScreen(scale: s)
                } else if tv.isGridTab {
                    TVGridScreen(scale: s)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        if tv.isTabScreen { TVTabBar(scale: s).padding(.top, 34 * s) }
                        TVInfoPanel(scale: s)
                            .frame(height: (tv.isTabScreen ? 0.38 : 0.46) * geo.size.height, alignment: .bottomLeading)
                            .padding(.horizontal, 90 * s)
                        TVShelves(scale: s)
                    }
                }
                if tv.isTabScreen {
                    TVDesktopButton(scale: s)
                        .padding(.top, 34 * s).padding(.trailing, 60 * s)
                        .frame(maxWidth: .infinity, alignment: .topTrailing)
                }
                TVVoiceOverlay(scale: s)
                if tv.loading && tv.rows.isEmpty {
                    ProgressView().controlSize(.large).tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
    }
}

private struct TVBackground: View {
    let source: ArtworkSource?
    let wash: ArtworkSource?
    var ambient: Bool = false
    @State private var shown: ArtworkSource?

    var body: some View {
        ZStack {
            Color(white: 0.06)
            if let shown {
                ArtworkImage(source: shown, placeholderSymbol: "film")
                    .id(shown.key)
                    .opacity(ambient ? 0.32 : 1)
                    .blur(radius: ambient ? 18 : 0)
                    .transition(.opacity)
            } else {
                EmptyBackdrop(wash: wash)
                    .opacity(ambient ? 0.45 : 1)
            }
            if ambient {
                LinearGradient(stops: [.init(color: .black.opacity(0.65), location: 0),
                                       .init(color: .black.opacity(0.82), location: 0.5),
                                       .init(color: .black.opacity(0.95), location: 1)],
                               startPoint: .top, endPoint: .bottom)
            } else {
                LinearGradient(stops: [.init(color: .black.opacity(0.15), location: 0), .init(color: .black.opacity(0.55), location: 0.45),
                                       .init(color: .black.opacity(0.92), location: 0.75), .init(color: .black, location: 1)],
                               startPoint: .top, endPoint: .bottom)
                LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .leading, endPoint: .center)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: shown?.key)
        .task(id: source?.key) {
            if shown == nil { shown = source; return }
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard !Task.isCancelled else { return }
            shown = source
        }
        .ignoresSafeArea()
    }
}

private struct TVTabBar: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat
    var body: some View {
        HStack(spacing: 10 * scale) {
            ForEach(TVTab.allCases) { t in
                let current = tv.tab == t
                let focused = tv.focusRow == -1 && current && !tv.desktopButtonFocused
                HStack(spacing: 8 * scale) {
                    if let sym = t.symbol { Image(systemName: sym) }
                    if t.symbol == nil || current { Text(t.title) }
                }
                .font(.system(size: 26 * scale, weight: current ? .semibold : .regular))
                .foregroundStyle(focused ? .black : .white.opacity(current ? 1 : 0.6))
                .padding(.horizontal, 26 * scale).padding(.vertical, 10 * scale)
                .background(Capsule().fill(focused ? Color.white : (current ? Color.white.opacity(0.16) : .clear)))
                .scaleEffect(focused ? 1.06 : 1)
                .animation(.easeOut(duration: 0.18), value: focused)
                .onTapGesture { tv.select(tab: t, immediate: true) }
            }
        }
        .padding(8 * scale)
        .background(.ultraThinMaterial, in: Capsule())
        .frame(maxWidth: .infinity)
    }
}

/// Top-right button that leaves TV mode for the normal desktop window. Reachable with the remote
/// by pressing right past the last tab; clickable with the mouse anywhere.
private struct TVDesktopButton: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat
    var body: some View {
        let focused = tv.focusRow == -1 && tv.desktopButtonFocused
        HStack(spacing: 10 * scale) {
            Image(systemName: "macwindow")
            Text("桌面模式")
        }
        .font(.system(size: 24 * scale, weight: .semibold))
        .foregroundStyle(focused ? .black : .white.opacity(0.85))
        .padding(.horizontal, 24 * scale).padding(.vertical, 12 * scale)
        .background(Capsule().fill(focused ? Color.white : Color.white.opacity(0.12)))
        .background(.ultraThinMaterial, in: Capsule())
        .scaleEffect(focused ? 1.06 : 1)
        .animation(.easeOut(duration: 0.18), value: focused)
        .contentShape(Capsule())
        .onTapGesture { tv.perform(.exitTV) }
        .help("退出 TV 模式，回到桌面窗口（⌃⌘T）")
    }
}

/// Upper half: logo or title, facts, overview, ratings — for the detail header or the focused shelf item.
private struct TVInfoPanel: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat
    var body: some View {
        let h = tv.header
        let item = tv.infoItem
        let onEpisodeRow: Bool = {
            if case .series = tv.screen, let r = tv.rows[safe: tv.focusRow], r.id.hasPrefix("episodes-") { return true }
            return false
        }()

        VStack(alignment: .leading, spacing: 12 * scale) {
            Spacer(minLength: 0)
            if tv.isSearch {
                TVSearchField(scale: scale)
            } else if tv.screen == .tab(.settings) {
                Text("设置").font(.system(size: 64 * scale, weight: .heavy))
                Text("用遥控器上下选择，OK 切换。更多选项在主窗口的设置里。").font(.system(size: 22 * scale)).foregroundStyle(.white.opacity(0.7))
            } else if onEpisodeRow, let ep = item, let h {
                TVTitle(title: h.title, logo: h.logo, scale: scale * 0.78)
                Text(ep.title).font(.system(size: 32 * scale, weight: .bold)).lineLimit(1)
                HStack(spacing: 12 * scale) {
                    if let meta = ep.meta, !meta.isEmpty {
                        Text(meta).font(.system(size: 22 * scale)).foregroundStyle(.white.opacity(0.75))
                    }
                    if !ep.badges.isEmpty {
                        HStack(spacing: 8 * scale) { ForEach(ep.badges, id: \.self) { TechBadge(text: $0) } }
                    }
                }
                if let o = ep.overview, !o.isEmpty {
                    Text(o).font(.system(size: 22 * scale)).lineLimit(3).frame(maxWidth: 1100 * scale, alignment: .leading).foregroundStyle(.white.opacity(0.9))
                }
            } else if let h {
                TVTitle(title: h.title, logo: h.logo, scale: scale)
                if let heading = h.heading { Text(heading).font(.system(size: 30 * scale, weight: .bold)) }
                HStack(spacing: 14 * scale) {
                    if let meta = h.meta, !meta.isEmpty { Text(meta).font(.system(size: 22 * scale)).foregroundStyle(.white.opacity(0.7)) }
                    if !h.badges.isEmpty {
                        HStack(spacing: 8 * scale) { ForEach(h.badges, id: \.self) { TechBadge(text: $0) } }
                    }
                }
                if let o = h.overview { Text(o).font(.system(size: 22 * scale)).lineLimit(3).frame(maxWidth: 1100 * scale, alignment: .leading).foregroundStyle(.white.opacity(0.9)) }
                if !h.ratings.isEmpty {
                    HStack(spacing: 22 * scale) { ForEach(h.ratings, id: \.self) { RatingChip(rating: $0) } }
                        .scaleEffect(1.3 * scale, anchor: .leading)
                }
            } else if let item {
                TVTitle(title: item.title, logo: item.logo, scale: scale)
                if let sub = [item.meta, item.subtitle].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                    Text(sub).font(.system(size: 22 * scale)).foregroundStyle(.white.opacity(0.7))
                }
                if let o = item.overview { Text(o).font(.system(size: 22 * scale)).lineLimit(3).frame(maxWidth: 1000 * scale, alignment: .leading).foregroundStyle(.white.opacity(0.9)) }
            }
        }
        .foregroundStyle(.white)
        .padding(.bottom, 24 * scale)
        .animation(.easeOut(duration: 0.2), value: item?.id)
    }
}

private struct TVTitle: View {
    let title: String
    let logo: URL?
    let scale: CGFloat
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit).frame(maxWidth: 560 * scale, maxHeight: 170 * scale, alignment: .leading)
            } else {
                Text(title).font(.system(size: 64 * scale, weight: .heavy)).lineLimit(2).minimumScaleFactor(0.5)
                    .shadow(color: .black.opacity(0.5), radius: 12)
            }
        }
        .task(id: logo) { image = nil; if let logo { image = await ArtworkLoader.shared.image(for: .remote(logo)) } }
    }
}

// MARK: - 3D Cover Flow Screen (Movies / Shows)

private struct TVCoverFlowScreen: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat

    var body: some View {
        let sourceIndex = tv.rows.firstIndex { $0.style == .pills }
        let sourceRow = sourceIndex.flatMap { tv.rows[safe: $0] }
        let coverIndex = tv.coverFlowRowIndex
        let coverRow = coverIndex.flatMap { tv.rows[safe: $0] }
        let items = coverRow?.items ?? []
        let centered = items[safe: tv.coverFlow.centeredIndex]

        VStack(spacing: 0) {
            TVTabBar(scale: scale)
                .padding(.top, 34 * scale)
                .padding(.bottom, 10 * scale)

            if let sourceRow, let sourceIndex {
                TVSourceBar(row: sourceRow, rowIndex: sourceIndex,
                            countText: countLabel(items.count),
                            scale: scale)
            }

            if items.isEmpty && !tv.loading {
                Spacer()
                VStack(spacing: 12 * scale) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 54 * scale, weight: .light))
                        .foregroundStyle(.white.opacity(0.22))
                    Text("这个来源还没有内容")
                        .font(.system(size: 26 * scale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text("按上方向键换一个来源，或选择“全部来源”")
                        .font(.system(size: 20 * scale))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Spacer()
            } else {
                ZStack {
                    // Subtle theatrical floor spotlight
                    RadialGradient(colors: [.white.opacity(0.09), .clear],
                                   center: UnitPoint(x: 0.5, y: 0.78),
                                   startRadius: 10,
                                   endRadius: 560 * scale)
                        .allowsHitTesting(false)

                    TVCoverFlow3DView(flow: tv.coverFlow, items: items, shape: tv.coverShape) { idx in
                        tv.openCover(at: idx)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Classic centered info plate + scrubber rail
                VStack(spacing: 8 * scale) {
                    if let item = centered {
                        Text(item.title)
                            .font(.system(size: 38 * scale, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .shadow(color: .black.opacity(0.6), radius: 10)
                        if let sub = [item.meta, item.subtitle].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                            Text(sub)
                                .font(.system(size: 20 * scale, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                                .lineLimit(1)
                        }
                        if let overview = item.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.system(size: 17 * scale))
                                .foregroundStyle(.white.opacity(0.55))
                                .lineLimit(1)
                                .frame(maxWidth: 820 * scale)
                        }
                    }

                    TVCoverFlowRail(flow: tv.coverFlow, count: items.count, focused: tv.focusRow == coverIndex, scale: scale)
                        .padding(.top, 10 * scale)

                    Text("OK 打开 · 左右旋转 · 触控板滑动")
                        .font(.system(size: 16 * scale, weight: .medium))
                        .foregroundStyle(.white.opacity(0.38))
                }
                .padding(.horizontal, 90 * scale)
                .padding(.bottom, 34 * scale)
                .animation(.easeOut(duration: 0.18), value: centered?.id)
            }
        }
    }

    private func countLabel(_ count: Int) -> String {
        switch tv.tab {
        case .movies: "\(count) 部电影"
        case .shows: "\(count) 部剧集"
        default: "\(count) 项"
        }
    }
}

private struct TVCoverFlowRail: View {
    @ObservedObject var flow: TVCoverFlowController
    let count: Int
    let focused: Bool
    let scale: CGFloat

    var body: some View {
        let width = 440 * scale
        let progress = count > 1 ? flow.normalizedProgress : 0.5
        ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.14)).frame(width: width, height: 4)
            Capsule().fill(.white.opacity(0.78)).frame(width: 22 * scale, height: 8)
                .offset(x: (width - 22 * scale) * CGFloat(min(max(progress, 0), 1)))
        }
        .frame(width: width, height: 18)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0)
            .onChanged { v in
                flow.scrub(to: Double(v.location.x / max(width, 1)))
            }
            .onEnded { _ in
                flow.endScroll()
            })
        .opacity(focused ? 0.95 : 0.45)
    }
}

// MARK: - Grid Screen (Movies / Shows / Watchlist / Favorites)

private struct TVGridScreen: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat

    var body: some View {
        let sourceIndex = tv.rows.firstIndex { $0.style == .pills }
        let sourceRow = sourceIndex.flatMap { tv.rows[safe: $0] }
        let gridIndex = tv.rows.firstIndex { $0.style == .grid }
        let gridRow = gridIndex.flatMap { tv.rows[safe: $0] }

        VStack(alignment: .leading, spacing: 0) {
            TVTabBar(scale: scale)
                .padding(.top, 34 * scale)
                .padding(.bottom, 12 * scale)

            if let sourceRow, let sourceIndex {
                TVSourceBar(row: sourceRow, rowIndex: sourceIndex,
                            countText: gridRow.map { countLabel($0.items.count) } ?? "",
                            scale: scale)
            } else if let gridRow {
                HStack {
                    Spacer()
                    Text(countLabel(gridRow.items.count))
                        .font(.system(size: 19 * scale, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.trailing, 90 * scale)
                        .padding(.vertical, 6 * scale)
                }
            }

            if let gridRow, let gridIndex {
                TVPosterGridView(row: gridRow, rowIndex: gridIndex, scale: scale)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !tv.loading {
                Spacer()
                Text("这里还没有内容")
                    .font(.system(size: 26 * scale))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(maxWidth: .infinity)
                Spacer()
            }
        }
    }

    private func countLabel(_ count: Int) -> String {
        switch tv.tab {
        case .movies: "\(count) 部电影"
        case .shows: "\(count) 部剧集"
        default: "\(count) 项"
        }
    }
}

private struct TVPosterGridView: View {
    @EnvironmentObject var tv: TVMode
    let row: TVRow
    let rowIndex: Int
    let scale: CGFloat

    var body: some View {
        GeometryReader { geo in
            let minWidth = 200 * scale
            let spacing = 26 * scale
            let avail = max(minWidth, geo.size.width - 180 * scale)
            let cols = max(1, Int((avail + spacing) / (minWidth + spacing)))

            Group {
                if row.items.isEmpty {
                    VStack(spacing: 12 * scale) {
                        Image(systemName: "film.stack")
                            .font(.system(size: 54 * scale, weight: .light))
                            .foregroundStyle(.white.opacity(0.22))
                        Text("这个来源还没有内容")
                            .font(.system(size: 26 * scale, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("按上方向键换一个来源，或选择“全部来源”")
                            .font(.system(size: 20 * scale))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: minWidth, maximum: 260 * scale), spacing: spacing)],
                                      spacing: 30 * scale) {
                                ForEach(Array(row.items.enumerated()), id: \.element.id) { c, item in
                                    let focused = tv.focusRow == rowIndex && tv.focusCol == c
                                    TVCard(item: item, focused: focused, width: nil, aspect: 1.5, scale: scale)
                                        .id(item.id)
                                        .contentShape(Rectangle())
                                        .onHover { if $0 { tv.hover(row: rowIndex, col: c) } }
                                        .onTapGesture {
                                            tv.focusRow = rowIndex
                                            tv.focusCol = c
                                            tv.perform(item.action)
                                        }
                                }
                            }
                            .padding(.horizontal, 90 * scale)
                            .padding(.top, 24 * scale)
                            .padding(.bottom, 80 * scale)
                        }
                        .onChange(of: tv.focusCol) { _, c in
                            guard tv.focusRow == rowIndex, let item = row.items[safe: c] else { return }
                            withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(item.id, anchor: .center) }
                        }
                        .onChange(of: tv.focusRow) { _, r in
                            guard r == rowIndex, let item = row.items[safe: tv.focusCol] else { return }
                            withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(item.id, anchor: .center) }
                        }
                    }
                }
            }
            .onAppear {
                if tv.gridColumns != cols { tv.gridColumns = cols }
            }
            .onChange(of: cols) { _, newCols in
                if tv.gridColumns != newCols { tv.gridColumns = newCols }
            }
        }
    }
}

// MARK: - Source & Sort Bar

/// Compact source & sort switcher above the Movies / Shows grid. It is a normal `TVRow` of `.pills`,
/// so up/down and left/right use the same focus engine as the rest of TV mode.
struct TVSourceBar: View {
    @EnvironmentObject var tv: TVMode
    let row: TVRow
    let rowIndex: Int
    let countText: String
    let scale: CGFloat

    private var indexedScopes: [(Int, TVItem)] {
        row.items.enumerated().compactMap { i, item in
            if case .scope = item.action { return (i, item) }
            return nil
        }
    }

    private var indexedSorts: [(Int, TVItem)] {
        row.items.enumerated().compactMap { i, item in
            switch item.action {
            case .toggleBrowseStyle, .toggleSort, .toggleSortDirection: return (i, item)
            default: return nil
            }
        }
    }

    var body: some View {
        HStack(spacing: 16 * scale) {
            Text("来源")
                .font(.system(size: 22 * scale, weight: .semibold))
                .foregroundStyle(.white.opacity(tv.focusRow == rowIndex ? 0.95 : 0.55))
                .padding(.leading, 90 * scale)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10 * scale) {
                        ForEach(indexedScopes, id: \.1.id) { c, item in
                            pill(item, focused: tv.focusRow == rowIndex && tv.focusCol == c)
                                .id(item.id)
                                .contentShape(Capsule())
                                .onTapGesture {
                                    tv.focusRow = rowIndex
                                    tv.focusCol = c
                                    tv.perform(item.action)
                                }
                                .onHover { if $0 { tv.hover(row: rowIndex, col: c) } }
                        }
                    }
                    .padding(.vertical, 6 * scale)
                }
                .onAppear { scrollToSelected(proxy) }
                .onChange(of: selectedID) { _, _ in scrollToSelected(proxy) }
                .onChange(of: tv.focusCol) { _, c in
                    guard tv.focusRow == rowIndex, let item = row.items[safe: c],
                          case .scope = item.action else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(item.id, anchor: .center) }
                }
                .onChange(of: tv.focusRow) { _, r in
                    guard r == rowIndex, let item = row.items[safe: tv.focusCol],
                          case .scope = item.action else { return }
                    proxy.scrollTo(item.id, anchor: .center)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8 * scale) {
                ForEach(indexedSorts, id: \.1.id) { c, item in
                    pill(item, focused: tv.focusRow == rowIndex && tv.focusCol == c)
                        .contentShape(Capsule())
                        .onTapGesture {
                            tv.focusRow = rowIndex
                            tv.focusCol = c
                            tv.perform(item.action)
                        }
                        .onHover { if $0 { tv.hover(row: rowIndex, col: c) } }
                }
                if !countText.isEmpty {
                    Text(countText)
                        .font(.system(size: 19 * scale, weight: .medium))
                        .foregroundStyle(.white.opacity(0.50))
                        .lineLimit(1)
                        .padding(.leading, 8 * scale)
                }
            }
            .padding(.trailing, 90 * scale)
        }
        .frame(height: 62 * scale)
        .background(LinearGradient(colors: [.black.opacity(0), .black.opacity(0.18)],
                                   startPoint: .top, endPoint: .bottom))
    }

    private var selectedID: String? {
        row.items.first(where: \.selected)?.id
    }

    private func scrollToSelected(_ proxy: ScrollViewProxy) {
        guard let id = selectedID else { return }
        DispatchQueue.main.async {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
        }
    }

    private func pill(_ item: TVItem, focused: Bool) -> some View {
        HStack(spacing: 7 * scale) {
            if let symbol = item.symbol {
                Image(systemName: symbol).font(.system(size: 15 * scale, weight: .semibold))
            }
            Text(item.title)
                .font(.system(size: 19 * scale, weight: item.selected ? .semibold : .regular))
                .lineLimit(1)
            if item.selected {
                Image(systemName: "checkmark").font(.system(size: 12 * scale, weight: .bold))
            }
        }
        .foregroundStyle(focused ? .black : .white.opacity(item.selected ? 1 : 0.72))
        .padding(.horizontal, 16 * scale)
        .padding(.vertical, 8 * scale)
        .background(Capsule().fill(focused ? Color.white : Color.white.opacity(item.selected ? 0.16 : 0.07)))
        .overlay(Capsule().stroke(.white.opacity(item.selected && !focused ? 0.22 : 0), lineWidth: 1))
        .scaleEffect(focused ? 1.05 : 1)
        .animation(.easeOut(duration: 0.16), value: focused)
    }
}

// MARK: - Shelves (Home / Search / Settings / Detail)

private struct TVShelves: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tv.rows.enumerated()), id: \.element.id) { r, row in
                        TVShelf(row: row, rowIndex: r, scale: scale).id(row.id)
                            .padding(.bottom, row.style == .setting ? 0 : 34 * scale)
                    }
                    if tv.rows.isEmpty && !tv.loading {
                        Text("这里还没有内容").font(.system(size: 26 * scale)).foregroundStyle(.white.opacity(0.6)).padding(.leading, 90 * scale)
                    }
                }
                .padding(.vertical, 20 * scale)
                .padding(.bottom, 200 * scale)
            }
            .onChange(of: tv.focusRow) { _, r in
                if let row = tv.rows[safe: r] {
                    withAnimation(.easeOut(duration: 0.25)) {
                        proxy.scrollTo(row.id, anchor: row.style == .setting ? .center : .top)
                    }
                } else if r == -1, let first = tv.rows.first {
                    withAnimation { proxy.scrollTo(first.id, anchor: .top) }
                }
            }
        }
    }
}

private struct TVShelf: View {
    @EnvironmentObject var tv: TVMode
    let row: TVRow
    let rowIndex: Int
    let scale: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 14 * scale) {
            if let title = row.title {
                Text(title).font(.system(size: 26 * scale, weight: .semibold)).foregroundStyle(.white.opacity(tv.focusRow == rowIndex ? 1 : 0.7))
                    .padding(.leading, 90 * scale)
            }
            if row.style == .grid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 200 * scale, maximum: 260 * scale), spacing: 26 * scale)],
                          spacing: 30 * scale) {
                    ForEach(Array(row.items.enumerated()), id: \.element.id) { c, item in
                        let focused = tv.focusRow == rowIndex && tv.focusCol == c
                        TVCard(item: item, focused: focused, width: nil, aspect: 1.5, scale: scale)
                            .id(item.id)
                            .contentShape(Rectangle())
                            .onHover { if $0 { tv.hover(row: rowIndex, col: c) } }
                            .onTapGesture { tv.focusRow = rowIndex; tv.focusCol = c; tv.perform(item.action) }
                    }
                }
                .padding(.horizontal, 90 * scale)
                .padding(.vertical, 24 * scale)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: spacing) {
                            ForEach(Array(row.items.enumerated()), id: \.element.id) { c, item in
                                let focused = tv.focusRow == rowIndex && tv.focusCol == c
                                card(item, focused: focused)
                                    .id(item.id)
                                    .contentShape(Rectangle())
                                    .onHover { if $0 { tv.hover(row: rowIndex, col: c) } }
                                    .onTapGesture { tv.focusRow = rowIndex; tv.focusCol = c; tv.perform(item.action) }
                            }
                        }
                        .padding(.horizontal, 90 * scale).padding(.vertical, (row.style == .setting ? 5 : 24) * scale)
                    }
                    .onChange(of: tv.focusCol) { _, c in
                        guard tv.focusRow == rowIndex, let item = row.items[safe: c] else { return }
                        withAnimation(.easeOut(duration: 0.22)) { proxy.scrollTo(item.id, anchor: UnitPoint(x: 0.3, y: 0.5)) }
                    }
                    .onChange(of: tv.focusRow) { _, r in
                        guard r == rowIndex, let item = row.items[safe: tv.focusCol] else { return }
                        proxy.scrollTo(item.id, anchor: UnitPoint(x: 0.3, y: 0.5))
                    }
                }
            }
        }
    }

    private var spacing: CGFloat {
        switch row.style {
        case .buttons: 18 * scale
        case .pills: 12 * scale
        case .keys: 6 * scale
        case .setting, .grid: 0
        default: 36 * scale
        }
    }

    @ViewBuilder private func card(_ item: TVItem, focused: Bool) -> some View {
        switch row.style {
        case .landscape: TVCard(item: item, focused: focused, width: 440 * scale, aspect: 9 / 16, scale: scale)
        case .poster: TVCard(item: item, focused: focused, width: 230 * scale, aspect: 1.5, scale: scale)
        case .buttons: TVButton(item: item, focused: focused, scale: scale)
        case .keys:
            Group {
                if let s = item.symbol { Image(systemName: s) } else { Text(item.title.uppercased()) }
            }
            .font(.system(size: 26 * scale, weight: .medium))
            .foregroundStyle(focused ? .black : .white.opacity(0.85))
            .frame(width: (item.symbol == nil ? 46 : 70) * scale, height: 56 * scale)
            .background(RoundedRectangle(cornerRadius: 10 * scale).fill(focused ? Color.white : Color.white.opacity(0.08)))
            .scaleEffect(focused ? 1.18 : 1)
        case .setting:
            let interactive = item.action != .none
            HStack {
                Text(item.title).font(.system(size: 26 * scale, weight: interactive ? .medium : .regular))
                Spacer()
                if let v = item.subtitle, !v.isEmpty { Text(v).font(.system(size: 24 * scale)).opacity(0.75) }
            }
            .foregroundStyle(interactive ? (focused ? .black : .white) : .white.opacity(0.65))
            .padding(.horizontal, 30 * scale).frame(width: 1100 * scale, height: 66 * scale)
            .background(RoundedRectangle(cornerRadius: 14 * scale).fill(interactive ? (focused ? Color.white : Color.white.opacity(0.08)) : Color.white.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 14 * scale).stroke(!interactive && focused ? Color.white.opacity(0.4) : .clear, lineWidth: 2))
            .scaleEffect(interactive && focused ? 1.02 : 1)
        case .pills:
            Text(item.title).font(.system(size: 24 * scale, weight: item.selected ? .semibold : .regular))
                .foregroundStyle(focused ? .black : .white.opacity(item.selected ? 1 : 0.65))
                .padding(.horizontal, 24 * scale).padding(.vertical, 10 * scale)
                .background(Capsule().fill(focused ? Color.white : (item.selected ? Color.white.opacity(0.18) : .clear)))
                .scaleEffect(focused ? 1.08 : 1)
        case .grid, .coverflow:
            EmptyView()
        }
    }
}

// MARK: - Cards & Buttons

private struct TVCard: View {
    @EnvironmentObject var model: AppModel
    let item: TVItem
    let focused: Bool
    let width: CGFloat?
    let aspect: CGFloat
    let scale: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            artwork
                .overlay(alignment: .bottom) {
                    if let p = item.progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) }
                }
                .overlay(alignment: .topTrailing) {
                    if model.prefs.watchedIndicators, (item.watched || (item.unwatchedCount ?? 0) > 0) {
                        WatchBadge(watched: item.watched, unwatchedCount: item.unwatchedCount)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if item.isOffline { OfflineBadge() }
                }
                .grayscale(item.isOffline ? 1 : 0)
                .opacity(item.dimmed || item.isOffline ? 0.5 : 1)
                .clipShape(RoundedRectangle(cornerRadius: 14 * scale, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14 * scale, style: .continuous).stroke(.white.opacity(focused ? 0.9 : 0), lineWidth: 3 * scale))
                .shadow(color: .black.opacity(focused ? 0.7 : 0.3), radius: focused ? 24 * scale : 8 * scale, y: focused ? 16 * scale : 4 * scale)
                .scaleEffect(focused ? 1.08 : 1, anchor: .center)
                .zIndex(focused ? 1 : 0)
            VStack(alignment: .leading, spacing: 3 * scale) {
                Text(item.title).font(.system(size: 20 * scale, weight: .semibold)).lineLimit(1)
                if let s = item.subtitle, !s.isEmpty { Text(s).font(.system(size: 17 * scale)).foregroundStyle(.white.opacity(0.6)).lineLimit(1) }
            }
            .foregroundStyle(.white)
            .opacity(focused ? 1 : 0.75)
            .offset(y: focused ? 10 * scale : 0)
        }
        .frame(width: width, alignment: .leading)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: focused)
    }

    @ViewBuilder private var artwork: some View {
        let img = ArtworkImage(source: item.image ?? .remote(nil), placeholderSymbol: aspect > 1 ? "film" : "play.rectangle")
            .blur(radius: item.blur ? 24 : 0)
        if let width {
            img.frame(width: width, height: width * aspect)
        } else {
            img.frame(maxWidth: .infinity).aspectRatio(1 / aspect, contentMode: .fit)
        }
    }
}

private struct TVButton: View {
    let item: TVItem
    let focused: Bool
    let scale: CGFloat
    var body: some View {
        HStack(spacing: 10 * scale) {
            if let s = item.symbol { Image(systemName: s).font(.system(size: 22 * scale, weight: .semibold)) }
            Text(item.title).font(.system(size: 22 * scale, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(focused ? .black : (item.selected ? Theme.accent : .white))
        .padding(.horizontal, 28 * scale)
        .frame(minWidth: 70 * scale, minHeight: 70 * scale)
        .background(Capsule().fill(focused ? Color.white : Color.white.opacity(0.16)))
        .scaleEffect(focused ? 1.06 : 1)
        .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: 14 * scale, y: 8 * scale)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: focused)
    }
}

/// Big query line of the search screen, with a hint about typing and voice.
private struct TVSearchField: View {
    @EnvironmentObject var tv: TVMode
    @ObservedObject private var voice = VoiceDictation.shared
    let scale: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 12 * scale) {
            HStack(spacing: 16 * scale) {
                Image(systemName: "magnifyingglass").font(.system(size: 44 * scale, weight: .semibold)).opacity(0.7)
                Text(tv.query.isEmpty ? "电影、剧集名称" : tv.query)
                    .font(.system(size: 56 * scale, weight: .bold))
                    .foregroundStyle(.white.opacity(tv.query.isEmpty ? 0.35 : 1))
                    .lineLimit(1)
                if !tv.query.isEmpty { Rectangle().fill(Theme.accent).frame(width: 4 * scale, height: 56 * scale) }
            }
            Text("按遥控器语音键说出片名，或用键盘直接输入。中文请用语音。")
                .font(.system(size: 20 * scale)).foregroundStyle(.white.opacity(0.6))
        }
    }
}

/// "正在聆听…" capsule while dictating (or the reason it cannot).
private struct TVVoiceOverlay: View {
    @ObservedObject private var voice = VoiceDictation.shared
    let scale: CGFloat
    var body: some View {
        VStack {
            Spacer()
            switch voice.state {
            case .idle: EmptyView()
            case .listening(let source):
                HStack(spacing: 16 * scale) {
                    Image(systemName: "waveform").font(.system(size: 30 * scale, weight: .semibold)).symbolEffect(.variableColor.iterative)
                    VStack(alignment: .leading, spacing: 4 * scale) {
                        Text(voice.transcript.isEmpty ? "正在聆听…" : voice.transcript).font(.system(size: 28 * scale, weight: .semibold)).lineLimit(1)
                        Text("\(source) · 说完会自动停止，按 OK 结束").font(.system(size: 18 * scale)).opacity(0.65)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 34 * scale).padding(.vertical, 20 * scale)
                .background(.ultraThinMaterial, in: Capsule())
            case .failed(let msg):
                Text(msg).font(.system(size: 22 * scale, weight: .medium)).foregroundStyle(.white)
                    .padding(.horizontal, 30 * scale).padding(.vertical, 16 * scale)
                    .background(Color.red.opacity(0.6), in: Capsule())
                    .task { try? await Task.sleep(nanoseconds: 4_000_000_000); voice.dismissError() }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 60 * scale)
        .animation(.easeOut(duration: 0.2), value: voice.state)
        .allowsHitTesting(false)
    }
}
