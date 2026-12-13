# Drift 3.2.1 · Build 321

The public upgrade path is 3.2.0 (320) to 3.2.1 (321). Builds 330 and 331 were local experiments. The package is ad-hoc signed and unnotarized.

## Peer discovery and connection balancing

The initial test created a fresh profile on each attempt and changed the listening port after startup. It sometimes observed zero DHT contacts and an unreachable tracker. These observations do not establish a single cause. The old engine also succeeded in a later run with 17 independently verified pieces. The test now distinguishes ordinary restarts with saved torrent state from repeated fresh adds.

The engine stores DHT routing contacts on clean shutdown, omits node identities, and skips this cache in anonymous mode, with a proxy or with DHT off. If the table is empty eight seconds after startup or a listener change, the engine restarts DHT once to reconnect to configured routers and tries up to 16 cached contacts. Once contacts return within 45 seconds, it requests a fresh lookup for up to four stalled downloads, excluding known private torrents and paused transfers. The cache is optional. No contacts are available on a first launch.

[Plexo’s peer selection](https://github.com/anmolkapil/plexo/blob/a5f97209a0a5253d783894819800c22146a36c45/src/main/download/torrent/torrentTransfer.ts#L301) favors networks with fewer peers and can dial the same remote peer using different identities. Drift applies the selection principle to new direct TCP connections within the configured outgoing interfaces. It rotates ties, keeps probing empty routes and retains libtorrent’s single peer identity and shared piece picker. It does not duplicate connections to a single seeder. The build generates a modified copy of the pinned libtorrent session source without editing the submodule.

## December 13 validation

The Debian 13.8.0 amd64 netinst torrent had its URL list removed. Its original info hash was retained (e75a1a6b922815d64cfa9b8904208d3a85143495). The engine reported no web seeds. Each trial sampled peer byte counters by local address and checked interface receive counters on Wi-Fi en0 and iPhone USB en5. Overlap means both had positive peer payload deltas and interface traffic during the same approximately one-second sample. Totals exclude peers that disconnected between samples. The test stopped after sampling and checked SHA-1 against the torrent piece list. It did not download the entire ISO.

Three fresh adds using the rebuilt engine changed the listening port after launch and carried over only the DHT contacts between runs. Each had zero DHT nodes at the first five-second sample and recovered to 255, 322 and 121 nodes at the next sample, respectively. All three produced overlapping payload. One trial had only three overlapping intervals in a minute, so performance is swarm dependent.

The packaged engine also completed three consecutive launches with one saved torrent and normal port settings. Verified pieces are cumulative for the saved profile. Peer totals include all measured intervals in each trial.

| Trial | Wi-Fi bytes | USB bytes | Overlapping samples | Verified pieces |
| --- | ---: | ---: | ---: | ---: |
| Fresh add 1 | 4160409 | 726133 | 5 | 11 |
| Fresh add 2 | 1643688 | 10954109 | 3 | 32 |
| Fresh add 3 | 1690125 | 1925849 | 5 | 5 |
| Saved profile 1 | 2234135 | 1097428 | 5 | 5 |
| Saved profile 2 | 2343593 | 1196928 | 5 | 10 |
| Saved profile 3 | 2610900 | 819318 | 5 | 21 |

The offline suite passed 32 XCTest cases and reported 126 Swift Testing cases with three opt-in fixtures skipped. The final packaged engine passed nine reliability tests. The hidden app completed a local transfer with the expected checksum after a forced helper exit. Physical lid closure was tested on the earlier build with the same power code. The DMG and ZIP checksums and strict bundle signature passed. Sparkle verified the DMG with the 3.2.0 key and installed build 321 over 320. The updated binaries and manifest matched. A corrupted signature failed with 4005 and preserved 320.

## Earlier test evidence

### Superseded candidate 3.3.0 · Build 330

## December 13 release audit

Drift 3.3.0 build 330 is ad-hoc signed and unnotarized. This candidate was superseded before distribution. Earlier candidate results below are historical.

- The rebuilt app passed the physical test using an isolated copy with a QA bundle identifier and local 32 MiB fixture. With Prevent idle active and both power actions off it wrote 8 MiB over 33.01 seconds closed on AC and 8 MiB over 29.55 seconds closed on battery. Maximum sampling gap was 1.08 seconds. SHA-256 matched 7afc2b529a56b19cf66dafc2dad28a07943a002ae551fb0d6e2dc3add175898e. The helper exited cleanly and sleep protection was released after completion. This test used the direct downloader on localhost.
- The Statistics test timed out on an iPhone USB NAT64 route when it forced an IPv4 source address alongside the interface. Binding to the interface alone measured 8.16 Mbps down and 1.30 Mbps up through en5. These are single samples from the Statistics networking code.
- The HTTPS range test read 15,160 bytes over en5 and 15,160 over Wi-Fi en0. The assembled file matched the reference. Another server returned HTTP 200 to range GETs, illustrating why acceleration depends on server support.
- A local BitTorrent peer supplied 525,021 verified bytes without a web seed. The self-test also verified manual stop, local TCP binding, resume after restart and native piece submission. This does not establish simultaneous internet peer traffic on both adapters.
- Battery and Low Power inputs were simulated for the power-policy tests. Pause won over throttle, later transfers were caught, and explicit stops were excluded from automatic resume. Temporary limits preserved the saved Alt Speed selection. The loopback fixture verified a paused start, pause during download, immediate resume and file hashes. A progress-delegate implementation did not limit single-stream downloads and was replaced with paced buffered reads.
- HTTP pacing is shared across direct downloads and HTTP mirrors. The engine enforces its own peer budget. Already dispatched requests can finish before lower limits take effect. For unbound non-range downloads, select a throttle policy before starting the file. Turning it on for the first time mid-file requires restarting that transfer.
- The offline run passed 32 XCTest cases. Swift Testing reported 126 tests with three opt-in tests skipped, all three run separately. The final loopback stress test passed 100 pauses, 20 simulated 503 recoveries, invalid-range rejection, 1× to 8× downloads and single-stream fallback. At a 4 MiB/s cap the 8 MiB fixture took 2.08 seconds for ranged transfers and 2.20 seconds for a single stream.
- The packaged engine passed nine reliability tests. An isolated 15-second idle sample with 1,000 paused items measured 0.40% CPU and 32,848 KiB RSS. Across 100 list requests median latency was 4.89 ms and p95 was 6.22 ms. All 1,000 records survived restart. During the slow hidden download the app averaged 0.11% CPU with a maximum sampled RSS of 91,216 KiB over 19 samples, excluding helpers. These short runs do not establish long-term memory stability.
- The DMG and ZIP passed SHA-256 checks and the app passed strict deep signature verification. Sparkle verified the DMG against the 3.2.0 public key and installed build 330 over an isolated 320. A corrupted signature returned error 4005 and left 320 intact. Neither artifact contains the deferred browser feature.

## Earlier candidates

## Closed-lid implementation after the earlier idle-only candidate

The previous candidate implemented idle-sleep prevention only. The current implementation adds an unprivileged drift-power-helper under the same Settings option. It leases the kernel clamshell-sleep control from IOPMrootDomain. This private API and selector are confirmed in [Apple's RootDomainUserClient source](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/Kernel/RootDomainUserClient.cpp) and [IOPMLibDefs.h](https://github.com/apple-oss-distributions/xnu/blob/main/iokit/IOKit/pwr_mgt/IOPMLibDefs.h). The shared kernel flag requires explicit restoration and is not an ordinary process-owned power assertion.

The helper restores the flag on lease EOF, missed heartbeats, normal signals and owner-process death. The app attempts a separate restore if the helper is killed. A persisted recovery marker requests cleanup on the next launch after an unclean exit. A per-user file lock prevents simultaneous Drift helpers from owning the flag. This cannot provide process-owned isolation from unrelated apps changing the same private kernel flag.

The current offline suite passed 32 XCTest tests and 122 Swift Testing tests, including one skipped conditional fixture test. New power-policy tests cover the lid controller following activity, disable and shutdown. Standalone helper tests check successful API returns for restoration after EOF, SIGTERM, invalid input, a 15-second lease timeout, and owner SIGKILL, plus heartbeats and concurrent-owner rejection. These API checks do not replace physical lid verification. Packaged transfer and physical verification results are recorded below when complete.

### Bugs found during packaged verification

- Restoring a saved direct download could notify the power activity provider while DownloadCenter.shared was still initializing, causing a recursive singleton-initialization crash. Download initialization now suppresses activity notifications until its state is complete. A regression test verifies that restoring a sidecar does not call the activity provider.
- With Swift 6.4.2 and the optimized executable, a completed task-group result delivered its download Chunk with length zero. The app repeatedly fetched the same range and retained zero progress. Returning an explicit result containing only the range index, then looking up metadata in the locked sidecar, fixed the packaged reproduction. The optimized executable completed a 4 MiB deterministic random fixture with matching SHA-256 after this change, including helper SIGKILL and successful protection recovery.
- The first physical test recorded 33.4 seconds awake with lid closed on AC and 31.1 seconds on battery across unplugging. It did not pass the transfer gate because of the zero-progress bug. Physical verification must be repeated with the fix.

The GUI fixture uses an isolated copy with a unique QA bundle identifier because HOME overrides did not reliably isolate CFPreferences. The test copy is re-signed and its release integrity manifest is removed for that metadata change. The distributed app's signatures, integrity resources and Sparkle path are checked separately. Only local synthetic data is downloaded. Release SwiftPM unit-test compilation encountered a module compatibility error, so optimized behavior is checked through the executable fixture instead.

### First successful physical test

Physical closed-lid downloading passed on the Mac16,13 running macOS 27.2.1 with Swift 6.4.2. The corrected optimized candidate downloaded a 32 MiB deterministic random fixture and matched SHA-256 7afc2b529a56b19cf66dafc2dad28a07943a002ae551fb0d6e2dc3add175898e. With the lid closed and protection active, it recorded 57.98 seconds on AC with 14 MiB of additional written data and 32.27 seconds on battery with 8 MiB of additional written data. The largest one-second sampling gap was 1.08 seconds in either segment. The user physically closed the lid and disconnected charging power. The test used the isolated GUI fixture described above and localhost traffic. It establishes continuation on this Mac, and does not measure internet or swarm throughput.

The final packaged helper also passed EOF, timeout, signal, app SIGKILL, helper SIGKILL recovery and exclusive-ownership checks. All nine final packaged-engine reliability tests passed. No Drift idle-sleep assertion remained after cleanup.

The final source passed 32 XCTest tests and 122 Swift Testing tests with the conditional fixture skipped. The separate fixture passed 100 pause/resume operations and 20 simulated HTTP 503 recoveries. The final DMG and ZIP checksums, deep code signatures, Sparkle Ed25519 validation, isolated real Sparkle upgrade from build 320 and corrupted-signature rejection passed. The upgraded payload matched the app, engine, power helper and integrity manifest. The helper and its signature are included in the app's integrity resources. Earlier sections describe earlier candidates and retain the failed results for context.

## December 13 changes after the earlier rehearsal

This revision removes browser extension integration from 3.3. Settings, custom drift URL handoffs, native messaging target and packaged resources are removed. Deferred prototypes and their scripts live under Deferred/BrowserIntegration. Ordinary HTTP, HTTPS, magnet and torrent file entry points remain available. Browser results below describe the previous candidate only.

Sleep prevention now polls live torrent and direct-download activity independently of window visibility. Direct downloads acquire protection while probing or running and release it on pause, failure or completion. Torrent downloads and active seeding uploads retain their existing eligibility. Disabling the option and quitting release the assertion. Battery and Low Power Mode policies retain precedence.

The revised offline suite passed 32 XCTest tests and 120 Swift Testing tests with the conditional loopback test skipped. New tests cover live activity, disabled settings, direct probe/pause and the real IOKit assertion lifecycle. Separate loopback checks passed 100 pause/resume operations, 20 simulated HTTP 503 recoveries, output hashes and invalid range rejection. The constrained-volume test passed again. The earlier hour-long results below predate these changes and do not establish endurance of this revision.

The rebuilt package passed deep code-signature verification, DMG and ZIP checksums, and Sparkle Ed25519 validation using the public key from 3.2.0. The mounted DMG contained the matching executable and no browser helper or extension resources. The real Sparkle CLI upgrade from an isolated build 320 passed. A corrupted signature was rejected with error 4005 and preserved build 320. All nine packaged-engine reliability tests passed again. Packaged General and Downloads screens launched successfully in isolated profiles and were visually reviewed.

A fresh 301-second downloader run passed 23 cycles in one process, including 161 matching file hashes, 46 pause/resume operations, 23 simulated HTTP 503 recoveries and 23 rejected invalid ranges with zero bytes. This is a short regression run. The OS assertion listing contained no remaining Drift sleep-prevention assertion after the lifecycle tests.

Lid closure has not been physically tested for this revision. The lid was open during automated verification. PreventUserIdleSystemSleep prevents idle sleep, and cannot guarantee that macOS will keep a closed laptop awake. Settings and README disclose this limitation. No global power setting or privileged helper was introduced. Closed-display operation and safe recovery after actual sleep remain release checks.

## Earlier measured results

The packaged DMG mounted successfully. Deep code signature validation, both artifact checksums and the Sparkle Ed25519 signature against the public key embedded in the archived 3.2.0 ZIP passed. The packaged browser host rejected all six invalid handoffs.

Test environment was an Apple Silicon Mac running macOS 27.2.1 with only Wi-Fi active. Synthetic local HTTP tests used an isolated profile and an 8,388,922-byte fixture. No public speed test was run.

- XCTest passed all 32 tests. Swift Testing reported 117 tests with one conditional loopback test skipped in the offline suite. That test passed separately with its fixture server. The live speed sample was explicitly excluded.
- The loopback stress test completed 100 pause/resume cycles and recovered from 20 simulated HTTP 503 responses. All completed fixture files matched SHA-256. Drift rejected a mismatched range without recording any bytes. An explicit Network.framework request over lo0 returned the expected slice.
- A synthetic scheduler benchmark ran 100 repeated evaluations after warmup with 1,000 paused items using the same rule. The prior release source at 604bcb7 took 0.87 ms median and 1.03 ms p95. The optimized candidate took 0.21 ms median and 0.23 ms p95. This measures rule evaluation only. It excludes scrolling, launch and window rendering.
- The browser JavaScript contract test used a mock Chromium API. It covered explicit sends, duplicate suppression, unsupported URLs and unavailable hosts. The native helper uses a single allowed extension ID. Tests check its framing and rejection paths.
- The local scheduler development baseline took roughly 320–330 ms for parallel fixture downloads, including the previous worker completion delay. The candidate took about 10–13 ms for 2×, 4× and 8× in the final run. These short transfers have a 10 ms polling interval. They do not establish real-world throughput or a speedup across internet connections.

## December 12–13 release rehearsal

- The shortened downloader test completed 205 cycles in one process over 60 minutes of wall time. The Mac slept for about 15 minutes. Swift reported 2,712 seconds awake, including pacing between cycles. The same process resumed after wake. Five-second RSS samples peaked at 99.7 MiB, with a median of 98.6 MiB around minutes 5–10 and 78.9 MiB in the final five minutes. These samples include test overhead.
- A separate 901-second run overlapped the end of the first run and passed 68 cycles. Across both runs, 1,911 files matched SHA-256, 546 pause/resume operations succeeded, 273 simulated HTTP 503 failures recovered and 273 invalid ranges recorded zero bytes. These are aggregate counts across two downloader processes. The runs do not establish uninterrupted GUI stability or eight-hour endurance.
- The packaged browser helper originally rejected opted-in users because it opened its own bundle identifier as a separate preferences suite. It now checks the bundle ID and reads standard preferences. After repackaging, a temporary Chrome for Testing profile with explicit test opt-in sent a link through the extension worker and native helper. Drift displayed the complete URL including the query in its review sheet. The test stopped before accepting the download. Normal profile preference persistence still needs verification.
- The packaged engine passed nine reliability tests. At 1,000 paused torrents it averaged 0.98% CPU over ten minutes, with 28,464 KiB resident memory sampled after 100 list requests. Full list latency was 4.48 ms median and 6.12 ms p95. All 1,000 IDs survived restart. These figures exclude the GUI.
- On a disposable 120 MiB volume the downloader paused with zero bytes written when space was low. After space was restored it resumed and the file matched SHA-256.
- Sparkle CLI installed the candidate DMG over an isolated copy of build 320 from a ZIP matching the public GitHub checksum. The local feed pointed at a loopback server. The installed executables and integrity manifest matched build 330. A separate trial with a corrupted feed signature returned error 4005 and preserved build 320.

## Earlier checklist and remaining coverage

1. Test independent internet connections, a shared uplink, actual interface loss, metered networks and changes to Privacy Shield during transfers. Test real HTTPS web seeds against a controlled swarm. Explicit interface requests currently require direct URLs and do not follow redirects or accept chunked transfer encoding.
2. Browser integration is deferred to 3.4. Follow the installation, consent and compatibility checks in ROADMAP.md before restoring it.
3. Complete ten controlled sleep/wake cycles during transfers. Measure idle CPU, peak memory, launch and scrolling at 0, 100 and 1,000 items against 3.2.0. Review keyboard, VoiceOver and layout behavior in the packaged app.
4. Verify a clean install, in-app Sparkle UI, retained preferences and resume data, and rollback. The CLI rehearsal used a local feed.

## Reproduce targeted checks

Run from the repository root after building the app and tests. The loopback fixture and scheduler measurement use temporary state.

```sh
swift build --build-tests
DRIFT_USB_TEST=1 swift test --filter 'liveUSBTether|liveDualRouteRanges'
DRIFT_STRESS=1 python3 Scripts/QA/booster-loopback.py
DRIFT_SOAK_MINUTES=60 python3 Scripts/QA/booster-loopback.py
Scripts/QA/low-space.sh
Scripts/QA/scheduler-benchmark.sh
```
