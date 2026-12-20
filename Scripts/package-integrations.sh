#!/bin/bash
set -euo pipefail
app="$1"
shift
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
echo '["AppIntent","AppShortcutsProvider","AppEnum","SetFocusFilterIntent","AppEntity"]' > "$dir/protocols"
echo "$PWD/Sources/Drift/State/DriftIntents.swift" >"$dir/src"
echo "$dir/intent.swiftconstvalues" > "$dir/values"
swiftc -parse-as-library -module-name Drift -target arm64-apple-macos26.0 -emit-object -o "$dir/intent.o" -Xfrontend -const-gather-protocols-list -Xfrontend "$dir/protocols" -emit-const-values-path "$dir/intent.swiftconstvalues" Sources/Drift/State/DriftIntents.swift
xcrun appintentsmetadataprocessor --output "$app/Contents/Resources" --toolchain-dir "$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain" --module-name Drift --sdk-root "$(xcrun --show-sdk-path)" --xcode-version "$(xcodebuild -version|tail -1|awk '{print $NF}')" --platform-family macOS --deployment-target 26.0 --target-triple arm64-apple-macos26.0 --source-file-list "$dir/src" --swift-const-vals-list "$dir/values" --bundle-identifier "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" --compile-time-extraction --deployment-aware-processing
mkdir -p "$dir/nlu"
xcrun appintentsnltrainingprocessor -i "$app/Contents/Info.plist" -t "$dir/nlu" \
    -b "$(plutil -extract CFBundleIdentifier raw "$app/Contents/Info.plist")" \
    -p "$app/Contents/Resources" -e "$app/Contents/Resources/Metadata.appintents" --archive-ssu-assets
python3 - "$app" <<'PY'
import plistlib,sys,json
from pathlib import Path
contents=Path(sys.argv[1])/'Contents'
host=plistlib.loads((contents/'Info.plist').read_bytes())
data=json.loads((contents/'Resources/Metadata.appintents/extract.actionsdata').read_bytes())
if len(data['actions']) < 11 or len(data['autoShortcuts']) < 4:
    sys.exit('Incomplete Drift App Intents metadata')
for name,title,point,controller,attrs in [
    ('Preview','Drift Torrent Preview','quicklook.preview','DriftPreviewController',
        dict(QLSupportedContentTypes=['org.bittorrent.torrent'],QLSupportsSearchableItems=False,QLIsDataBasedPreview=False)),
    ('Share','Download with Drift','share-services','DriftReceiveController',
        dict(NSExtensionActivationRule=dict(NSExtensionActivationSupportsWebURLWithMaxCount=1,NSExtensionActivationSupportsText=True,
                NSExtensionActivationSupportsFileWithMaxCount=32))),
    ('Finder','Drift Actions','ui-services','DriftReceiveController',
        dict(NSExtensionServiceRoleType='NSExtensionServiceRoleTypeViewer',NSExtensionServiceAllowsFinderPreviewItem=True,
             NSExtensionServiceFinderPreviewIconName='NSActionTemplate',NSExtensionActivationRule=dict(NSExtensionActivationSupportsFileWithMaxCount=32)))]:
    plugin=contents/'PlugIns'/('Drift'+name+'.appex')/'Contents'
    (plugin/'MacOS').mkdir(parents=True,exist_ok=True)
    info={k:host[k] for k in ['CFBundleVersion','CFBundleShortVersionString','LSMinimumSystemVersion']}
    info.update(CFBundleExecutable='Drift'+name,CFBundleName=title,CFBundleDisplayName=title,
        CFBundleIdentifier=host['CFBundleIdentifier']+'.'+name.lower(),CFBundlePackageType='XPC!',CFBundleInfoDictionaryVersion='6.0',
        NSExtension=dict(NSExtensionPointIdentifier='com.apple.'+point,NSExtensionPrincipalClass=controller,NSExtensionAttributes=attrs))
    (plugin/'Info.plist').write_bytes(plistlib.dumps(info))
PY
for name in Preview Share Finder; do
    plugin="$app/Contents/PlugIns/Drift$name.appex"
    sources=(Extensions/Receive.swift)
    if [[ $name == Preview ]]; then sources=(Extensions/Preview.swift Sources/Drift/Network/{Bencode,TorrentPreview}.swift); fi
    swiftc -O -application-extension -parse-as-library -target arm64-apple-macos26.0 -module-name "Drift$name" \
        -D "$(echo "$name" | tr '[:lower:]' '[:upper:]')" -Xlinker -e -Xlinker _NSExtensionMain \
        "${sources[@]}" -o "$plugin/Contents/MacOS/Drift$name"
    codesign --force --options runtime --entitlements Extensions/entitlements.plist "$@" "$plugin"
    codesign --verify --strict "$plugin"
done
launcher="$app/Contents/Helpers/Drift Add.app"
mkdir -p "$launcher/Contents/MacOS" "$launcher/Contents/Resources"
cp "$app/Contents/Resources/AppIcon.icns" "$launcher/Contents/Resources/"
python3 - "$launcher" "$app" <<'PYINFO'
from pathlib import Path
import sys, plistlib
folder, host = [Path(p)/"Contents" for p in sys.argv[1:]]
info = plistlib.loads((host/"Info.plist").read_bytes())
metadata = {k: info[k] for k in ("CFBundleVersion", "CFBundleShortVersionString")}
metadata.update(CFBundleIdentifier=info["CFBundleIdentifier"]+".addlauncher",
    CFBundleName="Drift Add", CFBundleDisplayName="Drift Add",
    CFBundleExecutable="DownloadLauncher", CFBundlePackageType="APPL", CFBundleIconFile="AppIcon")
(folder/"Info.plist").write_bytes(plistlib.dumps(metadata))
PYINFO
swiftc -O -target arm64-apple-macos26.0 Extensions/DownloadLauncher.swift -o "$launcher/Contents/MacOS/DownloadLauncher"
codesign --force --options runtime "$@" "$launcher"
python3 Scripts/verify-integrations.py "$app"
