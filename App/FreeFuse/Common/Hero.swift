import AppKit
import SwiftUI

// Infuse "PrePlayback" layout, rebuilt from observation of Infuse 8 on macOS:
// a full-bleed backdrop that dissolves into the page colour, a left column with the big title,
// a progress-filled Play/Resume capsule and a row of round action buttons, and a right column
// with the heading (episode code + title), a facts line with outlined badges, a two-line overview
// with "更多", and a ratings row.

struct HeroRating: Hashable {
    let source: String   // "tmdb", "tvmaze", "imdb", "douban", "rottentomatoes", "metacritic", "评分"…
    let value: String
    var url: URL? = nil
}

struct PrePlayHero<PlayAccessory: View, Buttons: View>: View {
    /// Landscape artwork only. nil → Infuse-style empty backdrop (never a stretched portrait poster).
    let backdrop: ArtworkSource?
    /// Optional poster used as a heavily blurred colour wash when there is no backdrop.
    var wash: ArtworkSource? = nil
    /// Transparent title logo; the text title is drawn when it is missing or fails to load.
    var logo: URL? = nil
    let title: String
    var heading: String? = nil
    var facts: [String] = []
    var badges: [String] = []
    var loadingBadges = false
    var overview: String? = nil
    var ratings: [HeroRating] = []
    var playTitle: String = "播放"
    var playDetail: String? = nil
    var progress: Double? = nil
    var playDisabled = false
    var spoiler = false
    var restart: (() -> Void)? = nil
    let play: () -> Void
    @ViewBuilder var playAccessory: PlayAccessory
    @ViewBuilder var buttons: Buttons

    @State private var showFullOverview = false
    @State private var heroWidth: CGFloat = 1100

    init(backdrop: ArtworkSource?,
         wash: ArtworkSource? = nil,
         logo: URL? = nil,
         title: String,
         heading: String? = nil,
         facts: [String] = [],
         badges: [String] = [],
         loadingBadges: Bool = false,
         overview: String? = nil,
         ratings: [HeroRating] = [],
         playTitle: String = "播放",
         playDetail: String? = nil,
         progress: Double? = nil,
         playDisabled: Bool = false,
         spoiler: Bool = false,
         restart: (() -> Void)? = nil,
         play: @escaping () -> Void,
         @ViewBuilder playAccessory: () -> PlayAccessory,
         @ViewBuilder buttons: () -> Buttons) {
        self.backdrop = backdrop
        self.wash = wash
        self.logo = logo
        self.title = title
        self.heading = heading
        self.facts = facts
        self.badges = badges
        self.loadingBadges = loadingBadges
        self.overview = overview
        self.ratings = ratings
        self.playTitle = playTitle
        self.playDetail = playDetail
        self.progress = progress
        self.playDisabled = playDisabled
        self.spoiler = spoiler
        self.restart = restart
        self.play = play
        self.playAccessory = playAccessory()
        self.buttons = buttons()
    }

    init(backdrop: ArtworkSource?,
         wash: ArtworkSource? = nil,
         logo: URL? = nil,
         title: String,
         heading: String? = nil,
         facts: [String] = [],
         badges: [String] = [],
         loadingBadges: Bool = false,
         overview: String? = nil,
         ratings: [HeroRating] = [],
         playTitle: String = "播放",
         playDetail: String? = nil,
         progress: Double? = nil,
         playDisabled: Bool = false,
         spoiler: Bool = false,
         restart: (() -> Void)? = nil,
         play: @escaping () -> Void,
         @ViewBuilder buttons: () -> Buttons) where PlayAccessory == EmptyView {
        self.init(backdrop: backdrop, wash: wash, logo: logo, title: title, heading: heading,
                  facts: facts, badges: badges, loadingBadges: loadingBadges, overview: overview,
                  ratings: ratings, playTitle: playTitle, playDetail: playDetail, progress: progress,
                  playDisabled: playDisabled, spoiler: spoiler, restart: restart, play: play,
                  playAccessory: { EmptyView() }, buttons: buttons)
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let backdrop {
                    HeroBackdrop(source: backdrop)
                } else {
                    EmptyBackdrop(wash: wash)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(HeroFade())
            HStack(alignment: .bottom, spacing: 32) {
                VStack(alignment: .center, spacing: 14) {
                    HeroTitle(title: title, logo: logo)
                    HStack(spacing: 10) {
                        PlayCapsule(title: playTitle, detail: playDetail, progress: progress, disabled: playDisabled, restart: restart, action: play)
                        playAccessory
                    }
                    .frame(width: 260)
                    HStack(spacing: 8) { buttons }
                }
                .frame(width: 260)

                VStack(alignment: .leading, spacing: 9) {
                    if let heading, !heading.isEmpty {
                        Text(heading).font(.system(size: 22, weight: .bold)).lineLimit(1)
                    }
                    if !facts.isEmpty || !badges.isEmpty || loadingBadges {
                        HStack(spacing: 14) {
                            ForEach(facts, id: \.self) { Text($0) }
                            ForEach(badges, id: \.self) {
                                TechBadge(text: $0)
                                    .transition(.opacity)
                            }
                            if loadingBadges {
                                SubtleBadgePlaceholder()
                                    .transition(.opacity)
                            }
                        }
                        .animation(.easeInOut(duration: 0.22), value: loadingBadges)
                        .font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let overview, !overview.isEmpty {
                        OverviewText(text: spoiler ? "简介已隐藏（防剧透）" : overview, expanded: $showFullOverview)
                            .foregroundStyle(spoiler ? .tertiary : .primary)
                    }
                    if !ratings.isEmpty {
                        HStack(spacing: 18) { ForEach(ratings, id: \.self) { RatingChip(rating: $0) } }.padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 6)
            }
            .padding(.horizontal, 32).padding(.bottom, 25)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { heroWidth = $0 }
        .containerRelativeFrame(.vertical) { h, _ in min(max(heroWidth * 9 / 16, 420), max(420, h * 0.88)) }
        .clipped()
    }
}

/// 16:9 top-aligned hero backdrop with progressive bottom blur matching Infuse's PrePlayback header.
struct HeroBackdrop: View {
    let source: ArtworkSource

    var body: some View {
        GeometryReader { g in
            let imgH = max(g.size.width * 9 / 16, g.size.height)
            let fadeStart = max(0, 1 - 310 / max(g.size.height, 1))
            ZStack(alignment: .top) {
                ArtworkImage(source: source, placeholderSymbol: "film", blur: false, alignment: .top)
                    .frame(width: g.size.width, height: imgH)
                ArtworkImage(source: source, placeholderSymbol: "film", blur: false, alignment: .top)
                    .frame(width: g.size.width, height: imgH)
                    .blur(radius: 28, opaque: true)
                    .frame(width: g.size.width, height: g.size.height, alignment: .top)
                    .clipped()
                    .mask(
                        LinearGradient(
                            stops: [.init(color: .clear, location: fadeStart), .init(color: .black, location: 1)],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
            }
            .frame(width: g.size.width, height: g.size.height, alignment: .top)
            .clipped()
        }
    }
}

/// No landscape art: a soft dark field tinted by a pre-blurred low-res poster, like Infuse's empty hero.
struct EmptyBackdrop: View {
    var wash: ArtworkSource?
    @State private var image: NSImage?
    @State private var shownKey: String?

    var body: some View {
        // Keep the previous blurred wash visible while the next one loads so transitions never flash grey.
        let validWash = wash?.hasContent == true ? wash : nil
        let cached = validWash.flatMap { ArtworkLoader.shared.cachedAmbient($0, maxPixel: 256, blurRadius: 12, saturation: 1.2) }
        let displayImage = (validWash != nil ? (cached ?? image) : nil)
        let displayKey = cached != nil ? validWash?.key : shownKey
        ZStack {
            LinearGradient(colors: [Color(white: 0.16), Color(white: 0.30)], startPoint: .top, endPoint: .bottom)
            if let displayImage {
                Color.clear
                    .overlay {
                        Image(nsImage: displayImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                    .id(displayKey ?? "wash")
                    .clipped()
                    .opacity(0.45)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .clipped()
        .animation(.easeInOut(duration: 0.3), value: displayKey)
        .task(id: validWash?.key) {
            guard let wash = validWash else { image = nil; shownKey = nil; return }
            let targetKey = wash.key
            if let hit = ArtworkLoader.shared.cachedAmbient(wash, maxPixel: 256, blurRadius: 12, saturation: 1.2) {
                image = hit
                shownKey = targetKey
                return
            }
            let loaded = await ArtworkLoader.shared.ambientImage(for: wash,
                                                                 maxPixel: 256,
                                                                 blurRadius: 12,
                                                                 saturation: 1.2,
                                                                 allowBackendFallback: true)
            guard !Task.isCancelled else { return }
            if let loaded {
                image = loaded
                shownKey = targetKey
            } else {
                image = nil
                shownKey = nil
            }
        }
    }
}

/// Title logo (fit, bottom-aligned) with the big text title as the fallback.
struct HeroTitle: View {
    let title: String
    let logo: URL?
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 250, maxHeight: 100)
                    .shadow(color: .black.opacity(0.45), radius: 10, y: 2)
                    .accessibilityLabel(title)
            } else {
                Text(title)
                    .font(.system(size: 28, weight: .bold))
                    .tracking(-0.3)
                    .foregroundStyle(.white)
                    .lineLimit(2).minimumScaleFactor(0.6)
                    .shadow(color: .black.opacity(0.55), radius: 12, y: 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: logo) {
            guard let logo else { image = nil; return }
            image = await ArtworkLoader.shared.image(for: .remote(logo))
        }
    }
}

/// Backdrop dissolve: fixed 310pt bottom blend into window background plus legibility scrims.
struct HeroFade: View {
    var body: some View {
        let bg = Color(nsColor: .windowBackgroundColor)
        ZStack {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: bg.opacity(0.55), location: 0.55),
                    .init(color: bg, location: 1.0),
                ], startPoint: .top, endPoint: .bottom)
                .frame(height: 310)
            }
            // Keeps the white title and logo readable on bright artwork and in light mode.
            LinearGradient(stops: [
                .init(color: .black.opacity(0.52), location: 0.0),
                .init(color: .black.opacity(0.24), location: 0.45),
                .init(color: .clear, location: 0.85),
            ], startPoint: .bottomLeading, endPoint: .topTrailing)
            // Keeps toolbar controls legible over bright artwork when the hero extends behind the transparent toolbar.
            LinearGradient(stops: [
                .init(color: .black.opacity(0.28), location: 0),
                .init(color: .clear, location: 0.18),
            ], startPoint: .top, endPoint: .bottom)
        }
    }
}

/// Two-line overview; "更多" appears only when the text is actually truncated.
struct OverviewText: View {
    let text: String
    @Binding var expanded: Bool
    var lines = 2
    @State private var fullHeight: CGFloat = 0
    @State private var shownHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            styled(text).lineLimit(expanded ? nil : lines)
                .fixedSize(horizontal: false, vertical: true)
                .background(GeometryReader { g in Color.clear.onAppear { shownHeight = g.size.height }.onChange(of: g.size.height) { _, h in shownHeight = h } })
                .overlay(alignment: .topLeading) {
                    styled(text).fixedSize(horizontal: false, vertical: true).hidden()
                        .background(GeometryReader { g in Color.clear.onAppear { fullHeight = g.size.height }.onChange(of: g.size.height) { _, h in fullHeight = h } })
                }
            if expanded || fullHeight > shownHeight + 1 {
                Button(expanded ? "收起" : "更多") { withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() } }
                    .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            }
        }
    }

    private func styled(_ t: String) -> Text { Text(t).font(.system(size: 14)) }
}

/// Infuse's wide Play / Resume capsule: a light track filled up to the resume point.
struct PlayCapsule: View {
    let title: String
    var detail: String? = nil
    var progress: Double?
    var disabled = false
    var restart: (() -> Void)? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            ZStack {
                // Remaining part: translucent grey; watched part: white (Infuse "Resume 00:00:37").
                Capsule().fill(Color(white: 0.78).opacity(0.75))
                GeometryReader { g in
                    Rectangle().fill(.white)
                        .frame(width: g.size.width * CGFloat(progress.map { min(1, max(0.06, $0)) } ?? 1))
                }
                .clipShape(Capsule())
                HStack(spacing: 6) {
                    if detail == nil && !disabled { Image(systemName: "play.fill").font(.system(size: 14, weight: .bold)) }
                    Text(title).font(.system(size: 16, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.75)
                    if let detail { Text(detail).font(.system(size: 16, weight: .regular).monospacedDigit()).lineLimit(1) }
                }
                .padding(.horizontal, 14)
                .foregroundStyle(.black)
                Capsule().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5)
            }
            .frame(height: 44)
            .background(.ultraThinMaterial, in: Capsule())
            .opacity(disabled ? 0.65 : 1)
            .shadow(color: .black.opacity(hover && !disabled ? 0.22 : 0.12), radius: hover && !disabled ? 10 : 5, y: 2)
            .scaleEffect(hover && !disabled ? 1.015 : 1)
            .animation(.easeOut(duration: 0.15), value: hover)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .keyboardShortcut(.defaultAction)
        .contextMenu {
            Button(detail == nil ? "播放" : "继续播放", action: action)
            if let restart { Button("从头播放", action: restart) }
        }
    }
}

/// Round grey action button (watched / favourite / trailer / versions…).
struct CircleButton: View {
    let symbol: String
    let help: String
    var active = false
    var enabled = true
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(active ? Theme.accent : Color.black.opacity(0.82))
                .frame(width: 44, height: 44)
                .background(GlassCircle(hover: hover && enabled))
                .contentShape(Circle())
        }
        .buttonStyle(.plain).help(help)
        .disabled(!enabled).opacity(enabled ? 1 : 0.45)
        .onHover { hover = $0 }
    }
}

/// Infuse's light frosted round button: translucent white fill, hairline rim, soft drop shadow.
struct GlassCircle: View {
    var hover = false
    var body: some View {
        ZStack {
            Circle().fill(.ultraThinMaterial)
            Circle().fill(Color.white.opacity(hover ? 0.62 : 0.5))
            Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.9), .black.opacity(0.12)], startPoint: .top, endPoint: .bottom), lineWidth: 0.8)
        }
        .environment(\.colorScheme, .light)
        .shadow(color: .black.opacity(hover ? 0.22 : 0.12), radius: hover ? 8 : 4, y: 2)
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

/// Same look as CircleButton but opens a menu.
struct CircleMenu<Content: View>: View {
    let symbol: String
    let help: String
    var active = false
    @ViewBuilder var content: Content
    @State private var hover = false
    var body: some View {
        Menu { content } label: {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold))
                .foregroundStyle(active ? Theme.accent : Color.black.opacity(0.82))
                .frame(width: 44, height: 44)
                .background(GlassCircle(hover: hover))
                .contentShape(Circle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .onHover { hover = $0 }
        .help(help)
    }
}

/// 44×44 frosted round dropdown sitting beside PlayCapsule (matches PlayCapsule's 44pt height).
struct PlayAccessoryCircleMenu<Content: View>: View {
    let symbol: String
    let help: String
    var active = false
    @ViewBuilder var content: Content
    @State private var hover = false

    var body: some View {
        Menu { content } label: {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(active ? Theme.accent : Color.black.opacity(0.85))
                .frame(width: 44, height: 44)
                .background(GlassCircle(hover: hover))
                .overlay(
                    Circle().strokeBorder(active ? Theme.accent.opacity(0.75) : Color.clear, lineWidth: 1.5)
                )
                .scaleEffect(hover ? 1.03 : 1)
                .animation(.easeOut(duration: 0.14), value: hover)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hover = $0 }
        .help(help)
    }
}

/// One rating: a drawn source mark (no third-party artwork is bundled) + the score. Click opens the source page.
struct RatingChip: View {
    let rating: HeroRating
    var body: some View {
        let chip = HStack(spacing: 6) {
            RatingMark(source: rating.source)
            Text(rating.value).font(.system(size: 15, weight: .medium)).monospacedDigit()
        }
        if let url = rating.url {
            Button { NSWorkspace.shared.open(url) } label: { chip }.buttonStyle(.plain).help("在浏览器中打开")
        } else { chip }
    }
}

struct RatingMark: View {
    let source: String
    var body: some View {
        switch source.lowercased() {
        case "tmdb":
            VStack(spacing: -2) {
                Text("THE").font(.system(size: 7, weight: .heavy))
                Text("MOVIE").font(.system(size: 7, weight: .heavy))
                Text("DB").font(.system(size: 7, weight: .heavy))
                    .padding(.horizontal, 4).background(LinearGradient(colors: [Color(red: 0.56, green: 0.81, blue: 0.64), Color(red: 0.01, green: 0.71, blue: 0.89)], startPoint: .leading, endPoint: .trailing), in: Capsule())
                    .foregroundStyle(.white)
            }
            .foregroundStyle(LinearGradient(colors: [Color(red: 0.56, green: 0.81, blue: 0.64), Color(red: 0.01, green: 0.71, blue: 0.89)], startPoint: .leading, endPoint: .trailing))
        case "imdb":
            tag("IMDb", fg: .black, bg: Color(red: 0.96, green: 0.77, blue: 0.09), font: .system(size: 10.5, weight: .black))
        case "douban":
            tag("豆瓣", fg: .white, bg: Color(red: 0.0, green: 0.71, blue: 0.27), font: .system(size: 10, weight: .bold))
        case "rottentomatoes":
            Text("🍅").font(.system(size: 14))
        case "metacritic":
            tag("MC", fg: .white, bg: Color(red: 0.2, green: 0.2, blue: 0.2), font: .system(size: 9.5, weight: .black))
        case "personal":
            Image(systemName: "person.crop.circle.fill").font(.system(size: 13)).foregroundStyle(Theme.accent).help("我的评分（5 星制）")
        case "tvmaze":
            tag("TVMAZE", fg: .white, bg: Color(red: 0.24, green: 0.58, blue: 0.55), font: .system(size: 8.5, weight: .black))
        default:
            Image(systemName: "star.fill").font(.system(size: 12)).foregroundStyle(Theme.accent)
        }
    }
    private func tag(_ t: String, fg: Color, bg: Color, font: Font) -> some View {
        Text(t).font(font).tracking(0.2).foregroundStyle(fg)
            .padding(.horizontal, 4).padding(.vertical, 2)
            .background(bg, in: RoundedRectangle(cornerRadius: 3))
    }
}

/// Infuse / Apple TV section title ("最近添加的电影 ›" + optional refresh + "查看全部").
struct SectionHeader: View {
    let title: String
    var trailing: String? = nil
    var action: (() -> Void)? = nil
    var onRefresh: (() -> Void)? = nil
    @State private var hoverTitle = false
    @State private var hoverRefresh = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            if let action {
                Button(action: action) {
                    HStack(spacing: 5) {
                        Text(title).font(.system(size: 19, weight: .bold))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(hoverTitle ? Theme.accent : .secondary)
                            .offset(x: hoverTitle ? 2 : 0)
                            .animation(.easeOut(duration: 0.14), value: hoverTitle)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoverTitle = $0 }
            } else {
                Text(title).font(.system(size: 19, weight: .bold))
            }
            Spacer()
            if let onRefresh {
                Button(action: onRefresh) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise").font(.system(size: 11.5, weight: .semibold))
                        Text("换一批").font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(hoverRefresh ? Theme.accent : .secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hoverRefresh = $0 }
                .help("重新随机抽取一批精选影片")
            }
            if let action {
                Button(trailing ?? "查看全部", action: action).buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
            }
        }
    }
}

/// Pill-shaped segmented selector (Infuse season picker / All·Synced switch).
struct PillPicker<T: Hashable>: View {
    let options: [(T, String)]
    @Binding var selection: T?
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(options, id: \.0) { value, label in
                    let on = selection == value
                    Button { withAnimation(.easeOut(duration: 0.15)) { selection = value } } label: {
                        Text(label).font(.system(size: 13, weight: on ? .semibold : .regular))
                            .padding(.horizontal, 14).padding(.vertical, 5)
                            .background { if on { Capsule().fill(Color(nsColor: .controlBackgroundColor)).shadow(color: .black.opacity(0.12), radius: 2, y: 1) } }
                            .foregroundStyle(on ? .primary : .secondary)
                            .contentShape(Capsule())
                    }.buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(Color.primary.opacity(0.07), in: Capsule())
        }
    }
}

/// Episode tile for the season shelf: still with progress, "1. Title", runtime, short synopsis, and optional source footer.
struct EpisodeCard<Footer: View>: View {
    let still: ArtworkSource
    var fallbacks: [ArtworkSource] = []
    let number: Int?
    let title: String
    var placeholderTitle: String? = nil
    var meta: String? = nil
    var overview: String? = nil
    var progress: Double? = nil
    var watched = false
    var available = true
    /// Present, but its only copies are on offline sources.
    var offline = false
    /// Missing in the currently focused single source (still available in other sources).
    var missingInSource = false
    var spoiler = false
    var isNext = false
    var width: CGFloat = 300
    /// Tapping the episode card opens the episode detail page; playback starts from there (or context menu).
    var onOpen: (() -> Void)? = nil
    @ViewBuilder var footer: () -> Footer
    @EnvironmentObject var model: AppModel
    @State private var hover = false

    init(still: ArtworkSource, fallbacks: [ArtworkSource] = [], number: Int?, title: String,
         placeholderTitle: String? = nil, meta: String? = nil, overview: String? = nil,
         progress: Double? = nil, watched: Bool = false, available: Bool = true,
         offline: Bool = false, missingInSource: Bool = false, spoiler: Bool = false,
         isNext: Bool = false, width: CGFloat = 300,
         onOpen: (() -> Void)? = nil,
         @ViewBuilder footer: @escaping () -> Footer) {
        self.still = still; self.fallbacks = fallbacks; self.number = number; self.title = title
        self.placeholderTitle = placeholderTitle; self.meta = meta; self.overview = overview
        self.progress = progress; self.watched = watched; self.available = available
        self.offline = offline; self.missingInSource = missingInSource; self.spoiler = spoiler
        self.isNext = isNext; self.width = width; self.onOpen = onOpen
        self.footer = footer
    }

    var body: some View {
        let dimmed = !available || offline || missingInSource
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                ArtworkImage(source: still, fallbacks: fallbacks, placeholderSymbol: "play.rectangle",
                             placeholderTitle: placeholderTitle ?? title, blur: spoiler, isOffline: dimmed)
                    .frame(width: width, height: width * 9 / 16)
                    .overlay(alignment: .bottom) { if let p = progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) } }
                    .overlay(alignment: .topTrailing) { if model.prefs.watchedIndicators && watched { WatchBadge(watched: true) } }
                    .offlineStyle(dimmed, badgeText: badgeText, badgeSymbol: badgeSymbol)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.accent, lineWidth: isNext && playable ? 2.5 : 0))
                    .shadow(color: .black.opacity(hover ? 0.25 : 0.1), radius: hover ? 10 : 4, y: 2)
                    .scaleEffect(hover ? 1.02 : 1).animation(.easeOut(duration: 0.15), value: hover)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text([number.map { "\($0)." }, title].compactMap { $0 }.joined(separator: " "))
                            .font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if !available { Text("不可用").font(.system(size: 10, weight: .semibold)).foregroundStyle(.red) }
                        else if missingInSource { Text("此源无").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary) }
                        else if offline { Text("离线").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary) }
                    }
                    if let meta, !meta.isEmpty { Text(meta).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1) }
                    if let overview, !overview.isEmpty {
                        Text(spoiler ? "简介已隐藏（防剧透）" : overview).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(width: width, alignment: .leading)
                .opacity(hover && onOpen != nil ? 0.82 : 1)
            }
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .onTapGesture { onOpen?() }
            footer()
        }
        .frame(width: width, alignment: .leading)
    }

    private var playable: Bool { available && !offline && !missingInSource }
    private var badgeText: String {
        if !available { "不可用" }
        else if missingInSource { "此源无" }
        else { "离线" }
    }
    private var badgeSymbol: String {
        if !available { "exclamationmark.triangle" }
        else if missingInSource { "tray" }
        else { "wifi.slash" }
    }
}

extension EpisodeCard where Footer == EmptyView {
    init(still: ArtworkSource, fallbacks: [ArtworkSource] = [], number: Int?, title: String,
         placeholderTitle: String? = nil, meta: String? = nil, overview: String? = nil,
         progress: Double? = nil, watched: Bool = false, available: Bool = true,
         offline: Bool = false, missingInSource: Bool = false, spoiler: Bool = false,
         isNext: Bool = false, width: CGFloat = 300,
         onOpen: (() -> Void)? = nil) {
        self.init(still: still, fallbacks: fallbacks, number: number, title: title,
                  placeholderTitle: placeholderTitle, meta: meta, overview: overview,
                  progress: progress, watched: watched, available: available,
                  offline: offline, missingInSource: missingInSource, spoiler: spoiler,
                  isNext: isNext, width: width, onOpen: onOpen) { EmptyView() }
    }
}

/// Full-width orange bar flush with the bottom edge of a card (Infuse continue-watching style).
struct BottomProgress: View {
    let progress: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Rectangle().fill(.black.opacity(0.35))
                Rectangle().fill(Theme.accent).frame(width: g.size.width * min(1, max(0.02, progress)))
            }
        }.frame(height: 5)
    }
}

/// Cast tile: rounded-square headshot, name, role (two lines max each).
struct CastTile: View {
    let name: String
    let role: String?
    let imageURL: URL?
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ArtworkImage(source: .remote(imageURL), placeholderSymbol: "person.fill")
                .frame(width: 66, height: 66)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(name).font(.system(size: 11.5, weight: .semibold)).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if let role, !role.isEmpty { Text(role).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(2) }
        }.frame(width: 72, alignment: .topLeading)
    }
}

extension View {
    /// Infuse PrePlayback：背景图铺到透明工具栏后面，不显示标题文字。
    func heroPageChrome() -> some View {
        self.ignoresSafeArea(.container, edges: .top)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .toolbar(removing: .title)
    }
}
