"""Prints what Python's `re` finds with each pattern in mini/*.py in made-up texts, one JSON row each: the answers that the
Blood helpers' `selftest` must give too. `patterns.py N [SEED]` makes N texts for each pattern."""
import json, random, re, runpy, sys
from pathlib import Path

MINI = Path(__file__).resolve().parents[2] / 'mini'
sys.path.insert(0, str(MINI))
seen, real = {}, re._compile
MORE = [(r'(a*)*b', 0), (r'(?:a|ab)(?:c|bcd)(d*)', 0), (r'(a)|(b)', 0), (r'(?:x*?)y??', 0), (r'(?<=a )\w+(?!\w)', 0), (r'(?<!ab)c', 0), (r'(?=(a+))a*b', 0),
        (r'^\s*$', re.M), (r'$', 0), (r'\b', 0), (r'(?:(a)|b)*', 0), (r'(?:a?){3}', 0), (r'a{2,3}?', 0), (r'(a|b)*?c', 0), (r'[^\W\d_]+', 0), (r'{x}|a{,2}', 0),
        (r'(?s).+?z', 0), (r'\Aa|z\Z', 0), (r'(?:|a)+', 0), (r'(?:a*)+$', 0), (r'[]a-]+', 0), (r'((?:a|b(?=c))+)', re.I)]


def note(pattern, flags):
    if isinstance(pattern, str) and Path(sys._getframe(2).f_code.co_filename).parent == MINI: seen.setdefault((pattern, int(flags) & int(re.I | re.M | re.S)), None)
    return real(pattern, flags)


# Patterns compiled as the modules load, and the ones written inside their functions.
re._compile = note
import any_answer, auto_update, board_brain, hereby_jobs, live_meeting_brief, live_meeting_health, live_meeting_nudge, live_quick, lml_hermes, lml_notes, lml_numbers, meeting_board, meeting_bot, phone_feed  # noqa
re._compile = real
import ast
for file in MINI.glob('*.py'):
    for call in ast.walk(ast.parse(file.read_text())):
        if isinstance(call, ast.Call) and isinstance(call.func, ast.Attribute) and getattr(call.func.value, 'id', '') == 're' and call.args and isinstance(call.args[0], ast.Constant):
            written = ' '.join(ast.unparse(a) for a in [*call.args[1:], *(k.value for k in call.keywords)])
            if call.func.attr != 'escape': seen.setdefault((call.args[0].value, sum(int(f) for n, f in (('re.I', re.I), ('re.M', re.M), ('re.S', re.S)) if re.search(re.escape(n) + r'\b', written))), None)
mine = [k for k in seen if isinstance(k[0], str)]
rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
COMMON = [' ', ' ', ' ', '\n', ',', '.', '?', '!', "'", '’', ':', '-', '"', '@', '#', '1', '42', '3.5', 'q3', 'the', 'a', 'an', 'to', 'it', 'Hermes', 'hermes,', 'notetaker',
          'board', 'é', 'Straße', '—', '\t', '_', '(', ')', '[[', ']]', 'and', 'new', 'please', 'Kim', '$', '%', 'x', 'b', 'c', 'z', 'aab']


def member(kind, v):
    if kind == 'NEGATE': return '^'
    if kind == 'LITERAL': return re.escape(chr(v))
    if kind == 'RANGE': return f'{re.escape(chr(v[0]))}-{re.escape(chr(v[1]))}'
    letter = str(v).removeprefix('CATEGORY_').removeprefix('NOT_')[0].lower()
    return '\\' + (letter.upper() if 'NOT_' in str(v) else letter)


def fits(tree, fold):
    """A text that a parsed pattern is likely to match."""
    out = ''
    for op, av in tree:
        name = str(op)
        if name == 'LITERAL': out += chr(av).upper() if fold and rng.random() < .3 else chr(av)
        elif name == 'NOT_LITERAL': out += rng.choice([c for c in 'aZ9 .-' if ord(c) != av])
        elif name == 'ANY': out += rng.choice('ab 7.é')
        elif name == 'IN':
            r = re.compile('[' + ''.join(member(str(k), v) for k, v in av) + ']')
            out += rng.choice([c for c in map(chr, [*range(9, 14), *range(32, 127), 233, 8217, 8212]) if r.match(c)] or [''])
        elif name in ('MAX_REPEAT', 'MIN_REPEAT'): out += ''.join(fits(av[2], fold) for _ in range(rng.randint(av[0], min(int(av[1]), av[0] + 3))))
        elif name == 'SUBPATTERN': out += fits(av[-1], fold)
        elif name == 'BRANCH': out += fits(rng.choice(av[1]), fold)
        elif name == 'ASSERT' and av[0] > 0 and rng.random() < .5: out += fits(av[1], fold)
    return out


def text(pattern, flags):
    if rng.random() < .5:
        near = fits(re._parser.parse(pattern, flags), flags & re.I)
        if rng.random() < .3 and near: i = rng.randrange(len(near)); near = near[:i] + rng.choice(COMMON) + near[i + rng.randrange(2):]
        return rng.choice(('', '', '', ' ', 'so ', 'x', '\n', '(')) + near + rng.choice(('', '', '', ' ', '\n', '!', ' then more\n', 'x', near))
    words = re.findall(r'[A-Za-z]{2,}|\d+', re.sub(r'\\[a-zA-Z]|\(\?P<\w+>', ' ', pattern)) or ['a']
    return ''.join(rng.choice(words if rng.random() < .6 else COMMON) + (' ' if rng.random() < .6 else '') for _ in range(rng.randrange(1, 12)))


def spans(found): return [[n for g in range(m.re.groups + 1) for n in ((-1, -1) if m.start(g) < 0 else (len(m.string[:m.start(g)].encode()), len(m.string[:m.end(g)].encode())))] for m in found if m]


for pattern, flags in [*mine, *((p, int(f)) for p, f in MORE)]:
    r, hits = re.compile(pattern, flags), 0
    for _ in range(int(sys.argv[1])):
        s = text(pattern, flags)
        hits += bool(r.search(s))
        print(json.dumps({'pattern': pattern, 'flags': ''.join(c for c, f in (('i', re.I), ('m', re.M), ('s', re.S)) if flags & f), 'in': s,
                          'all': spans(r.finditer(s)), 'starts': spans([r.match(s)]), 'covers': spans([r.fullmatch(s)])}, ensure_ascii=False))
    if not hits: print('never found:', pattern, file=sys.stderr)
print(len(mine), 'patterns', file=sys.stderr)
