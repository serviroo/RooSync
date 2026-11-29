#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNCTHING_VERSION="v2.1.7"
SYNCTHING_COMMIT="d6d0181f7d466381c4b39ec8fd944c364f939b32"
SOURCE_CACHE="$ROOT/.build/syncthing-$SYNCTHING_VERSION"
export PATH="$HOME/.local/go/bin:$PATH"
requested=${1:?usage: build-desktop-engine.sh <output-binary-path> [GOOS GOARCH]}
out_parent=$(cd -- "$(dirname -- "$requested")" && pwd -P)
OUT="$out_parent/$(basename -- "$requested")"
if [[ -e "$OUT" || -L "$OUT" ]]; then
	echo "refusing to overwrite the existing output $OUT; remove it or pick a fresh path" >&2
	exit 1
fi
TARGET_GOOS="${2:-${GOOS:-$(go env GOOS)}}"
TARGET_GOARCH="${3:-${GOARCH:-$(go env GOARCH)}}"

if [[ ! -d "$SOURCE_CACHE/.git" ]]; then
	BOOTSTRAP="$(mktemp -d /tmp/roosync-engine-bootstrap-XXXX)"
	git clone --quiet --filter=blob:none https://github.com/syncthing/syncthing "$BOOTSTRAP/clone"
	git -C "$BOOTSTRAP/clone" checkout --quiet "$SYNCTHING_COMMIT"
	mkdir -p "$(dirname "$SOURCE_CACHE")"
	mv "$BOOTSTRAP/clone" "$SOURCE_CACHE"
	rm -rf -- "$BOOTSTRAP"
fi
actual_commit="$(git -C "$SOURCE_CACHE" rev-parse HEAD)"
if [[ "$actual_commit" != "$SYNCTHING_COMMIT" ]]; then
	echo "syncthing source revision mismatch: expected $SYNCTHING_COMMIT, got $actual_commit" >&2
	exit 1
fi

WORK="$(mktemp -d /tmp/roosync-engine-build-XXXX)"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/src"
git -C "$SOURCE_CACHE" archive "$SYNCTHING_COMMIT" | tar -x -C "$WORK/src"
PATCH_FILE="$ROOT/Core/syncthing-profile-transactions.patch"
(
	cd "$WORK/src"
	git init -q .
	git apply "$PATCH_FILE" || { echo "the profile-transactions patch does not apply to the pinned commit" >&2; exit 1; }
)
mkdir -p "$WORK/src/lib/roospairing"
cp "$ROOT/Core/Pairing/invite.go" "$WORK/src/lib/roospairing/invite.go"
cp "$ROOT/Core/DesktopAPI/roosync.go" "$WORK/src/lib/api/roosync.go"

export PATH="$(go env GOPATH)/bin:$PATH"
(
	cd "$WORK/src"
	GOOS= GOARCH= go generate ./lib/api/auto
	CGO_ENABLED=0 GOOS="$TARGET_GOOS" GOARCH="$TARGET_GOARCH" go build \
		-trimpath -tags noupgrade \
		-ldflags "-s -w -X github.com/syncthing/syncthing/lib/build.Version=$SYNCTHING_VERSION" \
		-o "$OUT" ./cmd/syncthing
)
echo "desktop engine built at $OUT ($TARGET_GOOS/$TARGET_GOARCH, $SYNCTHING_VERSION+$SYNCTHING_COMMIT, noupgrade)"
