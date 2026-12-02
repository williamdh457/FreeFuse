import AppKit
import SwiftUI

/// Extracted ambient stage palette from a poster's most prominent colors.
struct PosterPalette: Equatable, Sendable {
    struct RGB: Equatable, Sendable {
        let r: Double
        let g: Double
        let b: Double

        var color: Color { Color(red: r, green: g, blue: b) }
    }

    let deepTop: RGB
    let deepBottom: RGB
    let primaryGlow: RGB
    let secondaryGlow: RGB
    let floorTint: RGB
    let accentStroke: RGB

    static let neutral = PosterPalette(
        deepTop: RGB(r: 0.11, g: 0.13, b: 0.17),
        deepBottom: RGB(r: 0.04, g: 0.05, b: 0.07),
        primaryGlow: RGB(r: 0.28, g: 0.34, b: 0.46),
        secondaryGlow: RGB(r: 0.19, g: 0.24, b: 0.34),
        floorTint: RGB(r: 0.24, g: 0.30, b: 0.42),
        accentStroke: RGB(r: 0.56, g: 0.64, b: 0.78)
    )
}

/// Fast, memory-cached dominant & secondary color extractor for posters/backdrops.
/// Downsamples artwork to 36×36 and clusters saturated hues by visual prominence so
/// Cover Flow and iPod split-screen backgrounds smoothly breathe with the centered artwork.
@MainActor
final class PosterPaletteExtractor {
    static let shared = PosterPaletteExtractor()

    private var cache: [String: PosterPalette] = [:]
    private var cacheOrder: [String] = []
    private var inFlight: [String: Task<PosterPalette?, Never>] = [:]
    private let maxEntries = 160

    func cachedPalette(for source: ArtworkSource?) -> PosterPalette? {
        guard let source, source.hasContent else { return nil }
        let key = source.key
        guard let hit = cache[key] else { return nil }
        touch(key)
        return hit
    }

    func palette(for source: ArtworkSource?) async -> PosterPalette {
        guard let source, source.hasContent else { return .neutral }
        let key = source.key
        if let hit = cache[key] {
            touch(key)
            return hit
        }
        if let task = inFlight[key] { return await task.value ?? .neutral }

        let task = Task<PosterPalette?, Never> {
            // Reuse the smallest already-decoded memory image; otherwise share the Cover Flow @768 bucket
            // so `ArtworkLoader.inflight` coalesces downloads instead of fetching the same poster twice.
            let image: NSImage?
            if let cached = ArtworkLoader.shared.smallestCached(source) {
                image = cached
            } else {
                image = await ArtworkLoader.shared.image(for: source,
                                                         maxPixel: TVCoverFlowController.artworkMaxPixel,
                                                         allowBackendFallback: false)
            }
            guard !Task.isCancelled, let image else { return nil }
            var rect = NSRect(origin: .zero, size: image.size)
            guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
            let extractTask = Task.detached(priority: .utility) { () -> PosterPalette? in
                guard !Task.isCancelled else { return nil }
                return Self.extract(from: cgImage)
            }
            return await withTaskCancellationHandler {
                await extractTask.value
            } onCancel: {
                extractTask.cancel()
            }
        }
        inFlight[key] = task
        let result = await task.value
        if inFlight[key] == task { inFlight[key] = nil }
        guard let result else { return .neutral }
        store(result, for: key)
        return result
    }

    private func touch(_ key: String) {
        if let idx = cacheOrder.firstIndex(of: key), idx != cacheOrder.count - 1 {
            cacheOrder.remove(at: idx)
            cacheOrder.append(key)
        }
    }

    private func store(_ palette: PosterPalette, for key: String) {
        if cache[key] != nil {
            touch(key)
        } else {
            cacheOrder.append(key)
            if cacheOrder.count > maxEntries {
                let oldest = cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        cache[key] = palette
    }

    private nonisolated static func extract(from cgImage: CGImage) -> PosterPalette? {
        let width = 36
        let height = 36
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        let drawn = pixels.withUnsafeMutableBytes { buf -> Bool in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        let bucketCount = 24
        var bucketWeight = [Double](repeating: 0, count: bucketCount)
        var bucketR = [Double](repeating: 0, count: bucketCount)
        var bucketG = [Double](repeating: 0, count: bucketCount)
        var bucketB = [Double](repeating: 0, count: bucketCount)

        var fallbackR = 0.0, fallbackG = 0.0, fallbackB = 0.0, fallbackW = 0.0

        for y in 0..<height {
            // Slight spatial emphasis on the central 70% of the poster where focal imagery lives.
            let ny = abs((Double(y) / Double(height - 1)) - 0.5) * 2.0
            for x in 0..<width {
                let nx = abs((Double(x) / Double(width - 1)) - 0.5) * 2.0
                let offset = y * bytesPerRow + x * bytesPerPixel
                let a = Double(pixels[offset + 3]) / 255.0
                guard a > 0.25 else { continue }
                let r = min(1.0, (Double(pixels[offset]) / 255.0) / a)
                let g = min(1.0, (Double(pixels[offset + 1]) / 255.0) / a)
                let b = min(1.0, (Double(pixels[offset + 2]) / 255.0) / a)

                let (h, s, v) = rgbToHSB(r: r, g: g, b: b)
                let centerBoost = 1.0 + 0.35 * max(0, 1.0 - max(nx, ny))

                if v > 0.10 && v < 0.92 {
                    fallbackR += r * centerBoost
                    fallbackG += g * centerBoost
                    fallbackB += b * centerBoost
                    fallbackW += centerBoost
                }

                // Skip near-black, near-white glare, and muddy low-saturation pixels when picking prominent hue.
                guard v >= 0.14, !(v > 0.94 && s < 0.14), s >= 0.14 else { continue }

                let prominence = pow(s, 1.45) * (0.35 + 0.65 * v) * centerBoost
                let idx = min(bucketCount - 1, max(0, Int(h * Double(bucketCount))))
                bucketWeight[idx] += prominence
                bucketR[idx] += r * prominence
                bucketG[idx] += g * prominence
                bucketB[idx] += b * prominence
            }
        }

        // Pick primary hue bucket.
        var bestIdx = -1
        var bestWeight = 0.0
        for i in 0..<bucketCount where bucketWeight[i] > bestWeight {
            bestWeight = bucketWeight[i]
            bestIdx = i
        }

        guard bestIdx >= 0, bestWeight > 0.8 else {
            // Monochrome / low-saturation artwork: build a refined tinted charcoal stage.
            if fallbackW > 0 {
                let avgR = fallbackR / fallbackW
                let avgG = fallbackG / fallbackW
                let avgB = fallbackB / fallbackW
                let (h, s, _) = rgbToHSB(r: avgR, g: avgG, b: avgB)
                let softS = min(0.28, max(0.08, s))
                return makePalette(primaryHue: h, primarySat: softS, secondaryHue: fmod(h + 0.07, 1.0), secondarySat: softS * 0.8)
            }
            return .neutral
        }

        let pr = bucketR[bestIdx] / bestWeight
        let pg = bucketG[bestIdx] / bestWeight
        let pb = bucketB[bestIdx] / bestWeight
        let (ph, ps, _) = rgbToHSB(r: pr, g: pg, b: pb)

        // Pick a complementary / secondary prominent hue at least ~36° away.
        var secondIdx = -1
        var secondWeight = 0.0
        for i in 0..<bucketCount {
            let rawDist = abs(i - bestIdx)
            let circularDist = min(rawDist, bucketCount - rawDist)
            guard circularDist >= 3 else { continue }
            if bucketWeight[i] > secondWeight {
                secondWeight = bucketWeight[i]
                secondIdx = i
            }
        }

        let sh: Double
        let ss: Double
        if secondIdx >= 0, secondWeight >= bestWeight * 0.22 {
            let sr = bucketR[secondIdx] / secondWeight
            let sg = bucketG[secondIdx] / secondWeight
            let sb = bucketB[secondIdx] / secondWeight
            let hsb = rgbToHSB(r: sr, g: sg, b: sb)
            sh = hsb.h
            ss = hsb.s
        } else {
            sh = fmod(ph + 0.075, 1.0)
            ss = max(0.32, ps * 0.85)
        }

        return makePalette(primaryHue: ph, primarySat: ps, secondaryHue: sh, secondarySat: ss)
    }

    /// Maps raw extracted hues into a theatrical dark-stage palette ("剧场氛围光"):
    /// visibly faithful to the poster's standout color while keeping white typography & cover edges crisp.
    private nonisolated static func makePalette(primaryHue ph: Double, primarySat ps: Double,
                                                secondaryHue sh: Double, secondarySat ss: Double) -> PosterPalette {
        let clampedPrimaryS = min(0.82, max(0.34, ps * 0.92))
        let clampedSecondaryS = min(0.76, max(0.28, ss * 0.85))

        return PosterPalette(
            deepTop: hsbToRGB(h: ph, s: min(0.68, clampedPrimaryS * 0.82), b: 0.20),
            deepBottom: hsbToRGB(h: ph, s: min(0.55, clampedPrimaryS * 0.65), b: 0.055),
            primaryGlow: hsbToRGB(h: ph, s: clampedPrimaryS, b: 0.56),
            secondaryGlow: hsbToRGB(h: sh, s: clampedSecondaryS, b: 0.44),
            floorTint: hsbToRGB(h: ph, s: min(0.75, clampedPrimaryS * 0.88), b: 0.36),
            accentStroke: hsbToRGB(h: ph, s: min(0.65, clampedPrimaryS * 0.78), b: 0.86)
        )
    }

    private nonisolated static func rgbToHSB(r: Double, g: Double, b: Double) -> (h: Double, s: Double, v: Double) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let v = maxC
        let s = maxC > 0 ? delta / maxC : 0
        var h = 0.0
        if delta > 0.0001 {
            if maxC == r {
                h = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                h = ((b - r) / delta) + 2
            } else {
                h = ((r - g) / delta) + 4
            }
            h /= 6.0
            if h < 0 { h += 1.0 }
        }
        return (h, s, v)
    }

    private nonisolated static func hsbToRGB(h: Double, s: Double, b v: Double) -> PosterPalette.RGB {
        let c = v * s
        let hp = fmod(h * 6.0, 6.0)
        let x = c * (1.0 - abs(fmod(hp, 2.0) - 1.0))
        let m = v - c
        let (r1, g1, b1): (Double, Double, Double) = switch Int(hp) {
        case 0: (c, x, 0)
        case 1: (x, c, 0)
        case 2: (0, c, x)
        case 3: (0, x, c)
        case 4: (x, 0, c)
        default: (c, 0, x)
        }
        return PosterPalette.RGB(r: r1 + m, g: g1 + m, b: b1 + m)
    }
}

/// Theatrical ambient stage background driven by the centered poster's most prominent colors.
struct TVAmbientColorBackground: View {
    let source: ArtworkSource?
    var focusAnchor: UnitPoint = UnitPoint(x: 0.5, y: 0.44)
    var deferCached: Bool = false
    @State private var palette: PosterPalette = .neutral

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let maxDim = max(w, h)
            let lowW: CGFloat = 320
            let lowH = max(1, (lowW * h / w).rounded())
            let lowMax = max(lowW, lowH)
            ZStack {
                ZStack {
                    // Deep dominant-color theatrical canvas
                    LinearGradient(
                        stops: [
                            .init(color: palette.deepTop.color, location: 0.0),
                            .init(color: palette.deepTop.color.opacity(0.68), location: 0.45),
                            .init(color: palette.deepBottom.color, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )

                    // Main standout-color halo behind the centered artwork
                    RadialGradient(
                        stops: [
                            .init(color: palette.primaryGlow.color.opacity(0.62), location: 0.0),
                            .init(color: palette.primaryGlow.color.opacity(0.24), location: 0.48),
                            .init(color: .clear, location: 1.0)
                        ],
                        center: focusAnchor,
                        startRadius: lowMax * 0.01,
                        endRadius: lowMax * 0.54
                    )

                    // Secondary color accent bloom for cinematic depth
                    RadialGradient(
                        stops: [
                            .init(color: palette.secondaryGlow.color.opacity(0.34), location: 0.0),
                            .init(color: .clear, location: 1.0)
                        ],
                        center: UnitPoint(x: focusAnchor.x < 0.45 ? 0.78 : 0.22, y: 0.22),
                        startRadius: lowMax * 0.005,
                        endRadius: lowMax * 0.46
                    )

                    // Glossy stage floor color bounce under reflections
                    RadialGradient(
                        stops: [
                            .init(color: palette.floorTint.color.opacity(0.42), location: 0.0),
                            .init(color: palette.floorTint.color.opacity(0.14), location: 0.5),
                            .init(color: .clear, location: 1.0)
                        ],
                        center: UnitPoint(x: focusAnchor.x, y: 0.86),
                        startRadius: lowMax * 0.005,
                        endRadius: lowMax * 0.44
                    )
                }
                .frame(width: lowW, height: lowH)
                .drawingGroup(opaque: true)
                .animation(.easeInOut(duration: 0.55), value: palette)
                .scaleEffect(x: w / lowW, y: h / lowH)
                .frame(width: w, height: h)
                .clipped()

                // Subtle edge vignette keeps titles & top chrome effortlessly readable (static, outside palette animation)
                RadialGradient(
                    stops: [
                        .init(color: .clear, location: 0.45),
                        .init(color: .black.opacity(0.55), location: 1.0)
                    ],
                    center: .center,
                    startRadius: maxDim * 0.20,
                    endRadius: maxDim * 0.78
                )
            }
        }
        .ignoresSafeArea()
        .task(id: source?.key) {
            if !deferCached, let cached = PosterPaletteExtractor.shared.cachedPalette(for: source) {
                palette = cached
                return
            }
            // Brief debounce during rapid Cover Flow glides so we don't thrash colors every 40ms.
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard !Task.isCancelled else { return }
            if let cached = PosterPaletteExtractor.shared.cachedPalette(for: source) {
                palette = cached
                return
            }
            let extracted = await PosterPaletteExtractor.shared.palette(for: source)
            guard !Task.isCancelled else { return }
            palette = extracted
        }
    }
}
