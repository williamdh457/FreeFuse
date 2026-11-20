#!/bin/zsh
# Generate short synthetic test media for FreeFuse (test patterns + tones, real-looking names).
set -euo pipefail
ROOT="${1:-$(cd "$(dirname "$0")/.." && pwd)/Samples}"
DUR="${DUR:-20}"
FF=(ffmpeg -hide_banner -loglevel error -y)
mkdir -p "$ROOT/Movies" "$ROOT/TV Shows"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

vid() { # $1 size $2 label (label unused: ffmpeg build lacks drawtext); vary hue per label
  local h=$(( $(printf '%s' "$2" | cksum | cut -d' ' -f1) % 360 ))
  echo "testsrc2=size=${1}:rate=24,hue=h=${h}"
}

# Chapters metadata file
cat > "$TMP/chapters.txt" <<EOF
;FFMETADATA1
title=Inception
[CHAPTER]
TIMEBASE=1/1000
START=0
END=5000
title=Opening
[CHAPTER]
TIMEBASE=1/1000
START=5000
END=12000
title=Dream Level 1
[CHAPTER]
TIMEBASE=1/1000
START=12000
END=$((DUR*1000))
title=Kick
EOF

cat > "$TMP/inception.ass" <<'EOF'
[Script Info]
ScriptType: v4.00+
PlayResX: 1920
PlayResY: 1080

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,PingFang SC,64,&H0000FFFF,&H000000FF,&H00000000,&H80000000,-1,0,0,0,100,100,0,0,1,3,1,2,20,20,60,1
Style: Top,PingFang SC,48,&H00FF88FF,&H000000FF,&H00000000,&H80000000,0,-1,0,0,100,100,0,0,1,2,0,8,20,20,40,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:05.00,Default,,0,0,0,,你在等一列火车。{\i1}A train.{\i0}
Dialogue: 0,0:00:05.00,0:00:10.00,Top,,0,0,0,,【第一层梦境】
Dialogue: 0,0:00:06.00,0:00:12.00,Default,,0,0,0,,{\c&H00FF00&}梦中梦{\c} — Dream within a dream
Dialogue: 0,0:00:12.00,0:00:19.00,Default,,0,0,0,,{\fad(500,500)}踢一下就醒了
EOF

srt() { # $1 path $2 lang-text
  cat > "$1" <<EOF
1
00:00:01,000 --> 00:00:06,000
$2 subtitle line one

2
00:00:07,000 --> 00:00:14,000
$2 subtitle line two
EOF
}

echo "• Inception (2010).mkv  [H.264, 2 audio, ASS, chapters]"
"${FF[@]}" -f lavfi -i "$(vid 1920x1080 'Inception 1080p')" -f lavfi -i "sine=frequency=440:sample_rate=48000" \
  -f lavfi -i "sine=frequency=660:sample_rate=48000" -i "$TMP/inception.ass" -i "$TMP/chapters.txt" \
  -map 0:v -map 1:a -map 2:a -map 3:s -map_metadata 4 -map_chapters 4 -t "$DUR" \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac -ac 2 -c:s ass \
  -metadata:s:a:0 language=eng -metadata:s:a:0 title="English Stereo" \
  -metadata:s:a:1 language=chi -metadata:s:a:1 title="国语" \
  -metadata:s:s:0 language=chi -metadata:s:s:0 title="简体中文 (ASS)" \
  "$ROOT/Movies/Inception (2010).mkv"

mkdir -p "$ROOT/Movies/The Matrix (1999)"
echo "• The Matrix (1999) - 2160p.mkv / 1080p.mp4  [versions]"
"${FF[@]}" -f lavfi -i "$(vid 3840x2160 'Matrix 2160p')" -f lavfi -i "sine=frequency=330" -t "$DUR" \
  -c:v libx265 -preset ultrafast -tag:v hvc1 -x265-params log-level=error -c:a aac "$ROOT/Movies/The Matrix (1999)/The Matrix (1999) - 2160p.mkv"
"${FF[@]}" -f lavfi -i "$(vid 1920x1080 'Matrix 1080p')" -f lavfi -i "sine=frequency=330" -t "$DUR" \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac "$ROOT/Movies/The Matrix (1999)/The Matrix (1999) - 1080p.mp4"

echo "• Dune.Part.Two.2024.2160p.HDR10.mkv  [HEVC Main10 HDR10]"
"${FF[@]}" -f lavfi -i "$(vid 3840x2160 'Dune HDR10')" -f lavfi -i "sine=frequency=220" -t "$DUR" \
  -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -tag:v hvc1 \
  -x265-params "log-level=error:hdr10=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,1):max-cll=1000,400" \
  -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -color_primaries bt2020 -color_trc smpte2084 -colorspace bt2020nc -c:a aac "$ROOT/Movies/Dune.Part.Two.2024.2160p.HDR10.mkv"

echo "• Interstellar (2014).mp4 + .zh.srt/.en.srt"
"${FF[@]}" -f lavfi -i "$(vid 1280x720 'Interstellar 720p')" -f lavfi -i "sine=frequency=550" -t "$DUR" \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac "$ROOT/Movies/Interstellar (2014).mp4"
srt "$ROOT/Movies/Interstellar (2014).zh.srt" "中文"
srt "$ROOT/Movies/Interstellar (2014).en.srt" "English"

mkdir -p "$ROOT/Movies/Inception (2010) Extras/Featurettes"
"${FF[@]}" -f lavfi -i "$(vid 1280x720 'Behind the Scenes')" -f lavfi -i "sine=frequency=770" -t 8 \
  -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac "$ROOT/Movies/Inception (2010) Extras/Featurettes/Making Of.mp4"

BB="$ROOT/TV Shows/Breaking Bad/Season 01"
mkdir -p "$BB"
for e in 1 2 3; do
  printf -v ep "%02d" $e
  echo "• Breaking.Bad.S01E$ep"
  "${FF[@]}" -f lavfi -i "$(vid 1920x1080 "Breaking Bad S01E$ep")" -f lavfi -i "sine=frequency=$((300+e*100))" -t "$DUR" \
    -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac "$BB/Breaking.Bad.S01E$ep.1080p.BluRay.x264.mkv"
done

BM="$ROOT/TV Shows/黑镜/第1季"
mkdir -p "$BM"
for e in 1 2; do
  echo "• 黑镜 第1季 第${e}集"
  "${FF[@]}" -f lavfi -i "$(vid 1280x720 "Black Mirror S1E$e")" -f lavfi -i "sine=frequency=$((500+e*50))" -t "$DUR" \
    -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:a aac "$BM/黑镜 第1季 第${e}集.mp4"
done

echo "Done → $ROOT"
du -sh "$ROOT"
