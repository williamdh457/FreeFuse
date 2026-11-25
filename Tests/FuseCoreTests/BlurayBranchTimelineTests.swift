import XCTest
@testable import FuseCore

final class BlurayBranchTimelineTests: XCTestCase {
    func testBranchMappingKeepsSharedTimestampsAndMPEGWrap() throws {
        let wrap = UInt64(1) << 33
        let timeline = try XCTUnwrap(BlurayBranchTimeline(items: [
            .init(packets: 100, start90k: 0, in90k: wrap - 120_000, out90k: wrap - 30_000),
            .init(packets: 50, start90k: 90_000, in90k: 900_000, out90k: 945_000)
        ], titleSize: 150 * 192))
        XCTAssertEqual(timeline.duration, 1.5)
        XCTAssertEqual(timeline.titleTimestamp90k(-31_800, at: 100 * 192 - 1), 88_200)
        XCTAssertEqual(timeline.titleTimestamp90k(900_000, at: 100 * 192), 90_000)
        XCTAssertEqual(timeline.titleTimestamp90k(903_750, at: 100 * 192 + 4), 93_750)
        XCTAssertEqual(timeline.titleTimestamp90k(898_200, at: 100 * 192 + 4), 88_200)
        XCTAssertNil(timeline.titleTimestamp90k(0, at: -1))
        XCTAssertNil(timeline.titleTimestamp90k(0, at: 150 * 192))
    }

    func testRejectsInconsistentDiscMetadata() {
        let items: [BlurayBranchTimeline.PlayItem] = [
            .init(packets: 2, start90k: 0, in90k: 900, out90k: 950),
            .init(packets: 3, start90k: 50, in90k: 700, out90k: 1200)
        ]
        XCTAssertNil(BlurayBranchTimeline(items: items, titleSize: 4 * 192))
        XCTAssertNil(BlurayBranchTimeline(items: [
            items[0], .init(packets: 3, start90k: 49, in90k: 700, out90k: 1200)
        ], titleSize: 5 * 192))
    }
}
