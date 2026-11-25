import CoreAudio
import Foundation
import Synchronization
import os

enum HDMITrueHDFormat {
    enum CarrierKind: String {
        case dolbyMAT = "dolby-mat"
        case iec60958AC3 = "iec60958-hbr"
        case nonMixablePCM = "non-mixable-lpcm"
    }

    static let dolbyMAT: AudioFormatID = 0x6d746374 // mtct
    static let dolbyMATAtmos: AudioFormatID = 0x6d74632b // mtc+
    static let rate = 768_000.0
    static let duration = 0.020
    private static let transportFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable

    static func carrierKind(for f: AudioStreamBasicDescription, codec: HDMICompressedCodec = .trueHD) -> CarrierKind? {
        switch codec {
        case .trueHD:
            let ok = [dolbyMAT, dolbyMATAtmos].contains(f.mFormatID) && f.mFormatFlags == transportFlags
                && f.mSampleRate == rate && f.mChannelsPerFrame == 2 && f.mBitsPerChannel == 16
                && f.mBytesPerFrame == 4 && f.mFramesPerPacket == 15_360 && f.mBytesPerPacket == IEC61937Burst.trueHDByteCount
            return ok ? .dolbyMAT : nil
        case .dtsHD:
            let matchesCAC3 = f.mFormatID == kAudioFormat60958AC3 && f.mFormatFlags == transportFlags
                && f.mSampleRate == rate && f.mChannelsPerFrame == 2 && f.mBitsPerChannel == 16 && f.mBytesPerFrame == 4
            if matchesCAC3 { return .iec60958AC3 }
            let matchesNonMixablePCM = f.mFormatID == kAudioFormatLinearPCM
                && (f.mFormatFlags & (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable | kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian)) == transportFlags
                && f.mSampleRate == rate && f.mChannelsPerFrame == 2 && f.mBitsPerChannel == 16
                && f.mBytesPerFrame == 4 && f.mFramesPerPacket == 1 && f.mBytesPerPacket == 4
            return matchesNonMixablePCM ? .nonMixablePCM : nil
        }
    }

    static func supports(_ f: AudioStreamBasicDescription, codec: HDMICompressedCodec = .trueHD) -> Bool {
        carrierKind(for: f, codec: codec) != nil
    }

    static func preferredFormat(from offered: [AudioStreamBasicDescription], codec: HDMICompressedCodec) -> AudioStreamBasicDescription? {
        switch codec {
        case .trueHD:
            return offered.first(where: { $0.mFormatID == dolbyMAT && supports($0, codec: .trueHD) })
                ?? offered.first(where: { supports($0, codec: .trueHD) })
        case .dtsHD:
            return offered.first(where: { $0.mFormatID == kAudioFormat60958AC3 && supports($0, codec: .dtsHD) })
                ?? offered.first(where: { supports($0, codec: .dtsHD) })
        }
    }

    static func matches(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
        a.mFormatID == b.mFormatID && a.mFormatFlags == b.mFormatFlags && a.mSampleRate == b.mSampleRate
            && a.mChannelsPerFrame == b.mChannelsPerFrame && a.mBitsPerChannel == b.mBitsPerChannel
            && a.mBytesPerFrame == b.mBytesPerFrame && a.mBytesPerPacket == b.mBytesPerPacket
            && a.mFramesPerPacket == b.mFramesPerPacket
    }

    static func canUseSourceRate(_ rate: Int32) -> Bool { [48_000, 96_000, 192_000].contains(rate) }
}

struct HDMIFormatAccess {
    var readOwner: () -> pid_t?
    var writeOwner: (pid_t) -> Bool
    var readPhysical: () -> AudioStreamBasicDescription?
    var readVirtual: () -> AudioStreamBasicDescription?
    var writePhysical: (AudioStreamBasicDescription) -> OSStatus
    var waitForPropertyChange: () -> Void
}

/// Owns the HAL changes made before starting the callback; cleanup never overwrites another owner.
final class HDMIPhysicalFormatLease {
    private let access: HDMIFormatAccess
    private let original: AudioStreamBasicDescription
    private let target: AudioStreamBasicDescription
    private let process: pid_t
    private var hog = false
    private var changed = false

    init(access: HDMIFormatAccess, original: AudioStreamBasicDescription, target: AudioStreamBasicDescription, process: pid_t) {
        self.access = access; self.original = original; self.target = target; self.process = process
    }

    func acquire() throws {
        guard access.readOwner() == -1, access.writeOwner(process) else {
            throw FFError(code: -1, context: "Cannot acquire exclusive HDMI output")
        }
        hog = true
        guard access.readOwner() == process else {
            throw FFError(code: -1, context: "Exclusive HDMI output was not confirmed")
        }
        let status = access.writePhysical(target)
        guard status == noErr else { throw FFError(code: status, context: "Switch HDMI to Dolby MAT") }
        changed = true
        for _ in 0..<25 {
            if isActive { return }
            access.waitForPropertyChange()
        }
        guard isActive else { throw FFError(code: -1, context: "Dolby MAT physical and I/O formats were not confirmed") }
    }

    var isActive: Bool {
        guard hog, access.readOwner() == process, let physical = access.readPhysical(), let virtual = access.readVirtual() else { return false }
        return HDMITrueHDFormat.matches(physical, target) && HDMITrueHDFormat.matches(virtual, target)
    }

    deinit { close() }

    func close() {
        guard hog else { return }
        hog = false
        guard access.readOwner() == process else { return }
        if changed, let actual = access.readPhysical(),
           HDMITrueHDFormat.matches(actual, target) || HDMITrueHDFormat.matches(actual, original) {
            let status = access.writePhysical(original)
            if status == noErr {
                for _ in 0..<25 {
                    if let current = access.readPhysical(), HDMITrueHDFormat.matches(current, original) { break }
                    access.waitForPropertyChange()
                }
            }
            if let current = access.readPhysical(), !HDMITrueHDFormat.matches(current, original) {
                NSLog("FreeFuse HDMI: previous physical format could not be confirmed (%d)", status)
            }
        }
        if !access.writeOwner(-1) { NSLog("FreeFuse HDMI: could not release exclusive output") }
    }
}

/// Fixed-capacity IEC 61937 burst ring shared by the worker and the HAL output callback.
/// The callback uses a nonblocking try-lock and submits zeroes when no complete burst is scheduled.
final class HDMITrueHDRing: @unchecked Sendable {
    private static let capacity = 32
    private static let maxBurstBytes = 65_536
    private static let byteRate = 4 * HDMITrueHDFormat.rate
    private static let maxConsecutiveLockMisses: UInt32 = 50
    let codec: HDMICompressedCodec

    struct State {
        var serial: Int
        var head = 0
        var count = 0
        var consumedBytes = 0
        var burstSizes = [Int](repeating: IEC61937Burst.trueHDByteCount, count: HDMITrueHDRing.capacity)
        var points = [Double](repeating: 0, count: HDMITrueHDRing.capacity)
        var anchor: (media: Double, host: Double)?
        var reachedEOF = false
        var enqueuedUntil: Double = 0
        var written = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let storage: UnsafeMutableRawPointer
    private let invalidated = Atomic<Bool>(false)
    private let consecutiveLockMisses = Atomic<UInt32>(0)
    private let totalLockMisses = Atomic<UInt64>(0)
    var invalid: Bool { invalidated.load(ordering: .acquiring) }
    var lockMissCount: UInt64 { totalLockMisses.load(ordering: .acquiring) }

    init(serial: Int, codec: HDMICompressedCodec = .trueHD) {
        self.codec = codec
        state = OSAllocatedUnfairLock(uncheckedState: State(serial: serial))
        storage = .allocate(byteCount: Self.capacity * Self.maxBurstBytes, alignment: 64)
    }

    deinit { storage.deallocate() }

    func invalidate() { invalidated.store(true, ordering: .releasing) }

    /// Test hook allowing deterministic simulation of transient HAL try-lock contention.
    func withStateLockForTesting<T>(_ body: () -> T) -> T {
        state.withLockUnchecked { _ in body() }
    }

    func flush(serial: Int) {
        state.withLockUnchecked { s in
            guard serial > s.serial else { return }
            s.serial = serial; s.head = 0; s.count = 0; s.consumedBytes = 0
            s.reachedEOF = false; s.enqueuedUntil = 0
        }
    }

    func setTiming(media: Double, host: Double, running: Bool) {
        state.withLockUnchecked { s in
            if !running, s.consumedBytes > 0 { Self.consumeHead(&s) }
            s.anchor = running ? (media, host) : nil
        }
    }

    /// True also means a stale serial was discarded. The producer retries only when the current queue is full.
    func enqueue(_ burst: IEC61937Burst, pts: Double, serial: Int) -> Bool {
        let byteCount = burst.bytes.count
        guard byteCount > 0, byteCount <= Self.maxBurstBytes, byteCount % 4 == 0 else { return true }
        return state.withLockUnchecked { s in
            guard serial == s.serial, !invalid else { return true }
            guard s.count < Self.capacity else { return false }
            let index = (s.head + s.count) % Self.capacity
            burst.bytes.copyBytes(to: storage.advanced(by: index * Self.maxBurstBytes).assumingMemoryBound(to: UInt8.self), count: byteCount)
            s.burstSizes[index] = byteCount
            s.points[index] = pts; s.count += 1; s.written += 1
            s.enqueuedUntil = pts + Double(byteCount) / Self.byteRate
            return true
        }
    }

    func finish(serial: Int) { state.withLockUnchecked { if $0.serial == serial { $0.reachedEOF = true } } }

    func snapshot() -> (serial: Int, count: Int, end: Double, eof: Bool, written: Int) {
        state.withLockUnchecked { ($0.serial, $0.count, $0.enqueuedUntil, $0.reachedEOF, $0.written) }
    }

    private static func consumeHead(_ s: inout State) {
        s.head = (s.head + 1) % capacity; s.count -= 1; s.consumedBytes = 0
    }

    func copyOutputBytes(to destination: UnsafeMutableRawPointer, byteCount: Int, host: Double, silent: Bool = false) {
        if byteCount == 0 { return }
        guard byteCount > 0, byteCount <= Self.maxBurstBytes, byteCount % 4 == 0 else { invalidate(); return }
        memset(destination, 0, byteCount)
        guard !invalid else { return }
        let rendered: Void? = state.withLockIfAvailableUnchecked { s in
            consecutiveLockMisses.store(0, ordering: .releasing)
            guard let anchor = s.anchor else { return }
            let media = anchor.media + (host - anchor.host)
            var offset = 0
            while s.count > 0, offset < byteCount {
                let pts = s.points[s.head]
                let slotBytes = s.burstSizes[s.head]
                if s.consumedBytes == 0 {
                    let lag = media + Double(offset) / Self.byteRate - pts
                    if lag >= 0.10 { Self.consumeHead(&s); continue }
                    if lag < 0 {
                        let positions = ceil(-lag * HDMITrueHDFormat.rate)
                        guard positions < Double((byteCount - offset) / 4) else { return }
                        offset += Int(positions) * 4
                    }
                }
                let length = min(byteCount - offset, slotBytes - s.consumedBytes)
                if !silent {
                    let source = storage.advanced(by: s.head * Self.maxBurstBytes + s.consumedBytes)
                    memcpy(destination.advanced(by: offset), source, length)
                }
                offset += length; s.consumedBytes += length
                if s.consumedBytes == slotBytes { Self.consumeHead(&s) }
            }
        }
        if rendered == nil {
            totalLockMisses.add(1, ordering: .relaxed)
            let misses = consecutiveLockMisses.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
            if misses >= Self.maxConsecutiveLockMisses { invalidate() }
        }
        if invalid || silent { memset(destination, 0, byteCount) }
    }
}

/// Exclusive output is attempted only on an output-only HDMI/DisplayPort device advertising Dolby MAT or DTS-HD HBR transport.
/// Device property callbacks block further writes if the transport changes while the lease is live.
final class HDMITrueHDOutput {
    private static let reservedDevices = OSAllocatedUnfairLock(initialState: Set<AudioDeviceID>())
    let codec: HDMICompressedCodec
    let carrierKind: HDMITrueHDFormat.CarrierKind
    let ring: HDMITrueHDRing
    private let hal: SystemCoreAudioHAL
    private let device: AudioDeviceID
    private let stream: AudioStreamID
    private let lease: HDMIPhysicalFormatLease
    private var reserved = false
    private var io: AudioDeviceIOProcID?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init(deviceUID: String?, serial: Int, codec: HDMICompressedCodec = .trueHD) throws {
        if AudioOutput.isSilentTestEnvironment {
            throw FFError(code: -1, context: "Silent test environment skips exclusive HDMI hardware lease")
        }
        let hal = SystemCoreAudioHAL()
        let device = deviceUID.flatMap { uid in hal.allDeviceIDs().first { hal.deviceUID(for: $0) == uid } }
            ?? (deviceUID == nil ? hal.defaultOutputDeviceID() : nil)
        guard let device, hal.isDeviceAlive(device), ["hdmi", "displayport"].contains(hal.transportType(for: device)),
              Self.streams(device, scope: kAudioObjectPropertyScopeInput)?.isEmpty == true,
              let outputs = Self.streams(device, scope: kAudioObjectPropertyScopeOutput), outputs.count == 1,
              let stream = outputs.first, let original = Self.format(stream, property: kAudioStreamPropertyPhysicalFormat),
              original.mFormatID == kAudioFormatLinearPCM,
              hal.isHogModeSettable(on: device),
              let offered = Self.list(stream, Self.address(kAudioStreamPropertyAvailablePhysicalFormats), zero: AudioStreamRangedDescription()),
              let target = HDMITrueHDFormat.preferredFormat(from: offered.map(\.mFormat), codec: codec),
              let carrierKind = HDMITrueHDFormat.carrierKind(for: target, codec: codec) else {
            throw FFError(code: -1, context: "Selected HDMI device does not advertise an eligible \(codec == .dtsHD ? "DTS-HD" : "Dolby MAT") carrier format")
        }
        self.codec = codec
        self.carrierKind = carrierKind
        self.device = device; self.stream = stream
        self.hal = hal
        ring = HDMITrueHDRing(serial: serial, codec: codec)
        let access = HDMIFormatAccess(readOwner: { hal.hogOwnerPID(on: device) },
                                      writeOwner: { hal.setHogOwnerPID($0, on: device) },
                                      readPhysical: { Self.format(stream, property: kAudioStreamPropertyPhysicalFormat) },
                                      readVirtual: { Self.format(stream, property: kAudioStreamPropertyVirtualFormat) },
                                      writePhysical: { value in
            var next = value
            var address = Self.address(kAudioStreamPropertyPhysicalFormat)
            return AudioObjectSetPropertyData(stream, &address, 0, nil, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &next)
        }, waitForPropertyChange: { Thread.sleep(forTimeInterval: 0.01) })
        lease = HDMIPhysicalFormatLease(access: access, original: original, target: target, process: getpid())
        do {
            guard Self.reservedDevices.withLock({ $0.insert(device).inserted }) else {
                throw FFError(code: -1, context: "Another FreeFuse player already owns this HDMI output")
            }
            reserved = true
            try acquire(usingSystemDefault: deviceUID == nil)
        }
        catch { close(); throw error }
    }

    deinit { close() }

    private func acquire(usingSystemDefault: Bool) throws {
        try lease.acquire()
        try observe(stream, kAudioStreamPropertyPhysicalFormat)
        try observe(stream, kAudioStreamPropertyVirtualFormat)
        try observe(device, kAudioDevicePropertyHogMode)
        try observe(device, kAudioDevicePropertyDeviceIsAlive)
        try observe(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        try observe(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        if usingSystemDefault { try observe(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice) }
        guard lease.isActive,
              Self.streams(device, scope: kAudioObjectPropertyScopeInput)?.isEmpty == true,
              Self.streams(device, scope: kAudioObjectPropertyScopeOutput) == [stream],
              !usingSystemDefault || hal.defaultOutputDeviceID() == device else {
            throw FFError(code: -1, context: "HDMI device changed during Dolby MAT setup")
        }
        let ring = ring
        try require(AudioDeviceCreateIOProcIDWithBlock(&io, device, nil) { _, _, _, output, at in
            let buffers = UnsafeMutableAudioBufferListPointer(output)
            guard buffers.count == 1, buffers[0].mNumberChannels == 2,
                  let storage = buffers[0].mData else { ring.invalidate(); return }
            guard at.pointee.mFlags.contains(.hostTimeValid) else { ring.invalidate(); return }
            let host = Double(AudioConvertHostTimeToNanos(at.pointee.mHostTime)) * 1e-9
            ring.copyOutputBytes(to: storage, byteCount: Int(buffers[0].mDataByteSize), host: host, silent: AudioOutput.isSilentTestEnvironment)
        }, "Create HDMI output callback")
        guard let io, !ring.invalid else { throw FFError(code: -1, context: "HDMI output callback unavailable") }
        try require(AudioDeviceStart(device, io), "Start exclusive HDMI output")
    }

    private func observe(_ object: AudioObjectID, _ property: AudioObjectPropertySelector,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) throws {
        var address = Self.address(property, scope: scope)
        let ring = ring
        let listener: AudioObjectPropertyListenerBlock = { _, _ in ring.invalidate() }
        try require(AudioObjectAddPropertyListenerBlock(object, &address, nil, listener), "Observe HDMI output changes")
        listeners.append((object, address, listener))
    }

    private func close() {
        ring.invalidate()
        if let io { AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io); self.io = nil }
        for (object, var address, listener) in listeners { AudioObjectRemovePropertyListenerBlock(object, &address, nil, listener) }
        listeners.removeAll()
        lease.close()
        if reserved {
            _ = Self.reservedDevices.withLock { $0.remove(device) }
            reserved = false
        }
    }

    private func require(_ status: OSStatus, _ message: String) throws {
        if status != noErr { throw FFError(code: status, context: message) }
    }

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        .init(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func streams(_ device: AudioDeviceID, scope: AudioObjectPropertyScope) -> [AudioStreamID]? {
        list(device, address(kAudioDevicePropertyStreams, scope: scope), zero: AudioStreamID(0))
    }

    private static func list<T>(_ object: AudioObjectID, _ property: AudioObjectPropertyAddress, zero: T) -> [T]? {
        var property = property
        var size: UInt32 = 0
        let stride = UInt32(MemoryLayout<T>.stride)
        guard AudioObjectGetPropertyDataSize(object, &property, 0, nil, &size) == noErr,
              size <= 32_768, size % stride == 0 else { return nil }
        if size == 0 { return [] }
        var values = [T](repeating: zero, count: Int(size / stride))
        let status = values.withUnsafeMutableBytes { AudioObjectGetPropertyData(object, &property, 0, nil, &size, $0.baseAddress!) }
        guard status == noErr, size % stride == 0, Int(size / stride) <= values.count else { return nil }
        return Array(values.prefix(Int(size / stride)))
    }

    private static func format(_ stream: AudioStreamID, property: AudioObjectPropertySelector) -> AudioStreamBasicDescription? {
        var address = address(property)
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr,
              size == MemoryLayout<AudioStreamBasicDescription>.size else { return nil }
        return format
    }
}
