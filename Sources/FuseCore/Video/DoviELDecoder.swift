import CFFmpeg
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Decodes Dolby Vision Profile 7 Enhancement Layer (UNSPEC63-wrapped HEVC) in a secondary VTDecompressionSession.
final class DoviELDecoder {
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Int: Data] = [:]
    private let blWidthFallback: Int32
    private let blHeightFallback: Int32
    private let condition = NSCondition()
    private var buffers: [(pts: Double, gen: Int, buffer: CVPixelBuffer)] = []
    private var pendingCount = 0
    private var generation = 0
    private var disabled = false
    private var _enabled = true

    var enabled: Bool {
        get { condition.lock(); defer { condition.unlock() }; return _enabled }
        set { condition.lock(); _enabled = newValue; condition.broadcast(); condition.unlock() }
    }

    var currentGeneration: Int {
        condition.lock(); defer { condition.unlock() }
        return generation
    }

    var cachedParameterSetCount: Int {
        condition.lock(); defer { condition.unlock() }
        return parameterSets.count
    }

    init(blWidth: Int32, blHeight: Int32) {
        self.blWidthFallback = max(1, blWidth / 2)
        self.blHeightFallback = max(1, blHeight / 2)
    }

    deinit { invalidate() }

    /// Strips the 2-byte UNSPEC63 header (`0x7E, 0x01` or any 2 header bytes) from a Dolby Vision EL NAL unit.
    static func unwrapUNSPEC63(_ unit: Data) -> Data? {
        guard unit.count > 2, ((unit[0] >> 1) & 63) == 63 else { return nil }
        return Data(unit.dropFirst(2))
    }

    /// Resets playback state on seek while preserving parsed VPS/SPS/PPS `parameterSets`
    /// so EL decoding resumes immediately after seek without waiting for new parameter sets.
    func reset() {
        condition.lock()
        generation += 1
        let s = session
        session = nil
        buffers.removeAll()
        pendingCount = 0
        disabled = false
        condition.broadcast()
        condition.unlock()
        if let s {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
        }
    }

    /// Full teardown on stream switch, format change, or close; clears cached `parameterSets`.
    func invalidate() {
        condition.lock()
        generation += 1
        let s = session
        session = nil
        format = nil
        parameterSets.removeAll()
        buffers.removeAll()
        pendingCount = 0
        condition.broadcast()
        condition.unlock()
        if let s {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
        }
    }

    func waitForPending() {
        condition.lock()
        let s = session
        condition.unlock()
        if let s { VTDecompressionSessionWaitForAsynchronousFrames(s) }
        condition.lock()
        let deadline = Date().addingTimeInterval(0.05)
        while pendingCount > 0 && Date() < deadline {
            condition.wait(until: deadline)
        }
        condition.unlock()
    }

    func submit(elUnits: [Data], pts: Double, duration: Double, generation externalGeneration: Int? = nil) {
        guard !elUnits.isEmpty else { return }
        condition.lock()
        let active = _enabled && !disabled
        if let externalGeneration, externalGeneration > generation {
            generation = externalGeneration
            buffers.removeAll { $0.gen != generation }
        }
        condition.unlock()
        guard active else { return }

        var changed = false
        condition.lock()
        for unit in elUnits {
            if let key = VideoBitstream.parameterSetKey(unit, hevc: true), parameterSets[key] != unit {
                parameterSets[key] = unit
                changed = true
            }
        }
        let hasAllPS = [32, 33, 34].allSatisfy { t in parameterSets.keys.contains { $0 >> 16 == t } }
        let needsSession = session == nil || format == nil
        condition.unlock()

        if (changed || needsSession) && hasAllPS {
            if let next = makeFormatDescription() {
                if let current = session, VTDecompressionSessionCanAcceptFormatDescription(current, formatDescription: next) {
                    format = next
                } else {
                    if let current = session {
                        VTDecompressionSessionWaitForAsynchronousFrames(current)
                        VTDecompressionSessionInvalidate(current)
                        session = nil
                    }
                    format = next
                    createSession(for: next)
                }
            }
        }

        guard let session, let format else { return }
        let vclUnits = elUnits.filter {
            guard let first = $0.first else { return false }
            let t = Int((first >> 1) & 63)
            return !(32...34).contains(t)
        }
        guard !vclUnits.isEmpty else { return }
        let payload = VideoBitstream.lengthPrefixed(vclUnits)
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: payload.count,
                                                 blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: payload.count, flags: 0, blockBufferOut: &block) == noErr,
              let block else { return }
        payload.withUnsafeBytes {
            _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: payload.count)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: duration, preferredTimescale: 90000),
                                        presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 90000),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        var size = payload.count
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let sample else { return }

        condition.lock()
        let gen = externalGeneration ?? generation
        pendingCount += 1
        condition.unlock()

        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, timestamp, _ in
            guard let self else { return }
            let resolvedPTS = timestamp.isValid ? timestamp.seconds : pts
            self.condition.lock()
            defer {
                self.condition.broadcast()
                self.condition.unlock()
            }
            self.pendingCount = max(0, self.pendingCount - 1)
            guard status == noErr, let image, self.generation == gen else { return }
            self.buffers.append((pts: resolvedPTS, gen: gen, buffer: image))
            self.buffers.sort { $0.pts < $1.pts }
            if self.buffers.count > 24 {
                self.buffers.removeFirst(self.buffers.count - 24)
            }
        }
        if status != noErr {
            condition.lock()
            pendingCount = max(0, pendingCount - 1)
            condition.broadcast()
            condition.unlock()
            if status != kVTVideoDecoderReferenceMissingErr {
                NSLog("FuseCore: DV EL decode error %d, continuing with BL+RPU", status)
            }
        }
    }

    /// Strict `(generation, pts)` pairing: only returns an EL buffer belonging to `expectedGeneration`
    /// (defaulting to the decoder's current generation) within `tolerance` seconds of `pts`.
    func takeMatching(pts: Double, generation expectedGeneration: Int? = nil, tolerance: Double = 0.004, timeoutMs: Int = 12) -> CVPixelBuffer? {
        condition.lock()
        defer { condition.unlock() }
        guard _enabled, !disabled else { return nil }
        let targetGen = expectedGeneration ?? generation
        let deadline = Date().addingTimeInterval(Double(max(0, timeoutMs)) / 1000.0)
        while true {
            // Prune stale buffers well behind the current playback PTS or from older generations
            buffers.removeAll { $0.gen < targetGen || ($0.gen == targetGen && $0.pts < pts - 0.5) }
            if let idx = bestMatchIndex(for: pts, generation: targetGen, tolerance: tolerance) {
                return buffers.remove(at: idx).buffer
            }
            if timeoutMs <= 0 || pendingCount == 0 || Date() >= deadline {
                return nil
            }
            condition.wait(until: deadline)
        }
    }

    func storeDecodedBufferForTesting(_ buffer: CVPixelBuffer, pts: Double, generation gen: Int) {
        condition.lock()
        buffers.append((pts: pts, gen: gen, buffer: buffer))
        buffers.sort { $0.pts < $1.pts }
        condition.broadcast()
        condition.unlock()
    }

    private func bestMatchIndex(for pts: Double, generation targetGen: Int, tolerance: Double) -> Int? {
        var bestIdx: Int?
        var bestDelta = Double.greatestFiniteMagnitude
        for (idx, entry) in buffers.enumerated() where entry.gen == targetGen {
            let delta = abs(entry.pts - pts)
            if delta <= tolerance && delta < bestDelta {
                bestDelta = delta
                bestIdx = idx
            }
        }
        return bestIdx
    }

    private func makeFormatDescription() -> CMVideoFormatDescription? {
        let psList = parameterSets.keys.sorted().compactMap { parameterSets[$0] }
        guard !psList.isEmpty else { return nil }
        var desc: CMVideoFormatDescription?
        var pointers: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        pointers.reserveCapacity(psList.count)
        sizes.reserveCapacity(psList.count)
        func collect(_ idx: Int) -> OSStatus {
            if idx == psList.count {
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: psList.count,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    extensions: nil,
                    formatDescriptionOut: &desc
                )
            }
            return psList[idx].withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                pointers.append(base)
                sizes.append(psList[idx].count)
                return collect(idx + 1)
            }
        }
        if collect(0) == noErr, let desc {
            return desc
        }
        let config = psList.reduce(into: Data()) {
            $0.append(contentsOf: [0, 0, 0, 1])
            $0.append($1)
        }
        return try? CompressedVideoFormat.make(codec: AV_CODEC_ID_HEVC, width: blWidthFallback, height: blHeightFallback, configuration: config).0
    }

    private func createSession(for desc: CMVideoFormatDescription) {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        // Prefer hardware acceleration, fall back to software VT if hardware EL is unavailable
        let hwSpec = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true] as CFDictionary
        var s: VTDecompressionSession?
        var result = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: desc,
                                                  decoderSpecification: hwSpec, imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &s)
        if result != noErr || s == nil {
            result = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: desc,
                                                  decoderSpecification: nil, imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &s)
        }
        if result == noErr, let s {
            session = s
        } else {
            NSLog("FuseCore: DV EL VT session unsupported (%d), falling back to BL+RPU", result)
            disabled = true
        }
    }
}
