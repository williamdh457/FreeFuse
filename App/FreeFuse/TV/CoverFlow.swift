import AppKit
import Foundation
import QuartzCore
import SwiftUI

/// Shape of a cover in the TV cover flow.
///
/// Posters are natively 2:3; square is the literal iPod album-art look but crops the top/bottom of
/// a poster (and often the title treatment). Both are available because the right answer depends on
/// the artwork in the library.
enum TVCoverShape: String, CaseIterable, Identifiable {
    case poster, square

    var id: String { rawValue }

    var title: String {
        switch self {
        case .poster: "海报（2:3）"
        case .square: "方形（1:1）"
        }
    }

    var aspect: CGFloat { self == .poster ? 2.0 / 3.0 : 1.0 }
}

/// Physics for the iPod-style cover flow.
///
/// Apple's click-wheel patent (US 7,312,785, “Method and apparatus for accelerated scrolling”)
/// turns rotational units into list movement through an acceleration factor that doubles in stages
/// (capped at 8×), resets after a short idle or a direction change, and carries the remainder
/// forward. A TV remote has no wheel, so each left/right press is one wheel click; quick successive
/// clicks raise the stage exactly like a fast spin.
///
/// On top of that the strip uses UIScrollView-like exponential deceleration (`decelerationRate`
/// 0.998 per millisecond for the normal rate) and snaps to the nearest cover from the projected
/// resting point. Unlike a fixed animation, every press can interrupt the current motion.
@MainActor
final class TVCoverFlow: ObservableObject {
    /// Continuous item index: 0 = first cover centered, 1.0 = second, 0.5 = halfway between.
    @Published private(set) var position: Double = 0
    /// Nearest item index; drives the info panel and the background.
    @Published private(set) var centered = 0
    @Published private(set) var moving = false

    private(set) var count = 0
    var onCenter: ((Int) -> Void)?

    private(set) var velocity: Double = 0
    private var link: CADisplayLink?
    private var lastTick: CFTimeInterval = 0
    private var lastPress: CFTimeInterval = 0
    private var lastDirection = 0
    private(set) var stage = 1.0
    private var quickPresses = 0

    /// One press travels about one cover before the snap takes over: v0 / friction ≈ 7 / 5 = 1.4.
    private let impulse = 7.0
    private let friction = 5.0
    private let snapSpeed = 16.0
    private let maxVelocity = 42.0
    private let idleSnapDelay = 0.10

    // MARK: Configuration

    func configure(count: Int, start: Int, reset: Bool = false) {
        let oldCount = self.count
        self.count = count
        guard count > 0 else {
            stop()
            position = 0
            setCentered(0)
            return
        }
        let clampedStart = Double(min(max(0, start), count - 1))
        // Keep an in-flight position when the same list is reloaded; jump when the caller asks for a
        // different item (returning from a detail page, restoring focus) or the list changed.
        if reset || oldCount != count || position < 0 || position > Double(count - 1)
            || abs(position - clampedStart) > 0.75 {
            position = clampedStart
            velocity = 0
            stop()
        }
        setCentered(Int(position.rounded()))
    }

    /// Instantly center an item (mouse click, focus restored from a detail page).
    func jump(to index: Int) {
        guard count > 0 else { return }
        velocity = 0
        stop()
        position = Double(min(max(0, index), count - 1))
        setCentered(Int(position.rounded()))
    }

    // MARK: Input

    func press(_ direction: Int) {
        guard count > 1, direction != 0 else { return }
        let now = CACurrentMediaTime()
        let gap = now - lastPress

        if direction != lastDirection || gap > 0.32 {
            stage = 1
            quickPresses = 0
        } else if gap < 0.18 {
            quickPresses += 1
            stage = min(8, pow(2, Double(quickPresses)))
        } else {
            stage = 1
            quickPresses = 0
        }

        // Reversing direction keeps a little continuity but does not fight the old momentum.
        if direction != lastDirection { velocity *= 0.25 }
        lastDirection = direction
        lastPress = now

        velocity = min(maxVelocity, max(-maxVelocity, velocity + Double(direction) * impulse * stage))
        start()
    }

    func stop() {
        link?.invalidate()
        link = nil
        velocity = 0
        moving = false
    }

    // MARK: Display link / physics

    private func start() {
        guard link == nil else { moving = true; return }
        guard let screen = NSScreen.main else { return }
        let l = screen.displayLink(target: self, selector: #selector(step(_:)))
        l.add(to: .main, forMode: .common)
        lastTick = CACurrentMediaTime()
        link = l
        moving = true
    }

    @objc private func step(_ link: CADisplayLink) {
        let now = link.timestamp
        var dt = now - lastTick
        lastTick = now
        if dt <= 0 || dt > 0.10 { dt = 1.0 / 60.0 }
        tick(dt: dt, now: now)
    }

    private func tick(dt: Double, now: CFTimeInterval) {
        guard count > 0 else { stop(); return }
        let lower = 0.0
        let upper = Double(count - 1)

        if abs(velocity) > 0.0005 {
            position += velocity * dt
            velocity *= exp(-friction * dt)
        }

        // Rubber band: at most ~0.18 items past either end, then the snap springs back.
        if position < lower {
            position = lower - rubber(lower - position)
            velocity *= 0.55
        } else if position > upper {
            position = upper + rubber(position - upper)
            velocity *= 0.55
        }

        if now - lastPress > idleSnapDelay, abs(velocity) < 2.2 {
            let target = min(max(lower, position.rounded()), upper)
            let k = 1 - exp(-snapSpeed * dt)
            position += (target - position) * k
            if abs(target - position) < 0.0015 {
                position = target
                setCentered(Int(target))
                stop()
                return
            }
        }

        setCentered(Int(position.rounded()))
    }

    private func setCentered(_ index: Int) {
        guard count > 0 else { return }
        let c = min(max(0, index), count - 1)
        guard c != centered else { return }
        centered = c
        onCenter?(c)
    }

    private func rubber(_ x: Double) -> Double {
        let limit = 0.18
        return limit * x / (limit + x)
    }
}

// MARK: - Cover flow view

/// Horizontal 3D cover strip. The centered cover faces the viewer; side covers rotate away and
/// recede, with a reflection under the front cover — the iTunes / iPod Cover Flow silhouette.
struct TVCoverFlowView: View {
    @ObservedObject var flow: TVCoverFlow
    let items: [TVItem]
    let shape: TVCoverShape
    let focused: Bool
    let scale: CGFloat
    let onOpen: (Int) -> Void

    private var debug: Bool { ProcessInfo.processInfo.environment["FREEFUSE_TV_DEBUG"] == "1" }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let cardH = min(h * (shape == .poster ? 0.76 : 0.66), w * 0.46 / max(shape.aspect, 0.4))
            let cardW = cardH * shape.aspect
            let baseline = h * 0.80
            let centerX = w / 2

            ZStack(alignment: .topLeading) {
                // A full-size child gives the ZStack the container's bounds; offsets are then measured
                // from the top-left of the screen instead of from the largest child's intrinsic size.
                Color.clear.frame(width: w, height: h)
                floorGlow(w: w, h: h, baseline: baseline, cardW: cardW)

                if items.isEmpty {
                    emptyState(w: w, h: h)
                } else {
                    if let front = frontIndex, frontness > 0.01 {
                        reflection(items[front], cardW: cardW, cardH: cardH, baseline: baseline, centerX: centerX)
                            .opacity(0.30 * frontness)
                    }

                    ForEach(visibleIndices, id: \.self) { i in
                        card(i, cardW: cardW, cardH: cardH, baseline: baseline, centerX: centerX)
                    }

                    rail(w: w, h: h)
                    hint(w: w, h: h)
                    if debug {
                        debugReadout(w: w, h: h)
                    }
                }
            }
            .frame(width: w, height: h, alignment: .topLeading)
            .clipped()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Geometry

    private var visibleIndices: [Int] {
        guard !items.isEmpty else { return [] }
        let lower = max(0, Int(flow.position.rounded(.down)) - 4)
        let upper = min(items.count - 1, Int(flow.position.rounded(.up)) + 4)
        guard lower <= upper else { return [] }
        return Array(lower...upper)
    }

    private var frontIndex: Int? {
        guard !items.isEmpty else { return nil }
        return min(max(0, Int(flow.position.rounded())), items.count - 1)
    }

    /// 1 when a cover is exactly centered, 0 halfway between two covers.
    private var frontness: Double {
        guard !items.isEmpty else { return 0 }
        return max(0, 1 - abs(flow.position - flow.position.rounded()) * 2)
    }

    private func xOffset(_ d: Double, cardW: CGFloat) -> CGFloat {
        let a = abs(d)
        if a <= 1 { return CGFloat(d) * cardW * 0.56 }
        let sign: CGFloat = d < 0 ? -1 : 1
        return sign * (cardW * 0.56 + CGFloat(a - 1) * cardW * 0.33)
    }

    private func rotation(_ d: Double) -> Double {
        let a = abs(d)
        let sign = d < 0 ? 1.0 : -1.0
        return sign * min(a, 1) * 58
    }

    private func cardScale(_ a: Double) -> CGFloat {
        1 - min(a, 2.5) * 0.10
    }

    private func cardOpacity(_ a: Double) -> Double {
        if a <= 2.6 { return 1 }
        if a >= 3.7 { return 0 }
        return 1 - (a - 2.6) / 1.1
    }

    // MARK: Pieces

    private func card(_ i: Int, cardW: CGFloat, cardH: CGFloat, baseline: CGFloat, centerX: CGFloat) -> some View {
        let d = Double(i) - flow.position
        let a = abs(d)
        let front = a < 0.5
        let item = items[i]
        let corner = 10 * scale

        return ArtworkImage(source: item.image ?? .remote(nil), placeholderSymbol: "film")
            .frame(width: cardW, height: cardH)
            .overlay(alignment: .bottom) {
                if let p = item.progress, p > 0.01, p < 0.99 { BottomProgress(progress: p) }
            }
            .overlay {
                LinearGradient(colors: [.white.opacity(0.12), .clear, .black.opacity(0.12)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .allowsHitTesting(false)
            }
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .stroke(.white.opacity(front ? 0.92 : 0.10), lineWidth: front ? 2.2 : 1)
            }
            .shadow(color: .black.opacity(front ? 0.80 : 0.45),
                    radius: front ? 32 * scale : 14 * scale,
                    y: front ? 20 * scale : 8 * scale)
            .opacity(item.dimmed ? 0.5 : 1)
            .scaleEffect(cardScale(a), anchor: .bottom)
            .rotation3DEffect(.degrees(rotation(d)), axis: (x: 0, y: 1, z: 0),
                              anchor: .center, perspective: 0.55)
            .offset(x: centerX + xOffset(d, cardW: cardW) - cardW / 2, y: baseline - cardH)
            .opacity(cardOpacity(a))
            .zIndex(front ? 1_000 : 500 - a)
            .onTapGesture { onOpen(i) }
            .accessibilityLabel(item.title)
    }

    private func reflection(_ item: TVItem, cardW: CGFloat, cardH: CGFloat, baseline: CGFloat, centerX: CGFloat) -> some View {
        ArtworkImage(source: item.image ?? .remote(nil), placeholderSymbol: "film")
            .frame(width: cardW, height: cardH)
            .scaleEffect(y: -1, anchor: .center)
            .frame(width: cardW, height: cardH * 0.30, alignment: .top)
            .clipped()
            .mask(LinearGradient(colors: [.white.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom))
            .blur(radius: 1.0)
            .offset(x: centerX - cardW / 2, y: baseline + 2)
            .allowsHitTesting(false)
    }

    private func floorGlow(w: CGFloat, h: CGFloat, baseline: CGFloat, cardW: CGFloat) -> some View {
        ZStack {
            RadialGradient(colors: [.white.opacity(0.10), .clear], center: .center,
                           startRadius: 0, endRadius: cardW * 1.5)
                .frame(width: cardW * 3.2, height: cardW * 1.0)
                .position(x: w / 2, y: baseline + cardW * 0.05)
                .blur(radius: 26)
            LinearGradient(colors: [.clear, .black.opacity(0.62)], startPoint: .top, endPoint: .bottom)
                .frame(height: h * 0.28)
                .position(x: w / 2, y: h - h * 0.14)
        }
        .allowsHitTesting(false)
    }

    private func rail(w: CGFloat, h: CGFloat) -> some View {
        let width = min(w * 0.30, 430 * scale)
        let progress = items.count > 1 ? flow.position / Double(items.count - 1) : 0.5
        return ZStack(alignment: .leading) {
            Capsule().fill(.white.opacity(0.13)).frame(width: width, height: 3)
            Capsule().fill(.white.opacity(0.60)).frame(width: 3, height: 11)
                .offset(x: width * CGFloat(min(max(progress, 0), 1)) - 1.5)
        }
        .frame(width: width, height: 12)
        .position(x: w / 2, y: h - 15 * scale)
        .opacity(focused ? 0.95 : 0.35)
        .allowsHitTesting(false)
    }

    private func hint(w: CGFloat, h: CGFloat) -> some View {
        Text("OK 打开 · 按住左右滚动")
            .font(.system(size: 18 * scale, weight: .medium))
            .foregroundStyle(.white.opacity(0.42))
            .position(x: w / 2, y: h - 43 * scale)
            .allowsHitTesting(false)
    }

    private func emptyState(w: CGFloat, h: CGFloat) -> some View {
        VStack(spacing: 12 * scale) {
            Image(systemName: "film.stack").font(.system(size: 54 * scale, weight: .light))
                .foregroundStyle(.white.opacity(0.22))
            Text("这个来源还没有电影").font(.system(size: 26 * scale, weight: .semibold))
            Text("按上方向键换一个来源，或选择“全部来源”").font(.system(size: 20 * scale))
                .foregroundStyle(.white.opacity(0.55))
        }
        .foregroundStyle(.white)
        .frame(width: w, height: h)
    }

    private func debugReadout(w: CGFloat, h: CGFloat) -> some View {
        Text(String(format: "pos %.2f  v %.1f  stage %.0f  %d/%d",
                    flow.position, flow.velocity, flow.stage, flow.centered + 1, items.count))
            .font(.system(size: 14, weight: .regular, design: .monospaced))
            .foregroundStyle(.green)
            .position(x: 170, y: h - 70)
    }
}

// MARK: - Source pills

/// Compact source switcher above the cover flow. It is a normal `TVRow` of `.pills`, so up/down and
/// left/right use the same focus engine as the rest of TV mode.
struct TVSourceBar: View {
    @EnvironmentObject var tv: TVMode
    let row: TVRow
    let rowIndex: Int
    let countText: String
    let scale: CGFloat

    var body: some View {
        HStack(spacing: 16 * scale) {
            Text("来源")
                .font(.system(size: 22 * scale, weight: .semibold))
                .foregroundStyle(.white.opacity(tv.focusRow == rowIndex ? 0.95 : 0.55))
                .padding(.leading, 90 * scale)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10 * scale) {
                        ForEach(Array(row.items.enumerated()), id: \.element.id) { c, item in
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
                .scrollDisabled(true)
                .onChange(of: tv.focusCol) { _, c in
                    guard tv.focusRow == rowIndex, let item = row.items[safe: c] else { return }
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(item.id, anchor: .center) }
                }
                .onChange(of: tv.focusRow) { _, r in
                    guard r == rowIndex, let item = row.items[safe: tv.focusCol] else { return }
                    proxy.scrollTo(item.id, anchor: .center)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !countText.isEmpty {
                Text(countText)
                    .font(.system(size: 19 * scale, weight: .medium))
                    .foregroundStyle(.white.opacity(0.50))
                    .lineLimit(1)
                    .padding(.trailing, 60 * scale)
            }
        }
        .frame(height: 62 * scale)
        .background(LinearGradient(colors: [.black.opacity(0), .black.opacity(0.18)],
                                   startPoint: .top, endPoint: .bottom))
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
