#!/usr/bin/env bash
set -euo pipefail

e2e_inner() {
set -euo pipefail
OUTER_TMP="$1"
HOST_HOME="$2"
SYNCTHING_BIN="$3"
ORIGINAL_NETNS="$4"
STOCK_SYNCTHING_BIN="$5"

if [ "$(readlink /proc/self/ns/net)" = "$ORIGINAL_NETNS" ]; then
	echo "FAIL: still in the host network namespace; refusing to touch networking" >&2
	exit 1
fi

RUN_ID="${RUN_ID:-$(date +%s)-$$}"
WORK="$(mktemp -d /tmp/roosync-desktop-e2e-$RUN_ID-XXXX)"
EVIDENCE="${EVIDENCE_DIR:-/tmp/roosync-e2e-evidence/desktop-$RUN_ID}"
mkdir -p "$EVIDENCE" "$WORK/home" "$WORK/home/data-browse"
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home/.config" XDG_DATA_HOME="$WORK/home/.local/share"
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
ip addr add "$SELF_TS_IP/32" dev lo || { echo "FAIL: cannot add fixture address $SELF_TS_IP" >&2; exit 1; }
ip addr add "$BETA_IP/32" dev lo || { echo "FAIL: cannot add fixture address $BETA_IP" >&2; exit 1; }
ip addr add "$SELF_TS_IP6/128" dev lo || { echo "FAIL: cannot add fixture address $SELF_TS_IP6" >&2; exit 1; }
ip addr add "$BETA_IP6/128" dev lo || { echo "FAIL: cannot add fixture address $BETA_IP6" >&2; exit 1; }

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

TSLESSBIN="$WORK/tslessbin"
mkdir -p "$TSLESSBIN"
cp "$FIXBIN/xdg-open" "$TSLESSBIN/xdg-open"
ln -s /usr/bin/zenity "$TSLESSBIN/zenity"
ln -s /usr/bin/bash "$TSLESSBIN/bash"
ln -s /usr/bin/cat "$TSLESSBIN/cat"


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

ALPHA_HOME="$WORK/alpha"
BETA_HOME="$WORK/beta"
say "generating disposable homes"
make_home "$ALPHA_HOME" "$ALPHA_GUI_PORT" "tcp://:0"
make_home "$BETA_HOME" "$BETA_GUI_PORT" "tcp://[$BETA_IP6]:22000"

DAEMON_CWD="$WORK/home"
mkdir -p "$DAEMON_CWD"
(cd "$DAEMON_CWD" && exec "$SYNCTHING_BIN" serve --home="$ALPHA_HOME" --no-browser) >"$WORK/alpha.log" 2>&1 &
PIDS+=($!)
"$SYNCTHING_BIN" serve --home="$BETA_HOME" --no-browser >"$WORK/beta.log" 2>&1 &
PIDS+=($!)

apikey_of() { grep -oPm1 '(?<=<apikey>)[^<]+' "$1/config.xml"; }
curlconf() {
	printf 'header = "X-API-Key: %s"\n-s\n-f\n' "$2" > "$1"
}
ALPHA_KEY="$(apikey_of "$ALPHA_HOME")"
BETA_KEY="$(apikey_of "$BETA_HOME")"
curlconf "$WORK/alpha.curlrc" "$ALPHA_KEY"
curlconf "$WORK/beta.curlrc" "$BETA_KEY"

wait_gui() {
	local port=$1 rc=$2
	for _ in $(seq 1 60); do
		if curl --config "$rc" "http://127.0.0.1:$port/rest/system/status" >/dev/null 2>&1; then return 0; fi
		sleep 0.5
	done
	return 1
}
say "waiting for GUIs"
wait_gui "$ALPHA_GUI_PORT" "$WORK/alpha.curlrc" || fail "alpha GUI never came up"
wait_gui "$BETA_GUI_PORT" "$WORK/beta.curlrc" || fail "beta GUI never came up"
BETA_ID="$(curl --config "$WORK/beta.curlrc" "http://127.0.0.1:$BETA_GUI_PORT/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
echo "beta id: $BETA_ID"

seed_folder() {
	local id=$1 path=$2
	mkdir -p "$path"
	curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
		"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" \
		-d "{\"id\":\"$id\",\"label\":\"$id\",\"path\":\"$path\",\"devices\":[]}" >/dev/null
}
seed_folder "team/notes-one" "$WORK/data-one"
seed_folder "folder-three" "$WORK/data-three"
seed_folder "folder-two" "$WORK/data-two"

cp "$OUTER_TMP/roosync-pair" "$WORK/roosync-pair"
cp "$SYNCTHING_BIN" "$WORK/roosync-engine"
chmod +x "$WORK/roosync-pair" "$WORK/roosync-engine"

DBUS_OUT="$(dbus-daemon --session --print-address=1 --print-pid=1 --fork 2>/dev/null || true)"
DBUS_ADDR="$(printf '%s\n' "$DBUS_OUT" | head -1)"
DBUS_PID="$(printf '%s\n' "$DBUS_OUT" | tail -1)"
[ -n "$DBUS_ADDR" ] || fail "could not start a private dbus session for the file picker fixture"
PIDS+=("$DBUS_PID")

Xvfb -displayfd 3 -screen 0 1280x900x24 3>"$WORK/displaynum" >"$WORK/xvfb.log" 2>&1 &
XVFB_PID=$!
PIDS+=($!)
for _ in $(seq 1 20); do [ -s "$WORK/displaynum" ] && break; sleep 0.3; done
[ -s "$WORK/displaynum" ] || fail "Xvfb did not report a display number"
export DISPLAY=":$(tr -d '[:space:]' < "$WORK/displaynum")"
export DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR"
echo "xvfb display: $DISPLAY"

/usr/lib/at-spi-bus-launcher --launch-immediately >/dev/null 2>&1 &
PIDS+=($!)
sleep 1

cat > "$WORK/pick-row.py" <<'PICKEOF'
import sys, time, subprocess, gi
gi.require_version('Atspi', '2.0')
from gi.repository import Atspi

def xdo(*args):
    subprocess.run(["xdotool"] + list(args), check=False,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

def zenity_window(title):
    desktop = Atspi.get_desktop(0)
    for i in range(desktop.get_child_count()):
        app = desktop.get_child_at_index(i)
        if (app.get_name() or "") != "zenity":
            continue
        for j in range(app.get_child_count()):
            win = app.get_child_at_index(j)
            try:
                if (win.get_name() or "") == title:
                    return win
            except Exception:
                pass
    return None

def walk(acc):
    yield acc
    for k in range(acc.get_child_count()):
        c = acc.get_child_at_index(k)
        if c is not None:
            yield from walk(c)

def rows_of(win):
    rows = []
    try:
        for acc in walk(win):
            try:
                if acc.get_role_name() == "table row" and acc.get_name():
                    rows.append(acc)
            except Exception:
                pass
    except Exception:
        pass
    return rows

def focused_row(win):
    for acc in rows_of(win):
        try:
            if acc.get_state_set().contains(Atspi.StateType.FOCUSED):
                return acc.get_name() or ""
        except Exception:
            pass
    return None

def checked_rows(win):
    out = []
    for acc in rows_of(win):
        try:
            for sub in walk(acc):
                if sub.get_role_name() == "check box" and sub.get_state_set().contains(Atspi.StateType.CHECKED):
                    out.append(acc.get_name() or "")
                    break
        except Exception:
            pass
    return out

title, text = sys.argv[1], sys.argv[2]

win = None
for _ in range(40):
    win = zenity_window(title)
    if win is not None:
        break
    time.sleep(0.25)
if win is None:
    print("no zenity window titled", title, file=sys.stderr)
    sys.exit(1)

wids = subprocess.run(["xdotool", "search", "--name", title], capture_output=True, text=True).stdout.split()
if wids:
    xdo("windowactivate", "--sync", wids[0])
time.sleep(0.4)

for _ in range(40):
    xdo("key", "Up")
    time.sleep(0.05)
time.sleep(0.3)

target = None
for _ in range(60):
    rows = rows_of(win)
    names = []
    for r in rows:
        try:
            names.append(r.get_name() or "")
        except Exception:
            names.append("")
    matches = [n for n in names if n.startswith(text)]
    if not matches:
        print("no row starts with", text, "- rows:", names, file=sys.stderr)
        sys.exit(1)
    cur = focused_row(win)
    if cur and cur.startswith(text):
        target = cur
        break
    xdo("key", "Down")
    time.sleep(0.12)

if target is None:
    print("could not focus a row matching", text, file=sys.stderr)
    sys.exit(1)

def has_checkboxes(win):
    for acc in rows_of(win):
        try:
            for sub in walk(acc):
                if sub.get_role_name() == "check box":
                    return True
        except Exception:
            pass
    return False

if has_checkboxes(win):
    xdo("key", "Return")
    time.sleep(0.4)
    if target not in checked_rows(win):
        xdo("key", "Return")
        time.sleep(0.4)
    if target not in checked_rows(win):
        print("row did not check:", target, file=sys.stderr)
        sys.exit(1)
else:
    selected = False
    for acc in rows_of(win):
        try:
            if (acc.get_name() or "").startswith(text) and acc.get_state_set().contains(Atspi.StateType.SELECTED):
                selected = True
                break
        except Exception:
            pass
    if not selected:
        xdo("key", "Down")
        time.sleep(0.2)
        xdo("key", "Up")
        time.sleep(0.3)
sys.exit(0)
PICKEOF

shot() { import -window root "$EVIDENCE/$1" 2>/dev/null || true; }

PAIR_PID=""
pick_row() {
	local title=$1 text=$2
	python3 "$WORK/pick-row.py" "$title" "$text" || return 1
	sleep 0.5
	click_frac "$title" 71 87
	sleep 1
}

dismiss_share_prompts() {
	local quiet=0
	for _ in $(seq 1 40); do
		if xdotool search --name "Choose folders" >/dev/null 2>&1; then
			keys "Choose folders" Escape
			quiet=0
			sleep 1.5
		else
			quiet=$((quiet + 1))
			[ "$quiet" -ge 4 ] && return 0
			sleep 0.75
		fi
	done
	! xdotool search --name "Choose folders" >/dev/null 2>&1
}

run_pair() {
	env -i HOME="$WORK/home" LANG=C.UTF-8 PATH="${PAIR_PATH:-${PAIR_FIXBIN:-$FIXBIN}:$HOST_HOME/.local/bin:/usr/bin:/bin}" DISPLAY="$DISPLAY" \
		DBUS_SESSION_BUS_ADDRESS="$DBUS_ADDR" \
		STHOMEDIR="${PAIR_STHOME:-$ALPHA_HOME}" XDG_CONFIG_HOME="${PAIR_XDG:-$WORK/home/.config}" ROOSYNC_POWER_ROOT="${PAIR_POWER_ROOT:-}" "$WORK/roosync-pair" "$@" >"$WORK/pair-out.log" 2>&1 &
	PAIR_PID=$!
	PIDS+=($!)
}

window_wait() {
	for _ in $(seq 1 60); do
		if xdotool search --name "$1" >/dev/null 2>&1; then return 0; fi
		sleep 0.5
	done
	return 1
}

click_frac() {
	local title=$1 fx=$2 fy=$3
	local wid
	wid=$(xdotool search --name "$title" 2>/dev/null | head -1) || return 1
	[ -n "$wid" ] || return 1
	xdotool windowactivate --sync "$wid" 2>/dev/null || true
	local geo x y w h
	geo=$(xdotool getwindowgeometry "$wid")
	x=$(echo "$geo" | sed -n 's/.*Position: \([0-9-]*\),.*/\1/p')
	y=$(echo "$geo" | sed -n 's/.*Position: [0-9-]*,\([0-9-]*\).*/\1/p')
	w=$(echo "$geo" | sed -n 's/.*Geometry: \([0-9]*\)x.*/\1/p')
	h=$(echo "$geo" | sed -n 's/.*Geometry: [0-9]*x\([0-9]*\).*/\1/p')
	local cx=$((x + w * fx / 100)) cy=$((y + h * fy / 100))
	xdotool mousemove "$cx" "$cy" click 1 || true
	return 0
}

click_off() {
	local title=$1 xo=$2 yo=$3
	local wid
	wid=$(xdotool search --name "$title" 2>/dev/null | head -1) || return 1
	[ -n "$wid" ] || return 1
	xdotool windowactivate --sync "$wid" 2>/dev/null || true
	local geo x y w h
	geo=$(xdotool getwindowgeometry "$wid")
	x=$(echo "$geo" | sed -n 's/.*Position: \([0-9-]*\),.*/\1/p')
	y=$(echo "$geo" | sed -n 's/.*Position: [0-9-]*,\([0-9-]*\).*/\1/p')
	w=$(echo "$geo" | sed -n 's/.*Geometry: \([0-9]*\)x.*/\1/p')
	h=$(echo "$geo" | sed -n 's/.*Geometry: [0-9]*x\([0-9]*\).*/\1/p')
	local cx cy
	if [ "$xo" -lt 0 ]; then cx=$((x + w + xo)); else cx=$((x + xo)); fi
	if [ "$yo" -lt 0 ]; then cy=$((y + h + yo)); else cy=$((y + yo)); fi
	xdotool mousemove "$cx" "$cy" click 1 || true
	return 0
}

keys() {
	xdotool search --name "$1" windowactivate --sync 2>/dev/null || true
	local title=$1
	shift
	for key in "$@"; do xdotool key "$key" 2>/dev/null || true; sleep 0.4; done
	return 0
}

dismiss_roster() {
	if xdotool search --name "Choose devices" >/dev/null 2>&1; then
		keys "Choose devices" Escape
		sleep 1
	fi
}

say "TEST positive: roster -> beta -> connect -> share folder-one"
run_pair
sleep 2
window_wait "Choose devices" || { cat "$WORK/pair-out.log"; fail "roster dialog never appeared"; }
shot 01-roster.png
click_frac "Choose devices" 6 35
sleep 1
click_frac "Choose devices" 71 87
sleep 5
shot 02-after-roster-continue.png
window_wait "Connect with this device" || { cp "$WORK/pair-out.log" "$EVIDENCE/pair-out.log" 2>/dev/null; cat "$WORK/pair-out.log"; fail "no connect review dialog (resolution failed?)"; }
shot 03-review.png
click_frac "Connect with this device" 78 89
sleep 3
window_wait "Choose folders" || { cat "$WORK/pair-out.log"; fail "no folder picker after connect"; }
shot 04-folders.png
click_frac "Choose folders" 6 32
sleep 1
click_frac "Choose folders" 6 32
sleep 1
click_frac "Choose folders" 6 45
sleep 1
click_frac "Choose folders" 71 87
sleep 2
window_wait "Share folders" || { shot 05-no-share-question.png; fail "explicit share question never appeared"; }
shot 05-share-question.png
click_frac "Share folders" 78 89
sleep 3
shot 06-after-share.png
if xdotool search --name "RooSync Pairing" >/dev/null 2>&1; then
	keys "RooSync Pairing" Return
	sleep 1
fi
dismiss_roster

say "verifying alpha config"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" > "$EVIDENCE/devices.json"
python3 - "$BETA_ID" "$BETA_IP6" "22000" "$EVIDENCE/devices.json" <<'PYEOF' || fail "device pin verification failed"
import json, sys
beta, ip6, port = sys.argv[1], sys.argv[2], sys.argv[3]
devices = json.load(open(sys.argv[4]))
match = [d for d in devices if d["deviceID"] == beta]
assert len(match) == 1, f"expected exactly one beta device, got {len(match)}"
d = match[0]
assert d["addresses"] == [f"tcp://[{ip6}]:{port}"], f"addresses: {d['addresses']}"
assert d["allowedNetworks"] == [f"{ip6}/128"], f"networks: {d['allowedNetworks']}"
assert d["autoAcceptFolders"] is False
assert d["introducer"] is False
print("device pin exact: green")
PYEOF

curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$EVIDENCE/folders.json"
python3 - "$BETA_ID" "$EVIDENCE/folders.json" <<'PYEOF' || fail "folder sharing verification failed"
import json, sys
beta = sys.argv[1]
folders = {f["id"]: f for f in json.load(open(sys.argv[2]))}
assert "team/notes-one" in folders, f"slash folder missing: {sorted(folders)}"
assert "folder-two" in folders, f"folder-two missing: {sorted(folders)}"
ids1 = [d["deviceID"] for d in folders["team/notes-one"]["devices"]]
ids2 = [d["deviceID"] for d in folders["folder-two"]["devices"]]
assert beta in ids1, f"team/notes-one missing beta: {ids1}"
assert len([x for x in ids1 if x == beta]) == 1, f"team/notes-one duplicates beta: {ids1}"
assert beta not in ids2, f"folder-two must stay unshared with beta: {ids2}"
ids3 = [d["deviceID"] for d in folders["folder-three"]["devices"]]
assert beta not in ids3, f"folder-three must stay unshared with beta: {ids3}"
print("folder sharing exact: green")
PYEOF


say "TEST encryption: untrusted peer, cancel leaves nothing, password saves encrypted membership"
curl --config "$WORK/alpha.curlrc" -X PATCH -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" \
	-d '{"untrusted": true}' >/dev/null || fail "could not mark beta untrusted"

run_pair
sleep 2
window_wait "Choose devices" || fail "roster did not reopen for the encryption run"
click_frac "Choose devices" 6 35
sleep 1
click_frac "Choose devices" 71 87
sleep 3
window_wait "Choose folders" || fail "folder picker missing in the encryption run"
click_frac "Choose folders" 6 38
sleep 1
click_frac "Choose folders" 71 87
sleep 2
window_wait "Share folders" || fail "share question missing in the encryption run"
click_frac "Share folders" 78 89
sleep 2
window_wait "Encrypted share" || fail "password prompt never appeared for the untrusted peer"
shot 08-password-prompt.png
keys "Encrypted share" Escape
sleep 2
dismiss_roster
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-after-cancel.json"
python3 - "$BETA_ID" "$WORK/folders-after-cancel.json" <<'INNEREOF' || fail "password cancel still mutated folders"
import json, sys
beta = sys.argv[1]
folders = {f["id"]: f for f in json.load(open(sys.argv[2]))}
ids2 = [d["deviceID"] for d in folders["folder-two"]["devices"]]
assert beta not in ids2, f"folder-two must stay unshared after password cancel: {ids2}"
print("password cancel writes nothing: green")
INNEREOF

run_pair
sleep 2
window_wait "Choose devices" || fail "roster did not reopen for the encrypted share"
click_frac "Choose devices" 6 35
sleep 1
click_frac "Choose devices" 71 87
sleep 3
window_wait "Choose folders" || fail "folder picker missing for the encrypted share"
click_frac "Choose folders" 6 38
sleep 1
click_frac "Choose folders" 71 87
sleep 2
window_wait "Share folders" || fail "share question missing for the encrypted share"
click_frac "Share folders" 78 89
sleep 2
window_wait "Encrypted share" || fail "password prompt never appeared for the encrypted share"
xdotool search --name "Encrypted share" windowactivate --sync 2>/dev/null || true
xdotool type --delay 60 "e2e-synthetic-test-value" || true
xdotool key Return || true
sleep 3
shot 09-after-encrypted-share.png
if xdotool search --name "RooSync Pairing" >/dev/null 2>&1; then
	keys "RooSync Pairing" Return
	sleep 1
fi
dismiss_roster
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-live-encryption.json"
python3 - "$WORK/folders-live-encryption.json" <<'INNEREOF' > "$EVIDENCE/folders-after-encryption.json"
import json, sys
folders = json.load(open(sys.argv[1]))
for f in folders:
    for d in f.get("devices", []):
        if d.get("encryptionPassword"):
            d["encryptionPassword"] = "<redacted>"
json.dump(folders, sys.stdout)
INNEREOF
python3 - "$BETA_ID" "$WORK/folders-live-encryption.json" <<'INNEREOF' || fail "encrypted membership verification failed"
import json, sys
beta = sys.argv[1]
folders = {f["id"]: f for f in json.load(open(sys.argv[2]))}
entries = [d for d in folders["folder-two"]["devices"] if d["deviceID"] == beta]
assert len(entries) == 1, "expected exactly one membership for beta in folder-two"
assert entries[0].get("encryptionPassword") == "e2e-synthetic-test-value", "the stored encryption password is not the exact synthetic fixture value"
print("encrypted membership saved: green")
INNEREOF

say "TEST negative: explicit launch, cancel at review, no mutation"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" | sha256sum > "$WORK/before.sha"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | sha256sum > "$WORK/before-folders.sha"
run_pair
sleep 2
window_wait "Choose devices" || fail "roster did not reopen for the negative run"
click_frac "Choose devices" 6 35
sleep 1
click_frac "Choose devices" 71 87
sleep 4
window_wait "Choose folders" || fail "folder picker missing in the negative run; cannot cancel what never appeared"
click_frac "Choose folders" 6 32
sleep 1
shot 07-negative-picker.png
click_frac "Choose folders" 20 87
sleep 2
dismiss_roster
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" | sha256sum > "$WORK/after.sha"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | sha256sum > "$WORK/after-folders.sha"
diff "$WORK/before.sha" "$WORK/after.sha" >/dev/null || fail "devices mutated despite cancel"
diff "$WORK/before-folders.sha" "$WORK/after-folders.sha" >/dev/null || fail "folders mutated despite cancel"
echo "cancel leaves config untouched: green"

say "TEST browse: picking the on-disk alias of a tilde folder reuses the configured folder"
curl --config "$WORK/alpha.curlrc" -X PATCH -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" \
	-d '{"untrusted": false}' >/dev/null || fail "could not restore beta trust for the browse lane"
mkdir -p "$WORK/home/data-browse"
curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" \
	-d '{"id":"browse-folder","label":"browse-folder","path":"~/data-browse","devices":[]}' >/dev/null || fail "could not seed the browse fixture folder"

run_pair
sleep 2
window_wait "Choose devices" || fail "roster did not reopen for the browse run"
click_frac "Choose devices" 6 35
sleep 1
click_frac "Choose devices" 71 87
sleep 3
window_wait "Choose folders" || fail "folder picker missing for the browse run"
shot 10-browse-picker.png
click_frac "Choose folders" 6 56
sleep 1
click_frac "Choose folders" 71 87
sleep 3
window_wait "Choose a folder to share" || fail "native directory picker never appeared"
shot 11-browse-native-picker.png
click_off "Choose a folder to share" 45 50
sleep 2
shot 11b-browse-home-view.png
click_off "Choose a folder to share" 200 84
sleep 1
click_off "Choose a folder to share" -60 -25
sleep 3
window_wait "Choose folders" || fail "folder picker did not return after the browse selection"
shot 12-browse-restaged.png
click_frac "Choose folders" 71 87
sleep 2
window_wait "Share folders" || fail "share question missing for the browse reuse"
click_frac "Share folders" 78 89
sleep 3
if xdotool search --name "RooSync Pairing" >/dev/null 2>&1; then
	keys "RooSync Pairing" Return
	sleep 1
fi
dismiss_roster
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-after-browse.json"
python3 - "$BETA_ID" "$WORK/folders-after-browse.json" <<'INNEREOF' || fail "browse reuse verification failed"
import json, sys
beta = sys.argv[1]
folders = {f["id"]: f for f in json.load(open(sys.argv[2]))}
target = folders.get("browse-folder")
assert target is not None, f"browse-folder missing: {sorted(folders)}"
assert target["path"] == "~/data-browse", f"the configured raw path was rewritten: {target['path']}"
ids = [d["deviceID"] for d in target["devices"]]
assert ids.count(beta) == 1, f"browse-folder must hold beta exactly once: {ids}"
duplicates = [f for f in folders.values() if f["id"] != "browse-folder" and f["path"].endswith("data-browse")]
assert not duplicates, f"a duplicate folder was created for the browsed path: {[f['id'] for f in duplicates]}"
print("browse alias reuses configured folder: green")
INNEREOF

say "TEST browse relative: folder path relative to the daemon cwd reuses by daemon-side resolution"
mkdir -p "$DAEMON_CWD/data-rel"
curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" \
	-d '{"id":"browse-rel","label":"browse-rel","path":"data-rel","devices":[]}' >/dev/null || fail "could not seed the relative browse fixture folder"
sleep 2
RESOLVED=$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/roosync/v1/folders" | python3 -c 'import json,sys; print([f["resolvedPath"] for f in json.load(sys.stdin) if f["id"]=="browse-rel"][0])')
[ "$RESOLVED" = "$DAEMON_CWD/data-rel" ] || fail "daemon-side resolution drifts from the daemon cwd: $RESOLVED"

run_pair
sleep 2
window_wait "Choose devices" || fail "roster did not reopen for the relative browse run"
click_frac "Choose devices" 6 35
sleep 1
click_frac "Choose devices" 71 87
sleep 3
window_wait "Choose folders" || fail "folder picker missing for the relative browse run"
shot 16a-browse-rel-picker.png
click_frac "Choose folders" 6 57
sleep 1
click_frac "Choose folders" 71 87
sleep 3
window_wait "Choose a folder to share" || fail "native directory picker never appeared for the relative browse"
click_off "Choose a folder to share" 45 50
sleep 2
shot 16b-browse-rel-native-picker.png
click_off "Choose a folder to share" 200 134
sleep 1
click_off "Choose a folder to share" -60 -25
sleep 3
window_wait "Choose folders" || fail "folder picker did not return after the relative browse selection"
shot 16-browse-rel-restaged.png
click_frac "Choose folders" 71 87
sleep 2
window_wait "Share folders" || fail "share question missing for the relative browse reuse"
click_frac "Share folders" 78 89
sleep 3
if xdotool search --name "RooSync Pairing" >/dev/null 2>&1; then
	keys "RooSync Pairing" Return
	sleep 1
fi
dismiss_roster
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-after-rel-browse.json"
python3 - "$BETA_ID" "$WORK/folders-after-rel-browse.json" <<'INNEREOF' || fail "relative browse reuse verification failed"
import json, sys
beta = sys.argv[1]
folders = {f["id"]: f for f in json.load(open(sys.argv[2]))}
target = folders.get("browse-rel")
assert target is not None, f"browse-rel missing: {sorted(folders)}"
assert target["path"] == "data-rel", f"the raw relative path was rewritten: {target['path']}"
ids = [d["deviceID"] for d in target["devices"]]
assert ids.count(beta) == 1, f"browse-rel must hold beta exactly once: {ids}"
duplicates = [f for f in folders.values() if f["id"] != "browse-rel" and f["path"].endswith("data-rel")]
assert not duplicates, f"a duplicate folder was created for the relative pick: {[f['id'] for f in duplicates]}"
print("browse relative cwd reuses configured folder: green")
INNEREOF

say "TEST transactions: custom defaults never leak into existing shares, slash ID exact"
GAMMA_HOME="$WORK/gamma"
"$SYNCTHING_BIN" generate --home="$GAMMA_HOME" >/dev/null 2>&1
GAMMA_ID="$(grep -oPm1 '(?<=<device id=")[^"]+' "$GAMMA_HOME/config.xml" | head -1)"
curl --config "$WORK/alpha.curlrc" -X PUT -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/defaults/folder" \
	-d '{"type":"sendreceive","filesystemType":"basic","devices":[{"deviceID":"'"$GAMMA_ID"'","encryptionPassword":"defaults-must-never-leak"}],"versioning":{"type":"simple","params":{"keep":"3"},"cleanupIntervalS":3600}}' >/dev/null || fail "could not poison the folder defaults fixture"
mkdir -p "$WORK/data-notes-two"
curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" \
	-d '{"deviceID":"'"$GAMMA_ID"'","name":"gamma","untrusted":true,"addresses":["dynamic"]}' >/dev/null || fail "could not seed the gamma fixture device"
curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" \
	-d '{"id":"team/notes-two","label":"team/notes-two","path":"'"$WORK/data-notes-two"'","type":"sendreceive","versioning":{"type":"staggered","params":{"cleanoutDays":"14","versionsPath":".stversionsx"}},"devices":[{"deviceID":"'"$GAMMA_ID"'","encryptionPassword":"pre-existing-member-secret"}]}' >/dev/null || fail "could not seed the custom slash fixture folder"
curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/roosync/v1/share" \
	-d '{"deviceID":"'"$BETA_ID"'","folderID":"team/notes-two","expectedPath":"'"$WORK/data-notes-two"'","expectedUntrusted":false}' > "$WORK/share-slash.json" || fail "the slash folder share through the extension failed"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-after-slash.json"
python3 - "$BETA_ID" "$GAMMA_ID" "$WORK/folders-after-slash.json" <<'INNEREOF' || fail "slash transaction verification failed"
import json, sys
beta, gamma = sys.argv[1], sys.argv[2]
folders = {f["id"]: f for f in json.load(open(sys.argv[3]))}
target = folders.get("team/notes-two")
assert target is not None, "team/notes-two missing"
assert target.get("versioning", {}).get("type") == "staggered", f"versioning rewritten: {target.get('versioning')}"
assert target["versioning"]["params"].get("cleanoutDays") == "14", f"versioning params rewritten: {target['versioning']}"
entries = {d["deviceID"]: d for d in target["devices"]}
assert beta in entries, f"beta membership missing: {sorted(entries)}"
assert not entries[beta].get("encryptionPassword"), "trusted peer must carry no encryption password"
assert entries.get(gamma, {}).get("encryptionPassword") == "pre-existing-member-secret", "the pre-existing member entry was rewritten"
assert len(entries) == 3, f"unexpected membership set: {sorted(entries)}"
print("slash custom-defaults transaction exact: green")
INNEREOF

say "TEST transactions: overlap edit orders keep both writes"
curl --config "$WORK/alpha.curlrc" -X PATCH -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" \
	-d '{"allowedNetworks": ["100.64.0.20/32"]}' >/dev/null || fail "could not open the beta restriction fixture"
python3 - "$ALPHA_GUI_PORT" "$WORK/alpha.curlrc" "$BETA_ID" <<'INNEREOF' || fail "device overlap transaction verification failed"
import http.client, json, re, sys, threading, time

port, beta = int(sys.argv[1]), sys.argv[3]
key = re.search(r'header = "X-API-Key: ([^"]+)"', open(sys.argv[2]).read()).group(1)

def patch_slow(path, body, hold, done):
    conn = http.client.HTTPConnection("127.0.0.1", port)
    conn.putrequest("PATCH", path)
    conn.putheader("X-API-Key", key)
    conn.putheader("Content-Type", "application/json")
    conn.putheader("Content-Length", str(len(body)))
    conn.endheaders()
    half = len(body) // 2
    conn.send(body[:half])
    hold.wait(15)
    conn.send(body[half:])
    response = conn.getresponse()
    response.read()
    done["status"] = response.status
    conn.close()

def roosync_post(path, payload):
    conn = http.client.HTTPConnection("127.0.0.1", port)
    conn.request("POST", path, json.dumps(payload), {"X-API-Key": key, "Content-Type": "application/json"})
    response = conn.getresponse()
    data = response.read()
    conn.close()
    return response.status, data

def get(path):
    conn = http.client.HTTPConnection("127.0.0.1", port)
    conn.request("GET", path, None, {"X-API-Key": key})
    response = conn.getresponse()
    data = json.loads(response.read())
    conn.close()
    return data

invite = "roosync://pair/v1?id=%s&endpoint=100.64.0.20%%3A22000" % beta
hold = threading.Event()
done = {}
body = json.dumps({"name": "overlap-name"}).encode()
worker = threading.Thread(target=patch_slow, args=("/rest/config/devices/" + beta, body, hold, done))
worker.start()
time.sleep(1.5)
status, data = roosync_post("/rest/roosync/v1/device", {"invite": invite, "allowIntroducer": False, "allowAutoAccept": False})
assert status == 200, f"roosync device write during overlap failed: {status}"
time.sleep(0.5)
hold.set()
worker.join(15)
assert done.get("status") == 200, f"overlapping PATCH failed: {done}"
device = get("/rest/config/devices/" + beta)
assert device["name"] == "overlap-name", f"the external PATCH edit was lost: {device['name']}"
assert device["addresses"] == ["tcp://100.64.0.20:22000"], f"the pairing pin was clobbered: {device['addresses']}"
assert device["allowedNetworks"] == ["100.64.0.20/32"], f"the network pin was clobbered: {device['allowedNetworks']}"

body = json.dumps({"name": "second-order"}).encode()
conn = http.client.HTTPConnection("127.0.0.1", port)
conn.request("PATCH", "/rest/config/devices/" + beta, body, {"X-API-Key": key, "Content-Type": "application/json"})
response = conn.getresponse()
response.read()
conn.close()
status, _ = roosync_post("/rest/roosync/v1/device", {"invite": invite, "allowIntroducer": False, "allowAutoAccept": False})
assert status == 200
device = get("/rest/config/devices/" + beta)
assert device["name"] == "second-order", f"sequential order lost the PATCH edit: {device['name']}"
assert device["addresses"] == ["tcp://100.64.0.20:22000"], "sequential order lost the pin"
print("device overlap both-orders transaction: green")
INNEREOF

python3 - "$ALPHA_GUI_PORT" "$WORK/alpha.curlrc" "$BETA_ID" "$WORK/data-three" <<'INNEREOF' || fail "folder overlap transaction verification failed"
import http.client, json, re, sys, threading, time

port, beta, path3 = int(sys.argv[1]), sys.argv[3], sys.argv[4]
key = re.search(r'header = "X-API-Key: ([^"]+)"', open(sys.argv[2]).read()).group(1)

def patch_slow(path, body, hold, done):
    conn = http.client.HTTPConnection("127.0.0.1", port)
    conn.putrequest("PATCH", path)
    conn.putheader("X-API-Key", key)
    conn.putheader("Content-Type", "application/json")
    conn.putheader("Content-Length", str(len(body)))
    conn.endheaders()
    half = len(body) // 2
    conn.send(body[:half])
    hold.wait(15)
    conn.send(body[half:])
    response = conn.getresponse()
    response.read()
    done["status"] = response.status
    conn.close()

def roosync_post(path, payload):
    conn = http.client.HTTPConnection("127.0.0.1", port)
    conn.request("POST", path, json.dumps(payload), {"X-API-Key": key, "Content-Type": "application/json"})
    response = conn.getresponse()
    data = response.read()
    conn.close()
    return response.status, data

def get_folders():
    conn = http.client.HTTPConnection("127.0.0.1", port)
    conn.request("GET", "/rest/config/folders", None, {"X-API-Key": key})
    response = conn.getresponse()
    data = json.loads(response.read())
    conn.close()
    return {f["id"]: f for f in data}

hold = threading.Event()
done = {}
body = json.dumps({"label": "overlap-label", "versioning": {"type": "trashcan", "params": {"cleanoutDays": "30"}, "cleanupIntervalS": 3600}}).encode()
worker = threading.Thread(target=patch_slow, args=("/rest/config/folders/folder-three", body, hold, done))
worker.start()
time.sleep(1.5)
status, data = roosync_post("/rest/roosync/v1/share", {"deviceID": beta, "folderID": "folder-three", "expectedPath": path3, "expectedUntrusted": False})
assert status == 200, f"roosync share during overlap failed: {status}"
time.sleep(0.5)
hold.set()
worker.join(15)
assert done.get("status") == 200, f"overlapping folder PATCH failed: {done}"
folder = get_folders()["folder-three"]
assert folder["label"] == "overlap-label", f"the external label PATCH was lost: {folder['label']}"
assert folder.get("versioning", {}).get("type") == "trashcan", f"the versioning PATCH was lost: {folder.get('versioning')}"
entries = [d["deviceID"] for d in folder["devices"]]
assert entries.count(beta) == 1, f"the shared membership was clobbered: {entries}"
print("folder overlap transaction: green")
INNEREOF

say "TEST transactions: restricted device rejects the pin without mutation"
curl --config "$WORK/alpha.curlrc" -X PATCH -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" \
	-d '{"allowedNetworks": ["!0.0.0.0/0", "!::/0"]}' >/dev/null || fail "could not restrict the beta fixture"
INVITE_ESCAPED="roosync://pair/v1?id=$BETA_ID&endpoint=100.64.0.20%3A22000"
CODE=$(curl --config "$WORK/alpha.curlrc" -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/roosync/v1/device" \
	-d '{"invite":"'"$INVITE_ESCAPED"'","allowIntroducer":false,"allowAutoAccept":false}' 2>/dev/null | head -c 3 || true)
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" > "$WORK/device-after-reject.json"
python3 - "$BETA_ID" "$WORK/device-after-reject.json" "$CODE" <<'INNEREOF' || fail "restricted device rejection verification failed"
import json, sys
code = sys.argv[3]
device = json.load(open(sys.argv[2]))
assert code == "409", f"expected a 409 rejection, got {code}"
assert device["allowedNetworks"] == ["!0.0.0.0/0", "!::/0"], f"the rejection still mutated the device: {device['allowedNetworks']}"
print("restricted device clean rejection: green")
INNEREOF
curl --config "$WORK/alpha.curlrc" -X PATCH -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" \
	-d '{"allowedNetworks": ["100.64.0.20/32"]}' >/dev/null || fail "could not restore the beta restriction fixture"

say "TEST transactions: defaults exclusion rejects a brand-new device without mutation"
DELTA_HOME="$WORK/delta"
"$SYNCTHING_BIN" generate --home="$DELTA_HOME" >/dev/null 2>&1
DELTA_ID="$(grep -oPm1 '(?<=<device id=")[^"]+' "$DELTA_HOME/config.xml" | head -1)"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/defaults/device" > "$WORK/defaults-device-backup.json"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" > "$WORK/devices-before-exclusion.json"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-before-exclusion.json"
python3 - "$WORK/defaults-device-backup.json" <<'INNEREOF' > "$WORK/defaults-device-excluding.json"
import json, sys
defaults = json.load(open(sys.argv[1]))
defaults["allowedNetworks"] = ["!0.0.0.0/0", "!::/0"]
json.dump(defaults, sys.stdout)
INNEREOF
curl --config "$WORK/alpha.curlrc" -X PUT -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/defaults/device" 	-d @"$WORK/defaults-device-excluding.json" >/dev/null || fail "could not exclude endpoints in the device defaults fixture"
DELTA_INVITE="roosync://pair/v1?id=$DELTA_ID&endpoint=100.64.0.30%3A22000"
CODE=$(curl --config "$WORK/alpha.curlrc" -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/roosync/v1/device" \
	-d '{"invite":"'"$DELTA_INVITE"'","allowIntroducer":false,"allowAutoAccept":false}' 2>/dev/null | head -c 3 || true)
curl --config "$WORK/alpha.curlrc" -X PUT -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/defaults/device" 	-d @"$WORK/defaults-device-backup.json" >/dev/null || fail "could not restore the device defaults fixture"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" > "$WORK/devices-after-exclusion.json"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-after-exclusion.json"
python3 - "$CODE" "$WORK/devices-before-exclusion.json" "$WORK/devices-after-exclusion.json" "$WORK/folders-before-exclusion.json" "$WORK/folders-after-exclusion.json" <<'INNEREOF' || fail "defaults exclusion verification failed"
import json, sys
code = sys.argv[1]
assert code == "409", f"expected a 409 rejection for the excluded default, got {code}"
assert open(sys.argv[2]).read() == open(sys.argv[3]).read(), "the devices list was mutated despite the rejection"
assert open(sys.argv[4]).read() == open(sys.argv[5]).read(), "the folders list was mutated despite the rejection"
print("defaults exclusion clean rejection: green")
INNEREOF

say "TEST stock daemon: switch this profile to RooSync keeps config and swaps engines"
if [ -z "$STOCK_SYNCTHING_BIN" ]; then
	fail "no stock syncthing binary available for the stock profile lane"
fi
STOCK_HOME="$WORK/stock-home"
mkdir -p "$STOCK_HOME"
"$STOCK_SYNCTHING_BIN" generate --home="$STOCK_HOME" >/dev/null 2>&1
python3 - "$STOCK_HOME/config.xml" <<'INNEREOF'
import re, sys
xml = open(sys.argv[1]).read()
xml = re.sub(r'<address>127\.0\.0\.1:\d+</address>', '<address>127.0.0.1:18498</address>', xml, count=1)
open(sys.argv[1], 'w').write(xml)
INNEREOF
mkdir -p "$WORK/stock-data"
"$STOCK_SYNCTHING_BIN" serve --home="$STOCK_HOME" --no-browser >"$WORK/stock.log" 2>&1 &
PIDS+=($!)
STOCK_KEY="$(grep -oPm1 '(?<=<apikey>)[^<]+' "$STOCK_HOME/config.xml")"
printf 'header = "X-API-Key: %s"\n-s\n-f\n' "$STOCK_KEY" > "$WORK/stock.curlrc"
wait_gui 18498 "$WORK/stock.curlrc" || fail "stock daemon GUI never came up"
curl --config "$WORK/stock.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:18498/rest/config/folders" \
	-d "{\"id\":\"stock-keep\",\"label\":\"stock-keep\",\"path\":\"$WORK/stock-data\",\"devices\":[]}" >/dev/null || fail "could not seed the stock folder fixture"
STOCK_ID_BEFORE="$(curl --config "$WORK/stock.curlrc" "http://127.0.0.1:18498/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
PAIR_STHOME="$STOCK_HOME" run_pair
sleep 2
window_wait "Choose devices" || { cat "$WORK/pair-out.log"; fail "roster did not appear against the stock daemon"; }
shot 17-stock-roster.png
click_frac "Choose devices" 6 33
sleep 1
click_frac "Choose devices" 71 87
sleep 3
window_wait "Switch to RooSync" || { cat "$WORK/pair-out.log"; fail "no explicit switch confirmation against the stock daemon"; }
shot 18-stock-switch-confirm.png
click_frac "Switch to RooSync" 78 89
sleep 8
window_wait "Choose devices" || fail "roster did not rebuild after the engine switch"
shot 19-stock-switched-roster.png
dismiss_roster
for _ in $(seq 1 30); do
	if curl --config "$WORK/stock.curlrc" "http://127.0.0.1:18498/rest/roosync/v1/folders" >/dev/null 2>&1; then break; fi
	sleep 1
done
curl --config "$WORK/stock.curlrc" "http://127.0.0.1:18498/rest/roosync/v1/folders" >/dev/null 2>&1 || fail "the switched profile does not carry the RooSync extension"
STOCK_ID_AFTER="$(curl --config "$WORK/stock.curlrc" "http://127.0.0.1:18498/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
[ "$STOCK_ID_BEFORE" = "$STOCK_ID_AFTER" ] || fail "the device ID changed across the engine switch"
curl --config "$WORK/stock.curlrc" "http://127.0.0.1:18498/rest/config/folders" | python3 -c 'import json,sys; ids=[f["id"] for f in json.load(sys.stdin)]; assert "stock-keep" in ids, f"folder lost in the switch: {ids}"' || fail "the stock folder did not survive the engine switch"
echo "stock profile switched with config intact: green"

say "TEST daemon down: Start sync brings the engine up and rebuilds the roster"
OFFLINE_HOME="$WORK/offline-home"
cp -r "$ALPHA_HOME" "$OFFLINE_HOME"
python3 - "$OFFLINE_HOME/config.xml" <<'INNEREOF'
import re, sys
path = sys.argv[1]
xml = open(path).read()
xml = re.sub(r'<address>127\.0\.0\.1:\d+</address>', '<address>127.0.0.1:18499</address>', xml, count=1)
open(path, 'w').write(xml)
INNEREOF
if curl -s -o /dev/null --max-time 2 "http://127.0.0.1:18499/rest/system/status"; then
	fail "port 18499 is already serving before the down lane"
fi
mkdir -p "$WORK/down-config"
PAIR_XDG="$WORK/down-config" PAIR_STHOME="$OFFLINE_HOME" run_pair
sleep 3
window_wait "Choose devices" || { cat "$WORK/pair-out.log"; fail "no roster with the engine down"; }
shot 20-engine-down-roster.png
click_frac "Choose devices" 6 33
sleep 1
click_frac "Choose devices" 71 87
sleep 8
OFFLINE_KEY="$(apikey_of "$OFFLINE_HOME")"
printf 'header = "X-API-Key: %s"\n-s\n-f\n' "$OFFLINE_KEY" > "$WORK/offline.curlrc"
wait_gui 18499 "$WORK/offline.curlrc" || fail "Start sync did not bring the engine up on the downed profile"
window_wait "Choose devices" || fail "roster did not rebuild after Start sync"
shot 21-after-start-sync.png
dismiss_roster
echo "Start sync revived the downed engine: green"

say "TEST tailscale sign-in: NeedsLogin opens the auth URL and the roster follows the flip to Running"
printf 'NeedsLogin\n' > "$WORK/ts-state"
: > "$WORK/opened-urls"
run_pair
sleep 2
window_wait "Choose devices" || fail "roster did not appear for the sign-in lane"
shot 22-signin-roster.png
click_frac "Choose devices" 6 33
sleep 1
click_frac "Choose devices" 71 87
sleep 4
grep -q 'https://login.tailscale.com/a/e2e-fixture-auth' "$WORK/opened-urls" || { cat "$WORK/opened-urls"; cat "$WORK/pair-out.log"; fail "sign-in did not open the fixture auth URL"; }
printf 'Running\n' > "$WORK/ts-state"
sleep 6
window_wait "Choose devices" || fail "roster did not return after Tailscale connected"
shot 23-after-signin.png
dismiss_roster
echo "tailscale sign-in flow: green"

say "TEST tailscale missing: Install Tailscale opens the official download page"
: > "$WORK/opened-urls"
PAIR_PATH="$TSLESSBIN:$HOST_HOME/.local/bin:/usr/bin:/bin" run_pair
sleep 2
window_wait "Choose devices" || fail "roster did not appear for the install lane"
shot 24-install-roster.png
click_frac "Choose devices" 6 33
sleep 1
click_frac "Choose devices" 71 87
sleep 4
grep -q 'https://tailscale.com/download/linux' "$WORK/opened-urls" || { cat "$WORK/opened-urls" 2>/dev/null; cat "$WORK/pair-out.log"; fail "Install Tailscale did not open the download page"; }
kill "$PAIR_PID" 2>/dev/null || true
sleep 1
echo "tailscale install flow: green"

say "TEST agent: starts a down engine, restarts a killed one, refuses a second copy"
AGENT_HOME="$WORK/agent-home"
cp -r "$ALPHA_HOME" "$AGENT_HOME"
python3 - "$AGENT_HOME/config.xml" <<'INNEREOF'
import re, sys
path = sys.argv[1]
xml = open(path).read()
xml = re.sub(r'<address>127\.0\.0\.1:\d+</address>', '<address>127.0.0.1:18501</address>', xml, count=1)
open(path, 'w').write(xml)
INNEREOF
mkdir -p "$WORK/agent-config/RooSync"
sleep 600 &
STALE_PID=$!
PIDS+=($STALE_PID)
printf '%s' "$STALE_PID" > "$WORK/agent-config/RooSync/engine.pid"
env -i HOME="$WORK/home" LANG=C.UTF-8 PATH="$FIXBIN:$HOST_HOME/.local/bin:/usr/bin:/bin" \
	STHOMEDIR="$AGENT_HOME" XDG_CONFIG_HOME="$WORK/agent-config" \
	"$WORK/roosync-pair" agent >"$WORK/agent.log" 2>&1 &
AGENT_PID=$!
PIDS+=($!)
AGENT_KEY="$(apikey_of "$AGENT_HOME")"
printf 'header = "X-API-Key: %s"\n-s\n-f\n' "$AGENT_KEY" > "$WORK/agent.curlrc"
wait_gui 18501 "$WORK/agent.curlrc" || { cat "$WORK/agent.log"; fail "agent did not start the downed engine"; }
ENGINE_PID="$(cat "$WORK/agent-config/RooSync/engine.pid" 2>/dev/null || true)"
[ -n "$ENGINE_PID" ] || fail "no engine pid recorded by the agent"
kill "$ENGINE_PID" 2>/dev/null || fail "could not kill the fixture engine"
sleep 1
for _ in $(seq 1 30); do
	if curl --config "$WORK/agent.curlrc" --max-time 2 "http://127.0.0.1:18501/rest/system/status" >/dev/null 2>&1; then break; fi
	sleep 1
done
curl --config "$WORK/agent.curlrc" --max-time 2 "http://127.0.0.1:18501/rest/system/status" >/dev/null 2>&1 || fail "agent did not restart the killed engine"
NEW_ENGINE_PID="$(cat "$WORK/agent-config/RooSync/engine.pid" 2>/dev/null || true)"
[ -n "$NEW_ENGINE_PID" ] && [ "$NEW_ENGINE_PID" != "$ENGINE_PID" ] || fail "engine pid did not change after the restart"
env -i HOME="$WORK/home" LANG=C.UTF-8 PATH="$FIXBIN:/usr/bin:/bin" \
	STHOMEDIR="$AGENT_HOME" XDG_CONFIG_HOME="$WORK/agent-config" \
	"$WORK/roosync-pair" agent >"$WORK/agent-second.log" 2>&1 && fail "a second agent run did not refuse to start"
grep -q "already running" "$WORK/agent-second.log" || { cat "$WORK/agent-second.log"; fail "second agent refusal message missing"; }
python3 - "$WORK/agent-config/RooSync/settings.json" <<'INNEREOF'
import json, sys, datetime
now = datetime.datetime.now()
start = (now + datetime.timedelta(hours=2))
end = (now + datetime.timedelta(hours=3))
if start.day != now.day or start.hour <= now.hour:
    start = now - datetime.timedelta(hours=3)
    end = now - datetime.timedelta(hours=2)
settings = {
    "scheduleEnabled": True,
    "windowStartMinutes": start.hour * 60 + start.minute,
    "windowEndMinutes": end.hour * 60 + end.minute,
    "waitForPower": False,
    "policyPausedFolders": [],
    "lanOnly": False,
    "originalNetworks": {},
}
json.dump(settings, open(sys.argv[1], "w"))
INNEREOF
for _ in $(seq 1 25); do
	if curl --config "$WORK/agent.curlrc" --max-time 2 "http://127.0.0.1:18501/rest/config/folders" 2>/dev/null | python3 -c '
import json,sys
folders = json.load(sys.stdin)
raise SystemExit(0 if folders and all(f["paused"] for f in folders) else 1)
' 2>/dev/null; then break; fi
	sleep 1
done
curl --config "$WORK/agent.curlrc" --max-time 2 "http://127.0.0.1:18501/rest/config/folders" | python3 -c '
import json,sys
folders = json.load(sys.stdin)
unpaused = [f["id"] for f in folders if not f["paused"]]
assert not unpaused, f"agent did not pause folders outside the window: {unpaused}"
' || fail "agent did not enforce the schedule within 25 seconds"
kill "$AGENT_PID" 2>/dev/null || true
echo "agent lifecycle: green"

say "TEST login item: register and unregister through the roster row"
LOGIN_HOME="$WORK/login-home"
cp -r "$ALPHA_HOME" "$LOGIN_HOME"
python3 - "$LOGIN_HOME/config.xml" <<'INNEREOF'
import re, sys
path = sys.argv[1]
xml = open(path).read()
xml = re.sub(r'<address>127\.0\.0\.1:\d+</address>', '<address>127.0.0.1:18502</address>', xml, count=1)
open(path, 'w').write(xml)
INNEREOF
mkdir -p "$WORK/login-config"
PAIR_XDG="$WORK/login-config" PAIR_STHOME="$LOGIN_HOME" run_pair
sleep 3
window_wait "Choose devices" || { cat "$WORK/pair-out.log"; fail "no roster for the login-item lane"; }
click_frac "Choose devices" 6 40
sleep 1
click_frac "Choose devices" 71 87
sleep 3
if xdotool search --name "RooSync Pairing" >/dev/null 2>&1; then
	keys "RooSync Pairing" Return
	sleep 1
fi
UNIT_FILE="$WORK/login-config/systemd/user/roosync-agent.service"
[ -f "$UNIT_FILE" ] || { ls -la "$WORK/login-config" 2>/dev/null; fail "systemd unit file missing after the roster registration"; }
[ -f "$WORK/systemctl-enabled" ] || fail "systemctl enable was not called for the agent unit"
shot 25-login-registered.png
window_wait "Choose devices" || fail "roster did not rebuild after registration"
click_frac "Choose devices" 6 40
sleep 1
click_frac "Choose devices" 71 87
sleep 2
window_wait "RooSync Pairing" || fail "no turn-off confirmation for the active login item"
shot 26-login-turnoff.png
click_frac "RooSync Pairing" 78 89
sleep 2
if xdotool search --name "RooSync Pairing" >/dev/null 2>&1; then
	keys "RooSync Pairing" Return
	sleep 1
fi
[ ! -f "$UNIT_FILE" ] || fail "systemd unit file still present after the turn-off"
[ ! -f "$WORK/systemctl-enabled" ] || fail "systemctl disable was not called for the agent unit"
dismiss_roster
echo "login item on/off through the roster: green"

say "TEST fresh profile: empty home generates a working profile through Start sync"
FRESH_HOME="$WORK/fresh-home"
mkdir -p "$FRESH_HOME" "$WORK/fresh-config"
PAIR_XDG="$WORK/fresh-config" PAIR_STHOME="$FRESH_HOME" run_pair
sleep 3
window_wait "Choose devices" || { cat "$WORK/pair-out.log"; fail "no roster for the fresh profile lane"; }
shot 27-fresh-roster.png
click_frac "Choose devices" 6 33
sleep 1
click_frac "Choose devices" 71 87
sleep 10
[ -f "$FRESH_HOME/config.xml" ] || { cat "$WORK/pair-out.log"; ls -la "$WORK/fresh-config/RooSync" 2>/dev/null; cat "$WORK/fresh-config/RooSync/engine.log" 2>/dev/null | tail -5; fail "the engine never generated the fresh profile"; }
FRESH_KEY="$(apikey_of "$FRESH_HOME")"
printf 'header = "X-API-Key: %s"\n-s\n-f\n' "$FRESH_KEY" > "$WORK/fresh.curlrc"
FRESH_PORT="$(grep -oPm1 '(?<=<address>127.0.0.1:)[0-9]+' "$FRESH_HOME/config.xml" | head -1)"
[ -n "$FRESH_PORT" ] || fail "no GUI port in the generated profile"
wait_gui "$FRESH_PORT" "$WORK/fresh.curlrc" || fail "the generated profile never answered on REST"
FRESH_ID="$(curl --config "$WORK/fresh.curlrc" "http://127.0.0.1:$FRESH_PORT/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
[ -n "$FRESH_ID" ] || fail "the generated profile has no device ID"
window_wait "Choose devices" || fail "roster did not rebuild on the generated profile"
shot 28-fresh-activated.png
dismiss_roster
echo "fresh profile generated and serving: green (device $FRESH_ID)"

say "TEST presence rows, folder status, rename a device, name this computer"
NEVER_HOME="$WORK/neverhome"
mkdir -p "$NEVER_HOME"
"$SYNCTHING_BIN" generate --home="$NEVER_HOME" >/dev/null 2>&1
NEVER_ID="$("$SYNCTHING_BIN" device-id --home="$NEVER_HOME" 2>/dev/null | tr -d '[:space:]')"
[ -n "$NEVER_ID" ] || fail "could not mint a device id for the never-connected fixture"
curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" \
	-d "{\"deviceID\":\"$NEVER_ID\",\"name\":\"Never Box\",\"addresses\":[\"tcp://[::1]:1\"]}" >/dev/null || fail "could not seed the never-connected device"
curl --config "$WORK/alpha.curlrc" -X PATCH -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders/folder-three" \
	-d "{\"devices\":[{\"deviceID\":\"$NEVER_ID\"}]}" >/dev/null || fail "could not share folder-three with the never-connected device"
sleep 4

run_pair
sleep 3
dismiss_share_prompts || fail "pending share prompts did not clear for the presence lane"
window_wait "Choose devices" || { cat "$WORK/pair-out.log"; fail "no roster for the presence lane"; }
shot 30-presence-roster.png
pick_row "Choose devices" "See folder"
sleep 3
window_wait "Folder status" || { cat "$WORK/pair-out.log"; shot 31-no-folder-status.png; fail "folder status dialog never appeared"; }
shot 31-folder-status.png
click_frac "Folder status" 26 89
sleep 2
window_wait "Choose devices" || fail "roster did not return after the folder status dialog"
pick_row "Choose devices" "Rename a device"
sleep 2
window_wait "Rename a device" || { shot 32-no-rename-list.png; fail "rename device list never appeared"; }
shot 32-rename-list.png
pick_row "Rename a device" "Never" || fail "could not pick the never-connected device in the rename list"
sleep 2
for _ in $(seq 1 40); do
	xdotool search --name "^Rename a device$" >/dev/null 2>&1 || break
	sleep 0.5
done
window_wait "Rename Never Box" || fail "rename entry never appeared"
shot 33-rename-entry.png
keys "Rename Never Box" ctrl+a
sleep 1
xdotool type --delay 30 "Bench Box"
sleep 1
keys "Rename Never Box" Return
sleep 4
NEWNAME="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$NEVER_ID" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
[ "$NEWNAME" = "Bench Box" ] || fail "device rename did not land in the config (got: $NEWNAME)"
window_wait "Choose devices" || fail "roster did not rebuild after the rename"
shot 34-roster-after-rename.png
pick_row "Choose devices" "Name this computer"
sleep 2
window_wait "Name this computer" || { shot 35-no-namecomputer.png; fail "name-this-computer entry never appeared"; }
shot 35-namecomputer-entry.png
keys "Name this computer" ctrl+a
sleep 1
xdotool type --delay 30 "Alpha Renamed"
sleep 1
keys "Name this computer" Return
sleep 4
ALPHA_ID="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/system/status" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
SELFNAME="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$ALPHA_ID" | python3 -c 'import json,sys; print(json.load(sys.stdin)["name"])')"
[ "$SELFNAME" = "Alpha Renamed" ] || fail "computer rename did not land in the config (got: $SELFNAME)"
window_wait "Choose devices" || fail "roster did not rebuild after naming this computer"
shot 36-roster-final-names.png
dismiss_roster
echo "presence, folder status, rename, computer name: green"

say "TEST settings: speeds, schedule pausing, LAN only, wait until plugged in"
POWER_FIXTURE="$WORK/power-fixture"
mkdir -p "$POWER_FIXTURE/BAT0" "$POWER_FIXTURE/AC"
echo Battery > "$POWER_FIXTURE/BAT0/type"
echo Mains > "$POWER_FIXTURE/AC/type"
echo 1 > "$POWER_FIXTURE/AC/online"
PAIR_POWER_ROOT="$POWER_FIXTURE" run_pair
sleep 3
dismiss_share_prompts || fail "pending share prompts did not clear"
window_wait "Choose devices" || { cat "$WORK/pair-out.log"; fail "no roster for the settings lane"; }
pick_row "Choose devices" "Settings"
sleep 2
window_wait "Settings" || { shot 40-no-settings.png; fail "settings dialog never appeared"; }
shot 40-settings.png
pick_row "Settings" "Upload speed"
sleep 2
window_wait "Upload speed" || { shot 41-no-upload.png; fail "upload speed picker never appeared"; }
shot 41-upload-speeds.png
pick_row "Upload speed" "Gentle"
sleep 3
SENDKBPS="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" | python3 -c 'import json,sys; print(json.load(sys.stdin)["maxSendKbps"])')"
[ "$SENDKBPS" = "1024" ] || fail "upload Gentle did not set maxSendKbps=1024 (got $SENDKBPS)"
window_wait "Settings" || fail "settings list did not return after the speed change"
shot 42-settings-gentle.png
pick_row "Settings" "Upload speed"
sleep 2
window_wait "Upload speed" || fail "upload picker did not reopen"
pick_row "Upload speed" "Custom"
sleep 2
window_wait "Custom speed" || fail "custom entry never appeared"
keys "Custom speed" ctrl+a
sleep 1
xdotool type --delay 30 "2048"
sleep 1
keys "Custom speed" Return
sleep 3
SENDKBPS="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" | python3 -c 'import json,sys; print(json.load(sys.stdin)["maxSendKbps"])')"
[ "$SENDKBPS" = "2048" ] || fail "custom upload did not set maxSendKbps=2048 (got $SENDKBPS)"
window_wait "Settings" || fail "settings list did not return after the custom speed"
echo "speed settings: green"

say "TEST LAN only restricts and restores"
ORIG_NETS="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["allowedNetworks"]))')"
window_wait "Settings" || fail "settings list missing before LAN-only"
pick_row "Settings" "Only sync"
sleep 4
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" > "$WORK/options-lan.json"
python3 - "$WORK/options-lan.json" <<'INNEREOF' || fail "LAN-only did not turn off global discovery, relays and NAT"
import json, sys
options = json.load(open(sys.argv[1]))
assert options["globalAnnounceEnabled"] is False, f"global still on: {options['globalAnnounceEnabled']}"
assert options["relaysEnabled"] is False, f"relays still on"
assert options["natEnabled"] is False, f"nat still on"
print("LAN-only globals off: green")
INNEREOF
BETA_NETS="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" | python3 -c 'import json,sys; print(json.load(sys.stdin)["allowedNetworks"])')"
[ "$BETA_NETS" = "['!0.0.0.0/0', '!::/0']" ] || fail "beta tailnet networks were not cut under LAN-only: $BETA_NETS"
[ "$BETA_NETS" != "$ORIG_NETS" ] || fail "beta networks unchanged under LAN-only"
window_wait "Settings" || fail "settings list did not return after LAN-only on"
pick_row "Settings" "Only sync"
sleep 4
BETA_NETS="$(curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices/$BETA_ID" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["allowedNetworks"]))')"
[ "$BETA_NETS" = "$ORIG_NETS" ] || fail "beta networks were not restored exactly after LAN-only off (was $ORIG_NETS, now $BETA_NETS)"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/options" | python3 -c '
import json,sys
options = json.load(sys.stdin)
assert options["globalAnnounceEnabled"] is True, "global not restored"
assert options["relaysEnabled"] is True, "relays not restored"
assert options["natEnabled"] is True, "nat not restored"
' || fail "LAN-only off did not restore the globals"
echo "LAN only on/off: green"

say "TEST schedule pauses policy folders and resume spares manual pauses"
curl --config "$WORK/alpha.curlrc" -X POST -H 'Content-Type: application/json' \
	"http://127.0.0.1:$ALPHA_GUI_PORT/rest/roosync/v1/pause" \
	-d '{"folder":"folder-two","paused":true}' >/dev/null || fail "could not pause folder-two by hand"
window_wait "Settings" || fail "settings list missing before the schedule change"
pick_row "Settings" "When to sync"
sleep 2
window_wait "When to sync" || { shot 43-no-when.png; fail "when-to-sync picker never appeared"; }
pick_row "When to sync" "During"
sleep 2
window_wait "Start time" || fail "from-entry never appeared"
STARTHOUR="$(python3 -c 'import datetime; print((datetime.datetime.now()+datetime.timedelta(hours=2)).strftime("%H:%M"))')"
ENDHOUR="$(python3 -c 'import datetime; print((datetime.datetime.now()+datetime.timedelta(hours=3)).strftime("%H:%M"))')"
CROSS="$(python3 -c 'import datetime; n=datetime.datetime.now(); print("yes" if (n+datetime.timedelta(hours=2)).day != n.day else "no")')"
if [ "$CROSS" = "yes" ]; then
	STARTHOUR="$(python3 -c 'import datetime; print((datetime.datetime.now()-datetime.timedelta(hours=3)).strftime("%H:%M"))')"
	ENDHOUR="$(python3 -c 'import datetime; print((datetime.datetime.now()-datetime.timedelta(hours=2)).strftime("%H:%M"))')"
fi
keys "Start time" ctrl+a
sleep 1
xdotool type --delay 30 "$STARTHOUR"
sleep 1
keys "Start time" Return
sleep 2
window_wait "End time" || fail "until-entry never appeared"
keys "End time" ctrl+a
sleep 1
xdotool type --delay 30 "$ENDHOUR"
sleep 1
keys "End time" Return
sleep 5
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-scheduled.json"
python3 - "$WORK/folders-scheduled.json" <<'INNEREOF' || fail "schedule did not pause the folders"
import json, sys
folders = {f["id"]: f for f in json.load(open(sys.argv[1]))}
for fid in ("team/notes-one", "folder-three"):
    assert folders[fid]["paused"] is True, f"{fid} not paused inside the excluded window"
assert folders["folder-two"]["paused"] is True
print("schedule pause: green")
INNEREOF
click_frac "Settings" 26 89
sleep 2
window_wait "Choose devices" || fail "roster did not return after settings"
pick_row "Choose devices" "See folder"
sleep 3
window_wait "Folder status" || fail "folder status did not open while paused"
shot 44-folder-status-paused.png
click_frac "Folder status" 26 89
sleep 2
window_wait "Choose devices" || fail "roster did not return"
pick_row "Choose devices" "Settings"
sleep 2
window_wait "Settings" || fail "settings did not reopen"
pick_row "Settings" "When to sync"
sleep 2
window_wait "When to sync" || fail "when picker missing for anytime"
pick_row "When to sync" "Anytime"
sleep 5
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" > "$WORK/folders-resumed.json"
python3 - "$WORK/folders-resumed.json" <<'INNEREOF' || fail "resume did not spare the manual pause"
import json, sys
folders = {f["id"]: f for f in json.load(open(sys.argv[1]))}
assert folders["team/notes-one"]["paused"] is False, "team/notes-one did not resume"
assert folders["folder-three"]["paused"] is False, "folder-three did not resume"
assert folders["folder-two"]["paused"] is True, "manual pause on folder-two was lifted"
print("schedule resume spares manual: green")
INNEREOF

say "TEST wait until plugged in pauses on battery"
echo 0 > "$POWER_FIXTURE/AC/online"
window_wait "Settings" || fail "settings list missing for the power lane"
pick_row "Settings" "Wait until"
sleep 4
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | python3 -c '
import json,sys
folders = {f["id"]: f for f in json.load(sys.stdin)}
assert folders["team/notes-one"]["paused"] is True, "on-battery did not pause team/notes-one"
assert folders["folder-three"]["paused"] is True, "on-battery did not pause folder-three"
' || fail "wait-until-plugged-in did not pause folders while on battery"
shot 45-power-paused.png
echo 1 > "$POWER_FIXTURE/AC/online"
window_wait "Settings" || fail "settings list did not return after power on"
pick_row "Settings" "Wait until"
sleep 4
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | python3 -c '
import json,sys
folders = {f["id"]: f for f in json.load(sys.stdin)}
assert folders["team/notes-one"]["paused"] is False, "plugged-in did not resume team/notes-one"
' || fail "turning off wait-until-plugged-in did not resume the folders"
click_frac "Settings" 26 89
sleep 2
dismiss_roster
echo "settings lanes: green"

say "desktop e2e green"
echo "evidence in $EVIDENCE"

}

OUTER_TMP="$(mktemp -d /tmp/roosync-e2e-outer-XXXX)"
outer_cleanup() {
	rm -rf -- "$OUTER_TMP"
}
trap outer_cleanup EXIT
ROOT_OUTER="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HOME/.local/go/bin:$PATH"
(cd "$ROOT_OUTER/Desktop" && CGO_ENABLED=0 go build -o "$OUTER_TMP/roosync-pair" .) || { echo "FAIL: desktop build failed" >&2; exit 1; }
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
SYNCTHING_BIN="$OUTER_TMP/syncthing-engine"
STOCK_SYNCTHING_BIN="$(command -v syncthing || true)"
export -f e2e_inner
unshare --user --map-root-user --net --mount --propagation private bash -c 'e2e_inner "$@"' _ "$OUTER_TMP" "$HOME" "$SYNCTHING_BIN" "$(readlink /proc/self/ns/net)" "$STOCK_SYNCTHING_BIN"
