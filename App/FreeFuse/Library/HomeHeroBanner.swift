import MediaLibrary
import SwiftUI

/// One spotlight slide for the Home screen theatrical widescreen Hero carousel.
struct HomeHeroSlide: Identifiable, Hashable {
    enum Content: Hashable {
        case movie(MovieListItem)
        case series(SeriesListItem)
    }

    let content: Content

    var id: String {
        switch content {
        case .movie(let m): "hero-movie-\(m.id)"
        case .series(let s): "hero-series-\(s.id)"
        }
    }

    var title: String {
        switch content {
        case .movie(let m): m.movie.title
        case .series(let s): s.series.title
        }
    }

    var logo: URL? {
        switch content {
        case .movie(let m): m.movie.logo
        case .series(let s): s.series.logo
        }
    }

    var backdrop: ArtworkSource {
        switch content {
        case .movie(let m): m.movie.backdropSource
        case .series(let s): s.series.backdropSource
        }
    }

    var wash: ArtworkSource {
        switch content {
        case .movie(let m): m.movie.posterSource
        case .series(let s): s.series.posterSource
        }
    }

    var yearText: String? {
        switch content {
        case .movie(let m): m.movie.year.map(String.init)
        case .series(let s): s.series.year.map(String.init)
        }
    }

    var extraFact: String? {
        switch content {
        case .movie(let m): formatRuntime(minutes: m.movie.runtime)
        case .series(let s): s.episodeCount > 0 ? "\(s.episodeCount) 集" : nil
        }
    }

    var rating: Double? {
        switch content {
        case .movie(let m): m.movie.rating
        case .series(let s): s.series.rating
        }
    }

    var specBadge: String? {
        switch content {
        case .movie(let m): primarySpecBadge(resolution: m.resolution, hdrType: m.hdrType)
        case .series: nil
        }
    }

    var overview: String? {
        switch content {
        case .movie(let m): m.movie.overview
        case .series(let s): s.series.overview
        }
    }
}

/// Clean framed widescreen spotlight carousel at the top of HomeView.
/// Sits cleanly below the window toolbar (never clipped by toolbar chrome or scroll-edge fog)
/// with a natural ~1.92:1 cinema aspect that preserves 16:9 backdrop framing while letting the
/// Continue Watching shelf peek comfortably below.
struct HomeHeroBanner: View {
    let slides: [HomeHeroSlide]
    var viewportSize: CGSize = .zero
    @EnvironmentObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var currentIndex = 0
    @State private var hover = false

    private var safeIndex: Int {
        guard !slides.isEmpty else { return 0 }
        return min(max(0, currentIndex), slides.count - 1)
    }

    private var bannerHeight: CGFloat {
        let cardWidth = max(320, (viewportSize.width > 0 ? viewportSize.width : 1040) - Theme.pagePadding * 2)
        let viewportHeight = viewportSize.height > 0 ? viewportSize.height : 760
        // Preserve close to native 16:9 backdrop framing (~1.92:1 theatrical widescreen)
        // while keeping height within ~65% of the viewport so the next shelf always peeks in.
        let naturalHeight = cardWidth / 1.92
        let maxHeight = min(max(viewportHeight * 0.65, 360), 580)
        return min(max(naturalHeight, 320), maxHeight)
    }

    var body: some View {
        if let slide = slides.indices.contains(safeIndex) ? slides[safeIndex] : slides.first {
            let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
            ZStack(alignment: .bottomLeading) {
                ArtworkImage(source: slide.backdrop, fallbacks: [slide.wash], placeholderSymbol: "film", placeholderTitle: slide.title, alignment: .top)
                    .id(slide.id)
                    .transition(.opacity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(legibilityScrim)

                HStack(alignment: .bottom, spacing: 24) {
                    VStack(alignment: .leading, spacing: 9) {
                        HomeHeroTitle(title: slide.title, logo: slide.logo)

                        HStack(spacing: 9) {
                            if let year = slide.yearText {
                                Text(year)
                            }
                            if let extra = slide.extraFact {
                                Text("·")
                                Text(extra)
                            }
                            if let rating = slide.rating, rating > 0 {
                                HStack(spacing: 3) {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Color(red: 1.0, green: 0.80, blue: 0.22))
                                    Text(String(format: "%.1f", rating)).monospacedDigit().fontWeight(.semibold)
                                }
                            }
                            if let spec = slide.specBadge {
                                Text(spec)
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(.white.opacity(0.26), lineWidth: 0.6))
                            }
                        }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .shadow(color: .black.opacity(0.45), radius: 4, y: 1)

                        if let overview = slide.overview, !overview.isEmpty {
                            Text(overview)
                                .font(.system(size: 13))
                                .foregroundStyle(.white.opacity(0.82))
                                .lineLimit(2)
                                .frame(maxWidth: 480, alignment: .leading)
                                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                        }

                        HStack(spacing: 10) {
                            HeroActionCapsule(title: "立即播放", symbol: "play.fill", prominent: true) {
                                play(slide)
                            }
                            HeroActionCapsule(title: "查看详情", symbol: "info.circle", prominent: false) {
                                openDetail(slide)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .id("meta-\(slide.id)")
                    .transition(.opacity)

                    Spacer(minLength: 16)

                    if slides.count > 1 {
                        HStack(spacing: 6) {
                            ForEach(Array(slides.enumerated()), id: \.element.id) { idx, _ in
                                Button {
                                    withAnimation(.easeInOut(duration: 0.4)) { currentIndex = idx }
                                } label: {
                                    Capsule()
                                        .fill(idx == safeIndex ? Color.white : Color.white.opacity(0.38))
                                        .frame(width: idx == safeIndex ? 20 : 6, height: 6)
                                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.28), in: Capsule())
                        .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 24)

                if slides.count > 1 && hover {
                    HStack {
                        heroNavButton(symbol: "chevron.left") { step(-1) }
                        Spacer()
                        heroNavButton(symbol: "chevron.right") { step(1) }
                    }
                    .padding(.horizontal, 16)
                    .frame(maxHeight: .infinity, alignment: .center)
                    .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: bannerHeight)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [.white.opacity(0.18), .white.opacity(0.06)]
                            : [.black.opacity(0.10), .black.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.40 : 0.16), radius: 18, y: 8)
            .animation(.easeInOut(duration: 0.45), value: slide.id)
            .onHover { isHovering in
                withAnimation(.easeOut(duration: 0.16)) { hover = isHovering }
            }
            .onChange(of: slides.count) { _, newCount in
                if currentIndex >= newCount { currentIndex = 0 }
            }
            .task(id: "\(safeIndex)-\(slides.count)-\(hover)-\(model.prefs.homeHeroAutoRotate)") {
                guard slides.count > 1, model.prefs.homeHeroAutoRotate, !hover else { return }
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 0.55)) {
                    currentIndex = (safeIndex + 1) % slides.count
                }
            }
        }
    }

    /// Leaves the upper ~55% of the frame untouched and crystal clear, shading only the lower-left text area.
    private var legibilityScrim: some View {
        ZStack {
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.48),
                    .init(color: .black.opacity(0.24), location: 0.68),
                    .init(color: .black.opacity(0.62), location: 0.88),
                    .init(color: .black.opacity(0.80), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.42), location: 0.0),
                    .init(color: .black.opacity(0.14), location: 0.36),
                    .init(color: .clear, location: 0.68),
                ],
                startPoint: .bottomLeading,
                endPoint: .topTrailing
            )
        }
        .allowsHitTesting(false)
    }

    private func step(_ delta: Int) {
        guard !slides.isEmpty else { return }
        withAnimation(.easeInOut(duration: 0.4)) {
            currentIndex = (safeIndex + delta + slides.count) % slides.count
        }
    }

    private func play(_ slide: HomeHeroSlide) {
        switch slide.content {
        case .movie(let m):
            model.play(.movie(m.id))
        case .series(let s):
            Task {
                if let next = await model.nextEpisodeToPlay(seriesID: s.id) {
                    let queue = await model.followingEpisodes(after: next.id)
                    model.play(.episode(next.id), queue: queue)
                } else {
                    model.path.append(.series(s.id))
                }
            }
        }
    }

    private func openDetail(_ slide: HomeHeroSlide) {
        switch slide.content {
        case .movie(let m): model.path.append(.movie(m.id))
        case .series(let s): model.path.append(.series(s.id))
        }
    }

    private func heroNavButton(symbol: String, action: @escaping () -> Void) -> some View {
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

private struct HomeHeroTitle: View {
    let title: String
    let logo: URL?
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 360, maxHeight: 72, alignment: .leading)
                    .shadow(color: .black.opacity(0.5), radius: 10, y: 2)
                    .accessibilityLabel(title)
            } else {
                Text(title)
                    .font(.system(size: 34, weight: .heavy))
                    .tracking(-0.6)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.65)
                    .shadow(color: .black.opacity(0.6), radius: 12, y: 2)
                    .frame(maxWidth: 500, alignment: .leading)
            }
        }
        .task(id: logo) {
            guard let logo else { image = nil; return }
            image = await ArtworkLoader.shared.image(for: .remote(logo))
        }
    }
}

private struct HeroActionCapsule: View {
    let title: String
    let symbol: String
    let prominent: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 12.5, weight: .bold))
                Text(title).font(.system(size: 13.5, weight: .semibold))
            }
            .foregroundStyle(prominent ? Color.black.opacity(0.92) : Color.white)
            .padding(.horizontal, 18)
            .frame(height: 36)
            .background {
                if prominent {
                    Capsule().fill(Color.white.opacity(hover ? 1.0 : 0.92))
                } else {
                    Capsule().fill(.ultraThinMaterial)
                    Capsule().fill(Color.white.opacity(hover ? 0.24 : 0.14))
                }
            }
            .overlay(Capsule().strokeBorder(.white.opacity(prominent ? 0.25 : 0.28), lineWidth: 0.7))
            .shadow(color: .black.opacity(hover ? 0.28 : 0.16), radius: hover ? 10 : 5, y: 2)
            .scaleEffect(hover ? 1.025 : 1)
            .animation(.easeOut(duration: 0.14), value: hover)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
