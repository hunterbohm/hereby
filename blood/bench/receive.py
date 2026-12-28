"""live-meeting-receive in Python and in Blood on the same inputs: `parity N` compares what each says, exits with and
leaves on disk; `speed N` times them in turn, with the order swapped every round."""
import os, random, shutil, statistics, subprocess, sys, tempfile, time
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
PY = [str(HERE.parent / 'mini/live-meeting-receive')]
BLOOD = [str(HERE / 'build/hereby-helpers'), 'receive']


def call(cmd, root, args, data):
    env = {**os.environ, 'LML_ROOT': str(root), 'COLUMNS': '80'}
    return subprocess.run([*cmd, *args], input=data, capture_output=True, env=env, timeout=30)


def tree(root):
    return {str(p.relative_to(root)): (oct(p.stat().st_mode), p.read_bytes() if p.is_file() else None)
            for p in sorted(root.rglob('*'))}


def parity(n):
    rng = random.Random(1)
    files = ['transcript.jsonl', 'marks.jsonl', 'meta.json', 'live.json', 'speakers.json', 'boards.json', 'board-1.png',
             'board-12.excalidraw', 'board-123.png', 'board-.png', 'audio.wav', '../meta.json', 'board-1.pngx', '']
    sids = ['s1', 's2', 'gone', 'a b', 'é', '..', 'a/b', 'a*', '']
    tmp = Path(tempfile.mkdtemp(prefix='hb-parity-'))
    roots = [tmp / 'py-test', tmp / 'blood-test']
    for r in roots:
        r.mkdir(mode=0o700)
        (r / 'forgotten.jsonl').write_text('not json\n[1]\n{"sid": 5}\n{"sid": "gone", "expired": true}\n{"sid": "s2"}')
    bad = 0
    for i in range(n):
        args = [rng.choice(sids[:3] if rng.random() < .8 else sids), rng.choice(files[:8] if rng.random() < .8 else files),
                rng.choice(['0', '0', str(rng.randrange(60)), '007', '-1', '1.5', '', '٣'])]
        if rng.random() < .05: args = args[:rng.randrange(3)]
        if rng.random() < .05: args.append(rng.choice(['extra', '--bogus', '-h']))
        data = bytes(rng.randrange(256) for _ in range(rng.choice([0, 5, 40])))
        a, b = (call(c, r, args, data) for c, r in zip((PY, BLOOD), roots))
        same = (a.returncode, a.stdout, a.stderr) == (b.returncode, b.stdout, b.stderr) and tree(roots[0]) == tree(roots[1])
        if not same:
            bad += 1
            if bad <= 6: print('DIFFERENT', args, '\n  py   ', a.returncode, a.stdout, a.stderr[-200:], '\n  blood', b.returncode, b.stdout, b.stderr[-200:])
            for r in roots[1:]: shutil.rmtree(r); shutil.copytree(roots[0], r)
    shutil.rmtree(tmp)
    print(f'parity: {n - bad} of {n} identical')
    return bad


def speed(n):
    data = b'{"seq": 1, "text": "hello there"}\n' * 60
    tmp, took = Path(tempfile.mkdtemp(prefix='hb-speed-', dir=os.environ.get('BENCH_DIR'))), {'python': [], 'blood': []}
    for i in range(n + 1):
        order = [('python', PY), ('blood', BLOOD)]
        for name, cmd in order if i % 2 else order[::-1]:
            t = time.perf_counter()
            r = call(cmd, tmp / (name + '-test'), ['s1', 'transcript.jsonl', '0'], data)
            assert r.returncode == 0, r.stderr
            if i: took[name].append((time.perf_counter() - t) * 1e3)
    shutil.rmtree(tmp)
    for name, t in took.items():
        t.sort(); print(f'{name:7} median {statistics.median(t):7.2f} ms   p95 {t[int(len(t) * .95)]:7.2f} ms   min {t[0]:.2f}')
    print(f"ratio   {statistics.median(took['python']) / statistics.median(took['blood']):.1f}x")


if __name__ == '__main__':
    sys.exit({'parity': parity, 'speed': speed}[sys.argv[1]](int(sys.argv[2])))
