import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

public struct AudioOutputDiagnostics: Sendable, Codable {
    public var generation = 0
    public var serial = 0
    public var mode = "detached"
    public var buffersEnqueued = 0
    public var emptyQueueCount = 0
    public var automaticFlushes = 0
    public var configurationChanges = 0
    public var sampleRate = 0
    public var channels = 0
    public var channelLabels: [UInt32] = []
    public var lastPTS: Double?
    public var enqueuedUntil: Double = 0
    public var lastPeak: Float = 0
    public var lastRMS: Float = 0
    public var rendererStatus = 0
    public var clockTime: Double = 0
    public var volume: Float = 1
    public var muted = false
    public var hasSufficientMediaData = false
    public var error: String?
    public var recoveryPending = false
    public var outputDeviceUID: String?
    public var spatialAudioMode: String = SpatialAudioMode.automatic.rawValue
    public var spatialAudioRoute: String = "inactive"
}

public struct AudioOutputRecovery: Sendable {
    public let generation: Int
    public let reason: String
}

/// All renderer mutations and feed callbacks share one queue. No callback synchronously enters the engine.
public final class AudioOutput: @unchecked Sendable {
    public private(set) var renderer = AVSampleBufferAudioRenderer()
    private let clock: MasterClock
    private let feedQueue = DispatchQueue(label: "fusecore.audio.feed", qos: .userInteractive)
    private let feedKey = DispatchSpecificKey<Bool>()
    private var source: FrameQueue<AudioFrame>?
    private var sbSource: FrameQueue<CMSampleBuffer>?
    private var hdmi: HDMITrueHDRing?
    private var builder = AudioSampleBufferBuilder()
    private var batcher = PCMFrameBatcher()
    private var serial = 0
    private var generation = 0
    private var requesting = false
    private var added = false
    private var reachedEnd = false
    private var stats = AudioOutputDiagnostics()
    private var storedFailure: Error?
    private var recoveryPending = false
    private var storedDelay: Double = 0
    private var storedOutputDeviceUID: String?
    private var storedSpatialAudioMode: SpatialAudioMode = .automatic
    private var storedHeadphoneSurround: HeadphoneSurroundMode = .off
    private var cachedSpatialCapabilities: SpatialAudioDeviceCapabilities?
    private var spatialRouteKey = ""
    private var tap: (@Sendable (AudioFrame) -> Void)?
    private var recovery: ((AudioOutputRecovery) -> Void)?
    private var deviceChange: (() -> Void)?
    private var routeMonitor: AudioRouteMonitor?
    private var observers: [NSObjectProtocol] = []

    private func sync<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: feedKey) == true { return try body() }
        return try feedQueue.sync(execute: body)
    }

    public var failure: Error? { sync {
        if let hdmi {
            return hdmi.invalid ? FFError(code: -1, context: "Exclusive HDMI MAT route changed or failed") : nil
        }
        return storedFailure ?? (renderer.status == .failed ? (renderer.error ?? FFError(code: -1, context: "audio renderer failed")) : nil)
    } }
    public var onOutputDeviceChange: (() -> Void)? { get { sync { deviceChange } } set { sync { deviceChange = newValue } } }
    public var onRecoveryRequest: ((AudioOutputRecovery) -> Void)? { get { sync { recovery } } set { sync { recovery = newValue } } }
    public var outputDeviceUID: String? {
        get { sync { storedOutputDeviceUID } }
        set {
            let normalized = newValue?.isEmpty == true ? nil : newValue
            sync {
                guard storedOutputDeviceUID != normalized else { return }
                storedOutputDeviceUID = normalized
                if let normalized {
                    renderer.audioOutputDeviceUniqueID = normalized
                } else if renderer.audioOutputDeviceUniqueID != nil {
                    replaceRendererForDefaultDeviceLocked()
                }
                routeMonitor?.setTargetDeviceUID(normalized)
                applySpatializationLocked()
            }
        }
    }
    public var spatialAudioMode: SpatialAudioMode {
        get { sync { storedSpatialAudioMode } }
        set {
            sync {
                guard storedSpatialAudioMode != newValue else { return }
                storedSpatialAudioMode = newValue
                applySpatializationLocked()
            }
        }
    }
    public var headphoneSurroundMode: HeadphoneSurroundMode {
        get { sync { storedHeadphoneSurround } }
        set {
            sync {
                guard storedHeadphoneSurround != newValue else { return }
                storedHeadphoneSurround = newValue
                applySpatializationLocked()
            }
        }
    }
    /// Receives PCM exactly as submitted, before the system applies volume/downmix/spatialization.
    public var pcmTap: (@Sendable (AudioFrame) -> Void)? { get { sync { tap } } set { sync { tap = newValue } } }
    public var delay: Double { get { sync { storedDelay } } set { sync { if newValue.isFinite { storedDelay = min(3600, max(-3600, newValue)) } } } }
    public var preservePitch: Bool {
        get { sync { renderer.audioTimePitchAlgorithm == .timeDomain } }
        set { sync { renderer.audioTimePitchAlgorithm = newValue ? .timeDomain : .varispeed } }
    }
    static var isSilentTestEnvironment: Bool {
        ProcessInfo.processInfo.environment["FC_SILENT_TEST"] == "1"
    }

    private func applySilentGateIfNeeded() {
        if Self.isSilentTestEnvironment {
            renderer.isMuted = true
            renderer.volume = 0
        }
    }

    public var volume: Float {
        get { sync { renderer.volume } }
        set {
            sync {
                if Self.isSilentTestEnvironment {
                    renderer.isMuted = true
                    renderer.volume = 0
                } else {
                    renderer.volume = newValue.isFinite ? min(1, max(0, newValue)) : 1
                }
            }
        }
    }
    public var muted: Bool {
        get { sync { renderer.isMuted } }
        set {
            sync {
                if Self.isSilentTestEnvironment {
                    renderer.isMuted = true
                    renderer.volume = 0
                } else {
                    renderer.isMuted = newValue
                }
            }
        }
    }
    public var enqueuedUntil: Double { sync { hdmi?.snapshot().end ?? stats.enqueuedUntil } }
    public var reachedEOF: Bool { sync { hdmi?.snapshot().eof ?? reachedEnd } }
    public var bufferedAhead: Double { max(0, enqueuedUntil - clock.time) }
    func readyForPreroll(minimumSerial: Int, time: Double) -> Bool { sync {
        if let hdmi {
            let queue = hdmi.snapshot()
            return queue.serial >= minimumSerial && (queue.count >= 10 || queue.eof)
        }
        guard serial >= minimumSerial else { return false }
        return reachedEnd || (stats.lastPTS != nil && stats.enqueuedUntil >= time + 0.2)
    } }
    public var diagnostics: AudioOutputDiagnostics { sync {
        var value = stats
        value.generation = generation; value.serial = serial; value.rendererStatus = renderer.status.rawValue
        value.clockTime = clock.time; value.volume = renderer.volume; value.muted = renderer.isMuted
        value.hasSufficientMediaData = renderer.hasSufficientMediaDataForReliablePlaybackStart
        value.error = failure.map(String.init(describing:)); value.recoveryPending = recoveryPending
        value.outputDeviceUID = storedOutputDeviceUID
        value.spatialAudioMode = storedSpatialAudioMode.rawValue
        if let hdmi {
            let queue = hdmi.snapshot()
            value.serial = queue.serial; value.buffersEnqueued = queue.written; value.enqueuedUntil = queue.end
            value.sampleRate = Int(HDMITrueHDFormat.rate); value.channels = 2
            value.hasSufficientMediaData = queue.count >= 10 || queue.eof
        }
        return value
    } }

    public init(clock: MasterClock) {
        self.clock = clock
        feedQueue.setSpecific(key: feedKey, value: true)
        renderer.audioTimePitchAlgorithm = .timeDomain
        applySilentGateIfNeeded()
        applySpatializationLocked()
        routeMonitor = AudioRouteMonitor { [weak self] in self?.feedQueue.async { [weak self] in self?.deviceChange?() } }
        observeRenderer()
    }

    private func observeRenderer() {
        let observedRenderer = renderer
        for name in [Notification.Name.AVSampleBufferAudioRendererWasFlushedAutomatically,
                     .AVSampleBufferAudioRendererOutputConfigurationDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: observedRenderer, queue: nil) { [weak self, weak observedRenderer] note in
                let automatic = note.name == .AVSampleBufferAudioRendererWasFlushedAutomatically
                self?.feedQueue.async { [weak self, weak observedRenderer] in
                    guard let self, let observedRenderer, self.renderer === observedRenderer else { return }
                    self.outputWasReset(automatic: automatic)
                }
            })
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        sync {
            source?.setReadableHandler(nil); sbSource?.setReadableHandler(nil)
            renderer.stopRequestingMediaData(); renderer.flush()
            if added { clock.synchronizer.removeRenderer(renderer, at: .zero, completionHandler: nil) }
        }
    }

    public func attach(_ q: FrameQueue<AudioFrame>) { sync {
        clearInput()
        source = q; serial = q.serial; stats.mode = "pcm"
        applySpatializationLocked()
        if !added { clock.synchronizer.addRenderer(renderer); added = true }
        q.setReadableHandler { [weak self, weak q] in self?.feedQueue.async { [weak self, weak q] in
            guard let self, let q, self.source === q else { return }; self.requestIfNeeded()
        } }
        requestIfNeeded()
    } }

    public func attach(passthrough q: FrameQueue<CMSampleBuffer>) { sync {
        clearInput()
        sbSource = q; serial = q.serial; stats.mode = "system-compressed"
        applySpatializationLocked()
        if !added { clock.synchronizer.addRenderer(renderer); added = true }
        q.setReadableHandler { [weak self, weak q] in self?.feedQueue.async { [weak self, weak q] in
            guard let self, let q, self.sbSource === q else { return }; self.requestIfNeeded()
        } }
        requestIfNeeded()
    } }

    func prepareHDMIAttachment() { sync {
        if added {
            let previous = renderer
            clock.synchronizer.removeRenderer(previous, at: .invalid, completionHandler: nil)
            added = false
            // Removal is asynchronous. A failed HDMI setup may attach PCM again immediately.
            renderer = AVSampleBufferAudioRenderer()
            if Self.isSilentTestEnvironment {
                renderer.isMuted = true
                renderer.volume = 0
            } else {
                renderer.volume = previous.volume; renderer.isMuted = previous.isMuted
            }
            renderer.audioTimePitchAlgorithm = previous.audioTimePitchAlgorithm
            if let storedOutputDeviceUID {
                renderer.audioOutputDeviceUniqueID = storedOutputDeviceUID
            }
            renderer.allowedAudioSpatializationFormats = previous.allowedAudioSpatializationFormats
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            observeRenderer()
            applySpatializationLocked()
        }
    } }

    private func replaceRendererForDefaultDeviceLocked() {
        let wasAdded = added
        let previous = renderer
        stopRequesting()
        previous.flush()
        if wasAdded {
            clock.synchronizer.removeRenderer(previous, at: .invalid, completionHandler: nil)
            added = false
        }
        renderer = AVSampleBufferAudioRenderer()
        if Self.isSilentTestEnvironment {
            renderer.isMuted = true
            renderer.volume = 0
        } else {
            renderer.volume = previous.volume
            renderer.isMuted = previous.isMuted
        }
        renderer.audioTimePitchAlgorithm = previous.audioTimePitchAlgorithm
        renderer.allowedAudioSpatializationFormats = previous.allowedAudioSpatializationFormats
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        observeRenderer()
        applySpatializationLocked()
        if wasAdded {
            clock.synchronizer.addRenderer(renderer)
            added = true
            requestIfNeeded()
        }
    }

    func attach(hdmi ring: HDMITrueHDRing) {
        sync {
            clearInput()
            hdmi = ring; serial = ring.snapshot().serial
            stats.mode = ring.codec == .dtsHD ? "hdmi-dts-hd" : "hdmi-truehd-mat"
            applySpatializationLocked()
        }
        clock.onHDMITimingChange = { [weak ring] time, running in
            let host = Double(AudioConvertHostTimeToNanos(AudioGetCurrentHostTime())) * 1e-9
            ring?.setTiming(media: time, host: host, running: running)
        }
        clock.notifyHDMITiming()
    }

    public func detach() {
        clock.onHDMITimingChange = nil
        sync { clearInput(); stats.mode = "detached"; applySpatializationLocked() }
    }

    private func applySpatializationLocked() {
        let caps = SpatialAudioDeviceCapabilities.current(deviceUID: storedOutputDeviceUID)
        cachedSpatialCapabilities = caps
        renderer.allowedAudioSpatializationFormats = storedSpatialAudioMode.allowedSpatializationFormats(
            for: caps,
            headphoneSurround: storedHeadphoneSurround
        )
        stats.spatialAudioMode = storedSpatialAudioMode.rawValue
        spatialRouteKey = "\(stats.mode)|\(storedSpatialAudioMode.rawValue)|\(storedHeadphoneSurround.rawValue)|\(stats.channels)"
        stats.spatialAudioRoute = caps.routeDiagnosticLabel(
            mode: storedSpatialAudioMode,
            headphoneSurround: storedHeadphoneSurround,
            rendererMode: stats.mode,
            channels: stats.channels
        )
    }

    private func stopRequesting() {
        renderer.stopRequestingMediaData(); requesting = false
    }
    private func resetRenderer() {
        generation += 1; stopRequesting(); renderer.flush()
        builder = AudioSampleBufferBuilder(); batcher.reset(); reachedEnd = false; stats.enqueuedUntil = 0; stats.lastPTS = nil
    }
    private func clearInput() {
        source?.setReadableHandler(nil); sbSource?.setReadableHandler(nil)
        hdmi?.invalidate(); hdmi = nil
        source = nil; sbSource = nil; recoveryPending = false; storedFailure = nil
        resetRenderer(); stats = AudioOutputDiagnostics()
        applySpatializationLocked()
    }
    public func flush(serial s: Int) { sync {
        hdmi?.flush(serial: s)
        resetRenderer(); serial = s; storedFailure = nil; recoveryPending = false
        requestIfNeeded()
    } }

    /// Empty decoder queues suspend requests; the queue's readable event wakes them, without spinning or losing wakeups.
    private func requestIfNeeded() {
        guard !requesting, !recoveryPending, !reachedEnd, storedFailure == nil else { return }
        let ready = source.map { $0.serial == serial && $0.count > 0 }
            ?? sbSource.map { $0.serial == serial && $0.count > 0 } ?? false
        guard ready else { return }
        requesting = true; let expected = generation
        renderer.requestMediaDataWhenReady(on: feedQueue) { [weak self] in
            guard let self, self.generation == expected else { return }; self.feed()
        }
    }

    private func outputWasReset(automatic: Bool) {
        guard source != nil || sbSource != nil else { return }
        if automatic { stats.automaticFlushes += 1 } else { stats.configurationChanges += 1 }
        guard !recoveryPending else { return }
        resetRenderer(); recoveryPending = true
        recovery?(AudioOutputRecovery(generation: generation, reason: automatic ? "system-audio-automatic-flush" : "system-audio-configuration-changed"))
    }

    private func feed() {
        guard !recoveryPending else { return }
        while renderer.isReadyForMoreMediaData {
            if let q = sbSource {
                guard q.serial == serial else { stopRequesting(); return }
                guard let item = q.pop() else { stats.emptyQueueCount += 1; stopRequesting(); return }
                switch item {
                case .eof: reachedEnd = q.serial == serial; stopRequesting(); return
                case .frame(let sb):
                    // A demux flush may occur independently while this queue is executing.
                    guard q.serial == serial else { continue }
                    let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                    let outputPTS = CMTimeAdd(pts, CMTime(seconds: storedDelay, preferredTimescale: 90000))
                    guard outputPTS.seconds.isFinite else { recordFailure(FFError(code: -1, context: "invalid compressed audio PTS")); return }
                    let result = CMSampleBufferSetOutputPresentationTimeStamp(sb, newValue: outputPTS)
                    guard result == noErr else { recordFailure(FFError(code: result, context: "compressed audio timestamp")); return }
                    renderer.enqueue(sb)
                    let duration = CMSampleBufferGetDuration(sb).seconds
                    stats.lastPTS = outputPTS.seconds
                    stats.enqueuedUntil = outputPTS.seconds + (duration.isFinite && duration > 0 ? duration : 0.032)
                    stats.buffersEnqueued += 1
                }
            } else if let q = source {
                guard q.serial == serial else { stopRequesting(); return }
                guard let item = q.pop() else { stats.emptyQueueCount += 1; stopRequesting(); return }
                switch item {
                case .eof:
                    do {
                        if q.serial == serial, let tail = batcher.finish() { try enqueuePCM(tail, source: q) }
                        reachedEnd = q.serial == serial; stopRequesting(); return
                    } catch { recordFailure(error); return }
                case .frame(let f):
                    guard f.serial == serial, q.serial == serial else { continue }
                    do {
                        for block in try batcher.append(f) { try enqueuePCM(block, source: q) }
                    } catch { recordFailure(error); return }
                }
            } else { stopRequesting(); return }
        }
    }

    private func recordFailure(_ error: Error) { storedFailure = error; stopRequesting() }

    private func enqueuePCM(_ f: AudioFrame, source q: FrameQueue<AudioFrame>) throws {
        let sb = try builder.make(f, delay: storedDelay)
        guard f.serial == serial, q.serial == serial else { return }
        renderer.enqueue(sb)
        stats.lastPTS = f.pts + storedDelay; stats.enqueuedUntil = f.pts + storedDelay + f.duration
        stats.buffersEnqueued += 1; stats.sampleRate = f.sampleRate; stats.channels = f.channels; stats.channelLabels = f.channelLabels
        let routeKey = "\(stats.mode)|\(storedSpatialAudioMode.rawValue)|\(storedHeadphoneSurround.rawValue)|\(f.channels)"
        if routeKey != spatialRouteKey {
            let caps = cachedSpatialCapabilities ?? SpatialAudioDeviceCapabilities.current(deviceUID: storedOutputDeviceUID)
            cachedSpatialCapabilities = caps
            spatialRouteKey = routeKey
            stats.spatialAudioRoute = caps.routeDiagnosticLabel(
                mode: storedSpatialAudioMode,
                headphoneSurround: storedHeadphoneSurround,
                rendererMode: stats.mode,
                channels: f.channels
            )
        }
        f.data.withUnsafeBytes { raw in
            var peak: Float = 0; var energy: Double = 0
            let samples = raw.bindMemory(to: Float.self)
            for value in samples { peak = max(peak, abs(value)); energy += Double(value) * Double(value) }
            stats.lastPeak = peak; stats.lastRMS = Float(sqrt(energy / Double(samples.count)))
        }
        tap?(f)
    }

    static func layoutTag(channels: Int) -> AudioChannelLayoutTag {
        switch channels {
        case 1: return kAudioChannelLayoutTag_Mono
        case 2: return kAudioChannelLayoutTag_Stereo
        case 3: return kAudioChannelLayoutTag_MPEG_3_0_A
        case 4: return kAudioChannelLayoutTag_Quadraphonic
        case 5: return kAudioChannelLayoutTag_MPEG_5_0_A
        case 6: return kAudioChannelLayoutTag_WAVE_5_1_A      // L R C LFE Ls Rs  == FFmpeg 5.1(side) order
        case 7: return kAudioChannelLayoutTag_WAVE_6_1        // L R C LFE Cs Ls Rs
        case 8: return kAudioChannelLayoutTag_WAVE_7_1        // L R C LFE Rls Rrs Ls Rs == FFmpeg 7.1 order
        case 10: return kAudioChannelLayoutTag_Atmos_5_1_4
        case 12: return kAudioChannelLayoutTag_Atmos_7_1_4
        case 16: return kAudioChannelLayoutTag_Atmos_9_1_6
        default: return kAudioChannelLayoutTag_DiscreteInOrder | AudioChannelLayoutTag(channels)
        }
    }
}

/// Pure buffer construction, independently testable without an audio device.
struct AudioSampleBufferBuilder {
    private var formatDesc: CMAudioFormatDescription?
    private var fdKey = ""

    mutating func make(_ f: AudioFrame, delay: Double = 0) throws -> CMSampleBuffer {
        try Self.validate(f, delay: delay)
        return try makeValidated(f, delay: delay)
    }

    static func validate(_ f: AudioFrame, delay: Double = 0) throws {
        guard (1...384000).contains(f.sampleRate), (1...64).contains(f.channels),
              !f.data.isEmpty, f.data.count <= 16 * 1024 * 1024, f.data.count % (4 * f.channels) == 0,
              f.pts.isFinite, delay.isFinite, (f.pts + delay).isFinite else {
            throw FFError(code: -1, context: "invalid PCM frame format, size or timestamp")
        }
        guard f.channelLabels.isEmpty || f.channelLabels.count == f.channels else {
            throw FFError(code: -1, context: "PCM channel layout does not match sample data")
        }
        guard f.data.withUnsafeBytes({ $0.bindMemory(to: Float.self).allSatisfy(\.isFinite) }) else {
            throw FFError(code: -1, context: "PCM contains non-finite samples")
        }
    }

    private mutating func makeValidated(_ f: AudioFrame, delay: Double) throws -> CMSampleBuffer {
        let key = "\(f.sampleRate)/\(f.channels)/\(f.channelLabels)"
        if formatDesc == nil || fdKey != key {
            var asbd = AudioStreamBasicDescription(mSampleRate: Float64(f.sampleRate), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: UInt32(4 * f.channels),
                mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * f.channels), mChannelsPerFrame: UInt32(f.channels), mBitsPerChannel: 32, mReserved: 0)
            var fd: CMAudioFormatDescription?
            if f.channelLabels.count == f.channels {
                let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
                let size = offset + f.channels * MemoryLayout<AudioChannelDescription>.stride
                var storage = Data(count: size)
                let status: OSStatus = storage.withUnsafeMutableBytes { raw in
                    let layout = raw.baseAddress!.assumingMemoryBound(to: AudioChannelLayout.self)
                    layout.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
                    layout.pointee.mNumberChannelDescriptions = UInt32(f.channels)
                    let descriptions = raw.baseAddress!.advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
                    for i in f.channelLabels.indices { descriptions[i].mChannelLabel = f.channelLabels[i] }
                    return CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: size, layout: layout,
                        magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd)
                }
                try require(status, "PCM channel format")
            } else {
                var layout = AudioChannelLayout(); layout.mChannelLayoutTag = AudioOutput.layoutTag(channels: f.channels)
                try require(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: MemoryLayout<AudioChannelLayout>.size,
                    layout: &layout, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &fd), "PCM format")
            }
            guard let fd else { throw FFError(code: -1, context: "missing PCM format description") }
            formatDesc = fd; fdKey = key
        }
        var block: CMBlockBuffer?
        try require(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: f.data.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: f.data.count, flags: 0, blockBufferOut: &block), "PCM block allocation")
        guard let block, let fd = formatDesc else { throw FFError(code: -1, context: "missing PCM buffer") }
        try f.data.withUnsafeBytes { try require(CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
            offsetIntoDestination: 0, dataLength: f.data.count), "PCM block copy") }
        var sb: CMSampleBuffer?
        try require(CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: fd,
            sampleCount: f.sampleCount, presentationTimeStamp: CMTime(seconds: f.pts + delay, preferredTimescale: CMTimeScale(f.sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &sb), "PCM sample buffer")
        guard let sb else { throw FFError(code: -1, context: "missing PCM sample buffer") }; return sb
    }
    private func require(_ status: OSStatus, _ context: String) throws {
        if status != noErr { throw FFError(code: status, context: context) }
    }
}
