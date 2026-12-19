#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${1:?Expected an iOS app bundle directory}"
LICENSES_DIR="$ROOT/.build/third-party-licenses-v2.1.7"

[[ -s "$LICENSES_DIR/github.com/syncthing/syncthing/LICENSE" ]] || {
	printf '%s\n' 'Generate dependency notices with Scripts/collect-licenses.sh before archiving.' >&2
	exit 1
}
[[ -d "$APP_BUNDLE" ]] || {
	printf 'App bundle not found: %s\n' "$APP_BUNDLE" >&2
	exit 1
}
cp "$ROOT/LICENSE" "$ROOT/LICENSE-MPL-2.0" "$ROOT/THIRD_PARTY_NOTICES.md" "$APP_BUNDLE/"
mkdir -p "$APP_BUNDLE/third_party_licenses"
cp -R "$LICENSES_DIR/." "$APP_BUNDLE/third_party_licenses/"
