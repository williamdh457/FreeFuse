"""E2E Tier 3 suite: 18 Cross-Feature Pairwise combination tests (T3-01..T3-18) covering F1-F15."""

from __future__ import annotations

import hashlib
import json
import shutil
import struct
import subprocess
import threading
import time
import unittest
import uuid
from pathlib import Path
from typing import Any

from core.analyzers import (
    analyze_wav_goertzel,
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
    play_headless,
    probe_media,
    run_backend_cli,
    run_fusecore,
)
from core.config import E2EConfig, e2e_case, get_config
from core.swift_probe import run_public_swift_probe
from fixtures.sample_factory import SampleFactory
from mocks.ecosystem_servers import (
    MockCloudDriveServer,
    MockHTTPConnectProxy,
    MockOnlineSubtitleServer,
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


def _build_valid_dvd_iso(cfg: E2EConfig, factory: SampleFactory, ws: Path, *, pad_mb: int = 16) -> Path:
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
) -> tuple[float, float, float]:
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
    return max_r, max_g, max_b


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


class TestTier3Pairwise(unittest.TestCase):
    cfg: E2EConfig
    factory: SampleFactory

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()
        cls.factory = SampleFactory(cls.cfg)

    @e2e_case(tier="3", feature="F5+F6", case_id="T3-01", scope="non-av")
    def test_t3_01_redirect_302_plus_concurrent_prefetch_and_rst_recovery(self) -> None:
        payload = bytes(i % 251 for i in range(512 * 1024))
        expected_head_sha = hashlib.sha256(payload[:65536]).hexdigest()
        expected_full_sha = hashlib.sha256(payload).hexdigest()
        with MockStreamingRangeServer(
            payload=payload,
            rate_limit_bps=256 * 1024,
            chunk_size=16384,
            inject_rst_count=1,
            rst_after_bytes=4096,
        ) as rng_srv:
            with MockOriginRedirectServer(
                payload=payload,
                expected_token="pair-secret-tok",
            ) as redir_srv:
                swift_src = f"""
import CFFmpeg
import CryptoKit
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let src1 = try HTTPSource(
            url: URL(string: {_swift_quote(redir_srv.stream_url('video.mp4'))})!,
            headers: ["Authorization": "Bearer pair-secret-tok", "X-Emby-Token": "pair-secret-tok"],
            allowCrossOriginRedirects: true
        )
        let d1 = try src1.read(at: 0, count: 65536)
        let d1SHA = SHA256.hash(data: d1).map {{ String(format: "%02x", $0) }}.joined()
        guard d1.count == 65536, d1SHA == {_swift_quote(expected_head_sha)} else {{
            fputs("302 payload sha mismatch\\n", stderr)
            exit(2)
        }}

        let src2 = try HTTPSource(
            url: URL(string: {_swift_quote(rng_srv.media_url('video.mp4'))})!,
            recoveryPolicy: HTTPRecoveryPolicy(maximumRetries: 3, requestTimeout: 5, initialBackoff: 0.05)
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
        let cache = CachingInput(source: src2, configuration: cfg, chunkSize: 65536)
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
        let fullSHA = SHA256.hash(data: out).map {{ String(format: "%02x", $0) }}.joined()
        guard out.count == {len(payload)}, fullSHA == {_swift_quote(expected_full_sha)} else {{
            fputs("CachingInput sha mismatch: count=\\(out.count) sha=\\(fullSHA)\\n", stderr)
            exit(4)
        }}
        print("PAIR_F5_F6_OK=\\(cache.bytesFetched)")
    }}
}}
"""
                res = run_public_swift_probe("t3_01_f5_f6", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"T3-01 (F5+F6) failed: compiled={res.compiled} rc={res.returncode} "
                    f"err={res.compile_error} stdout={res.stdout} stderr={res.stderr}",
                )
                redir_srv.assert_no_auth_leakage()
                self.assertGreaterEqual(rng_srv.rst_injected_count, 1)
                self.assertGreaterEqual(rng_srv.peak_workers, 2)

    @e2e_case(tier="3", feature="F4+F8", case_id="T3-02", scope="av-gui")
    def test_t3_02_60fps_hdr_cold_start_plus_refresh_rate_and_wireless_latency(self) -> None:
        hdr60 = self.factory.hdr10_60fps_pq()
        swift_src = f"""
import AppKit
import CoreGraphics
import Foundation
import FuseCore
import QuartzCore

@main
struct ProbeMain {{
    @MainActor
    static func main() throws {{
        let matcher = DisplayRefreshRateMatcher()
        let matchedHz = matcher.bestRefreshRate(forContentFPS: 60.0, supportedRates: [24.0, 30.0, 59.94, 60.0, 120.0])
        precondition(matchedHz == 60.0 || matchedHz == 120.0, "Expected 60/120Hz match: \\(String(describing: matchedHz))")

        let clock = MasterClock()
        let audioOut = AudioOutput(clock: clock)
        audioOut.autoWirelessLatencyCompensation = true
        audioOut.applyHardwareCapabilities(
            AudioOutputCapabilities(
                deviceUID: "bt-1",
                deviceName: "Mock AirPods",
                deviceChannels: 2,
                sampleRate: 48000,
                transport: "bluetooth",
                systemDecoders: [],
                latencySeconds: 0.180
            )
        )
        precondition(abs(audioOut.effectiveDelay - (-0.180)) < 0.005, "Wireless latency compensation mismatch: \\(audioOut.effectiveDelay)")

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "E2E T3-02 Background Anti-Graying"
        )
        defer {{ ProcessInfo.processInfo.endActivity(activity) }}

        let win = NSWindow(
            contentRect: NSRect(x: 120, y: 120, width: 640, height: 360),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = "E2E T3-02 Anti-Graying"
        let view = MetalVideoView(frame: win.contentView!.bounds)
        view.autoresizingMask = [.width, .height]
        view.allowsSystemVideoLayer = false
        win.contentView!.addSubview(view)

        let engine = PlayerEngine()
        view.engine = engine
        win.orderBack(nil)
        precondition(!app.isActive && !win.isKeyWindow, "Background probe stole foreground focus")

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

        print("visible=\\(isVisible) throttled_by_windowserver=\\(!isVisible) presented=\\(stats.presentedFrames) dropped=\\(stats.droppedFrames) headroom=\\(diag.currentHeadroom)")
        precondition(!app.isActive && !win.isKeyWindow, "Window/App became active while running in background")
        precondition(stats.presentedFrames > 0, "Zero presented frames during 60fps HDR background playback")
        if isVisible {{
            precondition(stats.droppedFrames <= 5, "Too many dropped frames in visible run: \\(stats.droppedFrames)")
        }} else {{
            print("throttled_by_windowserver=true occlusion=0x\\(String(win.occlusionState.rawValue, radix: 16)) dropped=\\(stats.droppedFrames)")
        }}
        precondition(wantsEDR, "MetalVideoView disabled wantsExtendedDynamicRangeContent when unfocused")
        precondition(diag.metalSurfaceRequestsEDR == true, "Diagnostics metalSurfaceRequestsEDR != true when unfocused")
        precondition(layerCS == expectedCS, "Expected \\(expectedCS), got \\(String(describing: layerCS))")
        precondition(diag.metalSurfaceColorSpace == expectedCS, "Diagnostics colorSpace mismatch")
        precondition(view.subviews.isEmpty && !sublayerDimming, "Unexpected dimming/overlay added to MetalVideoView")

        engine.close()
        win.orderOut(nil)
        win.close()
        print("PAIR_F4_F8_OK")
    }}
}}
"""
        res = run_public_swift_probe("t3_02_f4_f8", swift_src, config=self.cfg)
        self.assertTrue(
            res.ok,
            msg=f"T3-02 (F4+F8) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
        )

    @e2e_case(tier="3", feature="F9+F10", case_id="T3-03", scope="av-gui")
    def test_t3_03_dual_subtitles_danmaku_safe_zone_plus_auto_crop_letterbox(self) -> None:
        lb_mp4 = self.factory.letterbox_1080p()
        with self.cfg.temp_workspace(prefix="t3_03_") as ws:
            sub_bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "subs")
            dm_bundle = self.factory.danmaku_xml_and_sub(target_dir=ws / "dm")
            out_png = ws / "t3_03_crop_dual.png"

            cli_res = run_fusecore(
                [
                    "frame",
                    str(lb_mp4),
                    "--at",
                    "1.5",
                    "--auto-crop",
                    "--display-709",
                    "--sub",
                    str(sub_bundle["primary_srt"]),
                    "--sub2",
                    str(dm_bundle["bottom_sub_srt"]),
                    "--danmaku",
                    str(dm_bundle["danmaku_xml"]),
                    "--out",
                    str(out_png),
                ],
                config=self.cfg,
            )
            self.assertEqual(
                cli_res.returncode,
                0,
                msg=f"T3-03 (F9+F10) frame --auto-crop + dual sub + danmaku failed: {cli_res.stderr}",
            )
            bars = measure_black_bars(out_png)
            self.assertLess(bars["top"], 10)
            self.assertLess(bars["bottom"], 10)
            bands = find_subtitle_bands(out_png, region_y_frac=(0.0, 1.0))
            self.assertTrue(bands["has_separated_dual_bands"], msg=f"Bands collapsed after crop: {bands}")

    @e2e_case(tier="3", feature="F5+F7", case_id="T3-04", scope="non-av")
    def test_t3_04_strm_anti_risk_control_plus_anime_multi_bracket_parsing(self) -> None:
        with self.cfg.temp_workspace(prefix="t3_04_") as ws:
            with MockStreamingRangeServer() as srv:
                media_dir = ws / "anime_strm"
                media_dir.mkdir(parents=True)
                strm_path = media_dir / "[Lilith-Raws][Frieren][01][1080p].strm"
                strm_path.write_text(srv.strm_target_url("frieren_01.mp4") + "\n", encoding="utf-8")

                data_dir = ws / "data"
                with isolated_backend_source(
                    data_dir,
                    ["add-local", str(media_dir), "--name", "AnimeStrm"],
                    offline=True,
                    config=self.cfg,
                ) as (src_id, add_res):
                    self.assertEqual(add_res.returncode, 0)
                    self.assertIsNotNone(src_id)
                    scan_res = run_backend_cli(["scan", src_id], data_dir=data_dir, offline=True, config=self.cfg)
                    self.assertEqual(scan_res.returncode, 0)
                    self.assertEqual(
                        srv.strm_target_probe_count,
                        0,
                        msg=f".strm scan probed target {srv.strm_target_probe_count} times (anti-risk-control violated)",
                    )
                    ep_rows = query_sqlite_readonly(
                        data_dir / "Library.sqlite",
                        "SELECT s.title AS seriesTitle, e.episodeNumber AS ep "
                        "FROM episode e JOIN series s ON s.id = e.seriesID",
                    )
                    self.assertEqual(len(ep_rows), 1, msg=f"Expected 1 anime episode from .strm, got {ep_rows}")
                    self.assertEqual(ep_rows[0]["ep"], 1)
                    self.assertEqual(
                        ep_rows[0]["seriesTitle"],
                        "Frieren",
                        msg=f"Multi-bracket .strm title was not stripped properly: {ep_rows[0]}",
                    )
                    self.assertNotIn("[", ep_rows[0]["seriesTitle"])
                    self.assertNotIn("Lilith-Raws", ep_rows[0]["seriesTitle"])

    @e2e_case(tier="3", feature="F7+F11", case_id="T3-05", scope="non-av")
    def test_t3_05_nfo_export_roundtrip_plus_collection_release_date_sort(self) -> None:
        with self.cfg.temp_workspace(prefix="t3_05_") as ws:
            media_dir = ws / "movies"
            media_dir.mkdir()
            for file in ("PartTwo.2024.strm", "PartOne.2021.strm"):
                (media_dir / file).write_text("https://fixture.invalid/video.mkv\n", encoding="utf-8")
            db1 = ws / "db1.sqlite"
            db2 = ws / "db2.sqlite"

            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let d1 = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db1))}))
        let s1 = LibraryStore(database: d1)
        let sc1 = LibraryScanner(database: d1)
        let src1 = try await sc1.addLocalSource(name: "Local", path: {_swift_quote(str(media_dir))})
        _ = try await sc1.scanAndWait(sourceID: src1.id!)
        let col = try await s1.createCollection(name: "Dune")
        for m in try await s1.movies(sort: .title, ascending: false) {{
            try await s1.addToCollection(.movie(m.id), collectionID: col.id!)
        }}
        for m in try await s1.movies() {{
            _ = try await s1.exportNFO(for: .movie(m.id))
        }}
        try await s1.setCollectionSortOrder(id: col.id!, sortOrder: .releaseDate)
        let ordered = try await s1.collectionItems(collectionID: col.id!).map(\\.title)
        guard ordered == ["PartOne", "PartTwo"] else {{ exit(2) }}

        let d2 = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db2))}))
        let mgr2 = MetadataManager(database: d2, pipeline: MetadataPipeline(providers: [NFOProvider()]))
        let sc2 = LibraryScanner(database: d2, metadata: mgr2)
        let src2 = try await sc2.addLocalSource(name: "Local2", path: {_swift_quote(str(media_dir))})
        _ = try await sc2.scanAndWait(sourceID: src2.id!)
        let s2 = LibraryStore(database: d2)
        guard let imported = try await s2.collections().first(where: {{ $0.name == "Dune" }}),
              let importedID = imported.id,
              try await s2.collectionItems(collectionID: importedID, sortOrder: .releaseDate).map(\\.title) == ordered else {{ exit(3) }}
        print("PAIR_F7_F11_OK")
    }}
}}
"""
            res = run_public_swift_probe("t3_05_f7_f11", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"T3-05 (F7+F11) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="3", feature="F11+F12", case_id="T3-06", scope="non-av")
    def test_t3_06_http_proxy_plus_cloud_qps_rate_limiter_and_keychain_safety(self) -> None:
        canary = "FF_CANARY_CLOUD_PROXY"
        alias = "cloud-limit-fixture.local"
        with self.cfg.temp_workspace(prefix="t3_06_") as ws:
            with MockHTTPConnectProxy(hosts={alias: "127.0.0.1"}) as proxy, MockCloudDriveServer(qps_limit=4.0, enforce_qps_limit=True) as cloud:
                target = cloud.base_url.replace("127.0.0.1", alias) + "/open/ufile/files"
                swift_src = f"""
import Foundation
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let kc = KeychainStore(service: "com.freefuse.e2e.t306.\\(UUID().uuidString)", useDataProtectionKeychain: false)
        defer {{ try? kc.deleteEverything() }}
        let target = URL(string: {_swift_quote(target)})!
        let reg = SourceRegistry(
            fileURL: URL(fileURLWithPath: {_swift_quote(str(ws))}).appendingPathComponent("sources.json"),
            keychain: kc
        )
        var source = SourceConfiguration.webdav(target, username: "fixture", name: "Cloud proxy fixture")
        source.proxy = ProxyConfiguration(kind: .http, host: {_swift_quote(proxy.host)}, port: {proxy.port})
        try await reg.add(source, password: {_swift_quote(canary)})
        guard try kc.string(.password, for: source.id) == {_swift_quote(canary)},
              let route = try await reg.proxyRoute(for: source.id) else {{ exit(3) }}
        let session = URLSession(configuration: route.sessionConfiguration())
        let limiter = CloudRateLimiter.shared
        await limiter.configure(provider: .pan115, qps: 3.5, burst: 1)

        for idx in 0..<8 {{
            try await limiter.acquire(for: .pan115)
            var req = URLRequest(url: target.appending(queryItems: [URLQueryItem(name: "i", value: "\\(idx)")]))
            req.httpMethod = "GET"
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {{
                fputs("Unexpected proxy/cloud response at idx=\\(idx)\\n", stderr)
                exit(2)
            }}
        }}
        print("PROXY_CLOUD_OK")
    }}
}}
"""
                res = run_public_swift_probe("t3_06_f11_f12", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"T3-06 (F11+F12) proxy + QPS limiter failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertGreater(proxy.bytes_relayed, 0, msg="HTTP proxy relayed 0 bytes")
                self.assertGreater(len(proxy.connect_targets), 0, msg="HTTP proxy recorded 0 targets")
                self.assertEqual(len(cloud.requests), 8)
                cloud.assert_qps_under(4.0)
                leaks = check_plaintext_secrets_in_files(ws, [canary])
                self.assertEqual(leaks, [])

    @e2e_case(tier="3", feature="F1+F3", case_id="T3-07", scope="av-gui")
    def test_t3_07_interlaced_hw_deinterlace_plus_audio_device_uid_routing(self) -> None:
        ts_path = self.factory.interlaced_h264_tff()
        pcm51_path = self.cfg.samples_dir / "Quality" / "audio" / "pcm_5.1_side.mkv"
        with self.cfg.temp_workspace(prefix="t3_07_") as ws:
            muxed = _mux_1080i_with_pcm51(self.cfg.ffmpeg, ts_path, pcm51_path, ws / "muxed_1080i_51.mkv")
            out_png = ws / "deint.png"
            out_wav = ws / "audio.wav"
            frame_res = extract_frame(muxed, at=0.5, out_png=out_png, display_709=True, config=self.cfg)
            self.assertEqual(frame_res.returncode, 0, msg=f"Deinterlace frame failed: {frame_res.stderr}")
            comb = compute_comb_metric(out_png)
            self.assertTrue(comb["is_deinterlaced"], msg=f"Combing detected on 1080i frame: {comb}")

            play_res = play_headless(
                muxed,
                duration=1.8,
                dump_pcm=out_wav,
                audio_output="multichannel",
                no_passthrough=True,
                mute=True,
                config=self.cfg,
            )
            self.assertEqual(play_res.returncode, 0, msg=f"T3-07 play_headless failed: {play_res.stderr}")
            rep = analyze_wav_goertzel(
                out_wav,
                expected_freqs={"L": 300, "R": 420, "C": 540, "LFE": 60, "Ls": 900, "Rs": 1020},
            )
            self.assertTrue(rep["passed"], msg=f"T3-07 Goertzel channel check failed: {rep}")
            self.assertEqual(rep["clipping_channels"], [])

            swift_src = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let ctrl = CoreAudioHardwareControl()
        let devices = ctrl.outputDevices()
        guard let firstUID = devices.first?.uid, !firstUID.isEmpty else {{ exit(2) }}
        let engine = PlayerEngine()
        engine.setAudioOutputDeviceUID(firstUID)
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(muxed))})
        req.autoplay = false
        try engine.open(req)
        engine.setAudioOutputDeviceUID(firstUID)
        let diagUID = engine.audioOutput?.diagnostics.outputDeviceUID
        let propUID = engine.audioOutput?.outputDeviceUID
        engine.close()
        guard diagUID == firstUID && propUID == firstUID else {{
            fputs("AudioOutput outputDeviceUID mismatch: expected \\(firstUID), diag=\\(String(describing: diagUID)), prop=\\(String(describing: propUID))\\n", stderr)
            exit(3)
        }}
        print("PAIR_F1_F3_OK=\\(firstUID)")
    }}
}}
"""
            res = run_public_swift_probe("t3_07_f1_f3", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"T3-07 (F1+F3) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="3", feature="F2+F15", case_id="T3-08", scope="av-gui")
    def test_t3_08_now_playing_media_center_plus_profile_and_webhook(self) -> None:
        otool_res = subprocess.run(
            ["otool", "-L", str(self.cfg.app_debug_dylib)],
            capture_output=True,
            text=True,
            timeout=15,
        )
        self.assertIn(
            "MediaPlayer.framework",
            otool_res.stdout,
            msg="FreeFuse.app does not link MediaPlayer.framework for Now Playing integration",
        )
        with MockWebhookServer() as wh:
            swift_src = f"""
import Foundation
import FreeFuseBackend
import MediaPlayer

@main
struct ProbeMain {{
    static func main() async throws {{
        let title = "NowPlayingShow"
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyPlaybackDuration: 1200.0,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 5.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        guard let active = MPNowPlayingInfoCenter.default().nowPlayingInfo,
              active[MPMediaItemPropertyTitle] as? String == title else {{
            exit(2)
        }}
        let dispatcher = WebhookDispatcher(endpoints: [URL(string: {_swift_quote(wh.url)})!])
        await dispatcher.emit(event: .playbackStarted, title: title, profileName: "LivingRoom", positionSeconds: 5.0)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        print("PAIR_F2_F15_OK")
    }}
}}
"""
            res = run_public_swift_probe("t3_08_f2_f15", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"T3-08 (F2+F15) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )
            self.assertGreaterEqual(len(wh.wait_for_events(1, timeout=3.0)), 1)

    @e2e_case(tier="3", feature="F10+F11", case_id="T3-09", scope="non-av")
    def test_t3_09_jellyfin_ws_notification_plus_offline_download_with_subtitle(self) -> None:
        with self.cfg.temp_workspace(prefix="t3_09_") as ws:
            dl_dir = ws / "downloads"
            with MockEmbyJellyfinServer(flavor="jellyfin") as srv, MockOnlineSubtitleServer() as sub_srv:
                swift_src = f"""
import Foundation
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let jf = JellyfinSource(
            serverURL: URL(string: {_swift_quote(srv.base_url)})!,
            username: "ffuser",
            password: "ffpassword",
            flavor: .jellyfin
        )
        try await jf.authenticate()
        guard let notifying = jf as? any ServerChangeNotifying else {{ exit(2) }}
        let stream = try await notifying.changeNotifications()
        var triggeredItemID: String?
        for try await change in stream {{
            if let firstID = change.itemIDs.first {{
                triggeredItemID = firstID
                break
            }}
        }}
        guard let itemID = triggeredItemID else {{ exit(3) }}

        let mgr = DownloadManager(directory: URL(fileURLWithPath: {_swift_quote(str(dl_dir))}), maxConcurrent: 2)
        let streamURL = URL(string: {_swift_quote(srv.base_url)} + "/Videos/\\(itemID)/stream?static=true")!
        let subURL = URL(string: {_swift_quote(sub_srv.base_url + '/dl/sub_utf8.ass')})!
        let playable = PlayableItem(
            url: streamURL,
            headers: ["X-Emby-Token": {_swift_quote(srv.access_token)}],
            externalSubtitles: [subURL],
            title: "WSOffline.mp4"
        )
        let dlID = await mgr.enqueue(playable, fileName: "WSOffline.mp4")
        guard let fin = await mgr.waitUntilFinished(id: dlID),
              fin.state == .completed,
              let localVideo = fin.localURL,
              FileManager.default.fileExists(atPath: localVideo.path),
              !fin.downloadedSubtitles.isEmpty,
              let localSub = fin.downloadedSubtitles.first,
              FileManager.default.fileExists(atPath: localSub.path) else {{
            fputs("WS-triggered offline download + sidecar subtitle failed\\n", stderr)
            exit(4)
        }}
        print("PAIR_F10_F11_OK")
    }}
}}
"""
                stop_ev = threading.Event()
                pushed_ev = threading.Event()

                def _push_worker() -> None:
                    deadline = time.monotonic() + 8.0
                    while not stop_ev.is_set() and time.monotonic() < deadline:
                        if srv.ws_clients_connected >= 1:
                            time.sleep(0.1)
                            if srv.push_library_changed(items_added=["item-movie-1"]) >= 1:
                                pushed_ev.set()
                                return
                        stop_ev.wait(0.05)

                t = threading.Thread(target=_push_worker, daemon=True)
                t.start()
                try:
                    res = run_public_swift_probe("t3_09_f10_f11", swift_src, config=self.cfg)
                finally:
                    stop_ev.set()
                    t.join(timeout=2.0)

                self.assertTrue(
                    res.ok,
                    msg=f"T3-09 (F10+F11) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertTrue(pushed_ev.is_set(), msg="MockEmbyJellyfinServer saw no WS client for T3-09")
                self.assertGreater(len(sub_srv.downloads), 0, msg="Companion subtitle was not downloaded")

    @e2e_case(tier="3", feature="F9+F14", case_id="T3-10", scope="av-gui")
    def test_t3_10_plugin_host_subtitle_extension_plus_dual_bottom_subtitles(self) -> None:
        with self.cfg.temp_workspace(prefix="t3_10_") as ws:
            with PluginHostClient(config=self.cfg) as host:
                script = """
ff.subtitle.register({
    id: "mock-sub-ext",
    name: "Mock Sub Ext",
    search: function(query) { return [{ id: "1", title: "Plugin Sub", format: "srt" }]; }
});
ff.rpc.handle("searchSub", function(params, respond) {
    respond({ items: [{ id: "1", title: "Plugin Sub", format: "srt" }] });
});
"""
                init_res = host.initialize("com.freefuse.test.subext", script, permissions=["subtitle.provide"])
                self.assertTrue(
                    init_res["ok"] and not init_res.get("error"),
                    msg=f"PluginHost subtitle.provide extension failed: {init_res}",
                )
                rpc_resp = _send_plugin_rpc(host, "searchSub", {"title": "Frieren"})
                items = (rpc_resp.get("result") or {}).get("items") or []
                self.assertTrue(
                    any(it.get("title") == "Plugin Sub" for it in items),
                    msg=f"Plugin searchSub RPC did not return expected item: {rpc_resp}",
                )
                self.assertEqual(host.shutdown(), 0)

            bundle = self.factory.dual_subtitles_and_fonts(target_dir=ws / "subs")
            out_png = ws / "t3_10.png"
            cli_res = run_fusecore(
                [
                    "frame",
                    str(bundle["video"]),
                    "--at",
                    "1.5",
                    "--display-709",
                    "--sub",
                    str(bundle["primary_srt"]),
                    "--sub2",
                    str(bundle["secondary_ass"]),
                    "--out",
                    str(out_png),
                ],
                config=self.cfg,
            )
            self.assertEqual(cli_res.returncode, 0, msg=f"Dual sub CLI failed: {cli_res.stderr}")
            bands = find_subtitle_bands(out_png, region_y_frac=(0.0, 1.0))
            self.assertGreaterEqual(bands["band_count"], 2, msg=f"Expected dual subtitle bands: {bands}")
            self.assertTrue(bands["has_separated_dual_bands"], msg=f"Dual subtitle bands overlapped: {bands}")

    @e2e_case(tier="3", feature="F6+F13", case_id="T3-11", scope="av-gui")
    def test_t3_11_remote_http_range_iso_plus_concurrent_sparse_prefetch(self) -> None:
        with self.cfg.temp_workspace(prefix="t3_11_") as ws:
            iso_path = _build_valid_dvd_iso(self.cfg, self.factory, ws, pad_mb=16)
            iso_bytes = iso_path.read_bytes()
            mid_off = (len(iso_bytes) // 2) & ~2047
            head_sha = hashlib.sha256(iso_bytes[:32768]).hexdigest()
            mid_sha = hashlib.sha256(iso_bytes[mid_off : mid_off + 32768]).hexdigest()
            with MockRemoteISOServer(iso_path=iso_path) as iso_srv:
                pr = probe_media(iso_srv.iso_url, timeout=25, config=self.cfg)
                self.assertEqual(
                    pr.returncode,
                    0,
                    msg=f"T3-11 remote DVD ISO probe failed: stdout={pr.stdout} stderr={pr.stderr}",
                )
                self.assertIn("video", pr.stdout.lower(), msg=f"Remote DVD ISO missing video stream: {pr.stdout}")
                self.assertGreater(len(iso_srv.requests), 0)

                swift_src = f"""
import CryptoKit
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let src = try HTTPSource(url: URL(string: {_swift_quote(iso_srv.iso_url)})!)
        let cfg = StreamingCacheConfiguration(mode: .memoryOnly, memoryMB: 4, prefetchConcurrency: 2)
        let cache = CachingInput(source: src, configuration: cfg, chunkSize: 65536)
        defer {{ cache.close() }}

        let dHead = try src.read(at: 0, count: 32768)
        let dMid = try src.read(at: {mid_off}, count: 32768)
        let hSha = SHA256.hash(data: dHead).map {{ String(format: "%02x", $0) }}.joined()
        let mSha = SHA256.hash(data: dMid).map {{ String(format: "%02x", $0) }}.joined()
        guard hSha == {_swift_quote(head_sha)}, mSha == {_swift_quote(mid_sha)} else {{
            fputs("Sparse remote ISO Range read SHA mismatch\\n", stderr)
            exit(2)
        }}
        print("REMOTE_ISO_SPARSE_OK")
    }}
}}
"""
                res = run_public_swift_probe("t3_11_f6_f13", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"T3-11 (F6+F13) remote Range ISO sparse check failed: compiled={res.compiled} "
                    f"compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertLess(
                    iso_srv.total_bytes_sent,
                    iso_srv.iso_size * 0.25,
                    msg=f"Remote ISO read too much data ({iso_srv.total_bytes_sent}/{iso_srv.iso_size})",
                )

    @e2e_case(tier="3", feature="F8+F13", case_id="T3-12", scope="av-gui")
    def test_t3_12_wireless_latency_compensation_plus_bitstream_pcm_fallback(self) -> None:
        swift_src = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let btCaps = AudioOutputCapabilities(
            deviceUID: "bt-1",
            deviceName: "Mock AirPods",
            deviceChannels: 2,
            sampleRate: 48000,
            transport: "bluetooth",
            systemDecoders: [],
            latencySeconds: 0.180
        )
        let fallbackReason = PlaybackPolicy.compressedAudio(
            codec: "truehd",
            enabled: true,
            rate: 1.0,
            requiresPCM: false,
            rejected: false,
            capabilities: btCaps
        )
        guard fallbackReason != nil else {
            fputs("Expected wireless/BT TrueHD bitstream to fall back to PCM\\n", stderr)
            exit(2)
        }
        let clock = MasterClock()
        let out = AudioOutput(clock: clock)
        out.autoWirelessLatencyCompensation = true
        out.applyHardwareCapabilities(btCaps)
        guard abs(out.effectiveDelay - (-0.180)) < 0.005 else {
            fputs("Expected -180ms wireless latency compensation, got \\(out.effectiveDelay)\\n", stderr)
            exit(3)
        }
        print("PAIR_F8_F13_OK")
    }
}
"""
        res = run_public_swift_probe("t3_12_f8_f13", swift_src, config=self.cfg)
        self.assertTrue(
            res.ok,
            msg=f"T3-12 (F8+F13) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
        )

    @e2e_case(tier="3", feature="F1+F10", case_id="T3-13", scope="av-gui")
    def test_t3_13_interlaced_1080i_plus_auto_crop_pipeline(self) -> None:
        ts_path = self.factory.interlaced_h264_tff()
        lb_mp4 = self.factory.letterbox_1080p()
        with self.cfg.temp_workspace(prefix="t3_13_") as ws:
            out_png = ws / "t3_13_deint.png"
            cli_res = run_fusecore(
                ["frame", str(ts_path), "--at", "0.5", "--auto-crop", "--display-709", "--out", str(out_png)],
                config=self.cfg,
            )
            self.assertEqual(
                cli_res.returncode,
                0,
                msg=f"T3-13 (F1+F10) interlaced + --auto-crop failed: {cli_res.stderr}",
            )
            comb = compute_comb_metric(out_png)
            self.assertTrue(comb["is_deinterlaced"], msg=f"Combing present after auto-crop: {comb}")

            lb_png = ws / "t3_13_lb_crop.png"
            lb_res = run_fusecore(
                ["frame", str(lb_mp4), "--at", "1.0", "--auto-crop", "--display-709", "--out", str(lb_png)],
                config=self.cfg,
            )
            self.assertEqual(lb_res.returncode, 0, msg=f"T3-13 letterbox --auto-crop failed: {lb_res.stderr}")
            bars = measure_black_bars(lb_png)
            self.assertLess(bars["top"], 10, msg=f"F10 Auto-Crop did not remove top black bar: {bars}")
            self.assertLess(bars["bottom"], 10, msg=f"F10 Auto-Crop did not remove bottom black bar: {bars}")

    @e2e_case(tier="3", feature="F3+F15", case_id="T3-14", scope="av-gui")
    def test_t3_14_audio_device_uid_routing_plus_profile_preference_isolation(self) -> None:
        sample = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        with self.cfg.temp_workspace(prefix="t3_14_") as ws:
            db_path = ws / "Library.sqlite"
            swift_src = f"""
import Foundation
import FuseCore
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let ctrl = CoreAudioHardwareControl()
        let devices = ctrl.outputDevices()
        guard let firstUID = devices.first?.uid, !firstUID.isEmpty else {{ exit(2) }}
        let secondUID = devices.count > 1 ? devices[1].uid : "mock-profile-b-dac-uid"

        let dbURL = URL(fileURLWithPath: {_swift_quote(str(db_path))})
        let db = try LibraryDatabase(url: dbURL)
        let store = LibraryStore(database: db)
        let pA = try await store.createProfile(name: "HiFiDesk")
        let pB = try await store.createProfile(name: "LivingRoom")

        try await store.switchProfile(id: pA.id!)
        try await store.setProfilePreference(key: "audioOutputDeviceUID", value: firstUID)
        try await store.switchProfile(id: pB.id!)
        try await store.setProfilePreference(key: "audioOutputDeviceUID", value: secondUID)

        // Reopen database to verify persisted per-profile isolation
        let db2 = try LibraryDatabase(url: dbURL)
        let store2 = LibraryStore(database: db2)
        try await store2.switchProfile(id: pA.id!)
        let prefA = try await store2.profilePreference(key: "audioOutputDeviceUID")
        try await store2.switchProfile(id: pB.id!)
        let prefB = try await store2.profilePreference(key: "audioOutputDeviceUID")
        guard prefA == firstUID, prefB == secondUID, prefA != prefB else {{
            fputs("Profile audio device preference leaked: A=\\(String(describing: prefA)) B=\\(String(describing: prefB))\\n", stderr)
            exit(3)
        }}

        let engine = PlayerEngine()
        engine.setAudioOutputDeviceUID(prefA)
        var req = PlayerEngine.OpenRequest(url: {_swift_quote(str(sample))})
        req.autoplay = false
        try engine.open(req)
        engine.setAudioOutputDeviceUID(prefA)
        let diagUID = engine.audioOutput?.diagnostics.outputDeviceUID
        let propUID = engine.audioOutput?.outputDeviceUID
        engine.close()
        guard diagUID == firstUID && propUID == firstUID else {{
            fputs("PlayerEngine did not bind profile A audioOutputDeviceUID: diag=\\(String(describing: diagUID)), prop=\\(String(describing: propUID))\\n", stderr)
            exit(4)
        }}
        print("PAIR_F3_F15_OK")
    }}
}}
"""
            res = run_public_swift_probe("t3_14_f3_f15", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"T3-14 (F3+F15) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="3", feature="F4+F13", case_id="T3-15", scope="av-gui")
    def test_t3_15_hdr_tonemap_plus_cube_3d_lut_channel_swap(self) -> None:
        _, lut_cube = self.factory.red_frame_and_rb_swap_lut()
        pq_sample = self.cfg.samples_dir / "Quality" / "hdr" / "pq_colors_m1000.mkv"
        with self.cfg.temp_workspace(prefix="t3_15_") as ws:
            hdr_red = _build_hdr10_pure_red_mp4(self.cfg.ffmpeg, ws / "hdr10_pure_red.mp4")

            # 1) --display-709 sRGB path verifies LUT R<->B swap on HDR10 input
            out_png = ws / "lut_swapped_709.png"
            cli_res = run_fusecore(
                ["frame", str(hdr_red), "--at", "0.5", "--lut", str(lut_cube), "--display-709", "--out", str(out_png)],
                config=self.cfg,
            )
            self.assertEqual(
                cli_res.returncode,
                0,
                msg=f"T3-15 (F4+F13) frame --lut --display-709 failed: {cli_res.stderr}",
            )
            cs = measure_color_swaps(out_png)
            self.assertEqual(cs["dominant"], "B", msg=f"R<->B swap LUT did not turn HDR10 red to blue: {cs}")

            # 2) --headroom 4.0 --dump-linear verifies EDR range (> 1.0) + R<->B swap preserved
            edr_png = ws / "lut_swapped_edr.png"
            edr_f32 = ws / "lut_swapped_edr.f32"
            edr_res = run_fusecore(
                [
                    "frame",
                    str(hdr_red),
                    "--at",
                    "0.5",
                    "--lut",
                    str(lut_cube),
                    "--headroom",
                    "4.0",
                    "--dump-linear",
                    str(edr_f32),
                    "--out",
                    str(edr_png),
                ],
                config=self.cfg,
            )
            self.assertEqual(edr_res.returncode, 0, msg=f"T3-15 --headroom 4.0 --dump-linear failed: {edr_res.stderr}")
            self.assertTrue(edr_f32.exists(), msg="Linear float32 EDR dump not created")
            _verify_linear_f32_edr(edr_f32, min_peak=1.05, max_peak=6.0, require_blue_dominant=True)

            # 3) d6d700f1 HDR baseline guard on pq_colors_m1000.mkv
            if pq_sample.exists():
                pq_png = ws / "pq_edr.png"
                pq_f32 = ws / "pq_edr.f32"
                pq_res = extract_frame(
                    pq_sample,
                    at=1.0,
                    out_png=pq_png,
                    headroom=2.0,
                    dump_linear=pq_f32,
                    config=self.cfg,
                )
                self.assertEqual(pq_res.returncode, 0, msg=f"pq_colors_m1000 EDR baseline failed: {pq_res.stderr}")
                _verify_linear_f32_edr(pq_f32, min_peak=1.2, max_peak=2.5)

    @e2e_case(tier="3", feature="F7+F15", case_id="T3-16", scope="non-av")
    def test_t3_16_remove_continue_watching_isolated_per_profile(self) -> None:
        with self.cfg.temp_workspace(prefix="t3_16_") as ws:
            media_dir = ws / "movies"
            media_dir.mkdir()
            (media_dir / "Matrix.1999.strm").write_text("https://fixture.invalid/matrix.mkv\n", encoding="utf-8")
            db_path = ws / "Library.sqlite"

            swift_src = f"""
import Foundation
import MediaLibrary

@main
struct ProbeMain {{
    static func main() async throws {{
        let db = try LibraryDatabase(url: URL(fileURLWithPath: {_swift_quote(str(db_path))}))
        let store = LibraryStore(database: db)
        let scanner = LibraryScanner(database: db)
        let src = try await scanner.addLocalSource(name: "Movies", path: {_swift_quote(str(media_dir))})
        _ = try await scanner.scanAndWait(sourceID: src.id!)
        guard let m = try await store.movies().first else {{ exit(2) }}

        let pA = try await store.createProfile(name: "UserA")
        let pB = try await store.createProfile(name: "UserB")

        try await store.switchProfile(id: pA.id!)
        try await store.updatePlaybackProgress(.movie(m.id), position: 100, duration: 1000)

        try await store.switchProfile(id: pB.id!)
        try await store.updatePlaybackProgress(.movie(m.id), position: 200, duration: 1000)
        guard try await store.continueWatching().first?.playback?.position == 200 else {{ exit(3) }}
        try await store.removeFromContinueWatching(.movie(m.id))
        guard try await store.continueWatching().isEmpty,
              try await store.playbackState(for: .movie(m.id))?.position == 200 else {{ exit(4) }}

        try await store.switchProfile(id: pA.id!)
        let cwA = try await store.continueWatching()
        guard cwA.first(where: {{ $0.ref == .movie(m.id) }})?.playback?.position == 100 else {{ exit(5) }}
        print("PAIR_F7_F15_OK")
    }}
}}
"""
            res = run_public_swift_probe("t3_16_f7_f15", swift_src, config=self.cfg)
            self.assertTrue(
                res.ok,
                msg=f"T3-16 (F7+F15) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
            )

    @e2e_case(tier="3", feature="F9+F11", case_id="T3-17", scope="av-gui")
    def test_t3_17_online_gb18030_subtitle_via_proxy_and_manual_encoding(self) -> None:
        with self.cfg.temp_workspace(prefix="t3_17_") as ws:
            dl_dir = ws / "sub_dl"
            dl_dir.mkdir(parents=True, exist_ok=True)
            with MockHTTPConnectProxy() as proxy, MockOnlineSubtitleServer() as sub_srv:
                swift_src = f"""
import Foundation
import FreeFuseBackend
import FuseCore
import MediaSources

@main
struct ProbeMain {{
    static func main() async throws {{
        let proxyCfg = ProxyConfiguration(kind: .http, host: {_swift_quote(proxy.host)}, port: {proxy.port})
        let session = URLSession(configuration: try proxyCfg.urlSessionConfiguration())
        let subDir = URL(fileURLWithPath: {_swift_quote(str(dl_dir))})
        let client = OpenSubtitlesClient(
            apiKey: "e2e-sub-key",
            cacheDirectory: subDir,
            session: session,
            baseURL: URL(string: {_swift_quote(sub_srv.base_url)})!
        )
        let hits = try await client.search(SubtitleSearchQuery(title: "Test", languages: ["zh-cn"]))
        guard let first = hits.first else {{ exit(2) }}
        let (rawSub, _) = try await session.data(from: URL(string: {_swift_quote(sub_srv.base_url + '/dl/sub_gb18030.srt')})!)
        let localURL = subDir.appendingPathComponent(first.fileName)
        try rawSub.write(to: localURL, options: .atomic)
        let resolvedLocal = localURL.resolvingSymlinksInPath().path
        let resolvedDir = subDir.resolvingSymlinksInPath().path
        guard resolvedLocal.hasPrefix(resolvedDir + "/") else {{
            fputs("Downloaded subtitle landed outside workspace dir: \\(resolvedLocal)\\n", stderr)
            exit(3)
        }}
        let track = try SubtitleTrack(externalURL: localURL.path, encoding: .gb18030)
        var glyphs = 0
        track.ass.render(ms: 1500, frameWidth: 640, frameHeight: 360, storageWidth: 640, storageHeight: 360) {{ imgs, _ in
            glyphs = imgs.filter {{ $0.w > 0 && $0.h > 0 }}.count
        }}
        guard glyphs > 0 else {{
            fputs("GB18030 subtitle rendered 0 glyphs\\n", stderr)
            exit(4)
        }}
        print("PAIR_F9_F11_OK=\\(glyphs)")
    }}
}}
"""
                res = run_public_swift_probe("t3_17_f9_f11", swift_src, config=self.cfg)
                self.assertTrue(
                    res.ok,
                    msg=f"T3-17 (F9+F11) failed: compiled={res.compiled} compile_error={res.compile_error} stderr={res.stderr}",
                )
                self.assertGreater(proxy.bytes_relayed, 0, msg="OpenSubtitlesClient did not route traffic through HTTP proxy")

    @e2e_case(tier="3", feature="F12+F14", case_id="T3-18", scope="non-av")
    def test_t3_18_plugin_custom_source_with_qps_limit_and_lan_allowlist(self) -> None:
        with MockCloudDriveServer(qps_limit=5.0, enforce_qps_limit=True) as cloud:
            cloud_port = int(cloud.base_url.rsplit(":", 1)[1])
            with PluginHostClient(config=self.cfg) as host:
                script = f"""
ff.source.register({{
    id: "cloud-plugin",
    name: "Cloud Plugin",
    list: function() {{ return []; }}
}});
ff.rpc.handle("fetchList", function(params, respond) {{
    ff.http.request({{
        url: "{cloud.base_url}/pikpak/files",
        method: "GET",
        headers: {{ "X-Custom": "1" }}
    }}, function(res) {{
        respond({{ status: res ? res.status : 0 }});
    }});
}});
"""
                init_res = host.initialize(
                    "com.freefuse.test.cloudplugin",
                    script,
                    permissions=["source.read", "network.lan"],
                    lan_endpoints=[f"127.0.0.1:{cloud_port}"],
                )
                self.assertTrue(
                    init_res["ok"] and not init_res.get("error"),
                    msg=f"T3-18 (F12+F14) plugin source.read + network failed: {init_res}",
                )
                for idx in range(6):
                    rpc_resp = _send_plugin_rpc(host, "fetchList", {"i": idx}, timeout=2.0)
                    status = (rpc_resp.get("result") or {}).get("status")
                    self.assertEqual(status, 200, msg=f"Plugin fetchList RPC #{idx} failed: {rpc_resp}")
                    time.sleep(0.25)
                self.assertGreaterEqual(len(cloud.requests), 6, msg=f"Cloud mock received too few requests: {cloud.requests}")
                cloud.assert_qps_under(5.0)
                self.assertEqual(host.shutdown(), 0)


if __name__ == "__main__":
    unittest.main()
