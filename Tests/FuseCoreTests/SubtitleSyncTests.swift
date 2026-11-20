import Foundation
import XCTest
@testable import FuseCore

final class SubtitleSyncTests: XCTestCase {
    func testParsersReadTiming() {
        let srt = "1\n00:00:01,500 --> 00:00:03,000\nHi\n\n2\n00:01:02.250 --> 00:01:04.000 align:start\nThere\n"
        XCTAssertEqual(SubtitleFileParser.srt(srt).map(\.start), [1.5, 62.25])
        let ass = "[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:05.10,0:00:07.00,Default,,0,0,0,,Hello, world\n"
        let cues = SubtitleFileParser.ass(ass)
        XCTAssertEqual(cues.first?.start ?? 0, 5.1, accuracy: 0.001); XCTAssertEqual(cues.first?.text, "Hello, world")
    }

    func testAlignerRecoversSyntheticShift() {
        var speech = [Float](repeating: 0, count: 6000)
        let cues = stride(from: 2.0, to: 55, by: 4.3).map { SubtitleCue(start: $0, end: $0 + 2.1, text: "") }
        for c in cues { for i in Int((c.start + 1.7) / 0.01)..<Int((c.end + 1.7) / 0.01) where i < speech.count { speech[i] = 1 } }
        let r = SubtitleAligner.align(speech: speech, cues: cues)
        XCTAssertEqual(r?.delay ?? 0, 1.7, accuracy: 0.02)
    }

    /// Real dialogue: needs /tmp/subsync (extracted from a local sample); skipped elsewhere.
    func testAlignerOnRealDialogue() throws {
        guard let path = try? String(contentsOfFile: "/tmp/subsync/path.txt").trimmingCharacters(in: .whitespacesAndNewlines),
              FileManager.default.fileExists(atPath: "/tmp/subsync/eng_shift.srt") else { throw XCTSkip("no local fixture") }
        let speech = try SpeechActivity.extract(url: path)
        let original = try SubtitleFileParser.cues(fromFile: "/tmp/subsync/eng.srt")
        let shifted = try SubtitleFileParser.cues(fromFile: "/tmp/subsync/eng_shift.srt")
        let a = try XCTUnwrap(SubtitleAligner.align(speech: speech, cues: original))
        let b = try XCTUnwrap(SubtitleAligner.align(speech: speech, cues: shifted))
        print("original", a, "shifted", b)
        XCTAssertEqual(b.delay - a.delay, -3.5, accuracy: 0.25)
        XCTAssertGreaterThan(b.confidence, b.baseline)
    }
}
