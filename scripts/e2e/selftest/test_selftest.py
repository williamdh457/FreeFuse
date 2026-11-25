"""ST-01..ST-13 fault-injection self-tests for analyzers, mocks, redlines, PluginHost watchdog, and scope/list runner."""

from __future__ import annotations

import contextlib
import http.server
import io
import json
import math
import socket
import sqlite3
import struct
import subprocess
import sys
import threading
import unittest
import urllib.request
from pathlib import Path

import run_e2e
from core.analyzers import (
    analyze_wav_goertzel,
    compute_comb_metric,
    encode_png_rgb8,
    find_subtitle_bands,
    measure_black_bars,
    measure_color_swaps,
)
from core.cli_driver import PluginHostClient
from core.config import E2EConfig, e2e_case, get_config, list_registered_cases
from fixtures.sample_factory import SampleFactory
from mocks.ecosystem_servers import MockCloudDriveServer, MockHTTPConnectProxy, MockSOCKS5Proxy
from mocks.http_streaming import MockOriginRedirectServer, MockStreamingRangeServer
from suites.test_redlines import (
    check_android_redline,
    check_excluded_features_redline,
    check_focus_safety_redline,
    check_frozen_icloud_trakt_redline,
    check_no_mpv_redline,
    check_parental_controls_redline,
    check_plaintext_secrets_in_files,
)


def _write_float32_wav_with_sidecar(
    wav_path: Path,
    *,
    sample_rate: int,
    channels_data: list[list[float]],
    labels: list[str],
    segments: list[list[float | int]] | None = None,
) -> None:
    n_ch = len(channels_data)
    n_frames = len(channels_data[0]) if channels_data else 0
    interleaved = bytearray()
    for i in range(n_frames):
        for c in range(n_ch):
            interleaved.extend(struct.pack("<f", channels_data[c][i]))

    data_size = len(interleaved)
    byte_rate = sample_rate * n_ch * 4
    block_align = n_ch * 4
    riff_size = 36 + data_size
    header = struct.pack(
        "<4sI4s4sIHHIIHH4sI",
        b"RIFF",
        riff_size,
        b"WAVE",
        b"fmt ",
        16,
        3,  # IEEE float32
        n_ch,
        sample_rate,
        byte_rate,
        block_align,
        32,
        b"data",
        data_size,
    )
    wav_path.write_bytes(header + bytes(interleaved))
    sidecar = {
        "sampleRate": sample_rate,
        "channels": n_ch,
        "labels": labels,
        "segments": segments if segments is not None else [[0.0, 0]],
        "seconds": n_frames / sample_rate,
    }
    wav_path.with_suffix(".wav.json").write_text(json.dumps(sidecar), encoding="utf-8")


class TestSelfTestFaultInjection(unittest.TestCase):
    cfg: E2EConfig
    factory: SampleFactory

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()
        cls.factory = SampleFactory(cls.cfg)

    @e2e_case(tier="selftest", feature="F1", case_id="ST-01", scope="non-av")
    def test_st01_comb_metric_catches_un_deinterlaced_frame(self) -> None:
        ts_path = self.factory.interlaced_h264_tff()
        with self.cfg.temp_workspace(prefix="st01_") as ws:
            raw_png = ws / "raw_comb.png"
            deint_png = ws / "deint_yadif.png"
            subprocess.run(
                [self.cfg.ffmpeg, "-v", "error", "-y", "-i", str(ts_path), "-ss", "0.5", "-frames:v", "1", str(raw_png)],
                check=True,
                capture_output=True,
            )
            subprocess.run(
                [
                    self.cfg.ffmpeg,
                    "-v",
                    "error",
                    "-y",
                    "-i",
                    str(ts_path),
                    "-ss",
                    "0.5",
                    "-vf",
                    "yadif=mode=send_field",
                    "-frames:v",
                    "1",
                    str(deint_png),
                ],
                check=True,
                capture_output=True,
            )
            raw_m = compute_comb_metric(raw_png)
            self.assertGreaterEqual(raw_m["comb_energy"], 80.0, msg=f"Expected high comb energy, got {raw_m}")
            self.assertGreaterEqual(raw_m["comb_ratio"], 0.01, msg=f"Expected high comb ratio, got {raw_m}")
            self.assertTrue(raw_m["has_combing"])
            self.assertFalse(raw_m["is_deinterlaced"])

            deint_m = compute_comb_metric(deint_png)
            self.assertTrue(deint_m["is_deinterlaced"], msg=f"Expected clean yadif frame, got {deint_m}")
            self.assertFalse(deint_m["has_combing"])

    @e2e_case(tier="selftest", feature="F10", case_id="ST-02", scope="non-av")
    def test_st02_black_bar_detector_catches_uncropped_letterbox(self) -> None:
        lb_mp4 = self.factory.letterbox_1080p()
        with self.cfg.temp_workspace(prefix="st02_") as ws:
            png = ws / "letterbox.png"
            subprocess.run(
                [self.cfg.ffmpeg, "-v", "error", "-y", "-i", str(lb_mp4), "-ss", "0.5", "-frames:v", "1", str(png)],
                check=True,
                capture_output=True,
            )
            bars = measure_black_bars(png)
            self.assertGreaterEqual(bars["top"], 135, msg=f"Expected >=135px top black bar, got {bars}")
            self.assertGreaterEqual(bars["bottom"], 135, msg=f"Expected >=135px bottom black bar, got {bars}")
            self.assertGreaterEqual(bars["black_bar_ratio"], 0.25)

    @e2e_case(tier="selftest", feature="F9", case_id="ST-03", scope="non-av")
    def test_st03_subtitle_band_detector_catches_overlapping_dual_subs(self) -> None:
        w, h = 640, 360
        with self.cfg.temp_workspace(prefix="st03_") as ws:
            # Fault: single merged overlapping bright band (height 28px)
            overlap_rgb = bytearray(b"\x18" * (w * h * 3))
            for y in range(290, 318):
                for x in range(120, 520):
                    i = (y * w + x) * 3
                    overlap_rgb[i : i + 3] = b"\xf5\xf5\xf5"
            overlap_png = ws / "overlap_subs.png"
            encode_png_rgb8(w, h, overlap_rgb, overlap_png)
            res_bad = find_subtitle_bands(overlap_png)
            self.assertFalse(res_bad["has_separated_dual_bands"], msg=f"Overlap must fail dual check: {res_bad}")
            self.assertTrue(
                res_bad["band_count"] < 2 or (res_bad["gap_px"] is not None and res_bad["gap_px"] < 2),
                msg=f"Expected <2 bands or gap<2px, got {res_bad}",
            )

            # Control: properly separated dual bands
            sep_rgb = bytearray(b"\x18" * (w * h * 3))
            for y in list(range(250, 268)) + list(range(290, 308)):
                for x in range(120, 520):
                    i = (y * w + x) * 3
                    sep_rgb[i : i + 3] = b"\xf5\xf5\xf5"
            sep_png = ws / "separated_subs.png"
            encode_png_rgb8(w, h, sep_rgb, sep_png)
            res_good = find_subtitle_bands(sep_png)
            self.assertTrue(res_good["has_separated_dual_bands"], msg=f"Separated bands should pass: {res_good}")
            self.assertGreaterEqual(res_good["gap_px"], 20)

    @e2e_case(tier="selftest", feature="F13", case_id="ST-04", scope="non-av")
    def test_st04_color_swap_detector_catches_missing_rb_lut(self) -> None:
        red_mp4, _ = self.factory.red_frame_and_rb_swap_lut()
        with self.cfg.temp_workspace(prefix="st04_") as ws:
            red_png = ws / "pure_red.png"
            subprocess.run(
                [self.cfg.ffmpeg, "-v", "error", "-y", "-i", str(red_mp4), "-ss", "0.5", "-frames:v", "1", str(red_png)],
                check=True,
                capture_output=True,
            )
            cs = measure_color_swaps(red_png)
            self.assertEqual(cs["dominant"], "R", msg=f"Expected un-LUT frame to stay Red, got {cs}")
            self.assertNotEqual(cs["dominant"], "B")

    @e2e_case(tier="selftest", feature="F3", case_id="ST-05", scope="non-av")
    def test_st05_wav_goertzel_catches_channel_swap_and_av_offset(self) -> None:
        sr = 48000
        with self.cfg.temp_workspace(prefix="st05_") as ws:
            # 1) Swapped L/R + silent C
            n = sr * 2
            ch_l = [0.0625 * math.sin(2.0 * math.pi * 420.0 * i / sr) for i in range(n)]  # wrong: FR tone
            ch_r = [0.0625 * math.sin(2.0 * math.pi * 300.0 * i / sr) for i in range(n)]  # wrong: FL tone
            ch_c = [0.0] * n  # wrong: silent center
            swap_wav = ws / "swapped.wav"
            _write_float32_wav_with_sidecar(
                swap_wav,
                sample_rate=sr,
                channels_data=[ch_l, ch_r, ch_c],
                labels=["L", "R", "C"],
            )
            res_swap = analyze_wav_goertzel(swap_wav, expected_freqs={"L": 300.0, "R": 420.0, "C": 540.0})
            self.assertFalse(res_swap["passed"], msg=f"Swapped/silent channels must FAIL: {res_swap}")
            self.assertGreaterEqual(len(res_swap["problems"]), 2)

            # 2) +120ms AV sync delay
            beep_samples = [0.0] * (sr * 3)
            for expected_t in (0.5, 1.5):
                start_i = int((expected_t + 0.120) * sr)
                for k in range(int(0.04 * sr)):
                    beep_samples[start_i + k] = 0.5 * math.sin(2.0 * math.pi * 1000.0 * k / sr)
            delay_wav = ws / "delayed_beep.wav"
            _write_float32_wav_with_sidecar(
                delay_wav,
                sample_rate=sr,
                channels_data=[beep_samples, beep_samples],
                labels=["L", "R"],
                segments=[[0.0, 0]],
            )
            res_sync = analyze_wav_goertzel(delay_wav, expected_beeps=[0.5, 1.5], beep_tolerance_ms=40.0)
            self.assertFalse(res_sync["passed"])
            self.assertFalse(res_sync["av_sync"]["sync_ok"])
            self.assertGreater(res_sync["av_sync"]["max_abs_error_ms"], 40.0)

    @e2e_case(tier="selftest", feature="F5", case_id="ST-06", scope="non-av")
    def test_st06_origin_redirect_server_catches_auth_header_leakage(self) -> None:
        with MockOriginRedirectServer(expected_token="secret123") as srv:
            # Faulty client preserves X-Emby-Token and Authorization across 302
            req = urllib.request.Request(
                srv.stream_url("movie.mp4"),
                headers={"X-Emby-Token": "secret123", "Authorization": "Bearer abc"},
            )
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                self.assertEqual(resp.status, 200)
                _ = resp.read(64)

            with self.assertRaises(AssertionError, msg="Expected assert_no_auth_leakage to fail on leaked headers"):
                srv.assert_no_auth_leakage()

    @e2e_case(tier="selftest", feature="F6", case_id="ST-07", scope="non-av")
    def test_st07_streaming_range_server_catches_strm_probe_and_rst_abandon(self) -> None:
        # 1) Detect forbidden scan-time probe of .strm target
        with MockStreamingRangeServer() as srv:
            req_probe = urllib.request.Request(
                srv.strm_target_url("video.mp4"),
                headers={"Range": "bytes=0-65535"},
            )
            with urllib.request.urlopen(req_probe, timeout=5.0) as resp:
                _ = resp.read()
            self.assertGreater(srv.strm_target_probe_count, 0)

        # 2) Single connection fails on RST without retry, while HEAD & short ranges preserve quota
        with MockStreamingRangeServer(inject_rst_count=1, rst_after_bytes=4096) as srv:
            head_req = urllib.request.Request(srv.media_url("video.mp4"), method="HEAD")
            with urllib.request.urlopen(head_req, timeout=5.0) as resp:
                self.assertEqual(resp.status, 200)
            for rng, exp_len in [("bytes=0-1023", 1024), ("bytes=0-4095", 4096)]:
                short_req = urllib.request.Request(srv.media_url("video.mp4"), headers={"Range": rng})
                with urllib.request.urlopen(short_req, timeout=5.0) as resp:
                    self.assertEqual(len(resp.read()), exp_len)
            self.assertEqual(srv.rst_injected_count, 0)
            self.assertEqual(srv._remaining_rst, 1)

            got_bytes = bytearray()
            failed_on_rst = False
            try:
                with urllib.request.urlopen(srv.media_url("video.mp4"), timeout=5.0) as resp:
                    got_bytes.extend(resp.read())
            except Exception:
                failed_on_rst = True

            self.assertTrue(failed_on_rst or len(got_bytes) < len(srv.payload))
            self.assertEqual(srv.rst_injected_count, 1)
            self.assertEqual(srv._remaining_rst, 0)
            self.assertEqual(srv.peak_workers, 1)

    @e2e_case(tier="selftest", feature="F12", case_id="ST-08", scope="non-av")
    def test_st08_cloud_drive_server_catches_qps_burst_violation(self) -> None:
        with MockCloudDriveServer(qps_limit=5.0, enforce_qps_limit=False) as srv:
            for i in range(15):
                with urllib.request.urlopen(f"{srv.base_url}/pikpak/files?i={i}", timeout=5.0) as resp:
                    self.assertEqual(resp.status, 200)
                    _ = resp.read()

            with self.assertRaises(AssertionError, msg="Expected assert_qps_under(5.0) to fail on 15-req burst"):
                srv.assert_qps_under(5.0)

    @e2e_case(tier="selftest", feature="F11", case_id="ST-09", scope="non-av")
    def test_st09_proxies_catch_bypass_and_verify_real_relay(self) -> None:
        class DirectHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                self.send_response(200)
                self.send_header("Content-Length", "2")
                self.end_headers()
                self.wfile.write(b"OK")

            def log_message(self, format: str, *args: object) -> None:
                return

        target_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DirectHandler)
        t_port = target_srv.server_address[1]
        t_thr = threading.Thread(target=target_srv.serve_forever, daemon=True)
        t_thr.start()
        try:
            with MockHTTPConnectProxy() as http_proxy, MockSOCKS5Proxy() as socks_proxy:
                # 1) Fault: bypass proxy directly
                with urllib.request.urlopen(f"http://127.0.0.1:{t_port}/direct", timeout=5.0) as resp:
                    self.assertEqual(resp.read(), b"OK")
                self.assertEqual(len(http_proxy.connect_targets), 0)
                self.assertEqual(len(socks_proxy.connect_targets), 0)

                # 2) Positive check: real CONNECT & SOCKS5 relay actually forward traffic
                with socket.create_connection((http_proxy.host, http_proxy.port), timeout=5.0) as s:
                    s.sendall(f"CONNECT 127.0.0.1:{t_port} HTTP/1.1\r\nHost: 127.0.0.1:{t_port}\r\n\r\n".encode())
                    banner = s.recv(1024)
                    self.assertIn(b"200 Connection Established", banner)
                    s.sendall(b"GET /via_connect HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
                    body = s.recv(4096)
                    self.assertIn(b"OK", body)
                self.assertEqual(len(http_proxy.connect_targets), 1)
                self.assertGreater(http_proxy.bytes_relayed, 0)

                with socket.create_connection((socks_proxy.host, socks_proxy.port), timeout=5.0) as s:
                    s.sendall(b"\x05\x01\x00")
                    self.assertEqual(s.recv(2), b"\x05\x00")
                    addr_b = socket.inet_aton("127.0.0.1")
                    s.sendall(b"\x05\x01\x00\x01" + addr_b + struct.pack(">H", t_port))
                    rep = s.recv(10)
                    self.assertEqual(rep[:2], b"\x05\x00")
                    s.sendall(b"GET /via_socks5 HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
                    body = s.recv(4096)
                    self.assertIn(b"OK", body)
                self.assertEqual(len(socks_proxy.connect_targets), 1)
                self.assertGreater(socks_proxy.bytes_relayed, 0)

                # 3) Half-close preservation: SHUT_WR from client must not drop upstream response
                with socket.create_connection((http_proxy.host, http_proxy.port), timeout=5.0) as s:
                    s.sendall(f"CONNECT 127.0.0.1:{t_port} HTTP/1.1\r\nHost: 127.0.0.1:{t_port}\r\n\r\n".encode())
                    banner = s.recv(1024)
                    self.assertIn(b"200 Connection Established", banner)
                    s.sendall(b"GET /halfclose_connect HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
                    s.shutdown(socket.SHUT_WR)
                    chunks = []
                    while True:
                        part = s.recv(4096)
                        if not part:
                            break
                        chunks.append(part)
                    self.assertIn(b"OK", b"".join(chunks))
        finally:
            target_srv.shutdown()
            target_srv.server_close()
            t_thr.join(timeout=2.0)

    @e2e_case(tier="selftest", feature="RL", case_id="ST-10", scope="non-av")
    def test_st10_redline_checkers_catch_sandbox_violations(self) -> None:
        with self.cfg.temp_workspace(prefix="st10_") as sandbox:
            (sandbox / "Sources" / "FuseCore").mkdir(parents=True)
            (sandbox / "Packages" / "MediaLibrary" / "Sources").mkdir(parents=True)
            (sandbox / "App" / "FreeFuse").mkdir(parents=True)

            # Inject Android manifest reference
            (sandbox / "Package.swift").write_text('let targets = ["Android"]', encoding="utf-8")
            self.assertTrue(check_android_redline(sandbox, run_git=False))

            # Inject libmpv import
            (sandbox / "Sources" / "FuseCore" / "BadPlayer.swift").write_text(
                "import libmpv\nfunc f() { mpv_create() }\n",
                encoding="utf-8",
            )
            self.assertTrue(check_no_mpv_redline(sandbox))

            # Inject frozen CloudKit & Trakt
            (sandbox / "App" / "FreeFuse" / "Sync.swift").write_text(
                'import CloudKit\nlet u = "https://api.trakt.tv/sync"\n',
                encoding="utf-8",
            )
            self.assertTrue(check_frozen_icloud_trakt_redline(sandbox))

            # Inject unauthorized parental control logic
            (sandbox / "Packages" / "MediaLibrary" / "Sources" / "BadFilter.swift").write_text(
                "let blocked = lockAddFiles\n",
                encoding="utf-8",
            )
            self.assertTrue(check_parental_controls_redline(sandbox))

            # Inject excluded WebDAV sync + Whisper + Sparkle
            (sandbox / "App" / "FreeFuse" / "Excluded.swift").write_text(
                "import Sparkle\nfinal class WebDAVSync {}\nlet w = Whisper()\n",
                encoding="utf-8",
            )
            self.assertGreaterEqual(len(check_excluded_features_redline(sandbox)), 3)

            # Inject plaintext canary secret in sources.json and Library.sqlite
            data_dir = sandbox / "data"
            data_dir.mkdir()
            canary = "FF_SANDBOX_CANARY_98765"
            (data_dir / "sources.json").write_text(json.dumps({"password": canary}), encoding="utf-8")
            conn = sqlite3.connect(data_dir / "Library.sqlite")
            conn.execute("CREATE TABLE source (id INTEGER PRIMARY KEY, secret TEXT)")
            conn.execute("INSERT INTO source (secret) VALUES (?)", (canary,))
            conn.commit()
            conn.close()

            leaks = check_plaintext_secrets_in_files(data_dir, [canary])
            self.assertGreaterEqual(len(leaks), 3, msg=f"Expected JSON + SQLite leaks caught, got {leaks}")

    @e2e_case(tier="selftest", feature="F14", case_id="ST-11", scope="non-av")
    def test_st11_plugin_host_watchdog_kills_infinite_loop(self) -> None:
        with PluginHostClient(config=self.cfg) as client:
            client.send_initialize_async("evil.loop", "while (true) {}")
            kill_res = client.enforce_watchdog_kill(budget_ms=500, grace_ms=50)
            self.assertTrue(kill_res.sigterm_ignored, msg=f"Infinite loop JS must block jsQueue SIGTERM: {kill_res}")
            self.assertTrue(kill_res.killed_by_sigkill, msg=f"Expected SIGKILL (-9), got {kill_res}")
            self.assertLessEqual(kill_res.elapsed_ms, 700.0)

    @e2e_case(tier="selftest", feature="RL", case_id="ST-12", scope="non-av")
    def test_st12_focus_safety_redline_catches_injected_violations(self) -> None:
        # 1) Unbackgrounded `open -a` in shell & Python list
        with self.cfg.temp_workspace(prefix="st12_open_") as ws:
            e2e_dir = ws / "scripts" / "e2e"
            (e2e_dir / "suites").mkdir(parents=True)
            (e2e_dir / "bad_open.sh").write_text('#!/bin/sh\nopen -a FreeFuse "/tmp/a.mp4"\n', encoding="utf-8")
            (e2e_dir / "suites" / "bad_open.py").write_text(
                'import subprocess\nsubprocess.run(["/usr/bin/open", "-n", "-a", "FreeFuse.app"])\n',
                encoding="utf-8",
            )
            v_open = check_focus_safety_redline(ws)
            self.assertGreaterEqual(len(v_open), 2, msg=f"Expected >=2 open violations, got {v_open}")

        # 2) AppleScript osascript activate + CGEventPost
        with self.cfg.temp_workspace(prefix="st12_osa_") as ws:
            e2e_dir = ws / "scripts" / "e2e" / "suites"
            e2e_dir.mkdir(parents=True)
            (e2e_dir / "bad_activate.py").write_text(
                'import subprocess\n'
                'subprocess.run(["osascript", "-e", \'tell application "FreeFuse" to activate\'])\n'
                'PROBE = "CGEventPost(kCGHIDEventTap, evt)"\n',
                encoding="utf-8",
            )
            v_osa = check_focus_safety_redline(ws)
            self.assertGreaterEqual(len(v_osa), 2, msg=f"Expected osascript activate & CGEventPost caught, got {v_osa}")

        # 3) WindowServer screencapture / CGWindowListCreateImage / FREEFUSE_SNAPSHOT_DIR quality dependency
        with self.cfg.temp_workspace(prefix="st12_shot_") as ws:
            e2e_dir = ws / "scripts" / "e2e" / "suites"
            e2e_dir.mkdir(parents=True)
            (e2e_dir / "bad_screenshot.py").write_text(
                'import subprocess\n'
                'subprocess.run(["screencapture", "-x", "out.png"])\n'
                'SWIFT = "let img = CGWindowListCreateImage(.zero, .optionOnScreenOnly, kCGNullWindowID, .default)"\n',
                encoding="utf-8",
            )
            (e2e_dir / "bad_snapshot_hdr.py").write_text(
                'env = {"FREEFUSE_SNAPSHOT_DIR": "/tmp/snap"}\n'
                'res = measure_color_swaps("snap.png")  # HDR quality check\n',
                encoding="utf-8",
            )
            v_shot = check_focus_safety_redline(ws)
            self.assertGreaterEqual(len(v_shot), 3, msg=f"Expected screenshot/snapshot violations, got {v_shot}")

        # 4) Positive control: open -g -j + FREEFUSE_NO_ACTIVATE=1 + ui_layout_only must PASS
        with self.cfg.temp_workspace(prefix="st12_ok_") as ws:
            e2e_dir = ws / "scripts" / "e2e" / "suites"
            e2e_dir.mkdir(parents=True)
            (e2e_dir / "clean_bg.py").write_text(
                'import subprocess\n'
                'subprocess.run(["/usr/bin/open", "-g", "-j", "-n", "-a", "FreeFuse.app", "--env", "FREEFUSE_NO_ACTIVATE=1"])\n',
                encoding="utf-8",
            )
            (ws / "scripts" / "e2e" / "clean_bg.sh").write_text(
                '#!/bin/sh\nopen -g -j -a FreeFuse\n',
                encoding="utf-8",
            )
            v_ok = check_focus_safety_redline(ws)
            self.assertEqual(v_ok, [], msg=f"Clean background-safe scripts must pass RL-07, got {v_ok}")

    @e2e_case(tier="selftest", feature="RL", case_id="ST-13", scope="non-av")
    def test_st13_scope_decorator_and_runner_list_filtering(self) -> None:
        from core import config as core_config

        saved_keys = set(core_config._REGISTERED_CASES.keys())
        saved_bytecode = sys.dont_write_bytecode
        sys.dont_write_bytecode = True
        try:
            # 1) Decorator scope defaults, explicit av-gui, invalid ValueError, and registry retention
            @e2e_case(tier="1", feature="F7", case_id="ST13-DEF")
            def _fn_default() -> None:
                return None

            @e2e_case(tier="2", feature="F1", case_id="ST13-AV", scope="av-gui")
            def _fn_av() -> None:
                return None

            self.assertEqual(_fn_default._e2e_meta["scope"], "non-av")
            self.assertEqual(_fn_av._e2e_meta["scope"], "av-gui")
            with self.assertRaises(ValueError):
                e2e_case(tier="1", feature="F1", scope="invalid-scope")

            registered = list_registered_cases()
            by_id = {item["case_id"]: item for item in registered}
            self.assertIn("ST13-DEF", by_id)
            self.assertEqual(by_id["ST13-DEF"]["scope"], "non-av")
            self.assertIn("ST13-AV", by_id)
            self.assertEqual(by_id["ST13-AV"]["scope"], "av-gui")

            # 2) Sandbox suite verifying --list (zero instantiation/setUp/exec) and --scope filtering
            with self.cfg.temp_workspace(prefix="st13_scope_") as ws:
                e2e_root = ws / "scripts" / "e2e"
                suites_dir = e2e_root / "suites"
                suites_dir.mkdir(parents=True)
                (suites_dir / "__init__.py").write_text("", encoding="utf-8")
                sentinel = ws / "sentinel.txt"

                (suites_dir / "test_scope_matrix.py").write_text(
                    "from pathlib import Path\n"
                    "import unittest\n"
                    "from core.config import e2e_case\n"
                    f"SENTINEL = Path({str(sentinel)!r})\n"
                    "def _log(msg: str) -> None:\n"
                    "    with SENTINEL.open('a', encoding='utf-8') as fh:\n"
                    "        fh.write(msg + '\\n')\n"
                    "class DummyScopeSuite(unittest.TestCase):\n"
                    "    def __init__(self, methodName='runTest'):\n"
                    "        super().__init__(methodName)\n"
                    "        _log(f'INIT:{methodName}')\n"
                    "    @classmethod\n"
                    "    def setUpClass(cls) -> None:\n"
                    "        _log('SETUP_CLASS')\n"
                    "    def setUp(self) -> None:\n"
                    "        _log(f'SETUP:{self._testMethodName}')\n"
                    "    @e2e_case(tier='1', feature='F7', case_id='S-NONAV', scope='non-av')\n"
                    "    def test_a_non_av(self) -> None:\n"
                    "        _log('RUN:S-NONAV')\n"
                    "    @e2e_case(tier='1', feature='F5', case_id='S-DEFAULT')\n"
                    "    def test_b_default_scope(self) -> None:\n"
                    "        _log('RUN:S-DEFAULT')\n"
                    "    @e2e_case(tier='2', feature='F1', case_id='S-AVGUI', scope='av-gui')\n"
                    "    def test_c_av_gui(self) -> None:\n"
                    "        _log('RUN:S-AVGUI')\n",
                    encoding="utf-8",
                )

                # --list --scope non-av
                list_nonav_json = ws / "list_nonav.json"
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc = run_e2e.main(
                        ["--list", "--scope", "non-av", "--json-out", str(list_nonav_json)],
                        e2e_root=e2e_root,
                    )
                self.assertEqual(rc, 0)
                self.assertFalse(sentinel.exists(), msg="--list must never instantiate TestCase or run setUp/tests")
                d_nonav = json.loads(list_nonav_json.read_text(encoding="utf-8"))
                self.assertEqual([c["id"] for c in d_nonav["cases"]], ["S-NONAV", "S-DEFAULT"])
                self.assertEqual(d_nonav["summary"]["by_scope"], {"non-av": 2})

                # --list --scope av-gui
                list_avgui_json = ws / "list_avgui.json"
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc = run_e2e.main(
                        ["--list", "--scope", "av-gui", "--json-out", str(list_avgui_json)],
                        e2e_root=e2e_root,
                    )
                self.assertEqual(rc, 0)
                self.assertFalse(sentinel.exists(), msg="--list must never instantiate TestCase or run setUp/tests")
                d_avgui = json.loads(list_avgui_json.read_text(encoding="utf-8"))
                self.assertEqual([c["id"] for c in d_avgui["cases"]], ["S-AVGUI"])
                self.assertEqual(d_avgui["summary"]["by_scope"], {"av-gui": 1})
                self.assertEqual(d_avgui["summary"]["by_tier"], {"2": 1})
                self.assertEqual(d_avgui["summary"]["by_feature"], {"F1": 1})

                # --list --scope all
                list_all_json = ws / "list_all.json"
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc = run_e2e.main(
                        ["--list", "--scope", "all", "--json-out", str(list_all_json)],
                        e2e_root=e2e_root,
                    )
                self.assertEqual(rc, 0)
                self.assertFalse(sentinel.exists())
                d_all = json.loads(list_all_json.read_text(encoding="utf-8"))
                self.assertEqual(d_all["total"], 3)
                self.assertEqual(d_all["summary"]["by_scope"], {"av-gui": 1, "non-av": 2})

                # Normal execution: --scope non-av runs ONLY non-av cases
                run_nonav_json = ws / "run_nonav.json"
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc = run_e2e.main(
                        ["--scope", "non-av", "--skip-freshness-check", "--json-out", str(run_nonav_json)],
                        e2e_root=e2e_root,
                    )
                self.assertEqual(rc, 0)
                log_nonav = sentinel.read_text(encoding="utf-8")
                self.assertIn("RUN:S-NONAV", log_nonav)
                self.assertIn("RUN:S-DEFAULT", log_nonav)
                self.assertNotIn("RUN:S-AVGUI", log_nonav)
                self.assertNotIn("INIT:test_c_av_gui", log_nonav)

                # Normal execution: --scope av-gui runs ONLY av-gui cases
                sentinel.unlink()
                run_avgui_json = ws / "run_avgui.json"
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc = run_e2e.main(
                        ["--scope", "av-gui", "--skip-freshness-check", "--json-out", str(run_avgui_json)],
                        e2e_root=e2e_root,
                    )
                self.assertEqual(rc, 0)
                log_avgui = sentinel.read_text(encoding="utf-8")
                self.assertIn("RUN:S-AVGUI", log_avgui)
                self.assertNotIn("RUN:S-NONAV", log_avgui)
                self.assertNotIn("RUN:S-DEFAULT", log_avgui)

                # Normal execution with 0 matched cases exits 1
                run_empty_json = ws / "run_empty.json"
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    rc = run_e2e.main(
                        ["--tier", "4", "--scope", "av-gui", "--skip-freshness-check", "--json-out", str(run_empty_json)],
                        e2e_root=e2e_root,
                    )
                self.assertEqual(rc, 1)
                d_empty = json.loads(run_empty_json.read_text(encoding="utf-8"))
                self.assertEqual(d_empty["counts"]["total"], 0)
                self.assertEqual(d_empty["counts"]["error"], 1)
        finally:
            sys.dont_write_bytecode = saved_bytecode
            for mod_name in [m for m in sys.modules if m.startswith("_e2e_discover_")]:
                sys.modules.pop(mod_name, None)
            for key in set(core_config._REGISTERED_CASES.keys()) - saved_keys:
                core_config._REGISTERED_CASES.pop(key, None)
