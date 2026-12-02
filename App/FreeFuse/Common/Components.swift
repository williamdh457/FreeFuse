import AppKit
import MediaLibrary
import MediaSources
import SwiftUI

enum Theme {
    /// Infuse orange.
    static let accent = Color(red: 0.97, green: 0.53, blue: 0.18)
    static let posterWidth: CGFloat = 168
    static let landscapeWidth: CGFloat = 292
    static let pagePadding: CGFloat = 32
}

/// Picks one crisp specification label (DV / HDR10+ / HDR / 4K) for poster micro-badges.
func primarySpecBadge(resolution: ResolutionClass, hdrType: HDRType) -> String? {
    switch hdrType {
    case .dolbyVision: return "DV"
    case .hdr10Plus: return "HDR10+"
    case .hdr10: return "HDR"
    case .hlg: return "HLG"
    case .sdr:
        return resolution == .uhd4K ? "4K" : nil
    }
}

/// Compact frosted pill badge for poster corners (rating / 4K / DV).
struct PosterMicroBadge: View {
    let text: String
    var symbol: String? = nil
    var tint: Color = .white

    var body: some View {
        HStack(spacing: 3) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(tint)
            }
            Text(text)
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white.opacity(0.95))
        }
        .padding(.horizontal, 6.5)
        .padding(.vertical, 3)
        .background {
            Capsule().fill(.ultraThinMaterial)
            Capsule().fill(Color.black.opacity(0.42))
        }
        .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.24), radius: 3, y: 1)
    }
}

/// 1px adaptive rim + layered shadow so dark posters never melt into dark window backgrounds.
private struct PosterSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let hover: Bool
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        content
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [.white.opacity(hover ? 0.30 : 0.15), .white.opacity(hover ? 0.12 : 0.04)]
                            : [.black.opacity(hover ? 0.15 : 0.09), .black.opacity(hover ? 0.08 : 0.04)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: hover ? 1.0 : 0.75
                )
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(hover ? (scheme == .dark ? 0.50 : 0.24) : (scheme == .dark ? 0.30 : 0.12)),
                    radius: hover ? 16 : 7,
                    y: hover ? 8 : 3)
            .shadow(color: .black.opacity(hover ? 0.18 : 0.08), radius: 2, y: 1)
    }
}

/// Frosted circular quick-play control shown on hover over posters and landscape cards.
struct CardQuickPlayButton: View {
    var size: CGFloat = 34
    var iconSize: CGFloat = 13
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Image(systemName: "play.fill")
            .font(.system(size: iconSize, weight: .bold))
            .foregroundStyle(Color.black.opacity(0.86))
            .offset(x: 1)
            .frame(width: size, height: size)
            .background(GlassCircle(hover: hover))
            .scaleEffect(hover ? 1.08 : 1)
            .animation(.easeOut(duration: 0.14), value: hover)
            .contentShape(Circle())
            .onHover { hover = $0 }
            .highPriorityGesture(TapGesture().onEnded(action))
            .help("立即播放")
    }
}

func formatTime(_ t: Double) -> String {
    guard t.isFinite, t >= 0 else { return "--:--" }
    let s = Int(t.rounded(.down)); let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

func formatRuntime(minutes: Int?) -> String? {
    guard let m = minutes, m > 0 else { return nil }
    return m >= 60 ? "\(m / 60) 小时 \(m % 60) 分钟" : "\(m) 分钟"
}

/// Compact total duration for playlist cards and headers ("6 小时 12 分", "45 分钟").
func formatTotalDuration(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds > 0 else { return "0 分钟" }
    let minutes = max(1, Int((seconds / 60).rounded()))
    if minutes >= 60 {
        let remainder = minutes % 60
        return remainder > 0 ? "\(minutes / 60) 小时 \(remainder) 分" : "\(minutes / 60) 小时"
    }
    return "\(minutes) 分钟"
}

func formatBytes(_ b: Int64?) -> String {
    guard let b else { return "" }
    return ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
}

/// Thin progress bar under a poster / still (Infuse orange).
struct ProgressStrip: View {
    let progress: Double
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.black.opacity(0.45))
                Capsule().fill(Theme.accent).frame(width: max(4, g.size.width * min(1, max(0, progress))))
            }
        }.frame(height: 4)
    }
}

/// Watched check / unwatched-count corner badge.
struct WatchBadge: View {
    var watched: Bool
    var unwatchedCount: Int? = nil
    var body: some View {
        if watched {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 18)).symbolRenderingMode(.palette)
                .foregroundStyle(.white, Theme.accent).shadow(radius: 2).padding(6)
        } else if let n = unwatchedCount, n > 0 {
            Text("\(n)").font(.system(size: 11, weight: .bold)).foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.accent, in: Capsule()).padding(6)
        }
    }
}

struct TechBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 10, weight: .semibold)).padding(.horizontal, 5).padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary, lineWidth: 1)).foregroundStyle(.secondary)
    }
}

/// Low-key pulsing placeholder matching `TechBadge` geometry while deferred media specs load on demand.
struct SubtleBadgePlaceholder: View {
    var widths: [CGFloat] = [28, 42, 32]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(widths.enumerated()), id: \.offset) { _, width in
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.primary.opacity(0.08))
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary.opacity(0.26), lineWidth: 0.8))
                    .frame(width: width, height: 17)
            }
        }
        .opacity(reduceMotion ? 0.55 : (pulse ? 0.82 : 0.36))
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.25).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
        .onDisappear { pulse = false }
        .onChange(of: reduceMotion) { _, reduced in
            if reduced {
                pulse = false
            } else {
                withAnimation(.easeInOut(duration: 1.25).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
        }
        .accessibilityLabel("正在加载媒体参数")
    }
}

/// Quiet skeleton bar used inside `TechInfo` while deferred technical details are fetched.
struct SubtleSpecBar: View {
    let width: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        Capsule()
            .fill(Color.primary.opacity(0.09))
            .frame(width: width, height: 11)
            .opacity(reduceMotion ? 0.55 : (pulse ? 0.82 : 0.38))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.25).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
            .onDisappear { pulse = false }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced {
                    pulse = false
                } else {
                    withAnimation(.easeInOut(duration: 1.25).repeatForever(autoreverses: true)) {
                        pulse = true
                    }
                }
            }
    }
}

/// Frosted dark badge for items whose copies are offline or missing in the selected source.
struct OfflineBadge: View {
    var text: String = "离线"
    var symbol: String = "wifi.slash"
    var reason: String? = nil
    var body: some View {
        Label(text, systemImage: symbol).labelStyle(.titleAndIcon)
            .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white.opacity(0.95))
            .padding(.horizontal, 8).padding(.vertical, 3.5)
            .background {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(.black.opacity(0.45))
            }
            .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
            .padding(8)
            .help(reason ?? "")
    }
}

extension View {
    /// Low-saturation darkened look for offline / unavailable artwork (never washes out to pale white in Light Mode).
    func offlineStyle(_ offline: Bool, badgeText: String = "离线", badgeSymbol: String = "wifi.slash", reason: String? = nil) -> some View {
        self.saturation(offline ? 0.25 : 1)
            .overlay {
                if offline {
                    Color.black.opacity(0.28).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if offline { OfflineBadge(text: badgeText, symbol: badgeSymbol, reason: reason) }
            }
    }
}

/// Stably places online items before offline items while preserving relative order inside each group.
func onlineFirst<T>(_ items: [T], isOffline: (T) -> Bool) -> [T] {
    var online: [T] = []
    var offline: [T] = []
    online.reserveCapacity(items.count)
    for item in items {
        if isOffline(item) { offline.append(item) } else { online.append(item) }
    }
    return online + offline
}

/// 2:3 poster card used across grids and shelves.
struct PosterCard: View {
    let source: ArtworkSource
    var fallbacks: [ArtworkSource] = []
    let title: String
    var subtitle: String? = nil
    var watched = false
    var unwatchedCount: Int? = nil
    var progress: Double? = nil
    var rating: Double? = nil
    var specBadge: String? = nil
    var offline = false
    var width: CGFloat? = nil
    var onQuickPlay: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel
    @State private var hover = false

    private var resolvedWidth: CGFloat { width ?? model.prefs.posterSize.width }
    private var showBadges: Bool {
        guard !offline else { return false }
        switch model.prefs.posterBadges {
        case .off: return false
        case .onHover: return hover
        case .always: return true
        }
    }
    private var hasProgress: Bool {
        if let p = progress, p > 0.01, p < 0.99 { return true }
        return false
    }

    var body: some View {
        let w = resolvedWidth
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ArtworkImage(source: source, fallbacks: fallbacks, placeholderTitle: title, isOffline: offline)
                    .frame(width: w, height: w * 1.5)
                    .overlay(alignment: .bottom) {
                        if hasProgress || showBadges || (hover && !offline && model.prefs.showPosterQuickPlay && onQuickPlay != nil) {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.55),
                                    .init(color: .black.opacity(0.45), location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                            .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        if showBadges, let specBadge, !specBadge.isEmpty {
                            PosterMicroBadge(text: specBadge)
                                .padding(8)
                                .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if showBadges, let rating, rating > 0 {
                            PosterMicroBadge(text: String(format: "%.1f", rating), symbol: "star.fill", tint: Color(red: 1.0, green: 0.80, blue: 0.22))
                                .padding(.leading, 8)
                                .padding(.bottom, hasProgress ? 12 : 8)
                                .transition(.opacity)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if hover, !offline, model.prefs.showPosterQuickPlay, let onQuickPlay {
                            CardQuickPlayButton(size: 34, iconSize: 13, action: onQuickPlay)
                                .padding(.trailing, 9)
                                .padding(.bottom, hasProgress ? 13 : 9)
                                .transition(.scale(scale: 0.85).combined(with: .opacity))
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let p = progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) }
                    }
                if model.prefs.watchedIndicators { WatchBadge(watched: watched, unwatchedCount: unwatchedCount) }
            }
            .offlineStyle(offline)
            .modifier(PosterSurfaceModifier(cornerRadius: 12, hover: hover))
            .scaleEffect(hover ? 1.03 : 1)
            .animation(.easeOut(duration: 0.16), value: hover)
            .padding(.bottom, 2)
            if model.prefs.showPosterTitles {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .frame(width: w, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }
}

/// 16:9 card for Continue Watching / episodes / featured picks / server video items.
struct LandscapeCard: View {
    let source: ArtworkSource
    var fallbacks: [ArtworkSource] = []
    let title: String
    var subtitle: String? = nil
    var progress: Double? = nil
    var blur = false
    var badge: String? = nil
    var rating: Double? = nil
    var specBadge: String? = nil
    var offline = false
    var width: CGFloat = Theme.landscapeWidth
    /// When set, the image and the text become separate targets (Infuse: image plays, title opens details).
    var onPlay: (() -> Void)? = nil
    var onInfo: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel
    @State private var hover = false
    @State private var hoverText = false

    private var showBadges: Bool {
        guard !offline else { return false }
        switch model.prefs.posterBadges {
        case .off: return false
        case .onHover: return hover
        case .always: return true
        }
    }
    private var hasProgress: Bool {
        if let p = progress, p > 0.01, p < 0.99 { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            image
                .modifier(TapIfSet(action: offline ? (onInfo ?? onPlay) : onPlay))
                .onHover { if onPlay != nil || onInfo == nil { hover = $0 } }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(hoverText && onInfo != nil ? 0.72 : 1)
            .onHover { hoverText = $0; if onPlay == nil && onInfo == nil { hover = $0 } }
            .modifier(TapIfSet(action: onInfo))
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var image: some View {
        ArtworkImage(source: source, fallbacks: fallbacks, placeholderSymbol: "play.rectangle",
                     placeholderTitle: title, blur: blur, isOffline: offline)
            .frame(width: width, height: width * 9 / 16)
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.45),
                        .init(color: .black.opacity(hover ? 0.48 : 0.30), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) { if let p = progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) } }
            .overlay(alignment: .topLeading) {
                if let badge, !offline {
                    Text(badge)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Theme.accent, in: Capsule())
                        .shadow(color: .black.opacity(0.28), radius: 4, y: 1)
                        .padding(10)
                }
            }
            .overlay(alignment: .topTrailing) {
                if showBadges, let specBadge, !specBadge.isEmpty {
                    PosterMicroBadge(text: specBadge)
                        .padding(10)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if showBadges, let rating, rating > 0 {
                    PosterMicroBadge(text: String(format: "%.1f", rating), symbol: "star.fill", tint: Color(red: 1.0, green: 0.80, blue: 0.22))
                        .padding(.leading, 10)
                        .padding(.bottom, hasProgress ? 13 : 10)
                        .transition(.opacity)
                }
            }
            .offlineStyle(offline)
            .overlay {
                if hover && !offline {
                    ZStack {
                        Color.black.opacity(0.14).allowsHitTesting(false)
                        Image(systemName: "play.fill")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(Color.black.opacity(0.86))
                            .offset(x: 1.5)
                            .frame(width: 48, height: 48)
                            .background(GlassCircle(hover: true))
                    }
                    .transition(.opacity)
                }
            }
            .modifier(PosterSurfaceModifier(cornerRadius: 14, hover: hover))
            .scaleEffect(hover ? 1.02 : 1)
            .animation(.easeOut(duration: 0.16), value: hover)
            .padding(.bottom, 2)
            .contentShape(Rectangle())
    }
}

/// Adds a tap action only when one is given, so an enclosing Button keeps working otherwise.
struct TapIfSet: ViewModifier {
    let action: (() -> Void)?
    func body(content: Content) -> some View {
        if let action { content.onTapGesture(perform: action) } else { content }
    }
}

/// Bridges the enclosing horizontal `NSScrollView` so desktop mouse users get smooth `<` / `>` paging arrows.
private final class ShelfScrollController: ObservableObject {
    @Published var canScrollLeft = false
    @Published var canScrollRight = false
    private weak var scrollView: NSScrollView?
    private var observers: [NSObjectProtocol] = []

    deinit { clearObservers() }

    func attach(_ sv: NSScrollView) {
        guard scrollView !== sv else { update(); return }
        clearObservers()
        scrollView = sv
        sv.contentView.postsBoundsChangedNotifications = true
        sv.postsFrameChangedNotifications = true
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: NSView.boundsDidChangeNotification, object: sv.contentView, queue: .main) { [weak self] _ in
                self?.update()
            },
            nc.addObserver(forName: NSView.frameDidChangeNotification, object: sv, queue: .main) { [weak self] _ in
                self?.update()
            }
        ]
        DispatchQueue.main.async { [weak self] in self?.update() }
    }

    func update() {
        guard let sv = scrollView, let doc = sv.documentView else {
            canScrollLeft = false; canScrollRight = false; return
        }
        let visible = sv.contentView.bounds
        let maxX = max(0, doc.bounds.width - visible.width)
        let left = visible.origin.x > 6
        let right = visible.origin.x < maxX - 6
        if canScrollLeft != left { canScrollLeft = left }
        if canScrollRight != right { canScrollRight = right }
    }

    func page(direction: CGFloat) {
        guard let sv = scrollView, let doc = sv.documentView else { return }
        let visible = sv.contentView.bounds
        let maxX = max(0, doc.bounds.width - visible.width)
        let step = max(240, visible.width * 0.78)
        let targetX = min(maxX, max(0, visible.origin.x + direction * step))
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            sv.contentView.animator().setBoundsOrigin(NSPoint(x: targetX, y: visible.origin.y))
        } completionHandler: { [weak self] in
            sv.reflectScrolledClipView(sv.contentView)
            Task { @MainActor in self?.update() }
        }
    }

    private func clearObservers() {
        for token in observers { NotificationCenter.default.removeObserver(token) }
        observers.removeAll()
    }
}

private struct ShelfScrollAccessor: NSViewRepresentable {
    let controller: ShelfScrollController

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async { attachIfFound(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { attachIfFound(from: nsView) }
    }

    private func attachIfFound(from view: NSView) {
        var cursor: NSView? = view.superview
        while let current = cursor {
            if let sv = current as? NSScrollView {
                controller.attach(sv)
                return
            }
            cursor = current.superview
        }
    }
}

/// Horizontal shelf with an Infuse / Apple TV section header and desktop `<` `>` paging buttons on hover.
struct Shelf<Content: View>: View {
    let title: String?
    var action: (() -> Void)? = nil
    var onRefresh: (() -> Void)? = nil
    /// Home uses Theme.pagePadding (32); detail pages line up with their 44pt content column.
    var horizontalPadding: CGFloat = Theme.pagePadding
    @ViewBuilder var content: Content
    @StateObject private var scroll = ShelfScrollController()
    @State private var hover = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                SectionHeader(title: title, action: action, onRefresh: onRefresh).padding(.horizontal, horizontalPadding)
            }
            ZStack {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 20) { content }
                        .padding(.horizontal, horizontalPadding)
                        .padding(.vertical, 10)
                        .background(ShelfScrollAccessor(controller: scroll))
                }
                if hover && scroll.canScrollLeft {
                    HStack {
                        shelfArrow(symbol: "chevron.left") { scroll.page(direction: -1) }
                            .padding(.leading, max(8, horizontalPadding - 18))
                        Spacer()
                    }
                    .transition(.opacity)
                }
                if hover && scroll.canScrollRight {
                    HStack {
                        Spacer()
                        shelfArrow(symbol: "chevron.right") { scroll.page(direction: 1) }
                            .padding(.trailing, max(8, horizontalPadding - 18))
                    }
                    .transition(.opacity)
                }
            }
            .onHover { isHovering in
                if isHovering { scroll.update() }
                withAnimation(.easeOut(duration: 0.16)) { hover = isHovering }
            }
        }
    }

    private func shelfArrow(symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(Color.black.opacity(0.84))
                .frame(width: 36, height: 36)
                .background(GlassCircle(hover: true))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }
}

/// Grid of posters (Infuse 海报墙), automatically respecting user's poster density preference.
struct PosterGrid<Item: Identifiable, Cell: View>: View {
    let items: [Item]
    var minWidth: CGFloat? = nil
    @ViewBuilder var cell: (Item) -> Cell
    @EnvironmentObject var model: AppModel

    var body: some View {
        let w = minWidth ?? model.prefs.posterSize.width
        let gap = model.prefs.posterSize.gridSpacing
        LazyVGrid(columns: [GridItem(.adaptive(minimum: w, maximum: w + 32), spacing: gap, alignment: .top)], alignment: .leading, spacing: gap + 6) {
            ForEach(items) { cell($0) }
        }
        .padding(.horizontal, Theme.pagePadding)
        .padding(.vertical, 22)
    }
}

struct EmptyState: View {
    let symbol: String
    let title: String
    var message: String? = nil
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 64, weight: .regular)).foregroundStyle(.secondary)
            Text(title).font(.system(size: 26, weight: .bold))
            if let message { Text(message).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420) }
        }.frame(maxWidth: .infinity, maxHeight: .infinity).padding(40)
    }
}

/// Rounded white group box like Infuse's settings cards.
struct CardGroup<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// Context menu for movies / series / episodes (Infuse 长按菜单)。
struct LibraryItemMenu: View {
    let ref: MediaItemRef
    let watched: Bool
    var isFavorite: Bool = false
    /// Playlist rows add their own queue-aware play actions and hide these.
    var showsPlayback: Bool = true
    var canManageFile: Bool = true
    var isOffline: Bool = false
    var fileID: Int64? = nil
    var onRemoveFromCollection: (() -> Void)? = nil
    var onRemoveFromContinueWatching: (() -> Void)? = nil
    var onMoveUp: (() -> Void)? = nil
    var onMoveDown: (() -> Void)? = nil
    @EnvironmentObject var model: AppModel

    private var hasManageableSource: Bool {
        model.sources.contains { s in
            !s.kind.isMediaServer && s.kind != .upnp && s.kind != .cloud && model.availability[s.id]?.isOffline != true
        }
    }

    var body: some View {
        if showsPlayback {
            if case .series(let seriesID) = ref {
                Button("播放") {
                    Task {
                        if let next = await model.nextEpisodeToPlay(seriesID: seriesID) {
                            let queue = await model.followingEpisodes(after: next.id)
                            model.play(.episode(next.id), queue: queue)
                        }
                    }
                }
                Button("从头播放") {
                    Task {
                        if let next = await model.nextEpisodeToPlay(seriesID: seriesID) {
                            let queue = await model.followingEpisodes(after: next.id)
                            model.play(.episode(next.id), startOverride: 0, queue: queue)
                        }
                    }
                }
                Divider()
            } else {
                Button("播放") {
                    if case .episode(let episodeID) = ref {
                        Task {
                            let queue = await model.followingEpisodes(after: episodeID)
                            model.play(ref, queue: queue)
                        }
                    } else {
                        model.play(ref)
                    }
                }
                Button("从头播放") {
                    if case .episode(let episodeID) = ref {
                        Task {
                            let queue = await model.followingEpisodes(after: episodeID)
                            model.play(ref, startOverride: 0, queue: queue)
                        }
                    } else {
                        model.play(ref, startOverride: 0)
                    }
                }
                Divider()
            }
        }
        Button(watched ? "标为未观看" : "标为已观看") { model.setWatched(ref, !watched) }
        Divider()
        AddToMenuContent(ref: ref, isFavorite: isFavorite)
        if case .episode = ref {} else {
            Divider()
            Button("编辑资料 / 重新匹配…") { model.rematchTarget = ref }
        }
        if !isOffline, model.sources.contains(where: { $0.kind == .local }) {
            Button("写入本地 NFO…") { model.nfoExportTarget = ref }
        }
        if onMoveUp != nil || onMoveDown != nil {
            Divider()
            if let onMoveUp { Button("上移", action: onMoveUp) }
            if let onMoveDown { Button("下移", action: onMoveDown) }
        }
        if let onRemoveFromContinueWatching {
            Divider()
            Button("从继续观看移除", role: .destructive, action: onRemoveFromContinueWatching)
        }
        if let onRemoveFromCollection {
            Divider()
            Button("从合集移除", role: .destructive, action: onRemoveFromCollection)
        }
        if isOffline {
            Divider()
            Button("重新检测来源连接") { model.refreshAvailability() }
            if !model.hideOffline {
                Button("隐藏离线影片") { model.hideOffline = true }
            }
        }
        if model.prefs.fileManagement, !ref.isSeries, canManageFile, hasManageableSource {
            Divider()
            Button("重命名文件…") { Task { await model.manageLibraryFile(ref, fileID: fileID, delete: false) } }
            Button("删除文件…", role: .destructive) { Task { await model.manageLibraryFile(ref, fileID: fileID, delete: true) } }
        }
    }
}

/// Shared "添加到…" items: 稍后观看 / 收藏 toggles, custom collections (checked = already in, click removes), playlists.
/// Used by the detail pages' "+" button and by every right-click menu.
struct AddToMenuContent: View {
    let ref: MediaItemRef
    var isFavorite: Bool
    @EnvironmentObject var model: AppModel

    var body: some View {
        if !ref.isEpisode {
            Toggle(isOn: Binding(get: { model.watchlistRefs.contains(ref) }, set: { model.setWatchlisted(ref, $0) })) {
                Label("稍后观看", systemImage: "bookmark")
            }
        }
        Toggle(isOn: Binding(get: { isFavorite }, set: { model.setFavorite(ref, $0) })) {
            Label("收藏", systemImage: "star")
        }
        if !ref.isEpisode, model.prefs.customCollections {
            Menu {
                ForEach(model.customCollectionTargets, id: \.id) { c in
                    if let id = c.id {
                        Toggle(c.name, isOn: Binding(get: { model.isInCollection(ref, id) }, set: { _ in model.toggleCollection(ref, id) }))
                    }
                }
                if !model.customCollectionTargets.isEmpty { Divider() }
                Button("新建合集…") { model.promptNewCollection(adding: ref) }
            } label: { Label("合集", systemImage: "square.stack") }
        }
        Menu {
            ForEach(model.playlists, id: \.id) { p in
                if let id = p.id { Button(p.name) { model.addToPlaylist(ref, id) } }
            }
            if !model.playlists.isEmpty { Divider() }
            Button("新建播放列表…") { model.promptNewPlaylist(adding: ref) }
        } label: { Label(ref.isSeries ? "播放列表（全部剧集）" : "播放列表", systemImage: "list.bullet") }
    }
}

extension MediaItemRef { var isEpisode: Bool { if case .episode = self { true } else { false } } }

extension MediaItemRef { var isSeries: Bool { if case .series = self { true } else { false } } }

/// Simple text prompt (NSAlert with a field).
@MainActor
func promptText(_ title: String, message: String = "", initial: String = "", secure: Bool = false) -> String? {
    let alert = NSAlert()
    alert.messageText = title; alert.informativeText = message
    alert.addButton(withTitle: "好"); alert.addButton(withTitle: "取消")
    let field: NSTextField = secure ? NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24)) : NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
    field.stringValue = initial
    alert.accessoryView = field
    alert.window.initialFirstResponder = field
    guard alert.runModal() == .alertFirstButtonReturn else { return nil }
    let v = field.stringValue.trimmingCharacters(in: .whitespaces)
    return v.isEmpty ? nil : v
}

extension SourceConfiguration {
    var symbol: String {
        switch kind {
        case .local: "externaldrive"
        case .smb: "server.rack"
        case .webdav: "globe"
        case .ftp: "arrow.up.arrow.down.square"
        case .sftp: "lock.shield"
        case .alist: "list.bullet.rectangle"
        case .upnp: "tv.and.mediabox"
        case .nfs: "externaldrive.connected.to.line.below"
        case .cloud: "cloud"
        case .jellyfin: "j.square"
        case .emby: "e.square"
        case .plex: "p.square"
        case .fnos: "f.square"
        case .zspace: "z.square"
        }
    }
    var kindName: String {
        switch kind {
        case .local: "本地文件夹"; case .smb: "SMB"; case .webdav: "WebDAV"; case .ftp: "FTP"; case .upnp: "UPnP/DLNA"; case .nfs: "NFS"
        case .sftp: "SFTP"; case .alist: "AList / OpenList"
        case .jellyfin: "Jellyfin"; case .emby: "Emby"; case .plex: "Plex"; case .fnos: "飞牛影视"; case .zspace: "极空间"
        case .cloud: cloudProvider?.displayName ?? "云盘"
        }
    }
}

extension View {
    /// Suppresses macOS 26+ Liquid Glass top scroll-edge fog/haze under the unified toolbar.
    @ViewBuilder
    func hideTopScrollEdgeEffect() -> some View {
        if #available(macOS 26.0, *) {
            self.scrollEdgeEffectHidden(true, for: .top)
        } else {
            self
        }
    }
}
