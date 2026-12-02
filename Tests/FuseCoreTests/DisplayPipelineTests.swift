import CFFmpeg
import CoreGraphics
import Metal
import XCTest
@testable import FuseCore

final class DisplayPipelineTests: XCTestCase {
    func testPrerollFrameQueueRejectsPacketsAndEOFOfPreviousSeek() {
        let queue = FrameQueue<Int>(capacity: 4)
        XCTAssertTrue(queue.put(1, serial: 0))
        queue.putEOF(serial: 0)
        let stale = queue.preroll(minimumSerial: 1)
        XCTAssertNil(stale.frame)
        XCTAssertEqual(stale.count, 0)
        XCTAssertFalse(stale.eof)
        XCTAssertEqual(queue.preroll(minimumSerial: 0).frame, 1)
        _ = queue.pop()
        XCTAssertTrue(queue.preroll(minimumSerial: 0).eof)
        XCTAssertFalse(queue.preroll(minimumSerial: 1).eof)
        queue.flush(serial: 1)
        XCTAssertTrue(queue.put(2, serial: 1))
        XCTAssertEqual(queue.preroll(minimumSerial: 1).frame, 2)
        XCTAssertEqual(queue.preroll(minimumSerial: 1).count, 1)
    }

    func testAutoCropDetectsSymmetricBordersAndKeepsDarkScenesInconclusive() throws {
        let crop = try XCTUnwrap(AutoCropDetector.detect(width: 400, height: 200) { x, y in
            x < 20 || x >= 380 || y < 22 || y >= 178
        })
        XCTAssertEqual(crop, CGRect(x: 0.05, y: 0.11, width: 0.9, height: 0.78))
        XCTAssertEqual(AutoCropDetector.detect(width: 400, height: 200) { _, y in y < 24 },
                       AutoCropDetector.fullFrame)
        XCTAssertNil(AutoCropDetector.detect(width: 400, height: 200) { _, _ in true })
    }

    func testDisplayRateMatchingPrefersFractionalCadenceAndKeepsCurrentCompatibleMode() {
        let match = DisplayRefreshRateMatcher.matchingRefreshRate(forContentFPS:availableRefreshRates:currentRefreshRate:)
        XCTAssertEqual(match(24_000.0 / 1001, [24, 48, 59.94, 23.976, 47.952], 60), 47.952)
        XCTAssertEqual(match(24, [24, 120], 48), 48)
        XCTAssertEqual(match(25, [60, 100], 60), 100)
        XCTAssertNil(match(24, [50, 60, 0, .nan], 60))
        XCTAssertNil(match(.nan, [24], nil))
    }

    private func gray(_ code: UInt8) throws -> VideoFrame {
        let f = Frame()
        f.ptr.pointee.width = 64; f.ptr.pointee.height = 64
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        for p in 0..<3 {
            let h = p == 0 ? 64 : 32, w = p == 0 ? 64 : 32
            let base = try XCTUnwrap(f.ptr.pointee.data_ptr(p))
            for y in 0..<h { base.advanced(by: y * Int(f.ptr.pointee.linesize_at(p))).initialize(repeating: p == 0 ? code : 128, count: w) }
        }
        var c = ColorInfo(); c.primaries = .bt709; c.matrix = .bt709; c.fullRange = true
        return VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c)
    }

    func testSpatialUpscalingPreservesFlatGray() throws {
        guard VideoEnhancer.supported else { throw XCTSkip("MetalFX unavailable") }
        let ctx = MetalContext.shared
        let renderer = VideoRenderer(), enhancer = VideoEnhancer()
        for code: UInt8 in [16, 64, 128, 192, 235] {
            let frame = try gray(code), caps = DisplayCapabilities(headroom: 1)
            let cfg = renderer.outputConfig(for: frame.color, display: caps)
            let cb = try XCTUnwrap(ctx.queue.makeCommandBuffer())
            var keep: [Any] = []
            let texture = try XCTUnwrap(enhancer.upscale(frame, renderer: renderer, cfg: cfg, caps: caps,
                                                       target: CGSize(width: 128, height: 128), cb: cb, keep: &keep))
            let buffer = try XCTUnwrap(ctx.device.makeBuffer(length: 128 * 128 * 4, options: .storageModeShared))
            let blit = try XCTUnwrap(cb.makeBlitCommandEncoder())
            blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: 128, height: 128, depth: 1), to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: 128 * 4, destinationBytesPerImage: 128 * 128 * 4)
            blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
            XCTAssertNil(cb.error)
            let bytes = buffer.contents().assumingMemoryBound(to: UInt8.self)
            for channel in 0..<3 {
                XCTAssertEqual(Int(bytes[(64 * 128 + 64) * 4 + channel]), Int(code), accuracy: 2,
                               "MetalFX changed uniform gray \(code)")
            }
            withExtendedLifetime(keep) {}
        }
    }

    func testEDRSurfaceSurvivesTemporaryUnitHeadroom() {
        let renderer = VideoRenderer()
        var c = ColorInfo(); c.transfer = .pq; c.primaries = .bt2020
        // A capable display can temporarily report current headroom 1 (brightness / EDR ramp).
        // Keep the surface/color space stable while adapting the pixels to the current range.
        let normal = renderer.outputConfig(for: c, display: .init(headroom: 2, edrAllowed: true))
        let limited = renderer.outputConfig(for: c, display: .init(headroom: 1, edrAllowed: true))
        XCTAssertEqual(normal, limited)
        XCTAssertTrue(limited.wantsEDR)
        XCTAssertFalse(renderer.outputConfig(for: c, display: .init(headroom: 1, edrAllowed: false)).wantsEDR)
    }

    private func quadrantFrame(rotation: Int) throws -> VideoFrame {
        // 64x32 full-range YUV420P:
        //   TL (x<32, y<16) = Red   (R=235, G=16,  B=16)  -> Y=76,  U=90,  V=240
        //   TR (x>=32,y<16) = Green (R=16,  G=235, B=16)  -> Y=150, U=54,  V=34
        //   BL (x<32, y>=16)= Blue  (R=16,  G=16,  B=235) -> Y=29,  U=240, V=110
        //   BR (x>=32,y>=16)= White (R=235, G=235, B=235) -> Y=235, U=128, V=128
        let f = Frame()
        f.ptr.pointee.width = 64; f.ptr.pointee.height = 32
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        let yBase = try XCTUnwrap(f.ptr.pointee.data_ptr(0))
        let uBase = try XCTUnwrap(f.ptr.pointee.data_ptr(1))
        let vBase = try XCTUnwrap(f.ptr.pointee.data_ptr(2))
        let yLS = Int(f.ptr.pointee.linesize_at(0))
        let uLS = Int(f.ptr.pointee.linesize_at(1))
        let vLS = Int(f.ptr.pointee.linesize_at(2))
        for y in 0..<32 {
            for x in 0..<64 {
                let val: UInt8 = (y < 16) ? (x < 32 ? 76 : 150) : (x < 32 ? 29 : 235)
                yBase[y * yLS + x] = val
            }
        }
        for y in 0..<16 {
            for x in 0..<32 {
                let u: UInt8 = (y < 8) ? (x < 16 ? 90 : 54) : (x < 16 ? 240 : 128)
                let v: UInt8 = (y < 8) ? (x < 16 ? 240 : 34) : (x < 16 ? 110 : 128)
                uBase[y * uLS + x] = u
                vBase[y * vLS + x] = v
            }
        }
        var c = ColorInfo(); c.primaries = .bt709; c.matrix = .bt709; c.fullRange = true
        return VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c, rotation: rotation)
    }

    private func sampleRGBA(_ img: CGImage, x: Int, y: Int) throws -> (r: Int, g: Int, b: Int) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: -x, y: -(img.height - 1 - y), width: img.width, height: img.height))
        return (Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
    }

    func testRotationDisplaySizeAndPixelOrientation() throws {
        let offscreen = OffscreenRenderer()
        let img0 = try offscreen.render(try quadrantFrame(rotation: 0))
        XCTAssertEqual(img0.width, 64); XCTAssertEqual(img0.height, 32)
        // 0 deg: TL=Red, TR=Green, BL=Blue, BR=White
        let tl0 = try sampleRGBA(img0, x: 8, y: 4)
        let tr0 = try sampleRGBA(img0, x: 56, y: 4)
        let bl0 = try sampleRGBA(img0, x: 8, y: 28)
        let br0 = try sampleRGBA(img0, x: 56, y: 28)
        XCTAssertGreaterThan(tl0.r, 180); XCTAssertLessThan(tl0.g, 80); XCTAssertLessThan(tl0.b, 80)
        XCTAssertGreaterThan(tr0.g, 180); XCTAssertLessThan(tr0.r, 80)
        XCTAssertGreaterThan(bl0.b, 180); XCTAssertLessThan(bl0.r, 80)
        XCTAssertGreaterThan(br0.r, 200); XCTAssertGreaterThan(br0.g, 200); XCTAssertGreaterThan(br0.b, 200)

        // 90 deg CW: TL->TR (Red), TR->BR (Green), BR->BL (White), BL->TL (Blue)
        let img90 = try offscreen.render(try quadrantFrame(rotation: 90))
        XCTAssertEqual(img90.width, 32); XCTAssertEqual(img90.height, 64)
        let tl90 = try sampleRGBA(img90, x: 6, y: 8)
        let tr90 = try sampleRGBA(img90, x: 26, y: 8)
        let bl90 = try sampleRGBA(img90, x: 6, y: 56)
        let br90 = try sampleRGBA(img90, x: 26, y: 56)
        XCTAssertGreaterThan(tl90.b, 180); XCTAssertLessThan(tl90.r, 80) // Blue
        XCTAssertGreaterThan(tr90.r, 180); XCTAssertLessThan(tr90.g, 80) // Red
        XCTAssertGreaterThan(bl90.r, 200); XCTAssertGreaterThan(bl90.g, 200); XCTAssertGreaterThan(bl90.b, 200) // White
        XCTAssertGreaterThan(br90.g, 180); XCTAssertLessThan(br90.r, 80) // Green

        // 180 deg CW: TL=White, TR=Blue, BL=Green, BR=Red
        let img180 = try offscreen.render(try quadrantFrame(rotation: 180))
        XCTAssertEqual(img180.width, 64); XCTAssertEqual(img180.height, 32)
        let tl180 = try sampleRGBA(img180, x: 8, y: 4)
        let br180 = try sampleRGBA(img180, x: 56, y: 28)
        XCTAssertGreaterThan(tl180.r, 200); XCTAssertGreaterThan(tl180.g, 200); XCTAssertGreaterThan(tl180.b, 200)
        XCTAssertGreaterThan(br180.r, 180); XCTAssertLessThan(br180.g, 80); XCTAssertLessThan(br180.b, 80)

        // 270 deg CW: TL=Green, TR=White, BL=Red, BR=Blue
        let img270 = try offscreen.render(try quadrantFrame(rotation: 270))
        XCTAssertEqual(img270.width, 32); XCTAssertEqual(img270.height, 64)
        let tl270 = try sampleRGBA(img270, x: 6, y: 8)
        let tr270 = try sampleRGBA(img270, x: 26, y: 8)
        let bl270 = try sampleRGBA(img270, x: 6, y: 56)
        let br270 = try sampleRGBA(img270, x: 26, y: 56)
        XCTAssertGreaterThan(tl270.g, 180); XCTAssertLessThan(tl270.r, 80) // Green
        XCTAssertGreaterThan(tr270.r, 200); XCTAssertGreaterThan(tr270.g, 200); XCTAssertGreaterThan(tr270.b, 200) // White
        XCTAssertGreaterThan(bl270.r, 180); XCTAssertLessThan(bl270.g, 80) // Red
        XCTAssertGreaterThan(br270.b, 180); XCTAssertLessThan(br270.r, 80) // Blue
    }

    func testFFmpegDisplayRotationMetadataEndToEnd() throws {
        let raw = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ff-rot-raw-\(UUID().uuidString).mp4")
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ff-rot-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: raw); try? FileManager.default.removeItem(at: tmp) }
        // Landscape 64x32 (left=red, right=blue) tagged with -display_rotation -90 (90 deg CW -> portrait 32x64, top=red, bottom=blue)
        let p1 = Process()
        p1.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p1.arguments = [
            "-y", "-v", "error",
            "-f", "lavfi", "-i", "color=c=red:s=32x32:d=0.5",
            "-f", "lavfi", "-i", "color=c=blue:s=32x32:d=0.5",
            "-filter_complex", "[0:v][1:v]hstack=inputs=2[v]",
            "-map", "[v]", "-c:v", "libx264", "-pix_fmt", "yuv420p", raw.path
        ]
        try p1.run(); p1.waitUntilExit()
        guard p1.terminationStatus == 0 else { throw XCTSkip("ffmpeg unavailable") }
        let p2 = Process()
        p2.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p2.arguments = ["-y", "-v", "error", "-display_rotation", "-90", "-i", raw.path, "-c", "copy", tmp.path]
        try p2.run(); p2.waitUntilExit()
        guard p2.terminationStatus == 0 else { throw XCTSkip("ffmpeg rotation remux unavailable") }

        let demuxer = try Demuxer(url: tmp.path)
        let st = try XCTUnwrap(demuxer.info.videoStreams.first)
        XCTAssertEqual(st.clockwiseRotation, 90)
        XCTAssertEqual(PlaybackPolicy.video(preference: .automatic, codec: st.codec, color: st.color,
            output: VideoOutputCapabilities(systemLayerAvailable: true, supportsHDR: true, supportsDolbyVision: true),
            hardwareAllowed: true, needsComposition: false, interlaced: st.isInterlaced, rotation: st.clockwiseRotation).path, .metal)

        let engine = PlayerEngine(); defer { engine.close() }
        var req = PlayerEngine.OpenRequest(url: tmp.path)
        req.autoplay = false
        try engine.open(req)
        let deadline = Date().addingTimeInterval(5)
        while engine.state != .paused, Date() < deadline { usleep(2000) }
        let frame = try XCTUnwrap(engine.presenter.current)
        XCTAssertEqual(frame.displaySize.width, 32, accuracy: 0.1)
        XCTAssertEqual(frame.displaySize.height, 64, accuracy: 0.1)
        let rendered = try OffscreenRenderer().render(frame)
        XCTAssertEqual(rendered.width, 32); XCTAssertEqual(rendered.height, 64)
        let topPx = try sampleRGBA(rendered, x: 16, y: 10)
        let botPx = try sampleRGBA(rendered, x: 16, y: 54)
        XCTAssertGreaterThan(topPx.r, 180); XCTAssertLessThan(topPx.b, 80)
        XCTAssertGreaterThan(botPx.b, 180); XCTAssertLessThan(botPx.r, 80)
    }

    func testFramePresenter60FPSPhaseJitterZeroDrops() throws {
        let presenter = FramePresenter()
        let queue = FrameQueue<VideoFrame>(capacity: 160)
        presenter.attach(queue)
        let f = Frame()
        f.ptr.pointee.width = 16; f.ptr.pointee.height = 16
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        for i in 0..<120 {
            queue.put(VideoFrame(frame: f.clone(), pts: Double(i) / 60.0, duration: 1.0 / 60.0, serial: 0, streamColor: ColorInfo()), serial: 0)
        }
        queue.putEOF(serial: 0)
        for i in 0..<120 {
            let jitter = (i % 2 == 0 ? 0.003 : -0.003)
            let t = Double(i) / 60.0 + jitter
            _ = presenter.frame(for: t, force: false, tolerance: 0.0075)
        }
        XCTAssertEqual(presenter.presented, 120)
        XCTAssertEqual(presenter.dropped, 0)
    }

    func testPreviewGeneratorProducesThumbnailsQuickly() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sample = root.appendingPathComponent("Samples/Engine/avsync.mp4")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: sample.path), "sample missing")
        let gen = PreviewGenerator(url: sample.path)
        for ts in [0.5, 1.5, 2.5] {
            let exp = expectation(description: "thumb-\(ts)")
            var got: CGImage?
            gen.request(at: ts) { img, _ in got = img; exp.fulfill() }
            wait(for: [exp], timeout: 5)
            XCTAssertNotNil(got)
            XCTAssertEqual(got?.width, 320)
        }
    }

    func testPreviewGeneratorCancelsReusedDemuxerAndPropagatesReadErrorWithoutEngineFallback() async throws {
        final class ControlledByteSource: ByteSource, @unchecked Sendable {
            enum Mode { case passthrough, block, fail }
            private let data: Data
            private let cond = NSCondition()
            private var mode: Mode = .passthrough
            private var cancelled = false
            private var blockedEntered = false
            private(set) var cancelCalls = 0
            private(set) var blockedReads = 0

            var size: Int64? { Int64(data.count) }

            init(data: Data) { self.data = data }

            func setMode(_ newMode: Mode) {
                cond.lock()
                mode = newMode
                cancelled = false
                blockedEntered = false
                cond.broadcast()
                cond.unlock()
            }

            func waitUntilBlocked(timeout: TimeInterval = 3) -> Bool {
                let deadline = Date().addingTimeInterval(timeout)
                cond.lock()
                defer { cond.unlock() }
                while !blockedEntered && Date() < deadline {
                    cond.wait(until: deadline)
                }
                return blockedEntered
            }

            func read(at offset: Int64, count: Int) throws -> Data {
                cond.lock()
                let currentMode = mode
                if cancelled {
                    cond.unlock()
                    throw HTTPSourceError.cancelled
                }
                if currentMode == .fail {
                    cond.unlock()
                    throw URLError(.cannotLoadFromNetwork)
                }
                if currentMode == .block {
                    blockedReads += 1
                    blockedEntered = true
                    cond.broadcast()
                    let deadline = Date().addingTimeInterval(8)
                    while !cancelled && mode == .block && Date() < deadline {
                        cond.wait(until: deadline)
                    }
                    let wasCancelled = cancelled
                    cond.unlock()
                    if wasCancelled { throw HTTPSourceError.cancelled }
                    throw URLError(.timedOut)
                }
                cond.unlock()
                let start = Int(offset)
                if start >= data.count || count <= 0 { return Data() }
                let end = min(data.count, start + count)
                return data.subdata(in: start..<end)
            }

            func cancel() {
                cond.lock()
                cancelled = true
                cancelCalls += 1
                cond.broadcast()
                cond.unlock()
            }
        }

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sample = root.appendingPathComponent("Samples/Engine/interlaced.ts")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: sample.path), "sample missing")
        let bytes = try Data(contentsOf: sample)

        // 1) probeDuration() opens Demuxer, then image(at:) reuses it while I/O blocks;
        //    cancelling image(at:) must cancel the reused demuxerToken and abort promptly.
        let blockingSource = ControlledByteSource(data: bytes)
        var opts = OpenOptions()
        opts.source = blockingSource
        opts.cacheMB = 1
        let gen = PreviewGenerator(url: "mock://preview.ts", options: opts)
        let dur = try await gen.probeDuration()
        XCTAssertNotNil(dur)

        blockingSource.setMode(.block)
        let startCancel = Date()
        let imageTask = Task { try await gen.image(at: max(1.0, (dur ?? 10.0) * 0.5)) }
        let enteredBlock = await Task.detached { blockingSource.waitUntilBlocked(timeout: 3) }.value
        XCTAssertTrue(enteredBlock, "Expected reused Demuxer read to hit blocking ByteSource")
        imageTask.cancel()
        do {
            _ = try await imageTask.value
            XCTFail("Expected CancellationError when cancelling image(at:) on reused Demuxer")
        } catch is CancellationError {
            // expected
        }
        XCTAssertLessThan(Date().timeIntervalSince(startCancel), 2.0)
        XCTAssertGreaterThan(blockingSource.cancelCalls, 0)

        // 2) Non-EOF read failure in attemptDecode must throw immediately instead of falling back to PlayerEngine.
        let failingSource = ControlledByteSource(data: bytes)
        var failOpts = OpenOptions()
        failOpts.source = failingSource
        failOpts.cacheMB = 1
        let failGen = PreviewGenerator(url: "mock://fail.ts", options: failOpts)
        let failDur = try await failGen.probeDuration()
        XCTAssertNotNil(failDur)
        failingSource.setMode(.fail)
        let startFail = Date()
        do {
            _ = try await failGen.image(at: max(1.0, (failDur ?? 10.0) * 0.5))
            XCTFail("Expected read error instead of fallback image")
        } catch is CancellationError {
            XCTFail("Unexpected CancellationError on I/O failure")
        } catch {
            // Expected FFError / read error without 10s PlayerEngine fallback
        }
        XCTAssertLessThan(Date().timeIntervalSince(startFail), 2.0)
    }

    func testVideoEqualizerIdentityAndAdjustmentsAndFlip() throws {
        let f = Frame()
        f.ptr.pointee.width = 16; f.ptr.pointee.height = 8
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        for p in 0..<3 {
            let h = p == 0 ? 8 : 4, w = p == 0 ? 16 : 8
            let base = try XCTUnwrap(f.ptr.pointee.data_ptr(p))
            for y in 0..<h {
                let row = base.advanced(by: y * Int(f.ptr.pointee.linesize_at(p)))
                if p == 0 {
                    for x in 0..<w { row[x] = x < w / 2 ? 40 : 200 }
                } else {
                    row.initialize(repeating: 128, count: w)
                }
            }
        }
        var c = ColorInfo(); c.primaries = .bt709; c.matrix = .bt709; c.fullRange = true
        let vf = VideoFrame(frame: f, pts: 0, duration: 1 / 24, serial: 0, streamColor: c)

        let baseline = OffscreenRenderer()
        let imgBase = try baseline.render(vf)
        let dataBase = try XCTUnwrap(imgBase.dataProvider?.data as Data?)

        let offscreen = OffscreenRenderer()
        XCTAssertTrue(offscreen.renderer.settings.equalizer.isIdentity)
        let imgIdentity = try offscreen.render(vf)
        let dataIdentity = try XCTUnwrap(imgIdentity.dataProvider?.data as Data?)
        XCTAssertEqual(dataBase, dataIdentity)

        // Brightness +0.2 should raise pixel luma on the dark left half
        offscreen.renderer.settings.equalizer = VideoEqualizer(brightness: 0.2)
        let imgBright = try offscreen.render(vf)
        let dataBright = try XCTUnwrap(imgBright.dataProvider?.data as Data?)
        // BGRA8: pixel (1, 1) offset = (1 * 16 + 1) * 4 + 1 (G channel)
        XCTAssertGreaterThan(Int(dataBright[(1 * 16 + 1) * 4 + 1]), Int(dataBase[(1 * 16 + 1) * 4 + 1]) + 20)

        // Flip horizontal should swap dark left (x=1) and bright right (x=14)
        offscreen.renderer.settings.equalizer = VideoEqualizer()
        offscreen.renderer.settings.flipHorizontal = true
        let imgFlip = try offscreen.render(vf)
        let dataFlip = try XCTUnwrap(imgFlip.dataProvider?.data as Data?)
        XCTAssertGreaterThan(Int(dataFlip[(1 * 16 + 1) * 4 + 1]), 160)
        XCTAssertLessThan(Int(dataFlip[(1 * 16 + 14) * 4 + 1]), 80)

        // Manual 90° CW rotation swaps effective display size from 16x8 to 8x16
        offscreen.renderer.settings.flipHorizontal = false
        offscreen.renderer.settings.userRotation = 90
        XCTAssertEqual(offscreen.renderer.effectiveDisplaySize(for: vf), CGSize(width: 8, height: 16))
        let imgRot = try offscreen.render(vf)
        XCTAssertEqual(imgRot.width, 8)
        XCTAssertEqual(imgRot.height, 16)
    }

    func testFramePresenterStepForwardAdvancesOneFrame() throws {
        let presenter = FramePresenter()
        let queue = FrameQueue<VideoFrame>(capacity: 8)
        presenter.attach(queue)
        let f = Frame()
        f.ptr.pointee.width = 16; f.ptr.pointee.height = 16
        f.ptr.pointee.format = AV_PIX_FMT_YUV420P.rawValue
        XCTAssertEqual(av_frame_get_buffer(f.ptr, 0), 0)
        for i in 0..<4 {
            queue.put(VideoFrame(frame: f.clone(), pts: Double(i) * 0.04, duration: 0.04, serial: 0, streamColor: ColorInfo()), serial: 0)
        }
        queue.putEOF(serial: 0)
        let (first, changed) = presenter.frame(for: 0, force: true)
        XCTAssertTrue(changed)
        XCTAssertEqual(first?.pts ?? -1, 0, accuracy: 1e-6)
        let step1 = presenter.stepForward()
        XCTAssertEqual(step1?.pts ?? -1, 0.04, accuracy: 1e-6)
        let step2 = presenter.stepForward()
        XCTAssertEqual(step2?.pts ?? -1, 0.08, accuracy: 1e-6)
        XCTAssertEqual(presenter.presented, 3)
    }

    func testMetalContextPrewarmCoversAllToneMappingsAndPostProcess() throws {
        let ctx = MetalContext.shared
        ctx.prewarmSync()

        let start = CFAbsoluteTimeGetCurrent()
        for tm in ToneMapping.allCases {
            for mode: Int32 in [1, 2, 3, 4] {
                _ = try ctx.videoPipeline(.init(planar: false, mode: mode, tonemap: tm.rawValue, ambient: false, format: .rgba16Float))
                _ = try ctx.videoPipeline(.init(planar: true, mode: mode, tonemap: tm.rawValue, ambient: false, format: .rgba16Float))
            }
        }
        _ = try ctx.videoPipeline(.init(planar: false, mode: 0, tonemap: ToneMapping.bt2390.rawValue, ambient: false, format: .bgra8Unorm))
        for frag in ["debandFragment", "anime4kFastFragment", "anime4kRefineFragment", "casFragment", "postBlitFragment"] {
            _ = try ctx.postPipeline(fragment: frag, format: .rgba16Float)
            _ = try ctx.postPipeline(fragment: frag, format: .bgra8Unorm)
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertLessThan(elapsedMs, 2.0, "Prewarmed pipeline lookups should hit cache in <2ms, took \(elapsedMs)ms")
    }
}
