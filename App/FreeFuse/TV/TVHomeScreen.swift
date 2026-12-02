import AppKit
import SwiftUI

// MARK: - Apple TV+ / Infuse tvOS Cinematic Home Screen

/// Full-bleed Apple TV+ / Infuse 8 tvOS-style Home Screen:
/// - Edge-to-edge dynamic Hero backdrop with clear-logo, ratings, tech badges, synopsis & quick actions
/// - Horizontal Continue Watching (16:9 landscape) shelf peeking directly below the Hero
/// - Multi-row 2:3 theatrical poster shelves with tvOS Focus Engine scaling, shadows & specular rim
struct TVAppleHomeScreen: View {
    @EnvironmentObject var tv: TVMode
    @EnvironmentObject var model: AppModel
    let scale: CGFloat

    private var heroRowIndex: Int? {
        tv.rows.firstIndex { $0.style == .hero }
    }

    private var heroRow: TVRow? {
        heroRowIndex.flatMap { tv.rows[safe: $0] }
    }

    private var activeHeroIndex: Int {
        guard let r = heroRowIndex, let row = tv.rows[safe: r], !row.items.isEmpty else { return 0 }
        let idx = (tv.focusRow == r) ? tv.focusCol : tv.memory(r)
        return min(max(0, idx), row.items.count - 1)
    }

    private var activeHeroItem: TVItem? {
        heroRow?.items[safe: activeHeroIndex]
    }

    /// Background artwork follows the currently focused shelf item when browsing shelves,
    /// and the active Hero item while on the Hero or top bar.
    private var backdropItem: TVItem? {
        if tv.focusRow >= 0, let row = tv.rows[safe: tv.focusRow], row.style != .hero,
           let focused = row.items[safe: tv.focusCol] {
            return focused
        }
        return activeHeroItem ?? tv.lastInfoItem ?? tv.rows.first?.items.first
    }

    private var isBrowsingShelves: Bool {
        guard let heroIdx = heroRowIndex else { return tv.focusRow >= 0 }
        return tv.focusRow > heroIdx
    }

    var body: some View {
        GeometryReader { geo in
            let heroHeight = max(520 * scale, min(geo.size.height * 0.60, 680 * scale))

            ZStack(alignment: .top) {
                // 1) Full-bleed cinematic backdrop (cross-fades smoothly without black flashes)
                TVHomeBackdropLayer(
                    source: backdropItem?.backdrop ?? backdropItem?.image,
                    wash: backdropItem?.wash ?? backdropItem?.image,
                    dimmed: isBrowsingShelves
                )
                .ignoresSafeArea()

                // 2) Main vertical scrollable Home (Hero + Shelves)
                if tv.rows.isEmpty && !tv.loading {
                    emptyState
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(tv.rows.enumerated()), id: \.element.id) { r, row in
                                    if row.style == .hero {
                                        TVHomeHeroStage(
                                            row: row,
                                            rowIndex: r,
                                            activeIndex: activeHeroIndex,
                                            height: heroHeight,
                                            scale: scale
                                        )
                                        .id(row.id)
                                    } else {
                                        TVHomeShelfSection(
                                            row: row,
                                            rowIndex: r,
                                            scale: scale
                                        )
                                        .id(row.id)
                                        .padding(.top, r == (heroRowIndex ?? -1) + 1 ? 8 * scale : 26 * scale)
                                    }
                                }
                            }
                            .padding(.bottom, 120 * scale)
                        }
                        .onChange(of: tv.focusRow) { _, r in
                            if r <= 0, let first = tv.rows.first {
                                withAnimation(.easeOut(duration: 0.30)) {
                                    proxy.scrollTo(first.id, anchor: .top)
                                }
                            } else if let row = tv.rows[safe: r] {
                                withAnimation(.easeOut(duration: 0.28)) {
                                    proxy.scrollTo(row.id, anchor: UnitPoint(x: 0.5, y: 0.34))
                                }
                            }
                        }
                    }
                }

                // 3) Top scrim + floating Liquid Glass navigation bar
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.62), location: 0.0),
                        .init(color: .black.opacity(0.24), location: 0.58),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 155 * scale)
                .allowsHitTesting(false)
                .ignoresSafeArea(edges: .top)

                TVTopChrome(scale: scale)
                    .padding(.top, TVTopChrome.topPadding(scale: scale))
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14 * scale) {
            Image(systemName: "film.stack")
                .font(.system(size: 58 * scale, weight: .light))
                .foregroundStyle(.white.opacity(0.24))
            Text("当前来源还没有内容")
                .font(.system(size: 28 * scale, weight: .semibold))
                .foregroundStyle(.white.opacity(0.88))
            Text("点击右上角来源菜单切换其他来源，或选择“聚合全部来源”")
                .font(.system(size: 20 * scale))
                .foregroundStyle(.white.opacity(0.55))
        }
    }
}

// MARK: - Full-Bleed Dynamic Hero Backdrop

private struct TVHomeBackdropLayer: View {
    private struct Target: Equatable {
        let source: ArtworkSource
        let isWash: Bool
        var key: String { "\(isWash ? "w" : "b")-\(source.key)" }
    }

    let source: ArtworkSource?
    let wash: ArtworkSource?
    let dimmed: Bool

    @State private var displayedImage: NSImage?
    @State private var displayedKey: String?
    @State private var displayedIsWash: Bool = false

    private var desired: Target? {
        if let source, source.hasContent { return Target(source: source, isWash: false) }
        if let wash, wash.hasContent { return Target(source: wash, isWash: true) }
        return nil
    }

    private let canvasDark = Color(red: 0.045, green: 0.05, blue: 0.065)

    var body: some View {
        ZStack {
            canvasDark

            if let displayedImage {
                GeometryReader { geo in
                    Image(nsImage: displayedImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height, alignment: .top)
                        .clipped()
                }
                .id(displayedKey ?? "home-bg")
                .opacity(displayedIsWash ? (dimmed ? 0.24 : 0.45) : (dimmed ? 0.34 : 0.92))
                .blur(radius: dimmed ? 14 : 0)
                .transition(.opacity)
            } else {
                LinearGradient(
                    colors: [Color(red: 0.10, green: 0.12, blue: 0.16), canvasDark],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }

            // Left-to-right theatrical readability scrim (protects Hero text on left, keeps artwork vivid on right)
            LinearGradient(
                stops: [
                    .init(color: canvasDark.opacity(dimmed ? 0.65 : 0.78), location: 0.0),
                    .init(color: canvasDark.opacity(dimmed ? 0.42 : 0.46), location: 0.34),
                    .init(color: canvasDark.opacity(dimmed ? 0.28 : 0.10), location: 0.64),
                    .init(color: .clear, location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )

            // Bottom seamless merge into the deep shelf canvas
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: canvasDark.opacity(dimmed ? 0.55 : 0.18), location: 0.36),
                    .init(color: canvasDark.opacity(dimmed ? 0.88 : 0.76), location: 0.62),
                    .init(color: canvasDark.opacity(0.96), location: 0.80),
                    .init(color: canvasDark, location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .animation(.easeInOut(duration: 0.42), value: displayedKey)
        .animation(.easeInOut(duration: 0.35), value: dimmed)
        .task(id: "\(desired?.key ?? "nil")|\(wash?.key ?? "nil")") {
            guard let target = desired else {
                displayedImage = nil
                displayedKey = nil
                displayedIsWash = false
                return
            }
            if displayedImage != nil {
                try? await Task.sleep(nanoseconds: 140_000_000)
                guard !Task.isCancelled else { return }
            }
            let loaded: NSImage?
            if target.isWash {
                if let cached = ArtworkLoader.shared.cachedAmbient(target.source, maxPixel: 256, blurRadius: 12, saturation: 1.2) {
                    loaded = cached
                } else {
                    loaded = await ArtworkLoader.shared.ambientImage(for: target.source, maxPixel: 256, blurRadius: 12, saturation: 1.2)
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
                    washLoaded = await ArtworkLoader.shared.ambientImage(for: wash, maxPixel: 256, blurRadius: 12, saturation: 1.2)
                }
                guard !Task.isCancelled else { return }
                if let washLoaded {
                    displayedImage = washLoaded
                    displayedKey = "w-\(wash.key)"
                    displayedIsWash = true
                }
            }
        }
    }
}

// MARK: - Full-Bleed Hero Stage (Row 0)

private struct TVHomeHeroStage: View {
    @EnvironmentObject var tv: TVMode
    let row: TVRow
    let rowIndex: Int
    let activeIndex: Int
    let height: CGFloat
    let scale: CGFloat

    private var item: TVItem? { row.items[safe: activeIndex] }
    private var heroFocused: Bool { tv.focusRow == rowIndex && !tv.showSourceDropdown }

    private var primaryButtonLabel: String {
        guard let item else { return "播放" }
        if let p = item.progress, p > 0.01, p < 0.99 { return "继续播放" }
        switch item.action {
        case .play, .playEpisode: return "立即播放"
        default: return "查看详情"
        }
    }

    private var primaryButtonSymbol: String {
        guard let item else { return "play.fill" }
        switch item.action {
        case .play, .playEpisode: return "play.fill"
        default: return "info.circle.fill"
        }
    }

    private var showsSecondaryDetail: Bool {
        guard let item, let detail = item.detailAction else { return false }
        return detail != item.action
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.clear

            if let item {
                HStack(alignment: .bottom, spacing: 32 * scale) {
                    // Left: Clear Logo / Title + Metadata + Badges + Overview + Actions
                    VStack(alignment: .leading, spacing: 14 * scale) {
                        // Eyebrow pill (继续观看 / 每日精选 / 最近添加...)
                        if let eyebrow = item.heroBadge, !eyebrow.isEmpty {
                            HStack(spacing: 7 * scale) {
                                Circle()
                                    .fill(Theme.accent)
                                    .frame(width: 7 * scale, height: 7 * scale)
                                Text(eyebrow)
                                    .font(.system(size: 16 * scale, weight: .semibold))
                                    .tracking(0.6)
                                    .foregroundStyle(.white.opacity(0.92))
                            }
                            .padding(.horizontal, 14 * scale)
                            .padding(.vertical, 6 * scale)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.8))
                        }

                        // Official Clear Logo or Bold Display Title
                        TVHomeHeroTitle(title: item.title, originalTitle: item.distinctOriginalTitle, logo: item.logo, scale: scale)

                        // Episode subtitle (for Continue Watching)
                        if let sub = item.subtitle, !sub.isEmpty, item.action != item.detailAction {
                            Text(sub)
                                .font(.system(size: 24 * scale, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.94))
                                .lineLimit(1)
                                .shadow(color: .black.opacity(0.5), radius: 8)
                        }

                        // Metadata + Rating + Tech Badges
                        HStack(spacing: 12 * scale) {
                            if let meta = item.meta, !meta.isEmpty {
                                Text(meta)
                                    .font(.system(size: 20 * scale, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.78))
                            }
                            if let rating = item.ratingText {
                                HStack(spacing: 4 * scale) {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 14 * scale, weight: .bold))
                                        .foregroundStyle(Color(red: 1.0, green: 0.80, blue: 0.24))
                                    Text(rating)
                                        .font(.system(size: 18 * scale, weight: .semibold, design: .rounded))
                                        .foregroundStyle(.white.opacity(0.94))
                                }
                                .padding(.horizontal, 10 * scale)
                                .padding(.vertical, 4 * scale)
                                .background(Color.white.opacity(0.14), in: Capsule())
                            }
                            if !item.badges.isEmpty {
                                HStack(spacing: 7 * scale) {
                                    ForEach(item.badges, id: \.self) { badge in
                                        Text(badge)
                                            .font(.system(size: 14 * scale, weight: .bold))
                                            .foregroundStyle(.white.opacity(0.92))
                                            .padding(.horizontal, 9 * scale)
                                            .padding(.vertical, 4 * scale)
                                            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 6 * scale, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 6 * scale, style: .continuous)
                                                    .stroke(.white.opacity(0.24), lineWidth: 0.8)
                                            )
                                    }
                                }
                            }
                        }

                        // Concise 2-line overview
                        if let overview = item.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.system(size: 20 * scale, weight: .regular))
                                .lineSpacing(4 * scale)
                                .foregroundStyle(.white.opacity(0.84))
                                .lineLimit(2)
                                .frame(maxWidth: 780 * scale, alignment: .leading)
                                .shadow(color: .black.opacity(0.45), radius: 6)
                        }

                        // Inline playback progress bar if partially watched
                        if let p = item.progress, p > 0.01, p < 0.99 {
                            HStack(spacing: 12 * scale) {
                                ZStack(alignment: .leading) {
                                    Capsule().fill(.white.opacity(0.22))
                                    Capsule().fill(Theme.accent)
                                        .frame(width: max(8 * scale, 220 * scale * p))
                                }
                                .frame(width: 220 * scale, height: 5 * scale)
                                Text("\(Int((p * 100).rounded()))%")
                                    .font(.system(size: 15 * scale, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.72))
                            }
                        }

                        // Action Buttons
                        HStack(spacing: 16 * scale) {
                            Button {
                                tv.focusRow = rowIndex
                                tv.focusCol = activeIndex
                                tv.perform(item.action)
                            } label: {
                                HStack(spacing: 10 * scale) {
                                    Image(systemName: primaryButtonSymbol)
                                        .font(.system(size: 20 * scale, weight: .bold))
                                    Text(primaryButtonLabel)
                                        .font(.system(size: 22 * scale, weight: .bold))
                                }
                                .foregroundStyle(heroFocused ? .black : .white)
                                .padding(.horizontal, 30 * scale)
                                .padding(.vertical, 15 * scale)
                                .background(
                                    Capsule().fill(heroFocused ? Color.white : Color.white.opacity(0.22))
                                )
                                .overlay(
                                    Capsule().stroke(.white.opacity(heroFocused ? 0 : 0.25), lineWidth: 1)
                                )
                                .scaleEffect(heroFocused ? 1.06 : 1.0)
                                .shadow(color: .black.opacity(heroFocused ? 0.55 : 0.25), radius: 18 * scale, y: 10 * scale)
                                .animation(.spring(response: 0.24, dampingFraction: 0.82), value: heroFocused)
                            }
                            .buttonStyle(.plain)
                            .onHover { if $0 && tv.mouseActive { tv.hover(row: rowIndex, col: activeIndex) } }

                            if showsSecondaryDetail, let detail = item.detailAction {
                                Button {
                                    tv.perform(detail)
                                } label: {
                                    HStack(spacing: 8 * scale) {
                                        Image(systemName: "info.circle")
                                            .font(.system(size: 20 * scale, weight: .semibold))
                                        Text("查看详情")
                                            .font(.system(size: 21 * scale, weight: .semibold))
                                    }
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 26 * scale)
                                    .padding(.vertical, 15 * scale)
                                    .background(.ultraThinMaterial, in: Capsule())
                                    .overlay(Capsule().stroke(.white.opacity(0.20), lineWidth: 1))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.top, 4 * scale)
                    }
                    .frame(maxWidth: 920 * scale, alignment: .leading)
                    .animation(.easeOut(duration: 0.24), value: item.id)

                    Spacer(minLength: 20)

                    // Right: Hero Carousel Pagination Dots & Arrows
                    if row.items.count > 1 {
                        HStack(spacing: 12 * scale) {
                            Button {
                                tv.focusRow = rowIndex
                                tv.focusCol = (activeIndex - 1 + row.items.count) % row.items.count
                            } label: {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 16 * scale, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 34 * scale, height: 34 * scale)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().stroke(.white.opacity(0.16), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)

                            HStack(spacing: 8 * scale) {
                                ForEach(0..<row.items.count, id: \.self) { idx in
                                    let isCurrent = idx == activeIndex
                                    Capsule()
                                        .fill(isCurrent ? Color.white : Color.white.opacity(0.32))
                                        .frame(width: (isCurrent ? 28 : 8) * scale, height: 8 * scale)
                                        .animation(.spring(response: 0.26, dampingFraction: 0.82), value: activeIndex)
                                        .contentShape(Rectangle().inset(by: -6))
                                        .onTapGesture {
                                            tv.focusRow = rowIndex
                                            tv.focusCol = idx
                                        }
                                }
                            }
                            .padding(.horizontal, 14 * scale)
                            .padding(.vertical, 10 * scale)
                            .background(.ultraThinMaterial, in: Capsule())
                            .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.8))

                            Button {
                                tv.focusRow = rowIndex
                                tv.focusCol = (activeIndex + 1) % row.items.count
                            } label: {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 16 * scale, weight: .bold))
                                    .foregroundStyle(.white.opacity(0.75))
                                    .frame(width: 34 * scale, height: 34 * scale)
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay(Circle().stroke(.white.opacity(0.16), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.bottom, 6 * scale)
                    }
                }
                .padding(.horizontal, 84 * scale)
                .padding(.top, 128 * scale)
                .padding(.bottom, 34 * scale)
            }
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .bottomLeading)
    }
}

private struct TVHomeHeroTitle: View {
    let title: String
    let originalTitle: String?
    let logo: URL?
    let scale: CGFloat
    @State private var logoImage: NSImage?

    var body: some View {
        Group {
            if let logoImage {
                Image(nsImage: logoImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 520 * scale, maxHeight: 140 * scale, alignment: .leading)
                    .shadow(color: .black.opacity(0.55), radius: 14, y: 4)
            } else {
                VStack(alignment: .leading, spacing: 4 * scale) {
                    Text(title)
                        .font(.system(size: 56 * scale, weight: .heavy))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.65)
                        .shadow(color: .black.opacity(0.60), radius: 16, y: 6)
                    if let originalTitle {
                        Text(originalTitle)
                            .font(.system(size: 20 * scale, weight: .medium))
                            .tracking(0.8)
                            .foregroundStyle(.white.opacity(0.66))
                            .lineLimit(1)
                    }
                }
            }
        }
        .task(id: logo) {
            logoImage = nil
            if let logo {
                logoImage = await ArtworkLoader.shared.image(for: .remote(logo))
            }
        }
    }
}

// MARK: - Horizontal Home Shelves (Continue Watching & Poster Rows)

private struct TVHomeShelfSection: View {
    @EnvironmentObject var tv: TVMode
    let row: TVRow
    let rowIndex: Int
    let scale: CGFloat

    private var rowFocused: Bool { tv.focusRow == rowIndex }

    var body: some View {
        VStack(alignment: .leading, spacing: 14 * scale) {
            if let title = row.title {
                HStack(spacing: 12 * scale) {
                    RoundedRectangle(cornerRadius: 2 * scale)
                        .fill(rowFocused ? Theme.accent : Color.white.opacity(0.25))
                        .frame(width: 4 * scale, height: 22 * scale)
                        .animation(.easeOut(duration: 0.18), value: rowFocused)
                    Text(title)
                        .font(.system(size: 26 * scale, weight: .bold))
                        .foregroundStyle(.white.opacity(rowFocused ? 1.0 : 0.78))
                    Text("\(row.items.count)")
                        .font(.system(size: 15 * scale, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(rowFocused ? 0.65 : 0.36))
                        .padding(.horizontal, 9 * scale)
                        .padding(.vertical, 3 * scale)
                        .background(Color.white.opacity(rowFocused ? 0.12 : 0.06), in: Capsule())
                }
                .padding(.leading, 84 * scale)
            }

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: (row.style == .landscape ? 28 : 26) * scale) {
                        ForEach(Array(row.items.enumerated()), id: \.element.id) { c, item in
                            let focused = rowFocused && tv.focusCol == c && !tv.showSourceDropdown
                            Group {
                                if row.style == .landscape {
                                    TVHomeLandscapeCard(item: item, focused: focused, scale: scale)
                                } else {
                                    TVHomePosterCard(item: item, focused: focused, scale: scale)
                                }
                            }
                            .id(item.id)
                            .contentShape(Rectangle())
                            .onHover {
                                if $0 && !tv.showSourceDropdown && tv.flippedCard == nil {
                                    tv.hover(row: rowIndex, col: c)
                                }
                            }
                            .onTapGesture {
                                tv.focusRow = rowIndex
                                tv.focusCol = c
                                tv.perform(item.action)
                            }
                        }
                    }
                    .padding(.horizontal, 84 * scale)
                    .padding(.top, 18 * scale)
                    .padding(.bottom, 22 * scale)
                }
                .onChange(of: tv.focusCol) { _, c in
                    guard tv.focusRow == rowIndex, let item = row.items[safe: c] else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(item.id, anchor: UnitPoint(x: 0.28, y: 0.5))
                    }
                }
                .onChange(of: tv.focusRow) { _, r in
                    guard r == rowIndex, let item = row.items[safe: tv.focusCol] else { return }
                    withAnimation(.easeOut(duration: 0.22)) {
                        proxy.scrollTo(item.id, anchor: UnitPoint(x: 0.28, y: 0.5))
                    }
                }
            }
        }
    }
}

// MARK: - tvOS 16:9 Continue Watching Card

private struct TVHomeLandscapeCard: View {
    let item: TVItem
    let focused: Bool
    let scale: CGFloat

    var body: some View {
        let cardW = 392 * scale
        let cardH = 220 * scale

        VStack(alignment: .leading, spacing: 11 * scale) {
            ZStack(alignment: .bottomLeading) {
                ArtworkImage(source: item.image ?? item.backdrop ?? .remote(nil),
                             placeholderSymbol: "play.rectangle",
                             blur: item.blur)
                    .frame(width: cardW, height: cardH)

                // Soft bottom scrim inside card for progress bar & play badge contrast
                LinearGradient(
                    colors: [.clear, .black.opacity(0.68)],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .frame(height: 88 * scale)

                // Subtle play indicator on focus
                if focused {
                    HStack {
                        Spacer()
                        Image(systemName: "play.fill")
                            .font(.system(size: 16 * scale, weight: .bold))
                            .foregroundStyle(.black)
                            .frame(width: 40 * scale, height: 40 * scale)
                            .background(Color.white.opacity(0.95), in: Circle())
                            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
                    }
                    .padding(.horizontal, 16 * scale)
                    .padding(.bottom, 18 * scale)
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }

                // Remaining time / Up Next pill
                if let meta = item.meta, !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 14 * scale, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10 * scale)
                        .padding(.vertical, 4 * scale)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.leading, 14 * scale)
                        .padding(.bottom, 18 * scale)
                }

                if let p = item.progress, p > 0.01, p < 0.99 {
                    BottomProgress(progress: p)
                }
            }
            .overlay(alignment: .topLeading) {
                if item.isOffline { OfflineBadge() }
            }
            .grayscale(item.isOffline ? 1 : 0)
            .opacity(item.dimmed || item.isOffline ? 0.55 : 1)
            .clipShape(RoundedRectangle(cornerRadius: 16 * scale, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16 * scale, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: focused
                                ? [.white.opacity(0.95), .white.opacity(0.55)]
                                : [.white.opacity(0.18), .white.opacity(0.04)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: focused ? 2.8 * scale : 1.0
                    )
            )
            .shadow(color: .black.opacity(focused ? 0.72 : 0.34),
                    radius: focused ? 26 * scale : 10 * scale,
                    y: focused ? 16 * scale : 6 * scale)
            .scaleEffect(focused ? 1.07 : 1.0, anchor: .center)
            .zIndex(focused ? 2 : 0)

            VStack(alignment: .leading, spacing: 3 * scale) {
                Text(item.title)
                    .font(.system(size: 20 * scale, weight: focused ? .bold : .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if let sub = item.subtitle, !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 16 * scale))
                        .foregroundStyle(.white.opacity(focused ? 0.78 : 0.56))
                        .lineLimit(1)
                }
            }
            .frame(width: cardW, alignment: .leading)
            .offset(y: focused ? 8 * scale : 0)
        }
        .frame(width: cardW, alignment: .leading)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: focused)
    }
}

// MARK: - tvOS 2:3 Theatrical Poster Card

private struct TVHomePosterCard: View {
    @EnvironmentObject var model: AppModel
    let item: TVItem
    let focused: Bool
    let scale: CGFloat

    var body: some View {
        let cardW = 224 * scale
        let cardH = 336 * scale

        VStack(alignment: .leading, spacing: 11 * scale) {
            ArtworkImage(source: item.image ?? .remote(nil),
                         placeholderSymbol: "film",
                         blur: item.blur)
                .frame(width: cardW, height: cardH)
                .overlay(alignment: .bottom) {
                    if let p = item.progress, p > 0.01, p < 0.99 {
                        BottomProgress(progress: p)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if model.prefs.watchedIndicators, (item.watched || (item.unwatchedCount ?? 0) > 0) {
                        WatchBadge(watched: item.watched, unwatchedCount: item.unwatchedCount)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if item.isOffline {
                        OfflineBadge()
                    } else if focused, let topBadge = item.badges.first {
                        Text(topBadge)
                            .font(.system(size: 12 * scale, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8 * scale)
                            .padding(.vertical, 4 * scale)
                            .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 6 * scale, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6 * scale, style: .continuous).stroke(.white.opacity(0.24), lineWidth: 0.8))
                            .padding(10 * scale)
                            .transition(.opacity)
                    }
                }
                .grayscale(item.isOffline ? 1 : 0)
                .opacity(item.dimmed || item.isOffline ? 0.52 : 1)
                .clipShape(RoundedRectangle(cornerRadius: 16 * scale, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16 * scale, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: focused
                                    ? [.white.opacity(0.95), .white.opacity(0.55)]
                                    : [.white.opacity(0.16), .white.opacity(0.04)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: focused ? 2.8 * scale : 1.0
                        )
                )
                .shadow(color: .black.opacity(focused ? 0.72 : 0.34),
                        radius: focused ? 26 * scale : 10 * scale,
                        y: focused ? 16 * scale : 6 * scale)
                .scaleEffect(focused ? 1.07 : 1.0, anchor: .center)
                .zIndex(focused ? 2 : 0)

            VStack(alignment: .leading, spacing: 3 * scale) {
                Text(item.title)
                    .font(.system(size: 19 * scale, weight: focused ? .bold : .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 26 * scale, maxHeight: 26 * scale, alignment: .leading)
                Group {
                    if let secondary = item.distinctOriginalTitle ?? (item.subtitle?.isEmpty == false ? item.subtitle : nil) {
                        Text(secondary)
                            .font(.system(size: 15 * scale))
                            .foregroundStyle(.white.opacity(focused ? 0.74 : 0.54))
                            .lineLimit(1)
                    } else {
                        Color.clear
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 20 * scale, maxHeight: 20 * scale, alignment: .leading)
            }
            .frame(width: cardW, alignment: .leading)
            .opacity(focused ? 1.0 : 0.78)
            .offset(y: focused ? 9 * scale : 0)
        }
        .frame(width: cardW, alignment: .leading)
        .animation(.spring(response: 0.24, dampingFraction: 0.82), value: focused)
    }
}
