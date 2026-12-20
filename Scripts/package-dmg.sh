#!/bin/bash
# Scripts/package-dmg.sh — Drift Stage B release artifact (E5).
#
# Produces an arm64-only, signed, hardened-runtime DMG containing the
# app + embedded drift-engine + tunnel helper, an EULA and a styled background.
# Also generates dist/appcast.xml (Sparkle EdDSA) and release notes.
#
# Pass --notarize with DRIFT_DEVELOPER_ID and DRIFT_NOTARY_PROFILE for Apple signing.
# GitHub release upload is intentionally
# NOT automatic: every publish needs explicit user confirmation (D16). The
# exact `gh release create` command is printed at the end; run it yourself.
#
# usage: [DIST_DIR=dist] Scripts/package-dmg.sh [--skip-build] [--headless]
set -euo pipefail

cd "$(dirname "$0")/.."

VERSION="${VERSION:-$(plutil -extract CFBundleShortVersionString raw Support/Info.plist)}"
BUILD="${BUILD:-$(plutil -extract CFBundleVersion raw Support/Info.plist)}"
TAG="${TAG:-v$VERSION}"
SKIP_BUILD=0
HEADLESS=0
NOTARIZE=0
for option in "$@"; do
    case "$option" in
        --skip-build) SKIP_BUILD=1 ;;
        --notarize) NOTARIZE=1 ;;
        --headless) HEADLESS=1 ;;
        *) echo "unknown argument: $option" >&2; exit 2 ;;
    esac
done

SIGN_ARGS=(-s -)
SIGNING="ad-hoc, unnotarized"
if [[ "$NOTARIZE" == 1 ]]; then
    : "${DRIFT_DEVELOPER_ID:?Set the full Developer ID Application identity}"
    : "${DRIFT_NOTARY_PROFILE:?Set a notarytool keychain profile}"
    if [[ "$DRIFT_DEVELOPER_ID" != "Developer ID Application: "* ]] ||
        ! security find-identity -v -p codesigning | grep -Fq -- "\"$DRIFT_DEVELOPER_ID\""; then
        echo "No matching Developer ID Application identity" >&2
        exit 1
    fi
    SIGN_ARGS=(--timestamp -s "$DRIFT_DEVELOPER_ID")
    SIGNING="Developer ID Application, notarized"
fi
DIST_DIR="${DIST_DIR:-dist}"
APP="$DIST_DIR/Drift.app"
DMG="$DIST_DIR/Drift-$VERSION-arm64.dmg"
ZIP="$DIST_DIR/Drift-$VERSION-arm64.zip"
APPCAST="$DIST_DIR/appcast.xml"
NOTES="$DIST_DIR/release-notes-$VERSION.md"
STAGE=""
MNT=""
TMP_KEY=""
HELPER_CHECK_DIR=""
NOTARY_TEMP=""

cleanup() {
    [[ -n "$NOTARY_TEMP" ]] && rm -rf "$NOTARY_TEMP"
    [[ -n "$MNT" && -d "$MNT" ]] && hdiutil detach "$MNT" -quiet 2>/dev/null || true
    [[ -n "$STAGE" && -d "$STAGE" ]] && rm -rf "$STAGE"
    [[ -n "$TMP_KEY" && -f "$TMP_KEY" ]] && rm -f "$TMP_KEY"
    [[ -n "$HELPER_CHECK_DIR" && -d "$HELPER_CHECK_DIR" ]] && rm -rf "$HELPER_CHECK_DIR"
}
trap cleanup EXIT

RAW_KEY="${DRIFT_EDDSA_PRIVATE_KEY:-$HOME/drift-signing/drift-eddsa.private}"
PUB_KEY="${DRIFT_EDDSA_PUBLIC_KEY:-$HOME/drift-signing/drift-eddsa.public}"
if [[ ! -f "$RAW_KEY" || ! -f "$PUB_KEY" ]]; then
    echo "error: EdDSA keys missing at $HOME/drift-signing/" >&2
    exit 1
fi
PUBLIC_BASE64="$(base64 -i "$PUB_KEY" | tr -d '\n')"
TMP_KEY="$(mktemp)"
base64 -i "$RAW_KEY" | tr -d '\n' > "$TMP_KEY"

SWIFT_PRODUCTS="$(swift build --show-bin-path --configuration release --arch arm64)"
if [[ "$SKIP_BUILD" -eq 0 ]]; then
    echo "== building embedded engine =="
    ( cd engine && ./build.sh )

    echo "== building release app + tunnel helper =="
    swift build --configuration release --arch arm64
fi

BIN="$SWIFT_PRODUCTS/Drift"
HELPER="$SWIFT_PRODUCTS/drift-tunnel-helper"
ENGINE="engine/build/drift-engine"
FRAMEWORK="$SWIFT_PRODUCTS/PartoutNative.framework"
SPARKLE_FRAMEWORK="$SWIFT_PRODUCTS/Sparkle.framework"

for required in "$BIN" "$HELPER" "$ENGINE"; do
    [[ -f "$required" ]] || { echo "error: missing $required" >&2; exit 1; }
done
for required in "$FRAMEWORK" "$SPARKLE_FRAMEWORK"; do
    [[ -d "$required" ]] || { echo "error: missing $required" >&2; exit 1; }
done

echo "== assembling $APP =="
rm -rf "$APP" "$DMG" "$ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/Drift"
cp "$SWIFT_PRODUCTS/drift-power-helper" "$APP/Contents/MacOS/drift-power-helper"
codesign --force --options runtime "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/drift-power-helper"
cp "$HELPER" "$APP/Contents/MacOS/drift-tunnel-helper"
cp "$ENGINE" "$APP/Contents/MacOS/drift-engine"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp Resources/MenuBarIcon.png "$APP/Contents/Resources/MenuBarIcon.png"
cp Resources/MenuBarIcon@2x.png "$APP/Contents/Resources/MenuBarIcon@2x.png"
cp Resources/EULA.txt "$APP/Contents/Resources/EULA.txt"
mkdir -p "$APP/Contents/Resources/ThirdPartyLicenses"
cp engine/licenses/* "$APP/Contents/Resources/ThirdPartyLicenses/"
[[ -f ThirdParty/partout/LICENSE ]] && cp ThirdParty/partout/LICENSE \
    "$APP/Contents/Resources/ThirdPartyLicenses/partout-LICENSE"
[[ -f .build/checkouts/sentry-cocoa/LICENSE.md ]] && cp .build/checkouts/sentry-cocoa/LICENSE.md \
    "$APP/Contents/Resources/ThirdPartyLicenses/sentry-cocoa-LICENSE"
[[ -f .build/checkouts/Sparkle/LICENSE ]] && cp .build/checkouts/Sparkle/LICENSE \
    "$APP/Contents/Resources/ThirdPartyLicenses/sparkle-LICENSE"
printf 'APPL????' > "$APP/Contents/PkgInfo"

for fw in "$FRAMEWORK" "$SPARKLE_FRAMEWORK"; do
    cp -R "$fw" "$APP/Contents/Frameworks/"
done
for EXE in "$APP/Contents/MacOS/Drift" "$APP/Contents/MacOS/drift-tunnel-helper"; do
    install_name_tool -add_rpath "@executable_path/../Frameworks" "$EXE" 2>/dev/null || true
done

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
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD" "$APP/Contents/Info.plist"
# Dev and release builds must trust the same Sparkle signing key.
if [[ "$(plutil -extract SUPublicEDKey raw "$APP/Contents/Info.plist")" != "$PUBLIC_BASE64" ]]; then
    echo "error: signing key does not match the pinned Sparkle public key" >&2
    exit 1
fi

SYMBOLS_DIR="$DIST_DIR/symbols/$VERSION-$BUILD"
mkdir -p "$SYMBOLS_DIR"
for NAME in Drift drift-engine drift-tunnel-helper; do
    EXE="$APP/Contents/MacOS/$NAME"
    DSYM="$SYMBOLS_DIR/$NAME.dSYM"
    xcrun dsymutil "$EXE" -o "$DSYM"
    if [[ "$(xcrun dwarfdump --uuid "$EXE" | awk '{print $2}')" != "$(xcrun dwarfdump --uuid "$DSYM" | awk '{print $2}')" ]]; then
        echo "error: dSYM does not match $NAME" >&2
        exit 1
    fi
done

echo "== signing (hardened runtime) =="
./Scripts/package-integrations.sh "$APP" "${SIGN_ARGS[@]}"
for fw in "$APP/Contents/Frameworks/"*.framework; do
    [[ -d "$fw" ]] || continue
    codesign --force --deep --options runtime "${SIGN_ARGS[@]}" "$fw"
done
codesign --force --options runtime --entitlements Scripts/entitlements-release.plist "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/drift-tunnel-helper"
codesign --force --options runtime "${SIGN_ARGS[@]}" "$APP/Contents/MacOS/drift-engine"
codesign --force --options runtime --entitlements Scripts/entitlements-release.plist "${SIGN_ARGS[@]}" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"

# The manifest must hash the already-signed binaries. Adding it invalidates
# the bundle seal, so the app is re-signed afterwards (the root
# _CodeSignature is excluded from the manifest).
echo "== integrity manifest (EdDSA) =="
MANIFEST_PLAIN="$(mktemp)"
python3 - "$APP/Contents" > "$MANIFEST_PLAIN" <<'PY'
import hashlib, json, os, sys
root = sys.argv[1]
entries = {}
for folder, _, files in os.walk(root):
    for name in files:
        path = os.path.join(folder, name)
        relative = os.path.relpath(path, root)
        if relative.startswith("_CodeSignature"):
            continue
        if relative in ("Resources/IntegrityManifest.json",
                        "Resources/IntegrityManifest.json.sig"):
            continue
        # The app executable is re-signed after the manifest is added (the
        # ad-hoc signature is embedded in the Mach-O), so it is covered by
        # codesign, not by the resource manifest.
        if relative == "MacOS/Drift":
            continue
        with open(path, "rb") as handle:
            entries[relative] = hashlib.sha256(handle.read()).hexdigest()
sys.stdout.write(json.dumps({"version": 1, "entries": dict(sorted(entries.items()))},
                            sort_keys=True))
PY
MANIFEST="$APP/Contents/Resources/IntegrityManifest.json"
SIG="$(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swift Scripts/eddsa_sign_stdin.swift "$RAW_KEY" "$MANIFEST_PLAIN")"
printf '%s' "$SIG" > "$MANIFEST.sig"
mv "$MANIFEST_PLAIN" "$MANIFEST"

codesign --force --options runtime --entitlements Scripts/entitlements-release.plist "${SIGN_ARGS[@]}" "$APP"
codesign --verify --deep --strict "$APP"

if otool -L "$APP/Contents/MacOS/drift-engine" | grep -q "/opt/homebrew"; then
    echo "error: engine still links Homebrew dylibs" >&2
    otool -L "$APP/Contents/MacOS/drift-engine" >&2
    exit 1
fi

if [[ "$NOTARIZE" == 1 ]]; then
    NOTARY_TEMP="$(mktemp -d)"
    ditto -c -k --keepParent "$APP" "$NOTARY_TEMP/Drift.zip"
    xcrun notarytool submit "$NOTARY_TEMP/Drift.zip" --keychain-profile "$DRIFT_NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl --assess --type execute "$APP"
fi

echo "== staging DMG contents =="
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/Drift.app"
mkdir -p "$STAGE/.background"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
    swift Scripts/make-dmg-background.swift "$STAGE/.background/background.png"

echo "== creating $DMG =="
create_dmg() {
    create-dmg \
        --volname "Drift $VERSION" \
        --volicon Resources/AppIcon.icns \
        --background "$STAGE/.background/background.png" \
        --window-pos 200 120 \
        --window-size 660 420 \
        --icon-size 96 \
        --icon "Drift.app" 180 170 \
        --hide-extension "Drift.app" \
        --app-drop-link 480 170 \
        --eula Resources/EULA.txt \
        --no-internet-enable \
        --format UDZO \
        --overwrite \
        "$@" \
        "$DMG" "$STAGE"
}
set +e
if [[ "$HEADLESS" -eq 1 ]]; then
    create_dmg --skip-jenkins
else
    create_dmg
fi
CREATE_STATUS=$?
if [[ $CREATE_STATUS -ne 0 && "$HEADLESS" -eq 0 ]]; then
    echo "warning: Finder layout unavailable; retrying create-dmg without AppleScript" >&2
    rm -f "$DMG"
    create_dmg --skip-jenkins
    CREATE_STATUS=$?
fi
set -e
if [[ $CREATE_STATUS -ne 0 || ! -f "$DMG" ]]; then
    echo "warning: create-dmg failed; using hdiutil (no Finder layout)" >&2
    rm -f "$DMG"
    hdiutil create -volname "Drift $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
fi

if [[ "$NOTARIZE" == 1 ]]; then
    codesign --force "${SIGN_ARGS[@]}" "$DMG"
    xcrun notarytool submit "$DMG" --keychain-profile "$DRIFT_NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
fi

echo "== creating ZIP =="
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
ZIP_LIST="$(mktemp)"
unzip -l "$ZIP" > "$ZIP_LIST"
grep -q "Drift.app/Contents/MacOS/drift-engine" "$ZIP_LIST"
rm -f "$ZIP_LIST"

echo "== appcast + signature =="
SIZE="$(stat -f%z "$DMG")"
SIGN_TOOL=".build/artifacts/sparkle/Sparkle/bin/sign_update"
if [[ -x "$SIGN_TOOL" ]]; then
    SIGNATURE="$("$SIGN_TOOL" --ed-key-file "$TMP_KEY" -p "$DMG" | tr -d '\n')"
else
    SIGNATURE="$(swift Scripts/eddsa_sign_stdin.swift "$RAW_KEY" "$DMG" | tr -d '\n')"
fi
ENCLOSURE_URL="https://github.com/Harshsanket/drift/releases/download/$TAG/Drift-$VERSION-arm64.dmg"
PUBDATE="$(date -u '+%a, %d %b %Y %H:%M:%S +0000')"

cat > "$NOTES" <<EOF
# Drift $VERSION

- Enable Drift Add in Settings → Security, then use Spotlight to paste a magnet link or download URL.
- Send links from the Share menu or macOS Services. Review incoming downloads or enable automatic intake.
- Preview torrents in Finder, drag out completed files and optionally copy torrent tags to Finder.
- Manage transfers from the Dock and act on download notifications.
- Turn Smart Folders off without losing saved rules in Settings → Plugins → Tools.
- Improve peer discovery when many connections are pending or connected peers send no data. New profiles prefer TCP while keeping µTP available.
- Keep watched torrent files and RSS entries available for retry when an import fails.
- Pause direct downloads when another file takes their destination. Remove a completed download from the list without deleting its file.
- Reduce unnecessary writes when peer and tracker activity is unchanged.
- Restrict indexer credentials to the configured origin and clean up managed Spotlight items during uninstall.

## Upgrading from 3.3.0

This update also includes encrypted backup exports, batch undo, missing-drive recovery, playback resume, tracker history and network-based speed profiles. Backups contain torrent metadata and preferences. Copy downloaded files separately.

$VERSION closes this feature cycle. Our priorities now are stability, performance and torrent engine updates. We will consider new features on request.

## Install

1. Open \`Drift-$VERSION-arm64.dmg\` and drag Drift to Applications, or
   unzip \`Drift-$VERSION-arm64.zip\` and move Drift.app to Applications.
2. Signing status is $SIGNING. Verify the download before opening.
3. The embedded engine starts automatically; no server configuration is
   needed. Import an existing qBittorrent \`BT_backup\` folder from Settings
   if you are migrating.
EOF

cat > "$APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Drift</title>
    <link>https://github.com/Harshsanket/drift/releases</link>
    <description>Drift macOS releases</description>
    <language>en</language>
    <item>
      <title>Drift $VERSION</title>
      <pubDate>$PUBDATE</pubDate>
      <sparkle:version>$BUILD</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <description><![CDATA[Drift $VERSION adds the optional Drift Add launcher for Spotlight, Share and Finder extensions, Dock controls and notification actions. It also includes encrypted backup exports, batch undo, playback resume, improved peer discovery and optional Smart Folders.]]></description>
      <enclosure url="$ENCLOSURE_URL"
                 length="$SIZE"
                 type="application/octet-stream"
                 sparkle:edSignature="$SIGNATURE" />
    </item>
  </channel>
</rss>
EOF
xmllint --noout "$APPCAST"
if [[ -x "$SIGN_TOOL" ]]; then
    "$SIGN_TOOL" --ed-key-file "$TMP_KEY" --verify "$DMG" "$SIGNATURE"
fi

echo "== verifying DMG install =="
MNT="$(mktemp -d)"
# A DMG with an EULA asks for agreement on attach; feed "Y" for the
# non-interactive release verification.
printf 'Y\n' | hdiutil attach "$DMG" -nobrowse -readonly -mountpoint "$MNT" >/dev/null
test -x "$MNT/Drift.app/Contents/MacOS/drift-engine"
"$MNT/Drift.app/Contents/MacOS/drift-engine" --version
codesign --verify --deep --strict "$MNT/Drift.app"
HELPER_CHECK_DIR="$(mktemp -d /tmp/drift-helper-check.XXXXXX)"
"$MNT/Drift.app/Contents/MacOS/drift-tunnel-helper" --self-test --socket "$HELPER_CHECK_DIR/run/ctl.sock"
test -f "$MNT/Drift.app/Contents/Resources/ThirdPartyLicenses/libtorrent-LICENSE"
hdiutil detach "$MNT" -quiet
MNT=""

(
    cd "$DIST_DIR"
    shasum -a 256 "Drift-$VERSION-arm64.dmg" | tee "Drift-$VERSION-arm64.dmg.sha256"
    shasum -a 256 "Drift-$VERSION-arm64.zip" | tee "Drift-$VERSION-arm64.zip.sha256"
)
echo
./Scripts/verify-update.sh "$DIST_DIR"
echo "artifact:  $DMG"
echo "zip:       $ZIP"
echo "appcast:   $APPCAST"
echo "notes:     $NOTES"
echo "signing:   $SIGNING"
echo
echo "publish (requires explicit user confirmation — D16):"
echo "  gh release create $TAG \"$DMG\" \"$ZIP\" \"$APPCAST\" \\"
echo "    \"$NOTES\" \"$DMG.sha256\" \"$ZIP.sha256\" \\"
echo "    --title \"Drift $VERSION\" --notes-file \"$NOTES\""
