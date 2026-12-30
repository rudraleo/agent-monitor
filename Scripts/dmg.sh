#!/usr/bin/env bash
# Builds "build/Agent-Monitor-<version>.dmg", for giving to other people. Works on Apple silicon and Intel.
#
# With no settings the app is signed for no one in particular, so people must allow it once in System Settings.
# To avoid that, with an Apple Developer Program membership:
#   SIGN_IDENTITY="Developer ID Application: …"  signs it as you
#   NOTARY_PROFILE=name                          also has Apple check it; make the profile once with
#                                                `xcrun notarytool store-credentials name`
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
if [ -n "${NOTARY_PROFILE:-}" ] && [ "$SIGN_IDENTITY" = "-" ]; then
  echo "NOTARY_PROFILE needs SIGN_IDENTITY too." >&2; exit 1
fi
STAMP=(--timestamp)
[ "$SIGN_IDENTITY" != "-" ] || STAMP=(--timestamp=none)

STARTED="$(date +%s)"
SDK="$(xcrun --sdk macosx --show-sdk-version)" # see bundle.sh
BUILD=(-c release --scratch-path .build/dmg --arch arm64 --arch x86_64
       -Xlinker -platform_version -Xlinker macos -Xlinker 26.0 -Xlinker "$SDK")
swift build "${BUILD[@]}" --product AgentMonitor
swift build "${BUILD[@]}" --product agentmon
swift build "${BUILD[@]}" --product AgentMonitorWidget
BIN="$(swift build "${BUILD[@]}" --show-bin-path)"

VERSION="$(plutil -extract CFBundleShortVersionString raw -o - Resources/Info.plist)"
DMG="build/Agent-Monitor-$VERSION.dmg"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
APP="$WORK/dmg/Agent Monitor.app"
mkdir -p build "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/AgentMonitor" "$BIN/agentmon" "$APP/Contents/MacOS/"
strip -S -x "$APP/Contents/MacOS/"* # debug details name folders on the Mac that built it
cp Resources/Info.plist "$APP/Contents/"
Scripts/stamp.sh "$APP" "$STARTED"
cp Resources/AppIcon.icns LICENSE THIRD_PARTY.md "$APP/Contents/Resources/"
Scripts/extras.sh "$APP" "$BIN" "$SIGN_IDENTITY" --options runtime "${STAMP[@]}"
codesign --force --options runtime "${STAMP[@]}" --sign "$SIGN_IDENTITY" "$APP/Contents/MacOS/agentmon"
codesign --force --options runtime "${STAMP[@]}" --entitlements Resources/AgentMonitor.entitlements --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

notarize() { xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait; }
if [ -n "${NOTARY_PROFILE:-}" ]; then # the app itself first, so it opens offline once copied out
  ditto -c -k --keepParent "$APP" "$WORK/app.zip"
  notarize "$WORK/app.zip"
  xcrun stapler staple "$APP"
fi
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -ov -volname "Agent Monitor" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO "$DMG"
[ "$SIGN_IDENTITY" = "-" ] || codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
if [ -n "${NOTARY_PROFILE:-}" ]; then
  notarize "$DMG"
  xcrun stapler staple "$DMG"
fi
(cd build && shasum -a 256 "$(basename "$DMG")" | tee "$(basename "$DMG").sha256")
echo "Built $DMG"
