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
