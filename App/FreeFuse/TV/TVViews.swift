import AppKit
import SwiftUI

// Ten-foot iPod Classic + Apple TV Front Row inspired interface:
// - Cover Flow 3D with dynamic dominant-color ambient stage glow & clean bilingual titles
// - In-place 3D cover flip for TV episode selection & movie quick-play
// - Split-screen Home & Settings (Front Row / iPod Classic)
// - Left QWERTY keyboard + Right live results Search with native CJK hardware typing
// - Compact top-right source dropdown (no sprawling source pills bar)

struct TVRootView: View {
    @EnvironmentObject var tv: TVMode

    private var usesAmbientColorStage: Bool {
        tv.isCoverFlowScreen || tv.isGridTab || tv.isSettingsScreen || tv.isSearch
    }

    var body: some View {
        GeometryReader { geo in
            let s = max(0.6, min(geo.size.width / 1920, geo.size.height / 1080))
            ZStack(alignment: .topLeading) {
                if usesAmbientColorStage {
                    TVStageAmbientBackdrop(flow: tv.coverFlow)
                        .id(tv.isDemo)
                }

                if tv.isCoverFlowScreen {
                    TVCoverFlowScreen(scale: s, viewportSize: geo.size)
                } else if tv.isGridTab {
                    TVGridScreen(scale: s)
                } else if tv.isHomeScreen {
                    TVAppleHomeScreen(scale: s)
                } else if tv.isSettingsScreen {
                    TViPodSettingsScreen(scale: s)
                } else if tv.isSearch {
                    TVKeyboardSearchScreen(scale: s)
                } else if tv.isDetailScreen, let stage = tv.detailStage {
                    TVCoverFlipOverlay(
                        state: stage,
                        scale: s,
                        viewportSize: geo.size,
                        onClose: { tv.back() }
                    )
                    .id(ObjectIdentifier(stage))
                }

                if tv.showSourceDropdown {
                    TVSourceDropdownOverlay(scale: s)
                }

                TVVoiceOverlay(scale: s)

                if tv.loading && tv.rows.isEmpty && !tv.isSearch && !tv.isDetailScreen {
                    ProgressView().controlSize(.large).tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
    }
}

/// Observes `coverFlow.centeredIndex` locally so dominant-color ambient lighting tracks gliding covers
/// smoothly without forcing `TVRootView` or the SceneKit view to rebuild on every cover crossed.
private struct TVStageAmbientBackdrop: View {
    @EnvironmentObject var tv: TVMode
    @ObservedObject var flow: TVCoverFlowController

    private var activeSource: ArtworkSource? {
        if let r = tv.coverFlowRowIndex, let item = tv.rows[safe: r]?.items[safe: flow.centeredIndex] {
            return item.image ?? item.wash ?? item.backdrop
        }
        return tv.ambientArtworkSource
    }

    var body: some View {
        TVAmbientColorBackground(
            source: activeSource,
            focusAnchor: UnitPoint(x: 0.5, y: 0.44),
            deferCached: flow.isQuickScrolling
        )
    }
}

/// Top navigation chrome shared across all tab screens:
/// Centered iPod/tvOS tab capsule + trailing compact source dropdown & desktop-mode pill.
/// On narrow windows/aspect ratios where centered tabs would crowd right controls, switches to a non-overlapping HStack.
struct TVTopChrome: View {
    static let topPaddingFactor: CGFloat = 34
    static let heightFactor: CGFloat = 74

    static func topPadding(scale: CGFloat) -> CGFloat { topPaddingFactor * scale }
    static func height(scale: CGFloat) -> CGFloat { heightFactor * scale }
    static func bottomEdge(scale: CGFloat) -> CGFloat { (topPaddingFactor + heightFactor) * scale }

    @EnvironmentObject var tv: TVMode
    let scale: CGFloat

    var body: some View {
        GeometryReader { geo in
            let compact = !tv.isDemo && (geo.size.width < 1180 || (geo.size.width / max(scale, 0.01)) < 1520)
            if compact {
                HStack(spacing: 12 * scale) {
                    TVTabBar(scale: scale * 0.90)
                    Spacer(minLength: 10 * scale)
                    HStack(spacing: 10 * scale) {
                        if tv.showsSourceButton {
                            TVSourceDropdownButton(scale: scale * 0.92)
                        }
                        TVDesktopButton(scale: scale * 0.92)
                    }
                }
                .padding(.horizontal, 28 * scale)
                .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
            } else {
                ZStack {
                    TVTabBar(scale: scale)

                    HStack(spacing: 12 * scale) {
                        Spacer()
                        if tv.showsSourceButton {
                            TVSourceDropdownButton(scale: scale)
                        }
                        TVDesktopButton(scale: scale)
                    }
                    .padding(.trailing, 54 * scale)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .center)
            }
        }
        .frame(maxWidth: .infinity, minHeight: Self.height(scale: scale), maxHeight: Self.height(scale: scale))
    }
}

private struct TVBackground: View {
    private struct Target: Equatable {
        let source: ArtworkSource
        let isWash: Bool
        var key: String { "\(isWash ? "w" : "b")-\(source.key)" }
    }

    let source: ArtworkSource?
    let wash: ArtworkSource?
    var ambient: Bool = false
    @State private var displayedImage: NSImage?
    @State private var displayedKey: String?
    @State private var displayedIsWash: Bool = false

    private var desired: Target? {
        if let source, source.hasContent { return Target(source: source, isWash: false) }
        if let wash, wash.hasContent { return Target(source: wash, isWash: true) }
        return nil
    }

    var body: some View {
        ZStack {
            Color(white: 0.06)
            if let displayedImage {
                Color.clear
                    .overlay {
                        Image(nsImage: displayedImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                    .id(displayedKey ?? "bg")
                    .clipped()
                    .opacity(ambient ? (displayedIsWash ? 0.36 : 0.32) : (displayedIsWash ? 0.45 : 1.0))
                    .transition(.opacity)
            } else {
                LinearGradient(colors: [Color(white: 0.14), Color(white: 0.08)], startPoint: .top, endPoint: .bottom)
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
        .animation(.easeInOut(duration: 0.35), value: displayedKey)
        .task(id: "\(desired?.key ?? "nil")|\(wash?.key ?? "nil")|\(ambient)") {
            guard let target = desired else {
                displayedImage = nil
                displayedKey = nil
                displayedIsWash = false
                return
            }
            // Keep the previous image on screen until the debounced replacement is decoded,
            // preventing placeholder or black flashes between items.
            if displayedImage != nil {
                try? await Task.sleep(nanoseconds: 240_000_000)
                guard !Task.isCancelled else { return }
            }
            let loaded: NSImage?
            if ambient || target.isWash {
                let radius: CGFloat = target.isWash ? 12 : 6
                let sat: CGFloat = target.isWash ? 1.2 : 1.0
                if let cached = ArtworkLoader.shared.cachedAmbient(target.source, maxPixel: 256, blurRadius: radius, saturation: sat) {
                    loaded = cached
                } else {
                    loaded = await ArtworkLoader.shared.ambientImage(for: target.source,
                                                                     maxPixel: 256,
                                                                     blurRadius: radius,
                                                                     saturation: sat,
                                                                     allowBackendFallback: !ambient)
                }
            } else {
                let pixel = ArtworkLoader.bucket(for: NSScreen.main?.frame.size ?? CGSize(width: 1920, height: 1080))
                if let cached = ArtworkLoader.shared.cached(target.source, maxPixel: pixel) {
                    loaded = cached
                } else {
                    loaded = await ArtworkLoader.shared.image(for: target.source, maxPixel: pixel)
                }
            }
            guard !Task.isCancelled else { return }
            if let loaded {
                displayedImage = loaded
                displayedKey = target.key
                displayedIsWash = target.isWash
            } else if !target.isWash, let wash, wash.hasContent {
                let washLoaded: NSImage?
                if let cached = ArtworkLoader.shared.cachedAmbient(wash, maxPixel: 256, blurRadius: 12, saturation: 1.2) {
                    washLoaded = cached
                } else {
                    washLoaded = await ArtworkLoader.shared.ambientImage(for: wash,
                                                                         maxPixel: 256,
                                                                         blurRadius: 12,
                                                                         saturation: 1.2,
                                                                         allowBackendFallback: !ambient)
                }
                guard !Task.isCancelled else { return }
                if let washLoaded {
                    displayedImage = washLoaded
                    displayedKey = "w-\(wash.key)"
                    displayedIsWash = true
                } else {
                    displayedImage = nil
                    displayedKey = nil
                    displayedIsWash = false
                }
            } else {
                displayedImage = nil
                displayedKey = nil
                displayedIsWash = false
            }
        }
        .ignoresSafeArea()
    }
}

private struct TVTabBar: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat

    var body: some View {
        HStack(spacing: 8 * scale) {
            ForEach(tv.visibleTabs) { t in
                let current = tv.tab == t
                let focused = tv.focusRow == -1 && current && tv.topBarTarget == .tab && !tv.showSourceDropdown
                HStack(spacing: 8 * scale) {
                    if let sym = t.symbol { Image(systemName: sym) }
                    if t.symbol == nil || current { Text(t.title) }
                }
                .font(.system(size: 24 * scale, weight: current ? .semibold : .regular))
                .foregroundStyle(focused ? .black : .white.opacity(current ? 1 : 0.62))
                .padding(.horizontal, 22 * scale).padding(.vertical, 10 * scale)
                .background(Capsule().fill(focused ? Color.white : (current ? Color.white.opacity(0.16) : .clear)))
                .scaleEffect(focused ? 1.06 : 1)
                .animation(.easeOut(duration: 0.18), value: focused)
                .contentShape(Capsule())
                .onTapGesture { tv.select(tab: t, immediate: true) }
            }
        }
        .padding(7 * scale)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 1))
    }
}

/// Top-right button that leaves TV mode for the normal desktop window.
private struct TVDesktopButton: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat

    var body: some View {
        let focused = tv.focusRow == -1 && tv.topBarTarget == .desktopButton && !tv.showSourceDropdown
        HStack(spacing: 8 * scale) {
            Image(systemName: "macwindow")
            Text("桌面")
        }
        .font(.system(size: 21 * scale, weight: .semibold))
        .foregroundStyle(focused ? .black : .white.opacity(0.86))
        .padding(.horizontal, 20 * scale).padding(.vertical, 11 * scale)
        .background(Capsule().fill(focused ? Color.white : Color.white.opacity(0.12)))
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(focused ? 0 : 0.14), lineWidth: 1))
        .scaleEffect(focused ? 1.06 : 1)
        .animation(.easeOut(duration: 0.18), value: focused)
        .contentShape(Capsule())
        .onTapGesture { tv.perform(.exitTV) }
        .help("退出 TV 模式，回到桌面窗口（⌃⌘T）")
    }
}

/// Upper half of full detail screens: logo or title, facts, overview, ratings.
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
            if onEpisodeRow, let ep = item, let h {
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

// MARK: - iPod 3D Cover Flow Screen (Movies / Shows / Favorites / Watchlist)

private struct TVCoverFlowScreen: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat
    let viewportSize: CGSize

    var body: some View {
        let coverRow = tv.coverFlowRowIndex.flatMap { tv.rows[safe: $0] }
        let items = coverRow?.items ?? []
        let isFlipped = tv.flippedCard != nil

        GeometryReader { geo in
            let totalH = max(1, geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
            let topChromeBottom = geo.safeAreaInsets.top + TVTopChrome.bottomEdge(scale: scale)
            let topSafeFraction = min(0.24, max(0.08, topChromeBottom / totalH))
            let bottomCaptionHeight = TVCoverFlowCaption.totalHeight(scale: scale) + 42 * scale + geo.safeAreaInsets.bottom
            let bottomSafeFraction = min(0.24, max(0.10, bottomCaptionHeight / totalH))

            ZStack {
                if items.isEmpty && !tv.loading {
                    VStack(spacing: 12 * scale) {
                        Image(systemName: emptySymbol)
                            .font(.system(size: 56 * scale, weight: .light))
                            .foregroundStyle(.white.opacity(0.24))
                        Text(emptyTitle)
                            .font(.system(size: 28 * scale, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.88))
                        Text("点击右上角来源菜单切换其他来源，或选择“聚合全部来源”")
                            .font(.system(size: 20 * scale))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Full-bleed 3D Cover Flow canvas so poster reflections extend seamlessly
                    // below the covers and dissolve naturally with zero bottom clipping line.
                    ZStack {
                        RadialGradient(colors: [.white.opacity(0.08), .clear],
                                       center: UnitPoint(x: 0.5, y: 0.72),
                                       startRadius: 10,
                                       endRadius: 600 * scale)
                            .allowsHitTesting(false)

                        TVCoverFlow3DView(
                            flow: tv.coverFlow,
                            items: items,
                            itemsRevision: tv.rowsRevision,
                            shape: tv.isDemo ? .poster : tv.coverShape,
                            topSafeFraction: topSafeFraction,
                            bottomSafeFraction: bottomSafeFraction,
                            isFlipped: isFlipped,
                            isInteractive: !isFlipped && !tv.showSourceDropdown
                        ) { idx in
                            tv.openCover(at: idx)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()

                    // Soft bottom vignette under the floating title caption (no hard horizontal seam)
                    VStack {
                        Spacer()
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: .black.opacity(0.32), location: 0.55),
                                .init(color: .black.opacity(0.62), location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .frame(height: 220 * scale)
                    }
                    .allowsHitTesting(false)
                    .ignoresSafeArea(edges: .bottom)

                    // Floating bilingual caption at bottom (never clips the SCNView above it)
                    VStack {
                        Spacer()
                        TVCoverFlowCaption(flow: tv.coverFlow, items: items, isFlipped: isFlipped, scale: scale)
                    }
                    .allowsHitTesting(false)
                }

                // Floating top chrome & quick-scroll HUD (fades cleanly while expanded detail stage is open)
                VStack(spacing: 0) {
                    TVTopChrome(scale: scale)
                        .padding(.top, TVTopChrome.topPadding(scale: scale))

                    if !isFlipped && !items.isEmpty {
                        TVCoverFlowHUDOverlay(flow: tv.coverFlow, items: items, scale: scale)
                    }
                    Spacer(minLength: 0)
                }
                .opacity(isFlipped ? 0 : 1)
                .allowsHitTesting(!isFlipped)
                .animation(.easeOut(duration: 0.18), value: isFlipped)

                // Full-bleed Apple TV+ expanded detail stage (episodes + inline details & cast)
                if let flipped = tv.flippedCard {
                    TVCoverFlipOverlay(state: flipped, scale: scale, viewportSize: viewportSize)
                        .id(ObjectIdentifier(flipped))
                        .zIndex(20)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var emptySymbol: String {
        switch tv.tab {
        case .favorites: "star"
        case .watchlist: "bookmark"
        default: "film.stack"
        }
    }

    private var emptyTitle: String {
        switch tv.tab {
        case .favorites: "当前来源还没有收藏内容"
        case .watchlist: "稍后观看为空"
        default: "当前来源还没有内容"
        }
    }
}

/// Observes `flow` locally for the iPod Quick-Scroll HUD so rapid glides never rebuild `TVCoverFlowScreen`.
private struct TVCoverFlowHUDOverlay: View {
    @ObservedObject var flow: TVCoverFlowController
    let items: [TVItem]
    let scale: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            if flow.isQuickScrolling, let item = items[safe: flow.centeredIndex] {
                TVQuickScrollHUD(
                    title: item.title,
                    index: flow.centeredIndex,
                    total: items.count,
                    visible: true,
                    scale: scale
                )
                .padding(.top, 10 * scale)
                .transition(.opacity.combined(with: .scale(scale: 0.92)))
            }
        }
        .animation(.easeOut(duration: 0.22), value: flow.isQuickScrolling)
        .allowsHitTesting(false)
    }
}

/// Fixed-height bilingual title caption below 3D Cover Flow. Both primary and secondary lines reserve
/// full CJK metric height (60 + 6 + 30 = 96 * scale) so switching between Latin titles (SF Pro) and
/// CJK titles (PingFang SC) or single/bilingual items never alters the `SCNView` height.
private struct TVCoverFlowCaption: View {
    @ObservedObject var flow: TVCoverFlowController
    let items: [TVItem]
    let isFlipped: Bool
    let scale: CGFloat

    static func totalHeight(scale: CGFloat) -> CGFloat {
        (60 + 6 + 30) * scale
    }

    var body: some View {
        let item = items[safe: flow.centeredIndex]
        let original = item?.distinctOriginalTitle

        VStack(spacing: 6 * scale) {
            Text(item?.title ?? " ")
                .font(.system(size: 42 * scale, weight: .bold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .shadow(color: .black.opacity(0.55), radius: 14, y: 4)
                .frame(maxWidth: .infinity, minHeight: 60 * scale, maxHeight: 60 * scale, alignment: .center)

            Group {
                if let original {
                    Text(original)
                        .font(.system(size: 21 * scale, weight: .regular))
                        .tracking(1.1)
                        .foregroundStyle(.white.opacity(0.66))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                } else {
                    Color.clear
                }
            }
            .frame(maxWidth: .infinity, minHeight: 30 * scale, maxHeight: 30 * scale, alignment: .center)
        }
        .frame(maxWidth: .infinity,
               minHeight: Self.totalHeight(scale: scale),
               maxHeight: Self.totalHeight(scale: scale),
               alignment: .top)
        .transaction { $0.animation = nil }
        .padding(.horizontal, 110 * scale)
        .padding(.bottom, 42 * scale)
        .opacity(isFlipped ? 0 : 1)
        .animation(.easeOut(duration: 0.18), value: isFlipped)
    }
}

// MARK: - Grid Screen (Optional Poster Wall View)

private struct TVGridScreen: View {
    @EnvironmentObject var tv: TVMode
    let scale: CGFloat

    var body: some View {
        let gridIndex = tv.rows.firstIndex { $0.style == .grid }
        let gridRow = gridIndex.flatMap { tv.rows[safe: $0] }

        VStack(alignment: .leading, spacing: 0) {
            TVTopChrome(scale: scale)
                .padding(.top, TVTopChrome.topPadding(scale: scale))
                .padding(.bottom, 16 * scale)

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
                        Text("当前来源还没有内容")
                            .font(.system(size: 26 * scale, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                        Text("点击右上角来源菜单切换其他来源，或选择“聚合全部来源”")
                            .font(.system(size: 20 * scale))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: cols),
                                      spacing: 30 * scale) {
                                ForEach(Array(row.items.enumerated()), id: \.element.id) { c, item in
                                    let focused = tv.focusRow == rowIndex && tv.focusCol == c
                                    TVCard(item: item, focused: focused, width: nil, aspect: 1.5, scale: scale)
                                        .id(item.id)
                                        .contentShape(Rectangle())
                                        .onHover { if $0 && !tv.showSourceDropdown && tv.flippedCard == nil { tv.hover(row: rowIndex, col: c) } }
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

// MARK: - Shelves (Detail Screens)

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
                            .onHover { if $0 && !tv.showSourceDropdown && tv.flippedCard == nil { tv.hover(row: rowIndex, col: c) } }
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
                                    .onHover { if $0 && !tv.showSourceDropdown && tv.flippedCard == nil { tv.hover(row: rowIndex, col: c) } }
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
        case .pills:
            Text(item.title).font(.system(size: 24 * scale, weight: item.selected ? .semibold : .regular))
                .foregroundStyle(focused ? .black : .white.opacity(item.selected ? 1 : 0.65))
                .padding(.horizontal, 24 * scale).padding(.vertical, 10 * scale)
                .background(Capsule().fill(focused ? Color.white : (item.selected ? Color.white.opacity(0.18) : .clear)))
                .scaleEffect(focused ? 1.08 : 1)
        case .hero, .keys, .setting, .grid, .coverflow:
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
                Text(item.title)
                    .font(.system(size: 20 * scale, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 28 * scale, maxHeight: 28 * scale, alignment: .leading)
                Group {
                    if let secondary = item.distinctOriginalTitle ?? (item.subtitle?.isEmpty == false ? item.subtitle : nil) {
                        Text(secondary)
                            .font(.system(size: 16 * scale))
                            .foregroundStyle(.white.opacity(0.58))
                            .lineLimit(1)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 22 * scale, maxHeight: 22 * scale, alignment: .leading)
            }
            .foregroundStyle(.white)
            .opacity(focused ? 1 : 0.75)
            .offset(y: focused ? 10 * scale : 0)
        }
        .frame(width: width, alignment: .leading)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: focused)
    }

    @ViewBuilder private var artwork: some View {
        let img = ArtworkImage(source: item.image ?? .remote(nil),
                               placeholderSymbol: aspect > 1 ? "film" : "play.rectangle",
                               blur: item.blur)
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
