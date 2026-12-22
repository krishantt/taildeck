#!/bin/bash
set -eu
cd "$(dirname "$0")"
app=build/ne/Taildeck.app/Contents
ext="$app/Library/SystemExtensions/np.com.krishant.taildeck.tunnel.systemextension/Contents"
mkdir -p "$ext/MacOS"
rm -f "$app/embedded.provisionprofile" "$ext/embedded.provisionprofile"
mkdir -p "$app/MacOS" "$app/Resources"
if ! compgen -G 'build/tailscale/*/bin/tailscaled' >/dev/null; then
  brew fetch tailscale
  tar xf "$(brew --cache tailscale)" -C build
fi
cp -f build/tailscale/*/bin/tailscale{,d} "$app/MacOS/"
cp -f build/tailscale/*/LICENSE "$app/Resources/Tailscale-LICENSE"
go build -buildmode=c-archive -o build/ne/libtd.a ./router
swiftc -module-name TaildeckTunnel -import-objc-header build/ne/libtd.h Extension/main.swift Primary.swift build/ne/libtd.a -framework Security -framework SystemConfiguration -framework CoreFoundation -o "$ext/MacOS/TaildeckTunnel"
swiftc -parse-as-library Primary.swift DNSTrust.swift Taildeck.swift Tunnel.swift -o "$app/MacOS/Taildeck"
python3 Extension/package.py
