import CFFmpeg
import CoreGraphics
import Foundation
import Metal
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

    func testDiscMenuOverlayGPUSynchronizedRingAndTransform() throws {
        let overlay = DiscMenuOverlay()
        let w = 32, h = 32
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            rgba[i] = 200; rgba[i + 1] = 100; rgba[i + 2] = 50; rgba[i + 3] = 255
        }

        let ctx = MetalContext.shared
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 64, height: 64, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        let targetTex = try XCTUnwrap(ctx.device.makeTexture(descriptor: td))
        let cfg = OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false)

        // Rapidly submit 6 GPU command buffers across the 3-slot texture ring and verify completion tracking.
        for step in 0..<6 {
            rgba[0] = UInt8((step * 40) & 0xFF)
            overlay.updateCanvas(width: w, height: h, rgba: Data(rgba))
            let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = targetTex
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].storeAction = .store
            let enc = try XCTUnwrap(cb.makeRenderCommandEncoder(descriptor: rp))
            let transform = DiscOverlayTransform(rotation: (step % 4) * 90, flipH: step % 2 == 1, flipV: false)
            overlay.encodeOverlay(
                encoder: enc,
                commandBuffer: cb,
                target: cfg,
                viewport: CGSize(width: 64, height: 64),
                videoRect: CGRect(x: 0, y: 0, width: 64, height: 64),
                time: Double(step),
                transform: transform
            )
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
        }
        XCTAssertEqual(overlay.gpuInFlightCount, 0)

        // Verify coordinate mapping matches videoVertex UV transform for rotation & flip.
        let t90 = DiscOverlayTransform(rotation: 90, flipH: false, flipV: false)
        let p90 = t90.mapNormalizedPoint(x: 0.2, y: 0.8)
        XCTAssertEqual(p90.x, 0.8, accuracy: 1e-6)
        XCTAssertEqual(p90.y, 0.8, accuracy: 1e-6)

        let t180 = DiscOverlayTransform(rotation: 180, flipH: false, flipV: false)
        let p180 = t180.mapNormalizedPoint(x: 0.25, y: 0.1)
        XCTAssertEqual(p180.x, 0.75, accuracy: 1e-6)
        XCTAssertEqual(p180.y, 0.9, accuracy: 1e-6)

        let t270FlipH = DiscOverlayTransform(rotation: 270, flipH: true, flipV: false)
        let p270 = t270FlipH.mapNormalizedPoint(x: 0.2, y: 0.3)
        // flipH: sx = 0.8, sy = 0.3 -> rot 270: (1 - sy, sx) = (0.7, 0.8)
        XCTAssertEqual(p270.x, 0.7, accuracy: 1e-6)
        XCTAssertEqual(p270.y, 0.8, accuracy: 1e-6)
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
        let cmd1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00] // JumpTT 1
        let cmd2: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00] // JumpTT 2
        let cmd3: [UInt8] = [0x20, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x05] // LinkPGCN 5

        let packet = buildPCIPacket(
            vobuStartPTM: 90_000,
            vobuEndPTM: 180_000,
            hliStartPTM: 90_000,
            hliEndPTM: 180_000,
            forcedSelected: 0,
            buttons: [
                DVDButton(index: 1, x1: 100, y1: 120, x2: 300, y2: 160, up: 3, down: 2, left: 0, right: 0, command: cmd1),
                DVDButton(index: 2, x1: 100, y1: 180, x2: 300, y2: 220, up: 1, down: 3, left: 0, right: 0, command: cmd2),
                DVDButton(index: 3, x1: 100, y1: 240, x2: 300, y2: 280, up: 2, down: 1, left: 0, right: 0, command: cmd3)
            ]
        )

        let buttons = DVDNavPackParser.parse(packet: packet)
        XCTAssertEqual(buttons.count, 3)

        XCTAssertEqual(buttons[0], DVDButton(index: 1, x1: 100, y1: 120, x2: 300, y2: 160, up: 3, down: 2, left: 0, right: 0, command: cmd1))
        XCTAssertEqual(buttons[1], DVDButton(index: 2, x1: 100, y1: 180, x2: 300, y2: 220, up: 1, down: 3, left: 0, right: 0, command: cmd2))
        XCTAssertEqual(buttons[2], DVDButton(index: 3, x1: 100, y1: 240, x2: 300, y2: 280, up: 2, down: 1, left: 0, right: 0, command: cmd3))
    }

    /// Tests standard `libdvdnav decoder.c` machine code for all 7 comparison operators (`cmp = (cmd[1] >> 4) & 0x07`),
    /// SetGPRM, SetSystem (SetSTN / SetHL_BTN), Link, Jump, Call, Goto, and Break instructions.
    func testDVDVMInterpreterInstructions() {
        let vm = DVDVMInterpreter()

        // 1. SetGPRM: GPRM[1] = 42 (opType=3, direct=1, mov=1 -> 0x71; dst=1; imm=0x002A)
        XCTAssertEqual(vm.execute([0x71, 0x00, 0x00, 0x01, 0x00, 0x2A, 0x00, 0x00]), .none)
        XCTAssertEqual(vm.gprm(1), 42)

        // 2. SetGPRM: GPRM[1] += 8 (0x73 -> add) => 50
        XCTAssertEqual(vm.execute([0x73, 0x00, 0x00, 0x01, 0x00, 0x08, 0x00, 0x00]), .none)
        XCTAssertEqual(vm.gprm(1), 50)

        // 3. SetGPRM: GPRM[2] = 50, GPRM[3] = 99
        XCTAssertEqual(vm.execute([0x71, 0x00, 0x00, 0x02, 0x00, 0x32, 0x00, 0x00]), .none)
        XCTAssertEqual(vm.execute([0x71, 0x00, 0x00, 0x03, 0x00, 0x63, 0x00, 0x00]), .none)

        // 4. Conditional JumpTT (libdvdnav eval_if_version_2: cmd[0]=0x30, cmd[1]=(cmp<<4)|2, TT=cmd[5], r1=cmd[6], r2=cmd[7]):
        //    - cmp=2 (==): GPRM[1] == GPRM[3] (50 == 99) -> false
        XCTAssertEqual(vm.execute([0x30, 0x22, 0x00, 0x00, 0x00, 0x02, 0x01, 0x03]), .none)
        //    - cmp=2 (==): GPRM[1] == GPRM[2] (50 == 50) -> true -> JumpTT 2
        XCTAssertEqual(vm.execute([0x30, 0x22, 0x00, 0x00, 0x00, 0x02, 0x01, 0x02]), .jumpTitle(2))
        //    - cmp=3 (!=): GPRM[1] != GPRM[3] (50 != 99) -> true -> JumpTT 4
        XCTAssertEqual(vm.execute([0x30, 0x32, 0x00, 0x00, 0x00, 0x04, 0x01, 0x03]), .jumpTitle(4))
        //    - cmp=4 (>=): GPRM[1] >= GPRM[2] (50 >= 50) -> true; GPRM[1] >= GPRM[3] -> false
        XCTAssertEqual(vm.execute([0x30, 0x42, 0x00, 0x00, 0x00, 0x05, 0x01, 0x02]), .jumpTitle(5))
        XCTAssertEqual(vm.execute([0x30, 0x42, 0x00, 0x00, 0x00, 0x05, 0x01, 0x03]), .none)
        //    - cmp=5 (>): GPRM[3] > GPRM[1] (99 > 50) -> true; GPRM[1] > GPRM[2] (50 > 50) -> false
        XCTAssertEqual(vm.execute([0x30, 0x52, 0x00, 0x00, 0x00, 0x06, 0x03, 0x01]), .jumpTitle(6))
        XCTAssertEqual(vm.execute([0x30, 0x52, 0x00, 0x00, 0x00, 0x06, 0x01, 0x02]), .none)
        //    - cmp=6 (<=): GPRM[1] <= GPRM[2] (50 <= 50) -> true; GPRM[3] <= GPRM[1] -> false
        XCTAssertEqual(vm.execute([0x30, 0x62, 0x00, 0x00, 0x00, 0x07, 0x01, 0x02]), .jumpTitle(7))
        XCTAssertEqual(vm.execute([0x30, 0x62, 0x00, 0x00, 0x00, 0x07, 0x03, 0x01]), .none)
        //    - cmp=7 (<): GPRM[1] < GPRM[3] (50 < 99) -> true; GPRM[3] < GPRM[1] -> false
        XCTAssertEqual(vm.execute([0x30, 0x72, 0x00, 0x00, 0x00, 0x08, 0x01, 0x03]), .jumpTitle(8))
        XCTAssertEqual(vm.execute([0x30, 0x72, 0x00, 0x00, 0x00, 0x08, 0x03, 0x01]), .none)
        //    - cmp=1 (&): (50 & 2) != 0 -> true; (50 & 1) != 0 -> false
        vm.setGPRM(4, value: 0x0002)
        vm.setGPRM(5, value: 0x0001)
        XCTAssertEqual(vm.execute([0x30, 0x12, 0x00, 0x00, 0x00, 0x09, 0x01, 0x04]), .jumpTitle(9))
        XCTAssertEqual(vm.execute([0x30, 0x12, 0x00, 0x00, 0x00, 0x09, 0x01, 0x05]), .none)

        // 5. Conditional LinkPGCN (libdvdnav eval_if_version_1: cmd[0]=0x20, cmd[1]=0x80|(cmp<<4)|4, reg1=cmd[3], imm=cmd[4..5], pgcn=cmd[6..7]):
        //    if (GPRM[1] == 50) LinkPGCN 7
        XCTAssertEqual(vm.execute([0x20, 0xA4, 0x00, 0x01, 0x00, 0x32, 0x00, 0x07]), .linkPGCN(7))
        //    if (GPRM[1] == 99) LinkPGCN 7 -> false
        XCTAssertEqual(vm.execute([0x20, 0xA4, 0x00, 0x01, 0x00, 0x63, 0x00, 0x07]), .none)

        // 6. Conditional SetGPRM (libdvdnav eval_if_version_3: cmd[0]=0x71, cmd[1]=0x80|(2<<4)=0xA0, reg1=cmd[2], dst=cmd[3], val=cmd[4..5], cmpImm=cmd[6..7]):
        //    if (GPRM[1] == 50) GPRM[6] = 123
        XCTAssertEqual(vm.execute([0x71, 0xA0, 0x01, 0x06, 0x00, 0x7B, 0x00, 0x32]), .none)
        XCTAssertEqual(vm.gprm(6), 123)
        //    if (GPRM[1] == 51) GPRM[6] = 999 -> false (stays 123)
        XCTAssertEqual(vm.execute([0x71, 0xA0, 0x01, 0x06, 0x03, 0xE7, 0x00, 0x33]), .none)
        XCTAssertEqual(vm.gprm(6), 123)

        // 7. JumpVTS_TT: vts=2, title=3 (opType=1, jump=1 -> 0x30; subOp=3 -> 0x03)
        XCTAssertEqual(vm.execute([0x30, 0x03, 0x00, 0x00, 0x02, 0x03, 0x00, 0x00]), .jumpVTSTitle(vts: 2, title: 3))

        // 8. JumpSS: domain=2 (VTSM), id=1 (opType=1, jump=1 -> 0x30; subOp=6 -> 0x06)
        XCTAssertEqual(vm.execute([0x30, 0x06, 0x00, 0x00, 0x00, 0x81, 0x00, 0x00]), .jumpMenu(domain: 2, id: 1))

        // 9. SetSTN (libdvdnav standard: opType=2, direct=1, SetSTN=1 -> 0x51; audio=2 (0x82), subtitle=5 (0x85))
        XCTAssertEqual(vm.execute([0x51, 0x00, 0x00, 0x82, 0x85, 0x00, 0x00, 0x00]), .setStreams(audio: 2, subtitle: 5))
        XCTAssertEqual(vm.sprm(1), 2)
        XCTAssertEqual(vm.sprm(2), 5)

        // 10. SetHL_BTN (libdvdnav standard: 0x56; button 3 -> (3 << 2) = 0x0C in cmd[4] -> SPRM[8] = 3072)
        XCTAssertEqual(vm.execute([0x56, 0x00, 0x00, 0x00, 0x0C, 0x00, 0x00, 0x00]), .none)
        XCTAssertEqual(vm.sprm(8), 3 * 1024)

        // 11. Program with conditional Goto (opType=0, cmpDirect=1, cmp=2(==), subOp=1(Goto) -> cmd[1]=0xA1):
        //     Line 1: if (GPRM[1] == 50) Goto 3
        //     Line 2: JumpTT 9 (skipped)
        //     Line 3: JumpTT 3 (taken)
        let progAction = vm.executeProgram([
            [0x00, 0xA1, 0x00, 0x01, 0x00, 0x32, 0x00, 0x03],
            [0x30, 0x02, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00],
            [0x30, 0x02, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00]
        ])
        XCTAssertEqual(progAction, .jumpTitle(3))
    }

    func testDVDIFOParserVMGIAndVTSI() {
        let vmgi = buildVMGIIFO(titles: [
            (vtsn: 1, vtsTTN: 1, pttCount: 2),
            (vtsn: 2, vtsTTN: 1, pttCount: 1),
            (vtsn: 1, vtsTTN: 2, pttCount: 1)
        ])
        let parsedTitles = DVDIFOParser.parseVMGI(vmgi)
        XCTAssertEqual(parsedTitles.count, 3)
        XCTAssertEqual(parsedTitles[0], DVDTitleEntry(titleNumber: 1, vtsn: 1, vtsTitleNumber: 1, pttCount: 2, angles: 1))
        XCTAssertEqual(parsedTitles[1], DVDTitleEntry(titleNumber: 2, vtsn: 2, vtsTitleNumber: 1, pttCount: 1, angles: 1))
        XCTAssertEqual(parsedTitles[2], DVDTitleEntry(titleNumber: 3, vtsn: 1, vtsTitleNumber: 2, pttCount: 1, angles: 1))

        let preCmd: [UInt8] = [0x71, 0x00, 0x00, 0x03, 0x00, 0x4D, 0x00, 0x00] // GPRM[3] = 77
        let vtsi = buildVTSIIFO(
            pttTables: [
                [(pgcn: 1, pgn: 1), (pgcn: 1, pgn: 2)],
                [(pgcn: 2, pgn: 1)]
            ],
            pgcs: [
                (entryID: 0x81, programMap: [1, 2], cells: [(0, 9), (10, 19)], preCommands: [preCmd]),
                (entryID: 0x82, programMap: [1], cells: [(20, 35)], preCommands: [])
            ]
        )
        let parsedVTS = DVDIFOParser.parseVTSI(vtsi, vtsn: 1)
        XCTAssertNotNil(parsedVTS)
        XCTAssertEqual(parsedVTS?.pttSRPT[1]?.count, 2)
        XCTAssertEqual(parsedVTS?.pttSRPT[2]?.first, DVDPTTEntry(chapter: 1, pgcn: 2, pgn: 1))
        XCTAssertEqual(parsedVTS?.pgcs[1]?.cells, [
            DVDCellSectorRange(firstSector: 0, lastSector: 9),
            DVDCellSectorRange(firstSector: 10, lastSector: 19)
        ])
        XCTAssertEqual(parsedVTS?.pgcs[1]?.preCommands, [preCmd])
        XCTAssertEqual(parsedVTS?.pgcs[2]?.cells, [DVDCellSectorRange(firstSector: 20, lastSector: 35)])
    }

    func testDVDNavPackDynamicVOBUButtonSetSwitch() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dvd-vobu-\(UUID().uuidString)")
        let videoTS = dir.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let set1 = buildPCIPacket(
            vobuStartPTM: 90_000,
            vobuEndPTM: 270_000,
            hliStartPTM: 90_000,
            hliEndPTM: 270_000,
            forcedSelected: 1,
            buttons: [
                DVDButton(index: 1, x1: 50, y1: 50, x2: 200, y2: 100, up: 1, down: 1, left: 1, right: 1, command: [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00])
            ]
        )
        let set2 = buildPCIPacket(
            vobuStartPTM: 270_000,
            vobuEndPTM: 540_000,
            hliStartPTM: 270_000,
            hliEndPTM: 540_000,
            forcedSelected: 2,
            buttons: [
                DVDButton(index: 1, x1: 50, y1: 50, x2: 200, y2: 100, up: 2, down: 2, left: 0, right: 0, command: [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]),
                DVDButton(index: 2, x1: 50, y1: 120, x2: 200, y2: 170, up: 1, down: 1, left: 0, right: 0, command: [0x30, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00])
            ]
        )

        var menuVOB = Data()
        menuVOB.append(set1)
        menuVOB.append(set2)
        try menuVOB.write(to: videoTS.appendingPathComponent("VIDEO_TS.VOB"))

        let source = try DVDMenuSource(path: dir.path)
        XCTAssertTrue(source.isInMenu)
        XCTAssertEqual(source.menuStatusText, "DVD 菜单 (按钮 1/1)")

        // Advance presentation PTS to 2.5s (relative 225,000 ticks -> PTM 315,000 in set2).
        source.updatePresentationPTS(2.5)
        XCTAssertEqual(source.menuStatusText, "DVD 菜单 (按钮 2/2)")
        XCTAssertEqual(source.vm.sprm(8), 2 * 1024)
    }

    /// End-to-end synthetic multi-title DVD test using real `/opt/homebrew/bin/ffmpeg` MPEG-2 streams:
    /// VIDEO_TS.IFO (TT_SRPT) + VTS_01_0.IFO (VTS_PTT_SRPT + VTS_PGCI with pre-command) +
    /// VIDEO_TS.VOB (real MPEG-2 + valid 980-byte PCI NAV pack with JumpTT 1 / JumpTT 2) +
    /// VTS_01_1.VOB (Title 1 cell + Title 2 cell) -> Demuxer opens menu -> renders button overlay ->
    /// triggers JumpTT 1 -> prepareForProgramSwitch() -> rebuilds Demuxer -> demuxes & decodes Title 1 video frame!
    func testSyntheticMultiTitleDVDEndToEndMenuToTitleDecode() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not found at \(ffmpegPath)")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-e2e-dvd-\(UUID().uuidString)")
        let videoTS = root.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rawMenuPath = root.appendingPathComponent("menu_raw.mpg").path
        let rawTitle1Path = root.appendingPathComponent("title1_raw.mpg").path
        let rawTitle2Path = root.appendingPathComponent("title2_raw.mpg").path

        // Generate 3 distinct real MPEG-2 Program Streams via ffmpeg:
        // Menu: 720x480 blue, Title 1: 720x480 red, Title 2: 352x240 green.
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=blue:s=720x480:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "1500k", "-f", "mpeg", rawMenuPath
        ])
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=red:s=720x480:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "1500k", "-f", "mpeg", rawTitle1Path
        ])
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=green:s=352x240:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "800k", "-f", "mpeg", rawTitle2Path
        ])

        // 1. Build VIDEO_TS.VOB: prepend a valid 2048-byte DVD NAV pack (containing 980-byte PCI with JumpTT 1 & JumpTT 2)
        //    to the real MPEG-2 menu stream.
        let jumpTT1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        let jumpTT2: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00]
        let navPack = buildFullDVDNavSector(buttons: [
            DVDButton(index: 1, x1: 120, y1: 140, x2: 360, y2: 200, up: 2, down: 2, left: 0, right: 0, command: jumpTT1),
            DVDButton(index: 2, x1: 120, y1: 240, x2: 360, y2: 300, up: 1, down: 1, left: 0, right: 0, command: jumpTT2)
        ])
        let menuRaw = try Data(contentsOf: URL(fileURLWithPath: rawMenuPath))
        var menuVOB = Data()
        menuVOB.append(navPack)
        menuVOB.append(menuRaw)
        try menuVOB.write(to: videoTS.appendingPathComponent("VIDEO_TS.VOB"))

        // 2. Build VTS_01_1.VOB containing Title 1 (PGC 1) followed by Title 2 (PGC 2), each sector-aligned to 2048 bytes.
        let title1Padded = padToSector(try Data(contentsOf: URL(fileURLWithPath: rawTitle1Path)))
        let title2Padded = padToSector(try Data(contentsOf: URL(fileURLWithPath: rawTitle2Path)))
        let t1Sectors = UInt32(title1Padded.count / 2048)
        let t2Sectors = UInt32(title2Padded.count / 2048)
        XCTAssertGreaterThan(t1Sectors, 0)
        XCTAssertGreaterThan(t2Sectors, 0)

        var vts1VOB = Data()
        vts1VOB.append(title1Padded)
        vts1VOB.append(title2Padded)
        try vts1VOB.write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))

        // 3. Write valid VIDEO_TS.IFO (TT_SRPT: Title 1 -> VTS 1 TTN 1, Title 2 -> VTS 1 TTN 2)
        //    and VTS_01_0.IFO (VTS_PTT_SRPT + VTS_PGCI with exact cell sector ranges + pre-command on PGC 1).
        let vmgiData = buildVMGIIFO(titles: [
            (vtsn: 1, vtsTTN: 1, pttCount: 1),
            (vtsn: 1, vtsTTN: 2, pttCount: 1)
        ])
        try vmgiData.write(to: videoTS.appendingPathComponent("VIDEO_TS.IFO"))

        let pgc1PreCmd: [UInt8] = [0x71, 0x00, 0x00, 0x03, 0x00, 0x4D, 0x00, 0x00] // GPRM[3] = 77
        let vts1IFOData = buildVTSIIFO(
            pttTables: [
                [(pgcn: 1, pgn: 1)],
                [(pgcn: 2, pgn: 1)]
            ],
            pgcs: [
                (entryID: 0x81, programMap: [1], cells: [(0, t1Sectors - 1)], preCommands: [pgc1PreCmd]),
                (entryID: 0x82, programMap: [1], cells: [(t1Sectors, t1Sectors + t2Sectors - 1)], preCommands: [])
            ]
        )
        try vts1IFOData.write(to: videoTS.appendingPathComponent("VTS_01_0.IFO"))

        // 4. Open menu via Demuxer with interactive menus enabled.
        var openOpts = OpenOptions()
        openOpts.discInteractiveMenus = true
        let menuDemuxer = try Demuxer(url: root.path, options: openOpts)
        let dvdMenu = try XCTUnwrap(menuDemuxer.discMenu as? DVDMenuSource)
        XCTAssertTrue(dvdMenu.isInMenu)
        XCTAssertFalse(dvdMenu.overlay.isEmpty)
        XCTAssertEqual(dvdMenu.parsedTitles.count, 2)
        XCTAssertFalse(menuDemuxer.info.videoStreams.isEmpty)

        // Verify menu overlay renders lit button pixels onto a black frame.
        let blackFrame = try makeBlackFrame(width: 720, height: 480)
        let offscreen = OffscreenRenderer()
        let menuComposite = try offscreen.render(blackFrame, size: CGSize(width: 720, height: 480)) { enc, cfg in
            dvdMenu.overlay.encodeOverlay(
                encoder: enc,
                target: cfg,
                viewport: CGSize(width: 720, height: 480),
                videoRect: CGRect(x: 0, y: 0, width: 720, height: 480),
                time: 0
            )
        }
        XCTAssertGreaterThan(countLitPixels(menuComposite), 500)

        // 5. Trigger Button 1 (JumpTT 1): must stage pendingProgramTarget WITHOUT mutating activeSource
        //    while the old menuDemuxer is still alive; only prepareForProgramSwitch() commits the switch.
        var receivedActions: [DiscNavigationAction] = []
        dvdMenu.onProgramChange = { action in receivedActions.append(action) }
        dvdMenu.sendKey(.activate)

        XCTAssertEqual(receivedActions, [.jumpTitle(1, generation: 1)])
        XCTAssertTrue(dvdMenu.hasPendingProgramSwitch)
        XCTAssertTrue(dvdMenu.isInMenu)
        XCTAssertFalse(dvdMenu.overlay.isEmpty)
        XCTAssertEqual(dvdMenu.vm.gprm(3), 77)

        menuDemuxer.stop()
        dvdMenu.prepareForProgramSwitch()
        XCTAssertFalse(dvdMenu.hasPendingProgramSwitch)
        XCTAssertFalse(dvdMenu.isInMenu)
        XCTAssertTrue(dvdMenu.overlay.isEmpty)
        XCTAssertEqual(dvdMenu.activeProgram.vts, 1)
        XCTAssertEqual(dvdMenu.activeProgram.pgcn, 1)

        var title1Opts = OpenOptions()
        title1Opts.source = dvdMenu
        let title1Demuxer = try Demuxer(url: root.path, options: title1Opts)
        defer { title1Demuxer.stop() }
        XCTAssertTrue(title1Demuxer.discMenu === dvdMenu)
        let decoded1 = try decodeFirstVideoFrame(from: title1Demuxer)
        XCTAssertEqual(decoded1.width, 720)
        XCTAssertEqual(decoded1.height, 480)

        // 6. Return to menu, select Button 2 (JumpTT 2 -> PGC 2 at 352x240), rebuild Demuxer, and decode Title 2!
        title1Demuxer.stop()
        dvdMenu.openTopMenu()
        XCTAssertTrue(dvdMenu.hasPendingProgramSwitch)
        dvdMenu.prepareForProgramSwitch()
        XCTAssertTrue(dvdMenu.isInMenu)
        dvdMenu.sendKey(.down)
        XCTAssertEqual(dvdMenu.menuStatusText, "DVD 菜单 (按钮 2/2)")
        dvdMenu.sendKey(.activate)
        XCTAssertTrue(dvdMenu.hasPendingProgramSwitch)
        XCTAssertTrue(dvdMenu.isInMenu)

        dvdMenu.prepareForProgramSwitch()
        XCTAssertFalse(dvdMenu.isInMenu)
        XCTAssertEqual(dvdMenu.activeProgram.pgcn, 2)
        var title2Opts = OpenOptions()
        title2Opts.source = dvdMenu
        let title2Demuxer = try Demuxer(url: root.path, options: title2Opts)
        defer { title2Demuxer.stop() }
        let decoded2 = try decodeFirstVideoFrame(from: title2Demuxer)
        XCTAssertEqual(decoded2.width, 352)
        XCTAssertEqual(decoded2.height, 240)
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

    /// Production-path test via `DirectSequentialInput` + `BlurayMenuSource`:
    /// - Non-menu `bd_read_ext == 0` + `BD_EVENT_NONE` must NOT latch permanent EOF.
    /// - Consecutive `TITLE`/`PLAYLIST`/`PLAYITEM`/`DISCONTINUITY` events coalesce into one generation-tagged handoff.
    /// - `BD_EVENT_END_OF_TITLE` produces real EOF; `BD_EVENT_ERROR` returns an I/O error rather than silent 0-byte EOF.
    func testBlurayProductionPathDoesNotLatchEOFOnEventNoneAndCoalescesEvents() throws {
        var step = 0
        let tsPayload = [UInt8](repeating: 0x47, count: 188)
        let backend = BlurayMenuSource.BlurayReadBackend(
            readExt: { buf, len, ev in
                step += 1
                switch step {
                case 1, 2:
                    // Non-menu BD_EVENT_NONE with 0 bytes: must pump instead of latching EOF.
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                    return 0
                case 3:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_TITLE.rawValue), param: 2)
                    return 0
                case 4:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_PLAYLIST.rawValue), param: 7)
                    return 0
                case 5:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_PLAYITEM.rawValue), param: 0)
                    return 0
                case 6:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_DISCONTINUITY.rawValue), param: 0)
                    return 0
                case 7:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                    let n = min(Int(len), tsPayload.count)
                    buf.update(from: tsPayload, count: n)
                    return Int32(n)
                default:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_END_OF_TITLE.rawValue), param: 0)
                    return 0
                }
            },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )

        let bluray = BlurayMenuSource(testBackend: backend, inMenu: false)
        var actions: [DiscNavigationAction] = []
        bluray.onProgramChange = { actions.append($0) }

        let di = DirectSequentialInput(source: bluray)
        defer { di.close() }
        let avio = try XCTUnwrap(di.avio)

        var out = [UInt8](repeating: 0, count: 188)
        let r1 = out.withUnsafeMutableBufferPointer { ptr in
            avio_read(avio, ptr.baseAddress, Int32(ptr.count))
        }
        XCTAssertEqual(r1, 188)
        XCTAssertEqual(out[0], 0x47)
        XCTAssertNil(di.lastError)
        // All 4 consecutive program events must coalesce into a single generation-tagged handoff.
        XCTAssertEqual(actions, [.jumpTitle(2, generation: 1)])
        XCTAssertEqual(bluray.programGeneration, 1)

        // Next read hits real BD_EVENT_END_OF_TITLE -> AVERROR_EOF.
        let r2 = out.withUnsafeMutableBufferPointer { ptr in
            avio_read(avio, ptr.baseAddress, Int32(ptr.count))
        }
        XCTAssertEqual(r2, ff_averror_eof())

        // Verify BD_EVENT_ERROR surfaces as an explicit error instead of silent 0-byte EOF.
        let errBackend = BlurayMenuSource.BlurayReadBackend(
            readExt: { _, _, ev in
                ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_ERROR.rawValue), param: 42)
                return 0
            },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )
        let errBluray = BlurayMenuSource(testBackend: errBackend, inMenu: false)
        let errDI = DirectSequentialInput(source: errBluray)
        defer { errDI.close() }
        let errAVIO = try XCTUnwrap(errDI.avio)
        let rErr = out.withUnsafeMutableBufferPointer { ptr in
            avio_read(errAVIO, ptr.baseAddress, Int32(ptr.count))
        }
        XCTAssertNotEqual(rErr, ff_averror_eof())
        XCTAssertLessThan(rErr, 0)
        XCTAssertNotNil(errDI.lastError)
    }

    func testDiscMenuOverlayThreeSlotSaturationSkipsOverwriteSafely() throws {
        let overlay = DiscMenuOverlay()
        overlay.slotWaitTimeout = .milliseconds(20)
        let w = 16, h = 16
        let ctx = MetalContext.shared
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 32, height: 32, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        let targetTex = try XCTUnwrap(ctx.device.makeTexture(descriptor: td))
        let cfg = OutputConfig(pixelFormat: .bgra8Unorm, colorSpaceName: CGColorSpace.sRGB as String, wantsEDR: false)

        func encodeOnUncommittedBuffer(versionFill: UInt8) throws -> MTLCommandBuffer {
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            for i in stride(from: 0, to: rgba.count, by: 4) {
                rgba[i] = versionFill; rgba[i + 1] = 128; rgba[i + 2] = 64; rgba[i + 3] = 255
            }
            overlay.updateCanvas(width: w, height: h, rgba: Data(rgba))
            let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = targetTex
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].storeAction = .store
            let enc = try XCTUnwrap(cb.makeRenderCommandEncoder(descriptor: rp))
            overlay.encodeOverlay(
                encoder: enc,
                commandBuffer: cb,
                target: cfg,
                viewport: CGSize(width: 32, height: 32),
                videoRect: CGRect(x: 0, y: 0, width: 32, height: 32),
                time: 0
            )
            enc.endEncoding()
            return cb
        }

        // Fill all 3 ring slots without committing yet so all 3 slots remain in flight on GPU.
        let cb1 = try encodeOnUncommittedBuffer(versionFill: 10)
        let cb2 = try encodeOnUncommittedBuffer(versionFill: 20)
        let cb3 = try encodeOnUncommittedBuffer(versionFill: 30)
        XCTAssertEqual(overlay.gpuInFlightCount, 3)
        XCTAssertEqual(overlay.uploadedVersion, 3)
        XCTAssertEqual(overlay.lastPresentedVersion, 3)
        XCTAssertEqual(overlay.skippedUploadCount, 0)

        // 4th update while all 3 slots are saturated must skip upload instead of overwriting an in-flight slot,
        // and must NOT advance lastPresentedVersion so MetalVideoView retries on the next frame.
        let cb4 = try encodeOnUncommittedBuffer(versionFill: 250)
        XCTAssertEqual(overlay.skippedUploadCount, 1)
        XCTAssertEqual(overlay.uploadedVersion, 3)
        XCTAssertEqual(overlay.lastPresentedVersion, 3)

        // Commit and complete all in-flight command buffers; next frame retries and uploads version 4.
        for cb in [cb1, cb2, cb3, cb4] {
            cb.commit()
        }
        for cb in [cb1, cb2, cb3, cb4] {
            cb.waitUntilCompleted()
        }
        XCTAssertEqual(overlay.gpuInFlightCount, 0)

        let cb5 = try XCTUnwrap(ctx.queue.makeCommandBuffer())
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = targetTex
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].storeAction = .store
        let enc = try XCTUnwrap(cb5.makeRenderCommandEncoder(descriptor: rp))
        overlay.encodeOverlay(
            encoder: enc,
            commandBuffer: cb5,
            target: cfg,
            viewport: CGSize(width: 32, height: 32),
            videoRect: CGRect(x: 0, y: 0, width: 32, height: 32),
            time: 0
        )
        enc.endEncoding()
        cb5.commit()
        cb5.waitUntilCompleted()

        XCTAssertEqual(overlay.uploadedVersion, 4)
        XCTAssertEqual(overlay.lastPresentedVersion, 4)
        XCTAssertEqual(overlay.gpuInFlightCount, 0)
    }

    func testBlurayBackgroundPlaneCompositedIntoOverlay() throws {
        let backend = BlurayMenuSource.BlurayReadBackend(
            readExt: { _, _, _ in 0 },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )
        let bluray = BlurayMenuSource(testBackend: backend, inMenu: true)

        // 1. Initialize & draw solid blue background on BG plane (plane 2).
        var bgInit = BD_ARGB_OVERLAY()
        bgInit.pts = -1
        bgInit.plane = 2
        bgInit.cmd = UInt8(BD_ARGB_OVERLAY_INIT.rawValue)
        bgInit.x = 0; bgInit.y = 0; bgInit.w = 16; bgInit.h = 16
        bluray.handleARGBOverlay(bgInit)

        let bgPixels = [UInt32](repeating: 0xFF0000FF, count: 16 * 16) // ARGB opaque blue
        bgPixels.withUnsafeBufferPointer { ptr in
            var bgDraw = BD_ARGB_OVERLAY()
            bgDraw.pts = -1
            bgDraw.plane = 2
            bgDraw.cmd = UInt8(BD_ARGB_OVERLAY_DRAW.rawValue)
            bgDraw.x = 0; bgDraw.y = 0; bgDraw.w = 16; bgDraw.h = 16; bgDraw.stride = 16
            bgDraw.argb = ptr.baseAddress
            bluray.handleARGBOverlay(bgDraw)
        }
        var bgFlush = BD_ARGB_OVERLAY()
        bgFlush.pts = -1
        bgFlush.plane = 2
        bgFlush.cmd = UInt8(BD_ARGB_OVERLAY_FLUSH.rawValue)
        bluray.handleARGBOverlay(bgFlush)

        // 2. Initialize & draw opaque red 4x4 button on IG plane (plane 1) at (4, 4).
        var igInit = BD_ARGB_OVERLAY()
        igInit.pts = -1
        igInit.plane = UInt8(BD_OVERLAY_IG.rawValue)
        igInit.cmd = UInt8(BD_ARGB_OVERLAY_INIT.rawValue)
        igInit.x = 0; igInit.y = 0; igInit.w = 16; igInit.h = 16
        bluray.handleARGBOverlay(igInit)

        let igPixels = [UInt32](repeating: 0xFFFF0000, count: 4 * 4) // ARGB opaque red
        igPixels.withUnsafeBufferPointer { ptr in
            var igDraw = BD_ARGB_OVERLAY()
            igDraw.pts = -1
            igDraw.plane = UInt8(BD_OVERLAY_IG.rawValue)
            igDraw.cmd = UInt8(BD_ARGB_OVERLAY_DRAW.rawValue)
            igDraw.x = 4; igDraw.y = 4; igDraw.w = 4; igDraw.h = 4; igDraw.stride = 4
            igDraw.argb = ptr.baseAddress
            bluray.handleARGBOverlay(igDraw)
        }
        var igFlush = BD_ARGB_OVERLAY()
        igFlush.pts = -1
        igFlush.plane = UInt8(BD_OVERLAY_IG.rawValue)
        igFlush.cmd = UInt8(BD_ARGB_OVERLAY_FLUSH.rawValue)
        bluray.handleARGBOverlay(igFlush)

        // Composite overlay must contain blue BG at (0, 0) and red IG at (5, 5).
        let snap = try XCTUnwrap(bluray.overlay.snapshot())
        XCTAssertEqual(snap.width, 16)
        XCTAssertEqual(snap.height, 16)
        let bytes = [UInt8](snap.rgba)
        let bgIdx = 0
        XCTAssertEqual(bytes[bgIdx], 0)
        XCTAssertEqual(bytes[bgIdx + 1], 0)
        XCTAssertEqual(bytes[bgIdx + 2], 255)
        XCTAssertEqual(bytes[bgIdx + 3], 255)

        let igIdx = (5 * 16 + 5) * 4
        XCTAssertEqual(bytes[igIdx], 255)
        XCTAssertEqual(bytes[igIdx + 1], 0)
        XCTAssertEqual(bytes[igIdx + 2], 0)
        XCTAssertEqual(bytes[igIdx + 3], 255)
    }

    func testInteractiveDiscProbeTimeoutExitsCleanlyOnInfiniteStill() throws {
        let backend = BlurayMenuSource.BlurayReadBackend(
            readExt: { _, _, ev in
                ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_STILL_TIME.rawValue), param: 0)
                return 0
            },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )
        let bluray = BlurayMenuSource(testBackend: backend, inMenu: true)
        var opts = OpenOptions()
        opts.source = bluray
        opts.formatHint = "mpegts"
        opts.interactiveProbeTimeout = 0.25

        let start = Date()
        XCTAssertThrowsError(try Demuxer(url: "bluray://infinite-still", options: opts)) { err in
            if let ff = err as? FFError {
                XCTAssertEqual(ff.code, ff_averror(ETIMEDOUT))
            }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.5)
    }

    func testDVDDomainJumpsPostCellCommandsForcedActivationAndHighlightPalette() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dvd-domain-\(UUID().uuidString)")
        let videoTS = dir.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // VMGM menu (VIDEO_TS.VOB): button 1 uses colorGroup=1 and JumpSS VTSM (domain=2, id=1),
        // with forcedActivatedButton=1 at btn_se_e_ptm = 180_000 (1.0s after start 90_000).
        let jumpVTSM: [UInt8] = [0x30, 0x06, 0x00, 0x00, 0x00, 0x81, 0x00, 0x00]
        let vmgmPCI = buildPCIPacket(
            vobuStartPTM: 90_000,
            vobuEndPTM: 360_000,
            hliStartPTM: 90_000,
            hliEndPTM: 360_000,
            buttonSelectEndPTM: 180_000,
            forcedSelected: 1,
            forcedActivated: 1,
            selectColorGroup1: 0x1000_F000, // e2 color index = 1, contrast = 15 (opaque)
            buttons: [
                DVDButton(index: 1, x1: 60, y1: 60, x2: 200, y2: 120, up: 1, down: 1, left: 0, right: 0, command: jumpVTSM, colorGroup: 1)
            ]
        )
        try vmgmPCI.write(to: videoTS.appendingPathComponent("VIDEO_TS.VOB"))

        // VTSM menu (VTS_01_0.VOB): button 1 jumps to Title 1 (JumpTT 1).
        let jumpTT1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        let vtsmPCI = buildPCIPacket(
            vobuStartPTM: 90_000,
            vobuEndPTM: 360_000,
            hliStartPTM: 90_000,
            hliEndPTM: 360_000,
            forcedSelected: 1,
            buttons: [
                DVDButton(index: 1, x1: 80, y1: 80, x2: 240, y2: 140, up: 1, down: 1, left: 0, right: 0, command: jumpTT1)
            ]
        )
        try vtsmPCI.write(to: videoTS.appendingPathComponent("VTS_01_0.VOB"))
        try Data(repeating: 0x00, count: 4096).write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))

        // VIDEO_TS.IFO + VTS_01_0.IFO with CLUT[1] = bright green (Y=145, Cr=34, Cb=54),
        // post-command = JumpSS VMGM (0x30 0x06 ... 0x42), cell-command #1 = GPRM[5] = 88.
        try buildVMGIIFO(titles: [(vtsn: 1, vtsTTN: 1, pttCount: 1)]).write(to: videoTS.appendingPathComponent("VIDEO_TS.IFO"))
        let postJumpVMGM: [UInt8] = [0x30, 0x06, 0x00, 0x00, 0x00, 0x42, 0x00, 0x00]
        let cellSetGPRM5: [UInt8] = [0x71, 0x00, 0x00, 0x05, 0x00, 0x58, 0x00, 0x00]
        var clut = [UInt32](repeating: 0, count: 16)
        clut[1] = (145 << 16) | (34 << 8) | 54 // BT.601 green
        try buildVTSIIFO(
            pttTables: [[(pgcn: 1, pgn: 1)]],
            pgcs: [(entryID: 0x81, programMap: [1], cells: [(0, 1)], preCommands: [])],
            postCommands: [postJumpVMGM],
            cellCommands: [cellSetGPRM5],
            clut: clut
        ).write(to: videoTS.appendingPathComponent("VTS_01_0.IFO"))

        let dvd = try DVDMenuSource(path: dir.path)
        XCTAssertEqual(dvd.activeDomain, .vmgm)

        // Verify disc highlight palette (CLUT[1] green) was applied on the selected button border at (60, 60).
        let snap = try XCTUnwrap(dvd.overlay.snapshot())
        let bytes = [UInt8](snap.rgba)
        let pxIdx = (60 * snap.width + 60) * 4
        XCTAssertGreaterThan(bytes[pxIdx + 1], 180) // green channel dominant
        XCTAssertLessThan(bytes[pxIdx], 60)         // red channel low

        // Forced activation at 1.2s (>= btn_se_e_ptm) triggers button 1 (JumpSS VTSM) without mutating activeDomain yet.
        var emitted: [DiscNavigationAction] = []
        dvd.onProgramChange = { emitted.append($0) }
        dvd.updatePresentationPTS(1.2)
        XCTAssertEqual(emitted, [.programChanged(generation: 1)])
        XCTAssertEqual(dvd.activeDomain, .vmgm)
        XCTAssertTrue(dvd.hasPendingProgramSwitch)

        // Apply switch -> now in VTSM domain.
        dvd.prepareForProgramSwitch()
        XCTAssertEqual(dvd.activeDomain, .vtsm)

        // Activate VTSM button 1 -> JumpTT 1 -> prepareForProgramSwitch -> Title domain.
        dvd.sendKey(.activate)
        dvd.prepareForProgramSwitch()
        XCTAssertEqual(dvd.activeDomain, .title)

        // Execute cell command #1 (sets GPRM[5] = 88) and post-command (JumpSS VMGM).
        _ = dvd.executeCellCommand(number: 1)
        XCTAssertEqual(dvd.vm.gprm(5), 88)

        let postActions = dvd.executePostCommands()
        XCTAssertEqual(postActions.count, 1)
        XCTAssertEqual(dvd.activeDomain, .title) // still in title until prepareForProgramSwitch()
        dvd.prepareForProgramSwitch()
        XCTAssertEqual(dvd.activeDomain, .vmgm)
    }

    /// End-to-end `PlayerEngine` program-switch test on a synthetic multi-title DVD:
    /// `PlayerEngine.open` -> interactive menu active -> `dvdMenu.sendKey(.activate)` triggers `JumpTT 1` ->
    /// `PlayerEngine.rebuildForDiscProgramSwitch` stops/releases the old `Demuxer`, calls `prepareForProgramSwitch()`,
    /// rebuilds a fresh `Demuxer` for Title 1 (720x480), ignores stale/duplicate generations,
    /// and switches cleanly to Title 2 (352x240) via menu navigation.
    func testPlayerEngineSyntheticMultiTitleDVDProgramSwitch() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not found at \(ffmpegPath)")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-engine-dvd-\(UUID().uuidString)")
        let videoTS = root.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rawMenuPath = root.appendingPathComponent("menu_raw.mpg").path
        let rawTitle1Path = root.appendingPathComponent("title1_raw.mpg").path
        let rawTitle2Path = root.appendingPathComponent("title2_raw.mpg").path

        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=blue:s=720x480:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "1500k", "-f", "mpeg", rawMenuPath
        ])
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=red:s=720x480:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "1500k", "-f", "mpeg", rawTitle1Path
        ])
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=green:s=352x240:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "800k", "-f", "mpeg", rawTitle2Path
        ])

        let jumpTT1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        let jumpTT2: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00]
        let navPack = buildFullDVDNavSector(buttons: [
            DVDButton(index: 1, x1: 120, y1: 140, x2: 360, y2: 200, up: 2, down: 2, left: 0, right: 0, command: jumpTT1),
            DVDButton(index: 2, x1: 120, y1: 240, x2: 360, y2: 300, up: 1, down: 1, left: 0, right: 0, command: jumpTT2)
        ])
        var menuVOB = Data()
        menuVOB.append(navPack)
        menuVOB.append(try Data(contentsOf: URL(fileURLWithPath: rawMenuPath)))
        try menuVOB.write(to: videoTS.appendingPathComponent("VIDEO_TS.VOB"))

        let title1Padded = padToSector(try Data(contentsOf: URL(fileURLWithPath: rawTitle1Path)))
        let title2Padded = padToSector(try Data(contentsOf: URL(fileURLWithPath: rawTitle2Path)))
        let t1Sectors = UInt32(title1Padded.count / 2048)
        let t2Sectors = UInt32(title2Padded.count / 2048)

        var vts1VOB = Data()
        vts1VOB.append(title1Padded)
        vts1VOB.append(title2Padded)
        try vts1VOB.write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))

        try buildVMGIIFO(titles: [
            (vtsn: 1, vtsTTN: 1, pttCount: 1),
            (vtsn: 1, vtsTTN: 2, pttCount: 1)
        ]).write(to: videoTS.appendingPathComponent("VIDEO_TS.IFO"))

        let pgc1PreCmd: [UInt8] = [0x71, 0x00, 0x00, 0x03, 0x00, 0x4D, 0x00, 0x00] // GPRM[3] = 77
        try buildVTSIIFO(
            pttTables: [[(pgcn: 1, pgn: 1)], [(pgcn: 2, pgn: 1)]],
            pgcs: [
                (entryID: 0x81, programMap: [1], cells: [(0, t1Sectors - 1)], preCommands: [pgc1PreCmd]),
                (entryID: 0x82, programMap: [1], cells: [(t1Sectors, t1Sectors + t2Sectors - 1)], preCommands: [])
            ]
        ).write(to: videoTS.appendingPathComponent("VTS_01_0.IFO"))

        let engine = PlayerEngine()
        defer { engine.close() }

        var opts = OpenOptions()
        opts.discInteractiveMenus = true
        var req = PlayerEngine.OpenRequest(url: root.path)
        req.options = opts
        req.autoplay = true
        req.hardwareDecoding = false

        try engine.open(req)
        let dvdMenu = try XCTUnwrap(engine.discMenu as? DVDMenuSource)
        XCTAssertTrue(dvdMenu.isInMenu)
        XCTAssertFalse(dvdMenu.overlay.isEmpty)
        weak let initialDemuxer = try XCTUnwrap(engine.demuxer)
        let epochBeforeTitle1 = engine.renderEpoch
        XCTAssertGreaterThan(epochBeforeTitle1, 0)

        // Trigger JumpTT 1 through the live PlayerEngine callback -> rebuildForDiscProgramSwitch.
        dvdMenu.sendKey(.activate)

        let title1Deadline = Date().addingTimeInterval(5.0)
        var title1Frame: VideoFrame?
        while Date() < title1Deadline {
            if !dvdMenu.isInMenu,
               dvdMenu.activeProgram.pgcn == 1,
               initialDemuxer == nil,
               engine.demuxer != nil,
               engine.info?.videoStreams.first != nil {
                title1Frame = engine.presenter.current ?? engine.presenter.frame(for: 0, force: true).0
                if title1Frame != nil {
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        XCTAssertFalse(dvdMenu.isInMenu)
        XCTAssertTrue(dvdMenu.overlay.isEmpty)
        XCTAssertEqual(dvdMenu.activeProgram.vts, 1)
        XCTAssertEqual(dvdMenu.activeProgram.pgcn, 1)
        XCTAssertEqual(dvdMenu.vm.gprm(3), 77)
        XCTAssertNil(initialDemuxer, "Old menu Demuxer must be released before/during Title 1 rebuild")
        weak let title1Demuxer = try XCTUnwrap(engine.demuxer)
        XCTAssertEqual(engine.info?.videoStreams.first?.width, 720)
        XCTAssertEqual(engine.info?.videoStreams.first?.height, 480)
        let decodedTitle1 = try XCTUnwrap(title1Frame, "Title 1 must decode and present a video frame after program switch")
        XCTAssertEqual(decodedTitle1.width, 720)
        XCTAssertEqual(decodedTitle1.height, 480)
        XCTAssertGreaterThan(engine.renderEpoch, epochBeforeTitle1)
        // Late GPU completion callback for an older renderEpoch must NOT pollute the new epoch's FEL state.
        engine.setLastFrameFELApplied(true, forEpoch: epochBeforeTitle1)
        XCTAssertFalse(engine.lastFrameFELApplied)
        engine.setLastFrameFELApplied(true, forEpoch: engine.renderEpoch)
        XCTAssertTrue(engine.lastFrameFELApplied)
        engine.setLastFrameFELApplied(false, forEpoch: engine.renderEpoch)
        XCTAssertFalse(engine.lastFrameFELApplied)
        if case .failed(let msg) = engine.state {
            XCTFail("PlayerEngine entered failed state after Title 1 switch: \(msg)")
        }

        // Duplicate/stale generation must be ignored without rebuilding Demuxer again.
        let gen1 = dvdMenu.programGeneration
        dvdMenu.onProgramChange?(.jumpTitle(1, generation: gen1))
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(engine.demuxer === title1Demuxer)

        // Return to top menu and activate Button 2 (JumpTT 2 -> 352x240) via PlayerEngine.
        dvdMenu.openTopMenu()
        let menuDeadline = Date().addingTimeInterval(5.0)
        while Date() < menuDeadline {
            if dvdMenu.isInMenu, title1Demuxer == nil, engine.demuxer != nil {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertTrue(dvdMenu.isInMenu)
        XCTAssertNil(title1Demuxer)
        weak let menu2Demuxer = try XCTUnwrap(engine.demuxer)

        dvdMenu.sendKey(.down)
        dvdMenu.sendKey(.activate)
        let title2Deadline = Date().addingTimeInterval(5.0)
        var title2Frame: VideoFrame?
        while Date() < title2Deadline {
            if !dvdMenu.isInMenu,
               dvdMenu.activeProgram.pgcn == 2,
               menu2Demuxer == nil,
               engine.demuxer != nil,
               engine.info?.videoStreams.first?.width == 352 {
                title2Frame = engine.presenter.current ?? engine.presenter.frame(for: 0, force: true).0
                if title2Frame != nil {
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        XCTAssertFalse(dvdMenu.isInMenu)
        XCTAssertEqual(dvdMenu.activeProgram.pgcn, 2)
        XCTAssertEqual(engine.info?.videoStreams.first?.width, 352)
        XCTAssertEqual(engine.info?.videoStreams.first?.height, 240)
        let decodedTitle2 = try XCTUnwrap(title2Frame, "Title 2 must decode and present a video frame after program switch")
        XCTAssertEqual(decodedTitle2.width, 352)
        XCTAssertEqual(decodedTitle2.height, 240)
        if case .failed(let msg) = engine.state {
            XCTFail("PlayerEngine entered failed state after Title 2 switch: \(msg)")
        }
    }

    /// P0-8 ①: Verifies that when `PlayerEngine.open` enables `discInteractiveMenus = true` and the
    /// initial interactive menu Demuxer open/probe fails, `PlayerEngine` automatically falls back to
    /// standard non-menu main-feature playback and decodes video frames.
    func testPlayerEngineOpenInteractiveMenuProbeFailureFallsBackToMainFeature() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not found at \(ffmpegPath)")
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dvd-open-fallback-\(UUID().uuidString)")
        let videoTS = root.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rawTitlePath = root.appendingPathComponent("main_title.mpg").path
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=red:s=720x480:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "1500k", "-f", "mpeg", rawTitlePath
        ])
        let titlePadded = padToSector(try Data(contentsOf: URL(fileURLWithPath: rawTitlePath)))
        let titleSectors = UInt32(titlePadded.count / 2048)
        XCTAssertGreaterThan(titleSectors, 0)

        // Write a corrupt/unprobeable VIDEO_TS.VOB so DVDMenuSource opens it, but Demuxer fails probing the menu stream.
        try Data(repeating: 0x00, count: 4096).write(to: videoTS.appendingPathComponent("VIDEO_TS.VOB"))
        try titlePadded.write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))
        try buildVMGIIFO(titles: [(vtsn: 1, vtsTTN: 1, pttCount: 1)]).write(to: videoTS.appendingPathComponent("VIDEO_TS.IFO"))
        try buildVTSIIFO(
            pttTables: [[(pgcn: 1, pgn: 1)]],
            pgcs: [(entryID: 0x81, programMap: [1], cells: [(0, titleSectors - 1)], preCommands: [])]
        ).write(to: videoTS.appendingPathComponent("VTS_01_0.IFO"))

        let engine = PlayerEngine()
        defer { engine.close() }

        var opts = OpenOptions()
        opts.discInteractiveMenus = true
        opts.interactiveProbeTimeout = 0.5
        var req = PlayerEngine.OpenRequest(url: root.path)
        req.options = opts
        req.autoplay = true
        req.hardwareDecoding = false

        try engine.open(req)
        XCTAssertNil(engine.discMenu, "Fallback must disable interactive menu controller")
        XCTAssertEqual(engine.info?.videoStreams.first?.width, 720)
        XCTAssertEqual(engine.info?.videoStreams.first?.height, 480)
        XCTAssertTrue(engine.stats.fallbackReason?.contains("disc-menu-open-fallback") == true)

        let deadline = Date().addingTimeInterval(5.0)
        var mainFrame: VideoFrame?
        while Date() < deadline {
            mainFrame = engine.presenter.current ?? engine.presenter.frame(for: 0, force: true).0
            if mainFrame != nil {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let decoded = try XCTUnwrap(mainFrame, "Fallback main feature must decode and present a video frame")
        XCTAssertEqual(decoded.width, 720)
        XCTAssertEqual(decoded.height, 480)
        if case .failed(let msg) = engine.state {
            XCTFail("PlayerEngine entered failed state after menu-open fallback: \(msg)")
        }
    }

    /// P0-8: Verifies Blu-ray program switch stashes the new program's first bytes into `pendingProgramPrefix`
    /// instead of feeding them into the old Demuxer, and delivers them first with 0 bytes lost after
    /// `prepareForProgramSwitch()`. Also verifies `.selectAudio` / `.selectSubtitle` carry `generation`.
    func testBlurayProgramSwitchPreservesPendingPrefixZeroByteLoss() throws {
        var step = 0
        var oldPacket = [UInt8](repeating: 0x11, count: 188); oldPacket[0] = 0x47
        var newFirstPacket = [UInt8](repeating: 0xAA, count: 188); newFirstPacket[0] = 0x47; newFirstPacket[1] = 0x40
        var newSecondPacket = [UInt8](repeating: 0xBB, count: 188); newSecondPacket[0] = 0x47; newSecondPacket[1] = 0x41

        let backend = BlurayMenuSource.BlurayReadBackend(
            readExt: { buf, len, ev in
                step += 1
                switch step {
                case 1:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                    let n = min(Int(len), oldPacket.count)
                    buf.update(from: oldPacket, count: n)
                    return Int32(n)
                case 2:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_TITLE.rawValue), param: 3)
                    return 0
                case 3:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_PLAYLIST.rawValue), param: 9)
                    return 0
                case 4:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_AUDIO_STREAM.rawValue), param: 2)
                    return 0
                case 5:
                    // First MPEG-TS packet (PAT/PMT/IDR) of the NEW program arrives during old Demuxer read.
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                    let n = min(Int(len), newFirstPacket.count)
                    buf.update(from: newFirstPacket, count: n)
                    return Int32(n)
                case 6:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                    let n = min(Int(len), newSecondPacket.count)
                    buf.update(from: newSecondPacket, count: n)
                    return Int32(n)
                default:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_END_OF_TITLE.rawValue), param: 0)
                    return 0
                }
            },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )

        let bluray = BlurayMenuSource(testBackend: backend, inMenu: false)
        var actions: [DiscNavigationAction] = []
        bluray.onProgramChange = { actions.append($0) }

        // Old Demuxer reads old program packet.
        let oldDI = DirectSequentialInput(source: bluray)
        let oldAVIO = try XCTUnwrap(oldDI.avio)
        var out = [UInt8](repeating: 0, count: 188)
        let rOld1 = out.withUnsafeMutableBufferPointer { avio_read(oldAVIO, $0.baseAddress, Int32($0.count)) }
        XCTAssertEqual(rOld1, 188)
        XCTAssertEqual(out, oldPacket)

        // Next read hits program switch + new program's first packet:
        // old Demuxer MUST receive EOF (not newFirstPacket), while actions emit generation 1.
        let rOld2 = out.withUnsafeMutableBufferPointer { avio_read(oldAVIO, $0.baseAddress, Int32($0.count)) }
        XCTAssertEqual(rOld2, ff_averror_eof())
        XCTAssertEqual(actions, [.selectAudio(2, generation: 1), .jumpTitle(3, generation: 1)])
        XCTAssertEqual(bluray.programGeneration, 1)

        // Stop old Demuxer input, prepare for program switch, open new Demuxer input.
        oldDI.close()
        bluray.prepareForProgramSwitch()

        let newDI = DirectSequentialInput(source: bluray)
        defer { newDI.close() }
        let newAVIO = try XCTUnwrap(newDI.avio)

        // First read on new Demuxer MUST deliver the exact stashed newFirstPacket (0 bytes lost)!
        let rNew1 = out.withUnsafeMutableBufferPointer { avio_read(newAVIO, $0.baseAddress, Int32($0.count)) }
        XCTAssertEqual(rNew1, 188)
        XCTAssertEqual(out, newFirstPacket)

        // Second read continues seamlessly with newSecondPacket.
        let rNew2 = out.withUnsafeMutableBufferPointer { avio_read(newAVIO, $0.baseAddress, Int32($0.count)) }
        XCTAssertEqual(rNew2, 188)
        XCTAssertEqual(out, newSecondPacket)
    }

    func testBluraySeamlessPlayItemKeepsByteStreamAndNonSeamlessStillHandsOff() throws {
        let packetSize = 192
        let first = Data([0x47] + Array(repeating: 0x11, count: packetSize - 1))
        let seamless = Data([0x47] + Array(repeating: 0x22, count: packetSize - 1))
        let discontinuity = Data([0x47] + Array(repeating: 0x33, count: packetSize - 1))
        let sequence: [(bd_event_e, UInt32, Data)] = [
            (BD_EVENT_NONE, 0, first), (BD_EVENT_PLAYITEM, 1, Data()),
            (BD_EVENT_NONE, 0, Data()), (BD_EVENT_NONE, 0, seamless),
            (BD_EVENT_PLAYITEM, 2, Data()), (BD_EVENT_DISCONTINUITY, 45_000, Data()),
            (BD_EVENT_NONE, 0, discontinuity)
        ]
        var cursor = 0
        var seeks: [UInt64] = []
        let backend = BlurayMenuSource.BlurayReadBackend(readExt: { buffer, capacity, outEvent in
            guard sequence.indices.contains(cursor) else {
                outEvent.pointee = BD_EVENT(event: UInt32(BD_EVENT_END_OF_TITLE.rawValue), param: 0)
                return 0
            }
            let (event, parameter, payload) = sequence[cursor]
            cursor += 1
            outEvent.pointee = BD_EVENT(event: UInt32(event.rawValue), param: parameter)
            let count = min(payload.count, Int(capacity))
            if count > 0 { payload.copyBytes(to: buffer, count: count) }
            return Int32(count)
        }, getTitleSize: { 0 }, seek: { offset in seeks.append(offset); return Int64(offset) }, skipStill: { 0 })
        let source = BlurayMenuSource(testBackend: backend, inMenu: false)
        var actions: [DiscNavigationAction] = []
        source.onProgramChange = { actions.append($0) }

        XCTAssertEqual(try source.read(at: 0, count: packetSize), first)
        XCTAssertEqual(try source.read(at: Int64(packetSize), count: packetSize), seamless)
        XCTAssertEqual(source.programGeneration, 0)
        XCTAssertTrue(actions.isEmpty)
        XCTAssertTrue(try source.read(at: Int64(2 * packetSize), count: packetSize).isEmpty)
        XCTAssertEqual(actions, [.programChanged(generation: 1)])
        source.prepareForProgramSwitch()
        XCTAssertEqual(try source.read(at: 0, count: packetSize), discontinuity)
        XCTAssertTrue(seeks.isEmpty)
    }

    /// P0-8: Verifies that when interactive disc probe times out after discovering a video stream,
    /// `Demuxer` resets FFmpeg `pb.error = 0` and `pb.eof_reached = 0` and resumes the menu source.
    func testInteractiveDiscProbeTimeoutResetsAVIOErrorAndEOF() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not found at \(ffmpegPath)")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-probe-reset-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tsPath = dir.appendingPathComponent("still_menu.ts").path
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=blue:s=320x240:r=25:d=0.12",
            "-c:v", "mpeg2video", "-b:v", "800k", "-f", "mpegts", tsPath
        ])
        let tsBytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: tsPath)))
        XCTAssertGreaterThan(tsBytes.count, 188)

        let lock = NSLock()
        var offset = 0
        let backend = BlurayMenuSource.BlurayReadBackend(
            readExt: { buf, len, ev in
                lock.lock()
                defer { lock.unlock() }
                if offset < tsBytes.count {
                    let n = min(Int(len), tsBytes.count - offset)
                    tsBytes.withUnsafeBytes { raw in
                        if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                            buf.update(from: base.advanced(by: offset), count: n)
                        }
                    }
                    offset += n
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                    return Int32(n)
                }
                // After delivering the still frame TS, block in infinite still until probe timeout fires.
                ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_STILL_TIME.rawValue), param: 0)
                return 0
            },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )

        let bluray = BlurayMenuSource(testBackend: backend, inMenu: true)
        var opts = OpenOptions()
        opts.source = bluray
        opts.formatHint = "mpegts"
        opts.interactiveProbeTimeout = 0.25
        opts.analyzeDuration = 10_000_000 // force find_stream_info to wait for more data until probe timeout

        let demuxer = try Demuxer(url: "bluray://still-with-video", options: opts)
        defer { demuxer.stop() }
        XCTAssertFalse(demuxer.info.videoStreams.isEmpty)
        let pb = try XCTUnwrap(demuxer.ctx?.pointee.pb)
        XCTAssertEqual(pb.pointee.error, 0)
        XCTAssertEqual(pb.pointee.eof_reached, 0)
    }

    /// P0-7: Verifies `DVDMenuSource` routes `menuID` to the corresponding menu PGC in `VTSM_PGCI_UT`
    /// and automatically executes cell commands and post-commands during production `read(at:count:)`.
    func testDVDMenuIDRoutingAndProductionReadTriggersCellAndPostCommands() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dvd-menuid-\(UUID().uuidString)")
        let videoTS = dir.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // VTS_01_0.VOB:
        // - Sector 0 (Root Menu, menuID=3, PGCN=1): 1 button -> JumpTT 1
        // - Sector 1 (Audio Menu, menuID=5, PGCN=2): 2 buttons
        let jumpTT1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        let rootMenuSector = buildFullDVDNavSector(buttons: [
            DVDButton(index: 1, x1: 60, y1: 60, x2: 200, y2: 120, up: 1, down: 1, left: 0, right: 0, command: jumpTT1)
        ])
        let audioMenuSector = buildFullDVDNavSector(buttons: [
            DVDButton(index: 1, x1: 60, y1: 60, x2: 200, y2: 110, up: 2, down: 2, left: 0, right: 0, command: jumpTT1),
            DVDButton(index: 2, x1: 60, y1: 140, x2: 200, y2: 190, up: 1, down: 1, left: 0, right: 0, command: jumpTT1)
        ])
        var vtsmVOB = Data()
        vtsmVOB.append(rootMenuSector)
        vtsmVOB.append(audioMenuSector)
        try vtsmVOB.write(to: videoTS.appendingPathComponent("VTS_01_0.VOB"))

        // VTS_01_1.VOB: 2 sectors (Cell 0 = sector 0, Cell 1 = sector 1).
        var titleVOB = Data(repeating: 0xAA, count: 2048)
        titleVOB.append(Data(repeating: 0xBB, count: 2048))
        try titleVOB.write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))

        // VIDEO_TS.IFO: Title 1 -> VTS 1 TTN 1.
        try buildVMGIIFO(titles: [(vtsn: 1, vtsTTN: 1, pttCount: 1)]).write(to: videoTS.appendingPathComponent("VIDEO_TS.IFO"))

        // VTS_01_0.IFO:
        // - Title PGC 1: Cell 0 (sector 0..0, cellCmd=1 -> GPRM[7]=55), Cell 1 (sector 1..1, cellCmd=0),
        //   post-command = JumpSS VTSM menuID=5 (0x30 0x06 ... 0x85 -> domain=2, id=5).
        // - VTSM_PGCI_UT: Menu PGC 1 (entryID=0x83, menuID=3 -> sector 0..0),
        //                 Menu PGC 2 (entryID=0x85, menuID=5 -> sector 1..1).
        let cellSetGPRM7: [UInt8] = [0x71, 0x00, 0x00, 0x07, 0x00, 0x37, 0x00, 0x00]
        let postJumpVTSMAudioMenu: [UInt8] = [0x30, 0x06, 0x00, 0x00, 0x00, 0x85, 0x00, 0x00]
        try buildVTSIIFO(
            pttTables: [[(pgcn: 1, pgn: 1)]],
            pgcs: [(entryID: 0x81, programMap: [1], cells: [(0, 0), (1, 1)], preCommands: [])],
            postCommands: [postJumpVTSMAudioMenu],
            cellCommands: [cellSetGPRM7],
            cellCommandNumbers: [1, 0],
            menuPGCs: [
                (entryID: 0x83, cells: [(0, 0)]),
                (entryID: 0x85, cells: [(1, 1)])
            ]
        ).write(to: videoTS.appendingPathComponent("VTS_01_0.IFO"))

        let dvd = try DVDMenuSource(path: dir.path)
        XCTAssertEqual(dvd.activeDomain, .vtsm)
        XCTAssertEqual(dvd.activeMenuID, 3)
        XCTAssertEqual(dvd.activeProgram.pgcn, 1)
        XCTAssertEqual(dvd.menuStatusText, "DVD 菜单 (按钮 1/1)")

        // Activate Root Menu button 1 -> JumpTT 1 -> switch to Title 1.
        var emitted: [DiscNavigationAction] = []
        dvd.onProgramChange = { emitted.append($0) }
        dvd.sendKey(.activate)
        dvd.prepareForProgramSwitch()
        XCTAssertEqual(dvd.activeDomain, .title)
        emitted.removeAll()

        // Production read #1: stops at Cell 0 end boundary (2048 bytes) and automatically fires Cell Command #1.
        let chunk1 = try dvd.read(at: 0, count: 4096)
        XCTAssertEqual(chunk1.count, 2048)
        XCTAssertEqual(dvd.vm.gprm(7), 55)
        XCTAssertTrue(emitted.isEmpty)

        // Production read #2: reads Cell 1 (2048 bytes) to end of PGC; MUST NOT prematurely fire post-command during read-ahead.
        let chunk2 = try dvd.read(at: 2048, count: 4096)
        XCTAssertEqual(chunk2.count, 2048)
        XCTAssertTrue(emitted.isEmpty)
        XCTAssertFalse(dvd.hasPendingProgramSwitch)

        // Subsequent EOF read returns clean EOF and still defers post-commands until actual playback end.
        let chunk3 = try dvd.read(at: 4096, count: 4096)
        XCTAssertTrue(chunk3.isEmpty)
        XCTAssertTrue(emitted.isEmpty)
        XCTAssertFalse(dvd.hasPendingProgramSwitch)

        // Actual playback end triggers deferred Post Command (JumpSS VTSM menuID=5) once.
        dvd.onPlaybackEnded()
        XCTAssertEqual(emitted.count, 1)
        XCTAssertTrue(dvd.hasPendingProgramSwitch)

        // Repeated onPlaybackEnded() must NOT double-trigger post commands.
        dvd.onPlaybackEnded()
        XCTAssertEqual(emitted.count, 1)

        // Commit pending switch -> must route menuID=5 to Audio Menu PGC 2 (sector 1, 2 buttons)!
        dvd.prepareForProgramSwitch()
        XCTAssertEqual(dvd.activeDomain, .vtsm)
        XCTAssertEqual(dvd.activeMenuID, 5)
        XCTAssertEqual(dvd.activeProgram.pgcn, 2)
        XCTAssertEqual(dvd.menuStatusText, "DVD 菜单 (按钮 1/2)")
    }

    /// P0-8: Verifies that after an interactive Blu-ray probe timeout resets `pb.error`/`pb.eof_reached`
    /// and resumes the source under `Demuxer.lock`, subsequent `av_read_frame` continues decoding video frames.
    func testBlurayProbeTimeoutResetContinuesDecodingFrames() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not found at \(ffmpegPath)")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-probe-decode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tsPath = dir.appendingPathComponent("menu_then_frames.ts").path
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=blue:s=320x240:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "800k", "-f", "mpegts", tsPath
        ])
        let tsBytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: tsPath)))
        XCTAssertGreaterThan(tsBytes.count, 188 * 4)

        let lock = NSLock()
        var probeOffset = 0
        var postProbeMode = false
        var postProbeOffset = 0
        let backend = BlurayMenuSource.BlurayReadBackend(
            readExt: { buf, len, ev in
                lock.lock()
                defer { lock.unlock() }
                if !postProbeMode {
                    if probeOffset < tsBytes.count {
                        let n = min(Int(len), tsBytes.count - probeOffset)
                        tsBytes.withUnsafeBytes { raw in
                            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                                buf.update(from: base.advanced(by: probeOffset), count: n)
                            }
                        }
                        probeOffset += n
                        ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                        return Int32(n)
                    }
                    // Block in infinite still during probe so interactiveProbeTimeout fires after video stream discovery.
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_STILL_TIME.rawValue), param: 0)
                    return 0
                } else {
                    if postProbeOffset < tsBytes.count {
                        let n = min(Int(len), tsBytes.count - postProbeOffset)
                        tsBytes.withUnsafeBytes { raw in
                            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                                buf.update(from: base.advanced(by: postProbeOffset), count: n)
                            }
                        }
                        postProbeOffset += n
                        ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                        return Int32(n)
                    }
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_END_OF_TITLE.rawValue), param: 0)
                    return 0
                }
            },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )

        let bluray = BlurayMenuSource(testBackend: backend, inMenu: true)
        var opts = OpenOptions()
        opts.source = bluray
        opts.formatHint = "mpegts"
        opts.interactiveProbeTimeout = 0.25
        opts.analyzeDuration = 10_000_000

        let demuxer = try Demuxer(url: "bluray://probe-timeout-decode", options: opts)
        defer { demuxer.stop() }
        XCTAssertFalse(demuxer.info.videoStreams.isEmpty)
        let pb = try XCTUnwrap(demuxer.ctx?.pointee.pb)
        XCTAssertEqual(pb.pointee.error, 0)
        XCTAssertEqual(pb.pointee.eof_reached, 0)

        // Flip backend to deliver fresh TS frames after probe timeout reset and verify decoding succeeds.
        lock.lock()
        postProbeMode = true
        lock.unlock()
        bluray.sendKey(.activate)

        let decoded = try decodeFirstVideoFrame(from: demuxer)
        XCTAssertEqual(decoded.width, 320)
        XCTAssertEqual(decoded.height, 240)
        XCTAssertNil(demuxer.failure)
    }

    /// P0-8: Verifies that when a Blu-ray program switch is staged during initial `Demuxer` probe
    /// (before `PlayerEngine._open` binds `onProgramChange`), `PlayerEngine._open` immediately detects
    /// `menu.hasPendingProgramSwitch` and rebuilds to the new program, and also verifies that a
    /// `.selectAudio` arriving with `generation > lastDiscProgramGeneration` is stashed and applied
    /// once the rebuilt `Demuxer` stream table is ready.
    func testPlayerEngineOpenConsumesInitialProbePendingProgramSwitchAndTrackSelection() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not found at \(ffmpegPath)")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-init-pending-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let clip1Path = dir.appendingPathComponent("clip1.ts").path
        let clip2Path = dir.appendingPathComponent("clip2.ts").path
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=blue:s=320x240:r=25:d=0.25",
            "-c:v", "mpeg2video", "-b:v", "800k", "-f", "mpegts", clip1Path
        ])
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=red:s=640x360:r=25:d=0.4",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=0.4",
            "-f", "lavfi", "-i", "sine=f=880:r=48000:d=0.4",
            "-map", "0:v", "-map", "1:a", "-map", "2:a",
            "-c:v", "mpeg2video", "-b:v", "1200k",
            "-c:a", "mp2", "-b:a", "128k",
            "-f", "mpegts", clip2Path
        ])
        let clip1 = [UInt8](try Data(contentsOf: URL(fileURLWithPath: clip1Path)))
        let clip2 = [UInt8](try Data(contentsOf: URL(fileURLWithPath: clip2Path)))

        let lock = NSLock()
        var phase = 0
        var offset1 = 0
        var offset2 = 0
        let backend = BlurayMenuSource.BlurayReadBackend(
            readExt: { buf, len, ev in
                lock.lock()
                defer { lock.unlock() }
                switch phase {
                case 0:
                    if offset1 < clip1.count {
                        let n = min(Int(len), clip1.count - offset1)
                        clip1.withUnsafeBytes { raw in
                            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                                buf.update(from: base.advanced(by: offset1), count: n)
                            }
                        }
                        offset1 += n
                        ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                        return Int32(n)
                    }
                    phase = 1
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_TITLE.rawValue), param: 2)
                    return 0
                case 1:
                    phase = 2
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_PLAYLIST.rawValue), param: 5)
                    return 0
                case 2:
                    if offset2 < clip2.count {
                        let n = min(Int(len), clip2.count - offset2)
                        clip2.withUnsafeBytes { raw in
                            if let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                                buf.update(from: base.advanced(by: offset2), count: n)
                            }
                        }
                        offset2 += n
                        ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_NONE.rawValue), param: 0)
                        return Int32(n)
                    }
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_END_OF_TITLE.rawValue), param: 0)
                    return 0
                default:
                    ev.pointee = BD_EVENT(event: UInt32(BD_EVENT_END_OF_TITLE.rawValue), param: 0)
                    return 0
                }
            },
            getTitleSize: { 0 },
            seek: { _ in 0 },
            skipStill: { 0 }
        )

        let bluray = BlurayMenuSource(testBackend: backend, inMenu: false)
        let engine = PlayerEngine()
        defer { engine.close() }

        var opts = OpenOptions()
        opts.source = bluray
        opts.discInteractiveMenus = true
        opts.formatHint = "mpegts"
        var req = PlayerEngine.OpenRequest(url: "bluray://initial-probe-switch")
        req.options = opts
        req.autoplay = true
        req.hardwareDecoding = false

        try engine.open(req)

        let deadline = Date().addingTimeInterval(5.0)
        var frame: VideoFrame?
        while Date() < deadline {
            if !bluray.hasPendingProgramSwitch,
               engine.info?.videoStreams.first?.width == 640 {
                frame = engine.presenter.current ?? engine.presenter.frame(for: 0, force: true).0
                if frame != nil { break }
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        XCTAssertFalse(bluray.hasPendingProgramSwitch)
        XCTAssertEqual(engine.info?.videoStreams.first?.width, 640)
        XCTAssertEqual(engine.info?.videoStreams.first?.height, 360)
        let decoded = try XCTUnwrap(frame, "PlayerEngine must consume initial probe pending program switch and decode Clip 2")
        XCTAssertEqual(decoded.width, 640)
        XCTAssertEqual(decoded.height, 360)

        // Verify out-of-order `.selectAudio` arriving with generation > lastDiscProgramGeneration
        // is stashed and applied to the rebuilt Demuxer's stream table (selecting 2nd audio stream).
        let audioStreams = try XCTUnwrap(engine.info?.audioStreams)
        XCTAssertGreaterThanOrEqual(audioStreams.count, 2)
        let expectedSecondAudioStreamIndex = audioStreams[1].index
        let nextGen = bluray.programGeneration &+ 1

        // Reset clip2 offset so rebuilt demuxer can probe clip2 again.
        lock.lock()
        offset2 = 0
        lock.unlock()

        bluray.onProgramChange?(.selectAudio(2, generation: nextGen))
        bluray.onProgramChange?(.jumpTitle(2, generation: nextGen))

        let trackDeadline = Date().addingTimeInterval(5.0)
        while Date() < trackDeadline {
            if engine.tracks.audio == expectedSecondAudioStreamIndex {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(engine.tracks.audio, expectedSecondAudioStreamIndex)
    }

    /// P0-7: Verifies two invariants:
    /// 1) A buttonless initial VTSM menu PGC (`inMenu == false`, `activeDomain == .vtsm`) resolves its
    ///    post-command from the VTSM menu PGC table (not the Title PGC table).
    /// 2) In `PlayerEngine`, reaching Demuxer read-ahead EOF on a Title with post-commands does NOT
    ///    prematurely truncate tail frames; only when playback actually ends and calls
    ///    `discMenu.onPlaybackEnded()` does the post-command jump to Title 2.
    func testDVDOnPlaybackEndedPostCommandDoesNotTruncateTailFramesAndUsesCurrentDomain() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        guard FileManager.default.isExecutableFile(atPath: ffmpegPath) else {
            throw XCTSkip("ffmpeg not found at \(ffmpegPath)")
        }

        // Part A: Buttonless initial VTSM menu PGC must query VTSM command table via currentDomain, not Title domain.
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dvd-buttonless-\(UUID().uuidString)")
            let videoTS = dir.appendingPathComponent("VIDEO_TS")
            try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            // Buttonless VTS_01_0.VOB (no PCI NAV pack -> inMenu == false, activeDomain == .vtsm).
            try Data(repeating: 0xCC, count: 2048).write(to: videoTS.appendingPathComponent("VTS_01_0.VOB"))
            var titleVOB = Data(repeating: 0xAA, count: 2048)
            titleVOB.append(Data(repeating: 0xBB, count: 2048))
            try titleVOB.write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))

            try buildVMGIIFO(titles: [
                (vtsn: 1, vtsTTN: 1, pttCount: 1),
                (vtsn: 1, vtsTTN: 2, pttCount: 1)
            ]).write(to: videoTS.appendingPathComponent("VIDEO_TS.IFO"))

            let menuPostJumpTT2: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00] // JumpTT 2
            let titlePostJumpTT1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00] // JumpTT 1
            try buildVTSIIFO(
                pttTables: [[(pgcn: 1, pgn: 1)], [(pgcn: 2, pgn: 1)]],
                pgcs: [
                    (entryID: 0x81, programMap: [1], cells: [(0, 0)], preCommands: []),
                    (entryID: 0x82, programMap: [1], cells: [(1, 1)], preCommands: [])
                ],
                postCommands: [titlePostJumpTT1],
                menuPGCs: [
                    (entryID: 0x83, cells: [(0, 0)])
                ],
                menuPostCommands: [[menuPostJumpTT2]]
            ).write(to: videoTS.appendingPathComponent("VTS_01_0.IFO"))

            let dvd = try DVDMenuSource(path: dir.path)
            XCTAssertEqual(dvd.activeDomain, .vtsm)
            XCTAssertFalse(dvd.isInMenu, "Buttonless initial menu PGC has inMenu == false")

            var emitted: [DiscNavigationAction] = []
            dvd.onProgramChange = { emitted.append($0) }

            let data = try dvd.read(at: 0, count: 4096)
            XCTAssertEqual(data.count, 2048)
            XCTAssertTrue(emitted.isEmpty)
            let eof = try dvd.read(at: 2048, count: 4096)
            XCTAssertTrue(eof.isEmpty)
            XCTAssertTrue(emitted.isEmpty)

            dvd.onPlaybackEnded()
            XCTAssertEqual(emitted, [.jumpTitle(2, generation: 1)], "Must execute VTSM menu PGC post-command (JumpTT 2), not Title PGC post-command")
            dvd.prepareForProgramSwitch()
            XCTAssertEqual(dvd.activeDomain, .title)
            XCTAssertEqual(dvd.activeProgram.pgcn, 2)
        }

        // Part B: End-to-end PlayerEngine verifies Title 1 post-command JumpTT 2 does not truncate tail frames during read-ahead.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("freefuse-dvd-tail-\(UUID().uuidString)")
        let videoTS = root.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: videoTS, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let rawMenuPath = root.appendingPathComponent("menu.mpg").path
        let rawTitle1Path = root.appendingPathComponent("title1.mpg").path
        let rawTitle2Path = root.appendingPathComponent("title2.mpg").path
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=blue:s=720x480:r=25:d=0.3",
            "-c:v", "mpeg2video", "-b:v", "1200k", "-f", "mpeg", rawMenuPath
        ])
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=red:s=720x480:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "1200k", "-f", "mpeg", rawTitle1Path
        ])
        try runFFmpeg(ffmpegPath, args: [
            "-y", "-hide_banner", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=green:s=352x240:r=25:d=0.4",
            "-c:v", "mpeg2video", "-b:v", "800k", "-f", "mpeg", rawTitle2Path
        ])

        let jumpTT1: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        let jumpTT2: [UInt8] = [0x30, 0x02, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00]
        let navPack = buildFullDVDNavSector(buttons: [
            DVDButton(index: 1, x1: 120, y1: 140, x2: 360, y2: 200, up: 1, down: 1, left: 0, right: 0, command: jumpTT1)
        ])
        var menuVOB = Data()
        menuVOB.append(navPack)
        menuVOB.append(try Data(contentsOf: URL(fileURLWithPath: rawMenuPath)))
        try menuVOB.write(to: videoTS.appendingPathComponent("VIDEO_TS.VOB"))

        let title1Padded = padToSector(try Data(contentsOf: URL(fileURLWithPath: rawTitle1Path)))
        let title2Padded = padToSector(try Data(contentsOf: URL(fileURLWithPath: rawTitle2Path)))
        let t1Sectors = UInt32(title1Padded.count / 2048)
        let t2Sectors = UInt32(title2Padded.count / 2048)
        var vts1VOB = Data()
        vts1VOB.append(title1Padded)
        vts1VOB.append(title2Padded)
        try vts1VOB.write(to: videoTS.appendingPathComponent("VTS_01_1.VOB"))

        try buildVMGIIFO(titles: [
            (vtsn: 1, vtsTTN: 1, pttCount: 1),
            (vtsn: 1, vtsTTN: 2, pttCount: 1)
        ]).write(to: videoTS.appendingPathComponent("VIDEO_TS.IFO"))

        try buildVTSIIFO(
            pttTables: [[(pgcn: 1, pgn: 1)], [(pgcn: 2, pgn: 1)]],
            pgcs: [
                (entryID: 0x81, programMap: [1], cells: [(0, t1Sectors - 1)], preCommands: []),
                (entryID: 0x82, programMap: [1], cells: [(t1Sectors, t1Sectors + t2Sectors - 1)], preCommands: [])
            ],
            postCommands: [jumpTT2]
        ).write(to: videoTS.appendingPathComponent("VTS_01_0.IFO"))

        let engine = PlayerEngine()
        defer { engine.close() }
        var opts = OpenOptions()
        opts.discInteractiveMenus = true
        var req = PlayerEngine.OpenRequest(url: root.path)
        req.options = opts
        req.autoplay = false
        req.hardwareDecoding = false

        try engine.open(req)
        let dvdMenu = try XCTUnwrap(engine.discMenu as? DVDMenuSource)
        dvdMenu.sendKey(.activate) // JumpTT 1 while paused

        // Wait until Title 1 is open and Demuxer read-ahead has hit EOF while still paused.
        let eofDeadline = Date().addingTimeInterval(5.0)
        while Date() < eofDeadline {
            if !dvdMenu.isInMenu,
               dvdMenu.activeProgram.pgcn == 1,
               engine.demuxer?.reachedEOF == true,
               engine.state == .paused {
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertEqual(dvdMenu.activeProgram.pgcn, 1)
        XCTAssertEqual(engine.demuxer?.reachedEOF, true)
        XCTAssertFalse(dvdMenu.hasPendingProgramSwitch, "Read-ahead EOF must NOT trigger post-command jump before tail frames play")
        XCTAssertEqual(engine.info?.videoStreams.first?.width, 720)

        // Now play Title 1 through its tail frames and drive tick() until playback ends -> onPlaybackEnded() -> JumpTT 2!
        engine.play()
        let switchDeadline = Date().addingTimeInterval(5.0)
        var title2Frame: VideoFrame?
        while Date() < switchDeadline {
            _ = engine.presenter.frame(for: engine.clock.time, force: false)
            engine.tick()
            if dvdMenu.activeProgram.pgcn == 2,
               engine.info?.videoStreams.first?.width == 352 {
                title2Frame = engine.presenter.current ?? engine.presenter.frame(for: 0, force: true).0
                if title2Frame != nil { break }
            }
            Thread.sleep(forTimeInterval: 0.015)
        }

        XCTAssertEqual(dvdMenu.activeProgram.pgcn, 2)
        XCTAssertEqual(engine.info?.videoStreams.first?.width, 352)
        XCTAssertEqual(engine.info?.videoStreams.first?.height, 240)
        let decoded2 = try XCTUnwrap(title2Frame, "Post-command JumpTT 2 must fire via onPlaybackEnded() and decode Title 2")
        XCTAssertEqual(decoded2.width, 352)
        XCTAssertEqual(decoded2.height, 240)
    }

    // MARK: - Synthetic DVD & Decode Helpers

    private func runFFmpeg(_ path: String, args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "ffmpeg failed with status \(proc.terminationStatus)")
    }

    private func padToSector(_ data: Data) -> Data {
        let rem = data.count % 2048
        if rem == 0 { return data }
        var out = data
        out.append(Data(count: 2048 - rem))
        return out
    }

    private func writeBE16(_ buf: inout [UInt8], at offset: Int, _ val: Int) {
        buf[offset] = UInt8((val >> 8) & 0xFF)
        buf[offset + 1] = UInt8(val & 0xFF)
    }

    private func writeBE32(_ buf: inout [UInt8], at offset: Int, _ val: UInt32) {
        buf[offset] = UInt8((val >> 24) & 0xFF)
        buf[offset + 1] = UInt8((val >> 16) & 0xFF)
        buf[offset + 2] = UInt8((val >> 8) & 0xFF)
        buf[offset + 3] = UInt8(val & 0xFF)
    }

    private func buildPCIPacket(
        vobuStartPTM: UInt32,
        vobuEndPTM: UInt32,
        hliStartPTM: UInt32,
        hliEndPTM: UInt32,
        buttonSelectEndPTM: UInt32 = 0,
        forcedSelected: Int,
        forcedActivated: Int = 0,
        selectColorGroup1: UInt32 = 0,
        buttons: [DVDButton]
    ) -> Data {
        // 6-byte PES header + 1-byte substream ID (0x00) + 980-byte PCI payload = 987 bytes.
        var packet = [UInt8](repeating: 0, count: 6 + 1 + 980)
        packet[0] = 0x00; packet[1] = 0x00; packet[2] = 0x01; packet[3] = 0xBF
        packet[4] = 0x03; packet[5] = 0xD5 // PES length = 981 (1 substream byte + 980 PCI bytes)
        packet[6] = 0x00 // substream ID = PCI

        let pciStart = 7
        writeBE32(&packet, at: pciStart + 0x0C, vobuStartPTM)
        writeBE32(&packet, at: pciStart + 0x10, vobuEndPTM)

        let hliStart = pciStart + 0x60
        packet[hliStart] = 0x00
        packet[hliStart + 1] = 0x01 // hli_ss = active
        writeBE32(&packet, at: hliStart + 2, hliStartPTM)
        writeBE32(&packet, at: hliStart + 6, hliEndPTM)
        writeBE32(&packet, at: hliStart + 10, buttonSelectEndPTM)
        packet[hliStart + 17] = UInt8(buttons.count & 0x3F)
        packet[hliStart + 20] = UInt8(forcedSelected & 0x3F)
        packet[hliStart + 21] = UInt8(forcedActivated & 0x3F)
        if selectColorGroup1 != 0 {
            writeBE32(&packet, at: hliStart + 22, selectColorGroup1)
        }

        let btnitStart = pciStart + 0x8E
        for (slot, btn) in buttons.prefix(36).enumerated() {
            let off = btnitStart + slot * 18
            packet[off] = UInt8(((btn.colorGroup & 0x03) << 6) | ((btn.x1 >> 4) & 0x3F))
            packet[off + 1] = UInt8(((btn.x1 & 0x0F) << 4) | ((btn.x2 >> 8) & 0x03))
            packet[off + 2] = UInt8(btn.x2 & 0xFF)
            packet[off + 3] = UInt8(((btn.autoAction ? 1 : 0) << 6) | ((btn.y1 >> 4) & 0x3F))
            packet[off + 4] = UInt8(((btn.y1 & 0x0F) << 4) | ((btn.y2 >> 8) & 0x03))
            packet[off + 5] = UInt8(btn.y2 & 0xFF)
            packet[off + 6] = UInt8(btn.up & 0x3F)
            packet[off + 7] = UInt8(btn.down & 0x3F)
            packet[off + 8] = UInt8(btn.left & 0x3F)
            packet[off + 9] = UInt8(btn.right & 0x3F)
            for i in 0..<min(8, btn.command.count) {
                packet[off + 10 + i] = btn.command[i]
            }
        }
        return Data(packet)
    }

    /// Builds a valid 2048-byte MPEG-2 PS DVD NAV pack sector (Pack header + System header + PCI + DSI).
    private func buildFullDVDNavSector(buttons: [DVDButton]) -> Data {
        var sector = [UInt8](repeating: 0, count: 2048)
        // MPEG-2 Pack Header (14 bytes): 00 00 01 BA + SCR + mux_rate + stuffing=0
        sector[0] = 0x00; sector[1] = 0x00; sector[2] = 0x01; sector[3] = 0xBA
        sector[4] = 0x44; sector[5] = 0x00; sector[6] = 0x04; sector[7] = 0x00
        sector[8] = 0x04; sector[9] = 0x01; sector[10] = 0x01; sector[11] = 0x89
        sector[12] = 0xC3; sector[13] = 0xF8

        // System Header (24 bytes): 00 00 01 BB, length 0x0012 (18)
        sector[14] = 0x00; sector[15] = 0x00; sector[16] = 0x01; sector[17] = 0xBB
        sector[18] = 0x00; sector[19] = 0x12
        sector[20] = 0x80; sector[21] = 0xC4; sector[22] = 0xE1; sector[23] = 0x04
        sector[24] = 0xE1; sector[25] = 0x7F; sector[26] = 0xB9; sector[27] = 0xE0
        sector[28] = 0xE8; sector[29] = 0xB8; sector[30] = 0xC0; sector[31] = 0x20
        sector[32] = 0xBD; sector[33] = 0xE0; sector[34] = 0x3A; sector[35] = 0xBF
        sector[36] = 0xE0; sector[37] = 0x02

        // PCI packet at offset 38 (987 bytes: 6 PES header + 1 substream + 980 PCI)
        let pci = [UInt8](buildPCIPacket(
            vobuStartPTM: 90_000,
            vobuEndPTM: 180_000,
            hliStartPTM: 90_000,
            hliEndPTM: 180_000,
            forcedSelected: 1,
            buttons: buttons
        ))
        for i in 0..<pci.count {
            sector[38 + i] = pci[i]
        }

        // DSI packet at offset 1025 (1023 bytes: 6 PES header + 1 substream 0x01 + 1016 DSI payload)
        let dsiOff = 38 + pci.count // 1025
        let dsiPesLen = 2048 - (dsiOff + 6) // 1017
        sector[dsiOff] = 0x00; sector[dsiOff + 1] = 0x00; sector[dsiOff + 2] = 0x01; sector[dsiOff + 3] = 0xBF
        writeBE16(&sector, at: dsiOff + 4, dsiPesLen)
        sector[dsiOff + 6] = 0x01 // substream ID = DSI
        return Data(sector)
    }

    private func buildVMGIIFO(titles: [(vtsn: Int, vtsTTN: Int, pttCount: Int)]) -> Data {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let magic = Array("DVDVIDEO-VMG".utf8)
        for i in 0..<magic.count { bytes[i] = magic[i] }
        writeBE32(&bytes, at: 0xC4, 1) // tt_srpt at sector 1 (offset 2048)

        let table = 2048
        writeBE16(&bytes, at: table, titles.count)
        let lastByte = 8 + titles.count * 12 - 1
        writeBE32(&bytes, at: table + 4, UInt32(lastByte))
        for (idx, t) in titles.enumerated() {
            let off = table + 8 + idx * 12
            bytes[off] = 0x3C // playback type
            bytes[off + 1] = 1 // angles
            writeBE16(&bytes, at: off + 2, t.pttCount)
            bytes[off + 6] = UInt8(t.vtsn)
            bytes[off + 7] = UInt8(t.vtsTTN)
        }
        return Data(bytes)
    }

    private func buildVTSIIFO(
        pttTables: [[(pgcn: Int, pgn: Int)]],
        pgcs: [(entryID: UInt8, programMap: [Int], cells: [(UInt32, UInt32)], preCommands: [[UInt8]])],
        postCommands: [[UInt8]] = [],
        cellCommands: [[UInt8]] = [],
        clut: [UInt32] = [],
        cellCommandNumbers: [Int] = [],
        menuPGCs: [(entryID: UInt8, cells: [(UInt32, UInt32)])] = [],
        menuPostCommands: [[[UInt8]]] = []
    ) -> Data {
        // Sector 0: VTSI header, Sector 1: VTS_PTT_SRPT, Sector 2: VTS_PGCI, Sector 3: VTSM_PGCI_UT
        var bytes = [UInt8](repeating: 0, count: menuPGCs.isEmpty ? 8192 : 12288)
        let magic = Array("DVDVIDEO-VTS".utf8)
        for i in 0..<magic.count { bytes[i] = magic[i] }
        writeBE32(&bytes, at: 0xC8, 1) // vts_ptt_srpt at sector 1
        writeBE32(&bytes, at: 0xCC, 2) // vts_pgcit at sector 2
        if !menuPGCs.isEmpty {
            writeBE32(&bytes, at: 0xD0, 3) // vtsm_pgci_ut at sector 3
        }

        // VTS_PTT_SRPT at offset 2048
        let pttTable = 2048
        writeBE16(&bytes, at: pttTable, pttTables.count)
        var pttCursor = 8 + pttTables.count * 4
        for (i, chapters) in pttTables.enumerated() {
            writeBE32(&bytes, at: pttTable + 8 + i * 4, UInt32(pttCursor))
            for ch in chapters {
                writeBE16(&bytes, at: pttTable + pttCursor, ch.pgcn)
                writeBE16(&bytes, at: pttTable + pttCursor + 2, ch.pgn)
                pttCursor += 4
            }
        }
        writeBE32(&bytes, at: pttTable + 4, UInt32(max(7, pttCursor - 1)))

        // VTS_PGCI at offset 4096
        let pgciTable = 4096
        writeBE16(&bytes, at: pgciTable, pgcs.count)
        var pgcCursor = 8 + pgcs.count * 8
        for (i, pgc) in pgcs.enumerated() {
            let srpOff = pgciTable + 8 + i * 8
            bytes[srpOff] = pgc.entryID
            writeBE32(&bytes, at: srpOff + 4, UInt32(pgcCursor))

            let base = pgciTable + pgcCursor
            bytes[base + 2] = UInt8(pgc.programMap.count)
            bytes[base + 3] = UInt8(pgc.cells.count)

            if i == 0 && clut.count == 16 {
                for (cIdx, val) in clut.enumerated() {
                    writeBE32(&bytes, at: base + 164 + cIdx * 4, val)
                }
            }

            let pgcPost = (i == 0) ? postCommands : []
            let pgcCell = (i == 0) ? cellCommands : []
            var rel = 236
            if !pgc.preCommands.isEmpty || !pgcPost.isEmpty || !pgcCell.isEmpty {
                writeBE16(&bytes, at: base + 228, rel)
                let cmdBase = base + rel
                writeBE16(&bytes, at: cmdBase, pgc.preCommands.count)
                writeBE16(&bytes, at: cmdBase + 2, pgcPost.count)
                writeBE16(&bytes, at: cmdBase + 4, pgcCell.count)
                let totalCmds = pgc.preCommands.count + pgcPost.count + pgcCell.count
                writeBE16(&bytes, at: cmdBase + 6, 8 + totalCmds * 8 - 1)
                var cOff = cmdBase + 8
                for cmd in pgc.preCommands + pgcPost + pgcCell {
                    for b in 0..<8 { bytes[cOff + b] = cmd[b] }
                    cOff += 8
                }
                rel += 8 + totalCmds * 8
            }

            // Program map
            writeBE16(&bytes, at: base + 230, rel)
            for (pIdx, startCell) in pgc.programMap.enumerated() {
                bytes[base + rel + pIdx] = UInt8(startCell)
            }
            rel += max(2, pgc.programMap.count)

            // Cell playback table (24 bytes per cell)
            writeBE16(&bytes, at: base + 232, rel)
            for (cIdx, cell) in pgc.cells.enumerated() {
                let cBase = base + rel + cIdx * 24
                if i == 0 && cIdx < cellCommandNumbers.count {
                    bytes[cBase + 2] = UInt8(cellCommandNumbers[cIdx])
                }
                // Playback time: 00:00:01.00 @ 25fps (BCD)
                bytes[cBase + 4] = 0x00; bytes[cBase + 5] = 0x00
                bytes[cBase + 6] = 0x01; bytes[cBase + 7] = 0x40
                writeBE32(&bytes, at: cBase + 8, cell.0)
                writeBE32(&bytes, at: cBase + 20, cell.1)
            }
            rel += pgc.cells.count * 24
            pgcCursor += rel
        }
        writeBE32(&bytes, at: pgciTable + 4, UInt32(max(7, pgcCursor - 1)))

        if !menuPGCs.isEmpty {
            // VTSM_PGCI_UT at sector 3 (offset 6144): 1 Language Unit pointing to PGCIT at +16.
            let utTable = 6144
            writeBE16(&bytes, at: utTable, 1) // nr_of_lus = 1
            let luStart = 16
            bytes[utTable + 8] = UInt8(ascii: "e")
            bytes[utTable + 9] = UInt8(ascii: "n")
            bytes[utTable + 11] = 0xFF
            writeBE32(&bytes, at: utTable + 12, UInt32(luStart))

            let mPgci = utTable + luStart
            writeBE16(&bytes, at: mPgci, menuPGCs.count)
            var mCursor = 8 + menuPGCs.count * 8
            for (idx, mpgc) in menuPGCs.enumerated() {
                let srpOff = mPgci + 8 + idx * 8
                bytes[srpOff] = mpgc.entryID
                writeBE32(&bytes, at: srpOff + 4, UInt32(mCursor))

                let mBase = mPgci + mCursor
                bytes[mBase + 2] = 1
                bytes[mBase + 3] = UInt8(mpgc.cells.count)
                var mRel = 236
                let mPost = idx < menuPostCommands.count ? menuPostCommands[idx] : []
                if !mPost.isEmpty {
                    writeBE16(&bytes, at: mBase + 228, mRel)
                    let cmdBase = mBase + mRel
                    writeBE16(&bytes, at: cmdBase, 0)
                    writeBE16(&bytes, at: cmdBase + 2, mPost.count)
                    writeBE16(&bytes, at: cmdBase + 4, 0)
                    writeBE16(&bytes, at: cmdBase + 6, 8 + mPost.count * 8 - 1)
                    var cOff = cmdBase + 8
                    for cmd in mPost {
                        for b in 0..<8 { bytes[cOff + b] = cmd[b] }
                        cOff += 8
                    }
                    mRel += 8 + mPost.count * 8
                }
                writeBE16(&bytes, at: mBase + 230, mRel)
                bytes[mBase + mRel] = 1
                mRel += 2
                writeBE16(&bytes, at: mBase + 232, mRel)
                for (cIdx, cell) in mpgc.cells.enumerated() {
                    let cBase = mBase + mRel + cIdx * 24
                    writeBE32(&bytes, at: cBase + 8, cell.0)
                    writeBE32(&bytes, at: cBase + 20, cell.1)
                }
                mRel += mpgc.cells.count * 24
                mCursor += mRel
            }
            writeBE32(&bytes, at: mPgci + 4, UInt32(max(7, mCursor - 1)))
            writeBE32(&bytes, at: utTable + 4, UInt32(max(15, luStart + mCursor - 1)))
        }

        return Data(bytes)
    }

    private func decodeFirstVideoFrame(from demuxer: Demuxer) throws -> (width: Int, height: Int) {
        let videoStream = try XCTUnwrap(demuxer.info.videoStreams.first)
        let st = demuxer.stream(videoStream.index)
        let par = try XCTUnwrap(st.pointee.codecpar)
        let codec = try XCTUnwrap(avcodec_find_decoder(par.pointee.codec_id))
        var codecCtx: UnsafeMutablePointer<AVCodecContext>? = avcodec_alloc_context3(codec)
        defer { avcodec_free_context(&codecCtx) }
        guard let c = codecCtx else { throw FFError(code: -1, context: "avcodec_alloc_context3") }
        XCTAssertGreaterThanOrEqual(avcodec_parameters_to_context(c, par), 0)
        XCTAssertGreaterThanOrEqual(avcodec_open2(c, codec, nil), 0)

        let q = demuxer.queue(for: videoStream.index)
        demuxer.start()

        let frame = Frame()
        var decodedSize: (Int, Int)?
        for _ in 0..<64 {
            guard let item = q.get(timeout: 2.0) else { break }
            switch item {
            case .packet(let pkt, _):
                if avcodec_send_packet(c, pkt.ptr) >= 0 {
                    if avcodec_receive_frame(c, frame.ptr) == 0 {
                        decodedSize = (Int(frame.ptr.pointee.width), Int(frame.ptr.pointee.height))
                    }
                }
            case .eof:
                break
            case .flush:
                continue
            }
            if decodedSize != nil { break }
        }
        if decodedSize == nil {
            // Flush decoder in case stream is very short.
            _ = avcodec_send_packet(c, nil)
            if avcodec_receive_frame(c, frame.ptr) == 0 {
                decodedSize = (Int(frame.ptr.pointee.width), Int(frame.ptr.pointee.height))
            }
        }
        return try XCTUnwrap(decodedSize, "Failed to decode a video frame from rebuilt Demuxer")
    }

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
            if data[i] > 80 || data[i + 1] > 80 || data[i + 2] > 80 {
                count += 1
            }
        }
        return count
    }
}

extension DiscMenuTests {
    /// A UDF filesystem with synthetic file bytes. No media decoder or image mount is used.
    func testRemoteDiscReaderReturnsUDFTitleBytesAcrossFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FreeFuse-udf-test-\(UUID())")
        let disc = root.appendingPathComponent("disc")
        let video = disc.appendingPathComponent("VIDEO_TS")
        try FileManager.default.createDirectory(at: video, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 15, count: 4096).write(to: video.appendingPathComponent("VTS_01_1.VOB"))
        try Data(repeating: 26, count: 4096).write(to: video.appendingPathComponent("VTS_01_2.VOB"))
        let iso = root.appendingPathComponent("disc.iso")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["makehybrid", "-udf", "-quiet", "-o", iso.path, disc.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let input = try FileSource(path: iso.path)
        let image = try RemoteDiscImageSource(image: input, cancellation: nil)
        XCTAssertEqual(image.formatHint, "mpeg")
        XCTAssertEqual(image.size, 8192)
        XCTAssertEqual(try image.read(at: 4088, count: 16), Data(repeating: 15, count: 8) + Data(repeating: 26, count: 8))
        XCTAssertTrue(try image.read(at: 8192, count: 2048).isEmpty)
    }
}
