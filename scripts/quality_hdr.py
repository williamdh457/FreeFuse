"""HDR 亮度跟屏幕 / 高光不裁切考试（scripts/quality_check.sh --hdr）。

测试片全部由公式生成（10bit 有限范围 PQ，x265 无损，setparams 只打标签），8 像素一阶的阶梯渐变，
每一阶的“源亮度”直接由写进文件的整数码值反算，作为标准答案；不拿任何播放器当标准。
内核用 `frame --headroom H --dump-linear` 输出浮点线性结果（1.0 = 203 nit 参考白），H 取 1/2/4/8，
即 SDR 屏、以及屏幕峰值 406/812/1624 nit 的 EDR 屏。

判定：
  (1) 每个余量下亮度随源单调不减，母版峰值以内“平顶”（输出不再变亮）连续段 ≤ 画面宽 2%；
      超出母版峰值的部分只要求不倒退。
  (2) 参考白(203 nit)以下的中间调在各余量之间相差 ≤ 2%（SDR 屏 H=1 无法同时保住 203 nit 与高光，单独说明）。
  (3) 母版峰值 ≤ 屏幕峰值时原样输出（误差 ≤ 1%）。
  (4) 饱和色渐变：输出色相与源像素色相相差 ≤ 5°（色相在 CIELab 中计算，白点取 1 nit，使所有采样点都在立方根区，
      此时色相与亮度缩放无关；颜色选 BT.709 色域内、不贴边的饱和色）。
"""
import array
import math
import re
import subprocess

from quality_check import FFMPEG, SAMPLES, run_cli

W, H = 1920, 256
STEP = 8
NSTEPS = W // STEP
HEADROOMS = (1, 2, 4, 8)
SDR_WHITE = 203.0

M1, M2, C1, C2, C3 = 0.1593017578125, 78.84375, 0.8359375, 18.8515625, 18.6875


def pq_oetf(nits):
    y = (max(nits, 0) / 10000) ** M1
    return ((C1 + C2 * y) / (1 + C3 * y)) ** M2


def pq_eotf(e):
    p = max(e, 0) ** (1 / M2)
    return 10000 * (max(p - C1, 0) / (C2 - C3 * p)) ** (1 / M1)


KR, KB = 0.2627, 0.0593
TO_XYZ = {  # linear RGB -> XYZ (D65)
    'bt2020': ((0.6370, 0.1446, 0.1689), (0.2627, 0.6780, 0.0593), (0.0000, 0.0281, 1.0610)),
    'p3': ((0.4866, 0.2657, 0.1982), (0.2290, 0.6917, 0.0793), (0.0000, 0.0451, 1.0439)),
    'srgb': ((0.4124, 0.3576, 0.1805), (0.2126, 0.7152, 0.0722), (0.0193, 0.1192, 0.9505)),
}
M709_2020 = ((0.6274, 0.3293, 0.0433), (0.0691, 0.9195, 0.0114), (0.0164, 0.0880, 0.8956))


def mat(m, v): return tuple(sum(m[r][c] * v[c] for c in range(3)) for r in range(3))


def encode(rgb2020_nits):
    """linear BT.2020 nits -> (Y, Cb, Cr) 10bit limited codes."""
    r, g, b = (pq_oetf(c) for c in rgb2020_nits)
    y = KR * r + (1 - KR - KB) * g + KB * b
    cb = (b - y) / (2 * (1 - KB)); cr = (r - y) / (2 * (1 - KR))
    return tuple(min(1023, max(0, round(v))) for v in (64 + 876 * y, 512 + 896 * cb, 512 + 896 * cr))


def decode(codes):
    """10bit limited codes -> linear BT.2020 nits（标准答案：完全按写进文件的码值反算）。"""
    y = (codes[0] - 64) / 876; cb = (codes[1] - 512) / 896; cr = (codes[2] - 512) / 896
    r = y + 2 * (1 - KR) * cr; b = y + 2 * (1 - KB) * cb
    g = (y - KR * r - KB * b) / (1 - KR - KB)
    return tuple(pq_eotf(min(max(c, 0), 1)) for c in (r, g, b))


# 渐变：(名字, 母版峰值, 说明, 生成每阶码值的函数, 裁剪上限 nit 或 None)
def gray_steps(top_nits, clip_nits=None):
    out = []
    e_top = pq_oetf(top_nits)
    for i in range(NSTEPS):
        nits = pq_eotf(e_top * i / (NSTEPS - 1))
        if clip_nits is not None: nits = min(nits, clip_nits)
        out.append(encode((nits,) * 3))
    return out


# BT.709 色域内、远离边界的饱和色（线性 709，最大分量 1），换到 BT.2020 后按亮度缩放
COLORS = [('橙红', (1.0, 0.30, 0.08)), ('青绿', (0.12, 1.0, 0.40)), ('蓝紫', (0.30, 0.22, 1.0)), ('品红', (0.85, 0.18, 0.75))]


def color_steps(rgb709, top_nits):
    base = mat(M709_2020, rgb709); m = max(base)
    lo, hi = pq_oetf(0.5), pq_oetf(top_nits)
    out = []
    for i in range(NSTEPS):
        peak = pq_eotf(lo + (hi - lo) * i / (NSTEPS - 1))  # 最大通道的亮度，PQ 均匀分布
        out.append(encode(tuple(c / m * peak for c in base)))
    return out


CLIPS = [
    dict(name='pq_ramp_m1000', master=1000, note='灰阶 0→4000 nit，母版 1000 nit', bands=lambda: [gray_steps(4000)]),
    dict(name='pq_ramp_m600', master=600, note='灰阶 0→4000 nit，母版 600 nit', bands=lambda: [gray_steps(4000)]),
    dict(name='pq_colors_m1000', master=1000, note='BT.2020 饱和色 0.5→1000 nit，母版 1000 nit', bands=lambda: [color_steps(c, 1000) for _, c in COLORS]),
]


def make_clip(clip, out, bands=None):
    bands = bands or clip['bands']()
    rows = H // len(bands)
    yp, up, vp = bytearray(W * H * 2), bytearray(W * H // 2), bytearray(W * H // 2)
    for bi, steps in enumerate(bands):
        yrow = b''.join(int(c[0]).to_bytes(2, 'little') * STEP for c in steps)
        urow = b''.join(int(c[1]).to_bytes(2, 'little') * (STEP // 2) for c in steps)
        vrow = b''.join(int(c[2]).to_bytes(2, 'little') * (STEP // 2) for c in steps)
        for y in range(bi * rows, (bi + 1) * rows):
            yp[y * W * 2:(y + 1) * W * 2] = yrow
        for y in range(bi * rows // 2, (bi + 1) * rows // 2):
            up[y * W:(y + 1) * W] = urow; vp[y * W:(y + 1) * W] = vrow
    raw = out.with_suffix('.yuv'); raw.write_bytes(bytes(yp + up + vp))
    m = clip['master']
    params = (f'log-level=error:lossless=1:hdr10=1:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)'
              f'L({m * 10000},1):max-cll={m},{min(m, 400)}')
    cmd = [FFMPEG, '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'yuv420p10le', '-s', f'{W}x{H}', '-r', '24', '-stream_loop', '47', '-i', raw,
           '-c:v', 'libx265', '-preset', 'fast', '-x265-params', params, '-pix_fmt', 'yuv420p10le', '-tag:v', 'hvc1',
           '-vf', 'setparams=range=tv:color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc',
           '-colorspace', 'bt2020nc', '-color_primaries', 'bt2020', '-color_trc', 'smpte2084', '-color_range', 'tv', out]
    subprocess.run([str(c) for c in cmd], check=True)
    raw.unlink()
    return bands


def render(a, clip_path, headroom, tag, extra=()):
    f32 = a.output / 'hdr' / f'{tag}-h{headroom}.f32'; png = f32.with_suffix('.png')
    code, out = run_cli(a.binary, ['frame', clip_path, '--at', '1', '--out', png, '--headroom', headroom, '--dump-linear', f32, *extra])
    m = re.search(r'linear (\d+)x(\d+) space=(\S+)', out)
    if code or not m or not f32.exists(): return None, f'抽帧失败：{out.strip()[-300:]}'
    w, h, space = int(m.group(1)), int(m.group(2)), m.group(3)
    if (w, h) != (W, H): return None, f'输出尺寸 {w}x{h} ≠ {W}x{H}'
    px = array.array('f'); px.frombytes(f32.read_bytes())
    dec = re.search(r'decoder=(.*?) hw=(\w+)', out)
    return {'px': px, 'space': 'p3' if 'DisplayP3' in space else 'srgb', 'decoder': dec.group(1) if dec else '?', 'hw': dec.group(2) if dec else '?'}, None


def step_rgb(r, band, nbands, i):
    """一阶中间 4 列、带中间一半行的平均线性 RGB（单位 nit）。"""
    rows = H // nbands; y0, y1 = band * rows + rows // 4, band * rows + rows * 3 // 4
    acc = [0.0, 0.0, 0.0]; n = 0; px = r['px']
    for y in range(y0, y1, 4):
        for x in range(i * STEP + 2, i * STEP + 6):
            k = (y * W + x) * 4
            acc[0] += px[k]; acc[1] += px[k + 1]; acc[2] += px[k + 2]; n += 1
    return tuple(v / n * SDR_WHITE for v in acc)


def lum(rgb, space): return mat(TO_XYZ[space], rgb)[1]


def lab_hue(rgb, space):
    x, y, z = mat(TO_XYZ[space], rgb)
    wn = (0.95047, 1.0, 1.08883)  # 白点 1 nit：所有判定点都在立方根区，色相与亮度缩放无关
    f = [max(v / n, 0) ** (1 / 3) for v, n in zip((x, y, z), wn)]
    a, b = 500 * (f[0] - f[1]), 200 * (f[1] - f[2])
    return math.degrees(math.atan2(b, a)) % 360, math.hypot(a, b)


def judge_ramp(clip, steps, results, peak_override=None):
    """steps: 每阶源码值；results: {headroom: render}。返回 (problems, warnings, detail)。"""
    master = peak_override or clip['master']
    src = [lum(decode(c), 'bt2020') for c in steps]
    problems, warnings, detail = [], [], {}
    outs = {}
    for hr, r in results.items():
        out = [lum(step_rgb(r, 0, 1, i), r['space']) for i in range(NSTEPS)]
        outs[hr] = out
        screen = SDR_WHITE * hr
        # (1) 单调 + 平顶
        back = [i for i in range(1, NSTEPS) if out[i] < out[i - 1] * (1 - 2e-3) - 0.02]
        if back:
            i = back[0]
            problems.append(f'余量 {hr}：源 {src[i - 1]:.0f}→{src[i]:.0f} nit 时输出反而变暗（{out[i - 1]:.1f}→{out[i]:.1f} nit），共 {len(back)} 处')
        run = best = 0; best_end = 0
        for i in range(1, NSTEPS):
            if src[i] > master * 1.001: break
            if src[i - 1] < 0.1: continue  # 0.1 nit 以下是 PQ 底部 / fp16 精度，不算裁切
            flat = out[i] <= out[i - 1] * (1 + 1e-3) and src[i] > src[i - 1] * 1.002
            run = run + 1 if flat else 0
            if run > best: best, best_end = run, i
        flat_pct = best * STEP / W * 100
        if flat_pct > 2:
            problems.append(f'余量 {hr}：母版峰值以内有 {flat_pct:.1f}% 宽的平顶（源 {src[best_end - best]:.0f}→{src[best_end]:.0f} nit 输出都停在 {out[best_end]:.0f} nit），高光被裁切')
        top = max(o for s, o in zip(src, out) if s <= master * 1.001)
        reach = min(master, screen)
        if top < reach * 0.95: warnings.append(f'余量 {hr}：母版峰值处只输出 {top:.0f} nit，没用满可用的 {reach:.0f} nit')
        if top > screen * 1.01: problems.append(f'余量 {hr}：输出 {top:.0f} nit 超过屏幕峰值 {screen:.0f} nit')
        # (3) 母版峰值 ≤ 屏幕峰值：原样输出
        ident_err = None
        if master <= screen:
            errs = [(abs(o - s) / s, s, o) for s, o in zip(src, out) if 0.5 <= s <= master * 0.999]
            worst = max(errs)
            ident_err = round(worst[0] * 100, 2)
            if worst[0] > 0.01: problems.append(f'余量 {hr}（屏幕 {screen:.0f} ≥ 母版 {master} nit）应原样输出，但源 {worst[1]:.1f} nit 输出 {worst[2]:.1f} nit（差 {worst[0] * 100:.1f}%）')
        above = [o for s, o in zip(src, out) if s > master * 1.001]
        detail[f'h{hr}'] = {'screen_nits': screen, 'decoder': r['decoder'], 'hw': r['hw'], 'flat_pct': round(flat_pct, 1), 'top_nits': round(top, 1),
                            'identity_max_err_pct': ident_err, 'above_master_nits': [round(min(above), 1), round(max(above), 1)] if above else None,
                            'samples': [[round(s, 2), round(o, 2)] for k, (s, o) in enumerate(zip(src, out)) if k % 12 == 0]}
    # (2) 中间调随屏幕的稳定性：H≥2 时 ≤203 nit 全部；H=1 单独列出
    hrs = sorted(outs)
    for lo_nits, hi_nits, group, strict in ((0.1, SDR_WHITE, [h for h in hrs if h >= 2], True), (0.1, SDR_WHITE, hrs, False)):
        if len(group) < 2: continue
        worst = (0, 0, 0, 0)
        for i, s in enumerate(src):
            if not lo_nits <= s <= hi_nits: continue
            vals = [outs[h][i] for h in group]
            d = (max(vals) - min(vals)) / max(min(vals), 1e-6)
            if d > worst[0]: worst = (d, s, min(vals), max(vals))
        key = 'midtone_spread_pct_h2plus' if strict else 'midtone_spread_pct_all'
        detail[key] = round(worst[0] * 100, 2)
        if worst[0] > 0.02:
            msg = (f'余量 {"/".join(map(str, group))} 之间，源 {worst[1]:.0f} nit 的中间调输出 {worst[2]:.0f}～{worst[3]:.0f} nit，'
                   f'相差 {worst[0] * 100:.1f}%（画面整体亮度随屏幕变化）')
            if strict: problems.append(msg)
            else:
                # SDR 屏(203 nit 峰值)要给高光留余地，参考白附近必然压一点；只要 100 nit 以下稳定就算设计取舍
                lo_ok = max(((max(outs[h][i] for h in hrs) - min(outs[h][i] for h in hrs)) / max(min(outs[h][i] for h in hrs), 1e-6), s)
                            for i, s in enumerate(src) if 0.1 <= s <= 100)
                detail['midtone_spread_pct_all_le100'] = round(lo_ok[0] * 100, 2)
                (problems if lo_ok[0] > 0.02 else warnings).append(
                    msg + (f'；100 nit 以下也差 {lo_ok[0] * 100:.1f}%' if lo_ok[0] > 0.02 else '；100 nit 以下差 ≤2%，属 SDR 屏为高光留余地的压缩'))
    return problems, warnings, detail


def judge_colors(clip, bands, results):
    problems, warnings, detail = [], [], {}
    master = clip['master']
    for hr, r in results.items():
        per = {}
        for bi, (name, _) in enumerate(COLORS):
            worst = (0, 0, 0, 0); n = 0; washed = 0
            for i, codes in enumerate(bands[bi]):
                s = decode(codes)
                if not 2 <= max(s) <= master * 0.999: continue
                o = step_rgb(r, bi, len(COLORS), i)
                h0, c0 = lab_hue(s, 'bt2020'); h1, c1 = lab_hue(o, r['space'])
                if c0 < 1: continue
                n += 1
                if c1 < c0 * 0.05: washed += 1
                dh = min(abs(h0 - h1), 360 - abs(h0 - h1))
                if dh > worst[0]: worst = (dh, lum(s, 'bt2020'), h0, h1)
            per[name] = {'max_hue_shift_deg': round(worst[0], 2), 'at_nits': round(worst[1], 1), 'src_hue': round(worst[2], 1), 'out_hue': round(worst[3], 1), 'points': n}
            if worst[0] > 5: problems.append(f'余量 {hr}：{name} 在源亮度 {worst[1]:.0f} nit 处色相偏 {worst[0]:.1f}°（源 {worst[2]:.0f}°→输出 {worst[3]:.0f}°）')
            elif worst[0] > 3: warnings.append(f'余量 {hr}：{name} 最大色相偏 {worst[0]:.1f}°')
            if washed: problems.append(f'余量 {hr}：{name} 有 {washed} 阶几乎没了颜色')
        detail[f'h{hr}'] = per
    return problems, warnings, detail


def hdr_suite(a, report):
    d = SAMPLES / 'hdr'; d.mkdir(parents=True, exist_ok=True); (a.output / 'hdr').mkdir(parents=True, exist_ok=True)
    for clip in CLIPS:
        if a.only and a.only not in clip['name']: continue
        path = d / f'{clip["name"]}.mkv'
        bands = clip['bands']()
        if a.regen or not path.exists(): make_clip(clip, path, bands)
        results, errs = {}, []
        for hr in HEADROOMS:
            r, err = render(a, path, hr, clip['name'])
            if err: errs.append(f'余量 {hr}：{err}')
            else: results[hr] = r
        case = {'name': clip['name'], 'note': clip['note']}
        if errs: case.update(status='fail', problems=errs, warnings=[])
        else:
            p, w, det = (judge_colors(clip, bands, results) if 'colors' in clip['name'] else judge_ramp(clip, bands[0], results))
            case.update(status='fail' if p else ('warn' if w else 'pass'), problems=p, warnings=w, detail=det)
        report['hdr'].append(case)
        print(f'[HDR] {clip["name"]:<18} {case["status"].upper()}', flush=True)
        if errs or 'colors' in clip['name']: continue
        # 硬解与软解必须用同一套母版/MaxCLL 参数：屏幕峰值 812 nit（余量 4）时两条路线逐阶比较
        sw, err = render(a, path, 4, clip['name'] + '-sw', ['--sw'])
        cmp = {'name': clip['name'], 'decoder': 'hw-vs-sw', 'note': '硬解/软解 HDR 元数据与色调映射一致（余量 4）', 'problems': [], 'warnings': []}
        if err: cmp['problems'].append(err)
        else:
            src = [lum(decode(c), 'bt2020') for c in bands[0]]
            hw_o = [lum(step_rgb(results[4], 0, 1, i), 'p3') for i in range(NSTEPS)]
            sw_o = [lum(step_rgb(sw, 0, 1, i), 'p3') for i in range(NSTEPS)]
            worst = max((abs(h - w) / max(w, 1e-6), s, h, w) for s, h, w in zip(src, hw_o, sw_o) if s >= 0.1)
            cmp['max_diff_pct'] = round(worst[0] * 100, 2)
            if worst[0] > 0.01:
                cmp['problems'].append(f'源 {worst[1]:.0f} nit：硬解({results[4]["decoder"]})输出 {worst[2]:.0f} nit，软解({sw["decoder"]}) {worst[3]:.0f} nit，'
                                       f'相差 {worst[0] * 100:.1f}%（多半是一条路线没读到片内 SEI 的母版/MaxCLL 元数据）')
        cmp['status'] = 'fail' if cmp['problems'] else 'pass'
        report['hdr'].append(cmp)
        print(f'[HDR] {clip["name"]:<18} 硬/软一致 {cmp["status"].upper()}', flush=True)


def selftest_cases(a, out_dir, bad_dir):
    """故意做坏：(1) 片源高光被削平在 400 nit，按正常渐变判；(2) 用硬裁切色调映射（--tonemap clip）。"""
    out = []
    clip = CLIPS[0]
    honest = gray_steps(4000)
    bad = bad_dir / 'hdr_ramp_clipped.mkv'
    make_clip(clip, bad, [gray_steps(4000, clip_nits=400)])
    a2 = type(a)(**{**vars(a), 'output': out_dir})
    (out_dir / 'hdr').mkdir(parents=True, exist_ok=True)
    results = {}
    for hr in (1, 8):
        r, err = render(a2, bad, hr, 'selftest_clipped')
        if r: results[hr] = r
    p = judge_ramp(clip, honest, results)[0] if results else ['抽帧失败']
    out.append(('HDR 片源高光被削平（400 nit 以上全部一样亮）', {'status': 'fail' if p else 'pass', 'problems': p}))
    good = SAMPLES / 'hdr' / f'{clip["name"]}.mkv'
    if not good.exists(): good.parent.mkdir(parents=True, exist_ok=True); make_clip(clip, good)
    r, err = render(a2, good, 2, 'selftest_tmclip', ['--tonemap', 'clip'])
    p = judge_ramp(clip, honest, {2: r})[0] if r else [err]
    out.append(('色调映射硬裁切（--tonemap clip，406 nit 以上一刀切）', {'status': 'fail' if p else 'pass', 'problems': p}))
    return out
