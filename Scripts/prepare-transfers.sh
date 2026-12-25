#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_CACHE="${1:?usage: prepare-transfers.sh <source-cache> <commit> <destination> [mobile|desktop]}"
SYNCTHING_COMMIT="${2:?usage: prepare-transfers.sh <source-cache> <commit> <destination> [mobile|desktop]}"
DESTINATION="${3:?usage: prepare-transfers.sh <source-cache> <commit> <destination> [mobile|desktop]}"
PROFILE="${4:-mobile}"

actual_commit="$(git -C "$SOURCE_CACHE" rev-parse HEAD)"
if [[ "$actual_commit" != "$SYNCTHING_COMMIT" ]]; then
	printf 'syncthing source revision mismatch: expected %s, got %s\n' \
		"$SYNCTHING_COMMIT" "$actual_commit" >&2
	exit 1
fi

mkdir -p "$DESTINATION"
git -C "$SOURCE_CACHE" archive "$SYNCTHING_COMMIT" | tar -x -C "$DESTINATION"
(
	cd "$DESTINATION"
	git init -q .
	git apply --unidiff-zero "$ROOT/Core/syncthing-transfers.patch" || {
		echo "the transfers patch does not apply to the pinned commit" >&2
		exit 1
	}
	git apply "$ROOT/Core/syncthing-close-on-network-change.patch" || {
		echo "the close-on-network-change patch does not apply to the pinned commit" >&2
		exit 1
	}
	git apply "$ROOT/Core/syncthing-performance.patch" || {
		echo "the performance patch does not apply to the pinned commit" >&2
		exit 1
	}
	git apply "$ROOT/Core/syncthing-fast-stop.patch" || {
		echo "the fast-stop patch does not apply to the pinned commit" >&2
		exit 1
	}
	if [[ "$PROFILE" == "desktop" ]]; then
		git apply "$ROOT/Core/syncthing-profile-transactions.patch" || {
			echo "the profile-transactions patch does not apply to the pinned commit" >&2
			exit 1
		}
	fi
)
cp -a "$ROOT/Core/Transfers/lib/." "$DESTINATION/lib/"
if [[ -d "$ROOT/Core/Transfers/internal" ]]; then
	cp -a "$ROOT/Core/Transfers/internal/." "$DESTINATION/internal/"
fi
if [[ "$PROFILE" == "mobile" ]]; then
	mkdir -p "$DESTINATION/lib/roosyncmobile" "$DESTINATION/lib/roospairing"
	cp "$ROOT/Core/Go/"*.go "$DESTINATION/lib/roosyncmobile/"
	cp "$ROOT/Core/Pairing/invite.go" "$DESTINATION/lib/roospairing/"
fi
