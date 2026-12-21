#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=$(cat VERSION)
base="TailDeck-$version"
src=$(mktemp -d build/volume.XXXXXX)
trap 'rm -rf "$src"' EXIT
cp "build/$base.pkg" "$src"
cp build/release/TailDeck.app/Contents/Resources/TailDeck.icns "$src/.VolumeIcon.icns"
SetFile -a C "$src"
hdiutil create -ov -volname "TailDeck $version" -srcfolder "$src" -format UDZO -fs HFS+ "build/$base.dmg"
hdiutil verify "build/$base.dmg"
(cd build && shasum -a 256 "$base.pkg" "$base.dmg" > SHA256SUMS)
