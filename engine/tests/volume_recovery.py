"""macOS integration test using a disposable uniquely named disk image."""
from pathlib import Path
import subprocess
import tempfile
import time
import uuid

import reliability


def run(*args):
    subprocess.run(['hdiutil', *args], check=True, timeout=45)


def verify():
    with tempfile.TemporaryDirectory(dir='/tmp') as root:
        name = 'DriftQA' + uuid.uuid4().hex[:12]
        volume = Path('/Volumes') / name
        disk = Path(root) / 'test.dmg'
        run('create', '-size', '48m', '-fs', 'HFS+', '-volname', name, disk)
        engine = reliability.Engine(Path(root))
        engine.start()
        try:
            run('attach', '-nobrowse', disk)
            assert volume.is_mount()
            ids = [engine.call('add', magnet=reliability.magnet(i),
                               options={'savePath': str(volume), 'stopped': i == 2})['id']
                   for i in (1, 2)]

            def check(missing):
                expected = ['stopped' if missing else 'downloading', 'stopped']
                for _ in range(40):
                    rows = engine.call('list')['torrents']
                    states = [rows[i]['status'] for i in ids]
                    if states == expected and all(bool(rows[i].get('driveMissing')) == missing for i in ids):
                        return
                    time.sleep(.25)
                raise AssertionError((missing, states, expected))

            check(False)
            run('detach', volume)
            check(True)
            run('attach', '-nobrowse', disk)
            check(False)
        finally:
            engine.stop()
            if volume.is_mount():
                run('detach', volume)
        print('Remount recovered active torrent and preserved manual pause.')


if __name__ == '__main__':
    verify()
