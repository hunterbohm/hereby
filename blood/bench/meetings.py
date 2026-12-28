"""`live-meeting-done` and `live-meeting-forget` in Python and in Blood, on made-up meetings and a made-up `hermes`.
`parity N [SEED]` compares what they print, exit with, ask of hermes and leave on disk; `speed N` times them.
BENCH_DIR names the folder to work in."""
import itertools, json, os, random, re, shutil, statistics, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MINI, BUILT = HERE.parent / 'mini', str(HERE / 'build/hereby-helpers')
SID = '20261023-163204-440d'
TIME = re.compile(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?[+-]\d\d:\d\d')
TABLE = '\nID        Name   \n' + '─' * 30 + '\n one   20261024_034039_4487c4\n…  more\nTitle   ID\n──────\nfirst chat  cron_6b0e_1\nsecond  20261024_034039_4487c4\n… and 3 more\n'
LISTS = ['[]', '{"sessions": []}', '[{"id": "a-1"}, {"session_id": "b_2"}, {"id": 7}, {"id": ""}, 3]', '{"sessions": [{"id": "z"}]}',
         '{"sessions": 5}', 'No sessions found.\n', TABLE, 'Title  ID\n────\nlong name   chat-9\n   … 2 more\nx  bad!id\n',
         'session_id:  abc-1\nsession_id:\n next_2 and 0123456789abcdef or 12345678-1234-1234-1234-123456789ABC, 0123456789abcdefg',
         '───\nfoo ID\n───\nrow x1\n', '', 'null', '"text 0123456789ABCDEF0"', 'é0123456789abcdef 0123456789abcdef-']
SAYS = [(0, ''), (0, ''), (1, 'Session not found'), (1, "x\nNo session 'gone'."), (1, 'temporary failure'), (3, 'Does Not Exist'), (1, "see No session 'q'")]
HERMES = '''#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE/calls"
case "$2" in
list) n=$(cat "$FAKE/n" 2>/dev/null || echo 0); echo $((n + 1)) > "$FAKE/n"; cat "$FAKE/list$n"; exit "$(cat "$FAKE/list$n.code")" ;;
delete) if [ -f "$FAKE/say-$3" ]; then cat "$FAKE/say-$3" >&2; exit "$(cat "$FAKE/code-$3")"; fi ;;
esac
'''
# Not a blank one: Python stops with a traceback there, and the settings refuse it.
DONE = ['true', 'false', 'sh -c "exit 7"', 'sh -c "echo said; echo err >&2; ls {session}"', "sh -c 'kill -9 $$'", 'no-such-program {session}',
        'sh -c "echo open', 'echo a\\ b "c\\d \\"e\\"" \'f\\g\' {session}/x{session}', '/', 'printf %s| {session} ""', 'echo end\\']


def command(kind, name, args): return [BUILT, name, *args] if kind == 'blood' else [str(MINI / f'live-meeting-{name}'), *args]


def build(rng, at):
    """One meeting, the same for both, and the command to run on it."""
    root, fake = at / 'root', at / 'fake'
    fake.mkdir(parents=True); (root / 'sessions' / SID).mkdir(parents=True)
    env = {'LML_ROOT': str(root), 'FAKE': str(fake), 'HOME': str(at), 'XDG_CONFIG_HOME': str(at / 'xdg')}
    session = root / 'sessions' / SID
    lines = b'{"seq": 1}\n' * rng.randrange(4)
    (session / 'transcript.jsonl').write_bytes(lines)
    (session / 'meta.json').write_text(rng.choice(['{"state": "closed"}', '{"state": "closed", "resumed": 1}', '{"state": "crashed"}', '{"state": "active"}', '[]', '{bad', '{"state": 3}']))
    if rng.random() < .15: (root / 'forgotten.jsonl').write_text(json.dumps({'sid': rng.choice([SID, 'other']), 'at': 'x', **({'expired': True} if rng.random() < .5 else {})}) + '\n' + rng.choice(['', '{"sid": "' + SID]))
    if rng.random() < .5:
        if rng.random() < .2: (session / 'done.json').write_text(rng.choice([json.dumps({'at': 'x', 'transcript_bytes': len(lines)}), json.dumps({'at': 'x', 'resumed': 1, 'transcript_bytes': len(lines)}), '{"at": "x"}', '{bad']))
        env['LML_DONE_CMD'] = rng.choice(DONE[:4] * 2 + DONE)
        size = len(lines) if rng.random() < .85 else rng.choice(['0', '5', '-1', 'x', '', '007', '--help'])
        return env, 'done', rng.choice([[SID, str(size)]] * 9 + [[SID], [], ['../x', '1'], [SID, '1', '2'], ['-h', SID], [SID, '3', '--more']])
    for i in range(2):
        (fake / f'list{i}').write_text(rng.choice(LISTS)); (fake / f'list{i}.code').write_text(rng.choice('0000000001'))
    ids = ['a-1', 'b_2', 'mapped', '7', 'z', 'chat-9', 'abc-1', '20261024_034039_4487c4']
    for i in ids:
        code, said = rng.choice(SAYS)
        (fake / f'say-{i}').write_text(said); (fake / f'code-{i}').write_text(str(code))
    for name in ('nudges', 'queries', 'hermes_map', 'deletions'): (root / name).mkdir()
    if rng.random() < .6: (root / 'hermes_map' / f'{SID}.jsonl').write_text(''.join(json.dumps({'id': rng.choice([*ids, None]), 'at': 'x'}) + '\n' for _ in range(3)) + '{"id": "cut')
    if rng.random() < .3: (root / 'deletions' / f'{SID}.json').write_text(rng.choice(['{"ids": ["b_2", "old"]}', '{}', '{bad']))
    for name in (f'nudges/{SID}.jsonl', f'nudges/{SID}.state.json', 'nudges/other.jsonl', f'queries/query-{SID}-x', 'queries/query-other-x', 'status.json'): (root / name).write_text('kept?')
    if rng.random() < .25:
        (at / 'xdg/hereby').mkdir(parents=True); (at / 'xdg/hereby/settings.toml').write_text(rng.choice(['agent_command = "claude -p"\n', 'bad = 1\n', 'user_name = "Kay"\n']))
    return env, 'forget', rng.choice([[SID]] * 6 + [[SID, '--expired']] * 4 + [['--expired', SID], ['../up'], [], [SID, 'more'], ['--help'], ['a*']])


def in_turn(calls):
    """What hermes was asked. Chats are deleted several at once, so the order of those between two other calls is none."""
    return '\n'.join('\n'.join(sorted(rows) if deletes else rows) for deletes, rows in itertools.groupby(calls.splitlines(), lambda line: ' delete ' in line))


def tree(at): return {str(p.relative_to(at)): (oct(p.stat().st_mode & 0o777), None if p.is_dir() else TIME.sub('TIME', p.read_text())) for p in sorted((at / 'root').rglob('*'))}


def one(kind, at, seed, bins):
    env, name, args = build(random.Random(seed), at)
    began = time.perf_counter()
    r = subprocess.run(command(kind, name, args), capture_output=True, text=True, cwd=at, timeout=30, env={**os.environ, **env, 'PATH': f'{bins}:{os.environ["PATH"]}'})
    took = (time.perf_counter() - began) * 1e3
    said = '(traceback)' if 'Traceback' in r.stderr else ' '.join(r.stderr.split())
    calls = at / 'fake/calls'
    clean = lambda s: s.replace(str(at), 'AT')
    return {'case': [name, *args, env.get('LML_DONE_CMD')], 'code': r.returncode, 'out': ' '.join(r.stdout.split()), 'err': clean(said),
            'hermes': in_turn(calls.read_text()) if calls.exists() else '', 'files': json.loads(clean(json.dumps(tree(at))))}, took


def main():
    mode, n = sys.argv[1], int(sys.argv[2])
    base = Path(tempfile.mkdtemp(prefix='hereby-bench-', dir=os.environ.get('BENCH_DIR')))
    try:
        bins = base / 'bin'; bins.mkdir(); (bins / 'hermes').write_text(HERMES); (bins / 'hermes').chmod(0o755)
        first = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        if mode == 'parity':
            def both(i): return [one(k, base / f'{i}-{k}', first * 100_000 + i, bins)[0] for k in ('python', 'blood')]
            with ThreadPoolExecutor(4) as pool: pairs = list(pool.map(both, range(n)))
            bad = [(p, b) for p, b in pairs if p != b]
            for p, b in bad[:6]:
                print('DIFFERS', p['case'])
                for key in p:
                    if p[key] != b[key]: print(f'  {key}: python {p[key]!r}\n  {" " * len(key)}  blood  {b[key]!r}')
            print(f'parity: {n - len(bad)} of {n} identical, {sum(p["case"][0] == "forget" for p, _ in pairs)} of them forget')
            return bool(bad)
        subprocess.run(['cc', '-O1', '-o', bins / 'hermes', HERE / 'bench/stand_in.c'], check=True)
        for want in ('done', 'forget'):
            # One that goes all the way: not a refusal, which takes no time.
            seed = next(s for s in range(10**6) if (c := build(random.Random(s), base / f'try-{want}-{s}'))[1] == want and
                        (c[2] == [SID] if want == 'forget' else c[2][0:1] == [SID] and len(c[2]) == 2 and c[0]['LML_DONE_CMD'] == 'true' and c[2][1].isdigit() and int(c[2][1]) > 5) and one('blood', base / f'try-{want}-{s}-run', s, bins)[0]['code'] == 0)
            took = {'python': [], 'blood': []}
            for i in range(n + 1):
                for k in ('python', 'blood') if i % 2 else ('blood', 'python'):
                    r, ms = one(k, base / f'{want}-{i}-{k}', seed, bins)
                    if r['code']: raise SystemExit(f'{k} {want} ended with {r["code"]}: {r["err"]}')
                    if i: took[k].append(ms)
            a, b = (statistics.median(took[k]) for k in ('python', 'blood'))
            print(f'{want}: python {a:.1f} ms, blood {b:.1f} ms, {a / b:.1f}x, {n} runs')
        # What is waited for in life: Hermes takes most of a second for each thing asked of it, and an hour's call leaves some seventy chats.
        slow = base / 'slow'; slow.mkdir(); (slow / 'hermes').write_text('#!/bin/sh\nsleep .25\n[ "$2" = list ] && echo "[]"\nexit 0\n'); (slow / 'hermes').chmod(0o755)
        for k in ('python', 'blood'):
            at = base / f'chats-{k}'; (at / 'root/hermes_map').mkdir(parents=True)
            (at / f'root/hermes_map/{SID}.jsonl').write_text(''.join(json.dumps({'id': f'chat-{i:02d}', 'at': 'x'}) + '\n' for i in range(24)))
            began = time.perf_counter()
            subprocess.run(command(k, 'forget', [SID]), capture_output=True, check=True, cwd=at, env={**os.environ, 'LML_ROOT': str(at / 'root'), 'HOME': str(at), 'XDG_CONFIG_HOME': str(at), 'PATH': f'{slow}:{os.environ["PATH"]}'})
            print(f'forget, 24 chats on a hermes that takes 0.25 s: {k} {time.perf_counter() - began:.2f} s')
    finally: shutil.rmtree(base, ignore_errors=True)


raise SystemExit(main())
