#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNCTHING_VERSION="v2.1.7"
SYNCTHING_COMMIT="d6d0181f7d466381c4b39ec8fd944c364f939b32"
GOMOBILE_VERSION="v0.0.0-20260410095206-2cfb76559b7b"
SOURCE_DIR="$ROOT/.build/syncthing-$SYNCTHING_VERSION"
FRAMEWORK="$ROOT/Frameworks/RooSyncCore.xcframework"

mkdir -p "$ROOT/.build" "$ROOT/Frameworks"
if [[ ! -d "$SOURCE_DIR/.git" ]]; then
	git clone --depth 1 --branch "$SYNCTHING_VERSION" \
		https://github.com/syncthing/syncthing.git "$SOURCE_DIR"
fi
actual_commit="$(git -C "$SOURCE_DIR" rev-parse HEAD)"
if [[ "$actual_commit" != "$SYNCTHING_COMMIT" ]]; then
	printf 'Syncthing source revision mismatch: expected %s, got %s\n' \
		"$SYNCTHING_COMMIT" "$actual_commit" >&2
	exit 1
fi

export PATH="$(go env GOPATH)/bin:$PATH"
go install "golang.org/x/mobile/cmd/gomobile@$GOMOBILE_VERSION"
gomobile init

PATCH_FILE="$ROOT/Core/syncthing-close-on-network-change.patch"
if git -C "$SOURCE_DIR" apply --reverse --check "$PATCH_FILE" >/dev/null 2>&1; then
	:
elif git -C "$SOURCE_DIR" apply --check "$PATCH_FILE" >/dev/null 2>&1; then
	git -C "$SOURCE_DIR" apply "$PATCH_FILE"
else
	printf 'the embedded Syncthing source drifted from the pinned close-on-network-change patch\n' >&2
	exit 1
fi

mkdir -p "$SOURCE_DIR/lib/roosyncmobile" "$SOURCE_DIR/lib/roospairing"
cp "$ROOT/Core/Go/bridge.go" "$SOURCE_DIR/lib/roosyncmobile/bridge.go"
cp "$ROOT/Core/Go/pairing.go" "$SOURCE_DIR/lib/roosyncmobile/pairing.go"
cp "$ROOT/Core/Pairing/invite.go" "$SOURCE_DIR/lib/roospairing/invite.go"
(
	cd "$SOURCE_DIR"
	rm -f "$SOURCE_DIR/lib/api/auto/gui.files.go"
	go test -tags noupgrade,noassets ./lib/roosyncmobile ./lib/roospairing
	go mod edit -require="golang.org/x/mobile@$GOMOBILE_VERSION"
	go mod download golang.org/x/mobile
	gomobile bind -trimpath -tags noupgrade,noassets -ldflags="-s -w" -target=ios,iossimulator -iosversion=18.0 \
		-bundleid=com.rooindustries.roosync.core \
		-o "$FRAMEWORK" github.com/syncthing/syncthing/lib/roosyncmobile
)
