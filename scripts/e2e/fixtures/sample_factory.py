"""Deterministic, thread- and multi-process-safe sample factory using ffmpeg and binary builders."""

from __future__ import annotations

import fcntl
import hashlib
import os
import shutil
import struct
import subprocess
import threading
from pathlib import Path
from typing import Any, Callable

from core.config import E2EConfig, get_config

_FACTORY_THREAD_LOCK = threading.Lock()

_DEFAULT_MONO_FONT_CANDIDATES = (
    Path("/opt/homebrew/lib/python3.14/site-packages/matplotlib/mpl-data/fonts/ttf/DejaVuSansMono.ttf"),
    Path("/opt/homebrew/lib/python3.15/site-packages/matplotlib/mpl-data/fonts/ttf/DejaVuSansMono.ttf"),
    Path("/System/Library/Fonts/Menlo.ttc"),
    Path("/System/Library/Fonts/Monaco.ttf"),
)


def _both_endian_16(v: int) -> bytes:
    return struct.pack("<HH", v, 0)[:2] + struct.pack(">H", v)


def _both_endian_32(v: int) -> bytes:
    return struct.pack("<I", v) + struct.pack(">I", v)


def _iso_dir_record(
    name_bytes: bytes,
    extent_lba: int,
    data_len: int,
    *,
    is_dir: bool,
) -> bytes:
    name_len = len(name_bytes)
    rec_len = 33 + name_len
    if rec_len % 2 == 1:
        rec_len += 1
    flags = 0x02 if is_dir else 0x00
    # 7-byte recording date/time: 2026-11-25 12:00:00 UTC
    dt = bytes([126, 11, 25, 12, 0, 0, 0])
    rec = bytearray(rec_len)
    rec[0] = rec_len
    rec[1] = 0  # extended attribute record length
    rec[2:10] = _both_endian_32(extent_lba)
    rec[10:18] = _both_endian_32(data_len)
    rec[18:25] = dt
    rec[25] = flags
    rec[26] = 0
    rec[27] = 0
    rec[28:32] = _both_endian_16(1)  # volume sequence number
    rec[32] = name_len
    rec[33 : 33 + name_len] = name_bytes
    return bytes(rec)


class SampleFactory:
    """Thread-safe and flock-safe deterministic sample fixture generator."""

    def __init__(self, config: E2EConfig | None = None) -> None:
        self.cfg = config or get_config()
        self.cfg.ensure_dirs()
        self.samples_cache = self.cfg.cache_dir / "samples"
        self.samples_cache.mkdir(parents=True, exist_ok=True)

    def _cached_file(self, filename: str, builder: Callable[[Path], None]) -> Path:
        target = self.samples_cache / filename
        if target.exists() and target.stat().st_size > 0:
            return target
        lock_path = self.samples_cache / f"{filename}.lock"
        with _FACTORY_THREAD_LOCK:
            with lock_path.open("a+") as lk:
                fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
                try:
                    if target.exists() and target.stat().st_size > 0:
                        return target
                    tmp = self.samples_cache / f".tmp.{os.getpid()}.{filename}"
                    if tmp.exists():
                        tmp.unlink()
                    try:
                        builder(tmp)
                    except Exception:
                        if tmp.exists():
                            tmp.unlink()
                        raise
                    if not tmp.exists() or tmp.stat().st_size == 0:
                        raise RuntimeError(f"Sample builder produced empty output for {filename}")
                    os.replace(tmp, target)
                    return target
                finally:
                    fcntl.flock(lk.fileno(), fcntl.LOCK_UN)

    def _pipe_interlaced_raw(
        self,
        out_path: Path,
        *,
        tff: bool,
        codec: str,
        fps: int = 60,
        duration_s: int = 3,
    ) -> None:
        width, height = 1920, 1080
        total_frames = fps * duration_s
        interlace_filter = "tinterlace=interleave_top,setfield=tff" if tff else "tinterlace=interleave_bottom,setfield=bff"

        cmd = [
            self.cfg.ffmpeg,
            "-v",
            "error",
            "-y",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "yuv420p",
            "-s",
            f"{width}x{height}",
            "-r",
            str(fps),
            "-i",
            "pipe:0",
            "-vf",
            interlace_filter,
        ]
        if codec == "h264":
            field_param = "tff=1" if tff else "bff=1"
            cmd += [
                "-c:v",
                "libx264",
                "-flags",
                "+ilme+ildct",
                "-x264-params",
                f"{field_param}:log-level=error",
                "-g",
                "15",
                "-crf",
                "12",
                "-pix_fmt",
                "yuv420p",
            ]
        elif codec == "hevc":
            field_param = "interlace=tff" if tff else "interlace=bff"
            cmd += [
                "-c:v",
                "libx265",
                "-x265-params",
                f"{field_param}:log-level=error",
                "-pix_fmt",
                "yuv420p",
                "-tag:v",
                "hvc1",
            ]
        else:
            raise ValueError(f"Unsupported interlaced codec: {codec}")

        cmd.append(str(out_path))

        uv_plane = b"\x80" * ((width // 2) * (height // 2) * 2)
        base_row = bytearray(b"\x18" * width)
        bar_w = 160
        bar_val = b"\xeb" * bar_w

        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE)
        assert proc.stdin is not None
        try:
            for idx in range(total_frames):
                x0 = (idx * 40) % (width - bar_w)
                row = bytearray(base_row)
                row[x0 : x0 + bar_w] = bar_val
                y_plane = bytes(row) * height
                proc.stdin.write(y_plane)
                proc.stdin.write(uv_plane)
            proc.stdin.close()
        except BrokenPipeError:
            pass
        stderr_bytes = proc.stderr.read() if proc.stderr else b""
        rc = proc.wait(timeout=60)
        if rc != 0:
            raise RuntimeError(f"ffmpeg interlaced generation failed (rc={rc}): {stderr_bytes.decode(errors='replace')}")

    def interlaced_h264_tff(self) -> Path:
        return self._cached_file(
            "h264_1080i_tff_v1.ts",
            lambda tmp: self._pipe_interlaced_raw(tmp, tff=True, codec="h264"),
        )

    def interlaced_h264_bff(self) -> Path:
        return self._cached_file(
            "h264_1080i_bff_v1.mkv",
            lambda tmp: self._pipe_interlaced_raw(tmp, tff=False, codec="h264"),
        )

    def interlaced_hevc_tff(self) -> Path:
        return self._cached_file(
            "hevc_1080i_tff_v1.mkv",
            lambda tmp: self._pipe_interlaced_raw(tmp, tff=True, codec="hevc"),
        )

    def interlaced_hevc_bff(self) -> Path:
        return self._cached_file(
            "hevc_1080i_bff_v1.mkv",
            lambda tmp: self._pipe_interlaced_raw(tmp, tff=False, codec="hevc"),
        )

    def hdr10_60fps_pq(self) -> Path:
        def _build(tmp: Path) -> None:
            cmd = [
                self.cfg.ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc2=s=1280x720:r=60:d=4",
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
                "-colorspace",
                "bt2020nc",
                "-color_primaries",
                "bt2020",
                "-color_trc",
                "smpte2084",
                "-color_range",
                "tv",
                str(tmp),
            ]
            subprocess.run(cmd, check=True, capture_output=True, text=True)

        return self._cached_file("hdr10_60fps_pq_v1.mp4", _build)

    def letterbox_1080p(self) -> Path:
        def _build(tmp: Path) -> None:
            width, height = 1920, 1080
            fps, duration_s = 24, 3
            bar_top = 140
            bar_bottom = 940

            # 6 vertical saturated color bars (limited-range BT.709 YUV420p)
            bars_yuv = [
                (63, 102, 240),   # Red
                (173, 42, 26),    # Green
                (32, 240, 118),   # Blue
                (219, 16, 138),   # Yellow
                (188, 154, 16),   # Cyan
                (235, 128, 128),  # White
            ]
            seg_w = width // len(bars_yuv)
            y_content_row = bytearray(width)
            u_content_row = bytearray(width // 2)
            v_content_row = bytearray(width // 2)
            for idx, (yy, uu, vv) in enumerate(bars_yuv):
                x0 = idx * seg_w
                x1 = width if idx == len(bars_yuv) - 1 else (idx + 1) * seg_w
                y_content_row[x0:x1] = bytes([yy]) * (x1 - x0)
                u_content_row[x0 // 2 : x1 // 2] = bytes([uu]) * (x1 // 2 - x0 // 2)
                v_content_row[x0 // 2 : x1 // 2] = bytes([vv]) * (x1 // 2 - x0 // 2)

            y_black_top = (b"\x10" * width) * bar_top
            y_mid = bytes(y_content_row) * (bar_bottom - bar_top)
            y_black_bot = (b"\x10" * width) * (height - bar_bottom)

            u_black_top = (b"\x80" * (width // 2)) * (bar_top // 2)
            u_mid = bytes(u_content_row) * ((bar_bottom - bar_top) // 2)
            u_black_bot = (b"\x80" * (width // 2)) * ((height - bar_bottom) // 2)

            v_black_top = (b"\x80" * (width // 2)) * (bar_top // 2)
            v_mid = bytes(v_content_row) * ((bar_bottom - bar_top) // 2)
            v_black_bot = (b"\x80" * (width // 2)) * ((height - bar_bottom) // 2)

            frame_bytes = (
                y_black_top + y_mid + y_black_bot + u_black_top + u_mid + u_black_bot + v_black_top + v_mid + v_black_bot
            )

            cmd = [
                self.cfg.ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "rawvideo",
                "-pix_fmt",
                "yuv420p",
                "-s",
                f"{width}x{height}",
                "-r",
                str(fps),
                "-i",
                "pipe:0",
                "-vf",
                "setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709",
                "-c:v",
                "libx264",
                "-crf",
                "14",
                "-pix_fmt",
                "yuv420p",
                "-colorspace",
                "bt709",
                "-color_primaries",
                "bt709",
                "-color_trc",
                "bt709",
                "-color_range",
                "tv",
                str(tmp),
            ]
            proc = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE)
            assert proc.stdin is not None
            for _ in range(fps * duration_s):
                proc.stdin.write(frame_bytes)
            proc.stdin.close()
            err = proc.stderr.read() if proc.stderr else b""
            rc = proc.wait(timeout=60)
            if rc != 0:
                raise RuntimeError(f"letterbox_1080p ffmpeg failed (rc={rc}): {err.decode(errors='replace')}")

        return self._cached_file("letterbox_1920x1080_v1.mp4", _build)

    def red_frame_and_rb_swap_lut(self) -> tuple[Path, Path]:
        def _build_red(tmp: Path) -> None:
            cmd = [
                self.cfg.ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "color=c=0xCC0000:s=1280x720:r=24:d=3",
                "-vf",
                "setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709",
                "-c:v",
                "libx264",
                "-crf",
                "14",
                "-pix_fmt",
                "yuv420p",
                "-colorspace",
                "bt709",
                "-color_primaries",
                "bt709",
                "-color_trc",
                "bt709",
                "-color_range",
                "tv",
                str(tmp),
            ]
            subprocess.run(cmd, check=True, capture_output=True, text=True)

        def _build_lut(tmp: Path) -> None:
            cube = "\n".join(
                [
                    'TITLE "SwapRB"',
                    "LUT_3D_SIZE 2",
                    "0.0 0.0 0.0",
                    "0.0 0.0 1.0",
                    "0.0 1.0 0.0",
                    "0.0 1.0 1.0",
                    "1.0 0.0 0.0",
                    "1.0 0.0 1.0",
                    "1.0 1.0 0.0",
                    "1.0 1.0 1.0",
                    "",
                ]
            )
            tmp.write_text(cube, encoding="utf-8")

        video = self._cached_file("pure_red_720p_v1.mp4", _build_red)
        lut = self._cached_file("swap_rb_v1.cube", _build_lut)
        return video, lut

    def _dark_gray_1080p_mkv(self) -> Path:
        def _build(tmp: Path) -> None:
            cmd = [
                self.cfg.ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "color=c=0x282828:s=1920x1080:r=24:d=4",
                "-c:v",
                "libx264",
                "-crf",
                "18",
                "-pix_fmt",
                "yuv420p",
                "-f",
                "matroska",
                str(tmp),
            ]
            subprocess.run(cmd, check=True, capture_output=True, text=True)

        return self._cached_file("sub_bg_1080p_v1.mkv", _build)

    def _small_mp4(self) -> Path:
        def _build(tmp: Path) -> None:
            cmd = [
                self.cfg.ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc=s=320x240:r=24:d=1",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-pix_fmt",
                "yuv420p",
                "-f",
                "mp4",
                str(tmp),
            ]
            subprocess.run(cmd, check=True, capture_output=True, text=True)

        return self._cached_file("small_test_320x240_v1.mp4", _build)

    def _small_mpegts(self) -> Path:
        def _build(tmp: Path) -> None:
            cmd = [
                self.cfg.ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc=s=320x240:r=24:d=1",
                "-c:v",
                "libx264",
                "-preset",
                "ultrafast",
                "-pix_fmt",
                "yuv420p",
                "-f",
                "mpegts",
                str(tmp),
            ]
            subprocess.run(cmd, check=True, capture_output=True, text=True)

        return self._cached_file("small_test_320x240_v1.ts", _build)

    def _small_vob(self) -> Path:
        def _build(tmp: Path) -> None:
            cmd = [
                self.cfg.ffmpeg,
                "-v",
                "error",
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc=s=720x480:r=30000/1001:d=1",
                "-c:v",
                "mpeg2video",
                "-q:v",
                "5",
                "-f",
                "dvd",
                str(tmp),
            ]
            subprocess.run(cmd, check=True, capture_output=True, text=True)

        return self._cached_file("small_test_dvd_v1.vob", _build)

    def _atomic_write_bytes(self, dest: Path, data: bytes, staging_dir: Path, tag: str) -> None:
        dest.parent.mkdir(parents=True, exist_ok=True)
        staging_dir.mkdir(parents=True, exist_ok=True)
        tmp = staging_dir / f".tmp.{os.getpid()}.{threading.get_ident()}.{tag}"
        try:
            tmp.write_bytes(data)
            os.replace(tmp, dest)
        except Exception:
            tmp.unlink(missing_ok=True)
            raise

    def _atomic_copy_file(self, src: Path, dest: Path, staging_dir: Path, tag: str) -> None:
        dest.parent.mkdir(parents=True, exist_ok=True)
        staging_dir.mkdir(parents=True, exist_ok=True)
        tmp = staging_dir / f".tmp.{os.getpid()}.{threading.get_ident()}.{tag}"
        try:
            shutil.copy2(src, tmp)
            os.replace(tmp, dest)
        except Exception:
            tmp.unlink(missing_ok=True)
            raise

    def _run_bundle_locked(
        self,
        bundle_key: str,
        out_dir: Path,
        expected_paths: list[Path],
        builder: Callable[[Path], None],
        *,
        use_cache_lock: bool,
    ) -> None:
        if not use_cache_lock:
            out_dir.mkdir(parents=True, exist_ok=True)
            builder(out_dir.parent)
            return

        ready_marker = self.samples_cache / f"{bundle_key}.ready"
        if ready_marker.exists() and all(p.exists() and p.stat().st_size > 0 for p in expected_paths):
            return

        lock_path = self.samples_cache / f"{bundle_key}.lock"
        with _FACTORY_THREAD_LOCK:
            with lock_path.open("a+") as lk:
                fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
                try:
                    if ready_marker.exists() and all(p.exists() and p.stat().st_size > 0 for p in expected_paths):
                        return
                    out_dir.mkdir(parents=True, exist_ok=True)
                    builder(self.samples_cache)
                    ready_marker.write_text("ok\n", encoding="utf-8")
                finally:
                    fcntl.flock(lk.fileno(), fcntl.LOCK_UN)

    def dual_subtitles_and_fonts(self, target_dir: Path | str | None = None) -> dict[str, Path]:
        bg_src = self._dark_gray_1080p_mkv()
        font_src = next((p for p in _DEFAULT_MONO_FONT_CANDIDATES if p.exists()), None)
        use_cache_lock = target_dir is None
        out_dir = Path(target_dir) if target_dir else (self.samples_cache / "dual_sub_bundle")
        video = out_dir / "sub_bg_1080p.mkv"
        primary_srt = out_dir / "sub_primary.srt"
        secondary_ass = out_dir / "sub_secondary.ass"
        fonts_dir = out_dir / "Fonts"
        font_dst = fonts_dir / (font_src.name if font_src else "DejaVuSansMono.ttf")

        expected = [video, primary_srt, secondary_ass]
        if font_src is not None:
            expected.append(font_dst)

        def _build(staging_dir: Path) -> None:
            self._atomic_copy_file(bg_src, video, staging_dir, "dual_bg")
            self._atomic_write_bytes(
                primary_srt,
                "1\n00:00:00,500 --> 00:00:03,500\nPrimary Bottom Subtitle Line\n".encode("utf-8"),
                staging_dir,
                "dual_srt",
            )
            ass_text = "\n".join(
                [
                    "[Script Info]",
                    "ScriptType: v4.00+",
                    "PlayResX: 1920",
                    "PlayResY: 1080",
                    "",
                    "[V4+ Styles]",
                    "Format: Name, Fontname, Fontsize, PrimaryColour, BackColour, Bold, Alignment, MarginV",
                    "Style: MonoTest,DejaVu Sans Mono,54,&H00FFFFFF,&H00000000,0,2,140",
                    "",
                    "[Events]",
                    "Format: Layer, Start, End, Style, Text",
                    "Dialogue: 0,0:00:00.50,0:00:03.50,MonoTest,iiiiiiiiii",
                    "Dialogue: 0,0:00:00.50,0:00:03.50,MonoTest,WWWWWWWWWW",
                    "",
                ]
            )
            self._atomic_write_bytes(
                secondary_ass,
                ass_text.encode("utf-8"),
                staging_dir,
                "dual_ass",
            )
            fonts_dir.mkdir(parents=True, exist_ok=True)
            if font_src is not None:
                self._atomic_copy_file(font_src, font_dst, staging_dir, "dual_font")

        self._run_bundle_locked(
            "dual_sub_bundle",
            out_dir,
            expected,
            _build,
            use_cache_lock=use_cache_lock,
        )

        return {
            "video": video,
            "primary_srt": primary_srt,
            "secondary_ass": secondary_ass,
            "fonts_dir": fonts_dir,
            "font_file": font_dst,
        }

    def danmaku_xml_and_sub(self, target_dir: Path | str | None = None) -> dict[str, Path]:
        use_cache_lock = target_dir is None
        out_dir = Path(target_dir) if target_dir else (self.samples_cache / "danmaku_bundle")
        xml_path = out_dir / "danmaku_sample.xml"
        srt_path = out_dir / "bottom_sub.srt"

        def _build(staging_dir: Path) -> None:
            xml_text = (
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                "<i>\n"
                '  <d p="1.50,1,25,16777215,0,0,0,0">TopScrollDM</d>\n'
                '  <d p="1.50,4,25,16776960,0,0,0,0">BottomFixedDM</d>\n'
                "</i>\n"
            )
            self._atomic_write_bytes(xml_path, xml_text.encode("utf-8"), staging_dir, "dm_xml")
            self._atomic_write_bytes(
                srt_path,
                "1\n00:00:01,000 --> 00:00:03,000\nBottom Protected Subtitle\n".encode("utf-8"),
                staging_dir,
                "dm_srt",
            )

        self._run_bundle_locked(
            "danmaku_bundle",
            out_dir,
            [xml_path, srt_path],
            _build,
            use_cache_lock=use_cache_lock,
        )
        return {"danmaku_xml": xml_path, "bottom_sub_srt": srt_path}

    def disc_trees(self, target_dir: Path | str | None = None) -> dict[str, Path]:
        ts_src = self._small_mpegts()
        vob_src = self._small_vob()
        use_cache_lock = target_dir is None
        out_dir = Path(target_dir) if target_dir else (self.samples_cache / "disc_trees")
        bdmv_root = out_dir / "MovieTitle"
        bdmv_dir = bdmv_root / "BDMV"
        dvd_root = out_dir / "DVDTitle"
        video_ts_dir = dvd_root / "VIDEO_TS"

        indx_path = bdmv_dir / "index.bdmv"
        mobj_path = bdmv_dir / "MovieObject.bdmv"
        mpls_path = bdmv_dir / "PLAYLIST" / "00000.mpls"
        m2ts0 = bdmv_dir / "STREAM" / "00000.m2ts"
        m2ts1 = bdmv_dir / "STREAM" / "00001.m2ts"
        vmg_path = video_ts_dir / "VIDEO_TS.IFO"
        vts_path = video_ts_dir / "VTS_01_0.IFO"
        vob_path = video_ts_dir / "VTS_01_1.VOB"

        expected = [indx_path, mobj_path, mpls_path, m2ts0, m2ts1, vmg_path, vts_path, vob_path]

        def _build(staging_dir: Path) -> None:
            (bdmv_dir / "PLAYLIST").mkdir(parents=True, exist_ok=True)
            (bdmv_dir / "STREAM").mkdir(parents=True, exist_ok=True)
            self._atomic_write_bytes(indx_path, b"INDX0200" + b"\x00" * 120, staging_dir, "disc_indx")
            self._atomic_write_bytes(mobj_path, b"MOBJ0200" + b"\x00" * 120, staging_dir, "disc_mobj")
            self._atomic_write_bytes(mpls_path, b"MPLS0200" + b"\x00" * 120, staging_dir, "disc_mpls")
            self._atomic_copy_file(ts_src, m2ts0, staging_dir, "disc_m2ts0")
            self._atomic_copy_file(ts_src, m2ts1, staging_dir, "disc_m2ts1")

            video_ts_dir.mkdir(parents=True, exist_ok=True)
            self._atomic_write_bytes(vmg_path, b"DVDVIDEO-VMG" + b"\x00" * (2048 - 12), staging_dir, "disc_vmg")
            self._atomic_write_bytes(vts_path, b"DVDVIDEO-VTS" + b"\x00" * (2048 - 12), staging_dir, "disc_vts")
            self._atomic_copy_file(vob_src, vob_path, staging_dir, "disc_vob")

        self._run_bundle_locked(
            "disc_trees",
            out_dir,
            expected,
            _build,
            use_cache_lock=use_cache_lock,
        )

        return {
            "bdmv_root": bdmv_root,
            "bdmv_dir": bdmv_dir,
            "dvd_root": dvd_root,
            "video_ts_dir": video_ts_dir,
        }

    def minimal_iso9660(
        self,
        *,
        payload_path: Path | str | None = None,
        pad_mb: int = 0,
        out_path: Path | str | None = None,
    ) -> Path:
        """Build a valid ISO 9660 Level 1 image containing MOVIE.MP4;1 plus optional zero padding."""
        payload = Path(payload_path).read_bytes() if payload_path else self._small_mp4().read_bytes()
        sector_size = 2048

        def _build_iso(dest: Path) -> None:
            payload_sectors = (len(payload) + sector_size - 1) // sector_size
            pad_sectors = max(0, (pad_mb * 1024 * 1024) // sector_size)
            total_sectors = 19 + payload_sectors + pad_sectors

            # Sector 18: Root directory
            root_dot = _iso_dir_record(b"\x00", 18, sector_size, is_dir=True)
            root_dotdot = _iso_dir_record(b"\x01", 18, sector_size, is_dir=True)
            file_rec = _iso_dir_record(b"MOVIE.MP4;1", 19, len(payload), is_dir=False)
            dir_sector = bytearray(sector_size)
            dir_data = root_dot + root_dotdot + file_rec
            dir_sector[: len(dir_data)] = dir_data

            # Sector 16: Primary Volume Descriptor
            pvd = bytearray(sector_size)
            pvd[0] = 1
            pvd[1:6] = b"CD001"
            pvd[6] = 1
            pvd[8:40] = b"FREEFUSE".ljust(32, b" ")
            pvd[40:72] = b"FREEFUSE_TEST".ljust(32, b" ")
            pvd[80:88] = _both_endian_32(total_sectors)
            pvd[120:124] = _both_endian_16(1)
            pvd[124:128] = _both_endian_16(1)
            pvd[128:132] = _both_endian_16(sector_size)
            # Root directory record at offset 156..190 (34 bytes)
            pvd[156 : 156 + len(root_dot)] = root_dot
            pvd[881] = 1  # file structure version

            # Sector 17: Volume Descriptor Set Terminator
            term = bytearray(sector_size)
            term[0] = 255
            term[1:6] = b"CD001"
            term[6] = 1

            with dest.open("wb") as fh:
                fh.write(b"\x00" * (16 * sector_size))  # Sectors 0..15 System Area
                fh.write(pvd)                           # Sector 16
                fh.write(term)                          # Sector 17
                fh.write(dir_sector)                    # Sector 18
                fh.write(payload)                       # Sector 19+
                rem = len(payload) % sector_size
                if rem:
                    fh.write(b"\x00" * (sector_size - rem))
                if pad_sectors > 0:
                    zeros_chunk = b"\x00" * (1024 * 1024)
                    remaining_bytes = pad_sectors * sector_size
                    while remaining_bytes > 0:
                        n = min(remaining_bytes, len(zeros_chunk))
                        fh.write(zeros_chunk[:n])
                        remaining_bytes -= n

        if out_path is not None:
            dest = Path(out_path)
            dest.parent.mkdir(parents=True, exist_ok=True)
            _build_iso(dest)
            return dest

        return self._cached_file(f"minimal_disc_pad{pad_mb}_v1.iso", _build_iso)

    def strm_and_anime_and_nfo(
        self,
        target_dir: Path | str | None = None,
        *,
        strm_target_url: str = "http://127.0.0.1:9/strm_target/video.mp4",
    ) -> dict[str, Any]:
        mp4_src = self._small_mp4()
        use_cache_lock = target_dir is None
        default_url = "http://127.0.0.1:9/strm_target/video.mp4"
        if target_dir is not None:
            bundle_key = "strm_anime_nfo"
            out_dir = Path(target_dir)
        elif strm_target_url == default_url:
            bundle_key = "strm_anime_nfo"
            out_dir = self.samples_cache / bundle_key
        else:
            url_hash = hashlib.sha256(strm_target_url.encode("utf-8")).hexdigest()[:8]
            bundle_key = f"strm_anime_nfo_{url_hash}"
            out_dir = self.samples_cache / bundle_key

        strm_file = out_dir / "Remote.Movie.2024.strm"
        anime1 = out_dir / "[Lilith-Raws] Sousou no Frieren [01-28][BDRip][1080p][HEVC].mkv"
        anime2 = out_dir / "[VCB-Studio] Frieren - 105 [Ma10p_1080p].mkv"
        nfo_file = out_dir / "MockMovie.nfo"

        def _build(staging_dir: Path) -> None:
            self._atomic_write_bytes(strm_file, f"{strm_target_url}\n".encode("utf-8"), staging_dir, "san_strm")
            self._atomic_copy_file(mp4_src, anime1, staging_dir, "san_anime1")
            self._atomic_copy_file(mp4_src, anime2, staging_dir, "san_anime2")
            nfo_text = "\n".join(
                [
                    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>',
                    "<movie>",
                    "  <title>葬送的芙莉莲 剧场版</title>",
                    "  <originaltitle>Sousou no Frieren</originaltitle>",
                    "  <year>2024</year>",
                    "  <premiered>2024-03-22</premiered>",
                    "  <rating>8.9</rating>",
                    '  <uniqueid type="tmdb" default="true">998877</uniqueid>',
                    '  <uniqueid type="imdb">tt9988776</uniqueid>',
                    "  <genre>Animation</genre>",
                    "  <genre>Fantasy</genre>",
                    "  <actor><name>Frieren</name><role>Mage</role></actor>",
                    "  <set><name>Frieren Collection</name></set>",
                    "</movie>",
                    "",
                ]
            )
            self._atomic_write_bytes(nfo_file, nfo_text.encode("utf-8"), staging_dir, "san_nfo")

        self._run_bundle_locked(
            bundle_key,
            out_dir,
            [strm_file, anime1, anime2, nfo_file],
            _build,
            use_cache_lock=use_cache_lock,
        )

        return {
            "strm_file": strm_file,
            "anime_files": [anime1, anime2],
            "nfo_file": nfo_file,
        }

    def dolby_vision_samples(self) -> dict[str, Path]:
        return {
            "p5": self.cfg.dv_p5_sample,
            "p81": self.cfg.dv_p8_sample,
        }
