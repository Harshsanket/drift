"""Run after swift build --build-tests. Only synthetic data and loopback traffic."""
import http.server, os, re, subprocess, tempfile, threading, time
payload = bytes(range(251)) * 33422
class Origin(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def do_HEAD(self):
        self.send_response(200)
        self.send_header('Content-Length',str(len(payload)))
        self.send_header('ETag','"fixture"')
        if self.path != '/single': self.send_header('Accept-Ranges','bytes')
        self.end_headers()
    def do_GET(self):
        if self.path == '/single':
            self.do_HEAD()
            try: self.wfile.write(payload)
            except (BrokenPipeError,ConnectionResetError): pass
            return
        a,b=map(int,re.findall('[0-9]+',self.headers['Range']))
        # Break the first range repeatedly, after HEAD succeeded.
        if self.path == '/reconnect' and a == 0 and getattr(self.server, 'drops', 0) < 4:
            self.server.drops = getattr(self.server, 'drops', 0) + 1
            self.close_connection = True
            return
        if self.path.startswith('/retry') and not hasattr(self.server,self.path):
            setattr(self.server,self.path,True)
            self.send_error(503)
            return
        if self.path.startswith('/menu-test'): time.sleep(.25)
        if self.path == '/pause': time.sleep(.025)
        self.send_response(206)
        if self.path == '/invalid': a += 1; b += 1
        self.send_header('Content-Range', f'bytes {a}-{b}/{len(payload)}')
        self.send_header('Content-Length',str(b-a+1))
        self.send_header('ETag','"fixture"')
        self.end_headers()
        try: self.wfile.write(payload[a:b+1])
        except (BrokenPipeError,ConnectionResetError): pass
with http.server.ThreadingHTTPServer(('127.0.0.1',0),Origin) as server, tempfile.TemporaryDirectory() as root:
    threading.Thread(target=server.serve_forever,daemon=True).start()
    env=dict(os.environ, HOME=root,CFFIXED_USER_HOME=root,TMPDIR=root+'/',DRIFT_QA_PORT=str(server.server_port))
    subprocess.run(['swift','test','--configuration',os.environ.get('DRIFT_QA_CONFIGURATION','debug'),'--disable-sandbox','--skip-build','--filter','boosterLoopback'],env=env,check=True)
