# RooSync

RooSync is a native iOS client for [Syncthing](https://syncthing.net/). It
syncs files directly between your devices; RooSync has no accounts, analytics,
tracking, or cloud storage. The iOS app is SwiftUI, and the official Syncthing
Go core is embedded as a gomobile XCFramework and controlled through its local
REST API.

**Author: Roo Industries · License: MITNC-1.0 (Syncthing & patches: MPL-2.0) · iOS 18+**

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

In Xcode, sign the RooSync app, share extension and widget extension with the
same team. The three targets use the `group.com.rooindustries.roosync` app
group for the share inbox and the widget's last sync snapshot. Personal Team
provisioning normally expires after seven days, so the app must be
re-signed/reinstalled from Xcode to renew the profile. This repository does not
include a signing identity or profile; confirm the entitlements required by the
final signing configuration before distribution.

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

RooSync deliberately uses a widget rather than a Live Activity for sync status:
iOS suspends the embedded engine, so a live-updating activity cannot be honest
while the process is suspended. The widget shows the last snapshot written by
the app, including whether that snapshot is stale.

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

## Tailscale pairing

RooSync can pair two devices over an existing [Tailscale](https://tailscale.com/)
tailnet instead of manual device ID exchange. Syncthing still does the file
sync; the pairing link only carries the sender's Syncthing device ID and their
tailnet address and port. It never carries a password, key, token, or any
Tailscale secret, and it is not a second VPN: both devices use their installed,
already signed-in official Tailscale client. RooSync never enrolls a node,
never reads the Tailscale admin API, never scans networks, and never assumes
that tailnet membership alone makes a device trusted.

The flow on either platform:

1. On the sending device, choose **Share Tailscale invite** and send the
   `roosync://pair/v1` link through any messenger. Generating the invite reads
   the healthy TCP listener Syncthing actually reports; RooSync never assumes
   the default port on a custom configuration.
2. On the receiving device, opening the link shows the sender's Syncthing ID
   fingerprint and exact tailnet endpoint with one explicit **Connect** button.
   Nothing is written before that tap; Cancel changes nothing.
3. Each device approves the other exactly once through the normal Syncthing
   device approval (or by exchanging invites both ways). Pairing never shares
   any folder by itself: folder sharing stays an explicit per-folder choice.
4. The pairing pins the peer to its invited tailnet address and restricts its
   allowed networks to that address. It never punches a hole through an
   existing stricter network restriction, never re-enables public discovery
   for the peer, and the **LAN only** setting treats the tailnet as what it
   is (not a physical LAN), so tailnet peers stay unreachable while LAN only
   is on.

On iPhone and iPad the Folders tab asks which devices you want to connect:
pending Syncthing requests and advertised tailnet endpoints, deduplicated by
canonical device ID. A pending request that arrived from a tailnet address is
never accepted as a dynamic-entry device: RooSync verifies the listener identity
over the real Syncthing handshake at the numeric host (default port 22000 or
the one you correct) and only then shows the same explicit Connect review as an
invite link. If no device is offering yet, the same section offers entering an
invite or device ID directly. RooSync never enrolls a node in Tailscale and
never scans the network for one.

Prerequisites on both devices: Tailscale installed and connected (the official
app, already signed in) and Syncthing already running. On iPhone and iPad that
means RooSync itself; on macOS, Windows, and Linux the small `roosync`
desktop companion pairs the computer's existing Syncthing installation. The
companion manages only the loopback Syncthing GUI of the invoking user,
follows no redirects or proxies, and never puts secrets on the command line.
If either prerequisite is missing the companion says what to install or
connect instead of faking connectivity.

If a device is offline, or the tailnet ACL does not allow the pair to reach
each other, the connection simply does not establish; RooSync does not fall
back to public discovery for a paired peer. Check `tailscale status` and the
tailnet ACLs in that case.

Android is a planned consumer of the same versioned invite link format and is
not shipped in this version.

### Desktop companion

`Scripts/package-desktop.sh [fresh-output-dir]` builds one ready-to-use
archive per OS/architecture, each containing the companion and the license
texts of its Go dependencies. The output directory must not exist yet. Linux
and Windows cross-build anywhere; the signed macOS app builds only on a Mac,
where `osacompile` and `codesign` exist:

```text
roosync                   choose devices to connect, then their folders
roosync invite            print this device's invite link
roosync open <url>        review an invite, then connect on approval
roosync register          open roosync:// links with roosync (per user)
```

Opening the companion with no arguments shows a **Choose devices** roster:
online tailnet peers from the signed-in Tailscale client plus already paired
Syncthing devices, with the invite share/open and link-registration actions
in the same list. The paired rows stay usable even when Tailscale is not
reachable. Picking a tailnet peer identifies it over the real Syncthing TLS
handshake (BEP ALPN, one certificate, read-only) using only its numeric
tailnet address, never a network scan, then shows the same explicit review as
an invite link. After any successful connect, and for already paired devices,
the companion immediately asks which folders that device gets: configured
folders are checked in a multi-select list, plus a **Choose another folder**
row for any local directory, and nothing is written until the final explicit
**Share** question; already shared folders are shown read-only, and canceling
writes nothing. New folders get a random unique ID (never derived from the
label, so same-named folders on different machines never merge) and their
label is only the folder's base name, not the full local path. When the
selected device is untrusted in Syncthing, sharing a folder requires the
encrypted form: the companion asks for the folder password with a hidden
entry before writing anything, stores it as the membership's encryption
password, and canceling the prompt writes nothing. Folder writes
re-read the live folder entry under the companion's per-user lock and patch
only its device list, so no other setting is overwritten; a partial failure
is reported as partial and can be retried.

Installing and using the companion is the one manual step; after it, approving
an invite is exactly one click on **Connect**. Nothing installs Tailscale,
signs it in, or enrolls a node for you, and approving an invite is not a
connection by itself: the other device still approves yours in Syncthing and
folders are shared explicitly.

- **Linux**: unpack the tarball anywhere and run `roosync`. In Settings,
  under **This computer**, the **Invite links** row creates the per-user
  `.desktop` handler. If another app already owns `x-scheme-handler/roosync`
  the app refuses and leaves the existing default alone.
- **macOS**: unzip `roosync-darwin-<arch>.zip` and drag **RooSync
  Pair.app** into Applications, then open it once. The app is ad-hoc signed
  and not notarized, so Gatekeeper treats it as an unidentified developer app;
  the bundle is exactly what `Scripts/package-desktop.sh` produces on a Mac,
  and you can build it from source yourself. In Settings, under **This
  computer**, the **Invite links** row asks LaunchServices to register the
  app; it never overwrites another handler you chose. Normal launches open the device roster; incoming
  `roosync://` links go straight to the invite review dialog.
- **Windows**: unpack the zip anywhere and run `roosync.exe`. The builds
  are unsigned, so SmartScreen may warn about an unrecognized app; the binary
  is exactly what `Scripts/package-desktop.sh` produces. In Settings, under
  **This computer**, the **Invite links** row writes only the per-user HKCU
  class entry and refuses to replace a different existing handler or a
  handler you chose yourself.

Some messengers do not turn custom schemes into clickable links. In that case
copy the whole `roosync://pair/v1?...` text, open the companion, choose **Open
Tailscale invite**, and paste it — same review dialog, same explicit Connect.

The companion manages only the invoking user's own Syncthing GUI — numeric
loopback, or the local unix-domain socket when Syncthing is configured that
way — follows no redirects or proxies, verifies TLS where it is configured,
and never puts secrets on the command line. There is no browser control API
and no new RPC service.

Pairing and folder sharing run inside the managed RooSync desktop engine: the
same Syncthing daemon version (pinned upstream 2.1.7) running the existing
user profile, home, database and credentials, plus the shared transfer-engine
patch and overlays under `Core/Transfers/`, a small authenticated extension
under `/rest/roosync/v1/`, and a transactional fix for the two per-record
PATCH routes. Every pairing write is validated and applied inside
one serialized config transaction, so concurrent companion runs and ordinary
per-record PATCH edits from other tools survive each other in either order.
The engine is built with `noupgrade` and never self-upgrades onto a stock
binary; it must never be pointed at a configuration written by a newer
Syncthing than 2.1.7. Before replacing a daemon binary, back up the config
directory; rolling back means restoring the previous binary, the profile
itself is unchanged.

Two honesty notes. Syncthing's own web GUI and some third-party tools write
the *entire* configuration in one unconditional PUT (or full per-record
replacement); those are blind last-writer writes by design, and no client or
server transaction can stop such a writer from discarding concurrent work.
Pairing is not safe to run concurrently with full-config replacement tools,
and this slice does not change their semantics. The companion also refuses to
pair or share against a stock daemon: the extension endpoints are missing
there, and it says so before any consent dialog instead of falling back to
unsafe writes.

### Building the desktop engine

`Scripts/build-desktop-engine.sh <output-path>` builds the managed engine from
the pinned upstream 2.1.7 commit. `Scripts/prepare-transfers.sh` copies that
commit into disposable scratch, applies `Core/syncthing-transfers.patch` and
the desktop patches, then overlays the shared transfer sources in
`Core/Transfers/`; the desktop build adds `Core/DesktopAPI/roosync.go` and
`Core/Pairing/invite.go`. It never mutates the shared source cache, existing
installations or running services. `GOOS`/`GOARCH` cross-builds are supported;
asset generation always runs on the host toolchain.

The desktop companion can report whether the current OS network path is
metered. When a folder's **Data saver** is on and the network is metered,
files over 10 MB wait instead of transferring automatically; turning Data
saver off or returning to an unmetered network lets them continue. Pull order
can be changed live, and **Get this next** reorders queued work without
cancelling active downloads. `Scripts/collect-licenses.sh` prepares the same
patched pinned source in its own scratch directory before collecting the Go
license texts, so redistributed notices match the modified engine. Do not
point the engine at a configuration created by a newer Syncthing than 2.1.7,
and do not swap it onto a live service without a config backup; rollback is
restoring the previous binary.

For a local comparison on Linux, build the engine and run the same profile
with each binary. For example:

```sh
Scripts/build-desktop-engine.sh ./roosync-bench
bash Scripts/measure-transfers.sh ./roosync-bench smallestFirst direct slow
```

Use `random` or `smallestFirst` for the order. For `relay` instead of `direct`,
pass the path to `strelaysrv` as the last argument. The peers and relay run in
a private network namespace. The script needs `ip`, `tc`, `ethtool`, `nft`,
`inotifywait`, `openssl`, `curl` and `jq`.

The `slow` profile queues a 4 KiB note and a 2 GiB video at 128 Kbps. It lifts
the limit only after the note opens with the right bytes and another 1 MiB
arrives. `completedMs` includes the faster part. Other profiles use a 32 MiB
video: `healthy`, `latency` (500 ms round trip), `loss5`, `loss10`, `combined`
(latency and 5% loss), `resume` and `encrypted` (two interruptions each).
`metered-download` and `metered-upload` switch Data saver from a metered
connection to an unmetered one. They require the patched engine.

The script measures the first readable note on the receiving device and checks
both SHA-256 hashes at the end. It samples connections and block progress, so
short gaps may fall between samples. For a receive-encrypted folder it verifies
the decrypted files instead of reporting when the note opened. These local
measurements don't replace a comparison on the same iPhones in TestFlight.

## RooSync and Möbius Sync

| | RooSync | Möbius Sync |
|---|---|---|
| Price and source | Free, source-available (MITNC-1.0; Syncthing: MPL-2.0) | Paid, proprietary |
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

The Tailscale pairing flow has its own simulator end-to-end check, which needs
a Mac signed in to Tailscale and the official `syncthing` binary:

```sh
./Scripts/e2e-pairing.sh
```

It boots a disposable simulator and a disposable Syncthing peer, opens real
`roosync://` deep links, and asserts Cancel writes nothing, Connect pins
exactly the invited endpoint and network, reimport is idempotent, non-tailnet
and garbage links change nothing, self-invites fail, and a sentinel file
arrives in both directions. It is a simulator result, not physical-iPhone
proof; the pairing flow has not yet been exercised on a physical iPhone.

The end-to-end script requires Xcode, an iOS Simulator runtime, and a working
Docker engine. On a macOS host without nested virtualization, start Colima with
its QEMU backend (`colima start --vm-type qemu --runtime docker`), or set
`ROOSYNC_START_COLIMA=1` to have the script start it during the builds; the script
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

## App Store archives

After building the iOS core, install `github.com/google/go-licenses@v1.6.0`
with `go install` and run `./Scripts/collect-licenses.sh` once for the pinned
core. Xcode's Archive action copies those notices before signing. The app and
embedded core each include a required-reason API privacy manifest.

Before submission, review the archive's privacy report, complete export
compliance for the embedded encryption, and test the external-folder workflow
on a physical device. Explain the best-effort background processing in the App
Review notes; iOS does not guarantee continuous synchronization.

Copyright 2026 Roo Industries.
