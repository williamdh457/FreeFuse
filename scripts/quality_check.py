#!/usr/bin/env python3
"""画面颜色 / 声道正确性自动考试（离线，只用本机 ffmpeg 生成测试片，不下载、不联网）。

  scripts/quality_check.sh            生成测试片（已存在则跳过）并跑全部考试
  scripts/quality_check.sh --video    只考画面
  scripts/quality_check.sh --audio    只考声音
  scripts/quality_check.sh --hdr      HDR 亮度跟屏幕 / 高光不裁切（见 quality_hdr.py）
  scripts/quality_check.sh --regen    重新生成测试片

测试片放在 Samples/Quality/，报告在 .build/quality/report.json 和 report.txt（中文汇总）。
判卷原理：
  画面 —— 测试片里每个色块的标准值是用公式算出来的；内核抽帧后取色块中心，和标准值算色差 ΔE2000。
  声音 —— 每个声道放不同频率的正弦音；内核实际输出的 PCM 录下来，逐声道测每个频率的能量，
          检查声道数、每个声音是否落在对应声道、音量是否正确、有没有串到别的声道。
"""
import argparse
import cmath
import json
import math
import pathlib
import struct
import subprocess
import sys
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
FFMPEG = '/opt/homebrew/bin/ffmpeg'
SAMPLES = ROOT / 'Samples' / 'Quality'

# ---------------------------------------------------------------- colour math

MATRIX = {'bt601': (0.299, 0.114), 'bt709': (0.2126, 0.0722), 'bt2020': (0.2627, 0.0593)}
# linear BT.709 RGB -> linear BT.2020 RGB (ITU-R BT.2087)
M709_2020 = ((0.6274, 0.3293, 0.0433), (0.0691, 0.9195, 0.0114), (0.0164, 0.0880, 0.8956))


def mat(m, v):
    return tuple(sum(m[r][c] * v[c] for c in range(3)) for r in range(3))


def pq_oetf(nits):
    m1, m2, c1, c2, c3 = 0.1593017578125, 78.84375, 0.8359375, 18.8515625, 18.6875
    y = max(nits, 0) / 10000
    return ((c1 + c2 * y ** m1) / (1 + c3 * y ** m1)) ** m2


def hlg_oetf(e):
    a, b, c = 0.17883277, 0.28466892, 0.55991073
    e = max(e, 0)
    return math.sqrt(3 * e) if e <= 1 / 12 else a * math.log(12 * e - b) + c


def encode_patch(rgb709, v):
    """Gamma-coded BT.709 R'G'B' (0-1) -> (Y, Cb, Cr) integer code values for variant v."""
    lin = tuple(c ** 2.4 for c in rgb709)  # BT.1886 display light
    if v['transfer'] == 'pq':
        lin = mat(M709_2020, lin)
        rgb = tuple(pq_oetf(c * 203) for c in lin)  # BT.2408 reference white = 203 nits
    elif v['transfer'] == 'hlg':
        lin = mat(M709_2020, lin)
        rgb = tuple(hlg_oetf((c * 203 / 1000) ** (1 / 1.2)) for c in lin)  # approx. inverse OOTF, 1000-nit system
    elif v['primaries'] == 'bt2020':
        # 与 ColorSync 的 ITU-R 709/2020 描述文件同一条 BT.709 OETF 曲线，换算可逆
        def inv709(e): return e / 4.5 if e < 0.081 else ((e + 0.099) / 1.099) ** (1 / 0.45)
        def oetf709(l): return 4.5 * l if l < 0.018 else 1.099 * l ** 0.45 - 0.099
        rgb = tuple(oetf709(max(c, 0)) for c in mat(M709_2020, tuple(inv709(c) for c in rgb709)))
    else:
        rgb = rgb709
    kr, kb = MATRIX[v['matrix']]
    y = kr * rgb[0] + (1 - kr - kb) * rgb[1] + kb * rgb[2]
    cb = (rgb[2] - y) / (2 * (1 - kb))
    cr = (rgb[0] - y) / (2 * (1 - kr))
    bits = v['bits']; scale = 1 << (bits - 8); top = (1 << bits) - 1
    if v['range'] == 'full':
        out = (y * top, cb * top + (1 << (bits - 1)), cr * top + (1 << (bits - 1)))
    else:
        out = ((16 + 219 * y) * scale, (128 + 224 * cb) * scale, (128 + 224 * cr) * scale)
    return tuple(min(top, max(0, round(c))) for c in out)


def srgb_to_lab(rgb):
    lin = [((c + 0.055) / 1.055) ** 2.4 if c > 0.04045 else c / 12.92 for c in rgb]
    x = 0.4124 * lin[0] + 0.3576 * lin[1] + 0.1805 * lin[2]
    y = 0.2126 * lin[0] + 0.7152 * lin[1] + 0.0722 * lin[2]
    z = 0.0193 * lin[0] + 0.1192 * lin[1] + 0.9505 * lin[2]
    def f(t): return t ** (1 / 3) if t > 216 / 24389 else (24389 / 27 * t + 16) / 116
    fx, fy, fz = f(x / 0.95047), f(y), f(z / 1.08883)
    return 116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz)


def delta_e2000(a, b):
    L1, a1, b1 = a; L2, a2, b2 = b
    C1, C2 = math.hypot(a1, b1), math.hypot(a2, b2)
    Cm = (C1 + C2) / 2
    G = 0.5 * (1 - math.sqrt(Cm ** 7 / (Cm ** 7 + 25 ** 7)))
    a1p, a2p = a1 * (1 + G), a2 * (1 + G)
    C1p, C2p = math.hypot(a1p, b1), math.hypot(a2p, b2)
    h1 = math.degrees(math.atan2(b1, a1p)) % 360; h2 = math.degrees(math.atan2(b2, a2p)) % 360
    dL, dC = L2 - L1, C2p - C1p
    dh = 0 if C1p * C2p == 0 else (h2 - h1 if abs(h2 - h1) <= 180 else h2 - h1 - 360 if h2 > h1 else h2 - h1 + 360)
    dH = 2 * math.sqrt(C1p * C2p) * math.sin(math.radians(dh / 2))
    Lm, Cmp = (L1 + L2) / 2, (C1p + C2p) / 2
    if C1p * C2p == 0: hm = h1 + h2
    elif abs(h1 - h2) <= 180: hm = (h1 + h2) / 2
    else: hm = (h1 + h2 + 360) / 2 if h1 + h2 < 360 else (h1 + h2 - 360) / 2
    T = 1 - 0.17 * math.cos(math.radians(hm - 30)) + 0.24 * math.cos(math.radians(2 * hm)) + 0.32 * math.cos(math.radians(3 * hm + 6)) - 0.2 * math.cos(math.radians(4 * hm - 63))
    SL = 1 + 0.015 * (Lm - 50) ** 2 / math.sqrt(20 + (Lm - 50) ** 2)
    SC, SH = 1 + 0.045 * Cmp, 1 + 0.015 * Cmp * T
    RT = -2 * math.sqrt(Cmp ** 7 / (Cmp ** 7 + 25 ** 7)) * math.sin(math.radians(60 * math.exp(-((hm - 275) / 25) ** 2)))
    return math.sqrt((dL / SL) ** 2 + (dC / SC) ** 2 + (dH / SH) ** 2 + RT * (dC / SC) * (dH / SH))


# ---------------------------------------------------------------- video test set

PATCH_ROWS = [
    [('红', (.75, 0, 0)), ('绿', (0, .75, 0)), ('蓝', (0, 0, .75)), ('青', (0, .75, .75)), ('品红', (.75, 0, .75)), ('黄', (.75, .75, 0))],
    [('肤色', (.76, .57, .45)), ('天空', (.36, .48, .62)), ('树叶', (.35, .42, .26)), ('白', (1, 1, 1)), ('黑', (0, 0, 0)), ('中灰', (.46, .46, .46))],
    [(f'灰{i * 10}%', (i / 10,) * 3) for i in range(11)],
]

VIDEO_VARIANTS = [
    # name, codec, size, bits, matrix, primaries, transfer, range, tagged, 说明
    dict(name='h264_709_limited', codec='h264', size=(1280, 720), bits=8, matrix='bt709', primaries='bt709', transfer='bt709', range='limited', tagged=True, note='最常见：高清 BT.709 有限范围'),
    dict(name='h264_709_full', codec='h264', size=(1280, 720), bits=8, matrix='bt709', primaries='bt709', transfer='bt709', range='full', tagged=True, note='全范围（录屏/手机常见）'),
    dict(name='h264_601_sd', codec='h264', size=(720, 480), bits=8, matrix='bt601', primaries='bt709', transfer='bt709', range='limited', tagged=True, note='标清 BT.601'),
    dict(name='h264_untagged_hd', codec='h264', size=(1280, 720), bits=8, matrix='bt709', primaries='bt709', transfer='bt709', range='limited', tagged=False, note='高清无色彩标签（应按 709 猜）'),
    dict(name='h264_untagged_sd', codec='h264', size=(720, 480), bits=8, matrix='bt601', primaries='bt709', transfer='bt709', range='limited', tagged=False, note='标清无色彩标签（应按 601 猜）'),
    dict(name='h264_10bit_709', codec='h264', size=(1280, 720), bits=10, matrix='bt709', primaries='bt709', transfer='bt709', range='limited', tagged=True, note='H.264 10bit（硬解不支持，应走软解）'),
    dict(name='hevc_10bit_709', codec='hevc', size=(1280, 720), bits=10, matrix='bt709', primaries='bt709', transfer='bt709', range='limited', tagged=True, note='HEVC 10bit SDR'),
    dict(name='hevc_10bit_2020_sdr', codec='hevc', size=(1280, 720), bits=10, matrix='bt2020', primaries='bt2020', transfer='bt709', range='limited', tagged=True, note='BT.2020 广色域 SDR（需色域转换）'),
    dict(name='hevc_hdr10_pq', codec='hevc', size=(1280, 720), bits=10, matrix='bt2020', primaries='bt2020', transfer='pq', range='limited', tagged=True, note='HDR10（PQ），在 SDR 屏上色调映射'),
    dict(name='hevc_hlg', codec='hevc', size=(1280, 720), bits=10, matrix='bt2020', primaries='bt2020', transfer='hlg', range='limited', tagged=True, note='HLG，在 SDR 屏上色调映射'),
]

# 更多编码格式（老格式/网页格式/剪辑格式），全部用高质量参数，便于按色块判颜色
OTHER_CODECS = {
    'mpeg2': ['-c:v', 'mpeg2video', '-q:v', '1', '-pix_fmt', 'yuv420p'],
    'mpeg4': ['-c:v', 'mpeg4', '-q:v', '1', '-pix_fmt', 'yuv420p'],
    'vp9': ['-c:v', 'libvpx-vp9', '-crf', '4', '-b:v', '0', '-row-mt', '1', '-deadline', 'good', '-cpu-used', '4', '-pix_fmt', 'yuv420p'],
    'av1': ['-c:v', 'libsvtav1', '-crf', '8', '-preset', '8', '-pix_fmt', 'yuv420p'],
    'prores': ['-c:v', 'prores_ks', '-profile:v', '3', '-pix_fmt', 'yuv422p10le'],
    'mjpeg': ['-c:v', 'mjpeg', '-q:v', '1', '-pix_fmt', 'yuvj420p'],
    'ffv1': ['-c:v', 'ffv1', '-pix_fmt', 'yuv420p'],
    'wmv2': ['-c:v', 'wmv2', '-q:v', '1', '-pix_fmt', 'yuv420p'],
}
for _codec, _note in (('mpeg2', 'MPEG-2（DVD/电视录制）'), ('mpeg4', 'MPEG-4 Part 2（老 AVI/Xvid）'), ('vp9', 'VP9（网页视频）'), ('av1', 'AV1（新一代网页视频）'),
                      ('prores', 'ProRes 422 HQ 10bit（剪辑母版）'), ('mjpeg', 'Motion JPEG 全范围（相机）'), ('ffv1', 'FFV1 无损'), ('wmv2', 'WMV8（Windows 老格式）')):
    VIDEO_VARIANTS.append(dict(name=f'{_codec}_601' if _codec == 'mjpeg' else f'{_codec}_709', codec=_codec, size=(1280, 720), bits=10 if _codec == 'prores' else 8, matrix='bt601' if _codec == 'mjpeg' else 'bt709', primaries='bt709',
                               transfer='bt709', range='full' if _codec == 'mjpeg' else 'limited', tagged=True, note=_note))

FF_TAG = {'bt601': 'smpte170m', 'bt709': 'bt709', 'bt2020': 'bt2020nc', 'pq': 'smpte2084', 'hlg': 'arib-std-b67'}


def patch_layout(w, h):
    """Yields (row, col, name, rgb, x0, y0, x1, y1)."""
    rh = h // len(PATCH_ROWS)
    for r, row in enumerate(PATCH_ROWS):
        cw = w // len(row)
        for c, (name, rgb) in enumerate(row):
            yield r, c, name, rgb, c * cw, r * rh, (c + 1) * cw if c < len(row) - 1 else w, (r + 1) * rh if r < len(PATCH_ROWS) - 1 else h


def make_video(v, out):
    w, h = v['size']; bits = v['bits']
    planes = [bytearray(w * h), bytearray((w // 2) * (h // 2)), bytearray((w // 2) * (h // 2))]
    if bits > 8: planes = [bytearray(len(p) * 2) for p in planes]
    fmt = '<H' if bits > 8 else 'B'; bpp = 2 if bits > 8 else 1
    for _, _, _, rgb, x0, y0, x1, y1 in patch_layout(w, h):
        yv, cb, cr = encode_patch(rgb, v)
        yb, cbb, crb = struct.pack(fmt, yv), struct.pack(fmt, cb), struct.pack(fmt, cr)
        for y in range(y0, y1):
            planes[0][(y * w + x0) * bpp:(y * w + x1) * bpp] = yb * (x1 - x0)
        for y in range(y0 // 2, y1 // 2):
            planes[1][(y * (w // 2) + x0 // 2) * bpp:(y * (w // 2) + x1 // 2) * bpp] = cbb * (x1 // 2 - x0 // 2)
            planes[2][(y * (w // 2) + x0 // 2) * bpp:(y * (w // 2) + x1 // 2) * bpp] = crb * (x1 // 2 - x0 // 2)
    raw = out.with_suffix('.yuv')
    raw.write_bytes(b''.join(planes))
    pix = 'yuv420p10le' if bits > 8 else 'yuv420p'
    if v['range'] == 'full' and bits == 8: pix_in = 'yuvj420p'
    else: pix_in = pix
    cmd = [FFMPEG, '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', pix_in, '-s', f'{w}x{h}', '-r', '24', '-stream_loop', '71', '-i', raw]
    if v['codec'] in OTHER_CODECS:
        cmd += OTHER_CODECS[v['codec']]
    elif v['codec'] == 'h264':
        cmd += ['-c:v', 'libx264', '-preset', 'medium', '-qp', '4', '-pix_fmt', pix_in, '-profile:v', 'high10' if bits > 8 else 'high']
    else:
        params = 'log-level=error'
        if v['transfer'] == 'pq': params += ':hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400'
        cmd += ['-c:v', 'libx265', '-preset', 'medium', '-x265-params', params + ':qp=4', '-pix_fmt', pix, '-tag:v', 'hvc1']
    if v['tagged']:
        # setparams 只给帧打标签、不改像素；否则新版 ffmpeg 会因输入/输出标签不同自动做色彩转换，测试片本身就被改了
        trc = FF_TAG.get(v['transfer'], 'bt709'); prim = 'bt2020' if v['primaries'] == 'bt2020' else FF_TAG[v['primaries']]
        tag_matrix = v.get('tag_matrix', v['matrix'])  # 自检用：像素按一种矩阵算，标签写另一种
        cmd += ['-vf', f"setparams=range={'pc' if v['range'] == 'full' else 'tv'}:color_primaries={prim}:color_trc={trc}:colorspace={FF_TAG[tag_matrix]}"]
        cmd += ['-colorspace', FF_TAG[tag_matrix], '-color_primaries', {'bt2020': 'bt2020'}.get(v['primaries'], FF_TAG[v['primaries']]),
                '-color_trc', FF_TAG.get(v['transfer'], 'bt709'), '-color_range', 'pc' if v['range'] == 'full' else 'tv']
    cmd += [out]
    subprocess.run([str(c) for c in cmd], check=True)
    raw.unlink()


def read_rgb(png):
    r = subprocess.run([FFMPEG, '-v', 'error', '-i', str(png), '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'], capture_output=True, check=True)
    probe = subprocess.run([FFMPEG, '-hide_banner', '-i', str(png)], capture_output=True, text=True).stderr
    import re
    m = re.search(r', (\d+)x(\d+)', probe)
    return int(m.group(1)), int(m.group(2)), r.stdout


def patch_mean(w, pixels, x0, y0, x1, y1):
    mx, my = (x1 - x0) // 4, (y1 - y0) // 4
    acc = [0, 0, 0]; n = 0
    for y in range(y0 + my, y1 - my, 2):
        base = (y * w) * 3
        for x in range(x0 + mx, x1 - mx, 2):
            i = base + x * 3
            acc[0] += pixels[i]; acc[1] += pixels[i + 1]; acc[2] += pixels[i + 2]; n += 1
    return tuple(a / n / 255 for a in acc)


def hue(rgb):
    lab = srgb_to_lab(rgb)
    return math.degrees(math.atan2(lab[2], lab[1])) % 360, math.hypot(lab[1], lab[2])


def judge_video(v, png):
    w, h, px = read_rgb(png)
    vw, vh = v['size']
    if (w, h) != (vw, vh): return {'status': 'fail', 'problems': [f'抽帧尺寸 {w}x{h} ≠ {vw}x{vh}']}
    hdr = v['transfer'] in ('pq', 'hlg')
    problems, warnings, patches = [], [], []
    grays = []
    for r, c, name, rgb, x0, y0, x1, y1 in patch_layout(w, h):
        got = patch_mean(w, px, x0, y0, x1, y1)
        de = delta_e2000(srgb_to_lab(rgb), srgb_to_lab(got))
        patches.append({'patch': name, 'expected': [round(x * 255) for x in rgb], 'got': [round(x * 255) for x in got], 'deltaE': round(de, 2)})
        if r == 2: grays.append((name, got))
        if not hdr:
            if de > 3: problems.append(f'{name} 色差 ΔE={de:.1f}（期望 {[round(x*255) for x in rgb]}，实际 {[round(x*255) for x in got]}）')
            elif de > 1.5: warnings.append(f'{name} 轻微色差 ΔE={de:.1f}')
        else:
            if r == 0:  # 饱和色：色相不能跑偏
                h0, _ = hue(rgb); h1, chroma = hue(got)
                dh = min(abs(h0 - h1), 360 - abs(h0 - h1))
                if chroma < 15: problems.append(f'{name} 几乎没颜色（色度 {chroma:.0f}），HDR 色调映射把颜色洗掉了')
                elif dh > 12: problems.append(f'{name} 色相偏了 {dh:.0f}°')
            if de > 12: warnings.append(f'{name} 与 SDR 参考差距较大 ΔE={de:.1f}（色调映射风格差异，需人工看一眼）')
    lum = [0.2126 * g[0] + 0.7152 * g[1] + 0.0722 * g[2] for _, g in grays]
    for i in range(1, len(lum)):
        if lum[i] <= lum[i - 1] + 0.004: problems.append(f'灰阶 {grays[i-1][0]}→{grays[i][0]} 没有变亮（暗部/亮部细节被压掉）')
    if lum[0] > 0.04: problems.append(f'黑色发灰（亮度 {lum[0]*255:.0f}/255）')
    if not hdr and lum[-1] < 0.96: problems.append(f'白色不够白（{lum[-1]*255:.0f}/255）')
    for name, g in grays:
        if max(g) - min(g) > 0.03: problems.append(f'{name} 不是中性灰，偏色 {[round(x*255) for x in g]}')
    return {'status': 'fail' if problems else ('warn' if warnings else 'pass'), 'problems': problems, 'warnings': warnings, 'patches': patches}


# ---------------------------------------------------------------- audio test set

FREQ = {'FL': 300, 'FR': 420, 'FC': 540, 'LFE': 60, 'BL': 660, 'BR': 780, 'SL': 900, 'SR': 1020}
LAYOUTS = {'stereo': ['FL', 'FR'], '2.1': ['FL', 'FR', 'LFE'], '5.1': ['FL', 'FR', 'FC', 'LFE', 'BL', 'BR'],
           '5.1(side)': ['FL', 'FR', 'FC', 'LFE', 'SL', 'SR'], '7.1': ['FL', 'FR', 'FC', 'LFE', 'BL', 'BR', 'SL', 'SR']}
CODECS = {  # codec: (ffmpeg args, max channels)
    'aac': (['-c:a', 'aac', '-b:a', '512k'], 8), 'ac3': (['-c:a', 'ac3', '-b:a', '640k'], 6), 'eac3': (['-c:a', 'eac3', '-b:a', '1024k'], 6),
    'dts': (['-c:a', 'dca', '-strict', '-2', '-b:a', '1509k'], 6), 'truehd': (['-c:a', 'truehd', '-strict', '-2'], 6),
    'flac': (['-c:a', 'flac'], 8), 'opus': (['-c:a', 'libopus', '-b:a', '512k', '-mapping_family', '1'], 8), 'pcm': (['-c:a', 'pcm_s24le'], 8),
}
# FFmpeg 声道 -> 内核输出（CoreAudio 标签）
LABEL_NAMES = {'FL': '左前', 'FR': '右前', 'FC': '中置', 'LFE': '低音', 'BL': '左后', 'BR': '右后', 'SL': '左环绕', 'SR': '右环绕'}


def expected_label(ch, layout, out_channels):
    if ch == 'FL': return 'L'
    if ch == 'FR': return 'R'
    if ch == 'FC': return 'C'
    if ch == 'LFE': return 'LFE'
    if ch in ('SL', 'SR'): return 'Ls' if ch == 'SL' else 'Rs'
    if ch in ('BL', 'BR'):
        if out_channels >= 7: return 'Rls' if ch == 'BL' else 'Rrs'
        return 'Ls' if ch == 'BL' else 'Rs'


def make_audio(layout, codec, out):
    chans = LAYOUTS[layout]
    cmd = [FFMPEG, '-v', 'error', '-y']
    for ch in chans: cmd += ['-f', 'lavfi', '-i', f'sine=frequency={FREQ[ch]}:sample_rate=48000:duration=5']
    mapping = '|'.join(f'{i}.0-{ch}' for i, ch in enumerate(chans))
    cmd += ['-filter_complex', f'join=inputs={len(chans)}:channel_layout={layout}:map={mapping},volume=0.5'] + CODECS[codec][0] + [str(out)]
    return subprocess.run(cmd, capture_output=True, text=True)


def make_multitrack(out):
    srcs = []
    for layout in ('stereo', '5.1(side)', '7.1'):
        chans = LAYOUTS[layout]
        for ch in chans: srcs += ['-f', 'lavfi', '-i', f'sine=frequency={FREQ[ch]}:sample_rate=48000:duration=5']
    graph, i = [], 0
    for t, layout in enumerate(('stereo', '5.1(side)', '7.1')):
        chans = LAYOUTS[layout]
        ins = ''.join(f'[{i + k}]' for k in range(len(chans)))
        graph.append(f'{ins}join=inputs={len(chans)}:channel_layout={layout}:map=' + '|'.join(f'{k}.0-{c}' for k, c in enumerate(chans)) + f',volume=0.5[a{t}]')
        i += len(chans)
    cmd = [FFMPEG, '-v', 'error', '-y'] + srcs + ['-filter_complex', ';'.join(graph), '-map', '[a0]', '-map', '[a1]', '-map', '[a2]',
           '-c:a:0', 'aac', '-b:a:0', '256k', '-c:a:1', 'ac3', '-b:a:1', '640k', '-c:a:2', 'flac',
           '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=chi', '-metadata:s:a:2', 'language=jpn', str(out)]
    subprocess.run(cmd, check=True)


def read_wav(path):
    b = path.read_bytes()
    ch, sr = struct.unpack('<HI', b[22:28])
    data = b[44:]
    n = len(data) // (4 * ch)
    samples = struct.unpack(f'<{n * ch}f', data[:n * ch * 4])
    return sr, ch, [samples[c::ch] for c in range(ch)]


def tone_level(x, sr, f):
    """Goertzel amplitude of frequency f (peak amplitude of a sine)."""
    n = len(x)
    if n == 0: return 0
    w = 2 * math.pi * f / sr; coeff = 2 * math.cos(w); s1 = s2 = 0.0
    for v in x:
        s0 = v + coeff * s1 - s2; s2 = s1; s1 = s0
    p = s1 * s1 + s2 * s2 - coeff * s1 * s2
    return 2 * math.sqrt(max(p, 0)) / n


def db(x): return 20 * math.log10(max(x, 1e-9))


def source_layout(clip, stream=0):
    r = subprocess.run(['/opt/homebrew/bin/ffprobe', '-v', 'error', '-select_streams', f'a:{stream}', '-show_entries', 'stream=channel_layout',
                        '-of', 'default=nw=1:nk=1', str(clip)], capture_output=True, text=True)
    return r.stdout.strip()


def reference_levels(clip, chans, stream, freqs, sr_hint=48000):
    """ffmpeg 自己解码同一文件，作为“标准答案”；返回每个源声道在其频率上的电平。"""
    r = subprocess.run([FFMPEG, '-v', 'error', '-i', str(clip), '-map', f'0:a:{stream}', '-t', '3', '-f', 'f32le', '-c:a', 'pcm_f32le', '-'],
                       capture_output=True, check=True)
    n = len(chans); total = len(r.stdout) // (4 * n)
    samples = struct.unpack(f'<{total * n}f', r.stdout[:total * n * 4])
    data = [samples[c::n] for c in range(n)]
    start = min(total // 3, sr_hint // 2)
    return {ch: tone_level(data[i][start:start + sr_hint], sr_hint, freqs[ch]) for i, ch in enumerate(chans)}


def judge_audio(chans, layout, wav, clip=None, stream=0):
    meta = json.loads(wav.with_suffix('.wav.json').read_text())
    freqs = {ch: FREQ[ch] for ch in chans}
    if clip is not None:
        actual = source_layout(clip, stream)
        if actual in LAYOUTS and actual != layout:
            if len(LAYOUTS[actual]) != len(chans):
                return {'status': 'skip', 'problems': [], 'warnings': [f'编码器没生成 {layout}（实际 {actual}），本项不考']}
            # 编码器把声道改了名（如后置→侧置）：同一位置的声音按新名字判
            freqs = {new: FREQ[old] for old, new in zip(chans, LAYOUTS[actual])}
            chans, layout = LAYOUTS[actual], actual
    ref_levels = reference_levels(clip, chans, stream, freqs) if clip is not None else {}
    if 'passthrough' in meta.get('audioInfo', ''):
        return {'status': 'warn', 'problems': [], 'warnings': ['当前设备走了直通（压缩音频原样送功放），无法录到 PCM，本项不考']}
    if meta['channels'] == 0 or meta['seconds'] < 1:
        return {'status': 'fail', 'problems': [f'没有录到声音（{meta["seconds"]:.1f} 秒），音频可能没解出来'], 'meta': meta}
    sr, n_out, data = read_wav(wav)
    labels = meta['labels']
    # 只分析中间 1 秒，避开开头/结尾的编码器延迟和淡入
    start = min(len(data[0]) // 3, sr // 2); seg = [d[start:start + sr] for d in data]
    problems, warnings, detail = [], [], []
    src_n = len(chans)
    if n_out < src_n and not (src_n == 3 and n_out == 4):
        problems.append(f'声道数变少：片源 {src_n} 声道，内核只输出 {n_out} 声道 {labels}')
    ref = 0.0625  # lavfi sine 默认峰值 1/8，再 volume=0.5 → 1/16（-24 dBFS）
    for ch in chans:
        f = freqs[ch]; want = expected_label(ch, layout, n_out)
        levels = {labels[i]: tone_level(seg[i], sr, f) for i in range(n_out)}
        best = max(levels, key=levels.get)
        lvl = levels.get(want, 0)
        entry = {'source': ch, 'freq': f, 'expected': want, 'loudest': best, 'levels_db': {k: round(db(v / ref), 1) for k, v in levels.items()}}
        detail.append(entry)
        name = LABEL_NAMES[ch]
        if want not in levels:
            problems.append(f'{name}({ch}) 应该输出到 {want}，但内核输出里没有这个声道 {labels}')
            continue
        # 标准答案：ffmpeg 自己解码出来的电平（包含编码器本身的误差）；没有时用理论值
        expect = ref_levels.get(ch, ref)
        entry['reference_db'] = round(db(expect / ref), 1)
        diff = db(lvl / max(expect, 1e-9))
        if best != want and levels[best] > lvl * 1.4:
            problems.append(f'{name}({ch}) 的声音跑到了 {best}（应在 {want}）')
        elif diff < -1.5:
            problems.append(f'{name}({ch}) 比 ffmpeg 标准解码小 {-diff:.1f} dB（丢失或被衰减）')
        elif diff > 1.5:
            problems.append(f'{name}({ch}) 比 ffmpeg 标准解码大 {diff:.1f} dB（可能爆音）')
        leaks = [k for k, v in levels.items() if k != want and db(v / max(lvl, 1e-9)) > -25]
        if leaks and best == want: warnings.append(f'{name}({ch}) 串到了 {"/".join(leaks)}')
    for i in range(n_out):
        peak = max(abs(v) for v in seg[i]) if seg[i] else 0
        if peak >= 0.999: problems.append(f'{labels[i]} 声道削波（爆音）')
    return {'status': 'fail' if problems else ('warn' if warnings else 'pass'), 'problems': problems, 'warnings': warnings,
            'output': {'channels': n_out, 'labels': labels, 'audioInfo': meta['audioInfo']}, 'channels': detail}


# ---------------------------------------------------------------- runner

def run_cli(binary, args, timeout=40):
    try:
        r = subprocess.run([str(binary)] + [str(a) for a in args], cwd=ROOT, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b'').decode(errors='replace') if isinstance(e.stdout, bytes) else (e.stdout or '')
        return 124, f'卡死：{timeout} 秒没有结束 {" ".join(str(x) for x in args)}\n{out[-300:]}'
    return r.returncode, r.stdout + r.stderr


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--binary', type=pathlib.Path, default=ROOT / '.build/debug/fusecore-cli')
    p.add_argument('--output', type=pathlib.Path, default=ROOT / '.build/quality')
    p.add_argument('--video', action='store_true'); p.add_argument('--audio', action='store_true')
    p.add_argument('--seek', action='store_true', help='跳转帧精度'); p.add_argument('--avsync', action='store_true', help='音画对齐')
    p.add_argument('--subs', action='store_true', help='字幕'); p.add_argument('--robust', action='store_true', help='坏文件抗压')
    p.add_argument('--hdr', action='store_true', help='HDR 亮度跟屏幕/高光不裁切（EDR 余量 1/2/4/8）')
    p.add_argument('--reference', action='store_true', help='与 mpv gpu-next(libplacebo) 同帧对照色差（会短暂弹出 mpv 小窗口，不含在默认全部里）')
    p.add_argument('--regen', action='store_true')
    p.add_argument('--only', help='只跑名字里包含该字符串的项目')
    p.add_argument('--selftest', action='store_true', help='故意用错误的片子考一遍，确认考试能抓出问题')
    a = p.parse_args()
    if a.selftest: return selftest(a)
    if not any((a.video, a.audio, a.seek, a.avsync, a.subs, a.robust, a.hdr, a.reference)): a.video = a.audio = a.seek = a.avsync = a.subs = a.robust = a.hdr = True
    if not a.binary.exists(): raise SystemExit(f'先编译：swift build --product fusecore-cli（找不到 {a.binary}）')
    a.output.mkdir(parents=True, exist_ok=True)
    (SAMPLES / 'video').mkdir(parents=True, exist_ok=True); (SAMPLES / 'audio').mkdir(parents=True, exist_ok=True)
    report = {'utc': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'binary': str(a.binary), 'video': [], 'audio': [],
              'seek': [], 'avsync': [], 'subtitles': [], 'robust': [], 'hdr': [], 'reference': []}
    started = time.monotonic()

    if a.video:
        for v in VIDEO_VARIANTS:
            if a.only and a.only not in v['name']: continue
            clip = SAMPLES / 'video' / f'{v["name"]}.mkv'
            if a.regen or not clip.exists(): make_video(v, clip)
            for decoder in ('hw', 'sw'):
                png = a.output / f'{v["name"]}-{decoder}.png'
                args = ['frame', clip, '--at', '1', '--out', png, '--display-709'] + (['--sw'] if decoder == 'sw' else [])
                code, out = run_cli(a.binary, args)
                case = {'name': v['name'], 'decoder': decoder, 'note': v['note'], 'cli': out.strip().splitlines()[-1:] }
                if code or not png.exists(): case.update(status='fail', problems=[f'抽帧失败：{out.strip()[-300:]}'])
                else: case.update(judge_video(v, png))
                report['video'].append(case)
                print(f'[画面] {v["name"]:<22} {decoder}  {case["status"].upper()}', flush=True)
        # 硬解 vs 软解一致性
        for v in VIDEO_VARIANTS:
            hw, sw = a.output / f'{v["name"]}-hw.png', a.output / f'{v["name"]}-sw.png'
            if not (hw.exists() and sw.exists()) or (a.only and a.only not in v['name']): continue
            out = subprocess.run([FFMPEG, '-hide_banner', '-i', hw, '-i', sw, '-lavfi', 'psnr', '-f', 'null', '-'], capture_output=True, text=True).stderr
            import re
            m = re.search(r'average:([\d.]+|inf)', out)
            psnr = float('inf') if m and m.group(1) == 'inf' else float(m.group(1)) if m else 0
            diff = subprocess.run([FFMPEG, '-v', 'error', '-i', hw, '-i', sw, '-lavfi', '[0][1]blend=all_mode=difference,format=gray', '-f', 'rawvideo', '-pix_fmt', 'gray', '-'],
                                  capture_output=True).stdout
            maxdiff = max(diff) if diff else 255
            # HDR 要做色调映射，硬解(P010)和软解的取整差异会被放大 1~2 个色阶；肉眼不可见即可
            hdr = v['transfer'] in ('pq', 'hlg')
            ok = (psnr >= 40 and maxdiff <= 8) if hdr else (psnr >= 45 and maxdiff <= 6)
            report['video'].append({'name': v['name'], 'decoder': 'hw-vs-sw', 'note': '硬解与软解画面一致性', 'psnr_db': 'inf' if psnr == float('inf') else round(psnr, 1),
                                    'max_pixel_diff': maxdiff, 'status': 'pass' if ok else 'fail',
                                    'problems': [] if ok else [f'硬解和软解画面不一致（PSNR {psnr:.1f} dB，最大像素差 {maxdiff}/255）'], 'warnings': []})
            print(f'[画面] {v["name"]:<22} 硬/软一致  {"PASS" if ok else "FAIL"} ({psnr:.1f} dB, 最大差 {maxdiff})', flush=True)

    if a.audio:
        jobs = [(layout, codec) for codec in CODECS for layout in LAYOUTS]
        for layout, codec in jobs:
            name = f'{codec}_{layout.replace("(", "_").replace(")", "")}'
            if a.only and a.only not in name: continue
            if len(LAYOUTS[layout]) > CODECS[codec][1]: continue
            clip = SAMPLES / 'audio' / f'{name}.mkv'
            case = {'name': name, 'codec': codec, 'layout': layout}
            if a.regen or not clip.exists() or clip.stat().st_size == 0:
                g = make_audio(layout, codec, clip)
                if g.returncode:
                    clip.unlink(missing_ok=True)
                    case.update(status='skip', problems=[], warnings=[f'本机 ffmpeg 无法生成这种测试片：{g.stderr.strip()[-200:]}'])
                    report['audio'].append(case); print(f'[声音] {name:<22} SKIP（编码器不支持）', flush=True); continue
            wav = a.output / f'{name}.wav'
            code, out = run_cli(a.binary, ['play', clip, '--duration', '3', '--mute', '--no-passthrough', '--dump-pcm', wav])
            if code or not wav.exists(): case.update(status='fail', problems=[f'播放失败：{out.strip()[-300:]}'])
            else: case.update(judge_audio(LAYOUTS[layout], layout, wav, clip))
            report['audio'].append(case)
            print(f'[声音] {name:<22} {case["status"].upper()}', flush=True)
        # 多音轨
        if not a.only or 'multi' in a.only:
            clip = SAMPLES / 'audio' / 'multitrack.mkv'
            if a.regen or not clip.exists(): make_multitrack(clip)
            code, probe = run_cli(a.binary, ['probe', clip])
            tracks = [l for l in probe.splitlines() if ' audio ' in l]
            case = {'name': 'multitrack', 'note': '3 条音轨（英 AAC 2.0 / 中 AC3 5.1 / 日 FLAC 7.1）', 'tracks': tracks, 'problems': [], 'warnings': [], 'switch': []}
            if len(tracks) != 3: case['problems'].append(f'只识别到 {len(tracks)} 条音轨（应为 3）')
            for idx, layout in zip((0, 1, 2), ('stereo', '5.1(side)', '7.1')):
                wav = a.output / f'multitrack-{idx}.wav'
                code, out = run_cli(a.binary, ['play', clip, '--duration', '3', '--mute', '--no-passthrough', '--audio', idx, '--dump-pcm', wav])
                if code or not wav.exists(): case['problems'].append(f'切到第 {idx + 1} 条音轨播放失败'); continue
                r = judge_audio(LAYOUTS[layout], layout, wav, clip, idx)
                case['switch'].append({'track': idx + 1, **r})
                case['problems'] += [f'第 {idx + 1} 条音轨：{x}' for x in r['problems']]
                case['warnings'] += [f'第 {idx + 1} 条音轨：{x}' for x in r.get('warnings', [])]
            case['status'] = 'fail' if case['problems'] else ('warn' if case['warnings'] else 'pass')
            report['audio'].append(case)
            print(f'[声音] multitrack             {case["status"].upper()}', flush=True)

    sys.path.insert(0, str(ROOT / 'scripts'))
    import quality_suites
    if a.seek: quality_suites.seek_suite(a, report)
    if a.avsync: quality_suites.av_suite(a, report)
    if a.subs: quality_suites.sub_suite(a, report)
    if a.robust: quality_suites.robust_suite(a, report)
    if a.hdr:
        import quality_hdr
        quality_hdr.hdr_suite(a, report)
    if a.reference:
        import quality_reference
        quality_reference.reference_suite(a, report)

    report['seconds'] = round(time.monotonic() - started, 1)
    (a.output / 'report.json').write_text(json.dumps(report, indent=2, ensure_ascii=False))
    lines = [f'FreeFuse 画面/声音自动考试  {report["utc"]}  用时 {report["seconds"]} 秒', '']
    for kind, title in (('video', '画面'), ('audio', '声音'), ('seek', '跳转'), ('avsync', '音画对齐'), ('subtitles', '字幕'), ('robust', '坏文件抗压'), ('hdr', 'HDR 亮度/高光'), ('reference', '对照 mpv')):
        items = report[kind]
        if not items: continue
        counts = {s: sum(1 for i in items if i['status'] == s) for s in ('pass', 'warn', 'fail', 'skip')}
        lines.append(f'【{title}】通过 {counts["pass"]}  提醒 {counts["warn"]}  失败 {counts["fail"]}  跳过 {counts["skip"]}')
        for i in items:
            if i['status'] in ('fail', 'warn', 'skip'):
                tag = {'fail': '✗ 失败', 'warn': '△ 提醒', 'skip': '- 跳过'}[i['status']]
                lines.append(f'  {tag} {i["name"]} {i.get("decoder", "")} {i.get("note", "")}'.rstrip())
                for msg in i.get('problems', []) + i.get('warnings', []): lines.append(f'      · {msg}')
        lines.append('')
    (a.output / 'report.txt').write_text('\n'.join(lines))
    print('\n'.join(lines))
    fails = sum(1 for k in ('video', 'audio', 'seek', 'avsync', 'subtitles', 'robust', 'hdr', 'reference') for i in report[k] if i['status'] == 'fail')
    sys.exit(1 if fails else 0)


def selftest(a):
    """每一项都是故意做坏的片子，考试必须判“失败”。任何一项被判通过，说明考试有漏洞。"""
    if not a.binary.exists(): raise SystemExit(f'先编译：swift build --product fusecore-cli（找不到 {a.binary}）')
    out_dir = a.output / 'selftest'; out_dir.mkdir(parents=True, exist_ok=True)
    bad = SAMPLES / 'selftest'; bad.mkdir(parents=True, exist_ok=True)
    results = []
    def relabel(v, clip, bsf):
        tmp = clip.with_suffix('.tmp.mkv'); make_video(dict(v, name='x'), tmp)
        subprocess.run([FFMPEG, '-v', 'error', '-y', '-i', tmp, '-c', 'copy', '-bsf:v', bsf, clip], check=True); tmp.unlink()
    # 1) 有限范围的画面却标成全范围 → 黑发灰/白溢出
    v = dict(VIDEO_VARIANTS[0]); clip = bad / 'range_mislabel.mkv'
    relabel(v, clip, 'h264_metadata=video_full_range_flag=1')
    png = out_dir / 'range.png'; run_cli(a.binary, ['frame', clip, '--at', '1', '--out', png, '--display-709'])
    results.append(('范围标记错误（有限范围标成全范围）', judge_video(v, png)))
    # 2) 按 BT.601 编码的画面却标成 BT.709 → 绿偏、红偏
    clip = bad / 'matrix_mislabel.mkv'
    make_video(dict(v, matrix='bt601', tag_matrix='bt709'), clip)
    png = out_dir / 'matrix.png'; run_cli(a.binary, ['frame', clip, '--at', '1', '--out', png, '--display-709'])
    results.append(('色彩矩阵标记错误（709 标成 601）', judge_video(v, png)))
    # 3) 5.1 里左右前置互换、中置静音
    chans = LAYOUTS['5.1(side)']; clip = bad / 'swapped_51.mkv'; srcs = []
    for ch in chans:
        f = FREQ[{'FL': 'FR', 'FR': 'FL'}.get(ch, ch)]
        srcs += ['-f', 'lavfi', '-i', f'sine=frequency={f}:sample_rate=48000:duration=5' + (',volume=0' if ch == 'FC' else '')]
    mapping = '|'.join(f'{i}.0-{ch}' for i, ch in enumerate(chans))
    subprocess.run([FFMPEG, '-v', 'error', '-y'] + srcs + ['-filter_complex', f'join=inputs=6:channel_layout=5.1(side):map={mapping},volume=0.5', '-c:a', 'flac', str(clip)], check=True)
    wav = out_dir / 'swapped.wav'; run_cli(a.binary, ['play', clip, '--duration', '3', '--mute', '--no-passthrough', '--dump-pcm', wav])
    results.append(('声道互换 + 中置无声', judge_audio(chans, '5.1(side)', wav)))  # 不给 clip：按“应有”的理论值判
    # 4) 7.1 片源只剩立体声（模拟声道被混掉）
    clip = bad / 'downmixed_71.mkv'; srcs = []
    for ch in ('FL', 'FR'): srcs += ['-f', 'lavfi', '-i', f'sine=frequency={FREQ[ch]}:sample_rate=48000:duration=5']
    subprocess.run([FFMPEG, '-v', 'error', '-y'] + srcs + ['-filter_complex', 'join=inputs=2:channel_layout=stereo:map=0.0-FL|1.0-FR,volume=0.5', '-c:a', 'flac', str(clip)], check=True)
    wav = out_dir / 'downmixed.wav'; run_cli(a.binary, ['play', clip, '--duration', '3', '--mute', '--no-passthrough', '--dump-pcm', wav])
    results.append(('7.1 声道丢失（只剩立体声）', judge_audio(LAYOUTS['7.1'], '7.1', wav)))
    # 5) ASS \move 冻结不动（模拟 Infuse 被投诉的“特效跟不上路径”）；6) 内嵌字体没加载（不带附件的同一片子）
    sys.path.insert(0, str(ROOT / 'scripts'))
    import quality_suites as qs
    sub_dir = SAMPLES / 'subtitles'; sub_dir.mkdir(parents=True, exist_ok=True)
    base = sub_dir / 'base.mkv'
    if not base.exists(): qs.encode_clip(base, '24', 6, qs.X264, background=40)
    frozen = bad / 'ass_fx_frozen.ass'; frozen.write_text(qs.ass_fx_text(frozen=True), encoding='utf-8')
    shots, err = qs.ass_fx_shots(a, base, str(frozen), out_dir, 'ass_frozen')
    p_ = [err] if err else qs.judge_ass_fx(shots)[0]
    results.append(('ASS \\move 冻结不动', {'status': 'fail' if p_ else 'pass', 'problems': p_}))
    if qs.FONT_SRC.exists():
        (sub_dir / 'ass_font.ass').write_text(qs.ass_font_text(), encoding='utf-8')
        ctl = bad / 'ass_font_missing.mkv'; qs.make_font_mkv(base, sub_dir, sub_dir / 'ass_font.ass', ctl, attach=False)
        png = out_dir / 'ass_font_missing.png'; run_cli(a.binary, ['frame', ctl, '--at', 2.0, '--out', png, '--sub', '1'])
        p_ = qs.judge_ass_font(png)[0] if png.exists() else ['抽帧失败']
        results.append(('MKV 内嵌字体没加载（回退到系统字体）', {'status': 'fail' if p_ else 'pass', 'problems': p_}))
    # 7) HDR 画面上字幕被压暗（旧版在 SDR 屏也乘 0.8 的情形）：用 EDR 余量 4 的结果按“SDR 屏”标准判
    ass = sub_dir / 'hdr_sub.ass'; ass.write_text(qs.hdr_sub_text(), encoding='utf-8')
    hb = sub_dir / 'hdr_base_pq.mkv'
    if not hb.exists(): qs.make_hdr_base(hb, 'pq')
    ref_png, dim_png = out_dir / 'hdr_sub_ref.png', out_dir / 'hdr_sub_dim.png'
    run_cli(a.binary, ['frame', base, '--at', 2.0, '--out', ref_png, '--sub', ass, '--display-709'])
    run_cli(a.binary, ['frame', hb, '--at', 2.0, '--out', dim_png, '--sub', ass, '--display-709', '--headroom', 4])
    p_ = qs.judge_hdr_sub(qs.patch_colors(ref_png), dim_png, 1)[0] if ref_png.exists() and dim_png.exists() else ['抽帧失败']
    results.append(('HDR 画面上字幕发灰（亮度被压到 80%）', {'status': 'fail' if p_ else 'pass', 'problems': p_}))
    # 8) HDR 高光被裁切（片源削平 / 色调映射硬裁切）
    import quality_hdr
    results += quality_hdr.selftest_cases(a, out_dir, bad)
    holes = 0
    print('考试自检（每项都应判“失败”）：')
    for title, r in results:
        caught = r['status'] == 'fail'; holes += not caught
        print(f'  {"✓ 抓到了" if caught else "✗ 漏掉了"}  {title}')
        for msg in r.get('problems', [])[:3]: print(f'        · {msg}')
    sys.exit(1 if holes else 0)


if __name__ == '__main__':
    main()
