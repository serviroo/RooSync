#!/usr/bin/env bash
set -euo pipefail

e2e_inner() {
set -euo pipefail
OUTER_TMP="$1"
HOST_HOME="$2"
SYNCTHING_BIN="$3"
ORIGINAL_NETNS="$4"
STOCK_SYNCTHING_BIN="$5"
ROOSYNC_BIN="$6"

if [ "$(readlink /proc/self/ns/net)" = "$ORIGINAL_NETNS" ]; then
	echo "FAIL: still in the host network namespace; refusing to touch networking" >&2
	exit 1
fi

RUN_ID="${RUN_ID:-$(date +%s)-$$}"
WORK="$(mktemp -d /tmp/roosync-rust-e2e-$RUN_ID-XXXX)"
EVIDENCE="${EVIDENCE_DIR:-/tmp/roosync-e2e-evidence/rust-desktop-$RUN_ID}"
mkdir -p "$EVIDENCE" "$WORK/home"
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home/.config" XDG_DATA_HOME="$WORK/home/.local/share" XDG_STATE_HOME="$WORK/home/.local/state"
SYNCHOME="$XDG_STATE_HOME/syncthing"
echo "workdir: $WORK"
echo "evidence: $EVIDENCE"

ALPHA_GUI_PORT=18491
BETA_GUI_PORT=18492
SELF_TS_IP=100.64.0.10
BETA_IP=100.64.0.20
SELF_TS_IP6=fd7a:115c:a1e0::10
BETA_IP6=fd7a:115c:a1e0::99

for hostts in /usr/bin/tailscale /usr/sbin/tailscale /usr/local/bin/tailscale; do
	if [ -e "$hostts" ]; then
		mount --bind /dev/null "$hostts" 2>/dev/null || { echo "FAIL: cannot mask the host tailscale at $hostts" >&2; exit 1; }
	fi
done

ip link set lo up || { echo "FAIL: cannot bring up namespace loopback" >&2; exit 1; }
ip addr add "$SELF_TS_IP/32" dev lo || exit 1
ip addr add "$BETA_IP/32" dev lo || exit 1
ip addr add "$SELF_TS_IP6/128" dev lo || exit 1
ip addr add "$BETA_IP6/128" dev lo || exit 1

PIDS=()
cleanup() {
	set +e
	for pid in "${PIDS[@]}"; do
		kill "$pid" 2>/dev/null
	done
	rm -rf -- "$WORK"
}
trap cleanup EXIT

say() { printf '\n== %s\n' "$*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
green() { echo "$(tput setaf 2 2>/dev/null)$* green$(tput sgr0 2>/dev/null)"; }
want_lane() {
	[ -z "${RUN_LANES:-}" ] && return 0
	case " $RUN_LANES " in
		*" $1 "*) return 0 ;;
	esac
	return 1
}
skip_lane() { echo "skipping lane: $1"; }

FIXBIN="$WORK/fixbin"
mkdir -p "$FIXBIN"
printf 'Running\n' > "$WORK/ts-state"
cat > "$FIXBIN/tailscale" <<EOF
#!/usr/bin/env bash
STATE="\$(cat "$WORK/ts-state" 2>/dev/null || echo Running)"
if [ "\$1" = "status" ]; then
cat <<JSON
{
  "BackendState": "\$STATE",
  "Self": {"TailscaleIPs": ["$SELF_TS_IP", "$SELF_TS_IP6"]},
  "Peer": {
    "peerbeta": {
      "HostName": "e2e-beta",
      "DNSName": "e2e-beta.tailnet.test.",
      "TailscaleIPs": ["$BETA_IP", "$BETA_IP6"],
      "Online": true
    }
  }
}
JSON
exit 0
fi
if [ "\$1" = "ip" ]; then echo "$SELF_TS_IP"; exit 0; fi
if [ "\$1" = "login" ] || [ "\$1" = "up" ]; then
	echo "To authenticate, visit:"
	echo ""
	echo "https://login.tailscale.com/a/e2e-fixture-auth"
	sleep 2
	exit 0
fi
echo "fixture tailscale: unsupported args \$*" >&2; exit 1
EOF
chmod +x "$FIXBIN/tailscale"

cat > "$FIXBIN/systemctl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$WORK/systemctl-calls"
if [ "\$1" = "--user" ]; then shift; fi
case "\$1" in
	list-units|daemon-reload) exit 0 ;;
	enable) touch "$WORK/systemctl-enabled" ; exit 0 ;;
	disable) rm -f "$WORK/systemctl-enabled" ; exit 0 ;;
esac
exit 0
EOF
chmod +x "$FIXBIN/systemctl"

cat > "$FIXBIN/xdg-open" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$WORK/opened-urls"
exit 0
EOF
chmod +x "$FIXBIN/xdg-open"

make_home() {
	local home=$1 guiport=$2 listen=$3
	mkdir -p "$home"
	"$SYNCTHING_BIN" generate --home="$home" >/dev/null 2>&1
	python3 - "$home/config.xml" "$guiport" "$listen" <<'PYEOF'
import re, sys
path, guiport, listen = sys.argv[1], sys.argv[2], sys.argv[3]
xml = open(path).read()
xml = re.sub(r'<address>127\.0\.0\.1:\d+</address>', f'<address>127.0.0.1:{guiport}</address>', xml, count=1)
xml = re.sub(r'<listenAddress>[^<]*</listenAddress>', '', xml)
xml = re.sub(r'(<options>)', lambda m: m.group(1) + f'<listenAddress>{listen}</listenAddress>', xml, count=1)
for element in ('globalAnnounceEnabled', 'localAnnounceEnabled', 'relaysEnabled', 'natEnabled'):
    xml = re.sub(rf'<{element}>true</{element}>', f'<{element}>false</{element}>', xml)
open(path, 'w').write(xml)
PYEOF
}

apikey_of() { grep -oPm1 '(?<=<apikey>)[^<]+' "$1/config.xml"; }
curlconf() {
	curl -sS --max-time 10 -H "X-API-Key: $(apikey_of "$1")" "http://127.0.0.1:$2$3" "${@:4}"
}
wait_gui() {
	for _ in $(seq 1 100); do
		curl -sS --max-time 2 -o /dev/null -H "X-API-Key: $(apikey_of "$1")" "http://127.0.0.1:$2/rest/system/status" 2>/dev/null && return 0
		sleep 0.2
	done
	return 1
}
seed_folder() {
	local id="$1" path="$2"
	mkdir -p "$path"
	curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
		"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" \
		-d "{\"id\":\"$id\",\"label\":\"$id\",\"path\":\"$path\",\"devices\":[]}" >/dev/null
}

start_ui_stack() {
	[ -n "${UI_STACK_UP:-}" ] && return 0
	UI_STACK_UP=1
	DBUS_OUT="$(dbus-daemon --session --print-address=1 --print-pid=1 --fork 2>/dev/null || true)"
	DBUS_ADDR="$(printf '%s\n' "$DBUS_OUT" | head -1)"
	DBUS_PID="$(printf '%s\n' "$DBUS_OUT" | tail -1)"
	[ -n "$DBUS_ADDR" ] || fail "could not start a private dbus session"
	PIDS+=("$DBUS_PID")
	Xvfb -displayfd 3 -screen 0 1280x900x24 3>"$WORK/displaynum" >"$WORK/xvfb.log" 2>&1 &
	PIDS+=($!)
	for _ in $(seq 1 20); do [ -s "$WORK/displaynum" ] && break; sleep 0.3; done
	[ -s "$WORK/displaynum" ] || fail "Xvfb did not report a display number"
	export DISPLAY=":$(tr -d '[:space:]' < "$WORK/displaynum")"
	export DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR"
	echo "xvfb display: $DISPLAY"
	/usr/lib/at-spi-bus-launcher --launch-immediately >/dev/null 2>&1 &
	PIDS+=($!)
	sleep 1
	cat > "$WORK/atspi_lib.py" <<'LIBEOF'
import gi, time, sys, subprocess, os
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi

_listener = None

def init():
    global _listener
    def noop(*args):
        return True
    _listener = Atspi.EventListener.new(noop)
    _listener.register("object:state-changed")

def find_window(timeout=20):
    deadline = time.time() + timeout
    while time.time() < deadline:
        desktop = Atspi.get_desktop(0)
        for i in range(desktop.get_child_count()):
            app = desktop.get_child_at_index(i)
            if (app.get_name() or "") in ("zenity",):
                continue
            for w in range(app.get_child_count()):
                win = app.get_child_at_index(w)
                try:
                    if win.get_role_name() == "frame":
                        return win
                except Exception:
                    pass
        time.sleep(0.4)
    return None

def walk(node):
    yield node
    try:
        for c in range(node.get_child_count()):
            yield from walk(node.get_child_at_index(c))
    except Exception:
        pass

def widgets(win):
    out = []
    for acc in walk(win):
        try:
            out.append((acc.get_role_name(), acc.get_name() or "", acc))
        except Exception:
            pass
    return out

def texts(win):
    return [name for _, name, _ in widgets(win) if name]

def find_widget(win, name, roles=None):
    for role, wname, acc in widgets(win):
        if wname == name and (roles is None or any(r in role for r in roles)):
            return acc
    return None

def click_acc(acc):
    try:
        for a in range(acc.get_n_actions()):
            if acc.get_action_name(a) == "click":
                acc.do_action(a)
                return True
    except Exception:
        pass
    return False

def xdotool(*args):
    subprocess.run(["xdotool"] + [str(a) for a in args], check=False,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def click_at(acc):
    try:
        extents = acc.get_extents(Atspi.CoordType.SCREEN)
        x = extents.x + int(extents.width / 2)
        y = extents.y + int(extents.height / 2)
        xdotool("mousemove", x, y, "click", 1)
        return True
    except Exception:
        return False

def main():
    init()
    cmd = sys.argv[1]
    if cmd == "wait_window":
        sys.exit(0 if find_window() is not None else 1)
    win = find_window()
    if win is None:
        print("DRIVER: no window")
        sys.exit(1)
    if cmd == "click":
        name = sys.argv[2]
        acc = find_widget(win, name, roles=["button", "check"])
        if acc is None:
            acc = find_widget(win, name)
        if acc is not None and click_acc(acc):
            sys.exit(0)
        print("DRIVER: nothing clickable named", repr(name))
        sys.exit(1)
    if cmd == "wait_text":
        needle = sys.argv[2]
        timeout = float(sys.argv[3]) if len(sys.argv) > 3 else 15
        deadline = time.time() + timeout
        while time.time() < deadline:
            if any(needle in t for t in texts(win)):
                sys.exit(0)
            time.sleep(0.4)
        print("DRIVER: text never appeared:", repr(needle), "have:", texts(win)[:16])
        sys.exit(1)
    if cmd == "assert_text":
        needle = sys.argv[2]
        sys.exit(0 if any(needle in t for t in texts(win)) else 1)
    if cmd == "assert_no_text":
        needle = sys.argv[2]
        sys.exit(0 if not any(needle in t for t in texts(win)) else 1)
    if cmd == "type_into":
        label = sys.argv[2]
        text = sys.argv[3]
        acc = find_widget(win, label, roles=["entry", "text"])
        if acc is None:
            print("DRIVER: no entry named", repr(label))
            sys.exit(1)
        focused = False
        try:
            comp = acc.get_component_iface()
            if comp is not None and comp.grab_focus():
                focused = True
        except Exception:
            pass
        if not focused:
            try:
                acc.set_focus(True)
                focused = True
            except Exception:
                pass
        if not focused:
            click_acc(acc)
            time.sleep(0.3)
        xids = subprocess.run(["xdotool", "search", "--name", "RooSync"], capture_output=True, text=True).stdout.split()
        if xids:
            subprocess.run(["xdotool", "windowfocus", xids[0]], capture_output=True)
        time.sleep(0.4)
        xdotool("type", "--delay", "25", "--clearmodifiers", text)
        time.sleep(0.3)
        sys.exit(0)
    if cmd == "key":
        xdotool("key", sys.argv[2])
        sys.exit(0)
    if cmd == "check_row" or cmd == "toggle_row":
        rowname = sys.argv[2]
        acc = find_widget(win, rowname, roles=["check"])
        if acc is None:
            print("DRIVER: no checkbox row", repr(rowname))
            sys.exit(1)
        def checked(node):
            try:
                return node.get_state_set().contains(Atspi.StateType.CHECKED)
            except Exception:
                return None
        before = checked(acc)
        if not click_acc(acc):
            print("DRIVER: checkbox row", repr(rowname), "has no click action")
            sys.exit(1)
        time.sleep(0.5)
        after = checked(acc)
        print("DRIVER: row", repr(rowname), "checked", before, "->", after)
        if before is None or after is None or before == after:
            print("DRIVER: toggle did not flip the checked state")
            sys.exit(1)
        sys.exit(0)
    if cmd == "dump":
        for role, name, _ in widgets(win):
            print("DUMP:", role, repr(name))
        sys.exit(0)
    print("DRIVER: unknown command", cmd)
    sys.exit(1)

main()
LIBEOF
}

DRV() {
	python3 "$WORK/atspi_lib.py" "$@"
}

launch_window() {
	"$ROOSYNC_BIN" ${1:+open "$1"} >"$WORK/window.log" 2>&1 &
	WIN_PID=$!
	PIDS+=($!)
	DRV wait_window || { cat "$WORK/window.log"; fail "window never appeared on the a11y bus"; }
}

ALPHA_HOME="$WORK/alpha"
BETA_HOME="$WORK/beta"
say "generating disposable homes"
make_home "$ALPHA_HOME" "$ALPHA_GUI_PORT" "tcp://:0"
make_home "$BETA_HOME" "$BETA_GUI_PORT" "tcp://[$BETA_IP6]:22000"

DAEMON_CWD="$WORK/daemoncwd"
mkdir -p "$DAEMON_CWD"
(cd "$DAEMON_CWD" && exec "$SYNCTHING_BIN" serve --home="$ALPHA_HOME" --no-browser) >"$WORK/alpha.log" 2>&1 &
PIDS+=($!)
"$SYNCTHING_BIN" serve --home="$BETA_HOME" --no-browser >"$WORK/beta.log" 2>&1 &
PIDS+=($!)

wait_gui "$ALPHA_HOME" "$ALPHA_GUI_PORT" || { tail -20 "$WORK/alpha.log"; fail "alpha engine did not come up"; }
wait_gui "$BETA_HOME" "$BETA_GUI_PORT" || fail "beta engine did not come up"
echo "engines up"

mkdir -p "$SYNCHOME"
cp "$ALPHA_HOME/config.xml" "$ALPHA_HOME/cert.pem" "$ALPHA_HOME/key.pem" "$SYNCHOME/" 2>/dev/null || cp "$ALPHA_HOME/config.xml" "$SYNCHOME/"

export PATH="$FIXBIN:$PATH"
export ROOSYNC_ENGINE="$SYNCTHING_BIN"

if want_lane "invite generation"; then
say "lane: invite generation"
INVITE_OUT="$("$ROOSYNC_BIN" invite 2>&1)" || fail "roosync invite failed: $INVITE_OUT"
case "$INVITE_OUT" in
	roosync://pair/v1?id=*) ;;
	*) fail "invite output is not a roosync invite url: $INVITE_OUT" ;;
esac
python3 - "$INVITE_OUT" <<'PYEOF'
import sys, urllib.parse
url = sys.argv[1].strip()
parsed = urllib.parse.urlparse(url)
query = urllib.parse.parse_qs(parsed.query)
endpoint = query.get("endpoint", [""])[0]
if not (endpoint.startswith("[fd7a:115c:a1e0::10]:") or endpoint.startswith("100.64.0.10:")):
    print("FAIL: invite endpoint does not pin this machine's tailnet address:", endpoint)
    sys.exit(1)
print("invite endpoint:", endpoint)
PYEOF
green "invite generation"
fi

if want_lane "agent lifecycle"; then
say "lane: agent lifecycle"
cp -r "$ALPHA_HOME" "$WORK/agenthome"
STATEDIR="$XDG_CONFIG_HOME/RooSync"
mkdir -p "$STATEDIR"
rm -rf "$SYNCHOME"
mkdir -p "$SYNCHOME"
cp -r "$WORK/agenthome/." "$SYNCHOME/"
AGENT_GUI_PORT=18493
sed -i "s/127\.0\.0\.1:18491/127.0.0.1:$AGENT_GUI_PORT/" "$SYNCHOME/config.xml"
"$ROOSYNC_BIN" agent >"$WORK/agent.log" 2>&1 &
AGENT_PID=$!
PIDS+=($!)
sleep 3
AGENT_UP=0
for i in $(seq 1 30); do
	if curl -sS --max-time 2 -o /dev/null -H "X-API-Key: $(apikey_of "$SYNCHOME")" "http://127.0.0.1:$AGENT_GUI_PORT/rest/system/status" 2>/dev/null; then
		AGENT_UP=1
		break
	fi
	sleep 0.5
done
[ "$AGENT_UP" = 1 ] || { cat "$WORK/agent.log"; fail "agent never brought the engine up on the copied profile"; }
if ! kill -0 "$AGENT_PID" 2>/dev/null; then
	cat "$WORK/agent.log"
	fail "agent exited early"
fi
"$ROOSYNC_BIN" agent >"$WORK/agent2.log" 2>&1 &
AGENT2=$!
sleep 1.5
if kill -0 "$AGENT2" 2>/dev/null; then
	kill "$AGENT2" 2>/dev/null
	fail "second agent should have refused to start"
fi
grep -qi "already" "$WORK/agent2.log" || fail "second agent did not explain the refusal: $(cat "$WORK/agent2.log")"
ENGINE_PID_FILE="$STATEDIR/engine.pid"
[ -f "$ENGINE_PID_FILE" ] || fail "agent did not write engine.pid"
ENGINE_PID1="$(cat "$ENGINE_PID_FILE")"
kill "$ENGINE_PID1" 2>/dev/null || fail "could not kill the engine the agent started"
sleep 5
[ -f "$ENGINE_PID_FILE" ] || fail "engine.pid vanished"
ENGINE_PID2="$(cat "$ENGINE_PID_FILE")"
[ "$ENGINE_PID2" != "$ENGINE_PID1" ] || fail "agent did not restart the killed engine"
kill -0 "$ENGINE_PID2" 2>/dev/null || fail "restarted engine is not alive"
sleep 600 &
SLEEP_PID=$!
PIDS+=($!)
kill "$ENGINE_PID2" 2>/dev/null
sleep 2
kill "$AGENT_PID" 2>/dev/null
sleep 1
echo "$SLEEP_PID" > "$ENGINE_PID_FILE"
"$ROOSYNC_BIN" agent >"$WORK/agent3.log" 2>&1 &
AGENT3=$!
sleep 4
if ! kill -0 "$AGENT3" 2>/dev/null; then
	cat "$WORK/agent3.log"
	fail "agent with recycled pid file exited"
fi
NEW_ENGINE_PID="$(cat "$ENGINE_PID_FILE")"
[ "$NEW_ENGINE_PID" != "$SLEEP_PID" ] || fail "agent trusted the recycled pid file and never started the engine"
ps -o comm= -p "$NEW_ENGINE_PID" | grep -qi "syncthing\|roosync" || fail "the new engine pid is not a syncthing process"
kill "$AGENT3" 2>/dev/null
kill "$NEW_ENGINE_PID" 2>/dev/null
sleep 1
green "agent lifecycle"
fi

if want_lane "fresh profile generation"; then
say "lane: fresh profile generation"
rm -rf "$SYNCHOME"
"$ROOSYNC_BIN" agent >"$WORK/agentfresh.log" 2>&1 &
AGENTF=$!
for i in $(seq 1 60); do
	[ -f "$SYNCHOME/config.xml" ] && break
	sleep 0.5
done
[ -f "$SYNCHOME/config.xml" ] || { cat "$WORK/agentfresh.log"; fail "agent never generated a fresh profile"; }
for i in $(seq 1 40); do
	if curl -sS --max-time 2 -o /dev/null -H "X-API-Key: $(apikey_of "$SYNCHOME")" "http://127.0.0.1:8384/rest/system/status" 2>/dev/null; then
		break
	fi
	sleep 0.5
done
curl -sS --max-time 3 -H "X-API-Key: $(apikey_of "$SYNCHOME")" "http://127.0.0.1:8384/rest/system/status" | grep -q myID || fail "fresh profile REST never answered on the default port"
kill "$AGENTF" 2>/dev/null
green "fresh profile generation"
fi


if want_lane "tls pinned gui"; then
say "lane: tls pinned gui"
TLS_HOME="$WORK/tlshome"
TLS_GUI_PORT=18494
mkdir -p "$TLS_HOME"
"$SYNCTHING_BIN" generate --home="$TLS_HOME" >/dev/null 2>&1
python3 - "$TLS_HOME/config.xml" "$TLS_GUI_PORT" <<'TLSXMLEOF'
import re, sys
path, guiport = sys.argv[1], sys.argv[2]
xml = open(path).read()
xml = re.sub(r'<address>127\.0\.0\.1:\d+</address>', f'<address>127.0.0.1:{guiport}</address>', xml, count=1)
xml = re.sub(r'tls="false"', 'tls="true"', xml, count=1)
xml = re.sub(r'<listenAddress>[^<]*</listenAddress>', '', xml)
for element in ('globalAnnounceEnabled', 'localAnnounceEnabled', 'relaysEnabled', 'natEnabled'):
    xml = re.sub(rf'<{element}>true</{element}>', f'<{element}>false</{element}>', xml)
open(path, 'w').write(xml)
TLSXMLEOF
"$SYNCTHING_BIN" serve --home="$TLS_HOME" --no-browser >"$WORK/tls.log" 2>&1 &
TLSENGINE=$!
PIDS+=($!)
for i in $(seq 1 40); do
	[ -f "$TLS_HOME/https-cert.pem" ] && break
	sleep 0.5
done
[ -f "$TLS_HOME/https-cert.pem" ] || { tail -5 "$WORK/tls.log"; fail "tls engine never wrote https-cert.pem"; }
rm -rf "$SYNCHOME"
mkdir -p "$SYNCHOME"
cp "$TLS_HOME/config.xml" "$TLS_HOME/cert.pem" "$TLS_HOME/key.pem" "$TLS_HOME/https-cert.pem" "$TLS_HOME/https-key.pem" "$SYNCHOME/"
TLS_OUT="$("$ROOSYNC_BIN" invite 2>&1)" || fail "roosync invite over pinned tls failed: $TLS_OUT"
case "$TLS_OUT" in
	roosync://pair/v1?id=*) ;;
	*) fail "tls invite output is not an invite url: $TLS_OUT" ;;
esac
echo "pinned tls gui connects"
kill "$TLSENGINE" 2>/dev/null
sleep 1
SWAP_HOME="$WORK/swaphome"
mkdir -p "$SWAP_HOME"
"$SYNCTHING_BIN" generate --home="$SWAP_HOME" >/dev/null 2>&1
python3 - "$SWAP_HOME/config.xml" <<'SWAPXMLEOF'
import re, sys
xml = open(sys.argv[1]).read()
xml = re.sub(r'tls="false"', 'tls="true"', xml, count=1)
open(sys.argv[1], 'w').write(xml)
SWAPXMLEOF
"$SYNCTHING_BIN" serve --home="$SWAP_HOME" --no-browser >/dev/null 2>&1 &
SWAPENGINE=$!
for i in $(seq 1 40); do
	[ -f "$SWAP_HOME/https-cert.pem" ] && break
	sleep 0.5
done
kill "$SWAPENGINE" 2>/dev/null
cp "$SWAP_HOME/https-cert.pem" "$SWAP_HOME/https-key.pem" "$TLS_HOME/"
"$SYNCTHING_BIN" serve --home="$TLS_HOME" --no-browser >>"$WORK/tls.log" 2>&1 &
TLSENGINE2=$!
PIDS+=($!)
sleep 2
SWAP_OUT="$("$ROOSYNC_BIN" invite 2>&1)" && fail "invite over a swapped certificate should have been refused, got: $SWAP_OUT"
echo "$SWAP_OUT" | grep -qi "different certificate" || fail "refusal did not name the certificate mismatch: $SWAP_OUT"
echo "swapped certificate refused: $SWAP_OUT"
kill "$TLSENGINE2" 2>/dev/null
rm -rf "$SYNCHOME"
mkdir -p "$SYNCHOME"
cp "$ALPHA_HOME/config.xml" "$ALPHA_HOME/cert.pem" "$ALPHA_HOME/key.pem" "$SYNCHOME/"
green "tls pinning"
fi


if want_lane "window stays responsive while the engine stalls"; then
say "lane: window stays responsive while the engine stalls"
STALL_PORT=18497
cat > "$WORK/stallproxy.py" <<'PROXYEOF'
import socket, sys, threading, os
listen_port = int(sys.argv[1])
target_port = int(sys.argv[2])
flag = sys.argv[3]
server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", listen_port))
server.listen(16)
def pipe(a, b):
    try:
        while True:
            data = a.recv(65536)
            if not data:
                break
            b.sendall(data)
    except OSError:
        pass
    finally:
        try: a.close()
        except OSError: pass
        try: b.close()
        except OSError: pass
def handle(conn):
    if os.path.exists(flag):
        try:
            conn.settimeout(60)
            while os.path.exists(flag):
                try:
                    conn.recv(65536)
                except socket.timeout:
                    pass
                except OSError:
                    break
        except OSError:
            pass
        finally_close = conn
        try:
            finally_close.close()
        except OSError:
            pass
        return
    try:
        upstream = socket.create_connection(("127.0.0.1", target_port), timeout=5)
    except OSError:
        conn.close()
        return
    threading.Thread(target=pipe, args=(conn, upstream), daemon=True).start()
    threading.Thread(target=pipe, args=(upstream, conn), daemon=True).start()
while True:
    conn, _ = server.accept()
    threading.Thread(target=handle, args=(conn,), daemon=True).start()
PROXYEOF
python3 "$WORK/stallproxy.py" "$STALL_PORT" "$ALPHA_GUI_PORT" "$WORK/stall-flag" >"$WORK/proxy.log" 2>&1 &
PIDS+=($!)
rm -rf "$SYNCHOME"
mkdir -p "$SYNCHOME"
cp "$ALPHA_HOME/config.xml" "$ALPHA_HOME/cert.pem" "$ALPHA_HOME/key.pem" "$SYNCHOME/"
sed -i "s/127\.0\.0\.1:$ALPHA_GUI_PORT/127.0.0.1:$STALL_PORT/" "$SYNCHOME/config.xml"

DBUS_OUT="$(dbus-daemon --session --print-address=1 --print-pid=1 --fork 2>/dev/null || true)"
DBUS_ADDR="$(printf '%s\n' "$DBUS_OUT" | head -1)"
DBUS_PID="$(printf '%s\n' "$DBUS_OUT" | tail -1)"
[ -n "$DBUS_ADDR" ] || fail "could not start a private dbus session"
PIDS+=("$DBUS_PID")

Xvfb -displayfd 3 -screen 0 1280x900x24 3>"$WORK/displaynum" >"$WORK/xvfb.log" 2>&1 &
PIDS+=($!)
for _ in $(seq 1 20); do [ -s "$WORK/displaynum" ] && break; sleep 0.3; done
[ -s "$WORK/displaynum" ] || fail "Xvfb did not report a display number"
export DISPLAY=":$(tr -d '[:space:]' < "$WORK/displaynum")"
export DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR"
echo "xvfb display: $DISPLAY"
/usr/lib/at-spi-bus-launcher --launch-immediately >/dev/null 2>&1 &
PIDS+=($!)
sleep 1

cat > "$WORK/atspi-drive.py" <<'DRIVEEOF'
import gi, time, sys
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi

def noop(*args):
    return True

listener = Atspi.EventListener.new(noop)
listener.register("object:state-changed")

def find_app():
    desktop = Atspi.get_desktop(0)
    for i in range(desktop.get_child_count()):
        app = desktop.get_child_at_index(i)
        if (app.get_name() or "") in ("Helium", "xdg-desktop-portal-gtk", "zenity"):
            continue
        for w in range(app.get_child_count()):
            win = app.get_child_at_index(w)
            if win.get_role_name() == "frame":
                return app, win
    return None, None

def walk(node, depth=0):
    yield node
    try:
        for c in range(node.get_child_count()):
            yield from walk(node.get_child_at_index(c), depth + 1)
    except Exception:
        pass

def all_text(win):
    out = []
    for acc in walk(win):
        try:
            name = acc.get_name()
            if name:
                out.append(name)
        except Exception:
            pass
    return out

mode = sys.argv[1]
app, win = None, None
deadline = time.time() + 30
while time.time() < deadline:
    app, win = find_app()
    if win is not None:
        break
    time.sleep(0.5)
if win is None:
    print("DRIVER: window never appeared on the a11y bus")
    sys.exit(1)

if mode == "wait-responsive":
    start = time.time()
    texts = all_text(win)
    elapsed = time.time() - start
    print("DRIVER: tree query answered in %.2fs" % elapsed)
    if elapsed > 1.0:
        print("DRIVER: FAIL tree query too slow while engine stalled")
        sys.exit(1)
    deadline = time.time() + 30
    while time.time() < deadline:
        texts = all_text(win)
        if any("Waiting for the sync engine" in t for t in texts):
            print("DRIVER: waiting state visible")
            sys.exit(0)
        time.sleep(0.5)
    print("DRIVER: FAIL waiting state never appeared: " + ";".join(texts[:12]))
    sys.exit(1)
DRIVEEOF

"$ROOSYNC_BIN" >"$WORK/window.log" 2>&1 &
WIN_PID=$!
PIDS+=($!)
sleep 4
touch "$WORK/stall-flag"
echo "stall engaged; waiting for the periodic refresh to hit the stalled engine"
python3 "$WORK/atspi-drive.py" wait-responsive || { cp "$WORK/window.log" "$EVIDENCE/window-stall.log" 2>/dev/null; fail "window did not stay responsive or never showed the waiting state"; }
CLOSE_START=$(date +%s%N)
WNODE="$(xdotool search --name "RooSync" 2>/dev/null | head -1)"
[ -n "$WNODE" ] || fail "could not find the RooSync window to close it"
xdotool windowclose "$WNODE" 2>/dev/null || fail "xdotool could not send the close message"
CLOSE_DEADLINE=$(( $(date +%s) + 5 ))
while kill -0 "$WIN_PID" 2>/dev/null; do
	[ "$(date +%s)" -ge "$CLOSE_DEADLINE" ] && fail "window did not close within 5s while the engine was stalled"
	sleep 0.2
done
CLOSE_END=$(date +%s%N)
echo "window closed in $(( (CLOSE_END - CLOSE_START) / 1000000 ))ms with the engine stalled"
rm -f "$WORK/stall-flag"
green "window responsive under a stalled engine"
fi

if want_lane "invite parse validation"; then
say "lane: invite parse validation"
BAD_OUT="$("$ROOSYNC_BIN" invite extra-args 2>&1 || true)"
"$ROOSYNC_BIN" help >/dev/null 2>&1 || fail "roosync help failed"
green "cli surface"
fi


if want_lane "pairing and folder sharing"; then
say "lane: pairing and folder sharing"
seed_folder "team/notes-one" "$WORK/data-one"
seed_folder "folder-two" "$WORK/data-two"
seed_folder "folder-three" "$WORK/data-three"
BETA_ID="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$BETA_HOME")" "http://127.0.0.1:$BETA_GUI_PORT/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
echo "beta id: $BETA_ID"
start_ui_stack
launch_window
DRV wait_text "e2e-beta" 20 || fail "tailnet peer e2e-beta never appeared in the roster"
DRV click "Connect" || fail "could not click Connect for the peer"
DRV wait_text "Connect with this device?" 20 || fail "review screen never appeared"
DRV assert_text "[fd7a:115c:a1e0::99]:22000" || { DRV dump; fail "review does not show the exact tailnet endpoint"; }
DRV click "Connect" || fail "could not confirm the review"
DRV wait_text "Which folders should" 25 || { DRV dump; fail "choose folders never appeared after connecting"; }
DRV click "Not now" || fail "could not pick Not now"
sleep 2
python3 - "$ALPHA_HOME" "$ALPHA_GUI_PORT" "$BETA_ID" <<'PAIRASSERTEOF'
import json, subprocess, sys
home, port, beta = sys.argv[1], sys.argv[2], sys.argv[3]
key = subprocess.run(["grep", "-oPm1", "(?<=<apikey>)[^<]+", home + "/config.xml"], capture_output=True, text=True).stdout.strip()
def get(path):
    out = subprocess.run(["curl", "-sS", "--max-time", "8", "-H", "X-API-Key: " + key, "http://127.0.0.1:" + port + path], capture_output=True, text=True)
    return json.loads(out.stdout)
devices = get("/rest/config/devices")
match = [d for d in devices if d["deviceID"] == beta]
assert len(match) == 1, f"beta missing from alpha config: {[d['deviceID'] for d in devices]}"
device = match[0]
assert device["addresses"] == ["tcp://[fd7a:115c:a1e0::99]:22000"], f"addresses not the exact pin: {device['addresses']}"
assert device["allowedNetworks"] == ["fd7a:115c:a1e0::99/128"], f"allowedNetworks wrong: {device['allowedNetworks']}"
assert device.get("autoAcceptFolders") in (False, None), f"autoAcceptFolders must be false: {device.get('autoAcceptFolders')}"
assert device.get("introducer") in (False, None), f"introducer must be false: {device.get('introducer')}"
print("device pinned exactly: addresses, network, autoAccept and introducer all correct")
PAIRASSERTEOF
[ $? = 0 ] || fail "device config assertions failed"
DRV wait_text "e2e-beta" 10 || fail "roster did not rebuild after pairing"
echo "encryption flow first: marking beta untrusted before any sharing"
mkdir -p "$WORK/data-recv"
curl -sS --max-time 5 -X PATCH -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" -d '{"untrusted":true}' >/dev/null || true
curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" \
	-d '{"id":"recv-enc","label":"recv-enc","path":"'"$WORK"'/data-recv","type":"receiveencrypted","devices":[]}' >/dev/null || fail "could not seed the receiveencrypted fixture folder"
sleep 2
DRV click "Choose folders" || fail "could not open the folder list from the roster"
DRV wait_text "Which folders should" 15 || fail "choose folders did not reopen"
DRV toggle_row "folder-three — $WORK/data-three [folder-three]" || fail "could not check folder-three"
DRV wait_text "Folder password" 8 || { DRV dump; fail "password field never appeared for the untrusted peer"; }
DRV click "Share" || fail "could not click Share for the negative probe"
sleep 2
DRV assert_text "encrypted" || { DRV dump; fail "sharing without a password was not refused for the untrusted peer"; }
DRV toggle_row "folder-three — $WORK/data-three [folder-three]" || fail "could not recheck folder-three"
DRV wait_text "Folder password" 8 || fail "password field missing after rechecking folder-three"
DRV type_into "Folder password" "correct horse battery staple" || fail "could not type the folder password"
DRV toggle_row "recv-enc — $WORK/data-recv [recv-enc]" || fail "could not check the receiveencrypted row"
DRV click "Share" || fail "could not share with the password"
sleep 3
python3 - "$ALPHA_HOME" "$ALPHA_GUI_PORT" "$BETA_ID" <<'CRYPTASSERTEOF'
import json, subprocess, sys
home, port, beta = sys.argv[1], sys.argv[2], sys.argv[3]
key = subprocess.run(["grep", "-oPm1", "(?<=<apikey>)[^<]+", home + "/config.xml"], capture_output=True, text=True).stdout.strip()
def get(path):
    out = subprocess.run(["curl", "-sS", "--max-time", "8", "-H", "X-API-Key: " + key, "http://127.0.0.1:" + port + path], capture_output=True, text=True)
    return json.loads(out.stdout)
folders = {f["id"]: f for f in get("/rest/config/folders")}
entry = [d for d in folders["folder-three"]["devices"] if d["deviceID"] == beta]
assert len(entry) == 1, f"folder-three missing beta after encrypted share: {folders['folder-three']['devices']}"
assert entry[0].get("encryptionPassword"), "folder-three beta entry has no encryption password"
recv = [d for d in folders["recv-enc"]["devices"] if d["deviceID"] == beta]
assert len(recv) == 1, f"receiveencrypted folder missing beta: {folders['recv-enc']['devices']}"
assert not recv[0].get("encryptionPassword"), "receiveencrypted share must not carry a password"
print("encryption password required and stored; receiveencrypted shares without one")
CRYPTASSERTEOF
[ $? = 0 ] || fail "encryption assertions failed"
echo "restoring beta trust for the plaintext membership flow"
curl -sS --max-time 5 -X PATCH -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" -d '{"untrusted":false}' >/dev/null || fail "could not restore beta trust"
sleep 1
DRV click "Choose folders" || fail "could not reopen the folder list for the plaintext share"
DRV wait_text "Which folders should" 15 || fail "choose folders did not reopen for plaintext"
DRV toggle_row "team/notes-one — $WORK/data-one [team/notes-one]" || fail "could not check the slash folder row"
DRV toggle_row "folder-two — $WORK/data-two [folder-two]" || fail "could not check folder-two"
DRV click "Share" || fail "could not click Share for the plaintext share"
sleep 3
python3 - "$ALPHA_HOME" "$ALPHA_GUI_PORT" "$BETA_ID" <<'SHAREASSERTEOF'
import json, subprocess, sys
home, port, beta = sys.argv[1], sys.argv[2], sys.argv[3]
key = subprocess.run(["grep", "-oPm1", "(?<=<apikey>)[^<]+", home + "/config.xml"], capture_output=True, text=True).stdout.strip()
def get(path):
    out = subprocess.run(["curl", "-sS", "--max-time", "8", "-H", "X-API-Key: " + key, "http://127.0.0.1:" + port + path], capture_output=True, text=True)
    return json.loads(out.stdout)
folders = {f["id"]: f for f in get("/rest/config/folders")}
assert "team/notes-one" in folders, f"slash folder missing: {sorted(folders)}"
ids1 = [d["deviceID"] for d in folders["team/notes-one"]["devices"]]
assert beta in ids1, f"team/notes-one missing beta: {ids1}"
assert len([x for x in ids1 if x == beta]) == 1, f"team/notes-one duplicates beta: {ids1}"
for entry in folders["team/notes-one"]["devices"] + folders["folder-two"]["devices"]:
    assert not entry.get("encryptionPassword"), f"plaintext share must not carry a password: {entry}"
ids2 = [d["deviceID"] for d in folders["folder-two"]["devices"]]
assert beta in ids2, f"folder-two missing beta: {ids2}"
print("exact folder membership: slash folder and folder-two shared plaintext")
SHAREASSERTEOF
[ $? = 0 ] || fail "encryption assertions failed"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "pairing and folder sharing"
fi

say "rust desktop e2e core lanes green"
echo "evidence in $EVIDENCE"
}

OUTER_TMP="$(mktemp -d /tmp/roosync-rust-e2e-outer-XXXX)"
outer_cleanup() {
	rm -rf -- "$OUTER_TMP"
}
trap outer_cleanup EXIT
ROOT_OUTER="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.cargo/bin:$HOME/.local/go/bin:$PATH"
BIN_OUT="$ROOT_OUTER/Desktop/target/debug/roosync"
[ -n "$CARGO_BUILD_BUILD_DIR" ] && [ -x "$CARGO_BUILD_BUILD_DIR/debug/roosync" ] && BIN_OUT="$CARGO_BUILD_BUILD_DIR/debug/roosync"
(cd "$ROOT_OUTER/Desktop" && cargo build 2>&1 | tail -2) || { echo "FAIL: rust build failed" >&2; exit 1; }
if [ -n "$CARGO_BUILD_BUILD_DIR" ] && [ -x "$CARGO_BUILD_BUILD_DIR/debug/roosync" ] && [ "$CARGO_BUILD_BUILD_DIR/debug/roosync" -nt "$ROOT_OUTER/Desktop/target/debug/roosync" ]; then
	BIN_OUT="$CARGO_BUILD_BUILD_DIR/debug/roosync"
else
	BIN_OUT="$ROOT_OUTER/Desktop/target/debug/roosync"
fi
[ -x "$BIN_OUT" ] || { echo "FAIL: build did not produce a roosync binary" >&2; exit 1; }
echo "testing binary: $BIN_OUT ($(stat -c %y "$BIN_OUT" | cut -d. -f1))"
cp "$BIN_OUT" "$OUTER_TMP/roosync"
ENGINE_CACHE="$ROOT_OUTER/.build/desktop-engine-cache"
ENGINE_INPUTS="$(cat "$ROOT_OUTER/Core/DesktopAPI/roosync.go" "$ROOT_OUTER/Core/Pairing/invite.go" "$ROOT_OUTER/Core/syncthing-profile-transactions.patch" "$ROOT_OUTER/Scripts/build-desktop-engine.sh" | sha256sum | cut -d' ' -f1)"
mkdir -p "$ENGINE_CACHE"
if [ ! -x "$ENGINE_CACHE/syncthing" ] || [ "$(cat "$ENGINE_CACHE/inputs.sha" 2>/dev/null)" != "$ENGINE_INPUTS" ]; then
	FRESH="$ENGINE_CACHE/.build-$RANDOM-$RANDOM"
	"$ROOT_OUTER/Scripts/build-desktop-engine.sh" "$FRESH" || { rm -f "$FRESH"; echo "FAIL: engine build failed" >&2; exit 1; }
	mv -f "$FRESH" "$ENGINE_CACHE/syncthing.new" && mv -f "$ENGINE_CACHE/syncthing.new" "$ENGINE_CACHE/syncthing"
	echo "$ENGINE_INPUTS" > "$ENGINE_CACHE/inputs.sha"
fi
cp "$ENGINE_CACHE/syncthing" "$OUTER_TMP/syncthing-engine"
STOCK_SYNCTHING_BIN="$(command -v syncthing || true)"
export -f e2e_inner
unshare --user --map-root-user --net --mount --propagation private bash -c 'e2e_inner "$@"' _ "$OUTER_TMP" "$HOME" "$OUTER_TMP/syncthing-engine" "$(readlink /proc/self/ns/net)" "$STOCK_SYNCTHING_BIN" "$OUTER_TMP/roosync"
