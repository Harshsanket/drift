# Drift

<p align="center">
  <b>Drift</b> — a native macOS Torrent client
</p>

![Version 3.3.1](https://img.shields.io/badge/version-3.3.1-blue)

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

Drift **v3.3.1** (build 331) targets Apple Silicon Macs running macOS 26 or later. Please report any issues via [Issues](https://github.com/Harshsanket/drift/issues).

[Download the Apple Silicon DMG](https://github.com/Harshsanket/drift/releases/download/v3.3.1/Drift-3.3.1-arm64.dmg) · [ZIP archive](https://github.com/Harshsanket/drift/releases/download/v3.3.1/Drift-3.3.1-arm64.zip) · [Release notes](https://github.com/Harshsanket/drift/releases/tag/v3.3.1)

Existing users can choose **Settings → About → Check for Updates**. This build is ad-hoc signed and unnotarized. See the [verification report](RELEASE-3.3.1-QA.md) for test results and limitations.

## What’s new in 3.3.1

- **Back up your library.** Open **Backup & Recovery** from the sidebar menu or command palette. Save a snapshot, export selected torrents, or transfer settings and Smart Folder rules to another Mac. Portable exports need a password of at least 12 characters. Keep it safe.
- **Recover removed torrents.** Undo a batch removal or review the last 25 local snapshots and removals that kept files. Restore missing torrents paused, choose a new parent folder if necessary, and opt in to schedules. Imported rules start in manual mode.
- **Recover after interruptions.** Drift reports unreadable resume records after startup. Reconnect a missing drive at its original mount path to resume previously running torrents. Manually paused torrents stay paused.
- **Continue watching.** Resume playback, right-click the play button to select an episode, and see estimated buffering time when a download rate is available.
- **Diagnose slow transfers.** Review recent speed comparisons, tracker history, observed peer contributions and completion outlook. Samples accumulate while the corresponding details tab is open. Right-click a torrent to set a custom seeding ratio or duration.
- **Refine automation.** Match any or all Smart Folder conditions, review Activity, filter completion notifications by tag and restrict scheduled speed profiles by network type.
- **Reliability fixes** cover rapid pause and resume, expired temporary speed limits and clipped transfer details.

### Moving to another Mac

Copy downloaded files separately. Backups preserve torrent metadata or magnets, priorities, tags, torrent schedules, Smart Folders and selected preferences. They exclude file contents, direct HTTP downloads, VPN secrets and executable hooks. Private trackers can include access tokens, so protect your exports. Local history uses a key stored alongside it on this Mac.

To share settings and rules for the current session, enter a password and choose **Sync via iCloud Drive** on each Mac. Select the same private folder. Incoming changes pause sharing for review. Cross-Mac delivery is still awaiting live verification.

## Media and organization in 3.3.0

- **Play while downloading.** Open a torrent’s Files tab and click the play icon beside a supported MP4, MOV, M4V, MP3, M4A, AAC or WAV file. Playback waits for verified pieces. Keep the transfer running to fetch missing data. Codec support depends on macOS.
- **Organize with Smart Folders.** Start with a preset or combine all/any keywords, tag, status, size, age, tracker host and largest file type. Assign an icon and color. Choose a destination in Actions to route new downloads on add or move new matching torrents on completion.
- **Keep files when cleaning up.** Optional cleanup removes stopped, completed matches from the library after 7, 30 or 90 days. It skips selected and scheduled torrents. Review the matches before enabling it.
- **Find Duplicates** compares v1 piece hashes for equal-sized torrents with the same piece layout. Review the folders without deleting anything.
- **Manage seeding and diagnose transfers.** Right-click a torrent for ratio, duration or unlimited seeding presets. Trackers shows the percentage of working observations while the tab is open. Peers shows active contributors, idle peers and the largest share of current download speed.
- **Adapt to your network.** In Settings → Speed, choose automatic alternative limits for metered connections, Low Data Mode or either condition. Your regular profile returns when the condition clears.

## Performance and recovery in 3.2.5

- **See what’s slowing a torrent down.** Open General to check for missing pieces, unavailable peers, a connection interruption, queued disk writes or an active speed limit.
- **Plan for disk space.** Drift estimates how much space active downloads on the same volume may need. A forecast is advisory. Drift pauses torrent writes when the immediate space check fails.
- **Recover after interruptions.** Drift groups repeated network and wake events, retries stalled public torrent discovery and allows more time for interrupted direct downloads to reconnect.
- **Keep productive peers.** Drift protects recent contributors and pending transfers while adjusting new connection attempts under load. Your configured limits still apply.
- **Browse large libraries more smoothly.** Speed updates reuse the existing sort order. Drift bounds cached file and peer tables and loads saved transfers before reporting the engine ready.

## Menu bar, torrent health and Spotlight in 3.2.4

- **Control transfers from the menu bar.** Check combined speeds, the last minute of activity and the next scheduled start. Pause or resume individual transfers and apply Alt Speed for 15, 30 or 60 minutes. The menu shows up to five direct downloads and eight incomplete torrents.
- **Check torrent health.** Hover over the swarm icon or open General to see connected peers, visible copies and speed limits. Partial availability means the currently visible swarm is missing some pieces.
- **Get steadier time estimates.** Drift smooths speed changes and resets the estimate after a pause or a long interruption. Time spent connecting no longer lowers the first speed sample.
- **Find completed files in Spotlight.** Enable the option in Settings → Security. Click the magnifying glass in Downloads or a torrent’s Files tab, then search for the filename with ⌘ Space. Open the Drift result to reveal the original in Finder.

Spotlight is off by default. Drift creates shortcuts in `~/Drift Spotlight`. The shortcut name includes the filename and its contents hold a random identifier. Allow time for macOS to index the folder. Turning off the feature removes managed shortcuts and keeps your downloads.

## Recovery and organization in 3.2.3

- **Recover a torrent.** Remove a single torrent while keeping its files and choose Undo within 20 seconds. It returns paused. Resume to verify its data. Deleting files, closing Drift or making another removal ends the opportunity to undo. Schedules are cleared on removal.
- **Relink files.** Stop the torrent, right-click it and select Relink Existing Files. Choose the parent of the original file or torrent folder. Keep the original names and relative paths. Drift checks the files on resume. Use Set Location instead if Drift should move them.
- **Verify a file.** Choose Verify File in the sidebar, select a local file and paste the publisher’s SHA-256 digest. Hashing runs locally.
- **Manage history.** History starts off. Opt in to 7, 30 or 90 days of names and completion dates for up to 500 downloads. Forget individual entries, clear everything or turn history off to erase it.
- **Organize torrents.** Smart Folders match names and tags. Enable automatic tagging for new matches. Review existing matches before applying a tag, a download cap or super seeding. Choose among matching destinations in Add Download. A destination choice only affects that addition.
- **Use macOS controls.** Press ⇧⌘K for the command palette. Reveal downloads from Finder actions and completion notifications. Choose Full speed, Balanced or Save battery in General, or customize the battery and Low Power Mode actions separately.

## Network and queue improvements in 3.2.2

- **Shared download queue** — In Downloads → Queue, choose 1, 2, 4 or 8 simultaneous downloads across torrents and direct files. Seeding stays separate. Unlimited disables the shared limit.
- **Network limits** — Set torrent upload and download limits per adapter in Settings → Connection. In Speed, choose networks and set daily budgets for selected HTTP transfers and web seeds. HTTP budgets exclude peer traffic and reset at local midnight.
- **Peer recovery** — Drift retries discovery after network changes and looks for replacements for idle peers in crowded swarms. Trackers now distinguish a skipped route from a failed request.
- **Download tools** — Import multiple URLs, skip duplicates, retry failed files and replace expired links. Reusing partial files requires the same origin and path, a strong matching ETag and a matching size.
- **Temporary Alt Speed** — Use alternative limits for 15, 30 or 60 minutes without changing the saved speed profile.

## Features

- **Embedded engine** — a bundled arm64 `drift-engine` built on libtorrent
  2.1.3, supervised as a child process over a private Unix socket. No Docker,
  server, or separate install.
- **Full engine & protocol settings** — tabbed Settings (`General`,
  `Downloads`, `Connection`, `BitTorrent`, `Speed`, `RSS`, `Security`,
  `Shortcuts`, `Advanced`, `About`; press `Esc` to close) with live
  `settings_pack` synchronization: listen and outgoing network interface
  binding, TCP/uTP protocol mode, UPnP/NAT-PMP, SOCKS4/SOCKS5/HTTP proxy
  with authentication, IP blocklist filtering, DHT/LSD/PeX, encryption
  mode, anonymous mode, queueing and seeding ratio/time limits, disk
  preallocation, incomplete temp folder/extension, AIO/hashing/buffer tuning,
  and Bytes (`kB/s`, `MB/s`) vs Bits (`kbps`, `Mbps`) speed units.
- **Torrent list** — clean essential default columns with status sidebar
  (All, Downloading, Seeding, Completed, Stopped, Queued, Stalled, Error),
  counts, text filter box, per-torrent **schedules**, per-torrent **speed
  limits**, and corrupted data cleanup options.
- **Context-aware bottom dock & expanded Details UI** — adaptive floating
  bottom dock showing cycling active download names and progress, Search
  `Clear` / RSS `Refresh` controls, conditional Shield indicator,
  alternative-speed turtle toggle with live limit tooltip, and
  active-colored upload/download arrows. Expanding the dock opens a
  marquee-titled inspector with **General** (progress strip + Transfer and
  Information cards), **Trackers**, **Peers**, **HTTP Sources**, and
  **Content** sections; per-file download priorities; add/edit/remove
  trackers and web seeds, reannounce; Boost, Finder reveal, and removal
  actions.
- **Manage torrents** — start / stop / force start / recheck / queue to
  top, up, down, bottom; rename; remove (optionally delete files or delete
  corrupted data).
- **Torrent Creator** — build `.torrent` files from local files or folders
  with custom piece sizes, trackers, web seeds, comments, and private flag.
- Add via **magnet link, URL or .torrent file** (drag & drop; large file
  guard), plus a floating **Quick-Add** popup (via global shortcut) that
  automatically pastes magnet/URLs from your clipboard.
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
- **Download Scheduler** in Settings → Downloads lets you select torrents,
  choose their files, and schedule direct downloads. Choose weekdays and a
  start time. Set an end time to pause automatically, including overnight.
  Without an end time, downloads continue until finished or paused. Drift
  must stay running. Enable background operation in General to close its window.
- **Parallel streams** in Speed offers Auto, 1×, 2×, 4× and 8× for new
  direct transfers and web-seed boosts, subject to server support.
- **Speed control, scheduler & speed test** — global and alternative
  transfer profiles, scheduled speed-limit windows by time and weekday,
  network interface selection, and a built-in speed test.
- **WireGuard tunnel & Privacy Shield** — 1-click ON/OFF Privacy Shield in
  the top bar (routes HTTP external search, torrent URL adds, Booster
  downloads, and update checks by default when active), upfront setup and
  profile prerequisite detection, and fixed helper startup handling. Local
  destinations, torrent peers, and DNS use the host network. Paste or import
  a WireGuard `.conf` in Settings.
- **Peer Protection** — qBEE-style anti-leech: flags known leecher
  clients (Xunlei, Thunder, QQ, Baidu, Xfplay, DLBT, offline downloaders…),
  media players parked in the swarm, and peers that connect but never move
  data (configurable timeout).
  Runs in three modes — Off, Shadow (log only) and Auto-ban — with a
  client/IP whitelist and a log of recent decisions; bans are persisted by
  the embedded engine.
- **Connection Booster & mirror discovery** — fetches missing pieces over
  parallel HTTP byte ranges for BitTorrent v1 and hybrid torrents with
  pieces up to 16 MiB. Clicking **Boost** prompts for a web seed / mirror
  URL or guides enabling Booster if requirements aren't met, with USB phone
  tether and Android **TetherKit** guidance. Boost tasks and direct
  downloads live in the Downloads window.
- **Search** — use built-in providers, connect Jackett or Prowlarr, or
  run trusted local Python search plugins. Add results directly to Drift.
- **Plugin updates** — sync trackers and IP blocklists with periodic
  GitHub update checks and in-app notifications.
- **Statistics & Activity heatmaps** — equal-sized Network & Protocol and
  Internet Speed Test cards, live transfer speed chart, Transfer totals,
  Torrents & Disk I/O, and GitHub-style **Active Days** and **Download
  Activity** heatmaps with uncapped layout-fit **Month / Year** toggles.
- **Background mode, Menu Bar & Global Shortcuts** — optional run in
  background and launch at login, 3-state Menu Bar item behavior with
  dedicated transparent icon and per-file controls, customizable up-to-3-key
  keyboard shortcuts (with optional global hotkey mode), and explicit
  opt-in **Battery / Low Power Mode** policies.
- **Encrypted local vault & privacy-first opt-in telemetry** — stores local
  secrets in an app-folder encrypted vault (`DriftVault`) without repeated
  macOS Keychain prompts; separate opt-in toggles in **Setup** and
  **Settings → About → Sharing** for anonymous usage metrics (session
  duration & transfer totals) and crash/diagnostic reports (Sentry, Apple
  MetricKit, engine stability, and tunnel failures), with full **Uninstall &
  Wipe Data** in About.
- **In-app updates** with Sparkle (`Settings → About → Check for Updates`).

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
- **GlobalHotkeyManager**, **ShortcutSettings**, **TorrentScheduleStore**,
  **ActivityTracker**, and **AppUninstaller** manage global/in-app
  shortcuts, torrent active windows, local heatmaps, and full app removal.
- Sensitive profiles and search keys live in Drift's encrypted local vault
  (`DriftVault`), with opt-in anonymous telemetry routed via **DriftTelemetry**
  and **Sentry** (`sentry-cocoa`).
- `UpdateChecker` polls the repository's GitHub releases; Sparkle-backed
  `UpdateService` verifies EdDSA signatures when an appcast feed is
  configured.

## Third-party packages

All three dependencies are pinned in `Package.swift` and `Package.resolved`
for reproducible release builds and refreshed with `swift package update`.

- **[Partout](https://github.com/partout-io/partout)** (GPL-3.0, `0.170.0`) — the
  WireGuard tunnel core and the prebuilt `PartoutNative` framework used by
  the app and its privileged helper.
- **[Sparkle](https://github.com/sparkle-project/Sparkle)** (MIT, `2.10.1`) —
  Shows the update prompt and verifies the download with EdDSA before
  installing it and relaunching Drift.
- **[Sentry Cocoa](https://github.com/getsentry/sentry-cocoa)** (MIT, `9.37.0`) —
  Powers optional opt-in crash diagnostics and MetricKit forwarding (with
  path/PII scrubbing enabled).

The embedded engine also uses **libtorrent 2.1.3** (BSD-3-Clause),
**Boost** (BSL-1.0) and **OpenSSL 3** (Apache-2.0); attribution ships in
`engine/licenses/` and inside the app bundle. The Drift app itself uses
Foundation, SwiftUI, AppKit, URLSession, MetricKit, and the packages above.

## Requirements

- macOS 26 (Tahoe) or later, Apple Silicon (ARM64)
- For the optional tunnel: a WireGuard profile and admin approval to start
  the privileged helper

## How to make it work

### 1. Grab a release build (embedded mode)

Download the latest Apple silicon DMG or ZIP from
the [Releases](https://github.com/Harshsanket/drift/releases) page. Open
the DMG and drag Drift to Applications (or unzip and move `Drift.app`).

This build is ad-hoc signed and not notarized. On first launch macOS may
block it: open **System Settings → Privacy & Security → Open Anyway**, or
run `xattr -dr com.apple.quarantine /Applications/Drift.app`. Only do this
for a DMG from Drift's official Releases page.

Drift opens with a multi-step Setup Guide for your download folder, appearance,
macOS permissions & background options, optional Connection Booster,
recommended plugins, and separated opt-in sharing preferences. Downloads
default to `~/Downloads`. Reopen the guide from **Help → Setup Guide**.

### Update an existing installation

In Drift 3.0.2 or later, go to **Settings → About → Check for Updates**.
When Sparkle offers an update, choose **Install Update**, then **Install and
Relaunch**. If Drift's HTTP tunnel is enabled, turn it off before checking.

For earlier versions, install the latest DMG from the Releases page.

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
DIST_DIR=dist/3.3.1 ./Scripts/package-dmg.sh
# → dist/3.3.1/Drift-3.3.1-arm64.dmg
# → dist/3.3.1/Drift-3.3.1-arm64.zip
# → dist/3.3.1/appcast.xml + release notes + SHA-256 files
```

Both packaging scripts use the bundled HTTPS relay. Set `DRIFT_TELEMETRY_URL` to override it or `DRIFT_SENTRY_DSN` to configure optional Sentry reporting.
Usage details and crash diagnostics are each opt-in under **Settings →
About → Sharing** (with full disclosure under **About Telemetry & Privacy…**).
**Help → Report a Bug** can export a report locally or send feedback when
configured. Release packaging keeps matching debug symbols under
`dist/symbols/<version>-<build>/`.

For usage analytics deployment, see [the telemetry relay](telemetry/README.md).

Run the unit suite with `swift test --arch arm64`.

> Building needs Xcode 26.4 or later (Swift 6.3+), CMake, and
> Homebrew `boost` + `openssl@3` (the engine links them statically).

## Background downloads

Enable Run Drift in background in General to keep Drift running after closing its window. Enable Prevent idle sleep and keep downloads running with lid closed to protect active direct downloads, torrent downloads and seeding uploads. The display may turn off. A separate helper maintains the lid-sleep control while transfers are active and restores normal lid sleep when activity stops, the option is disabled, or Drift exits. Settings shows whether closed-lid protection is active or unavailable. Wait for protection to become active before closing the lid. Keep the Mac on a ventilated surface during closed-lid transfers. Choosing Sleep still requests system sleep. Lid control uses a private macOS interface tested on macOS 27.2.1. Compatibility may vary with system updates.

For uninterrupted downloads, leave **On battery power** and **In macOS Low Power Mode** set to **Off**. Pause takes precedence over throttle and releases sleep protection when transfers stop. Automatic resume requires Drift to be running and the Mac awake. Throttle temporarily applies the alternative limits from Speed without changing your saved selection. HTTP transfers share one download budget, separate from the torrent engine’s limits. A limit of zero is unlimited.

Browser extension integration remains the last planned milestone. See [the release plan](ROADMAP.md).

## Use Wi-Fi and iPhone USB together

1. On your iPhone, turn on cellular data. In **Settings → Personal Hotspot**,
   turn on **Allow Others to Join**.
2. Connect the iPhone to the Mac with a USB data cable. If prompted, click
   **Allow** on the Mac and tap **Trust** on the iPhone.
3. Keep the Mac connected to its usual Wi-Fi network. On the Mac, go to
   **System Settings → Network → iPhone USB → Details**, turn off
   **Disable Unless Needed**, and confirm that **iPhone USB** shows **Connected**.
4. In Drift, open **Settings → Speed → Connection Booster → Setup…** to
   check the tether status. Allow metered interfaces if appropriate and select both networks in Speed for HTTP transfers. If you also want to bind torrent peers, in **Settings → Connection → Outgoing peer networks**,
   select both **Wi-Fi** and **iPhone USB**, then click **Apply Engine Settings**.

Privacy Shield takes precedence over network selection. With no selected networks, the system route applies subject to outgoing interface restrictions. Explicitly bound HTTP requests require a direct URL with a known file size. Redirects and chunked transfer encoding may require using the normal system route. Multiple adapters on a single internet connection may share one bottleneck.

In **Statistics**, run the USB speed test to check the tether independently. It consumes mobile data. Direct downloads can use multiple connections when the server honors byte ranges. Single-stream downloads use one connection. HTTP acceleration for a torrent requires a matching web seed or mirror. Without one, use **Outgoing peer networks** for BitTorrent connections.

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
- **Sentry Cocoa** — MIT

Full engine license texts ship in [`engine/licenses/`](engine/licenses) and
inside the app at `Drift.app/Contents/Resources/ThirdPartyLicenses/`. Source:
<https://github.com/Harshsanket/drift>.

## Thanks

- **Thank you to libtorrent and qBittorrent's contributors** — Drift builds
  on libtorrent and borrows qBittorrent's user-facing conventions.
- Development assistance from **GPT-6.3 Astra by OpenAI and Gemini 4 Neon from Google**.
- Proudly **made in Mumbai by Harsh Sanket**.

---

a **Harsh Sanket** production
