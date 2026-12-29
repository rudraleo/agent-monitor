#!/usr/bin/env bash
# Builds "build/Agent Monitor.app", signed for this Mac only.
# --run opens it. --install copies it to /Applications and opens that copy.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# SwiftPM records the deployment target as the SDK version, which makes macOS use
# the older window style, so pass the real SDK version to the linker.
SDK="$(xcrun --sdk macosx --show-sdk-version)"
LINK=(-Xlinker -platform_version -Xlinker macos -Xlinker 26.0 -Xlinker "$SDK")
STARTED="$(date +%s)"
swift build -c release --product AgentMonitor "${LINK[@]}"
swift build -c release --product agentmon "${LINK[@]}"
swift build -c release --product AgentMonitorWidget "${LINK[@]}"
BIN="$(swift build -c release --show-bin-path)"
APP="build/Agent Monitor.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/AgentMonitor" "$BIN/agentmon" "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Settings > Updates uses these to see when the source is newer than the app.
plutil -insert AMSourceFolder -string "$PWD" "$APP/Contents/Info.plist"
plutil -insert AMBuilt -integer "$STARTED" "$APP/Contents/Info.plist"
Scripts/extras.sh "$APP" "$BIN" -
codesign --force --sign - "$APP/Contents/MacOS/agentmon"
codesign --force --sign - "$APP"
echo "Built $APP"
case "${1:-}" in
  --run) open "$APP" ;;
  --install)
    osascript -e 'quit app id "local.agentmonitor"' >/dev/null 2>&1 || true
    sleep 1
    rm -rf "/Applications/Agent Monitor.app"
    ditto "$APP" "/Applications/Agent Monitor.app"
    open "/Applications/Agent Monitor.app" ;;
esac
