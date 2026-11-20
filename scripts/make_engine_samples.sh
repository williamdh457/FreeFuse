#!/bin/zsh
# Extra engine test media (not for the library): HLG, interlaced, AV1, E-AC3 5.1, DVD bitmap subs, A/V sync.
set -euo pipefail
OUT="${1:-$(cd "$(dirname "$0")/.." && pwd)/Samples/Engine}"
mkdir -p "$OUT"
FF=(ffmpeg -hide_banner -loglevel error -y)
D=10

echo "• hlg.mkv (HEVC Main10 HLG)"
"${FF[@]}" -f lavfi -i "testsrc2=size=1920x1080:rate=25" -f lavfi -i "sine=frequency=440" -t $D \
  -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -x265-params "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc" \
  -c:a aac "$OUT/hlg_raw.mkv"
"${FF[@]}" -i "$OUT/hlg_raw.mkv" -c copy -color_primaries bt2020 -color_trc arib-std-b67 -colorspace bt2020nc "$OUT/hlg.mkv" && rm "$OUT/hlg_raw.mkv"

echo "• interlaced.ts (MPEG-2 1080i TFF)"
"${FF[@]}" -f lavfi -i "testsrc2=size=1920x1080:rate=50" -f lavfi -i "sine=frequency=500" -t $D \
  -vf "interlace=scan=tff" -c:v mpeg2video -b:v 15M -flags +ilme+ildct -field_order tt -c:a mp2 "$OUT/interlaced.ts"

echo "• av1.mkv (SVT-AV1 10-bit)"
"${FF[@]}" -f lavfi -i "testsrc2=size=1920x1080:rate=24" -f lavfi -i "sine=frequency=600" -t $D \
  -c:v libsvtav1 -preset 10 -pix_fmt yuv420p10le -c:a libopus "$OUT/av1.mkv" 2>/dev/null || \
"${FF[@]}" -f lavfi -i "testsrc2=size=1920x1080:rate=24" -f lavfi -i "sine=frequency=600" -t $D \
  -c:v libsvtav1 -preset 10 -pix_fmt yuv420p10le -c:a aac "$OUT/av1.mkv"

echo "• eac3_51.mkv (E-AC3 5.1, distinct tone per channel)"
"${FF[@]}" -f lavfi -i "testsrc2=size=1280x720:rate=24" \
  -f lavfi -i "sine=f=300" -f lavfi -i "sine=f=400" -f lavfi -i "sine=f=500" -f lavfi -i "sine=f=60" -f lavfi -i "sine=f=700" -f lavfi -i "sine=f=800" \
  -filter_complex "[1][2][3][4][5][6]join=inputs=6:channel_layout=5.1[a]" -map 0:v -map "[a]" -t $D \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a eac3 -b:a 640k "$OUT/eac3_51.mkv"

# NOTE: ffmpeg cannot convert text->bitmap subs; PGS/VobSub samples must come from real discs/rips.

echo "• avsync.mp4 (white flash + 1 kHz beep at every whole second)"
"${FF[@]}" -f lavfi -i "color=c=black:size=1280x720:rate=60" \
  -f lavfi -i "aevalsrc='if(lt(mod(t\,1)\,0.05)\,sin(2*PI*1000*t)\,0)':s=48000" -t $D \
  -vf "geq=lum='if(lt(mod(T\,1)\,0.05)\,235\,16)':cb=128:cr=128" \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac "$OUT/avsync.mp4"
echo "Done → $OUT"; ls -la "$OUT"
