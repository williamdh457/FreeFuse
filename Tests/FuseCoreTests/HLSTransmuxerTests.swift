import AVFoundation
import Foundation
import Network
import XCTest
@testable import FuseCore

final class HLSTransmuxerTests: XCTestCase {
    static let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Samples")

    private func tempDir() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("ff-hls-\(UUID())") }

    func testH264RemuxFromOffsetIsPlayableByAVPlayerOverLocalServer() throws {
        let src = Self.samples.appendingPathComponent("Movies/Inception (2010).mkv")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: src.path))
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let t = try HLSTransmuxer(url: src.path, options: OpenOptions(), start: 5, directory: dir)
        t.start(); defer { t.stop() }
        XCTAssertTrue(t.waitForOutput(seconds: 8, timeout: 20)); XCTAssertNil(t.failure)
        XCTAssertTrue(t.waitForSegments(1, timeout: 20))
        XCTAssertLessThanOrEqual(t.startTime, 5.01)   // keyframe at or before the request
        XCTAssertFalse(t.audioIsTranscoded)
        let playlist = try String(contentsOf: t.playlistURL, encoding: .utf8)
        XCTAssertTrue(playlist.contains("#EXT-X-MAP:URI=\"init.mp4\""), playlist)
        XCTAssertTrue(playlist.contains("seg00000.m4s"))

        let server = try LocalHLSServer(directory: dir); try server.start(); defer { server.stop() }
        let url = try XCTUnwrap(server.url(for: "index.m3u8", host: "127.0.0.1"))
        // Unknown token / traversal are refused.
        let bad = URL(string: "http://127.0.0.1:\(server.port!)/nope/index.m3u8")!
        XCTAssertEqual((try? fetchStatus(bad)), 404)
        XCTAssertEqual((try? fetchStatus(URL(string: "http://127.0.0.1:\(server.port!)/\(server.token)/..%2Fx.m3u8")!)), 404)
        XCTAssertEqual(try fetchStatus(url), 200)

        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        let ready = expectation(description: "ready")
        let obs = item.observe(\.status, options: [.initial, .new]) { i, _ in if i.status != .unknown { ready.fulfill() } }
        wait(for: [ready], timeout: 20)
        obs.invalidate()
        XCTAssertEqual(item.status, .readyToPlay, "\(String(describing: item.error))")
        // Remuxing begins at a keyframe; explicitly seek over preroll before handing off playback.
        let target = max(0, 5 - t.startTime)
        let seek = expectation(description: "precise receiver resume")
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { finished in
            XCTAssertTrue(finished); seek.fulfill()
        }
        wait(for: [seek], timeout: 10)
        XCTAssertEqual(player.currentTime().seconds + t.startTime, 5, accuracy: 0.15)
        XCTAssertEqual(player.rate, 0)
    }

    func testHEVCUsesHvc1AndUnsupportedAudioIsTranscodedToAAC() throws {
        let dune = Self.samples.appendingPathComponent("Movies/Dune.Part.Two.2024.2160p.HDR10.mkv")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: dune.path))
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let t = try HLSTransmuxer(url: dune.path, options: OpenOptions(), start: 0, directory: dir)
        t.start(); defer { t.stop() }
        XCTAssertTrue(t.waitForSegments(1, timeout: 20))
        let initData = try Data(contentsOf: dir.appendingPathComponent("init.mp4"))
        XCTAssertNotNil(initData.range(of: Data("hvc1".utf8)))

        let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
        try XCTSkipUnless(ffmpeg != nil, "ffmpeg CLI needed to build a FLAC-audio fixture")
        let flac = FileManager.default.temporaryDirectory.appendingPathComponent("ff-flac-\(UUID()).mkv")
        defer { try? FileManager.default.removeItem(at: flac) }
        let p = Process(); p.executableURL = URL(fileURLWithPath: ffmpeg!)
        p.arguments = ["-v", "error", "-y", "-i", Self.samples.appendingPathComponent("Movies/Inception (2010).mkv").path, "-t", "8",
                       "-map", "0:v:0", "-map", "0:a:0", "-c:v", "copy", "-c:a", "flac", flac.path]
        try p.run(); p.waitUntilExit(); XCTAssertEqual(p.terminationStatus, 0)
        let dir2 = tempDir(); defer { try? FileManager.default.removeItem(at: dir2) }
        let t2 = try HLSTransmuxer(url: flac.path, options: OpenOptions(), start: 0, directory: dir2)
        XCTAssertTrue(t2.audioIsTranscoded)
        t2.start(); defer { t2.stop() }
        XCTAssertTrue(t2.waitForSegments(1, timeout: 20)); XCTAssertNil(t2.failure)
        let initAAC = try Data(contentsOf: dir2.appendingPathComponent("init.mp4"))
        XCTAssertNotNil(initAAC.range(of: Data("mp4a".utf8)))
        // Runs to completion with an ENDLIST.
        XCTAssertTrue(t2.waitForOutput(seconds: 100, timeout: 20)); XCTAssertTrue(t2.isFinished)
        XCTAssertTrue(try String(contentsOf: t2.playlistURL, encoding: .utf8).contains("#EXT-X-ENDLIST"))
    }

    func testRejectsCodecsAirPlayCannotCarry() throws {
        let av1 = Self.samples.appendingPathComponent("Engine/av1.mkv")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: av1.path))
        XCTAssertThrowsError(try HLSTransmuxer(url: av1.path, options: OpenOptions(), start: 0, directory: tempDir())) {
            guard case HLSTransmuxer.TransmuxError.unsupportedVideoCodec = $0 else { return XCTFail("\($0)") }
        }
    }

    func testRelayPreparationCancellationAndWriterCleanup() async throws {
        let request = PlayerEngine.OpenRequest(url: Self.samples.appendingPathComponent("Movies/Inception (2010).mkv").path)
        let relay = try await HLSRelaySession.prepare(request: request, start: 2, host: "127.0.0.1")
        XCTAssertEqual(relay.initialPlaybackTime + relay.transmuxer.startTime, 2, accuracy: 0.01)
        let (_, response) = try await URLSession.shared.data(from: relay.url)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        relay.stop()
        let deadline = Date().addingTimeInterval(5)
        while FileManager.default.fileExists(atPath: relay.directory.path), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(relay.transmuxer.waitUntilStopped(timeout: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: relay.directory.path))

        let cancelled = Task { try await HLSRelaySession.prepare(request: request, start: 0, host: "127.0.0.1") }
        cancelled.cancel()
        do { let unwanted = try await cancelled.value; unwanted.stop(); XCTFail("cancelled relay was committed") }
        catch is CancellationError {}
    }

    func testLocalServerStreamsRangesAndStopClosesPartialRequests() async throws {
        let directory = tempDir(); try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = Data((0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0) })
        try bytes.write(to: directory.appendingPathComponent("test.m4s"))
        let server = try LocalHLSServer(directory: directory); try server.start(); defer { server.stop() }
        let url = try XCTUnwrap(server.url(for: "test.m4s", host: "127.0.0.1"))
        var request = URLRequest(url: url); request.setValue("bytes=123-524417", forHTTPHeaderField: "Range")
        let (body, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(body, bytes.subdata(in: 123..<524418))
        for invalid in ["bytes=garbage", "bytes=0-1,3-4", "bytes=-0"] {
            request.setValue(invalid, forHTTPHeaderField: "Range")
            let (_, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 416)
        }
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: server.port!)!, using: .tcp)
        defer { connection.cancel() }
        let connected = expectation(description: "TCP ready")
        connection.stateUpdateHandler = { if case .ready = $0 { connected.fulfill() } }
        connection.start(queue: DispatchQueue(label: "FreeFuse.HLSStopTest"))
        await fulfillment(of: [connected], timeout: 5)
        let closed = expectation(description: "server closes incomplete request")
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, complete, error in
            if complete || error != nil { closed.fulfill() }
        }
        connection.send(content: Data("GET /unfinished".utf8), completion: .contentProcessed { _ in })
        server.stop()
        await fulfillment(of: [closed], timeout: 5)
    }

    private func fetchStatus(_ url: URL) throws -> Int {
        let done = DispatchSemaphore(value: 0); var code = -1
        URLSession.shared.dataTask(with: url) { _, r, _ in code = (r as? HTTPURLResponse)?.statusCode ?? -1; done.signal() }.resume()
        _ = done.wait(timeout: .now() + 10); return code
    }
}
