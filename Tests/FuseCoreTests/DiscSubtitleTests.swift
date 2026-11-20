import Foundation
import XCTest
@testable import FuseCore

final class DiscSubtitleTests: XCTestCase {
    func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-disc-sub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }; return url
    }
    func ifo(duration: UInt8 = 2, angle: Bool = false) -> Data {
        var bytes = [UInt8](repeating: 0, count: 4096)
        func put(_ offset: Int, _ value: Int, _ width: Int) { for n in 0..<width { bytes[offset + n] = UInt8(truncatingIfNeeded: value >> ((width - n - 1) * 8)) } }
        bytes.replaceSubrange(0..<12, with: Array("DVDVIDEO-VTS".utf8))
        put(0xCC, 1, 4); put(2048, 1, 2); put(2052, 2047, 4); put(2060, 16, 4)
        let pgc = 2064
        bytes[pgc + 2] = 2; bytes[pgc + 3] = 2
        put(pgc + 230, 236, 2); put(pgc + 232, 238, 2)
        bytes[pgc + 236] = 1; bytes[pgc + 237] = 2
        for c in 0..<2 {
            let cell = pgc + 238 + c * 24
            bytes[cell] = angle ? 0x50 : 0; bytes[cell + 6] = c == 0 ? duration : 3
            put(cell + 8, c == 0 ? 1 : 3, 4); put(cell + 20, c == 0 ? 1 : 4, 4)
        }
        return Data(bytes)
    }
    func testDVDSequentialProgramChainReadsCellsAndChaptersAcrossVOBs() throws {
        let directory = try temporaryDirectory()
        let first = directory.appendingPathComponent("VTS_01_1.VOB"), second = directory.appendingPathComponent("VTS_01_2.VOB")
        try Data((0..<3).flatMap { [UInt8](repeating: UInt8($0), count: 2048) }).write(to: first)
        try Data((3..<5).flatMap { [UInt8](repeating: UInt8($0), count: 2048) }).write(to: second)
        try ifo().write(to: directory.appendingPathComponent("VTS_01_0.IFO"))
        let source = try DVDSource(paths: [first.path, second.path])
        XCTAssertEqual(source.size, 6144); XCTAssertEqual(source.chapters.map(\.start), [0, 2]); XCTAssertEqual(source.chapters.last?.end, 5)
        XCTAssertEqual(try source.read(at: 2040, count: 20), Data([UInt8](repeating: 1, count: 8) + [UInt8](repeating: 3, count: 12)))
        XCTAssertEqual(try source.read(at: 6140, count: 20), Data(repeating: 4, count: 4))
        XCTAssertTrue(try source.read(at: 6144, count: 20).isEmpty)
        XCTAssertThrowsError(try source.read(at: -1, count: 1))
        XCTAssertThrowsError(try DVDSource(paths: [first.path, second.path], programChain: 20))
        source.cancel(); XCTAssertThrowsError(try source.read(at: 0, count: 1))
    }
    func testIFOBoundsAndUnsupportedAnglesFailExplicitly() throws {
        XCTAssertThrowsError(try DVDProgramChain.parse(Data()))
        XCTAssertThrowsError(try DVDProgramChain.parse(ifo(angle: true)))
        var bytes = ifo(); bytes[0xCC] = 0xff
        XCTAssertThrowsError(try DVDProgramChain.parse(bytes))
        let directory = try temporaryDirectory(), vob = directory.appendingPathComponent("VTS_01_1.VOB")
        try Data(repeating: 0, count: 2048).write(to: vob)
        try ifo().write(to: directory.appendingPathComponent("VTS_01_0.IFO"))
        XCTAssertThrowsError(try DVDSource(paths: [vob.path]))
    }
    func testDiscDiscoveryUsesCaseInsensitiveNamesAndExcludesMenusAndBrokenSets() throws {
        let root = try temporaryDirectory(), directory = root.appendingPathComponent("video_ts")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        for name in ["vts_01_0.vob", "vts_01_1.vob", "VTS_02_2.VOB", "VTS_invalid_1.VOB"] {
            try Data(repeating: 0, count: name.contains("_0") ? 100_000 : 2048).write(to: directory.appendingPathComponent(name))
        }
        guard case .dvd(let files)? = DiscDetector.detect(root.path) else { return XCTFail("DVD folder not detected") }
        XCTAssertEqual(files.map { URL(fileURLWithPath: $0).lastPathComponent }, ["vts_01_1.vob"])
    }
    func testGeneratedUDFDVDImageIsReadOnlyDemuxesAndDetaches() throws {
        let root = try temporaryDirectory()
        let content = root.appendingPathComponent("content"), video = content.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: video, withIntermediateDirectories: true)
        let vob = video.appendingPathComponent("VTS_01_1.VOB")
        let ffmpeg = Process(); ffmpeg.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        ffmpeg.arguments = ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=160x96:rate=25", "-t", "1", "-c:v", "mpeg2video", "-an", "-f", "vob", vob.path]
        ffmpeg.standardOutput = FileHandle.nullDevice; ffmpeg.standardError = FileHandle.nullDevice
        try ffmpeg.run(); ffmpeg.waitUntilExit(); XCTAssertEqual(ffmpeg.terminationStatus, 0)
        let image = root.appendingPathComponent("fixture.iso")
        let created = try DiscImageCommand.run(["makehybrid", "-udf", "-udf-volume-name", "FreeFuseFixture", "-o", image.path, content.path])
        XCTAssertEqual(created.status, 0)
        func mounts() throws -> [String] {
            let info = try DiscImageCommand.run(["info", "-plist"])
            let plist = try XCTUnwrap(try PropertyListSerialization.propertyList(from: info.output, format: nil) as? [String: Any])
            return (plist["images"] as? [[String: Any]] ?? []).filter {
                ($0["image-path"] as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath() == image.resolvingSymlinksInPath() } == true
            }.flatMap { ($0["system-entities"] as? [[String: Any]] ?? []).compactMap { $0["mount-point"] as? String } }
        }
        let source = try DiscImageSource(path: image.path)
        XCTAssertEqual(try source.read(at: 0, count: 64), try Data(contentsOf: vob).prefix(64))
        let mount = try XCTUnwrap(try mounts().first)
        XCTAssertThrowsError(try Data([1]).write(to: URL(fileURLWithPath: mount).appendingPathComponent("must-not-write")))
        source.cancel()
        XCTAssertThrowsError(try source.read(at: 0, count: 1))
        XCTAssertTrue(try mounts().isEmpty)
        var demuxer: Demuxer? = try Demuxer(url: image.path)
        XCTAssertEqual(demuxer?.info.videoStreams.first?.codec, "mpeg2video")
        XCTAssertTrue(demuxer?.input?.source is DiscImageSource)
        demuxer?.stop(); demuxer = nil
        XCTAssertTrue(try mounts().isEmpty)
        let cancellation = CancellationToken(); cancellation.cancel()
        XCTAssertThrowsError(try DiscImageSource(path: image.path, cancellation: cancellation))
        XCTAssertTrue(try mounts().isEmpty)
    }
    func rect(_ byte: UInt8 = 255) -> BitmapSubtitle.Rect { .init(x: 1, y: 2, w: 1, h: 1, rgba: Data([byte, byte, byte, 255])) }
    func testBitmapDisplaySetsHandleClearReplacementOrderingAndBackwardSeek() throws {
        var store = BitmapCueStore()
        try store.insert(start: 1, duration: 0, rects: [rect()], width: 1920, height: 1080)
        try store.insert(start: 3, duration: 1, rects: [rect(1)], width: 1920, height: 1080)
        try store.insert(start: 2, duration: 0, rects: [], width: 1920, height: 1080)
        XCTAssertNotNil(store.at(1.9)); XCTAssertNil(store.at(2)); XCTAssertEqual(store.at(3.5)?.rects[0].rgba.first, 1)
        try store.insert(start: 1.8, duration: 0, rects: [rect(3)], width: 1920, height: 1080)
        XCTAssertNil(store.at(2.5), "Out-of-order display sets must not cross a clear barrier")
        let originalID = store.at(3.5)?.id
        try store.insert(start: 3, duration: 1, rects: [rect(2)], width: 1920, height: 1080)
        XCTAssertNotEqual(store.at(3.5)?.id, originalID); XCTAssertEqual(store.at(3.5)?.rects[0].rgba.first, 2)
        for n in 5...505 { try store.insert(start: Double(n), duration: 1, rects: [rect()], width: 1920, height: 1080) }
        XCTAssertNotNil(store.at(1.5), "External cues must survive more than 400 events and backward seeks")
        store.clear(); XCTAssertNil(store.at(3.5))
    }
    func testBitmapCompressionAndBoundedFailure() throws {
        let rgba = Data(repeating: 128, count: 1024 * 4)
        let rectangle = BitmapSubtitle.Rect(x: 0, y: 0, w: 1024, h: 1, rgba: rgba)
        XCTAssertEqual(rectangle.rgba, rgba)
        var store = BitmapCueStore(); store.byteLimit = 3
        XCTAssertThrowsError(try store.insert(start: 0, duration: 1, rects: [rect()], width: 1, height: 1))
    }
    func testSidecarsRespectBasenameBoundaryAndPreferVobSubIndex() throws {
        let directory = try temporaryDirectory()
        for name in ["Movie.mp4", "Movie.en.srt", "Movie2.en.srt", "Movie.fr.idx", "Movie.fr.sub", "Movie.zh.forced.ass"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let files = SubtitleTrack.sidecars(for: directory.appendingPathComponent("Movie.mp4").path)
        XCTAssertEqual(files.count, 3); XCTAssertFalse(files.contains { $0.path.hasSuffix(".sub") })
        XCTAssertTrue(files.contains { $0.language == "zh" && $0.forced })
    }
    func pgsFixture() -> Data {
        var output = Data()
        func append(_ value: Int, width: Int, to bytes: inout Data) { for n in (0..<width).reversed() { bytes.append(UInt8(truncatingIfNeeded: value >> (n * 8))) } }
        func segment(_ type: UInt8, pts: Int, bytes: [UInt8]) {
            output.append(contentsOf: [0x50, 0x47]); append(pts, width: 4, to: &output); append(pts, width: 4, to: &output)
            output.append(type); append(bytes.count, width: 2, to: &output); output.append(contentsOf: bytes)
        }
        // Original generated 2x2 white PGS cue at t=1, followed by a display-clear at t=2.
        segment(0x16, pts: 90000, bytes: [0x07,0x80,0x04,0x38,0x10,0,0,0x80,0,0,1, 0,0,0,0,0,1,0,2])
        segment(0x17, pts: 90000, bytes: [1,0,0,1,0,2,0,2,0,2])
        segment(0x14, pts: 90000, bytes: [0,0, 0,16,128,128,0, 1,235,128,128,255])
        segment(0x15, pts: 90000, bytes: [0,0,0,0xc0,0,0,12,0,2,0,2,1,1,0,0,1,1,0,0])
        segment(0x80, pts: 90000, bytes: [])
        segment(0x16, pts: 180000, bytes: [0x07,0x80,0x04,0x38,0x10,0,1,0,0,0,0])
        segment(0x80, pts: 180000, bytes: [])
        return output
    }
    func testGeneratedPGSDecodeAndClearThroughFFmpeg() throws {
        let file = try temporaryDirectory().appendingPathComponent("generated.sup")
        try pgsFixture().write(to: file)
        let track = try SubtitleTrack(externalURL: file.path)
        XCTAssertTrue(track.isBitmap); XCTAssertNil(track.failure)
        XCTAssertNil(track.bitmap(at: 0.5))
        let cue = try XCTUnwrap(track.bitmap(at: 1.5))
        XCTAssertEqual(cue.canvasW, 1920); XCTAssertEqual(cue.rects.first?.w, 2)
        XCTAssertEqual(cue.rects.first?.rgba.count, 16)
        XCTAssertNil(track.bitmap(at: 2.1))
    }
    func testASSComplexScriptAndFlush() {
        let engine = AssEngine()
        engine.loadHeader(Data(), nativeASS: false); engine.addChunk(Data(), startMs: 0, durationMs: 1)
        engine.loadScript(Data("""
        [Script Info]
        ScriptType: v4.00+
        PlayResX: 640
        PlayResY: 360
        [V4+ Styles]
        Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
        Style: Default,Arial,36,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,1,2,10,10,10,1
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:03.00,Default,,0,0,0,,{\\pos(320,180)\\bord3\\fad(100,100)}Hello {\\c&H00FFFF&}world
        """.appending("\n").utf8))
        engine.render(ms: 1500, frameWidth: 640, frameHeight: 360, storageWidth: 640, storageHeight: 360) { images, _ in XCTAssertFalse(images.isEmpty) }
        engine.flushEvents()
        engine.render(ms: 1500, frameWidth: 640, frameHeight: 360, storageWidth: 1280, storageHeight: 720) { images, _ in XCTAssertTrue(images.isEmpty) }
    }
}
