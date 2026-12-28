"""Prints what Python makes of the numbers in random speech and of who said it, one JSON row each: the answers that the
Blood helpers' `selftest` must give too. `speech.py N [SEED]`."""
import json, random, sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'mini'))
from lml_attribute import attribute
from lml_numbers import annotate, numbers

PIECES = ('0 1 5 7 10 12 48 50 99 100 120 1200 15000 007 1,200 12,000 1,234,567 1,23 48-3 48.3 48 3 2.50 0.5 3. .5 5k 5K 4.8k 1.5m 2M 20% 20 percent $ £ € $5 $ 40 €1,000.50 dollars dollar pounds euro '
          'zero one two three five nine ten twelve fifteen nineteen twenty twenty-five forty-eight forty eight fifty ninety-nine hundred thousand million a an and between both '
          'one hundred a hundred and five two hundred fifty thousand 3 thousand percent % budget price phase paid fee the we it Kim said is about , . ; : ? ! - – ( ) \n \t é ß İ １２ ４ ² x9 9x v2.1 2026-10-21 10:30 '
          '12345678901234567890 1234567890123456789012345678901234567890 0.000000000000000000000000000001 000 0k').split(' ')
WORDS = 'the budget is forty eight thousand okay Straße STRASSE send it by Friday, 48 3 deal! don’t we\'ll I'.split()
AT = datetime(2026, 10, 23, 16, 0, tzinfo=timezone(timedelta(hours=-5)))
rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)


def speech(low, high): return ''.join(rng.choice(PIECES) + rng.choice([' ', ' ', ' ', '', '-', '  ']) for _ in range(rng.randrange(low, high)))


def exact(value):
    _, digits, power = value.as_tuple()
    digits = ''.join(map(str, digits)).lstrip('0')
    bare = digits.rstrip('0')
    return f'{bare} e{power + len(digits) - len(bare)}' if bare else '0 e0'


def count():
    text = speech(0, 14)
    against = [[text if rng.random() < .1 else speech(1, 10), f'brief, {i}'] for i in range(rng.randrange(4))]
    partial = rng.random() < .3
    found = [[n.raw, exact(n.value), n.digits, n.unit, n.shorthand] for n in numbers(text)]
    try: noted = annotate(text, against, partial=partial)
    except ArithmeticError: noted = 'broken: InvalidOperation'
    return {'count': text, 'against': against, 'partial': partial, 'found': found, 'noted': noted}


def stamp(s): return (AT + timedelta(seconds=s)).isoformat()


def part(at, words, timed):
    length = len(words) * .4
    return {'t0': stamp(at), 't1': stamp(at + length), 'text': rng.choice(['', ' ']) + ' '.join(words), 'xo': rng.choice([0, 0, .2, .5, .9, 1]),
            **({'words': [[round(i * .4, 3), round(i * .4 + rng.choice([.2, .4, .6]), 3)] for i in range(len(words) - (rng.random() < .05))]} if timed else rng.choice([{}, {'words': None}]))}


def label():
    rows, at = [], 0.0
    for seq in range(rng.randrange(1, 9)):
        words = [rng.choice(WORDS) for _ in range(rng.randrange(0, 9))]
        ch, timed = rng.choice(['me', 'them', 'them', 'call']), rng.random() < .8
        parts = [part(at, words, timed)] + ([part(at + 4, [rng.choice(WORDS)], timed)] if rng.random() < .3 else [])
        rows.append({'seq': seq, 'ch': ch, 'parts': parts, **({'partial': rng.random() < .3} if rng.random() < .7 else {})})
        if ch == 'them' and rng.random() < .6:
            heard = words if rng.random() < .5 else [w for w in words if rng.random() < .8] + [rng.choice(WORDS)]
            rows.append({'seq': 50 + seq, 'ch': 'me', 'parts': [part(at + rng.choice([0, .3, .9, 1.5]), heard, rng.random() < .8)]})
        at += rng.choice([1.0, 3.5, 6])
    rng.shuffle(rows)
    loud = {'them': [[stamp(s), stamp(s + rng.choice([-1, 1, 2.5, 5]))] for s in range(0, int(at) + 1, 3) if rng.random() < .8]} if rng.random() < .85 else {}
    source = rng.choice(['listener', 'listener', 'listener', 'phone'])
    return {'rows': rows, 'speech': loud, 'source': source, 'parts': attribute(rows, loud, source)}


for i in range(int(sys.argv[1])): print(json.dumps(label() if i % 3 == 0 else count(), ensure_ascii=False))
