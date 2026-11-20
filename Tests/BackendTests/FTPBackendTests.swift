import Foundation
import MediaSources
import XCTest
@testable import FreeFuseBackend

/// FTP end to end: scan through MLSD, probe/play through the reader path (no URL protocol in FFmpeg).
final class FTPBackendTests: XCTestCase {
    func testFTPScanAndPlaybackThroughReader() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = root.appendingPathComponent("Packages/MediaSources/Tests/MediaSourcesTests/Fixtures/ftp_server.py")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-I", script.path, root.appendingPathComponent("Samples").path, "ffuser", "ffpass"]
        let out = Pipe(); p.standardOutput = out
        try p.run(); defer { p.terminate() }
        let port = try XCTUnwrap(Int(String(decoding: out.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-ftp-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let keychain = KeychainStore(service: "dev.freefuse.backend.test." + UUID().uuidString)
        defer { try? keychain.deleteEverything() }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: keychain)
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var source = SourceConfiguration.ftp(URL(string: "ftp://127.0.0.1:\(port)/Movies")!, username: "ffuser")
        source.indexing = SourceIndexingOptions(preCacheArtwork: false)
        try await backend.addSource(source, password: "ffpass")
        let scan = try await backend.scan(connectionID: source.id)
        XCTAssertEqual(scan.added, 6); XCTAssertEqual(scan.probeFailures, 0)
        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first { $0.movie.title == "Inception" })
        let session = try await backend.playback(for: .movie(movie.id))
        try await session.start(muted: true)
        try await Task.sleep(for: .milliseconds(800))
        let snapshot = await session.snapshot()
        XCTAssertGreaterThan(snapshot.position, 0)
        try await session.seek(to: 8)
        try await Task.sleep(for: .milliseconds(600))
        let after = await session.snapshot()
        XCTAssertGreaterThan(after.position, 7)
        try await session.close()
    }
}

/// UPnP end to end against the Emby test container's DLNA server (FREEFUSE_IT=1).
final class UPnPBackendTests: XCTestCase {
    func testDLNAScanDeduplicatesVirtualFoldersAndPlays() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FREEFUSE_IT"] == "1", "needs the test servers")
        let (info, _) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:8097/emby/System/Info/Public")!)
        let id = try XCTUnwrap((try JSONSerialization.jsonObject(with: info) as? [String: Any])?["Id"] as? String)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-upnp-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), keychain: KeychainStore(service: "dev.freefuse.backend.test." + UUID().uuidString))
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var source = SourceConfiguration.upnp(URL(string: "http://127.0.0.1:8097/dlna/\(id)/description.xml")!)
        source.indexing = SourceIndexingOptions(preCacheArtwork: false)
        try await backend.addSource(source)
        let scan = try await backend.scan(connectionID: source.id)
        XCTAssertGreaterThan(scan.added, 3); XCTAssertEqual(scan.probeFailures, 0)
        // Emby lists every movie under Latest / Movies / Folders: each must be indexed once.
        let movies = try await backend.store.movies()
        let dune = try XCTUnwrap(movies.first { $0.movie.title.hasPrefix("Dune") })
        XCTAssertEqual(dune.versionCount, 1)
        let session = try await backend.playback(for: .movie(try XCTUnwrap(dune.movie.id)))
        try await session.start(muted: true)
        try await Task.sleep(for: .milliseconds(800))
        let position = await session.snapshot().position
        XCTAssertGreaterThan(position, 0)
        try await session.close()
    }
}
