# Drift 3.2.2 · build 322 · development checks

Release candidate tested December 13, 2026. Scheduled for December 14 at 11 AM IST subject to remote and artifact checks. The app is ad-hoc signed and unnotarized.

## Selected network controls

Speed settings support three named adapter selections, Mbps limits and daily decimal MB budgets per selected HTTP interface. The selections do not change cellular consent or peer binding. Usage counts HTTP response payload, including retry traffic, with local midnight rollover. Accounting is periodically checkpointed and can lose recent bytes on abrupt exit. In-flight or buffered data can overshoot. The limit excludes system-routed requests, Privacy Shield traffic, torrent peers and uploads. Do not treat this as a carrier billing limit.

The meter test paced 100,000 bytes at 4 Mbps, processed 900 more reads, checked persistence, rejected further usage and verified the next-day reset. Live HTTP ranges returned 15,160 bytes per adapter and matched a reference after assembly. The USB speed test measured 1.11 Mbps down and 0.17 Mbps up during concurrent testing.

## Torrent bandwidth

Settings → Connection → Torrent bandwidth by network controls aggregate upload and download in KiB/s for each local adapter. A zero value removes that directional cap. TCP and µTP peers use libtorrent bandwidth classes matched to their local address. A tunnel can expose its virtual interface rather than the underlying hardware. The HTTP budget remains separate.

The final engine transferred and verified 525,021 bytes in each loopback test. With a 32 KiB/s receive cap the run took 18.58 seconds. With a 32 KiB/s send cap it took 19.54 seconds. Each test includes a stop, a reconnect and resume verification. The uncapped end-to-end comparison below uses a different fixture.

Before final socket hardening and a change to allocate classes only for present interfaces, a real Debian test set Wi-Fi to 192 KiB/s and iPhone USB to 96 KiB/s. It measured 6,623,397 and 2,990,386 peer bytes respectively, 31 overlapping one-second samples and 18 verified pieces in 48.81 seconds. These are sustained limits with short bursts. The first repeat was interrupted by a tether outage. The completed repeat is recorded below. The final engine passed both directional loopback tests.

## TCP peer selection

New TCP connections count productive peers once and idle peers twice. Existing connections remain in place. The standalone selection fixture checked 40,000 decisions including proxy bypass, idle links and probe rotation. uTP routing is unchanged.

Three isolated engine launches used the Debian netinst torrent with web seeds removed, a 1 MiB/s download limit and Wi-Fi en0 plus iPhone USB en5. Later launches reused saved DHT contacts. Each overlap required positive peer payload deltas on both local addresses and increases in both interface receive counters.

| Run | Wi-Fi bytes | USB bytes | Overlapping seconds | Verified pieces |
|---|---:|---:|---:|---:|
| 1 | 8,859,866 | 1,118,607 | 5 | 25 |
| 2 | 10,613,241 | 624,821 | 9 | 31 |
| 3 | 3,530,407 | 1,150,425 | 5 | 8 |

Counters exclude new and disconnected peers. Piece hashes cover samples, not a full ISO. These results establish concurrent use. They do not quantify speed gains.

All 12 engine reliability tests passed. They include invalid rate and queue inputs, settings persistence, manual pauses, forced starts, socket permissions and preserving a replacement file on shutdown. The engine checks the local client UID before accepting commands. The Swift security checks include signature tampering, parser fuzzing, tunnel fail-closed behavior, redaction and file access.

One ten-second benchmark with 1,000 paused torrents measured 0.60% CPU, 34,592 KiB RSS, 4.64 ms median and 5.48 ms p95 list latency. Restart restored all 1,000 items. This is a short sample.

## Client speed comparison

Three runs per client used a private synthetic 32 MiB torrent, a single local TCP seed and a local tracker. Fresh client profiles were restricted to loopback. Each file matched the reference. Median wall times include launching the process, discovery, transfer and checking the result. Drift runs used the standalone engine, while qBittorrent launched its desktop app.

| Client | Median launch to verified file | Median first to last block sent by seed |
|---|---:|---:|
| Drift 3.2.1 | 4.61 s | 32 ms |
| Drift 3.2.2 | 4.60 s | 32 ms |
| qBittorrent | 5.76 s | 23 ms |

The local run does not establish an internet throughput advantage. During separate read-only sampling of the running app, one µTP peer provided over 90% of payload in multiple samples. The torrent had no configured rate limit, 2–4 connected peers and only one working tracker out of 33. Later samples dropped to about 20 KB/s. No user torrent was added to another client.

## Discovery and network recovery

The running build reported 32 failures among 33 trackers. Inspection identified 28 libtorrent skipped announces, three authoritative DNS failures, one other failure and one working tracker. A skipped announce cannot establish that a tracker is down. The precise cause of each historical skip is unknown. The test Mac had IPv4 and link-local IPv6 on Wi-Fi.

- Aggregate per-endpoint tracker results and distinguish skips from failed attempts. Keep real errors when other routes fail.
- Use both address families on the unrestricted default listener. Keep explicit bindings, proxy settings and anonymous mode separate.
- Refresh discovery after libtorrent reports a network change. For public, unpaused downloads with few peers and low throughput, retry with backoff and a per-tick budget. Keep the minimum interval supplied by each tracker. Never add fallback trackers.
- At capacity, consider non-seed peers with no current payload in either direction, at least 90 seconds connected, no pending download blocks and replacement candidates. The supplementary scan runs at most once per minute and frees at most one slot per torrent and four per session per pass.

A local tracker initially returned zero peers, then offered a seed. The rebuilt engine recovered and verified a 32 MiB file in 24.61 seconds, or 17.59 seconds when the listener changed eight seconds into the run. A separate IPv6 tracker on an IPv4-only listener returned Skipped. All 14 engine checks also passed against the packaged binary in 39.61 seconds. The standalone policy fixture covered cooldowns, link-change debouncing and exclusions for productive peers, small swarms and pending blocks. Live peer replacement under sustained saturation remains unmeasured.

The app regression run passed 32 XCTest cases and reported 126 Swift Testing cases. Network speed tests were excluded to avoid competing with the public comparison.

### Tether outage

After the network recovery changes, the first 48.86-second capped Debian trial recorded 8,128,242 peer bytes on Wi-Fi and zero on en5. Wi-Fi continued while USB was unresponsive. The en5 receive counter remained flat, a separate HTTPS connection pinned to en5 timed out and the HTTP range test hit its 30-second watchdog. Having an active interface and a scoped route did not establish internet access.

After the user reconnected Personal Hotspot, the independent HTTP test fetched 15,160 bytes through each interface and verified the assembled file. A new isolated run of the rebuilt engine downloaded the same Debian torrent without web seeds. With Wi-Fi limited to 192 KiB/s and USB to 96 KiB/s, the counters showed 6,550,714 Wi-Fi bytes and 2,831,915 USB bytes across 48.91 seconds. Both routes delivered peer payload in 33 overlapping samples and 18 complete pieces matched their expected SHA-1 values. This verifies operation after reconnection in a new process. The packaged hot-plug test below covers the same running transfer.

## Public Wi-Fi benchmark after recovery changes

Two runs per client with fresh profiles on the same Mac, in qBittorrent, Drift, Drift, qBittorrent order. Both used the same Debian netinst info hash (e75a1a6b922815d64cfa9b8904208d3a85143495) with HTTP web seeds removed. Each ran for approximately 25 seconds from process launch. The benchmark stopped each process cleanly and counted only pieces on disk whose SHA-1 matched the torrent. Startup, discovery, caching on exit, disk writes and changing swarm conditions can affect these rates. The existing user download was left alone. No user torrent was loaded into the test clients.

| Client | Run 1 | Run 2 | Mean | First disk allocation over 256 KiB |
|---|---:|---:|---:|---:|
| Drift 3.2.2 engine | 5.988 MiB/s | 6.123 MiB/s | 6.06 MiB/s | 4.38 / 4.64 s |
| qBittorrent desktop | 5.533 MiB/s | 5.394 MiB/s | 5.46 MiB/s | 5.86 / 6.86 s |

Drift averaged 10.8% higher throughput in this small sample. Earlier exploratory runs using a disk allocation threshold were excluded because allocation patterns gave the clients different measurement windows. This test does not establish a general speed advantage or the improvement attributable to a particular change.

## Download workflows

Downloads offers HTTP URL review, duplicate skipping, retry of failed direct downloads, a shared queue and link replacement. Downloads → Queue sets a combined limit of 1, 2, 4 or 8 or disables the shared limit. Direct files wait in FIFO order for an engine reservation. Slow torrents count, manual stops remain stopped, forced starts respect the cap and seeding stays separate. The torrent-only limit can further restrict the torrent share. With multiple slots, the scheduler leaves up to half for existing torrent demand before admitting new files. Queued files restore paused. A partial file requires the same origin and path, a strong ETag and matching size before reuse. Temporary Alt Speed ends on timer expiry or app exit.

The local server exercised admission with a simulated active torrent, manual pause, duplicate detection, replacement before any data was written, final SHA-256, 100 pause/resume cycles, 20 transient server failures, invalid ranges, single-stream fallback and fixed stream modes. Separate tests cover timer expiry and refusal to reuse partial data without a validator.

The final debug suite passed 32 XCTest cases. Swift Testing reported 129 tests with three opt-in checks skipped in that run. All three passed separately. The final 77.04-second local stress run exercised three cycles, 300 pause/resume operations and 60 transient server failures. It also verified the 4 Mbps HTTP cap and budget exhaustion with isolated usage records. With one slot and a real embedded engine, the test confirmed a torrent queued during an HTTP file transfer and resumed after it completed.

## Packaged candidate and live USB recovery

The packaged engine ran one Debian peer-only download under PID 13543 for 207 seconds. The first USB connection had no payload. After reconnecting, both adapters contributed. The second physical disconnect and reconnect then measured all three phases without pausing, re-adding or restarting the torrent.

| Phase | Measured Wi-Fi peer bytes | Measured USB peer bytes | Positive one-second samples |
|---|---:|---:|---:|
| Before second unplug, including startup | 32,311,460 | 1,691,563 | 18 simultaneous |
| USB absent | 4,718,884 | 0 | 23 Wi-Fi |
| After reconnect | 2,338,513 | 662,705 | 5 simultaneous |

USB delivered payload about six seconds after the adapter returned. The test verified 148 complete pieces on disk against the original torrent hashes. The independent two-interface HTTP range test also passed before and after the first reconnect.

The repeated mixed queue and HTTP stress test passed in 24.78 seconds, including restoration of a queued record as paused and rejection of a changed ETag before any replacement data was written. The fixture now deducts its initial 1,014-byte probe from the 1 MB daily budget so packet boundaries do not affect its result.

## Installer and updater

- Mounted the final DMG, checked the bundle signature, ran the bundled engine version check and tunnel helper self-test, and verified the DMG and ZIP checksums.
- Verified the appcast signature against the public key from the 3.2.1 ZIP. A local Sparkle CLI feed upgraded an isolated copy of build 321 to 322. The installed app, engine, power helper and integrity manifest matched the packaged files.
- Changing one signature character produced Sparkle error 4005 and left build 321 intact. Verify the public feed and release asset digests after publication.

The prior physical lid test is documented in the 3.2.1 report. No new physical sleep/wake cycle or eight-hour soak is claimed for this patch. Tunnel-specific attribution and long-term performance across different swarms remain outside these short tests.
