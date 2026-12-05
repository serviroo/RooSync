#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYNCTHING_BIN="${SYNCTHING_BIN:-syncthing}"

if [ -z "${ROOSYNC_NS_INNER:-}" ]; then
    cargo build --locked --manifest-path "$REPO_ROOT/Desktop/Cargo.toml"
    export ROOSYNC_NS_OUTER="$(readlink /proc/self/ns/net)"
    exec unshare --user --map-root-user --net env ROOSYNC_NS_INNER=1 bash "$0"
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

ip link set lo up
ip addr add "$V4/32" dev lo
ip -6 addr add "$V6/128" dev lo 2>/dev/null || true

ROOT="$(mktemp -d)"
export HOME="$ROOT/home"
export STHOMEDIR="$ROOT/profile"
mkdir -p "$HOME" "$STHOMEDIR" "$ROOT/bin"
SYNCTHING_PID=""
cleanup() {
    if [ -n "$SYNCTHING_PID" ] && kill -0 "$SYNCTHING_PID" 2>/dev/null; then
        kill "$SYNCTHING_PID" 2>/dev/null || true
        wait "$SYNCTHING_PID" 2>/dev/null || true
    fi
    rm -rf -- "${ROOT:?}"
}
trap cleanup EXIT

if ! "$SYNCTHING_BIN" --version 2>/dev/null | head -1 | grep -q 'syncthing v2\.'; then
    echo "this smoke needs stock syncthing v2 on PATH or SYNCTHING_BIN" >&2
    exit 1
fi

STNODEFAULTFOLDER=1 "$SYNCTHING_BIN" generate --home="$STHOMEDIR" >/dev/null

write_config() {
    python3 - "$STHOMEDIR/config.xml" "$GUI_PORT" "$LISTEN_PORT" "$1" <<'PY'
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
write_config plain

cat > "$ROOT/bin/tailscale" <<'TS'
#!/bin/sh
if [ "$1" = "status" ]; then
    if [ -f "$STHOMEDIR/needslogin" ]; then
        printf '%s' '{"BackendState":"NeedsLogin","Self":null}'
    else
        printf '%s' '{"BackendState":"Running","Self":{"TailscaleIPs":["100.64.0.10","fd7a:115c:a1e0::1234"]}}'
    fi
    exit 0
fi
echo "fake tailscale only supports status" >&2
exit 1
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

CONFIG_SUM_BEFORE="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
EXPECTED_ID="$(python3 - "$STHOMEDIR/config.xml" "$GUI_PORT" <<'PY'
import sys, urllib.request
import xml.etree.ElementTree as ET
tree = ET.parse(sys.argv[1])
key = tree.getroot().find("gui").find("apikey").text
req = urllib.request.Request(f"http://127.0.0.1:{sys.argv[2]}/rest/system/status", headers={"X-API-Key": key})
import json
print(json.load(urllib.request.urlopen(req, timeout=5))["myID"])
PY
)"

BIN="$REPO_ROOT/Desktop/target/debug/roosync"
SYNCTHING_DIR="$(dirname "$(command -v "$SYNCTHING_BIN" 2>/dev/null || echo "$SYNCTHING_BIN")")"
export PATH="$ROOT/bin:$SYNCTHING_DIR:/usr/local/bin:/usr/bin:/bin"

fail=0

for args in "" "bogus" "invite extra"; do
    read -ra argv <<<"$args"
    set +e
    out="$("$BIN" "${argv[@]}" 2>/dev/null)"
    code=$?
    set -e
    if [ "$code" != "2" ]; then echo "FAIL: malformed invocation exited $code, want 2"; fail=1; fi
    case "$out" in roosync://*) echo "FAIL: malformed invocation printed a link"; fail=1;; esac
done

touch "$STHOMEDIR/needslogin"
set +e
out="$("$BIN" invite 2>/dev/null)"
code=$?
set -e
if [ "$code" = "0" ]; then echo "FAIL: NeedsLogin run succeeded"; fail=1; fi
case "$out" in roosync://*) echo "FAIL: NeedsLogin run printed a link"; fail=1;; esac
rm -f "$STHOMEDIR/needslogin"

out="$("$BIN" invite)"
lines="$(printf '%s\n' "$out" | grep -c '^roosync://' || true)"
if [ "$lines" != "1" ]; then echo "FAIL: expected exactly one roosync:// line, got $lines"; fail=1; fi
EXPECTED_URL="roosync://pair/v1?id=${EXPECTED_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
if [ "$out" != "$EXPECTED_URL" ]; then
    echo "FAIL: invite URL does not match the fixture device ID, tailnet address and port"
    fail=1
fi

BAD_PROFILE="$ROOT/badprofile"
mkdir -p "$BAD_PROFILE"
cp "$STHOMEDIR/config.xml" "$BAD_PROFILE/config.xml"
python3 - "$BAD_PROFILE/config.xml" <<'PY'
import sys
data = open(sys.argv[1]).read()
open(sys.argv[1], "w").write(data.replace("127.0.0.1:29091", "127.0.0.1:abc", 1))
PY
set +e
out="$(STHOMEDIR="$BAD_PROFILE" "$BIN" invite 2>"$ROOT/badport.err")"
code=$?
set -e
if [ "$code" = "0" ]; then echo "FAIL: invalid-port profile run succeeded"; fail=1; fi
if [ -n "$out" ]; then echo "FAIL: invalid-port profile printed output"; fail=1; fi
if ! grep -Fq 'needs a numeric TCP port' "$ROOT/badport.err"; then echo "FAIL: invalid-port failure was not the port validation"; fail=1; fi

CONFIG_SUM_AFTER="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
if [ "$CONFIG_SUM_BEFORE" != "$CONFIG_SUM_AFTER" ]; then
    echo "FAIL: syncthing config.xml changed across read-only invocations"
    fail=1
fi

stop_engine
write_config tls
start_engine
wait_port "$GUI_PORT" || { echo "TLS GUI never came up"; exit 1; }
wait_port "$LISTEN_PORT" || { echo "TLS TCP listener never came up"; exit 1; }
TLS_SUM_BEFORE="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
out="$("$BIN" invite)"
EXPECTED_URL="roosync://pair/v1?id=${EXPECTED_ID}&endpoint=${V4}%3A${LISTEN_PORT}"
if [ "$out" != "$EXPECTED_URL" ]; then
    echo "FAIL: TLS invite URL does not match the fixture device ID, tailnet address and port"
    fail=1
fi
TLS_SUM_AFTER="$(sha256sum "$STHOMEDIR/config.xml" | awk '{print $1}')"
if [ "$TLS_SUM_BEFORE" != "$TLS_SUM_AFTER" ]; then
    echo "FAIL: syncthing config.xml changed across the TLS read-only invocation"
    fail=1
fi

if [ "$fail" != "0" ]; then
    echo "desktop-invite smoke FAILED" >&2
    exit 1
fi
echo "desktop-invite smoke PASS"
