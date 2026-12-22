#!/bin/zsh
# Builds NanoTube.app next to this script using swiftc (no Xcode project required).
set -euo pipefail
cd "$(dirname "$0")"

APP="NanoTube.app"
BIN="$APP/Contents/MacOS/NanoTube"
VERSION="${NANOTUBE_VERSION:-0.2.0}"
SIGN_ID="${SIGN_IDENTITY:--}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

if [[ -f "assets/icon.png" ]]; then
  ICONSET="$(mktemp -d)/AppIcon.iconset"
  mkdir -p "$ICONSET"
  for sz in 16 32 128 256 512; do
    sips -z $sz $sz assets/icon.png --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z $sz2 $sz2 assets/icon.png --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
  rm -rf "$(dirname "$ICONSET")"
fi

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.nanotube.app</string>
  <key>CFBundleName</key><string>NanoTube</string>
  <key>CFBundleDisplayName</key><string>NanoTube</string>
  <key>CFBundleExecutable</key><string>NanoTube</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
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

swiftc -O -whole-module-optimization -parse-as-library \
  -framework AppKit \
  -framework AVFoundation \
  -framework Carbon \
  -framework MediaPlayer \
  -framework Network \
  -o "$BIN" nanotube.swift

codesign --force --deep -s "$SIGN_ID" "$APP"
echo "Built $APP ($(du -sh "$APP" | awk '{print $1}'))"
