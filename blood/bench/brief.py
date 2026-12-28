"""The meeting briefs in Python and in Blood, on made-up calendars, notes and old meetings, with a made-up collector and
`hermes`. `parity N [SEED]` runs both twice on each and compares what they say, ask for and leave on disk; `speed N` times
them. BENCH_DIR names the folder to work in. It needs a Python of 3.11 or later."""
import json, os, random, re, shutil, statistics, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MINI, BUILT = HERE.parent / 'mini', str(HERE / 'build/hereby-helpers')
# Only what a command wrote just now has microseconds.
JUST_NOW = re.compile(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{6}[+-]\d\d:\d\d')
HERMES = '''#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE/calls"
case "$2" in
list) cat "$FAKE/tagged.$4" 2>/dev/null; if [ -f "$FAKE/unlisted" ]; then exit 1; fi; exit 0 ;;
delete) if [ -f "$FAKE/keep" ] && [ "$(cat "$FAKE/keep")" = "$3" ]; then echo busy >&2; exit 1; fi; exit 0 ;;
esac
'''
COLLECTOR = '''import json, os, sys
from datetime import datetime
from beside import words
FAKE = os.environ['FAKE']
WANT = json.load(open(FAKE + '/calendar.json', encoding='utf-8'))
ACCOUNTS = ['own@example.test']


def note(*what):
    with open(FAKE + '/calls', 'a', encoding='utf-8') as f: print(*what, file=f)
    if WANT['fail'] == what[0]: raise RuntimeError('PRIVATE TITLE')


note('import')
def collect_events(minutes):
    note('events', minutes, ACCOUNTS)
    print('from the collector', file=sys.stderr, flush=True)
    return WANT['raw'], WANT['health']
def normalize_attendees(raw): note('attendees'); return raw.get('people', [])
def event_key(raw, start): return raw.get('id') or raw.get('summary', '') + start.isoformat()
def parse_event_dt(value): return datetime.fromisoformat(value.replace('Z', '+00:00')) if isinstance(value, str) and 'T' in value else None
def extract_terms(raw, people): return words(raw.get('summary')) + [p.get('email') for p in people]
def collect_gmail_context(terms, people): note('mail', terms, len(people), ACCOUNTS); return WANT['mail']
'''
PEOPLE = [('Kay Porter', 'kay@harbor.test'), ('Lou Reyes', 'Lou@Lantern.test'), ('Zoë Ångström', 'zoe@straße.test'), ('Sam Straße', 'sam@example.test'), ('Me', 'me@example.test'), ('lee', 'lee@harbor.test'), ('', 'nobody@x.test')]
TITLES = ['Harbor budget', 'Weekly Sync', 'Straße — “kickoff” 😀', 'WEEKLY SYNC', 'Lantern 1:1', '']
PLACES = ['', '123 Main St', 'Join: https://us02web.zoom.us/j/123?pwd=x (Zoom)', 'https://maps.example.test/x or https://TEAMS.microsoft.com/l/1', 'http://notzoom.us/j/1', 'https://zoom.us:443/j/2 <https://zoom.us/j/3>']
WORDS = 'the Harbor budget is 48,000 by 2026-10-02 and Kay’s é plan “ships” 😀 later'.split()


def said(rng, low=2, high=12): return ' '.join(rng.choice(WORDS) for _ in range(rng.randrange(low, high)))


class World:
    """One made-up machine, the same for both programs."""
    def __init__(self, seed, at, now):
        rng = self.rng = random.Random(seed)
        self.at, self.now = at, now
        self.root, self.fake, self.vault = at / 'root', at / 'fake', at / 'vault'
        for d in ('root/sessions', 'root/briefs', 'root/hermes_map', 'root/nudges', 'root/queries', 'fake', 'xdg/hereby', '.config/live-meeting', 'tools'): (at / d).mkdir(parents=True)
        (at / 'tools/collect.py').write_text(COLLECTOR)
        (at / 'tools/beside.py').write_text('def words(text): return (text or "").split()\n')
        self.env = {'LML_ROOT': str(self.root), 'FAKE': str(self.fake), 'HOME': str(at), 'XDG_CONFIG_HOME': str(at / 'xdg')}
        settings = {'vault': str(self.vault), 'calendar_collector': rng.choice(['~/tools/collect.py', str(at / 'tools/collect.py')])}
        if rng.random() < .5: settings['calendars'] = [' Me@Example.test ', 'other@example.test', 'me@example.test']
        if rng.random() < .3: settings['emails'] = ['SAM@example.test']
        if rng.random() < .3: settings['domains'] = ['Harbor.test']
        self.days = settings['retention_days'] = rng.choice([14, 14, 3, 1, 400])
        if rng.random() < .8: self.projects(); settings['project_map'] = str(at / 'map.tsv')
        filed = self.vault / '06 - Contacts/Meetings'
        if rng.random() < .2: filed = rng.choice([at / 'filed', self.vault / '06 - Contacts/Calls']); settings['meeting_notes'] = str(filed)
        if rng.random() < .95: self.people(); self.meetings(filed)
        if rng.random() < .02: del settings['calendar_collector']
        if rng.random() < .02: settings['retention_days'] = 10**6
        if rng.random() < .02: settings['odd'] = 1
        (at / 'xdg/hereby/settings.toml').write_text(''.join(f'{k} = {json.dumps(v)}\n' for k, v in settings.items()))
        self.calendar(self.events())
        self.shared()
        self.cached()
        self.old()

    def put(self, path, text, age=None):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text if isinstance(text, bytes) else text.encode())
        if age is not None: self.age(path, age)
    def age(self, path, days): t = self.now.timestamp() - days * 86400; os.utime(path, (t, t))
    def at_s(self, seconds): return (self.now + timedelta(seconds=seconds)).isoformat(timespec='seconds')
    def day(self, days): return (self.now - timedelta(days=days)).date().isoformat()

    def projects(self):
        rng = self.rng
        hq = self.at / 'hq'
        self.put(hq / 'status.md', 'CLIENT STATE é ' * rng.choice([2, 300])); self.put(self.at / 'plan.txt', 'Plan\r\nline ' * 9)
        self.put(self.vault / 'Projects/Harbor.md', 'PROJECT é STATE ' * rng.choice([3, 300])); self.put(self.vault / 'Projects/Lantern.v2', 'v2')
        rows = ['vault_note\tclient\troute\ttarget\tcode_surface\tnote'] + rng.sample([f'Projects/Harbor.md\tHarbor Co\tx\t{hq}\t-\tx', f'Projects/Harbor\tEXAMPLE\tx\t{self.at}/plan.txt', 'Projects/Lantern.v2\tLantern\tx\t-', 'Missing\t"Straße\tGmbH ""x"""\tx\t~/plan.txt', '"Projects/Harbor.md"tail\tmulti\t"a\nb"\t', '',
                                                                                    '\tStraße\tx\t~/hq/', f'{self.at}/plan.txt\tOps\tx\t./\t\t\tmore\tand more', 'Projects/caf\udce9\tCafé\t'], rng.randrange(1, 9))
        if rng.random() < .05: rows[0] = rng.choice(['', 'client\tvault_note\tclient', 'client\tx'])
        self.put(self.at / 'map.tsv', rng.choice(['\n', '\r\n']).join(rows).encode('utf-8', 'surrogateescape') + rng.choice([b'', b'\n']))

    def people(self):
        rng = self.rng
        for name, email in PEOPLE:
            if not name or rng.random() < .3: continue
            front = ''.join(rng.sample([rng.choice(['types: [person]', 'types:\n  - person\n  - vendor', 'types: person', 'types: [company]', 'types: "personal"']), rng.choice(['org: "[[Harbor Co|HC]]"', 'org: Harbor Co', "org: [\"[[Straße]]\", O'Neil \"x\", é\\n]", '']),
                                        rng.choice(['role: Lead', 'role:', '']), f'email: {email}', rng.choice(['aliases: ["[[KP]]", Kay]', 'aliases:\n  - "[[Lou]]"', ''])], 5)).replace('email', '\nemail').replace('org', '\norg').replace('role', '\nrole').replace('aliases', '\naliases').replace('types', '\ntypes')
            self.put(self.vault / '06 - Contacts' / rng.choice(['Work', 'Work/.old', 'Friends.md', '']) / f'{name}.md', '---\n' + re.sub('\n+', '\n', front).strip() + '\n---\n' + (said(rng) + '\n') * rng.choice([1, 40]))
        if rng.random() < .2: self.put(self.vault / '06 - Contacts/Work/Broken.md', b'---\ntypes: [person]\nemail: kay@harbor.test\n---\ncaf\xe9')

    def meetings(self, folder):
        rng = self.rng
        for i in range(rng.randrange(0, 14)):
            date = rng.choice([self.day(rng.randrange(1, 60)), self.day(rng.randrange(1, 60)), self.day(3), self.day(0), self.day(-3), '2026-1-1', '', self.day(9) + 'T10:00'])
            front = [f'date: {date}'] * bool(date) + [rng.choice(['people: ["[[Kay Porter]]", "[[Work/Lou Reyes|Lou]]"]', 'people:\n  - "[[KP]]"', 'people: [[sam strasse]]', 'people: nobody', 'types: x'])]
            if rng.random() < .3: front.append(f'event_id: "e{rng.randrange(6)}"')
            if rng.random() < .6: front.append(rng.choice(['project: "[[Projects/Harbor|H]]"', 'project: [[Lantern.v2]]', 'project: ["[[Harbor]]", "[[Missing#x]]"]', 'project: Ops', 'project: []', 'project: "straße"']))
            if rng.random() < .3: front.append(rng.choice(['org: "[[Example]]"', 'org: [Harbor Co, "[[Straße]]"]']))
            body = ''.join(rng.sample([f'## Summary\n{said(rng, 2, 60)}\n\n', f'##  decisions \n\n- {said(rng)}\n', f'## Action items\n- [ ] {said(rng)}\n- [x] done {said(rng)}\n\n  - {said(rng)}\u2028* {said(rng)}\n', f'## Next steps\n{said(rng)}\n', f'## Notes\n{said(rng, 9, 90)}\n', '# Title\n'], rng.randrange(0, 6)))
            text = ('---\n' + '\n'.join(front) + '\n---\n' if rng.random() < .95 else '') + body
            self.put(folder / rng.choice(['', '', 'Meetings', '2026']) / f'{rng.choice([date[:10] + " 1000 ", date[:10] + " - ", date[:10] + " ", ""])}{rng.choice(TITLES)}{rng.choice(["", "", f" {i}"]) or ("" if rng.random() < .5 else str(i))}.md', text.replace('\n', '\r\n') if rng.random() < .1 else text)

    def events(self):
        rng, raw = self.rng, []
        for i in range(rng.randrange(0, 7)):
            # Kept away from the limits, for the second program runs some seconds after the first.
            start = rng.choice([100, 300, 300, 500, 900, 7000, 80_000, 90_000, 90_000, 200_000, -100, -1000, -5000])
            e = {'id': f'e{i}', 'summary': rng.choice(TITLES), 'start': self.at_s(start), 'end': self.at_s(start + rng.choice([900, 1500, 3600, 5400, -60])), 'people': [
                {k: v for k, v in (('name', name), ('email', rng.choice([email, email.upper(), email])), ('self', email.startswith('me@')), ('response', rng.choice(['accepted', 'Declined', None]))) if rng.random() < .95}
                for name, email in rng.sample(PEOPLE, rng.choice([0, 1, 2, 3, 5]))]}
            if rng.random() < .3: e['people'].append({'name': 'Room 1', 'email': 'room@resource.calendar.google.com'})
            if rng.random() < .3: e['startLocal'], e['endLocal'] = (datetime.fromisoformat(e[k]).astimezone(datetime.now().astimezone().tzinfo).isoformat() for k in ('start', 'end'))
            if rng.random() < .3: e['hangoutLink'] = rng.choice(['https://meet.google.com/abc', '', None, 'tel:1'])
            if rng.random() < .3: e['conferenceData'] = rng.choice(['bad', {}, {'entryPoints': None}, {'entryPoints': [3, {'entryPointType': 'phone', 'uri': 'tel:+1555'}, {'entryPointType': 'video', 'uri': 'https://zoom.us/j/9'}]}])
            if rng.random() < .5: e['location'] = rng.choice(PLACES + [None])
            if rng.random() < .2: e['iCalUID'] = rng.choice(['uid-1', f'uid-{i}'])
            if rng.random() < .1: e['id'] = rng.choice(['a/b', 'é ü', None, 'e0'])
            if rng.random() < .08: e['status'] = 'cancelled'
            if rng.random() < .05: e.update(start='2026-10-13', end='2026-10-14'); e.pop('startLocal', None); e.pop('endLocal', None)
            if rng.random() < .05: e['summary'] = None; e['title'] = 'from title'
            if rng.random() < .01: e['people'].append({'name': 'x', 'email': None})
            if rng.random() < .01: e['start'] = e['start'][:19]
            e['extra'] = rng.choice([None, 1.50, 1e30, {'z': 1, 'a': ['é😀', '\x7f\x01"\\'], 'B': True}, 12345678901234567890])
            raw.append(e)
        return raw

    def calendar(self, raw):
        rng = self.rng
        mail = [{k: v for k, v in {'id': rng.choice([f't{i}', i]), 'account': rng.choice(['me@example.test', None]), 'subject': said(rng), 'snippet': said(rng, 5, 60),
                 'date': rng.choice([str(int((self.now.timestamp() - 86400 * rng.randrange(0, 20)) * 1000)), str(int(self.now.timestamp()) - 86400 * rng.randrange(0, 20)), int(self.now.timestamp()) - 90000, self.now.isoformat(), self.at_s(-86400 * 4), self.day(5), self.day(6) + ' about noon', 'soon', '', None, '9' * 30, self.at_s(86400 * 2)])}.items() if rng.random() < .97 or k in ('subject', 'snippet')} for i in range(rng.choice([0, 1, 4, 14]))]
        health = rng.choice([{'ok': True, 'status': 'ok'}] * 12 + [{'ok': True, 'status': 'partial'}] * 4 + [{'ok': False, 'status': 'failed'}, {}])
        fail = rng.choice([''] * 25 + ['import', 'events', 'attendees', 'mail'])
        self.put(self.fake / 'calendar.json', json.dumps({'raw': raw, 'health': health, 'mail': mail, 'fail': fail}))

    def shared(self):
        rng = self.rng
        folder = self.at / 'shared'
        if rng.random() < .4: self.put(self.at / '.config/live-meeting/config.json', json.dumps({'shared_briefs_dir': rng.choice(['~/shared', str(folder)])}))
        for i in range(4):
            if rng.random() < .7: self.put(folder / f'e{i}.md', rng.choice([f'---\ndate: {self.day(1)}\n---\n', f'---\ndate: soon\n---\n', '']) + f'# Shared\n{said(rng, 3, rng.choice([9, 2500]))}\n' + rng.choice(['## Commitments\n- Send é plan\n', '## Your open commitments\nCall Kay\n## More\nx\n', '']))

    def cached(self):
        rng, rows = self.rng, []
        for i in range(rng.randrange(0, 5)):
            start = rng.choice([-100, -1000, -5000, 300, 7000])
            row = {'key': rng.choice([f'e{i}', f'old{i}']), 'start': self.at_s(start), 'end': self.at_s(start + rng.choice([900, 3600, 4700, 4300])), 'has_conference': rng.random() < .5, 'attendee_count': rng.randrange(4)}
            if rng.random() < .7: row |= {'others': 1, 'title': 'Old é', 'meeting_url': None, 'event_id': row['key'], 'vocabulary': ['Kay'], 'people': ['Kay']}
            if rng.random() < .5: row['window_start'] = self.at_s(start - rng.choice([100, 30, 400]))
            if rng.random() < .01: del row['attendee_count']
            rows.append(row)
        for e in json.loads((self.fake / 'calendar.json').read_text())['raw']:
            if rng.random() < .3 and e.get('id') and 'T' in e['start']: rows.append({'key': e['id'], 'start': e['start'], 'end': e['end'], 'has_conference': False, 'attendee_count': 2, 'window_start': (datetime.fromisoformat(e['start']) - timedelta(seconds=45)).isoformat()})
        if rng.random() < .8: self.put(self.root / 'schedule.json', rng.choice([json.dumps({'v': 1, 'at': self.at_s(-600), 'kept': 'é', 'events': rows}, ensure_ascii=False)] * 20 + ['{bad', '{}', '[]']))
        if rng.random() < .3: self.put(self.root / 'briefs/.fingerprints.json', rng.choice(['{"e0": "x", "é": "y"}', '{bad', '[]']))

    def old(self):
        """Meetings, chats and files on both sides of retention, some already half deleted."""
        rng, gone = self.rng, []
        near = [self.days - .5, self.days + .5, 0, self.days * 3]
        many = rng.randrange(0, 6)
        for i in range(many):
            sid, folder = f's{i}', self.root / f'sessions/s{i}'
            meta = rng.choice([{'ended_at': self.at_s(-86400 * rng.choice(near)), 'started_at': self.at_s(-86400 * 900)}] * 5 + [{'started_at': self.at_s(-86400 * rng.choice(near))}, {}, {'ended_at': 'x'}] + ([[]] if many == 1 else []))  # It stops the others, whichever come after it.
            self.put(folder / 'meta.json', json.dumps(meta) if rng.random() < .95 else '{bad'); self.put(folder / 'transcript.jsonl', '{}\n')
            self.age(folder, rng.choice(near))
            if rng.random() < .4: self.put(self.fake / f'tagged.lm-{sid}', f'Preview  Last  ID\n────  ──  ──\nx  1  tagged_{i}\n')
            if rng.random() < .6: self.put(self.root / f'hermes_map/{sid}.jsonl', json.dumps({'id': f'chat-{i}', 'at': self.at_s(0)}) + '\n')
            if rng.random() < .3: self.put(self.root / f'nudges/{sid}.state.json', '{}')
        for i in range(rng.randrange(0, 3)):
            rows = [{'id': f'lone-{i}', **({'at': self.at_s(-86400 * rng.choice(near))} if rng.random() < .8 else {})} for _ in range(rng.randrange(0, 3))]
            self.put(self.root / f'hermes_map/lone{i}.jsonl', ''.join(json.dumps(r) + '\n' for r in rows), rng.choice(near))
        for i, part in enumerate(['briefs/e1.md', 'briefs/x.md', 'nudges/x.log', 'queries/query-any-1', 'queries/.hidden']):
            if rng.random() < .5: self.put(self.root / part, 'OLD', rng.choice(near))
        for i in range(rng.randrange(0, 5)):
            gone.append({'sid': rng.choice([f's{i}', f's{i}', f'lone{i}', f'away{i}']), 'at': self.at_s(-86400 * rng.choice(near)), **({'expired': True} if rng.random() < .6 else {}), **({'note': 'é😀'} if rng.random() < .1 else {})})
        if rng.random() < .02: gone.append({'sid': 'a/b', 'at': self.at_s(0)})
        if gone: self.put(self.root / 'forgotten.jsonl', ''.join(json.dumps(g, ensure_ascii=False) + '\n' for g in gone)
                           # The next line added to a half written one is lost with it. Which one that is hangs on the order of deleting.
                           + ('' if any((self.root / 'sessions').iterdir()) or any((self.root / 'hermes_map').iterdir()) else rng.choice(['', '{"sid": "s0"'])))
        if rng.random() < .15: self.put(self.root / f'deletions/{rng.choice(["s0", "away9"])}.json', rng.choice(['{"ids": ["left-1"]}', '{"ids": []}', '']))
        if rng.random() < .1: self.put(self.fake / 'keep', rng.choice(['chat-0', 'tagged_1', 'left-1']))
        if rng.random() < .03: self.put(self.fake / 'unlisted', '')
        if rng.random() < .3: self.put(self.root / 'maintenance.json', json.dumps({'date': rng.choice([self.day(0), self.day(0), self.day(1)])}))


def tree(w):
    out = {}
    for p in sorted(w.root.rglob('*')):
        text = None if p.is_dir() else JUST_NOW.sub('NOW', p.read_bytes().decode('utf-8', 'backslashreplace'))
        # Python deletes in the order the disk lists the folder, so the list of what was deleted has no order to compare.
        if p.name == 'forgotten.jsonl': text = sorted(text.split('\n'))
        out[str(p.relative_to(w.root))] = [oct(p.stat().st_mode & 0o777), text, not p.is_dir() and time.time() - p.stat().st_mtime < 3600]
    return out


def tick(kind, w, bins):
    argv = [BUILT, 'brief'] if kind == 'b' else [sys.executable, str(MINI / 'live_meeting_brief.py')]
    env = {'LANG': 'C.UTF-8', **w.env, 'HEREBY_PYTHON': sys.executable, 'PATH': f'{bins}:/usr/bin:/bin'}
    began = time.perf_counter()
    r = subprocess.run(argv, input=b'', capture_output=True, cwd=w.at, env=env, timeout=120)
    return r, (time.perf_counter() - began) * 1e3


def one(kind, seed, base, tag, now):
    # Names of one length: a brief is cut at so many bytes, and its paths count.
    w = World(seed, base / f'{tag}-{kind}', now)
    ticks = []
    for again in range(2):
        r, _ = tick(kind, w, base / 'bin')
        calls = w.fake / 'calls'
        ticks.append({'code': r.returncode, 'out': r.stdout.decode(), 'err': r.stderr.decode(), 'calls': sorted(calls.read_text().split('\n')) if calls.exists() else None, 'files': tree(w)})
        calls.unlink(missing_ok=True)
        if w.rng.random() < .6: w.calendar(w.events() if w.rng.random() < .3 else json.loads((w.fake / 'calendar.json').read_text())['raw'])
    return json.loads(json.dumps(ticks).replace(str(w.at), 'AT'))


def differs(tag, p, b):
    for n, (x, y) in enumerate(zip(p, b)):
        for key in x:
            if x[key] == y[key]: continue
            print('DIFFERS', tag, f'tick {n + 1}', key)
            if key != 'files': print('  python', repr(x[key])[-600:], '\n  blood ', repr(y[key])[-600:]); continue
            for name in sorted({*x[key], *y[key]}):
                u, v = (json.dumps(t[key].get(name), ensure_ascii=False) for t in (x, y))
                if u == v: continue
                at = next((i for i, (c, d) in enumerate(zip(u, v)) if c != d), min(len(u), len(v)))
                print(f'  {name}: python …{u[max(0, at - 150):at + 150]}\n  {" " * len(name)}  blood  …{v[max(0, at - 150):at + 150]}')
        if x != y: return


def main():
    what, count, seed = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 1
    base = Path(tempfile.mkdtemp(prefix='brief-', dir=os.environ.get('BENCH_DIR')))
    (base / 'bin').mkdir(); (base / 'bin/hermes').write_text(HERMES); (base / 'bin/hermes').chmod(0o755)
    now = datetime.now().astimezone()
    try:
        if what == 'parity':
            def both(i):
                p, b = (one(kind, f'{seed}-{i}', base, f'{i:05}', now) for kind in 'pb')
                for kind in 'pb': shutil.rmtree(base / f'{i:05}-{kind}', ignore_errors=True)
                return i, p, b
            same = briefs = failed = 0
            with ThreadPoolExecutor(3) as pool:
                for i, p, b in pool.map(both, range(count)):
                    if p == b: same += 1
                    else: differs(i, p, b)
                    briefs += sum(name.startswith('briefs/') and name.endswith('.md') and f[2] for name, f in p[0]['files'].items())
                    failed += p[0]['code'] != 0
            print(f'{same}/{count} the same; {briefs} briefs written and {failed} first ticks failed')
            return same != count
        subprocess.run(['cc', '-O1', '-o', base / 'bin/hermes', HERE / 'bench/stand_in.c'], check=True)
        took, again = {'p': [], 'b': []}, {'p': [], 'b': []}
        for i in range(count):
            for kind in ('pb', 'bp')[i % 2]:
                w = World(f'speed-{i}', base / f'{i:05}-{kind}', now)
                # Some calendars cannot be read; only the briefs that went all the way count.
                for of in (took, again):
                    r, ms = tick(kind, w, base / 'bin')
                    if r.returncode == 0: of[kind].append(ms)
        for name, of in (('brief, first run', took), ('brief, again', again)): print(f'{name}: python {statistics.median(of["p"]):.1f} ms, blood {statistics.median(of["b"]):.1f} ms, medians of {len(of["p"])} and {len(of["b"])} that worked; load {os.getloadavg()[0]:.1f}')
    finally: shutil.rmtree(base, ignore_errors=True)


if __name__ == '__main__': raise SystemExit(main())
