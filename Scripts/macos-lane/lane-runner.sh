#!/bin/bash
set -euo pipefail

SRC="${1:?usage: lane-runner.sh /path/to/RooSync Pair.app}"
[ -d "$SRC" ] || { echo "no such bundle: $SRC" >&2; exit 2; }
[ "$(uname -s)" = "Darwin" ] || { echo "not macOS" >&2; exit 2; }
[ "$(sysctl -n kern.hv_vmm_present 2>/dev/null)" = "1" ] || { echo "refusing to run outside a virtual machine" >&2; exit 2; }
UID_NUM="$(id -u)"
! launchctl print "gui/$UID_NUM/com.roosync.agent" >/dev/null 2>&1 || { echo "com.roosync.agent already loaded; refusing" >&2; exit 2; }
[ ! -e "$HOME/Library/LaunchAgents/com.roosync.agent.plist" ] || { echo "sign-in plist already exists; refusing" >&2; exit 2; }
[ -z "$(launchctl getenv STHOMEDIR 2>/dev/null)" ] || { echo "GUI-domain STHOMEDIR already set; refusing" >&2; exit 2; }
[ -z "$(launchctl getenv ROOSYNC_STATE_DIR 2>/dev/null)" ] || { echo "GUI-domain ROOSYNC_STATE_DIR already set; refusing" >&2; exit 2; }

WORK="$(mktemp -d /tmp/roosync-lane.XXXXXX)"
mkdir -p "$HOME/Applications"
INSTALL="$(mktemp -d "$HOME/Applications/RooSyncLane.XXXXXX")"
ditto "$SRC" "$INSTALL/RooSync Pair.app"
BUNDLE="$INSTALL/RooSync Pair.app"
HELPER="$BUNDLE/Contents/Resources/roosync"
ENGINE="$BUNDLE/Contents/Resources/roosync-engine"
[ -x "$HELPER" ] && [ -x "$ENGINE" ] || { echo "bundle missing binaries" >&2; exit 2; }
HELPER_CANON="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$HELPER")"
ENGINE_CANON="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ENGINE")"
BUNDLE_CANON="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$BUNDLE")"
APPLET_CANON="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$BUNDLE/Contents/MacOS/applet" 2>/dev/null || printf %s "$BUNDLE/Contents/MacOS/applet")"
ALPHA="$WORK/alpha"; BETA="$WORK/beta"
APORT=18511; BPORT=18512; FPORT=18513; AGPORT=18514
GUIENV_SET=""

cleanup() {
	set +e
	if launchctl print "gui/$UID_NUM/com.roosync.agent" 2>/dev/null | grep -qF "$HELPER"; then
		launchctl bootout "gui/$UID_NUM/com.roosync.agent" 2>/dev/null
	fi
	if [ -e "$HOME/Library/LaunchAgents/com.roosync.agent.plist" ]; then
		if grep -qF "$HELPER" "$HOME/Library/LaunchAgents/com.roosync.agent.plist" 2>/dev/null; then
			launchctl bootout "gui/$UID_NUM/com.roosync.agent" 2>/dev/null
			rm -f "$HOME/Library/LaunchAgents/com.roosync.agent.plist"
		fi
	fi
	if [ -n "$GUIENV_SET" ]; then
		launchctl unsetenv STHOMEDIR 2>/dev/null
		launchctl unsetenv ROOSYNC_STATE_DIR 2>/dev/null
	fi
	for spec in "$ALPHA:$APORT" "$BETA:$BPORT" "$WORK/fresh:$FPORT" "$WORK/aghome:$AGPORT" "$WORK/svchome:18515"; do
		home="${spec%%:*}"; port="${spec##*:}"
		key="$(apikey "$home" 2>/dev/null)"
		[ -n "$key" ] && curl -sf -X POST -H "X-API-Key: $key" --max-time 4 "http://127.0.0.1:$port/rest/system/shutdown" >/dev/null 2>&1
	done
	for pid in $(pgrep -f "$INSTALL" 2>/dev/null); do
		exe="$(ps -p "$pid" -o comm= 2>/dev/null)"
		case "$exe" in "$HELPER_CANON"|"$ENGINE_CANON"|"$BUNDLE/Contents/MacOS/applet") kill "$pid" 2>/dev/null ;; esac
	done
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$BUNDLE" >/dev/null 2>&1
	sleep 1
	rm -rf -- "$INSTALL" "$WORK"
}
trap cleanup EXIT

await() { local end=$((SECONDS+20)); until "$@"; do ((SECONDS < end)) || return 1; sleep .25; done; }
apikey() { python3 -c 'import re,sys; print(re.search(r"<apikey>([^<]+)", open(sys.argv[1]).read()).group(1))' "$1/config.xml" 2>/dev/null; }
rest() {
	local key; key="$(apikey "$1")"
	[ -n "$key" ] || return 1
	curl -sf -X "${4:-GET}" -H "X-API-Key: $key" --max-time 6 ${5:+-d "$5"} "http://127.0.0.1:$2/rest/$3" 2>/dev/null
}
waitrest() {
	local end=$((SECONDS+15)) home="$1" port="$2" path="$3" py="$4" id="${5:-}"
	until rest "$home" "$port" "$path" 2>/dev/null | python3 -c "$py" ${id:+"$id"} 2>/dev/null; do
		((SECONDS < end)) || return 1
		sleep .5
	done
}
checkrest() {
	rest "$1" "$2" "$3" | python3 -c "$4" ${5:+"$5"}
}
PEERIN='import json,sys; assert any(d.get("deviceID")==sys.argv[1] for d in json.load(sys.stdin))'
PEEROUT='import json,sys; assert not any(d.get("deviceID")==sys.argv[1] for d in json.load(sys.stdin))'
MEMBERIN='import json,sys; assert any(d.get("deviceID")==sys.argv[1] for d in json.load(sys.stdin).get("devices",[]))'
MEMBEROUT='import json,sys; assert not any(d.get("deviceID")==sys.argv[1] for d in json.load(sys.stdin).get("devices",[]))'
gen_home() {
	mkdir -p "$1"
	STNODEFAULTFOLDER=1 STNORESTART=1 "$ENGINE" generate --home="$1" >/dev/null 2>&1
	python3 - "$1/config.xml" "$2" "$3" <<'XEOF'
import sys, re
path, port, listen = sys.argv[1], sys.argv[2], sys.argv[3]
s = open(path).read()
def fix_gui(m):
	return re.sub(r'<address>[^<]+</address>', '<address>127.0.0.1:%s</address>' % port, m.group(0), count=1)
s = re.sub(r'<gui[^>]*>.*?</gui>', fix_gui, s, count=1, flags=re.S)
for key in ("relaysEnabled", "natEnabled", "globalAnnounceEnabled", "localAnnounceEnabled"):
	s = s.replace("<%s>true</%s>" % (key, key), "<%s>false</%s>" % (key, key))
s = re.sub(r'<listenAddress>[^<]*</listenAddress>', '<listenAddress>tcp://127.0.0.1:%s</listenAddress>' % listen, s)
open(path, 'w').write(s)
XEOF
}

AXD="$WORK/axdriver"
swiftc -O -o "$AXD" "$(dirname "$0")/axdriver.swift"
ax() { local pid="$1"; shift; "$AXD" "$pid" "$@" 2>/dev/null; }

own_ui_pid() {
	local pid exe
	for pid in $(pgrep -f "Resources/roosync" 2>/dev/null); do
		exe="$(ps -p "$pid" -o comm= 2>/dev/null)"
		if [ "$exe" = "$HELPER_CANON" ]; then echo "$pid"; return 0; fi
	done
	return 1
}
review_pid() {
	local pid exe cmd
	for pid in $(pgrep -f "roosync open" 2>/dev/null); do
		exe="$(ps -p "$pid" -o comm= 2>/dev/null)"
		cmd="$(ps -p "$pid" -ww -o command= 2>/dev/null)"
		if [ "$exe" = "$HELPER_CANON" ] && [ "$cmd" = "$HELPER open $1" ]; then echo "$pid"; return 0; fi
	done
	return 1
}

open_review() {
	open --env HOME="$WORK/user" --env STHOMEDIR="$ALPHA" --env ROOSYNC_STATE_DIR="$WORK/state" "$invite"
	await review_pid "$invite" >/dev/null
	RPID="$(review_pid "$invite")"
	ax "$RPID" wait 'Connect with this device?' 12
}
mkdir -p "$WORK/user"
gen_home "$ALPHA" $APORT 22101
gen_home "$BETA" $BPORT 22100
mkdir -p "$WORK/data-folder-one" "$WORK/data-folder-two"
STNODEFAULTFOLDER=1 STNORESTART=1 "$ENGINE" serve --home "$ALPHA" --no-browser >"$WORK/engine-alpha.log" 2>&1 &
STNODEFAULTFOLDER=1 STNORESTART=1 "$ENGINE" serve --home "$BETA" --no-browser >"$WORK/engine-beta.log" 2>&1 &
await rest "$ALPHA" $APORT system/status
await rest "$BETA" $BPORT system/status
BETAID="$(rest "$BETA" $BPORT system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
ALPHAID="$(rest "$ALPHA" $APORT system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
for spec in "folder-one:Design files" "folder-two:Game captures"; do
	fid="${spec%%:*}"; label="${spec#*:}"
	rest "$ALPHA" $APORT config/folders POST "{\"id\":\"$fid\",\"label\":\"$label\",\"path\":\"$WORK/data-$fid\",\"devices\":[{\"deviceID\":\"$ALPHAID\"}]}" >/dev/null
done

gen_home "$WORK/fresh" $FPORT 22110
HOME="$WORK/user" STHOMEDIR="$WORK/fresh" ROOSYNC_STATE_DIR="$WORK/state" "$HELPER" >"$WORK/app1.log" 2>&1 &
UIPID=$!
await ax "$UIPID" wait 'Start sync' 12
ax "$UIPID" click 'Start sync'
await rest "$WORK/fresh" $FPORT system/status
kill "$UIPID" 2>/dev/null || true
rest "$WORK/fresh" $FPORT system/shutdown POST >/dev/null 2>&1 || true
echo "GREEN fresh profile and start sync"

open --env HOME="$WORK/user" --env STHOMEDIR="$ALPHA" --env ROOSYNC_STATE_DIR="$WORK/state" "$BUNDLE"
UIPID=""
await own_ui_pid >/dev/null
UIPID="$(own_ui_pid)"
ax "$UIPID" click 'Settings'
ax "$UIPID" wait 'Upload speed' 10
ax "$UIPID" click 'Open invite links with RooSync'
ax "$UIPID" wait 'RooSync is registered to open invite links.' 10
invite="roosync://pair/v1?id=$BETAID&endpoint=100.64.0.20:22100"
handler="$("$AXD" 0 handler "$invite")"
[ "$handler" = "$BUNDLE_CANON" ] || { echo "scheme handler is $handler not our bundle" >&2; exit 1; }
checkrest "$ALPHA" $APORT config/devices "$PEEROUT" "$BETAID"
open_review
ax "$RPID" click 'Cancel'
end=$((SECONDS+10))
while ax "$RPID" wait 'Connect with this device?' 1 >/dev/null 2>&1 && ((SECONDS < end)); do sleep .5; done
! ax "$RPID" wait 'Connect with this device?' 1 >/dev/null 2>&1 || { echo "review modal never closed after cancel" >&2; exit 1; }
checkrest "$ALPHA" $APORT config/devices "$PEEROUT" "$BETAID"
kill "$RPID" 2>/dev/null || true
sleep 1
open_review
ax "$RPID" click 'Connect'
waitrest "$ALPHA" $APORT config/devices "$PEERIN" "$BETAID"
rest "$ALPHA" $APORT "config/devices/$BETAID" | python3 -c '
import json,sys
d = json.load(sys.stdin)
assert d["addresses"] == ["tcp://100.64.0.20:22100"], d["addresses"]
assert d["allowedNetworks"] == ["100.64.0.20/32"], d["allowedNetworks"]
assert d["autoAcceptFolders"] is False and d["introducer"] is False'
for fid in folder-one folder-two; do
	checkrest "$ALPHA" $APORT "config/folders/$fid" "$MEMBEROUT" "$BETAID"
done
ax "$RPID" wait 'Share Design files' 12
ax "$RPID" click 'Share Design files'
ax "$RPID" click 'Share'
waitrest "$ALPHA" $APORT config/folders/folder-one "$MEMBERIN" "$BETAID"
checkrest "$ALPHA" $APORT config/folders/folder-two "$MEMBEROUT" "$BETAID"
kill "$RPID" 2>/dev/null || true
echo "GREEN pairing and folder sharing"

ax "$UIPID" click 'Settings'
ax "$UIPID" wait 'Upload speed' 10
ax "$UIPID" clickprefix 'Change upload speed'
ax "$UIPID" wait 'Gentle, 1 MB/s' 8
ax "$UIPID" click 'Gentle, 1 MB/s'
waitrest "$ALPHA" $APORT config/options 'import json,sys; assert json.load(sys.stdin)["maxSendKbps"] == 1024'
echo "GREEN settings speed"

gen_home "$WORK/svchome" 18515 22112
launchctl setenv STHOMEDIR "$WORK/svchome"
GUIENV_SET=1
launchctl setenv ROOSYNC_STATE_DIR "$WORK/state-service"
ax "$UIPID" click 'Toggle start at sign-in'
end=$((SECONDS+10))
until launchctl print "gui/$UID_NUM/com.roosync.agent" 2>/dev/null | grep -q "state = running\|pid =\|program"; do
	((SECONDS < end)) || { echo "sign-in service never loaded" >&2; exit 1; }
	sleep .5
done
printout="$(launchctl print "gui/$UID_NUM/com.roosync.agent")"
printf '%s' "$printout" | grep -qF "$INSTALL" || { echo "service program is not our install: $(printf '%s' "$printout" | grep -i -A2 program | head -4)" >&2; exit 1; }
printf '%s' "$printout" | grep -qi "pid" || { echo "service has no running pid" >&2; exit 1; }
[ ! -e "$HOME/Library/LaunchAgents/com.roosync.agent.plist" ] || { echo "plist landed in the real home" >&2; exit 1; }
plistargs="$(/usr/bin/plutil -extract ProgramArguments json -o - "$WORK/user/Library/LaunchAgents/com.roosync.agent.plist")"
printf '%s' "$plistargs" | python3 -c 'import json,sys; assert json.load(sys.stdin) == [sys.argv[1], "agent"]' "$HELPER"
ax "$UIPID" click 'Toggle start at sign-in'
end=$((SECONDS+10))
while launchctl print "gui/$UID_NUM/com.roosync.agent" >/dev/null 2>&1 && ((SECONDS < end)); do sleep .5; done
! launchctl print "gui/$UID_NUM/com.roosync.agent" >/dev/null 2>&1 || { echo "job still loaded after off" >&2; ax "$UIPID" dump >/tmp/roosync-off-dump.txt 2>&1; exit 1; }
[ ! -e "$WORK/user/Library/LaunchAgents/com.roosync.agent.plist" ] || { echo "plist still present after off" >&2; exit 1; }
[ ! -e "$HOME/Library/LaunchAgents/com.roosync.agent.plist" ] || { echo "real-home plist appeared during the lane" >&2; exit 1; }
launchctl unsetenv STHOMEDIR
launchctl unsetenv ROOSYNC_STATE_DIR
GUIENV_SET=""
echo "GREEN login item"

gen_home "$WORK/aghome" $AGPORT 22111
AGSTATE="$WORK/state-agent"
HOME="$WORK/user" STHOMEDIR="$WORK/aghome" ROOSYNC_STATE_DIR="$AGSTATE" "$HELPER" agent >"$WORK/agent.log" 2>&1 &
AGENT=$!
await rest "$WORK/aghome" $AGPORT system/status
MYID1="$(rest "$WORK/aghome" $AGPORT system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
verify_engine() {
	[ -s "$AGSTATE/engine.pid" ] || return 1
	local pid; pid="$(cat "$AGSTATE/engine.pid")"
	[[ "$pid" =~ ^[0-9]+$ ]] || return 1
	[ "$(ps -p "$pid" -o comm= 2>/dev/null)" = "$ENGINE_CANON" ] || return 1
	[ "$(ps -p "$pid" -o ppid= 2>/dev/null | tr -d ' ')" = "$AGENT" ] || return 1
	case "$(ps -p "$pid" -ww -o command= 2>/dev/null)" in
		*"serve --home $WORK/aghome --no-browser") ;;
		*) return 1 ;;
	esac
	[ "$(lsof -nP -a -p "$pid" -iTCP@127.0.0.1:$AGPORT -sTCP:LISTEN -t 2>/dev/null)" = "$pid" ] || return 1
	return 0
}
await verify_engine
OLDPID="$(cat "$AGSTATE/engine.pid")"
kill -9 "$OLDPID"
end=$((SECONDS+25))
until verify_engine && [ "$(cat "$AGSTATE/engine.pid")" != "$OLDPID" ] && ! kill -0 "$OLDPID" 2>/dev/null; do
	((SECONDS < end)) || { echo "engine never restarted: old=$OLDPID" >&2; exit 1; }
	sleep .5
done
NEWPID="$(cat "$AGSTATE/engine.pid")"
await rest "$WORK/aghome" $AGPORT system/status
MYID2="$(rest "$WORK/aghome" $AGPORT system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
[ "$MYID1" = "$MYID2" ] || { echo "device id changed across restart" >&2; exit 1; }
echo "engine restart verified: old pid $OLDPID (ppid verified) -> new pid $NEWPID (ppid verified), same myID"
kill "$AGENT" 2>/dev/null || true
echo "GREEN agent restarts a killed engine"

echo "ALL GREEN: fresh profile and start sync pairing and folder sharing settings speed login item agent restarts a killed engine"
