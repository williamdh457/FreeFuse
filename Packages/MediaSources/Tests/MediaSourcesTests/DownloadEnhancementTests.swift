import Foundation
import Testing
@testable import MediaSources

private final class DownloadHTTPStub: URLProtocol, @unchecked Sendable {
    static let handler = Locked<(@Sendable (URLRequest) throws -> (Int, [String: String], Data))?>(nil)
    static let requestedURLs = Locked<[String]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requestedURLs.update { $0.append(request.url?.absoluteString ?? "") }
        do {
            guard let handler = Self.handler.get() else { throw URLError(.badURL) }
            let (status, headers, data) = try handler(request)
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty { client?.urlProtocol(self, didLoad: data) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite("DownloadEnhancements", .serialized)
struct DownloadEnhancementTests {
    private final class SlowMemoryReader: RandomAccessReader, @unchecked Sendable {
        let size: Int64?
        private let payload: Data
        init(size: Int) {
            self.size = Int64(size)
            self.payload = Data(repeating: 0x5A, count: size)
        }
        func read(at offset: Int64, count: Int) throws -> Data {
            guard offset < payload.count else { return Data() }
            let end = min(payload.count, Int(offset) + count)
            return payload.subdata(in: Int(offset)..<end)
        }
        func cancel() {}
    }

    @Test func runtimeConcurrencyRateLimitSpeedAndDirectorySwitch() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-enh-\(UUID().uuidString)")
        let dirA = tmp.appendingPathComponent("A", isDirectory: true)
        let dirB = tmp.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Create a 384 KiB local source file and download with a 128 KiB/s limit.
        let srcFile = tmp.appendingPathComponent("sample.bin")
        try Data(repeating: 0x42, count: 384 << 10).write(to: srcFile)

        let mgr = DownloadManager(directory: dirA, maxConcurrent: 1)
        await mgr.setMaxConcurrent(4)
        #expect(await mgr.maxConcurrent == 4)
        await mgr.setMaxConcurrent(99)
        #expect(await mgr.maxConcurrent == 4)

        await mgr.setSpeedLimitBytesPerSecond(192 << 10)
        #expect(await mgr.speedLimitBytesPerSecond == 192 << 10)

        let connID = UUID()
        let entry = SourceEntry(name: "sample.bin", isDirectory: false, size: Int64(384 << 10), path: "/Movies/sample.bin")
        let origin = DownloadOrigin(connectionID: connID, entry: entry, libraryRef: .movie(42))
        let playable = PlayableItem(url: srcFile, title: "sample.bin", reader: ReaderProvider { SlowMemoryReader(size: 384 << 10) })

        let start = ContinuousClock.now
        let id = await mgr.enqueue(playable, fileName: "sample.bin", origin: origin, libraryRef: .movie(42), sourceFileID: 7)
        let finished = try #require(await mgr.waitUntilFinished(id: id))
        let elapsed = ContinuousClock.now - start

        #expect(finished.state == .completed)
        #expect(elapsed >= .milliseconds(900))
        #expect(await mgr.isDownloaded(libraryRef: .movie(42)))
        #expect(await mgr.isDownloaded(connectionID: connID, path: "/Movies/sample.bin"))
        #expect(await mgr.offlineFileURL(forFileID: 7)?.lastPathComponent == "sample.bin")

        // Switch download directory and move completed files.
        try await mgr.setDirectory(dirB, moveCompletedFiles: true)
        let movedURL = try #require(await mgr.offlineFileURL(for: .movie(42)))
        #expect(movedURL.path.hasPrefix(dirB.standardizedFileURL.path))
        #expect(FileManager.default.fileExists(atPath: movedURL.path))

        // Delete download removes local file and clears offline index.
        await mgr.deleteDownload(id: id)
        #expect(!FileManager.default.fileExists(atPath: movedURL.path))
        #expect(await mgr.offlineFileURL(for: .movie(42)) == nil)
    }

    @Test func sourceIndexingOptionsDecodesLegacyJSONWithoutDiskProtectionFields() throws {
        let legacyJSON = """
        {
          "libraryMode": true,
          "autoScan": false,
          "preCacheDetails": false,
          "excludedPaths": ["/Extras"],
          "preCacheArtwork": true,
          "showInLibrary": false,
          "skipRemoteProbe": true
        }
        """
        let decoded = try JSONDecoder().decode(SourceIndexingOptions.self, from: Data(legacyJSON.utf8))
        #expect(decoded.libraryMode == true)
        #expect(decoded.autoScan == false)
        #expect(decoded.preCacheDetails == false)
        #expect(decoded.skipRemoteProbe == true)
        #expect(decoded.diskProtection == nil)
        #expect(decoded.backgroundScanOnProtectedDisk == nil)
        #expect(decoded.skipFrameExtractionOnProtectedDisk == nil)
    }

    @Test func restoreSanitizesOutOfBoundsAndDeletePreservesUserSubtitles() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-sec-\(UUID().uuidString)")
        let dlDir = tmp.appendingPathComponent("Downloads", isDirectory: true)
        let stateDir = dlDir.appendingPathComponent(".freefuse-downloads", isDirectory: true)
        let outsideDir = tmp.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let outsideMedia = outsideDir.appendingPathComponent("victim.mkv")
        let outsideSub = outsideDir.appendingPathComponent("victim.srt")
        let symlinkTarget = dlDir.appendingPathComponent("escape.mkv")
        try Data("keep".utf8).write(to: outsideMedia)
        try Data("keep-sub".utf8).write(to: outsideSub)
        try FileManager.default.createSymbolicLink(at: symlinkTarget, withDestinationURL: outsideMedia)

        let id1 = UUID()
        let id2 = UUID()
        let json = """
        [
          {
            "id": "\(id1.uuidString)",
            "url": "https://example.com/a.mkv",
            "fileName": "a.mkv",
            "state": {"completed": {}},
            "bytesReceived": 4,
            "totalBytes": 4,
            "localURL": "\(outsideMedia.absoluteString)",
            "subtitleFiles": ["\(outsideSub.absoluteString)"],
            "ownedSubtitleFiles": ["\(outsideSub.absoluteString)"],
            "dateAdded": 0,
            "canResume": false
          },
          {
            "id": "\(id2.uuidString)",
            "url": "https://example.com/b.mkv",
            "fileName": "b.mkv",
            "state": {"completed": {}},
            "bytesReceived": 4,
            "totalBytes": 4,
            "localURL": "\(symlinkTarget.absoluteString)",
            "dateAdded": 0,
            "canResume": false
          }
        ]
        """
        try Data(json.utf8).write(to: stateDir.appendingPathComponent("queue.json"))

        let mgr = DownloadManager(directory: dlDir)
        let item1 = try #require(await mgr.item(id: id1))
        let item2 = try #require(await mgr.item(id: id2))
        #expect(item1.localURL == nil)
        #expect(item2.localURL == nil)

        await mgr.deleteDownload(id: id1)
        await mgr.deleteDownload(id: id2)
        #expect(FileManager.default.fileExists(atPath: outsideMedia.path))
        #expect(FileManager.default.fileExists(atPath: outsideSub.path))

        // Pre-existing user sidecar subtitle must survive deleteDownload, while downloader-created subtitle is removed.
        let srcVideo = tmp.appendingPathComponent("Movie.mp4")
        let srcSub1 = tmp.appendingPathComponent("Movie.en.srt")
        let srcSub2 = tmp.appendingPathComponent("Movie.zh.srt")
        try Data(repeating: 0x11, count: 1024).write(to: srcVideo)
        try Data("1\n00:00:01,000 --> 00:00:02,000\nEN\n".utf8).write(to: srcSub1)
        try Data("1\n00:00:01,000 --> 00:00:02,000\nZH\n".utf8).write(to: srcSub2)
        let preExistingSub = dlDir.appendingPathComponent("Movie.en.srt")
        try Data("user-custom-sub".utf8).write(to: preExistingSub)

        let playable = PlayableItem(url: srcVideo, externalSubtitles: [srcSub1, srcSub2], title: "Movie.mp4")
        let dlID = await mgr.enqueue(playable, fileName: "Movie.mp4", libraryRef: .movie(99))
        // Duplicate enqueue for the same libraryRef must return the same ID atomically.
        let dupID = await mgr.enqueue(playable, fileName: "Movie.mp4", libraryRef: .movie(99))
        #expect(dupID == dlID)

        let finished = try #require(await mgr.waitUntilFinished(id: dlID))
        #expect(finished.state == .completed)
        let downloadedZhSub = dlDir.appendingPathComponent("Movie.zh.srt")
        #expect(FileManager.default.fileExists(atPath: downloadedZhSub.path))

        await mgr.deleteDownload(id: dlID)
        #expect(FileManager.default.fileExists(atPath: preExistingSub.path), "Pre-existing user subtitle must not be deleted")
        #expect(!FileManager.default.fileExists(atPath: downloadedZhSub.path), "Downloader-created subtitle must be cleaned up")
    }

    @Test func transactionalDirectorySwitchRollsBackOnFailureAndSameLengthReplacementDiscardsPart() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-tx-\(UUID().uuidString)")
        let dirA = tmp.appendingPathComponent("A", isDirectory: true)
        let blockedFile = tmp.appendingPathComponent("not-a-dir")
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try Data("blocker".utf8).write(to: blockedFile)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let src = tmp.appendingPathComponent("ep.bin")
        let original = Data(repeating: 0xAA, count: 64 << 10)
        try original.write(to: src)

        let mgr = DownloadManager(directory: dirA)
        let id = await mgr.enqueue(PlayableItem(url: src, title: "ep.bin"), fileName: "ep.bin", libraryRef: .episode(11))
        let done = try #require(await mgr.waitUntilFinished(id: id))
        #expect(done.state == .completed)

        // Switching to a file path (not a directory) must fail and leave dirA + localURL completely intact.
        await #expect(throws: (any Error).self) {
            try await mgr.setDirectory(blockedFile, moveCompletedFiles: true)
        }
        #expect(mgr.directory == dirA)
        let localAfterFail = try #require(await mgr.offlineFileURL(for: .episode(11)))
        #expect(localAfterFail.path.hasPrefix(dirA.standardizedFileURL.path))
        #expect(FileManager.default.fileExists(atPath: localAfterFail.path))

        // Same-length replacement during pause must discard old .reader.part instead of producing hybrid file.
        let mutableSrc = tmp.appendingPathComponent("mutable.bin")
        try Data(repeating: 0x11, count: 128 << 10).write(to: mutableSrc)
        let oldDate = Date().addingTimeInterval(-120)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: mutableSrc.path)

        let dirC = tmp.appendingPathComponent("C", isDirectory: true)
        let stateDirC = dirC.appendingPathComponent(".freefuse-downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDirC, withIntermediateDirectories: true)
        let mutID = UUID()
        let pausedItem = DownloadItem(
            id: mutID,
            url: mutableSrc,
            fileName: "mutable.bin",
            state: .paused,
            bytesReceived: 16 << 10,
            totalBytes: 128 << 10,
            localURL: nil,
            dateAdded: oldDate,
            canResume: true,
            libraryRef: .episode(12)
        )
        // Persist a pre-existing paused queue entry with 16 KiB partial bytes from version 1.
        let enc = JSONEncoder()
        try enc.encode([pausedItem]).write(to: stateDirC.appendingPathComponent("queue.json"))
        try Data(repeating: 0x11, count: 16 << 10).write(to: stateDirC.appendingPathComponent("\(mutID.uuidString).reader.part"))

        let mgrC = DownloadManager(directory: dirC)
        // Replace file with identical length (128 KiB) but new content + newer mtime while paused.
        let replacement = Data(repeating: 0x22, count: 128 << 10)
        try replacement.write(to: mutableSrc)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: mutableSrc.path)

        await mgrC.resume(id: mutID)
        let res = try #require(await mgrC.waitUntilFinished(id: mutID))
        #expect(res.state == .completed)
        let finalBytes = try Data(contentsOf: try #require(res.localURL))
        #expect(finalBytes == replacement)
    }

    @Test func httpErrorBodiesRejectedAndCloudRefreshDiscardsStaleResumeData() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-http-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [DownloadHTTPStub.self]
        DownloadHTTPStub.requestedURLs.set([])
        let payload = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypmp42".utf8) + Data(repeating: 0x55, count: 4096)

        DownloadHTTPStub.handler.set { req in
            let url = req.url!.absoluteString
            if url.contains("html-200") {
                return (200, ["Content-Type": "text/html; charset=utf-8"], Data("<!DOCTYPE html><html>Login</html>".utf8))
            }
            if url.contains("json-200") {
                return (200, ["Content-Type": "application/json"], Data("{\"error\":\"forbidden\"}".utf8))
            }
            if url.contains("expired-cloud") {
                return (401, ["Content-Type": "text/plain"], Data("expired".utf8))
            }
            return (200, ["Content-Type": "video/mp4", "Content-Length": "\(payload.count)"], payload)
        }

        let mgr = DownloadManager(directory: tmp, configuration: cfg)
        let htmlID = await mgr.enqueue(url: URL(string: "https://cdn.example/html-200.mp4")!, fileName: "html.mp4")
        let htmlDone = try #require(await mgr.waitUntilFinished(id: htmlID))
        if case .failed = htmlDone.state {} else { Issue.record("Expected HTTP 200 HTML to fail, got \(htmlDone.state)") }
        #expect(htmlDone.localURL == nil)

        let jsonID = await mgr.enqueue(url: URL(string: "https://cdn.example/json-200.mp4")!, fileName: "json.mp4")
        let jsonDone = try #require(await mgr.waitUntilFinished(id: jsonID))
        if case .failed = jsonDone.state {} else { Issue.record("Expected HTTP 200 JSON to fail, got \(jsonDone.state)") }
        #expect(jsonDone.localURL == nil)

        // Cloud link refresher returns expired link first, then fresh link on retry (must discard stale resumeData).
        let callCount = Locked(0)
        let refresher = LinkRefresher {
            let n = callCount.update { $0 += 1; return $0 }
            if n == 1 {
                return ResolvedLink(url: URL(string: "https://cdn.example/expired-cloud.mp4")!, headers: [:])
            }
            return ResolvedLink(url: URL(string: "https://cdn.example/fresh-cloud.mp4")!, headers: [:])
        }
        let cloudPlayable = PlayableItem(
            url: URL(string: "https://cdn.example/initial.mp4")!,
            title: "cloud.mp4",
            linkRefresher: refresher
        )
        let cloudID = await mgr.enqueue(cloudPlayable, fileName: "cloud.mp4")
        let cloudDone = try #require(await mgr.waitUntilFinished(id: cloudID))
        #expect(cloudDone.state == .completed)
        #expect(DownloadHTTPStub.requestedURLs.get().contains("https://cdn.example/fresh-cloud.mp4"))
    }

    @Test func round2HardeningSwitchDirsVersionIsolationSpoofedPayloadsAndSubtitles() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dl-r2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 1. P1-05: Reject 0-byte HTTP 200, truncated HTTP 200, and #EXTM3U masquerading as video/mp4.
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [DownloadHTTPStub.self]
        DownloadHTTPStub.requestedURLs.set([])
        DownloadHTTPStub.handler.set { req in
            let url = req.url!.absoluteString
            if url.contains("empty-200") {
                return (200, ["Content-Type": "video/mp4", "Content-Length": "0"], Data())
            }
            if url.contains("short-200") {
                return (200, ["Content-Type": "video/mp4", "Content-Length": "1024"], Data(repeating: 0x11, count: 128))
            }
            if url.contains("spoof-m3u8") {
                return (200, ["Content-Type": "video/mp4"], Data("#EXTM3U\n#EXT-X-VERSION:3\n".utf8))
            }
            return (200, ["Content-Type": "video/mp4"], Data("valid-media-bytes".utf8))
        }
        let httpDir = tmp.appendingPathComponent("http", isDirectory: true)
        let httpMgr = DownloadManager(directory: httpDir, configuration: cfg)
        for bad in ["empty-200", "short-200", "spoof-m3u8"] {
            let id = await httpMgr.enqueue(url: URL(string: "https://cdn.example/\(bad).mp4")!, fileName: "..")
            let done = try #require(await httpMgr.waitUntilFinished(id: id))
            if case .failed = done.state {} else { Issue.record("Expected failure for \(bad), got \(done.state)") }
            #expect(done.fileName == id.uuidString) // P1-11: ".." sanitized away
        }

        // 2. P1-02 + P2-05: Version-isolated deduplication & enqueueIfNew.
        let srcDir = tmp.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let v1File = srcDir.appendingPathComponent("movie-1080p.mkv")
        let v2File = srcDir.appendingPathComponent("movie-4k.mkv")
        let subFile = srcDir.appendingPathComponent("movie-1080p.srt")
        try Data(repeating: 0xAA, count: 4096).write(to: v1File)
        try Data(repeating: 0xBB, count: 8192).write(to: v2File)
        try Data("1\n00:00:01,000 --> 00:00:02,000\norig\n".utf8).write(to: subFile)

        let connID = UUID()
        let dir1 = tmp.appendingPathComponent("dl1", isDirectory: true)
        let dir2 = tmp.appendingPathComponent("dl2", isDirectory: true)
        let kc = KeychainStore(service: "dev.freefuse.dl.r2.\(UUID().uuidString)")
        defer { try? kc.deleteEverything() }
        let mgr = DownloadManager(directory: dir1, keychain: kc)
        let first = await mgr.enqueueIfNew(
            PlayableItem(url: v1File, externalSubtitles: [subFile], title: "movie-1080p.mkv"),
            origin: DownloadOrigin(connectionID: connID, entry: SourceEntry(name: "movie-1080p.mkv", isDirectory: false, path: "/movie-1080p.mkv"), libraryRef: .movie(100)),
            sourceFileID: 1001
        )
        #expect(first.inserted == true)
        let dup = await mgr.enqueueIfNew(
            PlayableItem(url: v1File, title: "movie-1080p.mkv"),
            origin: DownloadOrigin(connectionID: connID, entry: SourceEntry(name: "movie-1080p.mkv", isDirectory: false, path: "/movie-1080p.mkv"), libraryRef: .movie(100)),
            sourceFileID: 1001
        )
        #expect(dup.inserted == false)
        #expect(dup.id == first.id)

        let secondVersion = await mgr.enqueueIfNew(
            PlayableItem(url: v2File, title: "movie-4k.mkv"),
            origin: DownloadOrigin(connectionID: connID, entry: SourceEntry(name: "movie-4k.mkv", isDirectory: false, path: "/movie-4k.mkv"), libraryRef: .movie(100)),
            sourceFileID: 1002
        )
        #expect(secondVersion.inserted == true)
        #expect(secondVersion.id != first.id)
        let done1 = try #require(await mgr.waitUntilFinished(id: first.id))
        _ = try #require(await mgr.waitUntilFinished(id: secondVersion.id))
        #expect(done1.state == .completed)

        // 3. P2-08: User-replaced subtitle must NOT be deleted by deleteDownload.
        let dlSub = try #require(done1.downloadedSubtitles.first)
        try Data("1\n00:00:01,000 --> 00:00:02,000\nUSER CUSTOM SUBTITLE CONTENT\n".utf8).write(to: dlSub)

        // 4. P1-01 + P2-07: Switch directory with moveCompletedFiles: false and verify Keychain-signed roots across restart + orphan sweep.
        try await mgr.setDirectory(dir2, moveCompletedFiles: false)
        let orphanPart = dir2.appendingPathComponent(".freefuse-downloads/\(UUID().uuidString).reader.part")
        let orphanHttp = dir2.appendingPathComponent(".freefuse-downloads/\(UUID().uuidString)-tmp.part")
        try Data("orphan".utf8).write(to: orphanPart)
        try Data("orphan".utf8).write(to: orphanHttp)

        let relaunched = DownloadManager(directory: dir2, keychain: kc)
        let restoredFirst = try #require(await relaunched.item(id: first.id))
        #expect(restoredFirst.state == .completed)
        #expect(FileManager.default.fileExists(atPath: try #require(restoredFirst.localURL).path))
        #expect(!FileManager.default.fileExists(atPath: orphanPart.path))
        #expect(!FileManager.default.fileExists(atPath: orphanHttp.path))

        // Tampering roots.json with "/" or an unsigned list must NEVER allow deleting arbitrary files outside dir2!
        let victimFile = tmp.appendingPathComponent("victim-must-survive.txt")
        try Data("keep-me".utf8).write(to: victimFile)
        let dir3 = tmp.appendingPathComponent("dl3", isDirectory: true)
        let dir3State = dir3.appendingPathComponent(".freefuse-downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir3State, withIntermediateDirectories: true)
        let tamperedID = UUID()
        let tamperedItem = DownloadItem(
            id: tamperedID,
            url: URL(string: "https://cdn.example/v.mp4")!,
            fileName: "victim-must-survive.txt",
            state: .completed,
            bytesReceived: 7,
            totalBytes: 7,
            localURL: victimFile,
            dateAdded: Date(),
            canResume: false
        )
        try JSONEncoder().encode([tamperedItem]).write(to: dir3State.appendingPathComponent("queue.json"))
        try JSONEncoder().encode(["/", tmp.path]).write(to: dir3State.appendingPathComponent("roots.json"))
        let untrusted = DownloadManager(directory: dir3, keychain: kc)
        let rejectedItem = try #require(await untrusted.item(id: tamperedID))
        #expect(rejectedItem.localURL == nil)
        await untrusted.deleteDownload(id: tamperedID)
        #expect(FileManager.default.fileExists(atPath: victimFile.path))

        await relaunched.deleteDownload(id: first.id)
        #expect(!FileManager.default.fileExists(atPath: try #require(done1.localURL).path))
        #expect(FileManager.default.fileExists(atPath: dlSub.path), "User-replaced subtitle must be preserved")

        // 5. Round 3 P1-05: HTTP 200 with Content-Length=13 ("Access Denied" octet-stream) fails when expectedRemoteSize is 4096.
        DownloadHTTPStub.handler.set { _ in
            (200, ["Content-Type": "application/octet-stream", "Content-Length": "13"], Data("Access Denied".utf8))
        }
        let expectedSizeOrigin = DownloadOrigin(
            connectionID: UUID(),
            entry: SourceEntry(name: "movie.mkv", isDirectory: false, size: 4096, path: "/movie.mkv")
        )
        let mismatchID = await httpMgr.enqueue(
            PlayableItem(url: URL(string: "https://cdn.example/mismatch-size.mkv")!, title: "movie.mkv"),
            fileName: "movie.mkv",
            origin: expectedSizeOrigin
        )
        let mismatchDone = try #require(await httpMgr.waitUntilFinished(id: mismatchID))
        if case .failed = mismatchDone.state {} else { Issue.record("Expected size mismatch HTTP 200 to fail, got \(mismatchDone.state)") }

        // 6. Round 3 P1-08: Non-DownloadFileReader reverify failure rejects completion and discards .reader.part.
        final class MutatingRemoteReader: RandomAccessReader, @unchecked Sendable {
            let size: Int64? = 1024
            let modifiedAt: Date? = Date()
            func read(at offset: Int64, count: Int) throws -> Data {
                offset >= 1024 ? Data() : Data(repeating: 0x33, count: min(count, Int(1024 - offset)))
            }
            func cancel() {}
            func reverify(expectedSize: Int64?, expectedModified: Date?) throws {
                throw MediaSourceError.invalidConfiguration("Remote changed during SFTP copy")
            }
        }
        let mutID = await httpMgr.enqueue(
            PlayableItem(url: URL(string: "sftp://nas.local/ep.mkv")!, title: "ep.mkv", reader: ReaderProvider { MutatingRemoteReader() }),
            fileName: "ep.mkv"
        )
        let mutDone = try #require(await httpMgr.waitUntilFinished(id: mutID))
        if case .failed = mutDone.state {} else { Issue.record("Expected reverify failure, got \(mutDone.state)") }
        #expect(!FileManager.default.fileExists(atPath: httpDir.appendingPathComponent(".freefuse-downloads/\(mutID.uuidString).reader.part").path))
    }
}
