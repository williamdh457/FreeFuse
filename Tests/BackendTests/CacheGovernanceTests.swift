import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources
import XCTest
@testable import FreeFuseBackend

final class CacheGovernanceTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-cache-gov-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    func testL1BackupExclusionLegacyMigrationAndHotspotProtectedTrim() async throws {
        let dataDir = temp.appendingPathComponent("data", isDirectory: true)
        let cacheDir = temp.appendingPathComponent("cache", isDirectory: true)
        let legacyThumbs = cacheDir.appendingPathComponent("thumbs", isDirectory: true)
        let legacyArtwork = cacheDir.appendingPathComponent("artwork", isDirectory: true)
        let legacyGenerated = cacheDir.appendingPathComponent("generated", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyThumbs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyArtwork, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyGenerated, withIntermediateDirectories: true)

        let thumbData = Data(repeating: 0x11, count: 64 << 10)
        try thumbData.write(to: legacyThumbs.appendingPathComponent("legacy-thumb.jpg"))
        try thumbData.write(to: legacyArtwork.appendingPathComponent("legacy-art.jpg"))
        try thumbData.write(to: legacyGenerated.appendingPathComponent("legacy-gen.png"))

        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: dataDir, cacheDirectory: cacheDir, onlineMetadata: false
        ))

        let gov = backend.cacheGovernance
        let excluded = try gov.l1Directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)

        // Legacy files migrated smoothly into PersistentCache/
        XCTAssertTrue(FileManager.default.fileExists(atPath: gov.l1ThumbsDirectory.appendingPathComponent("legacy-thumb.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: gov.l1ArtworkDirectory.appendingPathComponent("legacy-art.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: gov.l1GeneratedDirectory.appendingPathComponent("legacy-gen.png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyThumbs.path))

        // Seed a favorite movie pointing to a hotspot generated poster, plus cold files exceeding L1 quota.
        let hotspotPoster = gov.l1GeneratedDirectory.appendingPathComponent("hotspot-poster.png")
        try Data(repeating: 0x22, count: 64 << 20).write(to: hotspotPoster)
        let movieID: Int64 = try await backend.database.writer.write { db in
            let movie = try Movie(title: "Hotspot Movie", posterPath: hotspotPoster.path).insertAndFetch(db)
            return movie.id!
        }
        try await backend.store.setFavorite(.movie(movieID), true)
        // Make hotspot poster look older than cold files to prove hotspot protection beats mtime!
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: hotspotPoster.path)

        var coldFiles: [URL] = []
        for i in 0..<4 {
            let cold = gov.l1ThumbsDirectory.appendingPathComponent("cold-\(i).bin")
            try Data(repeating: UInt8(i), count: 64 << 20).write(to: cold)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double(i * 10 - 100))], ofItemAtPath: cold.path)
            coldFiles.append(cold)
        }

        // L1 quota min is 256 MB; total is 320 MB (64 MB hotspot + 256 MB cold) -> trims non-hotspot LRU down to 80% (204.8 MB).
        await backend.setCacheQuotas(l1MaxBytes: 256 << 20)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hotspotPoster.path), "Favorite poster must survive L1 eviction")
        XCTAssertFalse(FileManager.default.fileExists(atPath: coldFiles[0].path), "Oldest cold file must be evicted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: coldFiles[1].path), "Second oldest cold file must be evicted to reach 80%")
        let report = await backend.cacheUsageReport()
        XCTAssertLessThanOrEqual(report.l1.usedBytes, (256 << 20) * 85 / 100)
    }

    func testL2L3QuotasTTLAndLiveStreamingCacheUpdate() async throws {
        let dataDir = temp.appendingPathComponent("data", isDirectory: true)
        let cacheDir = temp.appendingPathComponent("cache", isDirectory: true)
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: dataDir, cacheDirectory: cacheDir, onlineMetadata: false, streamingCache: .automatic
        ))
        let gov = backend.cacheGovernance

        // L2 quota clamped between 128 MB and 4 GB and <= 10% free disk space.
        await backend.setCacheQuotas(l2MaxBytes: 10 << 30)
        let quotas = await gov.quotas()
        XCTAssertEqual(quotas.l2MaxBytes, 4 << 30)
        XCTAssertLessThanOrEqual(quotas.l2EffectiveMaxBytes, quotas.l2MaxBytes)

        // Default `.limited` presets (both 128 MB and 512 MB cold-start defaults) honour the configured L2 effective cap.
        await backend.setCacheQuotas(l2MaxBytes: 1 << 30)
        let limitedCfg = await gov.streamingCacheConfiguration(basedOn: .limited)
        let coldStartLimitedCfg = await gov.streamingCacheConfiguration(basedOn: StreamingCacheConfiguration(mode: .limited, diskMB: 512))
        let expectedCapMB = max(16, Int(await gov.effectiveL2MaxBytes() / (1 << 20)))
        XCTAssertEqual(limitedCfg.diskMB, expectedCapMB)
        XCTAssertEqual(coldStartLimitedCfg.diskMB, expectedCapMB)
        await backend.setCacheQuotas(l2MaxBytes: 4 << 30)

        // L3 sidecars & subtitles TTL (30 days) + 128 MB cap.
        let oldSub = gov.l3SubtitlesDirectory.appendingPathComponent("expired.srt")
        try Data("1\n00:00:01,000 --> 00:00:02,000\nhello\n".utf8).write(to: oldSub)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-31 * 86_400)], ofItemAtPath: oldSub.path)
        let freshSidecar = gov.l3SidecarsDirectory.appendingPathComponent("movie.nfo")
        try Data("<movie/>".utf8).write(to: freshSidecar)
        try await backend.enforceCacheBounds()
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldSub.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshSidecar.path))

        // Live streaming cache mode update takes effect without restart.
        await backend.updateStreamingCache(.memoryOnly)
        let updated = await backend.currentStreamingCacheConfiguration()
        XCTAssertEqual(updated.mode, .memoryOnly)
        XCTAssertEqual(updated.directory, gov.l2StreamingDirectory)

        // Clear specific category works cleanly.
        try await backend.clearCache(.l3Sidecars)
        XCTAssertFalse(FileManager.default.fileExists(atPath: freshSidecar.path))

        // L2 clear(.l2Streaming) must preserve active .lease sessions while deleting unleased orphans.
        let activeSession = gov.l2StreamingDirectory.appendingPathComponent("session-active", isDirectory: true)
        let orphanSession = gov.l2StreamingDirectory.appendingPathComponent("session-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: activeSession, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: orphanSession, withIntermediateDirectories: true)
        try Data(repeating: 0x33, count: 1024).write(to: activeSession.appendingPathComponent("0.chunk"))
        try Data(repeating: 0x44, count: 1024).write(to: orphanSession.appendingPathComponent("0.chunk"))
        let leaseFD = open(activeSession.appendingPathComponent(".lease").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(leaseFD, 0)
        XCTAssertEqual(flock(leaseFD, LOCK_EX | LOCK_NB), 0)
        defer {
            _ = flock(leaseFD, LOCK_UN)
            close(leaseFD)
        }

        let clearRes = try await backend.clearCache(.l2Streaming)
        XCTAssertEqual(clearRes.skippedActiveStreamingSessions, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeSession.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanSession.path))

        // L1 thumbs budget coordinates with artwork/generated footprint.
        let initialThumbsBudget = await backend.l1ThumbsBudgetBytes()
        XCTAssertGreaterThanOrEqual(initialThumbsBudget, 32 << 20)

        // Concurrent L2 streaming budget deducts timeline preview and divides across active leased sessions.
        let previewDummy = gov.l2TimelinePreviewDirectory.appendingPathComponent("dummy.bif")
        try Data(repeating: 0x55, count: 10 << 20).write(to: previewDummy)
        let baseLimited = StreamingCacheConfiguration(mode: .limited, memoryMB: 64, diskMB: 10_000)
        let oneActiveBudget = await gov.streamingCacheConfiguration(basedOn: baseLimited)

        let activeSession2 = gov.l2StreamingDirectory.appendingPathComponent("session-active-2", isDirectory: true)
        try FileManager.default.createDirectory(at: activeSession2, withIntermediateDirectories: true)
        let leaseFD2 = open(activeSession2.appendingPathComponent(".lease").path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(leaseFD2, 0)
        XCTAssertEqual(flock(leaseFD2, LOCK_EX | LOCK_NB), 0)
        defer {
            _ = flock(leaseFD2, LOCK_UN)
            close(leaseFD2)
        }
        let twoActiveBudget = await gov.streamingCacheConfiguration(basedOn: baseLimited)
        XCTAssertLessThan(twoActiveBudget.diskMB, oneActiveBudget.diskMB)

        // .staging-* directories within the 60s creation grace period survive clear(.l2Streaming).
        let freshStaging = gov.l2StreamingDirectory.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: freshStaging, withIntermediateDirectories: true)
        _ = try await backend.clearCache(.l2Streaming)
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshStaging.path))

        // Round 3 P2-13: Reader-backed browser subtitles are governed inside L3 subtitles directory, not unbounded /tmp.
        final class FakeSubReader: RandomAccessReader, @unchecked Sendable {
            let bytes = Data("1\n00:00:01,000 --> 00:00:02,000\nHello\n".utf8)
            var size: Int64? { Int64(bytes.count) }
            func read(at offset: Int64, count: Int) throws -> Data {
                let start = Int(offset)
                guard start < bytes.count else { return Data() }
                return bytes.subdata(in: start..<min(bytes.count, start + count))
            }
            func cancel() {}
        }
        let subPlayable = PlayableItem(url: URL(string: "sftp://nas.local/Movie.srt")!, reader: ReaderProvider { FakeSubReader() })
        let l3SubURL = try await backend.subtitleURL(for: subPlayable, name: "Movie.srt")
        XCTAssertTrue(l3SubURL.standardizedFileURL.path.hasPrefix(gov.l3SubtitlesDirectory.standardizedFileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: l3SubURL.path))

        // Module 3: .memoryOnly streaming mode skips L2 timeline preview disk writes completely; .automatic restores it.
        let jfID = UUID()
        let jf = JellyfinSource(id: jfID, serverURL: URL(string: "http://127.0.0.1:8096")!, username: "u", flavor: .emby)
        let srvItem = ServerItem(id: "item-1", kind: .movie, title: "M", versions: [ServerMediaVersion(id: "v1", size: nil)])
        let srvContext = BackendServerPlaybackContext(server: jf, item: srvItem, version: nil, options: .init())
        let session = BackendPlaybackSession(
            backend: backend,
            item: nil,
            fileID: nil,
            playable: PlayableItem(url: URL(string: "http://127.0.0.1:8096/v.mp4")!),
            serverContext: srvContext
        )

        await backend.updateStreamingCache(.memoryOnly)
        try await backend.clearCache(.l2TimelinePreview)
        let rawMem = await session.makeTimelinePreview()
        let previewMem = try XCTUnwrap(rawMem)
        await backend.updateStreamingCache(.automatic)
        let rawAuto = await session.makeTimelinePreview()
        let previewAuto = try XCTUnwrap(rawAuto)
        let memHasCache = Mirror(reflecting: previewMem).children.contains {
            $0.label == "diskCache" && (Mirror(reflecting: $0.value).displayStyle == .optional ? !Mirror(reflecting: $0.value).children.isEmpty : true)
        }
        let autoHasCache = Mirror(reflecting: previewAuto).children.contains {
            $0.label == "diskCache" && (Mirror(reflecting: $0.value).displayStyle == .optional ? !Mirror(reflecting: $0.value).children.isEmpty : true)
        }
        XCTAssertFalse(memHasCache, ".memoryOnly must pass diskCache: nil to ServerTimelinePreview")
        XCTAssertTrue(autoHasCache, ".automatic must pass timelinePreviewCache to ServerTimelinePreview")
    }

    func testRecordL1WriteThrottlesTrimUntilThresholdOrForce() async throws {
        let dataDir = temp.appendingPathComponent("data-throttle", isDirectory: true)
        let cacheDir = temp.appendingPathComponent("cache-throttle", isDirectory: true)
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: dataDir, cacheDirectory: cacheDir, onlineMetadata: false
        ))
        let gov = backend.cacheGovernance

        // Establish a 256 MB L1 cap and reset the throttle window (`lastL1TrimAt = now`, `l1WritesSinceTrim = 0`).
        await backend.setCacheQuotas(l1MaxBytes: 256 << 20)

        // Seed 320 MB of cold L1 files exceeding the 256 MB cap.
        var coldFiles: [URL] = []
        for i in 0..<5 {
            let file = gov.l1ThumbsDirectory.appendingPathComponent("throttle-\(i).bin")
            try Data(repeating: UInt8(i), count: 64 << 20).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double(i * 10 - 200))], ofItemAtPath: file.path)
            coldFiles.append(file)
        }

        // First 23 writes inside the 5-minute window must NOT scan/trim L1.
        for _ in 0..<23 {
            await gov.recordL1Write()
        }
        for file in coldFiles {
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "Writes below threshold (24) must not trigger L1 trim")
        }

        // 24th write hits the threshold and trims L1 down toward 80%.
        await gov.recordL1Write()
        let reportAfterThreshold = await backend.cacheUsageReport()
        XCTAssertLessThanOrEqual(reportAfterThreshold.l1.usedBytes, (256 << 20) * 85 / 100)
        XCTAssertFalse(FileManager.default.fileExists(atPath: coldFiles[0].path))

        // Add another 128 MB to exceed 256 MB again and verify `force: true` trims immediately on write #1.
        let extraA = gov.l1ThumbsDirectory.appendingPathComponent("force-a.bin")
        let extraB = gov.l1ThumbsDirectory.appendingPathComponent("force-b.bin")
        try Data(repeating: 0xAA, count: 64 << 20).write(to: extraA)
        try Data(repeating: 0xBB, count: 64 << 20).write(to: extraB)
        await gov.recordL1Write(force: true)
        let reportAfterForce = await backend.cacheUsageReport()
        XCTAssertLessThanOrEqual(reportAfterForce.l1.usedBytes, (256 << 20) * 85 / 100)
    }
}
