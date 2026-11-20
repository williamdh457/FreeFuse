import Foundation
import XCTest
@testable import MediaSources

final class FileOperationsTests: XCTestCase {
    func testLocalRenameKeepsFolderAndRejectsBadNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ff-fileops-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Movies"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("x".utf8).write(to: root.appendingPathComponent("Movies/a.mkv"))
        try Data("y".utf8).write(to: root.appendingPathComponent("Movies/b.mkv"))
        let source = LocalSource(rootURL: root)
        let entry = SourceEntry(name: "a.mkv", isDirectory: false, path: "/Movies/a.mkv")
        let renamed = try await source.rename(entry, to: "  Heat (1995).mkv ")
        XCTAssertEqual(renamed.path, "/Movies/Heat (1995).mkv")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Movies/Heat (1995).mkv").path))
        for bad in ["", "..", "x/y.mkv", ".hidden.mkv", "a:b"] {
            do { _ = try await source.rename(renamed, to: bad); XCTFail("accepted \(bad)") } catch {}
        }
        do { _ = try await source.rename(renamed, to: "b.mkv"); XCTFail("overwrote existing file") } catch {}
        XCTAssertFalse(source.deletionIsPermanent)
    }
}

final class MediaSegmentTests: XCTestCase {
    func testEmbyMarkersPairAndCreditsRunToEnd() {
        let t: (Double) -> Double = { $0 * 10_000_000 }
        let s = JellyfinSource.embySegments([(t(0), "Chapter"), (t(30), "IntroStart"), (t(95), "IntroEnd"), (t(1300), "CreditsStart"), (t(5), "IntroEnd")],
                                            runtime: 1400)
        XCTAssertEqual(s, [MediaSegment(kind: .intro, start: 30, end: 95), MediaSegment(kind: .credits, start: 1300, end: 1400)])
        XCTAssertEqual(MediaSegment.sanitized([MediaSegment(kind: .intro, start: 10, end: 10.5), MediaSegment(kind: .credits, start: 50, end: 900)], duration: 100),
                       [MediaSegment(kind: .credits, start: 50, end: 100)])
    }
}
