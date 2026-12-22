#!/bin/bash
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
cd "$(dirname "$0")"
label=np.com.krishant.taildeck.helper
tool=/Library/PrivilegedHelperTools/$label
plist=/Library/LaunchDaemons/$label.plist
[[ $EUID == 0 ]] || { echo "Administrator installation required"; exit 1; }
if [[ ${1:-} == --uninstall ]]; then
  launchctl bootout system/$label 2>/dev/null || true
  rm -f "$plist" "$tool"
  if [[ -S /var/run/$label.sock ]];then rm -f /var/run/$label.sock;fi
  exit
fi
uid=${SUDO_UID:-$(stat -f %u /dev/console)}
[[ $uid =~ ^[0-9]+$ && $uid -ge 500 ]]
for domain in "$@"; do [[ $domain =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || exit 1;done
sourcebin=build/release/np.com.krishant.taildeck.helper
codesign --verify --strict "$sourcebin"
launchctl bootout system/$label 2>/dev/null || true
install -o root -g wheel -m 755 "$sourcebin" "$tool"
tmp=$(mktemp /Library/LaunchDaemons/.taildeck.XXXXXX)
trap 'rm -f "$tmp"' EXIT
{
 echo '<plist version="1.0"><dict><key>Label</key><string>np.com.krishant.taildeck.helper</string>'
 echo '<key>ProgramArguments</key><array>'
 printf '<string>%s</string>\n' "$tool" "$uid" "$@"
 echo '</array><key>RunAtLoad</key><true/><key>KeepAlive</key><true/></dict></plist>'
} >"$tmp"
plutil -lint "$tmp"
install -o root -g wheel -m 644 "$tmp" "$plist"
launchctl bootstrap system "$plist"
launchctl print system/$label |grep 'state ='
