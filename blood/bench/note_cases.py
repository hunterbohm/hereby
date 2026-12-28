"""Prints what Python makes of odd dates, note text and front matter, one JSON row each: the answers that the Blood
helpers' `selftest` must give too. `cases N` adds N random texts built from Markdown pieces."""
import json, random, sys, unicodedata
from pathlib import Path
# Older versions refuse 24:00, which the Python that Hereby runs on takes for the next midnight.
if sys.version_info < (3, 14): sys.exit('note_cases.py needs Python 3.14 or later')
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'mini'))
import lml_notes as n
from lml_common import dt

DATES = ['2026-10-13T10:15:00-05:00', '2026-10-13T10:15:00Z', '2026-10-13 10:15+00:00', '2026-10-13T10:15:00.123456-05:00',
         '2026-10-13T10:15:00.5Z', '2026-10-13T10:15:00,25Z', '2026-10-13', '2026-10-13T10:15', '20261013T101500Z', 'soon', '',
         '2026-02-30T10:00:00Z', '2026-10-13T24:00:00Z', '2026-10-13T10:15:00+0530', '2026-10-13T10:15:00-05', '2026-13-01T00:00Z',
         '2026-10-13T10:15:00.1234567Z', '2026-10-13T10:15:60Z', ' 2026-10-13T10:15:00Z', '2024-02-29T23:59:59.999999+14:00']
PIECES = ['[[Straße]]', '[[STRASSE]]', '[[', ']]', '|', '[', ']', '(', ')', '![[', '#', '# ', '## Summary\n', '## Decisions\n', '> ', '> [!note]\n', '- ', '* ', '- [ ] ',
          '1. ', '**', '__', '~~', '`', '\n', '\n', ' ', ' ', '\t', 'word', 'Kay Porter', 'a/b#c', 'é', '“Q', 'Yes.', 'No! ', 'Key points:',
          '---\n', 'people: ', 'title: x\n', '"', "'", ',', ':', '\r\n', '\u00a0', '…', '2026']


def date(text):
    try: return dt(text).isoformat()
    except ValueError: return None


def row(text):
    front, body = n.front_matter(text)
    return {'text': text, 'plain': n.plain(text), 'clip': n.clip(text, 20), 'items': n.section_items(text), 'front': front, 'body': body,
            'raw_front': n.front_text(text), 'section': n.section(text, ['Summary']), 'links': sorted(n.links(text))}


rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
for d in DATES: print(json.dumps({'date': d, 'iso': date(d)}, ensure_ascii=False))
# Every character Unicode has given a meaning, a few hundred at a time.
known = [chr(c) for c in range(1, 0x110000) if unicodedata.category(chr(c)) not in ('Cn', 'Cs', 'Co')]
for i in range(0, len(known), 256):
    text = ''.join(known[i:i + 256])
    print(json.dumps({'case': text, 'folded': text.casefold()}, ensure_ascii=False))
for _ in range(int(sys.argv[1])):
    text = ''.join(rng.choice(PIECES) for _ in range(rng.randrange(1, 22)))
    print(json.dumps(row(('---\n' if rng.random() < .3 else '') + text), ensure_ascii=False))
