"""`live-meeting-phone-sync` in Python and in Blood, on made-up meetings, notes and calendars and a made-up push command.
`parity N [SEED]` compares what they print, exit with, push and leave, over a few runs with changes in between; `speed N`
times them."""
import json, os, random, re, shutil, statistics, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MINI, BUILT = HERE.parent / 'mini', HERE / 'build/hereby-helpers'
FEED_AT = re.compile(r'(\{"type": "feed", "v": 1, "at": )"[^"]*"')
# Keeps the first lines it is given, says which, and ends as it is told to.
PUSH = '''#!/bin/sh
for last; do :; done
lands=$(cat "$FAKE/lands"); printf '%s\\n' "started $0 $*" >> "$FAKE/pushed"
[ "$lands" = 0 ] || sed -n "1,${lands}p" "$last" > "$FAKE/got.$$"
[ "$lands" = 0 ] && cat "$last" > /dev/null
[ -f "$FAKE/got.$$" ] && { cat "$FAKE/got.$$" >> "$FAKE/pushed"; sed -n 's/^{"key": "\\([^"]*\\)".*/\\1\\tid\\t1/p' "$FAKE/got.$$"; rm "$FAKE/got.$$"; }
echo 'no tab here'; printf '\\377\\n'
exit "$(cat "$FAKE/exit")"
'''
WORDS = ['Kim', 'agreed', 'the **pilot**', 'starts in [[Notes/November|Nov]].', 'Send', '2026-10-16', 'é', '—', 'cost: $5', '[x]', '`code`', '"quoted"', 'Later!', 'Then', '\U0001f600', 'x' * 60, '(session s1)', '12026-10-167', '2026-1-1', '\ttab', 'https://a.example/b?c=d']
HEADS = ['## Summary', '## Decisions', '## Action items', '## Next steps', '## summary  ', '##  Decisions', '### Summary', '## Other', '## Transcript', '## Transcript \t', '## Transcripts', '# Title']
SPOKEN = ['[08:25:10] Kim: Hello there.', '[8:25] Sam Lee:words', '[08:25:20]\tKim : a: b', '[25:61:00] Kim: late', '[08:25:10]   : nobody', '[08:25:10]: none', '[08:25:10] : one blank', '[8:2] Kim: no', '[08:25:10] ' + 'n' * 81 + ': long',
          '[08:25:10] ' + 'n' * 80 + ': fits', 'goes on here', '  and here ', '', '[08:25:30] Kim:', '[08:25:31] Kim:  ', '[108:25] Kim: x', '[23:59:59] É: ' + 'w' * 2100, '[00:00] Kim: ok\x0cpage', '[08:25:10] Kim no colon']
TASKS = ['- [ ] Send the SOW by 2026-10-16', '- [x] Share the deck', '  * [X]  Two  2026-10-1 2026-11-02', '- [ ]', '- [ ]  ', '-[ ] no', '- [-] no', '+ [ ] **Bold** [[Kim|K]] due 2026-10-16.', '> - [ ] quoted', '- plain', '- [ ] a2026-10-16']
PEOPLE = ['people: ["[[Kim Lee]]", "[[Contacts/Sam Ro|Sam]]"]', 'people:\n  - "[[Kim Lee]]"\n  - "[[A, B]]"', 'people: "[[Kim#x]]"', 'people: nobody', 'people: []', 'people:', '']


def put(path, text):
    path.parent.mkdir(parents=True, exist_ok=True); path.unlink(missing_ok=True); path.write_bytes(text if isinstance(text, bytes) else text.encode())


def line(rng, most=12): return ' '.join(rng.choice(WORDS) for _ in range(rng.randrange(1, most)))


def note(rng, now, day, big=False):
    front = []
    start = datetime.fromisoformat(f'{day}T{rng.randrange(24):02d}:15:00') if re.fullmatch(r'20\d\d-(0[1-9]|1[0-2])-([01]\d|2[0-8])', day) else now.replace(tzinfo=None)
    zone = rng.choice(['', '', '-05:00', '+05:30', 'Z'])
    if rng.random() < .85: front.append(f'start: {start.isoformat()}{zone}')
    if rng.random() < .8: front.append(f'end: {(start + timedelta(minutes=30)).isoformat()}{zone}')
    if rng.random() < .1: front.append('start: tomorrow')
    front.append(rng.choice(PEOPLE)); rng.shuffle(front)
    body = []
    for head in rng.sample(HEADS, rng.randrange(6)):
        body.append(head)
        for _ in range(rng.randrange(6)): body.append(rng.choice([lambda: rng.choice(TASKS), lambda: '- ' + line(rng, 90), lambda: line(rng), lambda: '', lambda: '![[Views/tasks.base#All]]'])())
    if rng.random() < .7:
        body.append('## Transcript'); body += [rng.choice(SPOKEN) for _ in range(rng.randrange(12))]
        if big: body += [f'[08:{i // 60 % 60:02d}:{i % 60:02d}] Kim: line {i} ' + 'é"' * 40 for i in range(3000)]
    text = '\n'.join(['---', *front, '---', *body] if rng.random() < .93 else body) + rng.choice(['\n', ''])
    if rng.random() < .06: text = text.replace('\n', '\r\n')
    return text.encode() if rng.random() > .04 else text.encode() + b'\xff'


def name(rng, now):
    day = (now - timedelta(days=rng.choice([-2, -1, 0, 0, 1, 1, 2, 5, 29, 30, 31, 60]))).date().isoformat()
    return rng.choice([f'{day} 0{rng.randrange(8, 10)}{rng.randrange(10, 60)} {rng.choice(["Kim call", "Budget é", "Sync"])}.md'] * 14 + [f'{day}.md', 'Plan.md', '2026-13-45 0900 Odd.md', '.md', f'{day} 0900 No.txt', f'{day}x.md'])


def event(rng, now, key):
    start = now + timedelta(hours=rng.choice([-3, -.4, 1, 2, 2, 35, 37]), minutes=rng.choice([0, 7]))
    e = {'key': key, 'start': start.isoformat(), 'end': (start + timedelta(hours=1)).isoformat(), 'title': rng.choice(['Sync', 'Budget "é"', '', None]), 'attendee_count': rng.choice([2, 2, 5, 1, 0, None, '3']), 'has_conference': rng.choice([True, False]), 'event_id': rng.choice(['evt', 'evt2', '', None]),
         'people': rng.choice([['Kim Lee'], ['Kim', ' Sam Ro ', '', 4], [f'P{i}' for i in range(33)], [], None, 'ab', 7]), 'meeting_url': rng.choice(['https://meet.example/x', '', None, 5]), 'ical_uid': rng.choice(['uid', '', None, 5])}
    for gone in rng.sample(list(e), rng.choice([0, 0, 0, 1, 2])): del e[gone]
    return e


def change(rng, at, now):
    """Some of what the feed is made from, made or made anew."""
    root, vault = at / 'root', at / 'my vault'
    meetings = vault / '06 - Contacts/Meetings'
    if rng.random() < .8:
        events = [event(rng, now, k) for k in rng.sample(['a', 'b', 'é/x', 'c', 4, 'd'], rng.randrange(6))] + rng.choice([[], [], [5]])
        put(root / 'schedule.json', rng.choice([json.dumps({'events': events, 'next': rng.choice([None, event(rng, now, 'next')])})] * 9 + ['{bad']))
    for k in 'ab': 
        if rng.random() < .5: put(root / f'briefs/{k}.md', '# Brief\n' + ''.join('```lml-record\n' + json.dumps({'source': 's', 'date': '2026-10-01', 'kind': kind, 'text': 'T\n' + line(rng, 40)}) + '\n```\n' for kind in rng.sample(['prior_meeting', 'action_item', 'email'], 2)))
    meetings.mkdir(parents=True, exist_ok=True)
    for old in sorted(meetings.iterdir()):
        if rng.random() < .15: old.rmdir() if old.is_dir() else old.unlink()
    for _ in range(rng.choice([0, 1, 3, 6, 6, 30])): put(meetings / name(rng, now), note(rng, now, name(rng, now)[:10], rng.random() < .01))
    if rng.random() < .1: (meetings / '2026-12-01 0900 A folder.md').mkdir(exist_ok=True)
    notes = sorted(p.name for p in meetings.iterdir())
    for p in notes:
        if rng.random() < .04 and (meetings / p).is_file(): (meetings / p).chmod(0)
    if rng.random() < .8:
        sids = ['s1', 's2', 's3', 's4']
        filed = {n: rng.choice([{'note_id': f'lm-{rng.choice(sids)}'}] * 5 + [{'note_id': 'granola-1'}, {'note_id': 'lm-'}, {}, 4]) for n in notes if rng.random() < .4}
        reviews = {f'slug{i}': {'note_id': rng.choice(['lm-s1', 'lm-s2', 'granola-1', '', 5]), 'created_at': rng.choice(['2026-10-13', '2026-10-12', None]), **rng.choice([{}, {'review_id': 'r-1'}, {'id': 9}, {'review_id': '', 'id': 'i'}]), **({'meeting': rng.choice(notes)} if notes and rng.random() < .8 else {})} for i in range(rng.randrange(4))}
        put(at / 'processing.json', rng.choice([json.dumps({'listener': {'processed': []}, 'filed': filed, 'granola': {'reviews': reviews}})] * 12 + ['[]', '{"filed": []}']))
    put(at / 'calendar.json', json.dumps({'events': {'evt': {'path': f'06 - Contacts/Meetings/{rng.choice(notes or ["x"])}'}, 'evt2': rng.choice([4, {'path': 'gone.md'}])}}))
    for sid in ('s1', 's2', 's3'):
        if rng.random() < .5:
            end = now - timedelta(hours=rng.randrange(1, 90))
            meta = {'state': 'closed', 'heartbeat_at': end.isoformat(), 'started_at': (end - timedelta(minutes=30)).isoformat(), 'ended_at': end.isoformat(), 'relay_id': rng.choice(['relay-1', '', None, 5]), 'test': rng.random() < .05}
            put(root / f'sessions/{sid}/meta.json', json.dumps(meta))
            put(root / f'sessions/{sid}/marks.jsonl', ''.join(json.dumps({'at': (end - timedelta(minutes=m)).isoformat()}) + '\n' for m in range(rng.choice([0, 2, 33]))) + '{"at": 5}\n')
            put(root / f'sessions/{sid}/transcript.jsonl', ''.join(json.dumps({'ts0': (end - timedelta(minutes=m)).isoformat(), 'ts1': (end - timedelta(minutes=m - 1)).isoformat(), 'text': line(rng)}) + '\n' for m in range(20, 0, -1)))
        elif rng.random() < .2: shutil.rmtree(root / f'sessions/{sid}', ignore_errors=True)
    if rng.random() < .3: put(root / 'forgotten.jsonl', ''.join(json.dumps({'sid': rng.choice(['s1', 's2', 's4']), 'at': 'x', **({'expired': True} if rng.random() < .6 else {})}) + '\n' for _ in range(2)))
    if rng.random() < .3:
        for i in range(3): put(vault / f'02 - Planning/Task Records/t{i}.md', f'---\ntitle: Task {i}\nstatus: todo\npeople: ["[[Kim Lee]]"]\ndue: 2026-1{i}-01\n---\n')
    put(at / 'fake/lands', rng.choice(['99', '99', '99', '0', '1', '3', '26'])); put(at / 'fake/exit', '0')
    if (at / 'fake/lands').read_text() != '99': put(at / 'fake/exit', '3')


def steps(rng, at, now, env):
    base = at.parent
    if rng.random() < .3: env['CALENDAR_SYNC_TZ'] = rng.choice(['America/Chicago', 'Asia/Kolkata', 'Nowhere/Here'])
    if rng.random() < .1: put(at / 'xdg/hereby/settings.toml', rng.choice([f'meeting_notes = "{at}/my vault/06 - Contacts/Meetings"\n', 'bad = 1\n', f'meeting_notes = "{at}/no such"\n']))
    how = rng.random()
    more = ['--command', f"'{base}/a push/push' phone push"]
    if how < .2: env['HEREBY_PHONE_PUSH_CMD'], more = f"'{base}/a push/push' now", []
    elif how < .35: env['HEREBY_BIN'], more = f'{base}/a push/push', []
    elif how < .38: more = ['--command', rng.choice(['/no/such/push', "'open", str(at)])]
    out = []
    for _ in range(rng.choice([1, 2, 3, 4])):
        out += [lambda: change(rng, at, now), more + (['--backfill'] if rng.random() < .15 else [])]
        if rng.random() < .5: out.append(more)
    if rng.random() < .1: out.append(lambda: put(at / 'root/phone/pushed.json', rng.choice(['{bad', '{"hashes": []}', '{"hashes": {"feed": 5, "meeting:gone": "x", "meeting:0": "", "odd": "y"}}'])))
    out.append(more)
    return out


def one(kind, at, seed, now, make):
    rng, base = random.Random(seed), at.parent
    (at / 'fake').mkdir(parents=True); (at / 'home').mkdir(); put(at / 'fake/lands', '99'); put(at / 'fake/exit', '0')
    env = {'HOME': str(at / 'home'), 'PATH': '/usr/bin:/bin', 'LML_ROOT': str(at / 'root'), 'XDG_CONFIG_HOME': str(at / 'xdg'), 'FAKE': str(at / 'fake'), 'MEETING_VAULT': str(at / 'my vault'), 'MEETING_PROCESSING_STATE': str(at / 'processing.json'), 'CALENDAR_SYNC_STATE': str(at / 'calendar.json'),
           'HEREBY_REVIEW_REPO': str(at / 'none'), 'TMPDIR': str(at / 'home'), 'TZ': 'America/Chicago', 'LANG': 'C.UTF-8'}
    clean = lambda s: FEED_AT.sub(r'\1"NOW"', s.replace(str(at), 'AT').replace(str(base), 'BASE'))
    ran = []
    for args in make(rng, at, now, env):
        if callable(args): args(); continue
        words = [str(base / 'repo/blood/build/hereby-helpers'), 'phone-sync'] if kind == 'blood' else [sys.executable, str(base / 'repo/mini/live-meeting-phone-sync')]
        r = subprocess.run([*words, *args], capture_output=True, text=True, cwd=at, timeout=60, env=env, stdin=subprocess.DEVNULL)
        err = clean(r.stderr); last = err.strip().splitlines()[-1] if err.strip() else ''
        if 'Traceback' in err: err = last.split(': ', 1)[1] if 'SettingsError' in last else last.split(':')[0]
        elif re.match(r'[A-Z]\w+(Error|Expired): ', last): err = last.split(':')[0]
        pushed = at / 'fake/pushed'
        files = {str(p.relative_to(at)): (oct(p.stat().st_mode & 0o777), None if p.is_dir() else clean(p.read_text())) for d in ('root/phone', 'home') for p in sorted((at / d).rglob('*'))}
        ran.append({'case': [clean(a) for a in args], 'code': r.returncode, 'out': r.stdout, 'err': err.strip(), 'pushed': clean(pushed.read_text('utf-8', 'replace')) if pushed.exists() else '', 'files': files})
        pushed.unlink(missing_ok=True)
    return ran


def show(name, p, b):
    """From just before the first place they differ."""
    p, b = str(p), str(b)
    i = max(next((i for i, (x, y) in enumerate(zip(p, b)) if x != y), min(len(p), len(b))) - 160, 0)
    print(f'  {name}: python {p[i:i + 420]!r}\n  {" " * len(name)}  blood  {b[i:i + 420]!r}')


def main():
    mode, n = sys.argv[1], int(sys.argv[2])
    base = Path(tempfile.mkdtemp(prefix='hereby-bench-', dir=os.environ.get('BENCH_DIR')))
    try:
        put(base / 'a push/push', PUSH); (base / 'a push/push').chmod(0o755)
        shutil.copytree(MINI, base / 'repo/mini', ignore=shutil.ignore_patterns('tests', '__pycache__'))
        (base / 'repo/blood/build').mkdir(parents=True); shutil.copy(BUILT, base / 'repo/blood/build/hereby-helpers')
        now = datetime.now().astimezone()
        # Nothing real is pushed: with no command given, both go through hereby-cli to the made-up one.
        for kind in ('python', 'blood'):
            got = one(kind, base / f'proof-{kind}', 1, now, lambda rng, at, now, env: env.update(HEREBY_BIN=f'{base}/a push/push') or [[]])
            if 'started BASE/a push/push phone push /dev/stdin' not in got[0]['pushed']: raise SystemExit(f'{kind}: the made-up push was not the one started')
        print('stand-ins: both push with the made-up command')
        first = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        if mode == 'parity':
            def both(i):
                now = datetime.now().astimezone()
                out = [one(k, base / f'{i}-{k}', first * 100_000 + i, now, steps) for k in ('python', 'blood')]
                for k in ('python', 'blood'): subprocess.run(['rm', '-rf', str(base / f'{i}-{k}')])
                return out
            with ThreadPoolExecutor(4) as pool: rows = list(pool.map(both, range(n)))
            bad = [(p, b) for p, b in rows if p != b]
            for python, blood in bad[:8]:
                for p, b in zip(python, blood):
                    if p == b: continue
                    print('DIFFERS', p['case'])
                    for key in p:
                        if p[key] != b[key]: show(key, p[key], b[key])
                    break
            runs = [s for p, _ in rows for s in p]
            kinds = {w: sum(s['pushed'].count(f'"type": "{w}"') for s in runs) for w in ('feed', 'meeting', 'gone')}
            print(f'parity: {n - len(bad)} of {n} identical, {len(runs)} runs, {sum(s["code"] != 0 for s in runs)} of them failing, records pushed: {kinds}')
            return bool(bad)
        def many(rng, at, now, env):
            for _ in range(8): change(rng, at, now)
            for i in range(400): put(at / f'my vault/06 - Contacts/Meetings/{(now - timedelta(days=i // 5)).date()} 1{i % 10}00 Call {i}.md', note(rng, now, '2026-10-13') + b'\n[08:25:10] Kim: Hello there.' * 300)
            for p in (at / 'my vault/06 - Contacts/Meetings').iterdir(): p.chmod(0o755 if p.is_dir() else 0o644)
            put(at / 'fake/lands', '9999'); put(at / 'fake/exit', '0')
            return [['--command', f"'{base}/a push/push'"]]
        def few(rng, at, now, env): change(rng, at, now); put(at / 'fake/lands', '9999'); put(at / 'fake/exit', '0'); return [['--command', f"'{base}/a push/push'"]]
        for label, make in (('nothing changed, a few notes', few), ('nothing changed, 400 notes', many)):
            took = {'python': [], 'blood': []}
            for k in took:
                if one(k, base / f'{label}-{k}', 3, now, make)[0]['code']: raise SystemExit('the first push failed')
            for i in range(n + 1):
                for k in ('python', 'blood') if i % 2 else ('blood', 'python'):
                    at = base / f'{label}-{k}'
                    env = {'HOME': str(at / 'home'), 'PATH': '/usr/bin:/bin', 'LML_ROOT': str(at / 'root'), 'FAKE': str(at / 'fake'), 'MEETING_VAULT': str(at / 'my vault'), 'MEETING_PROCESSING_STATE': str(at / 'processing.json'), 'CALENDAR_SYNC_STATE': str(at / 'calendar.json'), 'TZ': 'America/Chicago'}
                    words = [str(base / 'repo/blood/build/hereby-helpers'), 'phone-sync'] if k == 'blood' else [sys.executable, str(base / 'repo/mini/live-meeting-phone-sync')]
                    began = time.perf_counter(); subprocess.run([*words, '--command', f"'{base}/a push/push'"], capture_output=True, env=env, check=True)
                    if i: took[k].append((time.perf_counter() - began) * 1e3)
            a, b = (statistics.median(took[k]) for k in ('python', 'blood'))
            print(f'{label}: python {a:.1f} ms, blood {b:.1f} ms, {a / b:.1f}x, {n} runs')
    finally: subprocess.run(['rm', '-rf', str(base)])


raise SystemExit(main())
