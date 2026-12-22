"""Run python3 engine/tests/transfer.py to check a live private peer across a route hint."""
import base64
import hashlib
import http.server
import os
from pathlib import Path
import re
import socket
import socketserver
import struct
import tempfile
import threading
import time
import unittest

from reliability import Engine


def encode(value):
    if isinstance(value, int):
        return b'i%de' % value
    if isinstance(value, dict):
        return b'd' + b''.join(encode(k) + encode(v) for k, v in sorted(value.items())) + b'e'
    return b'%d:' % len(value) + value


def frame(body):
    return struct.pack('>I', len(body)) + body


class Transfer(unittest.TestCase):
    def serve(self, server):
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        return server.server_address[1]

    def test_timed_seed_limits_after_restart(self):
        # Advance only the synthetic libtorrent resume counters. Never change
        # system time or wait a full day to exercise the policy boundaries.
        with tempfile.TemporaryDirectory(dir='/tmp') as directory:
            root = Path(directory)
            downloads = root / "downloads"
            downloads.mkdir()
            engine = Engine(root)
            cases = [(-60, 3610, "stopped"), (-1440, 86410, "stopped"),
                     (-1, 86410, "seeding"), (-1440, 3610, "seeding")]
            ids = []
            engine.start()
            try:
                for index, (policy, _, _) in enumerate(cases):
                    payload = b"local payload" * 100
                    name = f"test{index}.bin"
                    (downloads / name).write_bytes(payload)
                    info = {b'name': name.encode(), b'private': 1, b'piece length': 16384,
                            b'length': len(payload), b'pieces': hashlib.sha1(payload).digest()}
                    torrent = base64.b64encode(encode({b'info': info})).decode()
                    uid = engine.call('add', torrent=torrent, options={'stopped': False, 'autoManaged': False})['id']
                    ids.append(uid)
                    self.assertTrue(engine.call('set_flags', ids=[uid], seedPolicy=policy)['ok'])
                for _ in range(100):
                    rows = engine.call('list')['torrents']
                    if all(rows[i]['status'] == 'seeding' for i in ids):
                        break
                    time.sleep(.1)
                self.assertTrue(all(rows[i]['status'] == 'seeding' for i in ids))
            finally:
                engine.stop()
            for uid, (_, age, _) in zip(ids, cases):
                checkpoint = engine.resume / (uid + ".fastresume")
                data = checkpoint.read_bytes()
                for field in [b'seeding_time', b'active_time', b'finished_time']:
                    data, count = re.subn(field + b'i[0-9]+e', field + b'i%de' % age, data)
                    self.assertEqual(count, 1)
                checkpoint.write_bytes(data)
            engine.start()
            try:
                expected = [case[2] for case in cases]
                for _ in range(100):
                    rows = engine.call('list')['torrents']
                    actual = [rows[i]['status'] for i in ids]
                    if actual == expected:
                        break
                    time.sleep(.1)
                self.assertEqual(actual, expected)
                self.assertEqual(len(list(downloads.glob('*.bin'))), len(cases))
            finally:
                engine.stop()

    def test_live_route_hint(self):
        self.run_download("normal")

    def test_move_conflict_keeps_original(self):
        self.run_download("conflict")

    def test_manual_location_overrides_rule(self):
        self.run_download("manual")

    def test_interface_loss(self):
        self.run_download("binding")

    def test_allowance_pauses_and_resumes(self):
        self.run_download("allowance")

    def run_download(self, mode):
        piece = 256 * 1024
        payload = os.urandom(piece * 128)
        hashes = b''.join(hashlib.sha1(payload[i:i+piece]).digest() for i in range(0, len(payload), piece))
        info = {b'name': b'fixture.bin', b'length': len(payload), b'private': 1,
                b'piece length': piece, b'pieces': hashes}
        digest = hashlib.sha1(encode(info)).digest()
        next_info = dict(info)
        next_info[b'name'] = b'next.bin'
        next_digest = hashlib.sha1(encode(next_info)).digest()
        midpoint = threading.Event()
        resume = threading.Event()
        connections = []
        announces = []
        requests = []

        class Seed(socketserver.StreamRequestHandler):
            def handle(self):
                self.connection.settimeout(15)
                self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                hello = self.rfile.read(68)
                if hello[28:48] not in (digest, next_digest):
                    return
                connections.append(time.monotonic())
                self.wfile.write(hello[:20] + bytes(8) + hello[28:48] + b'-QA0001-' + os.urandom(12))
                self.wfile.write(frame(b'\x05' + b'\xff' * 16) + frame(b'\x01'))
                sent = 0
                while True:
                    header = self.rfile.read(4)
                    if len(header) != 4:
                        return
                    size, = struct.unpack('>I', header)
                    if size > 65536:
                        return
                    data = self.rfile.read(size)
                    if data[:1] != b'\x06' or len(data) != 13:
                        continue
                    index, offset, length = struct.unpack('>III', data[1:])
                    requests.append(time.monotonic())
                    start = index * piece + offset
                    try:
                        self.wfile.write(frame(b'\x07' + data[1:9] + payload[start:start+length]))
                    except (BrokenPipeError, ConnectionResetError):
                        if mode in ("binding", "allowance"):
                            return
                        raise
                    sent += length
                    if sent >= len(payload) // 2 and not resume.is_set():
                        midpoint.set()
                        if not resume.wait(10):
                            return

        port = self.serve(socketserver.ThreadingTCPServer(('127.0.0.1', 0), Seed))

        class Tracker(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                announces.append(time.monotonic())
                peers = socket.inet_aton('127.0.0.1') + struct.pack('>H', port)
                reply = encode({b'interval': 600, b'peers': peers})
                self.send_response(200)
                self.send_header('Content-Length', str(len(reply)))
                self.end_headers()
                self.wfile.write(reply)

        tracker = self.serve(http.server.ThreadingHTTPServer(('127.0.0.1', 0), Tracker))
        torrent = encode({b'announce': b'http://127.0.0.1:%d/announce' % tracker, b'info': info})
        tmp = tempfile.TemporaryDirectory(dir='/tmp')
        self.addCleanup(tmp.cleanup)
        engine = Engine(Path(tmp.name))
        engine.start()
        self.addCleanup(engine.stop)
        self.addCleanup(resume.set)
        def bind(name):
            self.assertTrue(engine.call('set_session_settings', settings={
                'enableDHT': False, 'enableLSD': False, 'listenInterface': name,
                'outgoingInterface': name, 'protocolMode': 'tcp'})['ok'])
        if mode in ("binding", "allowance"):
            bind("lo0")
        result = engine.call('add', torrent=base64.b64encode(torrent).decode(), options={'stopped': False})
        self.assertTrue(result['ok'])
        self.assertTrue(midpoint.wait(20), 'missing torrent payload')
        uid = result['id']
        if mode in ("binding", "allowance"):
            def progress():
                return engine.call('list')['torrents'][uid]['completedBytes']
            before = len(announces)
            if mode == "allowance":
                self.assertTrue(engine.call("protection", mode="off", hold=True)["blocked"])
            else:
                bind("utun99999")
            time.sleep(.7)
            self.assertTrue(engine.call("stats")["bindingBlocked"])
            stopped_at = progress()
            resume.set()
            # Drain pre-pause requests already buffered at the test seed.
            time.sleep(.5)
            baseline = (stopped_at, len(requests), len(announces))
            engine.call('network_changed')
            time.sleep(3)
            observed = (progress(), len(requests), len(announces))
            print('Offline (bytes, requests, announces)', baseline, observed, flush=True)
            self.assertEqual(observed, baseline)
            self.assertEqual(before, len(announces))
            self.assertGreater(baseline[0], 0)
            # Keep one slot occupied across reconnect. The new torrent must
            # start automatically when the original moves to seeding.
            self.assertTrue(engine.call('set_session_settings', settings={
                'activeDownloads': 1, 'dontCountSlowTorrents': False})['ok'])
            if mode == "allowance":
                self.assertFalse(engine.call("protection", mode="off", hold=False)["blocked"])
            else:
                bind("lo0")
            second = encode({b'announce': b'http://127.0.0.1:%d/announce' % tracker,
                             b'info': next_info})
            next_id = engine.call('add', torrent=base64.b64encode(second).decode(),
                                  options={'stopped': False})['id']
            for _ in range(250):
                if progress() == len(payload): break
                time.sleep(.1)
            print('Reconnected', progress(), len(connections), len(announces), engine.call('list')['torrents'][uid]['status'], flush=True)
            self.assertEqual(progress(), len(payload))
            self.assertGreater(len(connections), 1)
            self.assertEqual((engine.root / "downloads" / "fixture.bin").read_bytes(), payload)
            for _ in range(300):
                row = engine.call('list')['torrents'][next_id]
                if row['completedBytes'] == len(payload):
                    break
                time.sleep(.1)
            self.assertEqual(row['completedBytes'], len(payload))
            self.assertEqual((engine.root / "downloads" / "next.bin").read_bytes(), payload)
            return
        dest = engine.root / 'organized'
        dest.mkdir()
        if mode == "conflict":
            (dest / "fixture.bin").write_bytes(b"preserve")
        self.assertTrue(engine.call('set_flags', ids=[uid], folderOnFinish=str(dest), seedPolicy=200)['ok'])
        self.assertEqual(engine.call('list')['torrents'][uid]['seedPolicy'], 200)
        self.assertTrue(engine.call('set_session_settings', settings={
            'seedingRatioLimit': 0.0, 'seedingLimitAction': 'pause'})['ok'])
        for offset in [0, len(payload)-1, 10*piece, piece]:
            window = engine.call('playback', id=uid, token="live", index=0, offset=offset)
            self.assertTrue(window['ok'], window)
            have = engine.call('piece_states', id=uid)['states']
            if window['bytes']:
                for index in range(offset // piece, (offset + window['bytes'] - 1) // piece + 1):
                    self.assertTrue(have[index], (offset, window['bytes'], index))
            else:
                self.assertEqual(window['bytes'], 0)
        self.assertFalse(engine.call('playback', id=uid, token="live", index=0, offset=-1)['ok'])
        self.assertTrue(engine.call('playback', token="live", stop=True)['ok'])
        target = dest
        if mode == "manual":
            target = engine.root / "manual"
            target.mkdir()
            self.assertTrue(engine.call("set_location", ids=[uid], location=str(target))["ok"])
            for _ in range(50):
                if (target / "fixture.bin").exists():
                    break
                time.sleep(.1)
        elif mode == "conflict":
            target = engine.root / "downloads"
        self.assertTrue(engine.call('network_changed')['ok'])
        resume.set()
        for _ in range(100):
            row = engine.call('list')['torrents'][result['id']]
            if row['progress'] == 1:
                break
            time.sleep(.1)
        self.assertEqual(row['progress'], 1)
        self.assertEqual(len(connections), 1)
        for _ in range(50):
            if (target / 'fixture.bin').exists():
                break
            time.sleep(.1)
        self.assertTrue((target / 'fixture.bin').read_bytes() == payload)
        time.sleep(2)
        self.assertEqual(engine.call('list')['torrents'][uid]['status'], 'seeding')
        self.assertTrue(engine.call('set_flags', ids=[uid], seedPolicy=0)['ok'])
        for _ in range(60):
            if engine.call('list')['torrents'][uid]['status'] == 'stopped':
                break
            time.sleep(.1)
        self.assertEqual(engine.call('list')['torrents'][uid]['status'], 'stopped')
        self.assertTrue((target / 'fixture.bin').is_file())
        if mode == "manual":
            self.assertFalse((dest / "fixture.bin").exists())
        if mode == "conflict":
            self.assertEqual((dest / "fixture.bin").read_bytes(), b"preserve")


if __name__ == '__main__':
    unittest.main(argv=['transfer'], verbosity=2)
