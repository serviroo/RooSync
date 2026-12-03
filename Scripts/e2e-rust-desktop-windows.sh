#!/bin/bash
# RooSync Windows click suite: drives the real app on the 9950X3D (CS2-GEN4)
# through UIA in the interactive session. Prereqs: the PC is awake and leased
# (wake-gen4, gen4-lease), ssh cs2-gen4 works, C:\lane holds the bridge.
set -u
WORK="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_DIR="${CARGO_BUILD_BUILD_DIR:-$WORK/Desktop/target}"
EVIDENCE="$(mktemp -d /tmp/roosync-windows-lanes-XXXX)"

say() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "FAIL: $*" >&2; exit 1; }

ssh_win() { ssh cs2-gen4 "$@" 2>/dev/null; }
ps_win() {
	scp "$1" cs2-gen4:C:/lane/run-now.ps1 >/dev/null 2>&1
	ssh cs2-gen4 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\lane\run-now.ps1' 2>/dev/null | grep -vE "^\*\*|upgraded"
}

say "building the windows binary"
(cd "$WORK/Desktop" && cargo zigbuild --release --target x86_64-pc-windows-gnu >/dev/null 2>&1) || die "windows build failed"
EXE="$(ls -t "$BUILD_DIR"/x86_64-pc-windows-gnu/release/roosync.exe "$BUILD_DIR"/x86_64-pc-windows-gnu/release/deps/roosync-*.exe 2>/dev/null | grep -v '\.d$' | head -1)"
[ -n "$EXE" ] || die "no built exe found"
ssh cs2-gen4 'powershell -NoProfile -Command "Get-Process roosync -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue"' >/dev/null 2>&1
sleep 1
scp "$EXE" cs2-gen4:C:/lane/roosync.exe >/dev/null 2>&1 || die "could not deploy the app"

say "deploying lane scripts"
LANE_DIR="$WORK/Scripts/windows-lane"
for f in uiadriver.cs compile-driver.ps1 lane-runner.ps1 start-lanes.ps1 poll-bridge.ps1 cleanup.ps1 runner.ps1 setup-bridge.ps1; do
	scp "$LANE_DIR/$f" "cs2-gen4:C:/lane/$f" >/dev/null 2>&1 || die "could not deploy $f"
done
echo '. C:\lane\lane-runner.ps1' > "$EVIDENCE/payload-invoke.ps1"
scp "$EVIDENCE/payload-invoke.ps1" cs2-gen4:C:/lane/payload.ps1 >/dev/null 2>&1

say "compiling the uia driver"
ssh cs2-gen4 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\lane\compile-driver.ps1' 2>/dev/null | grep -q compiled || die "driver compile failed"

say "removing any existing firewall rule so the lane starts clean"
ssh cs2-gen4 'netsh advfirewall firewall delete rule name="RooSync"' >/dev/null 2>&1

say "cleaning and triggering lanes"
ssh cs2-gen4 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\lane\cleanup.ps1' >/dev/null 2>&1
ssh cs2-gen4 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\lane\start-lanes.ps1' >/dev/null 2>&1

say "waiting for lanes"
deadline=$(( $(date +%s) + 900 ))
out=""
while [ "$(date +%s)" -lt "$deadline" ]; do
	chunk="$(ssh cs2-gen4 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\lane\poll-bridge.ps1' 2>/dev/null | grep -vE '^\*\*|upgraded')"
	out="$out$chunk"
	echo "$chunk" | grep -q "==LANES-DONE==" && break
	sleep 20
done
echo "$out" | tail -120 | tee "$EVIDENCE/lanes.txt"
scp cs2-gen4:C:/lane/results.txt "$EVIDENCE/results.txt" >/dev/null 2>&1
if [ -s "$EVIDENCE/results.txt" ]; then
	greens="$(grep -c '^GREEN' "$EVIDENCE/results.txt")"
	fails="$(grep -c '^FAIL' "$EVIDENCE/results.txt")"
else
	greens="$(echo "$out" | grep -c '^GREEN')"
	fails="$(echo "$out" | grep -c '^FAIL')"
fi
ssh cs2-gen4 'netsh advfirewall firewall delete rule name="RooSync"' >/dev/null 2>&1
say "lanes: $greens green, $fails failed; evidence in $EVIDENCE"
[ "$fails" = 0 ] && [ "$greens" -gt 0 ]
