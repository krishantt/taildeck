#!/bin/bash
set -eu
cd "$(dirname "$0")/build/release/TailDeck.app/Contents/MacOS"
d=$(mktemp -d /tmp/td.XXXXXX)
pids=()
cleanup(){
 for pid in "${pids[@]}"; do kill "$pid" 2>/dev/null || true; done
 wait
 rm -rf "$d"
}
trap cleanup EXIT
for i in 1 2; do
 mkdir "$d/$i"
 ./tailscaled --tun=userspace-networking --no-logs-no-support --statedir="$d/$i" --socket="$d/$i/s" --socks5-server="127.0.0.1:$((30000+RANDOM%20000))" >"$d/$i/log" 2>&1 &
 pids+=($!)
done
for i in 1 2; do
 for n in {1..50}; do [ -S "$d/$i/s" ] && break; sleep .1; done
 ./tailscale --socket="$d/$i/s" status --json --peers=true | grep '"BackendState": "NeedsLogin"'
done
