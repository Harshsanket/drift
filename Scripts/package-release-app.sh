#!/bin/bash
# Scripts/package-release-app.sh — builds the Drift release artifact.
#
# Signs with a Developer ID identity when one exists (hardened runtime +
# timestamp); otherwise falls back to an ad-hoc seal so a runnable artifact
# always exists. Notarization runs only when both --notary-profile is given
# and a Developer ID identity is available (Apple credentials required).
#
# usage: package-release-app.sh [--notary-profile <name>]
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION="$(plutil -extract CFBundleShortVersionString raw Support/Info.plist)"
BUILD="$(plutil -extract CFBundleVersion raw Support/Info.plist)"
BIN=".build/out/Products/Release/Drift"
APP="dist/Drift.app"
DMG="dist/Drift-$VERSION-arm64.dmg"
NOTARY_PROFILE=""

while [ $# -gt 0 ]; do
    case "$1" in
        --notary-profile) NOTARY_PROFILE="$2"; shift 2 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

echo "== building release binary =="
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swift build --arch arm64 -c release > /tmp/drift-release-build.log 2>&1
grep -q "Build complete" /tmp/drift-release-build.log || {
    echo "release build failed; see /tmp/drift-release-build.log" >&2
    exit 1
}

echo "== assembling $APP =="
rm -rf "$APP" "$DMG"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Licenses"
cp "$BIN" "$APP/Contents/MacOS/Drift"
cp LICENSE "$APP/Contents/Resources/Licenses/LICENSE"
cp engine/licenses/* "$APP/Contents/Resources/Licenses/" 2>/dev/null || true
if [[ -f "ThirdParty/partout/LICENSE" ]]; then
    cp "ThirdParty/partout/LICENSE" "$APP/Contents/Resources/Licenses/partout-LICENSE"
fi
if [[ -f "Resources/AppIcon.icns" ]]; then
    cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
if [[ -f "Resources/MenuBarIcon.png" ]]; then
    cp "Resources/MenuBarIcon.png" "$APP/Contents/Resources/MenuBarIcon.png"
fi
if [[ -f "Resources/MenuBarIcon@2x.png" ]]; then
    cp "Resources/MenuBarIcon@2x.png" "$APP/Contents/Resources/MenuBarIcon@2x.png"
fi
cp "$BIN" "$APP/Contents/MacOS/Drift"
ENGINE="engine/build/drift-engine"
if [[ -f "$ENGINE" ]]; then
    cp "$ENGINE" "$APP/Contents/MacOS/drift-engine"
else
    echo "error: embedded engine missing — run engine/build.sh first" >&2
    exit 1
fi
printf 'APPL????' > "$APP/Contents/PkgInfo"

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
    plutil -replace DriftSentryDSN -string "$DRIFT_SENTRY_DSN" "$APP/Contents/Info.plist" 2>/dev/null \
        || plutil -insert DriftSentryDSN -string "$DRIFT_SENTRY_DSN" "$APP/Contents/Info.plist"
fi
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$APP/Contents/Info.plist"

echo "== signing =="
IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
    | grep -m1 "Developer ID Application" | sed -E 's/.*"([^"]+)".*/\1/' || true)

if [ -n "$IDENTITY" ]; then
    echo "identity: $IDENTITY (hardened runtime, timestamped)"
    codesign --force --options runtime --timestamp -s "$IDENTITY" "$APP/Contents/MacOS/drift-engine"
    ./Scripts/package-integrations.sh "$APP" --timestamp -s "$IDENTITY"
    codesign --force --options runtime --timestamp -s "$IDENTITY" "$APP"
    SIGNING="Developer ID: $IDENTITY"
else
    echo "BLOCKED: no Developer ID identity in keychain"
    echo "  → notarization requires an Apple Developer account."
    echo "  → falling back to ad-hoc sealed artifact (run locally only;"
    echo "     Gatekeeper will block it on other Macs until notarized)."
    codesign --force --options runtime -s - "$APP/Contents/MacOS/drift-engine"
    ./Scripts/package-integrations.sh "$APP" -s -
    codesign --force --options runtime -s - "$APP"
    SIGNING="ad-hoc (notarization blocked: no Apple Developer credentials)"
fi
codesign -v "$APP"
echo "signature valid"

if [ -n "$NOTARY_PROFILE" ] && [ -n "$IDENTITY" ]; then
    echo "== notarizing (profile: $NOTARY_PROFILE) =="
    ditto -c -k --keepParent "$APP" /tmp/drift-notarize.zip
    xcrun notarytool submit /tmp/drift-notarize.zip \
        --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    SIGNING="$SIGNING, notarized + stapled"
else
    echo "== notarization skipped =="
fi

echo "== creating $DMG =="
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp -R "$APP" "$stage/Drift.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "Drift $VERSION" -srcfolder "$stage" -ov -format UDZO "$DMG" >/dev/null

echo "== done =="
echo "artifact: $DMG"
echo "signing:  $SIGNING"
shasum -a 256 "$DMG"
