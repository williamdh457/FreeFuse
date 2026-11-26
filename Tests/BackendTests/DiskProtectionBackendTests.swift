import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources
import XCTest
@testable import FreeFuseBackend

final class DiskProtectionBackendTests: XCTestCase {
    private var temp: URL!

    private var samplesRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Samples", isDirectory: true)
    }

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-diskprot-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testProtectedLocalDiskDefersProbeSkipsFrameExtractionAndBackfillsOnPlayback() async throws {
        let mediaDir = temp.appendingPathComponent("ExternalDrive", isDirectory: true)
        let movieFolder = mediaDir.appendingPathComponent("Inception (2010)", isDirectory: true)
        try FileManager.default.createDirectory(at: movieFolder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: samplesRoot.appendingPathComponent("Movies/Inception (2010).mkv"),
            to: movieFolder.appendingPathComponent("Inception (2010).mkv")
        )
        let noPosterFolder = mediaDir.appendingPathComponent("Interstellar (2014)", isDirectory: true)
        try FileManager.default.createDirectory(at: noPosterFolder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: samplesRoot.appendingPathComponent("Movies/Interstellar (2014).mp4"),
            to: noPosterFolder.appendingPathComponent("Interstellar (2014).mp4")
        )

        let detector = DiskProfileDetector { _ in .rotationalHDD }
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data"),
            cacheDirectory: temp.appendingPathComponent("cache"),
            onlineMetadata: false,
            diskProfileDetector: detector
        ))

        let config = SourceConfiguration.local(mediaDir, name: "Mechanical HDD")
        let id = try await backend.addSource(config)
        let stored = await backend.registry.configuration(id: id)
        XCTAssertEqual(stored?.indexing?.diskProtection, true)
        XCTAssertEqual(stored?.indexing?.preCacheDetails, false)
        XCTAssertNil(stored?.indexing?.preCacheDetailsExplicit)
        XCTAssertEqual(stored?.indexing?.autoScan, true)
        XCTAssertNil(stored?.indexing?.backgroundScanOnProtectedDisk)
        let profile = await backend.diskProfile(for: id)
        XCTAssertEqual(profile, .rotationalHDD)
        let isProtected = await backend.isDiskProtected(connectionID: id)
        XCTAssertTrue(isProtected)

        // Protected disk does NOT schedule 60-second background polling.
        let nextProbeDate = await backend.nextProbe[id]
        XCTAssertEqual(nextProbeDate, .distantFuture)

        // Scan defers probing -> all files probeState == "deferred", duration == nil.
        let summary = try await backend.scan(connectionID: id)
        XCTAssertEqual(summary.added, 2)
        let files = try await backend.database.reader.read { try MediaFile.fetchAll($0) }
        XCTAssertEqual(files.count, 2)
        XCTAssertTrue(files.allSatisfy { $0.probeState == "deferred" && $0.duration == nil })

        // ArtworkService skips video frame extraction on protected disk when no local poster exists.
        let movies = try await backend.store.movies()
        let inception = try XCTUnwrap(movies.first { $0.movie.title == "Inception" })
        do {
            _ = try await backend.prepareArtwork(for: .movie(inception.id))
            XCTFail("Protected disk without local/network poster must skip video frame extraction")
        } catch BackendError.imageUnavailable {
            // Expected
        }

        // ensureTechnicalDetails lazily probes and persists one file.
        let interstellar = try XCTUnwrap(movies.first { $0.movie.title == "Interstellar" })
        let interstellarRawID = try await backend.store.versions(of: .movie(interstellar.id)).first?.file.id
        let interstellarFileID = try XCTUnwrap(interstellarRawID)
        let details = try await backend.ensureTechnicalDetails(fileID: interstellarFileID)
        XCTAssertGreaterThan(details?.duration ?? 0, 0)
        let updatedInterstellarFile = try await backend.database.reader.read { try MediaFile.fetchOne($0, key: interstellarFileID) }
        XCTAssertEqual(updatedInterstellarFile?.probeState, "ready")

        // Playback on deferred file (Inception) opens once and backfills Demuxer.info into SQLite!
        let inceptionRawID = try await backend.store.versions(of: .movie(inception.id)).first?.file.id
        let inceptionFileID = try XCTUnwrap(inceptionRawID)
        let session = try await backend.playback(for: .movie(inception.id))
        let beforeStart = try await backend.database.reader.read { try MediaFile.fetchOne($0, key: inceptionFileID) }
        XCTAssertEqual(beforeStart?.probeState, "deferred", "playback(for:) must not double-open before engine.open")

        try await session.start(muted: true)
        let afterStart = try await backend.database.reader.read { try MediaFile.fetchOne($0, key: inceptionFileID) }
        XCTAssertEqual(afterStart?.probeState, "ready")
        XCTAssertGreaterThan(afterStart?.duration ?? 0, 0)
        XCTAssertNotNil(afterStart?.videoCodec)
        try await session.close()

        // Unmounted protected source preserves detected disk profile & disk protection without touching boot SSD.
        let unmountDir = temp.appendingPathComponent("custom-mount-root", isDirectory: true)
        try FileManager.default.createDirectory(at: unmountDir, withIntermediateDirectories: true)
        let mountCfg = SourceConfiguration.local(unmountDir, name: "Removable Mounted")
        let mountID = try await backend.addSource(mountCfg)
        let savedMount = await backend.registry.configuration(id: mountID)
        XCTAssertEqual(savedMount?.indexing?.detectedDiskProfileRaw, DiskProfile.rotationalHDD.rawValue)

        try FileManager.default.removeItem(at: unmountDir)
        let unmountedProtected = await backend.isDiskProtected(connectionID: mountID)
        let unmountedProfile = await backend.diskProfile(for: mountID)
        XCTAssertTrue(unmountedProtected)
        XCTAssertEqual(unmountedProfile, .rotationalHDD)
    }

    func testInternalSSDIsProtectedByDefaultWithoutIOThrottling() async throws {
        let mediaDir = temp.appendingPathComponent("internal-ssd-media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: samplesRoot.appendingPathComponent("Movies/Inception (2010).mkv"),
            to: mediaDir.appendingPathComponent("Inception (2010).mkv")
        )

        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data-ssd"),
            cacheDirectory: temp.appendingPathComponent("cache-ssd"),
            onlineMetadata: false,
            diskProfileDetector: DiskProfileDetector { _ in .internalSSD }
        ))

        let id = try await backend.addSource(SourceConfiguration.local(mediaDir, name: "Internal SSD"))
        let stored = await backend.registry.configuration(id: id)
        XCTAssertEqual(stored?.indexing?.diskProtection, true)
        XCTAssertEqual(stored?.indexing?.preCacheDetails, false)
        XCTAssertNil(stored?.indexing?.preCacheDetailsExplicit)
        XCTAssertEqual(stored?.indexing?.detectedDiskProfileRaw, DiskProfile.internalSSD.rawValue)

        let profile = await backend.diskProfile(for: id)
        XCTAssertEqual(profile, .internalSSD)
        XCTAssertEqual(profile?.requiresIOThrottling, false)
        let isProtected = await backend.isDiskProtected(connectionID: id)
        XCTAssertTrue(isProtected)
        let nextProbeDate = await backend.nextProbe[id]
        XCTAssertEqual(nextProbeDate, .distantFuture)

        let summary = try await backend.scan(connectionID: id)
        XCTAssertEqual(summary.added, 1)
        let files = try await backend.database.reader.read { try MediaFile.fetchAll($0) }
        XCTAssertEqual(files.count, 1)
        XCTAssertEqual(files[0].probeState, "deferred")
        XCTAssertNil(files[0].duration)

        let allMovies = try await backend.store.movies()
        let movie = try XCTUnwrap(allMovies.first)
        do {
            _ = try await backend.prepareArtwork(for: .movie(movie.id))
            XCTFail("Internal SSD with default protection must skip video frame extraction when no local poster exists")
        } catch BackendError.imageUnavailable {}

        let session = try await backend.playback(for: .movie(movie.id))
        try await session.start(muted: true)
        let afterStart = try await backend.database.reader.read { try MediaFile.fetchOne($0, key: files[0].id!) }
        XCTAssertEqual(afterStart?.probeState, "ready")
        XCTAssertGreaterThan(afterStart?.duration ?? 0, 0)
        try await session.close()
    }
}
