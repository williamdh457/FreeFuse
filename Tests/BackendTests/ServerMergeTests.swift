import XCTest
@testable import FreeFuseBackend

final class ServerMergeTests: XCTestCase {
    func testSeasonNamedShowRecoversFolderName() {
        XCTAssertEqual(FreeFuseBackend.recoveredShowTitle("第1季", episodePaths: ["/media/TV Shows/黑镜/第1季/黑镜 第1季 第1集.mp4"]), "黑镜")
        XCTAssertEqual(FreeFuseBackend.recoveredShowTitle("Season 2", episodePaths: ["\\\\nas\\tv\\Fargo\\Season 2\\e1.mkv"]), "Fargo")
        XCTAssertEqual(FreeFuseBackend.recoveredShowTitle("Breaking Bad", episodePaths: ["/x/Breaking Bad/Season 01/a.mkv"]), "Breaking Bad")
        XCTAssertEqual(FreeFuseBackend.recoveredShowTitle("第1季", episodePaths: []), "第1季")
    }
    func testServerOnlyReplacesWeakMetadata() {
        XCTAssertTrue(FreeFuseBackend.serverOwnsMetadata(nil, isLocked: false))
        XCTAssertFalse(FreeFuseBackend.serverOwnsMetadata(nil, isLocked: false, matchKey: "shameless us"))
        XCTAssertFalse(FreeFuseBackend.serverOwnsMetadata("filename", isLocked: false))
        XCTAssertFalse(FreeFuseBackend.serverOwnsMetadata("tvmaze", isLocked: false))
        XCTAssertFalse(FreeFuseBackend.serverOwnsMetadata("server", isLocked: true))
    }
}
