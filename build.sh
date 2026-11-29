#!/bin/zsh
# Builds NanoYT.app next to this script using swiftc (no Xcode project required).
set -euo pipefail
cd "$(dirname "$0")"

APP="NanoYT.app"
BIN="$APP/Contents/MacOS/NanoYT"
VERSION="${NANOYT_VERSION:-0.1.0}"
SIGN_ID="${SIGN_IDENTITY:--}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.nanoyt.app</string>
  <key>CFBundleName</key><string>NanoYT</string>
  <key>CFBundleDisplayName</key><string>NanoYT</string>
  <key>CFBundleExecutable</key><string>NanoYT</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppTransportSecurity</key><dict>
    <key>NSAllowsLocalNetworking</key><true/>
  </dict>
</dict></plist>
EOF

swiftc -O -whole-module-optimization \
  -framework AppKit \
  -framework AVFoundation \
  -framework Carbon \
  -framework MediaPlayer \
  -framework Network \
  -o "$BIN" nanoyt.swift

codesign --force --deep -s "$SIGN_ID" "$APP"
echo "Built $APP ($(du -sh "$APP" | awk '{print $1}'))"
