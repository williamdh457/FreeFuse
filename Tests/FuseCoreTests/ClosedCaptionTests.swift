import CFFmpeg
import XCTest
@testable import FuseCore

final class ClosedCaptionTests: XCTestCase {
    private func parity(_ byte: UInt8) -> UInt8 { byte.nonzeroBitCount.isMultiple(of: 2) ? byte | 128 : byte }

    private func analog(_ a: UInt8, _ b: UInt8, field: UInt8 = 0) -> Data {
        Data([0xFC | field, parity(a), parity(b)])
    }

    func test608ParityPopOnDuplicateEndAndClear() {
        var decoder = ClosedCaptionDecoder(selection: .cc1)
        XCTAssertEqual(decoder.push(analog(0x14, 0x20)).text, "")
        XCTAssertEqual(decoder.push(Data([0xFC, 0x48, 0x49])).text, "") // first byte has even parity
        XCTAssertEqual(decoder.push(analog(0x48, 0x49)).text, "")
        XCTAssertEqual(decoder.push(analog(0x14, 0x2F)).text, "HI")
        XCTAssertEqual(decoder.push(analog(0x14, 0x2F)).text, "HI") // duplicated control word
        XCTAssertEqual(decoder.push(analog(0x14, 0x2C)).text, "")
        var channel3 = ClosedCaptionDecoder(selection: .cc3)
        XCTAssertEqual(channel3.push(analog(0x14, 0x29)).text, "")
        XCTAssertEqual(channel3.push(analog(0x4F, 0x4B)).text, "")
        XCTAssertEqual(channel3.push(analog(0x15, 0x29, field: 1)).text, "")
        XCTAssertEqual(channel3.push(analog(0x4F, 0x4B, field: 1)).text, "OK")
    }

    private func packet(service: UInt8, sequence: UInt8, commands: [UInt8]) -> [Data] {
        var bytes = [(service << 5) | UInt8(commands.count)] + commands
        if bytes.count.isMultiple(of: 2) { bytes.append(0) }
        let header = (sequence << 6) | UInt8((bytes.count + 1) / 2)
        var triplets = [Data([0xFF, header, bytes[0]])]
        for offset in stride(from: 1, to: bytes.count, by: 2) {
            triplets.append(Data([0xFE, bytes[offset], bytes[offset + 1]]))
        }
        return triplets
    }

    func test708ServiceSelectionPacketAssemblyAndWindowControls() {
        var decoder = ClosedCaptionDecoder(selection: .service2)
        let defineAndText: [UInt8] = [0x98, 0x20, 10, 10, 1, 32, 0, 0x48, 0x49]
        for triplet in packet(service: 1, sequence: 0, commands: defineAndText) { XCTAssertEqual(decoder.push(triplet).text, "") }
        let selected = packet(service: 2, sequence: 1, commands: defineAndText)
        for triplet in selected.dropLast() { XCTAssertEqual(decoder.push(triplet).text, "") }
        XCTAssertEqual(decoder.push(selected.last!).text, "HI")
        for triplet in packet(service: 2, sequence: 2, commands: [0x8A, 1]) { _ = decoder.push(triplet) }
        XCTAssertEqual(decoder.push(Data()).text, "")
        for triplet in packet(service: 2, sequence: 3, commands: [0x89, 1]) { _ = decoder.push(triplet) }
        XCTAssertEqual(decoder.push(Data()).text, "HI")
        for triplet in packet(service: 2, sequence: 1, commands: [0x89, 1]) { _ = decoder.push(triplet) }
        XCTAssertEqual(decoder.push(Data()).text, "") // missing packet invalidates stale windows
    }

    func testSEICaptionExtractionAndSeekSerial() {
        let pair = analog(0x14, 0x29)
        let t35: [UInt8] = [0xB5, 0, 0x31, 0x47, 0x41, 0x39, 0x34, 3, 0x41, 0xFF] + pair + [0xFF]
        let avc = Data([6, 4, UInt8(t35.count)] + t35 + [0x80])
        let hevc = Data([78, 1, 4, UInt8(t35.count)] + t35 + [0x80])
        XCTAssertEqual(CaptionUserData.triplets(in: [avc], hevc: false), pair)
        XCTAssertEqual(CaptionUserData.triplets(in: [hevc], hevc: true), pair)
        XCTAssertNil(CaptionUserData.triplets(in: [Data(avc.dropLast(3))], hevc: false))
        let timeline = ClosedCaptionTimeline(selection: .cc1)
        timeline.add(pair, time: 0, serial: 0)
        timeline.add(analog(0x48, 0x49), time: 1, serial: 0)
        XCTAssertEqual(timeline.presentation(at: 1.1).text, "HI")
        XCTAssertEqual(timeline.presentation(at: 0.9).text, "")
        timeline.reset(minimumSerial: 1)
        timeline.add(pair, time: 0, serial: 0)
        timeline.add(analog(0x4E, 0x4F), time: 1, serial: 0)
        XCTAssertEqual(timeline.presentation(at: 1.1).text, "")
        timeline.add(pair, time: 0, serial: 1)
        timeline.add(analog(0x4F, 0x4B), time: 1, serial: 1)
        XCTAssertEqual(timeline.presentation(at: 1.1).text, "OK")
    }

    func test708AnchoredWindowsAndPerCellPensReachASSEvents() throws {
        var decoder = ClosedCaptionDecoder(selection: .service1)
        let commands: [UInt8] = [
            0x98, 0x3A, 0xB2, 50, 0x41, 11, 0x11, // relative center anchor, 2 rows, 12 columns, priority 2
            0x97, 0x83, 0xC3, 0x0C, 0, // translucent blue window, uniform blue border
            0x90, 0x0A, 0xDB, // large superscript, italic underlined mono sans, uniform edge
            0x91, 0x30, 0xC0, 0x0C, // red text, transparent cell, green edge
            0x92, 1, 2, 0x41,
            0x91, 0x03, 0x8C, 0, 0x42 // blue text in a translucent green cell
        ]
        let first = decoder.push(packet(service: 1, sequence: 0, commands: commands).reduce(into: Data(), { $0.append($1) }))
        guard case .digital(let windows) = first else { return XCTFail("expected styled window") }
        let window = try XCTUnwrap(windows.first)
        XCTAssertEqual(first.text, "AB")
        XCTAssertTrue(window.relative)
        XCTAssertEqual(window.anchorPoint, 4)
        XCTAssertNil(window.rows[1][1])
        XCTAssertEqual(window.rows[1][2]?.pen.foreground.packed, 0x30)
        XCTAssertEqual(window.rows[1][3]?.pen.foreground.packed, 0x03)
        let firstWindowEvents = CaptionASS.events(for: first, widescreen: true)
        XCTAssertEqual(firstWindowEvents.count, 4)
        XCTAssertTrue(firstWindowEvents[0].contains("\\pos(748,487)"))
        XCTAssertTrue(firstWindowEvents[0].contains("\\1c&HFF0000&\\1a&H80&"))
        XCTAssertTrue(firstWindowEvents[1].contains("\\i1\\u1\\1c&H0000FF&"))
        XCTAssertTrue(firstWindowEvents[1].contains("\\3c&H00FF00&"))
        XCTAssertTrue(firstWindowEvents[2].contains("\\1c&H00FF00&\\1a&H80&"))

        let second = decoder.push(packet(service: 1, sequence: 1, commands: [
            0x99, 0x38, 74, 209, 0x80, 4, 0x16, 0x43 // bottom-right anchor, priority 0, transparent preset
        ]).reduce(into: Data(), { $0.append($1) }))
        let layers = CaptionASS.events(for: second, widescreen: true)
        XCTAssertEqual(layers.count, 5)
        XCTAssertTrue(layers.last?.hasPrefix("4,188,Caption708,") == true)
        XCTAssertTrue(layers.last?.hasSuffix("}C") == true)
        XCTAssertNotEqual(CaptionASS.events(for: second, widescreen: false), layers)
    }

    func test708WordWrapKeepsPenAndVerticalPresetRetainsColumns() throws {
        var decoder = ClosedCaptionDecoder(selection: .service1)
        let result = decoder.push(packet(service: 1, sequence: 0, commands: [
            0x98, 0x38, 0, 0, 1, 4, 0x29, // locked two rows × five columns, word wrap, left align
            0x41, 0x42, 0x20, 0x90, 5, 0x80, 0x43, 0x44, 0x45, // AB, CD in italics, E wraps the word
            0x99, 0x38, 30, 30, 1, 2, 0x39, // preset 7 prints down and scrolls left
            0x31, 0x32, 0x0D, 0x33
        ]).reduce(into: Data(), { $0.append($1) }))
        guard case .digital(let windows) = result else { return XCTFail("expected two windows") }
        XCTAssertEqual(windows.count, 2)
        XCTAssertEqual(windows[0].text, "AB\nCDE")
        XCTAssertTrue(try XCTUnwrap(windows[0].rows[1][0]).pen.italic)
        XCTAssertEqual(windows[1].rows[0][0]?.glyph, "1")
        XCTAssertEqual(windows[1].rows[1][0]?.glyph, "2")
        XCTAssertEqual(windows[1].rows[0][1]?.glyph, "3")
        let third = CaptionASS.events(for: result, widescreen: true).filter { $0.hasSuffix("}3") }
        XCTAssertEqual(third.count, 1)
    }

    func test708StyleOnlyChangesAreTimedAndOldSeekStateIsRejected() {
        let timeline = ClosedCaptionTimeline(selection: .service1)
        func feed(_ commands: [UInt8], sequence: UInt8, time: Double, serial: Int = 0) {
            let bytes = packet(service: 1, sequence: sequence, commands: commands).reduce(into: Data(), { $0.append($1) })
            timeline.add(bytes, time: time, serial: serial)
        }
        feed([0x98, 0x38, 12, 100, 0, 10, 0, 0x48, 0x49], sequence: 0, time: 1)
        let before = timeline.presentation(at: 1)
        feed([0x97, 0x8C, 0, 0x0E, 0], sequence: 1, time: 2)
        let after = timeline.presentation(at: 2)
        XCTAssertEqual(before.text, "HI")
        XCTAssertEqual(after.text, "HI")
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(timeline.presentation(at: 1.9), before)
        XCTAssertNotEqual(CaptionASS.events(for: before, widescreen: true), CaptionASS.events(for: after, widescreen: true))
        feed([0x98, 0x38, 12, 100, 0, 10, 0], sequence: 2, time: 3)
        XCTAssertEqual(timeline.presentation(at: 3), after) // repeated DF keeps custom window styles
        timeline.reset(minimumSerial: 1)
        feed([0x98, 0x38, 12, 100, 0, 10, 0, 0x48, 0x49], sequence: 0, time: 1)
        XCTAssertEqual(timeline.presentation(at: 2), .empty)
        feed([0x98, 0x38, 12, 100, 0, 10, 0, 0x4F, 0x4B], sequence: 0, time: 1, serial: 1)
        XCTAssertEqual(timeline.presentation(at: 2).text, "OK")
    }

    func test708DelayQueueCancelAndReset() {
        let timeline = ClosedCaptionTimeline(selection: .service1)
        func pkt(_ commands: [UInt8], seq: UInt8) -> Data {
            packet(service: 1, sequence: seq, commands: commands).reduce(into: Data(), { $0.append($1) })
        }
        // "A", then DLY 1.0s (10 tenths), clear window 0, "B"
        timeline.add(pkt([0x98, 0x20, 10, 10, 1, 10, 0, 0x41, 0x8D, 10, 0x88, 1, 0x42], seq: 0), time: 1.0, serial: 0)
        XCTAssertEqual(timeline.presentation(at: 1.0).text, "A")
        XCTAssertEqual(timeline.presentation(at: 1.8).text, "A")
        // After delay expires at t=2.0, presentation advances without requiring another packet.
        XCTAssertEqual(timeline.presentation(at: 2.1).text, "B")

        // DLC cancels an active delay immediately
        timeline.add(pkt([0x88, 1, 0x43, 0x8D, 20, 0x88, 1, 0x44], seq: 1), time: 3.0, serial: 0)
        XCTAssertEqual(timeline.presentation(at: 3.0).text, "C")
        XCTAssertEqual(timeline.presentation(at: 4.0).text, "C")
        timeline.add(pkt([0x8E], seq: 2), time: 4.2, serial: 0)
        XCTAssertEqual(timeline.presentation(at: 4.3).text, "D")

        // Seek/reset clears pending delay queue
        timeline.add(pkt([0x8D, 20, 0x88, 1, 0x45], seq: 3), time: 5.0, serial: 0)
        timeline.reset(minimumSerial: 1)
        XCTAssertEqual(timeline.presentation(at: 10.0), .empty)
    }

    func test708FlashColorBlinksInASSEvents() {
        var decoder = ClosedCaptionDecoder(selection: .service1)
        // 0x91 foreground=0x7F (flash white: opacity=1, rgb=3,3,3), background=0x40 (flash black), edge=0
        let cmds: [UInt8] = [0x98, 0x20, 10, 10, 1, 10, 0, 0x91, 0x7F, 0x40, 0x00, 0x48, 0x49]
        let bytes = packet(service: 1, sequence: 0, commands: cmds).reduce(into: Data(), { $0.append($1) })
        let presentation = decoder.push(bytes, at: 0)
        XCTAssertTrue(presentation.hasFlashing)
        let onEvents = CaptionASS.events(for: presentation, widescreen: true, flashVisible: true)
        let offEvents = CaptionASS.events(for: presentation, widescreen: true, flashVisible: false)
        XCTAssertNotEqual(onEvents, offEvents)
        XCTAssertTrue(onEvents.contains { $0.contains("\\1a&H00&") })
        XCTAssertTrue(offEvents.contains { $0.contains("\\1a&HFF&") })
    }

    func test708P16DoubleByteUnicodeAndSeekPreroll() {
        var decoder = ClosedCaptionDecoder(selection: .service1)
        // Window + P16 '中' (0x4E2D), '文' (0x6587), surrogate pair 😀 (0xD83D 0xDE00)
        let cmds: [UInt8] = [
            0x98, 0x20, 10, 10, 1, 16, 0,
            0x18, 0x4E, 0x2D,
            0x18, 0x65, 0x87,
            0x18, 0xD8, 0x3D,
            0x18, 0xDE, 0x00,
        ]
        let bytes = packet(service: 1, sequence: 0, commands: cmds).reduce(into: Data(), { $0.append($1) })
        XCTAssertEqual(decoder.push(bytes, at: 0).text, "中文😀")

        // Seek preroll recovery restores window defined before landing keyframe.
        let timeline = ClosedCaptionTimeline(selection: .service1)
        timeline.reset(minimumSerial: 2)
        let p0 = packet(service: 1, sequence: 0, commands: [0x98, 0x20, 10, 10, 1, 10, 0, 0x50, 0x52]).reduce(into: Data(), { $0.append($1) })
        let p1 = packet(service: 1, sequence: 1, commands: [0x45]).reduce(into: Data(), { $0.append($1) })
        // Intentionally supply preroll unsorted (B-frame decode order) -> must be sorted and recovered.
        timeline.addPreroll([(time: 8.2, data: p1), (time: 8.0, data: p0)], serial: 2)
        XCTAssertEqual(timeline.presentation(at: 8.5).text, "PRE")
    }

    func testHEVCHVCCLengthSizeAndSeekPrerollExtraction() throws {
        // hvcC byte 4 is general_compatibility_flags (0x00 -> would wrongly yield 1 if read as avcC),
        // while byte 21 bits [1:0] hold lengthSizeMinusOne (0x01 -> 2 bytes, 0x03 -> 4 bytes).
        var hvcc = Data(repeating: 0, count: 23)
        hvcc[0] = 1
        hvcc[4] = 0x00
        hvcc[21] = 0xFC | 0x01 // lengthSizeMinusOne = 1 -> 2-byte NAL lengths
        let parsed2 = CompressedVideoFormat.nalUnitLengthSize(codec: AV_CODEC_ID_HEVC, configuration: hvcc)
        XCTAssertFalse(parsed2.isAnnexB)
        XCTAssertEqual(parsed2.lengthSize, 2)

        // Build a 2-byte length-prefixed HEVC packet containing a CEA-708 T.35 SEI unit (NAL type 39 = 78 >> 1)
        let ccPair = analog(0x14, 0x29)
        let t35: [UInt8] = [0xB5, 0, 0x31, 0x47, 0x41, 0x39, 0x34, 3, 0x41, 0xFF] + ccPair + [0xFF]
        let seiNAL = Data([78, 1, 4, UInt8(t35.count)] + t35 + [0x80])
        var len2Packet = Data([UInt8(seiNAL.count >> 8), UInt8(seiNAL.count & 0xFF)])
        len2Packet.append(seiNAL)
        let units = try VideoBitstream.nalUnits(len2Packet, lengthSize: parsed2.lengthSize, annexB: parsed2.isAnnexB)
        XCTAssertEqual(CaptionUserData.triplets(in: units, hevc: true), ccPair)
    }
}
