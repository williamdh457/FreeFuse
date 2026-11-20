import AppKit
import SwiftUI

// Ten-foot UI modelled on Infuse for Apple TV: dark full-bleed artwork of the focused item,
// title / logo + facts + overview in the upper half, big shelves below with a lifted focus card.

struct TVRootView: View {
    @EnvironmentObject var tv: TVMode

    var body: some View {
        GeometryReader { geo in
            let s = max(0.6, min(geo.size.width / 1920, geo.size.height / 1080))   // scale for smaller screens
            ZStack(alignment: .topLeading) {
                TVBackground(source: tv.header?.backdrop ?? tv.infoItem?.backdrop)
                if tv.isMoviesCoverFlow {
                    TVMoviesScreen(scale: s, size: geo.size)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        if tv.isTabScreen { TVTabBar(scale: s).padding(.top, 34 * s) }
                        TVInfoPanel(scale: s)
                            .frame(height: (tv.isTabScreen ? 0.40 : 0.46) * geo.size.height, alignment: .bottomLeading)
                            .padding(.horizontal, 90 * s)
                        TVShelves(scale: s)
                    }
                }
                TVDesktopButton(scale: s)
                    .padding(.top, 34 * s).padding(.trailing, 60 * s)
                    .frame(maxWidth: .infinity, alignment: .topTrailing)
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
    @State private var shown: ArtworkSource?

    var body: some View {
        ZStack {
            Color(white: 0.06)
            if let shown {
                ArtworkImage(source: shown, placeholderSymbol: "film")
                    .id(shown.key)
                    .transition(.opacity)
            }
            LinearGradient(stops: [.init(color: .black.opacity(0.15), location: 0), .init(color: .black.opacity(0.55), location: 0.45),
                                   .init(color: .black.opacity(0.92), location: 0.75), .init(color: .black, location: 1)],
                           startPoint: .top, endPoint: .bottom)
            LinearGradient(colors: [.black.opacity(0.75), .clear], startPoint: .leading, endPoint: .center)
        }
        .animation(.easeInOut(duration: 0.35), value: shown?.key)
        // While flying through covers, do not load a backdrop for every intermediate item.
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
                    .onTapGesture { tv.select(tab: t) }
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
        VStack(alignment: .leading, spacing: 12 * scale) {
            Spacer(minLength: 0)
            if tv.isSearch && tv.focusRow <= 0 {
                TVSearchField(scale: scale)
            } else if tv.screen == .tab(.settings) {
                Text("设置").font(.system(size: 64 * scale, weight: .heavy))
                Text("用遥控器上下选择，OK 切换。更多选项在主窗口的设置里。").font(.system(size: 22 * scale)).foregroundStyle(.white.opacity(0.7))
            } else if let h {
                TVTitle(title: h.title, logo: h.logo, scale: scale)
                if let heading = h.heading { Text(heading).font(.system(size: 30 * scale, weight: .bold)) }
                if let meta = h.meta, !meta.isEmpty { Text(meta).font(.system(size: 22 * scale)).foregroundStyle(.white.opacity(0.7)) }
                if let o = h.overview { Text(o).font(.system(size: 22 * scale)).lineLimit(3).frame(maxWidth: 1100 * scale, alignment: .leading).foregroundStyle(.white.opacity(0.9)) }
                if !h.ratings.isEmpty {
                    HStack(spacing: 22 * scale) { ForEach(h.ratings, id: \.self) { RatingChip(rating: $0) } }
                        .scaleEffect(1.3 * scale, anchor: .leading)
                }
            } else if let item {
                if tv.isMoviesCoverFlow {
                    // The poster carries the title art; a logo would flash on every cover.
                    Text(item.title).font(.system(size: 62 * scale, weight: .heavy))
                        .lineLimit(2).minimumScaleFactor(0.5)
                        .shadow(color: .black.opacity(0.5), radius: 12)
                } else {
                    TVTitle(title: item.title, logo: item.logo, scale: scale)
                }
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
            .scrollDisabled(true)
            .onChange(of: tv.focusRow) { _, r in
                if let row = tv.rows[safe: r], row.style != .setting { withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(row.id, anchor: .top) } }
                else if r == -1, let first = tv.rows.first { withAnimation { proxy.scrollTo(first.id, anchor: .top) } }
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
                    .padding(.horizontal, 90 * scale).padding(.vertical, (row.style == .setting ? 5 : 22) * scale)
                }
                .scrollDisabled(true)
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

    private var spacing: CGFloat {
        switch row.style {
        case .buttons: 18 * scale; case .pills: 12 * scale; case .keys: 6 * scale
        case .setting, .coverflow: 0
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
            HStack {
                Text(item.title).font(.system(size: 26 * scale, weight: .medium))
                Spacer()
                if let v = item.subtitle, !v.isEmpty { Text(v).font(.system(size: 24 * scale)).opacity(0.7) }
            }
            .foregroundStyle(focused ? .black : .white)
            .padding(.horizontal, 30 * scale).frame(width: 1100 * scale, height: 66 * scale)
            .background(RoundedRectangle(cornerRadius: 14 * scale).fill(focused ? Color.white : Color.white.opacity(0.08)))
            .scaleEffect(focused ? 1.02 : 1)
        case .pills:
            Text(item.title).font(.system(size: 24 * scale, weight: item.selected ? .semibold : .regular))
                .foregroundStyle(focused ? .black : .white.opacity(item.selected ? 1 : 0.65))
                .padding(.horizontal, 24 * scale).padding(.vertical, 10 * scale)
                .background(Capsule().fill(focused ? Color.white : (item.selected ? Color.white.opacity(0.18) : .clear)))
                .scaleEffect(focused ? 1.08 : 1)
        case .coverflow:
            EmptyView()
        }
    }
}

/// Movie wall: tab bar, info panel, source pills, then the cover flow filling the rest of the screen.
private struct TVMoviesScreen: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat
    let size: CGSize

    var body: some View {
        let sourceIndex = tv.rows.firstIndex { $0.style == .pills } ?? 0
        let sourceRow = tv.rows[safe: sourceIndex]
        let coverIndex = tv.coverFlowRowIndex
        let coverRow = coverIndex.flatMap { tv.rows[safe: $0] }

        VStack(alignment: .leading, spacing: 0) {
            TVTabBar(scale: scale).padding(.top, 34 * scale)
            TVInfoPanel(scale: scale)
                .frame(height: 0.28 * size.height, alignment: .bottomLeading)
                .padding(.horizontal, 90 * scale)
            if let sourceRow, sourceRow.style == .pills {
                TVSourceBar(row: sourceRow, rowIndex: sourceIndex,
                            countText: coverRow.map { "\($0.items.count) 部影片" } ?? "",
                            scale: scale)
            }
            if let coverRow, let coverIndex {
                TVCoverFlowView(flow: tv.coverFlow, items: coverRow.items, shape: tv.coverShape,
                                focused: tv.focusRow == coverIndex, scale: scale,
                                onOpen: { tv.openCover(at: $0) })
                    .frame(maxHeight: .infinity)
            }
        }
    }
}

private struct TVCard: View {
    let item: TVItem
    let focused: Bool
    let width: CGFloat
    let aspect: CGFloat
    let scale: CGFloat
    var body: some View {
        VStack(alignment: .leading, spacing: 10 * scale) {
            ArtworkImage(source: item.image ?? .remote(nil), placeholderSymbol: aspect > 1 ? "film" : "play.rectangle")
                .frame(width: width, height: width * aspect)
                .overlay(alignment: .bottom) { if let p = item.progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) } }
                .opacity(item.dimmed ? 0.45 : 1)
                .clipShape(RoundedRectangle(cornerRadius: 14 * scale, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14 * scale, style: .continuous).stroke(.white.opacity(focused ? 0.9 : 0), lineWidth: 3 * scale))
                .shadow(color: .black.opacity(focused ? 0.7 : 0.3), radius: focused ? 26 * scale : 8 * scale, y: focused ? 18 * scale : 4 * scale)
                .scaleEffect(focused ? 1.12 : 1, anchor: .center)
                .zIndex(focused ? 1 : 0)
            VStack(alignment: .leading, spacing: 3 * scale) {
                Text(item.title).font(.system(size: 20 * scale, weight: .semibold)).lineLimit(1)
                if let s = item.subtitle, !s.isEmpty { Text(s).font(.system(size: 17 * scale)).foregroundStyle(.white.opacity(0.6)).lineLimit(1) }
            }
            .foregroundStyle(.white)
            .opacity(focused ? 1 : 0.75)
            .offset(y: focused ? 14 * scale : 0)
        }
        .frame(width: width, alignment: .leading)
    }
}

private struct TVButton: View {
    let item: TVItem
    let focused: Bool
    let scale: CGFloat
    var body: some View {
        let primary = item.id == "play"
        HStack(spacing: 10 * scale) {
            if let s = item.symbol { Image(systemName: s).font(.system(size: 22 * scale, weight: .semibold)) }
            if primary || focused { Text(item.title).font(.system(size: 22 * scale, weight: .semibold)).lineLimit(1) }
        }
        .foregroundStyle(focused ? .black : (item.selected ? Theme.accent : .white))
        .padding(.horizontal, (primary || focused ? 30 : 0) * scale)
        .frame(minWidth: 70 * scale, minHeight: 70 * scale)
        .background(Capsule().fill(focused ? Color.white : Color.white.opacity(0.16)))
        .scaleEffect(focused ? 1.08 : 1)
        .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: 14 * scale, y: 8 * scale)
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
