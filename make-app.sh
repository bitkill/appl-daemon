#!/bin/bash
# Builds the release binary and wraps it in a menu bar .app bundle.
# Run on the Mac: ./make-app.sh   →  ApplDaemon.app
set -euo pipefail
cd "$(dirname "$0")"

# The tailnet helper is a separate Go program. Go fetches the pinned modules
# (and a newer Go toolchain, if go.mod needs one) on the first build.
GO=$(command -v go || echo /usr/local/go/bin/go)
if [ ! -x "$GO" ]; then
  echo "Go is needed to build the tailnet helper: https://go.dev/dl/" >&2
  exit 1
fi

swift build -c release
(cd tailnet-helper && CGO_ENABLED=0 "$GO" build -trimpath -ldflags "-s -w" -o ../.build/tailnet-helper .)

APP=ApplDaemon.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/appl-daemon "$APP/Contents/MacOS/appl-daemon"
cp .build/tailnet-helper "$APP/Contents/MacOS/tailnet-helper"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
chmod +x "$APP/Contents/MacOS/appl-daemon"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>appl-daemon</string>
  <key>CFBundleIdentifier</key><string>com.rui.appl-daemon</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleName</key><string>ApplDaemon</string>
  <key>CFBundleDisplayName</key><string>appl-daemon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>appl-daemon needs Automation access to Reminders, Notes, Calendar, Messages and Mail so they can be controlled remotely via MCP.</string>
  <key>NSRemindersFullAccessUsageDescription</key>
  <string>appl-daemon needs full access to Reminders so MCP clients can read and change your reminders.</string>
  <key>NSCalendarsFullAccessUsageDescription</key>
  <string>appl-daemon needs full access to Calendar so MCP clients can read and change your events.</string>
</dict>
</plist>
EOF

# Sign with the stable "appl-daemon Dev" identity when it exists, so macOS keeps
# the app's permissions across rebuilds. Otherwise fall back to ad-hoc signing.
if security find-identity -v -p codesigning | grep -q '"appl-daemon Dev"'; then
    codesign --force --sign "appl-daemon Dev" --identifier com.rui.appl-daemon "$APP"
    echo "Signed with appl-daemon Dev."
else
    codesign --force --sign - --identifier com.rui.appl-daemon "$APP"
    echo "Signed ad hoc. Run ./setup-signing.sh once for a stable identity."
fi

echo "Built $APP."
echo "Config lives in ~/.config/appl-daemon.env (APPL_TOKEN, APPL_HOST, APPL_PORT), e.g.:"
echo "  mkdir -p ~/.config && printf 'APPL_TOKEN=%s\nAPPL_HOST=0.0.0.0\nAPPL_PORT=7433\n' \"\$(openssl rand -hex 24)\" > ~/.config/appl-daemon.env"
echo "Move $APP to /Applications and add it to System Settings → General → Login Items to start at login."
