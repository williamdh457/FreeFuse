import CoreGraphics
import Foundation

/// A decoded PGS / VobSub / DVB display set. Pixel data is premultiplied RGBA.
public struct BitmapSubtitle: @unchecked Sendable {
    public struct Rect: Sendable {
        public let x, y, w, h: Int
        public let forced: Bool
        private let pixels: Data
        private let compressed: Bool
        var storedBytes: Int { pixels.count }
        public var rgba: Data {
            guard compressed else { return pixels }
            return (try? (pixels as NSData).decompressed(using: .lzfse)) as Data? ?? Data()
        }
        init(x: Int, y: Int, w: Int, h: Int, rgba: Data, forced: Bool = false) {
            self.x = x; self.y = y; self.w = w; self.h = h; self.forced = forced
            if rgba.count > 4096, let data = try? (rgba as NSData).compressed(using: .lzfse), data.length < rgba.count {
                pixels = data as Data; compressed = true
            } else { pixels = rgba; compressed = false }
        }
    }
    /// Distinguishes replacement display sets with identical timestamps after a seek or palette update.
    public let id: UInt64
    public let start: Double
    public var end: Double
    public let rects: [Rect]
    public let canvasW: Int, canvasH: Int

    /// Common bounding box keeps multi-rectangle graphics aligned when moved or scaled.
    public func positionedRects(in videoRect: CGRect, style: SubtitleStyle) -> [(image: Rect, position: CGRect)] {
        guard canvasW > 0, canvasH > 0, videoRect.width > 0, videoRect.height > 0 else { return [] }
        let relevant = style.forcedBitmapsOnly ? rects.filter(\.forced) : rects
        let sx = videoRect.width / CGFloat(canvasW), sy = videoRect.height / CGFloat(canvasH)
        let positioned = relevant.map { image in
            (image, CGRect(x: videoRect.minX + CGFloat(image.x) * sx,
                           y: videoRect.maxY - CGFloat(image.y + image.h) * sy,
                           width: CGFloat(image.w) * sx, height: CGFloat(image.h) * sy))
        }
        guard let first = positioned.first else { return [] }
        let original = positioned.dropFirst().reduce(first.1) { $0.union($1.1) }
        let limit = min(videoRect.width / max(1, original.width), videoRect.height / max(1, original.height))
        let scale = min(limit, style.bitmapScale.isFinite ? min(2, max(0.5, style.bitmapScale)) : 1)
        let requested = style.bitmapVerticalOffset.isFinite ? min(1, max(-1, style.bitmapVerticalOffset)) : 0
        if scale == 1, requested == 0, !style.topAligned { return positioned }
        let minY = style.topAligned
            ? videoRect.maxY - original.height * scale - videoRect.height * 0.045
            : original.minY
        let y = min(max(videoRect.minY, minY + requested * videoRect.height), videoRect.maxY - original.height * scale)
        let x = min(max(videoRect.minX, original.midX - original.width * scale / 2), videoRect.maxX - original.width * scale)
        return positioned.map { image, rect in
            (image, CGRect(x: x + (rect.minX - original.minX) * scale,
                           y: y + (rect.minY - original.minY) * scale,
                           width: rect.width * scale, height: rect.height * scale))
        }
    }
}

/// Retains external subtitle cues for backward seeks. Embedded cues may be pruned only after
/// their presentation time, never simply because decoding got ahead of playback.
struct BitmapCueStore {
    private(set) var events: [BitmapSubtitle] = []
    private var sequence: UInt64 = 0
    private var bytes = 0
    var byteLimit = 64 << 20
    private func cost(_ event: BitmapSubtitle) -> Int { event.rects.reduce(0) { $0 + $1.storedBytes } }
    mutating func clear() { events.removeAll(); bytes = 0; sequence &+= 1 }
    mutating func discard(before time: Double) {
        while let first = events.first, first.end < time { bytes -= cost(first); events.removeFirst() }
    }
    mutating func insert(start: Double, duration: Double, rects: [BitmapSubtitle.Rect], width: Int, height: Int) throws {
        guard start.isFinite, duration.isFinite, width > 0, height > 0 else { throw FFError(code: -1, context: "invalid bitmap subtitle timing or canvas") }
        let index = events.firstIndex { $0.start >= start } ?? events.count
        if index < events.count, events[index].start == start { bytes -= cost(events[index]); events.remove(at: index) }
        if index > 0 { events[index - 1].end = min(events[index - 1].end, start) }
        // Retain zero-rectangle PGS clear commands as timeline barriers too, so
        // an out-of-order cue inserted later cannot accidentally cross a clear.
        let end = duration > 0 ? start + duration : .infinity
        sequence &+= 1
        let event = BitmapSubtitle(id: sequence, start: start, end: index < events.count ? min(end, events[index].start) : end,
                                   rects: rects, canvasW: width, canvasH: height)
        guard bytes + cost(event) <= byteLimit, events.count < 100_000 else { throw FFError(code: -1, context: "bitmap subtitle cache limit exceeded") }
        bytes += cost(event); events.insert(event, at: index)
    }
    func at(_ time: Double) -> BitmapSubtitle? {
        guard time.isFinite else { return nil }
        var low = 0, high = events.count
        while low < high { let mid = (low + high) / 2; if events[mid].start <= time { low = mid + 1 } else { high = mid } }
        guard low > 0 else { return nil }
        let event = events[low - 1]
        return time < event.end && !event.rects.isEmpty ? event : nil
    }
}
