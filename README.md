# Drift

Drift is an open-source BitTorrent client and direct download manager for Apple Silicon Macs.

## Overview

Drift brings torrents, HTTP downloads and RSS feeds into one native macOS app. It uses SwiftUI and includes its own libtorrent engine, so you can start downloading without setting up a server.

## What's new in [3.3.1](https://github.com/Harshsanket/drift/releases/tag/v3.3.1)

- Open **Backup & Recovery** to save snapshots, undo batch removals or export encrypted torrent metadata and preferences. Copy downloaded files separately when moving to another Mac.
- Review startup recovery reports and resume active transfers when a missing drive reconnects.
- Resume playback, select episodes from a playlist and see buffering estimates.
- Review tracker history, peer contributions and speed trends. Set custom seeding ratios or durations.
- Combine Smart Folder conditions, review automation activity and schedule speed profiles by network type.
- Resume downloads reliably after a rapid pause and restore normal speeds when temporary limits expire.

## Earlier changes in [3.3.0](https://github.com/Harshsanket/drift/releases/tag/v3.3.0)

- Play supported audio and video while downloading. Playback starts once Drift verifies the pieces it needs.
- Use Smart Folders to route downloads, move completed torrents and remove old library entries while keeping their files.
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
