"""The status feed in Python and in Blood on this machine's own meetings, reading only. Prints which fields differ, never
what they hold: `status.py ROUNDS`."""
import json, os, statistics, subprocess, sys, time
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MINI = HERE.parent / 'mini'
CODE = 'import json, sys; from lml_common import dt, root_path; from lml_status import status; print(json.dumps(status(root_path(), dt(sys.argv[1])), ensure_ascii=False))'
CMDS = {'python': [sys.executable, '-c', CODE], 'blood': [str(HERE / 'build/hereby-helpers'), 'status', '--now']}


def run(name, at):
    t = time.perf_counter()
    r = subprocess.run([*CMDS[name], at], capture_output=True, env={**os.environ, 'PYTHONPATH': str(MINI)}, timeout=60)
    if r.returncode: sys.exit(f'{name} failed: {r.stderr[-300:]!r}')
    return r.stdout, (time.perf_counter() - t) * 1e3


def differ(a, b, at=''):
    if type(a) is not type(b): return [at]
    if isinstance(a, dict): return [x for k in a.keys() | b.keys() for x in ([f'{at}.{k}'] if (k in a) != (k in b) else differ(a[k], b[k], f'{at}.{k}'))]
    if isinstance(a, list): return [f'{at}[] length'] if len(a) != len(b) else [x for i, p in enumerate(zip(a, b)) for x in differ(*p, f'{at}[{i}]')]
    return [] if a == b else [at]


from datetime import datetime, timedelta
now, bad, seen = datetime.now().astimezone(), 0, 0
for hours in (0, 3, 12, 24, 48, 72, 120, 168):
    at = (now - timedelta(hours=hours)).isoformat()
    a, b = run('python', at)[0], run('blood', at)[0]
    paths = differ(json.loads(a), json.loads(b))
    feed = json.loads(a); seen += len(feed['recent']) + len(feed['today']) + bool(feed['next'])
    bad += bool(paths)
    print(f'{hours:4} h ago: {"bytes identical" if a == b else "same values" if not paths else "DIFFERS " + ", ".join(paths[:8])}')
took = {'python': [], 'blood': []}
for i in range(int(sys.argv[1]) + 1):
    for name in ('python', 'blood') if i % 2 else ('blood', 'python'):
        ms = run(name, now.isoformat())[1]
        if i: took[name].append(ms)
print(f'{seen} meetings and events compared')
for name, t in took.items(): t.sort(); print(f'{name:7} median {statistics.median(t):7.1f} ms   p95 {t[int(len(t) * .95)]:7.1f} ms')
print(f"ratio   {statistics.median(took['python']) / statistics.median(took['blood']):.1f}x")
sys.exit(bool(bad))
