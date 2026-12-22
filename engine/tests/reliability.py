"""Local engine regression tests. Run with python3 engine/tests/reliability.py.
Use --benchmark to measure idle CPU and full list requests on macOS.
"""
import argparse
import base64
import hashlib
import http.server
import threading
import json
import math
import os
from pathlib import Path
import resource
import signal
import socket
import statistics
import stat
import struct
import subprocess
import tempfile
import time
import unittest
from contextlib import contextmanager

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--binary', type=Path, default=Path(__file__).resolve().parents[1] / 'build/drift-engine')
parser.add_argument('--benchmark', action='store_true')
parser.add_argument('--seconds', type=int, default=60)
parser.add_argument('--samples', type=int, default=100)
parser.add_argument('--runs', type=int, default=3)
args = parser.parse_args()


@contextmanager
def readonly(directory):
    mode = directory.stat().st_mode
    directory.chmod(0o500)
    try:
        yield
    finally:
        directory.chmod(mode)


def magnet(i):
    return 'magnet:?xt=urn:btih:' + hashlib.sha1(str(i).encode()).hexdigest()


class Engine:
    def __init__(self, root):
        self.root = root
        self.resume = root / 'resume'
        self.path = str(root / 'engine.sock')
        self.process = None

    def start(self, limit_writes=False, **environment):
        # Keep all peer traffic local, including default DHT bootstrap.
        profile = '(version 1)(allow default)(deny network-outbound (remote ip "*:*"))(allow network-outbound (remote ip "localhost:*"))'
        def restrict_file_size():
            # Cause short writes on the child only, without filling the disk.
            signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
            resource.setrlimit(resource.RLIMIT_FSIZE, (128, 128))

        self.process = subprocess.Popen([
            'sandbox-exec', '-p', profile, args.binary.resolve(), '--state-dir', self.root,
            '--save-path', self.root / 'downloads', '--watchdog-seconds', '180'
        ], env=dict(os.environ, HOME=str(self.root), **environment), stdout=subprocess.DEVNULL,
           preexec_fn=restrict_file_size if limit_writes else None)
        deadline = time.monotonic() + 15
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(15)
        while True:
            try:
                self.sock.connect(self.path)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if self.process.poll() is not None or time.monotonic() > deadline:
                    raise
                time.sleep(.02)
        self.reader = self.sock.makefile('rb')

    def stop(self, crash=False, expected=0):
        self.reader.close()
        self.sock.close()
        if crash:
            self.process.kill()
        else:
            self.process.terminate()
        try:
            code = self.process.wait(timeout=12)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
            raise
        if not crash and code != expected:
            raise RuntimeError(f'Unexpected exit {code}')

    def restart(self, crash=False):
        self.stop(crash)
        self.start()

    def call(self, op, **fields):
        body = json.dumps(dict(fields, op=op, requestId=1)).encode()
        self.sock.sendall(struct.pack('<I', len(body)) + body)
        while True:
            length, = struct.unpack('<I', self.reader.read(4))
            reply = json.loads(self.reader.read(length))
            if reply.get('requestId') == 1:
                return reply

    def add(self, i):
        return self.call('add', magnet=magnet(i), options={'stopped': True})

    def ids(self):
        return set(self.call('list')['torrents'])


class Persistence(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(tmp.cleanup)
        self.e = Engine(Path(tmp.name))
        self.e.start()
        self.addCleanup(self.e.stop)

    def test_mixed_mode_default_and_saved_preference(self):
        def settings():
            return self.e.call('get_session_settings')['settings']
        self.assertEqual(settings()['mixedModeAlgorithm'], 'prefer_tcp')
        self.assertEqual(settings()['protocolMode'], 'both')
        self.assertTrue(self.e.call('set_session_settings', settings={
            'mixedModeAlgorithm': 'peer_proportional', 'connectionSpeed': 7})['ok'])
        self.e.restart()
        self.assertEqual(settings()['mixedModeAlgorithm'], 'peer_proportional')
        self.assertEqual(settings()['connectionSpeed'], 7)

    def test_protected_start_and_lease(self):
        self.e.stop()
        self.e.start(DRIFT_PROTECTION='builtin')
        def blocked():
            stats = self.e.call('stats')
            self.assertTrue(stats['bindingBlocked'])
            for key in ('lsdEnabled', 'dhtEnabled', 'upnpEnabled', 'natpmpEnabled'):
                self.assertFalse(stats[key])
        blocked()
        paused = self.e.add(42)['id']
        for mode, device in [('builtin','lo0'), ('builtin','utun99999'), ('system','en0')]:
            result = self.e.call('protection', mode=mode, device=device, index=1, dns='', hold=False)
            self.assertTrue(result['blocked'])
            self.e.call('network_changed')
            blocked()
        self.assertTrue(self.e.call('protection', mode='off', hold=True)['blocked'])
        self.assertFalse(self.e.call('protection', mode='off', hold=False)['blocked'])
        self.assertEqual(self.e.call('list')['torrents'][paused]['status'], 'stopped')
        self.assertEqual(self.e.call('get_session_settings')['settings']['listenInterface'], '')

    def test_tunnel_families_override_mixed_routes(self):
        for prefix in ('ipsec', 'utun', 'tun', 'tap', 'ppp', 'wg'):
            name = prefix + '99999'
            result = self.e.call('set_session_settings', settings={
                'listenInterface': '', 'outgoingInterface': 'en0, ' + name,
                'enableUPnP': True, 'enableNATPMP': True, 'enableLSD': True})
            self.assertTrue(result['ok'])
            self.assertEqual(result['settings']['listenInterface'], name)
            self.assertEqual(result['settings']['outgoingInterface'], name)
            self.assertEqual(result['stats']['vpnInterface'], name)
            self.assertTrue(result['stats']['bindingBlocked'])
            for key in ('lsdEnabled', 'upnpEnabled', 'natpmpEnabled'):
                self.assertFalse(result['stats'][key])
        result = self.e.call('set_session_settings', settings={
            'listenInterface': '', 'outgoingInterface': 'en0,en5'})
        self.assertEqual(result['settings']['outgoingInterface'], 'en0,en5')
        self.assertNotIn('vpnInterface', result['stats'])

    def test_missing_vpn_survives_restart(self):
        missing = "utun99999"
        for settings in [{"listenInterface": missing},
                         {"listenInterface": "", "outgoingInterface": "en0," + missing}]:
            result = self.e.call("set_session_settings", settings=settings)
            self.assertTrue(result["ok"])
            self.assertEqual(result["settings"]["listenInterface"], missing)
            self.assertEqual(result["settings"]["outgoingInterface"], missing)
            self.assertTrue(result["stats"]["bindingBlocked"])
        paused = self.e.add(751)["id"]
        self.e.restart()
        self.assertTrue(self.e.call("stats")["bindingBlocked"])
        self.assertFalse(self.e.call("stats")["dhtEnabled"])
        self.assertEqual(self.e.call("get_session_settings")["settings"]["outgoingInterface"], missing)
        self.assertTrue(self.e.call("set_session_settings", settings={
            "listenInterface":"lo0", "outgoingInterface":"lo0", "proxyType":"socks5"
        })["stats"]["bindingBlocked"])
        self.assertFalse(self.e.call("set_session_settings", settings={
            "proxyType":"none"})["stats"]["bindingBlocked"])
        self.assertEqual(self.e.call("list")["torrents"][paused]["status"], "stopped")

    def test_incompatible_tracker_route_is_skipped(self):
        self.assertTrue(self.e.call('set_session_settings', settings={
            'enableDHT':False, 'enableLSD':False, 'listenInterface':'127.0.0.1'})['ok'])
        url = b'udp://[::1]:46123/announce'
        data = (b'd8:announce' + str(len(url)).encode() + b':' + url +
                b'4:infod6:lengthi4e4:name7:fixture12:piece lengthi16384e6:pieces20:' +
                hashlib.sha1(b'test').digest() + b'ee')
        result = self.e.call('add', torrent=base64.b64encode(data).decode(), options={'stopped':False})
        for _ in range(60):
            row = self.e.call('details', id=result['id'])['torrent']['trackers'][0]
            if row['status'] == 'Skipped': break
            time.sleep(.1)
        self.assertEqual(row['status'], 'Skipped')

    def test_tracker_recovers_on_route_change(self):
        seen, private = [], []
        class LocalTracker(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                if 'event=stopped' not in self.path:
                    requests = private if 'fixture=private' in self.path else seen
                    requests.append(time.monotonic())
                reply = b'd8:intervali600e12:min intervali1e5:peers0:e'
                self.send_response(200)
                self.send_header('Content-Length', str(len(reply)))
                self.end_headers()
                self.wfile.write(reply)

        server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), LocalTracker)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        url = f'http://127.0.0.1:{server.server_port}/announce'.encode()
        data = (b'd8:announce' + str(len(url)).encode() + b':' + url +
                b'4:infod6:lengthi4e4:name7:fixture12:piece lengthi16384e6:pieces20:' +
                hashlib.sha1(b'test').digest() + b'ee')
        self.assertTrue(self.e.call('set_session_settings', settings={
            'enableDHT':False, 'enableLSD':False, 'listenInterface':'127.0.0.1'})['ok'])
        result = self.e.call('add', torrent=base64.b64encode(data).decode(), options={'stopped':False})
        self.assertTrue(result['ok'])
        for _ in range(60):
            if seen: break
            time.sleep(.1)
        self.assertTrue(seen)
        time.sleep(1)
        self.assertTrue(self.e.call('set_session_settings', settings={'listenInterface':'lo0'})['ok'])
        change = time.monotonic()
        for _ in range(120):
            if seen[-1] > change + 3: break
            time.sleep(.1)
        self.assertGreater(seen[-1], change + 3)
        self.assertLessEqual(len(seen), 5)
        self.assertEqual(self.e.call('details', id=result['id'])['torrent']['trackers'][0]['status'], 'Working')

        # A route hint must not force extra announces for private torrents.
        private_url = url + b'?fixture=private'
        other = data.replace(b'fixture', b'private').replace(
            str(len(url)).encode() + b':' + url, str(len(private_url)).encode() + b':' + private_url)
        other = other[:-2] + b'7:privatei1eee'
        protected = self.e.call('add', torrent=base64.b64encode(other).decode(), options={'stopped':False})
        self.assertTrue(protected['ok'])
        for _ in range(60):
            if private: break
            time.sleep(.1)
        self.assertTrue(private, self.e.call("details", id=protected["id"])["torrent"]["trackers"])
        initial = len(private)
        for _ in range(int(os.environ.get('DRIFT_QA_ROUTE_CYCLES', '1'))):
            change = time.monotonic()
            start_count = len(seen)
            for _ in range(5):
                self.assertTrue(self.e.call('network_changed')['ok'])
            for _ in range(120):
                if seen[-1] > change + 3: break
                time.sleep(.1)
            self.assertGreater(seen[-1], change + 3)
            self.assertEqual(len(seen), start_count + 1)
            self.assertEqual(len(private), initial)

    def test_private_socket_and_safe_cleanup(self):
        path = Path(self.e.path)
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        path.unlink()
        path.write_text("preserve")
        self.e.stop()
        try:
            self.assertEqual(path.read_text(), "preserve")
        finally:
            path.unlink(missing_ok=True)
            self.e.start()

    def test_native_queue_after_binding_reconnect(self):
        def bind(interface):
            self.assertTrue(self.e.call('set_session_settings', settings={
                'listenInterface': interface, 'outgoingInterface': interface,
                'activeDownloads': 1, 'dontCountSlowTorrents': False,
                'enableDHT': False, 'enableLSD': False})['ok'])

        def wait_for(expected):
            for _ in range(100):
                rows = self.e.call('list')['torrents']
                states = [rows[uid]["status"] for uid in ids]
                states = ["active" if s in ("downloading", "stalled") else s for s in states]
                if states == expected:
                    return
                time.sleep(.1)
            self.fail(str(states))

        def add(i):
            return self.e.call('add', magnet=magnet(i), options={'stopped': False})['id']

        bind('utun99999')
        ids = [add(0)]
        bind('lo0')
        wait_for(['active'])
        ids.append(add(1))
        wait_for(['active', 'queued'])
        self.e.call('stop', ids=[ids[0]])
        wait_for(['stopped', 'active'])
        ids.append(add(2))
        wait_for(['stopped', 'active', 'queued'])
        self.e.call('set_session_settings', settings={'activeDownloads': 2})
        wait_for(['stopped', 'active', 'active'])

    def test_shared_queue_and_manual_pause(self):
        def slots(files):
            self.assertTrue(self.e.call('shared_queue', limit=2, files=files)['ok'])

        def check(count):
            for _ in range(50):
                rows = self.e.call('list')['torrents']
                active = sum(row['status'] in ('downloading', 'stalled') for row in rows.values())
                if active == count:
                    return rows
                time.sleep(.1)
            self.fail(str([(r['status'], r['autoManaged']) for r in rows.values()]))

        slots(2)
        ids = [self.e.add(i)['id'] for i in range(5)]
        self.e.call('start', ids=ids)
        self.e.call('force_start', ids=[ids[0]])
        time.sleep(.4)
        self.assertTrue(all(r['status'] == 'queued' for r in check(0).values()))
        self.e.call('stop', ids=[ids[-1]])
        for files in (1, 0, 2, 0, 1, 2):
            slots(files)
            self.assertEqual(check(2-files)[ids[-1]]['status'], 'stopped')
        self.e.call('shared_queue', limit=0, files=0)
        self.assertEqual(check(4)[ids[-1]]['status'], 'stopped')

    def test_rate_validation_and_persistence(self):
        valid = {'lo0': [128, 32], 'en0': [0, 100]}
        def set_rates(value):
            return self.e.call('set_session_settings', settings={'peerRates': value})['ok']
        self.assertTrue(set_rates(valid))
        for value in ([], {'en0': [1]}, {'en0': [-1, 2]}, {'en0': [1, 2**50]},
                      {'lo0': [True, 1]}, {'../en0': [1, 1]}, {'en0': [1, '1']},
                      {f'en{i}': [1, 1] for i in range(33)}):
            self.assertFalse(set_rates(value))
        for limit, files in ((1, 2), (-1, 0), (0, 1), (1, -1), (2**50, 1), (1, 'a')):
            self.assertFalse(self.e.call('shared_queue', limit=limit, files=files)['ok'])
        self.e.restart()
        self.assertEqual(self.e.call('get_session_settings')['settings']['peerRates'], valid)
        self.assertTrue(set_rates({}))
        self.assertEqual(self.e.call('get_session_settings')['settings']['peerRates'], {})

    def test_add_retry_and_crash(self):
        with readonly(self.e.resume):
            self.assertFalse(self.e.add(1)['ok'])
            self.assertEqual(self.e.ids(), set())
        key = self.e.add(1)['id']
        self.e.restart(crash=True)
        self.assertEqual(self.e.ids(), {key})

    def test_remove_retry_and_crash(self):
        keys = [self.e.add(i)['id'] for i in range(100)]
        self.assertTrue(self.e.call('remove', ids=keys[:50])['ok'])
        with readonly(self.e.resume):
            self.assertFalse(self.e.call('remove', ids=keys[50:])['ok'])
            self.assertEqual(self.e.ids(), set(keys[50:]))
        self.e.restart()
        self.assertEqual(self.e.ids(), set(keys[50:]))
        self.assertTrue(self.e.call('remove', ids=keys[50:])['ok'])
        self.e.restart(crash=True)
        self.assertFalse(self.e.ids())

    def test_partial_writes_preserve_previous_files(self):
        key = self.e.add(1)['id']
        self.assertTrue(self.e.call('set_limits', download=1234)['ok'])
        self.e.stop()
        config = self.e.root / 'session.conf'
        checkpoint = self.e.resume / (key + '.fastresume')
        original = config.read_bytes(), checkpoint.read_bytes()
        self.e.start(limit_writes=True)
        try:
            self.assertFalse(self.e.call('set_limits', download=5678)['ok'])
            self.assertFalse(self.e.call('checkpoint')['ok'])
            self.assertEqual((config.read_bytes(), checkpoint.read_bytes()), original)
        finally:
            self.e.stop(expected=74)
            self.e.start()
        self.assertEqual(self.e.ids(), {key})
        self.assertEqual(self.e.call('limits')['download'], 1234)

    def test_failed_shutdown_reports_error(self):
        key = self.e.add(8)['id']
        with readonly(self.e.resume):
            self.assertFalse(self.e.call('checkpoint')['ok'])
            self.e.stop(expected=74)
        self.e.start()
        self.assertEqual(self.e.ids(), {key})

    def test_relink_existing_without_moving(self):
        old = self.e.root / 'downloads'
        new = self.e.root / 'moved'
        new.mkdir()
        info = (b'd4:infod6:lengthi7e4:name8:test.bin12:piece lengthi16384e6:pieces20:'
                + hashlib.sha1(b'fixture').digest() + b'ee')
        key = self.e.call('add', torrent=base64.b64encode(info).decode(),
                          options={'stopped': True, 'savePath': str(old)})['id']
        def relink():
            return self.e.call('relink', ids=[key], location=str(new))['ok']
        self.assertFalse(relink())
        original = old / 'test.bin'
        original.write_bytes(b'olddata')
        target = new / 'test.bin'
        target.symlink_to(original)
        self.assertFalse(relink())
        target.unlink()
        target.write_bytes(b'fixture')
        self.assertTrue(relink())
        for _ in range(100):
            row = self.e.call('list')['torrents'][key]
            if row['savePath'] == str(new):
                break
            time.sleep(.05)
        self.assertEqual(row['savePath'], str(new))
        self.assertEqual(row['status'], 'stopped')
        self.e.call('start', ids=[key])
        for _ in range(100):
            row = self.e.call('list')['torrents'][key]
            if row['progress'] == 1:
                break
            time.sleep(.05)
        self.assertEqual(row['progress'], 1)
        self.assertFalse(relink())
        self.e.restart()
        self.assertEqual(self.e.call('list')['torrents'][key]['savePath'], str(new))
        self.assertEqual(original.read_bytes(), b'olddata')
        self.assertEqual(target.read_bytes(), b'fixture')

    def test_undo_cannot_replace_readded_torrent(self):
        key = self.e.add(42)['id']
        token = 'b' * 36
        self.assertEqual(self.e.call('remove', ids=[key], undoToken=token)['undoToken'], token)
        self.assertEqual(self.e.add(42)['id'], key)
        self.assertFalse(self.e.call('undo_remove', undoToken=token)['ok'])
        self.assertEqual(self.e.ids(), {key})

    def test_batch_recovery(self):
        ids = [self.e.add(i)['id'] for i in range(24)]
        for uid in ids:
            self.assertTrue(self.e.call('backup_item', id=uid)['magnet'].startswith('magnet:'))
        token = 'b' * 36
        self.assertEqual(self.e.call('remove', ids=ids, undoToken=token)['undoToken'], token)
        self.assertFalse(self.e.ids())
        self.assertEqual(set(self.e.call('undo_remove', undoToken=token)['ids']), set(ids))
        self.e.restart()
        self.assertEqual(self.e.ids(), set(ids))

    def test_corrupt_checkpoint_report(self):
        valid = self.e.add(9)['id']
        self.e.stop()
        (self.e.resume/'empty.fastresume').write_bytes(b'')
        (self.e.resume/'broken.fastresume').write_bytes(b'bad checkpoint')
        (self.e.resume/'alias.fastresume').symlink_to(self.e.resume/'broken.fastresume')
        self.e.start()
        self.assertEqual(self.e.ids(), {valid})
        self.assertEqual(self.e.call('recovery_report')['failed'], 3)

    def test_unmounted_destination(self):
        result = self.e.call('add', magnet=magnet(2), options={'savePath':'/Volumes/MissingDriftTestVolume/Movies'})
        self.assertFalse(result['ok'])
        self.assertFalse(self.e.ids())

    def test_undo_keeps_files_and_restores_paused(self):
        token = 'a' * 36
        payload = self.e.root / 'downloads/test.bin'
        payload.write_bytes(b'fixture')
        info = (b'd4:infod6:lengthi7e4:name8:test.bin12:piece lengthi16384e6:pieces20:'
                + hashlib.sha1(payload.read_bytes()).digest() + b'ee')
        key = self.e.call('add', torrent=base64.b64encode(info).decode(),
                          options={'stopped': True, 'category': 'work'})['id']
        self.e.call('start', ids=[key])
        for _ in range(50):
            if self.e.call('list')['torrents'][key]['progress'] == 1:
                break
            time.sleep(.1)
        else:
            self.fail('Existing fixture never verified')
        result = self.e.call('remove', ids=[key], undoToken=token)
        self.assertEqual(result['undoToken'], token)
        self.assertEqual(self.e.ids(), set())
        self.assertFalse(self.e.call('undo_remove', undoToken='bad')['ok'])
        payload.write_bytes(b'changed')
        self.assertTrue(self.e.call('undo_remove', undoToken=token)['ok'])
        self.assertFalse(self.e.call('undo_remove', undoToken=token)['ok'])
        self.e.restart()
        row = self.e.call('list')['torrents'][key]
        self.assertEqual(row['category'], 'work')
        self.assertEqual(row['status'], 'stopped')
        self.assertEqual(payload.read_bytes(), b'changed')
        self.e.call('start', ids=[key])
        for _ in range(50):
            row = self.e.call('list')['torrents'][key]
            if row['status'] in ('downloading', 'stalled'):
                break
            time.sleep(.1)
        else:
            self.fail(str(row))
        self.assertEqual(row['progress'], 0)
        result = self.e.call('remove', ids=[key], deleteFiles=True, undoToken=token)
        self.assertNotIn('undoToken', result)
        self.assertFalse(self.e.call('undo_remove', undoToken=token)['ok'])

    def test_delete_payload_only_after_persistent_removal(self):
        root = self.e.root / 'downloads'
        payload = root / 'test.bin'
        payload.write_bytes(b'fixture')
        other = root / 'unrelated.bin'
        other.write_bytes(b'keep')
        info = (b'd4:infod6:lengthi7e4:name8:test.bin12:piece lengthi16384e6:pieces20:'
                + hashlib.sha1(payload.read_bytes()).digest() + b'ee')
        key = self.e.call('add', torrent=base64.b64encode(info).decode(),
                          options={'stopped': True, 'savePath': str(root)})['id']
        with readonly(self.e.resume):
            self.assertFalse(self.e.call('remove', ids=[key], deleteFiles=True)['ok'])
            self.assertEqual(payload.read_bytes(), b'fixture')
        self.e.restart()
        self.assertEqual(self.e.ids(), {key})
        self.assertEqual(payload.read_bytes(), b'fixture')
        self.assertTrue(self.e.call('remove', ids=[key], deleteFiles=True)['ok'])
        deadline = time.monotonic() + 5
        while payload.exists() and time.monotonic() < deadline:
            time.sleep(.05)
        self.assertFalse(payload.exists())
        self.assertEqual(other.read_bytes(), b'keep')

    def test_failed_checkpoint_rename_and_retry(self):
        key = magnet(19).split(':')[-1]
        target = self.e.resume / (key + '.fastresume')
        target.mkdir()
        self.assertFalse(self.e.add(19)['ok'])
        self.assertFalse(self.e.ids())
        target.rmdir()
        self.assertTrue(self.e.add(19)['ok'])
        self.assertTrue(self.e.call('checkpoint')['ok'])
        self.e.restart()
        self.assertEqual(self.e.ids(), {key})

    def test_mixed_batch_removal(self):
        keys = [self.e.add(i)['id'] for i in range(3)]
        protected = self.e.resume / (keys[1] + '.fastresume')
        os.chflags(protected, stat.UF_IMMUTABLE)
        try:
            result = self.e.call('remove', ids=keys)
            self.assertFalse(result['ok'])
            self.assertEqual(result['failed'], [keys[1]])
            self.assertEqual(result['removed'], [keys[0], keys[2]])
        finally:
            os.chflags(protected, 0)
        self.e.restart()
        self.assertEqual(self.e.ids(), {keys[1]})

    def test_stalled_reader_does_not_block_other_clients(self):
        keys = {self.e.add(i)['id'] for i in range(1000)}
        with socket.socket(socket.AF_UNIX) as slow:
            slow.settimeout(5)
            slow.connect(self.e.path)
            request = b'{"op":"list","requestId":2}'
            slow.sendall((struct.pack('<I', len(request)) + request) * 80)
            # A healthy client continues to receive complete snapshots.
            self.assertEqual(self.e.ids(), keys)
            time.sleep(.5)
            received = 0
            try:
                while True:
                    chunk = slow.recv(65536)
                    if not chunk:
                        break
                    received += len(chunk)
            except ConnectionResetError:
                pass
            self.assertLess(received, 32 * 1024 * 1024)
        self.assertEqual(self.e.ids(), keys)

    def test_limits_rollback_and_retry(self):
        self.assertTrue(self.e.call('set_limits', download=12345, upload=6789)['ok'])
        with readonly(self.e.root):
            self.assertFalse(self.e.call('set_limits', download=56789)['ok'])
            self.assertEqual(self.e.call('limits')['download'], 12345)
        self.e.restart(crash=True)
        self.assertEqual(self.e.call('limits')['download'], 12345)
        self.assertTrue(self.e.call('set_limits', download=56789)['ok'])
        self.e.restart()
        self.assertEqual(self.e.call('limits')['download'], 56789)
        self.assertEqual(self.e.call('limits')['upload'], 6789)


def process_stat(e, field):
    return subprocess.check_output(['ps', '-p', str(e.process.pid), '-o', field + '='], text=True).strip()


def cpu(e):
    minutes, seconds = process_stat(e, 'time').split(':')
    return 60 * int(minutes) + float(seconds)


def benchmark(e, sizes):
    e.start()
    try:
        keys = set()
        for count in sizes:
            start = time.monotonic()
            for i in range(len(keys), count):
                keys.add(e.add(i)['id'])
            elapsed = time.monotonic() - start
            assert len(keys) == count and e.ids() == keys
            time.sleep(2)
            start = time.monotonic()
            before = cpu(e)
            time.sleep(args.seconds if count == 1000 else min(args.seconds, 4))
            idle = (cpu(e) - before) * 100 / (time.monotonic() - start)
            times = []
            for _ in range(args.samples):
                start = time.monotonic()
                assert e.ids() == keys
                times.append(1000 * (time.monotonic() - start))
            print(f'{count=} add_s={elapsed:.2f} cpu={idle:.2f}% rss_kib={process_stat(e,"rss")} '
                  f'median_ms={statistics.median(times):.2f} p95_ms={sorted(times)[math.ceil(.95 * len(times)) - 1]:.2f} max_ms={max(times):.2f}', flush=True)
        e.restart()
        assert e.ids() == keys
        print('Restart verified', len(keys), flush=True)
    finally:
        e.stop()


if __name__ == '__main__':
    if args.benchmark:
        for run in range(args.runs):
            with tempfile.TemporaryDirectory(dir='/tmp') as tmp:
                benchmark(Engine(Path(tmp)), [0, 100, 500, 1000] if not run else [1000])
    else:
        unittest.main(argv=['reliability'], verbosity=2)
