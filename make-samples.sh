#!/usr/bin/env bash
#
# Builds the listening/measurement corpus: real human speech + real recorded
# noise, mixed at known SNRs, with the clean source kept alongside every mix.
#
# Mixing rather than downloading pre-noisy clips is deliberate — it means every
# test file has a clean reference, so `--bench --ref` can score an engine
# objectively instead of us arguing about taste.
#
# Speech and the two freesound noises come from DeepFilterNet's assets at a
# genuine 48 kHz. Full-band matters here: the artifacts we are judging (watery
# sibilance, clipped onsets) live above 8 kHz, and a 16 kHz source would hide
# exactly the damage we are looking for.
#
# The remaining noises come from Microsoft's MS-SNSD at 16 kHz, chosen because
# they are the noises this laptop actually sits in. They are upsampled on load;
# for fan and typing noise the missing top octave is realistic anyway.

set -euo pipefail
cd "$(dirname "$0")"
export PATH=/opt/homebrew/bin:$PATH

DFN="https://raw.githubusercontent.com/Rikorose/DeepFilterNet/HEAD/assets"
SNSD="https://raw.githubusercontent.com/microsoft/MS-SNSD/HEAD/noise_test"

SRC=samples/source
MIX=samples/mix
mkdir -p "$SRC" "$MIX"

fetch() {  # url, dest
  [[ -f "$2" ]] && return 0
  curl -sfL "$1" -o "$2" && echo "  fetched $(basename "$2")"
}

echo "Fetching sources..."
fetch "$DFN/clean_freesound_33711.wav" "$SRC/speech.wav"
fetch "$DFN/noise_freesound_2530.wav"  "$SRC/noise-room.wav"
fetch "$DFN/noise_freesound_573577.wav" "$SRC/noise-crowd.wav"
fetch "$SNSD/AirConditioner_1.wav"     "$SRC/noise-fan.wav"
fetch "$SNSD/Typing_1.wav"             "$SRC/noise-typing.wav"
fetch "$SNSD/Babble_1.wav"             "$SRC/noise-babble.wav"
fetch "$SNSD/Neighbor_1.wav"           "$SRC/noise-neighbor.wav"

# Mean level in dBFS, used to hit a target SNR exactly.
level() {
  ffmpeg -hide_banner -i "$1" -af volumedetect -f null - 2>&1 \
    | grep -o 'mean_volume: [-0-9.]*' | head -1 | awk '{print $2}'
}

DUR=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$SRC/speech.wav")
SPEECH_DB=$(level "$SRC/speech.wav")
echo
echo "Speech: ${DUR}s at ${SPEECH_DB} dBFS mean"
echo

mix() {  # noise-file, snr-db, out-name
  local noise="$1" snr="$2" out="$MIX/$3.wav"
  local ndb gain
  ndb=$(level "$noise")
  # noise gain so that speech_level - noise_level == snr
  gain=$(python3 -c "print(f'{$SPEECH_DB - ($ndb) - $snr:.2f}')")

  ffmpeg -hide_banner -loglevel error -y \
    -i "$SRC/speech.wav" \
    -stream_loop -1 -i "$noise" \
    -filter_complex \
      "[1:a]aresample=48000,volume=${gain}dB,atrim=0:${DUR},asetpts=N/SR/TB[n];
       [0:a][n]amix=inputs=2:duration=first:normalize=0[m]" \
    -map "[m]" -ar 48000 -ac 1 -c:a pcm_s16le "$out"
  echo "  $3.wav  (${snr} dB SNR, noise ${gain} dB)"
}

echo "Mixing..."
mix "$SRC/noise-fan.wav"      6 "fan-6db"
mix "$SRC/noise-typing.wav"   6 "typing-6db"
mix "$SRC/noise-babble.wav"   6 "babble-6db"
mix "$SRC/noise-neighbor.wav" 6 "neighbor-6db"
mix "$SRC/noise-room.wav"     0 "room-0db"
mix "$SRC/noise-crowd.wav"    0 "crowd-0db"
mix "$SRC/noise-fan.wav"      0 "fan-0db"

cp "$SRC/speech.wav" "$MIX/_clean-reference.wav"

cat <<EOF

Done. Clean reference: $MIX/_clean-reference.wav

Process everything through both engines:
  app/.build/release/ConSordino --bench $MIX/*-*.wav

Score them objectively:
  app/.build/release/ConSordino --bench $MIX/fan-6db.wav --ref $MIX/_clean-reference.wav
EOF

# Ground truth, for comparing our engines against a correct DeepFilterNet:
#   curl -sL -o tools/deep-filter \
#     https://github.com/Rikorose/DeepFilterNet/releases/download/v0.5.6/deep-filter-0.5.6-aarch64-apple-darwin
#   chmod +x tools/deep-filter
#   ./tools/deep-filter -D -o tools/out samples/mix/*-*.wav
#   for f in tools/out/*.wav; do
#     ffmpeg -y -v error -i "$f" -ar 48000 -ac 1 -c:a pcm_s16le \
#       "samples/mix/$(basename "$f" .wav).reference.wav"
#   done
