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
    private let width: Int32
    private let height: Int32
    private let lock = NSLock()
    private var buffers: [Double: CVPixelBuffer] = [:]
    private var generation = 0
    private var disabled = false

    init(blWidth: Int32, blHeight: Int32) {
        self.width = max(1, blWidth / 2)
        self.height = max(1, blHeight / 2)
    }

    deinit { invalidate() }

    /// Strips the 2-byte UNSPEC63 header (`0x7E, 0x01` or any 2 header bytes) from a Dolby Vision EL NAL unit.
    static func unwrapUNSPEC63(_ unit: Data) -> Data? {
        guard unit.count > 2, ((unit[0] >> 1) & 63) == 63 else { return nil }
        return Data(unit.dropFirst(2))
    }

    func reset() {
        invalidate()
        lock.lock()
        disabled = false
        lock.unlock()
    }

    func invalidate() {
        lock.lock()
        generation += 1
        let s = session
        session = nil
        format = nil
        parameterSets.removeAll()
        buffers.removeAll()
        lock.unlock()
        if let s {
            VTDecompressionSessionWaitForAsynchronousFrames(s)
            VTDecompressionSessionInvalidate(s)
        }
    }

    func waitForPending() {
        lock.lock()
        let s = session
        lock.unlock()
        if let s { VTDecompressionSessionWaitForAsynchronousFrames(s) }
    }

    func submit(elUnits: [Data], pts: Double, duration: Double) {
        guard !elUnits.isEmpty else { return }
        lock.lock()
        let isDisabled = disabled
        lock.unlock()
        guard !isDisabled else { return }

        var changed = false
        for unit in elUnits {
            if let key = VideoBitstream.parameterSetKey(unit, hevc: true), parameterSets[key] != unit {
                parameterSets[key] = unit
                changed = true
            }
        }
        let requiredTypes = [32, 33, 34]
        if changed && requiredTypes.allSatisfy({ t in parameterSets.keys.contains { $0 >> 16 == t } }) {
            let config = parameterSets.keys.sorted().reduce(into: Data()) {
                $0.append(contentsOf: [0, 0, 0, 1])
                $0.append(parameterSets[$1]!)
            }
            if let next = try? CompressedVideoFormat.make(codec: AV_CODEC_ID_HEVC, width: width, height: height, configuration: config).0 {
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

        lock.lock()
        let gen = generation
        lock.unlock()

        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, timestamp, _ in
            guard let self, status == noErr, let image else { return }
            let resolvedPTS = timestamp.isValid ? timestamp.seconds : pts
            self.lock.lock()
            defer { self.lock.unlock() }
            guard self.generation == gen else { return }
            self.buffers[resolvedPTS] = image
            if self.buffers.count > 24 {
                let overflow = self.buffers.count - 24
                for key in self.buffers.keys.sorted().prefix(overflow) {
                    self.buffers.removeValue(forKey: key)
                }
            }
        }
        if status != noErr && status != kVTVideoDecoderReferenceMissingErr {
            NSLog("FuseCore: DV EL decode error %d, continuing with BL+RPU", status)
        }
    }

    func takeMatching(pts: Double, tolerance: Double = 0.004) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        var bestKey: Double?
        var bestDelta = Double.greatestFiniteMagnitude
        for key in buffers.keys {
            let delta = abs(key - pts)
            if delta <= tolerance && delta < bestDelta {
                bestDelta = delta
                bestKey = key
            }
        }
        // Prune stale buffers well behind the current playback PTS
        for key in buffers.keys where key < pts - 0.5 {
            buffers.removeValue(forKey: key)
        }
        guard let matched = bestKey else { return nil }
        return buffers.removeValue(forKey: matched)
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
