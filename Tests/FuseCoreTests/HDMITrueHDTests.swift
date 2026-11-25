import CoreAudio
import XCTest
@testable import FuseCore

final class HDMITrueHDTests: XCTestCase {
    func testFormatQualificationRejectsPCMAndWrongCarrier() {
        var format = matFormat()
        XCTAssertTrue(HDMITrueHDFormat.supports(format))
        format.mFormatID = kAudioFormatLinearPCM
        XCTAssertFalse(HDMITrueHDFormat.supports(format))
        format = matFormat()
        format.mSampleRate = 192_000
        XCTAssertFalse(HDMITrueHDFormat.supports(format))
        format = matFormat()
        format.mFormatFlags |= kAudioFormatFlagIsBigEndian
        XCTAssertFalse(HDMITrueHDFormat.supports(format))
        XCTAssertFalse(HDMITrueHDFormat.canUseSourceRate(44_100))
        XCTAssertTrue(HDMITrueHDFormat.canUseSourceRate(96_000))
    }

    func testLeaseRestoresAfterUnconfirmedIOFormatAndRespectsAnotherOwner() throws {
        let target = matFormat()
        var original = target
        original.mFormatID = kAudioFormatLinearPCM
        original.mSampleRate = 48_000
        var physical = original
        var virtual = original
        var owner: pid_t = -1
        var changes: [AudioFormatID] = []
        let access = HDMIFormatAccess(readOwner: { owner }, writeOwner: { owner = $0; return true },
                                     readPhysical: { physical }, readVirtual: { virtual }, writePhysical: {
            physical = $0; changes.append($0.mFormatID); return noErr
        }, waitForPropertyChange: {})

        let unconfirmed = HDMIPhysicalFormatLease(access: access, original: original, target: target, process: 99)
        XCTAssertThrowsError(try unconfirmed.acquire())
        XCTAssertFalse(unconfirmed.isActive)
        unconfirmed.close()
        XCTAssertEqual(changes, [target.mFormatID, original.mFormatID])
        XCTAssertEqual(owner, -1)

        owner = 100
        let occupied = HDMIPhysicalFormatLease(access: access, original: original, target: target, process: 99)
        XCTAssertThrowsError(try occupied.acquire())
        occupied.close()
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(owner, 100)

        owner = -1; virtual = target
        let acquired = HDMIPhysicalFormatLease(access: access, original: original, target: target, process: 99)
        try acquired.acquire()
        XCTAssertTrue(acquired.isActive)
        owner = 100
        acquired.close()
        XCTAssertEqual(owner, 100)
        XCTAssertEqual(physical.mFormatID, target.mFormatID)
    }

    func testRingOnlyCopiesScheduledBurstsAndRejectsPreviousSeekBytes() throws {
        let ring = HDMITrueHDRing(serial: 1)
        var burstBytes = Data(repeating: 0xa5, count: IEC61937Burst.trueHDByteCount)
        burstBytes.replaceSubrange(0..<8, with: [0x72, 0xf8, 0x1f, 0x4e, 0x16, 0, 0xf0, 0xef])
        let burst = try XCTUnwrap(IEC61937Burst(bytes: burstBytes, codec: .trueHD, sourcePacketSize: 16))
        XCTAssertTrue(ring.enqueue(burst, pts: 20, serial: 1))
        func bytes(at host: Double) -> Data {
            var output = Data(repeating: 0xff, count: 8)
            output.withUnsafeMutableBytes { ring.copyOutputBytes(to: $0.baseAddress!, byteCount: $0.count, host: host) }
            return output
        }
        XCTAssertEqual(bytes(at: 5), Data(repeating: 0, count: 8))
        ring.setTiming(media: 20, host: 5, running: true)
        XCTAssertEqual(bytes(at: 4.99), Data(repeating: 0, count: 8))
        XCTAssertEqual(bytes(at: 5), burstBytes.prefix(8))
        XCTAssertEqual(bytes(at: 5.001), Data(repeating: 0xa5, count: 8))
        ring.flush(serial: 2)
        XCTAssertTrue(ring.enqueue(burst, pts: 20, serial: 1))
        ring.finish(serial: 1)
        XCTAssertFalse(ring.snapshot().eof)
        XCTAssertEqual(bytes(at: 5.002), Data(repeating: 0, count: 8))
        XCTAssertTrue(ring.enqueue(burst, pts: 21, serial: 2))
        ring.setTiming(media: 21, host: 6, running: true)
        XCTAssertEqual(bytes(at: 6), burstBytes.prefix(8))
        ring.invalidate()
        XCTAssertEqual(bytes(at: 6.001), Data(repeating: 0, count: 8))
    }

    private func matFormat() -> AudioStreamBasicDescription {
        .init(mSampleRate: 768_000, mFormatID: HDMITrueHDFormat.dolbyMAT,
              mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable,
              mBytesPerPacket: 61_440, mFramesPerPacket: 15_360, mBytesPerFrame: 4, mChannelsPerFrame: 2,
              mBitsPerChannel: 16, mReserved: 0)
    }

    func testDTSHDFormatQualificationAndVariableBurstRing() throws {
        let nonMixablePCM = AudioStreamBasicDescription(
            mSampleRate: 768_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        let cac3 = AudioStreamBasicDescription(
            mSampleRate: 768_000, mFormatID: kAudioFormat60958AC3,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonMixable,
            mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
        )
        var mixablePCM = nonMixablePCM
        mixablePCM.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked
        XCTAssertTrue(HDMITrueHDFormat.supports(nonMixablePCM, codec: .dtsHD))
        XCTAssertTrue(HDMITrueHDFormat.supports(cac3, codec: .dtsHD))
        XCTAssertFalse(HDMITrueHDFormat.supports(mixablePCM, codec: .dtsHD))
        XCTAssertEqual(HDMITrueHDFormat.preferredFormat(from: [mixablePCM, nonMixablePCM, cac3], codec: .dtsHD)?.mFormatID, kAudioFormat60958AC3)

        let ring = HDMITrueHDRing(serial: 1, codec: .dtsHD)
        var dtsBurst = Data(repeating: 0x5a, count: 32_768)
        dtsBurst.replaceSubrange(0..<8, with: [0x72, 0xf8, 0x1f, 0x4e, 0x11, 0x04, 0x1c, 0x00])
        dtsBurst[18] = 16; dtsBurst[19] = 0
        let burst = try XCTUnwrap(IEC61937Burst(bytes: dtsBurst, codec: .dtsHD, sourcePacketSize: 16))
        XCTAssertTrue(ring.enqueue(burst, pts: 10.0, serial: 1))
        XCTAssertEqual(ring.snapshot().end, 10.0 + 32_768.0 / (4.0 * 768_000.0), accuracy: 1e-6)

        ring.setTiming(media: 10.0, host: 2.0, running: true)
        var out = Data(repeating: 0, count: 16)
        out.withUnsafeMutableBytes { ring.copyOutputBytes(to: $0.baseAddress!, byteCount: $0.count, host: 2.0) }
        XCTAssertEqual(out, dtsBurst.prefix(16))
        XCTAssertEqual(HDMITrueHDFormat.carrierKind(for: nonMixablePCM, codec: .dtsHD), .nonMixablePCM)
        XCTAssertEqual(HDMITrueHDFormat.carrierKind(for: cac3, codec: .dtsHD), .iec60958AC3)
    }

    func testRingSilentModeDrainsAndTransientLockContentionDoesNotInvalidate() throws {
        let ring = HDMITrueHDRing(serial: 1, codec: .trueHD)
        var burstBytes = Data(repeating: 0xab, count: IEC61937Burst.trueHDByteCount)
        burstBytes.replaceSubrange(0..<8, with: [0x72, 0xf8, 0x1f, 0x4e, 0x16, 0, 0xf0, 0xef])
        let burst = try XCTUnwrap(IEC61937Burst(bytes: burstBytes, codec: .trueHD, sourcePacketSize: 16))

        // Fill all 32 ring slots; 33rd must wait until consumed.
        for i in 0..<32 {
            XCTAssertTrue(ring.enqueue(burst, pts: Double(i) * 0.02, serial: 1))
        }
        XCTAssertFalse(ring.enqueue(burst, pts: 32 * 0.02, serial: 1))

        // Transient lock contention must yield zeroes without invalidating passthrough.
        let lockHeld = DispatchSemaphore(value: 0)
        let releaseLock = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            ring.withStateLockForTesting {
                lockHeld.signal()
                _ = releaseLock.wait(timeout: .now() + 2)
            }
        }
        XCTAssertEqual(lockHeld.wait(timeout: .now() + 2), .success)
        var contended = Data(repeating: 0xff, count: 1024)
        contended.withUnsafeMutableBytes { ring.copyOutputBytes(to: $0.baseAddress!, byteCount: $0.count, host: 1.0, silent: false) }
        releaseLock.signal()
        XCTAssertEqual(contended, Data(repeating: 0, count: 1024))
        XCTAssertFalse(ring.invalid)
        XCTAssertEqual(ring.lockMissCount, 1)

        // Silent drain must advance & consume slots so the producer never stalls, while outputting zeroes.
        ring.setTiming(media: 0.0, host: 5.0, running: true)
        var silentOut = Data(repeating: 0xff, count: 61_440)
        silentOut.withUnsafeMutableBytes { ring.copyOutputBytes(to: $0.baseAddress!, byteCount: $0.count, host: 5.0, silent: true) }
        XCTAssertEqual(silentOut, Data(repeating: 0, count: 61_440))
        XCTAssertEqual(ring.snapshot().count, 31)
        XCTAssertTrue(ring.enqueue(burst, pts: 32 * 0.02, serial: 1))
        XCTAssertFalse(ring.invalid)
    }
}
