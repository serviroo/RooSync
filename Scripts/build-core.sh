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

WORK="$(mktemp -d /tmp/roosync-core-build-XXXXXX)"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/src"
"$ROOT/Scripts/prepare-transfers.sh" "$SOURCE_DIR" "$SYNCTHING_COMMIT" "$WORK/src" mobile
BUILD_SOURCE="$WORK/src"

(
	cd "$BUILD_SOURCE"
	rm -f "$BUILD_SOURCE/lib/api/auto/gui.files.go"
	go test -tags noupgrade,noassets ./lib/roosyncmobile ./lib/roospairing
	go test -tags noupgrade,noassets ./lib/config -run '^TestRooDeviceNamePublicationOrders$'
	go test -tags noupgrade,noassets ./lib/model -run '^TestRoo(PressureCompletion|CompletionSnapshot)Orders$'
	go test -tags noupgrade,noassets ./lib/api -run '^TestRoo'
	go test -tags noupgrade,noassets ./internal/db/sqlite -run '^TestRoo'
	go test -tags noupgrade,noassets ./lib/discover -run '^TestRoo'
	go test -tags noupgrade,noassets ./lib/protocol -run '^TestCloseBeforeStart$'
	go test -tags noupgrade,noassets ./lib/connections -run '^TestAddedConnectionClosesOnlyOlderConnections$'
	go test -tags noupgrade,noassets ./lib/dialer -run '^TestRoo'
	go test -tags noupgrade,noassets ./lib/watchaggregator -run '^TestRoo'
)

if [[ -n "${ROOSYNC_ENGINE_KEY:-}" ]]; then
	cd "$ROOT"
	[[ ! -e "$FRAMEWORK" && ! -L "$FRAMEWORK" ]] || {
		echo "Expected a clean framework output before the CI build" >&2
		exit 1
	}
	if [[ "${ROOSYNC_ENGINE_HIT:-}" == true ]] &&
		python3 .github/actions/engine/cache.py restore "$ROOSYNC_ENGINE_KEY"; then
		echo "Reusing the tested iOS engine"
		exit 0
	fi
fi

export GOBIN="$WORK/bin"
export PATH="$GOBIN:$PATH"
go install "golang.org/x/mobile/cmd/gomobile@$GOMOBILE_VERSION" "golang.org/x/mobile/cmd/gobind@$GOMOBILE_VERSION"
(
	cd "$BUILD_SOURCE"
	go mod edit -require="golang.org/x/mobile@$GOMOBILE_VERSION"
	go mod download golang.org/x/mobile
	gomobile bind -trimpath -tags noupgrade,noassets -ldflags="-s -w" -target=ios,iossimulator -iosversion=18.0 \
		-bundleid=com.rooindustries.roosync.core \
		-o "$FRAMEWORK" github.com/syncthing/syncthing/lib/roosyncmobile
)
for slice in "$FRAMEWORK"/*/RooSyncCore.framework; do
	cp "$ROOT/Core/Go/PrivacyInfo.xcprivacy" "$slice/PrivacyInfo.xcprivacy"
done

if [[ -n "${ROOSYNC_ENGINE_KEY:-}" ]]; then
	python3 .github/actions/engine/cache.py save "$ROOSYNC_ENGINE_KEY"
fi
