"""`meeting-bot` in Python and `hereby-helpers bot` on made-up calls, each against a made-up bot service of its own, a made-up
calendar, `hermes`, `ffmpeg` and `hereby-import`, in folders of their own, on a clock that only moves when they sleep (clock.c,
so Linux only). No real service, account or meeting is reached.
`parity N [SEED]` plays N random stories, a run of commands with things happening to the calls in between, and after each command
compares the exit status, the output, the files with their modes, every request, every message to the owner and every process it
started of itself. `boards N [SEED]` does the same for calls with a whiteboard: requests by text and a call's whiteboard process,
with a made-up model (brain.py has the many kinds of request, and pictures). `args N [SEED]` compares how N random command lines are read (with Python
3.12: later ones wrap the first help text otherwise), and `speed N` times each command.
BENCH_DIR names the folder to work in."""
import base64, hashlib, json, os, random, re, shutil, statistics, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MINI, BUILT = HERE.parent / 'mini', str(HERE / 'build/hereby-helpers')
KEY = 'made-up-key-0123'
START = datetime.fromisoformat('2026-10-13T10:00:00-05:00')
MEET, ZOOM = 'https://meet.google.com/abc-defg-hij', 'https://acme.zoom.us/j/84262542688?pwd=abc.1'
LINKS = [MEET, MEET, ZOOM, 'https://meet.google.com/xyz-abcd-efg?authuser=1', 'https://us05web.zoom.us/j/84262542688', 'https://zoom.us/w/123456789', 'https://teams.microsoft.com/l/1', '', None]
PNG = base64.b64encode(b'\x89PNG made up \x00\xff').decode()


class Service:
    """The bot service's API, with ids that count up so both sides get the same ones."""

    def __init__(self):
        self.bots, self.rooms, self.calls, self.fails, self.later, self.statuses, self.now = {}, {}, [], [], [], 0, START
        # What people ask of the board in the call, and what ends the call after it.
        self.events, self.hang_up, self.busy_at = [], lambda: None, 0
        self.lock, owner = threading.RLock(), self

        class Handler(BaseHTTPRequestHandler):
            # As the real service: connections stay open, and what is written goes at once.
            protocol_version, disable_nagle_algorithm = 'HTTP/1.1', True
            def log_message(self, *_): pass
            def reply(self, status, value=None, raw=None, headers=(), short=0):
                body = raw if raw is not None else json.dumps(value).encode()
                self.send_response(status)
                for name, header in headers: self.send_header(name, header)
                self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body[:len(body) - short])
                if short: self.close_connection = True
            def cut(self, body, headers, short):
                """All but the end of an answer in chunks, as the Worker streams audio. (Cut off a stated length, Python 3.12 takes the part for the whole.)"""
                self.send_response(200)
                for name, header in headers: self.send_header(name, header)
                self.send_header('Transfer-Encoding', 'chunked'); self.end_headers()
                self.close_connection = True
                part = body[:len(body) - short]
                self.wfile.write(f'{len(part):x}\r\n'.encode() + part + b'\r\n')
            def do(self):
                raw = self.rfile.read(int(self.headers.get('Content-Length') or 0))
                owner.busy_at = time.monotonic()
                if '/events?' in self.path: return self.listen()
                # curl names itself to the model and says "*/*" to the board room, where Python says nothing: the same request.
                curls = self.path.startswith(('/rooms/', '/model/'))
                with owner.lock:
                    owner.calls.append([self.command, self.path, json.loads(raw) if raw else None, self.headers.get('Authorization') == f'Bearer {KEY}',
                                        *(None if curls and str(self.headers.get(name)).startswith(('*/*', 'curl/')) else self.headers.get(name) for name in ('Accept', 'User-Agent', 'Content-Type'))])
                    owner.route(self, self.command, self.path, json.loads(raw) if raw else None)
            def listen(self):
                """The room's events, each once what the last one started is over, then the end of the call."""
                with owner.lock: owner.calls.append([self.command, self.path, None, self.headers.get('Authorization') == f'Bearer {KEY}', self.headers.get('Accept'), self.headers.get('User-Agent'), None])
                self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.send_header('Connection', 'close'); self.end_headers()
                for e in owner.events:
                    self.wfile.write(f'data: {json.dumps(e, ensure_ascii=False)}\n\n'.encode()); self.wfile.flush()
                    owner.busy_at = time.monotonic()
                    while time.monotonic() - owner.busy_at < 1: time.sleep(.02)
                owner.hang_up(); self.wfile.write(b': ping\n\n')
            do_GET = do_POST = do_DELETE = do
        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.base = f'http://127.0.0.1:{self.server.server_port}'
        threading.Thread(target=self.server.serve_forever, kwargs={'poll_interval': .01}, daemon=True).start()

    def route(self, h, method, path, body):
        for i, (what, status, said) in enumerate(self.fails):
            if re.search(what, f'{method} {path}'):
                del self.fails[i]
                if status == 'cut': return h.reply(200, raw=b'{"state": "in_call", "a": "' + b'x' * 50, short=20)
                return h.reply(status, raw=said.encode())
        if path == '/model/v1/messages': return h.reply(200, raw=model_says(body).encode())
        if (method, path) == ('POST', '/bots'):
            n = len(self.rooms) + 1
            bot_id, token = f'{n:08x}-0000-4000-8000-{n:012x}', f'{n:032x}'
            self.bots[bot_id] = {'state': 'joining', 'error': None, 'changes': [self.change('joining')], 'chat': [], 'heard': [], 'audio': b'', 'token': token}
            self.rooms[token] = {'boards': [], 'current': None, 'seq': 0, 'presenting': False, 'present_error': None, 'closed': False, 'link': 1}
            rooms = {} if n % 5 == 0 else {'board_token': token, 'board_url': f'https://bots.test/b/{token}'}
            return h.reply(201, {'id': bot_id, **rooms})
        room = re.fullmatch(r'/rooms/([0-9a-f]{32})/(state|close|link|send)', path)
        if room:
            r = self.rooms[room[1]]
            if room[2] == 'state': return h.reply(200, {k: r[k] for k in ('boards', 'current', 'last', 'seq', 'presenting', 'present_error') if k in r})
            if room[2] == 'close': r['closed'] = True; return h.reply(200, {'ok': True})
            if room[2] == 'send':
                r['seq'] += 1
                return h.reply(200, {'results': [self.change_board(r, m) for m in body['msgs']], 'seq': r['seq'], 'current': r['current']})
            if r['closed']: return h.reply(409, {'error': 'the call is over'})
            if body['mode'] != 'view': r['link'] += 1
            return h.reply(200, {'off': {'board_url': None}, 'new': {'board_url': f'https://bots.test/b/#edit-{r["link"]}'}, 'view': {'view_url': f'https://bots.test/b/#watch-{r["link"]}'}}[body['mode']])
        m = re.fullmatch(r'/bots/([0-9a-f-]{36})(/status|/chat|/leave|/audio|/board/export|/board/final)?(?:\?n=(\d+)|\?from=(\d+))?', path)
        bot = self.bots.get(m[1]) if m else None
        if bot is None: return h.reply(404, {'error': 'not found'})
        what = f'{method} {m[2]}'
        if method == 'DELETE': del self.bots[m[1]]; return h.reply(200, {'ok': True})
        if what == 'GET /status':
            self.pass_on()
            if m[1] not in self.bots: return h.reply(404, {'error': 'not found'})
            return h.reply(200, {'state': bot['state'], 'error': bot['error'], 'changes': bot['changes'], 'audio_bytes': len(bot['audio']), 'chat': bot['chat'], 'heard': bot['heard'],
                                 **{k: bot[k] for k in ('voice', 'near_misses', 'recording', 'recording_error', 'recording_stopped_at', 'notice') if k in bot}})
        if what == 'POST /leave': self.move(bot, 'ended'); return h.reply(200, {'ok': True})
        if what == 'POST /chat': return h.reply(200, {'ok': True})
        if what == 'GET /board/export':
            boards, n = self.rooms[bot['token']]['boards'], int(m[3])
            return h.reply(200, {'png': PNG, 'scene': '{"type": "excalidraw"}', 'board': boards[n - 1]}) if n <= len(boards) else h.reply(404, {'error': f'there is no board {n}'})
        if what == 'GET /board/final': return h.reply(200, {'boards': bot.get('final', [])})
        if what == 'GET /audio':
            if bot.get('whole'): return h.reply(200, raw=bot['audio'])
            start = min(len(bot['audio']), int(m[4] or 0))
            short = bot.pop('short', 0)
            rest, headers = bot['audio'][start:], [('x-audio-from', str(start + bot.pop('off', 0)))]
            return h.cut(rest, headers, short) if short and len(rest) > short else h.reply(200, raw=rest, headers=headers)
        h.reply(404, {'error': 'not found'})

    def change_board(self, r, msg):
        """What the room does with one message, near enough for a run of requests to build on each other."""
        boards, t, n = r['boards'], msg['t'], msg.get('n')
        if t in ('caption', 'link'): return {'ok': True}
        if t in ('undo', 'recap') and not boards: return {'ok': False, 'error': 'There is nothing to undo.'}
        if t == 'undo':
            if len(boards) > 1: boards.pop()
            r['current'] = len(boards); return {'ok': True, 'current': len(boards), 'changed': [len(boards)], 'boards': len(boards)}
        if t == 'stop': r.update(last=r['current'], current=None, presenting=False); return {'ok': True}
        if t in ('new', 'recap'):
            boards.append(json.loads(json.dumps(msg.get('board') or {'v': 2, 'title': t.title(), 'blocks': []}))); r.update(current=len(boards), last=len(boards), presenting=True)
            return {'ok': True, 'n': len(boards), 'text': 'Recap. Done.'}
        if not n or n > len(boards): return {'ok': False, 'error': f'there is no board {n}'}
        r.update(current=n, last=n)
        if t == 'set': boards[n - 1] = msg['board']
        if t != 'op': return {'ok': True}
        op = msg['op']; blocks = boards[n - 1].setdefault('blocks', [])
        if op['op'] == 'title': boards[n - 1]['title'] = op['text']
        if op['op'] == 'block': blocks.append({k: v for k, v in op.items() if k != 'op'} | {'items': []})
        if op['op'] == 'item':
            found = next((b for b in blocks if b.get('id') == op.get('block')), None)
            if not found: return {'ok': False, 'error': f'there is no block {op.get("block")}'}
            found['items'].append({k: v for k, v in op.items() if k not in ('op', 'block')})
        return {'ok': True, 'what': f'Did the {op["op"]}', 'block': op.get('title')}

    def pass_on(self):
        """What happens while the follower watches: one thing at each second look, and in the end every call is over."""
        self.statuses += 1
        if self.later and self.statuses % 2 == 0: self.later.pop(0)(self)
        if self.statuses > 24:
            for bot in self.bots.values():
                if bot['state'] not in ('ended', 'failed'): self.move(bot, 'ended')

    def change(self, state, error=None):
        return {'state': state, 'error': error, 'at': (self.now + timedelta(seconds=30)).astimezone(tz=datetime.fromisoformat('2026-01-01T00:00:00+00:00').tzinfo).isoformat(timespec='milliseconds').replace('+00:00', 'Z')}
    def move(self, bot, state, error=None): bot.update(state=state, error=error); bot['changes'].append(self.change(state, error))
    def nth(self, i): return list(self.bots.values())[i % len(self.bots)] if self.bots else {'chat': [], 'heard': [], 'changes': [], 'audio': b'', 'token': None}


EDITS = [[('block', {'id': 'n1', 'type': 'list', 'title': 'Risks “é”'}), ('item', {'id': 'x1', 'block': 'n1', 'text': 'One designer', 'owner': 'Kim'})], [('item', {'id': 'x2', 'block': 'a', 'text': 'Ship it'})],
         [('title', {'text': 'Launch'})], [('item', {'id': 'x3', 'block': 'nowhere', 'text': 'Lost'})], []]
def edits_for(asked): return EDITS[hashlib.sha256(asked.encode()).digest()[0] % len(EDITS)]
def model_says(body):
    """The model's answer to a request, as its event stream."""
    said = []
    for i, (name, given) in enumerate(edits_for(body['messages'][0]['content'])):
        text = json.dumps(given)
        said += [{'type': 'content_block_start', 'index': i, 'content_block': {'type': 'tool_use', 'name': name, 'input': {}}},
                 *({'type': 'content_block_delta', 'index': i, 'delta': {'type': 'input_json_delta', 'partial_json': part}} for part in (text[:9], text[9:])), {'type': 'content_block_stop', 'index': i}]
    return ''.join(f'data: {json.dumps(e)}\n\n' for e in said)


# What people ask of a whiteboard.
ASKED = ['start a whiteboard', 'Hermes, start a retro for the launch', 'add a risk: one designer', 'add that Kim ships it on Friday', 'undo', 'Hermes, undo that', 'recap', 'stop sharing', 'show board 1', 'show board 9', 'start another whiteboard',
         'new board for hiring', 'call this Launch plan', 'group these by owner', 'what the f---', '  ', 'start an agenda with pricing and hiring', 'add a goal: 40 customers “é”']
# What people say in a call.
SAID = ['Hermes, what did we decide about the budget?', 'notetaker what is the plan for Kim', 'hello all', 'Hermes', 'Hermes, start a whiteboard', 'Hermes, add pricing to the board',
        'the hermes repo is down', 'Hermes: when is the launch in October?', 'what the f--- hermes', 'Hermes, undo that', 'I texted you the answer.', 'NOTETAKER, who owns the invoice?', 'Hermès, ça va? “ok”', '  ']
WHO = ['Dana', 'Dana', 'Dana Whitfield', 'dana (Guest)', 'Alex', 'Hermes Notetaker', 'Dana', '']
ERRORS = [None, 'denied', 'waiting_room_timeout', 'browser_stuck', 'bot_blocked', 'something else']
BOARDS = [{'v': 2, 'title': 'Plan', 'blocks': [{'id': 'a', 'type': 'list', 'title': 'To do', 'kind': 'actions', 'items': [{'id': '1', 'text': 'Send it', 'owner': 'Kim', 'due': 'Friday'}, {'id': '2', 'text': 'Call'}]}]},
          {'v': 2, 'title': 'Flow “é”', 'blocks': [{'id': 'b', 'type': 'list', 'title': 'Decisions', 'kind': 'decisions', 'items': [{'id': '3', 'text': 'Go'}]}]}, {'v': 2, 'title': '', 'blocks': []}]


def happening(rng):
    """Something that happens to a call, or to the service, as a function of the service."""
    i, k = rng.randrange(3), rng.randrange(21)
    text, who, mid = rng.choice(SAID), rng.choice(WHO), rng.randrange(6)
    if k < 4:
        size = rng.choice([0, 500, 4000, 9000, 9000, 200_000])
        def go(s):
            b = s.nth(i); s.move(b, 'in_call'); b['audio'] = b'o' * size
        return go
    if k < 5: return lambda s: s.move(s.nth(i), 'waiting_room')
    if k < 8:
        state, error = rng.choice([('ended', None), ('ended', None), ('failed', rng.choice(ERRORS))])
        return lambda s: s.move(s.nth(i), state, error)
    if k < 11: return lambda s: s.nth(i)['chat'].append({'id': f'm{mid}', 'sender': who, 'text': text, 'at': s.change('x')['at']})
    if k < 13:
        direct = rng.random() < .6
        return lambda s: s.nth(i)['heard'].append({'id': f'v{mid}', 'text': text, 'direct': direct, 'at': s.change('x')['at']})
    if k == 13:
        voice = {'state': rng.choice(['on', 'on', 'failed', 'capped', 'off']), 'streamed_seconds': rng.randrange(9000), **({'error': 'no line'} if rng.random() < .5 else {})}
        return lambda s: s.nth(i).update(voice=voice)
    if k == 14:
        notice = {'state': rng.choice(['posted', 'posted', 'failed', 'waiting']), 'tries': 1, 'error': None}
        return lambda s: s.nth(i).update(notice={**notice, 'at': s.change('x')['at'], 'more': 1})
    if k == 15:
        stopped = {'recording': 'stopped', **({'recording_error': 'the recorder exited (1)'} if rng.random() < .5 else {})}
        timed = rng.random() < .7
        return lambda s: s.nth(i).update(**stopped, **({'recording_stopped_at': s.change('x')['at']} if timed else {}))
    if k == 16: return lambda s: s.nth(i).update(near_misses=[{'id': f'n{mid}', 'text': text, 'at': None, **({'started': True} if mid % 2 else {})}, {'id': None, 'text': 'x'}])
    if k == 17:
        more, whole, short, off = rng.choice([100, 5000]), rng.random() < .15, rng.choice([0, 0, 40]), rng.choice([0, 0, 0, 7])
        return lambda s: (b := s.nth(i)).update(audio=b['audio'] + b'p' * more, whole=whole, **({'short': short} if short else {}), **({'off': off} if off else {}))
    if k == 18:
        boards = rng.sample(BOARDS, rng.randrange(1, 4)); drawn = rng.sample(range(1, 4), rng.randrange(3)); older = rng.random() < .4
        def draw(s):
            b = s.nth(i)
            if b['token']: s.rooms[b['token']].update(boards=boards, seq=len(boards) + 3, current=1)
            b['final'] = [{'n': n, 'png': PNG, 'scene': '{"type": "excalidraw"}', 'board': {**boards[n - 1], **({'title': 'Older'} if older else {})}} for n in drawn if n <= len(boards)] + ([{'n': 1, 'png': '', 'board': {}}] if older else [])
        return draw
    if k == 19:
        odd = rng.choice(['idle', 'signing_in', 'asleep'])
        return lambda s: s.nth(i).update(state=odd)
    fail = (rng.choice(['POST /bots$', 'GET .*/status', '/chat', 'DELETE', '/audio', '/leave', '/board/final', '/state', '/close', '/link']),
            rng.choice([404, 409, 500, 503, 502, 'cut']), rng.choice(['{"error": "bot did not start: 500"}', f'{{"error": "bad key {KEY}"}}', 'plain é words ' + 'x' * 400, '', '[1]', '{"error": null}']))
    times = rng.choice([1, 1, 3])
    return lambda s: s.fails.extend([fail] * times)


def event(rng, n):
    start = START + timedelta(minutes=rng.choice([0, 0, 0, 30, 5, 1500]))
    return {'key': f'cal-{n}', 'event_id': rng.choice([f'evt-{n}', f'evt-{n}', None]), 'start': start.isoformat(), 'end': (start + timedelta(minutes=rng.choice([30, 60]))).isoformat(),
            'meeting_url': rng.choice(LINKS), 'title': rng.choice(['Budget review', 'Weekly “sync”', '', None]) if n else 'Budget review'}


COLLECTOR = '''import json, os
from datetime import datetime
from pathlib import Path
ACCOUNTS = ['x']
def collect_events(minutes):
    Path(os.environ['FAKE'], 'calendar-asked').open('a').write(f'{minutes}\\n')
    found = json.loads(Path(os.environ['FAKE'], 'calendar.json').read_text())
    if found == 'down': raise OSError('the calendar is down')
    events = [{'id': e['event_id'], 'key': e['key'], 'summary': e['title'], 'start': e['start'], 'end': e['end'], 'hangoutLink': e['meeting_url']} for e in found['events']]
    return events, {'ok': found['ok'], 'status': 'ok' if found['ok'] else 'partial'}
def normalize_attendees(raw): return []
def event_key(raw, start): return raw['key']
def parse_event_dt(value): return datetime.fromisoformat(value) if value else None
def extract_terms(*a): return []
def collect_gmail_context(*a): return []
'''
HERMES = '''#!/bin/sh
echo "$*" | sed 's/query-[^ ]*/QUERY/g' >> "$FAKE/hermes"
case "$1" in
send) cat >> "$FAKE/hermes"; echo >> "$FAKE/hermes"; exit "$(cat "$FAKE/send-code")" ;;
chat) echo 'Session: 20261024_034039_4487c4' >&2
    [ ! -f "$FAKE/chat-says" ] || { python3 -c 'import json, sys; print(json.dumps({"type": "result", "text": open(sys.argv[1]).read()}))' "$FAKE/chat-says"; exit 0; }
    echo '{"type": "result", "text": "The budget is $70,000 (Budget review, Oct 6).\\n\\nMore."}' ;;
sessions) [ "$2" = list ] && echo '[]' ;;
esac
exit 0
'''
FFMPEG = '''#!/bin/sh
echo "$*" >> "$FAKE/ffmpeg"
for to; do :; done
while [ "$1" != -i ]; do shift; done
case "$(cat "$FAKE/ffmpeg-does")" in
fails) echo part > "$to"; echo first >&2; echo "the file is broken" >&2; exit 1 ;;
quiet) exit 3 ;;
nothing) exit 0 ;;
*) cp "$2" "$to" ;;
esac
'''
IMPORT = '''#!/bin/sh
echo "$*" >> "$FAKE/import"
wc -c < "$2" >> "$FAKE/import"
sid=20261013-100000-ab$(wc -l < "$FAKE/import" | tr -d ' ')
echo 'some words'
case "$(cat "$FAKE/import-does")" in
silent) echo '{"outcome": "skipped", "reason": "no speech"}'; exit 0 ;;
fails) echo '{"outcome": "failed", "reason": "speech assets not installed"}'; exit 1 ;;
dies) echo "  it broke  " >&2; exit 4 ;;
odd) echo '{"outcome": "waiting"}'; exit 0 ;;
esac
mkdir -p "$4/sessions/$sid"
printf '{"seq": 1, "text": "h\\303\\251llo"}\\n' > "$4/sessions/$sid/transcript.jsonl"
echo '{"sid": "'$sid'", "state": "closed", "title": "from the file", "n": 1.50, "started_at": "'"$6"'"}' > "$4/sessions/$sid/meta.json"
echo '{"outcome": "imported", "sid": "'$sid'"}'
'''


def mac_session(rng, root, n, key, now):
    """What Hereby's Mac app recorded, which may be the same call."""
    at = root / 'sessions' / f'20261013-0{n}5900-aaaa'; at.mkdir(parents=True, exist_ok=True)
    began = now - timedelta(minutes=rng.choice([0, 1, 1, 5, 70])); ended = began + timedelta(minutes=rng.choice([0, 1, 1, 30, 90]))
    meta = {'sid': at.name, 'state': rng.choice(['closed', 'closed', 'closed', 'active', 'crashed']), 'started_at': began.isoformat(), 'ended_at': rng.choice([ended.isoformat()] * 5 + [None, 'soon']), 'cal_keys': rng.choice([[key]] * 4 + [[key, 'x'], []]),
            **rng.choice([{}, {}, {}, {}, {'test': True}, {'source': 'bot'}, {'source': 'listener', 'kind': 'call'}, {'kind': 'memo'}, {'bot_id': 'b'}])}
    rows, t = [], began
    for i in range(rng.randrange(6)):
        t += timedelta(seconds=rng.choice([5, 30, 100, 300]))
        rows.append({'seq': i, 'ch': rng.choice(['them', 'them', 'me']), 'text': rng.choice(['yes', ' ', 'ok then']), 'ts0': t.isoformat(), 'ts1': (t + timedelta(seconds=20)).isoformat()})
    (at / 'meta.json').write_text(json.dumps(meta)); (at / 'transcript.jsonl').write_text(''.join(json.dumps(r) + '\n' for r in rows))


class Side:
    """One of the two programs with everything it talks to."""

    def __init__(self, kind, at, tools):
        self.kind, self.at, self.root, self.lm, self.fake, self.service = kind, at, at / 'bot', at / 'lm', at / 'fake', Service()
        for p in (self.fake, self.lm, at / 'xdg/hereby', at / 'vault/Meetings'): p.mkdir(parents=True)
        (self.fake / 'collector.py').write_text(COLLECTOR)
        (at / 'vault/Meetings/2026-10-06 0900 Budget review.md').write_text('---\ntype: meeting\n---\n\n## Summary\nThe budget is $70,000.\n')
        self.tools, self.ran = tools, 0
        self.command = [BUILT, 'bot'] if kind == 'blood' else [sys.executable, str(MINI / 'meeting-bot')]

    def env(self, now):
        return {'PATH': f'{self.tools}:{os.environ["PATH"]}', 'HOME': str(self.at), 'TZ': 'America/Chicago', 'LANG': 'C.UTF-8', 'FAKE': str(self.fake), 'LML_ROOT': str(self.lm), 'XDG_CONFIG_HOME': str(self.at / 'xdg'),
                'MEETING_BOT_ROOT': str(self.root), 'MEETING_BOT_URL': self.service.base + '/', 'MEETING_BOT_API_KEY': KEY, 'MEETING_BOT_FFMPEG': str(self.tools / 'ffmpeg'),
                'LML_LAUNCHCTL': str(self.tools / 'launchctl'), 'LML_IMPORT_BIN': str(self.tools / 'hereby-import'), 'LML_DONE_CMD': 'true', 'LML_KB_CMD': '/bin/false', 'HEREBY_PYTHON': sys.executable, 'PYTHONDONTWRITEBYTECODE': '1',
                'LD_PRELOAD': str(self.tools / 'clock.so'), 'BENCH_NOW': str(int(now.timestamp() * 1_000_000)), 'BENCH_STARTED': str(self.fake / 'started')}

    def run(self, args, now):
        self.service.now = now
        self.service.statuses = 0
        try: r = subprocess.run([*self.command, *args], capture_output=True, text=True, env=self.env(now), cwd=self.at, timeout=30, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired: return 'it did not end', '', ''
        return r.returncode, r.stdout, r.stderr

    def started(self):
        p = self.fake / 'started'
        found = p.read_text().splitlines() if p.exists() else []
        if found: p.unlink()
        return found

    def state(self):
        """Everything there is to compare, with this side's own folder and address taken out."""
        files = {}
        for top in (self.root, self.lm, self.fake):
            for p in sorted(top.rglob('*')):
                name = str(p.relative_to(self.at))
                # Exports are processes in Blood, so what keeps them one at a time is a file; in Python they are threads.
                if '__pycache__' in name or name.startswith('bot/locks/export-'): continue
                files[name] = (oct(p.stat().st_mode & 0o777), None if p.is_dir() else p.read_bytes().decode('latin-1') if p.stat().st_size < 5000 else f'{p.stat().st_size} bytes, {hashlib.sha256(p.read_bytes()).hexdigest()}')
        clean = json.dumps(files).replace(str(self.at), 'AT').replace(self.service.base, 'SERVICE')
        return json.loads(clean)

    def close(self): self.service.server.shutdown(); self.service.server.server_close()


# How each side says that the service did not answer: Python in its own words for the socket, curl's in ours (a known difference).
SOCKET = re.compile(r'unreachable: (\[Errno \d+\] [A-Za-z ]+|<urlopen error [^>]*>|IncompleteRead\([^)]*\)|Remote end closed connection without response|timed out|it could not be connected to|the answer was cut short)')
def same_words(s): return SOCKET.sub('unreachable: NET', s)


def story(rng):
    """A list of steps, the same for both: ('run', args), ('now', seconds), ('do', a happening), ('later', happenings), and files changed."""
    events = [event(rng, n) for n in range(rng.randrange(1, 4))]
    steps = [('schedule', events, rng.random() < .3), ('calendar', {'ok': True, 'events': events})]
    if rng.random() < .3: steps.append(('settings', rng.choice(['notetaker_notice = "This call is being noted."\n', 'retention_days = 1\n', 'user_name = ""\n', 'calendars = ["dana@x.test"]\n', 'bad = 1\n'])))
    ident = lambda: rng.choice(['cal-0', 'cal-0', 'cal-1', 'evt-0', 'evt-2', 'nope'])
    with_event = lambda: rng.choice([[], [], [], ['--event', ident()]])
    def panel():
        k = rng.randrange(13)
        if k < 3: return ['optin', ident()]
        if k < 5: return ['chat', ident(), rng.choice(['on', 'on', 'on', 'off'])]
        if k == 5: return ['optout', ident()]
        if k < 8: return ['join', rng.choice([MEET, MEET, ZOOM, ' ' + ZOOM, LINKS[4], 'https://x.test']), *(['--chat'] if rng.random() < .7 else [])]
        if k == 8: return ['say', rng.choice(['Hello  all', ' ', 'é “x”']), *with_event()]
        if k == 9: return ['leave', *with_event()]
        if k == 10: return ['board-link', rng.choice(['off', 'new', 'view']), *with_event()]
        return ['status']
    steps.append(('run', rng.choice([['optin', 'cal-0'], ['join', MEET, '--chat'], panel()])))
    if rng.random() < .6: steps.append(('run', ['chat', 'cal-0', 'on']))
    for _ in range(rng.randrange(5, 11)):
        k = rng.random()
        if k < .2: steps.append(('run', panel()))
        elif k < .3: steps.append(('now', rng.choice([-1500, 20, 60, 600, 1750, 3600, 86400, 86400 * 15])))
        elif k < .5: steps.append(('do', [happening(rng) for _ in range(rng.randrange(1, 4))]))
        elif k < .75: steps += [('later', [happening(rng) for _ in range(rng.randrange(0, 6))]), ('run', ['follow'])]
        elif k < .8: steps += [('send', rng.choice(['0', '0', '1'])), ('run', ['tick'])]
        elif k < .9: steps += [('tools', rng.choice(['works'] * 4 + ['fails', 'quiet', 'nothing']), rng.choice(['works'] * 5 + ['silent', 'fails', 'dies', 'odd'])), ('started',)]
        elif k < .93:
            moved = [dict(e, start=(datetime.fromisoformat(e['start']) + timedelta(minutes=rng.choice([0, 15, 1500]))).isoformat(), end=(datetime.fromisoformat(e['end']) + timedelta(minutes=1500)).isoformat(), meeting_url=rng.choice([e['meeting_url'], None, ZOOM])) for e in events if rng.random() < .6]
            steps.append(('calendar', rng.choice([{'ok': True, 'events': moved}] * 3 + [{'ok': False, 'events': []}, 'down'])))
        elif k < .96: steps.append(('mac', rng.randrange(1 << 30), rng.randrange(1, 9), rng.choice(['cal-0', 'cal-1'])))
        elif k < .98: steps.append(('forget', rng.randrange(3)))
        else: steps.append(('record', rng.choice([{'board_failed': 'the model was busy.'}, {'board_error': 'the host lets only the host share', 'boards': [{'n': 1, 'title': 'Plan'}]}, {'board_error': 'no window', 'boards': [{'n': 1, 'title': 'Plan'}, {'n': 2, 'title': 'B'}]}, {'cancel': True}, {'board_commands': 2}])))
    return steps + [('do', [lambda s: [s.move(b, 'ended') for b in s.bots.values() if b['state'] == 'in_call']]), ('later', []), ('run', ['follow']), ('tools', 'works', 'works'), ('started',), ('now', 240), ('run', ['follow']), ('send', '0'), ('run', ['tick']), ('run', ['status'])]


def whole_call(rng):
    """A calendar call from the opt-in to its notes, with a few things going wrong on the way."""
    e = {**event(rng, 0), 'start': START.isoformat(), 'end': (START + timedelta(hours=1)).isoformat(), 'meeting_url': rng.choice([MEET, ZOOM])}
    some = lambda most: [happening(rng) for _ in range(rng.randrange(most + 1))]
    size = rng.choice([9000, 9000, 200_000, 100])
    def join(s): b = s.nth(0); s.move(b, 'in_call'); b['audio'] = b'o' * size
    def end(s): s.move(s.nth(0), *rng_end)
    rng_end = rng.choice([('ended', None), ('ended', None), ('failed', rng.choice(ERRORS))])
    boards = next(h for h in iter(lambda: happening(rng), None) if h.__name__ == 'draw') if rng.random() < .6 else None
    steps = [('schedule', [e], False), ('calendar', {'ok': True, 'events': [e]}), ('run', ['optin', 'cal-0'])]
    if rng.random() < .6: steps.append(('run', ['chat', 'cal-0', 'on']))
    steps += [('at', -60), ('later', [join, *some(4), *([boards] if boards else []), *some(2), end]), ('run', ['follow'])]
    if rng.random() < .4: steps += [('mac', rng.randrange(1 << 30), n, 'cal-0') for n in range(1, rng.randrange(2, 5))]
    for _ in range(rng.randrange(1, 5)):
        if rng.random() < .25: steps.append(('do', some(2)))
        steps += [('tools', rng.choice(['works'] * 4 + ['fails', 'quiet', 'nothing']), rng.choice(['works'] * 5 + ['silent', 'fails', 'dies', 'odd'])), ('started',), ('now', rng.choice([60, 121, 121])), ('run', ['follow'])]
    if rng.random() < .3: steps.append(('forget', 0))
    if rng.random() < .3: steps.append(('now', 86400 * 15))
    return steps + [('run', ['follow']), ('send', '0'), ('run', ['tick']), ('run', ['status'])]


def board_call(rng):
    """A call under way, with what its owner texts and what is said in it about its whiteboard."""
    boards = rng.sample(BOARDS[:2], rng.randrange(3))
    def up(s): b = s.nth(0); s.move(b, 'in_call'); s.rooms[b['token']].update(boards=json.loads(json.dumps(boards)), current=len(boards) or None, last=len(boards) or None, seq=5 if boards else 0)
    steps = [('schedule', [], False), ('calendar', {'ok': True, 'events': []}), ('run', ['join', MEET, *(['--chat'] if rng.random() < .7 else [])]), ('do', [up]), ('record', {'phase': 'in_call'})]
    if rng.random() < .8: steps.append(('model',))
    elif rng.random() < .6: steps.append(('answer', rng.choice(EDITS)))
    for _ in range(rng.randrange(1, 7)):
        if rng.random() < .2: steps.append(('do', [lambda s, f=(rng.choice(['/send', '/state', '/board/export', '/model/']), rng.choice([500, 409, 'cut']), '{"error": "busy"}'), n=rng.choice([1, 2]): s.fails.extend([f] * n)]))
        steps.append(('run', ['board', rng.choice(ASKED), *rng.choice([[], [], [], ['--event', 'nope']])]))
    if rng.random() < .6:
        said = []
        for i in range(rng.randrange(1, 5)):
            source = rng.choice(['voice', 'voice', 'chat'])
            text = rng.choice([*ASKED, *SAID])
            said.append({'t': 'command', 'seq': 100 * (i + 1), 'id': f'c{i}', 'at': (START - timedelta(minutes=30, seconds=rng.choice([0, 3, 200]))).isoformat(), 'source': source, 'text': f'Hermes, {text}' if source == 'voice' else text,
                         'direct': rng.random() < .5, **({'finished': True} if rng.random() < .1 else {}), **({'continues': f'c{i - 1}'} if i and rng.random() < .3 else {})})
            if rng.random() < .3: said.append(rng.choice([{'t': 'presenting', 'on': rng.random() < .5, 'error': rng.choice([None, 'the host lets only the host share'])}, {'t': 'board', 'n': 1, 'recap': True, 'auto': True, 'text': 'Recap: “é”.'}, {'t': 'odd'}]))
        steps += [('events', said), ('run', ['brain', '00000001-0000-4000-8000-000000000001']), ('run', ['board', 'undo'])]
    return steps + [('run', ['status'])]


def apply(side, step, now):
    """One step on one side. Gives what there is to compare when it ran a command."""
    what, ran = step[0], []
    if what == 'run': ran = [(step[1], side.run(step[1], now))]
    elif what == 'started': ran = [(w.split(), side.run(w.split(), now)) for w in dict.fromkeys(side.started()) if w.startswith('file')]
    elif what == 'do': [go(side.service) for go in step[1]]
    elif what == 'later': side.service.later = list(step[1])
    elif what == 'calendar': (side.fake / 'calendar.json').write_text(json.dumps(step[1]))
    elif what == 'schedule': (side.lm / 'schedule.json').write_text(json.dumps({'events': step[1][:2], **({'next': step[1][-1]} if step[2] else {})}))
    elif what == 'send': (side.fake / 'send-code').write_text(step[1])
    elif what == 'tools': (side.fake / 'ffmpeg-does').write_text(step[1]); (side.fake / 'import-does').write_text(step[2])
    elif what == 'model':
        (side.root / 'key').write_text('made-up-model-key\n')
        (side.root / 'board-model.json').write_text(json.dumps({'url': side.service.base + '/model', 'key_file': str(side.root / 'key')}))
    elif what == 'answer': (side.fake / 'chat-says').write_text('Sure.\n' + ''.join(json.dumps({'op': name, **given}) + '\n' for name, given in step[1]))
    elif what == 'events': side.service.events, side.service.hang_up = step[1], lambda: apply(side, ('record', {'phase': 'ended'}), now)
    elif what == 'settings': (side.at / 'xdg/hereby/settings.toml').write_text(settings(side, step[1]))
    elif what == 'mac': mac_session(random.Random(step[1]), side.lm, step[2], step[3], now)
    elif what in ('forget', 'record'):
        records = [(p, json.loads(p.read_text())) for p in sorted((side.root / 'bots').glob('*.json'))]
        for path, record in records[:1] if what == 'record' else []:
            # In one go, as the program may be reading it.
            (side.at / 'record').write_text(json.dumps({**record, **step[1]})); (side.at / 'record').chmod(0o600); (side.at / 'record').replace(path)
        sids = [r['sid'] for _, r in records if r.get('sid')]
        if what == 'forget' and sids: (side.lm / 'forgotten.jsonl').open('a').write(json.dumps({'sid': sids[step[1] % len(sids)], 'at': 'x'}) + '\n')
    return ran


def settings(side, more):
    base = {'user_name': f'user_name = "Dana"\n', 'vault': f'vault = "{side.at}/vault"\n', 'calendar_collector': f'calendar_collector = "{side.fake}/collector.py"\n'}
    return ''.join(v for k, v in base.items() if not more.startswith(k)) + more


def play(seed, base, tools, tell=None):
    """Tells one story to both sides, up to the first difference. Gives that, and how many commands were the same."""
    rng = random.Random(seed)
    steps, now, count, seen = (tell or (whole_call if seed % 2 else story))(rng), START - timedelta(minutes=random.Random(seed).choice([30, 30, 3, -1])), 0, {}
    sides = [Side(k, base / f'{seed}-{k}', tools) for k in ('python', 'blood')]
    try:
        for s in sides: apply(s, ('settings', ''), now); apply(s, ('send', '0'), now); apply(s, ('tools', 'works', 'works'), now)
        for step in steps:
            if step[0] == 'at': now = START + timedelta(seconds=step[1]); continue
            if step[0] == 'now': now += timedelta(seconds=step[1]); continue
            a, b = (apply(s, step, now) for s in sides)
            if not a and not b: continue
            for (args, _) in a: count += 1; seen[args[0]] = seen.get(args[0], 0) + 1
            views = [{'ran': [(x, c, same_words(o.replace(str(s.at), 'AT')), same_words(e.replace(str(s.at), 'AT'))) for x, (c, o, e) in got], 'asked': json.loads(same_words(json.dumps(s.service.calls))), 'files': json.loads(same_words(json.dumps(s.state())))} for s, got in zip(sides, (a, b))]
            if step[0] == 'run' and step[1][0] in ('board', 'brain'):
                # Each request by text gets an id of its own, and a call's chat lines and exports run beside its requests.
                for v in views: v['asked'] = json.loads(re.sub(r'"text-[0-9a-f]{8}"', '"text-ID"', json.dumps(v['asked'])))
                if step[1][0] == 'brain': [v["asked"].sort(key=lambda c: json.dumps(c, sort_keys=True)) for v in views]
            if views[0] != views[1]: return differs(seed, step, *views), count, seen
            for s in sides: s.service.calls = []
        for path in (sides[0].root / 'bots').glob('*.json'):
            record = json.loads(path.read_text()); end = f'a call {record.get("outcome") or record["phase"]}'
            seen[end] = seen.get(end, 0) + 1
        return None, count, seen
    finally: [s.close() for s in sides]; [shutil.rmtree(s.at, ignore_errors=True) for s in sides]


def differs(seed, step, p, b):
    out = [f'DIFFERS seed {seed}, at {step}']
    for key in ('ran', 'asked'):
        if p[key] != b[key]:
            for x, y in zip(p[key] + [None] * 99, b[key] + [None] * 99):
                # A long request is shown from where it differs.
                if x != y and len(json.dumps(x)) > 2000: x, y = json.dumps(x), json.dumps(y); at = next((i for i in range(len(x)) if x[:i + 1] != y[:i + 1]), 0); x, y = x[max(0, at - 80):at + 300], y[max(0, at - 80):at + 300]
                if x != y: out.append(f'  {key}: python {x}\n  {" " * len(key)}  blood  {y}'); break
    for name in sorted({*p['files'], *b['files']}):
        x, y = p['files'].get(name), b['files'].get(name)
        if x != y: out.append(f'  {name}:\n    python {x}\n    blood  {y}')
    return '\n'.join(line[:6000] for line in out)


# How the command lines are read.
PARTS = ['optin', 'optout', 'chat', 'join', 'say', 'board', 'board-link', 'brain', 'leave', 'status', 'tick', 'follow', 'file', 'k', 'on', 'off', 'new', 'view', '--event', '--event=x', '--event=', '--ev', '--e=y z', '--chat', '--chat=1', '--ch', '--', '-h', '--help', '--he', '-hx', '-h=x', '-hh', '-h-', '-hh=',
         '-', '-1', '-1.5', '-x', '-x y', '--no', '--no such', '--=1', '-=', '', ' ', 'a b', "it's", 'é', '-é', '--help=1', '-e', '--event x', 'https://x.test', 'maybe', 'a\nb']


def compare_args(n, first, base, tools):
    """argparse is asked in one process: every command line is only read, never carried out."""
    rng = random.Random(first)
    commands = PARTS[:13]
    lines = [[*rng.choices(PARTS, k=rng.choice([0, 0, 0, 1]))] + [rng.choice(commands)] + rng.choices(PARTS[13:], k=rng.randrange(5)) for _ in range(n)] + [[c, '-h'] for c in commands] + [[], ['-h'], ['nope'], ['--', 'status'], ['status', '--']]
    ask = '''import contextlib, io, json, sys
sys.path.insert(0, sys.argv[1])
import meeting_bot
for line in json.load(sys.stdin):
    out = io.StringIO()
    try:
        with contextlib.redirect_stdout(out): a = meeting_bot.parser().parse_args(line)
        d = vars(a); word = next((d[k] for k in ('key', 'url', 'text', 'mode', 'bot_id') if k in d), None)
        said = [0, json.dumps([d['command'], [w for w in (word, d.get('state')) if w is not None], d.get('event'), bool(d.get('chat'))])]
    except meeting_bot.Usage as exc: said = [1, ' '.join(str(exc).split())]
    except SystemExit: said = [0, out.getvalue()]
    print(json.dumps(said))
'''
    want = [json.loads(l) for l in subprocess.run([sys.executable, '-c', ask, str(MINI)], input=json.dumps(lines), capture_output=True, text=True, check=True, env={**os.environ, 'COLUMNS': '80'}).stdout.splitlines()]
    (base / 'lines').write_text(''.join(json.dumps({'args': l}, ensure_ascii=False) + '\n' for l in lines))
    got = [json.loads(l) for l in subprocess.run([BUILT, 'selftest', 'bot-args', str(base / 'lines')], capture_output=True, text=True, check=True).stdout.splitlines()]
    # What was asked for is the same whatever the spacing of the JSON.
    norm = lambda x: [x[0], json.loads(x[1]) if x[0] == 0 and x[1].startswith('[') else x[1]]
    bad = [(l, w, g) for l, w, g in zip(lines, want, got) if norm(w) != norm(g)]
    for l, w, g in bad[:12]: print('DIFFERS', l, '\n  python', w, '\n  blood ', g)
    print(f'args: {len(lines) - len(bad)} of {len(lines)} read the same, {sum(w[0] == 0 for w in want)} of them accepted or help')
    return bool(bad) or len(got) != len(lines)


def speed(n, base, tools):
    """Every command on the same small state: two calls, one of them under way."""
    def ready(side):
        apply(side, ('settings', ''), START); apply(side, ('send', '0'), START); apply(side, ('tools', 'works', 'works'), START)
        events = [{'key': f'cal-{i}', 'event_id': f'evt-{i}', 'start': START.isoformat(), 'end': (START + timedelta(hours=1)).isoformat(), 'meeting_url': u, 'title': 'Budget review'} for i, u in enumerate([MEET, ZOOM])]
        apply(side, ('schedule', events, False), START); apply(side, ('calendar', {'ok': True, 'events': events}), START)
        for args in (['optin', 'cal-0'], ['chat', 'cal-0', 'on']): side.run(args, START)
        side.service.later = [lambda s: (s.move(s.nth(0), 'in_call'), s.nth(0).update(audio=b'o' * 200_000))]
    now = START - timedelta(seconds=60)
    runs = [('optin', ['optin', 'cal-1']), ('chat', ['chat', 'cal-0', 'on']), ('status', ['status']), ('tick', ['tick']), ('follow (a whole call)', ['follow']), ('file', None), ('optout', ['optout', 'cal-1']), ('join', ['join', ZOOM]), ('board (one change)', ['board', 'add a risk: one designer']), ('leave', ['leave'])]
    took = {k: {name: [] for name, _ in runs} for k in ('python', 'blood')}
    for i in range(n + 1):
        for kind in ('python', 'blood') if i % 2 else ('blood', 'python'):
            side = Side(kind, base / f'speed-{i}-{kind}', tools)
            try:
                ready(side)
                for name, args in runs:
                    if name.startswith('board'):
                        # The call joined last, now under way; the two before it are over.
                        apply(side, ('model',), now); s = side.service; b = s.nth(len(s.bots) - 1); s.move(b, 'in_call'); s.rooms[b['token']].update(boards=json.loads(json.dumps(BOARDS[:1])), current=1, last=1)
                        for path in (side.root / 'bots').glob('*.json'):
                            r = json.loads(path.read_text())
                            if r['phase'] == 'joining': path.write_text(json.dumps({**r, 'phase': 'in_call'}))
                    if args is None: args = next(w for w in side.started() if w.startswith('file')).split()
                    began = time.perf_counter(); code, _, err = side.run(args, now); ms = (time.perf_counter() - began) * 1e3
                    if code: raise SystemExit(f'{kind} {args} ended with {code}: {err}')
                    if i: took[kind][name].append(ms)
            finally: side.close(); shutil.rmtree(side.at, ignore_errors=True)
    for name, _ in runs:
        a, b = (statistics.median(took[k][name]) for k in ('python', 'blood'))
        print(f'{name}: python {a:.1f} ms, blood {b:.1f} ms, {a / b:.1f}x, {n} runs')


def main():
    mode, n, first = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 1
    base = Path(tempfile.mkdtemp(prefix='hereby-bench-', dir=os.environ.get('BENCH_DIR')))
    try:
        tools = base / 'tools'; tools.mkdir()
        for name, text in (('hermes', HERMES), ('ffmpeg', FFMPEG), ('hereby-import', IMPORT)): (tools / name).write_text(text); (tools / name).chmod(0o755)
        subprocess.run(['cc', '-shared', '-fPIC', '-O1', '-o', tools / 'clock.so', HERE / 'bench/clock.c', '-ldl'], check=True)
        if mode == 'args': return compare_args(n, first, base, tools)
        if mode == 'speed': return speed(n, base, tools)
        if mode in ('one', 'one-board'): print(play(n, base, tools, board_call if mode == 'one-board' else None)[0] or 'the same'); return
        tell = board_call if mode == 'boards' else None
        with ThreadPoolExecutor(3) as pool: ends = list(pool.map(lambda i: play(first * 100_000 + i, base, tools, tell), range(n)))
        bad = [e[0] for e in ends if e[0]]
        for text in bad[:4]: print(text)
        seen = {}
        for e in ends:
            for k, v in e[2].items(): seen[k] = seen.get(k, 0) + v
        print(f'{mode}: {n - len(bad)} of {n} stories identical, {sum(e[1] for e in ends)} commands: {dict(sorted(seen.items()))}')
        return bool(bad)
    finally: shutil.rmtree(base, ignore_errors=True)


raise SystemExit(main())
