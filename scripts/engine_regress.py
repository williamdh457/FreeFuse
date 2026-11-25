#!/usr/bin/env python3
"""Offline engine regression; no downloads, UI, proxy changes, or network configuration changes."""
import argparse
import datetime
import json
import pathlib
import re
import subprocess
import time

ROOT = pathlib.Path(__file__).resolve().parents[1]
p = argparse.ArgumentParser()
p.add_argument('--binary', type=pathlib.Path, default=ROOT / '.build/release/fusecore-cli')
p.add_argument('--output', type=pathlib.Path, default=ROOT / '.build/regression')
p.add_argument('--duration', type=float, default=2)
a = p.parse_args()
a.output.mkdir(parents=True, exist_ok=True)
if not a.binary.exists():
    raise SystemExit('Build first: scripts/bootstrap_dovi.sh && swift build -c release')
report = {'utc': datetime.datetime.now(datetime.timezone.utc).isoformat(), 'binary': str(a.binary), 'cases': [], 'failures': 0,
          'notes': ['Headless syncErr measures clock vs frame PTS, not physical audio/video output.',
                    'Native/software render comparisons test path parity, not independent Dolby certification.']}

def run(args, timeout=35):
    started = time.monotonic()
    result = subprocess.run([str(v) for v in args], cwd=ROOT, text=True, capture_output=True, timeout=timeout)
    text = result.stdout + result.stderr
    if result.returncode:
        raise RuntimeError(f'exit={result.returncode}: {text[-1500:]}')
    return {'seconds': round(time.monotonic() - started, 3), 'output': text}

paths = ['Engine/avsync.mp4', 'Engine/hlg.mkv', 'Engine/av1.mkv', 'Engine/interlaced.ts', 'Engine/eac3_51.mkv',
         'Movies/Inception (2010).mkv', 'Movies/Dune.Part.Two.2024.2160p.HDR10.mkv',
         'DolbyVision/Test Jellyfin 1080p DV P5.mp4', 'DolbyVision/Test Jellyfin 1080p DV P8.1.mp4']
for index, path in enumerate(paths):
    file = ROOT / 'Samples' / path
    case = {'file': path}
    try:
        case['probe'] = run([a.binary, 'probe', file])
        case['seek'] = run([a.binary, 'seek-test', file])
        if 'PASS' not in case['seek']['output']:
            raise RuntimeError('seek did not report PASS')
        image = a.output / f'{index}-native.png'
        case['frame'] = run([a.binary, 'frame', file, '--at', '3', '--out', image])
        case['play'] = run([a.binary, 'play', file, '--duration', a.duration, '--mute'])
        if 'failed(' in case['play']['output']:
            raise RuntimeError('player entered failed state')
        if path == 'Movies/Inception (2010).mkv':
            reference = a.output / 'ffmpeg-sdr.png'
            # Untagged HD: players (and FuseCore) assume BT.709 with standard MPEG-2/H.264 left-sited 4:2:0 chroma;
            # FFmpeg's swscale defaults to center-sited chroma unless in_h_chr_pos=0:in_v_chr_pos=128 is given.
            run(['/opt/homebrew/bin/ffmpeg', '-v', 'error', '-y', '-ss', '3', '-i', file, '-frames:v', '1',
                 '-vf', 'scale=in_color_matrix=bt709:out_color_matrix=bt709:in_range=tv:out_range=pc:in_h_chr_pos=0:in_v_chr_pos=128:flags=bilinear+accurate_rnd+full_chroma_int', reference])
            comparison = run(['/opt/homebrew/bin/ffmpeg', '-hide_banner', '-i', image, '-i', reference, '-lavfi', 'psnr', '-f', 'null', '-'])
            score = re.search(r'average:([\d.]+|inf)', comparison['output'])
            if not score: raise RuntimeError('missing PSNR')
            numeric_score = float(score.group(1))
            case['sdr_psnr_db'] = 'inf' if score.group(1) == 'inf' else numeric_score
            if numeric_score < 38: raise RuntimeError('SDR PSNR below 38dB')
        case['status'] = 'passed'
    except Exception as error:
        case['status'] = 'failed'; case['error'] = str(error); report['failures'] += 1
    report['cases'].append(case)
    print(path, case['status'], flush=True)
    (a.output / 'report.json').write_text(json.dumps(report, indent=2, ensure_ascii=False, allow_nan=False))
raise SystemExit(1 if report['failures'] else 0)
