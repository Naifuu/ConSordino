#!/usr/bin/env bash
#
# ConSordino — offline A/B harness.
#
# Records ONE take from the built-in mic, then produces a denoised version per
# model from that same take. Comparing different takes is worthless: you say
# different words, the room changes, and you end up judging the performance
# rather than the denoiser.
#
# Usage:
#   ./record-ab.sh          # 15 second take
#   ./record-ab.sh 30       # 30 second take
#
# Then listen:
#   afplay out/raw.wav
#   afplay out/bd.wav
#   afplay out/sh.wav
#
# Record something representative: talk at your normal call volume with your
# actual background noise present (fan, street, keyboard). A silent room tells
# you nothing about a noise suppressor.

set -euo pipefail

cd "$(dirname "$0")"

export PATH=/opt/homebrew/bin:$PATH

MIC_NAME="MacBook Air Microphone"
SECONDS_TO_RECORD="${1:-15}"

mkdir -p out

MIC_IDX="$(ffmpeg -hide_banner -f avfoundation -list_devices true -i "" 2>&1 \
  | sed -n '/AVFoundation audio devices/,$p' \
  | grep -F "$MIC_NAME" \
  | sed -E 's/.*\[([0-9]+)\].*/\1/' \
  | head -1)"

if [[ -z "$MIC_IDX" ]]; then
  echo "error: could not find input device: $MIC_NAME" >&2
  exit 1
fi

echo "Recording ${SECONDS_TO_RECORD}s from [$MIC_IDX] $MIC_NAME"
echo "Talk normally, with your usual background noise present."
echo
for i in 3 2 1; do printf "  starting in %d...\r" "$i"; sleep 1; done
echo "  RECORDING            "

ffmpeg -hide_banner -loglevel error -y \
  -f avfoundation -i ":${MIC_IDX}" \
  -t "$SECONDS_TO_RECORD" \
  -ar 48000 -ac 1 -c:a pcm_s16le \
  out/raw.wav

echo "  done -> out/raw.wav"
echo

for model in models/*.rnnn; do
  name="$(basename "$model" .rnnn)"
  ffmpeg -hide_banner -loglevel error -y \
    -i out/raw.wav \
    -af "arnndn=m=${model}:mix=1" \
    -ar 48000 -ac 1 -c:a pcm_s16le \
    "out/${name}.wav"
  echo "  denoised -> out/${name}.wav  (model: ${name})"
done

echo
echo "Compare:"
echo "  afplay out/raw.wav"
for model in models/*.rnnn; do
  echo "  afplay out/$(basename "$model" .rnnn).wav"
done
