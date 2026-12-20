"""Offline verification of the built macOS app and its nested extensions."""
import json
import plistlib
import subprocess
import sys
from pathlib import Path

app = Path(sys.argv[1])
contents = app / "Contents"
host = plistlib.loads((contents / "Info.plist").read_bytes())
metadata = contents / "Resources/Metadata.appintents"
actions = json.loads((metadata / "extract.actionsdata").read_bytes())
required = {f"Drift{name}Intent" for name in (
    "Download", "Clipboard", "Focus", "Pause", "Resume", "Progress", "Limits",
    "Schedule", "Active", "Verify", "Create",
)}
assert required <= set(actions["actions"])
assert {f"Drift{name}Intent" for name in ("Download","Clipboard","Pause","Resume")} <= {
    item["actionIdentifier"] for item in actions["autoShortcuts"]
}
assert (metadata / "nlu/nlu.lzfse").stat().st_size > 0
services = {service["NSUserData"]: service for service in host["NSServices"]}
assert set(services) == {"download", "verify", "create", "watch", "show"}
assert {"public.url", "public.file-url", "public.utf8-plain-text"} <= set(services["download"]["NSSendTypes"])
for name, point in [("Share","share-services"), ("Preview","quicklook.preview"), ("Finder","ui-services")]:
    plugin = contents / f"PlugIns/Drift{name}.appex"
    info = plistlib.loads((plugin / "Contents/Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == host["CFBundleIdentifier"] + "." + name.lower()
    assert info["CFBundleVersion"] == host["CFBundleVersion"]
    assert info["CFBundleShortVersionString"] == host["CFBundleShortVersionString"]
    extension = info["NSExtension"]
    assert extension["NSExtensionPointIdentifier"] == "com.apple." + point
    if name == "Preview":
        assert "org.bittorrent.torrent" in extension["NSExtensionAttributes"]["QLSupportedContentTypes"]
    executable = plugin / "Contents/MacOS" / info["CFBundleExecutable"]
    assert extension["NSExtensionPrincipalClass"].encode() in executable.read_bytes()
    subprocess.run(["codesign","--verify","--strict",plugin],check=True)
    entitlements = subprocess.check_output(["codesign","-d","--entitlements","-","--xml",plugin],stderr=subprocess.DEVNULL)
    assert plistlib.loads(entitlements)["com.apple.security.app-sandbox"]
print("Verified 11 App Intents, 4 App Shortcuts, 5 Services and 3 sandboxed extensions")

launcher = contents / "Helpers/Drift Add.app"
assert (launcher / "Contents/MacOS/DownloadLauncher").is_file()
assert any("drift-download" in item["CFBundleURLSchemes"] for item in host["CFBundleURLTypes"])
subprocess.run(["codesign","--verify","--strict",str(launcher)],check=True)
