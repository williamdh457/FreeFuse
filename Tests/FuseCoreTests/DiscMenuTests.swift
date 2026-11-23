import CFFmpeg
import CoreGraphics
import Foundation
import XCTest
@testable import FuseCore

final class DiscMenuTests: XCTestCase {
    func testDiscMenuOverlayCanvasAndOffscreenCompositing() throws {
        let overlay = DiscMenuOverlay()
        XCTAssertTrue(overlay.isEmpty)

        let w = 64
        let h = 64
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 16..<48 {
            for x in 16..<48 {
                let idx = (y * w + x) * 4
                rgba[idx] = 240
                rgba[idx + 1] = 170
                rgba[idx + 2] = 40
                rgba[idx + 3] = 255
            }
        }

        overlay.updateCanvas(width: w, height: h, rgba: Data(rgba))
        XCTAssertFalse(overlay.isEmpty)
        XCTAssertEqual(overlay.canvasSize.width, w)
        XCTAssertEqual(overlay.canvasSize.height, h)
        XCTAssertEqual(overlay.currentVersion, 1)

        let vf = try makeBlackFrame(width: 160, height: 120)
        let offscreen = OffscreenRenderer()
        let img = try offscreen.render(vf, size: CGSize(width: 160, height: 120)) { enc, cfg in
            overlay.encodeOverlay(
                encoder: enc,
                target: cfg,
                viewport: CGSize(width: 160, height: 120),
                videoRect: CGRect(x: 0, y: 0, width: 160, height: 120),
                time: 0
            )
        }
        XCTAssertGreaterThan(countLitPixels(img), 100)
        XCTAssertEqual(overlay.ringIndex, 1)

        // Subsequent updates advance through the 3-texture ring buffer (1 -> 2 -> 0 -> 1).
        overlay.updateCanvas(width: w, height: h, rgba: Data(rgba))
        _ = try offscreen.render(vf, size: CGSize(width: 160, height: 120)) { enc, cfg in
            overlay.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 160, height: 120), videoRect: CGRect(x: 0, y: 0, width: 160, height: 120), time: 0)
        }
        XCTAssertEqual(overlay.ringIndex, 2)

        overlay.updateCanvas(width: w, height: h, rgba: Data(rgba))
        _ = try offscreen.render(vf, size: CGSize(width: 160, height: 120)) { enc, cfg in
            overlay.encodeOverlay(encoder: enc, target: cfg, viewport: CGSize(width: 160, height: 120), videoRect: CGRect(x: 0, y: 0, width: 160, height: 120), time: 0)
        }
        XCTAssertEqual(overlay.ringIndex, 0)

        overlay.clear()
        XCTAssertTrue(overlay.isEmpty)

        let clearedImg = try offscreen.render(vf, size: CGSize(width: 160, height: 120)) { enc, cfg in
            overlay.encodeOverlay(
                encoder: enc,
                target: cfg,
                viewport: CGSize(width: 160, height: 120),
                videoRect: CGRect(x: 0, y: 0, width: 160, height: 120),
                time: 0
            )
        }
        XCTAssertEqual(countLitPixels(clearedImg), 0)
    }

    func testBlurayYCrCbPaletteToRGBA() {
        let white = BlurayMenuSource.ycrcbToPremultipliedRGBA(y: 235, cr: 128, cb: 128, alpha: 255, bt709: true)
        XCTAssertEqual(white.r, 255)
        XCTAssertEqual(white.g, 255)
        XCTAssertEqual(white.b, 255)
        XCTAssertEqual(white.a, 255)

        let black = BlurayMenuSource.ycrcbToPremultipliedRGBA(y: 16, cr: 128, cb: 128, alpha: 255, bt709: true)
        XCTAssertEqual(black.r, 0)
        XCTAssertEqual(black.g, 0)
        XCTAssertEqual(black.b, 0)
        XCTAssertEqual(black.a, 255)

        let red = BlurayMenuSource.ycrcbToPremultipliedRGBA(y: 63, cr: 240, cb: 102, alpha: 255, bt709: true)
        XCTAssertGreaterThan(red.r, 230)
        XCTAssertLessThan(red.g, 30)
        XCTAssertLessThan(red.b, 30)

        let transparent = BlurayMenuSource.ycrcbToPremultipliedRGBA(y: 235, cr: 128, cb: 128, alpha: 0, bt709: true)
        XCTAssertEqual(transparent.r, 0)
        XCTAssertEqual(transparent.g, 0)
        XCTAssertEqual(transparent.b, 0)
        XCTAssertEqual(transparent.a, 0)

        let halfWhite = BlurayMenuSource.ycrcbToPremultipliedRGBA(y: 235, cr: 128, cb: 128, alpha: 128, bt709: true)
        XCTAssertEqual(halfWhite.a, 128)
        XCTAssertTrue((126...130).contains(halfWhite.r))

        var entries = [(y: UInt8, cr: UInt8, cb: UInt8, alpha: UInt8)](repeating: (235, 128, 128, 255), count: 256)
        entries[0xff] = (235, 128, 128, 255)
        let paletteBytes = BlurayMenuSource.convertPalette(entries, bt709: true)
        XCTAssertEqual(paletteBytes.count, 256 * 4)
        // Entry 0xff must always be forced transparent.
        XCTAssertEqual(paletteBytes[0xff * 4 + 3], 0)
    }

    func testDVDNavPackParserThreeButtons() {
        var packet = [UInt8](repeating: 0, count: 1024)
        // MPEG-2 PS private_stream_2 header: 0x000001BF, PES length 0x03D4 (980), substream ID 0x00 (PCI).
        packet[0] = 0x00
        packet[1] = 0x00
        packet[2] = 0x01
        packet[3] = 0xBF
        packet[4] = 0x03
        packet[5] = 0xD4
        packet[6] = 0x00

        let pciStart = 7
        let hliStart = pciStart + 0x60
        // hli_ss = 0x0001 (active highlight)
        packet[hliStart] = 0x00
        packet[hliStart + 1] = 0x01
        // btn_ns = 3
        packet[hliStart + 17] = 0x03

        let btnitStart = pciStart + 0x8E

        func encodeButton(
            slot: Int,
            x1: Int,
            y1: Int,
            x2: Int,
            y2: Int,
            up: Int,
            down: Int,
            left: Int,
            right: Int,
            cmd: [UInt8]
        ) {
            let off = btnitStart + slot * 18
            packet[off] = UInt8((x1 >> 4) & 0x3F)
            packet[off + 1] = UInt8(((x1 & 0x0F) << 4) | ((x2 >> 8) & 0x03))
            packet[off + 2] = UInt8(x2 & 0xFF)
            packet[off + 3] = UInt8((y1 >> 4) & 0x3F)
            packet[off + 4] = UInt8(((y1 & 0x0F) << 4) | ((y2 >> 8) & 0x03))
            packet[off + 5] = UInt8(y2 & 0xFF)
            packet[off + 6] = UInt8(up & 0x3F)
            packet[off + 7] = UInt8(down & 0x3F)
            packet[off + 8] = UInt8(left & 0x3F)
            packet[off + 9] = UInt8(right & 0x3F)
            for i in 0..<8 {
                packet[off + 10 + i] = cmd[i]
            }
        }

        let cmd1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00] // JumpTT 1
        let cmd2: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00] // JumpTT 2
        let cmd3: [UInt8] = [0x20, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05] // LinkPGCN 5

        encodeButton(slot: 0, x1: 100, y1: 120, x2: 300, y2: 160, up: 3, down: 2, left: 0, right: 0, cmd: cmd1)
        encodeButton(slot: 1, x1: 100, y1: 180, x2: 300, y2: 220, up: 1, down: 3, left: 0, right: 0, cmd: cmd2)
        encodeButton(slot: 2, x1: 100, y1: 240, x2: 300, y2: 280, up: 2, down: 1, left: 0, right: 0, cmd: cmd3)

        let buttons = DVDNavPackParser.parse(packet: Data(packet))
        XCTAssertEqual(buttons.count, 3)

        XCTAssertEqual(buttons[0], DVDButton(index: 1, x1: 100, y1: 120, x2: 300, y2: 160, up: 3, down: 2, left: 0, right: 0, command: cmd1))
        XCTAssertEqual(buttons[1], DVDButton(index: 2, x1: 100, y1: 180, x2: 300, y2: 220, up: 1, down: 3, left: 0, right: 0, command: cmd2))
        XCTAssertEqual(buttons[2], DVDButton(index: 3, x1: 100, y1: 240, x2: 300, y2: 280, up: 2, down: 1, left: 0, right: 0, command: cmd3))
    }

    func testDVDVMInterpreterInstructions() {
        let vm = DVDVMInterpreter()

        // 1. SetGPRM: GPRM[1] = 42 (opType=3, direct=1, assign=1 -> 0x71; dst=1; imm=0x002A)
        let assignCmd: [UInt8] = [0x71, 0x00, 0x00, 0x01, 0x00, 0x2A, 0x00, 0x00]
        XCTAssertEqual(vm.execute(assignCmd), .none)
        XCTAssertEqual(vm.gprm(1), 42)

        // 2. SetGPRM: GPRM[1] += 8 (opType=3, direct=1, add=3 -> 0x73; dst=1; imm=0x0008)
        let addCmd: [UInt8] = [0x73, 0x00, 0x00, 0x01, 0x00, 0x08, 0x00, 0x00]
        XCTAssertEqual(vm.execute(addCmd), .none)
        XCTAssertEqual(vm.gprm(1), 50)

        // 3. Conditional JumpTT: if GPRM[1] == 99 -> JumpTT 2 (false -> .none)
        // opType=1, jump=1, eq=2 -> 0x32; cmp_imm(0x80) | JumpTT(0x02) -> 0x82; reg1=1; title=2; rhs=99(0x0063)
        let condJumpFalse: [UInt8] = [0x32, 0x82, 0x01, 0x00, 0x00, 0x02, 0x00, 0x63]
        XCTAssertEqual(vm.execute(condJumpFalse), .none)

        // 4. Conditional JumpTT: if GPRM[1] == 50 -> JumpTT 2 (true -> .jumpTitle(2))
        let condJumpTrue: [UInt8] = [0x32, 0x82, 0x01, 0x00, 0x00, 0x02, 0x00, 0x32]
        XCTAssertEqual(vm.execute(condJumpTrue), .jumpTitle(2))

        // 5. JumpVTS_TT: vts=2, title=3 (opType=1, jump=1 -> 0x30; subOp=3 -> 0x03)
        let jumpVTSCmd: [UInt8] = [0x30, 0x03, 0x00, 0x00, 0x02, 0x03, 0x00, 0x00]
        XCTAssertEqual(vm.execute(jumpVTSCmd), .jumpVTSTitle(vts: 2, title: 3))

        // 6. JumpSS: domain=2 (VMGM/VTSM), id=1 (opType=1, jump=1 -> 0x30; subOp=6 -> 0x06)
        let jumpSSCmd: [UInt8] = [0x30, 0x06, 0x00, 0x00, 0x00, 0x81, 0x00, 0x00]
        XCTAssertEqual(vm.execute(jumpSSCmd), .jumpMenu(domain: 2, id: 1))

        // 7. SetSTN: audio=2 (0x82), subtitle=5 (0x85) (opType=2, direct=1 -> 0x50; SetSTN=1 -> 0x01)
        let setSTNCmd: [UInt8] = [0x50, 0x01, 0x00, 0x82, 0x85, 0x00, 0x00, 0x00]
        XCTAssertEqual(vm.execute(setSTNCmd), .setStreams(audio: 2, subtitle: 5))
        XCTAssertEqual(vm.sprm(1), 2)
        XCTAssertEqual(vm.sprm(2), 5)

        // 8. LinkPGCN: PGCN=7 (opType=1, link=0 -> 0x20; LinkPGCN=4 -> 0x04; pgcn=7 in bytes 6..7)
        let linkPGCNCmd: [UInt8] = [0x20, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07]
        XCTAssertEqual(vm.execute(linkPGCNCmd), .linkPGCN(7))
    }

    func testDVDNavPackParserBoundsToPESLength() {
        var packet = [UInt8](repeating: 0, count: 512)
        packet[0] = 0x00
        packet[1] = 0x00
        packet[2] = 0x01
        packet[3] = 0xBF
        // PES length is too small to hold even 1 button (0x8E + 18 = 160), so button 1 must be rejected.
        packet[4] = 0x00
        packet[5] = 0x90 // 144 bytes (< 142 + 18)
        packet[6] = 0x00

        let pciStart = 7
        let hliStart = pciStart + 0x60
        packet[hliStart] = 0x00
        packet[hliStart + 1] = 0x01
        packet[hliStart + 17] = 0x01

        XCTAssertTrue(DVDNavPackParser.parse(packet: Data(packet)).isEmpty)
    }

    func testBlurayCallbackBoxWaitsForInFlightAndBlocksAfterClose() {
        let box = BlurayCallbackBox(owner: nil)
        let entered = DispatchSemaphore(value: 0)
        let releaseCallback = DispatchSemaphore(value: 0)
        let closeFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            box.perform { _ in
                entered.signal()
                releaseCallback.wait()
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)

        DispatchQueue.global().async {
            box.markClosedAndWait()
            closeFinished.signal()
        }
        // Close must wait while callback is in flight.
        XCTAssertEqual(closeFinished.wait(timeout: .now() + 0.05), .timedOut)

        releaseCallback.signal()
        XCTAssertEqual(closeFinished.wait(timeout: .now() + 2), .success)

        // Once closed, perform must not invoke body.
        var calledAfterClose = false
        box.perform { _ in calledAfterClose = true }
        XCTAssertFalse(calledAfterClose)
    }

    func testInteractiveStreamDoesNotLatchPermanentEOFInCachingInput() throws {
        final class MockInteractiveSource: ByteSource, DiscMenuController, @unchecked Sendable {
            let overlay = DiscMenuOverlay()
            var isInMenu: Bool { true }
            var hasInteractiveMenus: Bool { true }
            var menuStatusText: String { "Mock" }
            var onProgramChange: ((DiscNavigationAction) -> Void)?
            var size: Int64? { nil }
            private var reads = 0
            func read(at offset: Int64, count: Int) throws -> Data {
                reads += 1
                return reads == 1 ? Data() : Data([0x47, 0x40, 0x00, 0x10])
            }
            func cancel() {}
            func sendKey(_ key: DiscMenuKey) {}
            func mouseMoved(normalizedX: Double, normalizedY: Double) {}
            func mouseClicked(normalizedX: Double, normalizedY: Double) {}
            func openTopMenu() {}
            func openPopupMenu() {}
        }

        let src = MockInteractiveSource()
        XCTAssertTrue(src.isInteractiveStream)
        let ci = CachingInput(source: src, configuration: .init(mode: .memoryOnly, memoryMB: 1), chunkSize: 1024)
        defer { ci.close() }
        // Give prefetchLoop a moment to observe empty first read without latching eofOffset.
        usleep(50_000)
        XCTAssertNil(ci.lastError)
    }

    // MARK: - Helpers

    private func makeBlackFrame(width: Int, height: Int) throws -> VideoFrame {
        let f = Frame()
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        f.ptr.pointee.width = Int32(width)
        f.ptr.pointee.height = Int32(height)
        guard av_frame_get_buffer(f.ptr, 0) >= 0 else {
            throw FFError(code: -1, context: "av_frame_get_buffer")
        }
        for p in 0..<3 {
            let h = p == 0 ? height : height / 2
            let w = p == 0 ? width : width / 2
            let base = try XCTUnwrap(f.ptr.pointee.data_ptr(p))
            for y in 0..<h {
                base.advanced(by: y * Int(f.ptr.pointee.linesize_at(p))).initialize(repeating: p == 0 ? 0 : 128, count: w)
            }
        }
        var c = ColorInfo()
        c.primaries = .bt709
        c.matrix = .bt709
        c.fullRange = true
        return VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c)
    }

    private func countLitPixels(_ img: CGImage) -> Int {
        guard let data = img.dataProvider?.data as Data? else { return 0 }
        var count = 0
        for i in stride(from: 0, to: data.count - 3, by: 4) {
            // Look for bright pixels in R/G/B (note CGImage byteOrder32Little has BGRA or XRGB layout).
            if data[i] > 80 || data[i + 1] > 80 || data[i + 2] > 80 {
                count += 1
            }
        }
        return count
    }
}
