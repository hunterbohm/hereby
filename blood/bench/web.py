"""Has the Blood helpers' `selftest` send requests to a server made here, and checks what the server saw and what was made of
its answers. `web.py` says how many went as they should."""
import json, os, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HELPERS = str(Path(__file__).resolve().parents[1] / 'build/hereby-helpers')
KEY, seen, connections = 'Bearer made-up "key" with \\ and é', [], []


class Server(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def log_message(self, *_): pass
    def setup(self): super().setup(); connections.append(self.client_address)
    def answer(self):
        body = self.rfile.read(int(self.headers.get('content-length') or 0))
        seen.append((self.command, self.path, self.headers.get('authorization'), body))
        ps = subprocess.run(['ps', '-eo', 'args'], capture_output=True, text=True).stdout if self.path == '/ps' else ''
        said = json.dumps({'leaked': 'made-up' in ps}).encode() if ps else body or b'nothing'
        if self.path == '/slow': time.sleep(3)
        if self.path == '/drop': self.close_connection = True; return
        if self.path == '/cut':
            self.send_response(200); self.send_header('content-length', '1000'); self.end_headers(); self.wfile.write(b'part'); self.close_connection = True; return
        if self.path == '/chunks':
            self.send_response(200); self.send_header('content-type', 'text/event-stream'); self.send_header('transfer-encoding', 'chunked'); self.end_headers()
            for i in range(5): self.wfile.write(b'7\r\ndata %d\n\r\n' % i); self.wfile.flush(); time.sleep(.05)
            self.wfile.write(b'0\r\n\r\n'); return
        if self.path == '/none': self.send_response(204); self.send_header('content-type', 'x/y'); self.end_headers(); return
        self.send_response(int(self.path[1:]) if self.path[1:].isdigit() else 200)
        self.send_header('Content-Type', 'text/plain'); self.send_header('content-length', str(len(said))); self.end_headers(); self.wfile.write(said)
    do_GET = do_POST = do_PUT = do_DELETE = do_PATCH = answer


server = ThreadingHTTPServer(('127.0.0.1', 0), Server)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f'http://127.0.0.1:{server.server_port}'
big = json.dumps({'text': 'é"\\\n' * 300_000})
rows = []
def want(path, method='GET', body='', timeout=8000, **answer):
    if 'down' not in answer: answer = {'status': 200, 'type': 'text/plain', 'said': body or 'nothing', **answer}
    rows.append({'url': path if '//' in path else base + path, 'method': method, 'headers': {'Authorization': KEY, 'X-Two': 'a: b'}, 'body': body, 'timeout_ms': timeout, **answer})
want('/ok'); want('/ok', 'POST', '{"a": 1}'); want('/ok', 'PUT', big); want('/ok', 'DELETE'); want('/404', 'PATCH', '@not-a-file', status=404); want('/500', status=500)
want('/ps', said='{"leaked": false}'); want('/chunks', type='text/event-stream', said=''.join(f'data {i}\n' for i in range(5))); want('/none', status=204, type='x/y', said='')
want('/a[1]{b}?q=x&y=%20z'); want('/drop', 'POST', '{"join": 1}', down='connect'); want('/ok'); want('/slow', timeout=400, down='timeout'); want('/cut', down='cut'); want('http://127.0.0.1:9/', down='connect'); want('http://no-such-host.invalid/', down='connect')
with tempfile.NamedTemporaryFile('w', suffix='.jsonl') as f:
    f.write(''.join(json.dumps(r, ensure_ascii=False) + '\n' for r in rows)); f.flush()
    r = subprocess.run([HELPERS, 'selftest', f.name], capture_output=True, text=True, timeout=60)
print(r.stderr[:3000].strip())
failed = r.returncode
right = all(a == KEY.encode().decode('latin-1') for _, _, a, _ in seen) and (('PUT', '/ok') in [(m, p) for m, p, _, _ in seen]) and '/a[1]{b}?q=x&y=%20z' in [p for _, p, _, _ in seen]
print('the server saw each key, method and path as sent' if right else f'WRONG at the server: {[s[:3] for s in seen]}')
# A connection is kept for the next request (from libcurl 7.80 on), and one that turns out to be dead does not get its request sent twice.
once, kept = [p for _, p, _, _ in seen].count('/drop') == 1, len(connections) <= 5
print(f'{len(seen)} requests on {len(connections)} connections' + ('' if kept else ', WRONG: they were not kept') + ('' if once else ', WRONG: a request was sent again'))
# A question with no live call to ask about ends while libcurl is still being loaded, and must not crash as it does.
with tempfile.TemporaryDirectory() as home:
    (Path(home) / 'root').mkdir()
    ask = json.dumps({'kind': 'ask', 'question': 'What now?', 'lines': [{'ch': 'them', 'text': 'It is 40.', 'ts0': '2026-10-13T10:00:00-05:00', 'ts1': '2026-10-13T10:00:02-05:00'}]})
    ended = [subprocess.run([HELPERS, 'quick'], input=ask, capture_output=True, text=True, env={'HOME': home, 'LML_ROOT': f'{home}/root', 'PATH': os.environ['PATH']}) for _ in range(200)]
early = [r for r in ended if r.returncode < 0 or r.stderr]
if early: print(f'WRONG: {len(early)} of {len(ended)} questions crashed as they ended: {early[0].stderr[:300]}')
sys.exit(failed or bool(early) or not (right and once and kept))
