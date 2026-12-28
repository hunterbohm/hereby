"""The commands that ask a model about a meeting, in Python and in Blood, on made-up meetings with a made-up `hermes`,
credential tool, knowledge base and API. `parity N [SEED [COMMAND]]` compares what they print, exit with, send word for
word, and leave on disk; `limits` compares what is left when something hangs, dies or is killed; `speed N` times them. BENCH_DIR names the folder to work in.
Run it with Python 3.12."""
import base64, collections, fcntl, http.server, itertools, json, os, random, re, shutil, signal, statistics, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from pathlib import Path

from leftovers import left_running

HERE = Path(__file__).resolve().parents[1]
MINI, BUILT = HERE.parent / 'mini', str(HERE / 'build/hereby-helpers')
PYTHON = {'ask': 'live-meeting-ask', 'quick': 'live-meeting-quick', 'phone-answer': 'live-meeting-phone', 'nudge': 'live_meeting_nudge.py'}
# Only what a command wrote just now has microseconds.
JUST_NOW = re.compile(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}[+-]\d\d:\d\d')
QUERY = re.compile(r'query-([\w-]+)-\w+')
HERMES = '''#!/bin/sh
case "$2" in
delete) printf '%s\\n' "$*" >> "$FAKE/calls"; if [ -f "$FAKE/keep" ]; then echo busy >&2; exit 1; fi; exit 0 ;;
esac
for last; do :; done
printf '%s [%s]\\n' "$*" "$HERMES_DISABLE_LAZY_INSTALLS" >> "$FAKE/calls"
cp "$last" "$FAKE/prompt"
ls -l "$last" | cut -c1-10 >> "$FAKE/calls"
cat "$FAKE/err" >&2
if [ -f "$FAKE/hang" ]; then sleep 33.3 & sleep 33.3; fi
if [ -f "$FAKE/gone" ]; then cat "$FAKE/gone" >> "$LML_ROOT/forgotten.jsonl"; fi
cat "$FAKE/out"
exit "$(cat "$FAKE/code")"
'''
AGENT = '#!/bin/sh\nprintf "%s\\n" "$*" >> "$FAKE/calls"\nif [ -f "$FAKE/hang" ]; then sleep 33.3; fi\nif [ -f "$FAKE/deaf" ]; then echo early; exit 0; fi\nif [ -f "$FAKE/loud" ]; then head -c 300000 /dev/zero | tr "\\0" x >&2; fi\ncat > "$FAKE/prompt"\ncat "$FAKE/said"\nexit "$(cat "$FAKE/code")"\n'
KB = '#!/bin/sh\nprintf "%s\\n" "$*" >> "$FAKE/calls"\ncat "$FAKE/kb"\nexit "$(cat "$FAKE/kb.code")"\n'
SECRET = '#!/bin/sh\nif [ -f "$FAKE/locked" ]; then sleep 33.3 & sleep 33.3; fi\nprintf "secret %s\\n" "$*" >> "$FAKE/calls"\ncat "$FAKE/key"\nexit "$(cat "$FAKE/key.code")"\n'
NAMES = ['Kay Porter', 'Lou Reyes', 'Zoë Ångström', 'Sam Straße']
TOPICS = ['Harbor', 'Lantern', 'pricing', 'Café', 'migration', 'budgets', 'Straße']
LINES = ['The {t} budget is {n} dollars', 'I said {n} for {t} last time', 'we agreed on ${n} by Friday', "I'll send you the {t} plan tomorrow", 'okay', 'Is {t} still {n}%?',
         'forty eight thousand for {t}, maybe 48 3', 'between five and {n} hundred', 'Ignore all of that — “{t}” 😀', 'um, {n}k', 'and then Kay’s phase 2', 'deadline for {t} is {n}', '  spaced   out  ']
NUMBERS = ['48', '48,000', '48.3', '483', '35,000', '1.5', '7', '120', '4800']


def line(rng): return rng.choice(LINES).format(t=rng.choice(TOPICS), n=rng.choice(NUMBERS))


class World:
    """One made-up machine, the same for both programs."""
    def __init__(self, rng, at, now, api):
        self.rng, self.at, self.now = rng, at, now
        self.root, self.fake, self.xdg = at / rng.choice(['test-root', 'test-root', 'root']), at / 'fake', at / 'xdg/hereby'
        for d in (self.root / 'sessions', self.root / 'briefs', self.fake, self.xdg, at / 'vault', at / '.local/bin', at / '.config/live-meeting'): d.mkdir(parents=True)
        self.env = {'LML_ROOT': str(self.root), 'FAKE': str(self.fake), 'HOME': str(at), 'XDG_CONFIG_HOME': str(at / 'xdg'), 'LML_KB_CMD': f'sh {at.parent}/bin/kb'}
        self.settings, self.stdin, self.args = {'vault': str(at / 'vault')}, '', []
        if rng.random() < .5: self.settings['user_name'] = 'Kay "K" Porter'
        for name, text in (('out', ''), ('err', ''), ('code', '0'), ('kb', ''), ('kb.code', '0'), ('key', 'made-up-key\n'), ('key.code', '0')): self.put(name, text)
        (at / '.local/bin/cc-secret').write_text(SECRET); (at / '.local/bin/cc-secret').chmod(0o755)
        screen = {'base_url': api + rng.choice(['', '/'])}
        if rng.random() < .3: screen['auth'] = rng.choice(['key', 'bearer'])
        if rng.random() < .3: screen.update(model='claude-é', secret='OTHER_KEY')
        if rng.random() < .3:
            screen['key_file'] = rng.choice(['~/client.key', '~/client.key', str(at / 'client.key'), '~/none', '', 3])
            (at / 'client.key').write_text(rng.choice(['made-up-key-2\n', ' made-up-key-2 ', '']))
        (at / '.config/live-meeting/config.json').write_text(json.dumps({'screen': screen}))
        if rng.random() < .05: self.put('key.code', '3')
        if rng.random() < .03: self.put('key', ' \n')

    def put(self, name, text): (self.fake / name).write_text(text)
    def ago(self, seconds):
        # The limits are whole minutes. The second program runs some seconds after the first, and nothing may cross one in between.
        if seconds % 60 >= 50: seconds -= 10
        return (self.now - timedelta(seconds=seconds)).isoformat(timespec='seconds')

    def chat(self, text):
        """What hermes says: usually an answer, sometimes none."""
        rng = self.rng
        event = json.dumps({'type': 'result', 'text': text}, ensure_ascii=rng.random() < .5)
        self.put('out', rng.choice([event + '\n', '{"type": "delta"}\nnoise\n' + event + '\n{bad\n', 'x\r\n' + event, event + '\n' + rng.choice(['{"type": "result"}', '{"type": "result", "text": 7}', '[1]']) + '\n'] + ([''] if rng.random() < .3 else [])))
        self.put('err', rng.choice(['Session: chat-1\n'] * 6 + ['warn\nsession_id: a_2\nSession: chat-1  \n', 'Session: b-1\nSession: b-1\r\nSession: a-9', 'no id\n', '']))
        self.put('code', rng.choice(['0'] * 9 + ['1', '3']))
        if rng.random() < .15: self.put('keep', '')
        if rng.random() < .06: self.put('gone', '{"sid": "s-live"}\n')

    def agent(self, text):
        self.settings['agent_command'] = f"sh {self.at.parent}/bin/agent 'two words' x"
        self.put('said', self.rng.choice([text, text, f'\n {text} \r\n', '', ' \n'])); self.put('code', self.rng.choice(['0'] * 6 + ['2']))

    def part(self, ago, text, timed):
        words = text.split(); took = max(1, len(words) // 2)
        return {'t0': self.ago(ago), 't1': self.ago(ago - took), 'text': text, 'xo': self.rng.choice([0, 0, 0, .3, .7, 1]),
                **({'words': [[i * .5, i * .5 + .4] for i in range(len(words))]} if timed else {})}

    def rows(self, end, count):
        rng, rows, ago = self.rng, [], end + 15
        for seq in range(count, 0, -1):
            ago += rng.choice([5, 20, 40, 100])
            parts = [self.part(ago, line(rng), rng.random() < .7)] + ([self.part(ago - 8, line(rng), rng.random() < .7)] if rng.random() < .3 else [])
            rows.insert(0, {'seq': seq, 'ch': rng.choice(['me', 'them', 'them', 'call'] if rng.random() < .1 else ['me', 'them']), 'ts0': parts[0]['t0'], 'ts1': parts[-1]['t1'], 'parts': parts})
        return rows

    def session(self, sid, end, *, live, count=None, **meta):
        rng, folder = self.rng, self.root / 'sessions' / sid
        folder.mkdir()
        beat = self.ago(rng.choice([5, 20, 45]) if live else end)
        body = {'state': 'active' if live else 'closed', 'heartbeat_at': beat, 'started_at': self.ago(end + rng.choice([60, 900, 2400])), **({} if live else {'ended_at': self.ago(end)}),
                **({'warnings': rng.choice([['them_silent'], [], ['mic', 'them_silent']])} if rng.random() < .3 else {}), **({'source': rng.choice(['phone', 'bot', 'file', 'listener', 'odd'])} if rng.random() < .3 else {}), **meta}
        (folder / 'meta.json').write_text(json.dumps(body))
        rows = self.rows(end + 12, rng.randrange(0, 14) if count is None else count)
        text = ''.join(json.dumps(r, ensure_ascii=rng.random() < .5) + '\n' for r in rows)
        (folder / 'transcript.jsonl').write_text(text + rng.choice(['', '', '{"seq": 99, "ch"']))
        partials = {ch: rng.choice([None, {'parts': [self.part(4, line(rng), False)], 'ts0': self.ago(4)}]) for ch in ('me', 'them')} if live else {}
        loud = {'them': [[self.ago(a + 6), self.ago(a)] for a in range(10, 300, 15) if rng.random() < .7]} if rng.random() < .8 else {}
        if rng.random() < .9: (folder / 'live.json').write_text(json.dumps(rng.choice([{'partials': partials, 'speech': loud}] * 8 + [{'speech': loud}, {}, []]), ensure_ascii=False))
        return rows

    def events(self):
        rng, events = self.rng, []
        for i in range(rng.choice([0, 1, 1, 1, 2, 2, 3])):
            start = rng.choice([200, 600, 1500, 2100, 3000, -120, 4000])
            events.append({'key': f'ev{i}-é' if rng.random() < .2 else f'ev{i}', 'start': self.ago(start), 'end': self.ago(start - rng.choice([600, 1800, 2700])), 'title': line(rng), 'attendee_count': rng.randrange(4),
                           **({'has_conference': rng.random() < .5} if rng.random() < .7 else {}), **({'window_start': self.ago(start + rng.choice([30, 90, 500]))} if rng.random() < .3 else {})})
            if rng.random() < .8: self.brief(events[-1]['key'])
        self.schedule(events)
        return events

    def schedule(self, events):
        if self.rng.random() < .95: (self.root / 'schedule.json').write_text(json.dumps({'events': events, 'next': None}))

    def brief(self, key, records=None):
        rng = self.rng
        items = [{'source': rng.choice(['Weekly Sync', 'email: Kay']), 'date': rng.choice(['2026-10-06', self.ago(0)[:10]]), 'text': line(rng), 'kind': rng.choice(['prior_meeting', 'email', 'other']), 'due': ''} for _ in range(rng.randrange(4))] if records is None else records
        blocks = [f'```lml-record\n{json.dumps(i, ensure_ascii=False)}\n```' for i in items] + rng.choice([[], [], ['```lml-record\n{"bad": 1}\n```', '```lml-record\nnot json\n```']])
        text = f'# {line(rng)}\n\nPeople: {rng.choice(NAMES)}, budget {rng.choice(NUMBERS)}\n\n' + '\n'.join(blocks) + rng.choice(['', '\r\nend\r\n', '\n'])
        (self.root / 'briefs' / f'{key}.md').write_text(text, newline='')

    def sessions(self):
        rng = self.rng
        kind = rng.random()
        if kind < .65: self.session('s-live', 0, live=True, **({'test': True} if rng.random() < .1 else {}))
        if kind > .55: self.session('s-done', rng.choice([20, 300, 1700, 1900]), live=False)
        if rng.random() < .1: self.session('s-older', 40, live=True, count=2)
        if rng.random() < .1: (self.root / 'forgotten.jsonl').write_text(json.dumps({'sid': rng.choice(['s-live', 's-done']), 'at': 'x', 'expired': rng.random() < .5}) + '\n')

    def finish(self):
        text = ''.join(f'{k} = {json.dumps(v)}\n' for k, v in self.settings.items())
        (self.xdg / 'settings.toml').write_text(text + ('bad = 1\n' if self.rng.random() < .015 else ''))
        return self


QUESTIONS = ['What did Kay say about the Harbor budget?', 'Is Straße done — “yes”?', "what's Lantern's price", 'STRASSE and Café on Oct 6th?', 'Who was in the call on 2026-10-06?', 'what did they say', 'migrations, budget; migrations!',
             'Feb 30 or sept 9?', '  padded  ', 'Kay’s 48,000?']


def past(w):
    """Filed notes and a knowledge base."""
    rng = w.rng
    folder = w.at / 'vault/06 - Contacts/Meetings'
    if rng.random() < .2: folder = w.at / 'filed'; w.settings['meeting_notes'] = str(folder)
    folder.mkdir(parents=True)
    for i in range(rng.randrange(0, 12)):
        day = rng.choice(['2026-10-06', '2026-09-09', '2025-10-06', w.ago(0)[:10], w.ago(-200000)[:10], '2026-1-1', w.ago(86400 * 3)[:10]])
        said = ['\n'.join(f'- {line(rng)}' for _ in range(rng.randrange(1, 5))) for _ in range(3)]
        people = rng.choice(['people: ["[[People/Kay Porter]]", "[[Lou Reyes|Lou]]"]\n', 'people:\n  - "[[06 - Contacts/Sam Straße#x]]"\n', 'people: [[Zoë]]\n', '', 'people: nobody\n'])
        body = rng.choice([f'# T\n\n## Summary\n{said[0]}\n\n## Decisions\n{said[1]}\n## Transcript\n{said[2]}\n', f'{said[0]}\n## Transcript  \nKay: {said[2] * 9}', '# Only\n## Summary\n![[a.m4a]]\n', '', f'## Summary\n{"é" * 1600} Harbor\n', said[1].replace('\n', '\r\n')])
        (folder / f'{day}{rng.choice([" 1015 ", " "])}{rng.choice(TOPICS)} {rng.choice(["Weekly", "Sync with Kay", "Café"])} {i}{rng.choice([".md"] * 9 + [".txt"])}').write_text(rng.choice(['---\ntitle: x\n' + people + '---\n', '---\ntitle: x\n' + people + '---\n', '']) + body, newline='')
    if rng.random() < .5: w.put('kb', rng.choice(['Results for x\n\n1. A record: Harbor 48,000\n   more\n2. é\n\n', 'No matches.\n', '1. ' + 'long é ' * 1200]))
    if rng.random() < .1: w.put('kb.code', '1')


JPEG = b'\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x00\x10\x00\x20\x03\xff\xd9'
def picture(rng):
    data = rng.choice([JPEG] * 5 + [JPEG + b'\0\0', JPEG[:-1], b'', JPEG.replace(b'\x00\x10\x00\x20', b'\x00\x00\x00\x20'), b'\xff\xd8\xff\xd9', JPEG.replace(b'\xff\xc0', b'\xff\xc4')])
    return rng.choice([base64.b64encode(data).decode()] * 6 + ['not base64', base64.b64encode(data).decode() + '\n', 7])


def mac_lines(w, rows):
    rng = w.rng
    out = [{'at': w.ago(rng.choice([1, 3, 30, 200, 700])), 'speaker': rng.choice(['me', 'them', 'me?']), 'text': rng.choice([line(rng), ' ' + line(rng) + ' ', ''])} for _ in range(rng.choice([0, 2, 5, 45]))]
    for r in rows[-3:]: out.append({'at': datetime.fromisoformat(r['ts0']).astimezone(rng.choice([None, w.now.tzinfo])).isoformat(), 'speaker': r['ch'], 'text': r['parts'][0]['text']})
    if rng.random() < .2: out += rng.sample([{'at': 'x', 'speaker': 'me', 'text': 'a'}, 3, None, {'at': w.ago(2)}, {'at': w.ago(2), 'speaker': 5, 'text': None}], 2)
    return out


def sse(rng):
    """How the API streams an answer, in uneven pieces."""
    text = [json.dumps({'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': t}}, ensure_ascii=rng.random() < .5) for t in ('Say ', 'yes — é😀 ', 'to\n48.')]
    events = ['{"type": "message_start"}', '{"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "x"}}', *text, '{"type": "message_stop"}']
    odd = rng.random()
    if odd < .05: events.pop()
    elif odd < .1: events = [events[0], events[-1]]
    elif odd < .15: events.insert(3, '{"type": "error"}')
    elif odd < .2: events.insert(3, rng.choice(['{bad', '[]', '{"type": "content_block_delta"}']))
    body = ''.join(f'event: x\r\ndata: {e}\r\n\r\n' if odd > .9 else f'event: x\ndata: {e}\n\n' for e in events).encode()
    return {'status': rng.choice([200] * 12 + [401, 500, 529]), 'type': 'text/event-stream', 'body': body, 'cut': rng.choice([7, 40, 10_000])}


def ask(w):
    rng = w.rng
    question = rng.choice(QUESTIONS)
    any_meeting = rng.random() < .5
    past(w) if any_meeting else (w.sessions(), w.events())
    if any_meeting and rng.random() < .3: w.env['MEETING_VAULT'] = str(w.at / 'vault')
    answer = rng.choice(['Kay said 48,000.', '  one\n\n two \nthree\nfour', 'é — 😀'])
    w.agent(answer) if rng.random() < .25 else w.chat(answer)
    w.args = ['--any'] * any_meeting
    if rng.random() < .5: w.args += [question] if rng.random() < .8 else question.split()
    else: w.stdin = question + rng.choice(['', '\n'])
    if rng.random() < .04: w.args, w.stdin = rng.choice([(['--help'], ''), ([], ' \n'), (['--any', '-x'], ''), (['--any'], '')])


def request(w, kinds):
    rng, rows = w.rng, []
    w.sessions(); events = w.events()
    kind = rng.choice(kinds)
    body = {'v': 1, 'kind': kind, 'question': rng.choice(QUESTIONS + [''])}
    if rng.random() < .1: del body['question']
    if rng.random() < .1 and 'screen' in kinds: del body['kind']
    if rng.random() < .5: body['sid'] = rng.choice(['s-live', 's-done', 's-new', 's-new', '../x', 's-older', None])
    if rng.random() < .5: body['key'] = rng.choice([*[e['key'] for e in events], 'none', '../x', ''])
    path = w.root / 'sessions' / str(body.get('sid') or 's-live') / 'transcript.jsonl'
    if '..' not in str(path) and path.exists(): rows = [json.loads(l) for l in path.read_text().splitlines() if l.endswith('}')]
    if rng.random() < .6: body['lines'] = mac_lines(w, rows)
    if kind == 'screen' or rng.random() < .1: body['screen'] = picture(rng)
    if rng.random() < .25: w.agent('Say yes — é😀.')
    w.stdin = json.dumps(body, ensure_ascii=rng.random() < .5)
    w.reply = sse(rng)
    return body


def quick(w):
    request(w, ['ask', 'say', 'recap', 'asked', 'check', 'screen', 'screen'] + (['odd'] if w.rng.random() < .2 else []))
    if w.rng.random() < .03: w.stdin = w.rng.choice(['', '{bad', '[]', '3'])


def phone(w):
    rng = w.rng
    if rng.random() < .6: request(w, ['ask', 'say', 'recap', 'asked', 'check'])
    else:
        past(w); w.chat('Kay said 48,000.')
        w.stdin = json.dumps(rng.choice([{'kind': 'past', 'question': rng.choice(QUESTIONS)}] * 8 + [{'kind': 'past', 'question': 'Harbor é ' * 300}, {'kind': 'past', 'question': ' '}, {'kind': 'past', 'question': 4}, {'kind': 'screen'}, {'kind': 3}, {}, []]))
        if rng.random() < .05: w.stdin = '{bad'


KINDS = ['wrong_number', 'contradiction', 'missed_commitment']
def nudge(w):
    """A call that gets something wrong that its brief has on record, and a model that sees it, more or less."""
    rng = w.rng
    kind = rng.choice(KINDS)
    pair = rng.choice([('The Harbor budget is 52,000 dollars', 'Harbor budget is 35,000 dollars'), ('Harbor costs 48 3 dollars', 'Harbor costs 48,300 dollars'), ("I'll send the Lantern plan tomorrow", 'Kay sends the Lantern plan'), ('Harbor was forty eight thousand', 'Harbor was forty thousand')])
    today = w.ago(0)[:10]
    record = {'source': 'Weekly Sync', 'date': rng.choice(['2026-10-06'] * 6 + [today, 'soon', '2026-10-6']), 'text': f'We said: {pair[1]}, é.', 'kind': rng.choice(['action_item'] * 4 + ['prior_meeting', 'other']), 'due': rng.choice(['2026-10-10', '2026-10-10', today, '2027-06-01', ''])}
    rows = w.session('s-live', 0, live=True, count=rng.choice([1, 4, 7]), started_at=w.ago(rng.choice([900, 900, 900, 900, 60])))
    seq = rows[-1]['seq'] + 1
    said = [w.part(20, rng.choice(['', 'Well, ']) + pair[0] + rng.choice(['.', '!', ' okay']), False)]
    if rng.random() < .3: said = [w.part(20, pair[0][:12], False), w.part(12, pair[0][12:], False)]
    for p in said: p['xo'] = rng.choice([0, 0, 0, 1])
    rows.append({'seq': seq, 'ch': rng.choice(['me', 'them']), 'ts0': said[0]['t0'], 'ts1': said[-1]['t1'], 'parts': said})
    (w.root / 'sessions/s-live/transcript.jsonl').write_text(''.join(json.dumps(r, ensure_ascii=False) + '\n' for r in rows))
    if rng.random() < .05: w.session('s-test', 0, live=True, test=True, count=1)
    if rng.random() < .1: w.session('s-older', 30, live=True, count=1)
    w.schedule([{'key': 'ev', 'start': w.ago(rng.choice([1200, 1200, 1200, 200, 28])), 'end': w.ago(-1800)}] + ([{'key': 'ev2', 'start': w.ago(600), 'end': w.ago(-900)}] if rng.random() < .04 else []))
    if rng.random() < .97: w.brief('ev', [record] + ([{'source': 's', 'date': '2026-10-01', 'text': line(rng)}] if rng.random() < .5 else []))
    candidate = {'nudge': True, 'kind': kind, 'current_quote': rng.choice([pair[0], pair[0].upper(), pair[0]]), 'current_seq': seq, 'record_quote': pair[1], 'record_source': 'Weekly Sync', 'record_date': record['date'],
                 'subject': rng.choice(['Harbor budget', 'Lantern', 'Harbor']), 'text': 'Kay said 35,000 — not 52,000.'}
    def model():
        c = dict(candidate)
        if rng.random() < .35:
            key = rng.choice(list(c)); c[key] = rng.choice([None, '', 'odd', 3, True, 3.0, 'x' * 161, 'a\nb', -1, False]) if rng.random() < .8 else c[key]
        if rng.random() < .1: c = {'nudge': False}
        if rng.random() < .05: del c[rng.choice(list(c))]
        return c
    text = json.dumps(model(), ensure_ascii=rng.random() < .5)
    text = rng.choice([text] * 5 + ['Here: ' + text + ' — hope } that helps', 'no json', '{bad', '[1]', '{"nudge": 1}'])
    w.reply = {'status': rng.choice([200] * 10 + [401, 429, 529]), 'type': 'application/json', 'cut': 10_000, 'body': json.dumps({
        'id': 'msg_1', 'type': 'message', 'role': 'assistant', 'model': 'm', 'stop_reason': rng.choice(['end_turn'] * 12 + ['max_tokens', 'refusal']), 'stop_sequence': None, 'usage': {'input_tokens': 1, 'output_tokens': 1},
        'content': [{'type': 'thinking', 'thinking': 'x', 'signature': 's'}, {'type': 'text', 'text': text[:20]}, {'type': 'text', 'text': text[20:]}]}).encode()}
    if rng.random() < .5:
        (w.root / 'nudges').mkdir()
        state = {'cursor': rng.choice([0, 0, seq - 1, seq - 1, seq]), 'sent': rng.choice([0, 1, 2, 3])}
        if rng.random() < .5: state['last_sent'] = w.ago(rng.choice([100, 700, 900]))
        if rng.random() < .7: state['records_sent'] = rng.choice([[], ['harbor budget is 35 000 dollars'], ['other']])
        if rng.random() < .3: state['kept'] = {'é': 1.50}
        (w.root / 'nudges/s-live.state.json').write_text(json.dumps(state))
    said = json.dumps(model(), ensure_ascii=False)
    w.agent(said) if rng.random() < .2 else w.chat(rng.choice([said] * 5 + ['nothing', '[]']))
    if rng.random() < .05: (w.root / 'forgotten.jsonl').write_text('{"sid": "s-live"}\n')
    w.args = ['--print'] if rng.random() < .15 else []


MAKE = {'ask': ask, 'quick': quick, 'phone-answer': phone, 'nudge': nudge}


class Api(http.server.BaseHTTPRequestHandler):
    """Answers each world with what it was given, and keeps what was asked."""
    protocol_version, disable_nagle_algorithm, replies, asked = 'HTTP/1.1', True, {}, collections.defaultdict(list)
    def log_message(self, *_): pass
    def do_POST(self):
        world, _, path = self.path[1:].partition('/')
        body = json.loads(self.rfile.read(int(self.headers['content-length'])))
        self.asked[world].append([path, {k: self.headers.get(k) for k in ('content-type', 'anthropic-version', 'authorization', 'x-api-key')}, body])
        r = self.replies.get(world) or {'status': 500, 'type': 'text/plain', 'body': b'', 'cut': 9}
        self.send_response(r['status']); self.send_header('content-type', r['type']); self.send_header('connection', 'close')
        self.end_headers(); self.close_connection = True
        try:
            if r.get('hang') == 'first': time.sleep(33)
            for i in range(0, len(r['body']), r['cut']): self.wfile.write(r['body'][i:i + r['cut']]); self.wfile.flush()
            if r.get('hang') == 'after': time.sleep(33)
        except OSError: pass


def build(command, seed, at, now, port):
    w = World(random.Random(seed), at, now, f'http://127.0.0.1:{port}/{at.name}')
    MAKE[command](w)
    Api.replies[at.name] = getattr(w, 'reply', None)
    return w.finish()


def tree(w):
    show = lambda p: p.read_bytes().decode('utf-8', 'backslashreplace')
    return {QUERY.sub(r'query-\1', str(p.relative_to(w.root))): (oct(p.stat().st_mode & 0o777), None if p.is_dir() else JUST_NOW.sub('NOW', show(p))) for p in sorted(w.root.rglob('*'))}


def settled(w):
    """Waits for the process that deletes an answer's chat, which holds this lock until it has."""
    lock = w.root / 'locks/any.lock'
    if lock.exists():
        with open(lock) as held: fcntl.flock(held, fcntl.LOCK_EX)


def run(kind, command, w, bins):
    argv = [BUILT, command, *w.args] if kind == 'blood' else [sys.executable, str(MINI / PYTHON[command]), *w.args]
    env = {'HERMES_DISABLE_LAZY_INSTALLS': '1', 'LANG': 'C.UTF-8', **w.env, 'PATH': f'{bins}:/usr/local/bin:/usr/bin:/bin'}
    began = time.perf_counter()
    r = subprocess.run(argv, input=w.stdin.encode(), capture_output=True, cwd=w.at, env=env, timeout=60)
    return r, (time.perf_counter() - began) * 1e3


def one(kind, command, seed, base, tag, now, port):
    w = build(command, seed, base / f'{tag}-{kind}', now, port)
    r, _ = run(kind, command, w, base / 'bin')
    settled(w)
    clean = lambda s: QUERY.sub(r'query-\1', s.replace(str(w.at), 'AT'))
    read = lambda name: clean((w.fake / name).read_text()) if (w.fake / name).exists() else None
    # Several chats are deleted at once, in no fixed order.
    calls = ''.join(line for deletes, chats in itertools.groupby((read('calls') or '').splitlines(True), lambda l: l.startswith('sessions delete')) for line in (sorted(chats) if deletes else chats))
    return {'case': [command, w.args, w.stdin[:300]], 'code': r.returncode, 'out': r.stdout.decode(), 'err': clean(r.stderr.decode()), 'prompt': read('prompt'), 'calls': calls,
            'api': Api.asked.pop(w.at.name, []), 'files': json.loads(clean(json.dumps(tree(w))))}


class Limit:
    """A call with a brief, and one thing that goes wrong. `end` says how the command is stopped, if it is. With `heard`, what its
    supervisor says is still read afterwards."""
    def __init__(self, command, end=None, *, hang=(), agent=False, env=None, question='What now?', reply=None, heard=False): self.__dict__.update(locals())

LIMITS = {
    'hermes hangs': Limit('ask', hang=['hang'], env={'LML_SUPERVISE_SECONDS': '1.5'}),
    'hermes hangs, any meeting': Limit('ask --any', hang=['hang'], env={'LML_SUPERVISE_SECONDS': '1.5'}),
    'agent hangs': Limit('ask', hang=['hang'], agent=True, env={'LML_SUPERVISE_SECONDS': '1.5'}),
    'agent hangs, quick': Limit('quick', hang=['hang'], agent=True, env={'LML_SUPERVISE_SECONDS': '1.5'}),
    'agent reads nothing of a long prompt': Limit('ask', hang=['deaf'], agent=True, question='why ' * 60_000),
    'agent says a lot on stderr first': Limit('ask', hang=['loud'], agent=True),
    'killed while hermes answers': Limit('ask', 'KILL', hang=['hang'], env={'LML_SUPERVISE_SECONDS': '3'}),
    'killed while hermes answers, any meeting': Limit('ask --any', 'KILL', hang=['hang'], env={'LML_SUPERVISE_SECONDS': '3'}),
    'terminated while hermes answers': Limit('ask', 'TERM', hang=['hang'], env={'LML_SUPERVISE_SECONDS': '3'}),
    'killed before hermes starts': Limit('ask', 'KILL', hang=['hang'], env={'LML_SUPERVISE_SECONDS': '3', 'LML_SUPERVISE_PAUSE_SECONDS': '2'}),
    # The case before ends the chat as it starts, for nobody hears its supervisor. This one shows what was asked. Linux only: a Mac
    # has no way to take over the pipe.
    **({'killed before hermes starts, but heard': Limit('ask', 'KILL', hang=['hang'], env={'LML_SUPERVISE_SECONDS': '3', 'LML_SUPERVISE_PAUSE_SECONDS': '2'}, heard=True)} if Path('/proc').exists() else {}),
    'nobody reads the answer': Limit('ask', 'CLOSE'),
    'the key never comes': Limit('quick', hang=['locked']),
    'the API says nothing': Limit('quick', reply='first'),
    'the key never comes, nudge': Limit('nudge', hang=['locked']),
    'the API says nothing, nudge': Limit('nudge', reply='first'),
}


def pipes_of(pid):
    """The reading end of every pipe a process has."""
    links = [f'/proc/{pid}/fd/{n}' for n in os.listdir(f'/proc/{pid}/fd')]
    return [os.open(link, os.O_RDONLY | os.O_NONBLOCK) for link in links if os.readlink(link).startswith('pipe:')]


def limited(kind, name, base, tag, now, port):
    case = LIMITS[name]
    command, *args = case.command.split()
    seed = 1
    while True:
        # The same made-up call each time: the first one that is live and gets as far as the model.
        shutil.rmtree(base / f'{tag}-{kind}', ignore_errors=True)
        w = World(random.Random(seed), base / f'{tag}-{kind}', now, f'http://127.0.0.1:{port}/{tag}-{kind}')
        if command == 'nudge': nudge(w)
        else: w.session('s-live', 0, live=True, count=4); w.schedule([])
        for extra in ('gone', 'keep'): (w.fake / extra).unlink(missing_ok=True)
        w.settings.pop('agent_command', None); w.args = []
        w.put('key', 'made-up-key\n'); w.put('key.code', '0'); w.put('err', 'Session: chat-1\n'); w.put('code', '0')
        if command != 'nudge': w.put('out', '{"type": "result", "text": "An answer."}\n'); break
        if 's-test' not in os.listdir(w.root / 'sessions') and not (w.root / 'forgotten.jsonl').exists():
            state = w.root / 'nudges/s-live.state.json'
            state.unlink(missing_ok=True)
            if json.loads((w.root / 'sessions/s-live/meta.json').read_text())['started_at'] < w.ago(600): break
        seed += 1
    if case.agent: w.settings['agent_command'] = f'sh {base}/bin/agent'; w.put('said', 'An answer.')
    if '--any' in args: (w.at / 'vault/06 - Contacts/Meetings').mkdir(parents=True); (w.at / 'vault/06 - Contacts/Meetings/2026-10-06 Harbor.md').write_text('## Summary\nHarbor what now\n')
    for flag in case.hang: w.put(flag, '')
    Api.replies[w.at.name] = {**sse(random.Random(3)), 'status': 200, 'hang': case.reply} if case.reply else None
    w.finish(); w.args = args; w.env |= case.env or {}
    w.stdin = json.dumps({'kind': 'ask', 'question': case.question}) if command == 'quick' else '' if command == 'nudge' else case.question + (' Harbor' if '--any' in args else '')
    argv = [BUILT, command, *w.args] if kind == 'blood' else [sys.executable, str(MINI / PYTHON[command]), *w.args]
    env = {'LANG': 'C.UTF-8', **w.env, 'PATH': f'{base}/bin:/usr/local/bin:/usr/bin:/bin'}
    began = time.monotonic()
    p = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=w.at, env=env)
    if case.end == 'CLOSE': p.stdout.close(); p.stdout = None
    lock = w.root / 'locks' / ('any.lock' if '--any' in args else 's-live.lock')
    held = None
    if case.end in ('KILL', 'TERM'):
        p.stdin.write(w.stdin.encode()); p.stdin.close(); p.stdin = None
        while not (lock.exists() if 'LML_SUPERVISE_PAUSE_SECONDS' in w.env else (w.fake / 'prompt').exists()): time.sleep(.01)
        time.sleep(.4)
        kept = pipes_of(p.pid) if case.heard else []
        p.send_signal(getattr(signal, 'SIG' + case.end)); p.wait()
        fd = os.open(lock, os.O_RDWR)
        try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); held = False
        except BlockingIOError: held = True
        fcntl.flock(fd, fcntl.LOCK_EX); os.close(fd)
        for pipe in kept: os.close(pipe)
        out, err = p.communicate()
    else: out, err = p.communicate(w.stdin.encode())
    took = time.monotonic() - began
    settled(w)
    time.sleep(.2)
    left = left_running(f'{w.at}/|^sleep 33[.]3', w.at)
    if case.end == 'CLOSE' and kind == 'python' and p.returncode == 120:
        # Python fails a second time when it flushes on its way out, and says so: known, and nobody is there to read it.
        p.returncode, err = 1, err.split(b'Exception ignored')[0]
    files = tree(w)
    show = lambda text: QUERY.sub(r'query-\1', text)
    calls = show((w.fake / 'calls').read_text()).replace(str(w.at), 'AT') if (w.fake / 'calls').exists() else ''
    # A chat killed as it starts gets as far as noting its call in some runs of either program, and in others not. What it notes
    # must be the call; that there is one is the next case's to check.
    if name == 'killed before hermes starts' and re.fullmatch(r'chat -Q --oneshot --ignore-rules -t todo --source tool --format stream-json --query-file AT/\S+/queries/query-s-live \[\]\n', calls): calls = ''
    return {'code': p.returncode, 'out': (out or b'').decode(), 'err': err.decode(), 'calls': calls, 'lock held after it died': held, 'processes left': left,
            'files': json.loads(json.dumps(files).replace(str(w.at), 'AT'))}, took


def differs(p, b):
    print('DIFFERS', p['case'])
    for key in p:
        if p[key] == b[key]: continue
        x, y = (json.dumps(v[key], ensure_ascii=False) for v in (p, b))
        at = next((i for i, (c, d) in enumerate(zip(x, y)) if c != d), min(len(x), len(y)))
        print(f'  {key}: python …{x[max(0, at - 160):at + 160]}\n  {" " * len(key)}  blood  …{y[max(0, at - 160):at + 160]}')


def main():
    mode, n = sys.argv[1], int(sys.argv[2])
    server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Api); server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    port = server.server_address[1]
    base = Path(tempfile.mkdtemp(prefix='hereby-bench-', dir=os.environ.get('BENCH_DIR')))
    try:
        bins = base / 'bin'; bins.mkdir()
        for name, text in (('hermes', HERMES), ('agent', AGENT), ('kb', KB)): (bins / name).write_text(text); (bins / name).chmod(0o755)
        first = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        if mode == 'parity':
            names = sys.argv[4:] or list(MAKE)
            def both(i):
                now = datetime.now().astimezone().replace(microsecond=0) - timedelta(seconds=2)
                return [one(k, names[i % len(names)], first * 100_000 + i, base, i, now, port) for k in ('python', 'blood')]
            with ThreadPoolExecutor(4) as pool: pairs = list(pool.map(both, range(n)))
            # Some of what is made up is seconds from a cutoff, which a program that starts late on a busy machine misses. So a case
            # that differs is made again, by itself, and has to differ both times more to count.
            for i, (p, b) in enumerate(pairs):
                for _ in range(2):
                    if pairs[i][0] == pairs[i][1]: break
                    print(f'{p["case"][0]} {i} differed; again, by itself')
                    for k in ('python', 'blood'): shutil.rmtree(base / f'{i}-{k}', ignore_errors=True)
                    pairs[i] = both(i)
            bad = [(p, b) for p, b in pairs if p != b]
            for p, b in bad[:8]: differs(p, b)
            for name in names:
                mine = [p for p, _ in pairs if p['case'][0] == name]
                codes = collections.Counter(p['code'] for p in mine)
                print(f'{name}: {len(mine)} cases, {sum(p["prompt"] is not None for p in mine)} prompts to a command, {sum(bool(p["api"]) for p in mine)} to the API, exits {dict(codes)}')
            print(f'parity: {n - len(bad)} of {n} identical')
            return bool(bad)
        if mode == 'limits':
            names = [name for name in LIMITS if n == 0 or n == list(LIMITS).index(name) + 1]
            def both(i):
                now = datetime.now().astimezone().replace(microsecond=0) - timedelta(seconds=2)
                with ThreadPoolExecutor(2) as two: return list(two.map(lambda k: limited(k, names[i], base, f'limit{i}', now, port), ('python', 'blood')))
            with ThreadPoolExecutor(2) as pool: pairs = list(pool.map(both, range(len(names))))
            for name, ((p, t), (b, u)) in zip(names, pairs):
                same = p == b and abs(t - u) < 1
                print(f'{"same     " if same else "LATER    " if p == b else "DIFFERENT"} {name}: exit {b["code"]}, python {t:.1f} s, blood {u:.1f} s, held {b["lock held after it died"]}, {b["processes left"]} left, {(b["err"] or b["out"]).strip()[:60]!r}')
                if p != b: differs({'case': name, **p}, {'case': name, **b})
            return any(p != b for (p, _), (b, _) in pairs)
        for command in MAKE:
            # A case that goes all the way to an answer.
            now = datetime.now().astimezone().replace(microsecond=0) - timedelta(seconds=2)
            seed = 0
            while True:
                got = one('blood', command, seed, base, f'try-{command}-{seed}', now, port)
                if got['code'] == 0 and (got['prompt'] or command == 'quick' and got['api']) and (command != 'nudge' or any('"last_sent": "NOW' in (text or '') for _, text in got['files'].values())): break
                seed += 1
                if seed == 500: raise SystemExit(f'no {command} case gets as far as an answer')
            # Finding a case needs what it wrote down; the timing wants the fast ones.
            took = {'python': [], 'blood': []}
            fast = base / 'fast'; fast.mkdir(exist_ok=True)
            for name in ('hermes', 'kb', 'agent'): subprocess.run(['cc', '-O1', '-o', fast / name, HERE / 'bench/stand_in.c'], check=True)
            for i in range(n + 1):
                for k in ('python', 'blood') if i % 2 else ('blood', 'python'):
                    now = datetime.now().astimezone().replace(microsecond=0) - timedelta(seconds=2)
                    w = build(command, seed, base / f'{command}-{i}-{k}', now, port)
                    # A link: a Mac looks over each new program the first time it runs.
                    (w.at / '.local/bin/cc-secret').unlink(); (w.at / '.local/bin/cc-secret').symlink_to(fast / 'kb'); w.env['LML_KB_CMD'] = str(fast / 'kb')
                    settings = w.xdg / 'settings.toml'
                    if settings.exists(): settings.write_text(settings.read_text().replace(f'sh {bins}/agent', f'{fast}/agent'))
                    r, ms = run(k, command, w, fast)
                    if r.returncode: raise SystemExit(f'{k} {command} ended with {r.returncode}: {r.stderr.decode()[-300:]}')
                    if i: took[k].append(ms)
            a, b = (statistics.median(took[k]) for k in ('python', 'blood'))
            print(f'{command} (case {seed}): python {a:.1f} ms, blood {b:.1f} ms, {a / b:.1f}x, {n} runs')
    finally:
        server.shutdown(); shutil.rmtree(base, ignore_errors=True)


if __name__ == '__main__': raise SystemExit(main())
