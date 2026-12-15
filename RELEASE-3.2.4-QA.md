# Drift 3.2.4 verification

Build 324, December 15, 2026. Apple silicon Mac, macOS 27. Debug tests and isolated ad-hoc release bundles used synthetic data. Local release verification before publication.

## Fixes and checks

- The first Spotlight implementation passed Core Spotlight queries but failed the user’s system search. The replacement creates opt-in .driftlink documents in ~/Drift Spotlight. Each contains a random identifier. The selected file’s name appears in the shortcut filename. A matching local record, path, device, inode and size are required to reveal the original. The app never executes the download. Moving a shortcut outside the managed folder makes it invalid and leaves the moved copy outside cleanup.
- The system index returned the new shortcut by filename and identified its custom document type. Opening the registered shortcut in Finder selected the exact original in an isolated packaged app with the main window open and again after closing it. The user also confirmed the rebuilt result opened from Command-Space and selected the original. Disabling Spotlight in the packaged UI removed the shortcut and system search result while preserving both the original bytes and a separate control file. First indexing took roughly 35 seconds. Search visibility depends on macOS indexing and the user’s Spotlight settings.
- Tests covered invalid sizes, symlinks, traversal, foreign shortcuts, replacement at the original path, persistence, opt-out and cleanup retry. A standalone AppKit test clicked Add and Remove and verified the selection counts.
- The menu graph now reuses one hosting view. Changes in transfer status update existing rows while tracking. Removed items become disabled and disappear on close. With the main window hidden, menu actions paused and resumed an HTTP download whose SHA-256 matched. The Downloads callback and the command palette interaction also passed.
- A stale speed timestamp previously included initial connection or paused time in the next sample. The counter now resets on transfer start. Rolling estimates were checked against pauses, a tenfold speed spike, resumption and a long gap.

## Stability and performance

- Side-by-side isolated 10-minute idle samples of 3.2.3 and the final 3.2.4 release build ended at 69.0 and 71.2 MiB resident memory. CPU time over the 10 minutes after warmup was approximately 0.12 seconds for each app.
- After a restart of the isolated packaged app, opening the saved Spotlight shortcut selected the original file in Finder. With the main window hidden, the menu started two simultaneous HTTP downloads. Pausing one left the other running. Both final SHA-256 hashes matched.
- 32 XCTest cases passed. Swift Testing reported 146 tests including six conditional skips. The loopback transfer, menu interaction and palette tests passed separately. USB tethering, live dual-route and physical power transition checks were skipped.
- All 17 engine reliability tests passed. Five 1,000-torrent benchmark runs restored all entries after restart. The 95th percentile for list requests was 7.11, 6.46, 5.98, 16.19 and 5.71 ms. Idle engine CPU ranged from 0.57% to 0.90%. One run was slower under concurrent load.
- The menu benchmark ran 100 open and close cycles on 1,000 rows with a 0.48 ms 95th percentile in the final debug run. This measures controller work, excluding drawing the native menu onscreen.
- The final 623-second loopback run passed all 24 cycles, 2,400 pause/resume iterations and 480 transient HTTP failures. It also tested low-disk recovery, ranged transfers, single-stream fallback and hashes.

## Packaging

The generated appcast and notes previously listed 3.2.3 features. Both now describe 3.2.4. Checksums, code signatures and the EdDSA signature against the 3.2.3 key passed. Fresh DMG and ZIP installs matched all 123 signed files and links. A local Sparkle feed upgraded an isolated copy from build 323 to 324. A deliberately invalid signature left build 323 intact. The build is ad-hoc signed and unnotarized.

## Repeatable checks

```sh
swift test
DRIFT_UI_INTERACTION=1 swift test --skip-build --filter controls324
swiftc -parse-as-library -swift-version 6 Sources/Drift/State/SpotlightLibrary.swift Sources/Drift/UI/SpotlightControls.swift Scripts/QA/SpotlightClicks.swift -o .build/SpotlightClicks
.build/SpotlightClicks
DRIFT_STRESS=1 DRIFT_SOAK_MINUTES=10 bash Scripts/QA/low-space.sh
python3 engine/tests/reliability.py
python3 engine/tests/reliability.py --benchmark --runs 5 --seconds 30
```

This shortened pass does not cover an eight-hour workload, ten physical sleep/wake cycles, a live swarm throughput comparison or a public Sparkle feed.
