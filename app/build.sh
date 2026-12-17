#!/usr/bin/env bash
#
# Builds ConSordino.app.
#
# A real .app bundle is required, not a bare SwiftPM binary: TCC needs an
# Info.plist with NSMicrophoneUsageDescription (without it the process is KILLED,
# not denied). A bare binary run from Terminal gets
# the mic grant attributed to Terminal instead of to us.

set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="ConSordino"
BUNDLE_ID="com.naifuu.consordino"
APP="build/${APP_NAME}.app"

echo "==> Compiling"
swift build -c release --disable-sandbox

echo "==> Assembling ${APP}"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp ".build/release/${APP_NAME}" "$APP/Contents/MacOS/${APP_NAME}"

# The DeepFilterNet CoreML model. Fetched rather than committed: it is a
# conversion of DeepFilterNet3's trained weights, and redistributing someone
# else's model weights is a licensing question worth sidestepping entirely.
# RNNoise needs no resources — its model is compiled into the C library.
MODEL="Resources/DeepFilterNet3_Streaming.mlmodelc"
# Pinned to one MetalVoice commit so every build gets the same model files.
METALVOICE_COMMIT="f0371302c97a1f1c0402860c6f3e68d3690206bb"
MODEL_URL="https://raw.githubusercontent.com/Ghostkwebb/MetalVoice/${METALVOICE_COMMIT}/Resources/DeepFilterNet3_Streaming.mlmodelc"
if [[ ! -d "$MODEL" ]]; then
  echo "==> Fetching the DeepFilterNet CoreML model"
  mkdir -p "$MODEL/analytics" "$MODEL/weights"
  for f in coremldata.bin metadata.json model.mil analytics/coremldata.bin weights/weight.bin; do
    curl -sfL "$MODEL_URL/$f" -o "$MODEL/$f" \
      || { echo "could not fetch $f — see NOTICE for where the model comes from" >&2; exit 1; }
  done
fi
cp -R "$MODEL" "$APP/Contents/Resources/"

# Models are compiled into librnnoise; nothing to copy.

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>              <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>       <string>ConSordino</string>
    <key>CFBundleIdentifier</key>        <string>${BUNDLE_ID}</string>
    <key>CFBundleExecutable</key>        <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>       <string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1.0</string>
    <key>CFBundleVersion</key>           <string>1</string>
    <key>LSMinimumSystemVersion</key>    <string>15.0</string>
    <key>LSUIElement</key>               <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>ConSordino reads your microphone so it can remove background noise before passing it to other apps.</string>
</dict>
</plist>
PLIST

# Ad-hoc signing is enough to run locally on Apple Silicon. Note that TCC keys
# the mic grant on signing identity + bundle ID, and an ad-hoc identity is not
# stable across rebuilds — so the permission prompt may reappear after a
# rebuild. If it starts silently failing instead of prompting:
#     tccutil reset Microphone com.naifuu.consordino
echo "==> Signing (ad-hoc)"
codesign --force --deep --sign - "$APP" 2>/dev/null

# Install to a stable location. build/ is gitignored and this script deletes it
# on every run, so anything launched from there — a login item, a Dock icon, an
# alias — breaks the next time the project is built or cleaned.
# ~/Applications rather than /Applications: no admin prompt, per-user, and the
# right home for a one-user unsigned tool.
DEST="$HOME/Applications/${APP_NAME}.app"
pkill -f "${APP_NAME}.app/Contents/MacOS" 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$DEST"
ditto "$APP" "$DEST"

echo
echo "Installed: $DEST"
echo "Run:       open \"$DEST\""
# Ad-hoc signing has no stable identity, so a rebuild can invalidate the
# microphone grant and macOS will ask again. The app says so in its menu when it
# happens, which is enough; if it ever gets stuck, `tccutil reset Microphone
# com.naifuu.consordino` clears it.
