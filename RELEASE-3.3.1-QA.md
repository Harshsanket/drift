# Drift 3.3.1 release checks

Build 331, December 18, 2026. Local branch `codex/drift-331`. Release candidate for Apple Silicon on macOS 26 and later.

## Data protection

Use the sidebar library menu or command palette to open Backup & Recovery. A local snapshot or a removal that keeps downloaded files creates a recovery entry. Drift keeps the 25 newest entries. The key lives in the same private application support folder. Anyone with access to that folder can read local history. For migration, use an encrypted export and keep the password separately.

Portable backups include torrent metadata or magnets, file priorities, tags, schedules, Smart Folders and selected preferences. They can contain private tracker URLs. They exclude downloaded files, direct HTTP transfers, VPN credentials, executable hooks and verified piece claims. Copy payloads separately and select their new parent directory during restore. Existing torrents are skipped. Enable schedules explicitly to permit automatic starts. Imported rules require manual activation for cleanup, tagging and routing.

Sharing uses a user-selected folder and a password retained for the session. Choose the same private iCloud Drive folder on both Macs. Incoming settings pause sharing for review. Tests exercised two clients using the same local folder, including conflicting writes. Actual cloud delivery and offline conflict resolution across Macs remain unverified.

## Verification and audit

- Tested encrypted round trips, incorrect passwords, tampering, duplicate detection, tracker and web seed preservation, paused restore, damaged checkpoints, interrupted persistence and batch undo.
- All 20 engine reliability cases and four private transfer cases passed. A separate mounted disk image test verified that only the previously running torrent resumed after reconnection. The drive check uses the mount path. It cannot distinguish another disk mounted under the same name.
- The initial stress run lost a resume request during cancellation. The corrected loopback run passed eight cycles with 800 pauses, 160 transient-error retries, range validation, low-space handling and payload hashes in 198 seconds.
- The 10-minute comparison with 10,000 stopped magnets measured 4.74% CPU and 123,744 KiB final RSS for the development engine versus 4.57% and 125,280 KiB for 3.3.0. After skipping unnecessary checks for local paths, a 75-second run with 5,000 magnets measured 2.62% and 82,128 KiB versus 2.61% and 83,392 KiB. These are engine measurements under concurrent workload. They do not establish long-term leak freedom.
- Rendered the recovery, folder, tracker, peer, file and transfer views, including narrow layouts. Separate AppKit click tests passed for the menu bar, command palette and four Smart Folder tabs. Corrected clipped outlook text and preserved command ordering.
- Moved playback persistence into a bounded state store after the UI boundary check flagged a direct preference write. Fixed delayed temporary speed expiry under main-thread load. Tracker, speed and peer history are sampled while their detail views are open. Completion outlook uses swarm observations and is a qualitative estimate.
- Signing preflight rejected a missing Developer ID. This Mac has no Developer ID Application identity. The candidate uses ad-hoc signing without notarization. Live VPN, USB tethering, physical lid closure and cross-Mac cloud delivery were not tested in this pass. Remote management and browser integration remain deferred.

## Release candidate

- Debug and optimized arm64 test suites passed. Each reported 35 XCTest cases with zero failures and 170 Swift Testing cases including seven conditional skips. Separate runs covered the three UI interactions, booster loopback stress and live power transitions. The two tether-dependent checks stayed excluded.
- A physical charger disconnect and reconnect on this Mac produced the expected pause, throttle, resume and restore callbacks. The power test uses a simulated transfer.
- The published 3.3.0 ZIP and the local upgrade baseline both had SHA-256 digest `a51735dfed6e3623933dddaebb2427c7957d976729fe577d1c70251186bf54f9`. The release packaging step runs after optimized testing to avoid copying test-enabled binaries.

- The production executable matched the pre-test production build byte for byte. The mounted DMG and extracted ZIP each matched all 123 signed bundle files and links, passed strict code-signature checks and ran the engine and tunnel helper checks.
- The isolated hidden app completed its loopback download with the correct SHA-256 hash after the power helper was terminated and restarted. The lid remained open.
- Sparkle verified the DMG with the public key from the published 3.3.0 ZIP. Using a local feed, Sparkle detected build 331, rejected a deliberately altered signature with error 4005 and preserved build 330, then installed the valid update on a fresh copy. The installed app, engine, power helper and integrity manifest matched the candidate. The public GitHub feed will only serve this version after publication.

## Repeatable checks

Run `swift test`, then run each of `controls324`, `recoveryPaletteInteraction` and `folderControls330` separately with `DRIFT_UI_INTERACTION=1 swift test --skip-build --filter NAME`. Media integration tests require local fixtures supplied with `DRIFT_TEST_MOVIE` and `DRIFT_TEST_FORMATS`. With the engine built, run `python3 -B engine/tests/reliability.py`, `python3 -B engine/tests/transfer.py` and `python3 -B engine/tests/volume_recovery.py`. The macOS stress command is `DRIFT_STRESS=1 DRIFT_SOAK_MINUTES=3 bash Scripts/QA/low-space.sh`.
