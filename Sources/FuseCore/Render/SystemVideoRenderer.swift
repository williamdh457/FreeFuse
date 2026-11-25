import AVFoundation
import CFFmpeg
import CoreMedia
import Foundation

public enum RenderPreference: String, Codable, Sendable { case automatic, metal, system }

/// Compressed sample-buffer path. The caller may host displayLayer later; this type contains no window/UI logic.
public final class SystemVideoRenderer: @unchecked Sendable {
    public let displayLayer = AVSampleBufferDisplayLayer()
    private let clock: MasterClock
    private let input: PacketQueue
    private let timeBase: AVRational
    private let startTime: Double
    private let duration: Double
    private let codec: AVCodecID
    private let width: Int32, height: Int32
    private var configuration: Data
    private var format: CMVideoFormatDescription
    private var lengthSize: Int
    private let sourceAnnexB: Bool
    /// Square-pixel picture size, for hosts that place the layer themselves.
    public let displaySize: CGSize
    private let lock = NSLock()
    private var running = false
    private var thread: Thread?
    private var target: Double = 0
    private var endTime: Double = 0
    private var eof = false
    private var error: Error?
    private var serial = 0
    public var failure: Error? {
        lock.lock(); let value = error; lock.unlock()
        if let value { return value }
        return displayLayer.sampleBufferRenderer.status == .failed ?
            (displayLayer.sampleBufferRenderer.error ?? FFError(code: -1, context: "system video rejected samples")) : nil
    }
    public var reachedEOF: Bool { lock.lock(); defer { lock.unlock() }; return eof }
    public var enqueuedUntil: Double { lock.lock(); defer { lock.unlock() }; return endTime }
    public var bufferedAhead: Double { max(0, enqueuedUntil - clock.time) }
    public var inputSerial: Int { input.serial }
    func readyForPreroll(minimumSerial: Int, time: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return serial >= minimumSerial && (eof || endTime > time + 0.05)
    }

    init(demuxer: Demuxer, streamIndex: Int, clock: MasterClock) throws {
        self.clock = clock
        let stream = demuxer.stream(streamIndex).pointee
        let par = stream.codecpar.pointee
        codec = par.codec_id; width = par.width; height = par.height
        timeBase = stream.time_base
        startTime = demuxer.ctx!.pointee.start_time == AV_NOPTS ? 0 : Double(demuxer.ctx!.pointee.start_time) / Double(AV_TIME_BASE)
        duration = 1 / max(1, demuxer.info.streams[streamIndex].frameRate)
        configuration = par.extradata.map { Data(bytes: $0, count: Int(par.extradata_size)) } ?? Data()
        sourceAnnexB = configuration.first != 1
        let color = demuxer.info.streams[streamIndex].color
        let description = try CompressedVideoFormat.make(codec: codec, width: width, height: height, configuration: configuration, color: color)
        format = description.0; lengthSize = description.1
        if let dv = color.dolbyVision, [5, 8].contains(dv.profile), codec == AV_CODEC_ID_HEVC {
            // Annex-B (TS/raw) input has no hvcC; one is assembled from the in-band VPS/SPS/PPS before adding dvcC.
            format = try CompressedVideoFormat.makeDolbyVision(dv, width: width, height: height, configuration: configuration, color: color)
        }
        let sar = demuxer.info.streams[streamIndex].sampleAspect
        displaySize = CGSize(width: Double(width) * (sar > 0 ? sar : 1), height: Double(height))
        input = demuxer.queue(for: streamIndex)
        input.onFlush = { [weak self] serial in self?.flush(serial: serial) }
        clock.synchronizer.addRenderer(displayLayer.sampleBufferRenderer)
    }
    deinit { stop(); clock.synchronizer.removeRenderer(displayLayer.sampleBufferRenderer, at: .zero, completionHandler: nil) }
    public func start() {
        lock.lock(); running = true; lock.unlock()
        let thread = Thread { [weak self] in self?.loop() }; self.thread = thread; thread.name = "fusecore.system-video"; thread.start()
    }
    public func stop() {
        lock.lock(); running = false; lock.unlock(); input.abort()
        while let thread, thread.isExecuting { usleep(1000) }
        thread = nil; displayLayer.sampleBufferRenderer.flush()
    }
    func setSeekTarget(_ target: Double) { lock.lock(); self.target = target; lock.unlock() }
    private func flush(serial: Int) {
        lock.lock(); self.serial = serial; eof = false; endTime = 0
        displayLayer.sampleBufferRenderer.flush(); lock.unlock()
    }
    private func loop() {
        while true {
            lock.lock(); let active = running; lock.unlock(); if !active { return }
            guard let item = input.get(timeout: 0.05) else { continue }
            switch item {
            case .flush(let s): flush(serial: s)
            case .eof(let s): lock.lock(); if s == serial { eof = true }; lock.unlock()
            case .packet(let packet, let s):
                do { try enqueue(packet, serial: s) } catch { lock.lock(); self.error = error; lock.unlock(); return }
            }
        }
    }
    private func enqueue(_ packet: Packet, serial s: Int) throws {
        let p = packet.ptr.pointee
        guard let raw = p.data, p.size > 0 else { return }
        var extraSize = 0
        if let extra = av_packet_get_side_data(packet.ptr, AV_PKT_DATA_NEW_EXTRADATA, &extraSize), extraSize > 0,
           Data(bytes: extra, count: extraSize) != configuration {
            throw FFError(code: -1, context: "system video configuration changed; rebuild through Metal")
        }
        var data = Data(bytes: raw, count: Int(p.size))
        var hdr10Plus: Data?
        if codec == AV_CODEC_ID_H264 || codec == AV_CODEC_ID_HEVC {
            let units = try VideoBitstream.nalUnits(data, lengthSize: lengthSize, annexB: sourceAnnexB)
            let existing = try VideoBitstream.parameterSets(configuration, hevc: codec == AV_CODEC_ID_HEVC)
            for unit in units where !unit.isEmpty {
                if let key = VideoBitstream.parameterSetKey(unit, hevc: codec == AV_CODEC_ID_HEVC), existing[key] != unit {
                    throw FFError(code: -1, context: "system video parameter sets changed; rebuild through Metal")
                }
            }
            if codec == AV_CODEC_ID_HEVC { hdr10Plus = HDR10PlusMetadata.t35Payload(fromHEVC: units) }
            data = VideoBitstream.lengthPrefixed(units)
        }
        let pts = (seconds(p.pts != AV_NOPTS ? p.pts : p.dts, timeBase) ?? 0) - startTime
        let span = seconds(p.duration, timeBase).flatMap { $0 > 0 ? $0 : nil } ?? duration
        // Keep pre-roll compressed samples: reference pictures are required even before the seek target.
        var block: CMBlockBuffer?
        try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block), "system video buffer")
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: data.count) }
        var timing = CMSampleTimingInfo(duration: CMTime(seconds: span, preferredTimescale: 90000),
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 90000),
            decodeTimeStamp: seconds(p.dts, timeBase).map { CMTime(seconds: $0 - startTime, preferredTimescale: 90000) } ?? .invalid)
        var sample: CMSampleBuffer?; var size = data.count
        try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample), "system video sample")
        if let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary], let first = attachments.first {
            first[kCMSampleAttachmentKey_NotSync] = !packet.isKey
            if let hdr10Plus { first[kCMSampleAttachmentKey_HDR10PlusPerFrameData] = hdr10Plus as CFData }
            lock.lock(); let beforeTarget = pts + span <= target; lock.unlock()
            if beforeTarget { first[kCMSampleAttachmentKey_DoNotDisplay] = true }
        }
        while !displayLayer.sampleBufferRenderer.isReadyForMoreMediaData {
            lock.lock(); let active = running && serial == s; lock.unlock(); if !active { return }; usleep(5000)
            if displayLayer.sampleBufferRenderer.status == .failed { throw displayLayer.sampleBufferRenderer.error ?? FFError(code: -1, context: "system video failed") }
        }
        lock.lock(); defer { lock.unlock() }
        guard running, serial == s, let sample else { return }
        displayLayer.sampleBufferRenderer.enqueue(sample); endTime = max(endTime, pts + span)
    }
}
