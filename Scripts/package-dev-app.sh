#!/bin/bash
# Assembles a minimal Drift.app around the SwiftPM-built binary.
# Dev-only wrapper: gives the app a bundle identifier so macOS system
# services (linkd/Intents, window tabbing) stop logging errors.
# Full packaging/signing/notarization is Phase 14.
set -euo pipefail

cd "$(dirname "$0")/.."

SWIFT_PRODUCTS="$(swift build --show-bin-path --arch arm64)"
BIN="$SWIFT_PRODUCTS/Drift"
APP=".build/Drift.app"

if [[ ! -f "$BIN" ]]; then
    echo "error: $BIN not found — run: swift build --arch arm64" >&2
    exit 1
fi

# Select by certificate fingerprint so a partial name cannot match another key.
identity="${DRIFT_DEVELOPMENT_ID:--}"
if [[ "$identity" == "-" ]]; then
    echo "warning: ad-hoc signing lacks a Team ID. Verify App Intents on an Apple-signed build." >&2
elif ! security find-identity -v -p codesigning | awk -v id="$identity" '
    $2 == id && $3 == "\"Apple" && $4 == "Development:" { found=1 }
    END { exit !found }'; then
    echo "Use the Apple Development fingerprint from security find-identity -v -p codesigning" >&2
    exit 1
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Drift"
cp "$SWIFT_PRODUCTS/drift-power-helper" "$APP/Contents/MacOS/drift-power-helper"
codesign --force --options runtime -s "$identity" "$APP/Contents/MacOS/drift-power-helper"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/MenuBarIcon.png "$APP/Contents/Resources/MenuBarIcon.png"
cp Resources/MenuBarIcon@2x.png "$APP/Contents/Resources/MenuBarIcon@2x.png"
cp LICENSE "$APP/Contents/Resources/Licenses/LICENSE"
cp engine/licenses/* "$APP/Contents/Resources/Licenses/" 2>/dev/null || true
if [[ -f "ThirdParty/partout/LICENSE" ]]; then
    cp "ThirdParty/partout/LICENSE" "$APP/Contents/Resources/Licenses/partout-LICENSE"
fi

# Tunnel helper: bundled alongside the app so HelperLauncher finds it
# (Bundle.main executable dir lookup) without a .build path dependency.
HELPER="$SWIFT_PRODUCTS/drift-tunnel-helper"
if [[ -f "$HELPER" ]]; then
    cp "$HELPER" "$APP/Contents/MacOS/drift-tunnel-helper"
else
    echo "warning: tunnel helper missing — build the drift-tunnel-helper target first"
fi

# Embedded torque engine: libtorrent helper launched by the app.
ENGINE="engine/build/drift-engine"
if [[ -f "$ENGINE" ]]; then
    cp "$ENGINE" "$APP/Contents/MacOS/drift-engine"
    codesign --force -s "$identity" "$APP/Contents/MacOS/drift-engine"
else
    echo "warning: embedded engine missing — run engine/build.sh first"
fi

# PartoutNative dynamic framework: both binaries link it; embed under
# Frameworks and point rpath there before sealing.
FRAMEWORK="$SWIFT_PRODUCTS/PartoutNative.framework"
if [[ -d "$FRAMEWORK" ]]; then
    cp -R "$FRAMEWORK" "$APP/Contents/Frameworks/"
    for EXE in "$APP/Contents/MacOS/Drift" "$APP/Contents/MacOS/drift-tunnel-helper"; do
        [[ -f "$EXE" ]] || continue
        install_name_tool -add_rpath "@executable_path/../Frameworks" "$EXE" 2>/dev/null || true
    done
fi

# Sparkle (update chain): the app binary links it whenever the security
# build is live; without the framework the app dies in dyld.
SPARKLE="$SWIFT_PRODUCTS/Sparkle.framework"
if [[ -d "$SPARKLE" ]]; then
    cp -R "$SPARKLE" "$APP/Contents/Frameworks/"
    codesign --force -s "$identity" "$APP/Contents/Frameworks/Sparkle.framework"
fi

mkdir -p "$APP/Contents/Resources"
cp Support/Info.plist "$APP/Contents/Info.plist"
if [[ -n "${DRIFT_TELEMETRY_URL:-}" ]]; then
    plutil -replace DriftTelemetryURL -string "$DRIFT_TELEMETRY_URL" "$APP/Contents/Info.plist"
fi
relay="$(plutil -extract DriftTelemetryURL raw "$APP/Contents/Info.plist")"
if [[ ! "$relay" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/telemetry$ ]]; then
    echo "error: invalid Drift telemetry endpoint" >&2
    exit 1
fi
if [[ -n "${DRIFT_SENTRY_DSN:-}" ]]; then
    plutil -insert DriftSentryDSN -string "$DRIFT_SENTRY_DSN" "$APP/Contents/Info.plist"
fi

echo "Packaged $APP"

# Ad-hoc seal: an unsealed bundle (binary signature present, Info.plist
# modified after) fails codesign validation, which makes macOS reject all
# keychain operations from the app (-67030). Phase 14 replaces this with
# Developer ID signing + notarization. The embedded PartoutNative
# framework is unsigned from SwiftPM's copy, so it must be sealed before
# (or alongside) the app or the bundle seal refuses.
if [[ -d "$APP/Contents/Frameworks/PartoutNative.framework" ]]; then
    codesign --force -s "$identity" "$APP/Contents/Frameworks/PartoutNative.framework"
fi
if [[ -f "$APP/Contents/MacOS/drift-tunnel-helper" ]]; then
    codesign --force -s "$identity" "$APP/Contents/MacOS/drift-tunnel-helper"
fi
./Scripts/package-integrations.sh "$APP" -s "$identity"
codesign --force -s "$identity" --entitlements Scripts/entitlements-dev.plist "$APP"
codesign --verify --deep --strict "$APP"
