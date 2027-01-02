import hashlib
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

CACHE = Path(".build/ios-engine")
FRAMEWORK = Path("Frameworks/RooSyncCore.xcframework")


def fingerprint(paths, inputs):
    digest = hashlib.sha256()
    for value in inputs:
        digest.update(value + b"\0")

    def add(path):
        mode = path.lstat().st_mode
        digest.update(os.fsencode(path) + b"\0" + str(mode).encode() + b"\0")
        if stat.S_ISDIR(mode):
            for child in sorted(path.iterdir()):
                add(child)
        elif stat.S_ISREG(mode):
            content = hashlib.sha256()
            with path.open("rb") as f:
                for chunk in iter(lambda: f.read(1024 * 1024), b""):
                    content.update(chunk)
            digest.update(content.digest())
        else:
            raise ValueError(f"Unexpected engine input: {path}")

    for path in paths:
        add(path)
    return digest.hexdigest()


def key():
    tools = [
        "go version",
        (
            "go env GOOS GOARCH GOAMD64 GOARM64 GOEXPERIMENT GOFLAGS GOTOOLCHAIN CGO_ENABLED "
            "CC CXX CGO_CFLAGS CGO_CPPFLAGS CGO_CXXFLAGS CGO_LDFLAGS"
        ),
        "xcodebuild -version",
        "xcrun clang --version",
        "xcrun --sdk iphoneos --show-sdk-build-version",
        "xcrun --sdk iphonesimulator --show-sdk-build-version",
        "sw_vers",
        "uname -m",
    ]
    paths = [
        "Core", "Scripts/build-core.sh", "Scripts/prepare-transfers.sh",
        ".github/actions/engine/action.yml", ".github/actions/engine/cache.py",
    ]
    versions = [subprocess.check_output(command.split()) for command in tools]
    if not all(value.strip() for value in versions):
        raise ValueError("Missing engine tool version")
    for name in ("SDKROOT", "TOOLCHAINS", "IPHONEOS_DEPLOYMENT_TARGET", "MACOSX_DEPLOYMENT_TARGET"):
        versions.append(os.fsencode(os.environ.get(name, "")))
    return fingerprint(map(Path, paths), versions)


def matches(expected):
    cached = CACHE / FRAMEWORK.name
    manifest = CACHE / "digest"
    try:
        if CACHE.is_symlink() or manifest.is_symlink() or not manifest.is_file():
            return False
        return manifest.read_text() == fingerprint([cached], [expected.encode()])
    except (OSError, ValueError):
        return False


def save(expected):
    slices = list(FRAMEWORK.glob("ios-*/RooSyncCore.framework"))
    if {s.parent.name.endswith("-simulator") for s in slices} != {True, False}:
        raise ValueError("Expected both iOS device and simulator frameworks")
    files = [FRAMEWORK / "Info.plist"]
    for directory in slices:
        files.extend(directory / name for name in ("RooSyncCore", "Info.plist", "PrivacyInfo.xcprivacy"))
    if not all(path.is_file() and path.stat().st_size for path in files):
        raise ValueError("Incomplete iOS engine framework")
    with tempfile.TemporaryDirectory(dir=CACHE.parent) as work:
        if CACHE.exists() or CACHE.is_symlink():
            CACHE.rename(Path(work) / "old")
        cached = CACHE / FRAMEWORK.name
        shutil.copytree(FRAMEWORK, cached, symlinks=True)
        (CACHE / "digest").write_text(fingerprint([cached], [expected.encode()]))


if __name__ == "__main__":
    action = sys.argv[1]
    if action == "key":
        print(key())
    elif sys.argv[2] != key():
        sys.exit("Engine inputs changed after cache lookup")
    elif action == "restore":
        if not matches(sys.argv[2]):
            sys.exit("Engine cache is incomplete or mismatched, rebuilding")
        (CACHE / FRAMEWORK.name).rename(FRAMEWORK)
    elif action == "save":
        save(sys.argv[2])
    else:
        sys.exit("Expected key, restore or save")
