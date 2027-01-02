#!/bin/bash
set -euo pipefail
version=1.106.7
commit=d2641f8fb86254fe12d145ff57e6846603ef0257
out="$PWD/build/distbin"
mkdir -p "$out"
go mod download -json "tailscale.com@v$version" > build/tailscale-module.json
grep -Fq '"Sum": "h1:UFEwT20+pFrRzvfAaotA3GboGB36bYE156nZYHG41iI="' build/tailscale-module.json
cd "$(go env GOMODCACHE)/tailscale.com@v$version"
cp -f LICENSE "$out/Tailscale-LICENSE"
# Keep each daemon's own connections on the physical network. Tailscale turns this off
# for userspace networking, where nothing normally routes traffic back into the daemon.
src="$out/../tailscale-$version"
rm -rf "$src"
cp -R . "$src"
chmod -R u+w "$src"
cd "$src"
[[ $(grep -c 'netns.SetEnabled(!onlyNetstack)' cmd/tailscaled/tailscaled.go) == 1 ]]
sed -i '' 's/netns.SetEnabled(!onlyNetstack)/netns.SetEnabled(true)/' cmd/tailscaled/tailscaled.go
go build -trimpath -ldflags "-s -w -X tailscale.com/version.longStamp=$version-t${commit:0:9} -X tailscale.com/version.shortStamp=$version -X tailscale.com/version.gitCommitStamp=$commit" -o "$out/" ./cmd/tailscale ./cmd/tailscaled
