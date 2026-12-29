#!/usr/bin/env bash
# Adds the widget and the list of Shortcuts actions to an app that is being put together. bundle.sh and dmg.sh run it.
#   Scripts/extras.sh <app> <folder with the built programs> <signing identity> [codesign options…]
set -euo pipefail
cd "$(dirname "$0")/.."
APP="$1"; BIN="$2"; IDENTITY="$3"; shift 3

# Widget
EXT="$APP/Contents/PlugIns/AgentMonitorWidget.appex/Contents"
mkdir -p "$EXT/MacOS"
cp "$BIN/AgentMonitorWidget" "$EXT/MacOS/"
strip -S -x "$EXT/MacOS/AgentMonitorWidget"
cp Resources/Widget-Info.plist "$EXT/Info.plist"
for k in CFBundleShortVersionString CFBundleVersion; do
  plutil -replace "$k" -string "$(plutil -extract "$k" raw -o - Resources/Info.plist)" "$EXT/Info.plist"
done
codesign --force "$@" --entitlements Resources/Widget.entitlements --sign "$IDENTITY" "$APP/Contents/PlugIns/AgentMonitorWidget.appex"

# Shortcuts finds actions in a file that Xcode writes for its own projects. SwiftPM doesn't, so it is made here:
# the compiler notes the fixed values in Intents.swift, and Apple's tool turns those into that file.
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SDK="$(xcrun --sdk macosx --show-sdk-path)"
TARGET="$(uname -m)-apple-macos26.0"
SOURCE="$PWD/Sources/AgentMonitor/Intents.swift"
echo '["AppIntent","EntityQuery","AppEntity","TransientEntity","AppEnum","AppShortcutProviding","AppShortcutsProvider","AnyResolverProviding","AppIntentsPackage","DynamicOptionsProvider"]' > "$WORK/protocols.json"
xcrun swiftc -parse-as-library -emit-module -emit-module-path "$WORK/AgentMonitorGlance.swiftmodule" -module-name AgentMonitorGlance -swift-version 5 -sdk "$SDK" -target "$TARGET" Sources/AgentMonitorGlance/Glance.swift
xcrun swiftc -parse-as-library -c -wmo -module-name AgentMonitor -swift-version 5 -sdk "$SDK" -target "$TARGET" -I "$WORK" \
  -emit-const-values-path "$WORK/Intents.swiftconstvalues" -Xfrontend -const-gather-protocols-file -Xfrontend "$WORK/protocols.json" -o "$WORK/Intents.o" "$SOURCE"
echo "$SOURCE" > "$WORK/sources"
echo "$WORK/Intents.swiftconstvalues" > "$WORK/values"
xcrun appintentsmetadataprocessor --output "$APP/Contents/Resources" --toolchain-dir "$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")" \
  --module-name AgentMonitor --sdk-root "$SDK" --xcode-version "$(xcodebuild -version | awk '/Build version/ {print $3}')" --platform-family macOS \
  --deployment-target 26.0 --target-triple "$TARGET" --source-file-list "$WORK/sources" --swift-const-vals-list "$WORK/values" --force --quiet-warnings
grep -q CostToday "$APP/Contents/Resources/Metadata.appintents/extract.actionsdata" || { echo "The Shortcuts actions were not found." >&2; exit 1; }
