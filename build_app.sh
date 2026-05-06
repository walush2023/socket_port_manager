#!/bin/bash
# Build SocketPortManager.app — a proper bundle so MenuBarExtra works and there's no Dock icon.
set -uo pipefail
cd "$(dirname "$0")"

CONFIG="${1:-release}"
# SwiftPM occasionally prints a non-fatal "build database disk I/O" warning with a non-zero exit
# even though the binary is produced. Don't abort on that — verify the binary instead.
swift build -c "$CONFIG" || true

BIN=".build/$CONFIG/SocketPortManager"
APP="SocketPortManager.app"

if [[ ! -x "$BIN" ]]; then
  echo "build failed: $BIN not found" >&2
  exit 1
fi
set -e

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/SocketPortManager"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>SocketPortManager</string>
  <key>CFBundleIdentifier</key><string>local.socketportmanager</string>
  <key>CFBundleName</key><string>SocketPortManager</string>
  <key>CFBundleDisplayName</key><string>Socket Port Manager</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

# Ad-hoc sign so Gatekeeper / TCC behave.
codesign --force --deep --sign - "$APP" >/dev/null

echo "Built $APP"
echo "Run:  open $APP   (or double-click)"
