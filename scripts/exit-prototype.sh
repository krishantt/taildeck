#!/bin/bash
# Prototype: send a throwaway Mac's internet traffic through an exit node on a managed network.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ ${GITHUB_ACTIONS:-} == true ]] || { echo "only runs on a disposable CI Mac" >&2; exit 1; }
work=$(mktemp -d /tmp/exit.XXXXXX); app=/Applications/TailDeck.app/Contents/MacOS; repo=$PWD
step() { echo; echo "== $*"; }
diagnose() { echo "--- diagnostics"; netstat -rn -f inet | head -25; tail -n 25 "$work"/*.log || true; }
finish() { code=$?; [[ $code == 0 ]] || diagnose; exec 9>&- || true; jobs -p | xargs kill 2>/dev/null || true; exit $code; }
trap finish EXIT
until_ok() { local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@" >/dev/null 2>&1; do ((SECONDS < end)) || { echo "FAILED: $what"; "$@" || true; return 1; }; sleep 1; done; echo "ok: $what"; }
json() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

step "environment"
netstat -rn | grep default; scutil --dns | grep nameserver | sort -u
ifc=$(route -n get default | awk '/interface:/{print $2}'); echo "physical interface $ifc"

step "install"
sudo installer -pkg "build/TailDeck-$(cat VERSION).pkg" -target / >/dev/null
until_ok 10 "helper" test -S /var/run/np.com.krishant.taildeck.helper.sock

step "exit node that always leaves by $ifc"
# It shares this Mac with the client, so its internet side must ignore the client's routes.
stock=$(go env GOMODCACHE)/tailscale.com@v1.106.7
cp -R build/tailscale-1.106.7 "$work/src"; ns=$work/src/wgengine/netstack
sed -i '' 's/var stdDialer net.Dialer/stdDialer := physicalDialer()/' "$ns/netstack.go"
grep -q 'physicalDialer()' "$ns/netstack.go"
cat > "$ns/physical.go" <<G
package netstack

import (
	"net"
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

func physicalDialer() *net.Dialer {
	return &net.Dialer{Control: func(_, _ string, c syscall.RawConn) error {
		i, err := net.InterfaceByName(os.Getenv("EXIT_IF"))
		if err != nil {
			return err
		}
		return c.Control(func(fd uintptr) { unix.SetsockoptInt(int(fd), unix.IPPROTO_IP, unix.IP_BOUND_IF, i.Index) })
	}}
}
G
(cd "$work/src" && go build -o "$work/boxd" ./cmd/tailscaled) &
(cd "$stock" && go build -o "$work/stockd" ./cmd/tailscaled) &
wait
v=0.29.9; curl -fsSL -o "$work/headscale" "https://github.com/juanfont/headscale/releases/download/v$v/headscale_${v}_darwin_arm64"; chmod +x "$work/headscale"
cat > "$work/config.yaml" <<Y
server_url: http://127.0.0.1:8100
listen_addr: 127.0.0.1:8100
metrics_listen_addr: 127.0.0.1:8101
grpc_listen_addr: 127.0.0.1:8102
noise: {private_key_path: $work/noise.key}
prefixes: {v4: 100.64.0.0/10, v6: "fd7a:115c:a1e0::/48"}
derp: {urls: ["https://controlplane.tailscale.com/derpmap/default"], auto_update_enabled: false}
database: {type: sqlite, sqlite: {path: $work/db.sqlite}}
dns: {magic_dns: true, base_domain: home.test.internal, override_local_dns: false, nameservers: {global: []}}
unix_socket: $work/hs.sock
unix_socket_permission: "0700"
Y
hs() { "$work/headscale" -c "$work/config.yaml" "$@" 2>/dev/null; }
hs serve > "$work/headscale.log" & until_ok 20 "control server" curl -fsS http://127.0.0.1:8100/health
hs users create tester; key=$(hs preauthkeys create --user 1 --reusable -o json | json 'd["key"]')
ts() { local n=$1; shift; "$app/tailscale" --socket="$work/$n.s" "$@" 2> >(grep -v "client version" >&2); }
mkdir "$work/box" "$work/client"
EXIT_IF=$ifc "$work/boxd" --tun=userspace-networking --no-logs-no-support --statedir="$work/box" --socket="$work/box.s" > "$work/box.log" 2>&1 & box=$!
until_ok 10 "exit node daemon" test -S "$work/box.s"
ts box up --login-server=http://127.0.0.1:8100 --auth-key="$key" --hostname=box --advertise-exit-node
hs nodes approve-routes -i 1 -r 0.0.0.0/0,::/0
client() { # binary
  "$1" --tun=userspace-networking --no-logs-no-support --statedir="$work/client" --socket="$work/client.s" --socks5-server=127.0.0.1:21111 > "$work/client.log" 2>&1 & pid=$!
  until_ok 10 "client daemon" test -S "$work/client.s"
}
client "$app/tailscaled"
ts client up --login-server=http://127.0.0.1:8100 --auth-key="$key" --hostname=client
until_ok 20 "exit node offered" bash -c "'$app/tailscale' --socket=$work/client.s exit-node list | grep -q box"
ts client set --exit-node=100.64.0.1 --exit-node-allow-lan-access

sent() { ts box status --json | json 'sum(p["TxBytes"] for p in d["Peer"].values())'; }
fetch() { curl -4 -fsS -m "${1:-20}" -o /dev/null -w '%{speed_download} bytes/s, connect %{time_connect}s' 'https://speed.cloudflare.com/__down?bytes=5000000'; }
measure() { # expectation, description
  local before after; before=$(sent); fetch || { echo "FAILED: download ($2)"; return 1; }; echo; after=$(sent)
  echo "   exit node carried $((after - before)) bytes"
  if [[ $1 == exit ]]; then test $((after - before)) -gt 5000000; else test $((after - before)) -lt 500000; fi || { echo "FAILED: $2"; return 1; }
  echo "ok: $2"
}
mkfifo "$work/plan"
route_on() {
  "$app/router" < "$work/plan" > "$work/router.out" 2> "$work/router.log" & router=$!
  exec 9> "$work/plan"
  echo "{\"names\":{\"box.home.test.internal\":{\"IP\":\"100.64.0.1\",\"Port\":21111}},\"subnets\":{\"0.0.0.0/1\":21111,\"128.0.0.0/1\":21111},\"daemons\":{\"21111\":$pid,\"1\":$box}}" >&9
  until_ok 10 "router applied the routes" grep -q '{}' "$work/router.out"
}
step "without the route"; measure direct "traffic goes out directly"
step "with the route"
# Lets sockets pinned to the physical interface out while the internet is routed elsewhere.
gw=$(route -n get default | awk '/gateway:/{print $2}'); sudo route -n add -net default "$gw" -ifscope "$ifc"
route_on; netstat -rn -f inet | grep -E "^(0/1|128)"
measure exit "traffic leaves through the exit node"
measure exit "and keeps doing so"
until_ok 10 "the local network gateway still resolves names" python3 -c 'import socket; socket.gethostbyname("github.com")'
top -l 2 -n 5 -stats command,cpu | tail -6

step "daemon stays up for 60 seconds"
sleep 60; ts client status; measure exit "still works"

step "daemon restarts while the route is on"
kill "$pid"; wait "$pid" 2>/dev/null || true; rm -f "$work/client.s"; client "$app/tailscaled"
echo "{\"names\":{\"box.home.test.internal\":{\"IP\":\"100.64.0.1\",\"Port\":21111}},\"subnets\":{\"0.0.0.0/1\":21111,\"128.0.0.0/1\":21111},\"daemons\":{\"21111\":$pid,\"1\":$box}}" >&9
until_ok 40 "internet returns" fetch 10; measure exit "through the exit node"

step "exit node disappears"
kill -STOP "$box"; sleep 3
if fetch 10; then echo; echo "RESULT: traffic leaked past the exit node"; else echo; echo "RESULT: internet stops, nothing leaks"; fi
kill -CONT "$box"; until_ok 60 "internet returns with the exit node" fetch 10

step "router crashes"
kill -9 "$router"; until_ok 15 "routes are withdrawn" bash -c "! netstat -rn -f inet | grep -qE '^0/1'"
measure direct "internet works directly again"; exec 9>&-

step "unpatched daemon, for comparison"
kill "$pid"; wait "$pid" 2>/dev/null || true; rm -f "$work/client.s"; client "$work/stockd"; until_ok 30 "connected" ts client ping --c=1 100.64.0.1
route_on; sleep 5
if fetch 15; then echo; echo "RESULT: stock build also works"; else echo; echo "RESULT: stock build loses its connection"; fi
ts client status || true
echo; echo "prototype finished"
