"""Made-up spoken lines and boards for boards.py and brain.py: those of the whiteboard's tests, which hold the hard cases, and
random changes of them. Seed `rng` first."""
import ast, copy, random, re, sys
from pathlib import Path

MINI = Path(__file__).resolve().parents[2] / 'mini'
sys.path.insert(0, str(MINI))
import meeting_board as m  # noqa

rng = random.Random(1)
LINES, BOARDS, SENT = [], [], []
for file in ('test_meeting_board.py', 'test_meeting_bot.py'):
    for node in ast.walk(ast.parse((MINI / 'tests' / file).read_text())):
        if isinstance(node, ast.Constant) and isinstance(node.value, str) and ' ' in node.value and len(node.value) < 300: LINES.append(node.value)
        if isinstance(node, ast.Dict):
            try: value = ast.literal_eval(node)
            except ValueError: continue
            if 'blocks' in value or 'sections' in value: BOARDS.append(value)
            elif 'what' in value: SENT.append(value)
# What people say in the files' own comments ("Hermes, add a goal: ...") is a test line too.
for file in ('meeting_board.py', 'board_brain.py'): LINES += [s for s in re.findall(r'"([^"\n]{4,120})"', (MINI / file).read_text()) if ' ' in s and '\\' not in s]
LINES = list(dict.fromkeys(LINES))
ASKS = [s for s in LINES if re.search(r'hermes', s, re.I)]
WORDS = sorted({w for s in ASKS for w in s.split()}) + ['board', 'whiteboard', 'the', 'a', 'to', 'on', 'and', 'please', 'Hermes,', 'hey', 'show', 'two', 'first', 'last', 'next',
    'side', 'by', 'add', 'draw', 'chart', 'timeline', 'risk', 'goal', 'at', 'Q', 'one', '2', 'board 2', 'undo', 'recap', 'not', "that's", 'damn', 'ugh,', 'fuck', 'é', 'Straße', '“x”', '?', '!', ',', ':',
    'pros and cons', 'mind map', 'matrix', 'flow', 'retro', 'agenda', 'with', 'for', 'back', 'go', 'called', 'rename', 'pricing', 'hiring', 'launch', 'all', 'of', 'them', 'again', 'circle']
TITLES = ['Hiring', 'Launch plan', 'Pricing', 'Whiteboard', '', 'QBR', 'Q1 launch retro', 'Risks', 'Hire a designer', 'Marketing', 'Refunds', "Kim's ideas", 'Café', 'Board 2', 'New prices']
TYPES = list(m.TYPES)


def line():
    s = rng.choice(ASKS if rng.random() < .7 else LINES)
    if rng.random() < .25: return s
    words = s.split(' ')
    for _ in range(rng.randrange(1, 4)):
        at, how = rng.randrange(len(words) + 1), rng.random()
        if how < .35: words.insert(at, rng.choice(WORDS))
        elif how < .6 and words: words.pop(min(at, len(words) - 1))
        elif how < .8 and words: words[min(at, len(words) - 1)] = rng.choice(WORDS)
        elif how < .9: words = [*words, rng.choice(['and', 'then', '.']), *rng.choice(ASKS).split(' ')]
        elif words: words[min(at, len(words) - 1)] = rng.choice([str.upper, str.lower, str.title])(words[min(at, len(words) - 1)])
        if not words: words = ['Hermes']
    return rng.choice([' ', ' ', ' ', '  ']).join(words)


def moving():
    """A line about which boards are on screen."""
    name = lambda: rng.choice([rng.choice(TITLES), rng.choice(TITLES).lower(), rng.choice(['board 1', 'board two', 'the last board', 'the third board', 'board 9', 'them', 'both', 'the other one', 'that']),
                               'the ' + rng.choice(TITLES).lower() + ' ' + rng.choice(['board', 'one', 'tab', 'whiteboard'])])
    said = rng.choice(['show {a}', 'go back to {a}', 'put {a} and {b} side by side', 'show {a} next to {b}', '{a}', 'show all the boards', 'next board', 'previous board', 'just {a}', 'only {a} please',
                       'rename this board to {a}', 'rename {a} to {b}', 'call this {a}', 'switch to {a}', 'bring up {a}', 'one board', 'full screen', 'side by side', 'split screen', 'show both side by side',
                       'the {a} one', 'open {a} again', 'show {a}, {b} and {a} side by side', 'let me see {a}', 'add a risk to {a}', 'on {a} add a goal', "that's not a circle", 'move this to {a}', 'compare {a} with {b}'])
    said = said.format(a=name(), b=name())
    if rng.random() < .2: said = line()
    return rng.choice(['Hermes, ', 'Hey Hermes, ', '', 'Hermes, can you ', 'Hermes, please ']) + said + rng.choice(['', '', '.', '?', ' please'])


def naming():
    """A request for a board by name."""
    said = ' '.join([rng.choice(['start', 'make', 'draw', "let's do", 'open', 'put up', 'set up', 'another', 'create', 'add', 'start up', 'make a new']), rng.choice(['a', 'an', 'the', 'our', '', 'a quick', 'a new']),
                     rng.choice(['meeting board', 'blank board', 'empty whiteboard', 'agenda', 'decision log', 'action items', 'to-do list', 'pros and cons', 'pros & cons list', 'timeline', 'retro', 'retrospective',
                                 'flow chart', 'process map', 'mind map', 'mindmap', 'priority matrix', 'impact/effort matrix', 'impact vs effort', 'comparison', 'comparison table', 'whiteboard', 'board']),
                     rng.choice(['', '', 'board', 'of ' + rng.choice(TITLES), 'for the ' + rng.choice(TITLES).lower(), 'about ' + rng.choice(TITLES) + '.', 'with pricing and hiring', ': one, two', 'called ' + rng.choice(TITLES), 'please'])])
    return rng.choice(['Hermes, ', 'Hey Hermes, can you ', '', 'Hermes, please ']) + said + rng.choice(['', '.', '?', ' now'])


def number(): return rng.choice([rng.randrange(0, 5000), rng.randrange(-20, 20), round(rng.uniform(-5, 5000), rng.randrange(1, 4)), 1200000, 0, 1.0, 0.1 + 0.2, 1e-7, 123456789.5, '4.6M', '$1,200', '38%', '1.5k', 'lots', '', None])


def text():
    return rng.choice([' '.join(rng.choice(WORDS) for _ in range(rng.randrange(1, 6))), rng.choice(TITLES), '#task do it', '[[Kim]] and [x](y)', 'a\\b', '  two\n lines ', '+3 more on the boards', '12', ''])


def block(i):
    kind = rng.choice([*TYPES, 'unknown'])
    b = {'id': rng.choice([f'b{i}', 'b', f'b{i}']), 'type': kind, 'title': rng.choice([*TITLES, text()])}
    columns = [{'id': f'c{n}', 'name': rng.choice(['Priya', 'Sam', '#1', '', 'Core'])} for n in range(rng.randrange(0, 4))]
    if rng.random() < .9: b['kind'] = rng.choice(list(m.KINDS))
    if kind in ('chart', 'table') and columns: b['columns'] = columns
    if rng.random() < .5: b['unit'] = rng.choice(['$', '$M', '€k', '%', 'leads', '', ' $ ', '£B', '$m'])
    if rng.random() < .7: b['style'] = rng.choice(list(m.STYLES))
    if rng.random() < .3: b['pick'] = rng.choice(['c0', 'c1', 'x'])
    if rng.random() < .3: b['scale'] = rng.choice([5, 10, 0, 'ten'])
    if kind == 'matrix':
        b |= {k: {'low': rng.choice(['Low effort', '', 'cheap']), 'high': rng.choice(['High effort', 'High impact', 'x'])} for k in ('x', 'y') if rng.random() < .8}
        if rng.random() < .6: b['quadrants'] = {q: rng.choice(['Quick wins', '', 'Later #1']) for q in m.QUADRANTS if rng.random() < .8}
    if kind == 'sketch': b |= {k: v for k, v in (('brief', text()), ('svg', '<svg><rect/></svg>'), ('drawing', 'd1'), ('failed', 'no')) if rng.random() < .5}
    items = []
    for n in range(rng.randrange(0, 6)):
        item = {'id': f'i{n}' if rng.random() < .95 else 'i0', 'text': text()}
        for key, make in (('owner', lambda: rng.choice(['Lee', 'Kim #2', ''])), ('due', lambda: rng.choice(['Fri Dec 5', 'this week', ''])), ('level', lambda: rng.choice([*m.LEVELS, '', 'odd'])),
                          ('shape', lambda: rng.choice(m.SHAPES)), ('when', lambda: rng.choice(['Jan', 'Q2', ''])), ('status', lambda: rng.choice([*m.STATUSES, ''])), ('value', number), ('lane', text),
                          ('start', lambda: rng.choice(['Jan', ''])), ('end', lambda: rng.choice(['Mar', ''])), ('target', lambda: rng.choice(['$4.5M', '', 7])), ('trend', lambda: rng.choice([*m.TRENDS, ''])),
                          ('points', lambda: [rng.choice([1, 2.5, 1000, 0.1]) for _ in range(rng.randrange(0, 4))]), ('quadrant', lambda: rng.choice([*m.QUADRANTS, ''])), ('note', text),
                          ('parent', lambda: rng.choice([f'i{rng.randrange(6)}', 'nobody', ''])), ('cells', lambda: {c['id']: rng.choice([number(), rng.randrange(1, 6), 'yes']) for c in columns if rng.random() < .8})):
            if rng.random() < .5: item[key] = make()
        items.append(item)
    b['items'] = items
    if rng.random() < .5: b['links'] = [{'from': f'i{rng.randrange(6)}', 'to': f'i{rng.randrange(6)}', **({'label': text()} if rng.random() < .5 else {})} for _ in range(rng.randrange(0, 4))]
    return b


def board():
    if rng.random() < .15: return copy.deepcopy(rng.choice(BOARDS))
    if rng.random() < .1:
        notes = lambda s: [{'id': f'{s}{n}', 'text': text(), 'owner': 'Lee', 'level': 'high'} for n in range(rng.randrange(0, 3))]
        return {'title': 'Old', 'sections': [{'id': f's{n}', 'title': rng.choice(TITLES), 'kind': rng.choice(m.KINDS), 'notes': notes(f'n{n}')} for n in range(rng.randrange(0, 4))],
                'arrows': [{'from': rng.choice(['s0', 'n00', 'n10', 'x']), 'to': rng.choice(['s1', 'n01', 'n10']), **({'label': 'then'} if rng.random() < .5 else {})} for _ in range(3)]}
    out = {'v': 2, 'title': rng.choice(TITLES), 'blocks': [block(i) for i in range(rng.choice([0, 0, 1, 2, 3, 4]))]}
    if rng.random() < .2: out['recap'] = True
    return out


def boards(least=0): return [board() for _ in range(rng.randrange(least, 5))]
def recent(n): return rng.sample(range(1, n + 2), rng.randrange(0, n + 1))
