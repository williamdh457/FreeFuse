import Foundation
import GRDB
import Testing
@testable import MediaLibrary

@Suite("DiskProtection")
struct DiskProtectionTests {
    private actor CountingProber: MediaProber {
        var calls: [URL] = []
        var activeCount = 0
        var maxObservedConcurrency = 0
        var timestamps: [ContinuousClock.Instant] = []

        func probe(url: URL) async throws -> ProbeResult {
            calls.append(url)
            activeCount += 1
            maxObservedConcurrency = max(maxObservedConcurrency, activeCount)
            timestamps.append(.now)
            try? await Task.sleep(for: .milliseconds(30))
            activeCount -= 1
            return ProbeResult(duration: 120, width: 1920, height: 1080, videoCodec: "hevc")
        }
    }

    @Test func classifyProfilesDeterministically() {
        #expect(DiskProfileDetector.classify(isLocal: false, isInternal: false, isRemovable: false, isEjectable: false, mediumType: nil) == .networkMount)
        #expect(DiskProfileDetector.classify(isLocal: true, isInternal: false, isRemovable: true, isEjectable: true, mediumType: "Rotational") == .rotationalHDD)
        #expect(DiskProfileDetector.classify(isLocal: true, isInternal: true, isRemovable: false, isEjectable: false, mediumType: "Rotational") == .rotationalHDD)
        #expect(DiskProfileDetector.classify(isLocal: true, isInternal: false, isRemovable: false, isEjectable: true, mediumType: "Solid State") == .externalSSD)
        #expect(DiskProfileDetector.classify(isLocal: true, isInternal: true, isRemovable: false, isEjectable: false, mediumType: "Solid State") == .internalSSD)

        #expect(DiskProfile.internalSSD.isProtectedByDefault == true)
        #expect(DiskProfile.externalSSD.isProtectedByDefault == true)
        #expect(DiskProfile.rotationalHDD.isProtectedByDefault == true)
        #expect(DiskProfile.networkMount.isProtectedByDefault == true)

        #expect(DiskProfile.internalSSD.requiresIOThrottling == false)
        #expect(DiskProfile.externalSSD.requiresIOThrottling == true)
        #expect(DiskProfile.rotationalHDD.requiresIOThrottling == true)
        #expect(DiskProfile.networkMount.requiresIOThrottling == true)
    }

    @Test func ffprobeArgumentsIncludeLowImpactBoundsForProtectedDisks() {
        let std = FFProbeMediaProber.probeArguments(for: .standard)
        #expect(std.isEmpty)

        let protected = FFProbeMediaProber.probeArguments(for: .diskProtected)
        #expect(protected == ["-probesize", "1048576", "-analyzeduration", "1000000"])
    }

    @Test func protectedDiskDefersProbingByDefaultWithZeroFileOpens() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Dune (2021).mkv")
        try tmp.file("Movies/Arrival (2016).mkv")

        let db = try LibraryDatabase.inMemory()
        let prober = CountingProber()
        let detector = DiskProfileDetector { _ in .rotationalHDD }
        let scanner = LibraryScanner(database: db, prober: prober, probeConcurrency: 4, diskProfileDetector: detector)
        let source = try await scanner.addLocalSource(path: tmp.url.path)

        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(summary.added == 2)
        #expect(summary.probeFailures == 0)
        #expect(await prober.calls.isEmpty)

        let files = try await db.reader.read { try MediaFile.fetchAll($0) }
        #expect(files.count == 2)
        #expect(files.allSatisfy { $0.probeState == "deferred" && $0.probedAt == nil && $0.hdrType == nil })

        // Incremental rescan preserves deferred without opening files.
        let rescan = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(rescan.unchanged == 2)
        #expect(await prober.calls.isEmpty)
    }

    @Test func protectedDiskEnforcesSingleConcurrencyAndSpacingWhenProbingEnabled() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Heat (1995).mkv")
        try tmp.file("Movies/Alien (1979).mkv")
        try tmp.file("Movies/Blade Runner (1982).mkv")

        let db = try LibraryDatabase.inMemory()
        let prober = CountingProber()
        let detector = DiskProfileDetector { _ in .externalSSD }
        let scanner = LibraryScanner(database: db, prober: prober, probeConcurrency: 4, diskProfileDetector: detector)
        await scanner.setPreCacheDetailsForProtectedDisks(true)
        let source = try await scanner.addLocalSource(path: tmp.url.path)

        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(summary.added == 3)
        #expect(await prober.calls.count == 3)
        #expect(await prober.maxObservedConcurrency == 1)
        let stamps = await prober.timestamps
        #expect(stamps.count == 3)
        for i in 1..<stamps.count {
            let delta = stamps[i] - stamps[i - 1]
            #expect(delta >= .milliseconds(70))
        }
    }

    @Test func unmountedExternalVolumeDoesNotFallBackToBootSSD() {
        let missingExternal = URL(fileURLWithPath: "/Volumes/NonExistentExternalDrive-\(UUID().uuidString)/Movies", isDirectory: true)
        let detected = DiskProfileDetector.shared.detect(url: missingExternal)
        #expect(detected == .externalSSD)
        #expect(detected.isProtectedByDefault == true)
    }

    @Test func internalSSDDefersProbingByDefaultAndProbesWithoutIOThrottlingWhenEnabled() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Heat (1995).mkv")
        try tmp.file("Movies/Alien (1979).mkv")
        try tmp.file("Movies/Blade Runner (1982).mkv")

        let detector = DiskProfileDetector { _ in .internalSSD }

        // Default: internalSSD enables low-intrusion protection (0 files opened during scan).
        let dbDefault = try LibraryDatabase.inMemory()
        let proberDefault = CountingProber()
        let scannerDefault = LibraryScanner(database: dbDefault, prober: proberDefault, probeConcurrency: 3, diskProfileDetector: detector)
        let srcDefault = try await scannerDefault.addLocalSource(path: tmp.url.path)
        let sumDefault = try await scannerDefault.scanAndWait(sourceID: srcDefault.id!)
        #expect(sumDefault.added == 3)
        #expect(await proberDefault.calls.isEmpty)
        let files = try await dbDefault.reader.read { try MediaFile.fetchAll($0) }
        #expect(files.allSatisfy { $0.probeState == "deferred" })

        // Opt-in probing on internalSSD runs without artificial single-concurrency or 80ms throttling.
        let dbOptIn = try LibraryDatabase.inMemory()
        let proberOptIn = CountingProber()
        let scannerOptIn = LibraryScanner(database: dbOptIn, prober: proberOptIn, probeConcurrency: 3, diskProfileDetector: detector)
        await scannerOptIn.setPreCacheDetailsForProtectedDisks(true)
        let srcOptIn = try await scannerOptIn.addLocalSource(path: tmp.url.path)
        let sumOptIn = try await scannerOptIn.scanAndWait(sourceID: srcOptIn.id!)
        #expect(sumOptIn.added == 3)
        #expect(await proberOptIn.calls.count == 3)
        #expect(await proberOptIn.maxObservedConcurrency > 1)
    }

    private actor DeferredScanAccessMock: LibraryScanAccess {
        let files: [ScannedFile]
        private(set) var probeCalls = 0
        nonisolated let preCacheDetails = false
        nonisolated let isDiskProtected = true
        nonisolated let requiresIOThrottling = true

        init(files: [ScannedFile]) { self.files = files }
        func inventory() async throws -> ScanInventory { ScanInventory(files: files) }
        func probe(_ file: ScannedFile) async throws -> ProbeResult {
            probeCalls += 1
            return ProbeResult(duration: 100)
        }
    }

    @Test func deferredScanAccessSkipsProbingWithoutPerFileSleep() async throws {
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber(), probeConcurrency: 1)
        await scanner.setProbeSpacing(.milliseconds(80))
        let source = try await scanner.database.writer.write { db in
            try Source(name: "SlowNAS", kind: .smb, rootPath: "/nas").insertAndFetch(db)
        }
        let files = (1...12).map { idx in
            ScannedFile(
                relativePath: "Movies/Movie \(idx) (2020)/Movie \(idx) (2020).mkv",
                url: URL(fileURLWithPath: "/nas/Movies/Movie \(idx) (2020)/Movie \(idx) (2020).mkv"),
                size: 1_000_000,
                modifiedAt: Date()
            )
        }
        let access = DeferredScanAccessMock(files: files)
        let start = ContinuousClock.now
        let summary = try await scanner.scanAndWait(sourceID: source.id!, access: access)
        let elapsed = ContinuousClock.now - start

        #expect(summary.added == 12)
        #expect(summary.probeFailures == 0)
        #expect(await access.probeCalls == 0)
        #expect(elapsed < .milliseconds(600)) // 12 * 80ms = 960ms would be exceeded if probeAll slept per file.

        let stored = try await db.reader.read { try MediaFile.fetchAll($0) }
        #expect(stored.count == 12)
        #expect(stored.allSatisfy { $0.probeState == "deferred" && $0.duration == nil && $0.hdrType == nil })
    }

    @Test func deferredProbeLeavesHDRTypeNilWhileReadyProbePersistsHDRType() {
        let now = Date()
        var deferredFile = MediaFile(
            sourceID: 1, path: "Movies/Sample.mkv", url: "file:///Movies/Sample.mkv",
            fileName: "Sample.mkv", size: 1024, modifiedAt: now, addedAt: now, updatedAt: now
        )
        deferredFile.apply(ProbeResult(), at: now)
        #expect(deferredFile.probeState == "deferred")
        #expect(deferredFile.probedAt == nil)
        #expect(deferredFile.hdrType == nil)

        var readyFile = deferredFile
        readyFile.apply(ProbeResult(duration: 120, width: 3840, height: 2160, videoCodec: "hevc", hdrType: .sdr), at: now)
        #expect(readyFile.probeState == "ready")
        #expect(readyFile.probedAt == now)
        #expect(readyFile.hdrType == .sdr)
    }

    @Test func zeroChangeIncrementalRescanSkipsDatabaseWrite() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        try tmp.file("Movies/Dune (2021).mkv")
        try tmp.file("Movies/Arrival (2016).mkv")

        let db = try LibraryDatabase.inMemory()
        let detector = DiskProfileDetector { _ in .rotationalHDD }
        let scanner = LibraryScanner(database: db, prober: CountingProber(), probeConcurrency: 2, diskProfileDetector: detector)
        let source = try await scanner.addLocalSource(path: tmp.url.path)

        let first = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(first.added == 2)
        let afterFirst = try await db.reader.read { try Source.fetchOne($0, key: source.id!) }
        let firstScannedAt = try #require(afterFirst?.lastScannedAt)

        try await Task.sleep(for: .milliseconds(40))
        let second = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(second.unchanged == 2)
        #expect(second.added == 0)
        #expect(second.updated == 0)

        let afterSecond = try await db.reader.read { try Source.fetchOne($0, key: source.id!) }
        #expect(afterSecond?.lastScannedAt == firstScannedAt)

        // Removing all files must NOT take the zero-write fast path; files are marked missing and lastScannedAt advances.
        try FileManager.default.removeItem(at: tmp.url.appendingPathComponent("Movies"))
        try await Task.sleep(for: .milliseconds(20))
        let third = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(third.missing == 2)
        let afterThird = try await db.reader.read { try Source.fetchOne($0, key: source.id!) }
        #expect(try #require(afterThird?.lastScannedAt) > firstScannedAt)
    }

    @Test func initialEmptyFolderScanPersistsLastScannedAt() async throws {
        let tmp = try TempDir()
        defer { tmp.cleanup() }
        let db = try LibraryDatabase.inMemory()
        let scanner = LibraryScanner(database: db, prober: CountingProber(), diskProfileDetector: DiskProfileDetector { _ in .rotationalHDD })
        let source = try await scanner.addLocalSource(path: tmp.url.path)
        let summary = try await scanner.scanAndWait(sourceID: source.id!)
        #expect(summary.filesFound == 0)
        let updated = try await db.reader.read { try Source.fetchOne($0, key: source.id!) }
        #expect(updated?.lastScannedAt != nil)
    }
}
