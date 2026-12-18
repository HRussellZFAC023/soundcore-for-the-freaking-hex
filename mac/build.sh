#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")"
# Always finish signing and validation before touching the installed, permissioned copy.
DEST="$HOME/Applications/Soundcore Mic Bridge.app"
BASE="/tmp/agent-ephemeral/soundcore-bridge"
mkdir -p "$HOME/Applications" "$BASE"
STAGE=$(mktemp -d "$BASE/build.XXXXXXXX")
APP="$STAGE/Soundcore Mic Bridge.app"
export TMPDIR="$STAGE"
mkdir -p "$APP/Contents/MacOS"

# Substitute the address only in a private build directory.
address=$(printf '%s' "${SOUNDCORE_ADDRESS:-}" | tr '[:lower:]:' '[:upper:]-')
if ! printf '%s\n' "$address" | grep -Eq '^([A-F0-9]{2}-){5}[A-F0-9]{2}$' || [ "${#address}" != 17 ]; then
  echo "Set SOUNDCORE_ADDRESS to your paired Work Bluetooth address" >&2
  exit 2
fi
sed "s/PENDANT-ADDRESS/$address/g" bridge.m > "$STAGE/bridge.m"
clang -fobjc-arc -O2 -Wall -Wextra -Wno-unused-parameter \
  -framework AppKit -framework Foundation -framework AVFoundation -framework ApplicationServices \
  -framework Carbon -framework CoreAudio -framework AudioToolbox -framework AudioUnit \
  -framework CoreBluetooth -framework IOBluetooth \
  -o "$APP/Contents/MacOS/soundcore-mic-bridge" "$STAGE/bridge.m"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.soundcore-mic-bridge</string>
  <key>CFBundleName</key><string>Soundcore Mic Bridge</string>
  <key>CFBundleDisplayName</key><string>Soundcore Mic Bridge</string>
  <key>CFBundleExecutable</key><string>soundcore-mic-bridge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>4.2</string>
  <key>CFBundleVersion</key><string>6</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Soundcore Mic Bridge captures audio from your Mac-paired soundcore Work wearable on demand and streams it to your Windows PC virtual microphone.</string>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>Soundcore Mic Bridge listens for physical double-taps on your soundcore Work wearable so dictation opens on whichever screen (Mac or Windows PC) your Synergy cursor is on.</string>
</dict>
</plist>
PLIST

SIGN_ID="${SIGN_ID:--}"
codesign --force --sign "$SIGN_ID" "$APP"
codesign --verify --strict "$APP"
if [ "${1:-}" = "--stage" ]; then
  echo "$APP"
  exit 0
fi
# Preserve the previous app until the new bundle has been installed and verified.
PREVIOUS="$STAGE/previous.app"
if [ -e "$DEST" ]; then mv "$DEST" "$PREVIOUS"; fi
if ! mv "$APP" "$DEST" || ! codesign --verify --strict "$DEST"; then
  if [ -e "$DEST" ]; then mv "$DEST" "$STAGE/failed.app"; fi
  if [ -e "$PREVIOUS" ]; then mv "$PREVIOUS" "$DEST"; fi
  exit 1
fi
echo "Installed signed bridge. Restart the LaunchAgent when the microphone is idle."
echo "Previous bundle, if any, staged in $STAGE"
