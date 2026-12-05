# RooSync

RooSync is a native iOS client for [Syncthing](https://syncthing.net/). It
syncs files directly between your devices; RooSync has no accounts, analytics,
tracking, or cloud storage. The iOS app is SwiftUI, and the official Syncthing
Go core is embedded as a gomobile XCFramework and controlled through its local
REST API.

**Author: Roo Industries · License: MPL-2.0 · iOS 18+**

## Screenshots

### Folders

| Light appearance | Dark appearance |
| --- | --- |
| <img src="docs/screenshots/folders.png" alt="RooSync folders screen in light appearance" width="360"> | <img src="docs/screenshots/folders-dark.png" alt="RooSync folders screen in dark appearance" width="360"> |

### Settings

| Light appearance | Dark appearance |
| --- | --- |
| <img src="docs/screenshots/settings.png" alt="RooSync settings screen in light appearance" width="360"> | <img src="docs/screenshots/settings-dark.png" alt="RooSync settings screen in dark appearance" width="360"> |

## What works

- Show this device's Syncthing ID and QR code; add peers by ID or QR.
- Manage folders in RooSync's Files-visible `Documents` directory or choose an
  external folder through the iOS document picker.
- View folder state, scan/rescan, pause, share, and accept incoming device or
  folder offers.
- Configure ignore patterns, inspect Syncthing conflict files, network
  discovery/relay settings, bandwidth, and cellular/battery policies.
- Export Syncthing logs and trigger **Sync now** from Shortcuts.

## iPhone Duo layout status

The Folders tab uses an adaptive SwiftUI split view: folder details appear beside
the list when the system provides enough space, and the navigation stack
collapses on narrower layouts. The device identity section switches to a
vertical layout when needed, keeps the QR code at a readable size, and wraps
complete device IDs. Toolbar actions include both titles and symbols. These
changes use APIs available at RooSync's iOS 18 deployment target.

Apple identifies Xcode 27.1 or later with the iOS 27.1 SDK or later as necessary
for the full native iPhone Duo presentation. A focused hosted iPhone Duo
simulator smoke test is configured for that exact Xcode, SDK, runtime, and device
profile. It checks the starting pose's device ID and QR visibility, toolbar
actions, add-device/add-folder forms, folder navigation, and logs export, and
stores successful screenshots, a simulator recording, and the full share-sheet
accessibility hierarchy in the E2E artifacts. After the UI checks
pass, the job also packages a separate unsigned arm64 Release artifact built
with Xcode 27.1 and the iOS 27.1 SDK. Check the [latest hosted Duo workflow
run](https://github.com/serviroo/RooSync/actions/workflows/ios.yml) for its
current result; only the starting pose is covered. An IPA built with Xcode 26.6
and the iOS 26.5 SDK does not include the full native Duo presentation. The test does not
automate opening, closing, folding, or rotating the simulator; those transitions
and physical-device behavior remain unverified.

## Desktop invite command

A Rust desktop command prints a pairing link for an existing Syncthing
installation. It needs Syncthing already running and the official Tailscale
client already signed in, and it never changes either one:

```sh
cargo run --locked --manifest-path Desktop/Cargo.toml -- invite
```

The printed link carries this device's tailnet address, the TCP port its
Syncthing listener is bound to, and its device ID, for a compatible peer to
pair with. The link connects nothing automatically: printing it does not
connect, share or alter anything in Syncthing or Tailscale, and the command
only reads local state. It refuses when Tailscale's Allow incoming connections
setting is off. GUI requests always use TLS pinned to the certificate in the
Syncthing configuration directory, which stock Syncthing serves on its GUI
listener even when its GUI TLS redirect setting is off. There is no desktop
installer yet.

## Install from source

Minimum source-build requirements: macOS, Xcode 16 or newer with the iOS 18 SDK,
Go 1.26+, and `xcodegen`. For the full native iPhone Duo presentation, use
Xcode 27.1 or newer with the iOS 27.1 SDK or later. A free Apple Personal Team
can sign and sideload the app from Xcode.

```sh
brew install go xcodegen
./Scripts/build-core.sh
xcodegen generate
open RooSync.xcodeproj
```

In Xcode, select the RooSync target, choose **Signing & Capabilities**, select
your Personal Team, then run on a connected iPhone. For an unsigned simulator
build:

```sh
xcodebuild -project RooSync.xcodeproj -scheme RooSync \
  -destination 'generic/platform=iOS Simulator' \
  CODE_SIGNING_ALLOWED=NO build
```

RooSync uses no paid Apple entitlements. A Personal Team still requires the
user's Apple ID to sign and install the app; free provisioning normally expires
after seven days, so the app must be re-signed/reinstalled from Xcode to renew
the profile. This repository does not include a signing identity or profile.

The core build script downloads the pinned, official Syncthing source and the
official `golang.org/x/mobile` gomobile tool. Generated framework binaries are
not committed; the script creates `Frameworks/RooSyncCore.xcframework`.

## Background sync: iOS limits

RooSync syncs continuously while the app is foregrounded. iOS normally suspends
apps shortly after they enter the background; RooSync cannot promise continuous
or scheduled background synchronization.

- `BGAppRefreshTask` requests short refresh windows. iOS chooses whether and
  when to run them.
- `BGProcessingTask` is requested with external power required. It is still
  opportunistic, can be delayed or interrupted, and is not a keep-alive service.
- **Keep awake while charging** only disables the idle timer while RooSync is
  foregrounded and the device reports that it is charging. It does not keep the
  app running after backgrounding.
- The **Sync now** App Intent can be run from Shortcuts or an automation, but
  the invocation receives only the runtime iOS grants it.
- Background App Refresh settings, Low Power Mode, force-quitting RooSync, and
  iOS resource management can prevent or defer background work.

**Shortcut validation gap:** The `Sync now` intent metadata is present, but the
ad-hoc-signed simulator build used for QA has no Team ID and iOS rejects its
`AppShortcutsProvider`. A team-signed installation is required to continue
validation; Shortcut execution on a signed device has not been verified.

Treat background execution as a best-effort refresh, not a replacement for an
always-on Syncthing peer. Keep another device online when timely delivery
matters.

## Obsidian and folder access

RooSync's own `Documents` directory is exposed in Files using
`UIFileSharingEnabled` and `LSSupportsOpeningDocumentsInPlace`. iOS also lets a
user grant RooSync access to a folder exposed by the Files document picker;
RooSync stores a security-scoped bookmark and retains access while its core is
running.

That grant is **not** a guarantee that another app can open the same folder.
Obsidian's current iOS guidance recommends its own `Obsidian` folder under
`On My iPhone` or `iCloud Drive/Obsidian`. A RooSync folder under
`On My iPhone/RooSync` is not automatically an Obsidian vault. If the Files
picker exposes `On My iPhone/Obsidian` to RooSync, a user can grant RooSync that
folder; whether Obsidian can open a RooSync-owned or externally synchronized
folder depends on Obsidian's iOS vault flow and the provider. Verify the vault
in Obsidian before relying on that layout. Cloud-backed Files providers can
also require coordinated access; RooSync's Syncthing core operates on file
paths, so use a local folder for the most predictable behavior.

**Validation gap:** The simulator-to-Docker test does not launch Obsidian or
exercise the Files picker and security-scoped bookmark flow. No physical iPhone
test has confirmed that Obsidian can open a RooSync-owned or bookmark-granted
vault; verify that workflow on the intended device before relying on it.

## RooSync and Möbius Sync

| | RooSync | Möbius Sync |
|---|---|---|
| Price and source | Free, open source (MPL-2.0) | Paid, proprietary |
| Sync protocol | Official Syncthing Go core | Syncthing-based |
| UI | Native SwiftUI | Native iOS app |
| Background execution | Best-effort iOS scheduled windows | Subject to iOS background limits |
| Data handling | Local device configuration; no RooSync account or cloud | See its current product and privacy information |

Both apps are subject to iOS suspension and background scheduling. RooSync is
not a promise of always-on iPhone synchronization.

## Build and end-to-end checks

GitHub Actions builds the iOS app on macOS and runs simulator end-to-end checks
against a desktop Syncthing peer in Docker. The test asserts files arriving in
both directions and verifies conflict-file handling.

```sh
./Scripts/build-core.sh
xcodegen generate
./Scripts/e2e.sh
```

The end-to-end script requires Xcode, an iOS Simulator runtime, and a working
Docker engine. On a macOS host without nested virtualization, start Colima with
its QEMU backend (`colima start --vm-type qemu --runtime docker`); the script
uses Lima SSH forwarding for the Docker peer. The GitHub Actions `macos-15`
Apple Silicon runner also uses QEMU rather than Apple's nested virtualization.
The script pairs the simulator app's embedded core with a Docker Syncthing peer,
checks a sample vault in both directions, creates a concurrent-edit conflict,
and exercises **Keep copy** and **Delete** in the app's UI tests. Screenshot and
accessibility evidence is stored in the XCUITest result bundle; the script does
not emit a separate screenshot directory.

Local validation on 2026-11-24 used Xcode 26.6, an iOS 27.0 simulator, and the
Syncthing 2.1.7 Docker peer. `./Scripts/e2e.sh` completed with ten UI tests
plus a dedicated pending-folder collision UI test, with zero failures. It
verified the local device remains in core configuration with the name RooSync
while peer controls hide it, self-add rejection, API-key access and denial of
the root-cookie/CSRF bypass, duplicate external-folder rejection without
configuration changes, accepting an offer for an existing folder, safe paths
for empty and slash-containing labels, and rejection of a canonically
equivalent offer without sharing the unrelated existing folder. It also
verified that canonical-equivalent pending IDs fail closed, pause/resume,
two-way vault sync, modern and timestamp-only legacy Markdown and extensionless
conflicts, and Keep-copy convergence on both peers. This simulator-only result
is not an iPhone Duo, physical-device, or Obsidian interoperability test.

The workflow also builds an unsigned arm64 device product and publishes its app
bundle, unsigned IPA, and source archive. The app bundle and source archive
include the pinned dependency license texts. For local release artifacts, run
the same Release device build and then `Scripts/package-artifacts.sh`; outputs
default to `~/RooSync-artifacts/`, outside the checkout.

CI includes the pinned Syncthing dependency license texts in the source archive
under `third_party_licenses/`; see
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

## App Store follow-up

Before submission, add and validate a privacy manifest for the APIs used by the
embedded core, confirm the final dependency privacy declarations, prepare review
notes explaining the user-visible `processing` background mode and its
best-effort behavior, and test signing, export-compliance answers, and the
external-folder workflow on physical devices. Background modes do not guarantee
continuous synchronization.

Copyright 2026 Roo Industries.
