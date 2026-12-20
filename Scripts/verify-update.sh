#!/bin/bash
# Offline check of the updater payload. No signing credentials or network required.
set -euo pipefail
cd "${1:?Pass the directory containing Drift.app and appcast.xml}"
plist=Drift.app/Contents/Info.plist
version=$(plutil -extract CFBundleShortVersionString raw "$plist")
build=$(plutil -extract CFBundleVersion raw "$plist")
key=$(plutil -extract SUPublicEDKey raw "$plist")
base="Drift-$version-arm64"
for ext in dmg zip; do
    name="$base.$ext"
    [[ "$(shasum -a 256 "$name")" == "$(cat "$name.sha256")" ]] || {
        echo "Checksum mismatch for $name" >&2
        exit 1
    }
done
codesign --verify --deep --strict Drift.app
unzip -p "$base.zip" Drift.app/Contents/Info.plist | cmp - "$plist"
swift - "$version" "$build" "$key" "$base.dmg" <<'SWIFT'
import CryptoKit
import Foundation

func require(_ condition: Bool, _ message: String) {
    if !condition {
        FileHandle.standardError.write(Data("Update validation failed — \(message)\n".utf8))
        exit(1)
    }
}

let args = CommandLine.arguments
let feed = try XMLDocument(contentsOf: URL(fileURLWithPath: "appcast.xml"), options: .nodeLoadExternalEntitiesNever)
let items = try feed.nodes(forXPath: "/rss/channel/item")
require(items.count == 1, "expected one item")
let ns = "http://www.andymatuschak.org/xml-namespaces/sparkle"
let item = items[0] as! XMLElement
for (field, expected) in [("version", args[2]), ("shortVersionString", args[1])] {
    let values = item.elements(forLocalName: field, uri: ns)
    require(values.count == 1 && values.first?.stringValue == expected, field)
}
let entries = item.elements(forName: "enclosure")
require(entries.count == 1, "expected one enclosure")
let entry = entries[0]
let url = "https://github.com/Harshsanket/drift/releases/download/v\(args[1])/\(args[4])"
require(entry.attribute(forName: "url")?.stringValue == url, "download URL")
let dmg = try Data(contentsOf: URL(fileURLWithPath: args[4]), options: .mappedIfSafe)
require(entry.attribute(forName: "length")?.stringValue == String(dmg.count), "payload size")
guard let keyData = Data(base64Encoded: args[3]),
      let encoded = entry.attribute(forLocalName: "edSignature", uri: ns)?.stringValue,
      let signature = Data(base64Encoded: encoded) else { exit(1) }
let key = try Curve25519.Signing.PublicKey(rawRepresentation: keyData)
require(key.isValidSignature(signature, for: dmg), "Sparkle signature")
print("Verified Drift \(args[1]) (\(args[2])) update")
SWIFT
