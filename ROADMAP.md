# Drift 3.2.1–3.6 release plan

The next release is 3.2.1. Ship a small working increment, measure it against the last stable build, and resolve regressions before starting the next increment. The items below are planned unless marked verified. No release or rollout is implied.

## 3.2.1 · Connection Booster and reliable downloads

### Pre-release priority · Background transfers and lid closure

Implement and verify before the planned December 13, 2026, 11 AM IST release. The request arrived after midnight, so this uses the existing release date. Push only after verification and the user's release instruction.

- Audit the existing Prevent idle sleep option and its power assertions across direct downloads, torrent downloads, scheduled starts and background operation. While enabled and eligible transfers are actively downloading, keep the process running and prevent automatic idle sleep. Allow the display to turn off.
- Recompute assertion ownership when transfers start, pause, finish, fail or reach their scheduled end. Release it when no eligible downloads remain, the option is disabled or Drift quits. Preserve manual pauses. Define seeding behavior explicitly before implementation.
- Use the separate IOKit clamshell-sleep control through an unprivileged leased helper under the same Prevent idle setting. Idle-sleep assertions alone do not provide this behavior. Show helper startup, active and failure states in Settings. Restore normal lid sleep after completion, disable, quit, app crash or expired lease. Recover after a helper crash and retry failed protection. This uses a private kernel API and requires revalidation on OS updates. Verify actual lid closure on AC and battery, including a power transition while closed. The December 13 physical test passed on Mac16,13, including closed-lid byte progress on AC, battery and across unplugging. Revalidate on other supported machines and OS updates.
- If macOS sleeps, checkpoint transfers safely and reconnect on wake without losing bytes, duplicating writes or overriding manual pauses. Resume only transfers still allowed by the scheduler and route policy.
- Verify with real direct and torrent transfers. Record byte progress before closure, during the closed-lid interval and after reopening, plus power assertions and macOS sleep logs. Test background window closure, display off, explicit sleep, power changes, schedule boundaries and completion. Validate final file hashes, CPU and memory, and confirm the assertion disappears after the last eligible download stops.
- Save evidence and limitations in RELEASE-3.2.1-QA.md. Rebuild the candidate after implementation, run the affected regression tests and repeat package and update validation before pushing. The December 13 implementation and automated results are recorded there. Physical lid-closure transfer verification passed on the tested Mac. Broader repeated sleep/wake checks remain open.

Platform references include [Apple sleep and wake behavior](https://support.apple.com/en-euro/guide/mac-help/mh10330/27/mac/27) and [Apple sleep settings](https://support.apple.com/en-euro/guide/mac-help/mchle41a6ccd/mac).

### 1. Establish a baseline

- Preserve the 3.2.0 build and compare it with the current scheduler build on the same Mac, disk, power profile, network and test data. Record cold launch, idle cost, scrolling, throughput, peak memory and file integrity. Use isolated profiles and reproducible test transfers.
- Check Downloads with no items, one item, hundreds of items and a large multi-file torrent. Check Start, End, weekday selection, keyboard navigation, background warning and overnight windows. Make sure finished downloads follow seeding preferences and a manual pause survives relaunch.
- Identify which transfers use the system route, a selected interface or Privacy Shield. Keep the existing single-route path available as a fallback.

### 2. Build Connection Booster first

- **Network selection.** Add an opt-in interface list under Speed. Show connection type, current rate, combined throughput and why a route is unavailable. Leave metered connections off by default. Respect interface binding and Privacy Shield before opening any transfer. When a required protected route is unavailable, pause and explain why.
- **Direct downloads.** In Booster.swift, separate chunk planning, network selection and disk writes. Assign small byte ranges from one shared queue to eligible connections. Bound memory and outstanding writes. Validate range responses, file identity and lengths before reusing partial data. Use one stream for servers without range support.
- **Adaptive mode.** Retain 1×, 2×, 4× and 8× as total stream budgets per transfer. Let Auto increase gradually when the disk and server keep up. Back off on throttling, timeouts and slow writes. Requeue interrupted work when an interface disappears. Never silently enable another network.
- **Torrent coverage.** Apply the same policy to HTTP web seeds in TorrentBoost.swift. Keep ordinary peer traffic on its configured route until the engine work in 3.4. Label these modes separately so users know which transfers can benefit.
- **Acceptance.** Compare single and combined routes on independent internet connections and on two adapters sharing one uplink. Verify per-interface byte counters, route loss, sleep, resume, fixed stream limits, disabled interfaces, metered settings and tunnel changes. Check every output against its reference digest. Report measured gains and limitations without promising a multiplier.

### 3. Defer browser extension integration

Browser extension settings, native messaging host, extension resources and drift URL handoffs are removed from 3.2.1. The prototype is preserved under Deferred/BrowserIntegration outside shipped targets. Ordinary magnet links, torrent files and pasted download URLs remain available.

### 4. Finish high-priority quality-of-life work

- Detect duplicate torrents by info hash and existing downloads by destination and source. Offer to reveal, resume or choose a new location.
- Check remaining disk space across active transfers. Pause safely before exhaustion and offer a new destination or retry.
- Show the next scheduled start, overnight end and reason for waiting in Home. Explain stalls using observed factors such as unavailable peers, storage, active limits or a missing route.
- Keep the global alternative-speed controls in Speed. Avoid per-file speed controls in the scheduler.
- Run the full release checks below. If an optional item fails, defer it rather than weaken the checks for the Booster.

## 3.4 · Torrent acceleration and browser automation

Ship the first Chromium integration here after verifying persisted opt-in in real Chrome, Brave and Edge profiles, extension installation and removal, moved app paths, closed-app launch, exact URL preservation, one accepted link per transfer, cancelled review and unavailable-host fallback. Restore native messaging only with approved extension origins, strict framing and URL validation. Test upgrades without browser settings enabled by default. Review the deferred prototype before restoring it. Firefox, Safari and automatic capture follow only after this explicit-send flow is stable.


- Evaluate multi-interface peer routing in the embedded engine. Balance new peers across allowed connections, honor private-torrent behavior and binding rules, and avoid unnecessary reconnects. Benchmark a controlled swarm before enabling it.
- Add per-network caps, cellular budgets and network profiles. Add a clear indication when a slow server or disk limits speed.
- Extend browser support to Firefox and Safari. Add opt-in automatic capture, excluded sites and a minimum size. Only add authenticated downloads after a separate consent and privacy review. Never persist session material in logs, history or analytics.
- Add batch URL import, shared queue limits, bulk retry, expired-link replacement with identity checks and temporary speed limits.
- Test browser compatibility, cancelled handoffs, network switching, private torrents and queue fairness under contention.

## 3.5 · Organization and recovery

- Add smart folders and tag rules for destination, speed and seeding. Preview rule effects before applying them to existing files.
- Add optional local history with retention controls, undo for removal without file deletion, checksum verification and moved-file recovery.
- Add battery-aware transfer profiles, menu bar schedule summaries, actionable notifications, Finder actions and a command palette.
- Test rule conflicts, external drive removal, disk exhaustion, interrupted moves, history deletion, battery use and large-library search.

## 3.6 · Advanced features and macOS integration

- Prototype media preview with verified pieces, safe cancellation and automatic restoration of file priorities.
- Investigate swarm merging only for matching, verifiable data. Keep private torrents isolated. Defer if correctness or privacy cannot be demonstrated.
- Prototype opt-in remote management with paired devices, read-only access first, revocation and a separate security review before enabling control.
- Add optional Spotlight indexing, a transfer inspector and richer menu bar controls. Verify that removed and excluded items disappear from indexes.
- Test prolonged use, preview interruption, malformed media, revoked devices, privacy settings, upgrade and rollback. Ship only independently validated features.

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
