#!/usr/bin/env bash
set -euo pipefail
umask 077

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE_ID="com.rooindustries.roosync"
SYNCTHING_BIN="${SYNCTHING_BIN:-/opt/homebrew/opt/syncthing/bin/syncthing}"
RUN_ID="${GITHUB_RUN_ID:-$(date +%s)-$$}"
E2E_DIR="$ROOT/.build/e2e-pairing/$RUN_ID"
DERIVED_DATA="$E2E_DIR/DerivedData"
PEER_HOME="$E2E_DIR/peer-home"
PEER_VAULT="$E2E_DIR/peer-vault"
SIMULATOR_UDID=""
SIMULATOR_CREATED=0
PEER_PID=""
PEER2_PID=""
RESULTS=()

mkdir -p "$E2E_DIR"

free_port() {
	python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

APP_GUI_PORT="$(free_port)"
PEER_GUI_PORT="$(free_port)"
PEER_SYNC_PORT="$(free_port)"
FOLDER_ID="roosync-pairing-vault"

cleanup() {
	local status=$?
	trap - EXIT
	if [[ -n "$PEER2_PID" ]]; then
		kill "$PEER2_PID" >/dev/null 2>&1 || true
		wait "$PEER2_PID" >/dev/null 2>&1 || true
	fi
	if [[ -n "$PEER_PID" ]]; then
		kill "$PEER_PID" >/dev/null 2>&1 || true
		wait "$PEER_PID" >/dev/null 2>&1 || true
	fi
	if [[ -n "$SIMULATOR_UDID" ]]; then
		xcrun simctl terminate "$SIMULATOR_UDID" "$APP_BUNDLE_ID" >/dev/null 2>&1 || true
		if [[ "$SIMULATOR_CREATED" == 1 ]]; then
			xcrun simctl shutdown "$SIMULATOR_UDID" >/dev/null 2>&1 || true
			xcrun simctl delete "$SIMULATOR_UDID" >/dev/null 2>&1 || true
		fi
	fi
	printf 'pairing e2e results: %s\n' "${RESULTS[*]:-none}" >&2
	exit "$status"
}
trap cleanup EXIT

fail() {
	printf 'pairing e2e failure: %s\n' "$*" >&2
	exit 1
}

[[ -x "$SYNCTHING_BIN" ]] || fail "No Syncthing binary at $SYNCTHING_BIN"
framework_stale() {
	local framework="$ROOT/Frameworks/RooSyncCore.xcframework"
	[[ -d "$framework" ]] || return 0
	local newest
	newest="$(find "$ROOT/Core" "$ROOT/Scripts/build-core.sh" "$ROOT/Scripts/prepare-transfers.sh" -type f -newer "$framework" 2>/dev/null | head -1)"
	[[ -n "$newest" ]]
}
if framework_stale; then
	"$ROOT/Scripts/build-core.sh" >"$E2E_DIR/core-build.log" 2>&1 || {
		tail -30 "$E2E_DIR/core-build.log" >&2 || true
		fail "building the embedded core failed; see $E2E_DIR/core-build.log"
	}
fi
[[ -d "$ROOT/Frameworks/RooSyncCore.xcframework" ]] || fail "RooSyncCore.xcframework missing and build-core.sh did not produce it."

export PATH="/opt/homebrew/bin:$PATH"
xcodegen generate --spec "$ROOT/project.yml" --project "$ROOT" >/dev/null 2>&1 || (cd "$ROOT" && xcodegen >/dev/null)

DEVICE_TYPE="$(xcrun simctl list -j devicetypes | python3 -c 'import json,sys; data=json.load(sys.stdin)["devicetypes"]; items=[x for x in data if x["identifier"].startswith("com.apple.CoreSimulator.SimDeviceType.iPhone")]; preferred=[x for x in items if "Pro" in x["name"]]; print((preferred or items)[0]["identifier"])')"
IOS_RUNTIME="$(xcrun simctl list -j runtimes | python3 -c 'import json,sys; items=[x for x in json.load(sys.stdin)["runtimes"] if x.get("isAvailable") and x.get("platform") == "iOS"]; items.sort(key=lambda x: tuple(int(p) for p in x["version"].split("."))); print(items[-1]["identifier"])')"
SIMULATOR_UDID="$(xcrun simctl create "RooSync Pairing E2E $RUN_ID" "$DEVICE_TYPE" "$IOS_RUNTIME")"
SIMULATOR_CREATED=1
xcrun simctl boot "$SIMULATOR_UDID" >/dev/null 2>&1 || true
xcrun simctl bootstatus "$SIMULATOR_UDID" -b

xcodebuild -project "$ROOT/RooSync.xcodeproj" -scheme RooSync \
	-destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
	-derivedDataPath "$DERIVED_DATA" CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build-for-testing \
	>"$E2E_DIR/build.log" 2>&1 || {
	grep -nE 'error:|BUILD FAILED|TEST BUILD FAILED' "$E2E_DIR/build.log" | tail -40 >&2 || true
	fail "build-for-testing failed; see $E2E_DIR/build.log"
}
RESULTS+=("build:green")

mkdir -p "$PEER_HOME" "$PEER_VAULT"
STNORESTART=1 STNOUPGRADE=1 "$SYNCTHING_BIN" serve --home "$PEER_HOME" --no-browser \
	--gui-address="127.0.0.1:$PEER_GUI_PORT" >"$PEER_HOME/log.txt" 2>&1 &
PEER_PID=$!
for _ in $(seq 1 60); do
	[[ -f "$PEER_HOME/config.xml" ]] && curl --noproxy '*' -fsS -o /dev/null "http://127.0.0.1:$PEER_GUI_PORT/rest/noauth/health" 2>/dev/null && break
	sleep 1
done
curl --noproxy '*' -fsS -o /dev/null "http://127.0.0.1:$PEER_GUI_PORT/rest/noauth/health" || fail "peer REST did not start"
PEER_API_KEY="$(python3 - "$PEER_HOME/config.xml" <<'PY'
import sys, xml.etree.ElementTree as ET
node = ET.parse(sys.argv[1]).getroot().find("./gui/apikey")
print(node.text if node is not None and node.text else "")
PY
)"
[[ -n "$PEER_API_KEY" ]] || fail "peer API key missing"

peer_api() {
	local method=$1 route=$2 body=${3:-}
	if [[ -n "$body" ]]; then
		curl --noproxy '*' -fsS -X "$method" -H "X-API-Key: $PEER_API_KEY" -H 'Content-Type: application/json' --data-binary "$body" "http://127.0.0.1:$PEER_GUI_PORT$route"
	else
		curl --noproxy '*' -fsS -X "$method" -H "X-API-Key: $PEER_API_KEY" "http://127.0.0.1:$PEER_GUI_PORT$route"
	fi
}

python3 - "$PEER_GUI_PORT" "$PEER_API_KEY" "$PEER_SYNC_PORT" <<'PY'
import json, sys, urllib.request
port, key, sync_port = sys.argv[1], sys.argv[2], sys.argv[3]
req = urllib.request.Request(f"http://127.0.0.1:{port}/rest/config/options", headers={"X-API-Key": key})
opts = json.load(urllib.request.urlopen(req))
opts['globalAnnounceEnabled'] = False
opts['localAnnounceEnabled'] = False
opts['relaysEnabled'] = False
opts['natEnabled'] = False
opts['listenAddresses'] = [f'tcp://0.0.0.0:{sync_port}']
put = urllib.request.Request(f"http://127.0.0.1:{port}/rest/config/options", data=json.dumps(opts).encode(), headers={"X-API-Key": key, "Content-Type": "application/json"}, method="PUT")
urllib.request.urlopen(put)
PY
peer_api POST /rest/config/folders "{\"id\": \"$FOLDER_ID\", \"label\": \"Pairing Vault\", \"path\": \"$PEER_VAULT\", \"type\": \"sendreceive\", \"devices\": []}" >/dev/null
sleep 3
PEER_ID="$(peer_api GET /rest/system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
[[ -n "$PEER_ID" ]] || fail "peer device ID missing"
RESULTS+=("peer:up")

TAILSCALE_CLI="$(command -v tailscale 2>/dev/null || true)"
if [[ -z "$TAILSCALE_CLI" && -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]]; then
	TAILSCALE_CLI=/Applications/Tailscale.app/Contents/MacOS/Tailscale
fi
[[ -n "$TAILSCALE_CLI" ]] || fail "no Tailscale CLI found; install and sign in to Tailscale first"
TAILSCALE_IP="$("$TAILSCALE_CLI" ip -4 2>/dev/null || true)"
[[ -n "$TAILSCALE_IP" ]] || fail "the signed-in Tailscale CLI reported no IPv4 address for this device; sign in to Tailscale first"

ENDPOINT="$TAILSCALE_IP:$PEER_SYNC_PORT"
ENCODED_ENDPOINT="$(python3 -c 'import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1], safe=""))' "$ENDPOINT")"
INVITE="roosync://pair/v1?id=$PEER_ID&endpoint=$ENCODED_ENDPOINT"
APP_GUI="127.0.0.1:$APP_GUI_PORT"
export SIMCTL_CHILD_STGUIADDRESS="$APP_GUI" TEST_RUNNER_ROOSYNC_TEST_GUI_ADDRESS="$APP_GUI"

XCTESTRUN="$(find "$DERIVED_DATA/Build/Products" -maxdepth 1 -name '*.xctestrun' | head -1)"
[[ -f "$XCTESTRUN" ]] || fail "xctestrun file missing"
PATCHED_XCTESTRUN="$XCTESTRUN"
LAN_MARKER_PREFIX="lan-marker-$RUN_ID"
ROOSYNC_FIXTURE_PEER_API_KEY="$PEER_API_KEY" python3 - "$XCTESTRUN" "$PATCHED_XCTESTRUN" "$INVITE" "$PEER_ID" "$ENDPOINT" "$APP_GUI" "$FOLDER_ID" \
	"127.0.0.1:$PEER_GUI_PORT" "$PEER_VAULT" "$LAN_MARKER_PREFIX" <<'PY'
import os, plistlib, sys
src, dst, invite, peer_id, endpoint, gui, folder, peer_gui, peer_vault, marker_prefix = sys.argv[1:]
with open(src, "rb") as handle:
    plist = plistlib.load(handle)
env = {
    "ROOSYNC_PAIRING_INVITE": invite,
    "ROOSYNC_PAIRING_PEER_ID": peer_id,
    "ROOSYNC_PAIRING_ENDPOINT": endpoint,
    "ROOSYNC_TEST_GUI_ADDRESS": gui,
    "ROOSYNC_PAIRING_FOLDER_ID": folder,
    "ROOSYNC_PAIRING_PEER_GUI": peer_gui,
    "ROOSYNC_PAIRING_PEER_API_KEY": os.environ["ROOSYNC_FIXTURE_PEER_API_KEY"],
    "ROOSYNC_PAIRING_PEER_VAULT": peer_vault,
    "ROOSYNC_PAIRING_LAN_MARKER_PREFIX": marker_prefix,
}
for key, value in plist.items():
    if isinstance(value, dict) and "EnvironmentVariables" in value:
        value["EnvironmentVariables"].update(env)
    if isinstance(value, dict):
        for subkey, subvalue in value.items():
            if isinstance(subvalue, dict) and "EnvironmentVariables" in subvalue:
                subvalue["EnvironmentVariables"].update(env)
with open(dst, "wb") as handle:
    plistlib.dump(plist, handle)
PY

run_test() {
	local name=$1 test_id=$2
	if xcodebuild CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test-without-building -xctestrun "$PATCHED_XCTESTRUN" \
		-destination "platform=iOS Simulator,id=$SIMULATOR_UDID" \
		-only-testing:"RooSyncUITests/RooSyncUITests/$test_id" \
		-resultBundlePath "$E2E_DIR/$name.xcresult" >"$E2E_DIR/$name.log" 2>&1; then
		RESULTS+=("$test_id:green")
		return 0
	fi
	RESULTS+=("$test_id:red")
	grep -nE 'error:|failed|XCTAssert' "$E2E_DIR/$name.log" | tail -30 >&2 || true
	return 1
}

app_config_path() {
	local data
	data="$(xcrun simctl get_app_container "$SIMULATOR_UDID" "$APP_BUNDLE_ID" data 2>/dev/null || true)"
	[[ -n "$data" ]] && printf '%s/Library/Application Support/RooSync/config/config.xml' "$data"
}

app_api_key() {
	local config
	config="$(app_config_path)"
	[[ -f "$config" ]] || return 1
	python3 - "$config" <<'PY'
import sys, xml.etree.ElementTree as ET
node = ET.parse(sys.argv[1]).getroot().find("./gui/apikey")
print(node.text if node is not None and node.text else "")
PY
}

app_api() {
	local method=$1 route=$2 key=$3
	curl --noproxy '*' -fsS -X "$method" -H "X-API-Key: $key" "http://$APP_GUI$route"
}

wait_for_app_key() {
	for _ in $(seq 1 60); do
		local key
		key="$(app_api_key 2>/dev/null || true)"
		if [[ -n "$key" ]] && curl --noproxy '*' -fsS -o /dev/null -H "X-API-Key: $key" "http://$APP_GUI/rest/system/status" 2>/dev/null; then
			printf '%s' "$key"
			return 0
		fi
		sleep 1
	done
	return 1
}

relaunch_app() {
	xcrun simctl terminate "$SIMULATOR_UDID" "$APP_BUNDLE_ID" >/dev/null 2>&1 || true
	SIMCTL_CHILD_STGUIADDRESS="$APP_GUI" xcrun simctl launch "$SIMULATOR_UDID" "$APP_BUNDLE_ID" >/dev/null 2>&1 || true
}

failures=0

run_test privacy testPrivacyPolicyOpensFromSettings || failures=$((failures+1))
run_test qr testFirstRunQRCodeOpensAndCancels || failures=$((failures+1))
run_test negatives testPairingRejectsNonTailnetAndGarbageDeepLinks || failures=$((failures+1))
run_test self testPairingSelfInviteFailsOnConnect || failures=$((failures+1))
run_test cancel testPairingDeepLinkCancelLeavesNoPeer || failures=$((failures+1))

relaunch_app
KEY="$(wait_for_app_key || true)"
[[ -n "$KEY" ]] || fail "app REST never became available"
DEVICE_COUNT="$(app_api GET /rest/config/devices "$KEY" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))' 2>/dev/null || echo -1)"
[[ "$DEVICE_COUNT" == 1 ]] || fail "after negative and cancel runs the app has $DEVICE_COUNT devices, expected only itself"
RESULTS+=("peers-after-negatives:$DEVICE_COUNT")

run_test connect testPairingDeepLinkConnectAddsPeerAndReimportIsIdempotent || failures=$((failures+1))
relaunch_app
KEY="$(wait_for_app_key || true)"
[[ -n "$KEY" ]] || fail "app REST unavailable after connect"

cat > "$E2E_DIR/check_pin.py" <<'PY'
import json, sys
peer_id, want_addr, want_net = sys.argv[1], sys.argv[2], sys.argv[3]
devices = json.load(open(sys.argv[4]))
matches = [d for d in devices if d["deviceID"] == peer_id]
if len(matches) != 1:
    print(f"peer-count:{len(matches)}")
    raise SystemExit(1)
d = matches[0]
print(f"addresses:{sorted(d.get('addresses') or [])} networks:{sorted(d.get('allowedNetworks') or [])} autoAccept:{d.get('autoAcceptFolders')} introducer:{d.get('introducer')}")
ok = (d.get("addresses") == [want_addr] and d.get("allowedNetworks") == [want_net]
      and d.get("autoAcceptFolders") is False and d.get("introducer") is False)
raise SystemExit(0 if ok else 1)
PY
app_api GET /rest/config/devices "$KEY" > "$E2E_DIR/app-devices.json" || fail "could not read app devices"
PIN_REPORT="$(python3 "$E2E_DIR/check_pin.py" "$PEER_ID" "tcp://$ENDPOINT" "$TAILSCALE_IP/32" "$E2E_DIR/app-devices.json" 2>/dev/null)" && PIN_OK=yes || PIN_OK=no
printf 'pin report: %s\n' "$PIN_REPORT" >&2
[[ "$PIN_OK" == yes ]] || fail "the saved peer pin is wrong: $PIN_REPORT"
RESULTS+=("pin:exact")
app_api GET /rest/config/folders "$KEY" | python3 -c 'import json,sys; assert not any(d["deviceID"] == sys.argv[1] for f in json.load(sys.stdin) for d in f["devices"])' "$PEER_ID" || fail "Pairing shared a folder before approval"

APP_ID="$(app_api GET /rest/system/status "$KEY" | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')"
peer_api POST /rest/config/devices "{\"deviceID\": \"$APP_ID\", \"name\": \"simulator-app\", \"addresses\": [\"dynamic\"], \"compression\": \"metadata\", \"introducer\": false, \"autoAcceptFolders\": false}" >/dev/null
folder_json="$(peer_api GET "/rest/config/folders/$FOLDER_ID" | python3 -c "
import json, sys
f = json.load(sys.stdin)
f['devices'] = [{'deviceID': '$APP_ID'}, {'deviceID': '$PEER_ID'}]
print(json.dumps(f))")"
peer_api PUT "/rest/config/folders/$FOLDER_ID" "$folder_json" >/dev/null
RESULTS+=("peer-approved-and-shared")

run_test accept testPairingAcceptSharedFolder || failures=$((failures+1))
relaunch_app
sleep 3

echo "sentinel-from-peer $RUN_ID" > "$PEER_VAULT/peer-note.txt"
peer_api POST "/rest/db/scan?folder=$FOLDER_ID" >/dev/null || true
APP_DATA="$(xcrun simctl get_app_container "$SIMULATOR_UDID" "$APP_BUNDLE_ID" data)"
received=0
for _ in $(seq 1 60); do
	found="$(find "$APP_DATA" -name 'peer-note.txt' 2>/dev/null | head -1 || true)"
	if [[ -n "$found" ]] && grep -q "sentinel-from-peer $RUN_ID" "$found" 2>/dev/null; then
		received=1
		printf '%s' "$found" > "$E2E_DIR/app-note-path"
		break
	fi
	sleep 2
done
[[ "$received" == 1 ]] || fail "the peer sentinel never arrived in the app container"
RESULTS+=("transfer-peer-to-app:green")

app_note="$(cat "$E2E_DIR/app-note-path")"
app_vault="$(dirname "$app_note")"
widget_after=$(python3 -c 'import time; print(time.time())')
echo "sentinel-from-app $RUN_ID" > "$app_vault/app-note.txt"
relaunch_app
sleep 2
app_api POST "/rest/db/scan?folder=$FOLDER_ID" "$KEY" >/dev/null || true
returned=0
for _ in $(seq 1 60); do
	if [[ -f "$PEER_VAULT/app-note.txt" ]] && grep -q "sentinel-from-app $RUN_ID" "$PEER_VAULT/app-note.txt" 2>/dev/null; then
		returned=1
		break
	fi
	sleep 2
done
[[ "$returned" == 1 ]] || fail "the app sentinel never arrived on the peer"
RESULTS+=("transfer-app-to-peer:green")

group="$(xcrun simctl get_app_container "$SIMULATOR_UDID" "$APP_BUNDLE_ID" group.com.rooindustries.roosync 2>/dev/null || true)"
[[ -n "$group" ]] || fail "the app group container is unavailable"
widget_ok=0
for _ in $(seq 1 30); do
	if [[ -f "$group/widget-snapshot.json" ]] && python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); assert any(f["id"]==sys.argv[2] for f in s["folders"]) and s["pendingCount"]==0 and s.get("lastConfirmedAt") is not None and s["lastConfirmedAt"] + 978307200 >= float(sys.argv[3]) and not s["transferStateStale"]' "$group/widget-snapshot.json" "$FOLDER_ID" "$widget_after" 2>/dev/null; then
		widget_ok=1
		break
	fi
	sleep 2
done
[[ "$widget_ok" == 1 ]] || fail "the shared widget snapshot never confirmed the transferred folder"

run_test picker testPairingFolderPickerSharesExactlyTheChosenFolder || failures=$((failures+1))
relaunch_app
KEY="$(wait_for_app_key || true)"
[[ -n "$KEY" ]] || fail "app REST unavailable for picker verification"
app_api GET /rest/config/folders "$KEY" > "$E2E_DIR/app-folders-after-picker.json" || fail "could not read app folders for picker verification"
python3 - "$PEER_ID" "$E2E_DIR/app-folders-after-picker.json" "$FOLDER_ID" <<'PY' && RESULTS+=("picker-verify:green") || { RESULTS+=("picker-verify:red"); failures=$((failures+1)); }
import json, sys
peer_id, path, vault = sys.argv[1], sys.argv[2], sys.argv[3]
folders = json.load(open(path))
shared_with_peer = []
for folder in folders:
    devices = [d.get("deviceID") for d in folder.get("devices", [])]
    if peer_id in devices:
        shared_with_peer.append(folder["id"])
print(f"folders shared with peer: {shared_with_peer}")
ids = [f["id"] for f in folders]
assert "picker-test-folder" in ids, f"picker-test-folder missing from config: {ids}"
assert "picker-test-private" in ids, f"picker-test-private missing from config: {ids}"
if "picker-test-folder" not in shared_with_peer:
    print("picker-test-folder missing peer share", file=sys.stderr)
    raise SystemExit(1)
for folder in folders:
    devices = [d.get("deviceID") for d in folder.get("devices", [])]
    if folder["id"] == "picker-test-folder":
        assert devices.count(peer_id) == 1, f"picker-test-folder must contain the peer exactly once: {devices}"
    if folder["id"] == "picker-test-private":
        assert peer_id not in devices, f"picker-test-private must never gain the peer: {devices}"
unexpected = [f for f in shared_with_peer if f not in ("picker-test-folder", vault)]
if unexpected:
    print(f"peer unexpectedly also in: {unexpected}", file=sys.stderr)
    raise SystemExit(1)
PY

run_test lan testPairingLANPolicyDisconnectAndRestore || failures=$((failures+1))
APP_DATA="$(xcrun simctl get_app_container "$SIMULATOR_UDID" "$APP_BUNDLE_ID" data)"
lan_marker="$(find "$APP_DATA" -name "$LAN_MARKER_PREFIX-*.txt" 2>/dev/null | head -1 || true)"
if [[ -n "$lan_marker" ]] && grep -q "lan-marker $LAN_MARKER_PREFIX-" "$lan_marker" 2>/dev/null; then
	RESULTS+=("lan-marker-in-app-container:green")
else
	RESULTS+=("lan-marker-in-app-container:red")
	failures=$((failures+1))
fi
relaunch_app
KEY="$(wait_for_app_key || true)"
[[ -n "$KEY" ]] || fail "app REST unavailable after the LAN policy test"
app_api GET /rest/config/devices "$KEY" > "$E2E_DIR/app-devices-after-lan.json" || fail "could not read app devices after the LAN policy test"
PIN_REPORT="$(python3 "$E2E_DIR/check_pin.py" "$PEER_ID" "tcp://$ENDPOINT" "$TAILSCALE_IP/32" "$E2E_DIR/app-devices-after-lan.json" 2>/dev/null)" && PIN_OK=yes || PIN_OK=no
printf 'pin report after LAN restore: %s\n' "$PIN_REPORT" >&2
if [[ "$PIN_OK" == yes ]]; then
	RESULTS+=("pin-restored-after-lan:exact")
else
	RESULTS+=("pin-restored-after-lan:red")
	failures=$((failures+1))
fi

OFFER_FOLDER_ID="roosync-two-offers"
OFFER_HOME="$E2E_DIR/offer-peer"
read -r PEER2_GUI_PORT PEER2_SYNC_PORT < <(python3 -c 'import socket; a=socket.socket(); b=socket.socket(); a.bind(("127.0.0.1",0)); b.bind(("127.0.0.1",0)); print(a.getsockname()[1], b.getsockname()[1]); a.close(); b.close()') || fail "no free ports for the second peer"
for port in "$PEER2_GUI_PORT" "$PEER2_SYNC_PORT"; do
	[[ "$port" =~ ^[0-9]+$ && "$port" != 8384 && "$port" != "$APP_GUI_PORT" && "$port" != "$PEER_GUI_PORT" && "$port" != "$PEER_SYNC_PORT" ]] || fail "second peer port $port is unusable"
done
mkdir -p "$OFFER_HOME" "$E2E_DIR/offer-vault-first" "$E2E_DIR/offer-vault-other"
STNODEFAULTFOLDER=1 "$SYNCTHING_BIN" generate --home "$OFFER_HOME" >/dev/null 2>&1 || fail "second peer config generation failed"
PEER2_API_KEY="$(python3 - "$OFFER_HOME/config.xml" "$PEER2_GUI_PORT" "$PEER2_SYNC_PORT" <<'PY'
import sys, xml.etree.ElementTree as ET
path, gui_port, sync_port = sys.argv[1:]
tree = ET.parse(path)
gui, opts = tree.getroot().find("gui"), tree.getroot().find("options")
def child(parent, tag):
    node = parent.find(tag)
    return node if node is not None else ET.SubElement(parent, tag)
child(gui, "address").text = f"127.0.0.1:{gui_port}"
for node in opts.findall("listenAddress"):
    opts.remove(node)
ET.SubElement(opts, "listenAddress").text = f"tcp://127.0.0.1:{sync_port}"
for tag in ("globalAnnounceEnabled", "localAnnounceEnabled", "natEnabled", "relaysEnabled"):
    child(opts, tag).text = "false"
tree.write(path)
print(gui.findtext("apikey") or "")
PY
)" || fail "second peer config could not be prepared"
[[ -n "$PEER2_API_KEY" ]] || fail "second peer API key missing"
STNORESTART=1 STNOUPGRADE=1 "$SYNCTHING_BIN" serve --home "$OFFER_HOME" --no-browser >"$OFFER_HOME/log.txt" 2>&1 &
PEER2_PID=$!
peer2_api() { ( PEER_GUI_PORT="$PEER2_GUI_PORT"; PEER_API_KEY="$PEER2_API_KEY"; peer_api "$@" ); }
for _ in $(seq 1 60); do
	curl --noproxy '*' -fsS -o /dev/null "http://127.0.0.1:$PEER2_GUI_PORT/rest/noauth/health" 2>/dev/null && break
	sleep 1
done
PEER2_ID="$(peer2_api GET /rest/system/status | python3 -c 'import json,sys; print(json.load(sys.stdin)["myID"])')" || fail "second peer REST did not start"
[[ -n "$PEER2_ID" && "$PEER2_ID" != "$PEER_ID" && "$PEER2_ID" != "$APP_ID" ]] || fail "second peer device ID missing or not distinct"
curl --noproxy '*' -fsS -o /dev/null -X POST -H "X-API-Key: $KEY" -H 'Content-Type: application/json' \
	--data-binary "{\"deviceID\": \"$PEER2_ID\", \"name\": \"Other Offer Peer\", \"addresses\": [\"tcp://127.0.0.1:$PEER2_SYNC_PORT\"], \"introducer\": false, \"autoAcceptFolders\": false}" \
	"http://$APP_GUI/rest/config/devices" || fail "could not register the second peer on the app"
peer2_api POST /rest/config/devices "{\"deviceID\": \"$APP_ID\", \"name\": \"simulator-app\", \"addresses\": [\"dynamic\"], \"compression\": \"metadata\", \"introducer\": false, \"autoAcceptFolders\": false}" >/dev/null || fail "second peer could not approve the app"
offer_folder() { printf '{"id": "%s", "label": "%s", "path": "%s", "type": "sendreceive", "devices": [{"deviceID": "%s"}, {"deviceID": "%s"}]}' "$OFFER_FOLDER_ID" "$1" "$2" "$APP_ID" "$3"; }
peer_api POST /rest/config/folders "$(offer_folder "First Offered Vault" "$E2E_DIR/offer-vault-first" "$PEER_ID")" >/dev/null || fail "first peer could not offer the folder"
peer2_api POST /rest/config/folders "$(offer_folder "Other Offered Vault" "$E2E_DIR/offer-vault-other" "$PEER2_ID")" >/dev/null || fail "second peer could not offer the folder"
offers_ready=no
for _ in $(seq 1 90); do
	if app_api GET /rest/cluster/pending/folders "$KEY" 2>/dev/null | python3 -c 'import json,sys; o=json.load(sys.stdin).get(sys.argv[1],{}).get("offeredBy",{}); sys.exit(0 if sorted(o)==sorted(sys.argv[2:]) else 1)' "$OFFER_FOLDER_ID" "$PEER_ID" "$PEER2_ID" 2>/dev/null; then
		offers_ready=yes
		break
	fi
	sleep 2
done
[[ "$offers_ready" == yes ]] || fail "the app never saw both peers offering $OFFER_FOLDER_ID"
RESULTS+=("two-offers-pending:both")

run_test two-offers testPairingAcceptsBothOffersForOneFolder || failures=$((failures+1))
relaunch_app
KEY="$(wait_for_app_key || true)"
[[ -n "$KEY" ]] || fail "app REST unavailable after the two-offer test"
APP_DATA="$(xcrun simctl get_app_container "$SIMULATOR_UDID" "$APP_BUNDLE_ID" data)"
cat > "$E2E_DIR/check_two_offers.py" <<'PY'
import json, os, sys
folders_path, vaults, fid, *ids = sys.argv[1:]
labels = ("First Offered Vault", "Other Offered Vault")
matches = [f for f in json.load(open(folders_path)) if f.get("id") == fid]
folder = matches[0] if len(matches) == 1 else {}
leaf = os.path.basename((folder.get("path") or "").rstrip("/"))
devices = [d.get("deviceID") for d in folder.get("devices") or []]
dirs = sorted(n for n in os.listdir(vaults) if n.startswith(labels) and os.path.isdir(os.path.join(vaults, n))) if os.path.isdir(vaults) else []
print(f"matches:{len(matches)} label:{folder.get('label')!r} leaf:{leaf!r} devices:{len(devices)} vault-dirs:{dirs}")
ok = (len(matches) == 1 and folder.get("label") == labels[0] and leaf == labels[0]
      and len(devices) == len(ids) and sorted(devices) == sorted(ids) and len(dirs) == 1)
raise SystemExit(0 if ok else 1)
PY
TWO_OFFERS_OK=no
for _ in $(seq 1 15); do
	if app_api GET /rest/config/folders "$KEY" > "$E2E_DIR/app-folders-two-offers.json" 2>/dev/null &&
		TWO_OFFERS_REPORT="$(python3 "$E2E_DIR/check_two_offers.py" "$E2E_DIR/app-folders-two-offers.json" "$APP_DATA/Documents/Vaults" "$OFFER_FOLDER_ID" "$APP_ID" "$PEER_ID" "$PEER2_ID" 2>&1)"; then
		TWO_OFFERS_OK=yes
		break
	fi
	sleep 2
done
printf 'two offers report: %s\n' "${TWO_OFFERS_REPORT:-none}" >&2
if [[ "$TWO_OFFERS_OK" == yes ]]; then
	RESULTS+=("two-offers-one-path-both-shared:green")
else
	RESULTS+=("two-offers-one-path-both-shared:red")
	failures=$((failures+1))
fi

relaunch_app
KEY="$(wait_for_app_key || true)"
[[ -n "$KEY" ]] || fail "app REST unavailable before the untrusted lane"
curl --noproxy '*' -fsS -X PATCH -H "X-API-Key: $KEY" -H 'Content-Type: application/json' --data-binary '{"untrusted": true}' "http://$APP_GUI/rest/config/devices/$PEER_ID" >/dev/null || fail "could not mark the peer untrusted in the app"
mkdir -p "$E2E_DIR/already-encrypted-folder"
curl --noproxy '*' -fsS -X POST -H "X-API-Key: $KEY" -H 'Content-Type: application/json' --data-binary '{"id":"picker-already-encrypted","label":"Already Encrypted","path":"'"$E2E_DIR/already-encrypted-folder"'","type":"receiveencrypted"}' "http://$APP_GUI/rest/config/folders" >/dev/null || fail "could not seed the receiveencrypted fixture folder in the app"
sleep 4
RESULTS+=("peer-untrusted:patched")

run_test encryption testPairingEncryptedShareToUntrustedPeer || failures=$((failures+1))
relaunch_app
KEY="$(wait_for_app_key || true)"
[[ -n "$KEY" ]] || fail "app REST unavailable for encryption verification"
app_api GET /rest/config/folders "$KEY" > "$E2E_DIR/app-folders-after-encryption.json" || fail "could not read app folders after encryption"
python3 - "$PEER_ID" "$E2E_DIR/app-folders-after-encryption.json" <<'PY' && RESULTS+=("encryption-verify:green") || { RESULTS+=("encryption-verify:red"); failures=$((failures+1)); }
import json, sys
peer_id = sys.argv[1]
folders = {f["id"]: f for f in json.load(open(sys.argv[2]))}
target = folders.get("picker-test-private")
assert target is not None, "picker-test-private missing from config"
entries = [d for d in target.get("devices", []) if d.get("deviceID") == peer_id]
assert len(entries) == 1, "expected exactly one membership for the peer in picker-test-private"
assert entries[0].get("encryptionPassword") == "e2e-synthetic-test-value", "the stored encryption password is not the exact synthetic fixture value"
recv = folders.get("picker-already-encrypted")
assert recv is not None, "picker-already-encrypted missing from config"
assert recv.get("type") == "receiveencrypted", "fixture folder type drifted"
rentries = [d for d in recv.get("devices", []) if d.get("deviceID") == peer_id]
assert len(rentries) == 1, "expected exactly one membership for the peer in picker-already-encrypted"
assert not rentries[0].get("encryptionPassword"), "receiveencrypted membership must carry no per-device password"
vault = folders.get("roosync-pairing-vault")
if vault is not None:
    leftover = [d for d in vault.get("devices", []) if d.get("deviceID") == peer_id and not d.get("encryptionPassword")]
    assert len(leftover) == 0, f"vault still has plaintext entries for the untrusted peer: {len(leftover)}"
print("encrypted membership verified without echoing the secret")
PY
python3 - "$E2E_DIR/app-folders-after-encryption.json" <<'PY'
import json, sys
folders = json.load(open(sys.argv[1]))
for f in folders:
    for d in f.get("devices", []):
        if d.get("encryptionPassword"):
            d["encryptionPassword"] = "<redacted>"
json.dump(folders, open(sys.argv[1], "w"))
PY

if (( failures > 0 )); then
	fail "$failures pairing test(s) red; see $E2E_DIR"
fi
printf 'pairing e2e green: %s\n' "${RESULTS[*]}"
