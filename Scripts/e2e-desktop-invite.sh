#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYNCTHING_BIN="${SYNCTHING_BIN:-syncthing}"

if [ -z "${ROOSYNC_NS_INNER:-}" ]; then
    cargo build --locked --manifest-path "$REPO_ROOT/Desktop/Cargo.toml"
    export ROOSYNC_NS_OUTER="$(readlink /proc/self/ns/net)"
    exec unshare --user --map-root-user --mount --pid --fork --mount-proc --net env ROOSYNC_NS_INNER=1 bash "$0"
fi

if [ -z "${ROOSYNC_NS_OUTER:-}" ]; then
    echo "fatal: no outer namespace identity supplied, refusing network changes" >&2
    exit 1
fi
INNER_NS="$(readlink /proc/self/ns/net)"
if [ "$INNER_NS" = "$ROOSYNC_NS_OUTER" ]; then
    echo "fatal: still in the original network namespace, refusing network changes" >&2
    exit 1
fi
if [ "$$" != "1" ]; then
    echo "fatal: not the first process of a private PID namespace, refusing to run next to host processes" >&2
    exit 1
fi
if ip -o link show | grep -vE '^[0-9]+: lo:' | grep -q .; then
    echo "fatal: unexpected interfaces in the private namespace" >&2
    exit 1
fi
if ip -o addr show dev lo | grep -q '100\.64\.'; then
    echo "fatal: loopback already carries fixture addresses" >&2
    exit 1
fi

V4=100.64.0.10
V6=fd7a:115c:a1e0::1234
LISTEN_PORT=23147
GUI_PORT=29091
OVERRIDE_PORT=29191

ip link set lo up
ip addr add "$V4/32" dev lo
ip -6 addr add "$V6/128" dev lo

ROOT="$(mktemp -d)"
export HOME="$ROOT/home"
export STHOMEDIR="$ROOT/profile"
export TS_DIR="$ROOT/ts"
CUSTOM_HOME="$ROOT/custom"
mkdir -p "$HOME" "$STHOMEDIR" "$ROOT/bin" "$TS_DIR" "$CUSTOM_HOME"
SYNCTHING_PID=""
cleanup() {
    if [ -n "$SYNCTHING_PID" ] && kill -0 "$SYNCTHING_PID" 2>/dev/null; then
        kill "$SYNCTHING_PID" 2>/dev/null || true
        wait "$SYNCTHING_PID" 2>/dev/null || true
    fi
    rm -rf -- "${ROOT:?}"
}
trap cleanup EXIT

if ! "$SYNCTHING_BIN" --version 2>/dev/null | head -1 | grep -Eq 'syncthing v[12]\.'; then
    echo "this smoke needs stock syncthing v1 or v2 on PATH or SYNCTHING_BIN" >&2
    exit 1
fi

STNODEFAULTFOLDER=1 "$SYNCTHING_BIN" generate --home="$STHOMEDIR" >/dev/null
STNODEFAULTFOLDER=1 "$SYNCTHING_BIN" generate --home="$CUSTOM_HOME" >/dev/null

write_config() {
    python3 - "$1/config.xml" "$GUI_PORT" "$LISTEN_PORT" "$2" <<'PY'
import sys
import xml.etree.ElementTree as ET

path, gui_port, listen_port, tls = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
tree = ET.parse(path)
root = tree.getroot()
gui = root.find("gui")
gui.find("address").text = f"127.0.0.1:{gui_port}"
if tls == "tls":
    gui.set("tls", "true")
options = root.find("options")
for listen in options.findall("listenAddress"):
    options.remove(listen)
listen = ET.SubElement(options, "listenAddress")
listen.text = f"tcp://0.0.0.0:{listen_port}"
for name in ("globalAnnounceEnabled", "localAnnounceEnabled", "relaysEnabled", "natEnabled", "crashReportingEnabled"):
    el = options.find(name)
    if el is not None:
        el.text = "false"
tree.write(path, xml_declaration=True, encoding="utf-8")
PY
}
write_config "$STHOMEDIR" plain
write_config "$CUSTOM_HOME" plain

cat > "$ROOT/bin/tailscale" <<'TS'
#!/bin/sh
printf '%s\n' "$*" >>"$TS_DIR/calls"
mode="$(cat "$TS_DIR/mode" 2>/dev/null || echo online)"
case "$*" in
"status --json")
    case "$mode" in
    signedout) printf '%s' '{"BackendState":"NeedsLogin","Self":null}' ;;
    v6only) printf '%s' '{"BackendState":"Running","TUN":true,"Self":{"TailscaleIPs":["fd7a:115c:a1e0::1234"]}}' ;;
    userspace) printf '%s' '{"BackendState":"Running","TUN":false,"Self":{"TailscaleIPs":["fd7a:115c:a1e0::1234"]}}' ;;
    *) printf '%s' '{"BackendState":"Running","TUN":true,"Self":{"TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::1234"]}}' ;;
    esac
    ;;
"debug prefs")
    shields=false
    [ "$mode" = shieldsup ] && shields=true
    printf '{"ControlURL":"https://controlplane.tailscale.com","RouteAll":false,"ShieldsUp":%s,"WantRunning":true}' "$shields"
    ;;
*)
    echo "fake tailscale does not support these arguments" >&2
    exit 1
    ;;
esac
TS
chmod +x "$ROOT/bin/tailscale"

start_engine() {
    STNODEFAULTFOLDER=1 STMONITORED=yes "$SYNCTHING_BIN" serve --home="$STHOMEDIR" --no-browser >"$ROOT/syncthing.log" 2>&1 &
    SYNCTHING_PID=$!
}
stop_engine() {
    kill "$SYNCTHING_PID" 2>/dev/null || true
    wait "$SYNCTHING_PID" 2>/dev/null || true
    SYNCTHING_PID=""
}
start_engine

wait_port() {
    python3 - "$1" <<'PY'
import socket, sys, time
port = int(sys.argv[1])
deadline = time.time() + 30
while time.time() < deadline:
    try:
        socket.create_connection(("127.0.0.1", port), timeout=1).close()
        sys.exit(0)
    except OSError:
        time.sleep(0.2)
sys.exit(1)
PY
}
wait_port "$GUI_PORT" || { echo "GUI never came up"; exit 1; }
wait_port "$LISTEN_PORT" || { echo "TCP listener never came up"; exit 1; }

device_id() {
    python3 - "$1/config.xml" "$2" <<'PY'
import json, sys, urllib.request
import xml.etree.ElementTree as ET
key = ET.parse(sys.argv[1]).getroot().find("gui").find("apikey").text
req = urllib.request.Request(f"http://127.0.0.1:{sys.argv[2]}/rest/system/status", headers={"X-API-Key": key})
print(json.load(urllib.request.urlopen(req, timeout=5))["myID"])
PY
}

CONFIG_SUM_BEFORE="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
EXPECTED_ID="$(device_id "$STHOMEDIR" "$GUI_PORT")"

BIN="$REPO_ROOT/Desktop/target/debug/roosync"
SYNCTHING_DIR="$(dirname "$(command -v "$SYNCTHING_BIN" 2>/dev/null || echo "$SYNCTHING_BIN")")"
export PATH="$ROOT/bin:$SYNCTHING_DIR:/usr/local/bin:/usr/bin:/bin"

fail=0

run_invite() {
    : >"$TS_DIR/calls"
    set +e
    out="$("$@" 2>"$ROOT/err")"
    code=$?
    set -e
}
expect_calls() {
    local got
    got="$(cat "$TS_DIR/calls")"
    if [ "$got" != "$2" ]; then echo "FAIL: $1 called tailscale with [$got], want [$2]"; fail=1; fi
}
expect_refusal() {
    if [ "$code" = "0" ]; then echo "FAIL: $1 succeeded"; fail=1; fi
    if [ -n "$out" ]; then echo "FAIL: $1 printed output"; fail=1; fi
    if ! grep -Fq "$2" "$ROOT/err"; then echo "FAIL: $1 did not refuse with: $2"; fail=1; fi
}
expect_url() {
    if [ "$code" != "0" ] || [ "$out" != "$2" ]; then
        echo "FAIL: $1 did not print the expected invite (exit $code)"
        cat "$ROOT/err"
        fail=1
    fi
}
SIGNED_IN=$'status --json\ndebug prefs'

for args in "" "bogus" "invite extra"; do
    read -ra argv <<<"$args"
    run_invite "$BIN" "${argv[@]}"
    if [ "$code" != "2" ]; then echo "FAIL: malformed invocation exited $code, want 2"; fail=1; fi
    case "$out" in roosync://*) echo "FAIL: malformed invocation printed a link"; fail=1;; esac
done

echo signedout >"$TS_DIR/mode"
run_invite "$BIN" invite
expect_refusal "signed-out run" "Tailscale is not connected"
expect_calls "signed-out run" "status --json"

echo shieldsup >"$TS_DIR/mode"
run_invite "$BIN" invite
expect_refusal "blocked incoming run" "Tailscale is blocking incoming connections on this device. Turn on Allow incoming connections before creating an invite."
expect_calls "blocked incoming run" "$SIGNED_IN"

echo online >"$TS_DIR/mode"
run_invite "$BIN" invite
expect_url "signed-in run" "roosync://pair/v1?id=${EXPECTED_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
expect_calls "signed-in run" "$SIGNED_IN"

run_invite env STGUIADDRESS="https://127.0.0.1:$GUI_PORT" "$BIN" invite
expect_url "https GUI override run" "roosync://pair/v1?id=${EXPECTED_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
expect_calls "https GUI override run" "$SIGNED_IN"

echo v6only >"$TS_DIR/mode"
run_invite "$BIN" invite
expect_url "IPv6-only run" "roosync://pair/v1?id=${EXPECTED_ID}&endpoint=%5Bfd7a%3A115c%3Aa1e0%3A%3A1234%5D%3A${LISTEN_PORT}"
expect_calls "IPv6-only run" "$SIGNED_IN"
echo online >"$TS_DIR/mode"

EXTERNAL="$ROOT/external"
mkdir -p "$EXTERNAL"
mv "$STHOMEDIR/config.xml" "$EXTERNAL/config.xml"
ln -s "$EXTERNAL/config.xml" "$STHOMEDIR/config.xml"
run_invite "$BIN" invite
expect_url "symlinked config run" "roosync://pair/v1?id=${EXPECTED_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
expect_calls "symlinked config run" "$SIGNED_IN"

BAD_PROFILE="$ROOT/badprofile"
mkdir -p "$BAD_PROFILE"
cp "$STHOMEDIR/config.xml" "$BAD_PROFILE/config.xml"
python3 - "$BAD_PROFILE/config.xml" <<'PY'
import sys
data = open(sys.argv[1]).read()
open(sys.argv[1], "w").write(data.replace("127.0.0.1:29091", "127.0.0.1:abc", 1))
PY
run_invite env STHOMEDIR="$BAD_PROFILE" "$BIN" invite
expect_refusal "invalid-port profile run" "needs a numeric TCP port"

CONFIG_SUM_AFTER="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
if [ "$CONFIG_SUM_BEFORE" != "$CONFIG_SUM_AFTER" ]; then
    echo "FAIL: syncthing config.xml changed across read-only invocations"
    fail=1
fi

stop_engine
write_config "$STHOMEDIR" tls
start_engine
wait_port "$GUI_PORT" || { echo "TLS GUI never came up"; exit 1; }
wait_port "$LISTEN_PORT" || { echo "TLS TCP listener never came up"; exit 1; }
TLS_SUM_BEFORE="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
run_invite "$BIN" invite
expect_url "TLS run" "roosync://pair/v1?id=${EXPECTED_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
TLS_SUM_AFTER="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
if [ "$TLS_SUM_BEFORE" != "$TLS_SUM_AFTER" ]; then
    echo "FAIL: syncthing config.xml changed across the TLS read-only invocation"
    fail=1
fi
stop_engine

if "$SYNCTHING_BIN" --version 2>/dev/null | head -1 | grep -q 'syncthing v1\.'; then
    env -u STHOMEDIR -u STMONITORED STNODEFAULTFOLDER=1 "$SYNCTHING_BIN" -home "$CUSTOM_HOME" -gui-address "127.0.0.1:$OVERRIDE_PORT" -no-browser >"$ROOT/custom.log" 2>&1 &
else
    env -u STHOMEDIR -u STMONITORED STNODEFAULTFOLDER=1 "$SYNCTHING_BIN" serve --home="$CUSTOM_HOME" --gui-address="127.0.0.1:$OVERRIDE_PORT" --no-browser >"$ROOT/custom.log" 2>&1 &
fi
SYNCTHING_PID=$!
wait_port "$OVERRIDE_PORT" || { echo "overridden GUI never came up"; exit 1; }
wait_port "$LISTEN_PORT" || { echo "custom TCP listener never came up"; exit 1; }
CUSTOM_SUM_BEFORE="$(sha256sum "$CUSTOM_HOME/config.xml" | awk '{print $1}')"
CUSTOM_ID="$(device_id "$CUSTOM_HOME" "$OVERRIDE_PORT")"
if [ "$CUSTOM_ID" = "$EXPECTED_ID" ]; then echo "FAIL: the custom profile shares the default device ID"; fail=1; fi
run_invite env -u STHOMEDIR -u STCONFDIR -u STDATADIR -u STGUIADDRESS "$BIN" invite
expect_url "custom home and GUI override run" "roosync://pair/v1?id=${CUSTOM_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
CUSTOM_SUM_AFTER="$(sha256sum "$CUSTOM_HOME/config.xml" | awk '{print $1}')"
if [ "$CUSTOM_SUM_BEFORE" != "$CUSTOM_SUM_AFTER" ]; then
    echo "FAIL: the custom profile config.xml changed across the read-only invocation"
    fail=1
fi
run_invite "$BIN" invite
expect_refusal "other-profile run" "Syncthing is running with a different profile"
stop_engine

STHOMEDIR="$CUSTOM_HOME" STNODEFAULTFOLDER=1 STMONITORED=yes env -u STGUIADDRESS "$SYNCTHING_BIN" serve --no-browser >"$ROOT/envonly.log" 2>&1 &
SYNCTHING_PID=$!
wait_port "$GUI_PORT" || { echo "env-only GUI never came up"; exit 1; }
wait_port "$LISTEN_PORT" || { echo "env-only TCP listener never came up"; exit 1; }
run_invite env STHOMEDIR="$CUSTOM_HOME" "$BIN" invite
expect_url "env-only engine run" "roosync://pair/v1?id=${CUSTOM_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
stop_engine

python3 - "$STHOMEDIR/config.xml" "$LISTEN_PORT" <<'PYEOF'
import sys, xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1])
root = tree.getroot()
options = root.find("options")
for el in options.findall("listenAddress"):
    options.remove(el)
listen = ET.SubElement(options, "listenAddress")
listen.text = f"tcp4://127.0.0.1:{sys.argv[2]}"
tree.write(sys.argv[1], xml_declaration=True, encoding="utf-8")
PYEOF
start_engine
wait_port "$GUI_PORT" || { echo "v4-only GUI never came up"; exit 1; }
wait_port "$LISTEN_PORT" || { echo "v4-only listener never came up"; exit 1; }
echo userspace >"$TS_DIR/mode"
run_invite "$BIN" invite
expect_url "userspace v6-outward run" "roosync://pair/v1?id=${EXPECTED_ID}&endpoint=%5Bfd7a%3A115c%3Aa1e0%3A%3A1234%5D%3A${LISTEN_PORT}"
expect_calls "userspace v6-outward run" "$SIGNED_IN"
echo v6only >"$TS_DIR/mode"
run_invite "$BIN" invite
expect_refusal "kernel v6-only run over a v4-only listener" "no healthy TCP listener"
echo online >"$TS_DIR/mode"
stop_engine

if [ "$fail" != "0" ]; then
    echo "desktop-invite smoke FAILED" >&2
    exit 1
fi
echo "desktop-invite smoke PASS"
