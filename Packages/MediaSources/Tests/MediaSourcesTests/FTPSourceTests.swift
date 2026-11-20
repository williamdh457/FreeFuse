import Foundation
import XCTest
@testable import MediaSources

final class FTPListingTests: XCTestCase {
    func testMLSDAndUnixAndDOSListings() {
        let mlsd = "type=cdir;modify=20240101000000; .\r\ntype=dir;modify=20240102030405; Season 1\r\ntype=file;size=1234;modify=20240102030405; A Movie (2020).mkv\r\ntype=file;size=1; .DS_Store\r\n"
        let m = FTPListing.parseMLSD(mlsd, in: "/Movies")
        XCTAssertEqual(m.map(\.name), ["Season 1", "A Movie (2020).mkv"])
        XCTAssertEqual(m[1].size, 1234); XCTAssertEqual(m[1].path, "/Movies/A Movie (2020).mkv"); XCTAssertTrue(m[0].isDirectory)
        XCTAssertNotNil(m[1].modified)
        let unix = "total 2\ndrwxr-xr-x 2 ftp ftp 4096 Jan 01 12:00 Some Dir\n-rw-r--r-- 1 ftp ftp  987654321 Mar 3  2021 Two  Spaces.mp4\nlrwxrwxrwx 1 ftp ftp 5 Jan 1 12:00 link.mkv -> target.mkv\n"
        let u = FTPListing.parseLIST(unix, in: "/")
        XCTAssertEqual(u.map(\.name), ["Some Dir", "Two  Spaces.mp4", "link.mkv"])
        XCTAssertEqual(u[1].size, 987654321)
        let dos = "01-02-24  03:04PM       <DIR>          TV Shows\r\n01-02-24  03:04PM            12345 movie.avi\r\n"
        let d = FTPListing.parseLIST(dos, in: "/")
        XCTAssertEqual(d.map(\.name), ["TV Shows", "movie.avi"]); XCTAssertTrue(d[0].isDirectory); XCTAssertEqual(d[1].size, 12345)
    }
}

/// Runs against Fixtures/ftp_server.py (stdlib Python, loopback only).
final class FTPSourceServerTests: XCTestCase {
    var process: Process!
    var root: URL!
    var port = 0

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("ff-ftp-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Movies"), withIntermediateDirectories: true)
        var bytes = [UInt8](repeating: 0, count: 5 << 20)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 13) }
        try Data(bytes).write(to: root.appendingPathComponent("Movies/Blob (2020).mkv"))
        try Data("1\n00:00:01,000 --> 00:00:02,000\nhi\n".utf8).write(to: root.appendingPathComponent("Movies/Blob (2020).zh.srt"))
        try Data("x".utf8).write(to: root.appendingPathComponent("Movies/delete me.mkv"))
        try startServer(env: [:])
    }

    func startServer(env: [String: String]) throws {
        process?.terminate()
        let script = Bundle.module.url(forResource: "Fixtures/ftp_server", withExtension: "py")!
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", script.path, root.path, "ffuser", "ffpass"]
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let out = Pipe(); p.standardOutput = out
        try p.run(); process = p
        let line = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
        port = Int(line.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        XCTAssertGreaterThan(port, 0)
    }

    override func tearDown() { process?.terminate(); try? FileManager.default.removeItem(at: root) }

    func source(password: String = "ffpass") -> FTPSource {
        FTPSource(host: "127.0.0.1", port: port, username: "ffuser", password: password)
    }

    func testBrowseReadSeekAndSidecars() async throws {
        let s = source()
        try await s.testConnection()
        let top = try await s.list(path: "/")
        XCTAssertEqual(top.map(\.name), ["Movies"])
        let movies = try await s.list(path: "/Movies")
        let video = try XCTUnwrap(movies.first { $0.name == "Blob (2020).mkv" })
        XCTAssertEqual(video.size, 5 << 20)
        let item = try await s.playable(for: video)
        XCTAssertNil(item.url.user); XCTAssertFalse(item.url.absoluteString.contains("ffpass"))
        XCTAssertEqual(item.externalSubtitles.count, 1)
        let reader = try XCTUnwrap(item.reader).make()
        let expected = try Data(contentsOf: root.appendingPathComponent("Movies/Blob (2020).mkv"))
        XCTAssertEqual(reader.size, Int64(expected.count))
        // sequential, backward hop, far seek, tail and past-EOF
        for (off, n) in [(0, 65536), (65536, 1 << 20), (4096, 100), (4_000_000, 300_000), (expected.count - 10, 100), (expected.count, 10)] {
            let got = try reader.read(at: Int64(off), count: n)
            XCTAssertEqual(got, expected.subdata(in: min(off, expected.count)..<min(off + n, expected.count)), "offset \(off)")
        }
        reader.cancel()
        XCTAssertThrowsError(try reader.read(at: 0, count: 10))
    }

    func testListFallsBackToLISTAndRejectsBadLogin() async throws {
        try startServer(env: ["FTP_NO_MLSD": "1"])
        let movies = try await source().list(path: "/Movies")
        XCTAssertEqual(Set(movies.map(\.name)), ["Blob (2020).mkv", "Blob (2020).zh.srt", "delete me.mkv"])
        XCTAssertEqual(movies.first { $0.name == "Blob (2020).mkv" }?.size, 5 << 20)
        do { try await source(password: "nope").testConnection(); XCTFail("bad login accepted") }
        catch MediaSourceError.authenticationFailed {}
    }

    func testReaderBackedDownloadCompletes() async throws {
        let s = source()
        let listing = try await s.list(path: "/Movies")
        let video = try XCTUnwrap(listing.first { $0.name == "Blob (2020).mkv" })
        let dir = root.appendingPathComponent("dl")
        let m = DownloadManager(directory: dir)
        let id = await m.enqueue(try await s.playable(for: video))
        let done = await m.waitUntilFinished(id: id)
        XCTAssertEqual(done?.state, .completed)
        let local = try XCTUnwrap(done?.localURL)
        XCTAssertEqual(try Data(contentsOf: local), try Data(contentsOf: root.appendingPathComponent("Movies/Blob (2020).mkv")))
    }

    func testRenameAndDelete() async throws {
        let s = source()
        let entry = SourceEntry(name: "delete me.mkv", isDirectory: false, path: "/Movies/delete me.mkv")
        do { _ = try await s.rename(entry, to: "Blob (2020).mkv"); XCTFail("overwrote") } catch {}
        let renamed = try await s.rename(entry, to: "Gone (2001).mkv")
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Movies/Gone (2001).mkv").path))
        try await s.delete(renamed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Movies/Gone (2001).mkv").path))
        XCTAssertTrue(s.deletionIsPermanent)
    }
}
