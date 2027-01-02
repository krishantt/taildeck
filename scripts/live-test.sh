#!/bin/bash
# Installs TailDeck and connects it to three private Headscale networks. Changes the
# Mac it runs on, so it only runs on a disposable one. See .github/workflows/live.yml.
# macOS bash does not stop on a bare [[ ]] or (( )), so every check needs an explicit exit.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ ${GITHUB_ACTIONS:-} == true ]] || { echo "live-test.sh only runs on a disposable CI Mac" >&2; exit 1; }
work=$(mktemp -d /tmp/live.XXXXXX)
app=/Applications/TailDeck.app/Contents/MacOS
bundle=np.com.krishant.taildeck
version=0.29.9

step() { echo; echo "== $*"; }
diagnose() {
  echo "--- diagnostics"; scutil --dns | head -60; netstat -rn | grep -E "utun|198\.19|^default" || true
  for s in ~/.taildeck/*/sock; do "$app/tailscale" --socket="$s" status || true; done
  tail -n 20 "$work"/*.log || true
}
finish() { code=$?; [[ $code == 0 ]] || diagnose; jobs -p | xargs kill 2>/dev/null || true; exit $code; }
trap finish EXIT
until_ok() { # seconds, description, command...
  local end=$((SECONDS + $1)) what=$2; shift 2
  until "$@" >/dev/null 2>&1; do
    ((SECONDS < end)) || { echo "FAILED: $what" >&2; "$@" || true; return 1; }
    sleep 1
  done
  echo "ok: $what"
}
json() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
internet() { curl -fsS -m 10 -o /dev/null https://github.com; }

step "install"
stat -f 'console user %Su' /dev/console
sudo installer -pkg "build/TailDeck-$(cat VERSION).pkg" -target /
until_ok 10 "helper is listening" test -S /var/run/$bundle.helper.sock
python3 verify-helper.py

step "private networks"
curl -fsSL -o "$work/headscale" "https://github.com/juanfont/headscale/releases/download/v$version/headscale_${version}_darwin_arm64"
chmod +x "$work/headscale"
hs() { local n=$1; shift; "$work/headscale" -c "$work/$n/config.yaml" "$@"; }
network() { # name, port, address prefixes
  local dir=$work/$1
  mkdir "$dir"
  cat > "$dir/config.yaml" <<Y
server_url: http://127.0.0.1:$2
listen_addr: 127.0.0.1:$2
metrics_listen_addr: 127.0.0.1:$(($2 + 1))
grpc_listen_addr: 127.0.0.1:$(($2 + 2))
noise: {private_key_path: $dir/noise.key}
prefixes: {$3}
derp: {urls: ["https://controlplane.tailscale.com/derpmap/default"], auto_update_enabled: false}
database: {type: sqlite, sqlite: {path: $dir/db.sqlite}}
dns: {magic_dns: true, base_domain: $1.test.internal, override_local_dns: false, nameservers: {global: []}}
unix_socket: $dir/hs.sock
unix_socket_permission: "0700"
Y
  hs "$1" serve > "$work/headscale-$1.log" 2>&1 &
  until_ok 20 "$1 control server" curl -fsS "http://127.0.0.1:$2/health"
  hs "$1" users create tester
  # One device that answers with its network's name.
  mkdir "$dir/web" "$dir/box"; echo "$1" > "$dir/web/index.html"
  python3 -m http.server --bind 127.0.0.1 --directory "$dir/web" $(($2 + 3)) > /dev/null 2>&1 &
  "$app/tailscaled" --tun=userspace-networking --no-logs-no-support --statedir="$dir/box" \
    --socket="$dir/box/s" > "$work/box-$1.log" 2>&1 &
  until_ok 10 "$1 device daemon" test -S "$dir/box/s"
  local key
  key=$(hs "$1" preauthkeys create --user 1 -o json | json 'd["key"]')
  "$app/tailscale" --socket="$dir/box/s" up --login-server="http://127.0.0.1:$2" --auth-key="$key" --hostname=box
  "$app/tailscale" --socket="$dir/box/s" serve --bg --tcp 9000 "tcp://127.0.0.1:$(($2 + 3))"
  echo "$1 box: $("$app/tailscale" --socket="$dir/box/s" ip | xargs)"
}
v4='v4: 100.64.0.0/10' v6='v6: "fd7a:115c:a1e0::/48"'
network home 8100 "$v4, $v6"
network work 8200 "$v4, $v6"
network six 8300 "$v6"

step "sign in with the app"
ids=(aaaaaaaa-0000-4000-8000-000000000001 aaaaaaaa-0000-4000-8000-000000000002 aaaaaaaa-0000-4000-8000-000000000003)
names=(home work six) ports=(8100 8200 8300)
profiles=$(for i in 0 1 2; do
  echo "{\"id\":\"${ids[i]}\",\"name\":\"${names[i]}\",\"server\":\"http://127.0.0.1:${ports[i]}\",\"hosts\":{}}"
done | paste -sd, -)
defaults write $bundle profiles -data "$(printf '[%s]' "$profiles" | xxd -p | tr -d '\n')"
defaults write $bundle resumeProfiles -array "${ids[@]}"
open -a TailDeck
state() { "$app/tailscale" --socket="$HOME/.taildeck/$(tr a-z A-Z <<< "$1")/sock" status --json; }
asks() { [[ $(state "$1" | json 'd.get("AuthURL") or ""') == http* ]]; }
running() { [[ $(state "$1" | json 'd["BackendState"]') == Running ]]; }
for i in 0 1 2; do
  until_ok 40 "${names[i]} asks for sign-in" asks "${ids[i]}"
  key=$(state "${ids[i]}" | json 'd["AuthURL"].rsplit("/",1)[1]')
  hs "${names[i]}" auth register --auth-id "$key" --user tester || { hs "${names[i]}" auth register --help; exit 1; }
  until_ok 40 "${names[i]} is connected" running "${ids[i]}"
done

step "reach devices by name"
says() { [[ $(curl -fsS -m 10 "http://$1:9000/") == "$2" ]]; }
address() { python3 -c 'import socket,sys; print(socket.gethostbyname(sys.argv[1]))' "$1"; }
for n in "${names[@]}"; do
  until_ok 40 "$n device answers" says "box.$n.test.internal" "$n"
  echo "   $(address "box.$n.test.internal")"
done
[[ $(address box.home.test.internal) != $(address box.work.test.internal) ]] || { echo "FAILED: both names share an address" >&2; exit 1; }
echo "ok: networks sharing an address stay apart"
until_ok 5 "internet still works" internet

step "quit"
osascript -e 'quit app "TailDeck"'
clean() { ! scutil --dns | grep -q test.internal && ! netstat -rn -f inet | grep -q '^198\.19' && ! pgrep -f "$app/tailscaled --socket=$HOME"; }
until_ok 20 "DNS, routes and daemons are gone" clean
until_ok 5 "internet still works" internet

step "reconnect at launch"
open -a TailDeck
until_ok 60 "home device answers again" says box.home.test.internal home
osascript -e 'quit app "TailDeck"'
until_ok 20 "cleans up again" clean

step "uninstall"
sudo /Library/PrivilegedHelperTools/$bundle.uninstall
for left in /Applications/TailDeck.app /Library/PrivilegedHelperTools/$bundle.helper /Library/LaunchDaemons/$bundle.helper.plist; do
  [[ ! -e $left ]] || { echo "FAILED: $left is still there" >&2; exit 1; }
done
if pgrep -f $bundle.helper; then echo "FAILED: the helper is still running" >&2; exit 1; fi
echo "ok: the app and helper are gone"
until_ok 5 "internet still works" internet
echo; echo "live test passed"
