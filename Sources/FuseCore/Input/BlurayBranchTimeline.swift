import Foundation

/// Converts a libbluray title's concatenated M2TS byte offsets into its MPLS time line.
struct BlurayBranchTimeline: Sendable {
    struct PlayItem: Sendable {
        let packets: UInt32
        let start90k: UInt64
        let in90k: UInt64
        let out90k: UInt64
    }
    private struct Segment: Sendable {
        let startByte: Int64
        let endByte: Int64
        let startTicks: Int64
        let sourceIn: Int64
    }
    private let segments: [Segment]
    private let wrap: Int64 = 1 << 33
    let duration: Double

    init?(items: [PlayItem], titleSize: Int64) {
        guard (2...4096).contains(items.count), titleSize > 0 else { return nil }
        var segments: [Segment] = []
        var nextOffset: Int64 = 0
        var previousEnd: UInt64 = 0
        for item in items {
            guard item.packets > 0, item.out90k > item.in90k,
                  item.start90k == previousEnd,
                  item.in90k < 1 << 33, item.out90k <= 1 << 33,
                  item.start90k < 1 << 35 else { return nil }
            let pastByte = nextOffset + Int64(item.packets) * 192
            segments.append(Segment(startByte: nextOffset, endByte: pastByte,
                                    startTicks: Int64(item.start90k), sourceIn: Int64(item.in90k)))
            nextOffset = pastByte
            previousEnd = item.start90k + (item.out90k - item.in90k)
        }
        // Only normalize when libbluray's title size agrees with the exact PlayItem byte map.
        guard titleSize == nextOffset else { return nil }
        self.segments = segments
        self.duration = Double(previousEnd) / 90_000
    }

    func titleTimestamp90k(_ source: Int64, at position: Int64) -> Int64? {
        guard position >= 0, position < (segments.last?.endByte ?? 0) else { return nil }
        var lower = 0, upper = segments.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if segments[mid].endByte <= position { lower = mid + 1 }
            else { upper = mid }
        }
        let segment = segments[lower]
        guard position >= segment.startByte else { return nil }
        // FFmpeg may already have unwrapped TS indices. Re-anchor to the closest tick
        // around MPLS IN_time; use the same offset for A/V/subtitle across a PlayItem.
        var delta = (source % wrap - segment.sourceIn) % wrap
        if delta < -wrap / 2 { delta += wrap }
        else if delta > wrap / 2 { delta -= wrap }
        return segment.startTicks + delta
    }
}
