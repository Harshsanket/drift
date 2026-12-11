# Drift

<p align="center">
  <b>Drift</b> — a native macOS BitTorrent client with a built-in engine.<br>
  No server, no Docker, no separate qBittorrent install.
</p>

![Status: Beta](https://img.shields.io/badge/status-beta-orange)
![Version 3.0.2](https://img.shields.io/badge/version-3.0.2-blue)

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

**Status: beta (v3.0.2).** It is in active development; expect rough edges
and please report anything odd via [Issues](https://github.com/Harshsanket/drift/issues).

## Features

- **Embedded engine** — a bundled arm64 `drift-engine` built on libtorrent
  2.1.3, supervised as a child process over a private Unix socket. No Docker,
  server, or separate install.
- **Full engine & protocol settings** — tabbed Settings (`General`,
  `Downloads`, `Connection`, `BitTorrent`, `Speed`, `RSS`, `Security`,
  `Advanced`, `About`) with live `settings_pack` synchronization: listen and
  outgoing network interface binding, TCP/uTP protocol mode, UPnP/NAT-PMP,
  SOCKS4/SOCKS5/HTTP proxy with authentication, IP blocklist filtering,
  DHT/LSD/PeX, encryption mode, anonymous mode, queueing and seeding
  ratio/time limits, disk preallocation, incomplete temp folder/extension,
  and AIO/hashing/buffer tuning.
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
- **Torrent Creator** — build `.torrent` files from local files or folders
  with custom piece sizes, trackers, web seeds, comments, and private flag.
- Add via **magnet link, URL or .torrent file** (drag & drop; large file
  guard), with a configurable default save destination.
- **Watched folders** — monitor local folders for `.torrent` files to
  auto-add with per-folder save path, category, tags, auto-start, and
  delete-after-add options.
- **RSS reader & auto-downloader** — subscribe to RSS/Atom feeds, organize
  feeds into folders, browse articles, and configure regex auto-download
  rules with category, tag, and save-path assignment.
- **Categories and tags** to keep a large library tidy.
- **Import from qBittorrent** — point Drift at a `BT_backup` folder
  (auto-detected when present) to bring torrents, progress, file priorities,
  category, tags and trackers into the embedded engine.
- **Speed control, scheduler & speed test** — global and alternative
  transfer profiles, scheduled speed-limit windows by time and weekday,
  network interface selection, and a built-in speed test.
- **WireGuard tunnel & Privacy Shield** — optional per-app HTTP tunnel
  powered by Partout through a privileged helper, with a live header Privacy
  Shield popover and IP leak check. It covers external search, HTTP torrent
  adds, Booster downloads, and GitHub release checks. Covered requests fail
  if the enabled tunnel is unavailable. Local destinations, torrent peers,
  and DNS use the host network. Signed Sparkle updates are available when
  the tunnel is off. Paste a WireGuard `.conf` in Settings.
- **Peer Protection** — qBEE-style anti-leech: flags known leecher
  clients (Xunlei, Thunder, QQ, Baidu, Xfplay, DLBT, offline downloaders…),
  media players parked in the swarm, and peers that connect but never move
  data (configurable timeout).
  Runs in three modes — Off, Shadow (log only) and Auto-ban — with a
  client/IP whitelist and a log of recent decisions; bans are persisted by
  the embedded engine.
- **Connection Booster & mirror discovery** — fetches missing pieces over
  parallel HTTP byte ranges for BitTorrent v1 and hybrid torrents with
  pieces up to 16 MiB. Drift verifies each piece before handing it to
  libtorrent for storage, while the torrent keeps its existing run state.
  Drift can use BEP 19 web seeds, automatically discovered HTTP mirrors, or
  a user-supplied HTTP(S) mirror. Boost tasks and direct downloads live in
  the Downloads window.
- **Search & plugins** — queries **Jackett or Prowlarr** natively (base URL
  + Keychain API key) and feeds results straight into the built-in engine,
  alongside a built-in plugin manager for tracker sync, IP blocklist
  updates, and external indexer bridging.
- **Statistics pane**, **dock badge** for active downloads, **independent
  internet reachability monitoring**, and **notifications when a download
  completes**.
- **Menu bar status item** with quick peek and controls, optional.
- **Power conscious** — optional "prevent idle sleep while transfers are
  active" toggle; the app is designed to stay out of the way when hidden.
- **Appearances** — System, Light and Dark themes with refined window
  transparency.
- **In-app updates** with Sparkle. Use **Settings → About → Check for Updates**
  to download, verify, install, and relaunch from within Drift. You can also
  enable automatic checks.

## How it works

- **DriftApp** sets up the scenes (main window, Settings window, Downloads
  window, menu bar item) and keeps one shared model.
- **ListViewModel** (`@MainActor`, observable) orchestrates the engine
  lifecycle, sidebar statistics, details caches and search state.
- **EmbeddedEngine** supervises `drift-engine` (C++17 + libtorrent 2.1.3)
  over a length-prefixed JSON protocol on a Unix socket, with resume
  persistence, heartbeats, crash restart and the `TorrentEngine` surface.
  The engine is arm64-only and statically linked.
- **EngineSettingsStore** persists and synchronizes qBittorrent/libtorrent
  session settings with `drift-engine`; **SpeedSettings** manages global/alt
  profiles and scheduled rate-limit windows alongside **SpeedTest** and
  **NetworkInterfaces**.
- **RSSManager**, **WatchedFolderMonitor**, and **PluginsManager** handle
  RSS/Atom feed polling and regex auto-download rules, local `.torrent`
  folder watching, and built-in plugin actions.
- **LeechGuard** periodically reviews connected peers and applies
  ban decisions to the embedded engine; **Booster** (`DownloadCenter`) and
  **TorrentMirrorDiscovery** plan and verify parallel ranged piece fetches
  from web seeds or HTTP(S) mirrors. The embedded engine owns piece storage
  and completion. Direct downloads persist their progress separately.
- **TunnelService** drives `drift-tunnel-helper`, a root daemon that owns
  the utun and exposes a loopback-only HTTP relay; Partout handles WireGuard,
  and **InternetReachability** monitors host connectivity independently.
- The WireGuard profile and search API key are stored in the **macOS
  keychain**.
- `UpdateChecker` polls the repository's GitHub releases; Sparkle-backed
  `UpdateService` verifies EdDSA signatures when an appcast feed is
  configured.

## Third-party packages

Both dependencies are pinned exactly in `Package.swift` for reproducible
release builds and refreshed with `swift package update`.

- **[Partout](https://github.com/partout-io/partout)** (GPL-3.0, `0.170.0`) — the
  WireGuard tunnel core and the prebuilt `PartoutNative` framework used by
  the app and its privileged helper.
- **[Sparkle](https://github.com/sparkle-project/Sparkle)** (MIT, `2.10.1`) —
  Shows the update prompt and verifies the download with EdDSA before
  installing it and relaunching Drift.

The embedded engine also uses **libtorrent 2.1.3** (BSD-3-Clause),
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

`Drift-3.0.2-arm64.dmg` or the matching `Drift-3.0.2-arm64.zip` is available from
the [Releases](https://github.com/Harshsanket/drift/releases) page. Open
the DMG and drag Drift to Applications (or unzip and move `Drift.app`).

This build is ad-hoc signed and not notarized. On first launch macOS may
block it: open **System Settings → Privacy & Security → Open Anyway**, or
run `xattr -dr com.apple.quarantine /Applications/Drift.app`. Only do this
for a DMG from Drift's official Releases page.

That is the whole setup for embedded mode. Downloads live in
`~/Downloads` or the destination you pick in the Add sheet.

### Update an existing installation

In Drift 3.0.2 or later, go to **Settings → About → Check for Updates**.
When Sparkle offers an update, choose **Install Update**, then **Install and
Relaunch**. If Drift's HTTP tunnel is enabled, turn it off before checking.

For 3.0.1, use the **Update Now** option on the signed update prompt when it
appears, or install the latest DMG from the Releases page.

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
# → dist/Drift-3.0.2-arm64.dmg
# → dist/Drift-3.0.2-arm64.zip
# → dist/appcast.xml + release notes + SHA-256 files
```

Run the unit suite with `swift test --arch arm64`.

> Building needs Xcode 26.4 or later (Swift 6.3+), CMake, and
> Homebrew `boost` + `openssl@3` (the engine links them statically).

## Use Wi-Fi and iPhone USB together

1. On your iPhone, turn on cellular data. In **Settings → Personal Hotspot**,
   turn on **Allow Others to Join**.
2. Connect the iPhone to the Mac with a USB data cable. If prompted, click
   **Allow** on the Mac and tap **Trust** on the iPhone.
3. Keep the Mac connected to its usual Wi-Fi network. On the Mac, go to
   **System Settings → Network → iPhone USB → Details**, turn off
   **Disable Unless Needed**, and confirm that **iPhone USB** shows **Connected**.
4. In Drift, open **Settings → Speed → Connection Booster → Setup…** to
   check the tether status. In **Settings → Connection → Outgoing peer networks**,
   select both **Wi-Fi** and **iPhone USB**, then click **Apply Engine Settings**.

Drift can transfer torrent data over both connections when peers are available
on each. The torrent's **Peers** tab shows the local IP for each connection.
Speed gains depend on the swarm, and the USB connection uses cellular data.
[Apple’s USB Personal Hotspot instructions](https://support.apple.com/en-us/111785)

## Languages used

- **Swift** (SwiftUI, AppKit, Swift Concurrency) — the entire app
- **C++17 + libtorrent 2.1.3** — the embedded engine (`engine/`)
- **Swift Package Manager / CMake** — app + engine build systems
- **Bash** — dev/release packaging scripts

## License

Drift is licensed under the **GNU General Public License v3.0 only**
(GPL-3.0-only). The complete corresponding source code is this repository;
use the tag that matches your release. See [`LICENSE`](LICENSE).

The embedded engine in `engine/` is licensed separately under
**BSD-3-Clause**. Bundled third-party components:

- **libtorrent 2.1.3** — BSD-3-Clause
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
- Development was **helped along by GPT-6.2 Astra from OpenAI and Gemini 4 Neon from Google**.
- Proudly **made in Mumbai by Harsh Sanket**.

---

a **Harsh Sanket** production
