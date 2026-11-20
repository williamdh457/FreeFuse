import Foundation
import GRDB
import MediaLibrary
import MediaSources
import XCTest
@testable import FreeFuseBackend

private actor CloudFixtureAPI: CloudDriveAPI {
    nonisolated let provider: CloudProvider = .dropbox
    let sample: URL
    var broken = false
    init(sample: URL) { self.sample = sample }
    func setBroken(_ value: Bool) { broken = value }
    func accountName() async throws -> String { "Cloud fixture" }
    func list(folder: CloudItem?, marker: String?) async throws -> CloudPage {
        if folder == nil {
            return CloudPage(items: [CloudItem(id: "movies", name: "Movies", isFolder: true)], next: nil)
        }
        if folder?.id == "movies" {
            if broken { throw URLError(.timedOut) }
            // A Drive-style shortcut back to this directory must not recurse forever.
            return CloudPage(items: [CloudItem(id: "movies", name: "Loop", isFolder: true),
                                     CloudItem(id: "film", name: "Inception.2010.mkv", isFolder: false, size: 100, modified: .distantPast)], next: nil)
        }
        return CloudPage(items: [], next: nil)
    }
    func link(for file: CloudItem) async throws -> ResolvedLink { ResolvedLink(url: sample) }
}

final class CloudBackendTests: XCTestCase {
    func testCloudScanPlaybackAndIncompleteDirectoryPreservesFiles() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let samples = root.appendingPathComponent("Samples/Movies")
        let sample = try XCTUnwrap(FileManager.default.enumerator(at: samples, includingPropertiesForKeys: nil)?.allObjects.compactMap { $0 as? URL }.first { $0.lastPathComponent.hasPrefix("Inception") && $0.pathExtension == "mkv" })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-cloud-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let api = CloudFixtureAPI(sample: sample)
        let id = UUID()
        let source = CloudDriveSource(id: id, api: api)
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"),
                                      keychain: KeychainStore(service: "test.cloud.backend.\(UUID())"), factory: { _, _ in source })
        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var config = SourceConfiguration.cloud(.dropbox, id: id)
        config.indexing = SourceIndexingOptions(preCacheArtwork: false)
        try await backend.addSource(config)
        let scan = try await backend.scan(connectionID: id)
        XCTAssertEqual(scan.added, 1); XCTAssertEqual(scan.probeFailures, 0)
        let movies = try await backend.store.movies()
        let movie = try XCTUnwrap(movies.first)
        XCTAssertEqual(movie.versionCount, 1)
        let session = try await backend.playback(for: .movie(movie.id))
        try await session.start(muted: true)
        // Startup takes ~0.2–0.6 s in debug builds under load; poll instead of a fixed sleep so the test checks
        // that playback advances, not how fast this machine happens to be.
        var snapshot = await session.snapshot()
        let deadline = Date().addingTimeInterval(5)
        while snapshot.position <= 0, Date() < deadline { try await Task.sleep(for: .milliseconds(20)); snapshot = await session.snapshot() }
        XCTAssertGreaterThan(snapshot.position, 0)
        try await session.close()
        await api.setBroken(true)
        _ = try await backend.scan(connectionID: id)
        let missing = try await backend.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM media_file WHERE isMissing = 1") }
        XCTAssertEqual(missing, 0)
        let paths = try await backend.database.reader.read { try String.fetchAll($0, sql: "SELECT path FROM media_file") }
        XCTAssertEqual(paths, ["Movies/Inception.2010.mkv"])
    }
}
