#!/bin/zsh
# Builds the xreal helper and registers it with installed Chromium browsers.
set -euo pipefail
cd "$(dirname "$0")/.."

support="$HOME/Library/Application Support"
# Chrome gives the helper its own privacy identity. macOS can only ask about
# local network access for an app bundle, so a bare binary is silently blocked.
app="$support/XREAL WebXR/XREAL WebXR.app"
helper="$app/Contents/MacOS/xreal-webxr"
swift build -c release --product xreal
mkdir -p "${helper:h}"
install -m 755 "$(swift build -c release --show-bin-path)/xreal" "$helper"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.xreal.control.webxr</string>
  <key>CFBundleName</key><string>XREAL WebXR</string>
  <key>CFBundleDisplayName</key><string>XREAL WebXR</string>
  <key>CFBundleExecutable</key><string>xreal-webxr</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>XREAL WebXR reads head tracking from your glasses over their USB-C network connection.</string>
</dict></plist>
PLIST
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "${SIGN_IDENTITY:--}" "$app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app"
rm -f "$support/XREAL WebXR/xreal" # Left by earlier versions of this script.

for browser in "Google/Chrome" "BraveSoftware/Brave-Browser" "Chromium" "Microsoft Edge"; do
  [[ -d "$support/$browser" ]] || continue
  mkdir -p "$support/$browser/NativeMessagingHosts"
  cat > "$support/$browser/NativeMessagingHosts/local.xreal.control.json" <<JSON
{
  "name": "local.xreal.control",
  "description": "XREAL Control head tracking",
  "path": "$helper",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://cpcgekfenngapdmnhbagjknolabhbfoe/"]
}
JSON
  echo "Registered with $browser"
done
echo "Now open chrome://extensions, turn on Developer mode, choose Load unpacked and select:"
echo "  $PWD/extension"
