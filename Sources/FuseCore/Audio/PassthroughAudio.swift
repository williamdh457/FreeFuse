import AVFoundation
import CFFmpeg
import CoreMedia
import Foundation

/// Sends compressed AC-3 / E-AC-3 packets straight to AVSampleBufferAudioRenderer (no decoding), so the system
/// renders Dolby Digital Plus — including Atmos (JOC) as spatial audio on AirPods / HDMI. Infuse: FCPassthroughAudioDecoder.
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

    public init(demuxer: Demuxer, streamIndex: Int) throws {
        self.streamIndex = streamIndex
        let st = demuxer.stream(streamIndex)
        let par = st.pointee.codecpar.pointee
        timeBase = st.pointee.time_base
        let fs = demuxer.ctx!.pointee.start_time
        startTime = fs == AV_NOPTS ? 0 : Double(fs) / Double(AV_TIME_BASE)
        formatID = par.codec_id == AV_CODEC_ID_EAC3 ? kAudioFormatEnhancedAC3 : kAudioFormatAC3
        codecName = par.codec_id == AV_CODEC_ID_EAC3 ? "eac3 (passthrough)" : "ac3 (passthrough)"
        sampleRate = Int(par.sample_rate); channels = Int(par.ch_layout.nb_channels)
        isAtmos = par.profile == 30 /* AV_PROFILE_EAC3_DDP_ATMOS */
        input = demuxer.queue(for: streamIndex)
        input.onFlush = { [weak self] s in self?.output.flush(serial: s) }
        var asbd = AudioStreamBasicDescription(mSampleRate: Float64(sampleRate), mFormatID: formatID, mFormatFlags: 0,
                                               mBytesPerPacket: 0, mFramesPerPacket: 1536, mBytesPerFrame: 0,
                                               mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 0, mReserved: 0)
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                             magicCookie: nil, extensions: nil, formatDescriptionOut: &formatDesc) == noErr else {
            throw FFError(code: -1, context: "passthrough format")
        }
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
                lock.lock(); let target = dropBefore; lock.unlock()
                if let target { if pts + 0.032 < target { continue }; lock.lock(); dropBefore = nil; lock.unlock() }
                output.put(sb, serial: s)
            }
        }
    }

    private func sampleBuffer(_ p: Packet) -> CMSampleBuffer? {
        let pkt = p.ptr.pointee
        guard pkt.size > 0, let data = pkt.data, let fd = formatDesc else { return nil }
        var block: CMBlockBuffer?
        let len = Int(pkt.size)
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: len, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: len, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: len)
        var desc = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(len))
        let pts = (seconds(pkt.pts != AV_NOPTS ? pkt.pts : pkt.dts, timeBase) ?? 0) - startTime
        var sb: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fd, sampleCount: 1,
                                                             presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: CMTimeScale(sampleRate)),
                                                             packetDescriptions: &desc, sampleBufferOut: &sb)
        return sb
    }
}
