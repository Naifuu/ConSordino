#!/usr/bin/env bash
#
# Builds ConSordino.driver — a virtual audio device that is visible only while
# the ConSordino app is running.
#
# Derived from BlackHole (GPL-3.0). Two consequences, both deliberate:
#   * anything built here is GPL-3.0;
#   * BlackHole's licence forbids modified builds carrying its name, logo or
#     branding, so every user-visible string and the bundle identifier are
#     renamed. Nothing here says "BlackHole".
#
# Needs only Command Line Tools. The upstream project builds with Xcode, but the
# driver is a single C file in a CFPlugIn bundle, so clang does it directly.
#
# Requires no privileges. Installing does — see install.sh.

set -euo pipefail
cd "$(dirname "$0")"

# Pinned so the anchored patch either applies to known source or fails loudly.
BLACKHOLE_COMMIT="e2b22aaaba4e507a097131704bf96dabc004d9cf"

DRIVER_NAME="ConSordino"
DEVICE_NAME="ConSordino"
BUNDLE_ID="com.naifuu.consordino.driver"
MANUFACTURER="ConSordino"
CHANNELS=2

BUILD="build"
BUNDLE="$BUILD/${DRIVER_NAME}.driver"
SRC="$BUILD/src"

rm -rf "$BUILD"
mkdir -p "$BUILD"

echo "==> Fetching BlackHole source ($BLACKHOLE_COMMIT)"
git clone -q https://github.com/ExistentialAudio/BlackHole.git "$SRC"
git -C "$SRC" checkout -q "$BLACKHOLE_COMMIT"

echo "==> Applying visibility patch"
./visibility.patch.py "$SRC/BlackHole/BlackHole.c"

echo "==> Compiling"
mkdir -p "$BUNDLE/Contents/MacOS"
clang -bundle -O2 -arch arm64 -arch x86_64 \
  -o "$BUNDLE/Contents/MacOS/${DRIVER_NAME}" \
  "$SRC/BlackHole/BlackHole.c" \
  -framework CoreFoundation -framework CoreAudio -framework Accelerate \
  -DkDriver_Name="\"${DRIVER_NAME}\"" \
  -DkPlugIn_BundleID="\"${BUNDLE_ID}\"" \
  -DkDevice_Name="\"${DEVICE_NAME}\"" \
  -DkDevice2_Name="\"${DEVICE_NAME} Feed\"" \
  -DkManufacturer_Name="\"${MANUFACTURER}\"" \
  -DkNumber_Of_Channels=${CHANNELS} \
  -DkSampleRates=48000 \
  -Wno-format-extra-args

# The factory UUID must match what the source registers, and the plug-in type
# UUID is Apple's constant for AudioServerPlugIn. Neither is ours to invent.
cat > "$BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>      <string>English</string>
	<key>CFBundleExecutable</key>             <string>${DRIVER_NAME}</string>
	<key>CFBundleIdentifier</key>             <string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>  <string>6.0</string>
	<key>CFBundleName</key>                   <string>${DRIVER_NAME}</string>
	<key>CFBundlePackageType</key>            <string>BNDL</string>
	<key>CFBundleShortVersionString</key>     <string>0.1.0</string>
	<key>CFBundleVersion</key>                <string>1</string>
	<key>CFPlugInFactories</key>
	<dict>
		<key>e395c745-4eea-4d94-bb92-46224221047c</key>
		<string>BlackHole_Create</string>
	</dict>
	<key>CFPlugInTypes</key>
	<dict>
		<key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key>
		<array>
			<string>e395c745-4eea-4d94-bb92-46224221047c</string>
		</array>
	</dict>
</dict>
</plist>
PLIST

# coreaudiod has no library validation, so an ad-hoc signature is enough to
# load a locally built driver on Apple Silicon.
codesign --force --sign - "$BUNDLE" 2>/dev/null

rm -rf "$SRC"

echo
echo "Built: driver/$BUNDLE"
echo "Install with:  sudo driver/install.sh"
