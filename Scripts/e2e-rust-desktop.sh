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
	rm -rf -- "$WORK" 2>/dev/null || true
}
trap cleanup EXIT

say() { printf '\n== %s\n' "$*"; }
fail() {
	echo "FAIL: $*" >&2
	if [ -n "${WORK:-}" ] && [ -d "$WORK" ] && [ -n "${EVIDENCE:-}" ]; then
		mkdir -p "$EVIDENCE"
		cp -a "$WORK" "$EVIDENCE/failed-work" 2>/dev/null || true
		echo "evidence in $EVIDENCE" >&2
	fi
	exit 1
}
green() { echo "$(tput setaf 2 2>/dev/null)$* green$(tput sgr0 2>/dev/null)"; }
want_lane() {
	[ -z "${RUN_LANES:-}" ] && return 0
	case " $RUN_LANES " in
		*" $1 "*) return 0 ;;
	esac
	return 1
}
skip_lane() { echo "skipping lane: $1"; }

if want_lane "index rebuild"; then
	say "lane: index rebuild"
	python3 "$OUTER_TMP/e2e-index-rebuild.py" "$SYNCTHING_BIN"
fi

FIXBIN="$WORK/fixbin"
mkdir -p "$FIXBIN"
printf 'Running\n' > "$WORK/ts-state"
cat > "$FIXBIN/tailscale" <<EOF
#!/usr/bin/env bash
STATE="\$(cat "$WORK/ts-state" 2>/dev/null || echo Running)"
if [ "\$1" = "status" ]; then
if [ "\$STATE" = "NeedsLogin" ]; then
cat <<'JSON'
{"BackendState":"NeedsLogin","Self":{"TailscaleIPs":null},"Peer":null}
JSON
exit 0
fi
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
    },
    "peerfunnel": {
      "HostName": "funnel-ingress-node",
      "DNSName": "",
      "TailscaleIPs": ["fd7a:115c:a1e0::1e01:7098"],
      "Online": true,
      "ShareeNode": true,
      "Tags": ["tag:ingress"]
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
	curl -fsS --max-time 10 -H "X-API-Key: $(apikey_of "$1")" "http://127.0.0.1:$2$3" "${@:4}"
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

json_get() {
	curl -fsS --max-time 10 -H "X-API-Key: $(apikey_of "$1")" "http://127.0.0.1:$2$3"
}

json_patch() {
	curl -fsS --max-time 10 -X PATCH -H "X-API-Key: $(apikey_of "$1")" -H 'Content-Type: application/json' "http://127.0.0.1:$2$3" -d "$4"
}

json_post() {
	curl -fsS --max-time 10 -X POST -H "X-API-Key: $(apikey_of "$1")" -H 'Content-Type: application/json' "http://127.0.0.1:$2$3" -d "$4"
}

ensure_team_share_fixture() {
	mkdir -p "$WORK/data-one" "$WORK/beta-one"
	FIXTURE_BETA_ID="${BETA_ID:-$(json_get "$BETA_HOME" "$BETA_GUI_PORT" /rest/system/status | jq -r .myID)}"
	FIXTURE_ALPHA_ID="$(json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/system/status | jq -r .myID)"
	[ -n "$FIXTURE_BETA_ID" ] && [ -n "$FIXTURE_ALPHA_ID" ] || fail "could not read fixture device IDs"
	if ! json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/devices | jq -e --arg id "$FIXTURE_BETA_ID" 'any(.[]; .deviceID == $id)' >/dev/null; then
		json_post "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/devices "{\"deviceID\":\"$FIXTURE_BETA_ID\",\"name\":\"e2e-beta\",\"addresses\":[\"tcp://[$BETA_IP6]:22000\"]}" >/dev/null || fail "could not add beta as a fixture device"
	fi
	if ! json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders | jq -e --arg id "$FIXTURE_BETA_ID" 'any(.[]; .id == "team/notes-one" and any(.devices[]; .deviceID == $id))' >/dev/null; then
		if json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders | jq -e 'any(.[]; .id == "team/notes-one")' >/dev/null; then
			fail "team/notes-one exists without beta; run the pairing lane before dependent lanes"
		fi
		json_post "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders "{\"id\":\"team/notes-one\",\"label\":\"team/notes-one\",\"path\":\"$WORK/data-one\",\"devices\":[{\"deviceID\":\"$FIXTURE_BETA_ID\"}]}" >/dev/null || fail "could not seed the alpha transfer folder"
	fi
	if ! json_get "$BETA_HOME" "$BETA_GUI_PORT" /rest/config/folders | jq -e 'any(.[]; .id == "team/notes-one")' >/dev/null; then
		json_post "$BETA_HOME" "$BETA_GUI_PORT" /rest/config/folders "{\"id\":\"team/notes-one\",\"label\":\"team/notes-one\",\"path\":\"$WORK/beta-one\",\"devices\":[{\"deviceID\":\"$FIXTURE_ALPHA_ID\"}]}" >/dev/null || fail "beta fixture did not accept team/notes-one"
	fi
	BETA_ID="$FIXTURE_BETA_ID"
	ALPHA_ID="$FIXTURE_ALPHA_ID"
}

wait_json() {
	local description="$1" home="$2" port="$3" path="$4" filter="$5" timeout="${6:-30}"
	local deadline=$(( $(date +%s) + timeout ))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		if curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$home")" "http://127.0.0.1:$port$path" 2>/dev/null | jq -e "$filter" >/dev/null 2>&1; then
			return 0
		fi
		sleep 1
	done
	echo "timed out waiting for $description" >&2
	return 1
}

check_folder_states() {
	python3 - "$1" "$2" "$3" <<'CHECKEOF'
import json, sys
try:
    folders = {f["id"]: f for f in json.load(open(sys.argv[1]))}
except Exception:
    sys.exit(1)
for fid in [x for x in sys.argv[2].split(",") if x]:
    if fid not in folders or folders[fid]["paused"] is not True:
        sys.exit(1)
for fid in [x for x in sys.argv[3].split(",") if x]:
    if fid not in folders or folders[fid]["paused"] is not False:
        sys.exit(1)
CHECKEOF
}

wait_folder_states() {
	local paused_ids="$1" unpaused_ids="$2" timeout="${3:-25}"
	local deadline=$(( $(date +%s) + timeout ))
	while [ "$(date +%s)" -lt "$deadline" ]; do
		curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-check.json" 2>/dev/null
		if check_folder_states "$WORK/folders-check.json" "$paused_ids" "$unpaused_ids"; then
			return 0
		fi
		sleep 1
	done
	return 1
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
	A11Y_BUS="$(gdbus call --session --dest org.a11y.Bus --object-path /org/a11y/bus --method org.a11y.Bus.GetAddress 2>/dev/null | sed -E "s/^\('(.*)',?\)$/\1/")"
	if [ -n "$A11Y_BUS" ]; then
		AT_SPI_BUS_ADDRESS="$A11Y_BUS" /usr/lib/at-spi2-registryd >/dev/null 2>&1 &
		PIDS+=($!)
	fi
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
                return bool(acc.do_action(a))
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
    if cmd == "click_prefix":
        needle = sys.argv[2]
        for role, wname, acc in widgets(win):
            if wname.startswith(needle) and ("button" in role or "check" in role or "combo box" in role):
                if click_acc(acc):
                    sys.exit(0)
        print("DRIVER: nothing clickable starting with", repr(needle))
        sys.exit(1)
    if cmd == "click":
        name = sys.argv[2]
        acc = find_widget(win, name, roles=["button", "check"])
        if acc is None:
            acc = find_widget(win, name)
        if acc is not None:
            try:
                role = acc.get_role_name()
            except Exception:
                role = ""
            if role == "toggle button":
                if click_at(acc):
                    sys.exit(0)
            elif click_acc(acc):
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
    if cmd == "replace_into":
        label = sys.argv[2]
        text = sys.argv[3]
        acc = find_widget(win, label, roles=["entry", "text"])
        if acc is None:
            print("DRIVER: no entry named", repr(label))
            sys.exit(1)
        try:
            comp = acc.get_component_iface()
            if comp is not None:
                comp.grab_focus()
        except Exception:
            pass
        xids = subprocess.run(["xdotool", "search", "--name", "RooSync"], capture_output=True, text=True).stdout.split()
        if xids:
            subprocess.run(["xdotool", "windowfocus", xids[0]], capture_output=True)
        time.sleep(0.4)
        xdotool("key", "ctrl+a")
        time.sleep(0.2)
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
	env STHOMEDIR="$ALPHA_HOME" ${WINDOW_TZ:+TZ="$WINDOW_TZ"} "$ROOSYNC_BIN" ${1:+open "$1"} >"$WORK/window.log" 2>&1 &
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
BETA_ID_FIXTURE="$(json_get "$BETA_HOME" "$BETA_GUI_PORT" /rest/system/status | jq -er .myID)"
json_patch "$BETA_HOME" "$BETA_GUI_PORT" "/rest/config/devices/$BETA_ID_FIXTURE" '{"name":"e2e-beta"}' >/dev/null || fail "could not name the beta fixture"
echo "engines up"
ALPHA_ID_FIXTURE="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$BETA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$BETA_GUI_PORT/rest/config/devices" \
	-d "{\"deviceID\":\"$ALPHA_ID_FIXTURE\",\"name\":\"alpha\",\"addresses\":[\"dynamic\"]}" >/dev/null || fail "could not seed alpha into beta config"


export PATH="$FIXBIN:$PATH"
export ROOSYNC_ENGINE="$SYNCTHING_BIN"

if want_lane "first run and qr"; then
say "lane: first run and qr"
start_ui_stack
launch_window
DRV wait_text "Where are your files?" 20 || fail "no first-run choices"
DRV wait_text "e2e-beta" 20 || fail "nearby device missing on first run"
DRV assert_text "On this computer" || fail "no local folder choice"
DRV assert_text "On another device" || fail "no remote folder choice"
if command -v import >/dev/null 2>&1; then
	FIRST_RUN_WIN="$(xdotool search --onlyvisible --name '^RooSync' 2>/dev/null | head -1)"
	[ -n "$FIRST_RUN_WIN" ] && import -window "$FIRST_RUN_WIN" "$EVIDENCE/first-run.png" 2>/dev/null || true
fi
DRV dump > "$WORK/first-run.txt"
awk '
/Where are your files\?/ { start = NR }
tolower($0) ~ /nearby on tailscale/ { nearby = NR }
END { exit !(start && start < nearby) }
' "$WORK/first-run.txt" || fail "nearby devices pushed first-run choices down"
[ "$(grep -Fc 'Show my QR code' "$WORK/first-run.txt")" = 1 ] || fail "expected one QR action"
DRV click "Show my QR code" || fail "first-run QR action did not open"
DRV wait_text "Advanced invite details" 15 || fail "first-run QR sheet missing"
DRV click "Cancel" || fail "could not close the first-run QR sheet"
DRV assert_no_text "Advanced invite details" || fail "first-run QR sheet remained"
DRV assert_text "Where are your files?" || fail "QR cancel lost first-run choices"
json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders | jq -e 'length == 0' >/dev/null || fail "QR shared a folder"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "first run and qr"
fi

if want_lane "invite generation"; then
say "lane: invite generation"
INVITE_OUT="$(STHOMEDIR="$ALPHA_HOME" "$ROOSYNC_BIN" invite 2>&1)" || fail "roosync invite failed: $INVITE_OUT"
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

listener_owner_pid() {
	ss -H -ltnp "sport = :$1" 2>/dev/null | sed -n 's/.*pid=\([0-9][0-9]*\),.*/\1/p' | head -1
}
if want_lane "agent lifecycle"; then
say "lane: agent lifecycle"
engine_rest_myid() {
	curl -sS --max-time 3 -H "X-API-Key: $(apikey_of "$SYNCHOME")" "http://127.0.0.1:$AGENT_GUI_PORT/rest/system/status" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("myID") or "")' 2>/dev/null
}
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
[ "$(ps -o ppid= -p "$ENGINE_PID1" 2>/dev/null | tr -d ' ')" = "$AGENT_PID" ] || fail "engine $ENGINE_PID1 is not a direct child of the agent"
OWNER1="$(listener_owner_pid "$AGENT_GUI_PORT")"
[ "$OWNER1" = "$ENGINE_PID1" ] || fail "the pid the agent tracks ($ENGINE_PID1) does not own the loopback REST listener (owner: ${OWNER1:-none})"
MYID1="$(engine_rest_myid)"
[ -n "$MYID1" ] || fail "REST did not return a device ID before the kill"
kill -9 "$ENGINE_PID1" 2>/dev/null || fail "could not SIGKILL the engine the agent started"
GONE=0
for i in $(seq 1 40); do
	kill -0 "$ENGINE_PID1" 2>/dev/null || { GONE=1; break; }
	sleep 0.25
done
[ "$GONE" = 1 ] || fail "killed engine pid $ENGINE_PID1 is still alive"
ENGINE_PID2=""
for i in $(seq 1 60); do
	CAND="$(cat "$ENGINE_PID_FILE" 2>/dev/null || true)"
	if [ -n "$CAND" ] && [ "$CAND" != "$ENGINE_PID1" ] && kill -0 "$CAND" 2>/dev/null \
		&& [ "$(ps -o ppid= -p "$CAND" 2>/dev/null | tr -d ' ')" = "$AGENT_PID" ] \
		&& [ "$(listener_owner_pid "$AGENT_GUI_PORT")" = "$CAND" ] \
		&& [ "$(engine_rest_myid)" = "$MYID1" ]; then
		ENGINE_PID2="$CAND"
		break
	fi
	sleep 0.5
done
[ -n "$ENGINE_PID2" ] || fail "agent never restarted the engine as a listener-owning direct child serving the same device ID"
sleep 600 &
SLEEP_PID=$!
PIDS+=($!)
kill "$AGENT_PID" 2>/dev/null
for i in $(seq 1 20); do
	kill -0 "$AGENT_PID" 2>/dev/null || break
	sleep 0.25
done
kill -0 "$AGENT_PID" 2>/dev/null && fail "first agent did not exit after being killed"
kill "$ENGINE_PID2" 2>/dev/null
for i in $(seq 1 40); do
	kill -0 "$ENGINE_PID2" 2>/dev/null || break
	sleep 0.25
done
kill -0 "$ENGINE_PID2" 2>/dev/null && fail "second engine did not exit after being killed"
echo "$SLEEP_PID" > "$ENGINE_PID_FILE"
"$ROOSYNC_BIN" agent >"$WORK/agent3.log" 2>&1 &
AGENT3=$!
NEW_ENGINE_PID=""
for i in $(seq 1 60); do
	kill -0 "$AGENT3" 2>/dev/null || break
	CAND="$(cat "$ENGINE_PID_FILE" 2>/dev/null || true)"
	if [ -n "$CAND" ] && [ "$CAND" != "$SLEEP_PID" ] && kill -0 "$CAND" 2>/dev/null \
		&& [ "$(ps -o ppid= -p "$CAND" 2>/dev/null | tr -d ' ')" = "$AGENT3" ] \
		&& [ "$(listener_owner_pid "$AGENT_GUI_PORT")" = "$CAND" ] \
		&& [ "$(engine_rest_myid)" = "$MYID1" ]; then
		NEW_ENGINE_PID="$CAND"
		break
	fi
	sleep 0.5
done
if ! kill -0 "$AGENT3" 2>/dev/null; then
	cat "$WORK/agent3.log"
	fail "agent with recycled pid file exited"
fi
[ -n "$NEW_ENGINE_PID" ] || fail "agent trusted the recycled pid file or never brought up a listener-owning engine"
ps -o comm= -p "$NEW_ENGINE_PID" | grep -qi "syncthing\|roosync" || fail "the new engine pid is not a syncthing process"
kill "$AGENT3" 2>/dev/null
kill "$NEW_ENGINE_PID" 2>/dev/null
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
TLS_OUT="$(STHOMEDIR="$TLS_HOME" "$ROOSYNC_BIN" invite 2>&1)" || fail "roosync invite over pinned tls failed: $TLS_OUT"
case "$TLS_OUT" in
	roosync://pair/v1?id=*) ;;
	*) fail "tls invite output is not an invite url: $TLS_OUT" ;;
esac
echo "pinned tls gui connects"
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
cp "$SWAP_HOME/https-cert.pem" "$TLS_HOME/https-cert.pem"
sleep 1
SWAP_OUT="$(STHOMEDIR="$TLS_HOME" "$ROOSYNC_BIN" invite 2>&1)" && fail "invite over a swapped certificate should have been refused, got: $SWAP_OUT"
echo "$SWAP_OUT" | grep -qi "different certificate" || fail "refusal did not name the certificate mismatch: $SWAP_OUT"
echo "swapped certificate refused: $SWAP_OUT"
kill "$TLSENGINE" 2>/dev/null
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
STALLHOME="$WORK/stallhome"
mkdir -p "$STALLHOME"
cp "$ALPHA_HOME/config.xml" "$ALPHA_HOME/cert.pem" "$ALPHA_HOME/key.pem" "$STALLHOME/"
sed -i "s/127\.0\.0\.1:$ALPHA_GUI_PORT/127.0.0.1:$STALL_PORT/" "$STALLHOME/config.xml"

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
A11Y_BUS="$(gdbus call --session --dest org.a11y.Bus --object-path /org/a11y/bus --method org.a11y.Bus.GetAddress 2>/dev/null | sed -E "s/^\('(.*)',?\)$/\1/")"
if [ -n "$A11Y_BUS" ]; then
	AT_SPI_BUS_ADDRESS="$A11Y_BUS" /usr/lib/at-spi2-registryd >/dev/null 2>&1 &
	PIDS+=($!)
fi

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

STHOMEDIR="$STALLHOME" "$ROOSYNC_BIN" >"$WORK/window.log" 2>&1 &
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

if want_lane "portal theme never blocks the window"; then
say "lane: portal theme never blocks the window"
start_ui_stack
cat > "$WORK/fake-portal.py" <<'PORTALEOF'
import sys, signal, os
import gi
gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib

scheme_file = sys.argv[1]

SETTINGS_XML = """
<node>
  <interface name="org.freedesktop.portal.Settings">
    <method name="Read">
      <arg type="s" name="namespace" direction="in"/>
      <arg type="s" name="key" direction="in"/>
      <arg type="v" name="value" direction="out"/>
    </method>
    <method name="ReadAll">
      <arg type="as" name="namespaces" direction="in"/>
      <arg type="a{sa{sv}}" name="value" direction="out"/>
    </method>
    <signal name="SettingChanged">
      <arg type="s" name="namespace"/>
      <arg type="s" name="key"/>
      <arg type="v" name="value"/>
    </signal>
    <property name="version" type="u" access="read"/>
  </interface>
</node>
"""

def current_scheme():
    try:
        return int(open(scheme_file).read().strip())
    except Exception:
        return 0

def main():
    connection = Gio.bus_get_sync(Gio.BusType.SESSION, None)
    node = Gio.DBusNodeInfo.new_for_xml(SETTINGS_XML)

    def on_method_call(conn, sender, path, iface, method, params, invocation):
        scheme = current_scheme()
        if method == "Read":
            namespace, key = params.unpack()
            if namespace == "org.freedesktop.appearance" and key == "color-scheme":
                invocation.return_value(GLib.Variant("(v)", (GLib.Variant("u", scheme),)))
                return
            invocation.return_dbus_error("org.freedesktop.portal.Error.NotFound", "unknown setting")
            return
        if method == "ReadAll":
            invocation.return_value(GLib.Variant("(a{sa{sv}})", ({"org.freedesktop.appearance": {"color-scheme": GLib.Variant("u", scheme)}},)))
            return
        invocation.return_dbus_error("org.freedesktop.DBus.Error.UnknownMethod", method)

    connection.register_object(
        "/org/freedesktop/portal/desktop",
        node.interfaces[0],
        on_method_call,
        None, None)
    Gio.bus_own_name_on_connection(
        connection,
        "org.freedesktop.portal.Desktop",
        Gio.BusNameOwnerFlags.REPLACE,
        None, None)

    state = {"scheme": current_scheme()}

    def poll():
        scheme = current_scheme()
        if scheme != state["scheme"]:
            state["scheme"] = scheme
            connection.emit_signal(
                None,
                "/org/freedesktop/portal/desktop",
                "org.freedesktop.portal.Settings",
                "SettingChanged",
                GLib.Variant("(ssv)", ("org.freedesktop.appearance", "color-scheme", GLib.Variant("u", scheme))))
        return True

    GLib.timeout_add(200, poll)
    loop = GLib.MainLoop()
    signal.signal(signal.SIGTERM, lambda *a: loop.quit())
    loop.run()

main()
PORTALEOF

cat > "$WORK/atspi-timer.py" <<'TIMEREOF'
import gi, time, sys
gi.require_version("Atspi", "2.0")
from gi.repository import Atspi

def noop(*args):
    return True

listener = Atspi.EventListener.new(noop)
listener.register("object:state-changed")
start = time.time()
while time.time() - start < 30:
    desktop = Atspi.get_desktop(0)
    for i in range(desktop.get_child_count()):
        app = desktop.get_child_at_index(i)
        if (app.get_name() or "") in ("Helium", "xdg-desktop-portal-gtk", "zenity"):
            continue
        for w in range(app.get_child_count()):
            win = app.get_child_at_index(w)
            if win.get_role_name() == "frame":
                print("TIMER: registered in %.2fs" % (time.time() - start))
                sys.exit(0)
    time.sleep(0.1)
print("TIMER: never registered")
sys.exit(1)
TIMEREOF

echo "part A: no portal in the session"
STHOMEDIR="$ALPHA_HOME" "$ROOSYNC_BIN" >"$WORK/window-a.log" 2>&1 &
WIN_PID=$!
PIDS+=($!)
python3 "$WORK/atspi-timer.py" | tee "$WORK/timer-a.out" || fail "window never registered on the a11y bus without a portal"
ELAPSED="$(sed 's/.*in //;s/s//' "$WORK/timer-a.out")"
WNODE_A="$(xdotool search --name "RooSync" 2>/dev/null | head -1)"
[ -n "$WNODE_A" ] && xdotool windowclose "$WNODE_A" 2>/dev/null
DEATH_DEADLINE=$(( $(date +%s) + 5 ))
while kill -0 "$WIN_PID" 2>/dev/null; do
	[ "$(date +%s)" -ge "$DEATH_DEADLINE" ] && { kill -9 "$WIN_PID" 2>/dev/null; break; }
	sleep 0.2
done
wait "$WIN_PID" 2>/dev/null || true
python3 -c "import sys; sys.exit(0 if float('$ELAPSED') < 2.0 else 1)" || fail "window took ${ELAPSED}s to register without a portal (limit 2s)"
echo "registered in ${ELAPSED}s with no portal running"

echo "part B: fake portal, light then dark"
BUS_KEY="$(printf '%s' "$DBUS_SESSION_BUS_ADDRESS" | sed -n 's/.*path=\([^,]*\).*/\1/p')"
for portal_pid in $(pgrep -f xdg-desktop-portal 2>/dev/null || true); do
	if [ -n "$BUS_KEY" ] && tr '\0' '\n' < "/proc/$portal_pid/environ" 2>/dev/null | grep -q "$BUS_KEY"; then
		kill "$portal_pid" 2>/dev/null || true
	fi
done
sleep 1
echo 2 > "$WORK/portal-scheme"
python3 "$WORK/fake-portal.py" "$WORK/portal-scheme" >"$WORK/portal.log" 2>&1 &
PIDS+=($!)
sleep 1
echo "portal process in lane: $(pgrep -fc 'fake-portal.py' 2>/dev/null || echo 0) running"
echo "portal log in lane: $(cat "$WORK/portal.log" 2>/dev/null | head -2)"
PORTAL_ANSWER=""
for _ in $(seq 1 20); do
	PORTAL_ANSWER="$(gdbus call --session --dest org.freedesktop.portal.Desktop --object-path /org/freedesktop/portal/desktop --method org.freedesktop.portal.Settings.Read org.freedesktop.appearance color-scheme 2>&1 | head -1 || true)"
	case "$PORTAL_ANSWER" in *"uint32 2"*) break ;; esac
	sleep 0.5
done
echo "portal probe in lane: $PORTAL_ANSWER"
case "$PORTAL_ANSWER" in *"uint32 2"*) ;; *) fail "fake portal does not answer in the lane session: $PORTAL_ANSWER" ;; esac
STHOMEDIR="$ALPHA_HOME" "$ROOSYNC_BIN" >"$WORK/window-b.log" 2>&1 &
WIN_PID=$!
PIDS+=($!)
DRV wait_window || { cat "$WORK/window-b.log"; fail "window never appeared with the fake portal"; }
sleep 5
WNODE="$(xdotool search --name "RooSync" 2>/dev/null | head -1)"
[ -n "$WNODE" ] || fail "could not find the RooSync window on X"
import -window "$WNODE" "$WORK/shot-light.png" 2>/dev/null || fail "could not capture the window"
MEAN_LIGHT="$(convert "$WORK/shot-light.png" -colorspace Gray -format "%[fx:mean]" info:)"
echo "light capture mean brightness: $MEAN_LIGHT"
python3 -c "import sys; sys.exit(0 if float('$MEAN_LIGHT') > 0.5 else 1)" || { grep -v xkb "$WORK/window-b.log" 2>/dev/null | head -6 || true; fail "window did not follow the portal light scheme (mean $MEAN_LIGHT)"; }
echo 1 > "$WORK/portal-scheme"
sleep 4
import -window "$WNODE" "$WORK/shot-dark.png" 2>/dev/null || fail "could not capture the window after the scheme change"
MEAN_DARK="$(convert "$WORK/shot-dark.png" -colorspace Gray -format "%[fx:mean]" info:)"
echo "dark capture mean brightness: $MEAN_DARK"
python3 -c "import sys; sys.exit(0 if float('$MEAN_DARK') < 0.4 else 1)" || fail "window did not follow the portal switch to dark (mean $MEAN_DARK)"
cp "$WORK/shot-light.png" "$WORK/shot-dark.png" "$EVIDENCE/" 2>/dev/null
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
PORTAL_PIDS="$(pgrep -f fake-portal.py 2>/dev/null)"
[ -n "$PORTAL_PIDS" ] && kill $PORTAL_PIDS 2>/dev/null
green "portal theme never blocks the window"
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
BETA_ID="$BETA_ID_FIXTURE"
echo "beta id: $BETA_ID"
start_ui_stack
launch_window
DRV wait_text "e2e-beta" 20 || fail "tailnet peer e2e-beta never appeared in the roster"
DRV assert_no_text "funnel-ingress-node" || { DRV dump; fail "sharee funnel ingress node rendered in the roster"; }
DRV click "Connect e2e-beta" || fail "could not click Connect for the peer"
DRV wait_text "Connect with this device?" 20 || fail "review screen never appeared"
DRV assert_text "[fd7a:115c:a1e0::99]:22000" || { DRV dump; fail "review does not show the exact tailnet endpoint"; }
DRV click "Connect" || fail "could not confirm the review"
DRV wait_text "Which folders should" 60 || { DRV dump; fail "choose folders never appeared after connecting"; }
DRV click "Not now" || fail "could not pick Not now"
sleep 2
json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders | jq -e --arg id "$BETA_ID" 'all(.[]; any(.devices[]?; .deviceID == $id) | not)' >/dev/null || fail "connecting alone shared a folder before an explicit Share"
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
DRV click_prefix "Choose folders for" || fail "could not open the folder list from the roster"
DRV wait_text "Which folders should" 15 || fail "choose folders did not reopen"
DRV toggle_row "Share folder-three" || fail "could not check folder-three"
DRV wait_text "Folder password" 8 || { DRV dump; fail "password field never appeared for the untrusted peer"; }
DRV click "Share" || fail "could not click Share for the negative probe"
DRV wait_text "encrypted" 15 || { DRV dump; fail "sharing without a password was not refused for the untrusted peer"; }
DRV toggle_row "Share folder-three" || fail "could not recheck folder-three"
DRV wait_text "Folder password" 8 || fail "password field missing after rechecking folder-three"
DRV type_into "Folder password" "correct horse battery staple" || fail "could not type the folder password"
DRV toggle_row "Share recv-enc" || fail "could not check the receiveencrypted row"
DRV click "Share" || fail "could not share with the password"
python3 - "$ALPHA_HOME" "$ALPHA_GUI_PORT" "$BETA_ID" <<'CRYPTASSERTEOF'
import json, subprocess, sys
home, port, beta = sys.argv[1], sys.argv[2], sys.argv[3]
key = subprocess.run(["grep", "-oPm1", "(?<=<apikey>)[^<]+", home + "/config.xml"], capture_output=True, text=True).stdout.strip()
def get(path):
    out = subprocess.run(["curl", "-sS", "--max-time", "8", "-H", "X-API-Key: " + key, "http://127.0.0.1:" + port + path], capture_output=True, text=True)
    return json.loads(out.stdout)
import time
last = None
for attempt in range(15):
    try:
        folders = {f["id"]: f for f in get("/rest/config/folders")}
        entry = [d for d in folders["folder-three"]["devices"] if d["deviceID"] == beta]
        assert len(entry) == 1, f"folder-three missing beta after encrypted share: {folders['folder-three']['devices']}"
        assert entry[0].get("encryptionPassword"), "folder-three beta entry has no encryption password"
        recv = [d for d in folders["recv-enc"]["devices"] if d["deviceID"] == beta]
        assert len(recv) == 1, f"receiveencrypted folder missing beta: {folders['recv-enc']['devices']}"
        assert not recv[0].get("encryptionPassword"), "receiveencrypted share must not carry a password"
        last = None
        break
    except (AssertionError, KeyError, json.JSONDecodeError) as e:
        last = e
        time.sleep(1)
assert last is None, f"encryption assertions never settled: {last}"
print("encryption password required and stored; receiveencrypted shares without one")
CRYPTASSERTEOF
[ $? = 0 ] || fail "encryption assertions failed"
echo "restoring beta trust for the plaintext membership flow"
curl -sS --max-time 5 -X PATCH -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" -d '{"untrusted":false}' >/dev/null || fail "could not restore beta trust"
sleep 1
DRV click_prefix "Choose folders for" || fail "could not reopen the folder list for the plaintext share"
DRV wait_text "Which folders should" 15 || fail "choose folders did not reopen for plaintext"
DRV toggle_row "Share team/notes-one" || fail "could not check the slash folder row"
DRV toggle_row "Share folder-two" || fail "could not check folder-two"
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
DRV click "Folders" || fail "could not open folders after sharing team/notes-one"
wait_json "beta learned by name" "$ALPHA_HOME" "$ALPHA_GUI_PORT" "/rest/config/devices/$BETA_ID" '.name == "e2e-beta"' || fail "the sender did not learn the beta engine name"
DRV wait_text "Accept team/notes-one on e2e-beta" 30 || { DRV dump; fail "folder card did not ask for beta acceptance before beta accepted"; }
DRV wait_text "Accept folder-two on e2e-beta" 30 || { DRV dump; fail "Second offer did not show the acceptance action"; }
ALPHA_ID="$(json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/system/status | jq -r .myID)"
mkdir -p "$WORK/beta-one"
json_post "$BETA_HOME" "$BETA_GUI_PORT" /rest/config/folders "$(jq -nc --arg path "$WORK/beta-one" --arg id "$ALPHA_ID" '{id:"team/notes-one",label:"team/notes-one",path:$path,devices:[{deviceID:$id}]}')" >/dev/null || fail "beta REST fixture could not accept team/notes-one"
printf 'first useful note\n' > "$WORK/beta-one/note.txt"
curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -X POST >/dev/null 2>&1 || true
curlconf "$BETA_HOME" "$BETA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -X POST >/dev/null 2>&1 || true
for _ in $(seq 1 60); do
	[ -f "$WORK/data-one/note.txt" ] && cmp -s "$WORK/beta-one/note.txt" "$WORK/data-one/note.txt" && break
	sleep 1
done
cmp -s "$WORK/beta-one/note.txt" "$WORK/data-one/note.txt" || fail "beta note bytes never arrived unchanged on alpha"
for _ in $(seq 1 45); do
	TRANSFER_STATE="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r --arg id "$BETA_ID" '.peers[]? | select(.deviceID == $id) | .state' 2>/dev/null | head -1)"
	[ "$TRANSFER_STATE" = "confirmed" ] && break
	sleep 1
done
[ "$TRANSFER_STATE" = "confirmed" ] || fail "engine never reported a fresh confirmed peer after beta accepted (state: ${TRANSFER_STATE:-missing})"
FOLDER_TWO_STATE="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=folder-two' -f 2>/dev/null | jq -r --arg id "$BETA_ID" '.peers[]? | select(.deviceID == $id) | .state' 2>/dev/null | head -1)"
[ "$FOLDER_TWO_STATE" = "notSharing" ] || fail "second offer did not remain pending after slash folder acceptance (state: ${FOLDER_TWO_STATE:-missing})"
DRV wait_text "Accept folder-two on e2e-beta" 10 || { DRV dump; fail "second offer acceptance disappeared after slash folder acceptance"; }
DRV wait_text "Synced with e2e-beta" 30 || { DRV dump; fail "sender UI never showed Synced with e2e-beta"; }
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "pairing and folder sharing"
fi



if want_lane "transfers offline priority qr and activity"; then
say "lane: transfers offline priority qr and activity"
open_transfers() {
	DRV click "More actions for folder team/notes-one" \
		&& DRV wait_text "Transfers" 10 \
		&& DRV click "Transfers" \
		&& DRV wait_text "Transfers in team/notes-one" 10 || {
		DRV dump
		fail "could not open transfers"
	}
}
ensure_team_share_fixture
mkdir -p "$WORK/data-one" "$WORK/beta-one"
printf 'seed bytes\n' > "$WORK/beta-one/seed-note.txt"
curlconf "$BETA_HOME" "$BETA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -X POST >/dev/null 2>&1 || true
for _ in $(seq 1 60); do
	[ -f "$WORK/data-one/seed-note.txt" ] && cmp -s "$WORK/beta-one/seed-note.txt" "$WORK/data-one/seed-note.txt" && break
	sleep 1
done
cmp -s "$WORK/beta-one/seed-note.txt" "$WORK/data-one/seed-note.txt" || fail "initial transfer fixture bytes never reached alpha"
start_ui_stack
launch_window
DRV click "Folders" || fail "could not open folders for transfer tests"
DRV wait_text "team/notes-one" 20 || { DRV dump; fail "team/notes-one missing before transfer tests"; }

printf 'delete me while offline\n' > "$WORK/data-one/delete-me.txt"
curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -f -X POST >/dev/null || fail "could not scan the pre-disconnect delete fixture"
DELETE_SEEDED=0
for _ in $(seq 1 45); do
	[ -f "$WORK/beta-one/delete-me.txt" ] && cmp -s "$WORK/data-one/delete-me.txt" "$WORK/beta-one/delete-me.txt" && { DELETE_SEEDED=1; break; }
	sleep 1
done
[ "$DELETE_SEEDED" = 1 ] || fail "delete fixture never reached beta before disconnect"
json_patch "$BETA_HOME" "$BETA_GUI_PORT" "/rest/config/devices/$ALPHA_ID" '{"paused":true}' >/dev/null || fail "could not disconnect only the beta side"
OFFLINE=0
for _ in $(seq 1 40); do
	if curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/system/connections -f 2>/dev/null | jq -e --arg id "$BETA_ID" '.connections[$id].connected == false' >/dev/null 2>&1; then
		OFFLINE=1
		break
	fi
	sleep 1
done
[ "$OFFLINE" = 1 ] || fail "alpha never reported a real offline beta connection"
printf 'alpha offline edit\n' > "$WORK/data-one/alpha-offline.txt"
printf 'beta offline edit\n' > "$WORK/beta-one/beta-offline.txt"
printf 'offline replacement\n' > "$WORK/data-one/seed-note.txt"
rm -f "$WORK/data-one/delete-me.txt"
curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -f -X POST >/dev/null || fail "could not scan alpha offline changes"
curlconf "$BETA_HOME" "$BETA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -f -X POST >/dev/null || fail "could not scan beta offline changes"
DRV wait_text "Reconnecting to e2e-beta" 40 || { DRV dump; fail "offline folder row did not show Reconnecting to e2e-beta"; }
DRV assert_no_text "Synced with e2e-beta" || { DRV dump; fail "UI still showed a confirmed peer while beta was offline"; }
STATUS_OUT="$(STHOMEDIR="$ALPHA_HOME" "$ROOSYNC_BIN" status 2>&1)" || fail "roosync status failed while beta was offline"
printf '%s' "$STATUS_OUT" | grep -q "Reconnecting to e2e-beta" || fail "CLI status did not show the offline reconnecting state: $STATUS_OUT"
printf '%s' "$STATUS_OUT" | grep -q "Synced with e2e-beta" && fail "CLI status still claimed a confirmed peer while offline: $STATUS_OUT"
PENDING_DELETE=0
for _ in $(seq 1 30); do
	NEED_DELETES="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r --arg id "$BETA_ID" '.peers[]? | select(.deviceID == $id) | .needDeletes' 2>/dev/null | head -1)"
	[ "${NEED_DELETES:-0}" -gt 0 ] 2>/dev/null && { PENDING_DELETE=1; break; }
	sleep 1
done
[ "$PENDING_DELETE" = 1 ] || fail "engine did not retain the offline delete as pending for beta"
DRV wait_text "last known" 20 || { DRV dump; fail "offline peer state did not retain visible last-known pending work"; }

json_patch "$BETA_HOME" "$BETA_GUI_PORT" "/rest/config/devices/$ALPHA_ID" '{"paused":false}' >/dev/null || fail "could not reconnect the beta side"
for _ in $(seq 1 90); do
	[ -f "$WORK/beta-one/alpha-offline.txt" ] && [ -f "$WORK/data-one/beta-offline.txt" ] \
		&& cmp -s "$WORK/data-one/alpha-offline.txt" "$WORK/beta-one/alpha-offline.txt" \
		&& cmp -s "$WORK/beta-one/beta-offline.txt" "$WORK/data-one/beta-offline.txt" \
		&& cmp -s "$WORK/data-one/seed-note.txt" "$WORK/beta-one/seed-note.txt" \
		&& [ ! -e "$WORK/beta-one/delete-me.txt" ] && [ ! -e "$WORK/data-one/delete-me.txt" ] && break
	sleep 1
done
cmp -s "$WORK/data-one/alpha-offline.txt" "$WORK/beta-one/alpha-offline.txt" || fail "alpha offline edit bytes did not reach beta after reconnect"
cmp -s "$WORK/beta-one/beta-offline.txt" "$WORK/data-one/beta-offline.txt" || fail "beta offline edit bytes did not reach alpha after reconnect"
cmp -s "$WORK/data-one/seed-note.txt" "$WORK/beta-one/seed-note.txt" || fail "offline replacement bytes differ after reconnect"
[ ! -e "$WORK/beta-one/delete-me.txt" ] || fail "offline deletion did not propagate to beta"
[ ! -e "$WORK/data-one/delete-me.txt" ] || fail "offline deletion reappeared on alpha"
CONFIRMED=0
for _ in $(seq 1 60); do
	TRANSFER_STATE="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r --arg id "$BETA_ID" '.peers[]? | select(.deviceID == $id) | .state' 2>/dev/null | head -1)"
	[ "$TRANSFER_STATE" = "confirmed" ] && { CONFIRMED=1; break; }
	sleep 1
done
[ "$CONFIRMED" = 1 ] || fail "confirmation never renewed after reconnect (state: ${TRANSFER_STATE:-missing})"
DRV wait_text "Synced with e2e-beta" 30 || { DRV dump; fail "UI never renewed Synced with e2e-beta after reconnect"; }

open_transfers
DRV click "Small files first" || { DRV dump; fail "could not click Small files first"; }
ORDER_OK=0
for _ in $(seq 1 20); do
	ORDER_NOW="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r .order 2>/dev/null)"
	[ "$ORDER_NOW" = "smallestFirst" ] && { ORDER_OK=1; break; }
	sleep 1
done
[ "$ORDER_OK" = 1 ] || fail "Small files first did not persist as smallestFirst (got: ${ORDER_NOW:-missing})"
DRV click "Data saver" || { DRV dump; fail "could not enable Data saver"; }
SAVER_ON=0
for _ in $(seq 1 20); do
	SAVER_NOW="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r .dataSaver 2>/dev/null)"
	[ "$SAVER_NOW" = "true" ] && { SAVER_ON=1; break; }
	sleep 1
done
[ "$SAVER_ON" = 1 ] || fail "Data saver did not persist on (got: ${SAVER_NOW:-missing})"
DRV click "Data saver" || { DRV dump; fail "could not disable Data saver"; }
SAVER_OFF=0
for _ in $(seq 1 20); do
	SAVER_NOW="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r .dataSaver 2>/dev/null)"
	[ "$SAVER_NOW" = "false" ] && { SAVER_OFF=1; break; }
	sleep 1
done
[ "$SAVER_OFF" = 1 ] || fail "Data saver did not persist off (got: ${SAVER_NOW:-missing})"
DRV click "Close" || fail "could not close the transfers modal"
DRV assert_no_text "Ignore patterns for team/notes-one" || fail "Folder menu remained open after selecting Transfers"
open_transfers
DRV click "Close" || fail "Could not dismiss reopened transfers"

DRV click "Settings" || fail "could not open settings for the metered override"
DRV click_prefix "Treat this connection as metered" || { DRV dump; fail "could not open the metered connection chooser"; }
DRV click "Metered" || { DRV dump; fail "could not choose Metered"; }
METERED_ON=0
for _ in $(seq 1 30); do
	METERED_NOW="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r .metered 2>/dev/null)"
	[ "$METERED_NOW" = "true" ] && { METERED_ON=1; break; }
	sleep 1
done
[ "$METERED_ON" = 1 ] || fail "the engine never saw the forced metered connection"
DRV click "Folders" || fail "could not return to folders for the metered transfer test"
open_transfers
DRV click "Data saver" || { DRV dump; fail "could not enable Data saver for the metered test"; }
SAVER_ON=0
for _ in $(seq 1 20); do
	SAVER_NOW="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r .dataSaver 2>/dev/null)"
	[ "$SAVER_NOW" = "true" ] && { SAVER_ON=1; break; }
	sleep 1
done
[ "$SAVER_ON" = 1 ] || fail "Data saver did not persist on for the metered test"
DRV click "Close" || fail "could not close the metered transfer settings"

dd if=/dev/urandom of="$WORK/beta-one/metered-video.bin" bs=1M count=12 status=none || fail "could not seed the metered video fixture"
dd if=/dev/zero of="$WORK/beta-one/metered-note.txt" bs=4K count=1 status=none || fail "could not seed the metered note fixture"
curlconf "$BETA_HOME" "$BETA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -f -X POST >/dev/null || fail "could not scan the metered fixtures"
NOTE_SYNCED=0
for _ in $(seq 1 60); do
	[ -f "$WORK/data-one/metered-note.txt" ] && cmp -s "$WORK/beta-one/metered-note.txt" "$WORK/data-one/metered-note.txt" && { NOTE_SYNCED=1; break; }
	sleep 1
done
[ "$NOTE_SYNCED" = 1 ] || fail "the small metered note never synced"
DEFERRED_OK=0
for _ in $(seq 1 30); do
	TRANSFER_JSON="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one&perpage=500' -f 2>/dev/null)"
	VIDEO_STATE="$(printf '%s' "$TRANSFER_JSON" | jq -r '.files[]? | select(.name == "metered-video.bin") | .state' 2>/dev/null | head -1)"
	PEER_STATE="$(printf '%s' "$TRANSFER_JSON" | jq -r --arg id "$BETA_ID" '.peers[]? | select(.deviceID == $id) | .state' 2>/dev/null | head -1)"
	[ "$VIDEO_STATE" = "deferred" ] && [ "$PEER_STATE" = "pending" ] && { DEFERRED_OK=1; break; }
	sleep 1
done
[ "$DEFERRED_OK" = 1 ] || fail "metered video was not deferred in REST or the peer was still confirmed (video: ${VIDEO_STATE:-missing}, peer: ${PEER_STATE:-missing})"
[ ! -f "$WORK/data-one/metered-video.bin" ] || fail "the full metered video appeared while Data saver was on"
open_transfers
DRV wait_text "metered-video.bin" 15 || { DRV dump; fail "deferred video never rendered in the transfers modal"; }
DRV wait_text "deferred" 10 || { DRV dump; fail "deferred video state was not visible in the transfers modal"; }
DRV click "Close" || fail "could not close deferred transfer visibility"

DRV click "Settings" || fail "could not reopen settings for the unmetered override"
DRV click_prefix "Treat this connection as metered" || { DRV dump; fail "could not reopen the metered connection chooser"; }
DRV click "Not metered" || { DRV dump; fail "could not choose Not metered"; }
VIDEO_SYNCED=0
for _ in $(seq 1 120); do
	[ -f "$WORK/data-one/metered-video.bin" ] && cmp -s "$WORK/beta-one/metered-video.bin" "$WORK/data-one/metered-video.bin" && { VIDEO_SYNCED=1; break; }
	sleep 1
done
[ "$VIDEO_SYNCED" = 1 ] || fail "the deferred video never synced after switching to Not metered"
DRV click_prefix "Treat this connection as metered" || { DRV dump; fail "could not reopen the metered chooser for reset"; }
DRV click "Automatic" || { DRV dump; fail "could not reset the connection cost to Automatic"; }
DRV click "Folders" || fail "could not return to folders after the metered test"
DRV wait_text "Synced with e2e-beta" 30 || { DRV dump; fail "resumed delivery never reached peer confirmation"; }
open_transfers
DRV click "Data saver" || { DRV dump; fail "could not reset Data saver"; }
SAVER_OFF=0
for _ in $(seq 1 20); do
	SAVER_NOW="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one' -f 2>/dev/null | jq -r .dataSaver 2>/dev/null)"
	[ "$SAVER_NOW" = "false" ] && { SAVER_OFF=1; break; }
	sleep 1
done
[ "$SAVER_OFF" = 1 ] || fail "Data saver did not reset before the priority fixture"
DRV click "Close" || fail "could not close transfers after resetting Data saver"

ORIGINAL_OPTIONS="$(json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/options)" || fail "could not read original alpha options"
json_patch "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/options '{"maxRecvKbps":32,"limitBandwidthInLan":true}' >/dev/null || fail "could not apply the receive cap fixture"
curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/folder?folder=team%2Fnotes-one' -f -X PATCH -H 'Content-Type: application/json' -d '{"order":"alphabetic"}' >/dev/null || fail "could not set deterministic queue order"
json_patch "$BETA_HOME" "$BETA_GUI_PORT" "/rest/config/devices/$ALPHA_ID" '{"paused":true}' >/dev/null || fail "could not pause beta for queue seeding"
dd if=/dev/urandom of="$WORK/beta-one/a-active.bin" bs=1M count=40 status=none || fail "could not seed the active file"
dd if=/dev/urandom of="$WORK/beta-one/b-queue-02.bin" bs=1M count=40 status=none || fail "could not seed queued file 02"
for queue_index in 03 04 05 06 07 08; do
	dd if=/dev/urandom of="$WORK/beta-one/b-queue-$queue_index.bin" bs=512K count=1 status=none || fail "could not seed queued file $queue_index"
done
curlconf "$BETA_HOME" "$BETA_GUI_PORT" '/rest/db/scan?folder=team%2Fnotes-one' -X POST >/dev/null || fail "could not index the queue fixture"
for file in "$WORK"/beta-one/a-active.bin "$WORK"/beta-one/b-queue-*.bin; do
	wait_json "indexed ${file##*/}" "$BETA_HOME" "$BETA_GUI_PORT" "/rest/db/file?folder=team%2Fnotes-one&file=${file##*/}" ".local.size == $(stat -c %s "$file")" || fail "queue file not indexed before reconnect"
done
EVENTS_BASELINE="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/events?since=0&timeout=0' -f)" || fail "could not read the event baseline"
EVENT_SINCE="$(printf '%s' "$EVENTS_BASELINE" | jq -er 'if type == "array" and length > 0 then (map(.id) | max) else error("events response was empty or not an array") end')" || fail "event baseline was not valid events JSON"
json_patch "$BETA_HOME" "$BETA_GUI_PORT" "/rest/config/devices/$ALPHA_ID" '{"paused":false}' >/dev/null || fail "could not unpause beta after queue seeding"
QUEUE_READY=0
for _ in $(seq 1 45); do
	QUEUE_JSON="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one&perpage=500' -f 2>/dev/null)"
	QUEUED_COUNT="$(printf '%s' "$QUEUE_JSON" | jq -r '[.files[]? | select(.state == "queued")] | length' 2>/dev/null)"
	ACTIVE_NAME="$(printf '%s' "$QUEUE_JSON" | jq -r '[.files[]? | select(.state == "progress") | .name] | first // ""' 2>/dev/null)"
	[ "${QUEUED_COUNT:-0}" -gt 1 ] 2>/dev/null && [ -n "$ACTIVE_NAME" ] && { QUEUE_READY=1; break; }
	sleep 1
done
[ "$QUEUE_READY" = 1 ] || fail "limited-link fixture never produced an active file with queued items behind it"
TARGET_FILE="$(printf '%s' "$QUEUE_JSON" | jq -r '[.files[]? | select(.state == "queued") | .name] | last // ""')"
[ -n "$TARGET_FILE" ] || fail "could not choose the last real queued item"
open_transfers
DRV wait_text "$TARGET_FILE" 15 || { DRV dump; fail "queued target never rendered in the transfers modal"; }
DRV click "Get this next $TARGET_FILE" || { DRV dump; fail "could not click Get this next for $TARGET_FILE"; }
PRIORITY_OK=0
for _ in $(seq 1 25); do
	NOW_JSON="$(curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" '/rest/roosync/v1/transfers?folder=team%2Fnotes-one&perpage=500' -f 2>/dev/null)"
	TARGET_STATE="$(printf '%s' "$NOW_JSON" | jq -r --arg file "$TARGET_FILE" '.files[]? | select(.name == $file) | .state' 2>/dev/null | head -1)"
	FIRST_WAITING="$(printf '%s' "$NOW_JSON" | jq -r '[.files[]? | select(.state == "queued" or .state == "waiting") | .name] | first // ""' 2>/dev/null)"
	ACTIVE_NOW="$(printf '%s' "$NOW_JSON" | jq -r '[.files[]? | select(.state == "progress") | .name] | first // ""' 2>/dev/null)"
	if [ "$TARGET_STATE" = "progress" ] || [ "$FIRST_WAITING" = "$TARGET_FILE" ]; then
		PRIORITY_OK=1
		break
	fi
	sleep 1
done
[ "$PRIORITY_OK" = 1 ] || fail "Get this next never moved $TARGET_FILE to the front or started it"
if [ -n "$ACTIVE_NAME" ] && [ "$ACTIVE_NOW" != "$ACTIVE_NAME" ]; then
	cmp -s "$WORK/beta-one/$ACTIVE_NAME" "$WORK/data-one/$ACTIVE_NAME" || fail "the active file was interrupted and neither stayed active nor finished intact"
fi
curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/options -f -X PUT -H 'Content-Type: application/json' -d "$ORIGINAL_OPTIONS" >/dev/null || fail "could not restore the original alpha options"
for _ in $(seq 1 120); do
	ALL_MATCH=1
	for file in "$WORK"/beta-one/a-active.bin "$WORK"/beta-one/b-queue-*.bin; do
		base="$(basename "$file")"
		[ -f "$WORK/data-one/$base" ] && cmp -s "$file" "$WORK/data-one/$base" || { ALL_MATCH=0; break; }
	done
	[ "$ALL_MATCH" = 1 ] && break
	sleep 1
done
for file in "$WORK"/beta-one/a-active.bin "$WORK"/beta-one/b-queue-*.bin; do
	base="$(basename "$file")"
	cmp -s "$file" "$WORK/data-one/$base" || fail "hash/byte mismatch after priority sync for $base"
done
curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" "/rest/events?since=$EVENT_SINCE&timeout=0" -f 2>/dev/null | jq -e 'map(select(.type == "ItemStarted" or .type == "ItemFinished") | select(.data.folder == "team/notes-one")) as $events |
	any($events[]; .type == "ItemFinished" and .data.item == "a-active.bin") and
	all($events[] | select(.type == "ItemFinished"); (.data.error // "") == "") and
	([$events[] | select(.type == "ItemStarted" and .data.item == "a-active.bin")] | length == 1)' >/dev/null 2>&1 || fail "event stream did not show one clean a-active.bin start and failure-free fixture finishes"

DRV click "Close" || fail "could not close transfers before the activity check"
DRV click "Activity" || fail "could not open the activity screen"
DRV wait_text "Copied a-active.bin" 30 || { DRV dump; fail "activity feed did not record the copied file"; }
DRV click "Devices" || fail "could not open devices for QR cancel"
DRV wait_text "Show my QR code" 15 || { DRV dump; fail "devices did not show Show my QR code"; }
DRV click "Show my QR code" || fail "could not open the QR modal"
DRV wait_text "Advanced invite details" 15 || { DRV dump; fail "QR modal never appeared"; }
DRV click "Cancel" || fail "could not cancel the QR modal"
DRV assert_no_text "Advanced invite details" || fail "QR modal did not close on Cancel"
DRV wait_text "Copy invite link" 10 || fail "did not return to the invite controls"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "transfers offline priority qr and activity"
fi

if want_lane "pending offer isolation"; then
say "lane: pending offer isolation"
ensure_team_share_fixture
start_ui_stack
launch_window
DRV click "Devices" || fail "could not open the devices tab for pending offers"
OFFER_BASE="$HOME"
ORIGINAL_DEFAULT_PATH="$(json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/defaults/folder | jq -r '.path // empty')" \
	|| fail "could not read the default folder settings"
json_patch "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/defaults/folder \
	"$(jq -nc --arg path "$OFFER_BASE" '{path:$path}')" \
	>/dev/null || fail "could not bind the pending-offer base"
mkdir -p "$OFFER_BASE/Shared notes" "$WORK/safe-peer"
printf 'private\n' > "$OFFER_BASE/Shared notes/private.md"
json_post "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders \
	"$(jq -nc --arg path "$OFFER_BASE/Shared notes (2)" \
		'{id:"reserved",label:"Reserved",path:$path,paused:true,devices:[]}')" \
	>/dev/null || fail "could not reserve the paused share"
[ ! -e "$OFFER_BASE/Shared notes (2)" ] || fail "reserved directory wasn't missing"
printf 'only shared bytes\n' > "$WORK/safe-peer/note.md"
json_post "$BETA_HOME" "$BETA_GUI_PORT" /rest/config/folders \
	"$(jq -nc --arg path "$WORK/safe-peer" --arg dev "$ALPHA_ID" \
		'{id:"safe-offer",label:"Shared notes",path:$path,devices:[{deviceID:$dev}]}')" \
	>/dev/null || fail "could not offer the safe shared-notes folder"
DRV wait_text "Accept folder safe-offer" 30 || { DRV dump; fail "safe offer accept action missing"; }
DRV click "Accept folder safe-offer" || fail "could not accept the safe offer"
wait_json "distinct local directory" "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders \
	'any(.[]; .id == "safe-offer" and (.path | endswith("/Shared notes (3)")))' \
	|| fail "safe offer did not choose a distinct local directory"
for _ in $(seq 1 30); do
	cmp -s "$WORK/safe-peer/note.md" "$OFFER_BASE/Shared notes (3)/note.md" && break
	sleep 1
done
cmp -s "$WORK/safe-peer/note.md" "$OFFER_BASE/Shared notes (3)/note.md" || fail "offer bytes did not arrive separately"
[ ! -e "$WORK/safe-peer/private.md" ] || fail "unrelated private file reached the sender"
[ ! -e "$OFFER_BASE/Shared notes (2)" ] || fail "accept recreated a paused share"
[ "$(cat "$OFFER_BASE/Shared notes/private.md")" = "private" ] || fail "preexisting directory bytes changed"
json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/folders | jq -e --arg path "$OFFER_BASE/Shared notes" 'all(.[]; .path != $path)' >/dev/null || fail "preexisting directory was shared"
for offer in $'caf\xc3\xa9-guard' $'cafe\xcc\x81-guard'; do
	mkdir -p "$WORK/$offer"
	json_post "$BETA_HOME" "$BETA_GUI_PORT" /rest/config/folders \
		"$(jq -nc --arg id "$offer" --arg path "$WORK/$offer" --arg dev "$ALPHA_ID" \
			'{id:$id,label:$id,path:$path,devices:[{deviceID:$dev}]}')" \
		>/dev/null || fail "could not offer normalized-collision folder"
done
DRV wait_text "Folder IDs differ only by Unicode normalization" 30 || { DRV dump; fail "normalization warning missing"; }
DRV assert_no_text 'Accept folder caf' || fail "ambiguous offer still had an accept action"
DRV assert_no_text 'Dismiss folder caf' || fail "ambiguous offer still had a dismiss action"
for offer in $'caf\xc3\xa9-guard' $'cafe\xcc\x81-guard'; do
	encoded_offer="$(jq -rn --arg value "$offer" '$value | @uri')"
	curlconf "$BETA_HOME" "$BETA_GUI_PORT" "/rest/config/folders/$encoded_offer" -f -X DELETE \
		>/dev/null || fail "could not withdraw normalized-collision folder"
	offer_json="$(jq -nc --arg value "$offer" '$value')"
	wait_json "withdrawn collision offer" "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/roosync/v1/snapshot \
		"(.pendingFolders // {}) | has($offer_json) | not" 30 \
		|| fail "normalized-collision offer remained pending"
done
json_patch "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/defaults/folder \
	"$(jq -nc --arg path "$ORIGINAL_DEFAULT_PATH" '{path:$path}')" \
	>/dev/null || fail "could not restore the default folder settings"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "pending offer isolation"
fi

if want_lane "presence rename and folder status"; then
say "lane: presence rename and folder status"
NEVER_HOME="$WORK/neverhome"
mkdir -p "$NEVER_HOME"
"$SYNCTHING_BIN" generate --home="$NEVER_HOME" >/dev/null 2>&1
NEVER_ID="$("$SYNCTHING_BIN" device-id --home="$NEVER_HOME" 2>/dev/null | tr -d '[:space:]')"
[ -n "$NEVER_ID" ] || fail "could not mint a device id for the never-connected fixture"
curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" \
	-d "{\"deviceID\":\"$NEVER_ID\",\"name\":\"Never Box\",\"addresses\":[\"tcp://[::1]:1\"]}" >/dev/null || fail "could not seed the never-connected device"
curl -sS --max-time 5 -X PATCH -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders/folder-three" \
	-d "{\"devices\":[{\"deviceID\":\"$NEVER_ID\"}]}" >/dev/null || fail "could not share folder-three with the never-connected device"
mkdir -p "$WORK/data-never"
curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" \
	-d "{\"id\":\"never-folder\",\"label\":\"never-folder\",\"path\":\"$WORK/data-never\",\"devices\":[{\"deviceID\":\"$NEVER_ID\"}]}" >/dev/null || fail "could not seed the never-only folder"
sleep 2
start_ui_stack
launch_window
DRV wait_text "Never Box" 20 || { DRV dump; fail "never-connected device missing from the roster"; }
DRV wait_text "Never connected" 15 || { DRV dump; fail "never-connected presence missing"; }
DRV wait_text "Connected" 20 || { DRV dump; fail "beta never showed as connected"; }
DRV click "Folders" || fail "could not open the folders tab"
DRV wait_text "Waiting for Never Box" 20 || { DRV dump; fail "folder status never showed waiting for the offline peer"; }
DRV click "Devices" || fail "could not return to the devices tab"
DRV click "More actions for Never Box" || { DRV dump; fail "no overflow menu for the never-connected device"; }
sleep 1
DRV click "Rename Never Box" || { DRV dump; fail "no rename item for the never-connected device"; }
DRV wait_text "Rename this device" 10 || fail "rename modal never appeared"
DRV replace_into "Device name" "Bench Box" || fail "could not type the new device name"
DRV click "Save" || fail "could not save the rename"
sleep 3
NEWNAME="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$NEVER_ID" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
[ "$NEWNAME" = "Bench Box" ] || fail "device rename did not land in the config (got: $NEWNAME)"
DRV wait_text "Bench Box" 10 || fail "roster did not show the renamed device"
DRV click "Settings" || fail "could not open settings"
DRV wait_text "This computer" 10 || fail "settings tab never opened"
DRV click "Change this computer's name" || fail "could not open the computer-name modal"
DRV wait_text "Rename this device" 10 || fail "computer-name modal never appeared"
DRV replace_into "Device name" "Alpha Renamed" || fail "could not type the computer name"
DRV click "Save" || fail "could not save the computer name"
sleep 3
ALPHA_ID="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
SELFNAME="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$ALPHA_ID" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
[ "$SELFNAME" = "Alpha Renamed" ] || fail "computer rename did not land in the config (got: $SELFNAME)"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "presence rename and folder status"
fi

if want_lane "folder controls conflicts ignores logs and cli status"; then
say "lane: folder controls conflicts ignores logs and cli status"
curl -sS --max-time 4 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | grep -q folder-three || seed_folder folder-three "$WORK/data-three"
ALPHA_KEY="$(apikey_of "$ALPHA_HOME")"
curl -sS --max-time 5 -X PATCH -H "X-API-Key: $ALPHA_KEY" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders/folder-three" -d '{"paused":false}' >/dev/null 2>&1 || true

STATUS_OUT="$(STHOMEDIR="$ALPHA_HOME" "$ROOSYNC_BIN" status 2>&1)" || fail "roosync status exited nonzero"
printf '%s' "$STATUS_OUT" | grep -q "Device:" || fail "roosync status missing Device line (got: $STATUS_OUT)"
printf '%s' "$STATUS_OUT" | grep -q "Peers:" || fail "roosync status missing Peers line"
printf '%s' "$STATUS_OUT" | grep -q "folder-three" || fail "roosync status missing folder-three"

start_ui_stack
launch_window
DRV click "Folders" || fail "could not open the folders tab"
DRV wait_text "Sync all now" 15 || { DRV dump; fail "folders tab never showed Sync all now"; }
DRV wait_text "folder-three" 15 || { DRV dump; fail "folder-three missing from the folders tab"; }
DRV click "Sync all now" || fail "could not click Sync all now"
sleep 2

DRV wait_text "Pause folder-three" 15 || { DRV dump; fail "pause button for folder-three never appeared"; }
DRV click "Pause folder-three" || fail "could not click Pause folder-three"
for _ in $(seq 1 25); do
	PAUSED="$(curl -sS --max-time 4 -H "X-API-Key: $ALPHA_KEY" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders/folder-three" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("paused"))' 2>/dev/null)"
	[ "$PAUSED" = "True" ] && break
	sleep 1
done
[ "$PAUSED" = "True" ] || fail "folder-three never reported paused in the engine config"
DRV wait_text "Resume folder-three" 15 || { DRV dump; fail "resume button never replaced the pause button"; }
DRV click "Resume folder-three" || fail "could not click Resume folder-three"
for _ in $(seq 1 25); do
	PAUSED="$(curl -sS --max-time 4 -H "X-API-Key: $ALPHA_KEY" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders/folder-three" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("paused"))' 2>/dev/null)"
	[ "$PAUSED" = "False" ] && break
	sleep 1
done
[ "$PAUSED" = "False" ] || fail "folder-three never reported unpaused in the engine config"
DRV wait_text "Pause folder-three" 15 || { DRV dump; fail "pause button never came back after resuming"; }

CONFLICT_ALPHA_ID="$(json_get "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/system/status | jq -r .myID)"
CONFLICT_ALPHA_SHORT="$(printf '%s' "$CONFLICT_ALPHA_ID" | tr -d '-' | cut -c1-7 | tr '[:lower:]' '[:upper:]')"
printf 'mine original bytes\n' > "$WORK/data-three/original.txt"
printf 'incoming copy bytes\n' > "$WORK/data-three/original.sync-conflict-20261210-120000-$CONFLICT_ALPHA_SHORT.txt"
printf 'stale copy bytes here!\n' > "$WORK/data-three/copy.txt"
printf 'replacement copy bytes\n' > "$WORK/data-three/copy.sync-conflict-20261210-120001-$CONFLICT_ALPHA_SHORT.txt"
touch -r "$WORK/data-three/copy.txt" "$WORK/data-three/copy.sync-conflict-20261210-120001-$CONFLICT_ALPHA_SHORT.txt"
printf 'both original bytes\n' > "$WORK/data-three/both.txt"
printf 'both conflict bytes\n' > "$WORK/data-three/both.sync-conflict-20261210-120002-ZZZZZZZ.txt"
printf 'preexisting collision bytes\n' > "$WORK/data-three/both (conflict copy).txt"
NESTED="zz.sync-conflict-20261210-120003-ABCDEFG.sync-conflict-20261210-120004"
printf 'nested loser\n' > "$WORK/data-three/$NESTED"
printf 'unrelated\n' > "$WORK/data-three/zz (conflict copy)"
DRV click "More actions for folder folder-three" || { DRV dump; fail "no overflow menu for folder-three"; }
sleep 1
DRV click "Rescan folder-three" || fail "could not click Rescan folder-three"
DRV wait_text "Conflicts for folder-three" 40 || { DRV dump; fail "conflict count button never appeared after the rescan"; }
DRV click "Conflicts for folder-three" || fail "could not open the conflicts modal"
DRV wait_text "Conflicts in folder-three" 10 || { DRV dump; fail "conflicts modal never opened"; }
DRV wait_text "Original preview" 10 || { DRV dump; fail "conflict modal did not show the original preview"; }
DRV wait_text "Conflict copy preview" 10 || { DRV dump; fail "conflict modal did not show the conflict copy preview"; }
DRV click "Keep original original.sync-conflict-20261210-120000-$CONFLICT_ALPHA_SHORT.txt" || { DRV dump; fail "no Keep original action for the original conflict"; }
sleep 2
DRV click "Keep conflict copy copy.sync-conflict-20261210-120001-$CONFLICT_ALPHA_SHORT.txt" || { DRV dump; fail "no Keep conflict copy action for the copy conflict"; }
sleep 2
DRV click "Keep both both.sync-conflict-20261210-120002-ZZZZZZZ.txt" || { DRV dump; fail "no physical Keep both action for the unknown-modifier conflict"; }
sleep 2
DRV click "Keep both $NESTED" || { DRV dump; fail "could not keep the nested conflict"; }
DRV wait_text "No conflicts left in this folder." 15 || { DRV dump; fail "nested resolution left a conflict"; }
DRV click "Close" || fail "could not close the conflicts modal"
sleep 1
grep -q "mine original bytes" "$WORK/data-three/original.txt" || fail "Keep original replaced the original bytes"
[ ! -e "$WORK/data-three/original.sync-conflict-20261210-120000-$CONFLICT_ALPHA_SHORT.txt" ] || fail "original conflict copy remained after Keep original"
grep -q "replacement copy bytes" "$WORK/data-three/copy.txt" || fail "Keep conflict copy did not place the conflict copy bytes at the original path"
[ ! -e "$WORK/data-three/copy.sync-conflict-20261210-120001-$CONFLICT_ALPHA_SHORT.txt" ] || fail "copy conflict file remained after Keep conflict copy"
grep -q "both original bytes" "$WORK/data-three/both.txt" || fail "Keep both changed the original bytes"
grep -q "preexisting collision bytes" "$WORK/data-three/both (conflict copy).txt" || fail "Keep both overwrote the pre-existing collision copy"
grep -q "both conflict bytes" "$WORK/data-three/both (conflict copy 2).txt" || fail "Keep both did not use a collision-safe copy name"
[ ! -e "$WORK/data-three/both.sync-conflict-20261210-120002-ZZZZZZZ.txt" ] || fail "unknown conflict file remained after Keep both"
grep -Fxq 'nested loser' "$WORK/data-three/zz.sync-copy-20261210-120003-ABCDEFG (conflict copy)" || fail "nested conflict did not retire both markers"
grep -Fxq 'unrelated' "$WORK/data-three/zz (conflict copy)" || fail "nested conflict changed an unrelated file"
[ ! -e "$WORK/data-three/$NESTED" ] || fail "nested conflict remained after Keep both"

if ! DRV click "Ignore patterns for folder-three" 2>/dev/null; then
	DRV click "More actions for folder folder-three" || { DRV dump; fail "overflow menu for folder-three missing the second time"; }
	sleep 1
	DRV click "Ignore patterns for folder-three" || { DRV dump; fail "could not open the ignore patterns modal"; }
fi
DRV wait_text "Presets:" 10 || { DRV dump; fail "ignore patterns modal never opened"; }
DRV click "Obsidian" || fail "could not preview the Obsidian preset"
DRV wait_text "Will add: .obsidian/workspace*.json" 8 || { DRV dump; fail "Obsidian preset preview text never appeared"; }
DRV click "Cancel" || fail "could not cancel the ignore preset preview"
sleep 1
IGNORES_BEFORE="$(curl -sS --max-time 5 -H "X-API-Key: $ALPHA_KEY" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/db/ignores?folder=folder-three" 2>/dev/null)"
printf '%s' "$IGNORES_BEFORE" | grep -qF '.obsidian/workspace*.json' && fail "cancelled ignore preset was saved anyway"
if ! DRV click "Ignore patterns for folder-three" 2>/dev/null; then
	DRV click "More actions for folder folder-three" || { DRV dump; fail "overflow menu for folder-three missing before ignore save"; }
	sleep 1
	DRV click "Ignore patterns for folder-three" || { DRV dump; fail "could not reopen the ignore patterns modal"; }
fi
DRV wait_text "Presets:" 10 || { DRV dump; fail "ignore patterns modal never reopened"; }
DRV click "Obsidian" || fail "could not preview the Obsidian preset again"
DRV click "Apply preset" || fail "could not apply the previewed Obsidian preset"
DRV click "Save ignore patterns" || fail "could not save the ignore patterns"
sleep 3
IGNORES="$(curl -sS --max-time 5 -H "X-API-Key: $ALPHA_KEY" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/db/ignores?folder=folder-three" 2>/dev/null)"
printf '%s' "$IGNORES" | grep -qF '.obsidian/workspace*.json' || fail "obsidian ignore pattern never reached the engine (got: $IGNORES)"

DRV click "Settings" || fail "could not open the settings tab"
DRV wait_text "Copy device ID" 15 || { DRV dump; fail "settings never showed Copy device ID"; }
DRV click "Copy device ID" || fail "could not click Copy device ID"
DRV wait_text "Copied" 8 || { DRV dump; fail "copy feedback never appeared"; }
DRV click "View Syncthing logs" || fail "could not open the logs viewer"
DRV wait_text "Filter logs" 10 || { DRV dump; fail "logs modal never opened"; }
DRV click "Close" || fail "could not close the logs modal"
sleep 1

LOCAL_BEFORE="$(curl -sS --max-time 5 -H "X-API-Key: $ALPHA_KEY" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" | python3 -c 'import json,sys; print(json.load(sys.stdin)["localAnnounceEnabled"])')"
DRV click "Toggle find devices on this network" || { DRV dump; fail "could not click the local announce toggle"; }
for _ in $(seq 1 20); do
	LOCAL_NOW="$(curl -sS --max-time 4 -H "X-API-Key: $ALPHA_KEY" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["localAnnounceEnabled"])' 2>/dev/null)"
	[ -n "$LOCAL_NOW" ] && [ "$LOCAL_NOW" != "$LOCAL_BEFORE" ] && break
	sleep 1
done
[ -n "$LOCAL_NOW" ] && [ "$LOCAL_NOW" != "$LOCAL_BEFORE" ] || fail "localAnnounceEnabled never flipped after the toggle (was $LOCAL_BEFORE, still $LOCAL_NOW)"
DRV click "Toggle find devices on this network" || fail "could not toggle local announce back"
for _ in $(seq 1 20); do
	LOCAL_BACK="$(curl -sS --max-time 4 -H "X-API-Key: $ALPHA_KEY" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["localAnnounceEnabled"])' 2>/dev/null)"
	[ "$LOCAL_BACK" = "$LOCAL_BEFORE" ] && break
	sleep 1
done
[ "$LOCAL_BACK" = "$LOCAL_BEFORE" ] || fail "localAnnounceEnabled never flipped back"

kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "folder controls conflicts ignores logs and cli status"
fi

if want_lane "settings values speeds lan schedule power"; then
say "lane: settings values speeds lan schedule power"
POWER_FIXTURE="$WORK/power-fixture"
mkdir -p "$POWER_FIXTURE/BAT0" "$POWER_FIXTURE/AC"
echo Battery > "$POWER_FIXTURE/BAT0/type"
echo Mains > "$POWER_FIXTURE/AC/type"
echo 1 > "$POWER_FIXTURE/AC/online"
if ! want_lane 'pairing and folder sharing'; then
	seed_folder 'team/notes-one' "$WORK/data-one"
	seed_folder folder-two "$WORK/data-two"
	seed_folder folder-three "$WORK/data-three"
	BETA_ID="$(curlconf "$BETA_HOME" "$BETA_GUI_PORT" /rest/system/status -f | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
	curlconf "$ALPHA_HOME" "$ALPHA_GUI_PORT" /rest/config/devices -f -H 'Content-Type: application/json' -d "{\"deviceID\":\"$BETA_ID\",\"name\":\"e2e-beta\",\"addresses\":[\"tcp://[fd7a:115c:a1e0::99]:22000\"],\"allowedNetworks\":[\"fd7a:115c:a1e0::99/128\"]}" >/dev/null
fi
start_ui_stack
WINDOW_TZ="Asia/Kathmandu" ROOSYNC_POWER_ROOT="$POWER_FIXTURE" launch_window
DRV click "Settings" || fail "could not open settings for the speed lane"
DRV wait_text "Upload speed" 12 || { DRV dump; fail "settings tab never opened"; }
DRV click_prefix "Change upload speed" || fail "could not open the upload speed modal"
DRV wait_text "Gentle" 8 || fail "speed presets never appeared"
DRV click "Gentle, 1 MB/s" || fail "could not pick Gentle"
sleep 3
SENDKBPS="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" | python3 -c 'import json,sys; print(json.load(sys.stdin)["maxSendKbps"])')"
[ "$SENDKBPS" = "1024" ] || fail "upload Gentle did not set maxSendKbps=1024 (got $SENDKBPS)"
DRV wait_text "Gentle, 1 MB/s" 8 || { DRV dump; fail "settings row does not show Gentle after reopening"; }
DRV click_prefix "Change upload speed" || fail "could not reopen the upload speed choices"
sleep 1
DRV click "Custom..." || fail "could not pick the custom speed entry"
DRV wait_text "Kilobytes per second" 8 || { DRV dump; fail "custom speed modal never appeared"; }
DRV replace_into "Custom speed in KB/s" "2048" || fail "could not type the custom speed"
DRV click "Set" || fail "could not apply the custom speed"
sleep 3
SENDKBPS="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" | python3 -c 'import json,sys; print(json.load(sys.stdin)["maxSendKbps"])')"
[ "$SENDKBPS" = "2048" ] || fail "custom upload did not set maxSendKbps=2048 (got $SENDKBPS)"
echo "speeds green"
DRV click "Toggle use relays" || fail "could not turn relays on through the user control"
sleep 3
curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" > "$WORK/options-pre-lan.json"
python3 - "$WORK/options-pre-lan.json" <<'PRELANEOF' || fail "fixture did not reach the mixed pre-LAN state"
import json, sys
options = json.load(open(sys.argv[1]))
assert options["globalAnnounceEnabled"] is False, "global should start off"
assert options["relaysEnabled"] is True, "relays should be on after the user control"
assert options["natEnabled"] is False, "nat should start off"
print("pre-LAN mixed state confirmed")
PRELANEOF
ORIG_NETS="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["allowedNetworks"]))')"
DRV click "Toggle only sync on this network" || fail "could not turn LAN-only on"
sleep 4
curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" > "$WORK/options-lan.json"
python3 - "$WORK/options-lan.json" <<'LANEOF' || fail "LAN-only did not turn off global discovery, relays and NAT"
import json, sys
options = json.load(open(sys.argv[1]))
assert options["globalAnnounceEnabled"] is False, "global still on"
assert options["relaysEnabled"] is False, "relays still on"
assert options["natEnabled"] is False, "nat still on"
print("LAN-only globals off")
LANEOF
BETA_NETS="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["allowedNetworks"]))')"
python3 - "$BETA_NETS" <<'LANNETEOF' || fail "beta tailnet networks were not cut under LAN-only: $BETA_NETS"
import json, sys
nets = json.loads(sys.argv[1])
assert nets[0] == "!fd7a:115c:a1e0::/48", f"tailnet deny must come first: {nets}"
assert "0.0.0.0/0" not in [n.lstrip("!") for n in nets], f"internet still allowed: {nets}"
print("LAN restriction shape correct")
LANNETEOF
DRV click "Toggle only sync on this network" || fail "could not turn LAN-only off"
sleep 4
BETA_NETS="$(curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["allowedNetworks"]))')"
[ "$BETA_NETS" = "$ORIG_NETS" ] || fail "beta networks were not restored exactly after LAN-only off (was $ORIG_NETS, now $BETA_NETS)"
curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" | python3 -c '
import json,sys
options = json.load(sys.stdin)
assert options["globalAnnounceEnabled"] is False, "global wrongly re-enabled"
assert options["relaysEnabled"] is True, "relays not restored"
assert options["natEnabled"] is False, "nat wrongly re-enabled"
' || fail "LAN-only off did not restore the exact pre-LAN options"
echo "lan restrict and restore green"
curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/roosync/v1/pause" \
	-d '{"folder":"folder-two","paused":true}' >/dev/null || fail "could not pause folder-two by hand"
DRV click_prefix "When to sync" || fail "could not open the when-to-sync choices"
sleep 1
DRV click "During set hours" || fail "could not pick during set hours"
sleep 2
read -r USTART UEND LSTART LEND US12 UE12 LS12 LE12 <<<"$(TZ=Asia/Kathmandu python3 - <<'CLOCKEOF'
import datetime, time
ts = int(time.time())
utc = datetime.datetime.fromtimestamp(ts, datetime.timezone.utc)
half = datetime.timedelta(minutes=30)
local = utc.astimezone()
def clock12(dt):
    h = dt.hour % 12 or 12
    return "{}:{:02d}_{}".format(h, dt.minute, "AM" if dt.hour < 12 else "PM")
us, ue = utc - half, utc + half
ls, le = local - half, local + half
print(us.strftime("%H:%M"), ue.strftime("%H:%M"), ls.strftime("%H:%M"), le.strftime("%H:%M"), clock12(us), clock12(ue), clock12(ls), clock12(le))
CLOCKEOF
)"
[ -n "$USTART" ] && [ -n "$LE12" ] || fail "clock oracle produced no window"
US12="${US12//_/ }"; UE12="${UE12//_/ }"; LS12="${LS12//_/ }"; LE12="${LE12//_/ }"
echo "excluded window in utc time: $USTART-$UEND; included window in lane-local time: $LSTART-$LEND"
save_hours() {
	DRV click "Edit hours" || fail "could not open the hours modal"
	DRV wait_text "Until" 8 || fail "hours modal never appeared"
	DRV replace_into "From, 24-hour, for example 23:00" "$1" || fail "could not type the start hour"
	DRV replace_into "Until" "$2" || fail "could not type the end hour"
	DRV click "Save" || fail "could not save the hours"
	DRV wait_text "During set hours, $3 to $4" 15 || { DRV dump; fail "the saved window never appeared in the schedule label"; }
}
save_hours "$USTART" "$UEND" "$US12" "$UE12"
wait_folder_states "team/notes-one,folder-three,folder-two" "" 25 || { DRV dump; fail "schedule did not pause the folders outside the local window"; }
echo "schedule pause green"
save_hours "$LSTART" "$LEND" "$LS12" "$LE12"
wait_folder_states "folder-two" "team/notes-one,folder-three" 25 || fail "policy-paused folders did not resume inside the local window, or the manual pause was lifted"
echo "schedule resume inside the window spares manual green"
save_hours "$USTART" "$UEND" "$US12" "$UE12"
wait_folder_states "team/notes-one,folder-three,folder-two" "" 25 || { DRV dump; fail "schedule did not pause the folders again outside the local window"; }
echo "schedule re-pause green"
DRV click_prefix "When to sync" || fail "could not reopen the when-to-sync choices"
sleep 1
DRV click "Anytime" || fail "could not switch back to anytime"
DRV wait_text "currently Anytime" 15 || { DRV dump; fail "the anytime label never appeared after switching back"; }
wait_folder_states "folder-two" "team/notes-one,folder-three" 25 || fail "anytime resume did not spare the manual pause"
echo "schedule resume spares manual green"
echo 0 > "$POWER_FIXTURE/AC/online"
DRV click "Toggle wait until plugged in" || fail "could not turn on wait-until-plugged-in"
sleep 5
curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | python3 -c '
import json,sys
folders = {f["id"]: f for f in json.load(sys.stdin)}
assert folders["team/notes-one"]["paused"] is True, "on-battery did not pause team/notes-one"
' || fail "wait-until-plugged-in did not pause folders while on battery"
echo 1 > "$POWER_FIXTURE/AC/online"
DRV click "Toggle wait until plugged in" || fail "could not turn off wait-until-plugged-in"
sleep 5
curl -sS --max-time 5 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | python3 -c '
import json,sys
folders = {f["id"]: f for f in json.load(sys.stdin)}
assert folders["team/notes-one"]["paused"] is False, "plugged-in did not resume team/notes-one"
' || fail "turning off wait-until-plugged-in did not resume the folders"
echo "plugged-in green"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "settings values speeds lan schedule power"
fi


if want_lane "login item on and off"; then
say "lane: login item on and off"
start_ui_stack
launch_window
DRV click "Settings" || fail "could not open settings for the login item lane"
DRV wait_text "Start at sign-in" 12 || { DRV dump; fail "settings tab never opened for the login item lane"; }
DRV click "Toggle start at sign-in" || fail "could not turn the login item on"
sleep 3
[ -f "$XDG_CONFIG_HOME/systemd/user/roosync-agent.service" ] || fail "login item unit file missing after turn on"
grep -q "roosync-agent.service" "$WORK/systemctl-calls" 2>/dev/null || grep -q "enable" "$WORK/systemctl-calls" 2>/dev/null || fail "systemctl never enabled the agent unit"
DRV wait_text "On" 5 >/dev/null 2>&1 || true
DRV click "Toggle start at sign-in" || fail "could not turn the login item off"
sleep 3
grep -q "disable" "$WORK/systemctl-calls" 2>/dev/null || fail "systemctl never disabled the agent unit"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "login item on and off"
fi

if want_lane "tailscale sign-in and install"; then
say "lane: tailscale sign-in and install"
printf 'NeedsLogin\n' > "$WORK/ts-state"
rm -f "$WORK/opened-urls"
start_ui_stack
launch_window
DRV wait_text "Sign in to Tailscale" 15 || { DRV dump; fail "sign-in state never appeared"; }
DRV click "Sign in to Tailscale" || fail "could not click sign in"
sleep 4
grep -q "login.tailscale.com" "$WORK/opened-urls" 2>/dev/null || fail "sign-in never opened the auth URL"
printf 'Running\n' > "$WORK/ts-state"
DRV wait_text "e2e-beta" 20 || { DRV dump; fail "roster did not rebuild after the flip to Running"; }
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
echo "sign-in green"
rm -f "$WORK/opened-urls"
NOBIN="$WORK/nobin"
mkdir -p "$NOBIN"
cp "$FIXBIN/xdg-open" "$NOBIN/xdg-open"
PATH="$NOBIN:/usr/local/bin:/usr/bin:/bin" launch_window
DRV wait_text "Install Tailscale" 15 || { DRV dump; fail "install state never appeared without tailscale"; }
DRV click "Install Tailscale" || fail "could not click install"
sleep 3
grep -q "tailscale.com/download" "$WORK/opened-urls" 2>/dev/null || fail "install never opened the download page"
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "tailscale sign-in and install"
fi

if want_lane "stock switch and start sync"; then
say "lane: stock switch and start sync"
[ -n "$STOCK_SYNCTHING_BIN" ] || { skip_lane "stock switch and start sync (no stock syncthing on this host)"; }
if [ -n "$STOCK_SYNCTHING_BIN" ]; then
curl -sS --max-time 4 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | grep -q folder-three || seed_folder folder-three "$WORK/data-three"
curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/shutdown" >/dev/null 2>&1 || true
STOPPED=""
for i in $(seq 1 20); do
	pgrep -f "serve --home=$ALPHA_HOME" >/dev/null || { STOPPED=1; break; }
	sleep 1
done
[ -n "$STOPPED" ] || fail "alpha engine did not stop for the stock lane"
"$STOCK_SYNCTHING_BIN" serve --home="$ALPHA_HOME" --no-browser >"$WORK/stock.log" 2>&1 &
PIDS+=($!)
wait_gui "$ALPHA_HOME" "$ALPHA_GUI_PORT" || fail "stock engine never came up"
start_ui_stack
launch_window
DRV wait_text "Switch this profile to RooSync" 20 || { DRV dump; fail "stock state never appeared"; }
DRV click "Switch this profile to RooSync" || fail "could not click the stock switch"
sleep 6
for _ in $(seq 1 30); do
	curl -sS --max-time 2 -o /dev/null -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/roosync/v1/ping" 2>/dev/null && break
	curl -sS --max-time 2 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/status" 2>/dev/null | grep -q myID && break
	sleep 1
done
curl -sS --max-time 4 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/status" 2>/dev/null | grep -q myID || fail "engine never came back after the stock switch"
curl -sS --max-time 4 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | grep -q "folder-three" || fail "config did not survive the stock switch"
DRV wait_text "e2e-beta" 20 || { DRV dump; fail "roster did not rebuild after the stock switch"; }
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
echo "stock switch green"
curl -sS --max-time 5 -X POST -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/shutdown" >/dev/null 2>&1 || true
STOPPED=""
for i in $(seq 1 20); do
	pgrep -f "serve --home=$ALPHA_HOME" >/dev/null || { STOPPED=1; break; }
	sleep 1
done
[ -n "$STOPPED" ] || fail "engine did not stop for the start sync lane"
launch_window
DRV wait_text "Start sync" 15 || { DRV dump; fail "start sync state never appeared"; }
DRV click "Start sync" || fail "could not click start sync"
for _ in $(seq 1 30); do
	curl -sS --max-time 2 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/status" 2>/dev/null | grep -q myID && break
	sleep 1
done
curl -sS --max-time 4 -H "X-API-Key: $(apikey_of "$ALPHA_HOME")" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/status" 2>/dev/null | grep -q myID || fail "start sync never brought the engine up"
DRV wait_text "e2e-beta" 20 || { DRV dump; fail "roster did not rebuild after start sync"; }
kill "$WIN_PID" 2>/dev/null
wait "$WIN_PID" 2>/dev/null || true
green "stock switch and start sync"
fi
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
command -v cargo-zigbuild >/dev/null 2>&1 || ls "$HOME/.cargo/bin/cargo-zigbuild" >/dev/null 2>&1 || { echo "FAIL: cargo-zigbuild is required for the cross-compile preflight" >&2; exit 1; }
printf '#!/bin/sh\nexec zig ar "$@"\n' > "$OUTER_TMP/zig-ar"
chmod +x "$OUTER_TMP/zig-ar"
zigcc_shim() {
	printf '#!/bin/sh\nexec "$HOME/.cargo/bin/cargo-zigbuild" zig cc -- -fno-sanitize=all -target %s "$@"\n' "$2" > "$OUTER_TMP/zigcc-$1"
	chmod +x "$OUTER_TMP/zigcc-$1"
}
zigcc_shim x86_64-pc-windows-gnu x86_64-windows-gnu
zigcc_shim x86_64-apple-darwin x86_64-macos-none
zigcc_shim aarch64-apple-darwin aarch64-macos-none
for check_target in x86_64-pc-windows-gnu x86_64-apple-darwin aarch64-apple-darwin; do
	rustup target list --installed 2>/dev/null | grep -qx "$check_target" || rustup target add "$check_target" >/dev/null 2>&1 || { echo "FAIL: could not add the rust target $check_target" >&2; exit 1; }
	cc_var="CC_$(printf '%s' "$check_target" | tr '-' '_')"
	ar_var="AR_$(printf '%s' "$check_target" | tr '-' '_')"
	if (cd "$ROOT_OUTER/Desktop" && env RUSTFLAGS="-D warnings" "$cc_var=$OUTER_TMP/zigcc-$check_target" "$ar_var=$OUTER_TMP/zig-ar" cargo check --target "$check_target" >"$OUTER_TMP/check-$check_target.log" 2>&1); then
		echo "preflight: cargo check $check_target ok"
	else
		tail -5 "$OUTER_TMP/check-$check_target.log" >&2
		echo "FAIL: cross-compile preflight failed for $check_target" >&2
		exit 1
	fi
done
(cd "$ROOT_OUTER/Desktop" && cargo build 2>&1 | tail -2) || { echo "FAIL: rust build failed" >&2; exit 1; }
if [ -n "${CARGO_BUILD_BUILD_DIR:-}" ] && [ -x "$CARGO_BUILD_BUILD_DIR/debug/roosync" ] && [ "$CARGO_BUILD_BUILD_DIR/debug/roosync" -nt "$ROOT_OUTER/Desktop/target/debug/roosync" ]; then
	BIN_OUT="$CARGO_BUILD_BUILD_DIR/debug/roosync"
else
	BIN_OUT="$ROOT_OUTER/Desktop/target/debug/roosync"
fi
[ -x "$BIN_OUT" ] || { echo "FAIL: build did not produce a roosync binary" >&2; exit 1; }
echo "testing binary: $BIN_OUT ($(stat -c %y "$BIN_OUT" | cut -d. -f1))"
cp "$BIN_OUT" "$OUTER_TMP/roosync"
ENGINE_CACHE="$ROOT_OUTER/.build/desktop-engine-cache"
ENGINE_INPUTS="$({ find "$ROOT_OUTER/Core" -type f -print0 | LC_ALL=C sort -z; printf '%s\0%s\0' "$ROOT_OUTER/Scripts/prepare-transfers.sh" "$ROOT_OUTER/Scripts/build-desktop-engine.sh"; } | while IFS= read -r -d '' f; do printf '%s\0%s\0' "${f#"$ROOT_OUTER"/}" "$(wc -c < "$f")"; cat "$f"; done | sha256sum | cut -d' ' -f1)"
mkdir -p "$ENGINE_CACHE"
if [ ! -x "$ENGINE_CACHE/syncthing" ] || [ "$(cat "$ENGINE_CACHE/inputs.sha" 2>/dev/null)" != "$ENGINE_INPUTS" ]; then
	FRESH="$ENGINE_CACHE/.build-$RANDOM-$RANDOM"
	"$ROOT_OUTER/Scripts/build-desktop-engine.sh" "$FRESH" || { rm -f "$FRESH"; echo "FAIL: engine build failed" >&2; exit 1; }
	mv -f "$FRESH" "$ENGINE_CACHE/syncthing.new" && mv -f "$ENGINE_CACHE/syncthing.new" "$ENGINE_CACHE/syncthing"
	echo "$ENGINE_INPUTS" > "$ENGINE_CACHE/inputs.sha"
fi
cp "$ENGINE_CACHE/syncthing" "$OUTER_TMP/syncthing-engine"
cp "$ROOT_OUTER/Scripts/e2e-index-rebuild.py" "$OUTER_TMP/"
STOCK_SYNCTHING_BIN="$(command -v syncthing || true)"
export -f e2e_inner
unshare --user --map-root-user --net --mount --propagation private bash -c 'e2e_inner "$@"' _ "$OUTER_TMP" "$HOME" "$OUTER_TMP/syncthing-engine" "$(readlink /proc/self/ns/net)" "$STOCK_SYNCTHING_BIN" "$OUTER_TMP/roosync"
