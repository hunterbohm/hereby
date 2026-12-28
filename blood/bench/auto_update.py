"""The updater in Python and in Blood, on throwaway git repositories and a made-up `gh`. `parity N [SEED]` compares what
they print, exit with, start and leave, and where the checkout ends up; `speed N` times them. PATH holds only this script's
own folder, so the real `gh` is never in reach, and the checkout is always a copy."""
import json, os, random, re, shutil, statistics, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MINI, BUILT = HERE.parent / 'mini', HERE / 'build/hereby-helpers'
TIME = re.compile(r'\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:\.\d+)?(?:[+-]\d\d:\d\d)?')
MODULES = ['lml_common', 'live_meeting_health', 'hereby_jobs', 'meeting_bot', 'meeting_board', 'board_brain']
INSTALL = '#!/bin/sh\necho "installed in $PWD" >> "$FAKE/calls"\n'
# What a commit on origin changes.
KINDS = {'plain': {'mini/meeting_board.py': 'VALUE = 2\n', 'docs/a note.md': 'x\n'}, 'installer': {'mini/install.sh': INSTALL + '# new\n'}, 'skill': {'hermes/skills/live-meeting/SKILL.md': 'new\n'},
         'job': {'mini/hereby-job': 'x\n'}, 'syntax': {'mini/board_brain.py': 'def broken(:\n'}, 'import': {'mini/lml_common.py': 'raise RuntimeError("n\u00f6 " + "x" * 300)\n'}, 'install-fails': {'mini/install.sh': INSTALL + 'echo "  no launchd " >&2\nexit 5\n'},
         'install-says-out': {'mini/install.sh': INSTALL + 'echo "only on stdout"\nexit 5\n'}, 'install-garbles': {'mini/install.sh': INSTALL + "printf '\\377'\n"},
         'no-way-back': {'mini/install.sh': INSTALL + 'touch .git/index.lock\necho bad >&2\nexit 1\n'}, 'syntax-and-installer': {'mini/install.sh': INSTALL + '# new\n', 'mini/hereby_jobs.py': 'import nothing_here\n'}}
GH = [('{"workflow_runs": [{"run_number": 7, "conclusion": "success"}]}', 0)] * 9 + [
    ('{"workflow_runs": [{"run_number": 7, "conclusion": "success"}, {"run_number": 9, "conclusion": "failure"}, {"run_number": 9, "conclusion": "success"}]}', 0), ('{"workflow_runs": [{"conclusion": null}]}', 0),
    ('{"workflow_runs": []}', 0), ('{}', 0), ('{"workflow_runs": null}', 0), ('', 0), ('Not JSON', 0), ('', 1), ('', 4), (b'\xff', 0)]
STAND_IN = '#!/bin/sh\nn=$(printf "%s <- %s, python path %s, in %s\\n" "$0" "$*" "${PYTHONPATH:-}" "$PWD"); echo "$n" >> "$FAKE/calls"\n'


def git(at, *args, **kw):
    r = subprocess.run(['git', '-C', str(at), *args], capture_output=True, text=True, env={'PATH': '/usr/bin:/bin:/opt/homebrew/bin', 'HOME': str(at), 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null', **{f'GIT_{w}_{k}': v for w in ('AUTHOR', 'COMMITTER') for k, v in (('NAME', 'T'), ('EMAIL', 't@example.com'), ('DATE', '2026-01-01T00:00:00Z'))}})
    if r.returncode and not kw.get('quiet'): raise RuntimeError(f'git {args}: {r.stderr}')
    return r.stdout.strip()


def put(path, text):
    path.parent.mkdir(parents=True, exist_ok=True); path.write_bytes(text if isinstance(text, bytes) else text.encode())


def prepare(base):
    made = base / 'made'; seed = made / 'seed'; origin = made / 'github.com/acme/hereby.git'
    origin.parent.mkdir(parents=True); git(base, 'init', '--bare', '--template=', '-b', 'main', str(origin)); git(base, 'init', '--template=', '-b', 'main', str(seed))
    for m in MODULES: put(seed / f'mini/{m}.py', f'VALUE = 1  # {m}\n')
    put(seed / 'mini/install.sh', INSTALL)
    git(seed, 'add', '.'); git(seed, 'commit', '-qm', 'one'); first = git(seed, 'rev-parse', 'HEAD')
    git(seed, 'push', '-q', str(origin), 'main')
    for kind, files in KINDS.items():
        git(seed, 'checkout', '-qf', '-B', kind, first)
        for name, text in files.items(): put(seed / name, text)
        git(seed, 'add', '.'); git(seed, 'commit', '-qm', kind); git(seed, 'push', '-q', str(origin), f'{kind}:refs/kinds/{kind}')
        # The commit that puts it right again.
        git(seed, 'checkout', '-q', first, '--', '.'); git(seed, 'commit', '--allow-empty', '-qm', 'right'); git(seed, 'push', '-q', str(origin), f'{kind}:refs/kinds/{kind}-right')
    git(base, 'clone', '-q', '--template=', '--no-local', str(origin), str(made / 'checkout')); shutil.rmtree(seed)
    git(made / 'checkout', 'remote', 'set-url', 'origin', '../github.com/acme/hereby.git')
    for folder in ('bin', 'bin-without-gh'):
        for tool in ('git', 'sh', 'cat', 'touch', 'kill'):
            if shutil.which(tool): (base / folder).mkdir(exist_ok=True); (base / folder / tool).symlink_to(shutil.which(tool))
        put(base / folder / 'python3', STAND_IN + f'exec {sys.executable} "$@"\n')
    put(base / 'bin/gh', STAND_IN + 'cat "$FAKE/gh.out"; cat "$FAKE/gh.err" >&2; exit "$(cat "$FAKE/gh.code")"\n')
    for p in (base / 'bin/gh', base / 'bin/python3', base / 'bin-without-gh/python3'): p.chmod(0o755)
    shutil.copytree(MINI, base / 'repo/mini', ignore=shutil.ignore_patterns('tests', '__pycache__'))
    (base / 'repo/blood/build').mkdir(parents=True); shutil.copy(BUILT, base / 'repo/blood/build/hereby-helpers')
    # The `gh` in reach is the made-up one, or none, and an update that asks about CI starts it.
    if shutil.which('gh', path=str(base / 'bin')) != str(base / 'bin/gh') or shutil.which('gh', path=str(base / 'bin-without-gh')): raise SystemExit('a real gh is in reach')
    for kind in ('python', 'blood'):
        at = base / f'proof-{kind}'; one(kind, at, 1, datetime.now().astimezone(), proof)
        if f'{base}/bin/gh <- api repos/acme/hereby/' not in (at / 'fake/calls').read_text(): raise SystemExit(f'{kind}: the made-up gh was not the one asked')
    print('stand-ins: gh is the made-up one in both programs, and no other is in reach')


def proof(rng, at, now, env, origin, checkout):
    git(origin, 'update-ref', 'refs/heads/main', 'refs/kinds/plain')
    put(at / 'fake/gh.out', GH[0][0]); put(at / 'fake/gh.err', ''); put(at / 'fake/gh.code', '0')
    return [['--repo', str(checkout)]], None


def case(rng, at, now, env, origin, checkout):
    kind = rng.choice([*KINDS, 'plain', None])
    first, sha = git(checkout, 'rev-parse', 'HEAD'), git(origin, 'rev-parse', f'refs/kinds/{kind}') if kind else None
    args = ['--repo', rng.choice([str(checkout)] * 6 + ['checkout/', 'linked'])]
    (at / 'linked').symlink_to(checkout)
    for flag, chance in (('--dry-run', .12), ('--skip-ci-check', .3), ('--skip-install', .15)):
        if rng.random() < chance: args.append(flag)
    if kind: git(origin, 'update-ref', 'refs/heads/main', f'refs/kinds/{kind}')
    odd = rng.random()
    if odd < .04: git(checkout, 'checkout', '-qb', 'other')
    elif odd < .06: git(checkout, 'checkout', '-q', '--detach')
    elif odd < .08: args[1] = str(at / 'home')
    elif odd < .12: put(checkout / 'mini/lml_common.py', 'mine\n')
    elif odd < .15: put(checkout / 'mine.md', 'mine\n')
    elif odd < .18: git(checkout, 'commit', '-q', '--allow-empty', '-m', 'mine')
    elif odd < .21: git(checkout, 'remote', 'set-url', 'origin', rng.choice([str(at / 'gone'), str(origin.parent)]))
    elif odd < .24: shutil.move(origin, at / 'plain.git'); git(checkout, 'remote', 'set-url', 'origin', str(at / 'plain.git'))
    elif odd < .27: git(checkout, 'remote', 'remove', 'origin')
    elif odd < .29: args = args[2:]
    bots = at / 'bots root'
    if rng.random() < .4 and sha:
        kept = {'commit': rng.choice([sha, sha, first, 'x']), 'tries': rng.randrange(5), 'at': (now - timedelta(hours=rng.choice([-1, 1, 5, 7]))).isoformat(), 'message': 'it broke'}
        put(bots / 'auto-update-failed.json', rng.choice([json.dumps(kept)] * 9 + ['{bad']))
    for i in range(rng.choice([0, 0, 0, 1, 3])): put(bots / f'bots/b{i}.json', rng.choice(['{"phase": "in_call"}', '{"phase": "joining"}', '{"phase": "ended"}', '{"phase": "filed"}', '[]', '{bad']))
    if rng.random() < .1: put(at / 'root/sessions/s/meta.json', json.dumps({'state': 'active', 'heartbeat_at': (now - timedelta(seconds=rng.choice([10, 500]))).isoformat()}))
    out, code = rng.choice(GH)
    put(at / 'fake/gh.out', out); put(at / 'fake/gh.err', ' gh: not signed in ' + 'é' * 200 + '\n'); put(at / 'fake/gh.code', str(code))
    if rng.random() < .05: env['PATH'] = f'{at.parent}/bin-without-gh'
    if rng.random() < .04: del env['LML_ROOT']; put(at / 'xdg/hereby/settings.toml', rng.choice(['bad = 1\n', '']))
    def next_commit():
        if kind: git(origin, 'update-ref', 'refs/heads/main', f'refs/kinds/{kind}-right', quiet=True)
        (checkout / '.git/index.lock').unlink(missing_ok=True)
    again = rng.choice([[], [args], [args, args, args, args], [next_commit, args], [args, next_commit, args, args]])
    return [args, *again], bots / 'auto-update.lock' if rng.random() < .03 else None


def one(kind, at, seed, now, make):
    base, rng = at.parent, random.Random(seed)
    shutil.copytree(base / 'made', at); (at / 'fake').mkdir(); (at / 'home').mkdir()
    env = {'HOME': str(at / 'home'), 'PATH': f'{base}/bin', 'LML_ROOT': str(at / 'root'), 'XDG_CONFIG_HOME': str(at / 'xdg'), 'FAKE': str(at / 'fake'), 'HEREBY_PYTHON': str(base / 'bin/python3'), 'MEETING_BOT_ROOT': str(at / 'bots root'), 'TZ': 'America/Chicago',
           'GIT_CEILING_DIRECTORIES': str(base), 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_ALLOW_PROTOCOL': 'file', 'LANG': 'C.UTF-8'}
    checkout = at / 'checkout'
    steps, held = make(rng, at, now, env, at / 'github.com/acme/hereby.git', checkout)
    lock = None
    if held:
        import fcntl
        held.parent.mkdir(parents=True, exist_ok=True); lock = open(held, 'a'); fcntl.flock(lock, fcntl.LOCK_EX)
    known = {m[0] for m in TIME.finditer((at / 'bots root/auto-update-failed.json').read_text())} if (at / 'bots root/auto-update-failed.json').exists() else set()
    clean = lambda s: TIME.sub(lambda m: m[0] if m[0] in known else 'TIME', s.replace(str(at), 'AT').replace(str(base), 'BASE'))
    ran = []
    for args in steps:
        if callable(args): args(); continue
        if kind == 'blood': words = [str(base / 'repo/blood/build/hereby-helpers'), 'auto-update', *args]
        else: words = [sys.executable, '-c', f'import sys; sys.path.insert(0, {str(base / "repo/mini")!r}); sys.argv = {["auto_update.py", *args]!r}; sys.executable = {env["HEREBY_PYTHON"]!r}; import auto_update as m; raise SystemExit(m.main())']
        r = subprocess.run(words, capture_output=True, cwd=at, timeout=60, env=env, stdin=subprocess.DEVNULL)
        err = clean(r.stderr.decode())
        last = err.strip().splitlines()[-1] if err.strip() else ''
        if 'Traceback' in err or re.match(r'[A-Z]\w+(Error|Expired): ', last): err = last.removeprefix('lml_settings.SettingsError: ') + '\n' if 'SettingsError' in last else last.split(':')[0]
        # Python says at which byte what is no text begins.
        err = re.sub(r"(can't decode).*", r'\1', err)
        files = {str(p.relative_to(at)): (oct(p.stat().st_mode & 0o777), None if p.is_dir() else re.sub(r"(can't decode).*?(\"\})", r'\1\2', clean(p.read_text('utf-8', 'replace')))) for d in ('bots root', 'root', 'home', 'fake') for p in sorted((at / d).rglob('*')) if '__pycache__' not in str(p)}
        ran.append({'case': [clean(a) for a in args], 'code': r.returncode, 'out': clean(r.stdout.decode()), 'err': err, 'at': [git(checkout, *w, quiet=True) for w in (['rev-parse', 'HEAD'], ['status', '--porcelain', '--branch'], ['log', '--format=%s', '-3'])], 'files': files})
    if lock: lock.close()
    return ran


def main():
    mode, n = sys.argv[1], int(sys.argv[2])
    base = Path(tempfile.mkdtemp(prefix='hereby-bench-', dir=os.environ.get('BENCH_DIR')))
    try:
        prepare(base)
        first = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        if mode == 'parity':
            def both(i):
                now = datetime.now().astimezone()
                out = [one(k, base / f'{i}-{k[0]}', first * 100_000 + i, now, case) for k in ('python', 'blood')]
                for k in ('python', 'blood'): shutil.rmtree(base / f'{i}-{k[0]}', ignore_errors=True)
                return out
            with ThreadPoolExecutor(4) as pool: rows = list(pool.map(both, range(n)))
            bad = [(p, b) for p, b in rows if p != b]
            for python, blood in bad[:8]:
                for p, b in zip(python, blood):
                    if p == b: continue
                    print('DIFFERS', p['case'])
                    for key in p:
                        if p[key] != b[key]: print(f'  {key}: python {str(p[key])[:900]}\n  {" " * len(key)}  blood  {str(b[key])[:900]}')
                    break
            said = [' '.join((s['out'] + s['err']).split()[1:4]) for p, _ in rows for s in p]
            ends = {w: sum(w in s for s in said) for w in ('updated', 'would', 'rolled', 'rollback', 'waiting:', 'deferred:', 'skipped:', 'fast-forward', 'could not')}
            print(f'parity: {n - len(bad)} of {n} identical, {len(said)} updates tried ({ends})')
            return bool(bad)
        for label, args in (('nothing new', []), ('a new commit, --dry-run', ['--dry-run'])):
            took = {'python': [], 'blood': []}
            for i in range(n + 1):
                for k in ('python', 'blood') if i % 2 else ('blood', 'python'):
                    at = base / f'{label}-{k}'
                    if not i:
                        one(k, at, 1, datetime.now().astimezone(), proof if args else lambda *a: ([], None))
                        if args: git(at / 'checkout', 'reset', '-q', '--hard', 'HEAD~1')
                    env = {'HOME': str(at / 'home'), 'PATH': f'{base}/bin', 'LML_ROOT': str(at / 'root'), 'FAKE': str(at / 'fake'), 'MEETING_BOT_ROOT': str(at / 'bots root'), 'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': '/dev/null', 'HEREBY_PYTHON': str(base / 'bin/python3')}
                    words = [str(base / 'repo/blood/build/hereby-helpers'), 'auto-update'] if k == 'blood' else [sys.executable, str(base / 'repo/mini/auto_update.py')]
                    began = time.perf_counter(); subprocess.run([*words, '--repo', str(at / 'checkout'), *args], capture_output=True, env=env, check=True)
                    if i: took[k].append((time.perf_counter() - began) * 1e3)
            a, b = (statistics.median(took[k]) for k in ('python', 'blood'))
            print(f'{label}: python {a:.1f} ms, blood {b:.1f} ms, {a / b:.1f}x, {n} runs')
    finally: shutil.rmtree(base, ignore_errors=True)


raise SystemExit(main())
