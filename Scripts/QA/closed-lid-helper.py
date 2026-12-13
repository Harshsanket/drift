#!/usr/bin/env python3
"""Exercise the real, unprivileged lid lease. Requires an open laptop lid.

This checks protocol and restoration API results. A real lid-close download
must also pass Scripts/QA/closed-lid-download.py before release.
"""
import argparse
import os
import pathlib
import select
import signal
import subprocess
import time

parser = argparse.ArgumentParser()
parser.add_argument('helper', type=pathlib.Path)
args = parser.parse_args()
helper = str(args.helper.resolve())

def line(p, timeout=5):
    assert select.select([p.stdout], [], [], timeout)[0], 'helper response timeout'
    return p.stdout.readline().decode().strip()

def start():
    p = subprocess.Popen([helper, '--lease'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert line(p) == 'READY'
    return p

for mode in ['eof', 'signal', 'timeout', 'invalid']:
    p = start()
    try:
        if mode == 'eof': p.stdin.close()
        if mode == 'signal': p.send_signal(signal.SIGTERM)
        if mode == 'invalid': p.stdin.write(b'X'); p.stdin.flush()
        assert line(p, 18) == 'RESTORED', mode
        assert p.wait(timeout=5) == 0, mode
        print(mode, 'restored', flush=True)
    finally:
        if p.poll() is None:
            p.stdin.close()
            p.wait(timeout=18)
p = start()
try:
    duplicate = subprocess.run([helper, '--lease'], input=b'K', capture_output=True, timeout=5)
    assert duplicate.returncode == 73, duplicate.returncode
    for _ in range(4):
        p.stdin.write(b'K'); p.stdin.flush(); time.sleep(1)
        assert p.poll() is None
finally:
    p.stdin.close()
    assert line(p) == 'RESTORED'
    assert p.wait(timeout=5) == 0
print('heartbeats and exclusive ownership passed', flush=True)
# An intermediate app process is SIGKILLed. The independent helper must undo
# the kernel flag on pipe EOF, even though the app cannot run cleanup code.
script = '''import subprocess,sys,time
p=subprocess.Popen([sys.argv[1],'--lease'],stdin=subprocess.PIPE,stdout=sys.stdout)
while True: p.stdin.write(b'K'); p.stdin.flush(); time.sleep(1)
'''
owner = subprocess.Popen(['python3', '-c', script, helper], stdout=subprocess.PIPE)
assert line(owner) == 'READY'
owner.kill(); owner.wait(timeout=5)
assert line(owner) == 'RESTORED'
print('app SIGKILL restored normal lid sleep', flush=True)

p = start()
p.kill(); p.wait(timeout=5)
assert subprocess.run([helper, '--restore'], timeout=5).returncode == 0
print('explicit restoration after helper SIGKILL passed', flush=True)
