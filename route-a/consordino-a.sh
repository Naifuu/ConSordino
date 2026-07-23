#!/usr/bin/env bash
#
# ConSordino — Route A prototype.
#
#   MacBook Air Microphone -> RNNoise (ffmpeg arnndn) -> BlackHole 2ch
#
# This is a validation harness, not the keeper. Its jobs are:
#   1. prove the mic -> denoise -> virtual device plumbing works end to end
#   2. answer whether Chrome/Meet double-processes our output with its own
#      WebRTC noise suppression
#   3. let us A/B models by ear before committing to a denoiser in Route B
#
# The .rnnn models used here load verbatim into librnnoise in Route B, so
# whatever wins the A/B carries over.
#
# Usage:
#   ./consordino-a.sh            # denoise on, default model
#   ./consordino-a.sh off        # passthrough (bypass) — mic still reaches BlackHole
#   ./consordino-a.sh on sh      # denoise using models/sh.rnnn
#
# Ctrl-C to stop. NOTE: when this stops, BlackHole goes SILENT. Anything
# listening to BlackHole hears nothing, with no warning. That is the whole
# reason Route B implements bypass as "keep running, skip the filter".

set -euo pipefail

cd "$(dirname "$0")"

export PATH=/opt/homebrew/bin:$PATH

MIC_NAME="MacBook Air Microphone"
OUT_NAME="BlackHole 2ch"

MODE="${1:-on}"
MODEL="${2:-bd}"
MODEL_PATH="models/${MODEL}.rnnn"

if [[ "$MODE" != "off" && ! -f "$MODEL_PATH" ]]; then
  echo "error: no such model: $MODEL_PATH" >&2
  echo "available:" >&2
  ls -1 models/*.rnnn 2>/dev/null | sed 's/^/  /' >&2
  exit 1
fi

# Resolve device indices by NAME. They shift as devices come and go — the
# built-in mic was index 1 before BlackHole was installed and index 2 after.
mic_index() {
  ffmpeg -hide_banner -f avfoundation -list_devices true -i "" 2>&1 \
    | sed -n '/AVFoundation audio devices/,$p' \
    | grep -F "$MIC_NAME" \
    | sed -E 's/.*\[([0-9]+)\].*/\1/' \
    | head -1
}

out_index() {
  ffmpeg -hide_banner -f lavfi -i anullsrc=r=48000:cl=mono -t 0.01 \
         -f audiotoolbox -list_devices true - 2>&1 \
    | grep -F "$OUT_NAME" \
    | sed -E 's/.*\[([0-9]+)\].*/\1/' \
    | head -1
}

MIC_IDX="$(mic_index)"
OUT_IDX="$(out_index)"

if [[ -z "$MIC_IDX" ]]; then
  echo "error: could not find input device: $MIC_NAME" >&2
  exit 1
fi
if [[ -z "$OUT_IDX" ]]; then
  echo "error: could not find output device: $OUT_NAME" >&2
  echo "hint: is BlackHole installed? try: brew install --cask blackhole-2ch" >&2
  exit 1
fi

if [[ "$MODE" == "off" ]]; then
  FILTER="anull"
  echo "ConSordino route-a: BYPASS (raw mic -> $OUT_NAME)"
else
  # mix=1 is fully wet. arnndn's own mix parameter is the cheapest way to
  # audition partial denoising; librnnoise has no built-in wet/dry.
  FILTER="arnndn=m=${MODEL_PATH}:mix=1"
  echo "ConSordino route-a: DENOISE via ${MODEL_PATH} -> $OUT_NAME"
fi

echo "  input : [$MIC_IDX] $MIC_NAME"
echo "  output: [$OUT_IDX] $OUT_NAME"
echo "  Ctrl-C to stop. BlackHole goes silent when this exits."
echo

# -ac 2 duplicates the mono mic across BlackHole's two channels.
exec ffmpeg -hide_banner -loglevel warning \
  -fflags nobuffer -flags low_delay \
  -f avfoundation -i ":${MIC_IDX}" \
  -af "$FILTER" \
  -ar 48000 -ac 2 \
  -f audiotoolbox -audio_device_index "$OUT_IDX" -
