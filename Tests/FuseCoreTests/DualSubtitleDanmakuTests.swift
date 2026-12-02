import CFFmpeg
import CoreGraphics
import XCTest
@testable import FuseCore

final class DualSubtitleDanmakuTests: XCTestCase {
    func testDanmakuXMLParsingAndASSGeneration() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <i>
          <d p="3.5,1,25,16711680,1700000000,0,abc,1">Hello {World}</d>
          <d p="1.0,5,25,65280,1700000000,0,abc,2">Top Fixed</d>
          <d p="2.0,4,25,255,1700000000,0,abc,3">Bottom Fixed</d>
        </i>
        """
        let items = try DanmakuParser.parseXML(data: Data(xml.utf8))
        XCTAssertEqual(items.count, 3)
        XCTAssertEqual(items.map(\.time), [1.0, 2.0, 3.5])
        XCTAssertEqual(items[0].mode, 5)
        XCTAssertEqual(items[1].mode, 4)
        XCTAssertEqual(items[2].mode, 1)

        var settings = DanmakuSettings()
        settings.opacity = 0.8
        settings.screenArea = 0.5
        let assData = DanmakuParser.generateASS(items: items, settings: settings)
        let ass = try XCTUnwrap(String(data: assData, encoding: .utf8))
        XCTAssertTrue(ass.contains("[Script Info]"))
        XCTAssertTrue(ass.contains("\\an8\\pos("))
        XCTAssertTrue(ass.contains("\\an2\\pos("))
        XCTAssertTrue(ass.contains("\\move("))
        // Red 0xFF0000 -> BGR &H0000FF&
        XCTAssertTrue(ass.contains("\\c&H0000FF&"))
        // Escaped braces
        XCTAssertTrue(ass.contains("Hello ｛World｝"))
    }

    func testDanmakuAvoidanceReservesBottomBandAndDropsOverloadedLane() throws {
        let items = (0..<120).map {
            DanmakuItem(time: 0, mode: 4, fontSize: 25, colorRGB: 0xFFFFFF, text: "内容 \($0)")
        }
        let normal = DanmakuSettings(screenArea: 1, maxDensity: 200, avoidSubtitles: false)
        let reserved = DanmakuSettings(screenArea: 1, maxDensity: 200)
        let unrestricted = String(decoding: DanmakuParser.generateASS(items: items, settings: normal), as: UTF8.self)
        let protected = String(decoding: DanmakuParser.generateASS(items: items, settings: reserved), as: UTF8.self)
        XCTAssertTrue(unrestricted.contains("\\pos(960,1056)"))
        XCTAssertTrue(protected.contains("\\pos(960,818)"))
        XCTAssertFalse(protected.contains("\\pos(960,1056)"))
        XCTAssertLessThan(protected.components(separatedBy: "Dialogue:").count, 25)
    }

    func testBitmapStyleFiltersForcedRectsAndPreservesCanvasGeometry() throws {
        let image = BitmapSubtitle.Rect(x: 150, y: 390, w: 100, h: 40, rgba: Data(), forced: true)
        let normal = BitmapSubtitle.Rect(x: 100, y: 440, w: 50, h: 40, rgba: Data())
        let cue = BitmapSubtitle(id: 1, start: 0, end: 1, rects: [image, normal], canvasW: 800, canvasH: 500)
        let viewport = CGRect(x: 10, y: 20, width: 400, height: 250)
        var style = SubtitleStyle()
        XCTAssertEqual(cue.positionedRects(in: viewport, style: style).map(\.position),
                       [CGRect(x: 85, y: 55, width: 50, height: 20), CGRect(x: 60, y: 30, width: 25, height: 20)])
        style.forcedBitmapsOnly = true
        style.bitmapScale = 1.5
        style.bitmapVerticalOffset = 0.2
        let frame = try XCTUnwrap(cue.positionedRects(in: viewport, style: style).first)
        XCTAssertEqual(cue.positionedRects(in: viewport, style: style).count, 1)
        XCTAssertEqual(frame.position, CGRect(x: 72.5, y: 105, width: 75, height: 30))
    }

    func testManualSubtitleCodecsAreStrictAndFontsStayLocal() throws {
        for (encoding, sample) in [(SubtitleTextEncoding.gb18030, "中文字幕"), (.big5, "繁體字幕"), (.shiftJIS, "仮名のテスト")] {
            let encoded = try XCTUnwrap(sample.data(using: encoding.foundationEncoding))
            XCTAssertEqual(try SubtitleTrack.decodeText(encoded, encoding: encoding), sample)
        }
        XCTAssertThrowsError(try SubtitleTrack.decodeText(Data([0xFF, 0xFE, 0xFD]), encoding: .utf8))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fonts = folder.appendingPathComponent("Fonts", isDirectory: true)
        let font = fonts.appendingPathComponent("show.otf")
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        try Data([1]).write(to: font)
        try Data([2]).write(to: fonts.appendingPathComponent("other.txt"))
        try FileManager.default.createSymbolicLink(at: fonts.appendingPathComponent("linked.otf"), withDestinationURL: font)
        let found = SubtitleTrack.sidecarFonts(near: [folder.appendingPathComponent("episode.mkv").path,
                                                      folder.appendingPathComponent("episode.ass").absoluteString,
                                                      "https://example.invalid/movie.mkv"])
        XCTAssertEqual(found.map { $0.resolvingSymlinksInPath() }, [font.resolvingSymlinksInPath()])
    }

    func testDanmakuOverlayRendersVisiblePixelsOnOffscreenFrame() throws {
        let xml = """
        <i>
          <d p="0.0,5,36,16777215,1700000000,0,u,1">DANMAKU_TEST</d>
        </i>
        """
        let items = try DanmakuParser.parseXML(data: Data(xml.utf8))
        let assData = DanmakuParser.generateASS(items: items)
        let track = SubtitleTrack(assScriptData: assData, label: "test.xml")

        let overlay = SubtitleOverlay()
        overlay.storageSize = CGSize(width: 1920, height: 1080)
        overlay.track = track

        let vf = try blackFrame(width: 320, height: 180)
        let offscreen = OffscreenRenderer()
        let img = try offscreen.render(vf, size: CGSize(width: 320, height: 180)) { enc, cfg in
            overlay.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 320, height: 180),
                                  videoRect: CGRect(x: 0, y: 0, width: 320, height: 180), time: 0.5)
        }
        let lit = countBrightPixels(img)
        XCTAssertGreaterThan(lit, 20)
    }

    func testDualSubtitleTopAlignedVsBottomAligned() throws {
        let srt = """
        1
        00:00:00,000 --> 00:00:05,000
        DUAL SUBTITLE TEST
        """
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ff-dual-\(UUID().uuidString).srt")
        try Data(srt.utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let vf = try blackFrame(width: 320, height: 180)
        let offscreen = OffscreenRenderer()

        let bottomTrack = try SubtitleTrack(externalURL: tmp.path)
        let bottomOverlay = SubtitleOverlay()
        bottomOverlay.storageSize = CGSize(width: 320, height: 180)
        var bottomStyle = SubtitleStyle()
        bottomStyle.topAligned = false
        bottomOverlay.style = bottomStyle
        bottomOverlay.track = bottomTrack

        let imgBottom = try offscreen.render(vf, size: CGSize(width: 320, height: 180)) { enc, cfg in
            bottomOverlay.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 320, height: 180),
                                        videoRect: CGRect(x: 0, y: 0, width: 320, height: 180), time: 1.0)
        }
        let yBottom = try XCTUnwrap(centroidY(imgBottom))
        XCTAssertGreaterThan(yBottom, 180 * 0.6)

        let topTrack = try SubtitleTrack(externalURL: tmp.path)
        let topOverlay = SubtitleOverlay()
        topOverlay.storageSize = CGSize(width: 320, height: 180)
        var topStyle = SubtitleStyle()
        topStyle.topAligned = true
        topOverlay.style = topStyle
        topOverlay.track = topTrack

        let imgTop = try offscreen.render(vf, size: CGSize(width: 320, height: 180)) { enc, cfg in
            topOverlay.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 320, height: 180),
                                     videoRect: CGRect(x: 0, y: 0, width: 320, height: 180), time: 1.0)
        }
        let yTop = try XCTUnwrap(centroidY(imgTop))
        XCTAssertLessThan(yTop, 180 * 0.4)
    }

    func testEmbeddedSubtitleSwitchUsesHistoryCacheWithoutSeeking() throws {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else {
            throw XCTSkip("ffmpeg not available")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-embsub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let srt1 = dir.appendingPathComponent("s1.srt")
        let srt2 = dir.appendingPathComponent("s2.srt")
        let mkv = dir.appendingPathComponent("dual.mkv")
        try Data("1\n00:00:00,000 --> 00:00:04,000\nPRIMARY EMBEDDED LINE\n".utf8).write(to: srt1)
        try Data("1\n00:00:00,000 --> 00:00:04,000\nSECONDARY EMBEDDED LINE\n".utf8).write(to: srt2)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.standardInput = FileHandle.nullDevice
        proc.arguments = [
            "-y", "-nostdin", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=4",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=4",
            "-i", srt1.path, "-i", srt2.path,
            "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "subrip",
            "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=zho",
            "-t", "4",
            mkv.path
        ]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw XCTSkip("ffmpeg failed to synthesize dual-subtitle mkv")
        }

        let engine = PlayerEngine()
        defer { engine.close() }
        var req = PlayerEngine.OpenRequest(url: mkv.path)
        req.autoplay = false
        req.subtitle = nil
        try engine.open(req)

        let opened = expectation(description: "engine opened")
        let deadline = Date().addingTimeInterval(5)
        DispatchQueue.global().async {
            while Date() < deadline {
                if let info = engine.info, info.subtitleStreams.count == 2,
                   let d = engine.demuxer,
                   d.cachedSubtitlePacketCount(for: info.subtitleStreams[0].index) > 0,
                   d.cachedSubtitlePacketCount(for: info.subtitleStreams[1].index) > 0 {
                    opened.fulfill()
                    return
                }
                usleep(20_000)
            }
        }
        wait(for: [opened], timeout: 6)

        let info = try XCTUnwrap(engine.info)
        let sub0 = info.subtitleStreams[0].index
        let sub1 = info.subtitleStreams[1].index
        let demuxer = try XCTUnwrap(engine.demuxer)
        var seekCount = 0
        demuxer.onSeekCompleted = { _ in seekCount += 1 }

        let exp1 = expectation(description: "async primary embedded subtitle attached")
        engine.selectSubtitleAsync(.embedded(sub0)) { applied, src, err in
            XCTAssertTrue(applied)
            XCTAssertNil(err)
            XCTAssertEqual(src, .embedded(sub0))
            exp1.fulfill()
        }
        wait(for: [exp1], timeout: 3)

        let exp2 = expectation(description: "async secondary embedded subtitle attached")
        engine.selectSecondarySubtitleAsync(.embedded(sub1)) { applied, src, err in
            XCTAssertTrue(applied)
            XCTAssertNil(err)
            XCTAssertEqual(src, .embedded(sub1))
            exp2.fulfill()
        }
        wait(for: [exp2], timeout: 3)

        // Switching embedded subtitles must NOT trigger a demuxer seek.
        XCTAssertEqual(seekCount, 0)

        // Allow subtitle decode threads to consume replayed packets from history.
        usleep(120_000)
        let vf = try blackFrame(width: 320, height: 180)
        let offscreen = OffscreenRenderer()
        let imgPrimary = try offscreen.render(vf, size: CGSize(width: 320, height: 180)) { enc, cfg in
            engine.subtitles.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 320, height: 180),
                                           videoRect: CGRect(x: 0, y: 0, width: 320, height: 180), time: 1.0)
        }
        let imgSecondary = try offscreen.render(vf, size: CGSize(width: 320, height: 180)) { enc, cfg in
            engine.secondarySubtitles.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 320, height: 180),
                                                    videoRect: CGRect(x: 0, y: 0, width: 320, height: 180), time: 1.0)
        }
        let yPrimary = try XCTUnwrap(centroidY(imgPrimary))
        let ySecondary = try XCTUnwrap(centroidY(imgSecondary))
        XCTAssertGreaterThan(yPrimary, 180 * 0.6, "Primary subtitle must render at the bottom")
        XCTAssertLessThan(ySecondary, 180 * 0.4, "Secondary subtitle must default to the top")

        // Rapid swap primary (sub0 -> sub1) and secondary (sub1 -> sub0) must succeed without rejecting or seeking.
        let swapPrimary = expectation(description: "swap primary to sub1")
        let swapSecondary = expectation(description: "swap secondary to sub0")
        engine.selectSubtitleAsync(.embedded(sub1)) { applied, src, err in
            if applied {
                XCTAssertNil(err)
                XCTAssertEqual(src, .embedded(sub1))
                swapPrimary.fulfill()
            }
        }
        engine.selectSecondarySubtitleAsync(.embedded(sub0)) { applied, src, err in
            if applied {
                XCTAssertNil(err)
                XCTAssertEqual(src, .embedded(sub0))
                swapSecondary.fulfill()
            }
        }
        wait(for: [swapPrimary, swapSecondary], timeout: 3)
        XCTAssertEqual(engine.subtitleSource, .embedded(sub1))
        XCTAssertEqual(engine.secondarySubtitleSource, .embedded(sub0))
        XCTAssertEqual(seekCount, 0)

        // Verify swapped tracks actually decode and render (catches P0 shared PacketQueue abort bug).
        usleep(150_000)
        let imgSwappedPrimary = try offscreen.render(vf, size: CGSize(width: 320, height: 180)) { enc, cfg in
            engine.subtitles.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 320, height: 180),
                                           videoRect: CGRect(x: 0, y: 0, width: 320, height: 180), time: 1.0)
        }
        let imgSwappedSecondary = try offscreen.render(vf, size: CGSize(width: 320, height: 180)) { enc, cfg in
            engine.secondarySubtitles.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 320, height: 180),
                                                    videoRect: CGRect(x: 0, y: 0, width: 320, height: 180), time: 1.0)
        }
        XCTAssertGreaterThan(countBrightPixels(imgSwappedPrimary), 20, "Swapped primary subtitle must render pixels")
        XCTAssertGreaterThan(countBrightPixels(imgSwappedSecondary), 20, "Swapped secondary subtitle must render pixels")
        let ySwappedPrimary = try XCTUnwrap(centroidY(imgSwappedPrimary))
        let ySwappedSecondary = try XCTUnwrap(centroidY(imgSwappedSecondary))
        XCTAssertGreaterThan(ySwappedPrimary, 180 * 0.6, "Swapped primary subtitle must render at the bottom")
        XCTAssertLessThan(ySwappedSecondary, 180 * 0.4, "Swapped secondary subtitle must render at the top")

        // Snapshot must work even without a presented Metal frame (system-layer fallback path) and never corrupt live overlays.
        let snapshot = try engine.captureCurrentFrame(includeSubtitles: true)
        XCTAssertEqual(snapshot.width, 320)
        XCTAssertEqual(snapshot.height, 180)
    }

    func testPrimarySubtitleFailureRollbackDoesNotCollideWithSecondary() throws {
        let mkv = try makeDualSubtitleMKV(line1: "PRIMARY LINE", line2: "SECONDARY LINE")
        defer { try? FileManager.default.removeItem(at: mkv.deletingLastPathComponent()) }

        let engine = PlayerEngine()
        defer { engine.close() }
        var req = PlayerEngine.OpenRequest(url: mkv.path)
        req.autoplay = false
        req.subtitle = nil
        try engine.open(req)
        try waitUntilSubtitleHistoryReady(engine: engine)

        let info = try XCTUnwrap(engine.info)
        let sub0 = info.subtitleStreams[0].index
        let sub1 = info.subtitleStreams[1].index

        let initPrimary = expectation(description: "attach initial primary sub0")
        engine.selectSubtitleAsync(.embedded(sub0)) { applied, src, err in
            XCTAssertTrue(applied); XCTAssertNil(err); XCTAssertEqual(src, .embedded(sub0))
            initPrimary.fulfill()
        }
        wait(for: [initPrimary], timeout: 3)

        let initSecondary = expectation(description: "attach initial secondary sub1")
        engine.selectSecondarySubtitleAsync(.embedded(sub1)) { applied, src, err in
            XCTAssertTrue(applied); XCTAssertNil(err); XCTAssertEqual(src, .embedded(sub1))
            initSecondary.fulfill()
        }
        wait(for: [initSecondary], timeout: 3)

        // Conflict with primary must be rejected without mutating existing secondary state.
        let conflict = expectation(description: "conflict rejected")
        engine.selectSecondarySubtitleAsync(.embedded(sub0)) { applied, src, err in
            XCTAssertFalse(applied)
            XCTAssertNil(err)
            XCTAssertEqual(src, .embedded(sub1))
            conflict.fulfill()
        }
        wait(for: [conflict], timeout: 3)
        XCTAssertEqual(engine.secondarySubtitleSource, .embedded(sub1))

        // Start a failing primary load (corrupt file) and concurrently request secondary = old primary (sub0).
        // When primary fails and rolls back to sub0, secondary must NOT remain sub0 (zero collision).
        let badFile = mkv.deletingLastPathComponent().appendingPathComponent("corrupt.srt")
        try Data([0x00, 0x01, 0x02, 0xFF, 0xFE]).write(to: badFile)
        let failPrimary = expectation(description: "corrupt primary fails and rolls back")
        engine.selectSubtitleAsync(.external(badFile.path)) { applied, src, err in
            if applied {
                XCTAssertNotNil(err)
                XCTAssertEqual(src, .embedded(sub0))
                failPrimary.fulfill()
            }
        }
        let secDone = expectation(description: "concurrent secondary finishes or superseded")
        engine.selectSecondarySubtitleAsync(.embedded(sub0)) { _, _, _ in
            secDone.fulfill()
        }
        wait(for: [failPrimary, secDone], timeout: 5)
        XCTAssertEqual(engine.subtitleSource, .embedded(sub0))
        XCTAssertNotEqual(engine.secondarySubtitleSource, engine.subtitleSource)
    }

    func testBottomDualLineCaptureCurrentFrameInheritsStackAbove() throws {
        let mkv = try makeDualSubtitleMKV(line1: "BOTTOM PRIMARY LINE", line2: "BOTTOM SECONDARY LINE")
        defer { try? FileManager.default.removeItem(at: mkv.deletingLastPathComponent()) }

        let engine = PlayerEngine()
        defer { engine.close() }
        var req = PlayerEngine.OpenRequest(url: mkv.path)
        req.autoplay = false
        req.startTime = 1.0
        req.subtitle = nil
        try engine.open(req)
        try waitUntilSubtitleHistoryReady(engine: engine)

        let info = try XCTUnwrap(engine.info)
        let sub0 = info.subtitleStreams[0].index
        let sub1 = info.subtitleStreams[1].index

        let expPrimary = expectation(description: "primary attached")
        engine.selectSubtitleAsync(.embedded(sub0)) { applied, src, err in
            XCTAssertTrue(applied); XCTAssertNil(err); XCTAssertEqual(src, .embedded(sub0))
            expPrimary.fulfill()
        }
        wait(for: [expPrimary], timeout: 3)
        usleep(150_000)

        let snapPrimaryOnly = try engine.captureCurrentFrame(includeSubtitles: true)
        let primaryLit = countBrightPixels(snapPrimaryOnly)
        let primaryMinY = try XCTUnwrap(minBrightY(snapPrimaryOnly))
        XCTAssertGreaterThan(primaryLit, 20)

        // Configure bottom dual-line layout with stackAbove pointing to primary.
        var secStyle = SubtitleStyle()
        secStyle.topAligned = false
        engine.secondarySubtitles.style = secStyle
        engine.secondarySubtitles.stackAbove = engine.subtitles

        let expSecondary = expectation(description: "secondary attached")
        engine.selectSecondarySubtitleAsync(.embedded(sub1)) { applied, src, err in
            XCTAssertTrue(applied); XCTAssertNil(err); XCTAssertEqual(src, .embedded(sub1))
            expSecondary.fulfill()
        }
        wait(for: [expSecondary], timeout: 3)
        usleep(150_000)

        let snapDualBottom = try engine.captureCurrentFrame(includeSubtitles: true)
        let dualLit = countBrightPixels(snapDualBottom)
        let dualMinY = try XCTUnwrap(minBrightY(snapDualBottom))
        XCTAssertGreaterThan(dualLit, primaryLit + 15, "Dual bottom snapshot must render both primary and secondary subtitles")
        XCTAssertLessThan(dualMinY, primaryMinY - 8, "Secondary bottom subtitle in captureCurrentFrame must stack above primary without overlapping")
    }

    func testCaptureCurrentFrameWithNonLocalCustomByteSourceNeverCancelsSource() throws {
        let mkv = try makeDualSubtitleMKV(line1: "STREAM LINE 1", line2: "STREAM LINE 2")
        defer { try? FileManager.default.removeItem(at: mkv.deletingLastPathComponent()) }
        let fileData = try Data(contentsOf: mkv)
        let source = TrackingMemoryByteSource(data: fileData)

        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: "custom://live-stream.mkv")
        req.options.source = source
        req.autoplay = false
        req.renderPreference = .system
        req.videoOutput = VideoOutputCapabilities(systemLayerAvailable: true)
        try engine.open(req)

        let opened = expectation(description: "custom byte source opened")
        let deadline = Date().addingTimeInterval(5)
        DispatchQueue.global().async {
            while Date() < deadline {
                if engine.info != nil, engine.systemVideo != nil || engine.state == .paused {
                    opened.fulfill()
                    return
                }
                usleep(20_000)
            }
        }
        wait(for: [opened], timeout: 6)

        // Ensure presenter.current is nil (system-layer path) so captureCurrentFrame hits decodeSingleSnapshotFrame.
        XCTAssertNotNil(engine.systemVideo, "Expected system video path so snapshot fallback is exercised")
        XCTAssertNil(engine.presenter.current)
        XCTAssertEqual(source.cancelCount, 0)

        XCTAssertThrowsError(try engine.captureCurrentFrame(includeSubtitles: false))
        XCTAssertEqual(source.cancelCount, 0, "Snapshot fallback must NEVER cancel the active custom ByteSource")

        engine.close()
        XCTAssertGreaterThan(source.cancelCount, 0, "Closing the engine should cancel its ByteSource")
    }

    private func makeDualSubtitleMKV(line1: String, line2: String) throws -> URL {
        let ffmpeg = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpeg) else {
            throw XCTSkip("ffmpeg not available")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ff-embsub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let srt1 = dir.appendingPathComponent("s1.srt")
        let srt2 = dir.appendingPathComponent("s2.srt")
        let mkv = dir.appendingPathComponent("dual.mkv")
        try Data("1\n00:00:00,000 --> 00:00:04,000\n\(line1)\n".utf8).write(to: srt1)
        try Data("1\n00:00:00,000 --> 00:00:04,000\n\(line2)\n".utf8).write(to: srt2)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpeg)
        proc.standardInput = FileHandle.nullDevice
        proc.arguments = [
            "-y", "-nostdin", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=4",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=4",
            "-i", srt1.path, "-i", srt2.path,
            "-map", "0:v", "-map", "1:a", "-map", "2:s", "-map", "3:s",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-c:s", "subrip",
            "-metadata:s:s:0", "language=eng", "-metadata:s:s:1", "language=zho",
            "-t", "4",
            mkv.path
        ]
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            try? FileManager.default.removeItem(at: dir)
            throw XCTSkip("ffmpeg failed to synthesize dual-subtitle mkv")
        }
        return mkv
    }

    private func waitUntilSubtitleHistoryReady(engine: PlayerEngine) throws {
        let ready = expectation(description: "subtitle history cached")
        let deadline = Date().addingTimeInterval(5)
        DispatchQueue.global().async {
            while Date() < deadline {
                if let info = engine.info, info.subtitleStreams.count == 2,
                   let d = engine.demuxer,
                   d.cachedSubtitlePacketCount(for: info.subtitleStreams[0].index) > 0,
                   d.cachedSubtitlePacketCount(for: info.subtitleStreams[1].index) > 0 {
                    ready.fulfill()
                    return
                }
                usleep(20_000)
            }
        }
        wait(for: [ready], timeout: 6)
    }

    private func minBrightY(_ img: CGImage) -> Int? {
        guard let data = img.dataProvider?.data as Data? else { return nil }
        let w = img.width, h = img.height
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                if data[idx + 1] > 80 { return y }
            }
        }
        return nil
    }

    private func blackFrame(width: Int, height: Int) throws -> VideoFrame {
        let f = Frame()
        f.ptr.pointee.width = Int32(width); f.ptr.pointee.height = Int32(height)
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        for p in 0..<3 {
            let h = p == 0 ? height : height / 2
            let w = p == 0 ? width : width / 2
            let base = try XCTUnwrap(f.ptr.pointee.data_ptr(p))
            for y in 0..<h {
                base.advanced(by: y * Int(f.ptr.pointee.linesize_at(p))).initialize(repeating: p == 0 ? 0 : 128, count: w)
            }
        }
        var c = ColorInfo(); c.primaries = .bt709; c.matrix = .bt709; c.fullRange = true
        return VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c)
    }

    private func countBrightPixels(_ img: CGImage) -> Int {
        guard let data = img.dataProvider?.data as Data? else { return 0 }
        var count = 0
        for i in stride(from: 0, to: data.count - 3, by: 4) {
            if data[i + 1] > 80 { count += 1 }
        }
        return count
    }

    private func centroidY(_ img: CGImage) -> Double? {
        guard let data = img.dataProvider?.data as Data? else { return nil }
        let w = img.width, h = img.height
        var sumY = 0.0, count = 0.0
        for y in 0..<h {
            for x in 0..<w {
                let idx = (y * w + x) * 4
                if data[idx + 1] > 80 {
                    sumY += Double(y)
                    count += 1
                }
            }
        }
        return count > 0 ? sumY / count : nil
    }
}

private final class TrackingMemoryByteSource: ByteSource, @unchecked Sendable {
    private let data: Data
    private let lock = NSLock()
    private var _cancelCount = 0
    var cancelCount: Int { lock.lock(); defer { lock.unlock() }; return _cancelCount }
    var size: Int64? { Int64(data.count) }

    init(data: Data) { self.data = data }

    func read(at offset: Int64, count: Int) throws -> Data {
        lock.lock()
        let cancelled = _cancelCount > 0
        lock.unlock()
        if cancelled { throw FFError(code: ff_averror(ECANCELED), context: "cancelled") }
        guard offset >= 0, offset < Int64(data.count), count > 0 else { return Data() }
        let start = Int(offset)
        let end = min(data.count, start + count)
        return data.subdata(in: start..<end)
    }

    func cancel() {
        lock.lock()
        _cancelCount += 1
        lock.unlock()
    }
}
