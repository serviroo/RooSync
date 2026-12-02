#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ $# -gt 1 ]]; then
	printf 'usage: %s [fresh-output-dir]\n' "$0" >&2
	exit 2
fi

if [[ $# -eq 1 ]]; then
	case $1 in
		/*) OUT_DIR=$1 ;;
		*)  OUT_DIR="$(pwd)/$1" ;;
	esac
	if [[ -e $OUT_DIR ]]; then
		printf 'output path %s already exists; choose a fresh directory\n' "$OUT_DIR" >&2
		exit 1
	fi
	parent="$(dirname "$OUT_DIR")"
	[[ -d $parent ]] || { printf 'parent directory %s does not exist\n' "$parent" >&2; exit 1; }
	mkdir "$OUT_DIR"
else
	mkdir -p "$ROOT/build"
	OUT_DIR="$(mktemp -d "$ROOT/build/desktop.XXXXXXXX")"
fi

WORK="$(mktemp -d)"
cleanup() { rm -rf -- "${WORK:?}"; }
trap cleanup EXIT

printf 'packaging into %s\n' "$OUT_DIR"

collect_notices_for() {
	local os=$1 arch=$2 dest=$3
	mkdir -p "$dest"
	cp "$ROOT/LICENSE" "$dest/RooSync-LICENSE"
	local goroot golicense=""
	goroot="$(go env GOROOT)"
	for candidate in "$goroot/LICENSE" "$goroot/../LICENSE" "$goroot/../../LICENSE"; do
		if [[ -f "$candidate" ]]; then
			golicense="$candidate"
			break
		fi
	done
	if [[ -z "$golicense" ]]; then
		printf 'no LICENSE found in the Go toolchain at %s; cannot redistribute the engine without it\n' "$goroot" >&2
		return 1
	fi
	cp "$golicense" "$dest/Go-LICENSE"
	local listfile="$WORK/crates-$os-$arch.txt"
	(cd "$ROOT/Desktop" && cargo metadata --format-version 1 --locked 2>/dev/null) | python3 -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for pkg in data["packages"]:
    if pkg["name"] == "roosync":
        continue
    print("{}|{}|{}".format(pkg["name"], pkg["version"], pkg["manifest_path"]))
' | sort -u > "$listfile"
	if [[ ! -s "$listfile" ]]; then
		printf 'cargo metadata produced no dependency list for %s-%s\n' "$os" "$arch" >&2
		return 1
	fi
	local line path version dir name lic copied missing=0
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		path="${line%%|*}"
		dir="${line##*|}"
		dir="$(dirname "$dir")"
		[[ -n "$dir" && -d "$dir" ]] || {
			printf 'no crate directory for %s (%s-%s)\n' "$path" "$os" "$arch" >&2
			missing=1
			continue
		}
		name="${path//\//_}"
		copied=0
		for lic in "$dir"/LICENSE* "$dir"/COPYING* "$dir"/NOTICE* "$dir"/license*; do
			[[ -f "$lic" ]] || continue
			mkdir -p "$dest/$name"
			cp "$lic" "$dest/$name/"
			copied=1
		done
		if [[ $copied -eq 0 ]]; then
			printf 'no license text found for shipped dependency %s (%s-%s)\n' "$path" "$os" "$arch" >&2
			missing=1
		fi
	done < "$listfile"
	if [[ $missing -ne 0 ]]; then
		printf 'dependency notices incomplete for %s-%s; refusing to package\n' "$os" "$arch" >&2
		return 1
	fi
}

rust_target_for() {
	case "$1/$2" in
		linux/amd64) printf 'x86_64-unknown-linux-gnu' ;;
		linux/arm64) printf 'aarch64-unknown-linux-gnu' ;;
		windows/amd64) printf 'x86_64-pc-windows-gnu' ;;
		windows/arm64) printf 'aarch64-pc-windows-gnullvm' ;;
		darwin/amd64) printf 'x86_64-apple-darwin' ;;
		darwin/arm64) printf 'aarch64-apple-darwin' ;;
		*) return 1 ;;
	esac
}

cd "$ROOT/Desktop"

for target in linux/amd64 linux/arm64 windows/amd64 windows/arm64; do
	os=${target%/*}
	arch=${target#*/}
	stage_dir="$WORK/stage-$os-$arch"
	mkdir -p "$stage_dir"
	suffix=""
	[[ $os == windows ]] && suffix=".exe"
	rls_target="$(rust_target_for "$os" "$arch")"
	rustup target add "$rls_target" >/dev/null 2>&1 || true
	(cd "$ROOT/Desktop" && cargo zigbuild --release --target "$rls_target" 2>&1 | tail -3) || { printf 'rust build failed for %s\n' "$rls_target" >&2; exit 1; }
	cp "$ROOT/Desktop/target/$rls_target/release/roosync$suffix" "$stage_dir/roosync$suffix"
	"$ROOT/Scripts/build-desktop-engine.sh" "$stage_dir/roosync-engine$suffix" "$os" "$arch"
	collect_notices_for "$os" "$arch" "$stage_dir/third-party-notices"
	if [[ $os == windows ]]; then
		(cd "$stage_dir" && zip -q -r "$OUT_DIR/roosync-windows-$arch.zip" .)
	else
		(cd "$stage_dir" && tar czf "$OUT_DIR/roosync-$os-$arch.tar.gz" .)
	fi
	printf 'built %s-%s archive\n' "$os" "$arch"
done

if [[ "$(uname -s)" == Darwin ]]; then
	for arch in amd64 arm64; do
		helper="$WORK/helper-darwin-$arch"
		rls_target="$(rust_target_for darwin "$arch")"
		(cd "$ROOT/Desktop" && cargo zigbuild --release --target "$rls_target" 2>&1 | tail -3) || { printf 'rust build failed for %s\n' "$rls_target" >&2; exit 1; }
		cp "$ROOT/Desktop/target/$rls_target/release/roosync" "$helper"
		applet="$WORK/RooSync Pair.app"
		rm -rf "$applet"
		osacompile -o "$applet" <<'APPLESCRIPT'
on run
	set helper to POSIX path of (path to resource "roosync")
	do shell script quoted form of helper
end run
on open location inviteURL
	set helper to POSIX path of (path to resource "roosync")
	do shell script quoted form of helper & " open " & quoted form of inviteURL
end open location
APPLESCRIPT
		cp "$helper" "$applet/Contents/Resources/roosync"
		chmod +x "$applet/Contents/Resources/roosync-pair"
		"$ROOT/Scripts/build-desktop-engine.sh" "$WORK/engine-darwin-$arch" darwin "$arch"
		cp "$WORK/engine-darwin-$arch" "$applet/Contents/Resources/roosync-engine"
		chmod +x "$applet/Contents/Resources/roosync-engine"
		/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.rooindustries.roosync-pair" "$applet/Contents/Info.plist" 2>/dev/null \
			|| /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string com.rooindustries.roosync-pair" "$applet/Contents/Info.plist"
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes array" "$applet/Contents/Info.plist" 2>/dev/null || true
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0 dict" "$applet/Contents/Info.plist"
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLName string com.rooindustries.roosync-pair.invite" "$applet/Contents/Info.plist"
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" "$applet/Contents/Info.plist"
		/usr/libexec/PlistBuddy -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string roosync" "$applet/Contents/Info.plist"
		collect_notices_for darwin "$arch" "$applet/Contents/Resources/third-party-notices"
		codesign --force --deep --sign - "$applet" >/dev/null
		zip_out="$OUT_DIR/roosync-darwin-$arch.zip"
		ditto -c -k --keepParent "$applet" "$zip_out"
		printf 'built darwin-%s app archive\n' "$arch"
	done
else
	printf 'skipping darwin app: osacompile and codesign only exist on macOS\n' >&2
fi

printf 'packaged into %s\n' "$OUT_DIR"
