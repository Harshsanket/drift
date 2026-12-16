"""Run python3 engine/tests/transfer.py to check a live private peer across a route hint."""
import base64
import hashlib
import http.server
import os
from pathlib import Path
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

    def test_live_route_hint(self):
        piece = 256 * 1024
        payload = os.urandom(piece * 128)
        hashes = b''.join(hashlib.sha1(payload[i:i+piece]).digest() for i in range(0, len(payload), piece))
        info = {b'name': b'fixture.bin', b'length': len(payload), b'private': 1,
                b'piece length': piece, b'pieces': hashes}
        digest = hashlib.sha1(encode(info)).digest()
        midpoint = threading.Event()
        resume = threading.Event()
        connections = []

        class Seed(socketserver.StreamRequestHandler):
            def handle(self):
                self.connection.settimeout(15)
                self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                hello = self.rfile.read(68)
                if hello[28:48] != digest:
                    return
                connections.append(time.monotonic())
                self.wfile.write(hello[:20] + bytes(8) + digest + b'-QA0001-' + os.urandom(12))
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
                    start = index * piece + offset
                    self.wfile.write(frame(b'\x07' + data[1:9] + payload[start:start+length]))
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
        result = engine.call('add', torrent=base64.b64encode(torrent).decode(), options={'stopped': False})
        self.assertTrue(result['ok'])
        self.assertTrue(midpoint.wait(20), 'missing torrent payload')
        self.assertTrue(engine.call('network_changed')['ok'])
        resume.set()
        for _ in range(100):
            row = engine.call('list')['torrents'][result['id']]
            if row['progress'] == 1:
                break
            time.sleep(.1)
        self.assertEqual(row['progress'], 1)
        self.assertEqual(len(connections), 1)
        self.assertTrue((engine.root / 'downloads' / 'fixture.bin').read_bytes() == payload)


if __name__ == '__main__':
    unittest.main(argv=['transfer'], verbosity=2)
