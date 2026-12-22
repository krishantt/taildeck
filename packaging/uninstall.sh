#!/bin/bash
# Installed as /Library/PrivilegedHelperTools/np.com.krishant.taildeck.uninstall. Leaves ~/.taildeck untouched.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
[[ $EUID == 0 ]] || { echo "run with sudo" >&2; exit 1; }
for label in np.com.krishant.taildeck.helper local.taildeck.helper; do
  launchctl bootout system/$label 2>/dev/null || true
  rm -f /Library/LaunchDaemons/$label.plist /Library/PrivilegedHelperTools/$label
  if [[ -S /var/run/$label.sock ]]; then rm -f /var/run/$label.sock; fi
done
app=/Applications/TailDeck.app
if [[ -L $app ]]; then rm -f "$app"; elif [[ -d $app ]]; then rm -rf "$app"; fi
pkgutil --forget np.com.krishant.taildeck.pkg >/dev/null 2>&1 || true
pkgutil --forget local.taildeck.pkg >/dev/null 2>&1 || true
rm -f /Library/PrivilegedHelperTools/local.taildeck.uninstall /Library/PrivilegedHelperTools/np.com.krishant.taildeck.uninstall
echo "TailDeck removed; profile data in ~/.taildeck was kept"
