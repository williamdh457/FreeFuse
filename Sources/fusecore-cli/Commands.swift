import Darwin
import CoreGraphics
import Foundation
import FuseCore

enum CLICommands {
    static func headers() -> [String: String] {
        guard let h = ProcessInfo.processInfo.environment["FC_HEADERS"] else { return [:] }
        var out: [String: String] = [:]
        for kv in h.split(separator: "|") { let p = kv.split(separator: ":", maxSplits: 1); if p.count == 2 { out[String(p[0]).trimmingCharacters(in: .whitespaces)] = String(p[1]).trimmingCharacters(in: .whitespaces) } }
        return out
    }

    static func run(cmd: String, file: String, opt: (String) -> String?) throws {
        switch cmd {
        case "frame": try frame(file, opt)
        case "play": try play(file, opt)
        case "seek-test": try seekTest(file, opt)
        case "stress": try stress(file, opt)
        case "previews":
            let g = PreviewGenerator(url: file)
            let n = Int(opt("--count") ?? "6") ?? 6
            let dur = try Demuxer(url: file).info.duration
            let t0 = Date()
            let group = DispatchGroup()
            for i in 0..<n {
                let t = dur * Double(i) / Double(n)
                group.enter()
                // sequential requests (each waits) so none is superseded
                let sem = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    g.request(at: t) { img, at in
                        if let img { try? OffscreenRenderer.writePNG(img, to: URL(fileURLWithPath: "/tmp/ff/preview_\(i).png")) }
                        print(String(format: "preview %d t=%.1f -> %@", i, at, img.map { "\($0.width)x\($0.height)" } ?? "nil"))
                        sem.signal(); group.leave()
                    }
                }
                while sem.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            }
            print(String(format: "%d previews in %.0fms", n, Date().timeIntervalSince(t0) * 1000))
        case "window": try MainActor.assumeIsolated { try WindowTest.run(file, duration: Double(opt("--duration") ?? "6") ?? 6) }
        default: print("unknown command \(cmd)"); exit(2)
        }
    }

    /// Decode the frame at --at and render it offscreen. --headroom N simulates an EDR display.
    static func frame(_ file: String, _ opt: (String) -> String?) throws {
        let at = Double(opt("--at") ?? "0") ?? 0
        let out = URL(fileURLWithPath: opt("--out") ?? "frame.png")
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: file)
        req.autoplay = false; req.startTime = at
        req.hardwareDecoding = !CommandLine.arguments.contains("--sw")
        if let value = opt("--render"), let preference = RenderPreference(rawValue: value) { req.renderPreference = preference }
        if let value = opt("--decoder"), let preference = DecoderPreference(rawValue: value) { req.decoderPreference = preference }
        if let s = opt("--sub") { req.subtitle = Int(s).map { .embedded($0) } ?? .external(s) }
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused, Date() < deadline { usleep(5000) }
        guard let f = engine.presenter.current else { print("no frame decoded: \(engine.state)"); exit(1) }
        let off = OffscreenRenderer()
        if let tm = opt("--tonemap"), let v = ["clip": ToneMapping.clip, "bt2390": .bt2390, "hable": .hable, "reinhard": .reinhard, "spline": .spline][tm] { off.renderer.settings.toneMapping = v }
        if CommandLine.arguments.contains("--dynamic-peak") { off.renderer.settings.dynamicPeakDetection = true }
        let headroom = Double(opt("--headroom") ?? "1") ?? 1
        let refHeadroom = Double(opt("--ref-headroom") ?? "0") ?? 0
        let gamut = opt("--gamut").flatMap { DisplayGamut(rawValue: $0.lowercased()) }
        if CommandLine.arguments.contains("--no-dovi") { off.renderer.settings.dolbyVisionEnabled = false }
        let t0 = Date()
        usleep(200_000)   // let the subtitle decoder consume packets around the target
        let img = try off.render(f, display: DisplayCapabilities(headroom: headroom, gamut: gamut, referenceHeadroom: refHeadroom)) { enc, cfg in
            let size = CGSize(width: f.displaySize.width.rounded(), height: f.displaySize.height.rounded())
            engine.subtitles.encodeOverlay(encoder: enc, target: cfg, viewport: size, videoRect: CGRect(origin: .zero, size: size), time: f.pts)
        }
        let ms = Date().timeIntervalSince(t0) * 1000
        var exported = img
        // --display-709: colour-manage into sRGB (BT.709 primaries + desktop ~2.2 sRGB TRC) matching macOS desktop
        // presentation (Infuse / mpv gpu-next / sRGB displays), avoiding Apple CGColorSpace.itur_709's 2.4 gamma shift.
        if CommandLine.arguments.contains("--display-709"), let space = CGColorSpace(name: CGColorSpace.sRGB),
           let c = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            c.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
            if let m = c.makeImage() { exported = m }
        }
        try OffscreenRenderer.writePNG(exported, to: out)
        // --dump-linear FILE: the float render target as-is (float32 RGBA, row-major, top row first), so EDR values
        // above 1.0 (= sdrWhite nits) survive; the PNG above clips them.
        if let path = opt("--dump-linear") {
            guard img.bitsPerComponent == 16, img.bitmapInfo.contains(.floatComponents), let data = img.dataProvider?.data as Data? else {
                print("dump-linear: output is not floating point (SDR passthrough); nothing written"); exit(1)
            }
            var floats = [Float](repeating: 0, count: img.width * img.height * 4)
            data.withUnsafeBytes { raw in
                for y in 0..<img.height {
                    let row = raw.baseAddress!.advanced(by: y * img.bytesPerRow).assumingMemoryBound(to: Float16.self)
                    for i in 0..<(img.width * 4) { floats[y * img.width * 4 + i] = Float(row[i]) }
                }
            }
            try floats.withUnsafeBufferPointer { try Data(buffer: $0).write(to: URL(fileURLWithPath: path)) }
            print(String(format: "linear %dx%d space=%@ edr=%@ unit=%.0fnit -> %@", img.width, img.height, (img.colorSpace?.name as String?) ?? "?",
                         "\(headroom > 1.01)", off.renderer.settings.sdrWhiteNits, path))
        }
        print(String(format: "frame pts=%.3f %dx%d %@ %@ decoder=%@ hw=%@ render=%.1fms -> %@", f.pts, f.width, f.height, f.color.hdrLabel,
                     "\(f.color.matrix)/\(f.color.primaries)/\(f.color.transfer) \(f.color.bitDepth)bit",
                     engine.stats.videoDecoder, "\(engine.stats.hardwareDecoding)", ms, out.path))
        engine.close()
    }

    /// Headless playback: drives the presenter at 60 Hz and reports clock/frame sync and drops.
    static func play(_ file: String, _ opt: (String) -> String?) throws {
        let dur = Double(opt("--duration") ?? "5") ?? 5
        let engine = PlayerEngine()
        if CommandLine.arguments.contains("--no-passthrough") { engine.audioPassthrough = false }
        if let value = opt("--audio-output"), let mode = AudioOutputMode(rawValue: value) { engine.setAudioOutputMode(mode) }
        var req = PlayerEngine.OpenRequest(url: file)
        req.hardwareDecoding = !CommandLine.arguments.contains("--sw")
        if let value = opt("--render"), let preference = RenderPreference(rawValue: value) { req.renderPreference = preference }
        if let value = opt("--decoder"), let preference = DecoderPreference(rawValue: value) { req.decoderPreference = preference }
        req.options.headers = CLICommands.headers()
        if CommandLine.arguments.contains("--ffmpeg-http") { req.options.useCachingInput = false }
        if let s = opt("--start") { req.startTime = Double(s) ?? 0 }
        // --host-display: route as an on-screen host would (public probe of the main screen);
        // --host-hdr: pretend the host is HDR-capable (route test only; nothing is shown on screen).
        if CommandLine.arguments.contains("--host-display") { req.videoOutput = .probe(screen: nil) }
        if CommandLine.arguments.contains("--host-hdr") { req.videoOutput = VideoOutputCapabilities(systemLayerAvailable: true, supportsHDR: true, supportsDolbyVision: true) }
        if CommandLine.arguments.contains("--mute") || ProcessInfo.processInfo.environment["FC_SILENT_TEST"] == "1" {
            engine.setMuted(true)
            engine.setVolume(0)
        }
        try engine.open(req)
        if let a = opt("--audio"), let i = Int(a) { engine.selectAudio(i) }
        let recorder = opt("--dump-pcm").map { PCMRecorder(url: URL(fileURLWithPath: $0)) }
        if let recorder { engine.audioOutput?.pcmTap = { recorder.append($0) } }
        if let r = opt("--rate") { engine.setRate(Float(r) ?? 1) }
        let t0 = Date()
        var errors: [Double] = []
        var lastPts = -1.0
        var switched = false
        var lastState = engine.state
        while Date().timeIntervalSince(t0) < dur + 1 {
            usleep(16_667)
            let now = engine.clock.time
            let (f, changed) = engine.presenter.frame(for: now)
            if changed, let f, engine.state == .playing {
                errors.append(now - f.pts)    // >= 0 and < frame duration when in sync
                if lastPts >= 0, f.pts <= lastPts { print("non-monotonic pts \(f.pts) after \(lastPts)") }
                lastPts = f.pts
            }
            engine.tick()
            if engine.state != lastState { print(String(format: "  [%.2fs] state %@ (clock %.2f, demuxBuf %.1fs)", Date().timeIntervalSince(t0), "\(engine.state)", engine.clock.time, engine.demuxer?.bufferedSeconds ?? 0)); lastState = engine.state }
            if let sw = opt("--switch-audio"), !switched, Date().timeIntervalSince(t0) > 2 {
                switched = true
                if let i = Int(sw) { engine.selectAudio(i) } else { try? engine.selectExternalAudio(url: sw) }
                print(String(format: "  switched audio at clock %.2f -> %@", engine.clock.time, engine.stats.audioInfo))
            }
            if ProcessInfo.processInfo.environment["FC_DEBUG"] != nil, Int(Date().timeIntervalSince(t0) * 60) % 30 == 0 {
                print(String(format: "  t=%.2f clock=%.3f vq=%d aq=%d aBuf=%.2f demuxBuf=%.2f state=%@ upscale=%@", Date().timeIntervalSince(t0), now,
                             engine.videoDecoder?.output.count ?? -1, engine.audioDecoder?.output.count ?? -1,
                             engine.audioOutput?.bufferedAhead ?? -1, engine.demuxer?.bufferedSeconds ?? -1, "\(engine.state)"))
            }
            if engine.state == .ended || Date().timeIntervalSince(t0) > dur { break }
        }
        if let r = engine.audioOutput?.renderer {
            print("audio renderer status=\(r.status.rawValue) error=\(r.error.map { "\($0)" } ?? "none")")
        }
        let s = engine.stats
        if let audio = s.audioOutput, let data = try? JSONEncoder().encode(audio), let json = String(data: data, encoding: .utf8) {
            print("audio-output \(json)")
        }
        if s.networkBytes > 0 { print(String(format: "network: fetched=%.1fMB throughput=%.1fMB/s cacheAhead=%.1fMB reqs=%d reconnects=%d rateLimits=%d reFetches=%lld stalls=%d", Double(s.networkBytes) / 1e6, s.networkThroughput / 1e6, Double(s.cacheAhead) / 1e6, s.httpRequests, s.httpReconnects, s.httpRateLimits, s.cacheReFetches, s.bufferReloads)) }
        let mean = errors.isEmpty ? 0 : errors.reduce(0, +) / Double(errors.count)
        let maxE = errors.map(abs).max() ?? 0
        print(String(format: "played %.2fs state=%@ presented=%d dropped=%d decoder=%@ hw=%@ syncErr mean=%.1fms max=%.1fms audio=%@",
                     engine.clock.time, "\(engine.state)", s.presentedFrames, s.droppedFrames, s.videoDecoder, "\(s.hardwareDecoding)",
                     mean * 1000, maxE * 1000, s.audioInfo))
        print("route render=\(s.renderPath) reason=\(s.videoRouteReason) hdr=\(s.hdr) output=\(s.hdrOutputStatus)"
              + (engine.systemVideo.map { String(format: " enqueuedUntil=%.2f layerStatus=%d", $0.enqueuedUntil, $0.displayLayer.sampleBufferRenderer.status.rawValue) } ?? "")
              + (s.fallbackReason.map { " fallback=\($0)" } ?? ""))
        let failed: Bool
        if case .failed = engine.state { failed = true } else { failed = false }
        engine.audioOutput?.pcmTap = nil
        if let recorder { try recorder.finish(audioInfo: s.audioInfo, selectedStream: engine.audioDecoder?.streamIndex) }
        engine.close()
        if failed { throw FFError(code: -1, context: "playback failed") }
    }

    static func stress(_ file: String, _ opt: (String) -> String?) throws {
        let duration = Double(opt("--duration") ?? "600") ?? 600
        let start = Date(); var iterations = 0; var baseline: UInt64 = 0; var maximum: UInt64 = 0
        func rss() -> UInt64 {
            var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / 4)
            let result = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
            }
            return result == KERN_SUCCESS ? info.resident_size : 0
        }
        while Date().timeIntervalSince(start) < duration {
            try autoreleasepool {
                let engine = PlayerEngine(); defer { engine.close() }
                var request = PlayerEngine.OpenRequest(url: file); request.autoplay = false
                request.decoderPreference = .nativeVT
                try engine.open(request); engine.setVolume(0)
                let ready = Date().addingTimeInterval(5)
                while engine.state != .paused, Date() < ready { usleep(2000) }
                guard engine.state == .paused else { throw FFError(code: -1, context: "stress open failed") }
                engine.play(); let until = Date().addingTimeInterval(0.4)
                while Date() < until { _ = engine.presenter.frame(for: engine.clock.time); engine.tick(); usleep(8000) }
                engine.pause(); engine.seek(to: Double(iterations % 8) + 0.25)
                let deadline = Date().addingTimeInterval(5)
                while engine.state != .paused, Date() < deadline { usleep(2000) }
                guard engine.state == .paused, engine.presenter.current != nil else { throw FFError(code: -1, context: "stress seek failed") }
            }
            iterations += 1
            let memory = rss(); maximum = max(maximum, memory)
            if iterations == 20 { baseline = memory }
            if iterations % 50 == 0 { print("stress iterations=\(iterations) seconds=\(Int(Date().timeIntervalSince(start))) rssMB=\(memory / 1048576)"); fflush(stdout) }
        }
        let final = rss()
        print("stress PASS iterations=\(iterations) seconds=\(Int(Date().timeIntervalSince(start))) baselineMB=\(baseline / 1048576) finalMB=\(final / 1048576) maxMB=\(maximum / 1048576)")
        if baseline > 0 && final > baseline + max(128 * 1048576, baseline / 2) { throw FFError(code: -1, context: "stress memory growth exceeds budget") }
    }

    /// Seeks to a set of targets while paused and checks the presented frame lands on the target.
    static func seekTest(_ file: String, _ opt: (String) -> String?) throws {
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: file); req.autoplay = false
        if let value = opt("--decoder"), let preference = DecoderPreference(rawValue: value) { req.decoderPreference = preference }
        req.options.headers = CLICommands.headers()
        try engine.open(req)
        func waitPaused() { let d = Date().addingTimeInterval(5); usleep(20_000); while engine.state != .paused, Date() < d { usleep(2000) } }
        waitPaused()
        let fps = engine.info?.videoStreams.first?.frameRate ?? 24
        var worst = 0.0
        var missing = 0
        let dur = engine.duration
        let targets: [Double] = [7.3, 2.0, 15.51, 0.5, 11.0, 19.0, 3.33].map { min($0, dur - 0.1) }
        for t in targets {
            let t0 = Date()
            engine.seek(to: t)
            waitPaused()
            let ms = Date().timeIntervalSince(t0) * 1000
            guard let f = engine.presenter.current else {
                missing += 1
                print(String(format: "seek %.2f: no frame after %.0fms state=%@ vq=%d aq=%d vSerial=%d", t, ms, "\(engine.state)",
                             engine.videoDecoder?.output.count ?? -1, engine.audioDecoder?.output.count ?? -1, engine.videoDecoder?.output.serial ?? -1))
                continue
            }
            let err = f.pts - t
            worst = max(worst, abs(err) - (err < 0 ? f.duration : 0))
            print(String(format: "seek %6.2f -> frame %.3f (err %+.1fms, %.0fms) clock=%.3f", t, f.pts, err * 1000, ms, engine.clock.time))
        }
        print(String(format: "worst error beyond containing frame: %.1fms (1 frame = %.1fms) %@", worst * 1000, 1000 / fps, worst < 1 / fps ? "PASS" : "FAIL"))
        engine.close()
        if missing > 0 || worst >= 1 / fps { throw FFError(code: -1, context: "seek regression failed") }
    }
}

import AppKit

/// `window <file> [--duration s]`: real on-screen playback through MetalVideoView; prints display stats.
enum WindowTest {
    @MainActor static func run(_ file: String, duration: Double) throws {
        let env = ProcessInfo.processInfo.environment
        let suppressActivate = env["FREEFUSE_NO_ACTIVATE"] == "1"
            || env["FREEFUSE_BACKGROUND_TEST"] == "1"
            || env["FC_SILENT_TEST"] == "1"
            || CommandLine.arguments.contains("--no-activate")
        let bgTest = suppressActivate
            || !(env["FREEFUSE_AUTOPLAY"] ?? "").isEmpty
            || !(env["FREEFUSE_SNAPSHOT_DIR"] ?? "").isEmpty
        nonisolated(unsafe) var activity: NSObjectProtocol? = bgTest ? ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "fusecore-cli window playback"
        ) : nil
        let endActivityOnce: @MainActor () -> Void = {
            if let token = activity {
                ProcessInfo.processInfo.endActivity(token)
                activity = nil
            }
        }
        defer { endActivityOnce() }

        let app = NSApplication.shared
        app.setActivationPolicy(suppressActivate ? .accessory : .regular)
        let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 960, height: 540), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.title = "FuseCore – \(URL(fileURLWithPath: file).lastPathComponent)"
        // For renderer profiling only: keep the test surface unoccluded when another app is focused, unless background-test suppression is active.
        let keepVisibleRequested = CommandLine.arguments.contains("--keep-visible")
        if keepVisibleRequested && !suppressActivate {
            win.level = .floating
        } else if keepVisibleRequested && suppressActivate {
            print("keep_visible_suppressed=true")
        }
        let view = MetalVideoView(frame: win.contentView!.bounds)
        view.autoresizingMask = [.width, .height]
        win.contentView!.addSubview(view)
        let engine = PlayerEngine()
        view.engine = engine
        view.overlays = [engine.subtitles]
        if let a = CommandLine.arguments.firstIndex(of: "--ambient"), a + 1 < CommandLine.arguments.count { view.ambient = AmbientMode(rawValue: CommandLine.arguments[a + 1]) ?? .off }
        if let a = CommandLine.arguments.firstIndex(of: "--upscale"), a + 1 < CommandLine.arguments.count { view.upscale = UpscaleMode(rawValue: CommandLine.arguments[a + 1]) ?? .auto }
        if let a = CommandLine.arguments.firstIndex(of: "--gravity"), a + 1 < CommandLine.arguments.count { view.gravity = VideoGravity(rawValue: CommandLine.arguments[a + 1]) ?? .fit }
        if suppressActivate {
            win.orderBack(nil)
        } else {
            win.makeKeyAndOrderFront(nil)
            app.activate(ignoringOtherApps: true)
        }
        var req = PlayerEngine.OpenRequest(url: file)
        req.hardwareDecoding = !CommandLine.arguments.contains("--sw")
        if let a = CommandLine.arguments.firstIndex(of: "--sub"), a + 1 < CommandLine.arguments.count {
            let v = CommandLine.arguments[a + 1]; req.subtitle = Int(v).map { .embedded($0) } ?? .external(v)
        }
        if CommandLine.arguments.contains("--mute") || env["FC_SILENT_TEST"] == "1" {
            engine.setMuted(true)
            engine.setVolume(0)
        }
        try engine.open(req)
        var pip: PiPController?
        if CommandLine.arguments.contains("--pip"), PiPController.isSupported {
            let p = PiPController(engine: engine)
            p.displayLayer.frame = view.bounds; p.displayLayer.opacity = 0.01
            view.layer?.addSublayer(p.displayLayer)
            view.onFrame = { f in p.push(f, subtitles: engine.subtitles) }
            pip = p
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { print("PiP supported=\(PiPController.isSupported) possible=\(p.isPossible)"); p.start() }
        }
        else if CommandLine.arguments.contains("--pip") { print("Sample-buffer PiP is unsupported on native macOS; use the Mac app's AVPlayerLayer relay.") }
        let start = Date()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { t in
            MainActor.assumeIsolated {
                let s = engine.stats
                let diag = view.diagnostics
                print(String(format: "t=%.1f clock=%.2f presented=%d dropped=%d displayFPS=%.0f out=%@ edr=%@ headroom=%.2f potential=%.2f ref=%.2f state=%@ upscale=%@ render=%@ route=%@",
                             Date().timeIntervalSince(start), engine.clock.time, s.presentedFrames, s.droppedFrames, view.displayFPS,
                             view.lastConfig.map { "\($0.pixelFormat == .rgba16Float ? "rgba16F" : "bgra8")/\($0.colorSpaceName)" } ?? "-",
                             "\(diag.metalSurfaceRequestsEDR ?? false)", diag.currentHeadroom, diag.potentialHeadroom, diag.referenceHeadroom,
                             "\(engine.state)", "\(view.isUpscaling)", s.renderPath, s.videoRouteReason))
                print(String(format: "  callbacks=%d encodeCPU=%.2fms drawableWait=%.2fms GPU=%.2fms isVisible=%@ occlusion=0x%lx visible=%@ active=%@", view.displayCallbacks,
                             view.lastRenderCPUMilliseconds, view.lastDrawableWaitMilliseconds, view.lastRenderGPUMilliseconds,
                             "\(win.isVisible)", win.occlusionState.rawValue, "\(win.occlusionState.contains(.visible))", "\(app.isActive)"))
                if let pip { print("  pip active=\(pip.isActive) layerStatus=\(pip.displayLayer.sampleBufferRenderer.status.rawValue)") }
                if Date().timeIntervalSince(start) > duration || engine.state == .ended {
                    t.invalidate()
                    engine.close()
                    endActivityOnce()
                    app.terminate(nil)
                }
            }
        }
        app.run()
        endActivityOnce()
    }
}

/// `--dump-pcm out.wav`: records the PCM the engine hands to the system renderer (float32 WAV + JSON sidecar
/// with sample rate and CoreAudio channel labels) so channel mapping can be checked without listening.
final class PCMRecorder: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var data = Data()
    private var rate = 0, channels = 0
    private var labels: [UInt32] = []
    private var formatChanges = 0
    /// (media pts, first sample index) per frame, so detected events can be mapped back onto the media timeline.
    private var segments: [[Double]] = []
    init(url: URL) { self.url = url }

    func append(_ frame: AudioFrame) {
        lock.lock(); defer { lock.unlock() }
        if channels != 0, channels != frame.channels || rate != frame.sampleRate { formatChanges += 1; data.removeAll(); segments.removeAll() }
        rate = frame.sampleRate; channels = frame.channels; labels = frame.channelLabels.map { $0 }
        segments.append([frame.pts, Double(data.count / (4 * frame.channels))])
        data.append(frame.data)
    }

    func finish(audioInfo: String, selectedStream: Int?) throws {
        lock.lock(); defer { lock.unlock() }
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        let ch = UInt16(max(channels, 1)), sr = UInt32(max(rate, 1))
        wav.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + data.count)); wav.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(3); u16(ch); u32(sr); u32(sr * UInt32(ch) * 4); u16(ch * 4); u16(32)
        wav.append(contentsOf: Array("data".utf8)); u32(UInt32(data.count)); wav.append(data)
        try wav.write(to: url)
        let names: [UInt32: String] = [1: "L", 2: "R", 3: "C", 4: "LFE", 5: "Ls", 6: "Rs", 9: "Cs", 33: "Rls", 34: "Rrs"]
        let meta: [String: Any] = ["sampleRate": rate, "channels": channels, "labels": labels.map { names[$0] ?? "label\($0)" },
                                   "formatChanges": formatChanges, "audioInfo": audioInfo, "segments": segments, "selectedStream": selectedStream ?? -1,
                                   "seconds": channels > 0 && rate > 0 ? Double(data.count) / Double(4 * channels * rate) : 0]
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: url.appendingPathExtension("json"))
    }
}
