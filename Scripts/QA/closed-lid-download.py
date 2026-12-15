#!/usr/bin/env python3
"""Run the packaged, hidden app against a throttled local fixture.

Use --manual for the real lid test. Close the lid on AC for 30 seconds,
then unplug AC and leave it closed for 30 seconds before reopening.
The fixture and app use temporary state. Output evidence survives in --output.
"""
import argparse
import hashlib
import itertools
import http.server
import json
import os
import plistlib
import shutil
import uuid
from pathlib import Path
import re
import random
import signal
import subprocess
import tempfile
import threading
import time

parser = argparse.ArgumentParser()
parser.add_argument('app', type=Path)
parser.add_argument('--manual', action='store_true')
parser.add_argument('--kill-helper', action='store_true')
parser.add_argument('--output', type=Path, required=True)
args = parser.parse_args()
args.output.mkdir(parents=True, exist_ok=True)
payload = random.Random(330).randbytes(32 * 1024 * 1024 if args.manual else 4 * 1024 * 1024)
class Origin(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_HEAD(self):
        print('Fixture HEAD received',flush=True)
        self.send_response(200)
        self.send_header('Content-Length', str(len(payload)))
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('ETag', '"drift-lid-fixture"')
        self.end_headers()
    def do_GET(self):
        print('Fixture range GET received',flush=True)
        requested = self.headers.get('Range')
        match = re.fullmatch(r'bytes=(\d+)-(\d+)', requested or '')
        start, end = (int(match[1]), int(match[2])) if match else (0, len(payload)-1)
        self.send_response(206 if match else 200)
        self.send_header('Content-Length', str(end-start+1))
        if match: self.send_header('Content-Range', f'bytes {start}-{end}/{len(payload)}')
        self.send_header('ETag', '"drift-lid-fixture"')
        self.end_headers()
        try:
            for offset in range(start, end+1, 32768):
                self.wfile.write(payload[offset:min(offset+32768,end+1)])
                self.wfile.flush()
                time.sleep(.125)
        except (BrokenPipeError, ConnectionResetError): pass

def lid_samples(text):
    pattern = r'\[lid-qa\] battery=(true|false) time=([\d.]+) bytes=(\d+) status=(\w+) closed=(true|false) protected=(true|false)'
    return [dict(battery=m[0]=='true',time=float(m[1]),bytes=int(m[2]),status=m[3],closed=m[4]=='true',protected=m[5]=='true') for m in re.findall(pattern,text)]

def verify_closed_progress(samples):
    # Check the entire closed interval, including power transitions. Comparing
    # filtered AC timestamps across a battery interval creates a false gap.
    intervals = [list(rows) for closed, rows in itertools.groupby(samples, key=lambda x: x['closed']) if closed]
    assert intervals, 'lid did not close'
    closed = max(intervals, key=len)
    assert all(x['protected'] for x in closed), 'lost protection while closed'
    assert all(b['time'] - a['time'] < 6 for a, b in zip(closed, closed[1:])), 'sampling gap while closed'
    segments = [(battery, list(rows)) for battery, rows in itertools.groupby(closed, key=lambda x: x['battery'])]
    for battery in (False, True):
        rows = max((rows for mode, rows in segments if mode == battery), key=len, default=[])
        assert len(rows) >= 20 and rows[-1]['time'] - rows[0]['time'] >= 20, f'need 20+ seconds closed on {"battery" if battery else "AC"}'
        delta = rows[-1]['bytes'] - rows[0]['bytes']
        assert delta > 0, 'no byte progress with lid closed'
        print('battery=', battery, 'seconds=', rows[-1]['time'] - rows[0]['time'], 'bytes=', delta)


with tempfile.TemporaryDirectory(prefix='drift-lid-qa-', dir='/private/tmp') as scratch, http.server.ThreadingHTTPServer(('127.0.0.1',0), Origin) as server:
    root = Path(scratch)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    env = dict(os.environ, HOME=scratch, CFFIXED_USER_HOME=scratch, TMPDIR=scratch+'/')
    # CFPreferences can inherit an existing app domain despite HOME overrides.
    # Use a separate bundle ID so tests never alter normal Drift preferences.
    app = root/'DriftQA.app'
    shutil.copytree(args.app.resolve(),app,symlinks=True)
    info_path=app/'Contents/Info.plist'
    info=plistlib.loads(info_path.read_bytes())
    info['CFBundleIdentifier']='com.harshsanket.drift.qa.'+uuid.uuid4().hex
    info_path.write_bytes(plistlib.dumps(info))
    for name in ('IntegrityManifest.json','IntegrityManifest.json.sig'):
        (app/'Contents/Resources'/name).unlink(missing_ok=True)
    entitlements=root/'qa-entitlements.plist'
    entitlements.write_bytes(plistlib.dumps({'com.apple.security.cs.disable-library-validation':True}))
    subprocess.run(['codesign','--force','--options','runtime','--entitlements',str(entitlements),'--sign','-',str(app)],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)

    version = subprocess.check_output(['plutil','-extract','CFBundleVersion','raw',str(app/'Contents/Info.plist')],text=True).strip()
    url = f'http://127.0.0.1:{server.server_port}/lid-fixture.bin'
    original = Path.home()/'Library/Application Support/Drift'
    policy = f'(version 1)(allow default)(deny file-read* file-write* (subpath "{original}"))'
    command = ['sandbox-exec','-p',policy,str(app/'Contents/MacOS/Drift'),'-launch.welcomeComplete','YES','-launch.lastBuild',version,'-legacy.qbCredentialCleanupDone','YES','-update.auto','NO','-SUEnableAutomaticChecks','NO','-notifications.completion','NO','-ApplePersistenceIgnoreState','YES','--probe-log','--test-lid-download',url,'--test-lid-directory',scratch]
    with (args.output/'app.log').open('w') as log:
        process = subprocess.Popen(command, env=env, stdout=log, stderr=log, start_new_session=True)
        samples = []
        try:
            deadline = time.monotonic()+180
            prompted = False
            while time.monotonic()<deadline:
                path = root/'drift-probe.log'
                if path.exists():
                    text = path.read_text(errors='replace')
                    samples = lid_samples(text)
                    if not prompted and any(x['protected'] for x in samples):
                        print('READY: hidden app is downloading with closed-lid protection active.',flush=True)
                        if args.kill_helper:
                            children = subprocess.check_output(['ps','-axo','pid=,ppid=,comm='],text=True)
                            helper_pids = [int(line.split()[0]) for line in children.splitlines() if len(line.split())>=3 and int(line.split()[1])==process.pid and line.split()[-1].endswith('/drift-power-helper')]
                            assert len(helper_pids)==1, helper_pids
                            os.kill(helper_pids[0], signal.SIGKILL)
                            print('Injected helper SIGKILL.',flush=True)
                        if args.manual: print('Close lid for 30 seconds on AC, unplug AC for another 30 seconds, then reopen.',flush=True)
                        prompted = True
                    if samples and samples[-1]['status'] in ('done','failed','paused'): break
                if process.poll() is not None: raise RuntimeError(f'app exited before fixture finished, code {process.returncode}')
                time.sleep(1)
            if path.exists(): (args.output/'probe.log').write_bytes(path.read_bytes())
            target = root/'lid-fixture.bin'
            assert samples and samples[-1]['status']=='done', 'download did not finish'
            assert target.exists() and hashlib.sha256(target.read_bytes()).digest()==hashlib.sha256(payload).digest(), 'file digest mismatch'
            assert any(x['protected'] for x in samples), 'closed-lid helper never became active'
            if args.kill_helper:
                assert '[power] lid recovery status=0' in text, 'helper crash recovery did not restore sleep'
                assert 'protected=true' in text.split('[power] lid recovery status=0',1)[1], 'protection did not recover'
            if args.manual:
                verify_closed_progress(samples)
                print('PASS: real closed-lid progress on AC and battery, matching SHA-256.',flush=True)
            else: print('PASS: hidden-app transfer, live helper and matching SHA-256. Physical lid test still required.',flush=True)
            (args.output/'result.json').write_text(json.dumps(dict(physical=args.manual,samples=samples,sha256=hashlib.sha256(payload).hexdigest()),indent=2))
        finally:
            process.terminate()
            try: process.wait(timeout=10)
            except subprocess.TimeoutExpired: os.killpg(process.pid,signal.SIGKILL);process.wait()
            time.sleep(2)
            subprocess.run(['defaults','delete',info['CFBundleIdentifier']],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
