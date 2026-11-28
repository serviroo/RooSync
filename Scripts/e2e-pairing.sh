#!/usr/bin/env bash
set -euo pipefail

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
[[ -d "$ROOT/Frameworks/RooSyncCore.xcframework" ]] || "$ROOT/Scripts/build-core.sh" >/dev/null 2>&1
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
	-derivedDataPath "$DERIVED_DATA" CODE_SIGNING_ALLOWED=NO build-for-testing \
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

XCTESTRUN="$(find "$DERIVED_DATA/Build/Products" -maxdepth 1 -name '*.xctestrun' | head -1)"
[[ -f "$XCTESTRUN" ]] || fail "xctestrun file missing"
PATCHED_XCTESTRUN="$XCTESTRUN"
python3 - "$XCTESTRUN" "$PATCHED_XCTESTRUN" "$INVITE" "$PEER_ID" "$ENDPOINT" "$APP_GUI" "$FOLDER_ID" <<'PY'
import plistlib, sys
src, dst, invite, peer_id, endpoint, gui, folder = sys.argv[1:]
with open(src, "rb") as handle:
    plist = plistlib.load(handle)
env = {
    "ROOSYNC_PAIRING_INVITE": invite,
    "ROOSYNC_PAIRING_PEER_ID": peer_id,
    "ROOSYNC_PAIRING_ENDPOINT": endpoint,
    "ROOSYNC_TEST_GUI_ADDRESS": gui,
    "ROOSYNC_PAIRING_FOLDER_ID": folder,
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
	if xcodebuild test-without-building -xctestrun "$PATCHED_XCTESTRUN" \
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

if (( failures > 0 )); then
	fail "$failures pairing test(s) red; see $E2E_DIR"
fi
printf 'pairing e2e green: %s\n' "${RESULTS[*]}"
