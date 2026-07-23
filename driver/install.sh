#!/usr/bin/env bash
#
# Installs ConSordino.driver. Requires root: /Library/Audio/Plug-Ins/HAL is
# system-owned. SIP does not protect it, so no SIP changes are needed.
#
#   sudo driver/install.sh
#   sudo driver/install.sh --uninstall
#
# Restarting coreaudiod briefly interrupts ALL audio on the machine — every app
# loses its audio device for a second or two. Do not run this mid-call.

set -euo pipefail
cd "$(dirname "$0")"

HAL="/Library/Audio/Plug-Ins/HAL"
NAME="ConSordino.driver"
SRC="build/$NAME"

if [[ $EUID -ne 0 ]]; then
  echo "needs root:  sudo driver/install.sh" >&2
  exit 1
fi

if [[ "${1:-}" == "--uninstall" ]]; then
  if [[ -d "$HAL/$NAME" ]]; then
    rm -rf "$HAL/$NAME"
    echo "removed $HAL/$NAME"
  else
    echo "not installed"
  fi
  rm -f /tmp/.consordino-visible
  echo "restarting coreaudiod (audio will glitch)..."
  killall coreaudiod 2>/dev/null || true
  echo "done"
  exit 0
fi

if [[ ! -d "$SRC" ]]; then
  echo "not built yet — run driver/build.sh first (no root needed)" >&2
  exit 1
fi

rm -rf "$HAL/$NAME"
cp -R "$SRC" "$HAL/$NAME"
chown -R root:wheel "$HAL/$NAME"

echo "installed $HAL/$NAME"
echo "restarting coreaudiod (audio will glitch)..."
killall coreaudiod 2>/dev/null || true
sleep 2

echo
echo "The device stays HIDDEN until ConSordino runs. That is the point — but it"
echo "means 'it is not in the list' is expected, not a failure."
