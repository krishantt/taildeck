#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export MACOSX_DEPLOYMENT_TARGET=14.0
version=$(cat VERSION)
out=build/release
app="$out/TailDeck.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources"
./scripts/tailscale.sh
cp -f build/distbin/tailscale{,d} "$app/MacOS/"
cp -f build/distbin/Tailscale-LICENSE "$app/Resources/"
cp -f LICENSE "$app/Resources/TailDeck-LICENSE"
swift scripts/icon.swift
iconutil -c icns build/TailDeck.iconset -o "$app/Resources/TailDeck.icns"
cat > "$app/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>np.com.krishant.taildeck</string>
<key>CFBundleName</key><string>TailDeck</string>
<key>CFBundleExecutable</key><string>TailDeck</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>16</string>
<key>CFBundleIconFile</key><string>TailDeck.icns</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
go build -trimpath -ldflags="-s -w" -o "$out/np.com.krishant.taildeck.helper" ./helper
go build -trimpath -ldflags="-s -w" -o "$app/MacOS/router" ./router
swiftc -O -target "$(uname -m)-apple-macosx14.0" -parse-as-library Primary.swift DNSTrust.swift TailscaleClient.swift RoutePlan.swift ProfileLifecycle.swift DeviceCheck.swift Tunnel.swift Taildeck.swift -o "$app/MacOS/TailDeck"
python3 scripts/notices.py "$app/Resources/ThirdPartyNotices.txt" "$app/MacOS/"{router,tailscale,tailscaled} "$out/np.com.krishant.taildeck.helper"
codesign --force --sign - "$out/np.com.krishant.taildeck.helper"
codesign --force --sign - "$out/TailDeck.app"
codesign --verify --strict --deep "$out/TailDeck.app"
