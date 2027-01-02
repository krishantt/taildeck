#!/bin/bash
# Tests network switching with stand-in Tailscale tools. Touches no real network or profile.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
dir=$(cd "$(mktemp -d build/deck.XXXXXX)" && pwd -P)
trap 'pkill -f "$dir/" || true; rm -rf "$dir"' EXIT
mkdir "$dir/home"
cat > "$dir/tailscale" <<'X'
#!/bin/bash
folder=$CFFIXED_USER_HOME
case "${1:-}" in --socket=*) folder=$(dirname "${1#--socket=}"); shift ;; esac
case "${1:-}" in
  status) cat "$folder/status.json" ;;
  debug) cat "$folder/prefs.json" ;;
  set) echo "$2" >> "$folder/set.log"; [[ ! -e $folder/refuse ]] ;;
esac
X
# The command line must read like the real daemon's, because Deck finds leftovers by it.
cat > "$dir/tailscaled" <<'X'
#!/bin/bash
exec -a "$0 $*" sleep 300
X
cat > "$dir/router" <<'X'
#!/bin/bash
while read -r line; do echo "$line" >> "$CFFIXED_USER_HOME/router.log"; echo '{}'; done
echo >> "$CFFIXED_USER_HOME/router.log"
X
chmod +x "$dir"/{tailscale,tailscaled,router}
swiftc -parse-as-library Primary.swift DNSTrust.swift TailscaleClient.swift RoutePlan.swift \
  ProfileLifecycle.swift DeviceCheck.swift Tunnel.swift Deck.swift DeckTests.swift -o "$dir/deck-tests"
DECK_TEST_HOME="$dir/home" CFFIXED_USER_HOME="$dir/home" "$dir/deck-tests"
