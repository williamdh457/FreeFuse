"""对照考试：同一帧分别用 FuseCore 和 mpv 新渲染器（vo=gpu-next，即 libplacebo）抽出来比色差。

mpv 不是“标准答案”，只是业界公认质量高的参照；SDR 两边都有公式标准答案，用来校准对照环境本身。
mpv 抽帧会短暂弹出一个小窗口（约 2 秒，自动关闭）——macOS 上 gpu-next 必须有窗口上下文。
被 quality_check.py --reference 调用；也可单独 `python3 scripts/quality_reference.py [--only X]`。
"""
import json
import pathlib
import re
import subprocess

import quality_check as qc

MPV = '/opt/homebrew/bin/mpv'
MOV = qc.ROOT / 'Samples'

# name, 片子, 时间点, 色块变体名(有公式标准答案时), 说明
CASES = [
    dict(name='sdr_709', clip=qc.SAMPLES / 'video/h264_709_limited.mkv', at=1, variant='h264_709_limited', kind='sdr', note='校准：BT.709 色块'),
    dict(name='sdr_601', clip=qc.SAMPLES / 'video/h264_601_sd.mkv', at=1, variant='h264_601_sd', kind='sdr', note='校准：BT.601 色块'),
    dict(name='sdr_2020', clip=qc.SAMPLES / 'video/hevc_10bit_2020_sdr.mkv', at=1, variant='hevc_10bit_2020_sdr', kind='sdr', note='校准：BT.2020 SDR 色块'),
    dict(name='sdr_inception', clip=MOV / 'Movies/Inception (2010).mkv', at=5, kind='sdr', note='校准：真实 SDR 电影画面'),
    dict(name='hdr10_patches', clip=qc.SAMPLES / 'video/hevc_hdr10_pq.mkv', at=1, variant='hevc_hdr10_pq', kind='hdr', note='HDR10 色块（1000 nit 母版）'),
    dict(name='hlg_patches', clip=qc.SAMPLES / 'video/hevc_hlg.mkv', at=1, variant='hevc_hlg', kind='hdr', note='HLG 色块'),
    dict(name='hlg_real', clip=MOV / 'Engine/hlg.mkv', at=3, kind='hdr', note='HLG 真实片'),
    dict(name='hdr10_dune', clip=MOV / 'Movies/Dune.Part.Two.2024.2160p.HDR10.mkv', at=10, kind='hdr', note='HDR10 电影（Dune 4K）'),
    dict(name='dv_p5', clip=MOV / 'DolbyVision/Test Jellyfin 1080p DV P5.mp4', at=5, kind='dv', note='杜比视界 Profile 5（IPTPQc2）'),
    dict(name='dv_p81', clip=MOV / 'DolbyVision/Test Jellyfin 1080p DV P8.1.mp4', at=5, kind='dv', note='杜比视界 Profile 8.1（HDR10 底层 + RPU）'),
]

# 两种 mpv 设置：aligned = 尽量和 FuseCore 用同一套规则（BT.2390、不测峰值、裁剪色域），量“实现误差”；
# default = mpv 自己的默认（自动曲线 + 峰值检测 + 感知色域映射），量“观感差异”，只作参考不判失败。
MPV_PROFILES = {
    'aligned': ['--tone-mapping=bt.2390', '--hdr-compute-peak=no', '--gamut-mapping-mode=clip', '--hdr-contrast-recovery=0'],
    # 只换色域映射：同曲线 + libplacebo 感知色域映射，单独量“超出 BT.709 的颜色”怎么收
    'perceptual': ['--tone-mapping=bt.2390', '--hdr-compute-peak=no', '--gamut-mapping-mode=perceptual', '--hdr-contrast-recovery=0'],
    'default': [],
}

SHOT_LUA = '''
local out = mp.get_opt("shot-out")
local done = false
local tries = 0
local function shoot()
  tries = tries + 1
  local ok = mp.command_native({"screenshot-to-file", out, "video"})
  if ok == nil and tries < 8 then mp.add_timeout(1.0, shoot) return end
  print("SHOT-PTS=" .. tostring(mp.get_property_number("time-pos")) .. " TRIES=" .. tries)
  mp.command("quit")
end
mp.observe_property("time-pos", "number", function(_, t)
  if done or t == nil then return end
  done = true
  mp.add_timeout(1.0, shoot)
end)
'''


def mpv_frame(clip, at, out, profile, tmp):
    lua = tmp / 'shot.lua'
    lua.write_text(SHOT_LUA)
    out.unlink(missing_ok=True)
    cmd = [MPV, '--no-config', '--msg-level=all=error,cplayer=info,shot=info', '--vo=gpu-next', '--gpu-api=vulkan', '--gpu-context=macvk', '--hwdec=no',
           f'--start={at}', '--hr-seek=yes', '--pause=yes', '--ao=null', '--geometry=320x180', '--screenshot-sw=no', '--target-colorspace-hint=no',
           '--screenshot-tag-colorspace=no', '--screenshot-high-bit-depth=no', f'--script={lua}', f'--script-opts=shot-out={out}'] + MPV_PROFILES[profile] + [str(clip)]
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
        log = r.stdout + r.stderr
    except subprocess.TimeoutExpired:
        return None, 'mpv 60 秒没有出图'
    m = re.search(r'SHOT-PTS=([\d.]+)', log)
    return (float(m.group(1)) if m and out.exists() else None), log


def mpv_frame_stable(clip, at, out, profile, tmp):
    """mpv 偶尔会给出固定形态的异常帧（实测：DV P5 偶尔没套 RPU 变青色、HLG 偶尔整体偏亮）。
    至少截两次，两次一致（平均 ΔE<0.3）才采用；不一致再截，最多 4 次，取与其他结果一致的那张。"""
    shots, log = [], ''
    for n in range(4):
        path = out.with_name(f'{out.stem}-try{n}.png')
        pts, log = mpv_frame(clip, at, path, profile, tmp)
        if pts is None: continue
        for prev_pts, prev in shots:
            if compare(prev, path, psnr=False)['deltaE_mean'] < 0.3:
                path.replace(out)
                for _, x in shots: x.unlink(missing_ok=True)
                return pts, log, n + 1
        shots.append((pts, path))
    for _, x in shots: x.unlink(missing_ok=True)
    return None, (log + f'\nmpv {len(shots)} 次截图互相不一致或失败，放弃'), 4


def fc_frame(binary, clip, at, out):
    out.unlink(missing_ok=True)
    code, log = qc.run_cli(binary, ['frame', clip, '--at', at, '--out', out, '--display-709'], timeout=60)
    m = re.search(r'frame pts=([\d.]+)', log)
    return (float(m.group(1)) if m and out.exists() and not code else None), log


def to_fusecore_encoding(src, dst):
    """mpv 截图的 HDR→SDR 结果按 sRGB 显示约定编码（实测暗部符合 2.2 伽马：10/20/30% 灰 → 20/45/70），
    FuseCore 按 BT.1886（2.4 伽马、203 nit 参考白）编码。先把 mpv 换算到 FuseCore 的约定，再比的才是色调映射/调色本身。
    SDR 片两边都原样输出信号值，不需要换算。"""
    subprocess.run([qc.FFMPEG, '-v', 'error', '-y', '-i', str(src), '-vf', "format=rgb24,lutrgb=r='255*pow(val/255\\,2.2/2.4)':g='255*pow(val/255\\,2.2/2.4)':b='255*pow(val/255\\,2.2/2.4)'",
                    '-frames:v', '1', str(dst)], check=True)


def small_rgb(png, w=240):
    """缩到 240 宽（面积平均），抵消缩放核/亚像素差异，只比颜色。"""
    r = subprocess.run([qc.FFMPEG, '-v', 'error', '-i', str(png), '-vf', f'scale={w}:-2:flags=area', '-f', 'rawvideo', '-pix_fmt', 'rgb24', '-'], capture_output=True, check=True)
    return r.stdout


def compare(png_a, png_b, psnr=True):
    psnr_db = 0.0
    if psnr:
        out = subprocess.run([qc.FFMPEG, '-hide_banner', '-i', png_a, '-i', png_b, '-lavfi', 'psnr', '-f', 'null', '-'], capture_output=True, text=True).stderr
        m = re.search(r'average:([\d.]+|inf)', out)
        psnr_db = float('inf') if m and m.group(1) == 'inf' else float(m.group(1)) if m else 0.0
    a, b = small_rgb(png_a), small_rgb(png_b)
    des, lum, ca, cb = [], [], 0.0, 0.0
    for i in range(0, min(len(a), len(b)) - 2, 3):
        la = qc.srgb_to_lab((a[i] / 255, a[i + 1] / 255, a[i + 2] / 255)); lb = qc.srgb_to_lab((b[i] / 255, b[i + 1] / 255, b[i + 2] / 255))
        des.append(qc.delta_e2000(la, lb)); lum.append(lb[0] - la[0])
        ca += (la[1] ** 2 + la[2] ** 2) ** 0.5; cb += (lb[1] ** 2 + lb[2] ** 2) ** 0.5
    des.sort()
    return {'psnr_db': 'inf' if psnr_db == float('inf') else round(psnr_db, 1), 'deltaE_mean': round(sum(des) / len(des), 2),
            'deltaE_p95': round(des[int(len(des) * 0.95)], 2), 'deltaE_max': round(des[-1], 2),
            # 正数 = mpv 比 FuseCore 亮（L* 单位）
            'lightness_bias': round(sum(lum) / len(lum), 2),
            # FuseCore 平均饱和度(C*) / mpv 平均饱和度；<1 = FuseCore 更淡
            'chroma_ratio': round(ca / cb, 3) if cb else None}


def patch_compare(variant, png_fc, png_mpv):
    v = next(x for x in qc.VIDEO_VARIANTS if x['name'] == variant)
    a, b = qc.judge_video(v, png_fc), qc.judge_video(v, png_mpv)
    rows = []
    for pa, pb in zip(a.get('patches', []), b.get('patches', [])):
        rows.append({'patch': pa['patch'], 'fusecore': pa['got'], 'mpv': pb['got'], 'formula': pa['expected'],
                     'deltaE_fc_vs_mpv': round(qc.delta_e2000(qc.srgb_to_lab([x / 255 for x in pa['got']]), qc.srgb_to_lab([x / 255 for x in pb['got']])), 2),
                     'deltaE_fc_vs_formula': pa['deltaE'], 'deltaE_mpv_vs_formula': pb['deltaE']})
    return rows


def judge(case, cmp, profile):
    """SDR：两边都有标准答案，必须一致（校准不过说明对照环境本身有问题）。HDR/DV：mpv 只是参照，超阈值记“提醒”。"""
    problems, warnings = [], []
    mean, p95 = cmp['deltaE_mean'], cmp['deltaE_p95']
    if case['kind'] == 'sdr':
        if mean > 1.0 or p95 > 2.5: problems.append(f'SDR 校准不一致：平均 ΔE {mean}、95% ΔE {p95}')
    elif profile == 'aligned':
        if mean > 2.0 or p95 > 5.0:
            warnings.append(f'与 mpv（同规则）差异明显：平均 ΔE {mean}、95% ΔE {p95}、亮度偏差 {cmp["lightness_bias"]:+} L*')
    return problems, warnings


def reference_suite(a, report):
    tmp = a.output / 'reference'; tmp.mkdir(parents=True, exist_ok=True)
    for case in CASES:
        if a.only and a.only not in case['name']: continue
        if case.get('variant') and not case['clip'].exists():
            case['clip'].parent.mkdir(parents=True, exist_ok=True)
            qc.make_video(next(x for x in qc.VIDEO_VARIANTS if x['name'] == case['variant']), case['clip'])
        if not case['clip'].exists():
            report['reference'].append({'name': case['name'], 'note': case['note'], 'status': 'skip', 'problems': [], 'warnings': [f'缺样片 {case["clip"].name}']})
            print(f'[对照] {case["name"]:<16} SKIP（缺样片）', flush=True)
            continue
        fc_png = tmp / f'{case["name"]}-fusecore.png'
        pts, log = fc_frame(a.binary, case['clip'], case['at'], fc_png)
        if pts is None:
            report['reference'].append({'name': case['name'], 'note': case['note'], 'status': 'fail', 'problems': [f'FuseCore 抽帧失败：{log.strip()[-300:]}'], 'warnings': []})
            print(f'[对照] {case["name"]:<16} FuseCore 抽帧失败', flush=True)
            continue
        for profile in ('aligned', 'perceptual', 'default') if case['kind'] != 'sdr' else ('aligned',):
            mpv_png = tmp / f'{case["name"]}-mpv-{profile}.png'
            # 用 FuseCore 实际给出的那一帧的 pts 让 mpv 精确跳过去，保证是同一帧
            mpts, mlog, shots = mpv_frame_stable(case['clip'], f'{pts + 0.002:.3f}', mpv_png, profile, tmp)
            item = {'name': case['name'], 'decoder': f'mpv-{profile}', 'note': case['note'], 'kind': case['kind'], 'fusecore_pts': pts, 'mpv_pts': mpts, 'mpv_shots': shots}
            if mpts is None:
                item.update(status='fail', problems=[f'mpv 抽帧失败：{mlog.strip()[-300:]}'], warnings=[])
            else:
                if case['kind'] != 'sdr':
                    conv = tmp / f'{case["name"]}-mpv-{profile}-as-fusecore.png'; to_fusecore_encoding(mpv_png, conv); mpv_png = conv
                cmp = compare(fc_png, mpv_png); item.update(cmp)
                if case.get('variant'): item['patches'] = patch_compare(case['variant'], fc_png, mpv_png)
                problems, warnings = judge(case, cmp, profile)
                if abs(mpts - pts) > 0.03: warnings.append(f'两边帧时间不同（FuseCore {pts:.3f}s / mpv {mpts:.3f}s），差异可能含画面内容变化')
                item.update(status='fail' if problems else ('warn' if warnings else 'pass'), problems=problems, warnings=warnings)
            report['reference'].append(item)
            extra = f'平均ΔE {item.get("deltaE_mean")}  95%ΔE {item.get("deltaE_p95")}  亮度 {item.get("lightness_bias", 0):+}  PSNR {item.get("psnr_db")}  饱和度比 {item.get("chroma_ratio")}' if 'deltaE_mean' in item else ''
            print(f'[对照] {case["name"]:<16} {profile:<8} {item["status"].upper():<5} {extra}  (mpv 截 {shots} 次)', flush=True)


if __name__ == '__main__':
    import argparse, sys, time
    p = argparse.ArgumentParser()
    p.add_argument('--binary', type=pathlib.Path, default=qc.ROOT / '.build/debug/fusecore-cli')
    p.add_argument('--output', type=pathlib.Path, default=qc.ROOT / '.build/quality')
    p.add_argument('--only')
    a = p.parse_args()
    report = {'reference': []}
    reference_suite(a, report)
    (a.output / 'reference.json').write_text(json.dumps(report, indent=2, ensure_ascii=False))
    sys.exit(1 if any(i['status'] == 'fail' for i in report['reference']) else 0)
