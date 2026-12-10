# Drift

<p align="center">
  <b>Drift</b> — a native macOS BitTorrent client with a built-in engine.<br>
  No server, no Docker, no separate qBittorrent install.
</p>

![Status: Beta](https://img.shields.io/badge/status-beta-orange)
![Version 2.2.1](https://img.shields.io/badge/version-2.2.1-blue)

## Screenshots

| Torrent list + details | Feature cards in Settings | Connection Booster |
| --- | --- | --- |
| ![Torrent list and details panel](screenshots/main.png) | ![Feature cards](screenshots/connection-booster-settings.png) | ![Booster downloads](screenshots/connection-booster-downloads.png) |

*(More screenshots live in [`screenshots/`](screenshots).)*

## What is Drift?

Drift is a lightweight, native macOS BitTorrent client built with Swift 6,
SwiftUI and Apple's native frameworks. It ships its own out-of-process
**embedded libtorrent engine** (`drift-engine`) so the DMG works with zero
setup — no Docker and no separate qBittorrent install. The bundled engine is
the only backend; there is no server connection to configure.

**Status: beta (v2.2.1).** It is in active development; expect rough edges
and please report anything odd via [Issues](https://github.com/Harshsanket/drift/issues).

## Features

- **Embedded engine** — a bundled arm64 `drift-engine` built on libtorrent
  2.1.2, supervised as a child process over a private Unix socket. No Docker,
  server, or separate install.
- **Torrent list** — live status sidebar (All, Downloading, Seeding,
  Completed, Stopped, Queued, Stalled, Error) with counts, plus name,
  status, progress, size and per-torrent speeds; text filter box.
- **Details dock** — General, Trackers, Peers, Sources and Files tabs in a
  collapsible bottom dock, with the selected torrent's piece map in the
  status bar; per-file download priorities; add/edit/remove trackers and
  web seeds, reannounce; quick Boost, Remove, Delete Files and Finder
  actions.
- **Manage torrents** — start / stop / force start / recheck / queue to
  top, up, down, bottom; rename; remove (optionally delete files).
- Add via **magnet link, URL or .torrent file** (drag & drop; large file
  guard), with a configurable default save destination.
- **Categories and tags** to keep a large library tidy.
- **Import from qBittorrent** — point Drift at a `BT_backup` folder to bring
  torrents, progress, file priorities, category, tags and trackers into the
  embedded engine.
- **Speed control** — set global download/upload limits on the embedded
  engine from Settings.
- **WireGuard tunnel** — optional per-app HTTP tunnel powered by Partout
  through a privileged helper. It covers external search, HTTP torrent adds,
  Booster downloads, and GitHub release checks. Covered requests fail if the
  enabled tunnel is unavailable. Local destinations, torrent peers, and DNS
  use the host network. Signed Sparkle updates are available when the tunnel
  is off. Paste a WireGuard `.conf` in Settings.
- **Peer Protection** — qBEE-style anti-leech: flags known leecher
  clients (Xunlei, Thunder, QQ, Baidu, Xfplay, DLBT, offline downloaders…),
  media players parked in the swarm, and peers that connect but never move
  data (configurable timeout).
  Runs in three modes — Off, Shadow (log only) and Auto-ban — with a
  client/IP whitelist and a log of recent decisions; bans are persisted by
  the embedded engine.
- **Connection Booster** — fetches missing pieces over parallel HTTP byte
  ranges for BitTorrent v1 and hybrid torrents with pieces up to 16 MiB.
  Drift verifies each piece before handing it to libtorrent for storage,
  while the torrent keeps its existing run state. Drift can use BEP 19 web
  seeds or a user-supplied HTTP(S) mirror. Boost tasks and direct downloads
  live in the Downloads window.
- **Search** — queries **Jackett or Prowlarr** natively (base URL +
  Keychain API key) and feeds results straight into the built-in engine.
- **Statistics pane**, **dock badge** for active downloads, and
  **notifications when a download completes**.
- **Menu bar status item** with quick peek and controls, optional.
- **Power conscious** — optional "prevent idle sleep while transfers are
  active" toggle; the app is designed to stay out of the way when hidden.
- **Appearances** — System, Light and Dark themes.
- **Automatic update check** on launch: GitHub release metadata plus a
  Sparkle EdDSA appcast published as a release asset, with a manual
  "Check for Updates" button.

## How it works

- **DriftApp** sets up the scenes (main window, Settings window, Downloads
  window, menu bar item) and keeps one shared model.
- **ListViewModel** (`@MainActor`, observable) orchestrates the engine
  lifecycle, sidebar statistics, details caches and search state.
- **EmbeddedEngine** supervises `drift-engine` (C++17 + libtorrent 2.1.2)
  over a length-prefixed JSON protocol on a Unix socket, with resume
  persistence, heartbeats, crash restart and the `TorrentEngine` surface.
  The engine is arm64-only and statically linked.
- **LeechGuard** periodically reviews connected peers and applies
  ban decisions to the embedded engine; **Booster** (`DownloadCenter`) plans
  and verifies parallel ranged piece fetches from web seeds or a
  user-supplied HTTP(S) mirror. The embedded engine owns piece storage and
  completion. Direct downloads persist their progress separately.
- **TunnelService** drives `drift-tunnel-helper`, a root daemon that owns
  the utun and exposes a loopback-only HTTP relay; Partout handles WireGuard.
- The WireGuard profile and search API key are stored in the **macOS
  keychain**.
- `UpdateChecker` polls the repository's GitHub releases; Sparkle-backed
  `UpdateService` verifies EdDSA signatures when an appcast feed is
  configured.

## Third-party packages

Both dependencies are pinned exactly in `Package.swift` for reproducible
release builds and refreshed with `swift package update`.

- **[Partout](https://github.com/partout-io/partout)** (GPL-3.0) — the
  WireGuard tunnel core and the prebuilt `PartoutNative` framework used by
  the app and its privileged helper.
- **[Sparkle](https://github.com/sparkle-project/Sparkle)** (MIT) — EdDSA
  update verification and installation. The SwiftUI update surfaces drive
  the user decision; Sparkle performs the signed swap.

The embedded engine also uses **libtorrent 2.1.2** (BSD-3-Clause),
**Boost** (BSL-1.0) and **OpenSSL 3** (Apache-2.0); attribution ships in
`engine/licenses/` and inside the app bundle. The Drift app itself uses
Foundation, SwiftUI, AppKit, URLSession and the two packages above.

## Requirements

- macOS 26 (Tahoe) or later, Apple Silicon (ARM64)
- Nothing else — the engine is in the app.
- For the optional tunnel: a WireGuard profile and admin approval to start
  the privileged helper

## How to make it work

### 1. Grab a release build (embedded mode)

`Drift-2.2.1-arm64.dmg` or the matching `Drift-2.2.1-arm64.zip` is available from
the [Releases](https://github.com/Harshsanket/drift/releases) page. Open
the DMG and drag Drift to Applications (or unzip and move `Drift.app`).

If 2.2.0 shows a missing appcast feed when checking for updates, install 2.2.1
from the DMG or ZIP. Version 2.2.1 resolves the default feed automatically.

This build is ad-hoc signed and not notarized. On first launch macOS may
block it: open **System Settings → Privacy & Security → Open Anyway**, or
run `xattr -dr com.apple.quarantine /Applications/Drift.app`. Only do this
for a DMG from Drift's official Releases page.

That is the whole setup for embedded mode. Downloads live in
`~/Downloads` or the destination you pick in the Add sheet.

### 2. Build from source

```sh
git clone https://github.com/Harshsanket/drift
cd drift
git submodule update --init engine/third_party/libtorrent
(cd engine && ./build.sh)           # static libtorrent engine (arm64)
swift build --arch arm64
./Scripts/package-dev-app.sh        # → .build/Drift.app
open .build/Drift.app
```

Release DMG + ZIP (ad-hoc, EULA/background, Sparkle appcast):

```sh
./Scripts/package-dmg.sh
# → dist/Drift-2.2.1-arm64.dmg
# → dist/Drift-2.2.1-arm64.zip
# → dist/appcast.xml + release notes + SHA-256 files
```

Run the unit suite with `swift test --arch arm64`.

> Building needs Xcode 26.4 or later (Swift 6.3+), CMake, and
> Homebrew `boost` + `openssl@3` (the engine links them statically).

## Languages used

- **Swift** (SwiftUI, AppKit, Swift Concurrency) — the entire app
- **C++17 + libtorrent 2.1.2** — the embedded engine (`engine/`)
- **Swift Package Manager / CMake** — app + engine build systems
- **Bash** — dev/release packaging scripts

## License

Drift is licensed under the **GNU General Public License v3.0 only**
(GPL-3.0-only). The complete corresponding source code is this repository;
use the tag that matches your release. See [`LICENSE`](LICENSE).

The embedded engine in `engine/` is licensed separately under
**BSD-3-Clause**. Bundled third-party components:

- **libtorrent 2.1.2** — BSD-3-Clause
- **Boost** — Boost Software License 1.0
- **OpenSSL 3** — Apache License 2.0
- **Partout** — GPL-3.0 (tunnel helper)
- **Sparkle** — MIT

Full engine license texts ship in [`engine/licenses/`](engine/licenses) and
inside the app at `Drift.app/Contents/Resources/ThirdPartyLicenses/`. Source:
<https://github.com/Harshsanket/drift>.

## Thanks

- **Thank you to libtorrent and qBittorrent's contributors** — Drift builds
  on libtorrent and borrows qBittorrent's user-facing conventions.
- Development was **helped along by GLM 5.3**.
- Proudly **made in Mumbai by Harsh Sanket**.

---

a **Harsh Sanket** production
