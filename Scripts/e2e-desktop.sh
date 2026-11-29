#!/usr/bin/env bash
# Disposable desktop pairing E2E inside a private user+network namespace.
# Nothing here touches host tailscale routing, real Syncthing homes, or any
# process it did not start itself.
set -euo pipefail

e2e_inner() {
set -euo pipefail
OUTER_TMP="$1"
HOST_HOME="$2"
SYNCTHING_BIN="$3"
ORIGINAL_NETNS="$4"

if [ "$(readlink /proc/self/ns/net)" = "$ORIGINAL_NETNS" ]; then
	echo "FAIL: still in the host network namespace; refusing to touch networking" >&2
	exit 1
fi

RUN_ID="${RUN_ID:-$(date +%s)-$$}"
WORK="$(mktemp -d /tmp/roosync-desktop-e2e-$RUN_ID-XXXX)"
EVIDENCE="${EVIDENCE_DIR:-/tmp/roosync-e2e-evidence/desktop-$RUN_ID}"
mkdir -p "$EVIDENCE" "$WORK/home"
export HOME="$WORK/home" XDG_CONFIG_HOME="$WORK/home/.config" XDG_DATA_HOME="$WORK/home/.local/share"
echo "workdir: $WORK"
echo "evidence: $EVIDENCE"

ALPHA_GUI_PORT=18491
BETA_GUI_PORT=18492
SELF_TS_IP=100.64.0.10
BETA_IP=100.64.0.20

ip link set lo up || { echo "FAIL: cannot bring up namespace loopback" >&2; exit 1; }
ip addr add "$SELF_TS_IP/32" dev lo || { echo "FAIL: cannot add fixture address $SELF_TS_IP" >&2; exit 1; }
ip addr add "$BETA_IP/32" dev lo || { echo "FAIL: cannot add fixture address $BETA_IP" >&2; exit 1; }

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

# ---------- fixture tailscale ----------
FIXBIN="$WORK/fixbin"
mkdir -p "$FIXBIN"
cat > "$FIXBIN/tailscale" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "status" ]; then
cat <<JSON
{
  "BackendState": "Running",
  "Self": {"TailscaleIPs": ["$SELF_TS_IP"]},
  "Peer": {
    "peerbeta": {
      "HostName": "e2e-beta",
      "DNSName": "e2e-beta.tailnet.test.",
      "TailscaleIPs": ["$BETA_IP"],
      "Online": true
    }
  }
}
JSON
exit 0
fi
if [ "\$1" = "ip" ]; then echo "$SELF_TS_IP"; exit 0; fi
echo "fixture tailscale: unsupported args \$*" >&2; exit 1
EOF
chmod +x "$FIXBIN/tailscale"

# ---------- disposable syncthing instances ----------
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
make_home "$BETA_HOME" "$BETA_GUI_PORT" "tcp://$BETA_IP:22000"

"$SYNCTHING_BIN" serve --home="$ALPHA_HOME" --no-browser >"$WORK/alpha.log" 2>&1 &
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
seed_folder "folder-one" "$WORK/data-one"
seed_folder "folder-two" "$WORK/data-two"

# ---------- product binary (built outside the namespace) ----------
cp "$OUTER_TMP/roosync-pair" "$WORK/roosync-pair"
chmod +x "$WORK/roosync-pair"

# ---------- xvfb on an automatic private display ----------
Xvfb -displayfd 3 -screen 0 1280x900x24 3>"$WORK/displaynum" >"$WORK/xvfb.log" 2>&1 &
XVFB_PID=$!
PIDS+=($!)
for _ in $(seq 1 20); do [ -s "$WORK/displaynum" ] && break; sleep 0.3; done
[ -s "$WORK/displaynum" ] || fail "Xvfb did not report a display number"
export DISPLAY=":$(tr -d '[:space:]' < "$WORK/displaynum")"
echo "xvfb display: $DISPLAY"

shot() { import -window root "$EVIDENCE/$1" 2>/dev/null || true; }

PAIR_PID=""
run_pair() {
	env -i HOME="$WORK/home" LANG=C.UTF-8 PATH="$FIXBIN:$HOST_HOME/.local/bin:/usr/bin:/bin" DISPLAY="$DISPLAY" \
		STHOMEDIR="$ALPHA_HOME" XDG_CONFIG_HOME="$WORK/home/.config" "$WORK/roosync-pair" "$@" >"$WORK/pair-out.log" 2>&1 &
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
click_frac "Choose folders" 6 38
sleep 1
click_frac "Choose folders" 6 38
sleep 1
click_frac "Choose folders" 6 30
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
python3 - "$BETA_ID" "$BETA_IP" "22000" "$EVIDENCE/devices.json" <<'PYEOF' || fail "device pin verification failed"
import json, sys
beta, ip, port = sys.argv[1], sys.argv[2], sys.argv[3]
devices = json.load(open(sys.argv[4]))
match = [d for d in devices if d["deviceID"] == beta]
assert len(match) == 1, f"expected exactly one beta device, got {len(match)}"
d = match[0]
assert d["addresses"] == [f"tcp://{ip}:{port}"], f"addresses: {d['addresses']}"
assert d["allowedNetworks"] == [f"{ip}/32"], f"networks: {d['allowedNetworks']}"
assert d["autoAcceptFolders"] is False
assert d["introducer"] is False
print("device pin exact: green")
PYEOF

curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders/folder-one" > "$EVIDENCE/folder-one.json"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders/folder-two" > "$EVIDENCE/folder-two.json"
python3 - "$BETA_ID" "$EVIDENCE/folder-one.json" "$EVIDENCE/folder-two.json" <<'PYEOF' || fail "folder sharing verification failed"
import json, sys
beta = sys.argv[1]
one = json.load(open(sys.argv[2]))
two = json.load(open(sys.argv[3]))
ids1 = [d["deviceID"] for d in one["devices"]]
ids2 = [d["deviceID"] for d in two["devices"]]
assert beta in ids1, f"folder-one missing beta: {ids1}"
assert len([x for x in ids1 if x == beta]) == 1, f"folder-one duplicates beta: {ids1}"
assert beta not in ids2, f"folder-two must stay unshared with beta: {ids2}"
print("folder sharing exact: green")
PYEOF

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
shot 07-negative-picker.png
click_frac "Choose folders" 20 87
sleep 2
dismiss_roster
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/devices" | sha256sum > "$WORK/after.sha"
curl --config "$WORK/alpha.curlrc" "http://127.0.0.1:$ALPHA_GUI_PORT/rest/config/folders" | sha256sum > "$WORK/after-folders.sha"
diff "$WORK/before.sha" "$WORK/after.sha" >/dev/null || fail "devices mutated despite cancel"
diff "$WORK/before-folders.sha" "$WORK/after-folders.sha" >/dev/null || fail "folders mutated despite cancel"
echo "cancel leaves config untouched: green"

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
SYNCTHING_BIN="$(command -v syncthing)" || { echo "FAIL: syncthing binary not found" >&2; exit 1; }
export -f e2e_inner
unshare --user --map-root-user --net bash -c 'e2e_inner "$@"' _ "$OUTER_TMP" "$HOME" "$SYNCTHING_BIN" "$(readlink /proc/self/ns/net)"
