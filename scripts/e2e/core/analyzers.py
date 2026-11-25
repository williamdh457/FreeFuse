"""Pure-stdlib signal, image, audio, SQLite, and log analyzers for FreeFuse E2E tests."""

from __future__ import annotations

import json
import math
import re
import sqlite3
import struct
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"

_COLOR_CHANNELS = {
    0: 1,  # Grayscale
    2: 3,  # RGB
    3: 1,  # Palette
    4: 2,  # Grayscale + Alpha
    6: 4,  # RGBA
}

_ADAM7_PASSES = (
    (0, 0, 8, 8),
    (4, 0, 8, 8),
    (0, 4, 4, 8),
    (2, 0, 4, 4),
    (0, 2, 2, 4),
    (1, 0, 2, 2),
    (0, 1, 1, 2),
)

STANDARD_TONE_FREQS: dict[str, float] = {
    "FL": 300.0,
    "FR": 420.0,
    "FC": 540.0,
    "LFE": 60.0,
    "BL": 660.0,
    "BR": 780.0,
    "SL": 900.0,
    "SR": 1020.0,
}


def _paeth(a: int, b: int, c: int) -> int:
    p = a + b - c
    pa = abs(p - a)
    pb = abs(p - b)
    pc = abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    if pb <= pc:
        return b
    return c


def _unfilter_scanlines(raw: bytes, width: int, height: int, spp: int, bit_depth: int) -> bytearray:
    stride = (width * spp * bit_depth + 7) // 8
    bpp = max(1, (spp * bit_depth + 7) // 8)
    expected_len = height * (1 + stride)
    if len(raw) < expected_len:
        raise ValueError(f"Decompressed PNG data truncated: got {len(raw)}, expected >= {expected_len}")

    out = bytearray(height * stride)
    prev = bytearray(stride)
    mv = memoryview(raw)
    pos = 0
    for y in range(height):
        ftype = mv[pos]
        pos += 1
        row_start = y * stride
        row_raw = mv[pos : pos + stride]
        pos += stride

        if ftype == 0:
            out[row_start : row_start + stride] = row_raw
            prev = out[row_start : row_start + stride]
            continue

        cur = bytearray(stride)
        if ftype == 1:
            for i in range(stride):
                left = cur[i - bpp] if i >= bpp else 0
                cur[i] = (row_raw[i] + left) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                cur[i] = (row_raw[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                left = cur[i - bpp] if i >= bpp else 0
                cur[i] = (row_raw[i] + ((left + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                left = cur[i - bpp] if i >= bpp else 0
                up = prev[i]
                up_left = prev[i - bpp] if i >= bpp else 0
                cur[i] = (row_raw[i] + _paeth(left, up, up_left)) & 0xFF
        else:
            raise ValueError(f"Unsupported PNG filter type: {ftype}")

        out[row_start : row_start + stride] = cur
        prev = cur
    return out


def _unpack_samples(row_bytes: bytes | bytearray | memoryview, width: int, spp: int, bit_depth: int) -> list[int]:
    count = width * spp
    if bit_depth == 8:
        return list(row_bytes[:count])
    if bit_depth == 16:
        return [s[0] for s in struct.iter_unpack(">H", bytes(row_bytes[: count * 2]))]
    if bit_depth in (1, 2, 4):
        mask = (1 << bit_depth) - 1
        samples_per_byte = 8 // bit_depth
        out: list[int] = []
        idx = 0
        for b in row_bytes:
            for shift_idx in range(samples_per_byte - 1, -1, -1):
                if idx >= count:
                    return out
                out.append((b >> (shift_idx * bit_depth)) & mask)
                idx += 1
        return out
    raise ValueError(f"Unsupported PNG bit depth: {bit_depth}")


@dataclass
class PNGImage:
    width: int
    height: int
    bit_depth: int
    color_type: int
    channels: int
    pixels: list[int] | bytearray
    palette: list[tuple[int, int, int]] | None = None
    trns: bytes | None = None

    def to_rgb8(self) -> tuple[int, int, bytearray]:
        w, h = self.width, self.height
        ct, bd = self.color_type, self.bit_depth

        # Fast path for standard 8-bit RGB
        if ct == 2 and bd == 8 and isinstance(self.pixels, bytearray) and len(self.pixels) == w * h * 3:
            if self.trns is None:
                return w, h, self.pixels

        # Fast path for 8-bit RGBA
        if ct == 6 and bd == 8 and isinstance(self.pixels, bytearray) and len(self.pixels) == w * h * 4:
            px = self.pixels
            if all(a == 255 for a in px[3::4]):
                out = bytearray(w * h * 3)
                out[0::3] = px[0::4]
                out[1::3] = px[1::4]
                out[2::3] = px[2::4]
                return w, h, out
            out = bytearray(w * h * 3)
            for i in range(w * h):
                base4 = i * 4
                base3 = i * 3
                a = px[base4 + 3]
                if a == 255:
                    out[base3] = px[base4]
                    out[base3 + 1] = px[base4 + 1]
                    out[base3 + 2] = px[base4 + 2]
                elif a > 0:
                    out[base3] = (px[base4] * a) // 255
                    out[base3 + 1] = (px[base4 + 1] * a) // 255
                    out[base3 + 2] = (px[base4 + 2] * a) // 255
            return w, h, out

        _, _, rgba16 = self.to_rgba16()
        out = bytearray(w * h * 3)
        for i in range(w * h):
            b4 = i * 4
            b3 = i * 3
            a = rgba16[b4 + 3]
            if a == 65535:
                out[b3] = rgba16[b4] >> 8
                out[b3 + 1] = rgba16[b4 + 1] >> 8
                out[b3 + 2] = rgba16[b4 + 2] >> 8
            elif a > 0:
                out[b3] = ((rgba16[b4] * a) // 65535) >> 8
                out[b3 + 1] = ((rgba16[b4 + 1] * a) // 65535) >> 8
                out[b3 + 2] = ((rgba16[b4 + 2] * a) // 65535) >> 8
        return w, h, out

    def to_rgba16(self) -> tuple[int, int, list[int]]:
        w, h = self.width, self.height
        ct, bd = self.color_type, self.bit_depth
        total = w * h
        out = [0] * (total * 4)
        px = self.pixels

        scale = 1 if bd == 16 else (65535 // ((1 << bd) - 1))

        if ct == 0:
            trns_gray = struct.unpack(">H", self.trns[:2])[0] if (self.trns and len(self.trns) >= 2) else None
            for i in range(total):
                raw_v = px[i]
                v = raw_v * scale
                a = 0 if (trns_gray is not None and raw_v == trns_gray) else 65535
                b4 = i * 4
                out[b4] = v
                out[b4 + 1] = v
                out[b4 + 2] = v
                out[b4 + 3] = a
        elif ct == 2:
            trns_rgb = (
                struct.unpack(">HHH", self.trns[:6]) if (self.trns and len(self.trns) >= 6) else None
            )
            for i in range(total):
                b3 = i * 3
                b4 = i * 4
                rr, gg, bb = px[b3], px[b3 + 1], px[b3 + 2]
                a = 0 if (trns_rgb is not None and (rr, gg, bb) == trns_rgb) else 65535
                out[b4] = rr * scale
                out[b4 + 1] = gg * scale
                out[b4 + 2] = bb * scale
                out[b4 + 3] = a
        elif ct == 3:
            if not self.palette:
                raise ValueError("PNG color_type=3 missing PLTE chunk")
            pal = self.palette
            trns = self.trns or b""
            for i in range(total):
                idx = px[i]
                r, g, b = pal[idx] if idx < len(pal) else (0, 0, 0)
                a = trns[idx] * 257 if idx < len(trns) else 65535
                b4 = i * 4
                out[b4] = r * 257
                out[b4 + 1] = g * 257
                out[b4 + 2] = b * 257
                out[b4 + 3] = a
        elif ct == 4:
            for i in range(total):
                b2 = i * 2
                b4 = i * 4
                v = px[b2] * scale
                a = px[b2 + 1] * scale
                out[b4] = v
                out[b4 + 1] = v
                out[b4 + 2] = v
                out[b4 + 3] = a
        elif ct == 6:
            if bd == 8:
                for i in range(total):
                    b4 = i * 4
                    out[b4] = px[b4] * 257
                    out[b4 + 1] = px[b4 + 1] * 257
                    out[b4 + 2] = px[b4 + 2] * 257
                    out[b4 + 3] = px[b4 + 3] * 257
            else:
                out[:] = px[: total * 4]
        else:
            raise ValueError(f"Unsupported color_type: {ct}")

        return w, h, out


def decode_png(png_path: Path | str) -> PNGImage:
    """Decode any standard PNG (8/16-bit, ColorType 0/2/3/4/6, Filters 0-4, Adam7) using stdlib only."""
    data = Path(png_path).read_bytes()
    if len(data) < 8 or data[:8] != PNG_SIGNATURE:
        raise ValueError(f"Invalid PNG signature: {png_path}")

    pos = 8
    width = height = bit_depth = color_type = comp = flt = interlace = 0
    saw_ihdr = False
    palette: list[tuple[int, int, int]] | None = None
    trns: bytes | None = None
    idat_parts: list[bytes] = []

    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos : pos + 4])[0]
        ctype = data[pos + 4 : pos + 8]
        pos += 8
        if pos + length + 4 > len(data):
            raise ValueError(f"Truncated PNG chunk {ctype!r}")
        chunk_data = data[pos : pos + length]
        pos += length + 4  # skip CRC

        if ctype == b"IHDR":
            width, height, bit_depth, color_type, comp, flt, interlace = struct.unpack(">IIBBBBB", chunk_data)
            saw_ihdr = True
        elif ctype == b"PLTE":
            if length % 3 != 0:
                raise ValueError("Invalid PLTE chunk length")
            palette = [(chunk_data[i], chunk_data[i + 1], chunk_data[i + 2]) for i in range(0, length, 3)]
        elif ctype == b"tRNS":
            trns = chunk_data
        elif ctype == b"IDAT":
            idat_parts.append(chunk_data)
        elif ctype == b"IEND":
            break

    if not saw_ihdr:
        raise ValueError("Missing IHDR chunk")
    if color_type not in _COLOR_CHANNELS:
        raise ValueError(f"Unsupported PNG color_type={color_type}")
    if comp != 0 or flt != 0 or interlace not in (0, 1):
        raise ValueError(f"Unsupported PNG header flags comp={comp} flt={flt} interlace={interlace}")

    spp = _COLOR_CHANNELS[color_type]
    raw = zlib.decompress(b"".join(idat_parts))

    if interlace == 0:
        unfiltered = _unfilter_scanlines(raw, width, height, spp, bit_depth)
        if bit_depth == 8:
            pixels: list[int] | bytearray = unfiltered
        else:
            stride = (width * spp * bit_depth + 7) // 8
            pixels_list: list[int] = []
            for y in range(height):
                pixels_list.extend(_unpack_samples(unfiltered[y * stride : (y + 1) * stride], width, spp, bit_depth))
            pixels = pixels_list
    else:
        raw_mv = memoryview(raw)
        offset = 0
        if bit_depth == 8:
            pixels_ba = bytearray(width * height * spp)
            for x0, y0, dx, dy in _ADAM7_PASSES:
                pw = (width - x0 + dx - 1) // dx if width > x0 else 0
                ph = (height - y0 + dy - 1) // dy if height > y0 else 0
                if pw <= 0 or ph <= 0:
                    continue
                p_stride = (pw * spp * bit_depth + 7) // 8
                pass_raw_len = ph * (1 + p_stride)
                pass_unfilt = _unfilter_scanlines(bytes(raw_mv[offset : offset + pass_raw_len]), pw, ph, spp, bit_depth)
                offset += pass_raw_len
                for py in range(ph):
                    iy = y0 + py * dy
                    row_off = py * p_stride
                    for px_i in range(pw):
                        ix = x0 + px_i * dx
                        dst = (iy * width + ix) * spp
                        src = row_off + px_i * spp
                        pixels_ba[dst : dst + spp] = pass_unfilt[src : src + spp]
            pixels = pixels_ba
        else:
            pixels_l = [0] * (width * height * spp)
            for x0, y0, dx, dy in _ADAM7_PASSES:
                pw = (width - x0 + dx - 1) // dx if width > x0 else 0
                ph = (height - y0 + dy - 1) // dy if height > y0 else 0
                if pw <= 0 or ph <= 0:
                    continue
                p_stride = (pw * spp * bit_depth + 7) // 8
                pass_raw_len = ph * (1 + p_stride)
                pass_unfilt = _unfilter_scanlines(bytes(raw_mv[offset : offset + pass_raw_len]), pw, ph, spp, bit_depth)
                offset += pass_raw_len
                for py in range(ph):
                    iy = y0 + py * dy
                    samples = _unpack_samples(pass_unfilt[py * p_stride : (py + 1) * p_stride], pw, spp, bit_depth)
                    for px_i in range(pw):
                        ix = x0 + px_i * dx
                        dst = (iy * width + ix) * spp
                        src = px_i * spp
                        pixels_l[dst : dst + spp] = samples[src : src + spp]
            pixels = pixels_l

    return PNGImage(
        width=width,
        height=height,
        bit_depth=bit_depth,
        color_type=color_type,
        channels=spp,
        pixels=pixels,
        palette=palette,
        trns=trns,
    )


def _png_chunk(ctype: bytes, data: bytes) -> bytes:
    crc = zlib.crc32(ctype + data) & 0xFFFFFFFF
    return struct.pack(">I", len(data)) + ctype + data + struct.pack(">I", crc)


def encode_png_rgb8(
    width: int,
    height: int,
    rgb_bytes: bytes | bytearray,
    out_path: Path | str | None = None,
) -> bytes:
    """Pure-stdlib RGB8 PNG encoder (for test fixtures / selftests / Mock Trickplay)."""
    expected = width * height * 3
    if len(rgb_bytes) != expected:
        raise ValueError(f"Expected {expected} RGB bytes, got {len(rgb_bytes)}")
    stride = width * 3
    raw = bytearray(height * (1 + stride))
    mv = memoryview(rgb_bytes)
    for y in range(height):
        dst = y * (1 + stride)
        raw[dst] = 0
        raw[dst + 1 : dst + 1 + stride] = mv[y * stride : (y + 1) * stride]

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    compressed = zlib.compress(bytes(raw), level=6)
    png_bytes = (
        PNG_SIGNATURE
        + _png_chunk(b"IHDR", ihdr)
        + _png_chunk(b"IDAT", compressed)
        + _png_chunk(b"IEND", b"")
    )
    if out_path is not None:
        p = Path(out_path)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(png_bytes)
    return png_bytes


def compute_comb_metric(png_path: Path | str, step: int = 2) -> dict[str, Any]:
    """Compute 3-tap vertical combing energy, ratio, and alternating-line deviation."""
    w, h, rgb = decode_png(png_path).to_rgb8()
    if h < 3 or w < 1:
        raise ValueError(f"Image too small for comb metric: {w}x{h}")

    # Compute BT.709 luma rows sampled at horizontal step
    xs = range(0, w, step)
    luma_rows: list[list[float]] = []
    for y in range(h):
        base = y * w * 3
        row = [0.2126 * rgb[base + x * 3] + 0.7152 * rgb[base + x * 3 + 1] + 0.0722 * rgb[base + x * 3 + 2] for x in xs]
        luma_rows.append(row)

    nx = len(luma_rows[0])
    total_samples = (h - 2) * nx
    sum_p = 0.0
    comb_hits = 0
    alt_sum = 0.0
    alt_count = 0

    for y in range(1, h - 1):
        prev_r = luma_rows[y - 1]
        cur_r = luma_rows[y]
        next_r = luma_rows[y + 1]
        for xi in range(nx):
            c = cur_r[xi]
            u = prev_r[xi]
            d = next_r[xi]
            prod = (c - u) * (c - d)
            if prod > 0.0:
                sum_p += prod
                if prod > 400.0:
                    comb_hits += 1
            if abs(u - d) < 20.0:
                alt_sum += abs(c - 0.5 * (u + d))
                alt_count += 1

    comb_energy = sum_p / total_samples if total_samples else 0.0
    comb_ratio = comb_hits / total_samples if total_samples else 0.0
    alt_line_diff = alt_sum / alt_count if alt_count else 0.0

    is_deinterlaced = comb_energy < 35.0 and comb_ratio < 0.004 and alt_line_diff < 1.5
    has_combing = comb_energy >= 80.0 or comb_ratio >= 0.01

    return {
        "width": w,
        "height": h,
        "comb_energy": round(comb_energy, 4),
        "comb_ratio": round(comb_ratio, 6),
        "alt_line_diff": round(alt_line_diff, 4),
        "is_deinterlaced": is_deinterlaced,
        "has_combing": has_combing,
    }


def measure_black_bars(
    png_path: Path | str,
    luma_threshold: float = 22.0,
    uniformity_tol: float = 0.98,
) -> dict[str, Any]:
    """Measure uniform black bars from top, bottom, left, and right edges."""
    w, h, rgb = decode_png(png_path).to_rgb8()
    if w <= 0 or h <= 0:
        raise ValueError(f"Invalid PNG dimensions: {w}x{h}")

    def is_black_row(y: int) -> bool:
        base = y * w * 3
        dark = 0
        max_l = 0.0
        for x in range(w):
            i = base + x * 3
            luma = 0.2126 * rgb[i] + 0.7152 * rgb[i + 1] + 0.0722 * rgb[i + 2]
            if luma <= luma_threshold:
                dark += 1
            if luma > max_l:
                max_l = luma
        return (dark / w) >= uniformity_tol and max_l <= 28.0

    def is_black_col(x: int) -> bool:
        dark = 0
        max_l = 0.0
        for y in range(h):
            i = (y * w + x) * 3
            luma = 0.2126 * rgb[i] + 0.7152 * rgb[i + 1] + 0.0722 * rgb[i + 2]
            if luma <= luma_threshold:
                dark += 1
            if luma > max_l:
                max_l = luma
        return (dark / h) >= uniformity_tol and max_l <= 28.0

    top_px = 0
    while top_px < h and is_black_row(top_px):
        top_px += 1

    bottom_px = 0
    while bottom_px < (h - top_px) and is_black_row(h - 1 - bottom_px):
        bottom_px += 1

    left_px = 0
    while left_px < w and is_black_col(left_px):
        left_px += 1

    right_px = 0
    while right_px < (w - left_px) and is_black_col(w - 1 - right_px):
        right_px += 1

    return {
        "width": w,
        "height": h,
        "top": top_px,
        "bottom": bottom_px,
        "left": left_px,
        "right": right_px,
        "content_box": (left_px, top_px, w - right_px, h - bottom_px),
        "black_bar_ratio": (top_px + bottom_px) / h,
        "horizontal_bar_ratio": (left_px + right_px) / w,
    }


def find_subtitle_bands(
    png_path: Path | str,
    region_y_frac: tuple[float, float] = (0.45, 1.0),
    luma_threshold: float = 160.0,
    min_active_cols: int = 12,
    min_band_height: int = 8,
    merge_gap: int = 4,
) -> dict[str, Any]:
    """Detect horizontal bright subtitle/danmaku bands and compute vertical separation."""
    w, h, rgb = decode_png(png_path).to_rgb8()
    y_start = max(0, int(round(h * region_y_frac[0])))
    y_end = min(h, int(round(h * region_y_frac[1])))

    active_rows: list[tuple[int, int, int, int, float]] = []
    for y in range(y_start, y_end):
        base = y * w * 3
        cnt = 0
        x0 = w
        x1 = -1
        sum_val = 0.0
        for x in range(w):
            i = base + x * 3
            m = max(rgb[i], rgb[i + 1], rgb[i + 2])
            if m >= luma_threshold:
                cnt += 1
                sum_val += m
                if x < x0:
                    x0 = x
                if x > x1:
                    x1 = x
        if cnt >= min_active_cols:
            active_rows.append((y, cnt, x0, x1, sum_val))

    bands: list[dict[str, Any]] = []
    if active_rows:
        cur_y0, cur_cnt, cur_x0, cur_x1, cur_sum = active_rows[0]
        cur_y1 = cur_y0
        for y, cnt, x0, x1, sum_val in active_rows[1:]:
            if y - cur_y1 - 1 <= merge_gap:
                cur_y1 = y
                cur_cnt += cnt
                cur_x0 = min(cur_x0, x0)
                cur_x1 = max(cur_x1, x1)
                cur_sum += sum_val
            else:
                if cur_y1 - cur_y0 + 1 >= min_band_height:
                    bands.append(
                        {
                            "y0": cur_y0,
                            "y1": cur_y1,
                            "height": cur_y1 - cur_y0 + 1,
                            "x0": cur_x0,
                            "x1": cur_x1,
                            "pixel_count": cur_cnt,
                            "mean_luma": round(cur_sum / max(cur_cnt, 1), 2),
                        }
                    )
                cur_y0, cur_y1, cur_cnt, cur_x0, cur_x1, cur_sum = y, y, cnt, x0, x1, sum_val
        if cur_y1 - cur_y0 + 1 >= min_band_height:
            bands.append(
                {
                    "y0": cur_y0,
                    "y1": cur_y1,
                    "height": cur_y1 - cur_y0 + 1,
                    "x0": cur_x0,
                    "x1": cur_x1,
                    "pixel_count": cur_cnt,
                    "mean_luma": round(cur_sum / max(cur_cnt, 1), 2),
                }
            )

    gap_px: int | None = None
    has_separated_dual = False
    if len(bands) >= 2:
        upper, lower = bands[-2], bands[-1]
        gap_px = lower["y0"] - upper["y1"] - 1
        has_separated_dual = gap_px >= 4 and upper["height"] >= 10 and lower["height"] >= 10

    return {
        "width": w,
        "height": h,
        "bands": bands,
        "band_count": len(bands),
        "gap_px": gap_px,
        "has_separated_dual_bands": has_separated_dual,
    }


def measure_color_swaps(
    png_path: Path | str,
    roi: tuple[float, float, float, float] | None = None,
) -> dict[str, Any]:
    """Measure center ROI RGB means and dominant channel for 3D LUT / color swap checks."""
    w, h, rgb = decode_png(png_path).to_rgb8()
    x0f, y0f, x1f, y1f = roi or (0.25, 0.25, 0.75, 0.75)
    x0 = max(0, min(w - 1, int(round(w * x0f))))
    x1 = max(x0 + 1, min(w, int(round(w * x1f))))
    y0 = max(0, min(h - 1, int(round(h * y0f))))
    y1 = max(y0 + 1, min(h, int(round(h * y1f))))

    sum_r = sum_g = sum_b = 0
    n = 0
    for y in range(y0, y1):
        base = y * w * 3
        for x in range(x0, x1):
            i = base + x * 3
            sum_r += rgb[i]
            sum_g += rgb[i + 1]
            sum_b += rgb[i + 2]
            n += 1

    r255 = sum_r / max(n, 1)
    g255 = sum_g / max(n, 1)
    b255 = sum_b / max(n, 1)
    r = r255 / 255.0
    g = g255 / 255.0
    b = b255 / 255.0

    if r > 0.70 and g < 0.15 and b < 0.15:
        dominant = "R"
    elif g > 0.70 and r < 0.15 and b < 0.15:
        dominant = "G"
    elif b > 0.70 and r < 0.15 and g < 0.15:
        dominant = "B"
    elif max(r, g, b) - min(r, g, b) > 0.15:
        if r >= g and r >= b:
            dominant = "R"
        elif g >= r and g >= b:
            dominant = "G"
        else:
            dominant = "B"
    else:
        dominant = "NEUTRAL"

    return {
        "width": w,
        "height": h,
        "roi": (x0, y0, x1, y1),
        "r": round(r, 4),
        "g": round(g, 4),
        "b": round(b, 4),
        "rgb_255": (round(r255, 2), round(g255, 2), round(b255, 2)),
        "dominant": dominant,
        "rb_ratio": round((r - b) / max(r + b, 1e-6), 4),
    }


def _goertzel_amp(samples: list[float], sample_rate: int, freq: float) -> float:
    n = len(samples)
    if n == 0 or sample_rate <= 0:
        return 0.0
    w = 2.0 * math.pi * freq / sample_rate
    coeff = 2.0 * math.cos(w)
    s1 = s2 = 0.0
    for v in samples:
        s0 = v + coeff * s1 - s2
        s2 = s1
        s1 = s0
    p = s1 * s1 + s2 * s2 - coeff * s1 * s2
    return 2.0 * math.sqrt(max(p, 0.0)) / n


def _to_db(amp: float, ref: float = 0.0625) -> float:
    return 20.0 * math.log10(max(amp / max(ref, 1e-12), 1e-9))


def read_wav_chunks(wav_path: Path | str) -> tuple[int, int, list[list[float]]]:
    """Parse RIFF WAV by scanning fmt and data chunks (supports float32 and PCM16)."""
    raw = Path(wav_path).read_bytes()
    if len(raw) < 12 or raw[:4] != b"RIFF" or raw[8:12] != b"WAVE":
        raise ValueError(f"Invalid WAV RIFF/WAVE header: {wav_path}")

    pos = 12
    audio_format = None
    channels = None
    sample_rate = None
    bits_per_sample = None
    data_bytes = None

    while pos + 8 <= len(raw):
        cid = raw[pos : pos + 4]
        clen = struct.unpack("<I", raw[pos + 4 : pos + 8])[0]
        pos += 8
        cdata = raw[pos : pos + clen]
        pos += clen + (clen & 1)  # word-aligned padding

        if cid == b"fmt ":
            if len(cdata) < 16:
                raise ValueError("Truncated WAV fmt chunk")
            audio_format, channels, sample_rate, _, _, bits_per_sample = struct.unpack("<HHIIHH", cdata[:16])
        elif cid == b"data":
            data_bytes = cdata
            if audio_format is not None:
                break

    if audio_format is None or channels is None or sample_rate is None or bits_per_sample is None or data_bytes is None:
        raise ValueError(f"WAV missing fmt or data chunk: {wav_path}")
    if channels <= 0 or sample_rate <= 0:
        raise ValueError(f"Invalid WAV geometry: channels={channels}, sr={sample_rate}")

    if audio_format == 3 and bits_per_sample == 32:
        n_frames = len(data_bytes) // (4 * channels)
        interleaved = struct.unpack(f"<{n_frames * channels}f", data_bytes[: n_frames * channels * 4])
    elif audio_format == 1 and bits_per_sample == 16:
        n_frames = len(data_bytes) // (2 * channels)
        raw_i16 = struct.unpack(f"<{n_frames * channels}h", data_bytes[: n_frames * channels * 2])
        interleaved = tuple(v / 32768.0 for v in raw_i16)
    else:
        raise ValueError(f"Unsupported WAV format={audio_format} bits={bits_per_sample}")

    per_channel = [list(interleaved[c::channels]) for c in range(channels)]
    return sample_rate, channels, per_channel


def analyze_wav_goertzel(
    wav_path: Path | str,
    expected_freqs: dict[str, float] | None = None,
    expected_beeps: list[float] | None = None,
    beep_tolerance_ms: float = 40.0,
) -> dict[str, Any]:
    """Analyze float32/PCM16 WAV + .wav.json sidecar for channel routing, clipping, and AV sync."""
    wp = Path(wav_path)
    sr, n_out, per_channel = read_wav_chunks(wp)
    sidecar_path = wp.with_suffix(".wav.json")
    meta: dict[str, Any] = json.loads(sidecar_path.read_text(encoding="utf-8")) if sidecar_path.exists() else {}

    labels: list[str] = list(meta.get("labels") or [f"CH{i}" for i in range(n_out)])
    while len(labels) < n_out:
        labels.append(f"CH{len(labels)}")

    n_samples = len(per_channel[0]) if per_channel else 0
    win_start = min(n_samples // 3, sr // 2)
    win_len = min(sr, max(n_samples - win_start, 0))
    seg = [ch[win_start : win_start + win_len] for ch in per_channel]

    clipping_channels: list[str] = []
    for i in range(n_out):
        peak = max((abs(v) for v in seg[i]), default=0.0)
        if peak >= 0.999:
            clipping_channels.append(labels[i])

    # Evaluate requested frequencies or standard frequencies
    probe_freqs = list(expected_freqs.items()) if expected_freqs else list(STANDARD_TONE_FREQS.items())
    channel_levels: dict[str, dict[str, float]] = {}
    problems: list[str] = []

    for i in range(n_out):
        lbl = labels[i]
        levels_for_ch: dict[str, float] = {}
        for f_name, f_hz in probe_freqs:
            amp = _goertzel_amp(seg[i], sr, float(f_hz))
            levels_for_ch[f_name] = round(_to_db(amp), 2)
        channel_levels[lbl] = levels_for_ch

    if expected_freqs:
        for want_lbl, want_hz in expected_freqs.items():
            if want_lbl not in labels:
                problems.append(f"Missing expected output channel {want_lbl} in {labels}")
                continue
            amps_by_ch = {
                labels[i]: _goertzel_amp(seg[i], sr, float(want_hz)) for i in range(n_out)
            }
            best_ch = max(amps_by_ch, key=lambda k: amps_by_ch[k])
            want_amp = amps_by_ch.get(want_lbl, 0.0)
            if want_amp < 0.005:
                problems.append(f"Channel {want_lbl} ({want_hz}Hz) silent/attenuated (amp={want_amp:.5f})")
            elif best_ch != want_lbl and amps_by_ch[best_ch] > want_amp * 1.4:
                problems.append(
                    f"Tone {want_hz}Hz expected on {want_lbl}, routed to {best_ch} "
                    f"({amps_by_ch[best_ch]:.4f} vs {want_amp:.4f})"
                )
            for other_lbl, other_amp in amps_by_ch.items():
                if other_lbl != want_lbl and want_amp > 0:
                    xtalk_db = 20.0 * math.log10(max(other_amp / want_amp, 1e-9))
                    if xtalk_db > -25.0 and best_ch == want_lbl:
                        problems.append(f"Crosstalk from {want_lbl} ({want_hz}Hz) to {other_lbl}: {xtalk_db:.1f} dB")

    if clipping_channels:
        problems.append(f"Clipping detected on channels: {clipping_channels}")

    beep_result: dict[str, Any] | None = None
    if expected_beeps is not None:
        x = per_channel[0] if per_channel else []
        win = max(1, sr // 1000)
        onsets_samples: list[int] = []
        quiet = 1000
        for i in range(0, max(0, len(x) - win), win):
            peak = max(abs(v) for v in x[i : i + win])
            if peak > 0.15:
                if quiet >= 100:
                    exact = next((k for k in range(i, i + win) if abs(x[k]) > 0.05), i)
                    onsets_samples.append(exact)
                quiet = 0
            else:
                quiet += 1

        segs = meta.get("segments") or []

        def to_media_time(sample_idx: int) -> float:
            if not segs:
                return sample_idx / sr
            best = None
            for pts, start_idx in segs:
                if start_idx <= sample_idx:
                    best = (float(pts), int(start_idx))
                else:
                    break
            if best is None:
                return sample_idx / sr
            return best[0] + (sample_idx - best[1]) / sr

        detected_times = [to_media_time(s) for s in onsets_samples]
        errors_ms: list[float] = []
        missing_beeps: list[float] = []
        for target_t in expected_beeps:
            nearest = min(detected_times, key=lambda d: abs(d - target_t), default=None)
            if nearest is None or abs(nearest - target_t) > 0.3:
                missing_beeps.append(target_t)
                problems.append(f"Expected beep at {target_t:.3f}s not found (detected={detected_times})")
            else:
                err_ms = (nearest - target_t) * 1000.0
                errors_ms.append(round(err_ms, 2))
                if abs(err_ms) > beep_tolerance_ms:
                    problems.append(
                        f"Beep at {target_t:.3f}s offset {err_ms:+.1f}ms exceeds +/-{beep_tolerance_ms}ms"
                    )

        max_abs_err = max((abs(e) for e in errors_ms), default=0.0)
        beep_result = {
            "expected": list(expected_beeps),
            "detected": [round(t, 4) for t in detected_times],
            "errors_ms": errors_ms,
            "missing": missing_beeps,
            "max_abs_error_ms": max_abs_err,
            "sync_ok": len(missing_beeps) == 0 and max_abs_err <= beep_tolerance_ms,
        }

    return {
        "sample_rate": sr,
        "channels": n_out,
        "labels": labels,
        "duration_s": round(n_samples / sr, 4),
        "clipping_channels": clipping_channels,
        "channel_levels_db": channel_levels,
        "av_sync": beep_result,
        "problems": problems,
        "passed": len(problems) == 0,
    }


def query_sqlite_readonly(db_path: Path | str, sql: str, params: tuple[Any, ...] = ()) -> list[dict[str, Any]]:
    """Execute a read-only SQLite query using URI mode=ro."""
    normalized = sql.lstrip().upper()
    if not (
        normalized.startswith("SELECT")
        or normalized.startswith("PRAGMA")
        or normalized.startswith("WITH")
        or normalized.startswith("EXPLAIN")
    ):
        raise ValueError(f"Only read-only SQL queries are permitted, got: {sql!r}")
    p = Path(db_path).resolve()
    if not p.exists():
        raise FileNotFoundError(f"SQLite database not found: {p}")
    uri = p.as_uri() + "?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=5.0)
    conn.row_factory = sqlite3.Row
    try:
        cur = conn.execute(sql, params)
        return [dict(row) for row in cur.fetchall()]
    finally:
        conn.close()


def list_sqlite_tables(db_path: Path | str) -> list[str]:
    rows = query_sqlite_readonly(
        db_path,
        "SELECT name FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' ORDER BY name",
    )
    return [str(r["name"]) for r in rows]


_LAUNCH_LOG_RE = re.compile(r"^(\S+)\s+pid=(\d+)\s+\+(\d+)ms\s+(\S+)(?:\s+(.*))?$")


def parse_launch_log(log_path: Path | str, start_offset: int = 0) -> list[dict[str, Any]]:
    """Parse ~/Library/Logs/FreeFuse/launch.log starting from byte offset."""
    p = Path(log_path)
    if not p.exists():
        return []
    with p.open("rb") as fh:
        if start_offset > 0:
            fh.seek(start_offset)
        text = fh.read().decode("utf-8", errors="replace")

    events: list[dict[str, Any]] = []
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        m = _LAUNCH_LOG_RE.match(line)
        if not m:
            events.append({"raw": line, "event": "unparsed", "detail": line})
            continue
        events.append(
            {
                "timestamp": m.group(1),
                "pid": int(m.group(2)),
                "elapsed_ms": int(m.group(3)),
                "event": m.group(4),
                "detail": (m.group(5) or "").strip(),
                "raw": line,
            }
        )
    return events


def extract_audio_output_json(events: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Extract JSON payloads from `audio-output <JSON>` launch log events."""
    out: list[dict[str, Any]] = []
    for ev in events:
        if ev.get("event") == "audio-output" and ev.get("detail"):
            try:
                out.append(json.loads(ev["detail"]))
            except json.JSONDecodeError:
                continue
    return out


def compute_cold_start_metrics(events: list[dict[str, Any]]) -> dict[str, Any]:
    """Summarize cold-start timing and frame drop/presented metrics from launch.log events."""
    did_finish = next((e for e in events if e.get("event") == "did-finish-launching"), None)
    first_frame = next((e for e in events if e.get("event") == "first-frame"), None)

    presented: int | None = None
    dropped: int | None = None
    for ev in events:
        detail = ev.get("detail") or ""
        m_pres = re.search(r"presented=(\d+)", detail)
        m_drop = re.search(r"dropped=(\d+)", detail)
        if m_pres:
            presented = int(m_pres.group(1))
        if m_drop:
            dropped = int(m_drop.group(1))

    delta_ms = None
    if did_finish and first_frame and "elapsed_ms" in did_finish and "elapsed_ms" in first_frame:
        delta_ms = first_frame["elapsed_ms"] - did_finish["elapsed_ms"]

    return {
        "did_finish_launching_ms": did_finish.get("elapsed_ms") if did_finish else None,
        "first_frame_ms": first_frame.get("elapsed_ms") if first_frame else None,
        "launch_to_first_frame_ms": delta_ms,
        "presented_frames": presented,
        "dropped_frames": dropped,
        "event_count": len(events),
    }
