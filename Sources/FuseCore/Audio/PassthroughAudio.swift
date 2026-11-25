import AVFoundation
import CFFmpeg
import CoreMedia
import Foundation

/// Sends AC-3/E-AC-3 to the system renderer, or TrueHD MAT to an exclusive HDMI output.
public final class PassthroughAudio: @unchecked Sendable {
    public static func canPassthrough(codec: AVCodecID) -> Bool { codec == AV_CODEC_ID_EAC3 || codec == AV_CODEC_ID_AC3 }

    public let streamIndex: Int
    public let output = FrameQueue<CMSampleBuffer>(capacity: 64)
    private let input: PacketQueue
    private let timeBase: AVRational
    private let startTime: Double
    private var formatDesc: CMAudioFormatDescription?
    private let formatID: AudioFormatID
    private let sampleRate: Int, channels: Int
    private let framesPerPacket: UInt32
    private let codecParameters: UnsafePointer<AVCodecParameters>
    let hdmiOutput: HDMITrueHDOutput?
    private var thread: Thread?
    private let lifecycleLock = NSLock()
    private var storedRunning = false
    private var running: Bool {
        get { lifecycleLock.lock(); defer { lifecycleLock.unlock() }; return storedRunning }
        set { lifecycleLock.lock(); storedRunning = newValue; lifecycleLock.unlock() }
    }
    private var serial = 0
    private let lock = NSLock()
    private var pendingTarget: (t: Double, minSerial: Int)?
    private var dropBefore: Double?
    public var inputSerial: Int { input.serial }
    public let codecName: String
    public var isAtmos = false
    private var storedFailure: Error?
    public var failure: Error? { lock.lock(); defer { lock.unlock() }; return storedFailure }
    private func recordFailure(_ error: Error) { lock.lock(); storedFailure = error; lock.unlock() }

    public convenience init(demuxer: Demuxer, streamIndex: Int) throws {
        try self.init(demuxer: demuxer, streamIndex: streamIndex, hdmiOutput: nil)
    }

    init(demuxer: Demuxer, streamIndex: Int, hdmiOutput: HDMITrueHDOutput?) throws {
        self.streamIndex = streamIndex
        self.hdmiOutput = hdmiOutput
        let st = demuxer.stream(streamIndex)
        codecParameters = UnsafePointer(st.pointee.codecpar)
        let par = st.pointee.codecpar.pointee
        timeBase = st.pointee.time_base
        let fs = demuxer.ctx!.pointee.start_time
        startTime = fs == AV_NOPTS ? 0 : Double(fs) / Double(AV_TIME_BASE)
        formatID = par.codec_id == AV_CODEC_ID_EAC3 ? kAudioFormatEnhancedAC3 : kAudioFormatAC3
        codecName = hdmiOutput.map { $0.codec == .dtsHD ? "dts-hd (HDMI)" : "truehd (HDMI MAT)" }
            ?? (par.codec_id == AV_CODEC_ID_EAC3 ? "eac3 (passthrough)" : "ac3 (passthrough)")
        sampleRate = Int(par.sample_rate) > 0 ? Int(par.sample_rate) : 48000
        channels = max(1, Int(par.ch_layout.nb_channels))
        isAtmos = par.profile == AV_PROFILE_EAC3_DDP_ATMOS || par.profile == AV_PROFILE_TRUEHD_ATMOS
        // AC-3 is fixed 1536 samples/frame. E-AC-3 packets can carry 256/512/768/1536 samples depending on numblkscod:
        // Core Media only honors `mVariableFramesInPacket` when ASBD `mFramesPerPacket == 0`!
        let parFrameSize = Int(par.frame_size)
        if par.codec_id == AV_CODEC_ID_EAC3 && [256, 512, 768, 1536].contains(parFrameSize) {
            framesPerPacket = UInt32(parFrameSize)
        } else {
            framesPerPacket = 1536
        }
        input = demuxer.queue(for: streamIndex)
        serial = input.serial
        if let hdmiOutput {
            input.onFlush = { [weak ring = hdmiOutput.ring] s in ring?.flush(serial: s) }
            return
        }
        input.onFlush = { [weak self] s in self?.output.flush(serial: s) }
        let asbdFramesPerPacket: UInt32 = (formatID == kAudioFormatEnhancedAC3) ? 0 : 1536
        var asbd = AudioStreamBasicDescription(mSampleRate: Float64(sampleRate), mFormatID: formatID, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: asbdFramesPerPacket, mBytesPerFrame: 0,
                                               mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        // Supply container dec3/dac3 magic cookie when present (improves Atmos/channel detection on macOS),
        // falling back cleanly to cookie-less description if CoreAudio rejects container-specific extradata.
        var created: OSStatus = -1
        if let extra = par.extradata, par.extradata_size > 0, par.extradata_size <= 4096 {
            created = CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                                     magicCookieSize: Int(par.extradata_size), magicCookie: extra,
                                                     extensions: nil, formatDescriptionOut: &formatDesc)
        }
        if created != noErr || formatDesc == nil {
            guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                                 magicCookie: nil, extensions: nil, formatDescriptionOut: &formatDesc) == noErr else {
                throw FFError(code: -1, context: "passthrough format")
            }
        }
    }

    /// Parses ETSI TS 102 366 E-AC-3 syncframe headers to determine exact PCM samples per packet
    /// across single, dependent-substream (Atmos JOC), or aggregated syncframe packets.
    static func parseEAC3PacketFrameCount(_ data: UnsafePointer<UInt8>, length: Int) -> UInt32? {
        guard length >= 6 else { return nil }
        var offset = 0
        var totalSamples: UInt32 = 0
        let blockTable: [UInt32] = [1, 2, 3, 6]
        while offset + 6 <= length {
            guard data[offset] == 0x0B && data[offset + 1] == 0x77 else { break }
            let bsid = (data[offset + 5] >> 3) & 0x1F
            if bsid <= 10 {
                // Core AC-3 frame: fixed 6 blocks = 1536 samples
                totalSamples += 1536
                break
            }
            // E-AC-3 (bsid 11..16): strmtyp = bits 0..1 of byte 2; frmsiz = bits 5..15 of bytes 2..3 (16-bit words minus 1)
            let strmtyp = (data[offset + 2] >> 6) & 0x03
            let frmsizWords = (Int(data[offset + 2] & 0x07) << 8) | Int(data[offset + 3])
            let frameBytes = (frmsizWords + 1) * 2
            guard frameBytes >= 6, offset + frameBytes <= length else { break }
            // Dependent substreams (strmtyp == 1) share the same temporal span as their preceding independent substream.
            if strmtyp != 1 {
                let fscod = (data[offset + 4] >> 6) & 0x03
                let numblkscod = fscod == 3 ? 3 : Int((data[offset + 4] >> 4) & 0x03)
                totalSamples += blockTable[numblkscod] * 256
            }
            offset += frameBytes
        }
        return totalSamples > 0 ? totalSamples : nil
    }

    deinit { stop() }

    public func start() {
        running = true
        let t = Thread { [weak self] in self?.loop() }
        t.name = "fusecore.passthrough"; thread = t; t.start()
    }

    public func stop() {
        running = false; output.abort()
        while let t = thread, t !== Thread.current, t.isExecuting { usleep(1000) }
        thread = nil
    }

    public func setSeekTarget(_ t: Double?, minSerial: Int) { lock.lock(); pendingTarget = t.map { ($0, minSerial) }; lock.unlock() }

    private func loop() {
        if let hdmiOutput {
            do { try muxBitstream(into: hdmiOutput.ring, codec: hdmiOutput.codec) }
            catch { recordFailure(error); hdmiOutput.ring.invalidate() }
            return
        }
        while running {
            guard let item = input.get(timeout: 0.1) else { continue }
            switch item {
            case .flush(let s):
                lock.lock(); if let p = pendingTarget, s >= p.minSerial { dropBefore = p.t; pendingTarget = nil } else { dropBefore = nil }; lock.unlock()
                serial = s; output.flush(serial: s)
            case .eof(let s): if s == serial { output.putEOF(serial: s) }
            case .packet(let p, let s):
                guard s == serial, let sb = sampleBuffer(p) else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sb).seconds
                let dur = CMSampleBufferGetDuration(sb).seconds
                let span = (dur.isFinite && dur > 0) ? dur : Double(framesPerPacket) / Double(sampleRate)
                lock.lock(); let target = dropBefore; lock.unlock()
                if let target { if pts + span < target { continue }; lock.lock(); dropBefore = nil; lock.unlock() }
                output.put(sb, serial: s)
            }
        }
    }

    private func muxBitstream(into ring: HDMITrueHDRing, codec: HDMICompressedCodec) throws {
        var muxer = try IEC61937Muxer(parameters: codecParameters)
        var burstPTS: Double?
        var emittedBurst = false
        let label = codec == .dtsHD ? "DTS-HD" : "TrueHD"
        while running, !ring.invalid {
            guard let item = input.get(timeout: 0.05) else { continue }
            switch item {
            case .flush(let s):
                lock.lock()
                if let pendingTarget, s >= pendingTarget.minSerial { dropBefore = pendingTarget.t; self.pendingTarget = nil }
                else { dropBefore = nil }
                lock.unlock()
                serial = s; ring.flush(serial: s); burstPTS = nil; emittedBurst = false
                muxer = try IEC61937Muxer(parameters: codecParameters)
            case .eof(let s):
                guard s == serial, s == input.serial else { continue }
                if !emittedBurst, dropBefore == nil {
                    throw FFError(code: -1, context: "\(label) stream ended before producing a complete IEC 61937 burst")
                }
                ring.finish(serial: s)
            case .packet(let packet, let s):
                guard s == serial, s == input.serial else { continue }
                let pkt = packet.ptr.pointee
                let pts = seconds(pkt.pts == AV_NOPTS ? pkt.dts : pkt.pts, timeBase).map { $0 - startTime }
                let burst = try muxer.write(packet)
                if burstPTS == nil, (codec == .dtsHD || muxer.isSynchronized) { burstPTS = pts }
                guard let burst else { continue }
                let burstDuration = Double(burst.bytes.count) / (4.0 * HDMITrueHDFormat.rate)
                guard let start = burstPTS, start.isFinite,
                      pts.map({ abs($0 - start) < 0.5 }) ?? true else {
                    throw FFError(code: -1, context: "\(label) IEC 61937 timestamps are discontinuous")
                }
                burstPTS = start + burstDuration
                if let target = dropBefore, start + burstDuration < target { continue }
                dropBefore = nil
                emittedBurst = true
                while running, !ring.invalid, input.serial == s,
                      !ring.enqueue(burst, pts: start, serial: s) { Thread.sleep(forTimeInterval: 0.005) }
            }
        }
    }

    private func sampleBuffer(_ p: Packet) -> CMSampleBuffer? {
        let pkt = p.ptr.pointee
        guard pkt.size > 0, let data = pkt.data, let fd = formatDesc else { return nil }
        var block: CMBlockBuffer?
        let len = Int(pkt.size)
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: len, blockAllocator: nil, customBlockSource: nil,
                                                             offsetToData: 0, dataLength: len, flags: 0, blockBufferOut: &block)
        guard blockStatus == noErr, let block else {
            recordFailure(FFError(code: blockStatus, context: "passthrough block buffer"))
            return nil
        }
        let copyStatus = CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: len)
        guard copyStatus == noErr else {
            recordFailure(FFError(code: copyStatus, context: "passthrough copy bytes"))
            return nil
        }
        var varFrames: UInt32 = 0
        if formatID == kAudioFormatEnhancedAC3 {
            if let parsed = Self.parseEAC3PacketFrameCount(data, length: len) {
                varFrames = parsed
            } else if let pktDur = seconds(pkt.duration, timeBase), pktDur > 0 {
                let samples = Int((pktDur * Double(sampleRate)).rounded())
                varFrames = [256, 512, 768, 1536].contains(samples) ? UInt32(samples) : framesPerPacket
            } else {
                varFrames = framesPerPacket
            }
        }
        var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: varFrames, mDataByteSize: UInt32(len))
        let pts = (seconds(pkt.pts != AV_NOPTS ? pkt.pts : pkt.dts, timeBase) ?? 0) - startTime
        var sb: CMSampleBuffer?
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: 1,
                                                                            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: CMTimeScale(sampleRate)),
                                                                            packetDescriptions: &desc, sampleBufferOut: &sb)
        guard sbStatus == noErr, let sb else {
            recordFailure(FFError(code: sbStatus, context: "passthrough sample buffer"))
            return nil
        }
        return sb
    }
}
