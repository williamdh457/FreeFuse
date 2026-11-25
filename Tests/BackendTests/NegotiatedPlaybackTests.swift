import Foundation
import FuseCore
import GRDB
import MediaSources
import XCTest
@testable import FreeFuseBackend

private actor LifecycleServer: ServerLibrary {
    nonisolated let id: UUID
    nonisolated let kind: MediaSources.SourceKind = .jellyfin
    nonisolated let displayName = "Lifecycle fixture"
    let streamURL: URL
    let hls: Bool
    private(set) var negotiations: [ServerPlaybackOptions] = []
    private(set) var reports: [(PlaybackEvent, PlaybackReport)] = []
    private(set) var stopped: Set<String> = []
    private var holdStart = false
    private var stopFailure = false
    func setStopFailure(_ value: Bool) { stopFailure = value }
    private var waiting: [CheckedContinuation<Void, Never>] = []
    init(id: UUID, streamURL: URL, hls: Bool = false) { self.id = id; self.streamURL = streamURL; self.hls = hls }
    func blockStartReports() { holdStart = true }
    func releaseReports() { holdStart = false; let list = waiting; waiting = []; list.forEach { $0.resume() } }
    func reportCount() -> Int { reports.count }
    func events() -> [String] { reports.filter { $0.0 != .progress }.map { "\($0.0.rawValue):\($0.1.playSessionID)" } }
    func lastReport() -> PlaybackReport? { reports.last?.1 }
    func stoppedIDs() -> Set<String> { stopped }
    func authenticate() async throws {}
    func testConnection() async throws {}
    func list(path: String) async throws -> [SourceEntry] { [] }
    func playable(for entry: SourceEntry) async throws -> PlayableItem { .init(url: streamURL) }
    func libraries() async throws -> [ServerLibraryInfo] { [] }
    func items(in library: ServerLibraryInfo, offset: Int, limit: Int) async throws -> [ServerItem] { [] }
    func seasons(ofShow showID: String) async throws -> [ServerItem] { [] }
    func episodes(ofShow showID: String, season seasonID: String?) async throws -> [ServerItem] { [] }
    func item(id: String) async throws -> ServerItem {
        .init(id: id, kind: .movie, title: "Fixture", duration: 120, playbackPosition: 20, versions: [.init(id: "v1")])
    }
    func continueWatching(limit: Int) async throws -> [ServerItem] { [] }
    func search(_ query: String, limit: Int) async throws -> [ServerItem] { [] }
    func playable(for item: ServerItem, version: ServerMediaVersion?) async throws -> PlayableItem {
        .init(url: streamURL, itemID: item.id, mediaSourceID: "v1")
    }
    func negotiatePlayback(for item: ServerItem, version: ServerMediaVersion?, options: ServerPlaybackOptions) async throws -> ServerPlaybackSession {
        negotiations.append(options)
        return ServerPlaybackSession(sourceID: id,
            playable: .init(url: streamURL, itemID: item.id, mediaSourceID: "v1"),
            playSessionID: "s\(negotiations.count)", playMethod: hls ? .transcode : .directPlay,
            requestedStartTime: options.startTime, streamKind: hls ? .hls : .file)
    }
    func stopPlayback(_ session: ServerPlaybackSession) async throws {
        if stopFailure { throw URLError(.notConnectedToInternet) }; stopped.insert(session.playSessionID)
    }
    func report(_ event: PlaybackEvent, _ report: PlaybackReport) async throws {
        reports.append((event, report))
        if event == .start && holdStart { await withCheckedContinuation { waiting.append($0) } }
    }
    func setPlayed(_ played: Bool, itemID: String) async throws {}
    func segments(itemID: String) async throws -> [MediaSegment] {
        [.init(kind: .intro, start: 30, end: 35), .init(kind: .credits, start: 110, end: 119)]
    }
}

/// Generates a tiny HLS fixture from an existing sample. IPv4 loopback only, no downloads or proxy changes.
private final class LifecycleHLSFixture {
    let directory: URL
    let process: Process
    let url: URL
    init(sample: URL) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-lifecycle-hls-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ffmpeg = Process(); ffmpeg.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        ffmpeg.arguments = ["-nostdin", "-loglevel", "error", "-y", "-i", sample.path, "-t", "2", "-c", "copy", "-f", "hls",
            "-hls_time", "1", "-hls_playlist_type", "vod", directory.appendingPathComponent("index.m3u8").path]
        ffmpeg.standardOutput = FileHandle.nullDevice; ffmpeg.standardError = FileHandle.nullDevice
        try ffmpeg.run(); ffmpeg.waitUntilExit()
        guard ffmpeg.terminationStatus == 0 else { throw BackendError.invalidResource }
        process = Process(); process.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/python3")
        process.arguments = ["-I", "-u", "-c", """
        import http.server, socketserver, functools, sys
        class Handler(http.server.SimpleHTTPRequestHandler):
            def log_message(self, *args): pass
        handler=functools.partial(Handler,directory=sys.argv[1])
        with socketserver.TCPServer(('127.0.0.1',0),handler) as server:
            print(server.server_address[1],flush=True)
            server.serve_forever()
        """, directory.path]
        let pipe = Pipe(); process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
        try process.run()
        var port = Data()
        while port.count < 8 {
            let byte = pipe.fileHandleForReading.readData(ofLength: 1)
            if byte.isEmpty || byte == Data([10]) { break }; port.append(byte)
        }
        guard let text = String(data: port, encoding: .utf8), let number = Int(text), number > 0 else {
            process.terminate(); throw BackendError.invalidResource
        }
        url = URL(string: "http://127.0.0.1:\(number)/index.m3u8")!
    }
    deinit {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        try? FileManager.default.removeItem(at: directory)
    }
}

final class NegotiatedPlaybackTests: XCTestCase {
    var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    func temporaryDirectory() throws -> URL {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-session-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true); return path
    }
    private func backend(directory: URL, server: LifecycleServer) async throws -> FreeFuseBackend {
        let registry = SourceRegistry(fileURL: directory.appendingPathComponent("sources.json"), factory: { _, _ in server })
        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: directory, cacheDirectory: directory.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        try await backend.addSource(.init(id: server.id, kind: .jellyfin, displayName: "Fixture", url: URL(string: "https://fixture.invalid"), username: "test"))
        return backend
    }
    func eventually(_ predicate: @escaping () async -> Bool) async throws {
        let end = Date().addingTimeInterval(3)
        while !(await predicate()), Date() < end { try await Task.sleep(for: .milliseconds(5)) }
        let result = await predicate(); XCTAssertTrue(result)
    }

    func testCloseDuringStartPreservesEventOrderAndCannotRestart() async throws {
        let dir = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let server = LifecycleServer(id: UUID(), streamURL: root.appendingPathComponent("Samples/Engine/avsync.mp4"))
        let backend = try await backend(directory: dir, server: server)
        await server.blockStartReports()
        let session = try await backend.playbackServer(connectionID: server.id, itemID: "movie", options: .init(startTime: 0.001))
        let start = Task { try await session.start(muted: true) }
        try await eventually { await server.reportCount() > 0 }
        let close = Task { try await session.close() }
        try await eventually { session.engine.state == .idle }
        await server.releaseReports()
        try await close.value
        do { try await start.value; XCTFail("concurrent close must cancel start") } catch {}
        let events = await server.events(); XCTAssertEqual(events, ["start:s1", "stop:s1"])
        let stopped = await server.stoppedIDs(); XCTAssertEqual(stopped, ["s1"])
        do { try await session.play(); XCTFail("closed controls must reject work") } catch {}
        do { try await session.start(); XCTFail("closed session must be terminal") } catch {}
    }

    func testHLSSessionReplacementUsesOriginalTimelineAndPreservesMuteAndRate() async throws {
        let fixture = try LifecycleHLSFixture(sample: root.appendingPathComponent("Samples/Engine/avsync.mp4"))
        let dir = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let server = LifecycleServer(id: UUID(), streamURL: fixture.url, hls: true)
        let backend = try await backend(directory: dir, server: server)
        let session = try await backend.playbackServer(connectionID: server.id, itemID: "movie", options: .init(mode: .automatic))
        let policies = await server.negotiations; XCTAssertEqual(policies.first?.startTime, 20)
        try await session.start(muted: true)
        try await session.pause(); await session.setRate(1.25)
        let markers = await session.mediaSegments()
        XCTAssertEqual(markers.first?.start, 30, "markers use the original timeline, not the HLS offset")
        let relayRequest = try await session.externalPlaybackRequest(at: 25)
        XCTAssertEqual(relayRequest.startTime, 5); XCTAssertEqual(relayRequest.timelineOffset, 20)
        XCTAssertTrue(relayRequest.request.options.nestedHTTP)
        try await session.seek(to: 50)
        let snapshot = await session.snapshot()
        XCTAssertGreaterThanOrEqual(snapshot.position, 50); XCTAssertLessThan(snapshot.position, 51)
        XCTAssertEqual(snapshot.duration, 120); XCTAssertEqual(snapshot.playMethod, "Transcode")
        XCTAssertEqual(session.engine.clock.playbackRate, 1.25)
        XCTAssertEqual(session.engine.audioOutput?.volume, 0)
        try await eventually { session.engine.state == .paused }
        try await session.close()
        let events = await server.events(); XCTAssertEqual(events, ["start:s1", "stop:s1", "start:s2", "stop:s2"])
        let last = await server.lastReport(); XCTAssertEqual(last?.playSessionID, "s2"); XCTAssertGreaterThanOrEqual(last?.position ?? 0, 50)
        let stopped = await server.stoppedIDs(); XCTAssertEqual(stopped, ["s1", "s2"])
        withExtendedLifetime(fixture) {}
    }

    func testFailedEncoderCleanupSurvivesRestartWithoutPersistingCredentials() async throws {
        let dir = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let source = LifecycleServer(id: id, streamURL: URL(string: "https://fixture.invalid/video?ApiKey=do-not-store")!, hls: true)
        let backend = try await backend(directory: dir, server: source)
        await source.setStopFailure(true)
        let session = ServerPlaybackSession(sourceID: id,
            playable: .init(url: URL(string: "https://fixture.invalid/video?ApiKey=do-not-store")!, headers: ["Authorization": "do-not-store"]),
            playSessionID: "persisted-session", playMethod: .transcode, streamKind: .hls)
        do { try await backend.stopNegotiatedSession(session, server: source); XCTFail("offline stop must remain queued") } catch {}
        let pending = try await backend.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_encoder_cleanup") }
        XCTAssertEqual(pending, 1)
        let columns = try await backend.database.reader.read { try Row.fetchAll($0, sql: "PRAGMA table_info(pending_encoder_cleanup)").map { $0["name"] as String } }
        XCTAssertEqual(Set(columns), ["connectionID", "sessionID", "playMethod"])
        // A fresh server object has no process-local active-session set. Cleanup must still be sent.
        let restoredSource = LifecycleServer(id: id, streamURL: URL(string: "https://fixture.invalid")!, hls: true)
        let registry = SourceRegistry(fileURL: dir.appendingPathComponent("sources.json"), factory: { _, _ in restoredSource })
        let restored = try FreeFuseBackend(configuration: .init(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false), registry: registry)
        try await restored.flushPlaybackReports()
        let remaining = try await restored.database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM pending_encoder_cleanup") }
        XCTAssertEqual(remaining, 0)
        let stopped = await restoredSource.stoppedIDs(); XCTAssertEqual(stopped, ["persisted-session"])
    }

    func testFailedOpenCleansNegotiatedSessionAndIsTerminal() async throws {
        let dir = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let server = LifecycleServer(id: UUID(), streamURL: dir.appendingPathComponent("missing.mp4"))
        let backend = try await backend(directory: dir, server: server)
        let session = try await backend.playbackServer(connectionID: server.id, itemID: "movie")
        do { try await session.start(muted: true); XCTFail("missing media must fail") } catch {}
        let stopped = await server.stoppedIDs(); XCTAssertEqual(stopped, ["s1"])
        let reports = await server.reportCount(); XCTAssertEqual(reports, 0)
        do { try await session.start(); XCTFail("failed-open session is terminal") } catch {}
    }

    func testSTRMPointingToHLSActivatesNestedHTTPAndPlays() async throws {
        let fixture = try LifecycleHLSFixture(sample: root.appendingPathComponent("Samples/Engine/avsync.mp4"))
        let dir = try temporaryDirectory(); defer { try? FileManager.default.removeItem(at: dir) }
        let strmURL = dir.appendingPathComponent("Stream (2024).strm")
        try "\(fixture.url.absoluteString)\n".write(to: strmURL, atomically: true, encoding: .utf8)

        let backend = try FreeFuseBackend(configuration: .init(dataDirectory: dir, cacheDirectory: dir.appendingPathComponent("cache"), onlineMetadata: false))
        let session = await backend.playback(url: strmURL)
        try await session.start(muted: true)
        let relayRequest = try await session.externalPlaybackRequest(at: 0.2)
        XCTAssertTrue(relayRequest.request.options.nestedHTTP)
        XCTAssertEqual(relayRequest.request.options.formatHint, "hls")
        let deadline = Date().addingTimeInterval(5)
        var snap = await session.snapshot()
        while snap.position <= 0, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            snap = await session.snapshot()
        }
        XCTAssertGreaterThan(snap.position, 0)
        try await session.close()
        withExtendedLifetime(fixture) {}
    }
}
