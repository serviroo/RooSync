#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SYNCTHING_VERSION="v2.1.7"
SYNCTHING_COMMIT="d6d0181f7d466381c4b39ec8fd944c364f939b32"
SOURCE_DIR="$ROOT/.build/syncthing-$SYNCTHING_VERSION"
OUTPUT_DIR="${1:-$ROOT/.build/third-party-licenses-v2.1.7}"
export PATH="$(go env GOPATH)/bin:$PATH"

command -v go-licenses >/dev/null || {
	printf '%s\n' 'Install github.com/google/go-licenses v1.6.0 first.' >&2
	exit 1
}
[[ -d "$SOURCE_DIR/.git" ]] || {
	printf 'Syncthing source not found: %s\n' "$SOURCE_DIR" >&2
	exit 1
}

if [[ "$OUTPUT_DIR" != /* ]]; then
	OUTPUT_DIR="$PWD/$OUTPUT_DIR"
fi
[[ ! -e "$OUTPUT_DIR" ]] || {
	printf 'Third-party notices already exist: %s\n' "$OUTPUT_DIR" >&2
	exit 1
}
mkdir -p "$(dirname "$OUTPUT_DIR")"
WORK="$(mktemp -d /tmp/roosync-license-source-XXXXXX)"
trap 'rm -rf -- "$WORK"' EXIT
mkdir -p "$WORK/src"
"$ROOT/Scripts/prepare-transfers.sh" "$SOURCE_DIR" "$SYNCTHING_COMMIT" "$WORK/src" mobile
(
	cd "$WORK/src"
	go-licenses save ./... --save_path="$OUTPUT_DIR"
)
