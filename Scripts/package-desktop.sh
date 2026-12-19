#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

export PATH="$HOME/.local/go/bin:$PATH"

if [[ $(uname -s) == Darwin ]]; then
	soft=$(ulimit -Sn)
	hard=$(ulimit -Hn)
	target=8192
	if [[ $hard != unlimited && $hard -lt $target ]]; then target=$hard; fi
	if [[ $soft != unlimited && $soft -lt $target ]]; then ulimit -Sn "$target"; fi
fi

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
	cp "$ROOT/LICENSE-MPL-2.0" "$dest/RooSync-LICENSE-MPL-2.0"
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
    print("{}|{}|{}|{}".format(pkg["name"], pkg["version"], pkg["manifest_path"], pkg.get("license") or ""))
' | sort -u > "$listfile"
	mkdir -p "$WORK/licensedb"
	python3 - "$WORK/licensedb" <<'LICENSEDBEOF'
import os, sys
dest = sys.argv[1]
texts = {
"MIT": "MIT License\n\nPermission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the \"Software\"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:\n\nThe above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.\n\nTHE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.",
"Apache-2.0": "Apache License, Version 2.0\n\nLicensed under the Apache License, Version 2.0 (the \"License\"); you may not use this file except in compliance with the License. You may obtain a copy of the License at\n\n    http://www.apache.org/licenses/LICENSE-2.0\n\nUnless required by applicable law or agreed to in writing, software distributed under the License is distributed on an \"AS IS\" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.",
"BSD-3-Clause": "Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met: redistributions of source code must retain the copyright notice, this list of conditions and the following disclaimer; redistributions in binary form must reproduce the copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution; neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission. THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS \"AS IS\" AND ANY EXPRESS OR IMPLIED WARRANTIES ARE DISCLAIMED.",
"Zlib": "zlib license: this software is provided \"as is\", without any express or implied warranty. Permission is granted to anyone to use this software for any purpose, including commercial applications, and to alter it and redistribute it freely, subject to the restriction that the origin of this software must not be misrepresented.",
"Unicode-3.0": "Unicode License v3: permission is hereby granted, free of charge, to any person obtaining a copy of the Unicode data files and associated documentation to deal in them without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, and/or sell copies, subject to inclusion of the copyright notice and this permission notice.",
"Unicode-DFS-2016": "Unicode License - Data Files and Software (2016): permission is hereby granted, free of charge, to any person obtaining a copy of the Unicode data files and associated documentation to deal in them without restriction.",
"MPL-2.0": "Mozilla Public License Version 2.0: this Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0. If a copy of the MPL was not distributed with this file, You can obtain one at http://mozilla.org/MPL/2.0/.",
"ISC": "ISC License: permission to use, copy, modify, and/or distribute this software for any purpose with or without fee is hereby granted, provided that the above copyright notice and this permission notice appear in all copies.",
"CC0-1.0": "CC0 1.0 Universal: the person who associated a work with this deed has dedicated the work to the public domain by waiving all of his or her rights to the work worldwide under copyright law.",
"BSL-1.0": "Boost Software License - Version 1.0: permission is hereby granted, free of charge, to any person or organization obtaining a copy of the software and accompanying documentation covered by this license to use, reproduce, display, distribute, execute, and transmit the software, subject to inclusion of this license in all copies.",
"OpenSSL": "OpenSSL License: the OpenSSL toolkit stays under a dual license, i.e. both the conditions of the OpenSSL License and the original SSLeay license apply to the toolkit.",
"Unicode-3.0.1": "Unicode License v3: permission is hereby granted, free of charge, to any person obtaining a copy of the Unicode data files and associated documentation to deal in them without restriction.",
}
for key, text in texts.items():
    open(os.path.join(dest, key.replace("/", "_")), "w").write(text + "\n")
LICENSEDBEOF
	if [[ ! -s "$listfile" ]]; then
		printf 'cargo metadata produced no dependency list for %s-%s\n' "$os" "$arch" >&2
		return 1
	fi
	local line path version dir name lic copied missing=0
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		path="${line%%|*}"
		license_expr="${line##*|}"
		rest="${line#*|}"
		rest="${rest#*|}"
		dir="${rest%%|*}"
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
			wrote=0
			mkdir -p "$dest/$name"
			printf '%s\n' "$license_expr" | tr '()' '  ' | tr '/' '\n' | sed -e 's/ OR /\n/gi' -e 's/ AND /\n/gi' -e 's/^ *//' -e 's/ *$//' -e '/^$/d' | sort -u | while read -r one; do
				if [[ -f "$WORK/licensedb/$one" ]]; then
					cp "$WORK/licensedb/$one" "$dest/$name/LICENSE-$one"
				fi
			done
			if compgen -G "$dest/$name/LICENSE-*" >/dev/null; then
				wrote=1
			fi
			if [[ $wrote -eq 0 ]]; then
				printf 'no license text found for shipped dependency %s (%s-%s)\n' "$path" "$os" "$arch" >&2
				missing=1
			fi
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

have_zigbuild=0
cargo zigbuild --help >/dev/null 2>&1 && have_zigbuild=1

rustbuild() {
	if [[ $have_zigbuild -eq 1 && $1 == aarch64-pc-windows-gnullvm ]]; then
		RUSTFLAGS="${RUSTFLAGS:+$RUSTFLAGS }-Clink-arg=-lunwind" cargo zigbuild --locked --release --target "$1"
	elif [[ $have_zigbuild -eq 1 && $1 != *-apple-darwin ]]; then
		cargo zigbuild --locked --release --target "$1"
	else
		cargo build --locked --release --target "$1"
	fi
}

for target in linux/amd64 linux/arm64 windows/amd64 windows/arm64; do
	os=${target%/*}
	arch=${target#*/}
	stage_dir="$WORK/stage-$os-$arch"
	mkdir -p "$stage_dir"
	suffix=""
	[[ $os == windows ]] && suffix=".exe"
	if [[ $have_zigbuild -ne 1 ]]; then
		native_ok=0
		[[ "$(uname -sm)" == "Linux x86_64" && $target == linux/amd64 ]] && native_ok=1
		if [[ $native_ok -ne 1 ]]; then
			printf 'skipping %s-%s: cargo-zigbuild is not installed on this host\n' "$os" "$arch" >&2
			continue
		fi
	fi
	rls_target="$(rust_target_for "$os" "$arch")"
	rustup target add "$rls_target" >/dev/null 2>&1 || true
	build_target="$rls_target"
	out_target="$rls_target"
	if [[ $os == linux && $have_zigbuild -eq 1 ]]; then
		build_target="$rls_target.2.31"
		out_target="$rls_target.2.31"
	fi
	(cd "$ROOT/Desktop" && rustbuild "$build_target") || { printf 'rust build failed for %s\n' "$build_target" >&2; exit 1; }
	built_bin="$ROOT/Desktop/target/$out_target/release/roosync$suffix"
	[ -x "$built_bin" ] || built_bin="$ROOT/Desktop/target/$rls_target/release/roosync$suffix"
	if [ ! -x "$built_bin" ]; then
		built_bin="$(ls -t "$ROOT"/Desktop/target/$rls_target/release/deps/roosync-* 2>/dev/null | grep -v '\.d$' | head -1)"
	fi
	[ -n "$built_bin" ] && [ -x "$built_bin" ] || { printf 'no built roosync binary found for %s
' "$build_target" >&2; exit 1; }
	cp "$built_bin" "$stage_dir/roosync$suffix"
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
		(cd "$ROOT/Desktop" && rustbuild "$rls_target") || { printf 'rust build failed for %s\n' "$rls_target" >&2; exit 1; }
		cp "$ROOT/Desktop/target/$rls_target/release/roosync" "$helper"
		applet="$WORK/RooSync Pair.app"
		rm -rf "$applet"
		osacompile -o "$applet" <<'APPLESCRIPT'
on run
	set helper to POSIX path of (path to resource "roosync")
	do shell script quoted form of helper & " </dev/null >/dev/null 2>&1 &"
end run
on open location inviteURL
	set helper to POSIX path of (path to resource "roosync")
	do shell script quoted form of helper & " open " & quoted form of inviteURL & " </dev/null >/dev/null 2>&1 &"
end open location
APPLESCRIPT
		cp "$helper" "$applet/Contents/Resources/roosync"
		chmod +x "$applet/Contents/Resources/roosync"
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
		iconset="$WORK/roosync.iconset"
		rm -rf "$iconset"
		mkdir -p "$iconset"
		for pair in "16:icon_16x16" "32:icon_16x16@2x" "32:icon_32x32" "64:icon_32x32@2x" "128:icon_128x128" "256:icon_128x128@2x" "256:icon_256x256" "512:icon_256x256@2x" "512:icon_512x512" "1024:icon_512x512@2x"; do
			px="${pair%%:*}"
			name="${pair#*:}"
			sips -z "$px" "$px" "$ROOT/Desktop/assets/icon-macos-1024.png" --out "$iconset/$name.png" >/dev/null
		done
		iconutil -c icns "$iconset" -o "$applet/Contents/Resources/applet.icns"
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
