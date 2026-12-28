"""Runs both supervisors through the same cases, each in a new folder, and prints where they differ. Then times them 30 times."""
import fcntl, os, re, signal, statistics, subprocess, sys, tempfile, time
from pathlib import Path

from leftovers import left_running

W = Path(__file__).resolve().parents[2]
PROGRAMS = {'python': [sys.executable, str(W / 'mini/lml_supervise.py')], 'blood': [str(W / 'blood/build/hereby-helpers'), 'supervise']}
CASES = [
    ('normal', ['2', '--', 'sh', '-c', 'echo out; echo "Session: ab-1" >&2; printf "a\\r\\nb" >&2; exit 3'], {}, None),
    ('late', ['1', '--', 'sh', '-c', 'echo "Session: ab-2" >&2; (sleep 7.77 &) ; sleep 7.77'], {}, None),
    ('killed', ['5', '--', 'sh', '-c', 'kill -9 $$'], {}, None),
    ('missing', ['5', '--', '/nope/x'], {}, None),
    ('zero', ['0', '--', 'x'], {}, None),
    ('word', ['abc', '--', 'x'], {}, None),
    ('bare', ['1'], {}, None),
    ('none', [], {}, None),
    ('left behind', ['5', '--', 'sh', '-c', '(sleep 7.77 &); echo hi'], {}, None),
    ('bad fd', ['5', '--', 'echo', 'hi'], {'LML_LOCK_FD': '77'}, None),
    ('no fd', ['5', '--', 'echo', 'hi'], {'LML_LOCK_FD': 'x'}, None),
    ('term in pause', ['5', '--', 'echo', 'never'], {'LML_SUPERVISE_PAUSE_SECONDS': '3', 'LML_SUPERVISE_READY_FILE': 'ready'}, .5),
    ('term', ['9', '--', 'sleep', '7.77'], {}, .4),
]


def run(program, name, args, env, term):
    with tempfile.TemporaryDirectory(prefix='supervise-') as folder: return run_in(Path(folder), program, args, env, term)


def run_in(folder, program, args, env, term):
    lock = os.open(folder / 'lock', os.O_RDWR | os.O_CREAT, 0o600)
    fcntl.flock(lock, fcntl.LOCK_SH)
    start = time.monotonic()
    p = subprocess.Popen(PROGRAMS[program] + args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=folder, pass_fds=(lock,),
                         env={**os.environ, 'LML_LOCK_FD': str(lock), 'LML_HERMES_MAP': str(folder / 'map.jsonl'), **env})
    if term:
        time.sleep(term)
        p.send_signal(signal.SIGTERM)
    out, err = p.communicate()
    os.close(lock)
    took = time.monotonic() - start
    ready = (folder / 'ready').read_text() == str(p.pid) if (folder / 'ready').exists() else None
    ids = re.findall(r'"id": "([^"]*)"', (folder / 'map.jsonl').read_text()) if (folder / 'map.jsonl').exists() else None
    left = left_running('sleep 7[.]77', folder)
    return {'code': p.returncode, 'out': out, 'err': re.sub(r'pid: \d+', 'pid: N', err), 'ready': ready, 'ids': ids, 'left': left}, took


bad = 0
for case in CASES:
    a, t = run('python', *case)
    b, u = run('blood', *case)
    print(f'{case[0]:14} {"same" if a == b else "DIFFERENT"}  code {b["code"]}  ids {b["ids"]}  python {t:.2f} s, blood {u:.2f} s')
    if a != b:
        bad += 1
        print('   python', a, '\n   blood ', b)
took = {'python': [], 'blood': []}
for i in range(30):
    for program in ('python', 'blood') if i % 2 else ('blood', 'python'): took[program].append(run(program, 'speed', ['5', '--', '/bin/true'], {}, None)[1] * 1e3)
print(', '.join(f'{program} {statistics.median(ms):.1f} ms' for program, ms in took.items()), 'for a program that ends at once')
raise SystemExit(bad > 0)
