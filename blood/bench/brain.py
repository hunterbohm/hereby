"""Carries out the same made-up whiteboard commands with mini/board_brain.py and with the Blood program, against a fake board
room and a fake model, and compares what each asked of them, what it answered and what it kept.
`brain.py commands N [SEED]`: single commands. `brain.py calls N [SEED]`: whole calls, followed from the room's event stream.
`brain.py waits`: what waits for something: boards kept once people stop changing them, a slow picture, a room that is down.
`brain.py time ROUNDS`: how long a spoken command takes from the room's event to its last edit, and what the process needs.
Nothing here is a real service."""
import copy, hashlib, json, multiprocessing, os, shutil, statistics, subprocess, sys, tempfile, threading, time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

MINI = Path(__file__).resolve().parents[2] / 'mini'
sys.path.insert(0, str(MINI))
import board_brain, meeting_bot  # noqa

# The Python that `time` measures loads only what the whiteboard itself does.
if sys.argv[1:2] != ['follow']:
    import made_up
    from made_up import m, rng

PROGRAM = str(MINI.parent / 'blood/build/hereby-helpers')
SVG = '<svg viewBox="0 0 1000 520"><rect x="24" y="24" width="200" height="80"/><text x="124" y="64">Our API é</text></svg>'


def coin(*of): return int(hashlib.sha256(json.dumps(of, sort_keys=True).encode()).hexdigest()[:8], 16) / 2 ** 32
def pick(of, *key): return of[int(coin(*key) * len(of))]


class Fake:
    """The room and the model for one case. What it answers depends only on what it is asked, so both sides get the same."""

    def __init__(self, seed, state, events=()):
        self.seed, self.state, self.events = seed, copy.deepcopy(state), list(events)
        self.asked, self.drawn, self.streams, self.dropped, self.seq, self.names = [], [], [], set(), 100, {}
        self.busy, self.lock, self.on_end, self.faults = 0, threading.Lock(), lambda: None, []
        # For `waits`: seconds between two pieces of a picture, when each stream was opened, and whether the room is down.
        self.pace, self.opened, self.down, self.timed = 0, [], False, False
        # For `time`: when each command was sent, and when each caption came.
        self.sent, self.seen = None, []

    def name(self, nonce):
        """Drawing ids are random, so they are told apart by the order they came in."""
        return self.names.setdefault(nonce, f'drawing {len(self.names) + 1}')

    def result(self, msg):
        t, boards, key = msg['t'], self.state['boards'], [self.seed, {k: v for k, v in msg.items() if k != 'op'}, {k: v for k, v in (msg.get('op') or {}).items() if k not in ('drawing', 'svg')}]
        n = msg.get('n')
        if t == 'caption' or t == 'link': return {'ok': True}
        if coin('refused', key) < .06: return {'ok': False, 'error': pick(['the room is busy.', 'that name is taken', '', None], 'why', key)}
        if t == 'new':
            boards.append(copy.deepcopy(msg.get('board') or {'v': 2, 'title': 'Whiteboard', 'blocks': []})); self.state['current'] = len(boards)
            return {'ok': True, 'n': len(boards)}
        if t == 'undo': return {'ok': True, 'current': len(boards), 'changed': [1, 2, len(boards) + 3], 'boards': len(boards)} if boards and coin('undo', key) < .8 else {'ok': False, 'error': 'nothing'}
        if t == 'recap':
            if not boards: return {'ok': False, 'error': 'There is nothing to recap yet: put something on a board first..'}
            boards.append({'v': 2, 'title': 'Recap', 'recap': True, 'blocks': []}); self.state['current'] = len(boards)
            return {'ok': True, 'n': len(boards), 'text': 'Recap. Done.' if coin('text', key) < .7 else ''}
        if t == 'stop': self.state.update(last=self.state.get('current') or self.state.get('last'), current=None); return {'ok': True}
        if not n or n > len(boards): return {'ok': False, 'error': f'there is no board {n}'}
        board = boards[n - 1]
        if t == 'show': self.state['current'] = n; return {'ok': True}
        if t == 'set': boards[n - 1] = copy.deepcopy(msg['board']); return {'ok': True}
        op = msg['op']
        blocks = [b for b in board.get('blocks') or [] if isinstance(b, dict)]
        found = next((b for b in blocks if b.get('id') == op.get('block' if op['op'] == 'item' else 'id')), None)
        if op['op'] == 'title': board['title'] = op.get('text'); return {'ok': True, 'what': f'Named the board “{op.get("text")}”'}
        if op['op'] == 'sketch':
            if coin('stale', key) < .15: return pick([{'ok': False, 'error': 'refused', 'code': 'stale_drawing'}, {'ok': False, 'error': 'that picture was asked for again since'}], 'code', key)
            return {'ok': True}
        if op['op'] == 'block':
            fields = {k: v for k, v in op.items() if k not in ('op', 'after')}
            if found: found.update(fields); return {'ok': True, 'what': '' if coin('same', key) < .3 else f'Changed “{found.get("title")}”', 'same': coin('same', key) < .3}
            board.setdefault('blocks', []).append({**fields, 'items': []})
            return {'ok': True, 'what': f'Added the {op.get("type")} “{op.get("title")}”', 'block': op.get('title')}
        if op['op'] == 'item':
            if not found: return {'ok': False, 'error': f'there is no block {op.get("block")}'}
            found.setdefault('items', []).append({k: v for k, v in op.items() if k not in ('op', 'block', 'after')})
            return {'ok': True, 'what': f'Added “{op.get("text")}” to {found.get("title")}', 'added': found.get('title')}
        return {'ok': True, 'what': f'Did {op["op"]}', 'joined': op['op'] == 'link'}

    def model(self, body):
        """The events of the model's answer, how fast, and whether it is cut short."""
        asked = body['messages'][0]['content']
        if 'What to draw' in asked or 'The change to make' in asked:
            how = coin(self.seed, 'svg', asked)
            text = 'Sorry, no.' if how < .1 else SVG[:70] if how < .2 else 'Sure! ' + SVG
            return [{'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'text_delta', 'text': text[i:i + 30]}} for i in range(0, len(text), 30)]
        local = __import__('random').Random(coin(self.seed, asked))
        ids = made_up.re.findall(r'"id":"([^"]*)"', asked) + ['b0', 'nowhere']
        edits = []
        for _ in range(local.choice([0, 1, 1, 2, 3, 5])):
            kind = local.choice(['block', 'item', 'item', 'item', 'sketch', 'title', 'link', 'remove'])
            words = local.choice(['Hire a designer', 'Beta', 'Ship “it”', 'Q1'])
            edits.append((kind, {'block': {'id': local.choice([*ids, 'n1', 'n2']), 'type': local.choice(['list', 'flow', 'chart', 'matrix']), 'title': words, **({'after': 'first'} if local.random() < .2 else {})},
                                 'item': {'id': f'x{local.randrange(9)}', 'block': local.choice([*ids, 'n1', 'n2']), 'text': words, **({'after': 'x1'} if local.random() < .2 else {})},
                                 'sketch': {'id': local.choice([*ids, 'arch', 'A b!']), **({'title': words} if local.random() < .5 else {}), 'brief': f'{words} calls Stripe', **({'after': 'b0'} if local.random() < .3 else {})},
                                 'title': {'text': words}, 'link': {'from': 'a', 'to': 'b'}, 'remove': {'id': local.choice(ids)}}[kind]))
        if coin(self.seed, 'nothing') < .3: edits = []
        if '"type":"sketch"' in asked and coin(self.seed, 'redraw') < .4: edits = [('sketch', {'id': 'pic', 'brief': 'Add a fraud check', **({'title': 'Pay'} if local.random() < .5 else {})})]
        if coin(self.seed, 'empty') < .2: edits = [('block', {'id': 'n1', 'type': 'flow', 'title': 'Refunds'})]
        if '(the ' in asked and 'Change nothing else' in asked: edits = [('item', {'id': 'filled', 'block': local.choice(ids), 'text': 'Filled in'})]
        out = []
        for i, (name, given) in enumerate(edits):
            text = json.dumps(given)
            out += [{'type': 'content_block_start', 'index': i, 'content_block': {'type': 'tool_use', 'name': name, 'input': {}}},
                    *({'type': 'content_block_delta', 'index': i, 'delta': {'type': 'input_json_delta', 'partial_json': text[at:at + 40]}} for at in range(0, len(text), 40)), {'type': 'content_block_stop', 'index': i}]
        if coin(self.seed, 'error', asked) < .05: out.insert(len(out) // 2, {'type': 'error', 'error': {'message': 'Overloaded'}})
        return out

    def serve(self):
        fake = self

        class Handler(BaseHTTPRequestHandler):
            # As the real room, what is written goes at once.
            protocol_version, disable_nagle_algorithm = 'HTTP/1.1', True

            def log_message(self, *a): pass

            def answer(self, status, body, kind='application/json'):
                raw = b'' if body is None else json.dumps(body).encode()
                self.send_response(status); self.send_header('Content-Type', kind); self.send_header('Content-Length', str(len(raw))); self.end_headers(); self.wfile.write(raw)

            def pieces(self, events, end=True):
                self.send_response(200); self.send_header('Content-Type', 'text/event-stream'); self.send_header('Transfer-Encoding', 'chunked'); self.end_headers()
                for e in events:
                    time.sleep((e or {}).get('wait', fake.pace if (e or {}).get('delta', {}).get('type') == 'text_delta' else 0))
                    if 'wait' in (e or {}): continue
                    raw = b': ping\n\n' if e is None else f'data: {json.dumps(e, ensure_ascii=False)}\n\n'.encode()
                    if fake.sent is not None and 'id' in (e or {}): fake.sent[e['id']] = time.monotonic()
                    self.wfile.write(b'%x\r\n%s\r\n' % (len(raw), raw)); self.wfile.flush()
                if end: self.wfile.write(b'0\r\n\r\n')
                else: self.close_connection = True

            def do_GET(self):
                with fake.lock: fake.busy += 1
                try: self.get()
                finally:
                    with fake.lock: fake.busy -= 1

            def get(self):
                assert self.headers['Authorization'] == 'Bearer test-key' and self.headers['User-Agent'] == 'hermes-meeting-bot', dict(self.headers)
                if self.path == '/base/rooms/T/state':
                    with fake.lock: fake.asked.append('state'); state = copy.deepcopy(fake.state)
                    return self.answer(200, state)
                assert self.path.startswith('/base/rooms/T/events?after=') and self.headers['Accept'] == 'text/event-stream', self.path
                after = int(self.path.split('=')[1])
                with fake.lock: fake.streams.append(after); turn = len(fake.streams); fake.opened.append(time.monotonic())
                if fake.down and turn < 4: return self.answer(503, {})
                if fake.timed and turn == 1 and fake.events: return self.pieces(fake.events)
                if fake.timed: fake.on_end(); return self.pieces([None])
                if turn == 1 and coin(fake.seed, 'down') < .1: return self.answer(503, {})
                left = [e for e in fake.events if e is None or e['seq'] > after or e['t'] != 'command']
                if turn >= 3 or not any(e and e['t'] == 'command' for e in left): fake.on_end(); return self.pieces([None])
                self.pieces(left, end=coin(fake.seed, 'cut', turn) < .8)

            def do_POST(self):
                with fake.lock: fake.busy += 1
                try: self.post()
                finally:
                    with fake.lock: fake.busy -= 1

            def post(self):
                body = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                if self.path == '/model/v1/messages':
                    assert self.headers['x-api-key'] == 'test-model-key' and self.headers['anthropic-version'] == '2023-06-01' and self.headers['Content-Type'] == 'application/json'
                    with fake.lock: (fake.drawn if len(body['messages'][0]['content']) and 'tools' not in body else fake.asked).append({'model': body})
                    how = coin(fake.seed, 'model', body['messages'][0]['content'])
                    if how < .04: return self.answer(529, {'error': 'x'})
                    return self.pieces(fake.model(body), end=how < .97)
                assert self.path == '/base/rooms/T/send' and self.headers['Authorization'] == 'Bearer test-key' and self.headers['Content-Type'] == 'application/json', self.path
                msgs = body['msgs']
                if fake.sent is not None:
                    fake.seen += [(msg['cmd'], msg['state'], time.monotonic()) for msg in msgs if msg['t'] == 'caption']
                    return self.answer(200, {'seq': 1, 'results': [{'ok': True, 'what': 'Added “One” to Risks', 'added': 'Risks'} for _ in msgs]})
                said = copy.deepcopy(msgs)
                with fake.lock:
                    for msg in said:
                        if 'drawing' in (msg.get('op') or {}): msg['op']['drawing'] = fake.name(msg['op']['drawing'])
                    side = any((msg.get('op') or {}).get('op') == 'sketch' or msg.get('sketch') or msg['t'] == 'link' for msg in msgs)
                    (fake.drawn if side else fake.asked).append(said)
                    key = json.dumps(plain_words([{**msg, 'op': {k: v for k, v in msg.get('op', {}).items() if k not in ('drawing', 'svg')}} for msg in msgs]), sort_keys=True)
                    how = coin(fake.seed, 'send', key)
                    if how < .02 and key not in fake.dropped or how < .005: fake.dropped.add(key); self.close_connection = True; return
                    if how > .985: status, answer = 500, {}
                    else:
                        if not side: fake.seq += len(msgs)
                        status, answer = 200, {'seq': fake.seq, 'results': [fake.result(msg) for msg in msgs]}
                        if how > .97: answer['results'].pop()
                self.answer(status, answer)

        class Server(ThreadingHTTPServer):
            daemon_threads, request_queue_size = True, 64
            def handle_error(self, *a):
                if not isinstance(sys.exc_info()[1], OSError): fake.faults.append(repr(sys.exc_info()[1]))
        self.server = Server(('127.0.0.1', 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return f'http://127.0.0.1:{self.server.server_port}'

    def report(self):
        """What was asked: the commands' messages in order, and each picture's own in order."""
        if self.faults: raise RuntimeError(f'the fake was asked what it does not know: {self.faults[:3]}')
        by = {}
        for one in self.drawn:
            key = one['model']['messages'][0]['content'][:200] if isinstance(one, dict) else next((msg['op']['drawing'] for msg in one if 'op' in msg), one[0].get('detail') or one[0]['t'])
            by.setdefault(key, []).append(one)
        return {'asked': self.asked, 'drawn': by, 'streams': self.streams}


def state_of():
    boards = [b for b in made_up.boards() if 'blocks' in b and all(isinstance(x, dict) for x in b['blocks'])]
    n = len(boards)
    current = rng.choice([None, *range(1, n + 1)])
    last = rng.choice([None, *range(1, n + 1)])
    view = {'mode': 'one'}
    if current and n > 1 and rng.random() < .3: view = {'mode': 'split', 'boards': [current, current % n + 1]}
    elif rng.random() < .1: view = {'mode': 'all'}
    return {'boards': boards, 'current': current, 'last': current or last, 'view': view, 'recent': made_up.recent(n)}


def says():
    if rng.random() < .3:
        return rng.choice(['Hermes, ', '']) + rng.choice(['draw a circle', 'draw a flow chart for refunds', "that's not a circle", 'try again', 'undo', 'recap', 'stop sharing', 'start a whiteboard', 'start a retro for the launch',
                                                          'start an agenda with pricing and hiring', 'group these by owner', 'show board 2', 'show board 9', 'add a risk: one designer', 'draw how our system talks to Stripe', 'new board for hiring',
                                                          'start another whiteboard', 'show me a picture of the water cycle', 'draw the draw a circle again'])
    return rng.choice([made_up.line, made_up.moving, made_up.naming])()


def picture_row():
    """A command about a picture, or something asked to be seen, on a board that may have a picture."""
    pic = {'id': 'pic', 'type': 'sketch', 'title': rng.choice(['How we pay', '']), 'brief': rng.choice(['', 'App, API, Stripe', 'x ' * 220]), 'svg': rng.choice(['', SVG]), 'items': []}
    blocks = rng.choice([[], [pic], [made_up.block(1), pic], [pic, made_up.block(1)], [made_up.block(1)]])
    boards = [{'v': 2, 'title': rng.choice(['Whiteboard', 'QBR']), 'blocks': blocks}, *made_up.boards()[:1]]
    ids = [b['id'] for b in blocks]
    text = rng.choice(["Hermes, that's not a circle", 'Hermes, try again', 'draw it again', 'no, I said a square', 'draw a circle', 'draw a flow chart for refunds', 'can you show the visualization of Palestine and Israel?', 'draw a picture',
                       'show me a picture of a cat', 'add a fraud check', 'draw how our system talks to Stripe please', 'visualize the water cycle', says()])
    return {'state': {'boards': [b for b in boards if 'blocks' in b], 'current': 1, 'last': 1, 'view': {'mode': 'one'}, 'recent': [1]}, 'text': text, 'cmd': 'c1', 'context': rng.choice(['', '', '(more)']),
            'last': rng.choice([None, {'board': rng.choice([1, 1, 2]), 'blocks': rng.sample([*ids, 'gone'], rng.randrange(0, len(ids) + 1)), 'text': 'draw a circle'}])}


def row_of():
    if rng.random() < .4: return picture_row()
    state = state_of()
    ids = [b.get('id') for board in state['boards'] for b in board['blocks']]
    last = {'board': rng.randrange(1, 4), 'blocks': rng.sample(ids, min(len(ids), rng.randrange(0, 3))), 'text': says()} if rng.random() < .5 else None
    return {'state': state, 'text': says(), 'cmd': rng.choice(['c1', None]), 'context': rng.choice(['', '', '(this goes with the change just made)']), 'last': last}


def made_root(url, seed, record=None):
    root = Path(tempfile.mkdtemp(prefix='brain-bench-'))
    if coin(seed, 'direct') < .9:
        (root / 'key').write_text('test-model-key\n')
        (root / 'board-model.json').write_text(json.dumps({'url': url + '/model', 'key_file': str(root / 'key'), **({'edit_model': 'other'} if coin(seed, 'other') < .1 else {})}))
    elif coin(seed, 'answers') < .8: (root / 'answer').write_text('Sure\n{"op": "block", "id": "n1", "type": "list", "title": "Risks"}\n{"op": "item", "id": "a", "block": "n1", "text": "One"},\n{"op": "sketch", "id": "s", "brief": "x"}\n')
    if coin(seed, 'chat') < .5: (root / 'chat-on').write_text('')
    if record:
        (root / 'bots').mkdir()
        (root / 'bots/bot1.json').write_text(json.dumps(record))
    return root


class Side:
    """What the Python whiteboard asks of the meeting bot, as the Blood selftest logs it."""

    def __init__(self, root): self.root, self.lock = root, threading.Lock()

    def log(self, key, value):
        with self.lock, open(self.root / 'asked.jsonl', 'a') as f: f.write(json.dumps({key: value}, ensure_ascii=False) + '\n')

    def keep(self, n):
        self.log('keep', n)
        if n == 3: raise type('ServiceError', (Exception,), {})('the bot drew no board')

    def say(self, text): self.log('say', text); return (self.root / 'chat-on').exists()

    def ask(self, text):
        self.log('ask', text)
        if not (self.root / 'answer').exists(): raise type('TimedOut', (Exception,), {})('Meeting model call failed')
        return (self.root / 'answer').read_text()


def describe(exc): return f'{type(exc).__name__}: {exc}'


def python_command(url, root, row):
    side = Side(root)
    room = board_brain.Room(url + '/base', 'T', lambda: 'test-key')

    def drawn(n):
        # As the whiteboard process has it, a picture that cannot be kept is no failure to draw it.
        try: side.keep(n)
        except Exception: pass
    try: return board_brain.run_command(room, board_brain.load_model(root, side.ask), row['state'], row['text'], cmd=row['cmd'], context=row['context'] or None, drawn=drawn, last=row['last'])
    except Exception as exc: return {'failed': describe(exc)}


ENV = {**os.environ, 'MEETING_BOT_API_KEY': 'test-key'}


def blood_command(url, root, row):
    r = subprocess.run([PROGRAM, 'selftest', 'command', str(root), 'bot1', url + '/base'], input=json.dumps(row), capture_output=True, text=True, env=ENV, timeout=60)
    return json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else {'crashed': r.returncode, 'err': r.stderr[-500:]}


def plain_words(value):
    """Where a connection failed, each language has its own words for it."""
    text = json.dumps(value, ensure_ascii=False)
    return json.loads(made_up.re.sub(r'the board room is unreachable: [^"]*', 'the board room is unreachable', text))


def settle(fake, root, least):
    """Waits until the side work is over: as much as the other side's, or none for a while."""
    def size(): return len(fake.drawn) + len(asked_of(root))
    still, was = time.monotonic(), size()
    while time.monotonic() - still < (.05 if least is not None and was >= least else 1.2 if least is not None else .25) or fake.busy:
        time.sleep(.01)
        if size() != was: still, was = time.monotonic(), size()
    return was


def asked_of(root): return sorted((json.loads(x) for x in (root / 'asked.jsonl').read_text().splitlines()), key=json.dumps) if (root / 'asked.jsonl').exists() else []


def one_command(seed):
    rng.seed(seed)
    row, got, least = row_of(), [], None
    for run in (python_command, blood_command):
        fake = Fake(seed, row['state'])
        url = fake.serve()
        root = made_root(url, seed)
        result = run(url, root, copy.deepcopy(row))
        least = settle(fake, root, least)
        got.append(plain_words({'result': result, **fake.report(), 'side': asked_of(root)}))
        fake.server.shutdown(); fake.server.server_close(); shutil.rmtree(root)
    kind = (got[0]['result'] or {}).get('kind') or ('failed' if got[0]['result'] else 'nothing')
    return seed, row['text'], kind + (' with a picture' if got[0]['drawn'] else ''), differ(*got)


def call_of(seed):
    """A call's room events, and its record."""
    state = state_of()
    events, now, seq = [], datetime.now(timezone.utc), 100
    stamp = lambda ago: (now - timedelta(seconds=ago)).strftime('%Y-%m-%dT%H:%M:%S.%fZ')
    for i in range(rng.randrange(1, 6)):
        seq += rng.randrange(1, 8)
        how = rng.random()
        if how < .1: events.append(None)
        elif how < .17: events.append({'t': 'presenting', 'seq': seq, 'on': rng.random() < .5, 'error': rng.choice([None, 'the host does not let guests present'])})
        elif how < .22: events.append({'t': 'board', 'seq': seq, 'by': 'hermes', 'n': 1, 'recap': True, 'auto': True, 'text': 'Recap. Done.'})
        elif how < .27: events.append({'t': 'board', 'seq': seq, 'by': 'hermes', 'n': 1, 'changed': []})
        else:
            e = {'t': 'command', 'seq': seq, 'id': f'c{seq}', 'text': says(), 'source': rng.choice(['voice', 'voice', 'chat']), 'direct': rng.random() < .8, 'at': stamp(rng.choice([1, 2, 60, 200]) if rng.random() < .3 else 1)}
            if rng.random() < .8: e |= copy.deepcopy(state)
            if rng.random() < .1: e['finished'] = True
            before = [x for x in events if x and x['t'] == 'command']
            if before and rng.random() < .25: e['continues'] = rng.choice(before)['id']; e['text'] = rng.choice(['due Friday.', 'And it is due Friday.', e['text']])
            events.append(e)
    record = {'bot_id': 'bot1', 'phase': 'in_call', 'board_token': 'T', 'room_seq': rng.choice([0, 0, 101]), 'said': [{'at': 'x', 'text': rng.choice([e['text'] for e in events if e and 'text' in e] or ['x'])}] if rng.random() < .2 else [],
              'title': 'Budget é', 'board_url': rng.choice([None, 'https://bots.test/b/T']), 'board_commands': rng.choice([0, 0, 0, 58, 60]), 'board_link_posted': rng.random() < .3}
    if rng.random() < .5: record['boards'] = [{'n': n + 1, 'title': 'x', 'board': {}} for n in range(rng.randrange(0, 4))]
    if rng.random() < .2: record['board_changed'] = {f'c{n}': f'words {n}' for n in range(95, 95 + rng.randrange(1, 25))}
    if rng.random() < .2: record['room_written'] = rng.choice([90, 105, 200])
    return state, events, record


def python_call(url, root):
    side = Side(root)
    store = meeting_bot.Store(root)
    brain = board_brain.Brain(store, 'bot1', board_brain.Room(url + '/base', 'T', lambda: 'test-key'), board_brain.load_model(root, side.ask), keep=side.keep, say=side.say,
                              lock=lambda: meeting_bot.locked(store.files('bot1').lock('board')), describe=describe, now=lambda: datetime.now().astimezone(), sleep=time.sleep)
    return brain.run()


def blood_call(url, root):
    r = subprocess.run([PROGRAM, 'selftest', 'brain', str(root), 'bot1', url + '/base'], capture_output=True, text=True, env=ENV, timeout=60)
    return json.loads(r.stdout) if r.returncode == 0 and r.stdout.strip() else {'crashed': r.returncode, 'err': r.stderr[-500:]}


def one_call(seed):
    rng.seed(seed)
    (state, events, record), got = call_of(seed), []
    for run in (python_call, blood_call):
        fake = Fake(seed, state, events)
        url = fake.serve()
        root = made_root(url, seed, record)

        def over():
            # The side work of the last command ends before the call does: what a call's end cuts off is a matter of luck.
            still, was = time.monotonic(), None
            while time.monotonic() - still < .4:
                now = (len(fake.drawn), len(asked_of(root)), fake.busy)
                if now != was: still, was = time.monotonic(), now
                time.sleep(.02)
            with meeting_bot.locked(root / 'lock'):
                kept = json.loads((root / 'bots/bot1.json').read_text())
                (root / 'bots/bot1.json').write_text(json.dumps({**kept, 'phase': 'ended'}))
        fake.on_end = over
        result = run(url, root)
        got.append(plain_words({'result': result, **fake.report(), 'side': asked_of(root), 'record': json.loads((root / 'bots/bot1.json').read_text())}))
        fake.server.shutdown(); fake.server.server_close(); shutil.rmtree(root)
    return seed, [e and e.get('text', e['t']) for e in events], f'{sum(bool(e) and e["t"] == "command" for e in events)} commands', differ(*got)


def one_wait(name):
    person = {'t': 'board', 'by': 'person', 'n': 1, 'seq': 90}
    said = lambda text: {'t': 'command', 'seq': 110, 'id': 'c1', 'text': text, 'source': 'voice', 'direct': True}
    events = {'kept once the changes stop': [person, {'wait': 1}, person, {'wait': 1}, {**person, 'n': 2}, person, {'wait': 5}],
              'left to the filer when the call ends': [person, {'wait': .5}],
              'an undo by a person': [{'t': 'undone', 'by': 'person', 'seq': 90, 'changed': [1, 2, 7], 'boards': [{}, {}]}, {'wait': 5}],
              'a slow picture, shown as it comes': [said('Hermes, draw a circle'), {'wait': 7}],
              'a room that is down': []}[name]
    got = []
    for run in (python_call, blood_call):
        fake = Fake(5, {'boards': [{'title': 'QBR', 'blocks': []}, {'title': 'B', 'blocks': []}], 'current': 1, 'last': 1}, events)
        fake.timed, fake.down, fake.pace = True, name == 'a room that is down', 1.05
        fake.model = lambda body: [{'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': t}} for t in ('<svg>', '<rect x="1"/>', '<rect x="2"/>', '<rect x="3"/>', '</svg>')] if 'tools' not in body else []
        url = fake.serve()
        root = made_root(url, 5, {'bot_id': 'bot1', 'phase': 'in_call', 'board_token': 'T', 'boards': [{'n': 1}, {'n': 2}, {'n': 3}]})
        (root / 'board-model.json').write_text(json.dumps({'url': url + '/model', 'key_file': str(root / 'key')})); (root / 'key').write_text('test-model-key')

        def over():
            kept = json.loads((root / 'bots/bot1.json').read_text())
            (root / 'bots/bot1.json').write_text(json.dumps({**kept, 'phase': 'ended'}))
        fake.on_end = over
        result = run(url, root)
        time.sleep(.2)
        got.append({'result': result, **fake.report(), 'side': asked_of(root), 'record': json.loads((root / 'bots/bot1.json').read_text()), 'waited': [round(b - a) for a, b in zip(fake.opened, fake.opened[1:])]})
        fake.server.shutdown(); fake.server.server_close(); shutil.rmtree(root)
    a = got[0]
    return name, f"{len(a['side'])} asked of the bot, {sum(map(len, a['drawn'].values()))} sent for pictures, waits {a['waited']}", name, differ(*got)


FOLLOW = {'python': [sys.executable, __file__, 'follow'], 'blood': [PROGRAM, 'selftest', 'brain']}


def timed(rounds):
    """The two sides in turn, with ten commands each in the first four rounds: the model and the room answer at once, so what is left is our own work."""
    took = {name: {'connected': [], 'heard': [], 'done': [], 'rss': []} for name in FOLLOW}
    boards = {'boards': [{'v': 2, 'title': 'QBR', 'blocks': [{'id': 'r', 'type': 'list', 'title': 'Risks', 'items': []}]}], 'current': 1, 'last': 1}
    for turn in range(rounds):
        for name in ('python', 'blood') if turn % 2 else ('blood', 'python'):
            fake = Fake(2, boards)
            sent, seen = {}, []
            for i in range(10 if turn < 4 else 0): fake.events += [{'wait': .4}, {'t': 'command', 'seq': 10 ** 6 + i, 'id': f'c{i}', 'text': 'Hermes, add a risk', 'source': 'chat', **boards}]
            fake.timed, fake.sent, fake.seen = True, sent, seen
            calls = [e for i in range(3) for e in ({'type': 'content_block_start', 'index': i, 'content_block': {'type': 'tool_use', 'name': 'item'}},
                                                  {'type': 'content_block_delta', 'index': i, 'delta': {'type': 'input_json_delta', 'partial_json': json.dumps({'id': f'x{i}', 'block': 'r', 'text': 'One'})}}, {'type': 'content_block_stop', 'index': i})]
            fake.model = lambda body: calls
            url = fake.serve()
            root = made_root(url, 2, {'bot_id': 'bot1', 'phase': 'in_call', 'board_token': 'T', 'board_link_posted': True})
            (root / 'key').write_text('test-model-key'); (root / 'board-model.json').write_text(json.dumps({'url': url + '/model', 'key_file': str(root / 'key')}))

            def over(): (root / 'bots/bot1.json').write_text(json.dumps({'bot_id': 'bot1', 'phase': 'ended', 'board_token': 'T'}))
            fake.on_end = over
            start = time.monotonic()
            p = subprocess.Popen([*FOLLOW[name], str(root), 'bot1', url + '/base'], stdout=subprocess.DEVNULL, env=ENV)
            while len(sent) < 9 and fake.events: time.sleep(.05)
            if fake.events: took[name]['rss'].append(int(subprocess.run(['ps', '-o', 'rss=', '-p', str(p.pid)], capture_output=True, text=True).stdout) / 1024)
            p.wait()
            took[name]['connected'].append((fake.opened[0] - start) * 1e3)
            assert all(state in ('drawing', 'done') for _, state, _ in seen) and len(seen) == 2 * len(sent), seen
            for cmd, state, at in seen: took[name]['heard' if state == 'drawing' else 'done'].append((at - sent[cmd]) * 1e3)
            fake.server.shutdown(); fake.server.server_close(); shutil.rmtree(root)
    for key, words in (('connected', 'from start to the open stream, ms'), ('heard', 'from a command to "drawing", ms'), ('done', 'from a command to "done" (1 model request, 5 to the room), ms'), ('rss', 'memory, MB')):
        print(f'{words}: ' + ', '.join(f'{name} {statistics.median(took[name][key]):.1f} (of {len(took[name][key])})' for name in FOLLOW))


def differ(a, b, at=''):
    """The places where two values differ."""
    if type(a) is not type(b): return [f'{at}: python {json.dumps(a, ensure_ascii=False)[:300]} blood {json.dumps(b, ensure_ascii=False)[:300]}']
    if isinstance(a, dict): return [x for k in {**a, **b} for x in ([f'{at}.{k}: only in {"python" if k in a else "blood"}: {json.dumps(a.get(k, b.get(k)), ensure_ascii=False)[:300]}'] if (k in a) != (k in b) else differ(a[k], b[k], f'{at}.{k}'))]
    if isinstance(a, list): return [x for i in range(max(len(a), len(b))) for x in ([f'{at}[{i}]: only in {"python" if i < len(a) else "blood"}: {json.dumps((a[i:] or b[i:])[0], ensure_ascii=False)[:300]}'] if i >= min(len(a), len(b)) else differ(a[i], b[i], f'{at}[{i}]'))]
    return [] if a == b else [f'{at}: python {json.dumps(a, ensure_ascii=False)[:300]} blood {json.dumps(b, ensure_ascii=False)[:300]}']


if __name__ == '__main__':
    if sys.argv[1] == 'follow': print(python_call(sys.argv[4].removesuffix('/base'), Path(sys.argv[2]))); sys.exit()
    if sys.argv[1] == 'time': timed(int(sys.argv[2])); sys.exit()
    if sys.argv[1] == 'waits': work, rows = one_wait, ['kept once the changes stop', 'left to the filer when the call ends', 'an undo by a person', 'a slow picture, shown as it comes', 'a room that is down']
    else: work, rows = {'commands': one_command, 'calls': one_call}[sys.argv[1]], range(first := int(sys.argv[3]) if len(sys.argv) > 3 else 1, first + int(sys.argv[2]))
    count = len(rows)
    bad, kinds = 0, {}
    with multiprocessing.get_context('spawn').Pool(min(4, count)) as pool:
        for seed, text, kind, wrong in pool.imap_unordered(work, rows):
            kinds[kind] = kinds.get(kind, 0) + 1
            bad += bool(wrong)
            if work is one_wait: print(f'{seed}: {text}')
            if wrong and bad <= 12: print(f'{sys.argv[1]} {seed} {text!r} ({kind})', *wrong[:4], sep='\n    ')
    print(f'{count - bad} of {count} the same:', ', '.join(f'{n} {k}' for k, n in sorted(kinds.items(), key=lambda x: -x[1])))
    sys.exit(bool(bad))
