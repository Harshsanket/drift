"""Check a packaged host's framing and rejection behavior without installing it."""
import base64
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys

contents = Path(sys.argv[1]).resolve() / 'Contents'
host = contents / 'MacOS' / 'drift-browser-host'
extension = contents / 'Resources' / 'BrowserExtension'
manifest = json.loads((extension / 'manifest.json').read_text())
key = base64.b64decode(manifest['key'])
identifier = hashlib.sha256(key).hexdigest()[:32].translate(str.maketrans('0123456789abcdef', 'abcdefghijklmnop'))
origin = f'chrome-extension://{identifier}/'
assert set(manifest['permissions']) == {'activeTab', 'contextMenus', 'nativeMessaging'}
assert (extension / 'background.js').read_bytes() == Path('BrowserExtension/background.js').read_bytes()

def frame(raw):
    return struct.pack('<I', len(raw)) + raw

for caller, packet in [
    ('chrome-extension://invalid/',frame(b'{}')),
    (origin,frame(b'{')),
    (origin,struct.pack('<I', 65535)),
    (origin,frame(b'{"url":"file:///tmp/example"}')),
    (origin,frame(b'{"url":"https://test:example@example.org/"}')),
    (origin,frame(b'{"url":"javascript:void(0)"}'))
]:
    response = subprocess.run([str(host), caller],input=packet,capture_output=True,check=True,timeout=5)
    size = struct.unpack('<I',response.stdout[:4])[0]
    assert size == len(response.stdout)-4
    assert json.loads(response.stdout[4:]) == {'ok':False}
print('Native host rejected six invalid handoffs. Packaged extension matches source.')
