import Foundation
import GRDB
import MediaLibrary
import MediaSources
import XCTest
@testable import FreeFuseBackend

/// Simulates an external disk with a small local disk image (no downloads): unplug, empty leftover
/// mount point and replug must never mark library files missing.
final class AvailabilityTests: XCTestCase {
    private var temp: URL!
    private var mountPoint: URL { temp.appendingPathComponent("mnt") }
    private var image: URL { temp.appendingPathComponent("disk.dmg") }

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-avail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        _ = try? hdiutil(["detach", mountPoint.path, "-force"])
        try? FileManager.default.removeItem(at: temp)
    }

    @discardableResult
    private func hdiutil(_ args: [String]) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil"); p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        try p.run(); p.waitUntilExit()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard p.terminationStatus == 0 else { throw NSError(domain: "hdiutil", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: text]) }
        return text
    }

    private func attach() throws { try hdiutil(["attach", image.path, "-nobrowse", "-mountpoint", mountPoint.path]) }

    func testUnplugEmptyMountPointAndReplug() async throws {
        try hdiutil(["create", "-size", "40m", "-fs", "APFS", "-volname", "FFTestDisk", "-o", image.path])
        try attach()
        let movies = mountPoint.appendingPathComponent("Movies")
        try FileManager.default.createDirectory(at: movies, withIntermediateDirectories: true)
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Samples/Movies/Inception (2010).mkv")
        try FileManager.default.copyItem(at: samples, to: movies.appendingPathComponent("Inception (2010).mkv"))

        let registry = SourceRegistry(fileURL: temp.appendingPathComponent("sources.json"))
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: temp.appendingPathComponent("data"),
            cacheDirectory: temp.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var config = SourceConfiguration.local(movies, name: "移动硬盘")
        config.indexing = SourceIndexingOptions(preCacheArtwork: false, skipFrameExtractionOnProtectedDisk: false)
        let id = try await backend.addSource(config)
        let stored = await registry.configuration(id: id)
        XCTAssertNotNil(stored?.volumeUUID)
        XCTAssertEqual(stored?.volumeRelativePath, "Movies")
        let online = await backend.availability(of: id)
        XCTAssertEqual(online, .online)
        _ = try await backend.scan(connectionID: id)
        var list = try await backend.store.movies()
        XCTAssertEqual(list.map(\.movie.title), ["Inception"])
        XCTAssertEqual(list.first?.isOffline, false)
        let scope = try await backend.sourceScope(for: .connection(id))
        XCTAssertEqual(scope.sourceIDs?.count, 1)

        // Unplug.
        try hdiutil(["detach", mountPoint.path])
        await backend.refreshAvailability(connectionID: id)
        if case .offline = await backend.availability(of: id) {} else { XCTFail("expected offline") }
        list = try await backend.store.movies()
        XCTAssertEqual(list.first?.isOffline, true, "unplugged items stay listed, grayed")
        do { _ = try await backend.scan(connectionID: id); XCTFail("scan must refuse an offline disk") }
        catch BackendError.sourceOffline {}
        do { _ = try await backend.playback(for: .movie(list[0].id)); XCTFail("offline copy must not play") }
        catch BackendError.sourceOffline {}
        var missing = try await backend.store.counts().missingFiles
        XCTAssertEqual(missing, 0)

        // A leftover empty mount point on the boot disk is still "offline", not "all files deleted".
        try FileManager.default.createDirectory(at: movies, withIntermediateDirectories: true)
        await backend.refreshAvailability(connectionID: id)
        if case .offline = await backend.availability(of: id) {} else { XCTFail("empty mount point must read as offline") }
        do { _ = try await backend.scan(connectionID: id); XCTFail("scan must refuse a wrong volume") }
        catch BackendError.sourceOffline {}
        missing = try await backend.store.counts().missingFiles
        XCTAssertEqual(missing, 0)

        // Replug.
        try FileManager.default.removeItem(at: mountPoint)
        try attach()
        await backend.refreshAvailability(connectionID: id)
        let back = await backend.availability(of: id)
        XCTAssertEqual(back, .online)
        list = try await backend.store.movies()
        XCTAssertEqual(list.first?.isOffline, false)
        let version = try await backend.playableVersion(of: .movie(list[0].id))
        XCTAssertTrue(version.isPlayable)
        XCTAssertEqual(version.sourceName, "移动硬盘")
    }

    func testOfflineSourceSkipsFrameExtractionAndKeepsCachedArtwork() async throws {
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Samples/Movies")
        let registry = SourceRegistry(fileURL: temp.appendingPathComponent("sources.json"))
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(dataDirectory: temp.appendingPathComponent("data"),
            cacheDirectory: temp.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        var config = SourceConfiguration.local(samples, name: "离线盘")
        config.indexing = SourceIndexingOptions(preCacheArtwork: false, skipFrameExtractionOnProtectedDisk: false)
        let id = try await backend.addSource(config)
        _ = try await backend.scan(connectionID: id)
        let movies = try await backend.store.movies()
        let first = try XCTUnwrap(movies.first { $0.movie.title == "Inception" })
        let second = try XCTUnwrap(movies.first { $0.movie.title == "The Matrix" })

        // Pre-generate artwork for `first` while online, leave `second` without cached artwork.
        let cached = try await backend.prepareArtwork(for: .movie(first.id))
        XCTAssertGreaterThan(cached.width, 0)

        // Mark source offline.
        let srcIDs = try await backend.store.sources().compactMap(\.id)
        try await backend.store.setOnline(false, sourceIDs: srcIDs)

        // Cached artwork still resolves immediately offline without calling resolve/frame extraction.
        let stillThere = try await backend.prepareArtwork(for: .movie(first.id))
        XCTAssertEqual(stillThere.url, cached.url)

        // Uncached offline movie refuses to probe/extract frames (0 I/O, 0 traffic) and throws imageUnavailable.
        do {
            _ = try await backend.prepareArtwork(for: .movie(second.id))
            XCTFail("offline source without cached artwork must not run frame extraction")
        } catch BackendError.imageUnavailable {
            // Expected.
        }
    }
}
