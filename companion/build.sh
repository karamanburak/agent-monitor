#!/bin/sh
# Builds the floating desktop companion into companion/build/AgentCompanion.app.
# Needs only the Swift toolchain that ships with the Xcode Command Line Tools — nothing is downloaded.
#   companion/build.sh         build
#   companion/build.sh --run   build, then (re)launch it
set -eu

DIR="$(cd "$(dirname "$0")" && pwd)"
APP="$DIR/build/AgentCompanion.app"
BIN="$APP/Contents/MacOS/AgentCompanion"

mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -o "$BIN" "$DIR/main.swift"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.agent-monitor.companion</string>
  <key>CFBundleName</key><string>AgentCompanion</string>
  <key>CFBundleExecutable</key><string>AgentCompanion</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>12.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Switches to the dashboard tab that is already open instead of opening a new one.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
</dict>
</plist>
PLIST

echo "built $APP"

if [ "${1:-}" = "--run" ]; then
  pkill -x AgentCompanion 2>/dev/null || true
  # Wait for the old instance to go away, or the single-instance guard would stop the new one.
  i=0
  while pgrep -x AgentCompanion >/dev/null 2>&1 && [ $i -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
  open "$APP"
fi
