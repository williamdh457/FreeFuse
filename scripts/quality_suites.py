"""扩展考试：跳转帧精度、音画对齐、字幕、坏文件抗压。由 quality_check.py 调用。

全部测试片由本机 ffmpeg + 本脚本生成（不下载）：
  · 画面上方是 12 位“条形码”（第二行为反码校验），抽帧后读出这是第几帧；
  · 声音是在已知时刻的 1 kHz 短“嘀”声，录下内核输出的 PCM 后找出嘀声在影片时间线上的位置。
"""
import json
import math
import os
import pathlib
import random
import struct
import subprocess
import time

import quality_check as qc

FFMPEG = qc.FFMPEG
W, H = 640, 360
BITS = 12
CELL_X0, CELL_W = 20, 50
ROW_A, ROW_B = (40, 140), (160, 260)


# ---------------------------------------------------------------- barcode video

def _row(value, invert):
    line = bytearray([128]) * W
    for b in range(BITS):
        bit = (value >> (BITS - 1 - b)) & 1
        if invert: bit ^= 1
        x0 = CELL_X0 + b * CELL_W
        line[x0 + 4:x0 + CELL_W - 4] = bytes([235 if bit else 16]) * (CELL_W - 8)
    return bytes(line)


def frame_bytes(index, background=128):
    gray = bytes([background]) * W
    a, b = _row(index, False), _row(index, True)
    rows = []
    for y in range(H):
        if ROW_A[0] <= y < ROW_A[1]: rows.append(a)
        elif ROW_B[0] <= y < ROW_B[1]: rows.append(b)
        else: rows.append(gray)
    chroma = bytes([128]) * (W // 2 * H // 2)
    return b''.join(rows) + chroma + chroma


def read_barcode(png):
    w, h, px = qc.read_rgb(png)
    if (w, h) != (W, H): return None, f'尺寸 {w}x{h}'
    def bits(row):
        y = (row[0] + row[1]) // 2; out = 0
        for b in range(BITS):
            x = CELL_X0 + b * CELL_W + CELL_W // 2
            i = (y * w + x) * 3
            lum = 0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2]
            out = (out << 1) | (1 if lum > 128 else 0)
        return out
    a, b = bits(ROW_A), bits(ROW_B)
    if a ^ b != (1 << BITS) - 1: return None, '条形码校验失败（画面花屏或不是完整帧）'
    return a, None


def fps_value(fps):
    if '/' in fps:
        n, d = fps.split('/'); return int(n) / int(d)
    return float(fps)


def write_beeps(path, seconds, beeps, channels=2, rate=48000, tone=1000, length=0.04):
    n = int(seconds * rate)
    buf = bytearray(n * channels * 4)
    for t in beeps:
        if t < 0: continue
        s0 = int(round(t * rate))
        for k in range(int(length * rate)):
            if s0 + k >= n: break
            v = 0.5 * math.sin(2 * math.pi * tone * k / rate)
            for c in range(channels): struct.pack_into('<f', buf, ((s0 + k) * channels + c) * 4, v)
    path.write_bytes(bytes(buf))


def encode_clip(out, fps, seconds, vargs, audio=None, extra_in=None, post=None, background=128, fmt=None, frames=None):
    """audio = (raw_f32_path, aargs, itsoffset) ; extra_in = [... more input args] ; post = output-side args."""
    n = frames if frames is not None else int(round(seconds * fps_value(fps)))
    cmd = [FFMPEG, '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'yuv420p', '-s', f'{W}x{H}', '-r', fps]
    if extra_in and 'video_offset' in extra_in: cmd += ['-itsoffset', str(extra_in['video_offset'])]
    cmd += ['-i', '-']
    maps = ['-map', '0:v']
    if audio:
        raw, aargs, offset = audio
        if offset: cmd += ['-itsoffset', str(offset)]
        cmd += ['-f', 'f32le', '-ar', '48000', '-ac', '2', '-i', str(raw)]
        maps += ['-map', '1:a']
    cmd += maps + vargs + (audio[1] if audio else []) + (post or [])
    cmd += (['-f', fmt, '-'] if fmt == 'matroska-pipe' else [str(out)])
    if fmt == 'matroska-pipe': cmd[-2] = 'matroska'
    proc = subprocess.Popen([str(c) for c in cmd], stdin=subprocess.PIPE, stdout=subprocess.PIPE if fmt == 'matroska-pipe' else None)
    import threading
    sink = []
    if fmt == 'matroska-pipe':
        th = threading.Thread(target=lambda: sink.append(proc.stdout.read())); th.start()
    for i in range(n): proc.stdin.write(frame_bytes(i, background))
    proc.stdin.close()
    if fmt == 'matroska-pipe': th.join(); out.write_bytes(sink[0])
    if proc.wait(): raise RuntimeError(f'生成 {out.name} 失败')


# ---------------------------------------------------------------- 1. 跳转帧精度

def reference_timeline(clip):
    """ffmpeg 解出来的每一帧（显示顺序）在影片时间线上的时刻（已减去容器起点）。"""
    r = subprocess.run(['/opt/homebrew/bin/ffprobe', '-v', 'error', '-fflags', '+genpts', '-select_streams', 'v:0', '-show_entries',
                        'frame=best_effort_timestamp_time:format=start_time', '-of', 'default=nw=1', str(clip)], capture_output=True, text=True).stdout
    times, start = [], 0.0
    for line in r.splitlines():
        k, _, v = line.partition('=')
        if k == 'best_effort_timestamp_time' and v not in ('N/A', ''): times.append(float(v))
        elif k == 'start_time' and v not in ('N/A', ''): start = float(v)
    return [x - start for x in times]


X264 = ['-c:v', 'libx264', '-preset', 'veryfast', '-crf', '16', '-pix_fmt', 'yuv420p']
X265 = ['-c:v', 'libx265', '-preset', 'veryfast', '-crf', '18', '-x265-params', 'log-level=error', '-pix_fmt', 'yuv420p', '-tag:v', 'hvc1']
SEEK_CASES = [
    # name, container ext, fps, video args, note
    ('h264_mp4_23976', 'mp4', '24000/1001', X264, 'H.264 MP4 23.976（B 帧、长 GOP，最常见电影）'),
    ('h264_mkv_25', 'mkv', '25', X264 + ['-g', '50'], 'H.264 MKV 25fps'),
    ('h264_ts_2997', 'ts', '30000/1001', X264, 'H.264 TS 29.97（时间戳不从 0 开始）'),
    ('h264_mov_60', 'mov', '60', X264, 'H.264 MOV 60fps'),
    ('hevc_mp4_23976', 'mp4', '24000/1001', X265, 'HEVC MP4（开放 GOP、B 帧）'),
    ('hevc_mkv_50', 'mkv', '50', X265, 'HEVC MKV 50fps'),
    ('mpeg2_ts_25', 'ts', '25', ['-c:v', 'mpeg2video', '-q:v', '2', '-g', '12', '-bf', '2'], 'MPEG-2 TS（电视录制）'),
    ('mpeg4_avi_25', 'avi', '25', ['-c:v', 'mpeg4', '-q:v', '2', '-bf', '2', '-tag:v', 'XVID'], 'Xvid AVI'),
    ('vp9_webm_30', 'webm', '30', ['-c:v', 'libvpx-vp9', '-crf', '30', '-b:v', '0', '-deadline', 'realtime', '-cpu-used', '8'], 'VP9 WebM'),
    ('av1_mkv_24', 'mkv', '24', ['-c:v', 'libsvtav1', '-crf', '35', '-preset', '12', '-svtav1-params', 'log-level=0'], 'AV1 MKV'),
    ('prores_mov_23976', 'mov', '24000/1001', ['-c:v', 'prores_ks', '-profile:v', '0'], 'ProRes MOV'),
    ('mjpeg_avi_25', 'avi', '25', ['-c:v', 'mjpeg', '-q:v', '3', '-pix_fmt', 'yuvj420p'], 'MJPEG AVI（相机）'),
    ('h264_mkv_noindex', 'mkv', '24', X264, 'MKV 没有索引（边下边写/录制中断常见）'),
    ('h264_mp4_faststart', 'mp4', '24', X264, 'MP4 索引在文件头（faststart）'),
    ('h264_mp4_fragmented', 'mp4', '24', X264, '分片 MP4（流媒体常见）'),
]
SEEK_TIMES = [0.2, 1.0, 3.3, 5.5, 7.77, 9.3]


def seek_suite(a, report):
    d = qc.SAMPLES / 'timing'; d.mkdir(parents=True, exist_ok=True)
    out = a.output / 'seek'; out.mkdir(parents=True, exist_ok=True)
    for name, ext, fps, vargs, note in SEEK_CASES:
        if a.only and a.only not in name: continue
        clip = d / f'seek_{name}.{ext}'
        if a.regen or not clip.exists():
            post = {'h264_mp4_faststart': ['-movflags', '+faststart'], 'h264_mp4_fragmented': ['-movflags', 'frag_keyframe+empty_moov']}.get(name, [])
            encode_clip(clip, fps, 10, vargs, post=post, fmt='matroska-pipe' if name == 'h264_mkv_noindex' else None)
        timeline = reference_timeline(clip)
        decoders = ('hw', 'sw') if name.startswith(('h264_mp4_23976', 'hevc_mp4')) else ('auto',)
        for dec in decoders:
            problems, results = [], []
            for t in SEEK_TIMES:
                # 标准答案用 ffmpeg 的时间线（显示顺序第 k 帧的时间），目标取两帧正中间，避免边界歧义
                k = max(i for i, pts in enumerate(timeline) if pts <= t)
                target = (timeline[k] + timeline[k + 1]) / 2
                png = out / f'{name}-{dec}-{k}.png'
                if png.exists(): png.unlink()
                t0 = time.monotonic()
                code, text = qc.run_cli(a.binary, ['frame', clip, '--at', f'{target:.4f}', '--out', png] + (['--sw'] if dec == 'sw' else []))
                ms = (time.monotonic() - t0) * 1000
                if code or not png.exists(): problems.append(f'跳到 {target:.2f}s 失败：{text.strip()[-160:]}'); continue
                got, err = read_barcode(png)
                results.append({'target': round(target, 4), 'expected_frame': k, 'got_frame': got, 'ms': round(ms)})
                if err: problems.append(f'跳到 {target:.2f}s：{err}')
                elif got != k: problems.append(f'跳到 {target:.2f}s 应显示第 {k} 帧，实际第 {got} 帧（差 {got - k:+d} 帧）')
            case = {'name': name, 'decoder': dec, 'note': note, 'results': results, 'problems': problems, 'warnings': [],
                    'status': 'fail' if problems else 'pass'}
            report['seek'].append(case)
            print(f'[跳转] {name:<22} {dec:<4} {case["status"].upper()}', flush=True)


# ---------------------------------------------------------------- 2. 音画对齐

EVENTS = [0.5, 1.7, 2.9, 5.5, 6.7]  # 嘀声应出现的影片时刻（与条形码帧对齐）
AV_CASES = [
    # name, ext, video args, audio args, audio_offset, video_offset, note
    ('mp4_h264_aac', 'mp4', X264, ['-c:a', 'aac', '-b:a', '192k'], 0, 0, 'MP4 H.264+AAC（编辑列表补偿 AAC 前导）'),
    ('mkv_h264_aac', 'mkv', X264, ['-c:a', 'aac', '-b:a', '192k'], 0, 0, 'MKV H.264+AAC'),
    ('mkv_hevc_opus', 'mkv', X265, ['-c:a', 'libopus', '-b:a', '128k'], 0, 0, 'MKV HEVC+Opus（Opus 前导跳过）'),
    ('ts_mpeg2_ac3', 'ts', ['-c:v', 'mpeg2video', '-q:v', '2'], ['-c:a', 'ac3', '-b:a', '384k'], 0, 0, 'TS MPEG-2+AC3（起始时间 1.4 秒）'),
    ('mp4_h264_mp3', 'mp4', X264, ['-c:a', 'libmp3lame', '-b:a', '192k'], 0, 0, 'MP4 H.264+MP3（编码器延迟）'),
    ('mkv_audio_late', 'mkv', X264, ['-c:a', 'flac'], 0.5, 0, 'MKV 音轨晚 0.5 秒开始'),
    ('mkv_video_late', 'mkv', X264, ['-c:a', 'aac', '-b:a', '192k'], 0, 0.3, 'MKV 视频晚 0.3 秒开始'),
    ('mov_h264_alac', 'mov', X264, ['-c:a', 'alac'], 0, 0, 'MOV H.264+ALAC'),
]


def detect_onsets(wav, meta, rate=48000):
    sr, ch, data = qc.read_wav(wav)
    x = data[0]
    win = sr // 1000  # 1 ms
    onsets, quiet = [], 1000
    for i in range(0, len(x) - win, win):
        e = max(abs(v) for v in x[i:i + win])
        if e > 0.15:
            if quiet >= 100:
                # 精确到样本：窗口内第一个超过阈值的样本
                j = next(k for k in range(i, i + win) if abs(x[k]) > 0.05) if any(abs(x[k]) > 0.05 for k in range(i, i + win)) else i
                onsets.append(j)
            quiet = 0
        else: quiet += 1
    segs = meta.get('segments', [])
    def to_media(s):
        best = None
        for pts, start in segs:
            if start <= s: best = (pts, start)
            else: break
        if best is None: return None
        return best[0] + (s - best[1]) / sr
    return [to_media(s) for s in onsets]


def av_suite(a, report):
    d = qc.SAMPLES / 'timing'; d.mkdir(parents=True, exist_ok=True)
    out = a.output / 'avsync'; out.mkdir(parents=True, exist_ok=True)
    fps = '24'
    for name, ext, vargs, aargs, aoff, voff, note in AV_CASES:
        if a.only and a.only not in name: continue
        clip = d / f'av_{name}.{ext}'
        start_offset = min(aoff, voff)
        if a.regen or not clip.exists():
            raw = d / f'av_{name}.f32'
            write_beeps(raw, 8 - aoff, [t - aoff for t in EVENTS])
            if aoff or voff:
                # 分开生成再用 -copyts 合并，才能真正写出“某条轨道晚开始”（直接编码时 ffmpeg 会把起点归零）
                vtmp, atmp = d / f'av_{name}.v.mkv', d / f'av_{name}.a.mka'
                encode_clip(vtmp, fps, 8 - voff, vargs)
                subprocess.run([FFMPEG, '-v', 'error', '-y', '-f', 'f32le', '-ar', '48000', '-ac', '2', '-i', raw] + aargs + [atmp], check=True)
                subprocess.run([FFMPEG, '-v', 'error', '-y', '-copyts', '-itsoffset', str(voff), '-i', vtmp, '-itsoffset', str(aoff), '-i', atmp,
                                '-map', '0:v', '-map', '1:a', '-c', 'copy', clip], check=True)
                vtmp.unlink(); atmp.unlink()
            else:
                encode_clip(clip, fps, 8 - voff, vargs, audio=(raw, aargs, aoff))
            raw.unlink()
        # 影片时间线：内核把容器起点当 0 秒；嘀声在“内容时间”EVENTS，换算到内核时间线
        expected = [t - start_offset for t in EVENTS]
        problems, warnings, runs = [], [], []
        for start, dur in ((0, 3.4), (5.0, 2.2)):
            wav = out / f'{name}-{start}.wav'
            args = ['play', clip, '--duration', dur, '--mute', '--no-passthrough', '--dump-pcm', wav] + (['--start', start] if start else [])
            code, text = qc.run_cli(a.binary, args)
            if code or not wav.exists(): problems.append(f'从 {start}s 播放失败：{text.strip()[-160:]}'); continue
            meta = json.loads(wav.with_suffix('.wav.json').read_text())
            found = [t for t in detect_onsets(wav, meta) if t is not None]
            want = [t for t in expected if start - start_offset <= t < start - start_offset + dur - 0.2]
            errs = []
            for t in want:
                near = min(found, key=lambda f: abs(f - t), default=None)
                if near is None or abs(near - t) > 0.3:
                    problems.append(f'{"跳到 %.1fs 后" % start if start else ""}{t:.2f}s 处的嘀声没找到（声音丢失或偏差超过 300ms）'); continue
                e = (near - t) * 1000; errs.append(round(e, 1))
                where = f'跳到 {start:.0f}s 后 ' if start else ''
                if abs(e) > 40: problems.append(f'{where}{t:.2f}s 处声音{"晚" if e > 0 else "早"}了 {abs(e):.0f} ms（人能察觉口型不对）')
                elif abs(e) > 20: warnings.append(f'{where}{t:.2f}s 处声音{"晚" if e > 0 else "早"}了 {abs(e):.0f} ms')
            runs.append({'start': start, 'errors_ms': errs, 'onsets': [round(x, 4) for x in found]})
            # 视频同一时刻显示的帧也要对：抽该时刻的帧，条形码应是对应帧
        for t in expected[:2]:
            png = out / f'{name}-frame-{t:.2f}.png'
            qc.run_cli(a.binary, ['frame', clip, '--at', f'{t + 0.5 / 24:.4f}', '--out', png])
            got, err = read_barcode(png) if png.exists() else (None, '抽帧失败')
            want_frame = int(round((t + start_offset - voff) * 24))
            if err: problems.append(f'{t:.2f}s 抽帧：{err}')
            elif got != want_frame: problems.append(f'{t:.2f}s 画面应是第 {want_frame} 帧，实际第 {got} 帧（画面时间线偏了 {(got - want_frame) / 24 * 1000:+.0f} ms）')
        case = {'name': name, 'note': note, 'runs': runs, 'problems': problems, 'warnings': warnings,
                'status': 'fail' if problems else ('warn' if warnings else 'pass')}
        report['avsync'].append(case)
        print(f'[音画] {name:<22} {case["status"].upper()}  误差(ms) {[r["errors_ms"] for r in runs]}', flush=True)


# ---------------------------------------------------------------- 3. 字幕

CUES = [(1.0, 2.0, '第一句 Hello 字幕测试'), (3.0, 4.0, '第二句：二〇二六年，繁體與「標點」')]
# 各语言文本（只用该编码能表示的字），用于编码识别考试
LANG_TEXT = {
    'zh_hans': ('第一句 你好，字幕测试', '第二句：简体中文没有乱码'),
    'zh_hant': ('第一句 這是繁體中文字幕', '第二句：測試「標點」與數字'),
    'ja': ('最初の字幕です。こんにちは', '二番目：カタカナとひらがなのテスト'),
    'ko': ('첫 번째 자막입니다 안녕하세요', '두 번째 자막 테스트입니다'),
}


def srt_text(cues=CUES):
    def ts(t): return f'00:00:{int(t):02d},{int(round((t % 1) * 1000)):03d}'
    return ''.join(f'{i + 1}\n{ts(s)} --> {ts(e)}\n{txt}\n\n' for i, (s, e, txt) in enumerate(cues))


def lang_cues(lang):
    a_, b_ = LANG_TEXT[lang]
    return [(1.0, 2.0, a_), (3.0, 4.0, b_)]


def vtt_text():
    def ts(t): return f'00:00:{int(t):02d}.{int(round((t % 1) * 1000)):03d}'
    return 'WEBVTT\n\n' + ''.join(f'{ts(s)} --> {ts(e)}\n{txt}\n\n' for s, e, txt in CUES)


def ass_text():
    def ts(t): return f'0:00:{int(t):02d}.{int(round((t % 1) * 100)):02d}'
    head = ('[Script Info]\nScriptType: v4.00+\nPlayResX: 640\nPlayResY: 360\n\n[V4+ Styles]\n'
            'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n'
            'Style: Default,PingFang SC,28,&H0000FFFF,&H000000FF,&H00000000,&H00000000,-1,0,0,0,100,100,0,0,1,2,0,2,10,10,20,1\n\n'
            '[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n')
    return head + ''.join(f'Dialogue: 0,{ts(s)},{ts(e)},Default,,0,0,0,,{{\\b1}}{txt}\n' for s, e, txt in CUES)


# name: (说明, 语言, 编码) —— 编码类：与同一文本的 UTF-8 版逐像素比较
ENCODING_CASES = {
    'srt_utf8': ('外挂 SRT（UTF-8）', 'zh_hans', 'utf-8'),
    'srt_utf8_bom': ('外挂 SRT（UTF-8 带 BOM）', 'zh_hans', 'utf-8-sig'),
    'srt_gbk': ('外挂 SRT（GBK，国内老字幕最常见）', 'zh_hans', 'gbk'),
    'srt_gb18030': ('外挂 SRT（GB18030）', 'zh_hans', 'gb18030'),
    'srt_big5': ('外挂 SRT（Big5 繁体）', 'zh_hant', 'big5'),
    'srt_sjis': ('外挂 SRT（Shift-JIS 日文）', 'ja', 'shift_jis'),
    'srt_euckr': ('外挂 SRT（EUC-KR 韩文）', 'ko', 'euc_kr'),
    'srt_utf16le': ('外挂 SRT（UTF-16 小端带 BOM，Windows 记事本）', 'zh_hans', 'utf-16'),
    'srt_utf16be': ('外挂 SRT（UTF-16 大端带 BOM）', 'zh_hans', 'utf-16-be-bom'),
    'srt_utf16_nobom': ('外挂 SRT（UTF-16 无 BOM）', 'zh_hans', 'utf-16-le'),
}
SUB_CASES = [(k, 'ext', v[0]) for k, v in ENCODING_CASES.items()] + [
    ('vtt', 'ext', '外挂 WebVTT'),
    ('ass', 'ext', '外挂 ASS（带样式）'),
    ('mkv_srt', 'emb', '内嵌 SRT（MKV）'),
    ('mkv_ass', 'emb', '内嵌 ASS（MKV）'),
    ('mp4_movtext', 'emb', '内嵌 mov_text（MP4）'),
    ('mkv_srt_keyint', 'emb', '内嵌 SRT + 密集关键帧（跳转落在字幕中间）'),
]
SUB_CHECKS = [(0.9, False), (1.1, True), (1.5, True), (1.9, True), (2.1, False), (2.5, False), (3.5, True), (4.2, False)]


def encode_text(text, enc):
    if enc == 'utf-16-be-bom': return b'\xfe\xff' + text.encode('utf-16-be')
    return text.encode(enc)


def bottom_diff(png_a, png_b):
    w, h, a_ = qc.read_rgb(png_a); _, _, b_ = qc.read_rgb(png_b)
    changed = 0
    for y in range(h // 2, h, 2):
        for x in range(0, w, 2):
            i = (y * w + x) * 3
            if abs(a_[i] - b_[i]) + abs(a_[i + 1] - b_[i + 1]) + abs(a_[i + 2] - b_[i + 2]) > 90: changed += 1
    return changed


def sub_suite(a, report):
    d = qc.SAMPLES / 'subtitles'; d.mkdir(parents=True, exist_ok=True)
    out = a.output / 'subs'; out.mkdir(parents=True, exist_ok=True)
    base = d / 'base.mkv'
    if a.regen or not base.exists(): encode_clip(base, '24', 6, X264, background=40)
    keyint = d / 'base_keyint.mkv'
    if a.regen or not keyint.exists(): encode_clip(keyint, '24', 6, X264 + ['-g', '6', '-keyint_min', '6'], background=40)
    for k, (_, lang, enc) in ENCODING_CASES.items(): (d / f'{k}.srt').write_bytes(encode_text(srt_text(lang_cues(lang)), enc))
    for lang in LANG_TEXT: (d / f'ref_{lang}.srt').write_bytes(srt_text(lang_cues(lang)).encode('utf-8'))
    (d / 'mixed_utf8.srt').write_bytes(srt_text().encode('utf-8'))
    (d / 'vtt.vtt').write_bytes(vtt_text().encode('utf-8')); (d / 'ass.ass').write_bytes(ass_text().encode('utf-8'))
    emb = {'mkv_srt': (base, 'mixed_utf8.srt', 'mkv', ['-c:s', 'srt']), 'mkv_ass': (base, 'ass.ass', 'mkv', ['-c:s', 'ass']),
           'mp4_movtext': (base, 'mixed_utf8.srt', 'mp4', ['-c:s', 'mov_text']), 'mkv_srt_keyint': (keyint, 'mixed_utf8.srt', 'mkv', ['-c:s', 'srt'])}
    for k, (video, sub, ext, sargs) in emb.items():
        target = d / f'{k}.{ext}'
        if a.regen or not target.exists():
            subprocess.run([FFMPEG, '-v', 'error', '-y', '-i', video, '-sub_charenc', 'UTF-8', '-i', d / sub, '-map', '0:v', '-map', '1:s', '-c:v', 'copy'] + sargs +
                           ['-metadata:s:s:0', 'language=chi', target], check=True)
    def shot(video, t, sub, png):
        if not png.exists(): qc.run_cli(a.binary, ['frame', video, '--at', t, '--out', png] + (['--sub', sub] if sub else []))
        return png
    refs = {(v.stem, t): shot(v, t, None, out / f'ref-{v.stem}-{t}.png') for t, _ in SUB_CHECKS for v in (base, keyint)}
    lang_refs = {lang: shot(base, 1.5, str(d / f'ref_{lang}.srt'), out / f'ref-{lang}-1.5.png') for lang in LANG_TEXT}
    lang_refs2 = {lang: shot(base, 3.5, str(d / f'ref_{lang}.srt'), out / f'ref-{lang}-3.5.png') for lang in LANG_TEXT}
    ext_of = {'vtt': 'vtt', 'ass': 'ass'}
    for name, kind, note in SUB_CASES:
        if a.only and a.only not in name: continue
        problems, warnings, checks = [], [], []
        if kind == 'ext': video, sub = base, str(d / f'{name}.{ext_of.get(name, "srt")}')
        else: video, sub = d / f'{name}.{"mp4" if name.startswith("mp4") else "mkv"}', '1'
        stem = keyint.stem if name == 'mkv_srt_keyint' else base.stem
        for t, on in SUB_CHECKS:
            png = out / f'{name}-{t}.png'
            if png.exists(): png.unlink()
            code, text = qc.run_cli(a.binary, ['frame', video, '--at', t, '--out', png, '--sub', sub])
            if code or not png.exists(): problems.append(f'{t}s 抽帧失败：{text.strip()[-160:]}'); continue
            changed = bottom_diff(png, refs[(stem, t)])
            shown = changed > 150
            checks.append({'t': t, 'expected': on, 'changed_pixels': changed})
            if on and not shown: problems.append(f'{t}s 应该有字幕，但画面上没有')
            if not on and shown: problems.append(f'{t}s 不该有字幕，但画面上还有（字幕没按时消失/提前出现）')
        if name in ENCODING_CASES:
            lang = ENCODING_CASES[name][1]
            for t, refmap in ((1.5, lang_refs), (3.5, lang_refs2)):
                png = out / f'{name}-{t}.png'
                if not png.exists(): continue
                diff = bottom_diff(png, refmap[lang])
                checks.append({f'vs_utf8_{t}': diff})
                if diff > 40: problems.append(f'{t}s 画出来的字和 UTF-8 版不一样（差 {diff} 个像素块）——编码没识别对，是乱码')
        case = {'name': name, 'note': note, 'checks': checks, 'problems': problems, 'warnings': warnings,
                'status': 'fail' if problems else 'pass'}
        report['subtitles'].append(case)
        print(f'[字幕] {name:<22} {case["status"].upper()}', flush=True)
    ass_fx_suite(a, report, base, d, out)
    hdr_sub_suite(a, report, base, d, out)


# ---------------------------------------------------------------- 3b. 复杂 ASS（Infuse 被投诉的点：特效闪烁/跟不上路径、忽略内嵌字体）
# 标准答案都是公式算的（本机 ffmpeg 没有 libass 滤镜）：\move 的位置按时间线性插值，\fad 的透明度线性变化，
# 等宽字体下 "iiiiiiiiii" 与 "WWWWWWWWWW" 一样宽。底片背景灰 40（有限范围，显示为 28），字幕纯白无描边，便于从像素反推。
STATIC_BAND, MOVE_BAND = (262, 300), (305, 358)
MOVE = dict(start=1.0, end=3.0, x1=100, x2=540, y=330)
FADE = dict(start=4.0, end=6.0, fin=0.5, fout=0.5)
FONT_SRC = pathlib.Path('/opt/homebrew/lib/python3.14/site-packages/matplotlib/mpl-data/fonts/ttf/DejaVuSansMono.ttf')
FONT_NAME = 'DejaVu Sans Mono'


def _ass_head(font='Helvetica'):
    return ('[Script Info]\nScriptType: v4.00+\nPlayResX: 640\nPlayResY: 360\nWrapStyle: 2\n\n[V4+ Styles]\n'
            'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding\n'
            f'Style: Default,{font},34,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,-1,0,0,0,100,100,0,0,1,0,0,5,10,10,20,1\n\n'
            '[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\n')


def _ts(t): return f'0:00:{int(t):02d}.{int(round((t % 1) * 100)):02d}'


def ass_fx_text(frozen=False):
    m = MOVE; dur = int((m['end'] - m['start']) * 1000)
    move = f'\\pos({m["x1"]},{m["y"]})' if frozen else f'\\move({m["x1"]},{m["y"]},{m["x2"]},{m["y"]},0,{dur})'
    f = FADE
    return _ass_head() + (
        f'Dialogue: 0,{_ts(0.5)},{_ts(3.5)},Default,,0,0,0,,{{\\an4\\pos(20,281)}}STATIC LINE\n'
        f'Dialogue: 0,{_ts(m["start"])},{_ts(m["end"])},Default,,0,0,0,,{{\\an5{move}}}MOVE\n'
        f'Dialogue: 0,{_ts(f["start"])},{_ts(f["end"])},Default,,0,0,0,,{{\\an5\\pos(320,330)\\fad({int(f["fin"] * 1000)},{int(f["fout"] * 1000)})}}FADE\n')


def ass_font_text():
    return _ass_head(FONT_NAME) + (f'Dialogue: 0,{_ts(1)},{_ts(3)},Default,,0,0,0,,{{\\an4\\pos(20,281)}}iiiiiiiiii\n'
                                   f'Dialogue: 0,{_ts(1)},{_ts(3)},Default,,0,0,0,,{{\\an4\\pos(20,331)}}WWWWWWWWWW\n')


def band_stats(png, band, thresh=120):
    """字幕带内亮于阈值的像素：数量、外框、峰值亮度。"""
    w, h, px = qc.read_rgb(png)
    n, x0, x1, y0, y1, peak = 0, w, -1, h, -1, 0
    for y in range(band[0], min(band[1], h)):
        base = y * w * 3
        for x in range(w):
            i = base + x * 3
            v = max(px[i], px[i + 1], px[i + 2])
            if v > peak: peak = v
            if v > thresh:
                n += 1; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
    return {'pixels': n, 'bbox': (x0, y0, x1, y1) if n else None, 'peak': peak}


def judge_ass_fx(shots):
    """shots: [(pts, png)]。返回 problems, checks。"""
    problems, checks, statics = [], [], []
    m, f = MOVE, FADE
    for pts, png in shots:
        s = band_stats(png, STATIC_BAND); mv = band_stats(png, MOVE_BAND)
        rec = {'pts': round(pts, 3), 'static_pixels': s['pixels'], 'move_bbox': mv['bbox'], 'move_peak': mv['peak']}
        if 0.5 + 0.05 < pts < 3.5 - 0.05:
            statics.append((pts, s))
            if s['pixels'] < 200: problems.append(f'{pts:.2f}s 静态字幕消失（闪烁）')
        if m['start'] + 0.05 < pts < m['end'] - 0.05:
            want = m['x1'] + (m['x2'] - m['x1']) * (pts - m['start']) / (m['end'] - m['start'])
            if not mv['bbox']: problems.append(f'{pts:.2f}s \\move 字幕不见了')
            else:
                got = (mv['bbox'][0] + mv['bbox'][2]) / 2; rec['move_expected_x'] = round(want, 1); rec['move_x'] = got
                if abs(got - want) > 10: problems.append(f'{pts:.2f}s \\move 位置 x={got:.0f}，应在 {want:.0f}（跟不上路径）')
        if f['start'] + 0.05 < pts < f['end'] - 0.05:
            if pts < f['start'] + f['fin']: alpha = (pts - f['start']) / f['fin']
            elif pts > f['end'] - f['fout']: alpha = (f['end'] - pts) / f['fout']
            else: alpha = 1.0
            want = 28 + (255 - 28) * alpha; rec['fade_expected_peak'] = round(want)   # 底片有限范围灰 40 → 全范围 28
            if abs(mv['peak'] - want) > 15: problems.append(f'{pts:.2f}s \\fad 亮度 {mv["peak"]}，应约 {want:.0f}')
        checks.append(rec)
    if statics:
        counts = sorted(s['pixels'] for _, s in statics); med = counts[len(counts) // 2]
        boxes = {s['bbox'] for _, s in statics}
        for pts, s in statics:
            if med and abs(s['pixels'] - med) > med * 0.05: problems.append(f'{pts:.2f}s 静态字幕像素数 {s["pixels"]} 与中位数 {med} 相差 >5%（抖动/闪烁）')
        if len(boxes) > 1 and max(b[0] for b in boxes if b) - min(b[0] for b in boxes if b) > 1:
            problems.append(f'静态字幕位置在跳动：{sorted(boxes)}')
    return problems, checks


def judge_ass_font(png, control_png=None):
    a_ = band_stats(png, STATIC_BAND); b_ = band_stats(png, MOVE_BAND)
    problems, warnings = [], []
    if not a_['bbox'] or not b_['bbox']: return ['内嵌字体字幕没有画出来'], [], {}
    wi, ww = a_['bbox'][2] - a_['bbox'][0], b_['bbox'][2] - b_['bbox'][0]
    rec = {'width_i': wi, 'width_W': ww}
    if abs(wi - ww) > 0.08 * ww: problems.append(f'等宽字体两行宽度不同（i 行 {wi}px / W 行 {ww}px）——没用上 MKV 内嵌字体')
    if control_png:
        c1, c2 = band_stats(control_png, STATIC_BAND), band_stats(control_png, MOVE_BAND)
        if c1['bbox'] and c2['bbox']:
            cw = (c1['bbox'][2] - c1['bbox'][0], c2['bbox'][2] - c2['bbox'][0]); rec['control_widths'] = cw
            if abs(cw[0] - cw[1]) <= 0.08 * cw[1]: warnings.append('对照组（不带附件）两行也一样宽，本机可能装了同名字体，考试不够有区分度')
    return problems, warnings, rec


def ass_fx_shots(a, video, sub, out, tag):
    times = [round(0.6 + 0.2 * i, 2) for i in range(15)] + [1.2, 1.6, 2.0, 2.4, 2.8, 4.25, 4.4, 5.0, 5.6, 5.75]
    shots = []
    for t in sorted(set(times)):
        png = out / f'{tag}-{t}.png'
        png.unlink(missing_ok=True)
        code, text = qc.run_cli(a.binary, ['frame', video, '--at', t, '--out', png, '--sub', sub])
        import re
        m = re.search(r'frame pts=([\d.]+)', text)
        if code or not png.exists() or not m: return None, f'{t}s 抽帧失败：{text.strip()[-160:]}'
        shots.append((float(m.group(1)), png))
    return shots, None


def make_font_mkv(base, d, ass_path, out_mkv, attach=True):
    cmd = [FFMPEG, '-v', 'error', '-y', '-i', base, '-i', ass_path, '-map', '0:v', '-map', '1:s', '-c:v', 'copy', '-c:s', 'ass']
    if attach: cmd += ['-attach', FONT_SRC, '-metadata:s:t:0', 'mimetype=application/x-truetype-font', '-metadata:s:t:0', f'filename={FONT_SRC.name}']
    subprocess.run([str(c) for c in cmd + [out_mkv]], check=True)


def ass_fx_suite(a, report, base, d, out):
    if not a.only or a.only in 'ass_fx':
        (d / 'ass_fx.ass').write_text(ass_fx_text(), encoding='utf-8')
        shots, err = ass_fx_shots(a, base, str(d / 'ass_fx.ass'), out, 'ass_fx')
        problems, checks = ([err], []) if err else judge_ass_fx(shots)
        case = {'name': 'ass_fx', 'note': '复杂 ASS：\\move 路径、\\fad 淡入淡出、静态字幕不闪', 'checks': checks, 'problems': problems, 'warnings': [],
                'status': 'fail' if problems else 'pass'}
        report['subtitles'].append(case); print(f'[字幕] {"ass_fx":<22} {case["status"].upper()}', flush=True)
    if not a.only or a.only in 'ass_font':
        case = {'name': 'ass_font', 'note': 'MKV 内嵌字体（附件 DejaVu Sans Mono，系统未安装）', 'problems': [], 'warnings': []}
        if not FONT_SRC.exists():
            case.update(status='skip', warnings=[f'本机没有测试字体 {FONT_SRC}'])
        else:
            (d / 'ass_font.ass').write_text(ass_font_text(), encoding='utf-8')
            mkv, ctl = d / 'ass_font.mkv', d / 'ass_font_noattach.mkv'
            if a.regen or not mkv.exists(): make_font_mkv(base, d, d / 'ass_font.ass', mkv)
            if a.regen or not ctl.exists(): make_font_mkv(base, d, d / 'ass_font.ass', ctl, attach=False)
            pngs = []
            for clip in (mkv, ctl):
                png = out / f'{clip.stem}-2.0.png'; png.unlink(missing_ok=True)
                code, text = qc.run_cli(a.binary, ['frame', clip, '--at', 2.0, '--out', png, '--sub', '1'])
                pngs.append(png if png.exists() and not code else None)
            if not pngs[0]: case['problems'].append('带内嵌字体的片子抽帧失败')
            else:
                p, w, rec = judge_ass_font(pngs[0], pngs[1]); case['problems'] += p; case['warnings'] += w; case['checks'] = rec
            case['status'] = 'fail' if case['problems'] else ('warn' if case['warnings'] else 'pass')
        report['subtitles'].append(case); print(f'[字幕] {"ass_font":<22} {case["status"].upper()}', flush=True)


# ---------------------------------------------------------------- 3c. HDR 画面上的字幕颜色（Infuse 被投诉 HDR/DV 下字幕发灰）
# 字幕是 ASS 实心色块（无描边/阴影），色块内部就是确定的颜色；与同一字幕在 SDR 底片上的结果比。
SUB_PATCHES = [('白', '&H00FFFFFF'), ('黄', '&H0000FFFF'), ('红', '&H000000FF'), ('绿', '&H0000FF00'), ('蓝', '&H00FF0000'), ('肤色', '&H0073A0D2')]


def hdr_sub_text():
    lines = []
    for i, (_, col) in enumerate(SUB_PATCHES):
        x = 20 + i * 100
        lines.append(f'Dialogue: 0,{_ts(1)},{_ts(3)},Default,,0,0,0,,{{\\an7\\pos({x},280)\\bord0\\shad0\\1c{col}\\p1}}m 0 0 l 80 0 80 60 0 60{{\\p0}}\n')
    return _ass_head() + ''.join(lines)


def patch_colors(png):
    w, h, px = qc.read_rgb(png); out = []
    for i in range(len(SUB_PATCHES)):
        x0, y0 = 20 + i * 100 + 20, 280 + 15
        acc = [0, 0, 0]; n = 0
        for y in range(y0, y0 + 30, 2):
            for x in range(x0, x0 + 40, 2):
                j = (y * w + x) * 3; acc[0] += px[j]; acc[1] += px[j + 1]; acc[2] += px[j + 2]; n += 1
        out.append(tuple(c / n / 255 for c in acc))
    return out


def make_hdr_base(path, transfer):
    trc = {'pq': 'smpte2084', 'hlg': 'arib-std-b67'}[transfer]
    params = 'log-level=error' + (':hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400' if transfer == 'pq' else '')
    subprocess.run([FFMPEG, '-v', 'error', '-y', '-f', 'lavfi', '-i', 'color=c=0x303030:s=640x360:r=24:d=4', '-c:v', 'libx265', '-preset', 'veryfast',
                    '-x265-params', params, '-pix_fmt', 'yuv420p10le', '-tag:v', 'hvc1',
                    '-vf', f'setparams=range=tv:color_primaries=bt2020:color_trc={trc}:colorspace=bt2020nc',
                    '-colorspace', 'bt2020nc', '-color_primaries', 'bt2020', '-color_trc', trc, '-color_range', 'tv', str(path)], check=True)


def judge_hdr_sub(ref_cols, png, headroom):
    problems, rows = [], []
    for (pname, _), r_, g_ in zip(SUB_PATCHES, ref_cols, patch_colors(png)):
        la, lb = qc.srgb_to_lab(r_), qc.srgb_to_lab(g_)
        de = qc.delta_e2000(la, lb)
        rows.append({'patch': pname, 'sdr': [round(c * 255) for c in r_], 'hdr': [round(c * 255) for c in g_], 'deltaE': round(de, 2), 'dL': round(lb[0] - la[0], 1)})
        # SDR 屏：HDR 已映射到参考白，字幕应与 SDR 片一模一样；EDR 屏：按“HDR 字幕亮度”设定可以略暗，但不能明显发灰
        if headroom == 1 and de > 2: problems.append(f'{pname}色字幕与 SDR 片上不一致：ΔE {de:.1f}（亮度差 {lb[0] - la[0]:+.1f} L*）')
        if headroom > 1 and lb[0] < la[0] - 12: problems.append(f'{pname}色字幕在 EDR 屏上发灰：亮度比 SDR 低 {la[0] - lb[0]:.1f} L*')
    return problems, rows


def hdr_sub_suite(a, report, base, d, out):
    if a.only and a.only not in 'hdr_sub': return
    ass = d / 'hdr_sub.ass'; ass.write_text(hdr_sub_text(), encoding='utf-8')
    def shot(video, tag, extra=()):
        png = out / f'hdr_sub-{tag}.png'; png.unlink(missing_ok=True)
        code, text = qc.run_cli(a.binary, ['frame', video, '--at', 2.0, '--out', png, '--sub', str(ass), '--display-709'] + list(extra))
        return png if png.exists() and not code else None, text
    ref, text = shot(base, 'sdr')
    if not ref:
        report['subtitles'].append({'name': 'hdr_sub', 'status': 'fail', 'problems': [f'SDR 参考抽帧失败：{text[-160:]}'], 'warnings': []}); return
    ref_cols = patch_colors(ref)
    for transfer in ('pq', 'hlg'):
        clip = d / f'hdr_base_{transfer}.mkv'
        if a.regen or not clip.exists(): make_hdr_base(clip, transfer)
        for headroom in (1, 4):
            name = f'hdr_sub_{transfer}_h{headroom}'
            png, text = shot(clip, f'{transfer}-h{headroom}', ['--headroom', headroom])
            case = {'name': name, 'note': f'{"HDR10" if transfer == "pq" else "HLG"} 画面上的字幕颜色（{"SDR 屏" if headroom == 1 else f"EDR 屏 余量 {headroom}x"}）', 'problems': [], 'warnings': []}
            if not png: case['problems'].append(f'抽帧失败：{text[-160:]}')
            else:
                p_, rows = judge_hdr_sub(ref_cols, png, headroom); case['problems'] += p_; case['checks'] = rows
            case['status'] = 'fail' if case['problems'] else ('warn' if case['warnings'] else 'pass')
            report['subtitles'].append(case); print(f'[字幕] {name:<22} {case["status"].upper()}', flush=True)


# ---------------------------------------------------------------- 4. 坏文件 / 特殊文件抗压

def robust_suite(a, report):
    d = qc.SAMPLES / 'robust'; d.mkdir(parents=True, exist_ok=True)
    out = a.output / 'robust'; out.mkdir(parents=True, exist_ok=True)
    good = d / 'good.mkv'
    if a.regen or not good.exists():
        raw = d / 'good.f32'; write_beeps(raw, 10, [1, 3, 5, 7, 9]); encode_clip(good, '24', 10, X264 + ['-g', '24'], audio=(raw, ['-c:a', 'aac', '-b:a', '128k'], 0)); raw.unlink()
    data = good.read_bytes()
    rnd = random.Random(20261110)
    files = {
        'truncated': data[:int(len(data) * 0.6)],
        # 中间 3% 被随机数据覆盖（磁盘坏道、下载块错误）
        'corrupt_middle': data[:int(len(data) * 0.45)] + bytes(rnd.getrandbits(8) for _ in range(int(len(data) * 0.03))) + data[int(len(data) * 0.48):],
        'empty': b'',
        'not_media': ('这不是视频文件。' * 2000).encode('utf-8'),
    }
    for k, v in files.items(): (d / f'{k}.mkv').write_bytes(v)
    if a.regen or not (d / 'audio_only.mka').exists():
        subprocess.run([FFMPEG, '-v', 'error', '-y', '-i', good, '-map', '0:a', '-c:a', 'flac', d / 'audio_only.mka'], check=True)
        subprocess.run([FFMPEG, '-v', 'error', '-y', '-i', good, '-map', '0:v', '-c', 'copy', d / 'video_only.mp4'], check=True)
        # 两段 TS 直接拼接：第二段时间戳重新从头开始（电视录制、切片拼接常见）
        subprocess.run([FFMPEG, '-v', 'error', '-y', '-i', good, '-t', '5', '-c', 'copy', '-f', 'mpegts', d / 'seg1.ts'], check=True)
        subprocess.run([FFMPEG, '-v', 'error', '-y', '-ss', '5', '-i', good, '-t', '5', '-c', 'copy', '-output_ts_offset', '0', '-f', 'mpegts', d / 'seg2.ts'], check=True)
        (d / 'ts_discontinuity.ts').write_bytes((d / 'seg1.ts').read_bytes() + (d / 'seg2.ts').read_bytes())
        (d / 'seg1.ts').unlink(); (d / 'seg2.ts').unlink()
    cases = [
        ('truncated', 'truncated.mkv', '文件只下载了 60%', [('play', ['--start', '4', '--duration', '3'], 'continue_or_end'), ('frame', ['--at', '8.5'], 'no_hang')]),
        ('corrupt_middle', 'corrupt_middle.mkv', '文件中间有 3% 数据损坏', [('play', ['--start', '3', '--duration', '4'], 'continue')]),
        ('empty', 'empty.mkv', '0 字节文件', [('play', ['--duration', '1'], 'clean_error')]),
        ('not_media', 'not_media.mkv', '扩展名是 mkv 但其实是文本', [('play', ['--duration', '1'], 'clean_error')]),
        ('audio_only', 'audio_only.mka', '只有音轨', [('play', ['--duration', '2'], 'continue')]),
        ('video_only', 'video_only.mp4', '只有视频、没有声音', [('play', ['--duration', '2'], 'continue'), ('frame', ['--at', '6.02'], 'frame_ok')]),
        ('ts_discontinuity', 'ts_discontinuity.ts', 'TS 中间时间戳跳回开头', [('play', ['--start', '3', '--duration', '4'], 'continue')]),
    ]
    for name, fname, note, steps in cases:
        if a.only and a.only not in name: continue
        clip = d / fname; problems, details = [], []
        for cmd, extra, expect in steps:
            args = [cmd, clip] + extra + (['--mute'] if cmd == 'play' else []) + (['--out', out / f'{name}.png'] if cmd == 'frame' else [])
            t0 = time.monotonic()
            try:
                r = subprocess.run([str(a.binary)] + [str(x) for x in args], capture_output=True, text=True, timeout=25, cwd=qc.ROOT)
                code, text = r.returncode, r.stdout + r.stderr
            except subprocess.TimeoutExpired:
                problems.append(f'{cmd} 卡死（25 秒没有结束）'); continue
            secs = time.monotonic() - t0
            details.append({'cmd': cmd, 'code': code, 'seconds': round(secs, 1), 'tail': text.strip()[-200:]})
            if code < 0: problems.append(f'{cmd} 崩溃（信号 {-code}）'); continue
            import re
            m = re.search(r'played ([\d.]+)s state=(\S+) presented=(\d+)', text)
            if expect == 'clean_error':
                if code == 0 and m and float(m.group(1)) > 0.2: problems.append('坏文件居然“播放”了，应该给出清楚的错误')
                if secs > 10: problems.append(f'报错太慢（{secs:.0f} 秒）')
            elif expect in ('continue', 'continue_or_end'):
                if not m: problems.append(f'{cmd} 没有正常结束：{text.strip()[-160:]}'); continue
                played, state = float(m.group(1)), m.group(2)
                start = float(extra[extra.index('--start') + 1]) if '--start' in extra else 0
                want = float(extra[extra.index('--duration') + 1])
                if name == 'corrupt_middle' and 'hw=false' in text:
                    problems.append('遇到损坏数据后永久退回软件解码（CPU 占用会大增），应重置硬解并从下一个关键帧继续')
                if 'failed' in state: problems.append(f'播放进入失败状态：{state}')
                elif expect == 'continue' and played < start + want * 0.75:
                    problems.append(f'播放卡住了：应播到约 {start + want:.1f}s，实际只到 {played:.1f}s')
                elif expect == 'continue_or_end' and played < start + 0.5 and 'ended' not in state:
                    problems.append(f'没能继续播放（停在 {played:.1f}s，状态 {state}）')
            elif expect == 'frame_ok':
                got, err = read_barcode(out / f'{name}.png') if (out / f'{name}.png').exists() else (None, '没抽到帧')
                if err or got != int(6.02 * 24): problems.append(f'跳转抽帧不对：{err or got}')
            elif expect == 'no_hang':
                pass  # 能在时限内返回（成功或报错都行）就算通过
        case = {'name': name, 'note': note, 'details': details, 'problems': problems, 'warnings': [], 'status': 'fail' if problems else 'pass'}
        report['robust'].append(case)
        print(f'[抗压] {name:<22} {case["status"].upper()}', flush=True)
