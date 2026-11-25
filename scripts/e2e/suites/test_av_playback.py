"""E2E-M2 Opaque-Box AV Playback Suite: F1, F2, F3, F4, F8, F13 (Tier 1 & Tier 2)."""

from __future__ import annotations

import array
import ctypes
import fcntl
import http.server
import json
import math
import os
import plistlib
import re
import shutil
import socketserver
import subprocess
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

from core.analyzers import (
    analyze_wav_goertzel,
    compute_cold_start_metrics,
    compute_comb_metric,
    decode_png,
    extract_audio_output_json,
    find_subtitle_bands,
    measure_color_swaps,
)
from core.cli_driver import (
    extract_frame,
    launch_app_isolated,
    play_headless,
    probe_media,
    seek_test,
)
from core.config import E2EConfig, e2e_case, get_config
from core.swift_probe import ProbeResult, run_public_swift_probe
from fixtures.sample_factory import SampleFactory
from mocks.http_streaming import MockRemoteISOServer

_DEFAULTS_THREAD_LOCK = threading.Lock()
_DEFAULTS_DOMAIN = "dev.freefuse.app"
_BG_APP_ENV = {
    "FREEFUSE_NO_ACTIVATE": "1",
    "FREEFUSE_BACKGROUND_TEST": "1",
}

_MR_PLAY = 0
_MR_PAUSE = 1


def _load_mediaremote() -> ctypes.CDLL:
    mr = ctypes.CDLL("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote")
    mr.MRMediaRemoteSendCommand.argtypes = [ctypes.c_uint32, ctypes.c_void_p]
    mr.MRMediaRemoteSendCommand.restype = ctypes.c_bool
    mr.MRMediaRemoteSetElapsedTime.argtypes = [ctypes.c_double]
    mr.MRMediaRemoteSetElapsedTime.restype = None
    return mr


def _send_mediaremote_command(command: int) -> bool:
    mr = _load_mediaremote()
    return bool(mr.MRMediaRemoteSendCommand(int(command), None))


def _mediaremote_set_elapsed_time(seconds: float) -> None:
    mr = _load_mediaremote()
    mr.MRMediaRemoteSetElapsedTime(float(seconds))


def _odd_parity(byte: int) -> int:
    b = byte & 0x7F
    ones = bin(b).count("1")
    return b | (0x80 if ones % 2 == 0 else 0)


def _escape_h264_rbsp(payload: bytes) -> bytes:
    escaped = bytearray()
    zeros = 0
    for x in payload:
        if zeros >= 2 and x <= 3:
            escaped.append(3)
            zeros = 0
        escaped.append(x)
        zeros = zeros + 1 if x == 0 else 0
    return bytes(escaped)


def _build_a53_cc_h264(cfg: E2EConfig, ws: Path, *, variant: str = "popon") -> Path:
    """Synthesize a valid H.264 Annex-B stream carrying ATSC A/53 GA94 EIA-608 SEI NALs."""
    raw_h264 = ws / f"raw_{variant}.h264"
    out_h264 = ws / f"cc_{variant}.h264"
    subprocess.run(
        [
            cfg.ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "color=c=black:s=640x360:r=24:d=1",
            "-c:v",
            "libx264",
            "-pix_fmt",
            "yuv420p",
            "-f",
            "h264",
            str(raw_h264),
        ],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    data = raw_h264.read_bytes()
    idx = data.find(b"\x00\x00\x01\x65")
    if idx < 0:
        idx = data.find(b"\x00\x00\x00\x01\x65")
    if idx < 0:
        raise RuntimeError("Failed to locate IDR slice in synthetic H.264 stream")

    if variant == "popon":
        cc_triplets = [
            (0xFC, _odd_parity(0x14), _odd_parity(0x20)),  # RCL (Pop-on)
            (0xFC, _odd_parity(0x14), _odd_parity(0x70)),  # PAC row 15
            (0xFC, _odd_parity(ord("C")), _odd_parity(ord("C"))),
            (0xFC, _odd_parity(0x14), _odd_parity(0x2F)),  # EOC
        ]
    elif variant == "rollup":
        cc_triplets = [
            (0xFC, _odd_parity(0x14), _odd_parity(0x25)),  # RU2 (Roll-up 2 rows)
            (0xFC, _odd_parity(0x14), _odd_parity(0x2D)),  # CR
            (0xFC, _odd_parity(ord("R")), _odd_parity(ord("U"))),
            (0xFC, _odd_parity(0x14), _odd_parity(0x2C)),  # EDM
        ]
    else:
        cc_triplets = []

    if cc_triplets:
        header = bytes([0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03, 0x40 | len(cc_triplets), 0xFF])
        body = b"".join(bytes(t) for t in cc_triplets)
        cc_bytes = header + body + b"\xFF"
        sei_payload = bytes([4, len(cc_bytes)]) + cc_bytes + b"\x80"
    else:
        cc_bytes = bytes([0xB5, 0x00, 0x31, 0x47, 0x41, 0x39, 0x34, 0x03, 0x40, 0xFF])
        sei_payload = bytes([4, len(cc_bytes)]) + cc_bytes + b"\x80"

    sei_nal = b"\x00\x00\x01\x06" + _escape_h264_rbsp(sei_payload)
    out_h264.write_bytes(data[:idx] + sei_nal + data[idx:])
    return out_h264


def _build_m4a_tone(cfg: E2EConfig, ws: Path, *, title: str = "E2E Audio Track") -> Path:
    out = ws / "tone_test.m4a"
    subprocess.run(
        [
            cfg.ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            "sine=frequency=440:sample_rate=48000:duration=4",
            "-c:a",
            "aac",
            "-b:a",
            "128k",
            "-metadata",
            f"title={title}",
            "-metadata",
            "artist=FreeFuseE2E",
            str(out),
        ],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return out


def _build_short_mp4(cfg: E2EConfig, ws: Path, *, duration_s: float = 2.0) -> Path:
    out = ws / "short_eof_test.mp4"
    subprocess.run(
        [
            cfg.ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "lavfi",
            "-i",
            f"color=c=0x204080:s=640x360:r=24:d={duration_s}",
            "-f",
            "lavfi",
            "-i",
            f"anullsrc=r=48000:cl=stereo:d={duration_s}",
            "-c:v",
            "libx264",
            "-preset",
            "ultrafast",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-shortest",
            "-movflags",
            "+faststart",
            str(out),
        ],
        check=True,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return out


def _build_valid_dvd_iso(cfg: E2EConfig, factory: SampleFactory, ws: Path, *, pad_mb: int = 32) -> Path:
    """Build a valid UDF+ISO DVD image (VIDEO_TS.IFO + VTS_01_1.VOB + PADDING.BIN) provable by fusecore-cli."""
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


class _MockNonRange200ISOServer:
    """HTTP server that ignores Range headers and responds 200 OK without Accept-Ranges."""

    def __init__(self, iso_path: Path) -> None:
        self.iso_path = Path(iso_path)
        self.iso_size = self.iso_path.stat().st_size
        self._lock = threading.Lock()
        self.total_bytes_sent = 0
        self.requests: list[tuple[str, dict[str, str]]] = []
        self._srv: socketserver.ThreadingTCPServer | None = None
        self._thr: threading.Thread | None = None

    @property
    def iso_url(self) -> str:
        assert self._srv is not None
        return f"http://127.0.0.1:{self._srv.server_address[1]}/disc_no_range.iso"

    def __enter__(self) -> "_MockNonRange200ISOServer":
        parent = self

        class NonRangeHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def _serve(self, send_body: bool) -> None:
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                with parent._lock:
                    parent.requests.append((self.command, hdrs))
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(parent.iso_size))
                self.end_headers()
                if not send_body:
                    return
                try:
                    with parent.iso_path.open("rb") as fh:
                        while True:
                            chunk = fh.read(65536)
                            if not chunk:
                                break
                            self.wfile.write(chunk)
                            self.wfile.flush()
                            with parent._lock:
                                parent.total_bytes_sent += len(chunk)
                except (BrokenPipeError, ConnectionResetError, OSError):
                    return

            def do_HEAD(self) -> None:
                self._serve(send_body=False)

            def do_GET(self) -> None:
                self._serve(send_body=True)

        class _TCPServer(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self._srv = _TCPServer(("127.0.0.1", 0), NonRangeHandler)
        self._thr = threading.Thread(target=self._srv.serve_forever, daemon=True)
        self._thr.start()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        if self._srv is not None:
            try:
                self._srv.shutdown()
                self._srv.server_close()
            except Exception:
                pass
        if self._thr is not None:
            self._thr.join(timeout=2.0)


@contextmanager
def _backup_user_defaults(cfg: E2EConfig) -> Iterator[tuple[bool, dict[str, Any]]]:
    """Safely export and restore dev.freefuse.app UserDefaults under a dedicated defaults lock."""
    cfg.ensure_dirs()
    tmp_root = cfg.e2e_build_dir / "tmp"
    backup_plist = Path(tempfile.mktemp(prefix="ud_backup_", suffix=".plist", dir=str(tmp_root)))
    ud_lock_file = cfg.e2e_build_dir / "userdefaults.lock"

    with _DEFAULTS_THREAD_LOCK:
        with ud_lock_file.open("a+") as lk:
            fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
            existed = False
            parsed: dict[str, Any] = {}
            try:
                exp = subprocess.run(
                    ["defaults", "export", _DEFAULTS_DOMAIN, str(backup_plist)],
                    capture_output=True,
                    text=True,
                    timeout=10,
                )
                if exp.returncode == 0 and backup_plist.exists():
                    existed = True
                    loaded = plistlib.loads(backup_plist.read_bytes())
                    if isinstance(loaded, dict):
                        parsed = loaded
                yield existed, parsed
            finally:
                try:
                    time.sleep(0.15)
                    subprocess.run(
                        ["defaults", "delete", _DEFAULTS_DOMAIN],
                        capture_output=True,
                        text=True,
                        timeout=10,
                    )
                    if existed and backup_plist.exists():
                        imp = subprocess.run(
                            ["defaults", "import", _DEFAULTS_DOMAIN, str(backup_plist)],
                            capture_output=True,
                            text=True,
                            timeout=10,
                        )
                        if imp.returncode != 0:
                            raise RuntimeError(
                                f"Failed to restore UserDefaults {_DEFAULTS_DOMAIN}: {imp.stderr.strip()}"
                            )
                finally:
                    backup_plist.unlink(missing_ok=True)
                    fcntl.flock(lk.fileno(), fcntl.LOCK_UN)


def _write_user_defaults_plist(cfg: E2EConfig, data: dict[str, Any]) -> None:
    tmp_root = cfg.e2e_build_dir / "tmp"
    seed_plist = Path(tempfile.mktemp(prefix="ud_seed_", suffix=".plist", dir=str(tmp_root)))
    try:
        seed_plist.write_bytes(plistlib.dumps(data))
        imp = subprocess.run(
            ["defaults", "import", _DEFAULTS_DOMAIN, str(seed_plist)],
            capture_output=True,
            text=True,
            timeout=10,
        )
        if imp.returncode != 0:
            raise RuntimeError(f"Failed to import seeded UserDefaults: {imp.stderr.strip()}")
    finally:
        seed_plist.unlink(missing_ok=True)


def _read_user_defaults_dict() -> dict[str, Any]:
    exp = subprocess.run(
        ["defaults", "export", _DEFAULTS_DOMAIN, "-"],
        capture_output=True,
        timeout=10,
    )
    if exp.returncode != 0 or not exp.stdout:
        return {}
    loaded = plistlib.loads(exp.stdout)
    return loaded if isinstance(loaded, dict) else {}


class _BaseAVTestCase(unittest.TestCase):
    cfg: E2EConfig
    factory: SampleFactory

    @classmethod
    def setUpClass(cls) -> None:
        cls.cfg = get_config()
        cls.factory = SampleFactory(cls.cfg)

    def _run_swift_probe(
        self,
        probe_name: str,
        swift_source: str,
        *,
        env: dict[str, str] | None = None,
        timeout: int = 30,
    ) -> ProbeResult:
        try:
            res = run_public_swift_probe(
                probe_name,
                swift_source,
                env=env,
                timeout=timeout,
                config=self.cfg,
            )
        except Exception as exc:
            self.fail(f"[{probe_name}] Swift probe runner raised unexpected error: {exc}")
        if not res.compiled:
            self.fail(f"[{probe_name}] Public Swift contract compile failed:\n{res.compile_error}")
        if res.returncode != 0:
            self.fail(
                f"[{probe_name}] Swift probe exited with rc={res.returncode}\n"
                f"stdout={res.stdout.strip()}\nstderr={res.stderr.strip()}"
            )
        return res

    def _app_binary_for_inspection(self) -> Path:
        return self.cfg.app_debug_dylib if self.cfg.app_debug_dylib.exists() else self.cfg.app_executable

    def _otool_libs(self, binary: Path) -> str:
        if not binary.exists():
            self.fail(f"Binary not found for otool inspection: {binary}")
        proc = subprocess.run(["otool", "-L", str(binary)], capture_output=True, text=True, timeout=15)
        if proc.returncode != 0:
            self.fail(f"otool -L failed on {binary}: {proc.stderr.strip()}")
        return proc.stdout

    def _nm_symbols(self, binary: Path) -> str:
        if not binary.exists():
            self.fail(f"Binary not found for nm inspection: {binary}")
        proc = subprocess.run(["nm", "-u", str(binary)], capture_output=True, text=True, timeout=20)
        if proc.returncode != 0:
            self.fail(f"nm -u failed on {binary}: {proc.stderr.strip()}")
        return proc.stdout

    def _binary_strings(self, binary: Path) -> str:
        if not binary.exists():
            self.fail(f"Binary not found for strings inspection: {binary}")
        proc = subprocess.run(["strings", "-n", "6", str(binary)], capture_output=True, text=True, timeout=20)
        if proc.returncode != 0:
            self.fail(f"strings failed on {binary}: {proc.stderr.strip()}")
        return proc.stdout

    def _assert_no_comb_artifacts(self, png_path: Path, label: str) -> dict[str, Any]:
        metrics = compute_comb_metric(png_path)
        self.assertFalse(
            metrics["has_combing"],
            msg=f"{label} retained combing artifacts: {metrics}",
        )
        self.assertTrue(
            metrics["is_deinterlaced"],
            msg=f"{label} did not meet deinterlace threshold: {metrics}",
        )
        return metrics

    def _verify_linear_f32_edr(
        self,
        f32_path: Path,
        width: int,
        height: int,
        *,
        min_peak: float = 1.05,
        max_peak: float = 2.5,
        max_black_luma: float = 0.08,
    ) -> dict[str, float]:
        self.assertTrue(f32_path.exists(), msg=f"Linear dump file missing: {f32_path}")
        px = array.array("f")
        px.frombytes(f32_path.read_bytes())
        expected_len = width * height * 4
        self.assertEqual(len(px), expected_len, msg=f"Unexpected float count: {len(px)} vs {expected_len}")

        min_luma = float("inf")
        max_val = float("-inf")
        max_luma = float("-inf")
        nonfinite = 0
        for i in range(0, expected_len, 16):  # deterministic subsampling across entire frame
            r, g, b = px[i], px[i + 1], px[i + 2]
            if not (math.isfinite(r) and math.isfinite(g) and math.isfinite(b)):
                nonfinite += 1
                continue
            max_val = max(max_val, r, g, b)
            luma = 0.2290 * r + 0.6917 * g + 0.0793 * b
            min_luma = min(min_luma, luma)
            max_luma = max(max_luma, luma)

        self.assertEqual(nonfinite, 0, msg=f"Non-finite linear pixel samples detected: {nonfinite}")
        self.assertGreater(max_val, min_peak, msg=f"Linear EDR peak collapsed <= {min_peak}: {max_val:.4f}")
        self.assertLessEqual(max_val, max_peak, msg=f"Linear EDR peak exceeded headroom ceiling {max_peak}: {max_val:.4f}")
        self.assertLessEqual(min_luma, max_black_luma, msg=f"Black level elevated/grayed (> {max_black_luma}): {min_luma:.4f}")
        self.assertGreater(max_luma - min_luma, 0.8, msg=f"Dynamic range collapsed: min={min_luma:.4f}, max={max_luma:.4f}")
        return {"min_luma": min_luma, "max_luma": max_luma, "max_val": max_val}


# ==============================================================================
# F1: P0-1 隔行片源原生 VT 硬解去隔行修复 (5 Tier 1 + 5 Tier 2)
# ==============================================================================


class TestF1Deinterlace(_BaseAVTestCase):
    @e2e_case(tier="1", feature="F1", case_id="F1-T1-01", description="H.264 1080i TFF default HW VT deinterlace", scope="av-gui")
    def test_f1_t1_01_h264_tff_default_hw_deinterlace(self) -> None:
        sample = self.factory.interlaced_h264_tff()
        with self.cfg.temp_workspace("f1_t1_01_") as ws:
            png = ws / "h264_tff.png"
            res = extract_frame(sample, at=0.5, out_png=png, display_709=True, config=self.cfg)
            self.assertEqual(res.returncode, 0, msg=f"frame failed: stdout={res.stdout} stderr={res.stderr}")
            self.assertIn("decoder=native VideoToolbox", res.stdout, msg=f"H.264 1080i TFF fell back off VT: {res.stdout}")
            self.assertIn("hw=true", res.stdout, msg=f"H.264 1080i TFF did not use hardware decode: {res.stdout}")
            self._assert_no_comb_artifacts(png, "H.264 TFF")

    @e2e_case(tier="1", feature="F1", case_id="F1-T1-02", description="HEVC 1080i TFF default HW VT deinterlace", scope="av-gui")
    def test_f1_t1_02_hevc_tff_default_hw_deinterlace(self) -> None:
        sample = self.factory.interlaced_hevc_tff()
        with self.cfg.temp_workspace("f1_t1_02_") as ws:
            png = ws / "hevc_tff.png"
            res = extract_frame(sample, at=0.5, out_png=png, display_709=True, config=self.cfg)
            self.assertEqual(res.returncode, 0, msg=f"frame failed: stdout={res.stdout} stderr={res.stderr}")
            self.assertIn("decoder=native VideoToolbox", res.stdout, msg=res.stdout)
            self.assertIn("hw=true", res.stdout, msg=res.stdout)
            self._assert_no_comb_artifacts(png, "HEVC TFF")

    @e2e_case(tier="1", feature="F1", case_id="F1-T1-03", description="Interlaced playback forces Metal route and VT HW", scope="av-gui")
    def test_f1_t1_03_interlaced_playback_metal_route(self) -> None:
        hevc_sample = self.factory.interlaced_hevc_tff()
        res_hevc = play_headless(hevc_sample, duration=1.5, mute=True, config=self.cfg)
        self.assertEqual(res_hevc.returncode, 0, msg=res_hevc.stderr)
        self.assertIn("decoder=native VideoToolbox", res_hevc.stdout, msg=res_hevc.stdout)
        self.assertIn("hw=true", res_hevc.stdout, msg=res_hevc.stdout)
        self.assertIn("route render=Metal reason=interlaced-source-metal", res_hevc.stdout, msg=res_hevc.stdout)

        h264_sample = self.factory.interlaced_h264_tff()
        res_h264 = play_headless(h264_sample, duration=1.5, mute=True, config=self.cfg)
        self.assertEqual(res_h264.returncode, 0, msg=res_h264.stderr)
        self.assertIn("decoder=native VideoToolbox", res_h264.stdout, msg=res_h264.stdout)
        self.assertIn("hw=true", res_h264.stdout, msg=f"H.264 interlaced playback dropped to SW: {res_h264.stdout}")
        self.assertIn("route render=Metal reason=interlaced-source-metal", res_h264.stdout, msg=res_h264.stdout)

    @e2e_case(tier="1", feature="F1", case_id="F1-T1-04", description="VideoDecoder bwdif outputs progressive field-doubled frames", scope="av-gui")
    def test_f1_t1_04_swift_probe_field_doubling_and_progressive_flags(self) -> None:
        sample = self.factory.interlaced_hevc_tff()
        swift = f"""
import CFFmpeg
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let demuxer = try Demuxer(url: {json.dumps(str(sample))})
        let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        precondition(vIdx >= 0, "No video stream")
        let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true, preference: .automatic, deinterlaceMode: .bwdif)
        dec.start()
        demuxer.start()
        var count = 0
        var stillInterlaced = 0
        var nonProgressive = 0
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {{
            guard let item = dec.output.get(timeout: 0.2) else {{ continue }}
            switch item {{
            case .frame(let f):
                count += 1
                if f.isInterlaced {{ stillInterlaced += 1 }}
                if f.fieldOrder != .progressive {{ nonProgressive += 1 }}
            case .eof:
                let st = dec.stats
                dec.stop()
                demuxer.stop()
                print("count=\\(count) hw=\\(st.hardware) deint=\\(st.deinterlacing) interlaced=\\(stillInterlaced) nonProg=\\(nonProgressive)")
                precondition(st.hardware, "Expected hardware decoding")
                precondition(st.deinterlacing, "Expected stats.deinterlacing == true")
                precondition(stillInterlaced == 0, "Output frames must have isInterlaced == false")
                precondition(nonProgressive == 0, "Output frames must have fieldOrder == .progressive")
                precondition(count >= 90, "Expected field-doubled count >= 90 for 3s 30i stream, got \\(count)")
                return
            }}
        }}
        fatalError("Timed out waiting for EOF; count=\\(count)")
    }}
}}
"""
        self._run_swift_probe("f1_t1_04_field_doubling", swift, timeout=30)

    @e2e_case(tier="1", feature="F1", case_id="F1-T1-05", description="DeinterlaceMode.off shows combing vs .bwdif clean", scope="av-gui")
    def test_f1_t1_05_off_vs_bwdif_comb_contrast(self) -> None:
        sample = self.factory.interlaced_hevc_tff()
        with self.cfg.temp_workspace("f1_t1_05_") as ws:
            off_png = ws / "off.png"
            bwdif_png = ws / "bwdif.png"
            swift = f"""
import CFFmpeg
import Foundation
import FuseCore

func renderOne(url: String, mode: DeinterlaceMode, outPath: String) throws {{
    let demuxer = try Demuxer(url: url)
    let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
    let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true, preference: .automatic, deinterlaceMode: mode)
    dec.start()
    demuxer.start()
    var picked: VideoFrame?
    let deadline = Date().addingTimeInterval(10)
    var seen = 0
    while Date() < deadline {{
        guard let item = dec.output.get(timeout: 0.2) else {{ continue }}
        if case .frame(let f) = item {{
            seen += 1
            if seen >= 12 {{ picked = f; break }}
        }} else if case .eof = item {{
            break
        }}
    }}
    dec.stop()
    demuxer.stop()
    guard let frame = picked else {{ fatalError("No frame decoded for mode \\(mode)") }}
    let offscreen = OffscreenRenderer()
    let img = try offscreen.render(frame, display: DisplayCapabilities(headroom: 1))
    try OffscreenRenderer.writePNG(img, to: URL(fileURLWithPath: outPath))
}}

@main
struct ProbeMain {{
    static func main() throws {{
        try renderOne(url: {json.dumps(str(sample))}, mode: .off, outPath: {json.dumps(str(off_png))})
        try renderOne(url: {json.dumps(str(sample))}, mode: .bwdif, outPath: {json.dumps(str(bwdif_png))})
        print("rendered_both=true")
    }}
}}
"""
            self._run_swift_probe("f1_t1_05_off_vs_bwdif", swift, timeout=30)
            m_off = compute_comb_metric(off_png)
            m_bwdif = compute_comb_metric(bwdif_png)
            self.assertTrue(
                m_off["has_combing"],
                msg=f"Control mode .off failed to preserve raw comb artifacts: {m_off}",
            )
            self.assertTrue(
                m_bwdif["is_deinterlaced"],
                msg=f"Mode .bwdif failed to clean comb artifacts: {m_bwdif}",
            )
            self.assertGreater(m_off["comb_energy"], m_bwdif["comb_energy"] * 3.0)

    @e2e_case(tier="2", feature="F1", case_id="F1-T2-01", description="H.264 BFF MKV fieldOrder detection and default HW deinterlace", scope="av-gui")
    def test_f1_t2_01_h264_bff_mkv_field_order_and_hw(self) -> None:
        sample = self.factory.interlaced_h264_bff()
        with self.cfg.temp_workspace("f1_t2_01_") as ws:
            png = ws / "h264_bff.png"
            res = extract_frame(sample, at=0.5, out_png=png, display_709=True, config=self.cfg)
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn("decoder=native VideoToolbox", res.stdout, msg=f"H.264 BFF fell back off VT: {res.stdout}")
            self.assertIn("hw=true", res.stdout, msg=f"H.264 BFF did not use hardware decode: {res.stdout}")
            self._assert_no_comb_artifacts(png, "H.264 BFF")

    @e2e_case(tier="2", feature="F1", case_id="F1-T2-02", description="HEVC BFF MKV default HW VT deinterlace", scope="av-gui")
    def test_f1_t2_02_hevc_bff_default_hw_deinterlace(self) -> None:
        sample = self.factory.interlaced_hevc_bff()
        with self.cfg.temp_workspace("f1_t2_02_") as ws:
            png = ws / "hevc_bff.png"
            res = extract_frame(sample, at=0.5, out_png=png, display_709=True, config=self.cfg)
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            self.assertIn("decoder=native VideoToolbox", res.stdout, msg=res.stdout)
            self.assertIn("hw=true", res.stdout, msg=res.stdout)
            self._assert_no_comb_artifacts(png, "HEVC BFF")

    @e2e_case(tier="2", feature="F1", case_id="F1-T2-03", description="DeinterlaceMode yadif/bwdif/linear frame rate & comb checks", scope="av-gui")
    def test_f1_t2_03_deinterlace_modes_rate_and_quality(self) -> None:
        sample = self.factory.interlaced_hevc_bff()
        with self.cfg.temp_workspace("f1_t2_03_") as ws:
            pngs = {m: ws / f"{m}.png" for m in ("yadif", "bwdif", "linear")}
            swift = f"""
import CFFmpeg
import Foundation
import FuseCore

func runMode(url: String, mode: DeinterlaceMode, outPNG: String) throws -> Int {{
    let demuxer = try Demuxer(url: url)
    let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
    let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true, preference: .automatic, deinterlaceMode: mode)
    dec.start()
    demuxer.start()
    var count = 0
    var saved = false
    let deadline = Date().addingTimeInterval(15)
    while Date() < deadline {{
        guard let item = dec.output.get(timeout: 0.2) else {{ continue }}
        switch item {{
        case .frame(let f):
            count += 1
            if !saved && count >= 8 {{
                let off = OffscreenRenderer()
                let img = try off.render(f, display: DisplayCapabilities(headroom: 1))
                try OffscreenRenderer.writePNG(img, to: URL(fileURLWithPath: outPNG))
                saved = true
            }}
        case .eof:
            dec.stop()
            demuxer.stop()
            return count
        }}
    }}
    fatalError("Timeout in mode \\(mode)")
}}

@main
struct ProbeMain {{
    static func main() throws {{
        let yCount = try runMode(url: {json.dumps(str(sample))}, mode: .yadif, outPNG: {json.dumps(str(pngs["yadif"]))})
        let bCount = try runMode(url: {json.dumps(str(sample))}, mode: .bwdif, outPNG: {json.dumps(str(pngs["bwdif"]))})
        let lCount = try runMode(url: {json.dumps(str(sample))}, mode: .linear, outPNG: {json.dumps(str(pngs["linear"]))})
        print("yadif=\\(yCount) bwdif=\\(bCount) linear=\\(lCount)")
        precondition(yCount >= lCount * 3 / 2, "yadif should ~2x field rate over linear: \\(yCount) vs \\(lCount)")
        precondition(bCount >= lCount * 3 / 2, "bwdif should ~2x field rate over linear: \\(bCount) vs \\(lCount)")
    }}
}}
"""
            self._run_swift_probe("f1_t2_03_modes", swift, timeout=45)
            for mode, png in pngs.items():
                self._assert_no_comb_artifacts(png, f"mode={mode}")

    @e2e_case(tier="2", feature="F1", case_id="F1-T2-04", description="Rapid seeks + EOF flush on interlaced HEVC without stale frames", scope="av-gui")
    def test_f1_t2_04_rapid_seek_and_eof_flush(self) -> None:
        sample = self.factory.interlaced_hevc_tff()
        st = seek_test(sample, decoder="nativeVT", config=self.cfg)
        self.assertEqual(st.returncode, 0, msg=f"seek-test failed: {st.stdout}\n{st.stderr}")
        self.assertIn("PASS", st.stdout, msg=st.stdout)

        swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {json.dumps(str(sample))})
        req.autoplay = true
        req.decoderPreference = .nativeVT
        try engine.open(req)
        usleep(200_000)
        for target in [0.5, 2.2, 0.1, 1.8] {{
            engine.seek(to: target)
            usleep(180_000)
        }}
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline && engine.state != .ended && engine.state != .failed("") {{
            if case .failed(let msg) = engine.state {{
                fatalError("Engine failed after seeks: \\(msg)")
            }}
            usleep(50_000)
        }}
        let stats = engine.stats
        engine.close()
        precondition(stats.hardwareDecoding, "Expected hardwareDecoding after rapid seeks")
        print("stats_ok hw=\\(stats.hardwareDecoding)")
    }}
}}
"""
        self._run_swift_probe("f1_t2_04_rapid_seek", swift, timeout=30)

    @e2e_case(tier="2", feature="F1", case_id="F1-T2-05", description="Progressive source does not trigger deinterlacing", scope="av-gui")
    def test_f1_t2_05_progressive_not_deinterlaced(self) -> None:
        progressive = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        swift = f"""
import CFFmpeg
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let demuxer = try Demuxer(url: {json.dumps(str(progressive))})
        let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true, preference: .automatic, deinterlaceMode: .bwdif)
        dec.start()
        demuxer.start()
        var checked = 0
        var interlacedCount = 0
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline && checked < 30 {{
            guard let item = dec.output.get(timeout: 0.2) else {{ continue }}
            if case .frame(let f) = item {{
                checked += 1
                if f.isInterlaced || f.fieldOrder != .progressive {{
                    interlacedCount += 1
                }}
            }} else if case .eof = item {{
                break
            }}
        }}
        let st = dec.stats
        dec.stop()
        demuxer.stop()
        print("checked=\\(checked) deint=\\(st.deinterlacing) interlacedCount=\\(interlacedCount)")
        precondition(checked >= 15, "Too few frames checked")
        precondition(!st.deinterlacing, "Progressive source must not enable deinterlacing")
        precondition(interlacedCount == 0, "Progressive frames flagged interlaced")
    }}
}}
"""
        self._run_swift_probe("f1_t2_05_progressive", swift, timeout=25)


# ==============================================================================
# F2: P0-4 macOS 系统媒体中心集成 (Now Playing & 媒体键) (5 Tier 1 + 5 Tier 2)
# ==============================================================================


class TestF2NowPlaying(_BaseAVTestCase):
    @e2e_case(tier="1", feature="F2", case_id="F2-T1-01", description="FreeFuse.app links MediaPlayer.framework", scope="non-av")
    def test_f2_t1_01_app_links_mediaplayer_framework(self) -> None:
        libs = self._otool_libs(self._app_binary_for_inspection())
        self.assertIn(
            "MediaPlayer.framework",
            libs,
            msg="FreeFuse.app binary is not linked against MediaPlayer.framework",
        )

    @e2e_case(tier="1", feature="F2", case_id="F2-T1-02", description="FreeFuse.app imports MPNowPlayingInfoCenter & MPRemoteCommandCenter", scope="non-av")
    def test_f2_t1_02_app_references_now_playing_symbols(self) -> None:
        syms = self._nm_symbols(self._app_binary_for_inspection())
        self.assertIn(
            "MPNowPlayingInfoCenter",
            syms,
            msg="FreeFuse.app missing MPNowPlayingInfoCenter undefined ObjC symbol reference",
        )
        self.assertIn(
            "MPRemoteCommandCenter",
            syms,
            msg="FreeFuse.app missing MPRemoteCommandCenter undefined ObjC symbol reference",
        )

    @e2e_case(tier="1", feature="F2", case_id="F2-T1-03", description="Video window autoplay updates launch.log now-playing metadata", scope="av-gui")
    def test_f2_t1_03_video_window_publishes_now_playing(self) -> None:
        sample = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f2_t1_03_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    ev_ff = sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    self.assertIsNotNone(
                        ev_ff,
                        msg=f"App did not reach first-frame; events={sess.read_new_launch_log(parse=True)}",
                    )
                    ev_np = sess.wait_for_log_event("now-playing", timeout=4.0, pid_only=True)
                    self.assertIsNotNone(
                        ev_np,
                        msg=f"Missing `now-playing` registration event for video playback; events={sess.read_new_launch_log(parse=True)}",
                    )
                    detail = str(ev_np.get("detail") or "")
                    self.assertTrue(
                        "title=" in detail or "duration=" in detail,
                        msg=f"now-playing event missing title/duration metadata: {ev_np}",
                    )

    @e2e_case(tier="1", feature="F2", case_id="F2-T1-04", description="Music window playback publishes audio now-playing metadata", scope="av-gui")
    def test_f2_t1_04_music_window_publishes_now_playing(self) -> None:
        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f2_t1_04_") as ws:
                m4a = _build_m4a_tone(self.cfg, ws, title="E2E Symphonic Test")
                with launch_app_isolated(
                    ws,
                    offline=True,
                    use_open=True,
                    url_arg=str(m4a),
                    extra_env=dict(_BG_APP_ENV),
                    config=self.cfg,
                ) as sess:
                    ev_music = sess.wait_for_log_event("quick-music-window", timeout=10.0, pid_only=True)
                    self.assertIsNotNone(
                        ev_music,
                        msg=f"Music window did not launch for {m4a.name}; events={sess.read_new_launch_log(parse=True)}",
                    )
                    ev_np = sess.wait_for_log_event("now-playing", timeout=5.0, pid_only=True)
                    self.assertIsNotNone(
                        ev_np,
                        msg=f"MusicPlayerController did not publish `now-playing` event; events={sess.read_new_launch_log(parse=True)}",
                    )

    @e2e_case(tier="1", feature="F2", case_id="F2-T1-05", description="MPRemoteCommandCenter remote handlers wired and drive playback state", scope="av-gui")
    def test_f2_t1_05_remote_command_center_and_mediaremote(self) -> None:
        binary = self._app_binary_for_inspection()
        libs = self._otool_libs(binary)
        self.assertIn("MediaPlayer.framework", libs, msg="MediaPlayer.framework not linked")
        syms = self._nm_symbols(binary)
        self.assertIn("MPRemoteCommandCenter", syms, msg="MPRemoteCommandCenter symbol missing")
        strings_out = self._binary_strings(binary)
        for cmd_sel in ("playCommand", "pauseCommand", "togglePlayPauseCommand", "changePlaybackPositionCommand"):
            self.assertIn(cmd_sel, strings_out, msg=f"FreeFuse.app binary missing remote command selector {cmd_sel}")

        sample = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f2_t1_05_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    ev_np = sess.wait_for_log_event("now-playing", timeout=4.0, pid_only=True)
                    self.assertIsNotNone(
                        ev_np,
                        msg=f"No `now-playing` remote session active during playback; events={sess.read_new_launch_log(parse=True)}",
                    )
                    detail = str(ev_np.get("detail") or "")
                    self.assertIn("rate=", detail, msg=f"now-playing event missing live rate telemetry: {ev_np}")

                    # Dispatch real MediaRemote Pause (1) -> Play (0) commands to the live FreeFuse.app session
                    baseline_evs = sess.read_new_launch_log(parse=True, pid_only=True)
                    assert isinstance(baseline_evs, list)
                    idx_after_start = len(baseline_evs)

                    pause_sent = _send_mediaremote_command(_MR_PAUSE)
                    self.assertTrue(pause_sent, msg="MRMediaRemoteSendCommand(Pause=1) returned false")

                    pause_ev: dict[str, Any] | None = None
                    dl_pause = time.monotonic() + 4.0
                    while time.monotonic() < dl_pause:
                        evs = sess.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for ev in evs[idx_after_start:]:
                            name = str(ev.get("event") or "")
                            det = str(ev.get("detail") or "").lower()
                            if (name == "now-playing" and (re.search(r"\brate=0(?:\.0+)?\b", det) or "paused" in det)) or (
                                name in ("remote-command", "now-playing-command", "playback-state")
                                and ("pause" in det or "rate=0" in det)
                            ):
                                pause_ev = ev
                                break
                        if pause_ev is not None:
                            break
                        time.sleep(0.1)
                    self.assertIsNotNone(
                        pause_ev,
                        msg=f"FreeFuse.app did not respond to MediaRemote Pause(1) in launch.log; events={sess.read_new_launch_log(parse=True, pid_only=True)}",
                    )

                    after_pause_evs = sess.read_new_launch_log(parse=True, pid_only=True)
                    assert isinstance(after_pause_evs, list)
                    idx_after_pause = len(after_pause_evs)

                    play_sent = _send_mediaremote_command(_MR_PLAY)
                    self.assertTrue(play_sent, msg="MRMediaRemoteSendCommand(Play=0) returned false")

                    play_ev: dict[str, Any] | None = None
                    dl_play = time.monotonic() + 4.0
                    while time.monotonic() < dl_play:
                        evs = sess.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for ev in evs[idx_after_pause:]:
                            name = str(ev.get("event") or "")
                            det = str(ev.get("detail") or "").lower()
                            m_rate = re.search(r"\brate=([0-9]+(?:\.[0-9]+)?)\b", det)
                            if (name == "now-playing" and ((m_rate and float(m_rate.group(1)) > 0.1) or "playing" in det)) or (
                                name in ("remote-command", "now-playing-command", "playback-state")
                                and ("play" in det and "pause" not in det)
                            ):
                                play_ev = ev
                                break
                        if play_ev is not None:
                            break
                        time.sleep(0.1)
                    self.assertIsNotNone(
                        play_ev,
                        msg=f"FreeFuse.app did not respond to MediaRemote Play(0) in launch.log; events={sess.read_new_launch_log(parse=True, pid_only=True)}",
                    )

    @e2e_case(tier="2", feature="F2", case_id="F2-T2-01", description="Unicode / long title safety in Now Playing metadata", scope="av-gui")
    def test_f2_t2_01_unicode_long_title_now_playing(self) -> None:
        src = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f2_t2_01_") as ws:
                long_name = "[Lilith-Raws] 葬送的芙莉莲_超长标题测试_" + ("X" * 90) + "_1080p.mp4"
                uni_file = ws / long_name
                shutil.copy2(src, uni_file)
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(uni_file), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    ev_ff = sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    self.assertIsNotNone(ev_ff, msg="App failed to play Unicode long filename")
                    ev_np = sess.wait_for_log_event("now-playing", timeout=4.0, pid_only=True)
                    self.assertIsNotNone(
                        ev_np,
                        msg="Unicode long title failed to publish `now-playing` metadata",
                    )

    @e2e_case(tier="2", feature="F2", case_id="F2-T2-02", description="Remote seek-to-position boundary clamping [0, duration]", scope="av-gui")
    def test_f2_t2_02_seek_position_clamping_and_remote_handler(self) -> None:
        binary = self._app_binary_for_inspection()
        libs = self._otool_libs(binary)
        self.assertIn("MediaPlayer.framework", libs, msg="MediaPlayer.framework not linked in FreeFuse.app")
        syms = self._nm_symbols(binary)
        self.assertIn("MPRemoteCommandCenter", syms, msg="MPRemoteCommandCenter missing in FreeFuse.app")
        strings_out = self._binary_strings(binary)
        self.assertIn(
            "changePlaybackPositionCommand",
            strings_out,
            msg="FreeFuse.app missing MPRemoteCommandCenter.changePlaybackPositionCommand wiring",
        )

        sample = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        # 1) End-to-end FreeFuse.app remote seek via MediaRemote MRMediaRemoteSetElapsedTime
        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f2_t2_02_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    ev_ff = sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    self.assertIsNotNone(ev_ff, msg="App did not reach first-frame before remote seek")
                    ev_np = sess.wait_for_log_event("now-playing", timeout=4.0, pid_only=True)
                    self.assertIsNotNone(
                        ev_np,
                        msg=f"No active `now-playing` session for remote position seek; events={sess.read_new_launch_log(parse=True, pid_only=True)}",
                    )
                    pre_evs = sess.read_new_launch_log(parse=True, pid_only=True)
                    assert isinstance(pre_evs, list)
                    idx_before_seek = len(pre_evs)

                    _mediaremote_set_elapsed_time(5.0)
                    seek_ev: dict[str, Any] | None = None
                    dl_seek = time.monotonic() + 4.0
                    while time.monotonic() < dl_seek:
                        evs = sess.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for ev in evs[idx_before_seek:]:
                            name = str(ev.get("event") or "")
                            det = str(ev.get("detail") or "")
                            det_low = det.lower()
                            if name in ("remote-command", "now-playing-command", "now-playing-seek", "seek") and any(
                                k in det_low for k in ("position", "elapsed", "seek", "changeplaybackposition")
                            ):
                                seek_ev = ev
                                break
                            if name == "now-playing":
                                m_pos = re.search(r"\b(?:pos|position|elapsed)=([0-9]+(?:\.[0-9]+)?)\b", det_low)
                                if m_pos and 4.0 <= float(m_pos.group(1)) <= 7.5:
                                    seek_ev = ev
                                    break
                        if seek_ev is not None:
                            break
                        time.sleep(0.1)
                    self.assertIsNotNone(
                        seek_ev,
                        msg=f"FreeFuse.app did not log remote seek / elapsed-time update after MRMediaRemoteSetElapsedTime(5.0); events={sess.read_new_launch_log(parse=True, pid_only=True)}",
                    )

        # 2) Independent PlayerEngine seek boundary clamping [0, duration] verification
        swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {json.dumps(str(sample))})
        req.autoplay = false
        try engine.open(req)
        let deadline = Date().addingTimeInterval(8)
        while engine.state != .paused && Date() < deadline {{ usleep(10_000) }}
        let dur = engine.duration

        engine.seek(to: -5.0)
        usleep(100_000)
        let tNeg = engine.currentTime
        engine.seek(to: dur + 50.0)
        usleep(100_000)
        let tOver = engine.currentTime
        let st = engine.state
        engine.close()
        precondition(tNeg >= 0.0 && tNeg <= dur, "Negative seek not clamped: \\(tNeg)")
        precondition(tOver >= 0.0 && tOver <= dur + 0.5, "Overflow seek not clamped: \\(tOver) vs \\(dur)")
        if case .failed(let e) = st {{ fatalError("Seek clamping entered failed state: \\(e)") }}
        print("clamped_ok tNeg=\\(tNeg) tOver=\\(tOver)")
    }}
}}
"""
        self._run_swift_probe("f2_t2_02_seek_clamp", swift, timeout=25)

    @e2e_case(tier="2", feature="F2", case_id="F2-T2-03", description="Playback rate sync to MPNowPlayingInfoPropertyPlaybackRate", scope="av-gui")
    def test_f2_t2_03_playback_rate_sync_in_now_playing(self) -> None:
        binary = self._app_binary_for_inspection()
        libs = self._otool_libs(binary)
        self.assertIn("MediaPlayer.framework", libs, msg="MediaPlayer.framework not linked")
        syms = self._nm_symbols(binary)
        self.assertIn("MPNowPlayingInfoPropertyPlaybackRate", syms, msg="MPNowPlayingInfoPropertyPlaybackRate not referenced")
        self.assertIn("MPNowPlayingInfoCenter", syms, msg="MPNowPlayingInfoCenter not referenced")

        sample = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        with _backup_user_defaults(self.cfg) as (_, orig_ud):
            # 1) Normal 1.0x autoplay verifies live rate=1.0 in now-playing telemetry
            with self.cfg.temp_workspace("f2_t2_03_r1_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    ev_np = sess.wait_for_log_event("now-playing", timeout=4.0, pid_only=True)
                    self.assertIsNotNone(ev_np, msg="Missing now-playing event at 1.0x playback")
                    detail = str(ev_np.get("detail") or "")
                    m_rate = re.search(r"rate=([0-9.]+)", detail)
                    self.assertIsNotNone(m_rate, msg=f"now-playing missing rate= field: {ev_np}")
                    self.assertAlmostEqual(float(m_rate.group(1)), 1.0, places=2)

            # 2) Seed defaultSpeed=1.5 in isolated UserDefaults and verify rate=1.5 propagates to now-playing
            seeded = dict(orig_ud)
            base_prefs: dict[str, Any] = {}
            raw_blob = seeded.get("FreeFusePreferences.v2")
            if isinstance(raw_blob, bytes):
                try:
                    base_prefs = json.loads(raw_blob.decode("utf-8"))
                except Exception:
                    base_prefs = {}
            base_prefs["defaultSpeed"] = 1.5
            seeded["FreeFusePreferences.v2"] = json.dumps(base_prefs).encode("utf-8")
            _write_user_defaults_plist(self.cfg, seeded)

            with self.cfg.temp_workspace("f2_t2_03_r15_") as ws2:
                with launch_app_isolated(
                    ws2,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess2:
                    sess2.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    deadline = time.monotonic() + 5.0
                    rates_seen: list[float] = []
                    while time.monotonic() < deadline:
                        evs = sess2.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for ev in evs:
                            if ev.get("event") == "now-playing":
                                m = re.search(r"rate=([0-9.]+)", str(ev.get("detail") or ""))
                                if m:
                                    rates_seen.append(float(m.group(1)))
                        if any(abs(r - 1.5) < 0.05 for r in rates_seen):
                            break
                        time.sleep(0.1)
                    self.assertTrue(
                        any(abs(r - 1.5) < 0.05 for r in rates_seen),
                        msg=f"now-playing did not sync defaultSpeed=1.5 playback rate; observed rates={rates_seen}",
                    )

                    # 3) Pause via MediaRemote and verify rate=0.0 sync in live FreeFuse.app now-playing
                    pre_pause_evs = sess2.read_new_launch_log(parse=True, pid_only=True)
                    assert isinstance(pre_pause_evs, list)
                    idx_before_pause = len(pre_pause_evs)
                    self.assertTrue(
                        _send_mediaremote_command(_MR_PAUSE),
                        msg="MRMediaRemoteSendCommand(Pause=1) returned false during 1.5x session",
                    )
                    paused_rate_seen = False
                    dl_pause = time.monotonic() + 4.0
                    while time.monotonic() < dl_pause:
                        evs = sess2.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for ev in evs[idx_before_pause:]:
                            if ev.get("event") == "now-playing":
                                m = re.search(r"rate=([0-9.]+)", str(ev.get("detail") or ""))
                                if m and abs(float(m.group(1)) - 0.0) < 0.05:
                                    paused_rate_seen = True
                                    break
                        if paused_rate_seen:
                            break
                        time.sleep(0.1)
                    self.assertTrue(
                        paused_rate_seen,
                        msg=f"now-playing did not sync rate=0.0 after MediaRemote pause; events={sess2.read_new_launch_log(parse=True, pid_only=True)}",
                    )

    @e2e_case(tier="2", feature="F2", case_id="F2-T2-04", description="Now Playing teardown clears info on EOF / window close", scope="av-gui")
    def test_f2_t2_04_now_playing_cleared_on_teardown(self) -> None:
        binary = self._app_binary_for_inspection()
        libs = self._otool_libs(binary)
        self.assertIn("MediaPlayer.framework", libs, msg="MediaPlayer.framework not linked")
        syms = self._nm_symbols(binary)
        self.assertIn("MPNowPlayingInfoCenter", syms, msg="MPNowPlayingInfoCenter missing")

        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f2_t2_04_") as ws:
                short_mp4 = _build_short_mp4(self.cfg, ws, duration_s=2.0)
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(short_mp4), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    ev_ff = sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    self.assertIsNotNone(ev_ff, msg="Short clip did not reach first-frame")

                    # Wait for initial active now-playing registration
                    deadline_reg = time.monotonic() + 4.0
                    active_idx: int | None = None
                    while time.monotonic() < deadline_reg:
                        evs = sess.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for idx, ev in enumerate(evs):
                            if ev.get("event") == "now-playing" and "cleared" not in str(ev.get("detail") or "").lower():
                                active_idx = idx
                                break
                        if active_idx is not None:
                            break
                        time.sleep(0.05)
                    self.assertIsNotNone(
                        active_idx,
                        msg=f"Now Playing was never registered before teardown check; events={sess.read_new_launch_log(parse=True)}",
                    )

                    # Wait past the 2s EOF duration for natural EOF/teardown cleanup, then gracefully terminate
                    deadline_eof = time.monotonic() + 6.0
                    cleared_ev: dict[str, Any] | None = None
                    while time.monotonic() < deadline_eof:
                        evs = sess.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for ev in evs[active_idx + 1 :]:
                            name = str(ev.get("event") or "")
                            detail = str(ev.get("detail") or "").lower()
                            if name == "now-playing-cleared" or (
                                name == "now-playing"
                                and any(tok in detail for tok in ("cleared", "teardown", "inactive", "nil", "empty", "rate=0"))
                            ):
                                cleared_ev = ev
                                break
                        if cleared_ev is not None:
                            break
                        time.sleep(0.1)

                    if cleared_ev is None and sess.proc.poll() is None:
                        sess.proc.terminate()
                        try:
                            sess.proc.wait(timeout=3.0)
                        except subprocess.TimeoutExpired:
                            sess.proc.kill()
                            sess.proc.wait(timeout=2.0)
                        time.sleep(0.1)
                        evs = sess.read_new_launch_log(parse=True, pid_only=True)
                        assert isinstance(evs, list)
                        for ev in evs[active_idx + 1 :]:
                            name = str(ev.get("event") or "")
                            detail = str(ev.get("detail") or "").lower()
                            if name == "now-playing-cleared" or (
                                name == "now-playing"
                                and any(tok in detail for tok in ("cleared", "teardown", "inactive", "nil", "empty", "rate=0"))
                            ):
                                cleared_ev = ev
                                break

                    self.assertIsNotNone(
                        cleared_ev,
                        msg=f"Now Playing was NOT cleared after EOF / app teardown; events={sess.read_new_launch_log(parse=True)}",
                    )

    @e2e_case(tier="2", feature="F2", case_id="F2-T2-05", description="Corrupt/invalid media leaves no stale Now Playing session", scope="av-gui")
    def test_f2_t2_05_corrupt_media_no_ghost_now_playing(self) -> None:
        binary = self._app_binary_for_inspection()
        libs = self._otool_libs(binary)
        self.assertIn("MediaPlayer.framework", libs, msg="MediaPlayer.framework not linked in FreeFuse.app")
        bad = self.cfg.samples_dir / "Quality" / "robust" / "not_media.mkv"
        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f2_t2_05_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(bad), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    sess.wait_for_log_event("did-finish-launching", timeout=10.0, pid_only=True)
                    time.sleep(2.5)
                    events = sess.read_new_launch_log(parse=True, pid_only=True)
                    assert isinstance(events, list)
                    np_active = [e for e in events if e.get("event") == "now-playing" and "cleared" not in str(e.get("detail", ""))]
                    self.assertEqual(np_active, [], msg=f"Ghost now-playing left on invalid file: {np_active}")


# ==============================================================================
# F3: P0-5 视频端 CoreAudioHardwareControl + 独立设备 UID 路由 (5 Tier 1 + 5 Tier 2)
# ==============================================================================


class TestF3AudioDeviceRouting(_BaseAVTestCase):
    @e2e_case(tier="1", feature="F3", case_id="F3-T1-01", description="CoreAudioHardwareControl enumerates all output devices with UID", scope="av-gui")
    def test_f3_t1_01_enumerate_output_devices_with_uid(self) -> None:
        swift = """
import CoreAudio
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let ctrl = CoreAudioHardwareControl()
        let devices: [AudioOutputDeviceInfo] = ctrl.outputDevices()
        precondition(!devices.isEmpty, "Expected at least one system audio output device")
        for d in devices {
            precondition(!d.uid.isEmpty, "AudioOutputDeviceInfo.uid must be non-empty")
            precondition(!d.name.isEmpty, "AudioOutputDeviceInfo.name must be non-empty")
            print("dev=\\(d.uid)|\\(d.name)|rates=\\(d.supportedSampleRates.count)|lat=\\(d.latencySeconds)")
        }
    }
}
"""
        self._run_swift_probe("f3_t1_01_enumerate_devices", swift, timeout=25)

    @e2e_case(tier="1", feature="F3", case_id="F3-T1-02", description="AudioOutput.outputDeviceUID syncs AVSampleBufferAudioRenderer & diagnostics", scope="av-gui")
    def test_f3_t1_02_audio_output_device_uid_binding(self) -> None:
        swift = """
import AVFoundation
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let caps = AudioOutputCapabilities.current()
        guard let uid = caps.deviceUID, !uid.isEmpty else {
            fatalError("Default device UID unavailable")
        }
        let clock = MasterClock()
        let out = AudioOutput(clock: clock)
        out.outputDeviceUID = uid
        precondition(out.outputDeviceUID == uid, "AudioOutput.outputDeviceUID getter mismatch")
        precondition(out.renderer.audioOutputDeviceUniqueID == uid, "renderer.audioOutputDeviceUniqueID not synced")
        precondition(out.diagnostics.outputDeviceUID == uid, "AudioOutputDiagnostics.outputDeviceUID not synced")
        print("uid_synced=\\(uid)")
    }
}
"""
        self._run_swift_probe("f3_t1_02_audio_output_uid", swift, timeout=25)

    @e2e_case(tier="1", feature="F3", case_id="F3-T1-03", description="PlayerEngine UID routing Swift API + binary CodingKey + isolated UserDefaults retention", scope="av-gui")
    def test_f3_t1_03_video_player_uid_routing_and_persistence(self) -> None:
        # 1. Public Swift API read/write & routing verification (PlayerEngine + AudioOutput)
        sample = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        guard let uid = AudioOutputCapabilities.current().deviceUID, !uid.isEmpty else {{
            fatalError("Default device UID unavailable")
        }}
        let engine = PlayerEngine()
        engine.setAudioOutputDeviceUID(uid)
        var req = PlayerEngine.OpenRequest(url: {json.dumps(str(sample))})
        req.autoplay = false
        try engine.open(req)
        engine.setAudioOutputDeviceUID(uid)
        let diagUID = engine.audioOutput?.diagnostics.outputDeviceUID
        let propUID = engine.audioOutput?.outputDeviceUID
        engine.close()
        precondition(diagUID == uid && propUID == uid, "PlayerEngine failed to bind audioOutputDeviceUID")
        print("engine_uid=\\(diagUID ?? "nil")")
    }}
}}
"""
        self._run_swift_probe("f3_t1_03_engine_uid", swift, timeout=25)

        # 2. Binary CodingKey check (`strings` verifies compiled FreeFuse.app includes `audioOutputDeviceUID`)
        strings_out = self._binary_strings(self._app_binary_for_inspection())
        self.assertIn(
            "audioOutputDeviceUID",
            strings_out,
            msg="Compiled FreeFuse.app binary missing `audioOutputDeviceUID` preference CodingKey",
        )

        # 3. Seeded non-nil preference retention check (FREEFUSE_AUTOPLAY reads preferences on launch without rewriting UserDefaults; verifies no crash or destructive overwrite)
        with _backup_user_defaults(self.cfg) as (_, orig_ud):
            seeded = dict(orig_ud)
            base_prefs: dict[str, Any] = {}
            raw_blob = seeded.get("FreeFusePreferences.v2")
            if isinstance(raw_blob, bytes):
                try:
                    base_prefs = json.loads(raw_blob.decode("utf-8"))
                except Exception:
                    base_prefs = {}
            base_prefs["audioOutputDeviceUID"] = "e2e-test-uid"
            base_prefs["volume"] = 0.77
            seeded["FreeFusePreferences.v2"] = json.dumps(base_prefs).encode("utf-8")
            _write_user_defaults_plist(self.cfg, seeded)

            with self.cfg.temp_workspace("f3_t1_03_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    ev_ff = sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    self.assertIsNotNone(ev_ff, msg="App did not start playback with seeded audioOutputDeviceUID")
                    time.sleep(0.5)

            after_ud = _read_user_defaults_dict()
            after_blob = after_ud.get("FreeFusePreferences.v2")
            self.assertIsNotNone(after_blob, msg="FreeFusePreferences.v2 missing after isolated App run")
            after_json = json.loads(after_blob.decode("utf-8"))
            self.assertEqual(
                after_json.get("audioOutputDeviceUID"),
                "e2e-test-uid",
                msg=f"FreeFuse.app dropped or corrupted seeded non-nil audioOutputDeviceUID during startup: {after_json}",
            )

    @e2e_case(tier="1", feature="F3", case_id="F3-T1-04", description="5.1 PCM channel routing Goertzel verification (zero crosstalk/clipping)", scope="av-gui")
    def test_f3_t1_04_pcm_51_channel_routing_goertzel(self) -> None:
        sample = self.cfg.samples_dir / "Quality" / "audio" / "pcm_5.1_side.mkv"
        with self.cfg.temp_workspace("f3_t1_04_") as ws:
            wav = ws / "pcm_51.wav"
            res = play_headless(sample, duration=2.5, dump_pcm=wav, no_passthrough=True, mute=True, config=self.cfg)
            self.assertEqual(res.returncode, 0, msg=f"play failed: {res.stderr}")
            report = analyze_wav_goertzel(
                wav,
                expected_freqs={"L": 300, "R": 420, "C": 540, "LFE": 60, "Ls": 900, "Rs": 1020},
            )
            self.assertTrue(report["passed"], msg=f"5.1 PCM Goertzel check failed: {report}")
            self.assertEqual(report["channels"], 6)
            self.assertEqual(report["clipping_channels"], [])

    @e2e_case(tier="1", feature="F3", case_id="F3-T1-05", description="Mock CoreAudioHALBackend 96kHz sample rate match + exclusive Hog + restore", scope="av-gui")
    def test_f3_t1_05_mock_hal_match_sample_rate_and_hog_restore(self) -> None:
        swift = """
import CoreAudio
import Foundation
import FuseCore

final class MockHAL: CoreAudioHALBackend, @unchecked Sendable {
    var rate: Double = 44100
    var hog: pid_t = -1
    func defaultOutputDeviceID() -> AudioDeviceID? { 42 }
    func allDeviceIDs() -> [AudioDeviceID] { [42] }
    func deviceUID(for deviceID: AudioDeviceID) -> String? { deviceID == 42 ? "mock-usb-dac-42" : nil }
    func deviceName(for deviceID: AudioDeviceID) -> String? { "Mock USB DAC" }
    func outputChannelCount(for deviceID: AudioDeviceID) -> Int { deviceID == 42 ? 2 : 0 }
    func transportType(for deviceID: AudioDeviceID) -> String { "usb" }
    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool { deviceID == 42 }
    func outputLatencySeconds(for deviceID: AudioDeviceID) -> Double { 0 }
    func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? { rate }
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool { self.rate = rate; return true }
    func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] { [44100...96000, 192000...192000] }
    func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? { hog }
    func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool { true }
    func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool { hog = pid; return true }
    func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDefaultOutputDeviceListener(_ token: AnyObject) {}
    func addDeviceListListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceListListener(_ token: AnyObject) {}
    func addDeviceAliveListener(for deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceAliveListener(_ token: AnyObject, from deviceID: AudioDeviceID) {}
}

@main
struct ProbeMain {
    static func main() {
        let hal = MockHAL()
        let ctrl = CoreAudioHardwareControl(hal: hal)
        let st = ctrl.matchSampleRate(96000, exclusive: true)
        precondition(st.matched && st.hardwareRateHz == 96000, "Expected 96kHz match: \\(st)")
        precondition(st.exclusive && hal.hog == getpid(), "Expected exclusive hog owned by self: \\(st) hog=\\(hal.hog)")
        ctrl.restore()
        precondition(hal.rate == 44100, "Expected sample rate restored to 44100, got \\(hal.rate)")
        precondition(hal.hog == -1, "Expected hog released to -1, got \\(hal.hog)")
        print("hal_ok=true")
    }
}
"""
        self._run_swift_probe("f3_t1_05_mock_hal_hog", swift, timeout=25)

    @e2e_case(tier="2", feature="F3", case_id="F3-T2-01", description="Nonexistent/invalid audio output device UID handled safely without crash", scope="av-gui")
    def test_f3_t2_01_invalid_device_uid_boundary(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let ctrl = CoreAudioHardwareControl()
        let st = ctrl.matchSampleRate(48000, deviceUID: "invalid-nonexistent-uid-9999", exclusive: false)
        precondition(!st.matched, "Nonexistent UID must not report matched == true")
        precondition(!st.note.isEmpty, "Nonexistent UID must surface diagnostic note")
        print("invalid_uid_note=\\(st.note)")
    }
}
"""
        self._run_swift_probe("f3_t2_01_invalid_uid", swift, timeout=25)

    @e2e_case(tier="2", feature="F3", case_id="F3-T2-02", description="CoreAudioHardwareControl 2x/4x multiple matching & out-of-range rate", scope="av-gui")
    def test_f3_t2_02_sample_rate_2x_4x_and_unsupported_bounds(self) -> None:
        swift = """
import CoreAudio
import Foundation
import FuseCore

final class BoundedHAL: CoreAudioHALBackend, @unchecked Sendable {
    var rate: Double = 44100
    func defaultOutputDeviceID() -> AudioDeviceID? { 7 }
    func allDeviceIDs() -> [AudioDeviceID] { [7] }
    func deviceUID(for deviceID: AudioDeviceID) -> String? { deviceID == 7 ? "bounded-dac-7" : nil }
    func deviceName(for deviceID: AudioDeviceID) -> String? { "BoundedDAC" }
    func outputChannelCount(for deviceID: AudioDeviceID) -> Int { deviceID == 7 ? 2 : 0 }
    func transportType(for deviceID: AudioDeviceID) -> String { "usb" }
    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool { deviceID == 7 }
    func outputLatencySeconds(for deviceID: AudioDeviceID) -> Double { 0 }
    func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? { rate }
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool { self.rate = rate; return true }
    func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] { [44100...48000] }
    func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? { -1 }
    func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool { false }
    func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool { false }
    func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDefaultOutputDeviceListener(_ token: AnyObject) {}
    func addDeviceListListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceListListener(_ token: AnyObject) {}
    func addDeviceAliveListener(for deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceAliveListener(_ token: AnyObject, from deviceID: AudioDeviceID) {}
}

@main
struct ProbeMain {
    static func main() {
        let m2x = CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 44100, supportedRanges: [88200...88200])
        precondition(m2x == 88200, "Expected 2x match 88200, got \\(String(describing: m2x))")
        let m4x = CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 44100, supportedRanges: [176400...176400])
        precondition(m4x == 176400, "Expected 4x match 176400, got \\(String(describing: m4x))")
        let unsupported = CoreAudioHardwareControl.bestMatchingSampleRate(targetHz: 192000, supportedRanges: [44100...48000])
        precondition(unsupported == nil, "Expected nil for unsupported 192kHz")

        let ctrl = CoreAudioHardwareControl(hal: BoundedHAL())
        let st = ctrl.matchSampleRate(96000, exclusive: false)
        precondition(!st.matched, "Expected matched == false for out-of-range 96kHz")
        print("bounds_ok=true")
    }
}
"""
        self._run_swift_probe("f3_t2_02_rate_bounds", swift, timeout=25)

    @e2e_case(tier="2", feature="F3", case_id="F3-T2-03", description="Hog mode owned by foreign PID falls back to shared mode safely", scope="av-gui")
    def test_f3_t2_03_hog_owned_by_other_pid_fallback(self) -> None:
        swift = """
import CoreAudio
import Foundation
import FuseCore

final class BusyHogHAL: CoreAudioHALBackend, @unchecked Sendable {
    var rate: Double = 48000
    var hog: pid_t = 99999
    func defaultOutputDeviceID() -> AudioDeviceID? { 88 }
    func allDeviceIDs() -> [AudioDeviceID] { [88] }
    func deviceUID(for deviceID: AudioDeviceID) -> String? { deviceID == 88 ? "shared-dac-88" : nil }
    func deviceName(for deviceID: AudioDeviceID) -> String? { "SharedDAC" }
    func outputChannelCount(for deviceID: AudioDeviceID) -> Int { deviceID == 88 ? 2 : 0 }
    func transportType(for deviceID: AudioDeviceID) -> String { "usb" }
    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool { deviceID == 88 }
    func outputLatencySeconds(for deviceID: AudioDeviceID) -> Double { 0 }
    func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? { rate }
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool { self.rate = rate; return true }
    func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] { [44100...96000] }
    func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? { hog }
    func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool { true }
    func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool { hog = pid; return true }
    func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDefaultOutputDeviceListener(_ token: AnyObject) {}
    func addDeviceListListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceListListener(_ token: AnyObject) {}
    func addDeviceAliveListener(for deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceAliveListener(_ token: AnyObject, from deviceID: AudioDeviceID) {}
}

@main
struct ProbeMain {
    static func main() {
        let hal = BusyHogHAL()
        let ctrl = CoreAudioHardwareControl(hal: hal)
        let st = ctrl.matchSampleRate(48000, exclusive: true)
        precondition(!st.exclusive, "Must fall back to shared mode when hog is held by PID 99999")
        precondition(hal.hog == 99999, "Must not steal foreign hog lease")
        precondition(!st.note.isEmpty, "Note must explain hog unavailable")
        print("foreign_hog_ok=true")
    }
}
"""
        self._run_swift_probe("f3_t2_03_foreign_hog", swift, timeout=25)

    @e2e_case(tier="2", feature="F3", case_id="F3-T2-04", description="Default output device hot-switch restores prior device rate and hog", scope="av-gui")
    def test_f3_t2_04_device_hotswitch_restores_previous_device(self) -> None:
        swift = """
import CoreAudio
import Foundation
import FuseCore

final class SwitchHAL: CoreAudioHALBackend, @unchecked Sendable {
    var activeID: AudioDeviceID = 10
    var rates: [AudioDeviceID: Double] = [10: 44100, 20: 48000]
    var hogs: [AudioDeviceID: pid_t] = [10: -1, 20: -1]
    var listener: (@Sendable () -> Void)?
    func defaultOutputDeviceID() -> AudioDeviceID? { activeID }
    func allDeviceIDs() -> [AudioDeviceID] { [10, 20] }
    func deviceUID(for deviceID: AudioDeviceID) -> String? { (deviceID == 10 || deviceID == 20) ? "dev-\\(deviceID)" : nil }
    func deviceName(for deviceID: AudioDeviceID) -> String? { "Dev\\(deviceID)" }
    func outputChannelCount(for deviceID: AudioDeviceID) -> Int { (deviceID == 10 || deviceID == 20) ? 2 : 0 }
    func transportType(for deviceID: AudioDeviceID) -> String { "usb" }
    func isDeviceAlive(_ deviceID: AudioDeviceID) -> Bool { deviceID == 10 || deviceID == 20 }
    func outputLatencySeconds(for deviceID: AudioDeviceID) -> Double { 0 }
    func nominalSampleRate(for deviceID: AudioDeviceID) -> Double? { rates[deviceID] }
    func setNominalSampleRate(_ rate: Double, on deviceID: AudioDeviceID) -> Bool { rates[deviceID] = rate; return true }
    func supportedSampleRates(for deviceID: AudioDeviceID) -> [ClosedRange<Double>] { [44100...96000] }
    func hogOwnerPID(on deviceID: AudioDeviceID) -> pid_t? { hogs[deviceID] }
    func isHogModeSettable(on deviceID: AudioDeviceID) -> Bool { true }
    func setHogOwnerPID(_ pid: pid_t, on deviceID: AudioDeviceID) -> Bool { hogs[deviceID] = pid; return true }
    func addDefaultOutputDeviceListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? {
        listener = handler
        return NSObject()
    }
    func removeDefaultOutputDeviceListener(_ token: AnyObject) { listener = nil }
    func addDeviceListListener(_ handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceListListener(_ token: AnyObject) {}
    func addDeviceAliveListener(for deviceID: AudioDeviceID, handler: @escaping @Sendable () -> Void) -> AnyObject? { NSObject() }
    func removeDeviceAliveListener(_ token: AnyObject, from deviceID: AudioDeviceID) {}
}

@main
struct ProbeMain {
    static func main() {
        let hal = SwitchHAL()
        let ctrl = CoreAudioHardwareControl(hal: hal)
        var notified = false
        ctrl.onDefaultOutputDeviceChange = { notified = true }
        let st1 = ctrl.matchSampleRate(96000, exclusive: true)
        precondition(st1.matched && hal.rates[10] == 96000 && hal.hogs[10] == getpid())

        hal.activeID = 20
        hal.listener?()
        precondition(notified, "onDefaultOutputDeviceChange callback did not fire")
        precondition(hal.rates[10] == 44100, "Old device rate not restored after switch: \\(String(describing: hal.rates[10]))")
        precondition(hal.hogs[10] == -1, "Old device hog not released after switch: \\(String(describing: hal.hogs[10]))")
        print("hotswitch_ok=true")
    }
}
"""
        self._run_swift_probe("f3_t2_04_hotswitch", swift, timeout=25)

    @e2e_case(tier="2", feature="F3", case_id="F3-T2-05", description="Multitrack audio selection and stereo/multichannel Goertzel tone routing", scope="av-gui")
    def test_f3_t2_05_multitrack_audio_and_output_modes(self) -> None:
        sample = self.cfg.samples_dir / "Quality" / "audio" / "multitrack.mkv"
        multi_freqs = {
            "L": 300.0,
            "R": 420.0,
            "C": 540.0,
            "LFE": 60.0,
            "Rls": 660.0,
            "Rrs": 780.0,
            "Ls": 900.0,
            "Rs": 1020.0,
        }
        stereo_freqs = {"L": 300.0, "R": 420.0}

        with self.cfg.temp_workspace("f3_t2_05_") as ws:
            wav_multi = ws / "track2_multi.wav"
            r_multi = play_headless(
                sample,
                duration=2.0,
                dump_pcm=wav_multi,
                audio_output="multichannel",
                no_passthrough=True,
                extra_args=["--audio", "2"],
                config=self.cfg,
            )
            self.assertEqual(r_multi.returncode, 0, msg=r_multi.stderr)
            rep_multi = analyze_wav_goertzel(wav_multi, expected_freqs=multi_freqs)
            self.assertTrue(rep_multi["passed"], msg=f"8ch multitrack Goertzel check failed: {rep_multi}")
            self.assertEqual(rep_multi["channels"], 8, msg=f"Expected 8ch FLAC track #2, got {rep_multi}")
            self.assertEqual(rep_multi["clipping_channels"], [])
            for ch in multi_freqs:
                self.assertGreater(
                    rep_multi["channel_levels_db"][ch][ch],
                    -20.0,
                    msg=f"8ch channel {ch} attenuated/silent: {rep_multi['channel_levels_db']}",
                )

            wav_stereo = ws / "track0_stereo.wav"
            r_stereo = play_headless(
                sample,
                duration=2.0,
                dump_pcm=wav_stereo,
                audio_output="stereo",
                no_passthrough=True,
                extra_args=["--audio", "0"],
                config=self.cfg,
            )
            self.assertEqual(r_stereo.returncode, 0, msg=r_stereo.stderr)
            rep_stereo = analyze_wav_goertzel(wav_stereo, expected_freqs=stereo_freqs)
            self.assertTrue(rep_stereo["passed"], msg=f"2ch multitrack Goertzel check failed: {rep_stereo}")
            self.assertEqual(rep_stereo["channels"], 2, msg=f"Expected 2ch AAC track #0, got {rep_stereo}")
            self.assertEqual(rep_stereo["clipping_channels"], [])
            for ch in stereo_freqs:
                self.assertGreater(
                    rep_stereo["channel_levels_db"][ch][ch],
                    -20.0,
                    msg=f"2ch channel {ch} attenuated/silent: {rep_stereo['channel_levels_db']}",
                )


# ==============================================================================
# F4: P0-6 60fps HDR/DV 窗口冷启动及前段掉帧根治 (5 Tier 1 + 5 Tier 2)
# ==============================================================================


class TestF4ColdStart60fpsHDR(_BaseAVTestCase):
    @e2e_case(tier="1", feature="F4", case_id="F4-T1-01", description="prerollTargetFrames(forFPS:) scales properly for 24/60/120fps", scope="non-av")
    def test_f4_t1_01_preroll_target_frames_scaling(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let p24 = VideoDecoder.prerollTargetFrames(forFPS: 24.0)
        let p60 = VideoDecoder.prerollTargetFrames(forFPS: 60.0)
        let p120 = VideoDecoder.prerollTargetFrames(forFPS: 120.0)
        print("p24=\\(p24) p60=\\(p60) p120=\\(p120)")
        precondition(p24 >= 4 && p24 <= 8, "24fps preroll out of expected range: \\(p24)")
        precondition(p60 >= 12 && p60 <= 16, "60fps preroll regressed (<12): \\(p60)")
        precondition(p120 == 16, "120fps preroll expected 16, got \\(p120)")
    }
}
"""
        self._run_swift_probe("f4_t1_01_preroll", swift, timeout=25)

    def _run_offscreen_60fps_probe(self, sample: Path, probe_name: str) -> None:
        swift = f"""
import CoreGraphics
import Foundation
import FuseCore
import CFFmpeg

@main
struct ProbeMain {{
    static func main() throws {{
        MetalContext.shared.prewarm()
        let demuxer = try Demuxer(url: {json.dumps(str(sample))})
        let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        precondition(vIdx >= 0, "Missing video stream")
        let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true, preference: .nativeVT)
        let off = OffscreenRenderer()
        let display = DisplayCapabilities(headroom: 2.0, edrAllowed: true, gamut: .p3)

        let tStart = DispatchTime.now().uptimeNanoseconds
        dec.start()
        demuxer.start()

        var frames: [VideoFrame] = []
        var firstDecodeMs: Double = -1
        let deadline = Date().addingTimeInterval(10)
        decodeLoop: while Date() < deadline && frames.count < 150 {{
            guard let item = dec.output.get(timeout: 0.2) else {{ continue }}
            switch item {{
            case .frame(let f):
                if firstDecodeMs < 0 {{
                    firstDecodeMs = Double(DispatchTime.now().uptimeNanoseconds - tStart) / 1_000_000.0
                }}
                frames.append(f)
            case .eof:
                break decodeLoop
            }}
        }}
        let decodeElapsedS = Double(DispatchTime.now().uptimeNanoseconds - tStart) / 1_000_000_000.0
        let st = dec.stats
        dec.stop()
        demuxer.stop()

        precondition(st.hardware, "60fps HDR/DV fell back off hardware VideoToolbox: \\(st.decoderName)")
        precondition(st.droppedFrames == 0, "Decoder dropped \\(st.droppedFrames) frames during 60fps burst")
        precondition(frames.count >= 120, "Decoded too few frames: \\(frames.count)")
        precondition(firstDecodeMs >= 0 && firstDecodeMs < 1200.0, "First frame decode latency >= 1200ms: \\(firstDecodeMs)")
        let decodeFPS = Double(frames.count) / max(decodeElapsedS, 1e-6)
        precondition(decodeFPS >= 100.0, "60fps decode throughput too low: \\(decodeFPS) fps")

        let renderStart = DispatchTime.now().uptimeNanoseconds
        let firstImg = try off.render(frames[0], display: display)
        let firstRenderMs = Double(DispatchTime.now().uptimeNanoseconds - renderStart) / 1_000_000.0
        precondition(firstImg.bitsPerComponent == 16, "Expected 16-bit float HDR render target")
        precondition((firstImg.colorSpace?.name as String?) == (CGColorSpace.extendedLinearDisplayP3 as String),
                     "Unexpected offscreen color space: \\(String(describing: firstImg.colorSpace?.name))")

        let batchCount = min(30, frames.count)
        let batchStart = DispatchTime.now().uptimeNanoseconds
        for i in 0..<batchCount {{
            _ = try off.render(frames[i], display: display)
        }}
        let batchMs = Double(DispatchTime.now().uptimeNanoseconds - batchStart) / 1_000_000.0
        let avgFrameMs = batchMs / Double(batchCount)
        precondition(avgFrameMs < 16.67, "Offscreen Metal render exceeded 60fps budget: \\(avgFrameMs) ms/frame")
        print(String(format: "offscreen_ok frames=%d firstDecode=%.1fms decodeFPS=%.1f firstRender=%.1fms avgRender=%.2fms",
                     frames.count, firstDecodeMs, decodeFPS, firstRenderMs, avgFrameMs))
    }}
}}
"""
        self._run_swift_probe(probe_name, swift, timeout=35)

    @e2e_case(tier="1", feature="F4", case_id="F4-T1-02", description="60fps DV P5 offscreen VT decode & Metal OffscreenRenderer throughput", scope="av-gui")
    def test_f4_t1_02_dv_p5_60fps_offscreen_throughput(self) -> None:
        self._run_offscreen_60fps_probe(self.cfg.dv_p5_sample, "f4_t1_02_dv_p5_offscreen")

    @e2e_case(tier="1", feature="F4", case_id="F4-T1-03", description="60fps DV P8.1 offscreen VT decode & Metal OffscreenRenderer throughput", scope="av-gui")
    def test_f4_t1_03_dv_p81_60fps_offscreen_throughput(self) -> None:
        self._run_offscreen_60fps_probe(self.cfg.dv_p8_sample, "f4_t1_03_dv_p81_offscreen")

    @e2e_case(tier="1", feature="F4", case_id="F4-T1-04", description="60fps HDR10 PQ offscreen linear P3 EDR readback & luminance truth", scope="av-gui")
    def test_f4_t1_04_hdr10_60fps_pq_offscreen_linear_truth(self) -> None:
        sample = self.factory.hdr10_60fps_pq()
        with self.cfg.temp_workspace("f4_t1_04_") as ws:
            png = ws / "hdr10_60fps.png"
            f32 = ws / "hdr10_60fps.f32"
            res = extract_frame(
                sample,
                at=1.0,
                out_png=png,
                headroom=2.0,
                dump_linear=f32,
                config=self.cfg,
            )
            self.assertEqual(res.returncode, 0, msg=f"frame --dump-linear failed: stdout={res.stdout} stderr={res.stderr}")
            self.assertIn("decoder=native VideoToolbox", res.stdout, msg=res.stdout)
            self.assertIn("hw=true", res.stdout, msg=res.stdout)
            self.assertIn("space=kCGColorSpaceExtendedLinearDisplayP3", res.stdout, msg=res.stdout)
            self.assertIn("edr=true", res.stdout, msg=res.stdout)
            self._verify_linear_f32_edr(f32, 1280, 720, min_peak=1.05, max_peak=2.5, max_black_luma=0.08)

    @e2e_case(tier="1", feature="F4", case_id="F4-T1-05", description="FreeFuse.app background non-activating cold start to first-frame on 60fps HDR10 PQ", scope="av-gui")
    def test_f4_t1_05_app_cold_start_first_frame_latency(self) -> None:
        sample = self.factory.hdr10_60fps_pq()
        with _backup_user_defaults(self.cfg):
            with self.cfg.temp_workspace("f4_t1_05_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    use_open=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    ev_ff = sess.wait_for_log_event("first-frame", timeout=12.0, pid_only=True)
                    bg_summary = sess.background_telemetry_summary(pid_only=True)
                    events = sess.read_new_launch_log(parse=True, pid_only=True)
                    assert isinstance(events, list)
                    self.assertIsNotNone(
                        ev_ff,
                        msg=(
                            f"FreeFuse.app did not emit first-frame in background non-activating mode "
                            f"(WindowServer occlusion={bg_summary['hidden_or_occluded_observed']}, "
                            f"occlusion_events={bg_summary['occlusion_events']}); events={events}"
                        ),
                    )
                    metrics = compute_cold_start_metrics(events)
                    self.assertIsNotNone(metrics["did_finish_launching_ms"], msg=f"Missing did-finish-launching: {metrics}")
                    self.assertIsNotNone(metrics["first_frame_ms"], msg=f"Missing first-frame: {metrics}")
                    delta = metrics["launch_to_first_frame_ms"]
                    self.assertIsNotNone(delta)
                    self.assertLess(
                        delta,
                        4000,
                        msg=f"Cold start launch_to_first_frame_ms >= 4000ms (bg={bg_summary}): {metrics}",
                    )

    @e2e_case(tier="2", feature="F4", case_id="F4-T2-01", description="prerollTargetFrames(forFPS:) extreme boundary inputs", scope="non-av")
    def test_f4_t2_01_preroll_boundary_inputs(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let cases: [Double] = [0.0, -60.0, .nan, .infinity, 120.0, 240.0]
        for fps in cases {
            let v = VideoDecoder.prerollTargetFrames(forFPS: fps)
            precondition(v >= 4 && v <= 16, "preroll out of [4, 16] for fps=\\(fps): \\(v)")
        }
        print("preroll_bounds_ok=true")
    }
}
"""
        self._run_swift_probe("f4_t2_01_preroll_bounds", swift, timeout=25)

    @e2e_case(tier="2", feature="F4", case_id="F4-T2-02", description="60fps DV P5 offscreen Metal post-processing stress & d6d700f1 color/HDR parity guard", scope="av-gui")
    def test_f4_t2_02_dv_p5_postprocess_metal_stress(self) -> None:
        # 1. Offscreen VideoDecoder + VideoRenderer + ShaderPipeline (Anime4K + Deband + CAS) on 60fps DV P5
        swift = f"""
import CFFmpeg
import Foundation
import FuseCore
import Metal

@main
struct ProbeMain {{
    static func main() throws {{
        let ctx = MetalContext.shared
        ctx.prewarm()
        let demuxer = try Demuxer(url: {json.dumps(str(self.cfg.dv_p5_sample))})
        let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        precondition(vIdx >= 0, "Missing DV P5 video stream")
        let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true, preference: .nativeVT)
        dec.start(); demuxer.start()

        var frames: [VideoFrame] = []
        let dl = Date().addingTimeInterval(10)
        while Date() < dl && frames.count < 30 {{
            if let item = dec.output.get(timeout: 0.2), case .frame(let f) = item {{
                frames.append(f)
            }}
        }}
        let st = dec.stats
        dec.stop(); demuxer.stop()
        precondition(st.hardware && frames.count >= 24, "Need >= 24 HW frames, got \\(frames.count) hw=\\(st.hardware)")

        let renderer = VideoRenderer()
        let pipeline = ShaderPipeline()
        let post = PostProcessSettings(animeMode: .fast, deband: true, debandStrength: 0.5, sharpenCAS: true, casStrength: 0.4)
        let display = DisplayCapabilities(headroom: 2.0, edrAllowed: true, gamut: .p3)
        let cfg = renderer.outputConfig(for: frames[0].color, display: display)
        let ds = renderer.effectiveDisplaySize(for: frames[0])
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: cfg.pixelFormat, width: Int(ds.width), height: Int(ds.height), mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .private
        let baseTex = ctx.device.makeTexture(descriptor: td)!

        let t0 = DispatchTime.now().uptimeNanoseconds
        for f in frames {{
            let cb = ctx.queue.makeCommandBuffer()!
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = baseTex
            rp.colorAttachments[0].loadAction = .dontCare
            rp.colorAttachments[0].storeAction = .store
            let enc = cb.makeRenderCommandEncoder(descriptor: rp)!
            let keep = try renderer.encode(f, encoder: enc, target: cfg, display: display, rect: SIMD4(-1, -1, 1, 1))
            enc.endEncoding()
            let working = PostWorkingSpace.from(outputConfig: cfg, displayHeadroom: display.headroom)
            let outTex = pipeline.process(sourceTexture: baseTex, targetFormat: cfg.pixelFormat, settings: post, workingSpace: working, commandBuffer: cb)
            precondition(outTex.width == baseTex.width && outTex.height == baseTex.height, "PostProcess output dimensions changed")
            cb.commit()
            cb.waitUntilCompleted()
            _ = keep
        }}
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
        let avgMs = elapsedMs / Double(frames.count)
        precondition(avgMs < 18.0, "Offscreen Metal post-process too slow: \\(avgMs) ms/frame")
        print(String(format: "postprocess_offscreen_ok frames=%d avg=%.2fms", frames.count, avgMs))
    }}
}}
"""
        self._run_swift_probe("f4_t2_02_dv_p5_postprocess", swift, timeout=35)

        # 2. d6d700f1 parity regression guard: --display-709 sRGB mid-gray 117->117 (not 109) & pq_colors_m1000 EDR linear output
        sdr_sample = self.cfg.samples_dir / "Quality" / "video" / "h264_709_limited.mkv"
        hdr_sample = self.cfg.samples_dir / "Quality" / "hdr" / "pq_colors_m1000.mkv"
        with self.cfg.temp_workspace("f4_t2_02_parity_") as ws:
            sdr_png = ws / "sdr_709.png"
            r_sdr = extract_frame(sdr_sample, at=0.5, out_png=sdr_png, display_709=True, config=self.cfg)
            self.assertEqual(r_sdr.returncode, 0, msg=r_sdr.stderr)
            w, h, rgb = decode_png(sdr_png).to_rgb8()
            # Row 1 (middle third), Col 5 (rightmost sixth) is "中灰" (0.46 -> 117)
            x0, x1 = (w * 5) // 6 + w // 24, w - w // 24
            y0, y1 = h // 3 + h // 12, (h * 2) // 3 - h // 12
            sr = sg = sb = cnt = 0
            for y in range(y0, y1, 2):
                for x in range(x0, x1, 2):
                    idx = (y * w + x) * 3
                    sr += rgb[idx]
                    sg += rgb[idx + 1]
                    sb += rgb[idx + 2]
                    cnt += 1
            mr, mg, mb = sr / cnt, sg / cnt, sb / cnt
            self.assertGreaterEqual(mr, 113.0, msg=f"SDR 709 --display-709 mid-gray crushed toward 2.4 gamma (109): rgb=({mr:.1f},{mg:.1f},{mb:.1f})")
            self.assertLessEqual(mr, 121.0, msg=f"SDR 709 --display-709 mid-gray washed out: rgb=({mr:.1f},{mg:.1f},{mb:.1f})")
            self.assertLessEqual(max(mr, mg, mb) - min(mr, mg, mb), 4.0, msg=f"Mid-gray chroma shift: ({mr:.1f},{mg:.1f},{mb:.1f})")

            hdr_png = ws / "pq_colors.png"
            hdr_f32 = ws / "pq_colors.f32"
            r_hdr = extract_frame(hdr_sample, at=1.0, out_png=hdr_png, headroom=2.0, dump_linear=hdr_f32, config=self.cfg)
            self.assertEqual(r_hdr.returncode, 0, msg=r_hdr.stderr)
            self.assertIn("space=kCGColorSpaceExtendedLinearDisplayP3", r_hdr.stdout, msg=r_hdr.stdout)
            self.assertIn("edr=true", r_hdr.stdout, msg=r_hdr.stdout)
            self._verify_linear_f32_edr(hdr_f32, 1920, 256, min_peak=1.2, max_peak=2.5, max_black_luma=0.05)

    @e2e_case(tier="2", feature="F4", case_id="F4-T2-03", description="3 consecutive unfocused cold starts preserve EDR & ExtendedLinearDisplayP3 (no graying)", scope="av-gui")
    def test_f4_t2_03_consecutive_cold_starts_hdr10(self) -> None:
        sample = self.factory.hdr10_60fps_pq()
        swift = f"""
import AppKit
import CoreGraphics
import Foundation
import FuseCore
import QuartzCore

@main
struct ProbeMain {{
    @MainActor
    static func main() throws {{
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "E2E"
        )
        defer {{ ProcessInfo.processInfo.endActivity(activity) }}

        for runIdx in 0..<3 {{
            let win = NSWindow(
                contentRect: NSRect(x: 120, y: 120, width: 640, height: 360),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            win.title = "E2E Background Anti-Graying #\\(runIdx + 1)"
            let view = MetalVideoView(frame: win.contentView!.bounds)
            view.autoresizingMask = [.width, .height]
            view.allowsSystemVideoLayer = false
            win.contentView!.addSubview(view)

            let engine = PlayerEngine()
            view.engine = engine

            win.orderBack(nil)
            precondition(!app.isActive, "Background probe unexpectedly became active")
            precondition(!win.isKeyWindow, "Background window unexpectedly became key window")

            var req = PlayerEngine.OpenRequest(url: {json.dumps(str(sample))})
            req.autoplay = true
            try engine.open(req)
            engine.setVolume(0)

            // Explicitly exercise resignKey / resignActive paths while running in background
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

            print(
                "run=\\(runIdx + 1) active=\\(app.isActive) key=\\(win.isKeyWindow) visible=\\(isVisible) "
                + "throttled_by_windowserver=\\(!isVisible) "
                + "headroom=\\(diag.currentHeadroom) pot=\\(diag.potentialHeadroom) "
                + "callbacks=\\(diag.callbackCount) presented=\\(stats.presentedFrames) dropped=\\(stats.droppedFrames) "
                + "wantsEDR=\\(wantsEDR) edrReq=\\(String(describing: diag.metalSurfaceRequestsEDR)) "
                + "cs=\\(String(describing: layerCS)) diagCS=\\(String(describing: diag.metalSurfaceColorSpace))"
            )

            precondition(!app.isActive && !win.isKeyWindow, "App or window stole focus during background run \\(runIdx + 1)")
            precondition(stats.presentedFrames > 0, "Zero presented frames in run \\(runIdx + 1) (callbacks=\\(diag.callbackCount), visible=\\(isVisible))")
            if isVisible {{
                precondition(stats.droppedFrames <= 5, "Too many dropped frames in visible run \\(runIdx + 1): \\(stats.droppedFrames)")
            }} else {{
                print("run=\\(runIdx + 1) throttled_by_windowserver=true occlusion=0x\\(String(win.occlusionState.rawValue, radix: 16)) dropped=\\(stats.droppedFrames)")
            }}
            precondition(wantsEDR, "MetalVideoView disabled wantsExtendedDynamicRangeContent when unfocused!")
            precondition(diag.metalSurfaceRequestsEDR == true, "Diagnostics metalSurfaceRequestsEDR != true when unfocused")
            precondition(layerCS == expectedCS, "Expected \\(expectedCS) when unfocused, got \\(String(describing: layerCS))")
            precondition(diag.metalSurfaceColorSpace == expectedCS, "Diagnostics colorSpace mismatch: \\(String(describing: diag.metalSurfaceColorSpace))")
            precondition(view.subviews.isEmpty && !sublayerDimming, "Unexpected overlay/dimming layer added to MetalVideoView")

            engine.close()
            win.orderOut(nil)
            win.close()
        }}
        print("anti_graying_3runs_ok=true")
    }}
}}
"""
        self._run_swift_probe("f4_t2_03_unfocused_anti_graying", swift, timeout=35)

    @e2e_case(tier="2", feature="F4", case_id="F4-T2-04", description="60fps DV P5 external SRT subtitle offscreen composition & Metal route", scope="av-gui")
    def test_f4_t2_04_dv_p5_subtitle_composition_metal(self) -> None:
        with self.cfg.temp_workspace("f4_t2_04_") as ws:
            srt = ws / "test.srt"
            srt.write_text("1\n00:00:00,200 --> 00:00:03,800\n60fps DV P5 Subtitle Test\n", encoding="utf-8")
            base_png = ws / "dv_p5_base.png"
            sub_png = ws / "dv_p5_sub.png"

            # 1. Offscreen baseline (without --sub) vs subtitled frame render + differential bottom-region pixel verification
            res_base = extract_frame(
                self.cfg.dv_p5_sample,
                at=1.5,
                out_png=base_png,
                display_709=True,
                config=self.cfg,
            )
            self.assertEqual(res_base.returncode, 0, msg=f"baseline frame failed: {res_base.stdout}\n{res_base.stderr}")

            res_frame = extract_frame(
                self.cfg.dv_p5_sample,
                at=1.5,
                out_png=sub_png,
                sub=srt,
                display_709=True,
                config=self.cfg,
            )
            self.assertEqual(res_frame.returncode, 0, msg=f"frame --sub failed: {res_frame.stdout}\n{res_frame.stderr}")

            base_bands = find_subtitle_bands(base_png, region_y_frac=(0.45, 1.0))
            sub_bands = find_subtitle_bands(sub_png, region_y_frac=(0.45, 1.0))
            self.assertGreaterEqual(sub_bands["band_count"], 1, msg=f"No subtitle band rendered onto DV P5 frame: {sub_bands}")

            bw, bh, brgb = decode_png(base_png).to_rgb8()
            sw, sh, srgb = decode_png(sub_png).to_rgb8()
            self.assertEqual((sw, sh), (bw, bh), msg=f"Subtitle frame dimensions changed: {(sw, sh)} vs {(bw, bh)}")
            y_start = max(0, int(round(sh * 0.45)))
            start_off = y_start * sw * 3
            base_bright_pixels = sum(
                1 for i in range(start_off, len(brgb), 3) if max(brgb[i], brgb[i + 1], brgb[i + 2]) >= 180
            )
            sub_bright_pixels = sum(
                1 for i in range(start_off, len(srgb), 3) if max(srgb[i], srgb[i + 1], srgb[i + 2]) >= 180
            )
            bright_delta = sub_bright_pixels - base_bright_pixels
            base_band_px = sum(int(b["pixel_count"]) for b in base_bands["bands"])
            sub_band_px = sum(int(b["pixel_count"]) for b in sub_bands["bands"])
            self.assertTrue(
                bright_delta >= 120 or sub_bands["band_count"] > base_bands["band_count"] or (sub_band_px - base_band_px) >= 120,
                msg=(
                    f"Subtitle overlay did not produce measurable bright pixel/band delta over baseline "
                    f"(base_bright={base_bright_pixels}, sub_bright={sub_bright_pixels}, delta={bright_delta}, "
                    f"base_bands={base_bands}, sub_bands={sub_bands})"
                ),
            )

            # 2. Headless PlayerEngine route & throughput verification with external SRT + host_hdr capabilities
            swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let engine = PlayerEngine()
        var req = PlayerEngine.OpenRequest(url: {json.dumps(str(self.cfg.dv_p5_sample))})
        req.autoplay = true
        req.subtitle = .external({json.dumps(str(srt))})
        req.videoOutput = VideoOutputCapabilities(systemLayerAvailable: true, supportsHDR: true, supportsDolbyVision: true)
        try engine.open(req)
        engine.setVolume(0)

        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline && engine.state != .ended {{
            let now = engine.clock.time
            _ = engine.presenter.frame(for: now)
            engine.tick()
            usleep(16_667)
        }}
        let st = engine.stats
        engine.close()
        print("render=\\(st.renderPath) route=\\(st.videoRouteReason) presented=\\(st.presentedFrames) dropped=\\(st.droppedFrames)")
        precondition(st.renderPath == "Metal", "Expected Metal route with subtitle overlay, got \\(st.renderPath)")
        precondition(st.videoRouteReason == "custom-composition-required", "Expected custom-composition-required, got \\(st.videoRouteReason)")
        precondition(st.presentedFrames >= 40, "Too few presented frames: \\(st.presentedFrames)")
    }}
}}
"""
            self._run_swift_probe("f4_t2_04_dv_p5_sub_route", swift, timeout=30)

    @e2e_case(tier="2", feature="F4", case_id="F4-T2-05", description="60fps MOV seek-test frame accuracy < 1 frame", scope="av-gui")
    def test_f4_t2_05_60fps_seek_accuracy(self) -> None:
        sample = self.cfg.samples_dir / "Quality" / "timing" / "seek_h264_mov_60.mov"
        res = seek_test(sample, config=self.cfg)
        self.assertEqual(res.returncode, 0, msg=f"seek-test failed: {res.stdout}\n{res.stderr}")
        self.assertIn("PASS", res.stdout, msg=res.stdout)


# ==============================================================================
# F8: P1-8 外接屏刷新率匹配 + 无线音频硬件延迟自动补偿 (5 Tier 1 + 5 Tier 2)
# ==============================================================================


class TestF8RefreshRateAndWirelessLatency(_BaseAVTestCase):
    @e2e_case(tier="1", feature="F8", case_id="F8-T1-01", description="Display refresh rate matching public API selects 24/48/120Hz for 24p", scope="non-av")
    def test_f8_t1_01_display_refresh_rate_matcher_api(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let selected = DisplayRefreshRateMatcher.matchingRefreshRate(
            forContentFPS: 24.0,
            availableRefreshRates: [24.0, 48.0, 50.0, 60.0, 120.0]
        )
        precondition(selected == 24.0 || selected == 48.0 || selected == 120.0, "Expected 24p match: \\(String(describing: selected))")
        print("matched_hz=\\(selected!)")
    }
}
"""
        self._run_swift_probe("f8_t1_01_refresh_matcher", swift, timeout=25)

    @e2e_case(tier="1", feature="F8", case_id="F8-T1-02", description="MetalVideoView preferredFrameRateRange tracks content FPS and restores", scope="av-gui")
    def test_f8_t1_02_metal_video_view_frame_rate_matching(self) -> None:
        swift = """
import AppKit
import Foundation
import FuseCore

@main
struct ProbeMain {
    @MainActor
    static func main() {
        let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        view.matchFrameRate = true
        view.updateTargetFrameRate(24.0)
        let matched = view.activeMatchedRefreshRate
        precondition(matched != nil && abs(matched! - 24.0) < 0.2, "Expected activeMatchedRefreshRate ~24Hz")
        view.restoreDisplayRefreshRate()
        precondition(view.activeMatchedRefreshRate == nil, "Expected refresh rate restored to nil")
        print("view_match_ok=true")
    }
}
"""
        self._run_swift_probe("f8_t1_02_view_fps", swift, timeout=25)

    @e2e_case(tier="1", feature="F8", case_id="F8-T1-03", description="F8 binary CodingKeys, seeded UserDefaults retention, and Swift API toggle round-trip", scope="av-gui")
    def test_f8_t1_03_preferences_persistence_keys(self) -> None:
        # 1. Binary CodingKey check (`strings` confirms compiled FreeFuse.app contains refresh/wireless preference keys)
        strings_out = self._binary_strings(self._app_binary_for_inspection())
        refresh_keys = ("matchFrameRate", "refreshRateMatching", "matchDisplayFrameRate")
        wireless_keys = ("wirelessAudioLatencyCompensation", "autoWirelessAudioDelay", "wirelessLatencyCompensation")

        matched_refresh = next((k for k in refresh_keys if k in strings_out), None)
        matched_wireless = next((k for k in wireless_keys if k in strings_out), None)
        self.assertIsNotNone(
            matched_refresh,
            msg=f"FreeFuse.app binary missing refresh-rate matching preference CodingKey ({refresh_keys})",
        )
        self.assertIsNotNone(
            matched_wireless,
            msg=f"FreeFuse.app binary missing wireless audio latency compensation preference CodingKey ({wireless_keys})",
        )

        # 2. Seeded non-default preference retention check (FREEFUSE_AUTOPLAY reads UserDefaults on launch without rewriting them; verifies no crash or destructive overwrite)
        sample = self.cfg.samples_dir / "Engine" / "avsync.mp4"
        with _backup_user_defaults(self.cfg) as (_, orig_ud):
            seeded = dict(orig_ud)
            base_prefs: dict[str, Any] = {}
            raw_blob = seeded.get("FreeFusePreferences.v2")
            if isinstance(raw_blob, bytes):
                try:
                    base_prefs = json.loads(raw_blob.decode("utf-8"))
                except Exception:
                    base_prefs = {}
            assert matched_refresh is not None and matched_wireless is not None
            base_prefs[matched_refresh] = True
            base_prefs[matched_wireless] = True
            seeded["FreeFusePreferences.v2"] = json.dumps(base_prefs).encode("utf-8")
            _write_user_defaults_plist(self.cfg, seeded)

            with self.cfg.temp_workspace("f8_t1_03_") as ws:
                with launch_app_isolated(
                    ws,
                    offline=True,
                    extra_env={"FREEFUSE_AUTOPLAY": str(sample), **_BG_APP_ENV},
                    config=self.cfg,
                ) as sess:
                    ev_boot = sess.wait_for_log_event("did-finish-launching", timeout=10.0, pid_only=True)
                    self.assertIsNotNone(ev_boot, msg="App failed to launch with seeded F8 preference keys")
                    time.sleep(0.5)

            after_ud = _read_user_defaults_dict()
            after_blob = after_ud.get("FreeFusePreferences.v2")
            self.assertIsNotNone(after_blob, msg="FreeFusePreferences.v2 missing after isolated App run")
            after_json = json.loads(after_blob.decode("utf-8"))
            self.assertTrue(after_json.get(matched_refresh), msg=f"Seeded {matched_refresh} dropped or overwritten on launch: {after_json}")
            self.assertTrue(after_json.get(matched_wireless), msg=f"Seeded {matched_wireless} dropped or overwritten on launch: {after_json}")

        # 3. Public Swift API read/write toggle round-trip on MetalVideoView & AudioOutput
        swift = """
import AppKit
import Foundation
import FuseCore

@main
struct ProbeMain {
    @MainActor
    static func main() {
        let view = MetalVideoView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        view.matchFrameRate = true
        precondition(view.matchFrameRate == true, "MetalVideoView.matchFrameRate failed to retain true")
        view.matchFrameRate = false
        precondition(view.matchFrameRate == false, "MetalVideoView.matchFrameRate failed to retain false")

        let out = AudioOutput(clock: MasterClock())
        out.autoWirelessLatencyCompensation = true
        precondition(out.autoWirelessLatencyCompensation == true, "AudioOutput.autoWirelessLatencyCompensation failed to retain true")
        out.autoWirelessLatencyCompensation = false
        precondition(out.autoWirelessLatencyCompensation == false, "AudioOutput.autoWirelessLatencyCompensation failed to retain false")
        print("f8_api_roundtrip_ok=true")
    }
}
"""
        self._run_swift_probe("f8_t1_03_api_roundtrip", swift, timeout=25)

    @e2e_case(tier="1", feature="F8", case_id="F8-T1-04", description="AudioOutputCapabilities & CoreAudioHardwareControl expose device latencySeconds", scope="av-gui")
    def test_f8_t1_04_wireless_audio_hardware_latency_query(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let caps = AudioOutputCapabilities.current()
        let lat: Double = caps.latencySeconds
        precondition(lat.isFinite && lat >= 0.0, "Invalid latencySeconds: \\(lat)")
        let btCaps = AudioOutputCapabilities(
            deviceUID: "mock-bt",
            deviceName: "AirPods",
            deviceChannels: 2,
            sampleRate: 48000,
            transport: "bluetooth",
            systemDecoders: [],
            latencySeconds: 0.180
        )
        precondition(abs(btCaps.latencySeconds - 0.180) < 1e-6, "latencySeconds not stored")
        print("latency=\\(lat)")
    }
}
"""
        self._run_swift_probe("f8_t1_04_latency_query", swift, timeout=25)

    @e2e_case(tier="1", feature="F8", case_id="F8-T1-05", description="AudioOutput applies automatic negative PTS compensation for wireless latency", scope="av-gui")
    def test_f8_t1_05_wireless_latency_auto_pts_compensation(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let clock = MasterClock()
        let out = AudioOutput(clock: clock)
        out.autoWirelessLatencyCompensation = true
        out.applyHardwareCapabilities(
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
        precondition(abs(out.effectiveDelay - (-0.180)) < 0.005, "Expected -180ms wireless compensation, got \\(out.effectiveDelay)")
        print("compensated_delay=\\(out.effectiveDelay)")
    }
}
"""
        self._run_swift_probe("f8_t1_05_wireless_pts", swift, timeout=25)

    @e2e_case(tier="2", feature="F8", case_id="F8-T2-01", description="Fractional FPS 23.976 / 59.94 exact match within 0.1Hz tolerance", scope="non-av")
    def test_f8_t2_01_fractional_fps_exact_match(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let r23 = DisplayRefreshRateMatcher.matchingRefreshRate(forContentFPS: 24000.0 / 1001.0, availableRefreshRates: [23.976, 24.0, 25.0, 50.0, 60.0])
        precondition(r23 != nil && abs(r23! - 23.976) < 0.05, "Expected 23.976Hz, got \\(String(describing: r23))")
        let r59 = DisplayRefreshRateMatcher.matchingRefreshRate(forContentFPS: 60000.0 / 1001.0, availableRefreshRates: [25.0, 30.0, 59.94, 60.0])
        precondition(r59 != nil && abs(r59! - 59.94) < 0.05, "Expected 59.94Hz, got \\(String(describing: r59))")
        print("fractional_ok=true")
    }
}
"""
        self._run_swift_probe("f8_t2_01_fractional_fps", swift, timeout=25)

    @e2e_case(tier="2", feature="F8", case_id="F8-T2-02", description="Unsupported refresh rate on 60Hz-only display falls back safely", scope="non-av")
    def test_f8_t2_02_unsupported_refresh_rate_fallback(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let r25 = DisplayRefreshRateMatcher.matchingRefreshRate(forContentFPS: 25.0, availableRefreshRates: [60.0])
        precondition(r25 == nil || r25 == 60.0, "Unexpected refresh rate on 60Hz-only display: \\(String(describing: r25))")
        print("fallback_60_ok=true")
    }
}
"""
        self._run_swift_probe("f8_t2_02_unsupported_hz", swift, timeout=25)

    @e2e_case(tier="2", feature="F8", case_id="F8-T2-03", description="Idempotent display refresh rate restore on repeated close", scope="non-av")
    def test_f8_t2_03_idempotent_refresh_rate_restore(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    @MainActor static func main() {
        let matcher = DisplayRefreshRateMatcher()
        matcher.restore()
        matcher.restore()
        print("restore_idempotent=true")
    }
}
"""
        self._run_swift_probe("f8_t2_03_restore_idempotent", swift, timeout=25)

    @e2e_case(tier="2", feature="F8", case_id="F8-T2-04", description="Route switch bluetooth -> wired resets wireless latency compensation to 0", scope="av-gui")
    def test_f8_t2_04_wireless_to_wired_resets_latency_compensation(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let clock = MasterClock()
        let out = AudioOutput(clock: clock)
        out.autoWirelessLatencyCompensation = true
        out.applyHardwareCapabilities(
            AudioOutputCapabilities(deviceUID: "bt", deviceName: "BT", deviceChannels: 2, sampleRate: 48000, transport: "bluetooth", systemDecoders: [], latencySeconds: 0.200)
        )
        precondition(abs(out.effectiveDelay - (-0.200)) < 0.005)
        out.applyHardwareCapabilities(
            AudioOutputCapabilities(deviceUID: "usb", deviceName: "USB", deviceChannels: 2, sampleRate: 48000, transport: "usb", systemDecoders: [], latencySeconds: 0.0)
        )
        precondition(abs(out.effectiveDelay) < 0.005, "Wired switch must clear wireless delay: \\(out.effectiveDelay)")
        print("wired_reset_ok=true")
    }
}
"""
        self._run_swift_probe("f8_t2_04_wired_reset", swift, timeout=25)

    @e2e_case(tier="2", feature="F8", case_id="F8-T2-05", description="Combined wireless auto latency + manual delay clamps to [-3600, 3600]", scope="av-gui")
    def test_f8_t2_05_wireless_plus_manual_delay_clamp(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let clock = MasterClock()
        let out = AudioOutput(clock: clock)
        out.autoWirelessLatencyCompensation = true
        out.applyHardwareCapabilities(
            AudioOutputCapabilities(deviceUID: "ap", deviceName: "AirPlay", deviceChannels: 2, sampleRate: 48000, transport: "airplay", systemDecoders: [], latencySeconds: 2.0)
        )
        out.delay = -5000.0
        precondition(out.effectiveDelay >= -3600.0 && out.effectiveDelay <= 3600.0, "Effective delay out of [-3600, 3600]: \\(out.effectiveDelay)")
        print("clamp_ok=\\(out.effectiveDelay)")
    }
}
"""
        self._run_swift_probe("f8_t2_05_delay_clamp", swift, timeout=25)


# ==============================================================================
# F13: P2-14 HDMI Bitstream / ICC & 3D LUT / CC 608-708 / 蓝光缝合 & 远程 ISO
#      (7 Tier 1 + 7 Tier 2)
# ==============================================================================


class TestF13ProBitstreamLUTCCDisc(_BaseAVTestCase):
    @e2e_case(tier="1", feature="F13", case_id="F13-T1-01", description="AC3/EAC3 compressed passthrough vs TrueHD/DTS PCM policy contract", scope="non-av")
    def test_f13_t1_01_truehd_dts_iec61937_passthrough_policy(self) -> None:
        swift = """
import CFFmpeg
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() {
        let caps = AudioOutputCapabilities(
            deviceUID: "hdmi-avr",
            deviceName: "HDMI AVR",
            deviceChannels: 8,
            sampleRate: 192000,
            transport: "hdmi",
            systemDecoders: ["ac3", "eac3", "truehd", "dts", "dts-hd"]
        )
        let rEAC3 = PlaybackPolicy.compressedAudio(
            codec: "eac3",
            enabled: true,
            rate: 1.0,
            requiresPCM: false,
            rejected: false,
            capabilities: caps
        )
        let rAC3 = PlaybackPolicy.compressedAudio(
            codec: "ac3",
            enabled: true,
            rate: 1.0,
            requiresPCM: false,
            rejected: false,
            capabilities: caps
        )
        // TrueHD/DTS-HD use dedicated HDMI MAT/IEC61937 output rather than system AVSampleBufferAudioRenderer passthrough.
        let rTrueHD = PlaybackPolicy.compressedAudio(
            codec: "truehd",
            enabled: true,
            rate: 1.0,
            requiresPCM: false,
            rejected: false,
            capabilities: caps
        )
        let rDTS = PlaybackPolicy.compressedAudio(
            codec: "dts",
            enabled: true,
            rate: 1.0,
            requiresPCM: false,
            rejected: false,
            capabilities: caps
        )
        precondition(rEAC3 == nil, "Expected E-AC-3 passthrough permitted on HDMI AVR, got \\(String(describing: rEAC3))")
        precondition(rAC3 == nil, "Expected AC-3 passthrough permitted on HDMI AVR, got \\(String(describing: rAC3))")
        precondition(rTrueHD == "codec-requires-pcm", "Expected TrueHD compressed policy fallback, got \\(String(describing: rTrueHD))")
        precondition(rDTS == "codec-requires-pcm", "Expected DTS compressed policy fallback, got \\(String(describing: rDTS))")
        precondition(PassthroughAudio.canPassthrough(codec: AV_CODEC_ID_EAC3), "EAC3 passthrough should be supported")
        precondition(PassthroughAudio.canPassthrough(codec: AV_CODEC_ID_AC3), "AC3 passthrough should be supported")
        precondition(!PassthroughAudio.canPassthrough(codec: AV_CODEC_ID_TRUEHD), "TrueHD should route via HDMITrueHDOutput")
        print("bitstream_ok=true")
    }
}
"""
        self._run_swift_probe("f13_t1_01_bitstream", swift, timeout=25)

    @e2e_case(tier="1", feature="F13", case_id="F13-T1-02", description=".cube 3D LUT swaps R<->B channels in OffscreenRenderer", scope="av-gui")
    def test_f13_t1_02_cube_3d_lut_offscreen_render(self) -> None:
        red_video, swap_lut = self.factory.red_frame_and_rb_swap_lut()
        with self.cfg.temp_workspace("f13_t1_02_") as ws:
            out_png = ws / "lut_swapped.png"
            swift = f"""
import CFFmpeg
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let demuxer = try Demuxer(url: {json.dumps(str(red_video))})
        let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true)
        dec.start()
        demuxer.start()
        var picked: VideoFrame?
        let dl = Date().addingTimeInterval(8)
        while Date() < dl {{
            if let item = dec.output.get(timeout: 0.2), case .frame(let f) = item {{
                picked = f; break
            }}
        }}
        dec.stop(); demuxer.stop()
        guard let frame = picked else {{ fatalError("No frame") }}
        let off = OffscreenRenderer()
        off.renderer.settings.lut3DURL = URL(fileURLWithPath: {json.dumps(str(swap_lut))})
        let img = try off.render(frame, display: DisplayCapabilities(headroom: 1))
        try OffscreenRenderer.writePNG(img, to: URL(fileURLWithPath: {json.dumps(str(out_png))}))
        print("lut_rendered=true")
    }}
}}
"""
            self._run_swift_probe("f13_t1_02_cube_lut", swift, timeout=25)
            swaps = measure_color_swaps(out_png)
            self.assertEqual(swaps["dominant"], "B", msg=f"R<->B swap LUT did not turn red frame blue: {swaps}")

    @e2e_case(tier="1", feature="F13", case_id="F13-T1-03", description="ICC display profile import and numeric ColorSync conversion", scope="non-av")
    def test_f13_t1_03_icc_profile_calibration_api(self) -> None:
        swift = """
import CoreGraphics
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let p3 = CGColorSpace(name: CGColorSpace.displayP3)!
        let iccData = p3.copyICCData()! as Data
        let path = folder.appendingPathComponent("P3.icc")
        try iccData.write(to: path)
        let store = SDRDisplayProfileStore(directory: folder.appendingPathComponent("managed"))
        let selection = try store.importFile(at: path)
        let profile = try store.load(selection)
        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let rgb = CGColor(colorSpace: sRGB, components: [0.8, 0.21, 0.11, 1])!
        let values = rgb.converted(to: profile, intent: .relativeColorimetric, options: nil)?.components
        precondition(profile.model == .rgb && values?.allSatisfy { $0.isFinite } == true && abs(values![0] - 0.8) > 0.01)
        print("icc_ok=true")
    }
}
"""
        self._run_swift_probe("f13_t1_03_icc", swift, timeout=25)

    @e2e_case(tier="1", feature="F13", case_id="F13-T1-04", description="EIA-608/708 A53_CC closed caption stream or decoder detection", scope="av-gui")
    def test_f13_t1_04_eia608_closed_caption_detection(self) -> None:
        with self.cfg.temp_workspace("f13_t1_04_") as ws:
            cc_stream = _build_a53_cc_h264(self.cfg, ws, variant="popon")
            pr = probe_media(cc_stream, config=self.cfg)
            self.assertEqual(pr.returncode, 0, msg=pr.stderr)
            swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let ccProbe = CEA608Decoder()
        _ = ccProbe
        let demuxer = try Demuxer(url: {json.dumps(str(cc_stream))})
        let ccInDemux = demuxer.info.subtitleStreams.contains {{
            let c = $0.codec.lowercased()
            return c.contains("608") || c.contains("708") || c.contains("eia") || c.contains("cc")
        }}
        var ccInEngine = false
        if !ccInDemux {{
            let engine = PlayerEngine()
            var req = PlayerEngine.OpenRequest(url: {json.dumps(str(cc_stream))})
            req.autoplay = false
            try engine.open(req)
            let dl = Date().addingTimeInterval(3)
            while engine.state == .opening && Date() < dl {{ usleep(10_000) }}
            ccInEngine = (engine.info?.subtitleStreams.contains {{
                let c = $0.codec.lowercased()
                return c.contains("608") || c.contains("708") || c.contains("eia") || c.contains("cc")
            }} ?? false) || (engine.tracks.subtitle != nil)
            engine.close()
        }}
        precondition(ccInDemux || ccInEngine, "Neither Demuxer nor PlayerEngine exposed EIA-608/708 CC track")
        print("cc_detected=true demux=\\(ccInDemux) engine=\\(ccInEngine)")
    }}
}}
"""
            self._run_swift_probe("f13_t1_04_cc_detect", swift, timeout=25)

    @e2e_case(tier="1", feature="F13", case_id="F13-T1-05", description="Blu-ray multi-m2ts seamless branching PTS continuity API", scope="av-gui")
    def test_f13_t1_05_bluray_seamless_branching_pts_continuity(self) -> None:
        disc = self.factory.disc_trees()
        bdmv_root = disc["bdmv_root"]
        swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let src = try BluraySource(path: {json.dumps(str(bdmv_root))})
        let stitched = src.seamlessBranchTimeline
        precondition(stitched.segments.count >= 2 && stitched.isMonotonicPTS, "Expected multi-m2ts seamless branch timeline")
        print("segments=\\(stitched.segments.count)")
    }}
}}
"""
        self._run_swift_probe("f13_t1_05_bluray_seamless", swift, timeout=25)

    @e2e_case(tier="1", feature="F13", case_id="F13-T1-06", description="Remote HTTP Range ISO sparse mounting & probe (<25% bytes read)", scope="av-gui")
    def test_f13_t1_06_remote_http_range_iso_sparse_read(self) -> None:
        with self.cfg.temp_workspace("f13_t1_06_") as ws:
            iso_path = _build_valid_dvd_iso(self.cfg, self.factory, ws, pad_mb=32)
            local_pr = probe_media(iso_path, timeout=25, config=self.cfg)
            self.assertEqual(
                local_pr.returncode,
                0,
                msg=f"Precondition failed: local valid DVD ISO probe failed: stdout={local_pr.stdout} stderr={local_pr.stderr}",
            )
            self.assertIn("video", local_pr.stdout.lower(), msg=f"Local DVD ISO probe missing video: {local_pr.stdout}")

            with MockRemoteISOServer(iso_path) as srv:
                pr = probe_media(srv.iso_url, timeout=25, config=self.cfg)
                self.assertEqual(
                    pr.returncode,
                    0,
                    msg=f"fusecore-cli probe failed on remote HTTP Range ISO {srv.iso_url}: stdout={pr.stdout} stderr={pr.stderr}",
                )
                self.assertIn("video", pr.stdout.lower(), msg=f"Remote ISO probe did not expose video stream: {pr.stdout}")
                self.assertGreater(len(srv.requests), 0, msg="No HTTP Range requests recorded")
                self.assertLess(
                    srv.total_bytes_sent,
                    srv.iso_size * 0.25,
                    msg=f"Remote ISO downloaded too much data ({srv.total_bytes_sent} / {srv.iso_size} bytes)",
                )

    @e2e_case(tier="1", feature="F13", case_id="F13-T1-07", description="fusecore-cli frame --lut applies .cube 3D LUT to PNG output", scope="av-gui")
    def test_f13_t1_07_cli_frame_lut_flag(self) -> None:
        red_video, swap_lut = self.factory.red_frame_and_rb_swap_lut()
        with self.cfg.temp_workspace("f13_t1_07_") as ws:
            out_png = ws / "cli_lut.png"
            res = extract_frame(
                red_video,
                at=0.5,
                out_png=out_png,
                display_709=True,
                extra_args=["--lut", str(swap_lut)],
                config=self.cfg,
            )
            self.assertEqual(res.returncode, 0, msg=f"CLI --lut failed: stdout={res.stdout} stderr={res.stderr}")
            self.assertTrue(out_png.exists(), msg="PNG not written")
            swaps = measure_color_swaps(out_png)
            self.assertEqual(swaps["dominant"], "B", msg=f"--lut flag ignored or failed to swap R->B: {swaps}")

    @e2e_case(tier="2", feature="F13", case_id="F13-T2-01", description="TrueHD playback at 1.5x falls back to clean PCM + HAL bitstream restore", scope="av-gui")
    def test_f13_t2_01_bitstream_rate_fallback_and_hal_restore(self) -> None:
        sample = self.cfg.samples_dir / "Quality" / "audio" / "truehd_5.1.mkv"
        with self.cfg.temp_workspace("f13_t2_01_") as ws:
            wav = ws / "truehd_15x.wav"
            res = play_headless(sample, duration=2.0, rate=1.5, dump_pcm=wav, mute=True, config=self.cfg)
            self.assertEqual(res.returncode, 0, msg=res.stderr)
            rep = analyze_wav_goertzel(wav)
            self.assertEqual(rep["clipping_channels"], [], msg=f"Clipping during rate=1.5 fallback: {rep}")
            self.assertEqual(rep["channels"], 6, msg=f"Expected 6ch PCM fallback: {rep}")

        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() throws {
        let halCtrl = CoreAudioHardwareControl()
        try halCtrl.setPhysicalBitstreamFormat(enabled: false)
        halCtrl.restorePhysicalAudioFormat()
        print("hal_bitstream_restore_ok=true")
    }
}
"""
        self._run_swift_probe("f13_t2_01_hal_bitstream", swift, timeout=25)

    @e2e_case(tier="2", feature="F13", case_id="F13-T2-02", description="Malformed .cube LUT files rejected explicitly without crash", scope="non-av")
    def test_f13_t2_02_malformed_cube_lut_boundaries(self) -> None:
        with self.cfg.temp_workspace("f13_t2_02_") as ws:
            empty_cube = ws / "empty.cube"
            empty_cube.write_text("", encoding="utf-8")
            bad_size = ws / "oversize.cube"
            bad_size.write_text("LUT_3D_SIZE 128\n0 0 0\n", encoding="utf-8")
            nan_cube = ws / "nan.cube"
            nan_cube.write_text("LUT_3D_SIZE 2\n" + ("NaN 0.0 0.0\n" * 8), encoding="utf-8")
            mismatch_cube = ws / "mismatch.cube"
            mismatch_cube.write_text("LUT_3D_SIZE 2\n0 0 0\n1 1 1\n", encoding="utf-8")

            swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() {{
        let badPaths = [
            {json.dumps(str(empty_cube))},
            {json.dumps(str(bad_size))},
            {json.dumps(str(nan_cube))},
            {json.dumps(str(mismatch_cube))},
        ]
        for p in badPaths {{
            do {{
                _ = try CubeLUT.parse(Data(contentsOf: URL(fileURLWithPath: p)))
                fatalError("Expected error for malformed LUT \\(p)")
            }} catch {{
                // Expected explicit validation error
            }}
        }}
        print("malformed_lut_rejected=true")
    }}
}}
"""
            self._run_swift_probe("f13_t2_02_bad_lut", swift, timeout=25)

    @e2e_case(tier="2", feature="F13", case_id="F13-T2-03", description="3D LUT works across HDR rgba16Float and SDR bgra8Unorm without color-space regression", scope="av-gui")
    def test_f13_t2_03_lut_hdr_and_sdr_workspaces(self) -> None:
        red_video, swap_lut = self.factory.red_frame_and_rb_swap_lut()
        with self.cfg.temp_workspace("f13_t2_03_") as ws:
            sdr_png = ws / "sdr_lut.png"
            hdr_png = ws / "hdr_lut.png"
            swift = f"""
import CFFmpeg
import CoreGraphics
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let demuxer = try Demuxer(url: {json.dumps(str(red_video))})
        let vIdx = Int(av_find_best_stream(demuxer.ctx!, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        let dec = try VideoDecoder(demuxer: demuxer, streamIndex: vIdx, preferHardware: true)
        dec.start(); demuxer.start()
        var picked: VideoFrame?
        let dl = Date().addingTimeInterval(8)
        while Date() < dl {{
            if let item = dec.output.get(timeout: 0.2), case .frame(let f) = item {{ picked = f; break }}
        }}
        dec.stop(); demuxer.stop()
        guard let frame = picked else {{ fatalError("No frame") }}
        let off = OffscreenRenderer()
        off.renderer.settings.lut3DURL = URL(fileURLWithPath: {json.dumps(str(swap_lut))})
        let sdrImg = try off.render(frame, display: DisplayCapabilities(headroom: 1.0, gamut: .srgb))
        precondition((sdrImg.colorSpace?.name as String?) == (CGColorSpace.sRGB as String), "SDR output must preserve sRGB (~2.2) color space")
        try OffscreenRenderer.writePNG(sdrImg, to: URL(fileURLWithPath: {json.dumps(str(sdr_png))}))
        let hdrImg = try off.render(frame, display: DisplayCapabilities(headroom: 2.0, edrAllowed: true, gamut: .p3))
        try OffscreenRenderer.writePNG(hdrImg, to: URL(fileURLWithPath: {json.dumps(str(hdr_png))}))
        print("both_workspaces_ok=true")
    }}
}}
"""
            self._run_swift_probe("f13_t2_03_lut_workspaces", swift, timeout=25)
            self.assertEqual(measure_color_swaps(sdr_png)["dominant"], "B")
            self.assertEqual(measure_color_swaps(hdr_png)["dominant"], "B")

    @e2e_case(tier="2", feature="F13", case_id="F13-T2-04", description="EIA-608 Roll-up vs empty/malformed A53_CC boundary", scope="av-gui")
    def test_f13_t2_04_eia608_rollup_and_malformed_sei_boundary(self) -> None:
        with self.cfg.temp_workspace("f13_t2_04_") as ws:
            rollup_h264 = _build_a53_cc_h264(self.cfg, ws, variant="rollup")
            empty_h264 = _build_a53_cc_h264(self.cfg, ws, variant="empty")
            swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let decoder = CEA608Decoder()
        let emptyOut = decoder.decode(a53Payload: Data([0xB5, 0x00, 0x31]))
        precondition(emptyOut.isEmpty, "Malformed short payload must produce empty cues safely")
        _ = try Demuxer(url: {json.dumps(str(empty_h264))})
        let rollupDemux = try Demuxer(url: {json.dumps(str(rollup_h264))})
        let ccInDemux = !rollupDemux.info.subtitleStreams.isEmpty
        var ccInEngine = false
        if !ccInDemux {{
            let engine = PlayerEngine()
            var req = PlayerEngine.OpenRequest(url: {json.dumps(str(rollup_h264))})
            req.autoplay = false
            try engine.open(req)
            let dl = Date().addingTimeInterval(3)
            while engine.state == .opening && Date() < dl {{ usleep(10_000) }}
            ccInEngine = !(engine.info?.subtitleStreams.isEmpty ?? true) || (engine.tracks.subtitle != nil)
            engine.close()
        }}
        precondition(ccInDemux || ccInEngine, "Roll-up CC stream must expose subtitle track via Demuxer or PlayerEngine")
        print("cc_boundary_ok=true")
    }}
}}
"""
            self._run_swift_probe("f13_t2_04_cc_boundary", swift, timeout=25)

    @e2e_case(tier="2", feature="F13", case_id="F13-T2-05", description="Blu-ray BDMV seek across PlayItem .m2ts boundary", scope="av-gui")
    def test_f13_t2_05_bluray_seek_across_m2ts_boundary(self) -> None:
        disc = self.factory.disc_trees()
        bdmv_root = disc["bdmv_root"]
        swift = f"""
import Foundation
import FuseCore

@main
struct ProbeMain {{
    static func main() throws {{
        let src = try BluraySource(path: {json.dumps(str(bdmv_root))})
        let boundary = src.seamlessBranchTimeline.segments[1].startOffset
        let ok = src.seekToSeamlessOffset(boundary)
        precondition(ok, "Failed to seek across PlayItem .m2ts boundary")
        print("m2ts_seek_ok=true")
    }}
}}
"""
        self._run_swift_probe("f13_t2_05_bluray_seek", swift, timeout=25)

    @e2e_case(tier="2", feature="F13", case_id="F13-T2-06", description="Remote ISO 64MB sparse Range boundary & non-Range 200 rejection", scope="av-gui")
    def test_f13_t2_06_remote_iso_64mb_sparse_and_non_range_rejection(self) -> None:
        with self.cfg.temp_workspace("f13_t2_06_") as ws:
            iso_path = _build_valid_dvd_iso(self.cfg, self.factory, ws, pad_mb=64)
            local_pr = probe_media(iso_path, timeout=25, config=self.cfg)
            self.assertEqual(
                local_pr.returncode,
                0,
                msg=f"Precondition failed: local 64MB valid DVD ISO probe failed: stdout={local_pr.stdout} stderr={local_pr.stderr}",
            )

            with MockRemoteISOServer(iso_path) as srv:
                pr = probe_media(srv.iso_url, timeout=25, config=self.cfg)
                self.assertEqual(
                    pr.returncode,
                    0,
                    msg=f"64MB remote ISO probe failed: stdout={pr.stdout} stderr={pr.stderr}",
                )
                self.assertLess(
                    srv.total_bytes_sent,
                    srv.iso_size * 0.10,
                    msg=f"64MB remote ISO exceeded 10% read budget: {srv.total_bytes_sent}/{srv.iso_size}",
                )

            with _MockNonRange200ISOServer(iso_path) as non_range_srv:
                pr_bad = probe_media(non_range_srv.iso_url, timeout=15, config=self.cfg)
                self.assertNotEqual(
                    pr_bad.returncode,
                    0,
                    msg=f"Remote ISO client must reject non-Range 200 OK server: stdout={pr_bad.stdout}",
                )
                self.assertLess(
                    non_range_srv.total_bytes_sent,
                    non_range_srv.iso_size * 0.25,
                    msg=(
                        f"Remote ISO downloaded full/excessive payload from non-Range 200 server: "
                        f"{non_range_srv.total_bytes_sent}/{non_range_srv.iso_size} bytes"
                    ),
                )

    @e2e_case(tier="2", feature="F13", case_id="F13-T2-07", description="Corrupt/invalid ICC profile bytes rejected cleanly without crash", scope="non-av")
    def test_f13_t2_07_corrupt_icc_profile_rejected(self) -> None:
        swift = """
import Foundation
import FuseCore

@main
struct ProbeMain {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("bad.icc")
        let bogus = Data([0x00, 0x01, 0x02, 0x03, 0xFF])
        try bogus.write(to: path)
        do {
            _ = try SDRDisplayProfileStore(directory: folder.appendingPathComponent("managed")).importFile(at: path)
            fatalError("Corrupt ICC data must throw explicit error")
        } catch {
            print("corrupt_icc_rejected=true")
        }
    }
}
"""
        self._run_swift_probe("f13_t2_07_bad_icc", swift, timeout=25)
