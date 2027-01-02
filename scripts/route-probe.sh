#!/bin/bash
# Which routes let a socket pinned to the physical interface out while the internet is routed elsewhere?
set -uo pipefail
[[ ${GITHUB_ACTIONS:-} == true ]] || exit 1
ifc=$(route -n get default | awk '/interface:/{print $2}'); gw=$(route -n get default | awk '/gateway:/{print $2}')
sudo ifconfig feth0 create; sudo ifconfig feth0 inet 198.19.255.254/32 up
pinned() { curl -4 -sS -m 5 -o /dev/null --interface "if!$ifc" https://1.1.1.1 2>&1 && echo works || echo fails; }
plain() { curl -4 -sS -m 3 -o /dev/null https://1.1.1.1 2>&1 && echo direct || echo "captured"; }
try() { echo "== $1"; echo "pinned: $(pinned)"; echo "plain:  $(plain)"; }
try "nothing changed"
for h in 0.0.0.0/1 128.0.0.0/1; do sudo route -n add -net $h -interface feth0; done
try "A: two halves"
sudo route -n add -net default "$gw" -ifscope "$ifc"
try "B: halves + scoped default"; netstat -rn -f inet | grep -E "^(default|0/1|128)"
for h in 0.0.0.0/1 128.0.0.0/1; do sudo route -n add -net $h "$gw" -ifscope "$ifc"; done
try "C: halves + scoped halves"; netstat -rn -f inet | grep -E "^(default|0/1|128)"
sudo route -n delete -net default -ifscope "$ifc"
try "D: C without the scoped default"
echo "== interface disappears"; sudo ifconfig feth0 destroy; sleep 1; echo "plain: $(plain)"; netstat -rn -f inet | grep -E "^(default|0/1|128)"
