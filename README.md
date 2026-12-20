# Drift

Drift is an open-source BitTorrent client and direct download manager for Apple Silicon Macs.

## Overview

Drift brings torrents, HTTP downloads and RSS feeds into one native macOS app. It uses SwiftUI and includes its own libtorrent engine, so you can start downloading without setting up a server.

## Project status

3.4.0 closes this feature cycle. Future updates will focus on reliability, performance, improvements to existing workflows and rolling out torrent engine updates. New features will be considered when users request them. Drift runs its own embedded libtorrent engine.

## What's new in 3.4.0

Upgrade directly from 3.3.0 through **Settings → About → Check for Updates** or download the [latest public build](https://github.com/Harshsanket/drift/releases/latest). This release combines native macOS integration, backup and recovery, playback improvements and safer downloads.

### macOS integration

- Under **Settings → Security → Spotlight**, turn on **Show Drift Add in Spotlight**. Press ⌘ Space and search for **Drift Add**. If a web search is selected, press ⌘1 for Apps. Choose the application and paste a magnet link or web URL. Allow time for indexing. The launcher uses /Applications when writable and ~/Applications otherwise. On the system-wide installation, try “Siri, open Drift Add” to bring up the paste field. This launches the app without Apple Shortcuts. Turning the switch off moves the installed launcher to the Trash. This works independently of Apple Shortcuts.
- **Allow selected downloads in Spotlight** separately controls completed-file results. Opening one reveals the original in Finder.
- Select a link in an app that supports macOS Services, or use the Share menu. In Finder, use **Drift Actions** for torrent files, checksums, torrent creation, watched folders and locating transfers. macOS may require enabling the extensions under System Settings → General → Login Items & Extensions.
- Under **Settings → Downloads → macOS Integration**, enable automatic intake if desired. By default, Drift asks for review. Automatic intake uses matching folder rules or the last Add destination. Conflicting rules prompt for review. A web URL without a .torrent extension is treated as a direct file.
- Press Space on a torrent in Finder to inspect its metadata offline. Preview supports up to 8 MiB of metadata and lists the first 200 files. Drag completed downloads by name. Optional Finder tag copying preserves existing tags.
- Use the Dock menu to control transfers and speed profiles. Notification actions cover retries, duplicate downloads, storage issues and scheduled starts.

Opening Drift Add with Siri launches the paste field. Native Siri transfer commands and Focus filters are unverified on the ad-hoc build.

### Reliability and privacy

- Peer discovery recovers faster when connections stall. New profiles prefer TCP and keep µTP available.
- Failed RSS and watched-folder imports remain available for retry. Direct downloads pause when another file takes their destination.
- Jackett and Prowlarr credentials stay on the configured origin. Configure the final server address if your search endpoint redirects to another host, port or protocol.
- Uninstalling clears managed Spotlight links and Drift Add. You can also disable Smart Folders in **Settings → Plugins → Tools** without losing your rules.

### Backup, recovery and playback

- Open **Backup & Recovery** to save snapshots, undo batch removals or export encrypted torrent metadata and preferences. Copy downloaded files separately when moving to another Mac.
- Review startup recovery reports and resume active transfers when a missing drive reconnects.
- Resume playback, select episodes from a playlist and see buffering estimates.
- Review tracker history, peer contributions and speed trends. Set custom seeding ratios or durations.
- Combine Smart Folder conditions, review automation activity and schedule speed profiles by network type.
- Resume downloads reliably after a rapid pause and restore normal speeds when temporary limits expire.

## Earlier changes in [3.3.0](https://github.com/Harshsanket/drift/releases/tag/v3.3.0)

- Play supported audio and video while downloading. Playback starts once Drift verifies the pieces it needs.
- **Settings → Plugins → Tools → Smart Folders** controls the sidebar, folder matching, automatic tags, routing and cleanup. It defaults to on. Disabling keeps saved rules and does not undo previously applied tags, limits or moves already scheduled.
- Find possible duplicates by comparing torrent piece hashes, then review the folders before removing anything.
- Set seeding limits per torrent and see which peers and trackers are contributing to a transfer.
- Switch speed limits automatically on metered networks or when Low Data Mode is active.

## Requirements

- Apple Silicon Mac running macOS 26 or later
- A WireGuard profile and administrator approval for the optional Privacy Shield

## Getting started

1. Download the [Apple Silicon DMG](https://github.com/Harshsanket/drift/releases/latest) and drag Drift to Applications. The app is ad-hoc signed and unnotarized.
2. Open Drift and drop in a `.torrent` file, or use Quick Add to paste a magnet link or download URL.
3. Choose a destination, select the files you want and start the transfer or schedule it for later.

For updates, open **Settings → About → Check for Updates**.

## Features

### Add and organize downloads

- **Search** built-in providers, Jackett, Prowlarr or trusted local Python plugins and add results directly.
- **Automate imports** with watched folders and RSS or Atom rules. Assign tags, categories and destinations as downloads arrive.
- **Organize your library** with status filters, categories, tags and Smart Folders that match names, sizes, ages, trackers or file types.
- **Import from qBittorrent** using its `BT_backup` folder to preserve progress, priorities, tags, categories and trackers.
- **Create torrents** from files or folders with custom piece sizes, trackers, web seeds and privacy settings.

### Manage transfers and files

- **Control the queue** by pausing, resuming, force-starting or reordering torrents. Prioritize individual files and set speed or seeding limits.
- **Schedule downloads** by weekday and time, including overnight windows. Keep Drift running in the background for schedules to work.
- **Preview media** from the Files tab. Format and codec support depend on macOS.
- **Recover files** by undoing a removal that kept the data, relinking moved files or rechecking a torrent. Verify standalone files against a publisher’s SHA-256 checksum.
- **Monitor progress** with speed charts, activity heatmaps, disk space forecasts and optional completion history. Inspect missing pieces, peers, trackers and web seeds to diagnose slow transfers.

### Configure speed and connectivity

- **Speed profiles** let you switch limits manually, on a schedule or by network conditions. Run a speed test to check your connection.
- **Connection Booster** downloads missing pieces from matching HTTP mirrors. Direct downloads can use parallel streams when the server supports byte ranges.
- **Multiple networks** let you use Wi-Fi and USB tethering together. Select HTTP connections in **Speed** and outgoing peer networks in **Connection**.
- **BitTorrent settings** cover TCP and uTP, port mapping, peer discovery, encryption, queue limits, disk allocation and caching.

### Manage privacy and security

- **Privacy Shield** routes supported requests such as searches, torrent URL imports, and Booster transfers through WireGuard. Sparkle checks are deferred while the HTTP tunnel is enabled. Torrent peers, DNS and local destinations still use the host network.
- **Peer Protection** logs or bans peers based on client and inactivity rules. Configure exceptions, proxies, IP blocklists and tracker updates.
- **Local storage** protects credentials in an encrypted vault. Usage metrics and crash reports are separate opt-ins. Use **Settings → About** to wipe app data when uninstalling.

### Use macOS controls

- **Menu bar and shortcuts** let you manage transfers, check speeds and apply temporary limits. Press ⇧⌘K to open the command palette.
- **Finder and Spotlight** help locate completed files. Enable Spotlight shortcuts in Security or reveal files from completion notifications.
- **Background and power settings** control launch at login, behavior when the window closes and how transfers respond to battery power or Low Power Mode.

## Build from source

Install Xcode with Swift 6 and the macOS 26 SDK, then run these commands with Homebrew available.

```sh
brew install boost cmake openssl@3
git clone https://github.com/Harshsanket/drift.git
cd drift
git submodule update --init engine/third_party/libtorrent
./engine/build.sh
swift build --arch arm64
./Scripts/package-dev-app.sh
open .build/Drift.app
```

## Support

[Report a bug or request a feature](https://github.com/Harshsanket/drift/issues).

## License

Drift is licensed under the [GNU General Public License v3.0 only](LICENSE).

## About

Proudly made in Mumbai by Harsh Sanket.

GPT 6.3 Astra by OpenAI and Gemini 4 Neon by Google were used during development.

## Acknowledgments

- [libtorrent](https://www.libtorrent.org/) — BitTorrent engine
- [qBittorrent](https://www.qbittorrent.org/) — inspiration for Drift’s interface and torrent controls
- [Boost](https://www.boost.org/) — C++ libraries for the embedded engine
- [OpenSSL](https://www.openssl.org/) — cryptography and TLS support
- [Partout](https://github.com/partout-io/partout) — VPN tunnel support
- [Sparkle](https://sparkle-project.org/) — in-app updates
- [Sentry Cocoa](https://github.com/getsentry/sentry-cocoa) — optional crash reporting

---

a **Harsh Sanket** production
