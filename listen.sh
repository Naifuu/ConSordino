#!/usr/bin/env bash
#
# ConSordino listening test — your voice, your room, both engines.
#
# Records one take from the built-in mic, runs it through RNNoise and
# DeepFilterNet, then plays all three back labelled.
#
# ONE take through both engines, deliberately: comparing separate recordings
# means comparing your performances, not the denoisers.
#
# Usage:
#   ./listen.sh          # 20 second take
#   ./listen.sh 30       # 30 second take
#   ./listen.sh 20 keep  # keep the recording instead of overwriting next run

set -euo pipefail
cd "$(dirname "$0")"
export PATH=/opt/homebrew/bin:$PATH

SECS="${1:-20}"
TAG="${2:-take}"
OUT="samples/${TAG}.wav"
BIN="app/.build/release/ConSordino"

[[ -x "$BIN" ]] || { echo "build first:  cd app && ./build.sh" >&2; exit 1; }

MIC=$(ffmpeg -hide_banner -f avfoundation -list_devices true -i "" 2>&1 \
  | sed -n '/AVFoundation audio devices/,$p' \
  | grep -F "MacBook Air Microphone" \
  | grep -oE '\[[0-9]+\]' | head -1 | tr -d '[]')
[[ -n "$MIC" ]] || { echo "could not find the built-in mic" >&2; exit 1; }

cat <<EOF

Recording ${SECS}s from the built-in mic.

  Talk the way you talk on a call. Leave your NORMAL background noise on —
  fan, street, keyboard, fridge. A silent room tells you nothing about a
  noise suppressor.

  Say a few sentences, then PAUSE for a couple of seconds, then talk again.
  The pauses are where pumping and swallowed word-onsets show up.

EOF
for i in 3 2 1; do printf "  starting in %d...\r" "$i"; sleep 1; done
printf "  RECORDING — talk now        \n"

ffmpeg -hide_banner -loglevel error -y \
  -f avfoundation -i ":${MIC}" -t "$SECS" \
  -ar 48000 -ac 1 -c:a pcm_s16le "$OUT"

echo "  done."
echo
"$BIN" --bench "$OUT"

echo "Playing back. Listen for swallowed word onsets, watery 's' sounds,"
echo "pumping in the pauses, and whether you still sound like yourself."
echo
for label in "ORIGINAL (untouched)" "RNNOISE" "DEEPFILTERNET 3"; do
  case "$label" in
    "ORIGINAL (untouched)") f="$OUT" ;;
    "RNNOISE")              f="samples/${TAG}.rnnoise.wav" ;;
    *)                      f="samples/${TAG}.deepFilterNet.wav" ;;
  esac
  echo "  >>> $label"
  afplay "$f"
  sleep 0.6
done

cat <<EOF

Replay any of them:
  afplay $OUT
  afplay samples/${TAG}.rnnoise.wav
  afplay samples/${TAG}.deepFilterNet.wav

DeepFilterNet costs 8x the CPU of RNNoise. If you cannot clearly hear it
winning on YOUR voice, RNNoise is the better engineering answer.
EOF
