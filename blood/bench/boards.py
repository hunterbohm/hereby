"""Prints what mini/meeting_board.py makes of many spoken lines, boards and model replies, one JSON row each: the answers that
the Blood helpers' `selftest` must give too. The lines and boards are those of the tests, which hold the hard cases, and
random changes of them (made_up.py). `boards.py N [SEED]` makes N rows of each kind."""
import copy, json, sys
from datetime import datetime, timedelta, timezone

from made_up import *  # noqa
from made_up import m, rng

count = int(sys.argv[1])
rng.seed(int(sys.argv[2]) if len(sys.argv) > 2 else 1)


def heard(s):
    return {'spoken': m.spoken(s), 'bare': m.bare(s), 'question': m.question(s), 'frustrated': m.frustrated(s), 'visual': m.visual_ask(s), 'correction': m.correction(s),
            'intents': [m.intent(s, up, views=views) for up in (False, True) for views in (True, False)], 'subject': m.subject(s), 'templates': [m.template(s, up) for up in (False, True)],
            'rebuild': bool(m.REARRANGE.search(m.bare(s)) and not m.CONVERT.search(m.bare(s))), 'chatter': bool(m.CHATTER.match(m.POLITE.sub('', m.bare(s))))}


def screens(text, boards, current, recent, last, mode):
    state = {'boards': boards, 'current': current or None, 'last': last or None, 'recent': recent,
             'view': {'mode': mode, **({'boards': [current, last]} if mode == 'split' else {})}}
    shown = current or last
    n = m.board_to_change(text, state, {'board': last} if last else None) if shown and shown <= len(boards) else None
    return {'move': m.navigate(text, boards, current or None, state['view'], recent), 'target': n, 'spare': m.spare_board(boards, current or None, text, rng.choice(TITLES[:1])),
            'names': [m.board_name(b) for b in boards]}


def done():
    if SENT and rng.random() < .1: return copy.deepcopy(rng.choice(SENT))
    what = rng.choice(['Added “Hire a designer” to Risks', 'Changed “Beta”: done', 'Moved “É”', 'Added the list “Decisions”', 'Picked “Priya” in Candidates', 'x' * 50])
    return {'what': what, 'added': rng.choice([None, 'Risks', 'Decisions', 'Risks']), 'block': rng.choice([None, None, 'Decisions', 'Risks']), 'joined': rng.random() < .2}


def events():
    """A model's streamed reply, now and then broken."""
    out = [{'type': 'message_start', 'message': {}}]
    for i in range(rng.randrange(0, 5)):
        given = json.dumps(rng.choice([block(i), {'id': 'x', 'text': text()}, {}, [1]]), ensure_ascii=rng.random() < .5)
        if rng.random() < .1: given = given[:-1]
        if rng.random() < .15: given = ''
        tool = rng.choice([*sorted(m.EDIT_NAMES), 'send_email'])
        start = {'type': 'content_block_start', 'index': i, 'content_block': {'type': 'tool_use', 'name': tool, 'input': {}}}
        if rng.random() < .15: start['content_block'] = {'type': 'text', 'text': ''}
        cuts = sorted(rng.randrange(len(given) + 1) for _ in range(3))
        out += [start, *({'type': 'content_block_delta', 'index': i, 'delta': {'type': 'input_json_delta', 'partial_json': given[a:b]}} for a, b in zip([0, *cuts], [*cuts, len(given)])),
                {'type': 'content_block_delta', 'index': i, 'delta': {'type': 'text_delta', 'text': text()}}, {'type': 'content_block_stop', 'index': i}]
    if rng.random() < .15: out.insert(rng.randrange(len(out)), {'type': 'error', 'error': rng.choice([{'message': 'Overloaded ' * 30}, {}, None])})
    return out


def stream():
    raw = b''
    end = rng.choice(['\n', '\r\n'])
    for event in events():
        if rng.random() < .1: raw += (': ping' + end + end).encode()
        if rng.random() < .05: raw += ('data: not json' + end + end).encode()
        raw += f'event: x{end}data: {json.dumps(event, ensure_ascii=False)}{end}{end}'.encode()
    cuts = sorted(rng.randrange(len(raw) + 1) for _ in range(rng.randrange(0, 30)))
    return raw, [raw[a:b] for a, b in zip([0, *cuts], [*cuts, len(raw)])]


def all_of(made):
    out = []
    try:
        for one in made: out.append(list(one) if isinstance(one, tuple) else one)
    except ValueError as exc: out.append({'stopped': str(exc)})
    return out


def svg(): return ''.join(rng.choice(['<svg viewBox="0 0 1 1">', '<rect x="1"/>', '</svg>', '</SVG >', 'Sure! ', '<svgs>', '<text>Hé</text>', '\n', '<SVG ', '<g>', 'x' * 9000]) for _ in range(rng.randrange(0, 9)))


def reply():
    rows = [json.dumps({'op': rng.choice([*sorted(m.EDIT_NAMES), 'nope']), 'id': 'x', 'text': text()}) for _ in range(rng.randrange(0, 5))]
    return '\n'.join(rng.choice(['', '  ', '- ', ',']) + r + rng.choice(['', ',', ' ,', '}']) for r in rows)


today = lambda: datetime(2026, 1, 1, 9, tzinfo=timezone(timedelta(hours=rng.randrange(-8, 9)))) + timedelta(days=rng.randrange(0, 800), minutes=rng.randrange(0, 900))
MADE = {
    'heard': lambda: ((s := rng.choice([line, line, moving, naming])()), heard(s)),
    'screens': lambda: ((g := (moving(), (b := boards()), rng.randrange(0, len(b) + 1), recent(len(b)), rng.randrange(0, len(b) + 1), rng.choice(['one', 'split', 'all']))), screens(*g)),
    'corners': lambda: ((g := (rng.choice([block(0), {'id': 'm', 'type': 'matrix', 'x': {'low': rng.choice(['Low effort', 'Low impact']), 'high': rng.choice(['High effort', 'High impact', 'Hard'])},
                                                     'y': {'low': 'Low value', 'high': rng.choice(['High impact', 'More work'])}, 'quadrants': {'tl': rng.choice(['Big bets', 'Do it', '']), 'br': 'Later'}}]),
                               line())), m.corners(*g)),
    'sentence': lambda: ((g := ([done() for _ in range(rng.randrange(0, 6))], rng.choice([None, None, 'Launch', '']), rng.choice([0, 0, 2]))), m.sentence(*g)),
    'text': lambda: ((g := board()), m.board_text(g)),
    'request': lambda: ((g := (board(), line(), rng.choice([*m.SETTINGS, 'other']), (t := today()).isoformat())), m.request(g[0], g[1], g[2], today=t)),
    'draw': lambda: ((g := (text(), text() * rng.choice([1, 200]), rng.choice([*m.SKETCH_SETTINGS, 'x']), rng.choice(['', svg() * 5]), rng.choice(['', text()]))),
                     m.sketch_request(g[0], g[1], g[2], previous=g[3] or None, shows=g[4] or None)),
    'reply': lambda: ((g := stream())[1] and [p.decode('latin-1') for p in g[1]], {'edits': all_of(m.edits(g[0].splitlines(True))), 'text': all_of(m.text_deltas(g[0].splitlines(True))),
                                                                                  'kept': sum(e is None for e in m.sse(g[0].splitlines(True), keepalive=True))}),
    'svg': lambda: ((g := svg()), {'start': m.svg_start(g), 'of': m.svg_of(g), 'draws': m.draws_something(g), 'id': m.ident(g), 'words': m.words(g, 40)}),
    'fallback': lambda: ((g := reply()), [list(e) for e in m.fallback_edits(g)]),
}
raised = 0
print(json.dumps({'board': 'prompt', 'given': [BOARDS[0], ASKS[0], (t := today()).isoformat()], 'gives': (lambda real: (setattr(m, 'today_line', lambda today=None: real(t)), m.fallback_prompt(BOARDS[0], ASKS[0]),
                                                                                                                         setattr(m, 'today_line', real))[1])(m.today_line)}, ensure_ascii=False))
for s in LINES: print(json.dumps({'board': 'heard', 'given': s, 'gives': heard(s)}, ensure_ascii=False))
for b in BOARDS: print(json.dumps({'board': 'text', 'given': b, 'gives': m.board_text(b)}, ensure_ascii=False))
for kind, make in MADE.items():
    for _ in range(count // (10 if kind in ('request', 'draw') else 1)):
        try: given, gives = make()
        except (TypeError, AttributeError, KeyError, ZeroDivisionError): raised += 1; continue
        print(json.dumps({'board': kind, 'given': given, 'gives': gives}, ensure_ascii=False))
print(len(LINES), 'lines and', len(BOARDS), 'boards from the tests;', raised, 'rows made Python raise and were left out', file=sys.stderr)
