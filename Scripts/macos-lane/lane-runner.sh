#!/bin/bash
# RooSync macOS lane runner: executes inside the disposable tart VM.
# Drives the real .app through the AX tree. Disposable homes and ports only.
set -u
LANE=/tmp/lane
APP=/tmp/roosync-app/RooSync\ Pair.app/Contents/Resources/roosync
ENGINE=/tmp/roosync-app/RooSync\ Pair.app/Contents/Resources/roosync-engine
AXD="osascript /tmp/axdriver.applescript"
ALPHA=$LANE/alpha
BETA=$LANE/beta
APORT=18511
BPORT=18512
failures=""

green() { echo "GREEN $1"; }
fail() { echo "FAIL $1: $2"; failures="$failures $1"; }

apikey() { python3 -c "import re,sys; print(re.search(r'<apikey>([^<]+)', open('$1/config.xml').read()).group(1))" 2>/dev/null; }
rest() { # home port path [method] [body]
	local key; key=$(apikey "$1")
	curl -sf -X "${4:-GET}" -H "X-API-Key: $key" ${5:+-d "$5"} "http://127.0.0.1:$2/rest/$3" 2>/dev/null
}
waitgui() {
	local i
	for i in $(seq 1 30); do
		rest "$1" "$2" system/status >/dev/null 2>&1 && return 0
		sleep 1
	done
	return 1
}
stopapp() {
	pkill -x roosync 2>/dev/null
	rm -f /tmp/lane/app.pid
	local i
	for i in $(seq 1 16); do
		pgrep -x roosync >/dev/null 2>&1 || break
		sleep 0.5
	done
}
launchapp() {
	stopapp
	STHOMEDIR="$1" nohup "$APP" >/tmp/lane/app.log 2>&1 &
	sleep 4
	[ "$($AXD wait_window 15 2>/dev/null)" = "window" ]
}

echo "lane-runner starting"
rm -rf "$LANE"
mkdir -p "$LANE"
cp /tmp/axdriver.applescript /tmp/lane/ 2>/dev/null

# ---------- fixture ----------
for h in "$ALPHA" "$BETA"; do
	mkdir -p "$h"
	"$ENGINE" generate --home="$h" >/dev/null 2>&1
done
python3 - "$ALPHA/config.xml" $APORT 22101 "$BETA/config.xml" $BPORT 22100 <<'XEOF'
import sys, re
def pin(path, port, listen):
    s = open(path).read()
    def fix_gui(m):
        return re.sub(r'<address>[^<]+</address>', '<address>127.0.0.1:%s</address>' % port, m.group(0), count=1)
    s = re.sub(r'<gui[^>]*>.*?</gui>', fix_gui, s, count=1, flags=re.S)
    s = s.replace('<relaysEnabled>true</relaysEnabled>', '<relaysEnabled>false</relaysEnabled>')
    s = s.replace('<natEnabled>true</natEnabled>', '<natEnabled>false</natEnabled>')
    s = re.sub(r'<listenAddress>[^<]*</listenAddress>', '<listenAddress>tcp://0.0.0.0:%s</listenAddress>' % listen, s)
    open(path, 'w').write(s)
pin(sys.argv[1], sys.argv[2], sys.argv[3])
pin(sys.argv[4], sys.argv[5], sys.argv[6])
XEOF
for f in folder-one folder-two team-notes-one; do mkdir -p "$LANE/data-$f"; done
pkill -f 'roosync-engine' 2>/dev/null
sleep 1
nohup "$ENGINE" serve --home="$ALPHA" --no-browser >/dev/null 2>&1 &
nohup "$ENGINE" serve --home="$BETA" --no-browser >/dev/null 2>&1 &
if ! waitgui "$ALPHA" $APORT; then fail fixture "alpha engine never came up"; echo "lane-runner done"; exit 1; fi
if ! waitgui "$BETA" $BPORT; then fail fixture "beta engine never came up"; echo "lane-runner done"; exit 1; fi
echo "engines up"
BETAID=$(rest "$BETA" $BPORT system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')
ALPHAID=$(rest "$ALPHA" $APORT system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')
# seed alpha into beta so connections are accepted without backoff
rest "$BETA" $BPORT config/devices POST "{\"deviceID\":\"$ALPHAID\",\"name\":\"alpha\",\"addresses\":[\"dynamic\"]}" >/dev/null
for spec in "folder-one:Design files" "folder-two:Game captures" "team/notes-one:team notes"; do
	fid="${spec%%:*}"; label="${spec#*:}"
	dir="$LANE/data-$(echo "$fid" | tr '/\\' '-')"
	rest "$ALPHA" $APORT config/folders POST "{\"id\":\"$fid\",\"label\":\"$label\",\"path\":\"$dir\",\"devices\":[{\"deviceID\":\"$ALPHAID\"}]}" >/dev/null
done
echo "fixture seeded"

# ---------- lane: fresh profile and start sync ----------
FRESH=$LANE/freshhome
mkdir -p "$FRESH"
"$ENGINE" generate --home="$FRESH" >/dev/null 2>&1
python3 - "$FRESH/config.xml" <<'XEOF'
import sys, re
p = sys.argv[1]
s = open(p).read()
def fix_gui(m):
    return re.sub(r'<address>[^<]+</address>', '<address>127.0.0.1:18513</address>', m.group(0), count=1)
s = re.sub(r'<gui[^>]*>.*?</gui>', fix_gui, s, count=1, flags=re.S)
open(p, 'w').write(s)
XEOF
if launchapp "$FRESH"; then
	if [ "$($AXD wait_text 'Start sync' 12 2>/dev/null)" = "found" ]; then
		clickres=$($AXD click 'Start sync' 2>/dev/null)
		started=""
		for i in $(seq 1 30); do
			rest "$FRESH" 18513 system/status >/dev/null 2>&1 && { started=yes; break; }
			sleep 1
		done
		[ -n "$started" ] && green "fresh profile and start sync" || fail "fresh profile and start sync" "engine never came up on 18513 (click: $clickres)"
	else
		fail "fresh profile and start sync" "no Start sync banner"
	fi
else
	fail "fresh profile and start sync" "window never appeared"
fi
rest "$FRESH" 18513 system/shutdown POST >/dev/null 2>&1
echo "lane-runner checkpoint-1"

# ---------- lane: pairing and folder sharing ----------
if launchapp "$ALPHA"; then
	if [ "$($AXD wait_text 'Paste invite link' 15 2>/dev/null)" = "found" ]; then
		vmip=$(ipconfig getifaddr en0 2>/dev/null)
		invite="roosync://pair/v1?id=$BETAID&endpoint=${vmip}:22100"
		# open the invite the way the roosync:// link handler does
		stopapp
		STHOMEDIR="$ALPHA" nohup "$APP" open "$invite" >/tmp/lane/app.log 2>&1 &
		sleep 4
		if [ "$($AXD wait_text 'Connect with this device' 12 2>/dev/null)" = "found" ]; then
			$AXD click 'Connect' >/dev/null 2>&1
			sleep 3
			betaEntry=$(rest "$ALPHA" $APORT config/devices 2>/dev/null | python3 -c "import json,sys; print(any(d.get('deviceID')=='$BETAID' for d in json.load(sys.stdin)))" 2>/dev/null)
			if [ "$betaEntry" = "True" ]; then
				problems=""
				if [ "$($AXD clickprefix 'Choose folders for' 2>/dev/null)" = "not-found" ]; then
					problems="no choose folders button"
				elif [ "$($AXD wait_text 'Which folders' 10 2>/dev/null)" != "found" ]; then
					problems="choose folders never opened"
				else
					for row in "Design files" "Game captures"; do
						$AXD click "$row" >/dev/null 2>&1
					done
					$AXD click 'Share' >/dev/null 2>&1
					sleep 3
					for fid in folder-one folder-two; do
						ids=$(rest "$ALPHA" $APORT config/folders/$fid 2>/dev/null | python3 -c 'import json,sys; print(",".join(d.get("deviceID","") for d in json.load(sys.stdin).get("devices",[])))' 2>/dev/null)
						case "$ids" in *"$BETAID"*) : ;; *) problems="$problems; $fid missing beta" ;; esac
					done
				fi
				if [ -z "$problems" ]; then green "pairing and folder sharing"; else fail "pairing and folder sharing" "$problems"; fi
			else
				fail "pairing and folder sharing" "beta never landed in alpha config"
			fi
		else
			fail "pairing and folder sharing" "review modal never appeared after cli open"
		fi
	else
		fail "pairing and folder sharing" "no paste field (main ui missing)"
	fi
else
	fail "pairing and folder sharing" "window never appeared"
fi
echo "lane-runner checkpoint-2"

# ---------- lane: settings values ----------
if launchapp "$ALPHA"; then
	$AXD click 'Settings' >/dev/null 2>&1
	sleep 1
	problems=""
	[ "$($AXD wait_text 'Sync' 8 2>/dev/null)" = "found" ] || problems="$problems; no Sync row"
	[ "$($AXD wait_text 'Upload speed' 8 2>/dev/null)" = "found" ] || problems="$problems; no Upload speed row"
	[ "$($AXD wait_text 'This computer' 8 2>/dev/null)" = "found" ] || problems="$problems; no This computer card"
	[ -z "$problems" ] && green "settings values" || fail "settings values" "$problems"
else
	fail "settings values" "window never appeared"
fi
echo "lane-runner checkpoint-3"

# ---------- lane: login item (LaunchAgent) ----------
if launchapp "$ALPHA"; then
	$AXD click 'Settings' >/dev/null 2>&1
	sleep 1
	$AXD clickprefix 'Start at sign-in' >/dev/null 2>&1
	sleep 2
	if ls ~/Library/LaunchAgents/*roosync* >/dev/null 2>&1; then
		$AXD clickprefix 'Start at sign-in' >/dev/null 2>&1
		sleep 2
		if ls ~/Library/LaunchAgents/*roosync* >/dev/null 2>&1; then
			fail "login item" "LaunchAgent still present after toggling off"
		else
			green "login item"
		fi
	else
		fail "login item" "no LaunchAgent after toggling on"
	fi
else
	fail "login item" "window never appeared"
fi
echo "lane-runner checkpoint-4"

# ---------- lane: agent restarts a killed engine ----------
if launchapp "$ALPHA"; then
	sleep 3
	rest "$ALPHA" $APORT system/status >/dev/null 2>&1 && {
		pid=$(pgrep -f "roosync-engine.*$ALPHA" | head -1)
		if [ -n "$pid" ]; then
			kill -9 "$pid" 2>/dev/null
			sleep 1
			pkill -9 -f "roosync-engine.*$ALPHA" 2>/dev/null
			back=""
			for i in $(seq 1 25); do
				rest "$ALPHA" $APORT system/status >/dev/null 2>&1 && { back=yes; break; }
				sleep 1
			done
			[ -n "$back" ] && green "agent restarts a killed engine" || fail "agent restarts a killed engine" "engine never came back after kill"
		else
			fail "agent restarts a killed engine" "no alpha engine process found"
		fi
	} || fail "agent restarts a killed engine" "alpha engine not reachable before kill"
else
	fail "agent restarts a killed engine" "window never appeared"
fi
stopapp
echo "==LANES-DONE=="
