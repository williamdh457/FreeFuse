#!/usr/bin/env bash
set -euo pipefail

# Generates 7.1 and 5.1 spoken-ID channel calibration clips using macOS `say` and `ffmpeg` (no downloads).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/.build/calibration"
TMP="$(mktemp -d /tmp/ff-chcal.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$OUT"

# Check available macOS voice
VOICE="Samantha"
if ! say -v "$VOICE" "" 2>/dev/null; then
  VOICE="$(say -v '?' | head -n 1 | awk '{print $1}')"
fi

make_voice_clip() {
  local idx="$1" text="$2" is_lfe="$3"
  local aiff="$TMP/ch_${idx}.aiff"
  local wav="$TMP/ch_${idx}.wav"
  say -v "$VOICE" -o "$aiff" "$text"
  if [[ "$is_lfe" == "1" ]]; then
    # Mix spoken announcement with a 60Hz subwoofer tone for LFE verification
    ffmpeg -y -v error -i "$aiff" -f lavfi -i "sine=frequency=60:sample_rate=48000:duration=2.5" \
      -filter_complex "[0:a]aresample=48000,apad=whole_dur=2.5[v];[1:a]volume=0.35[s];[v][s]amix=inputs=2:duration=first,atrim=0:2.5,asetpts=PTS-STARTPTS" \
      -ac 1 -ar 48000 -c:a pcm_s16le "$wav"
  else
    ffmpeg -y -v error -i "$aiff" \
      -af "aresample=48000,apad=whole_dur=2.5,atrim=0:2.5,asetpts=PTS-STARTPTS" \
      -ac 1 -ar 48000 -c:a pcm_s16le "$wav"
  fi
}

build_calibration() {
  local mode="$1" out_file="$2"
  shift 2
  local labels=("$@")
  local count=${#labels[@]}

  for i in "${!labels[@]}"; do
    local entry="${labels[$i]}"
    local code="${entry%%|*}"
    local spoken="${entry#*|}"
    local is_lfe=0
    [[ "$code" == "LFE" ]] && is_lfe=1
    make_voice_clip "${mode}_${i}" "$spoken" "$is_lfe"

    # Build a 1280x720 PNG card via CoreGraphics/AppKit (no libfreetype required) and encode 2.5s video
    swift - "$mode" "$code" "$spoken" "$TMP/card_${mode}_${i}.png" <<'SWIFT'
import AppKit
let args = CommandLine.arguments
let mode = args[1], code = args[2], spoken = args[3], outPath = args[4]
let w = 1280, h = 720
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
NSColor(red: 0.067, green: 0.075, blue: 0.094, alpha: 1).setFill()
NSRect(x: 0, y: 0, width: w, height: h).fill()
let titleAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 34, weight: .medium),
    .foregroundColor: NSColor(white: 0.62, alpha: 1)
]
let title = "\(mode) Channel Calibration" as NSString
let ts = title.size(withAttributes: titleAttrs)
title.draw(at: NSPoint(x: (CGFloat(w) - ts.width) / 2, y: 480), withAttributes: titleAttrs)
let mainAttrs: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: 68, weight: .bold),
    .foregroundColor: NSColor.white
]
let main = "\(code)  (\(spoken))" as NSString
let ms = main.size(withAttributes: mainAttrs)
main.draw(at: NSPoint(x: (CGFloat(w) - ms.width) / 2, y: (CGFloat(h) - ms.height) / 2 - 20), withAttributes: mainAttrs)
NSGraphicsContext.restoreGraphicsState()
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
SWIFT
    ffmpeg -y -v error -loop 1 -r 30 -t 2.5 -i "$TMP/card_${mode}_${i}.png" \
      -c:v libx264 -pix_fmt yuv420p -preset ultrafast "$TMP/vid_${mode}_${i}.mp4"
  done

  # Build sequential per-channel audio tracks: channel i only plays during slot i (2.5s each)
  local filter_parts=""
  local inputs=""
  local map_inputs=""
  local total_dur
  total_dur=$(awk "BEGIN { printf \"%.2f\", $count * 2.5 }")
  for i in "${!labels[@]}"; do
    inputs="$inputs -i $TMP/ch_${mode}_${i}.wav"
    local delay_ms=$(( i * 2500 ))
    local stream_idx=$(( i + 1 ))
    filter_parts="${filter_parts}[${stream_idx}:a]adelay=${delay_ms}:all=1,apad=whole_dur=${total_dur}[c${i}];"
    map_inputs="${map_inputs}[c${i}]"
  done

  local layout_name="7.1"
  [[ "$mode" == "5.1" ]] && layout_name="5.1(side)"

  filter_parts="${filter_parts}${map_inputs}amerge=inputs=${count},pan=${layout_name}|"
  local pan_maps=()
  for i in "${!labels[@]}"; do
    pan_maps+=("c${i}=c${i}")
  done
  filter_parts="${filter_parts}$(IFS='|'; echo "${pan_maps[*]}")[aout]"

  # Concatenate video segments
  : > "$TMP/vlist_${mode}.txt"
  for i in "${!labels[@]}"; do
    echo "file '$TMP/vid_${mode}_${i}.mp4'" >> "$TMP/vlist_${mode}.txt"
  done
  ffmpeg -y -v error -f concat -safe 0 -i "$TMP/vlist_${mode}.txt" -c copy "$TMP/video_${mode}.mp4"

  # Mux video + multichannel FLAC audio into MKV
  # shellcheck disable=SC2086
  ffmpeg -y -v error -i "$TMP/video_${mode}.mp4" $inputs \
    -filter_complex "$filter_parts" \
    -map 0:v -map "[aout]" -c:v copy -c:a flac -sample_fmt s16 "$out_file"
}

build_calibration "7.1" "$OUT/channel_test_7.1.mkv" \
  "FL|Front Left" \
  "FR|Front Right" \
  "FC|Front Center" \
  "LFE|Subwoofer L F E" \
  "BL|Back Left" \
  "BR|Back Right" \
  "SL|Side Left" \
  "SR|Side Right"

build_calibration "5.1" "$OUT/channel_test_5.1.mkv" \
  "FL|Front Left" \
  "FR|Front Right" \
  "FC|Front Center" \
  "LFE|Subwoofer L F E" \
  "SL|Side Left" \
  "SR|Side Right"

echo "Generated:"
echo "  $OUT/channel_test_7.1.mkv"
echo "  $OUT/channel_test_5.1.mkv"
