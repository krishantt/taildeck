#!/bin/bash
# Build build/TailDeck-<version>.pkg from build/release. Does not install anything.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")/.."
version=${1:-}
[[ $version =~ ^[0-9]+(\.[0-9]+){0,3}$ ]] || { echo "usage: $0 <version, e.g. 1.2.3>" >&2; exit 2; }
app=build/release/TailDeck.app
helper=build/release/np.com.krishant.taildeck.helper
out=build/TailDeck-$version.pkg
rm -f "$out"

for p in "$app" "$helper"; do [[ -e $p && ! -L $p ]] || { echo "missing or symlinked input: $p" >&2; exit 1; }; done
[[ -d $app && -f $helper ]]
# Payload must not carry symlinks: they could redirect root-owned installs.
links=$(find "$app" "$helper" -type l)
[[ -z $links ]] || { echo "refusing symlinks in payload:" >&2; echo "$links" >&2; exit 1; }
codesign --verify --strict --deep "$app"
codesign --verify --strict "$helper"

work=$(mktemp -d build/pkgwork.XXXXXX)
trap 'rm -rf "$work"' EXIT
root=$work/root scripts=$work/scripts
mkdir -p "$root/Applications" "$root/Library/PrivilegedHelperTools" "$scripts"
ditto --noextattr --noqtn "$app" "$root/Applications/TailDeck.app"
install -m 755 "$helper" "$root/Library/PrivilegedHelperTools/np.com.krishant.taildeck.helper"
install -m 755 packaging/uninstall.sh "$root/Library/PrivilegedHelperTools/np.com.krishant.taildeck.uninstall"
install -m 755 packaging/scripts/preinstall packaging/scripts/postinstall "$scripts/"
chmod -R u+w,go-w "$root"
xattr -cr "$root" "$scripts"  # no AppleDouble ._ files in the payload

# Disable relocation so the app always lands in /Applications, never on a moved copy.
pkgbuild --analyze --root "$root" "$work/components.plist" >/dev/null
i=0
while plutil -extract "$i.RootRelativeBundlePath" raw "$work/components.plist" >/dev/null 2>&1; do
  plutil -replace "$i.BundleIsRelocatable" -bool NO "$work/components.plist"
  plutil -replace "$i.BundleOverwriteAction" -string upgrade "$work/components.plist"
  i=$((i + 1))
done
[[ $i -gt 0 ]] || { echo "no app bundle found in payload" >&2; exit 1; }

COPYFILE_DISABLE=1 pkgbuild --root "$root" --component-plist "$work/components.plist" --scripts "$scripts" \
  --identifier np.com.krishant.taildeck.pkg --version "$version" --install-location / \
  --ownership recommended "$out"
echo "built $out"
