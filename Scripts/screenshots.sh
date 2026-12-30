#!/usr/bin/env bash
# Makes pictures of the app from invented data, in the folder given. Nothing from this Mac's agents is read.
#   Scripts/screenshots.sh <new folder> [light|dark] [all|one|none]
# The last says how many agents to invent, to see the app where only some are used.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="${1:?Give a folder for the pictures}"
mkdir -p "$OUT"; OUT="$(cd "$OUT" && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swift build -c release --scratch-path .build/tests --product AgentMonitor
APP="$WORK/Agent Monitor.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$WORK/home"
cp .build/tests/release/AgentMonitor "$APP/Contents/MacOS/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# Another identifier, so the real app's settings are neither used nor changed.
sed 's/local\.agentmonitor/local.agentmonitor.demo/' Resources/Info.plist > "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" 2>/dev/null
# CFFIXED_USER_HOME makes the app look for agent files in the empty folder instead of yours.
export AGENTMON_DB="$WORK/history.sqlite" AGENTMON_DEMO="$WORK/processes.json" AGENTMON_HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home"
[ "${2:-light}" = "light" ] || export AGENTMON_DARK=1
# The app makes the empty history, which is then filled.
swift run -c release --scratch-path .build/tests agentmon status > /dev/null
case "${3:-all}" in
  none) echo '[]' > "$AGENTMON_DEMO" ;;
  *) python3 Scripts/demo-data.py "$WORK/home" "$AGENTMON_DB" "$AGENTMON_DEMO" ;;
esac
if [ "${3:-all}" = "one" ]; then
  for t in events usage agents; do sqlite3 "$AGENTMON_DB" "DELETE FROM $t WHERE session NOT LIKE 'claudeCode:%'"; done
  sqlite3 "$AGENTMON_DB" "DELETE FROM sessions WHERE client != 'claudeCode'; DELETE FROM samples WHERE key LIKE 'client:%' AND key != 'client:claudeCode'; DELETE FROM alerts;"
fi
export AGENTMON_SESSION="$(sqlite3 "$AGENTMON_DB" "SELECT id FROM sessions WHERE client = 'claudeCode' ORDER BY context_tokens DESC LIMIT 1")"
AGENTMON_SNAPSHOT="$OUT" AGENTMON_SIZE="${AGENTMON_SIZE:-1500x1000}" "$APP/Contents/MacOS/AgentMonitor"
# A picture drawn this way leaves the chosen tab blank, so the title bar is cut off the window pictures.
cat > "$WORK/crop.swift" <<'SWIFT'
import AppKit
for f in CommandLine.arguments.dropFirst() {
    guard let r = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: f))), let c = r.cgImage?.cropping(to: CGRect(x: 0, y: 53, width: r.pixelsWide, height: r.pixelsHigh - 53)) else { continue }
    try! NSBitmapImageRep(cgImage: c).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: f))
}
SWIFT
find "$OUT" -name "*.png" \( -name "Dashboard*" -o -name "Session*" -o -name "Activity*" -o -name "Tools*" -o -name "Usage*" -o -name "Processes*" -o -name "Alerts*" -o -name "Extensions*" -o -name "Hierarchy*" -o -name "Board*" \) -exec xcrun swift "$WORK/crop.swift" {} +
