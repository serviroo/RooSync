#!/usr/bin/env bash
set -euo pipefail
umask 077

LIB="$HOME/.local/libexec/gen4-lib.sh"
[ -f "$LIB" ] || { echo "FAIL: $LIB is unavailable; refusing any Windows contact" >&2; exit 1; }
# shellcheck disable=SC1090
. "$LIB"
GEN4_SSH+=(-o StrictHostKeyChecking=yes -o UserKnownHostsFile="$HOME/.ssh/known_hosts.cs2-gen4" -o UpdateHostKeys=no -o ControlMaster=no -o ControlPath=none)

WORK="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LANE_DIR="$WORK/Scripts/windows-lane"
EVIDENCE="$(mktemp -d /tmp/roosync-windows-lanes-XXXX)"

say() { echo "[$(date +%H:%M:%S)] $*"; }
die() { echo "FAIL: $*" >&2; exit 1; }

REMOTE_OUT=""
remote_ps() {
	local rc=0
	REMOTE_OUT="$(gen4_win "powershell -NoProfile -EncodedCommand $1" 2>&1 | tr -d '\r')" || rc=$?
	return $rc
}
psenc() {
	{ printf '$ProgressPreference = "SilentlyContinue"\n'; cat; } | iconv -t UTF-16LE | base64 -w0
}
expect() {
	[ "$REMOTE_OUT" = "$1" ] || die "$2: $REMOTE_OUT"
}

say "building the windows binary"
cargo zigbuild --manifest-path "$WORK/Desktop/Cargo.toml" --locked --release --target x86_64-pc-windows-gnu >/dev/null
TD="$(cargo metadata --no-deps --format-version 1 --manifest-path "$WORK/Desktop/Cargo.toml" | python3 -c 'import json,sys; print(json.load(sys.stdin)["target_directory"])')"
EXE="$TD/x86_64-pc-windows-gnu/release/roosync.exe"
[ -f "$EXE" ] || die "no built roosync.exe at $EXE"

if [ -n "${ROOSYNC_ENGINE_EXE:-}" ]; then
	ENGINE="${ROOSYNC_ENGINE_EXE}"
	[ -f "$ENGINE" ] || die "supplied ROOSYNC_ENGINE_EXE $ENGINE does not exist"
	say "using supplied engine $ENGINE"
else
	say "building the windows engine"
	mkdir -p "$EVIDENCE/build"
	bash "$WORK/Scripts/build-desktop-engine.sh" "$EVIDENCE/build/roosync-engine.exe" windows amd64 >/dev/null
	ENGINE="$EVIDENCE/build/roosync-engine.exe"
fi

run="$(openssl rand -hex 8)"
task="RooSyncLane-$run"

say "locating the guest profile"
profile="$(gen4_win 'echo %USERPROFILE%' 2>/dev/null | tr -d '\r' | grep -m1 -E '^[A-Z]:\\[A-Za-z0-9_\\ .-]+$' || true)"
[ -n "$profile" ] || die "could not read a single normal absolute guest profile path"
case "$profile" in
	*[!A-Za-z0-9_:\\' '.-]*) die "guest profile path $profile is not a normal absolute path" ;;
esac
rdir="$profile\\RooSyncLane-$run"
scpdir="$(printf '%s' "$profile/RooSyncLane-$run" | tr '\\' '/')"
say "run root RooSyncLane-$run under the guest profile"

say "creating the fresh run root"
gen4_win "if exist \"$rdir\" (exit 3) else (mkdir \"$rdir\")" >/dev/null || die "run root RooSyncLane-$run already exists or cannot be created; refusing to reuse it"

owned=1
cleanup_staged=0
cleanup_attempted=0

run_remote_cleanup() {
	local out rc=0
	out="$(gen4_win "powershell -NoProfile -ExecutionPolicy Bypass -File \"$rdir\\cleanup.ps1\" -RunId $run" 2>&1 | tr -d '\r')" || rc=$?
	if [ $rc -ne 0 ] || [ "$out" != "cleaned" ]; then
		echo "CLEANUP-FAILED: $out" >&2
		return 1
	fi
	return 0
}

run_prestage_cleanup() {
	local payload
	payload="$(cat <<EOF | psenc
\$ErrorActionPreference = 'Stop'
\$root = Join-Path \$env:USERPROFILE 'RooSyncLane-$run'
if (-not (Test-Path \$root)) { 'absent'; exit 0 }
\$item = Get-Item \$root -Force
if (\$item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'run root is a reparse point' }
\$known = @('roosync.exe', 'roosync-engine.exe', 'uiadriver.exe', 'uiadriver.cs', 'lane-runner.ps1', 'runner.ps1', 'compile-driver.ps1', 'cleanup.ps1', 'UIAutomationClient.dll', 'UIAutomationTypes.dll', 'WindowsBase.dll')
\$entries = @(Get-ChildItem \$root -Force -ErrorAction Stop)
\$foreign = @(\$entries | Where-Object { \$known -cnotcontains \$_.Name })
if (\$foreign.Count -ne 0) { throw "run root holds entries this run did not stage: \$(\$foreign.Name -join ',')" }
Remove-Item \$root -Recurse -Force -ErrorAction Stop
'prestage-cleaned'
EOF
)"
	remote_ps "$payload" || { echo "CLEANUP-FAILED: $REMOTE_OUT" >&2; return 1; }
	case "$REMOTE_OUT" in
		absent|prestage-cleaned) return 0 ;;
		*) echo "CLEANUP-FAILED: unexpected output: $REMOTE_OUT" >&2; return 1 ;;
	esac
}

do_cleanup() {
	[ "$cleanup_attempted" = 0 ] || return 0
	cleanup_attempted=1
	if [ "$cleanup_staged" = 1 ]; then
		run_remote_cleanup
	else
		run_prestage_cleanup
	fi
}

on_exit() {
	local rc=$?
	trap - EXIT
	if ! do_cleanup; then
		echo "FAIL: remote cleanup incomplete; RooSyncLane-$run may remain on the test machine for manual inspection" >&2
		exit 1
	fi
	exit $rc
}
trap on_exit EXIT

say "staging the cleanup script first"
gen4_scp "${GEN4_SSH[@]}" "$LANE_DIR/cleanup.ps1" "cs2-gen4:$scpdir/cleanup.ps1" >/dev/null || die "could not stage cleanup.ps1"
cleanup_staged=1

say "staging binaries and scripts"
for f in roosync.exe roosync-engine.exe; do
	src="$EXE"; [ "$f" = roosync-engine.exe ] && src="$ENGINE"
	gen4_scp "${GEN4_SSH[@]}" "$src" "cs2-gen4:$scpdir/$f" >/dev/null || die "could not stage $f"
done
for f in lane-runner.ps1 runner.ps1 compile-driver.ps1 uiadriver.cs; do
	gen4_scp "${GEN4_SSH[@]}" "$LANE_DIR/$f" "cs2-gen4:$scpdir/$f" >/dev/null || die "could not stage $f"
done

say "compiling the uia driver"
compile_out="$(gen4_win "powershell -NoProfile -ExecutionPolicy Bypass -File \"$rdir\\compile-driver.ps1\"" 2>&1 | tr -d '\r')" || die "driver compile failed: $compile_out"
[ "$compile_out" = "compiled" ] || die "driver compile failed: $compile_out"

say "registering the one-time lane task"
reg="$(cat <<EOF | psenc
\$ErrorActionPreference = 'Stop'
\$cs = Get-CimInstance Win32_ComputerSystem
if (-not \$cs.UserName) { throw 'no interactive user is signed in' }
\$root = Join-Path \$env:USERPROFILE 'RooSyncLane-$run'
\$runner = Join-Path \$root 'runner.ps1'
\$action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f \$runner)
\$principal = New-ScheduledTaskPrincipal -UserId \$cs.UserName -LogonType Interactive -RunLevel Limited
\$taskdef = New-ScheduledTask -Action \$action -Principal \$principal
Register-ScheduledTask -TaskName "$task" -InputObject \$taskdef -ErrorAction Stop | Out-Null
'registered'
EOF
)"
remote_ps "$reg" || die "task registration failed: $REMOTE_OUT"
expect registered "task registration failed"

say "verifying the registered task identity"
verify="$(cat <<EOF | psenc
\$ErrorActionPreference = 'Stop'
\$root = Join-Path \$env:USERPROFILE 'RooSyncLane-$run'
\$runner = Join-Path \$root 'runner.ps1'
\$t = Get-ScheduledTask -TaskName "$task"
if (@(\$t.Actions).Count -ne 1) { throw 'unexpected action count' }
\$a = \$t.Actions[0]
if (\$a.Execute -cne 'powershell.exe') { throw 'unexpected action executable' }
if (\$a.Arguments -cne ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f \$runner)) { throw 'unexpected action arguments' }
if (\$t.Principal.LogonType -ne 'Interactive' -or \$t.Principal.RunLevel -ne 'Limited') { throw 'unexpected principal' }
\$cs = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not \$cs) { throw 'no interactive user signed in' }
\$csSid = ([System.Security.Principal.NTAccount]\$cs).Translate([System.Security.Principal.SecurityIdentifier]).Value
\$ownerId = \$t.Principal.UserId
\$ownerSid = \$ownerId
if (\$ownerId -cnotmatch '^S-1-') { \$ownerSid = ([System.Security.Principal.NTAccount]\$ownerId).Translate([System.Security.Principal.SecurityIdentifier]).Value }
if (\$ownerSid -cne \$csSid) { throw 'task principal differs from the interactive user' }
\$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
\$meSid = ([System.Security.Principal.NTAccount]\$me).Translate([System.Security.Principal.SecurityIdentifier]).Value
if (\$meSid -cne \$csSid) { throw 'ssh identity differs from the interactive user' }
'verified'
EOF
)"
remote_ps "$verify" || die "task identity verification failed: $REMOTE_OUT"
expect verified "task identity verification failed"

say "starting the lane task"
start="$(printf 'Start-ScheduledTask -TaskName "%s" -ErrorAction Stop; Write-Output "started"' "$task" | psenc)"
remote_ps "$start" || die "task start failed: $REMOTE_OUT"
expect started "task start failed"

say "waiting for the lane run"
deadline=$(( $(date +%s) + 1200 ))
while [ "$(date +%s)" -lt "$deadline" ]; do
	poll="$(gen4_win "if exist \"$rdir\\done.txt\" echo MARKER-DONE" 2>/dev/null | tr -d '\r')" || die "lost the connection to the test Windows during the run"
	if printf '%s\n' "$poll" | grep -q MARKER-DONE; then
		break
	fi
	sleep 15
done
poll="$(gen4_win "if exist \"$rdir\\done.txt\" echo MARKER-DONE" 2>/dev/null | tr -d '\r')" || die "lost the connection to the test Windows"
printf '%s\n' "$poll" | grep -q MARKER-DONE || die "lane run never wrote a done receipt"

say "fetching the receipt"
for f in done.txt results.txt log.txt; do
	gen4_scp "${GEN4_SSH[@]}" "cs2-gen4:$scpdir/$f" "$EVIDENCE/$f" >/dev/null 2>&1 || true
done
[ -s "$EVIDENCE/done.txt" ] || die "could not fetch done.txt"
[ -s "$EVIDENCE/results.txt" ] || die "could not fetch results.txt"

receipt_rc=0
bash "$LANE_DIR/check-results.sh" "$EVIDENCE" "$run" || receipt_rc=$?
if [ $receipt_rc -eq 0 ]; then
	say "windows lanes green; evidence in $EVIDENCE"
else
	say "receipt check failed; evidence in $EVIDENCE"
fi
exit $receipt_rc
