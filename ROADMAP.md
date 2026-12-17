# Drift release roadmap

**3.3.0 combines Smart Folders, media playback, torrent insights and automation.** Minor updates increment the patch number. Reserve a 0.1 bump for major updates. Later stage numbers are provisional.

## 3.2.1 · Released December 13, 2026 · Build 321

- Connection Booster distributes HTTP ranges and torrent web-seed requests across selected connections with Auto or 1×, 2×, 4× and 8× stream limits.
- Separate outgoing peer settings balance new TCP connections across selected adapters. Peer downloads can use Wi-Fi and iPhone USB together without web seeds. Drift retries stalled discovery and reuses DHT contacts after clean shutdown when eligible.
- Statistics handles iPhone USB speed tests on IPv6/NAT64 networks.
- The scheduler supports selected files, weekdays, overnight windows and running until completion. Home shows the next start or end.
- Prevent idle sleep supports closed-lid transfers. Battery and Low Power Mode each support pause or temporary Alt Speed.
- Duplicate detection, low-storage pauses, range validation and stall explanations improve recovery.

[Release](https://github.com/Harshsanket/drift/releases/tag/v3.2.1) · [Test results and limitations](RELEASE-3.2.1-QA.md)

Six Debian torrent trials showed simultaneous peer downloads on both interfaces. Results depend on the swarm. Closed-lid tests passed on the tested Mac. Recheck the private lid-control API on new macOS versions and hardware.

## 3.2.2 · Released December 14, 2026 · Build 322

The following were planning targets. See the [release](https://github.com/Harshsanket/drift/releases/tag/v3.2.2) for shipped features. Checks and limitations are recorded in the [3.2.2 test report](RELEASE-3.2.2-QA.md).

### 1. Measure usage and enforce network controls first

- Show live rates and cumulative bytes per interface for direct downloads, web seeds and peers. Distinguish measured usage from estimates and explain when the server, disk or peer supply limits speed.
- Add per-network upload and download caps, then cellular budgets with a reset date, warning and cutoff. Persist usage across restarts. Explain which traffic counts and any in-flight overshoot. Verify engine coverage before offering a hard cap.
- Save profiles for Wi-Fi, tethering and combined use. Require explicit opt-in for metered routes. Keep Privacy Shield and binding rules authoritative. Pause with a reason when no permitted route remains.
- Verify with simultaneous transfers, a small test budget, restart, reset and adapter changes. Compare counters with interface measurements and confirm disabled routes carry no transfer traffic.

### 2. Improve torrent routing under changing conditions

- Benchmark the shipped TCP balancing against a controlled swarm. Measure useful bytes, stalls and reconnects on fast, slow and intermittent connections. Track TCP and uTP separately.
- Prefer healthy routes with spare capacity for new peers. Back off failed routes and probe for recovery without disconnecting productive peers. Preserve private torrent restrictions and proxy settings.
- Repeat no-web-seed trials across cold starts, USB removal and reconnection, VPN changes and sleep. Check piece hashes, permitted routes and single-network performance before enabling changes by default.

### 3. Make large download queues easier to manage

- Preview pasted URL batches with individual errors and duplicate choices. Add shared concurrency limits and fair scheduling across direct downloads and torrents.
- Add bulk retry for failed items and timed speed limits that restore prior settings. Respect manual pauses, scheduled windows and power policies.
- Let users replace expired URLs. Resume only when a strong validator or trusted digest establishes file identity. Otherwise offer a clean restart.
- Test mixed queues, cancellation, changed content, relaunch and expired timers. Verify final hashes and ensure retries never duplicate files.

## 3.2.3 · Recovery and organization · December 15, 2026 · Build 323

See the [development checks and remaining release tests](RELEASE-3.2.3-QA.md).

1. Start with undo for removal that kept files, checksum verification and relinking moved files. Verify data before resuming. Add optional local history with retention and deletion controls.
2. Add smart folders and tag rules for destination, speed and seeding. Preview affected transfers and resolve conflicting rules before applying changes.
3. Add Finder actions, actionable notifications, battery-aware profiles and a command palette. Test external drive removal, interrupted moves, full disks, history deletion and searches across large libraries.

## 3.2.4 · Menu bar, torrent health, ETA and Spotlight · Build 324 · Released

- The menu shows combined speeds, a minute of transfer history, upcoming starts, five direct downloads and up to eight incomplete torrents. Use the transfer submenus to pause or resume, or set Alt Speed for 15, 30 or 60 minutes.
- Hover over the swarm icon or open General to see connected peers, visible copies and configured limits. Availability reflects the connected swarm and local pieces.
- ETA uses a rolling speed estimate for direct downloads and torrents, including boosted torrent data. Check estimates after pauses, long stalls and changes in file selection.
- Turn on Spotlight in Settings → Security, then select completed downloads individually with the magnifying glass in Downloads or Files. Drift creates local .driftlink shortcuts in ~/Drift Spotlight. Each contains only an identifier and reveals the validated original in Finder. Removing an entry leaves the file intact. Disabling integration clears Drift’s entries.
- See [development checks](RELEASE-3.2.4-QA.md).

## 3.2.5 · Performance and download intelligence · Build 325 · Release candidate

- Protect productive peers and outstanding requests. Reduce new peer attempts when download limits, half-open connections or queued disk work indicate pressure.
- Recover after path changes and wake without overriding network bindings, proxy policies or private tracker rules.
- Explain likely transfer constraints in General and warn about estimated space shortfalls across concurrent downloads on the same volume.
- Reuse library ordering for speed changes, bound cached detail tables and load saved transfers before reporting the engine ready.
- See [measurements and remaining checks](RELEASE-3.2.5-QA.md).

## 3.3.0 · Library, playback and automation · Build 330 · Release candidate

The planned 3.2.6 Smart Folder work and the 3.3.0–3.3.2 feature stages share one major release.

- **Library** includes Smart Folder presets, icons, colors, any/all keyword matching, tag, largest file type, tracker host, status, age and size. On add uses information available in the Add sheet. On finish reserves a destination when metadata arrives for a new torrent. Automatic cleanup is off by default and keeps files on disk.
- **Files** includes a native player for supported audio and video. Drift buffers missing ranges, temporarily prioritizes a limited piece window and restores priorities on exit. Playback needs an active transfer to fetch missing pieces.
- **Torrent controls** include ratio or time presets per torrent, unlimited seeding, optional metadata-based duplicate comparisons, tracker observations and peer contribution summaries.
- **Speed** can apply alternative limits on metered networks or in Low Data Mode without changing the saved manual profile.

See [3.3.0 verification and limitations](RELEASE-3.3.0-QA.md).

## Deferred advanced features

**Remote management** — Prototype paired, read-only access with explicit device approval and revocation. Verify revoked devices lose access and review security before adding commands.

Keep swarm merging experimental. Require verifiable matching data and private torrent isolation before considering release.

## 3.6 · Browser integration last

1. Review the [deferred prototype](Deferred/BrowserIntegration/README.md). Start with opt-in **Send to Drift** for Chrome, Brave and Edge. Validate extension origins, message framing and URLs. Show a review step before adding a transfer.
2. Test installation, removal, moved app paths, closed-app launch, cancellation and missing-host fallback in real profiles. Preserve the exact URL and create one transfer per accepted handoff. Keep integration off after upgrades unless explicitly enabled.
3. After explicit sending is reliable, extend to Firefox and Safari. Add optional automatic capture with site exclusions and minimum size last. Review authenticated downloads separately and keep session data out of logs, history and analytics.

## Release checks for every increment

These are proposed acceptance targets. Record actual results for each build, including failed and skipped tests.

| Check | Method | Proposed pass condition |
|---|---|---|
| Correctness | Unit and integration suites, local range server, controlled torrent swarm, pause and relaunch | No unexpected failures, corrupt files, duplicate writes or lost resume state |
| Stability | 100 start/pause/resume cycles, 20 network interruptions, 10 sleep/wake cycles and an 8-hour mixed workload before release (3.2.1 uses a shortened downloader test documented in [QA](RELEASE-3.2.1-QA.md)) | No crash, hang, leaked transfer or unbounded memory growth |
| Responsiveness | Five repeated runs with 0, 100 and 1,000 transfers. Measure launch and p95 interaction latency | No more than 10% slower than the prior release on the same machine |
| Resource use | Sample idle CPU over 10 minutes, memory after each cycle and peak memory during transfers | Idle CPU within one percentage point of baseline. Investigate peak memory growth over 10% |
| Throughput | Compare the same payload at 1×, 2×, 4×, 8× and Auto. Record median rates, disk waits and hashes | No more than 5% single-route regression, correct bytes and demonstrable use of both eligible routes |
| Privacy | Verify opt-outs, protected routing, disabled interfaces and redacted diagnostics | No unexpected transmissions or route changes |
| Packaging | Install a clean DMG, upgrade from the prior public build through Sparkle, verify signatures and preserved preferences, test recovery | Both install paths work, invalid updates are rejected and a rollback path is documented |

Save a short report with build ID, Mac and OS, network topology, fixtures, before/after measurements, known limitations and the release decision. Stop on data loss, incorrect routing, broken updates or reproducible crashes. Keep the previous working build available and obtain approval before public distribution.
