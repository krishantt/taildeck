#!/bin/bash
# Builds a throwaway pkg and checks its structure. Installs nothing.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH
cd "$(dirname "$0")/.."
fail() { echo "FAIL: $*" >&2; exit 1; }
for s in packaging/package.sh packaging/uninstall.sh packaging/scripts/*; do bash -n "$s"; done
if command -v shellcheck >/dev/null; then shellcheck packaging/*.sh packaging/scripts/*; fi
if packaging/package.sh '1.0;rm' 2>/dev/null; then fail "bad version accepted"; fi
v=0.0.0
packaging/package.sh $v >/dev/null
pkg=build/TailDeck-$v.pkg
d=$(mktemp -d build/pkgtest.XXXXXX)
trap 'rm -rf "$d" "$pkg"' EXIT
pkgutil --expand "$pkg" "$d/e"
info=$d/e/PackageInfo
grep -q 'identifier="np.com.krishant.taildeck.pkg"' "$info" || fail identifier
grep -q 'relocatable="false"' "$info" || fail relocatable
grep -q '<relocate/>' "$info" || fail "relocate list not empty"
grep -q 'install-location="/"' "$info" || fail install-location
[[ -x $d/e/Scripts/preinstall && -x $d/e/Scripts/postinstall ]] || fail scripts
[[ -z $(lsbom "$d/e/Bom" | awk '$3 != "0/0"') ]] || fail "non root:wheel entries"
mkdir "$d/o"; ditto -x "$d/e/Payload" "$d/o"
[[ -z $(find "$d/o" -type l -o -name '._*') ]] || fail "symlinks or AppleDouble files in payload"
[[ $(find "$d/o" -maxdepth 3 -mindepth 3 | sort | tr '\n' ' ') == \
  "$d/o/Applications/TailDeck.app/Contents $d/o/Library/PrivilegedHelperTools/np.com.krishant.taildeck.helper $d/o/Library/PrivilegedHelperTools/np.com.krishant.taildeck.uninstall " ]] || fail "unexpected payload layout"
[[ ! -e $d/o/Library/LaunchDaemons ]] || fail "plist must come from postinstall"
codesign --verify --strict --deep "$d/o/Applications/TailDeck.app"
codesign --verify --strict "$d/o/Library/PrivilegedHelperTools/np.com.krishant.taildeck.helper"
cmp -s packaging/uninstall.sh "$d/o/Library/PrivilegedHelperTools/np.com.krishant.taildeck.uninstall" || fail uninstall
# Suffix carry-over: run postinstall's plist-parsing block against both new and legacy plists.
# Suffix validation and carry-over use the helper's authoritative policy.
helper=$d/o/Library/PrivilegedHelperTools/np.com.krishant.taildeck.helper
"$helper" --validate-suffix lan || fail "private suffix rejected"
if "$helper" --validate-suffix arpa; then fail "invalid suffix accepted"; fi
printf '<plist version="1.0"><dict><key>ProgramArguments</key><array><string>/x</string><string>501</string><string>vpn.example.org</string><string>lan</string><string>arpa</string><string>Bad;x</string></array></dict></plist>' >"$d/old.plist"
# shellcheck disable=SC2016 # literal code for parse.sh
{
  echo "tool='$helper'"
  sed -n '/^suffix_is_valid()/p' packaging/scripts/postinstall
  sed -n '/^source_plist=/,/^$/p' packaging/scripts/postinstall
  echo 'echo "$olduid ${suffixes[*]}"'
} >"$d/parse.sh"
[[ $(plist=$d/old.plist legacy_plist=$d/missing.plist bash -eu "$d/parse.sh" 2>/dev/null) == "501 vpn.example.org lan" ]] || fail "suffix carry-over"
[[ $(plist=$d/missing.plist legacy_plist=$d/old.plist bash -eu "$d/parse.sh" 2>/dev/null) == "501 vpn.example.org lan" ]] || fail "legacy suffix carry-over"
# shellcheck disable=SC2016 # literal pattern in postinstall
grep -q 'legacy_dns=${dns_dir:-/var/db}/local.taildeck.dns-\$uid.json' packaging/scripts/postinstall || fail "dns migration missing"
echo "packaging tests passed"
