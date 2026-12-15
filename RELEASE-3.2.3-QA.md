# Drift 3.2.3 · build 323 · release checks

Tested December 14, 2026 on arm64 macOS 27.2.1. Repackaged December 15 using the tested binaries. The unsigned executable matched the tested build. Both clean installs and both Sparkle checks passed again.

The full run passed 32 XCTest cases. Swift Testing reported 138 tests with five opt-in checks skipped. UI interaction, power transitions and loopback stress passed separately. The two USB checks were excluded by request. Two additional runs of 31 focused tests passed after the timer fix.

## Recovery

- All 17 engine reliability tests passed using temporary state and local network fixtures. Tests cover missing paths, symlink rejection, relinking without moving files, restart, duplicate re-add, invalid and reused undo tokens, destructive removal and modified content.
- The SHA-256 test used the known digest of abc, a missing file and a 16 MiB fixture. Hashing took about 7–11 ms on local storage. The first implementation reused stale metadata on replacement. The current implementation compares the open file with the final path, including device, inode, size and modification time.
- The disposable low-space volume test verified pause, recovery and the final hash. The mixed loopback stress run passed in 24.66 seconds with 100 pause/resume cycles and 20 transient failures.

A separate local test repeated single-torrent remove and restore 100 times, verified the paused state on each cycle, restarted the engine with the relinked directory unavailable and confirmed both file copies remained intact. The engine refused an expired undo token after 31 seconds. This simulated a missing folder by renaming it while the engine was stopped.

## Organization and controls

- The 10,000-row name and tag filter returned 5,000 expected matches in about 11–16 ms. History tests use an isolated defaults domain. The command palette, folder editor, history and verification sheets were rendered using AppKit hosting windows and inspected.
- An initial parallel Swift test run crashed in the test helper during Objective-C object release. The test windows now have explicit ownership and the event injection test runs separately. The exact cause of the crash was not established. The palette test clicked Clear torrent filters and verified the model changed in three consecutive isolated processes.
- One full run failed the temporary speed expiry check while the UI was busy. The timer previously waited for the main actor before starting its interval. It now measures from the original request against a continuous clock and checks cancellation before clearing the override.
- To reproduce, run `swift test`, then `DRIFT_UI_INTERACTION=1 swift test --skip-build --filter recoveryPaletteInteraction` and `DRIFT_STRESS=1 bash Scripts/QA/low-space.sh`. Build the engine first and run `python3 engine/tests/reliability.py`.

## Engine timing

A single initial trial showed higher tail latency for 3.2.3. Five paired runs alternated the order of the packaged 3.2.2 engine and the local 3.2.3 engine. Each run used stopped magnets, ten warm-up requests and 100 timed full-list requests per size. Values below are medians of run p95s in milliseconds, including local IPC and response decoding.

| Torrents | 3.2.2 | 3.2.3 |
| ---: | ---: | ---: |
| 0 | 0.121 | 0.102 |
| 100 | 0.831 | 0.838 |
| 500 | 3.811 | 2.808 |
| 1,000 | 5.493 | 5.147 |

Both engines recovered all 1,000 entries after restart. The short 1,000-row sample measured 34,592 KiB resident memory for the new engine and 35,120 KiB for the previous build. These figures measure list requests, not UI frame times or transfer throughput.

## Package verification · December 14

- A disposable 800 MiB disk image was force-ejected while copying a 512 MiB fixture. The copy had reached 6 MiB. The source retained its original SHA-256, and the engine kept the original save location across restart.
- The Mac switched from AC to battery and back. The opt-in power test observed pause, throttle, resume and speed restoration with a simulated transfer. A background QA copy of the app started a real 6 MiB loopback transfer on battery. It stayed paused at zero bytes until AC returned, then finished automatically with the expected SHA-256. The first 16 MiB fixture completed before unplugging. Low Power Mode was exercised through policy injection, including during a live HTTP transfer.
- A 311.64-second local run passed 12 cycles, 1,200 pause and resume operations, 240 retryable HTTP failures, invalid range rejection, constrained-volume pause and recovery, mixed queue checks and final payload hashes. The test exercised 1, 2, 4 and 8 streams and a server without range support.
- The first power-source review found incorrect ownership of a borrowed macOS reference in both the live power manager and the diagnostic sampler. Both now use unretained bridging.
- macOS rejected notifications from a temporary-directory app. A separate signed QA copy installed under Applications received permission and delivered the banner. The original Finder action failed. The revised app registers the delegate earlier and waits for the main actor to dispatch the action before completing the notification response. Both the banner and the explicit button use the same handler.
- The Finder retest passed. Drift recorded receipt of the notification response and the direct download handoff. The user confirmed that Finder selected the expected file. The isolated copy had a fresh bundle identifier and ad-hoc signature, leaving the user's normal Drift state alone.
- All 17 engine tests also passed against the packaged engine in 45.12 seconds. The helper restored normal sleep after timeout, invalid input, signals and loss of its parent. Killing the helper during a 4 MiB transfer recovered the helper and the download finished with the expected SHA-256.
- The DMG and ZIP each extracted to a clean directory, passed deep strict signature checks and matched all 123 files and symbolic links. The tunnel helper self-test passed in both copies.
- The isolated Sparkle CLI installed build 323 over build 322 from the local appcast using the exact signed DMG. The 3.2.2 ZIP matched its previously published SHA-256. The installed application, embedded engine, power helper and integrity manifest matched the new bundle. A second feed with one signature character modified failed with error 4005 and left build 322 in place.
- The app is ad-hoc signed, hardened and unnotarized. Testing used a loopback feed. The tests used isolated copies before publication.

## Physical lid test

A QA copy of the rebuilt app downloaded a 32 MiB loopback fixture with the lid closed. It advanced 8 MiB in 33.06 seconds on AC and 6 MiB in 27.25 seconds on battery. The completed file matched the generated SHA-256. The maximum sample interval was 1.08 seconds. The power helper released its assertion after completion.

The first test assertion incorrectly counted the battery interval as a gap between AC samples when the charger reconnected just before the lid opened. The corrected test passed on replay of the same recorded session. Injected sample gaps, zero progress and lost protection were rejected. No application code changed after the final package was built.

## Final artifacts

| File | SHA-256 |
| --- | --- |
| Drift-3.2.3-arm64.dmg | `b1d432fce550a462082be2a140e8eef8097f8b8182264b9854ec683a57e0e6d8` |
| Drift-3.2.3-arm64.zip | `021bd9a01a654301ded78edf2146a3707cf2f4508c0ebd4ed36bf25c73b13c13` |
| appcast.xml | `deeb2239e58d88a23dcae0dc24744e87b014ae60fd422cca711bed42c4aef15c` |
| release-notes-3.2.3.md | `3b94dc3cebcb9751676934c3745a88f1e36181e48e897ae4222e35a2e872389c` |

## Ten-minute idle comparison and scope

Both packaged engines retained all 1,000 stopped torrents. The first attempt omitted client heartbeats and both watchdogs terminated as designed after 181 seconds. The rerun requested the list once per minute. Average engine CPU was 0.843% for 3.2.2 and 0.857% for 3.2.3. At minute ten, resident memory was 23,664 versus 26,176 KiB, a 2,512 KiB increase. Peak sampled memory was 32,336 versus 32,288 KiB. The new engine's memory settled near 26 MiB rather than growing throughout the run.

The release check was shortened to five minutes of transfer stress plus the ten-minute idle comparison. An eight-hour soak, ten physical sleep/wake cycles and physical external-drive ejection were not performed. The disk image test emulated drive loss. USB tethering was explicitly excluded. Production Sparkle delivery remains untested until publication.
