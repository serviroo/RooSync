#!/usr/bin/env bash
set -euo pipefail

receipt=${1:?expected a receipt directory}
run=${2:?expected a run ID}
export LC_ALL=C
[[ -s "$receipt/done.txt" && -s "$receipt/results.txt" ]] || {
	printf 'Incomplete Windows test receipt for %s\n' "$run" >&2
	exit 1
}
diff -u <(printf '%s 0\n' "$run") <(sed 's/\r$//' "$receipt/done.txt")
diff -u <(sort <<'LANES'
GREEN fresh profile and start sync
GREEN tailscale detection
GREEN pairing and folder sharing
GREEN presence and rename
GREEN speeds
GREEN lan restrict and restore
GREEN schedule pause
GREEN login item on and off
GREEN firewall banner and allow
GREEN agent restarts a killed engine
LANES
) <(sed 's/\r$//' "$receipt/results.txt" | sort)
