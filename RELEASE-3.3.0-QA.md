# Drift 3.3.0 release checks

Build 330, December 17, 2026. Mac16,13 running macOS 27.3, Apple Silicon. The branch starts at 2e02b91. Transfers used temporary state. The private swarm used a local tracker and one local peer without web seeds. The candidate is ad-hoc signed and unnotarized.

## Findings and fixes

- Original Smart Folders decode without new fields. The editor keeps rules, actions and cleanup on separate tabs. A folder can use comma-separated all/any keywords, tags, type, tracker host, status, size and recency together. Old literal-comma rules retain literal matching until advanced options are edited. The engine caches the largest non-padding file extension. The Add sheet reads supported local metadata off the main actor. Magnet presets use the display name before metadata arrives.
- On-add routing requires a unique destination. On-finish rules run for new torrents at metadata arrival. A manual move cancels a pending rule. Pre-existing temporary-folder routes take precedence. A conflicting file at the target is preserved. Rules do not continuously move existing downloads.
- Cleanup requires an explicit save confirmation. Every minute it checks stopped, fully completed matches after 7, 30 or 90 days. Selected and scheduled items are excluded and power pauses suppress cleanup. Removal keeps the files. The review list shows matches before those exclusions.
- The player uses a custom AVFoundation resource loader with external references disabled. It checks piece availability, reads up to 512 KiB per request, rejects traversal and symlinks, and waits through storage moves. A 12-piece priority window is restored on seek, stop, checkpoint or timeout. No listening port is needed.
- Seeding overrides persist across restarts. Custom ratio and time presets only pause. Returning to global settings restores the configured global action. Duplicate review compares v1 piece hashes for torrents of equal size and piece length. It cannot establish equivalence between different piece layouts or v2-only torrents.
- Tracker health is the fraction of working observations over up to 60 samples taken ten seconds apart with the tab open. It excludes intermediate states and clears when the view closes. Peer share reflects current download rates. Network overrides use macOS expensive and constrained path flags and preserve saved speed preferences.

## Results

- The debug suite ran 34 XCTest cases with zero failures. Swift Testing reported 164 tests, including seven conditional skips. Separate runs exercised folder tab clicks, menu controls, the command palette physical power transitions and HTTP loopback stress. USB tethering and the associated dual-route test were excluded by request.
- A generated four-second H.264 MP4 was submitted in pieces after AVFoundation entered buffering. The test verified duration, decoded frames at 0, 3 and 1 seconds, played in an offscreen native window, paused, sought and closed. The user verified Picture in Picture playback and return to the player in an isolated QA copy. The additional media test played HEVC MOV, M4V, M4A, WAV, MP3 and AAC and rejected a malformed MP4.
- Three 32 MiB transfers verified payload equality, a route hint during playback range changes, a single peer connection, override of a global pause limit, normal completion routing, manual relocation and a pre-existing destination file. A fourth packaged-engine test simulated elapsed seeding time through isolated resume counters. One-hour and 24-hour policies paused above their thresholds. Unlimited and below-limit controls kept seeding and all four payloads remained. The initial test incorrectly treated an empty unaligned range as containing a piece. Correcting the range calculation fixed the assertion.
- The 132-second loopback run completed five stress cycles including 500 pause/resume iterations, 100 retry cases, low-storage recovery, hidden-window menu controls, invalid range handling and hash checks. The final 372-second run passed 14 rounds with 1,400 pause/resume iterations and 280 retry cases. The engine reliability suite passed 17 tests, including a ten-cycle tracker recovery run. Standalone discovery and peer routing checks passed.
- Three 1,000-entry engine benchmarks measured p95 list latency of 5.45–5.79 ms, CPU of 0.62–0.87% and RSS of 32.5–34.0 MiB. All three restarts retained the entries. The optimized scheduler benchmark at 1,000 scheduled rows measured p95 of 0.237 ms versus 0.246 ms on 2e02b91. These short trials do not establish a speedup.
- The focused debug run took 43 ms for 10,000 compound folder matches and 19 ms for 100 updates to a 1,000-entry library. The full concurrent suite took 66 ms and 21 ms respectively.
- Reviewed rendered rules, actions, cleanup, duplicates, files, peers and tracker views. The peer table headers clipped at 900 points. Narrower columns and a shorter heading corrected the layout.

- Five packaged-engine runs restored 1,000 entries after every restart. List p95 ranged from 5.72 to 6.70 ms. To control for background load, five additional trials alternated requests between 3.2.5 and 3.3.0 on the same Mac with identical 1,000-torrent libraries. The median of the five p95s was 5.091 ms on 3.2.5 and 5.080 ms on 3.3.0.

- A separate ten-minute comparison with 1,000 stopped torrents retained every entry. Average idle CPU was 0.778% for 3.3.0 and 0.767% for 3.2.5. Engine RSS ended at 24,400 KiB and 26,400 KiB respectively. The isolated QA app was sampled separately during playback and after closing the player. Its RSS declined from about 181 MiB to 112 MiB by minute nine. The app sample includes UI and playback activity.

## Live and distribution checks

- Switching Wi-Fi Low Data Mode on and off changed the effective test download limit from 8,000,000 to 1,048,576 bytes per second and back. This used the actual path monitor and isolated speed preferences. The expensive-only condition was simulated. The physical battery test observed pause, throttle, resume and restoration on AC.
- The Debian public torrent fixture had no web seeds. Wi-Fi recorded 14,211,487 peer payload bytes in about 13 seconds, with 13 active contributors in the final sample. This was a partial download. It does not predict sustained internet throughput.
- Independently mounted DMG and extracted ZIP installations matched all 123 bundle files and links. Strict code-signature checks and the embedded helper self-test passed. The appcast references the exact DMG length, build 330, macOS 26 minimum and the GitHub v3.3.0 path. The default feed is supplied through the Sparkle delegate.
- The 3.2.5 public key verified the DMG signature. The Sparkle CLI detected the update from build 325 on an isolated loopback feed. A deliberately invalid signature returned error 4005 and left build 325 installed. The valid update installed build 330, matching all 123 files and links. A direct upgrade from build 324 also succeeded. Verify the public feed again after publishing.
- DMG SHA-256 is `900f53e7c01eb13690e6493c6f567f33b1efc8f571b7cefbde2a731b714ccc4c`. ZIP SHA-256 is `a51735dfed6e3623933dddaebb2427c7957d976729fe577d1c70251186bf54f9`.

## Release decision

The agreed checks passed for build 330. USB tethering was excluded. Recheck the approved artifact hashes, signature, upstream commit and release tag before publishing. If a check fails, hold the release. Keep the previous signed package available for recovery. The local Sparkle test used a loopback feed with the original DMG bytes. Public GitHub delivery can only be checked after publication.

## Reproduce

Run from the repository root with the engine dependencies and FFmpeg installed.

```sh
bash engine/build.sh
mkdir -p .build/qa330
ffmpeg -loglevel error -f lavfi -i testsrc2=size=480x270:rate=24 -t 4 -c:v libx264 -g 24 -y .build/qa330/movie.mp4
export DRIFT_TEST_FORMATS="$PWD/.build/qa330/formats"
mkdir -p "$DRIFT_TEST_FORMATS"
ffmpeg -loglevel error -f lavfi -i testsrc2=size=320x240:rate=24 -t 4 -c:v hevc_videotoolbox -tag:v hvc1 -y "$DRIFT_TEST_FORMATS/clip.mov"
ffmpeg -loglevel error -i .build/qa330/movie.mp4 -c copy -y "$DRIFT_TEST_FORMATS/clip.m4v"
for ext in mp3 wav aac m4a
do
  ffmpeg -loglevel error -f lavfi -i anullsrc=r=44100:cl=stereo -t 4 -y "$DRIFT_TEST_FORMATS/clip.$ext"
done
printf 'Not media data' > "$DRIFT_TEST_FORMATS/broken.mp4"
export DRIFT_TEST_MOVIE="$PWD/.build/qa330/movie.mp4"
export DRIFT_UI_OUTPUT="$PWD/.build/qa330"
swift test
for check in folderControls330 controls324 recoveryPaletteInteraction
do
  DRIFT_UI_INTERACTION=1 swift test --skip-build --filter "$check"
done
python3 -B engine/tests/transfer.py
DRIFT_QA_ROUTE_CYCLES=10 python3 -B engine/tests/reliability.py
python3 -B engine/tests/reliability.py --benchmark --runs 3 --seconds 8
bash Scripts/QA/scheduler-benchmark.sh 2e02b91
DRIFT_STRESS=1 DRIFT_SOAK_MINUTES=6 bash Scripts/QA/low-space.sh
```
