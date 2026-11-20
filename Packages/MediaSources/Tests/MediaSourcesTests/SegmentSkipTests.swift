import Foundation
import Testing
@testable import MediaSources

struct SegmentSkipTests {
    let intro = MediaSegment(kind: .intro, start: 10, end: 30)
    @Test func offButtonAndInstantRespectPause() {
        var policy = SegmentSkipPolicy()
        #expect(policy.update(intro, mode: .off, playing: true, now: 0) == .hidden)
        #expect(policy.update(intro, mode: .button, playing: true, now: 1) == .offer(remaining: nil))
        #expect(policy.update(intro, mode: .autoInstant, playing: false, now: 2) == .offer(remaining: nil))
        #expect(policy.update(intro, mode: .autoInstant, playing: true, now: 3) == .skip)
        _ = policy.update(nil, mode: .autoInstant, playing: true, now: 4)
        #expect(policy.update(intro, mode: .autoInstant, playing: true, now: 5) == .offer(remaining: nil))
    }
    @Test func delayFreezesAcrossPauseBufferingAndSeek() {
        var policy = SegmentSkipPolicy()
        #expect(policy.update(intro, mode: .autoDelay, playing: true, now: 0) == .offer(remaining: 5))
        #expect(policy.update(intro, mode: .autoDelay, playing: true, now: 2) == .offer(remaining: 3))
        #expect(policy.update(intro, mode: .autoDelay, playing: false, now: 3) == .offer(remaining: 3))
        #expect(policy.update(intro, mode: .autoDelay, playing: false, now: 100) == .offer(remaining: 3))
        #expect(policy.update(intro, mode: .autoDelay, playing: true, now: 101) == .offer(remaining: 3))
        #expect(policy.update(intro, mode: .autoDelay, playing: true, now: 104) == .skip)
        _ = policy.update(nil, mode: .autoDelay, playing: true, now: 105)
        #expect(policy.update(intro, mode: .autoDelay, playing: true, now: 106) == .offer(remaining: nil))
    }
    @Test func cancellationManualSkipModesAndNewItemReset() {
        var policy = SegmentSkipPolicy()
        _ = policy.update(intro, mode: .autoDelay, playing: true, now: 0)
        policy.dismiss(intro)
        #expect(policy.update(intro, mode: .autoDelay, playing: true, now: 10) == .hidden)
        policy = SegmentSkipPolicy()
        _ = policy.update(intro, mode: .autoDelay, playing: true, now: 11)
        _ = policy.update(intro, mode: .button, playing: true, now: 12)
        #expect(policy.update(intro, mode: .autoDelay, playing: true, now: 13) == .offer(remaining: 5))
        policy.markSkipped(intro)
        #expect(policy.update(intro, mode: .autoInstant, playing: true, now: 14) == .offer(remaining: nil))
        let ad = MediaSegment(kind: .commercial, start: 30, end: 40)
        #expect(policy.update(ad, mode: .autoInstant, playing: true, now: 15) == .offer(remaining: nil))
        #expect(MediaSegment.sanitized([.init(kind: .intro, start: 0, end: .infinity)], duration: 100).isEmpty)
    }
}
