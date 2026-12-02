import Foundation
import FuseCore
import GRDB
import MediaLibrary
import MediaSources
import Network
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
        XCTAssertEqual(stored?.indexing?.autoScan, false)
        XCTAssertNil(stored?.indexing?.backgroundScanOnProtectedDisk)
        let profile = await backend.diskProfile(for: id)
        XCTAssertEqual(profile, .rotationalHDD)
        let isProtected = await backend.isDiskProtected(connectionID: id)
        XCTAssertTrue(isProtected)

        // Protected disk does NOT schedule 60-second background polling.
        let nextProbeDate = await backend.nextProbe[id]
        XCTAssertEqual(nextProbeDate, .distantFuture)

        // Scan defers probing -> all files probeState == "deferred", duration == nil, hdrType == nil.
        let summary = try await backend.scan(connectionID: id)
        XCTAssertEqual(summary.added, 2)
        let files = try await backend.database.reader.read { try MediaFile.fetchAll($0) }
        XCTAssertEqual(files.count, 2)
        XCTAssertTrue(files.allSatisfy { $0.probeState == "deferred" && $0.duration == nil && $0.hdrType == nil })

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

    func testNASSharesReceiveUnifiedDiskProtectionAndDisableTimerPolling() async throws {
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data-nas"),
            cacheDirectory: temp.appendingPathComponent("cache-nas"),
            onlineMetadata: false
        ))

        let smb = SourceConfiguration.smb(host: "127.0.0.1", port: 14450, share: "media", username: "ffuser", name: "MyNAS")
        let smbID = try await backend.addSource(smb)
        let storedSMB = await backend.registry.configuration(id: smbID)
        XCTAssertEqual(storedSMB?.indexing?.diskProtection, true)
        XCTAssertEqual(storedSMB?.indexing?.preCacheDetails, false)
        XCTAssertEqual(storedSMB?.indexing?.autoScan, false)
        let smbProfile = await backend.diskProfile(for: smbID)
        XCTAssertEqual(smbProfile, .networkMount)
        let smbProtected = await backend.isDiskProtected(connectionID: smbID)
        XCTAssertTrue(smbProtected)
        let smbNextProbe = await backend.nextProbe[smbID]
        XCTAssertEqual(smbNextProbe, .distantFuture, "Protected NAS shares must not schedule 2-minute wake polling")

        // Verify sidecar local reuse uses xattr validator, survives L3 30-day TTL for old remote mtimes,
        // and rejects directories, symlinks, and missing remote mtimes.
        let sidecar = backend.cacheGovernance.l3SidecarsDirectory.appendingPathComponent("movie.nfo")
        let payload = Data("<movie><title>Test</title></movie>".utf8)
        let oldRemoteStamp = Date(timeIntervalSince1970: 1_500_000_000) // years older than 30-day L3 TTL
        try payload.write(to: sidecar)
        SourceLocalizer.writeRemoteFingerprint(at: sidecar, remoteSize: Int64(payload.count), remoteModified: oldRemoteStamp)
        try await backend.cacheGovernance.enforceL3Bounds()
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path), "Freshly staged sidecar with old remote mtime must NOT be deleted by L3 30-day TTL")
        XCTAssertTrue(SourceLocalizer.isLocalSidecarUpToDate(at: sidecar, remoteSize: Int64(payload.count), remoteModified: oldRemoteStamp))
        XCTAssertFalse(SourceLocalizer.isLocalSidecarUpToDate(at: sidecar, remoteSize: Int64(payload.count + 1), remoteModified: oldRemoteStamp))
        XCTAssertFalse(SourceLocalizer.isLocalSidecarUpToDate(at: sidecar, remoteSize: Int64(payload.count), remoteModified: oldRemoteStamp.addingTimeInterval(60)))
        XCTAssertFalse(SourceLocalizer.isLocalSidecarUpToDate(at: sidecar, remoteSize: Int64(payload.count), remoteModified: nil))

        let dirCollision = temp.appendingPathComponent("dir-sidecar", isDirectory: true)
        try FileManager.default.createDirectory(at: dirCollision, withIntermediateDirectories: true)
        XCTAssertFalse(SourceLocalizer.isLocalSidecarUpToDate(at: dirCollision, remoteSize: 64, remoteModified: oldRemoteStamp))

        let linkSidecar = temp.appendingPathComponent("link.nfo")
        try FileManager.default.createSymbolicLink(at: linkSidecar, withDestinationURL: sidecar)
        XCTAssertFalse(SourceLocalizer.isLocalSidecarUpToDate(at: linkSidecar, remoteSize: Int64(payload.count), remoteModified: oldRemoteStamp))

        // Verify toggling disk protection via setIndexing updates nextProbe immediately.
        var unprotectedOpts = storedSMB?.indexing ?? SourceIndexingOptions()
        unprotectedOpts.diskProtection = false
        try await backend.setIndexing(connectionID: smbID, options: unprotectedOpts)
        let probeAfterDisable = await backend.nextProbe[smbID]
        XCTAssertNotEqual(probeAfterDisable, .distantFuture)
        unprotectedOpts.diskProtection = true
        try await backend.setIndexing(connectionID: smbID, options: unprotectedOpts)
        let probeAfterReenable = await backend.nextProbe[smbID]
        XCTAssertEqual(probeAfterReenable, .distantFuture)

        // Verify empty JSON decodes safe disk-protection defaults.
        let decodedEmpty = try JSONDecoder().decode(SourceIndexingOptions.self, from: Data("{}".utf8))
        XCTAssertFalse(decodedEmpty.autoScan)
        XCTAssertFalse(decodedEmpty.preCacheDetails)

        // Verify episode artwork also respects disk protection and skips video frame extraction.
        let tvDir = temp.appendingPathComponent("ProtectedTV", isDirectory: true)
        let showDir = tvDir.appendingPathComponent("TestShow/Season 01", isDirectory: true)
        try FileManager.default.createDirectory(at: showDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: samplesRoot.appendingPathComponent("Movies/Inception (2010).mkv"),
            to: showDir.appendingPathComponent("TestShow S01E01.mkv")
        )
        let tvID = try await backend.addSource(SourceConfiguration.local(tvDir, name: "Protected TV Disk"))
        _ = try await backend.scan(connectionID: tvID)
        let episodes = try await backend.database.reader.read { try Episode.fetchAll($0) }
        let epID = try XCTUnwrap(episodes.first?.id)
        do {
            _ = try await backend.prepareArtwork(for: .episode(epID))
            XCTFail("Protected disk episode without online still must respect skipFrameExtractionOnProtectedDisk")
        } catch BackendError.imageUnavailable {
            // Expected
        }
    }

    func testEnsureTechnicalDetailsSkipsOfflineAndCoalescesConcurrentCalls() async throws {
        let mediaDir = temp.appendingPathComponent("details-media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: samplesRoot.appendingPathComponent("Movies/Inception (2010).mkv"),
            to: mediaDir.appendingPathComponent("Inception (2010).mkv")
        )

        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data-details"),
            cacheDirectory: temp.appendingPathComponent("cache-details"),
            onlineMetadata: false,
            diskProfileDetector: DiskProfileDetector { _ in .rotationalHDD }
        ))
        let connID = try await backend.addSource(SourceConfiguration.local(mediaDir, name: "HDD"))
        _ = try await backend.scan(connectionID: connID)
        let rawFile = try await backend.database.reader.read { try MediaFile.fetchOne($0) }
        let file = try XCTUnwrap(rawFile)
        let fileID = try XCTUnwrap(file.id)
        XCTAssertEqual(file.probeState, "deferred")
        XCTAssertNil(file.hdrType)

        // Mark source offline in availabilityState -> ensureTechnicalDetails returns nil with 0 probe executions.
        await backend.setTestAvailability(connID, .offline("已拔出"))
        let offlineResult = try await backend.ensureTechnicalDetails(fileID: fileID)
        XCTAssertNil(offlineResult)
        let countAfterAvailOffline = await backend.detailProbeExecutionCount
        XCTAssertEqual(countAfterAvailOffline, 0)

        // Restore availabilityState online, but mark DB source.isOnline = 0 -> still skips cleanly.
        await backend.setTestAvailability(connID, .online)
        try await backend.store.setOnline(false, sourceIDs: [file.sourceID])
        let dbOfflineResult = try await backend.ensureTechnicalDetails(fileID: fileID)
        XCTAssertNil(dbOfflineResult)
        let countAfterDBOffline = await backend.detailProbeExecutionCount
        XCTAssertEqual(countAfterDBOffline, 0)

        // Bring DB source back online and run 5 concurrent ensureTechnicalDetails calls -> coalesced to 1 probe.
        try await backend.store.setOnline(true, sourceIDs: [file.sourceID])
        await backend.setTestDetailProbeOverride { _ in
            try await Task.sleep(for: .milliseconds(80))
            return ProbeResult(duration: 148, width: 3840, height: 2160, videoCodec: "hevc", audioCodec: "ac3", audioChannels: 6, container: "matroska", bitRate: 25_000_000, hdrType: .hdr10)
        }
        let results = try await withThrowingTaskGroup(of: ProbeResult?.self) { group in
            for _ in 0..<5 {
                group.addTask { try await backend.ensureTechnicalDetails(fileID: fileID) }
            }
            var collected: [ProbeResult?] = []
            for try await r in group { collected.append(r) }
            return collected
        }
        XCTAssertEqual(results.count, 5)
        XCTAssertTrue(results.allSatisfy { $0?.videoCodec == "hevc" && $0?.hdrType == .hdr10 })
        let probeRuns = await backend.detailProbeExecutionCount
        XCTAssertEqual(probeRuns, 1, "Concurrent ensureTechnicalDetails for the same fileID must coalesce into 1 probe")
    }

    func testPrepareArtworkCancelLastWaiterAndFrameSlotCancelDoNotDeadlockOrLeak() async throws {
        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data-art-race"),
            cacheDirectory: temp.appendingPathComponent("cache-art-race"),
            onlineMetadata: false
        ))

        // 1. Cancelling the last waiter of prepareArtwork synchronously removes the cancelled task,
        //    so a subsequent caller starts a fresh build and succeeds instead of getting CancellationError.
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        }
        let attempts = Counter()
        let fakeURL = temp.appendingPathComponent("fake-art.png")
        await backend.setTestArtworkBuildOverride { _ in
            let attempt = attempts.next()
            if attempt == 1 {
                // Simulate a slow task that finishes unwinding after cancellation.
                try? await Task.sleep(for: .milliseconds(250))
                try Task.checkCancellation()
            }
            return PreparedArtwork(url: fakeURL, width: 300, height: 450, origin: "test")
        }

        let firstTask = Task { try await backend.prepareArtwork(for: .movie(999)) }
        try await Task.sleep(for: .milliseconds(25))
        firstTask.cancel()
        do {
            _ = try await firstTask.value
            XCTFail("Cancelled artwork waiter should throw CancellationError")
        } catch is CancellationError {}

        // Immediately request again while attempt #1 may still be unwinding.
        let second = try await backend.prepareArtwork(for: .movie(999))
        XCTAssertEqual(second.url, fakeURL)
        XCTAssertEqual(second.width, 300)

        // 2. withFrameExtractionSlot: A holds slot (limit 1); B and C queue; B is cancelled right as A releases ->
        //    C must still acquire the slot without deadlocking, and waiter sets must remain empty (no memory leak).
        let bucket = "race-bucket"
        let gateA = AsyncStream<Void>.makeStream()
        let startedA = AsyncStream<Void>.makeStream()
        let taskA = Task {
            try await backend.withFrameExtractionSlot(bucket: bucket, maxConcurrent: 1) {
                startedA.continuation.yield(())
                for await _ in gateA.stream { break }
                return "A"
            }
        }
        for await _ in startedA.stream { break }

        let taskB = Task {
            try await backend.withFrameExtractionSlot(bucket: bucket, maxConcurrent: 1) {
                return "B"
            }
        }
        let taskC = Task {
            try await backend.withFrameExtractionSlot(bucket: bucket, maxConcurrent: 1) {
                return "C"
            }
        }
        // Let B and C enqueue behind A.
        try await Task.sleep(for: .milliseconds(40))
        // Release A and immediately cancel B in the same window to exercise woken-waiter cancellation handoff.
        gateA.continuation.yield(())
        gateA.continuation.finish()
        taskB.cancel()

        let resultA = try await taskA.value
        XCTAssertEqual(resultA, "A")
        _ = try? await taskB.value

        // C must complete promptly (no deadlock).
        let resultC = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await taskC.value }
            group.addTask {
                try await Task.sleep(for: .seconds(3))
                throw NSError(domain: "TestTimeout", code: 1)
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
        XCTAssertEqual(resultC, "C")

        let leakState = await backend.frameExtractionSlotState(bucket: bucket)
        XCTAssertEqual(leakState.inFlight, 0)
        XCTAssertEqual(leakState.waiters, 0)
        XCTAssertEqual(leakState.pending, 0)
    }

    func testZeroChangeScanRecordsInMemoryCooldownAndSkipsAutoRescanWithinTenMinutes() async throws {
        let mediaDir = temp.appendingPathComponent("cooldown-media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: samplesRoot.appendingPathComponent("Movies/Inception (2010).mkv"),
            to: mediaDir.appendingPathComponent("Inception (2010).mkv")
        )

        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: temp.appendingPathComponent("data-cooldown"),
            cacheDirectory: temp.appendingPathComponent("cache-cooldown"),
            onlineMetadata: false,
            diskProfileDetector: DiskProfileDetector { _ in .rotationalHDD }
        ))
        var cfg = SourceConfiguration.local(mediaDir, name: "Cooldown HDD")
        cfg.indexing = SourceIndexingOptions(autoScan: true, preCacheDetails: false, preCacheArtwork: false, diskProtection: true, backgroundScanOnProtectedDisk: true)
        let id = try await backend.addSource(cfg)

        _ = try await backend.scan(connectionID: id)
        // Backdate SQLite source.lastScannedAt by 1 hour so DB alone looks eligible for auto-scan.
        let oneHourAgo = Date().addingTimeInterval(-3600)
        try await backend.database.writer.write { db in
            try db.execute(sql: "UPDATE source SET lastScannedAt = ?", arguments: [oneHourAgo])
        }
        // Clear in-memory timestamp, run a zero-change manual scan -> DB lastScannedAt stays oneHourAgo,
        // while in-memory lastCompletedScanAt + lastScanDate(connectionID:) advance to ~now.
        await backend.clearTestLastCompletedScanAt(id)
        let zeroSummary = try await backend.scan(connectionID: id)
        XCTAssertEqual(zeroSummary.added, 0)
        XCTAssertEqual(zeroSummary.unchanged, 1)

        let dbLastScanned = try await backend.database.reader.read { db in
            try Source.fetchOne(db)?.lastScannedAt
        }
        XCTAssertEqual(dbLastScanned?.timeIntervalSince1970 ?? 0, oneHourAgo.timeIntervalSince1970, accuracy: 1.0,
                       "Zero-change scan must skip SQLite source.lastScannedAt write")
        let memScanDate = await backend.lastCompletedScanAt[id]
        let effectiveLastScan = await backend.lastScanDate(connectionID: id)
        XCTAssertNotNil(memScanDate)
        XCTAssertGreaterThan(effectiveLastScan?.timeIntervalSince1970 ?? 0, oneHourAgo.timeIntervalSince1970 + 1800)

        // Triggering scanEnabledSources() within the 10-minute cooldown must skip scanning (no new job recorded).
        let jobsBefore = try await backend.jobs().count
        await backend.scanEnabledSources()
        let jobsAfter = try await backend.jobs().count
        XCTAssertEqual(jobsAfter, jobsBefore, "10-minute in-memory cooldown must prevent redundant auto-scan after zero-change scan")

        // Removing source clears lastCompletedScanAt.
        try await backend.removeSource(connectionID: id)
        let afterRemove = await backend.lastCompletedScanAt[id]
        XCTAssertNil(afterRemove)
    }

    func testStartupDoesNotWakeProtectedNASAndVolumeAndNetworkEventsBehaveSafely() async throws {
        // Start a local TCP listener to detect any unwanted connection attempts to a protected NAS WebDAV share.
        final class ConnectionCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var hits = 0
            func record() { lock.lock(); hits += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return hits }
        }
        let counter = ConnectionCounter()
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = AsyncStream<UInt16>.makeStream()
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port?.rawValue {
                ready.continuation.yield(port)
                ready.continuation.finish()
            }
        }
        listener.newConnectionHandler = { conn in
            counter.record()
            conn.cancel()
        }
        listener.start(queue: DispatchQueue(label: "test.nas.listener"))
        defer { listener.cancel() }
        var port: UInt16 = 0
        for await p in ready.stream { port = p; break }
        XCTAssertGreaterThan(port, 0)

        // Pre-populate registry so startup simulates cold launch with an existing protected WebDAV NAS,
        // a protected SMB NAS, and a non-protected Jellyfin server.
        let dataDir = temp.appendingPathComponent("data-startup", isDirectory: true)
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        let registry = SourceRegistry(fileURL: dataDir.appendingPathComponent("sources.json"))
        var webdavCfg = SourceConfiguration.webdav(URL(string: "http://127.0.0.1:\(port)/media")!, username: nil, name: "Sleeping WebDAV NAS")
        webdavCfg.indexing = SourceIndexingOptions(autoScan: false, preCacheDetails: false, diskProtection: true)
        try await registry.add(webdavCfg)

        var smbCfg = SourceConfiguration.smb(host: "127.0.0.1", port: Int(port), share: "media", username: "ffuser", name: "Sleeping SMB NAS")
        smbCfg.indexing = SourceIndexingOptions(autoScan: false, preCacheDetails: false, diskProtection: true)
        try await registry.add(smbCfg)

        let jellyfinCfg = SourceConfiguration.jellyfin(URL(string: "http://127.0.0.1:1")!, username: "u", name: "Offline Jellyfin")
        try await registry.add(jellyfinCfg)

        let backend = try FreeFuseBackend(configuration: BackendConfiguration(
            dataDirectory: dataDir,
            cacheDirectory: temp.appendingPathComponent("cache-startup"),
            onlineMetadata: false
        ), registry: registry)

        try await backend.start()
        try await Task.sleep(for: .milliseconds(80))

        // Startup must NOT connect to the protected WebDAV/SMB NAS port, must keep them `.unknown`, and set nextProbe = .distantFuture.
        XCTAssertEqual(counter.count, 0, "Startup must never probe or wake sleeping protected NAS shares")
        let webdavState = await backend.availability(of: webdavCfg.id)
        let smbState = await backend.availability(of: smbCfg.id)
        let webdavNext = await backend.nextProbe[webdavCfg.id]
        let smbNext = await backend.nextProbe[smbCfg.id]
        XCTAssertEqual(webdavState, .unknown)
        XCTAssertEqual(smbState, .unknown)
        XCTAssertEqual(webdavNext, .distantFuture)
        XCTAssertEqual(smbNext, .distantFuture)

        // Volume unmount on an `.online` SMB share flips it to `.offline("共享未挂载")` using only the local mount table (0 network hits).
        await backend.setTestAvailability(smbCfg.id, .online)
        await backend.handleVolumeNotification(
            kind: .unmount,
            urls: [URL(fileURLWithPath: "/Volumes/media")],
            mountedShares: []
        )
        let afterUnmount = await backend.availability(of: smbCfg.id)
        XCTAssertEqual(afterUnmount, .offline("共享未挂载"))
        let rejectedAfterUnmount = await backend.shareMountRejected.contains(smbCfg.id)
        XCTAssertTrue(rejectedAfterUnmount)
        XCTAssertEqual(counter.count, 0, "Unmount notification must never trigger NetFS remount or TCP probe")

        // Mounting an unrelated share `/Volumes/other` must NOT wake or probe our sleeping SMB share.
        await backend.handleVolumeNotification(
            kind: .mount,
            urls: [URL(fileURLWithPath: "/Volumes/other")],
            mountedShares: [MountedShareInfo(fsType: "smbfs", from: "//u@nas.local/other", on: "/Volumes/other")]
        )
        XCTAssertEqual(counter.count, 0)

        // Network path change: repeated `isSatisfied == true` jitter is filtered, and `isSatisfied == false`
        // marks non-protected remote sources offline without touching protected NAS shares.
        await backend.setTestLastNetworkSatisfied(true)
        await backend.handleNetworkPathChange(isSatisfied: true) // jitter -> no-op
        XCTAssertEqual(counter.count, 0)

        await backend.setTestAvailability(jellyfinCfg.id, .online)
        await backend.handleNetworkPathChange(isSatisfied: false)
        let jfAfterDrop = await backend.availability(of: jellyfinCfg.id)
        XCTAssertTrue(jfAfterDrop.isOffline, "Non-protected remote media server must be re-checked and marked offline when network drops")
        XCTAssertEqual(counter.count, 0, "Protected NAS must not be touched on network loss")
        await backend.stop()
    }
}

private extension FreeFuseBackend {
    func setTestAvailability(_ id: UUID, _ state: SourceAvailability) {
        availabilityState[id] = state
    }
    func setTestDetailProbeOverride(_ hook: (@Sendable (Int64) async throws -> ProbeResult)?) {
        detailProbeOverride = hook
    }
    func setTestArtworkBuildOverride(_ hook: (@Sendable (MediaItemRef) async throws -> PreparedArtwork)?) {
        artworkBuildOverride = hook
    }
    func clearTestLastCompletedScanAt(_ id: UUID) {
        lastCompletedScanAt[id] = nil
    }
    func setTestLastNetworkSatisfied(_ value: Bool?) {
        lastNetworkSatisfied = value
    }
    func frameExtractionSlotState(bucket: String) -> (inFlight: Int, waiters: Int, pending: Int) {
        (frameExtractionInFlight[bucket] ?? 0, frameExtractionWaiters[bucket]?.count ?? 0, pendingFrameExtractionWaiters.count)
    }
}
