# Drift 3.2.5 development checks

December 16, 2026 · build 325 · Apple Silicon · macOS 27.2.1

The starting revision was `76f55e4`. Tests used temporary state, loopback servers and a disposable low-space volume. The optimized app was assembled under `.build/325/final` for local testing with ad-hoc signing. The distribution package in `dist/3.2.5` is ad-hoc signed and unnotarized.

## Measurements

- The 1,000-row debug library benchmark initially spent 561 ms on 100 single-row updates. Reusing localized order took 13.4–14.2 ms across five targeted runs and 23 ms alongside the final suite. The test covers renaming, speed changes and removal.
- Two sets of five launches with an empty profile took 24–53 ms to reach engine readiness including the first list. This excludes rendering the window and shutting down the engine. A separate restart check requires saved categories and tags immediately upon readiness.
- The repaired scheduler benchmark validates exact transfer IDs and start counts with independent preferences per case. Candidate p95 was 0.027 ms for 10 scheduled rows out of 1,000 and 0.230 ms for all 1,000. A trial index-based rewrite was slower and was discarded.
- Five 1,000-torrent engine runs had list p95 of 5.83, 5.92, 5.85, 6.51 and 5.97 ms. All restored 1,000 entries. Idle engine CPU ranged from 0.75% to 0.83%. An earlier run under concurrent compilation reached 14.43 ms.
- Five local 32 MiB transfers per build had median completion of 4.585 seconds for 3.2.5 and 4.589 seconds for 3.2.4. All payloads matched. Local measurements do not establish public swarm performance.
- Two 90-second idle runs of the final optimized QA app finished at 67.8 and 78.5 MiB RSS. Both added 0.02 seconds of CPU time after the first sample. A separate 80-second 3.2.4 run ended at 78.2 MiB. A separate earlier run briefly reached 174 MiB and 22% CPU before settling. The cause was not isolated.

## Test runs

- The last run passed 32 XCTest cases. Swift Testing reported 156 tests with six conditional skips. Separate runs passed the menu controls, command palette and loopback checks. The separate AC → battery → AC test passed in 41 seconds with pause, throttle, resume and normal speed restoration in order. USB and dual-route tests were excluded by request.
- All 17 engine reliability cases passed, including ten route cycles. C++ discovery and route policy assertions passed. The live private-peer test passed against both the local engine and the engine bundled in the optimized QA app.
- A 615-second loopback stress run completed 24 rounds of 100 pause/resume operations and 20 retry cases. The range server exercised 1×, 2×, 4×, 8×, single-stream fallback and invalid responses. Successful files were checked using SHA-256. RSS samples for the test runner from minutes three through ten stayed between 124 and 142 MiB. The repeated connection-drop fixture was added after the long run began and passed separately.
- The initial benchmark and test fixture failures were resolved. The old 3.2.4 binary failed the new route-hint test at the unsupported command, as expected.

## Behavior checked

- Pressure tests cover dial budgets, recovery hysteresis and protection of recent contributors. Routine connection attempts slow under pressure. Configured hard limits remain in force.
- Ten groups of five route signals each triggered one new public tracker announce per group. The private torrent retained its normal announce interval. The first private fixture used a path rejected by libtorrent. Both fixtures now use the loopback announce endpoint.
- A real loopback BitTorrent peer sent 32 MiB of distinct random pieces without web seeds. The test issued a route hint halfway through, required one connection and compared the final file byte for byte.
- The UI tests rendered the General tab at 360 and 740 points in light and dark appearances. Storage warnings use a warning icon and high-contrast text. Full-volume forecasts include concurrent direct downloads and torrents. Only the immediate write check may pause torrents.
- Recovery tests post ten local wake notifications and exercise loss, reconnection and repeated path events. Direct-download checks also drop a range connection repeatedly, verify the completed hash and reject invalid ranges.

## Reproduction

Run from the project root after installing the usual build dependencies.

```sh
bash engine/build.sh
swift test
bash Scripts/QA/scheduler-benchmark.sh
c++ -std=c++17 engine/tests/discovery.cpp -o .build/discovery && .build/discovery
c++ -std=c++17 engine/tests/peer_routes.cpp -o .build/peer_routes && .build/peer_routes
DRIFT_QA_ROUTE_CYCLES=10 python3 engine/tests/reliability.py
python3 -B engine/tests/transfer.py
python3 engine/tests/reliability.py --benchmark --runs 5 --seconds 12
DRIFT_UI_INTERACTION=1 swift test --skip-build --filter controls324
DRIFT_UI_INTERACTION=1 swift test --skip-build --filter recoveryPaletteInteraction
DRIFT_STRESS=1 DRIFT_SOAK_MINUTES=10 bash Scripts/QA/low-space.sh
```

## Physical recovery and final retest

The isolated candidate stayed running through a Wi-Fi disconnect, reconnect and 24 seconds of actual system sleep. Its loopback tracker was reachable after wake. This exercised route recovery without relying on external peers. macOS reported multiple satisfied paths for the same transition, producing eight recovery requests. Drift now cancels pending retries before sleep and coalesces repeated online signals for 30 seconds while allowing fresh offline-to-online transitions and wake events.

Replaying the recorded event sequence through the optimized recovery code reduced eight retry requests to two. The regression test also checks that a later disconnect and a route change outside the cooldown still trigger recovery. The physical test preceded this fix. The final package passed automated retesting including the menu, command palette, local HTTP downloads and Sparkle upgrade.

## Distribution checks

- Both the ZIP and mounted DMG passed strict code-signature checks. Each clean installation matched all 123 files and links in the release bundle. The packaged tunnel helper passed its self-test.
- The local 3.2.4 ZIP matched the SHA-256 digest published on GitHub. Its Sparkle key verified the new DMG signature. Against a local copy of the candidate feed, Sparkle detected build 325, rejected a deliberately corrupted signature with error 4005 while keeping build 324, then successfully installed the correctly signed release from a fresh 324 copy. The app, engine, power helper and integrity manifest matched the candidate.
- The packaged engine completed the 32 MiB private peer transfer across a route signal. Neither final idle run reproduced the earlier CPU spike.
- Live VPN testing was waived because no VPN was available. USB tethering was excluded. Verify the public appcast and asset hashes after publication.

| Archive | SHA-256 |
|---|---|
| DMG | `4780fd58235f754274aeae8a199076d87820d02878e1911d626c8391d9d473c6` |
| ZIP | `e3ddc5782420b248edd92948b31efac46baa6c9d7c017f7def238cab4fd59445` |
