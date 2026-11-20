import Foundation

/// TrueHD can produce 40-sample frames (1200 buffers/second at 48 kHz). Submit contiguous PCM in practical
/// renderer-sized blocks instead. Keeps sample values/order and never joins across a discontinuity or serial.
struct PCMFrameBatcher {
    private var pending = Data()
    private var template: AudioFrame?
    private var pts: Double = 0
    private let blockSamples = 1024

    mutating func reset() { pending.removeAll(keepingCapacity: false); template = nil }

    mutating func append(_ frame: AudioFrame) throws -> [AudioFrame] {
        try AudioSampleBufferBuilder.validate(frame)
        var ready: [AudioFrame] = []
        if let old = template {
            let expected = pts + Double(pending.count / (4 * old.channels)) / Double(old.sampleRate)
            if old.serial != frame.serial || old.sampleRate != frame.sampleRate || old.channels != frame.channels
                || old.channelLabels != frame.channelLabels || abs(expected - frame.pts) > 1.1 / Double(old.sampleRate) {
                if let tail = finish() { ready.append(tail) }
            }
        }
        if template == nil { template = frame; pts = frame.pts }
        pending.append(frame.data)
        let size = blockSamples * frame.channels * 4
        while pending.count >= size {
            let bytes = Data(pending.prefix(size)); pending.removeFirst(size)
            ready.append(AudioFrame(data: bytes, sampleRate: frame.sampleRate, channels: frame.channels,
                pts: pts, serial: frame.serial, channelLabels: frame.channelLabels))
            pts += Double(blockSamples) / Double(frame.sampleRate)
        }
        // Keep the timestamp even with no remainder: consecutive tiny frames must use one sample timeline.
        return ready
    }

    mutating func finish() -> AudioFrame? {
        defer { reset() }
        guard let frame = template, !pending.isEmpty else { return nil }
        return AudioFrame(data: pending, sampleRate: frame.sampleRate, channels: frame.channels,
            pts: pts, serial: frame.serial, channelLabels: frame.channelLabels)
    }
}
