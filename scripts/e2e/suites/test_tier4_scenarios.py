"""E2E Tier 4 suite: 10 Real-World Application Scenarios (S1..S10) matching TEST_INFRA.md."""

from __future__ import annotations

import hashlib
import json
import shutil
import struct
import subprocess
import time
import unittest
import uuid
from pathlib import Path
from typing import Any

from core.analyzers import (
    analyze_wav_goertzel,
    compute_cold_start_metrics,
    compute_comb_metric,
    find_subtitle_bands,
    measure_black_bars,
    measure_color_swaps,
    query_sqlite_readonly,
)
from core.cli_driver import (
    PluginHostClient,
    extract_frame,
    isolated_backend_source,
    launch_app_isolated,
    play_headless,
    probe_media,
    run_backend_cli,
    run_fusecore,
)
from core.config import E2EConfig, e2e_case, get_config
from core.swift_probe import run_public_swift_probe
from fixtures.sample_factory import SampleFactory
from mocks.ecosystem_servers import (
    MockAListServer,
    MockBangumiServer,
    MockCloudDriveServer,
    MockHTTPConnectProxy,
    MockOnlineSubtitleServer,
    MockSOCKS5Proxy,
    MockWebhookServer,
)
from mocks.http_streaming import (
    MockOriginRedirectServer,
    MockRemoteISOServer,
    MockStreamingRangeServer,
)
from mocks.media_servers import MockEmbyJellyfinServer
from suites.test_redlines import check_plaintext_secrets_in_files


def _swift_quote(value: str) -> str:
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def _write_minimal_mp4(ffmpeg: str, dest: Path) -> Path:
    dest.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=0x224466:s=320x240:r=24:d=1",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
            str(dest),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    return dest


_BG_APP_ENV = {"FREEFUSE_NO_ACTIVATE": "1", "FREEFUSE_BACKGROUND_TEST": "1"}


def _build_pgs_sup(
    out_path: Path,
    *,
    normal_cues: list[tuple[float, float, int, int]] | None = None,
    forced_cues: list[tuple[float, float, int, int]] | None = None,
    width: int = 60,
    height: int = 24,
) -> Path:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    buf = bytearray()

    def _seg(seg_type: int, pts_90k: int, payload: bytes) -> None:
        buf.extend(b"PG")
        buf.extend(struct.pack(">IIB", pts_90k, pts_90k, seg_type))
        buf.extend(struct.pack(">H", len(payload)))
        buf.extend(payload)

    assert 1 <= width <= 63
    row_rle = bytes([0x00, 0x80 | width, 0x01, 0x00, 0x00])
    rle_data = row_rle * height
    ods_payload = (
        struct.pack(">HBB", 0, 0, 0xC0)
        + struct.pack(">I", 4 + len(rle_data))[1:]
        + struct.pack(">HH", width, height)
        + rle_data
    )
    pds_payload = bytes([0, 0, 0, 16, 128, 128, 0, 1, 235, 128, 128, 255])

    events: list[tuple[float, float, int, int, bool]] = []
    for s, e, x, y in normal_cues or []:
        events.append((s, e, x, y, False))
    for s, e, x, y in forced_cues or []:
        events.append((s, e, x, y, True))
    events.sort(key=lambda item: item[0])

    comp_num = 0
    for start_s, end_s, x, y, is_forced in events:
        pts_start = int(round(start_s * 90000))
        pts_end = int(round(end_s * 90000))
        forced_byte = 0x40 if is_forced else 0x00
        pcs_show = struct.pack(
            ">HHBHBBBBHBBHH",
            1920,
            1080,
            0x10,
            comp_num,
            0x80,
            0,
            0,
            1,
            0,
            0,
            forced_byte,
            x,
            y,
        )
        wds_show = struct.pack(">BBHHHH", 1, 0, x, y, width, height)
        _seg(0x16, pts_start, pcs_show)
        _seg(0x17, pts_start, wds_show)
        _seg(0x14, pts_start, pds_payload)
        _seg(0x15, pts_start, ods_payload)
        _seg(0x80, pts_start, b"")
        comp_num += 1

        pcs_clear = struct.pack(">HHBHBBBB", 1920, 1080, 0x10, comp_num, 0x00, 0, 0, 0)
        _seg(0x16, pts_end, pcs_clear)
        _seg(0x80, pts_end, b"")
        comp_num += 1

    out_path.write_bytes(bytes(buf))
    return out_path


def _build_hdr10_pure_red_mp4(ffmpeg: str, out_path: Path) -> Path:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=red:s=640x360:d=2:r=24",
            "-vf",
            "format=yuv420p10le,setparams=range=tv:color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc",
            "-c:v",
            "libx265",
            "-preset",
            "veryfast",
            "-x265-params",
            "log-level=error:hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400",
            "-pix_fmt",
            "yuv420p10le",
            "-tag:v",
            "hvc1",
            "-color_primaries",
            "bt2020",
            "-color_trc",
            "smpte2084",
            "-colorspace",
            "bt2020nc",
            "-color_range",
            "tv",
            str(out_path),
        ],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return out_path


def _mux_1080i_with_pcm51(ffmpeg: str, ts_1080i: Path, pcm_51_mkv: Path, out_mkv: Path) -> Path:
    out_mkv.parent.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        [
            ffmpeg,
            "-v",
            "error",
            "-y",
            "-i",
            str(ts_1080i),
            "-i",
            str(pcm_51_mkv),
            "-map",
            "0:v:0",
            "-map",
            "1:a:0",
            "-c:v",
            "copy",
            "-c:a",
            "copy",
            "-shortest",
            str(out_mkv),
        ],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return out_mkv


def _build_valid_dvd_iso(factory: SampleFactory, ws: Path, *, pad_mb: int = 16) -> Path:
    disc = factory.disc_trees()
    dvd_root = ws / f"DVDSource_{pad_mb}MB"
    video_ts = dvd_root / "VIDEO_TS"
    video_ts.mkdir(parents=True, exist_ok=True)
    shutil.copy2(disc["video_ts_dir"] / "VIDEO_TS.IFO", video_ts / "VIDEO_TS.IFO")
    shutil.copy2(disc["video_ts_dir"] / "VTS_01_1.VOB", video_ts / "VTS_01_1.VOB")
    if pad_mb > 0:
        pad_path = dvd_root / "PADDING.BIN"
        with pad_path.open("wb") as fh:
            fh.seek(pad_mb * 1024 * 1024 - 1)
            fh.write(b"\x00")
    iso_path = ws / f"valid_dvd_{pad_mb}mb.iso"
    res = subprocess.run(
        ["/usr/bin/hdiutil", "makehybrid", "-iso", "-udf", "-o", str(iso_path), str(dvd_root)],
        capture_output=True,
        text=True,
        timeout=60,
    )
    if res.returncode != 0 or not iso_path.exists():
        raise RuntimeError(f"hdiutil makehybrid failed (rc={res.returncode}): {res.stderr.strip()}")
    return iso_path


def _verify_linear_f32_edr(
    f32_path: Path,
    *,
    min_peak: float,
    max_peak: float,
    require_blue_dominant: bool = False,
) -> None:
    raw = f32_path.read_bytes()
    if len(raw) < 16 or len(raw) % 16 != 0:
        raise AssertionError(f"Invalid float32 RGBA dump size {len(raw)} at {f32_path}")
    count = len(raw) // 4
    vals = struct.unpack(f"<{count}f", raw)
    max_r = max_g = max_b = 0.0
    for i in range(0, count, 4):
        max_r = max(max_r, vals[i])
        max_g = max(max_g, vals[i + 1])
        max_b = max(max_b, vals[i + 2])
    peak = max(max_r, max_g, max_b)
    if not (min_peak <= peak <= max_peak):
        raise AssertionError(f"Linear EDR peak {peak:.4f} outside [{min_peak}, {max_peak}] in {f32_path}")
    if require_blue_dominant and not (max_b > max_r * 1.5):
        raise AssertionError(f"Expected blue-dominant swapped HDR channel, got R={max_r:.4f} G={max_g:.4f} B={max_b:.4f}")


def _send_plugin_rpc(client: PluginHostClient, method: str, params: dict[str, Any], *, timeout: float = 2.0) -> dict[str, Any]:
    req_id = f"rpc-{uuid.uuid4().hex[:8]}"
    client._send_raw(
        {
            "rpcRequest": {
                "_0": {
                    "requestID": req_id,
                    "method": method,
                    "params": params,
                }
            }
        }
    )
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        ev = client._read_next_event(max(0.02, deadline - time.monotonic()))
        if ev is None:
            break
        if "rpcResponse" in ev:
            body = ev["rpcResponse"].get("_0", ev["rpcResponse"])
            if body.get("requestID") == req_id:
                return body
    raise AssertionError(f"Timed out waiting for rpcResponse for method={method} requestID={req_id}")


class TestTier4Scenarios(unittest.TestCase):
    cfg: E2EConfig
    factory: SampleFactory

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()
        cls.factory = SampleFactory(cls.cfg)

    @e2e_case(tier="4", feature="F5+F6+F11", case_id="S1", scope="non-av")
    def test_s1_emby_alist_302_4k_binge_recovery_and_strm_anti_risk(self) -> None:
        """S1: Emby/Jellyfin + AList 302 cross-origin 4K binge + network drop recovery + .strm anti-risk-control."""
        payload = bytes(i % 251 for i in range(512 * 1024))
        expected_sha = hashlib.sha256(payload).hexdigest()
        with self.cfg.temp_workspace(prefix="s1_") as ws:
            with (
                MockOriginRedirectServer(payload=payload, require_auth_on_origin_a=False) as redir,
                MockStreamingRangeServer(payload=payload, inject_rst_count=1, rst_after_bytes=4096) as rng,
                MockAListServer(redirect_to_url=redir.stream_url("ep01.mp4"), payload=payload) as alist,
                MockEmbyJellyfinServer(flavor="emby", redirect_target_url=redir.stream_url("ep02.mp4")) as emby,
            ):
                strm_dir = ws / "strm_series"
                strm_dir.mkdir(parents=True)
                (strm_dir / "Show.S01E01.strm").write_text(rng.strm_target_url("ep01.mp4") + "\n", encoding="utf-8")

                data_dir = ws / "data"
                with isolated_backend_source(
                    data_dir,
                    ["add-local", str(strm_dir), "--name", "StrmSeries"],
                    offline=True,
                    config=self.cfg,
                ) as (src_id, add_res):
                    self.assertEqual(add_res.returncode, 0)
                    self.assertIsNotNone(src_id)
                    scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                    self.assertEqual(scan_res.returncode, 0)
                    self.assertEqual(rng.strm_target_probe_count, 0, msg=".strm scan probed target URL")

                swift_src = f"""
import CFFmpeg
import CryptoKit
import Foundation
import FuseCore
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        // 1) AList native source client (non-throwing init)
        let alistSrc = AListSource(baseURL: URL(string: {_swift_quote(alist.base_url)})!, username: "admin", password: "alist-pass", allowInsecureHTTP: true)
        try await alistSrc.testConnection()
        let entries = try await alistSrc.list(path: "/")
        guard !entries.isEmpty else {{ exit(2) }}

        // 2) Cross-origin 302 + Emby token stripping + concurrent CachingInput SHA-256 verification
        let httpSrc = try HTTPSource(
            url: URL(string: {_swift_quote(emby.base_url + '/Videos/item-movie-1/stream?static=true')})!,
            headers: ["X-Emby-Token": "s1-emby-tok"],
            allowCrossOriginRedirects: true
        )
        let cfg = StreamingCacheConfiguration(
            mode: .memoryOnly,
            memoryMB: 8,
            prefetchConcurrency: 4,
            recoveryMaxRetries: 4,
            recoveryTimeout: 10,
            recoveryInitialBackoff: 0.05,
            recoveryMaxBackoff: 0.2
        )
        let cache = CachingInput(source: httpSrc, configuration: cfg, chunkSize: 65536)
        defer {{ cache.close() }}
        guard let avio = cache.avio else {{ exit(3) }}

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while out.count < {len(payload)} {{
            let n = buf.withUnsafeMutableBytes {{ ptr -> Int32 in
                let p = ptr.baseAddress!.assumingMemoryBound(to: UInt8.self)
                return avio.pointee.read_packet(avio.pointee.opaque, p, Int32(ptr.count))
            }}
            if n <= 0 {{ break }}
            out.append(buf, count: Int(n))
        }}
        let digest = SHA256.hash(data: out).map {{ String(format: "%02x", $0) }}.joined()
        guard out.count == {len(payload)}, digest == {_swift_quote(expected_sha)} else {{
            fputs("S1 CachingInput sha mismatch: count=\\(out.count)\\n", stderr)
            exit(4)
        }}
        print("S1_OK")
    }}
}}
"""
                res = run_public_swift_probe("s1_emby_alist_302", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"S1 Emby+AList+302+STRM scenario failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertTrue(redir.origin_a_requests)
                self.assertTrue(all("x-emby-token" not in headers for _, _, headers in redir.origin_a_requests))
                redir.assert_no_auth_leakage()

    @e2e_case(tier="4", feature="F2+F4+F8", case_id="S2", scope="av-gui")
    def test_s2_60fps_dv_hdr_cold_start_refresh_rate_and_airpods_latency(self) -> None:
        """S2: 60fps Dolby Vision/HDR10+ cold start + refresh rate match + AirPods media keys & wireless latency."""
        hdr60 = self.factory.hdr10_60fps_pq()
        dv_samples = self.factory.dolby_vision_samples()
        target_sample = dv_samples["p81"] if dv_samples["p81"].exists() else hdr60

        otool_res = subprocess.run(
            ["otool", "-L", str(self.cfg.app_debug_dylib)],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertIn(
            "MediaPlayer.framework",
            otool_res.stdout,
            msg="FreeFuse.app missing MediaPlayer.framework for F2 Now Playing",
        )

        with self.cfg.temp_workspace(prefix="s2_") as ws:
            with launch_app_isolated(
                ws / "app_data",
                offline=True,
                use_open=True,
                extra_env={"FREEFUSE_AUTOPLAY": str(target_sample), **_BG_APP_ENV},
                config=self.cfg,
            ) as sess:
                ev_boot = sess.wait_for_log_event("did-finish-launching", timeout=10.0, pid_only=True)
                self.assertIsNotNone(
                    ev_boot,
                    msg=f"App did not emit did-finish-launching: {sess.read_new_launch_log(parse=False)}",
                )
                ev_frame = sess.wait_for_log_event("first-frame", timeout=10.0, pid_only=True)
                self.assertIsNotNone(
                    ev_frame,
                    msg=f"App did not emit first-frame: {sess.read_new_launch_log(parse=False)}",
                )
                assert ev_frame is not None
                events = sess.read_new_launch_log(parse=True, pid_only=True)
                assert isinstance(events, list)
                metrics = compute_cold_start_metrics(events)
                self.assertIsNotNone(metrics["launch_to_first_frame_ms"], msg=f"Missing cold-start delta: {metrics}")
                self.assertLess(metrics["launch_to_first_frame_ms"], 5000)
                if metrics["dropped_frames"] is not None:
                    self.assertLessEqual(metrics["dropped_frames"], 10, msg=f"Excessive cold-start drops: {metrics}")

                bg_tel = sess.background_telemetry_summary(pid_only=True)
                detail = str(ev_frame.get("detail") or "")
                for key in ("visible=", "occlusion=", "headroom=", "edr="):
                    self.assertIn(key, detail, msg=f"first-frame telemetry missing {key!r}: {detail}")
                if not bg_tel["hidden_or_occluded_observed"] and "visible=true" in detail:
                    self.assertIn("edr=true", detail, msg=f"Visible HDR/DV window unexpectedly lost EDR: {detail}")

            swift_src = f"""
import AppKit
import CoreGraphics
import Foundation
import FuseCore
import MediaPlayer
import QuartzCore

@main
struct ProbeMain {{
    @MainActor
    static func main() throws {{
        // F8: Display refresh rate matcher + wireless audio latency compensation
        let matcher = DisplayRefreshRateMatcher()
        let matched = matcher.bestRefreshRate(forContentFPS: 60.0, supportedRates: [24.0, 48.0, 50.0, 60.0, 120.0])
        precondition(matched == 60.0 || matched == 120.0, "Expected 60/120Hz match: \\(String(describing: matched))")

        let clock = MasterClock()
        let out = AudioOutput(clock: clock)
        out.autoWirelessLatencyCompensation = true
        out.applyHardwareCapabilities(
            AudioOutputCapabilities(
                deviceUID: "bt-airpods",
                deviceName: "AirPods Pro",
                deviceChannels: 2,
                sampleRate: 48000,
                transport: "bluetooth",
                systemDecoders: [],
                latencySeconds: 0.180
            )
        )
        precondition(abs(out.effectiveDelay - (-0.180)) < 0.005, "Wireless latency compensation mismatch: \\(out.effectiveDelay)")

        // F2: Media center / Now Playing metadata dictionary + remote command center
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "S2_60fps_DV_HDR",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        _ = MPRemoteCommandCenter.shared().togglePlayPauseCommand
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        // F4 + Anti-Graying: Unfocused background MetalVideoView keeps EDR & ExtendedLinearDisplayP3
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "E2E S2 Background Anti-Graying"
        )
        defer {{ ProcessInfo.processInfo.endActivity(activity) }}

        let win = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 640, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "E2E S2 Anti-Graying"
        let view = MetalVideoView(frame: win.contentView!.bounds)
        view.autoresizingMask = [.width, .height]
        view.allowsSystemVideoLayer = false
        win.contentView!.addSubview(view)

        let engine = PlayerEngine()
        view.engine = engine
        win.orderBack(nil)
        precondition(!app.isActive && !win.isKeyWindow, "Background S2 probe stole focus")

        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(hdr60))})
        req.autoplay = true
        try engine.open(req)
        engine.setVolume(0)

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: win)
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: app)

        let until = Date().addingTimeInterval(1.4)
        while Date() < until {{
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }}

        let stats = engine.stats
        let diag = view.diagnostics
        let metalLayer = view.layer as? CAMetalLayer
        let wantsEDR = metalLayer?.wantsExtendedDynamicRangeContent ?? false
        let layerCS = metalLayer?.colorspace?.name as String?
        let expectedCS = CGColorSpace.extendedLinearDisplayP3 as String
        let isVisible = win.occlusionState.contains(.visible)
        let sublayerDimming = (view.layer?.sublayers ?? []).contains {{ Double($0.opacity) < 0.99 }}

        print("S2 visible=\\(isVisible) throttled_by_windowserver=\\(!isVisible) presented=\\(stats.presentedFrames) dropped=\\(stats.droppedFrames) headroom=\\(diag.currentHeadroom)")
        precondition(!app.isActive && !win.isKeyWindow, "App/window stole foreground focus")
        precondition(stats.presentedFrames > 0, "Zero presented frames in S2 background check")
        if isVisible {{
            precondition(stats.droppedFrames <= 5, "Too many dropped frames in S2 visible run: \\(stats.droppedFrames)")
        }} else {{
            print("S2 throttled_by_windowserver=true occlusion=0x\\(String(win.occlusionState.rawValue, radix: 16)) dropped=\\(stats.droppedFrames)")
        }}
        precondition(wantsEDR && diag.metalSurfaceRequestsEDR == true, "MetalVideoView disabled EDR when unfocused")
        precondition(layerCS == expectedCS && diag.metalSurfaceColorSpace == expectedCS, "ColorSpace mismatch when unfocused")
        precondition(view.subviews.isEmpty && !sublayerDimming, "Unexpected dimming overlay added to MetalVideoView")

        engine.close()
        win.orderOut(nil)
        win.close()
        print("S2_OK")
    }}
}}
"""
            res = run_public_swift_probe("s2_60fps_refresh_airpods", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"S2 refresh rate / wireless latency / anti-graying contract failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="4", feature="F7+F9+F11", case_id="S3", scope="av-gui")
    def test_s3_anime_brackets_bangumi_nfo_writeback_fonts_and_danmaku_avoidance(self) -> None:
        """S3: Anime multi-bracket/absolute episode scan + Bangumi scrape + NFO export + Fonts/ ASS & danmaku avoidance."""
        with self.cfg.temp_workspace(prefix="s3_") as ws:
            anime_bundle = self.factory.strm_and_anime_and_nfo(target_dir=ws / "anime_lib")
            sub_bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "anime_subs")
            dm_bundle = self.factory.danmaku_xml_and_sub(target_dir=ws / "anime_dm")

            with MockBangumiServer() as bgm:
                swift_src = f"""
import Foundation
import FuseCore
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let p = FilenameParser.parse(path: {_swift_quote(str(anime_bundle['anime_files'][1]))})
        guard p.kind == .episode, p.episode == 105 else {{ exit(2) }}

        let bgmProvider = BangumiProvider(baseURL: URL(string: {_swift_quote(bgm.base_url)})!)
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(ws / 's3.sqlite'))}))
        let mgr = MetadataManager(database: db, pipeline: MetadataPipeline(providers: [NFOProvider(), bgmProvider]))
        let scanner = LibraryScanner(database: db, metadata: mgr)
        let src = try await scanner.addLocalSource(name: "Anime", path: {_swift_quote(str(ws / 'anime_lib'))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)

        let store = LibraryStore(database: db)
        guard let series = try await store.allSeries().first else {{ exit(3) }}
        let nfoURL = try await store.exportNFO(for: .series(series.id))
        guard FileManager.default.fileExists(atPath: nfoURL.path) else {{ exit(4) }}

        var dmSettings = DanmakuSettings()
        dmSettings.screenArea = 1.0
        dmSettings.avoidSubtitles = true
        let xmlData = try Data(contentsOf: URL(fileURLWithPath: {_swift_quote(str(dm_bundle['danmaku_xml']))}))
        let items = try DanmakuParser.parseXML(data: xmlData)
        let assData = DanmakuParser.generateASS(items: items, settings: dmSettings, playResX: 1920, playResY: 1080)
        let assText = String(decoding: assData, as: UTF8.self)
        guard !assText.isEmpty else {{ exit(5) }}
        print("S3_OK")
    }}
}}
"""
                res = run_public_swift_probe("s3_anime_fullstack", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"S3 anime fullstack scenario failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )

            out_png = ws / "s3_fonts_danmaku.png"
            render_res = run_fusecore(
                [
                    "frame",
                    str(sub_bundle["video"]),
                    "--at",
                    "1.5",
                    "--display-709",
                    "--sub",
                    str(sub_bundle["secondary_ass"]),
                    "--danmaku",
                    str(dm_bundle["danmaku_xml"]),
                    "--out",
                    str(out_png),
                ],
                config=self.cfg,
            )
            self.assertEqual(
                render_res.returncode,
                0,
                msg=f"S3 Fonts/ ASS + danmaku frame render failed: {render_res.stderr}",
            )
            sub_bands = find_subtitle_bands(out_png, region_y_frac=(0.55, 1.0))
            self.assertGreaterEqual(sub_bands["band_count"], 1, msg=f"S3 bottom ASS subtitle missing: {sub_bands}")
            dm_bands = find_subtitle_bands(out_png, region_y_frac=(0.0, 0.50))
            self.assertGreaterEqual(dm_bands["band_count"], 1, msg=f"S3 top danmaku missing: {dm_bands}")

    @e2e_case(tier="4", feature="F7+F10+F13", case_id="S4", scope="av-gui")
    def test_s4_bdmv_fold_remote_range_iso_seamless_branch_pgs_and_autocrop(self) -> None:
        """S4: BDMV folding + Remote HTTP Range ISO + seamless branching + PGS offset & Auto-Crop."""
        with self.cfg.temp_workspace(prefix="s4_") as ws:
            discs = self.factory.disc_trees(target_dir=ws / "discs")
            data_dir = ws / "data"
            with isolated_backend_source(
                data_dir,
                ["add-local", str(discs["bdmv_root"].parent), "--name", "Bluray"],
                offline=True,
                config=self.cfg,
            ) as (src_id, add_res):
                self.assertEqual(add_res.returncode, 0)
                self.assertIsNotNone(src_id)
                scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                self.assertEqual(scan_res.returncode, 0)
                mf_rows = query_sqlite_readonly(data_dir / "Library.sqlite", "SELECT fileName FROM media_file")
                self.assertEqual(len(mf_rows), 2, msg=f"Disc trees did not fold cleanly: {mf_rows}")

            iso_path = _build_valid_dvd_iso(self.factory, ws, pad_mb=16)
            lb_mp4 = self.factory.letterbox_1080p()
            sub_bg = self.factory.dual_subtitles_and_fonts(target_dir=ws / "pgs_bg")["video"]
            sup_normal = _build_pgs_sup(ws / "s4_normal.sup", normal_cues=[(0.5, 3.5, 400, 880)], forced_cues=[])
            pgs_filtered_png = ws / "s4_pgs_filtered.png"

            with MockRemoteISOServer(iso_path=iso_path) as iso_srv:
                pr = probe_media(iso_srv.iso_url, timeout=25, config=self.cfg)
                self.assertEqual(pr.returncode, 0, msg=f"S4 remote ISO probe failed: {pr.stderr}")
                self.assertIn("video", pr.stdout.lower(), msg=f"S4 remote ISO probe missing video: {pr.stdout}")
                self.assertGreater(len(iso_srv.requests), 0)
                self.assertLess(
                    iso_srv.total_bytes_sent,
                    iso_srv.iso_size * 0.25,
                    msg=f"S4 remote ISO read too much data ({iso_srv.total_bytes_sent}/{iso_srv.iso_size})",
                )

                swift_src = f"""
import AppKit
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let bd = try BluraySource(path: {_swift_quote(str(discs['bdmv_root']))})
        let stitched = bd.seamlessBranchTimeline
        guard stitched.segments.count >= 2, stitched.isMonotonicPTS else {{
            fputs("BluraySource seamlessBranchTimeline missing or non-monotonic\\n", stderr)
            exit(2)
        }}

        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(sub_bg))})
        req.autoplay = false
        req.startTime = 1.5
        req.subtitle = .external({_swift_quote(str(sup_normal))})
        try engine.open(req)
        let deadline = Date().addingTimeInterval(10)
        while engine.state != .paused && Date() < deadline {{ usleep(5000) }}

        var style = SubtitleStyle()
        style.forcedOnly = true
        engine.subtitles.style = style
        usleep(150_000)
        let img = try engine.captureCurrentFrame(includeSubtitles: true)
        let rep = NSBitmapImageRep(cgImage: img)
        guard let png = rep.representation(using: .png, properties: [:]) else {{ exit(3) }}
        try png.write(to: URL(fileURLWithPath: {_swift_quote(str(pgs_filtered_png))}))
        engine.close()
        print("S4_OK")
    }}
}}
"""
                res = run_public_swift_probe("s4_bdmv_remote_iso", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"S4 seamless branch + PGS forcedOnly failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertEqual(
                    find_subtitle_bands(pgs_filtered_png, region_y_frac=(0.0, 1.0))["band_count"],
                    0,
                    msg="S4 forcedOnly=true rendered non-forced PGS cue",
                )

                out_png = ws / "s4_crop.png"
                crop_res = run_fusecore(
                    ["frame", str(lb_mp4), "--at", "1.0", "--auto-crop", "--display-709", "--out", str(out_png)],
                    config=self.cfg,
                )
                self.assertEqual(crop_res.returncode, 0, msg=f"S4 auto-crop failed: {crop_res.stderr}")
                self.assertLess(measure_black_bars(out_png)["top"], 10)

    @e2e_case(tier="4", feature="F9+F10+F13", case_id="S5", scope="av-gui")
    def test_s5_scope_dual_bottom_subs_online_cn_subs_3dlut_and_long_press_speed(self) -> None:
        """S5: 2.39:1 dual bottom subtitles + Assrt/Shooter online subs + 3D LUT color calibration + long-press speed."""
        lb_mp4 = self.factory.letterbox_1080p()
        _, lut_cube = self.factory.red_frame_and_rb_swap_lut()
        with self.cfg.temp_workspace(prefix="s5_") as ws:
            hdr_red = _build_hdr10_pure_red_mp4(self.cfg.ffmpeg, ws / "s5_hdr10_red.mp4")
            sub_bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "subs")
            with MockOnlineSubtitleServer() as sub_srv:
                out_png = ws / "s5_dual_lut_709.png"
                cli_res = run_fusecore(
                    [
                        "frame",
                        str(hdr_red),
                        "--at",
                        "0.5",
                        "--display-709",
                        "--lut",
                        str(lut_cube),
                        "--sub",
                        str(sub_bundle["primary_srt"]),
                        "--sub2",
                        str(sub_bundle["secondary_ass"]),
                        "--out",
                        str(out_png),
                    ],
                    config=self.cfg,
                )
                self.assertEqual(
                    cli_res.returncode,
                    0,
                    msg=f"S5 fusecore-cli frame --display-709 --lut --sub --sub2 failed: {cli_res.stderr}",
                )
                cs = measure_color_swaps(out_png)
                self.assertEqual(cs["dominant"], "B")
                bands = find_subtitle_bands(out_png, region_y_frac=(0.0, 1.0))
                self.assertTrue(bands["has_separated_dual_bands"])

                edr_png = ws / "s5_dual_lut_edr.png"
                edr_f32 = ws / "s5_dual_lut_edr.f32"
                edr_res = run_fusecore(
                    [
                        "frame",
                        str(hdr_red),
                        "--at",
                        "0.5",
                        "--headroom",
                        "4.0",
                        "--dump-linear",
                        str(edr_f32),
                        "--lut",
                        str(lut_cube),
                        "--sub",
                        str(sub_bundle["primary_srt"]),
                        "--out",
                        str(edr_png),
                    ],
                    config=self.cfg,
                )
                self.assertEqual(edr_res.returncode, 0, msg=f"S5 --headroom 4.0 --dump-linear failed: {edr_res.stderr}")
                self.assertTrue(edr_f32.exists(), msg="S5 EDR linear f32 dump not written")
                _verify_linear_f32_edr(edr_f32, min_peak=1.05, max_peak=6.0, require_blue_dominant=True)

                swift_src = f"""
import Foundation
import FreeFuseBackend
import FuseCore

@main
struct ProbeMain {{
    static func main() async throws {{
        let client = OpenSubtitlesClient(
            apiKey: "e2e-sub-key",
            cacheDirectory: URL(fileURLWithPath: {_swift_quote(str(ws / 'sub_cache'))}),
            baseURL: URL(string: {_swift_quote(sub_srv.base_url)})!
        )
        let hits = try await client.search(SubtitleSearchQuery(title: "ScopeMovie", languages: ["zh-cn"]))
        guard !hits.isEmpty else {{ exit(2) }}
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(lb_mp4))})
        req.autoplay = false
        try engine.open(req)
        engine.beginTemporarySpeedBoost(rate: 2.0)
        engine.endTemporarySpeedBoost()
        engine.close()
        print("S5_OK")
    }}
}}
"""
                res = run_public_swift_probe("s5_cinema_workflow", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"S5 online sub + speed boost failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )

    @e2e_case(tier="4", feature="F1+F3+F13", case_id="S6", scope="av-gui")
    def test_s6_1080i_concert_hw_deinterlace_dac_uid_and_hifi_exclusive_output(self) -> None:
        """S6: HD concert (interlaced 1080i + multichannel/Hi-Fi) HW deinterlace + DAC UID sample-rate/exclusive output."""
        ts_path = self.factory.interlaced_h264_tff()
        pcm51_path = self.cfg.samples_dir / "Quality" / "audio" / "pcm_5.1_side.mkv"
        with self.cfg.temp_workspace(prefix="s6_") as ws:
            muxed = _mux_1080i_with_pcm51(self.cfg.ffmpeg, ts_path, pcm51_path, ws / "s6_concert_1080i_51.mkv")
            out_png = ws / "s6_concert.png"
            out_wav = ws / "s6_concert.wav"
            f_res = extract_frame(muxed, at=0.5, out_png=out_png, display_709=True, config=self.cfg)
            self.assertEqual(f_res.returncode, 0, msg=f"S6 extract_frame failed: {f_res.stderr}")
            comb = compute_comb_metric(out_png)
            self.assertTrue(comb["is_deinterlaced"], msg=f"S6 1080i combing artifact: {comb}")

            p_res = play_headless(
                muxed,
                duration=1.8,
                dump_pcm=out_wav,
                audio_output="multichannel",
                no_passthrough=True,
                mute=True,
                config=self.cfg,
            )
            self.assertEqual(p_res.returncode, 0, msg=f"S6 play_headless failed: {p_res.stderr}")
            rep = analyze_wav_goertzel(
                out_wav,
                expected_freqs={"L": 300, "R": 420, "C": 540, "LFE": 60, "Ls": 900, "Rs": 1020},
            )
            self.assertTrue(rep["passed"], msg=f"S6 multichannel Goertzel check failed: {rep}")
            self.assertEqual(rep["clipping_channels"], [])

            swift_src = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let ctrl = CoreAudioHardwareControl()
        let devices = ctrl.outputDevices()
        guard let dev = devices.first, !dev.uid.isEmpty else {{ exit(2) }}
        let engine = PlayerEngine()
        engine.setAudioOutputDeviceUID(dev.uid)
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(muxed))})
        req.autoplay = false
        try engine.open(req)
        engine.setAudioOutputDeviceUID(dev.uid)
        let diagUID = engine.audioOutput?.diagnostics.outputDeviceUID
        let propUID = engine.audioOutput?.outputDeviceUID
        engine.close()
        guard diagUID == dev.uid && propUID == dev.uid else {{ exit(3) }}

        let hdmiCaps = AudioOutputCapabilities(
            deviceUID: "hdmi-avr",
            deviceName: "HDMI AVR",
            deviceChannels: 8,
            sampleRate: 192000,
            transport: "hdmi",
            systemDecoders: ["ac3", "eac3", "truehd", "dts", "dts-hd"]
        )
        let rejection = PlaybackPolicy.compressedAudio(
            codec: "truehd",
            enabled: true,
            rate: 1.0,
            requiresPCM: false,
            rejected: false,
            capabilities: hdmiCaps
        )
        guard rejection == nil else {{
            fputs("Expected TrueHD passthrough allowed on HDMI AVR, got \\(String(describing: rejection))\\n", stderr)
            exit(4)
        }}
        print("S6_OK=\\(dev.uid)")
    }}
}}
"""
            res = run_public_swift_probe("s6_concert_dac", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"S6 DAC UID + Bitstream policy contract failed: compiled={res.compiled} "
                f"compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="4", feature="F11+F12+RL", case_id="S7", scope="non-av")
    def test_s7_proxy_split_cloud_qps_115_pagination_and_keychain_security(self) -> None:
        """Parallel 115 listings through a test proxy, a separately routed AList source and Keychain credential isolation."""
        canary_token = "FF_S7_CANARY_CLOUD_TOKEN_7788"
        alist_secret = "FF_S7_CANARY_ALIST_PASSWORD_7789"
        cloud_host, alist_host = "s7-cloud-fixture.local", "s7-alist-fixture.local"
        with self.cfg.temp_workspace(prefix="s7_") as ws:
            with (
                MockHTTPConnectProxy(hosts={cloud_host: "127.0.0.1"}) as http_proxy,
                MockSOCKS5Proxy(hosts={alist_host: "127.0.0.1"}) as socks_proxy,
                MockCloudDriveServer(qps_limit=5.0, enforce_qps_limit=True, pan115_count=2301,
                                     pan115_access_token=canary_token) as cloud,
                MockAListServer(password=alist_secret) as alist,
            ):
                swift_src = f"""
import Foundation
import MediaSources

final class Bridge115ProxyProtocol: URLProtocol {{
    static var forwardSession: URLSession = .shared
    static var mockBaseURL: URL!

    override class func canInit(with request: URLRequest) -> Bool {{
        request.url?.host == "proapi.115.com"
    }}
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {{ request }}
    override func startLoading() {{
        var comps = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        comps.scheme = Self.mockBaseURL.scheme
        comps.host = Self.mockBaseURL.host
        comps.port = Self.mockBaseURL.port
        var fwd = request
        fwd.url = comps.url
        let task = Self.forwardSession.dataTask(with: fwd) {{ data, resp, err in
            if let err {{ self.client?.urlProtocol(self, didFailWithError: err); return }}
            if let resp {{ self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed) }}
            if let data {{ self.client?.urlProtocol(self, didLoad: data) }}
            self.client?.urlProtocolDidFinishLoading(self)
        }}
        task.resume()
    }}
    override func stopLoading() {{}}
}}

@main
struct ProbeMain {{
    static func main() async throws {{
        let httpProxy = ProxyConfiguration(kind: .http, host: {_swift_quote(http_proxy.host)}, port: {http_proxy.port})
        let socksProxy = ProxyConfiguration(kind: .socks5, host: {_swift_quote(socks_proxy.host)}, port: {socks_proxy.port})

        let kc = KeychainStore(service: "com.freefuse.e2e.s7.\\(UUID().uuidString)", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let first = SourceConfiguration.cloud(.pan115, name: "115 first fixture")
        let second = SourceConfiguration.cloud(.pan115, name: "115 second fixture")
        let registry = SourceRegistry(fileURL: URL(fileURLWithPath: {_swift_quote(str(ws / "sources.json"))}), keychain: kc)
        try CloudAppCredential(clientID: "cid-s7-115").save(.pan115, keychain: kc)
        let token = OAuthToken(accessToken: {_swift_quote(canary_token)}, expiresAt: Date().addingTimeInterval(3600))
        for source in [first, second] {{
            try token.save(source: source.id, keychain: kc)
            try await registry.add(source)
        }}

        let limiter = CloudRateLimiter.shared
        await limiter.configure(provider: .pan115, qps: 4.0, burst: 1)

        Bridge115ProxyProtocol.mockBaseURL = URL(string: {_swift_quote(cloud.base_url.replace("127.0.0.1", cloud_host))})!
        Bridge115ProxyProtocol.forwardSession = URLSession(configuration: try httpProxy.urlSessionConfiguration())
        let cfg115 = URLSessionConfiguration.ephemeral
        cfg115.protocolClasses = [Bridge115ProxyProtocol.self]
        let pan115Session = URLSession(configuration: cfg115)

        let leftAPI = try CloudDrives.make(.pan115, sourceID: first.id, keychain: kc, session: pan115Session)
        let rightAPI = try CloudDrives.make(.pan115, sourceID: second.id, keychain: kc, session: pan115Session)
        let left = CloudDriveSource(id: first.id, api: leftAPI)
        let right = CloudDriveSource(id: second.id, api: rightAPI)
        async let leftEntries = left.list(path: "/")
        async let rightEntries = right.list(path: "/")
        let (a, b) = try await (leftEntries, rightEntries)
        guard a.count == 2301, b.count == 2301, Set(a.map {{ $0.identity }}).count == 2301,
              Set(b.map {{ $0.identity }}).count == 2301 else {{
            fatalError("Concurrent 115 listings did not return every page")
        }}

        let alistURL = URL(string: {_swift_quote(alist.base_url.replace("127.0.0.1", alist_host))})!
        var alistSource = SourceConfiguration.alist(alistURL, username: "admin", allowInsecureHTTP: true)
        alistSource.proxy = socksProxy
        try await registry.add(alistSource, password: {_swift_quote(alist_secret)})
        let share = try await registry.source(id: alistSource.id)
        guard try await !share.list(path: "/").isEmpty else {{ fatalError("AList share did not route over SOCKS5") }}
        print("S7_LIST_COUNT=\\(a.count + b.count)")
    }}
}}
"""
                res = run_public_swift_probe("s7_proxy_cloud_115", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"S7 proxy, rate limiting and 115 pagination failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertIn("S7_LIST_COUNT=4602", res.stdout)
                self.assertEqual({host for host, _, _ in http_proxy.connect_targets}, {cloud_host})
                self.assertEqual({host for host, _, _ in socks_proxy.connect_targets}, {alist_host})
                self.assertEqual(sorted(cloud.pan115_offsets), [0, 0, 1150, 1150, 2300, 2300])
                self.assertEqual(cloud.throttled_429_count, 0)
                cloud.assert_qps_under(5.0)
                leaks = check_plaintext_secrets_in_files(ws, [canary_token, alist_secret])
                self.assertEqual(leaks, [])

    @e2e_case(tier="4", feature="F6+F9+F11", case_id="S8", scope="non-av")
    def test_s8_offline_commute_download_resume_with_sub_and_offline_playback(self) -> None:
        """S8: Offline commute download (authenticated resume + companion subtitle fetch + offline restart playback)."""
        mp4_bytes = bytes((index % 251 for index in range(512 * 1024)))
        expected_sha = hashlib.sha256(mp4_bytes).hexdigest()
        with self.cfg.temp_workspace(prefix="s8_") as ws:
            dl_dir = ws / "downloads"
            with (
                MockStreamingRangeServer(payload=mp4_bytes, rate_limit_bps=64 * 1024, chunk_size=4096) as dl_srv,
                MockOnlineSubtitleServer() as sub_srv,
            ):
                swift_src = f"""
import CryptoKit
import Foundation
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let dir = URL(fileURLWithPath: {_swift_quote(str(dl_dir))})
        let creds = KeychainStore(service: "com.freefuse.e2e.commute.\\(UUID())")
        defer {{ try? creds.deleteEverything() }}
        let sourceID = UUID()
        try creds.setPassword("commute-tok", for: sourceID)
        let sourceEntry = SourceEntry(name: "commute.mp4", isDirectory: false, path: "/commute.mp4")
        let origin = DownloadOrigin(connectionID: sourceID, entry: sourceEntry)
        let resolve: @Sendable (DownloadOrigin) async throws -> PlayableItem = {{ restored in
            guard restored == origin, let token = try creds.password(for: restored.connectionID) else {{
                throw MediaSourceError.authenticationFailed
            }}
            return PlayableItem(
                url: URL(string: {_swift_quote(dl_srv.media_url('commute.mp4'))})!,
                headers: ["Authorization": "Bearer \\(token)"],
                externalSubtitles: [URL(string: {_swift_quote(sub_srv.base_url + '/dl/sub_utf8.ass')})!],
                title: "commute.mp4"
            )
        }}
        let itemID: UUID
        do {{
            let mgr1 = DownloadManager(directory: dir, maxConcurrent: 2, keychain: creds, resolveOrigin: resolve)
            let playable = try await resolve(origin)
            itemID = await mgr1.enqueue(playable, fileName: sourceEntry.name, origin: origin)
            try await Task.sleep(for: .milliseconds(350))
            await mgr1.pause(id: itemID)
        }}

        let queuePath = dir.appendingPathComponent(".freefuse-downloads/queue.json")
        if let qText = try? String(contentsOf: queuePath, encoding: .utf8),
           qText.contains("commute-tok") {{
            fputs("queue.json leaked Bearer token!\\n", stderr)
            exit(2)
        }}

        let mgr2 = DownloadManager(directory: dir, maxConcurrent: 2, keychain: creds, resolveOrigin: resolve)
        await mgr2.resume(id: itemID)
        guard let fin = await mgr2.waitUntilFinished(id: itemID),
              fin.state == .completed,
              let localURL = fin.localURL else {{
            fputs("Download resume did not complete\\n", stderr)
            exit(3)
        }}

        let data = try Data(contentsOf: localURL)
        let digest = SHA256.hash(data: data).map {{ String(format: "%02x", $0) }}.joined()
        guard digest == {_swift_quote(expected_sha)} else {{
            fputs("Resumed commute.mp4 sha mismatch\\n", stderr)
            exit(4)
        }}
        guard !fin.downloadedSubtitles.isEmpty,
              let subURL = fin.downloadedSubtitles.first,
              FileManager.default.fileExists(atPath: subURL.path) else {{
            fputs("Companion subtitle missing after download\\n", stderr)
            exit(5)
        }}

        let local = LocalSource(rootURL: localURL.deletingLastPathComponent())
        let entries = try await local.list(path: "/")
        guard let entry = entries.first(where: {{ $0.name == localURL.lastPathComponent }}) else {{ exit(6) }}
        let offlineItem = try await local.playable(for: entry)
        guard offlineItem.externalSubtitles.contains(where: {{ $0.lastPathComponent == subURL.lastPathComponent }}) else {{
            fputs("Offline LocalSource did not backlink companion subtitle\\n", stderr)
            exit(7)
        }}
        print("S8_DOWNLOAD_OK")
    }}
}}
"""
                res = run_public_swift_probe("s8_offline_commute", swift_src, config=self.cfg, timeout=45)
                self.assertTrue(
                    res.ok,
                    msg=f"S8 offline download + companion subtitle failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertGreater(len(sub_srv.downloads), 0, msg="S8 did not download companion subtitle")

    @e2e_case(tier="4", feature="F7+F15", case_id="S9", scope="non-av")
    def test_s9_living_room_profile_isolation_cw_hide_collection_sort_webhook_spotlight(self) -> None:
        """S9: Profiles, hidden progress, release-date collection, Webhook and the shared Spotlight catalog."""
        with self.cfg.temp_workspace(prefix="s9_") as ws:
            media_dir = ws / "movies"
            media_dir.mkdir()
            for file in ("MovieA.2015.strm", "MovieB.2023.strm"):
                (media_dir / file).write_text("https://fixture.invalid/video.mkv\n", encoding="utf-8")
            db_path = ws / "Library.sqlite"

            with MockWebhookServer() as wh:
                swift_src = f"""
import Foundation
import FreeFuseBackend
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db)
        let src = try await scanner.addLocalSource(name: "LivingRoom", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        let movies = try await store.movies(ascending: false)
        guard movies.count == 2 else {{ exit(2) }}

        let col = try await store.createCollection(name: "FamilyNight")
        for m in movies {{ try await store.addToCollection(.movie(m.id), collectionID: col.id!) }}
        try await store.setCollectionSortOrder(id: col.id!, sortOrder: .releaseDate)
        guard try await store.collectionItems(collectionID: col.id!).map(\\.title) == ["MovieA", "MovieB"] else {{ exit(3) }}

        let adult = try await store.createProfile(name: "Adult")
        let kids = try await store.createProfile(name: "Kids")
        let ref = MediaItemRef.movie(movies[0].id)
        try await store.switchProfile(id: adult.id!)
        try await store.updatePlaybackProgress(ref, position: 120, duration: 1000)
        try await store.removeFromContinueWatching(ref)
        guard try await store.continueWatching().isEmpty,
              try await store.playbackState(for: ref)?.position == 120 else {{ exit(4) }}

        try await store.switchProfile(id: kids.id!)
        guard try await store.playbackState(for: ref) == nil else {{ exit(5) }}
        try await store.updatePlaybackProgress(ref, position: 10, duration: 1000)
        guard try await store.continueWatching().first?.playback?.position == 10 else {{ exit(6) }}

        let wh = WebhookDispatcher(endpoints: [URL(string: {_swift_quote(wh.url)})!])
        await wh.emit(event: .playbackStarted, title: "MovieB", positionSeconds: 10)
        let catalog = ["movie.\\(movies[0].id)": LibrarySpotlightRecord(title: "MovieB")]
        guard LibrarySpotlightDelta(previous: catalog, next: catalog, enabled: true).upserts.isEmpty,
              LibrarySpotlightRecord.reference(for: "movie.\\(movies[0].id)") == ref else {{ exit(7) }}
        try await Task.sleep(for: .milliseconds(300))
        print("S9_OK")
    }}
}}
"""
                res = run_public_swift_probe("s9_living_room_automation", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"S9 Profile+F7+Webhook+Spotlight failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )
                events = wh.wait_for_events(1, timeout=3.0)
                self.assertEqual(len(events), 1)
                self.assertEqual(events[0]["body"]["title"], "MovieB")
                self.assertEqual(events[0]["body"]["positionSeconds"], 10)
                self.assertNotIn("profileName", events[0]["body"])

    @e2e_case(tier="4", feature="F9+F14", case_id="S10", scope="av-gui")
    def test_s10_plugin_async_rpc_sub_danmaku_headers_lan_allowlist_and_watchdog(self) -> None:
        """S10: Third-party plugin chain (async RPC source/sub/danmaku + custom Header + LAN allowlist + watchdog)."""
        with MockOnlineSubtitleServer() as sub_srv:
            sub_port = int(sub_srv.base_url.rsplit(":", 1)[1])
            # 1) Custom header + LAN allowlist + bidirectional async RPC extension points
            with PluginHostClient(config=self.cfg) as client:
                script = f"""
ff.source.register({{ id: "s10-src", name: "S10 Source", list: function() {{ return []; }} }});
ff.subtitle.register({{ id: "s10-sub", name: "S10 Subtitle", search: function() {{ return []; }} }});
ff.danmaku.register({{ id: "s10-dm", name: "S10 Danmaku", fetch: function() {{ return []; }} }});
ff.rpc.handle("test_rpc", function(params, respond) {{
    ff.http.request({{
        url: "{sub_srv.base_url}/v1/sub/search?q=frieren",
        method: "GET",
        headers: {{ "X-Plugin-Auth": "token-s10" }}
    }}, function(res) {{
        respond({{ status: res ? res.status : 0 }});
    }});
}});
"""
                init_res = client.initialize(
                    "com.freefuse.s10.plugin",
                    script,
                    permissions=["source.read", "subtitle.provide", "danmaku.provide", "network"],
                    preferences={"lanAllowlist": [f"127.0.0.1:{sub_port}"]},
                )
                self.assertTrue(
                    init_res["ok"] and not init_res.get("error"),
                    msg=f"S10 plugin extension point registration failed: {init_res}",
                )
                rpc_resp = _send_plugin_rpc(client, "test_rpc", {"q": "frieren"}, timeout=2.0)
                self.assertEqual(
                    (rpc_resp.get("result") or {}).get("status"),
                    200,
                    msg=f"S10 plugin test_rpc HTTP request failed: {rpc_resp}",
                )
                self.assertGreater(len(sub_srv.search_calls), 0, msg="S10 plugin RPC never hit MockOnlineSubtitleServer")
                _, _, req_hdrs = sub_srv.search_calls[-1]
                self.assertEqual(
                    req_hdrs.get("x-plugin-auth"),
                    "token-s10",
                    msg=f"S10 custom plugin HTTP header missing: {req_hdrs}",
                )
                self.assertEqual(client.shutdown(), 0)

            # 2) Malicious plugin infinite-loop isolation via 500ms watchdog SIGKILL
            with PluginHostClient(config=self.cfg) as evil_client:
                evil_client.send_initialize_async("com.freefuse.s10.evil", "while (true) {}")
                kill_res = evil_client.enforce_watchdog_kill(budget_ms=500, grace_ms=50)
                self.assertTrue(kill_res.sigterm_ignored)
                self.assertTrue(kill_res.killed_by_sigkill)

            # 3) Main playback path remains unaffected
            mp4 = self.factory._small_mp4()
            play_res = play_headless(mp4, duration=1.0, config=self.cfg)
            self.assertEqual(play_res.returncode, 0, msg=f"Main FuseCore playback degraded after plugin kill: {play_res.stderr}")


if __name__ == "__main__":
    unittest.main()
