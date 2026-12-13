#!/bin/bash
# Exercise the disk reserve without filling the developer's drive.
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch=$(mktemp -d)
mount="$scratch/test"
mkdir "$mount"
attached=0
cleanup() {
    if [[ "$attached" = 1 ]]; then
        hdiutil detach "$mount" -quiet || return 1
    fi
    rm -f "$scratch/qa.dmg"
    rmdir "$mount" "$scratch" 2>/dev/null || true
}
trap cleanup EXIT
hdiutil create -size 120m -fs HFS+ -volname DriftQADisk "$scratch/qa.dmg"
hdiutil attach "$scratch/qa.dmg" -nobrowse -mountpoint "$mount"
attached=1
DRIFT_QA_VOLUME="$mount" python3 Scripts/QA/booster-loopback.py
