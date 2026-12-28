"""`hereby-job run`, `hereby-job install`, the health check and `hereby-cli` in Python and in Blood, on made-up homes where
every program they start is a stand-in. `parity N [SEED]` compares what they print, exit with, start and leave on disk;
`speed N` times them. No real crontab, launchd, Hermes or home folder is in reach: each run first proves that."""
import json, os, random, re, shutil, statistics, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
MINI, BUILT = HERE.parent / 'mini', HERE / 'build/hereby-helpers'
TIME = re.compile(r'\d{4}-\d\d-\d\d[T ]\d\d:\d\d:\d\d(?:\.\d+)?(?:[+-]\d\d:\d\d)?')
# The parsers word what is wrong differently.
TOML = re.compile(r'not valid TOML \((?:[^()]|\([^()]*\))*\)')
JOBS = ['meeting-bot-tick', 'health', 'auto-update', 'meeting-brief', 'phone-sync', 'phone-answer', 'meeting-processing', 'nudge']
OLD = ['meeting-bot-tick', 'hereby-auto-update', 'hereby-phone-sync', 'listener-meeting-processing', 'live-meeting-brief', 'live-meeting-nudge', 'someone-elses']
SETUP = ['HEREBY_BOT_DELIVER', 'HEREBY_PROCESSING_SCRIPT', 'HEREBY_REPO', 'HEREBY_RELAY_URL', 'HEREBY_BIN', 'HEREBY_PHONE_ENV', 'HEREBY_KEYCHAIN_SERVICE', 'HEREBY_PHONE_PUSH_CMD']
# Every stand-in: it notes how it was started, then does what $FAKE says of its name.
STAND_IN = r'''#!/bin/sh
name=${0##*/}; mine=no; [ "${HEREBY_JOB_PID:-}" = "$PPID" ] && mine=yes
note=$(printf '%s <- job %s, its parent %s, to %s, root %s, path %s\n' "$0" "${HEREBY_JOB:-}" "$mine" "${HEREBY_BOT_DELIVER-unset}" "${LML_ROOT-unset}" "$PATH"
  printf '  [%s]\n' "$@"
  case "$name $*" in crontab\ -|hermes*\ --file\ -) sed 's/^/  | /' ;; hermes*--query-file*) for last; do :; done; ls -l "$last" | cut -c1-10; sed 's/^/  | /' "$last" ;; esac)
printf '%s\n\n' "$note" >> "$FAKE/calls"
case "$name $1" in
crontab\ -l) if [ -f "$FAKE/crontab" ]; then cat "$FAKE/crontab"; exit 0; fi ;;
crontab\ -) [ -f "$FAKE/crontab.refuses" ] && { echo 'bad minute' >&2; exit 1; }; exit 0 ;;
launchctl\ print) [ -e "$FAKE/loaded/${2##*/}" ]; exit ;;
launchctl\ bootstrap) label=${3##*/}; label=${label%.plist}
    if [ -f "$FAKE/stuck" ] && [ "$(cat "$FAKE/stuck")" = "$label" ]; then echo ' Bootstrap failed: 5 ' >&2; exit 5; fi
    : > "$FAKE/loaded/$label"; exit 0 ;;
launchctl\ bootout) rm "$FAKE/loaded/${2##*/}" 2>/dev/null; exit ;;
sleep\ *) exec /bin/sleep 0.01 ;;
esac
[ -f "$FAKE/$name.out" ] && cat "$FAKE/$name.out"
[ -f "$FAKE/$name.err" ] && cat "$FAKE/$name.err" >&2
code=$(cat "$FAKE/$name.code" 2>/dev/null || echo 0)
[ "$code" = kill ] && kill -9 $$
exit "$code"
'''
SAYS = ['', '', '', 'Your notetaker joined Budget sync.\n', '\n  two\nlines \r\nand é — more\u2028here\x0cthere\n\n', 'x' * 2500 + 'é' * 1500 + '\n', '{"wakeAgent": false}\n', 'note\n{"wakeAgent": false}\n \n',
        '{"wakeAgent": true}', '{"wakeAgent": 0}', '[]', '{"listener": [{"id": "lm-1"}]}\n', '{bad', b'\xff\xfe not text\n']
CRON = ['0 4 * * * /usr/local/bin/backup', 'MAILTO=me@example.com', '', '# a comment \u00e9', "5 * * * * /usr/bin/python3 '/old place/mini/hereby-job' run gone >/dev/null 2>&1", '* * * * * /p /x/hereby-job run health >>/tmp/a.log',
        '* * * * * /x/hereby-job run', '* * * * * /x/hereby-job  run health', '1 1 * * * /x/hereby-jobs run a', '1 1 * * * /x/hereby-job run | /y/hereby-job run é', '# BEGIN Hereby timed jobs (written by mini/install.sh)',
        ' # END Hereby timed jobs ', '# END Hereby timed jobs', '\t* * * * * tab\x0bbed']


def put(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(text if isinstance(text, bytes) else text.encode())


def some(rng, chance, value): return value if rng.random() < chance else None


def stand(at, name, code, out='', err=''):
    put(at / f'fake/{name}.code', str(code)); put(at / f'fake/{name}.out', out); put(at / f'fake/{name}.err', err)


def when(rng, now, *minutes):
    """A time that many minutes ago, away from the minute's edges, or something that is no time."""
    if rng.random() < .06: return rng.choice(['yesterday', '2026-12-19T09:00:00', None, 5, ''])
    return (now - timedelta(minutes=rng.choice(minutes), seconds=20)).isoformat()


def settings(rng, at):
    root = at / 'elsewhere'
    text = rng.choice(['', 'user_name = "Kay"\n', f'storage_root = "{root}/"\n', f'storage_root = "{root}"\ncalendar_collector = "~/collect.py"\n', 'calendar_collector = "/c.py"\n',
                       f'storage_root = "{root}"\nretention_dayz = 3\n', 'retention_days = = 3\n', 'storage_root = "relative"\n', 'done_command = "hermes cron run listener-meeting-processing"\n'])
    put(at / 'xdg/hereby/settings.toml', text)
    return root if str(root) in text else at / 'home/.local/state/live-meeting'


def event(rng, now, key):
    start = now + timedelta(minutes=rng.choice([-50, -4, -2, 3, 9, 11, 200]), seconds=20)
    e = {'key': key, 'start': start.isoformat(), 'end': (start + timedelta(minutes=rng.choice([1, 30, 60]))).isoformat(), 'title': rng.choice(['Budget sync', 'Kim', '', None, 7])}
    e[rng.choice(['meeting_url', 'has_conference'])] = rng.choice([True, True, 'https://x', '', False])
    if rng.random() < .1: del e[rng.choice(['key', 'end', 'start', 'title'])]
    return e


def health_files(rng, root, now):
    if rng.random() < .9:
        put(root / 'schedule.json', rng.choice(['{bad', '[]'] + [json.dumps({'events': [event(rng, now, k) for k in rng.sample(['a', 'b', 'é', 4], rng.randrange(4))] + rng.choice([[], [5]])})] * 9))
    beat = {'state': rng.choice(['idle', 'recording', 'paused']), 'sid': rng.choice([None, 's1', 's2']), 'mic_ok': rng.choice([True, True, False, None]), 'audio_ok': rng.choice([True, True, False]),
            'received_at': (now - timedelta(seconds=rng.choice([20, 20, 20, 170, 200, 400, 4000]))).isoformat()}
    if rng.random() < .85: put(root / 'heartbeat.json', json.dumps(beat))
    if rng.random() < .3: put(root / 'health.json', json.dumps({'alerted': {k: when(rng, now, 5, 3000) for k in rng.sample(['a', 'b', 'live:a', 'capture:s1'], 2)}}))
    if rng.random() < .3: put(root / 'sessions/s1/meta.json', json.dumps({'state': rng.choice(['active', 'closed']), 'heartbeat_at': (now - timedelta(seconds=rng.choice([20, 300]))).isoformat()}))


def run_case(rng, at, now, env):
    name = rng.choice(JOBS)
    root = at / 'root'
    if rng.random() < .3: del env['LML_ROOT']; root = settings(rng, at)
    if rng.random() < .8:
        kept = {k: v for k, v in (('HEREBY_BOT_DELIVER', rng.choice(['sms', 'local'])), ('HEREBY_REPO', '/some where'), ('ODD', 5)) if rng.random() < .4}
        jobs = {j: every for j, every in (('health', 60), ('auto-update', 300), ('meeting-brief', 300), ('phone-answer', 0), ('unknown', 60), ('meeting-processing', 3600)) if rng.random() < .6}
        put(root / 'jobs/install.json', rng.choice(['{bad', '[]'] + [json.dumps({'jobs': jobs, 'env': kept, 'at': when(rng, now, 1, 30, 500)})] * 12))
    for job in JOBS:
        if rng.random() < .55 or job == name and rng.random() < .8:
            state = {'last_error': 'exit 9', 'failures': rng.randrange(5), 'last_run': when(rng, now, 1, 12, 27, 300, 3000), 'last_ok': 'x', 'alerted': some(rng, .3, 'y'), 'stopped': some(rng, .2, 'z'), 'last_alert': some(rng, .3, when(rng, now, 100, 1500))}
            keys = [k for k in state if state[k] is not None]; rng.shuffle(keys)
            put(root / f'jobs/{job}.json', rng.choice(['{bad', ''] + [json.dumps({k: state[k] for k in keys})] * 15))
    if rng.random() < .8: put(root / 'jobs/awake.json', json.dumps({'since': when(rng, now, 5, 60, 900, 4000), 'seen': when(rng, now, 1, 4, 9, 12)}))
    if rng.random() < .1: put(root / f'jobs/{name}.log', 'old line é\n' * 90_000)
    if name == 'health' and rng.random() < .8: health_files(rng, root, now)
    code = rng.choice([0, 0, 0, 0, 0, 1, 1, 3, 'kill'])
    for program in ('python3', 'sh-script', 'answer'): stand(at, program, code, rng.choice(SAYS), rng.choice(['', 'went wrong \n', 'é' * 2100 + 'end']))
    if name == 'health': stand(at, 'python3', 0)
    stand(at, 'hermes', rng.choice([0, 0, 0, 1]), rng.choice(['', 'PRIVATE']), '')
    if rng.random() < .8: stand(at, 'watcher', rng.choice([0, 0, 0, 0, 2]), rng.choice(SAYS), rng.choice(['', 'no notes'])); env['HEREBY_PROCESSING_SCRIPT'] = str(at.parent / 'bin/watcher')
    if rng.random() < .15: env['LML_LLM_CMD'] = rng.choice(['hermes --profile "my one"', 'hermes "open', 'no-such-program'])
    if rng.random() < .3: env['HEREBY_BOT_DELIVER'] = rng.choice(['local', 'photon', ''])
    held = root / f'jobs/{name}.run.lock' if rng.random() < .05 else None
    return [('job', ['run', name])], held


def host(rng, at, now, env):
    """A machine to install on. Some of it is changed between two installs."""
    if rng.random() < .5: env.update(HEREBY_BIN=str(at.parent / 'bin/hereby'), HEREBY_RELAY_URL=rng.choice(['https://relay.example/', 'https://relay.example///', '/'])); stand(at, 'security', rng.choice([0, 0, 1]))
    if rng.random() < .3: env['HEREBY_PHONE_PUSH_CMD'] = 'push "it all"'
    if rng.random() < .2: env['HEREBY_BOT_DELIVER'] = rng.choice(['sms', 'local'])
    if rng.random() < .4: env['HEREBY_PROCESSING_SCRIPT'] = str(at.parent / f'bin/{rng.choice(["watcher", "gone"])}')
    if rng.random() < .5:
        rows = [{'name': n, 'enabled': rng.random() < .8, 'state': rng.choice(['scheduled', 'scheduled', 'paused']), 'deliver': rng.choice(['photon', 'local', '', None])} for n in rng.sample(OLD, rng.randrange(8))] + rng.choice([[], [3, {}]])
        put(at / 'home/.hermes/cron/jobs.json', json.dumps(rng.choice([rows, {'jobs': rows}, {'jobs': rows}, {'jobs': 4}])))
    stand(at, 'hermes', rng.choice([0, 0, 1]), '', rng.choice(['', 'no such job']))
    lines = [rng.choice(CRON) for _ in range(rng.randrange(9))]
    if rng.random() < .75: put(at / 'fake/crontab', rng.choice([('\n'.join(lines) + rng.choice(['\n', '', '\r\n'])).encode()] * 14 + [b'# \xff\n']))
    else: stand(at, 'crontab', 1, '', rng.choice(['no crontab for me\n', 'crontab: no crontab for me\n', "crontab: can't open 'me': No such file or directory\n", "crontab: can't open '/etc/cron.allow': No such file or directory\n", 'denied\n', '']))
    if rng.random() < .05: put(at / 'fake/crontab.refuses', '')
    if rng.random() < .3: put(at / 'home/Library/LaunchAgents/sh.hereby.phone-answer.plist', 'stale')
    for label in rng.sample(['health', 'phone-answer', 'auto-update', 'meeting-brief'], rng.randrange(3)): put(at / f'fake/loaded/sh.hereby.{label}', '')
    (at / 'fake/stuck').unlink(missing_ok=True)


def install_case(rng, at, now, env):
    if rng.random() < .3: del env['LML_ROOT']; settings(rng, at)
    if rng.random() < .55: env['LML_LAUNCHCTL'] = str(at.parent / 'bin/launchctl')
    elif rng.random() < .05: env['HEREBY_SCHEDULER'] = 'launchd'
    else: env.update(HEREBY_SCHEDULER='cron', LML_CRONTAB=str(at.parent / 'bin/crontab'))
    if rng.random() < .06 and env.pop('LML_CRONTAB', None): env['PATH'] = str(at / 'nothing here')
    host(rng, at, now, env)
    if rng.random() < .04: put(at / 'fake/stuck', f'sh.hereby.{rng.choice(["health", "auto-update"])}')
    if rng.random() < .1: env.update(HEREBY_JOB='health', HEREBY_JOB_PID='999999999')
    first = ('job', rng.choice([['install']] * 5 + [['install', '--dry-run']]))
    return [first, lambda: host(rng, at, now, env), ('job', ['install'])] if rng.random() < .6 else [first, first], None


def cli_case(rng, at, now, env):
    bins = at.parent / 'bin'
    if rng.random() < .4: env['HEREBY_BIN'] = rng.choice([str(bins / 'hereby'), str(bins / 'no-line'), str(at), '/no/such', ''])
    if rng.random() < .5: env['PATH'] = f'{at.parent}/cli:{env["PATH"]}'
    if rng.random() < .5: env['HEREBY_REVIEW_REPO'] = str(at / 'review it'); put(at / 'review it/dist/src/cli.js', '')
    if rng.random() < .5: env['HEREBY_RELAY_URL'] = rng.choice(['', '//', 'https://a.example//'])
    if rng.random() < .3: env['HEREBY_KEYCHAIN_SERVICE'] = 'other'
    if rng.random() < .3: env['LML_SECURITY'] = '/no/such'
    pe = at / rng.choice(['phone.env', 'home/.config/hereby/phone.env'])
    if rng.random() < .5: put(pe, rng.choice(['HEREBY_RELAY_URL=https://b.example\n', f'HEREBY_BIN={bins}/hereby\nHEREBY_RELAY_URL="https://c.example/"\n', 'A=$NOT_SET\n', 'false\n', 'export HEREBY_KEYCHAIN_SERVICE=x HEREBY_RELAY_URL=y\n', 'exit 4\n']))
    if rng.random() < .6: env['HEREBY_PHONE_ENV'] = str(pe)
    for program in ('hereby', 'node'): stand(at, program, rng.choice([0, 5]), 'said\n', '')
    stand(at, 'security', rng.choice([0, 0, 44]), 'keychain:\n', '')
    return [('cli', rng.choice([['--which'], ['--ready'], ['--ready'], ['--ready', 'x'], [], ['phone', 'push', 'a b', '', '*']]))], None


def health_case(rng, at, now, env):
    health_files(rng, at / 'root', now)
    stand(at, 'hermes', rng.choice([0, 0, 1]))
    if rng.random() < .3: env['HEREBY_BOT_DELIVER'] = rng.choice(['local', 'me'])
    if rng.random() < .1: env['LML_LLM_CMD'] = 'hermes "open'
    return [('health', rng.choice([[], [], [], ['--print'], ['x']]))] * 2, None


def args_case(rng, at, now, env):
    return [('job', rng.choice([[], ['x'], ['run'], ['run', 'x'], ['run', '-h'], ['run', 'x', '-h'], ['run', '--foo'], ['run', 'nudge', 'more', '--foo'], ['install', 'x'], ['-h'], ['--foo'], ['install', '--dry-run', '-h']]))], None


def command(kind, name, args, at):
    if kind == 'blood': return [str(at.parent / 'repo/blood/build/hereby-helpers'), name, *args]
    mini = at.parent / 'repo/mini'
    if name == 'cli': return [str(mini / 'hereby-cli'), *args]
    module, prog = ('hereby_jobs', 'hereby-job') if name == 'job' else ('live_meeting_health', 'live_meeting_health.py')
    # The stand-in is what the jobs start as Python.
    return [sys.executable, '-c', f'import sys; sys.path.insert(0, {str(mini)!r}); sys.argv = {[prog, *args]!r}; sys.executable = {str(at.parent / "bin/python3")!r}; import {module} as m; raise SystemExit(m.main())']


def tree(at, known, clean):
    out = {}
    for p in sorted(at.rglob('*')):
        name = str(p.relative_to(at))
        if name.startswith(('fake/', 'review')) and name not in ('fake/calls',) and not name.startswith('fake/loaded'): continue
        text = None if p.is_dir() else TIME.sub(lambda m: m[0] if m[0] in known else 'TIME', clean(p.read_bytes().decode('utf-8', 'replace')))
        # What reloads the job that is installing runs beside the install.
        if name == 'fake/calls' and ' <- job health, its parent no' in text: text = '\n\n'.join(sorted(text.split('\n\n')))
        out[name] = (oct(p.stat().st_mode & 0o777), text if text is None or len(text) < 100_000 else (len(text), hash(text)))
    return out


def said(kind, text):
    """An exception that nothing catches: its class. Blood says it in one line, Python with its traceback."""
    last = text.strip().splitlines()[-1] if text.strip() else ''
    if 'Traceback' in text or re.match(r'[A-Z]\w+(Error|Expired): ', last): return last.split(':')[0]
    # A shell names its line for a program that would not start.
    return ' '.join(re.sub(r'\S*hereby-cli: (61: exec: )?(\S+?):? (Permission denied|could not be started)', r'hereby-cli: \2 did not start', text).split())


def one(kind, at, seed, now, make):
    rng = random.Random(seed)
    base = at.parent
    (at / 'fake/loaded').mkdir(parents=True); (at / 'home').mkdir()
    env = {'HOME': str(at / 'home'), 'PATH': f'{base}/bin:/usr/bin:/bin', 'LML_ROOT': str(at / 'root'), 'XDG_CONFIG_HOME': str(at / 'xdg'), 'FAKE': str(at / 'fake'), 'HEREBY_PYTHON': str(base / 'bin/python3'),
           'LML_SECURITY': str(base / 'bin/security'), 'HEREBY_REVIEW_REPO': str(at / 'none'), 'HEREBY_PROCESSING_SCRIPT': str(at / 'none.sh'), 'TZ': 'America/Chicago'}
    steps, held = make(rng, at, now, env)
    lock = None
    if held:
        import fcntl
        held.parent.mkdir(parents=True, exist_ok=True); lock = open(held, 'a'); fcntl.flock(lock, fcntl.LOCK_EX)
    known = {m[0] for p in at.rglob('*') if p.is_file() and p.stat().st_size < 100_000 for m in TIME.finditer(p.read_bytes().decode('utf-8', 'replace'))}
    clean = lambda s: TOML.sub('not valid TOML', re.sub(r'query-processing-\w{8}', 'query-X', s.replace(str(at), 'AT').replace(f'{base}/repo/mini/hereby-cli', 'hereby-cli')).replace(str(base), 'BASE'))
    ran = []
    for step in steps:
        if callable(step): step(); continue
        r = subprocess.run(command(kind, step[0], step[1], at), capture_output=True, cwd=at, timeout=60, env=env, stdin=subprocess.DEVNULL)
        if env.get('HEREBY_JOB_PID') and env.get('LML_LAUNCHCTL'): time.sleep(.6)
        ran.append({'case': step, 'code': r.returncode, 'out': ' '.join(clean(r.stdout.decode('utf-8', 'replace')).split()), 'err': said(kind, clean(r.stderr.decode('utf-8', 'replace'))), 'files': tree(at, known, clean)})
    if lock: lock.close()
    return ran


def prepare(base):
    """The stand-ins, and a checkout for both programs to find their own scripts in."""
    names = ['python3', 'hermes', 'crontab', 'launchctl', 'security', 'hereby', 'watcher', 'sleep']
    for name in names: put(base / 'bin' / name, STAND_IN)
    put(base / 'bin/no-line', 'echo "no line $*"\n')
    for name in ('hereby', 'node'): put(base / 'cli' / name, STAND_IN)
    shutil.copytree(MINI, base / 'repo/mini', ignore=shutil.ignore_patterns('tests', '__pycache__'))
    put(base / 'repo/mini/live-meeting-phone-answer', STAND_IN.replace('name=${0##*/}', 'name=answer'))
    put(base / 'repo/mini/phone-sync.sh', STAND_IN.replace('name=${0##*/}', 'name=sh-script'))
    (base / 'repo/blood/build').mkdir(parents=True); shutil.copy(BUILT, base / 'repo/blood/build/hereby-helpers')
    for folder in ('bin', 'cli'):
        for p in (base / folder).iterdir(): p.chmod(0o755)
    (base / 'repo/mini/live-meeting-phone-answer').chmod(0o755)
    # Nothing real can be started: every program that a run and an install need is started from here, and the folders that
    # a job puts first on PATH have no Hermes or Hereby CLI, the programs that are found by their names.
    real = next(filter(None, (shutil.which(name, path='/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin') for name in ('hermes', 'hereby'))), None)
    if real: raise SystemExit(f'not safe to run here: a job would start the real {real}')
    for kind in ('python', 'blood'):
        at = base / f'proof-{kind}'
        def proof(rng, at, now, env):
            stand(at, 'python3', 0, 'hello\n'); stand(at, 'security', 0); put(at / 'home/.hermes/cron/jobs.json', '[{"name": "live-meeting-nudge"}]')
            env.update(HEREBY_BIN=str(base / 'bin/hereby'), HEREBY_RELAY_URL='x', LML_LAUNCHCTL=str(base / 'bin/launchctl'))
            return [('job', ['run', 'meeting-bot-tick']), ('job', ['install']), lambda: env.update(HEREBY_SCHEDULER='cron', LML_CRONTAB=str(base / 'bin/crontab')), ('job', ['install'])], None
        one(kind, at, 1, datetime.now().astimezone(), proof)
        started = {Path(line.split(' <- ')[0]) for line in (at / 'fake/calls').read_text().splitlines() if ' <- ' in line}
        want = {base / 'bin' / n for n in ('python3', 'hermes', 'crontab', 'launchctl', 'security')}
        if started != want: raise SystemExit(f'{kind}: these were started, not the stand-ins: {started ^ want}')
        if not (at / 'home/Library/LaunchAgents').is_dir() or Path.home() == at / 'home': raise SystemExit('the made-up home is not the one in use')
    print('stand-ins: python3, hermes, crontab, launchctl and security all started from the made-up folder, in both programs')


def children(base):
    """How a program that a job starts ends: by itself, out of time, or not started at all."""
    sys.path.insert(0, str(MINI)); import hereby_jobs
    put(base / 'plain', 'echo hi'); (base / 'plain').chmod(0o755); put(base / 'no-x', '#!/bin/sh\n')
    pids, rows = base / 'pids', []
    def ends(words, seconds, **kw):
        try: r = subprocess.run(words, capture_output=True, text=True, timeout=seconds, **kw)
        except Exception as e:
            kept = lambda b: b.decode() if isinstance(b, bytes) else b or ''
            return f'{type(e).__name__}: {e}', kept(getattr(e, 'stdout', '')), kept(getattr(e, 'stderr', ''))
        return r.returncode, r.stdout, r.stderr
    sh = lambda script: ['sh', '-c', script]
    for words in (sh('echo a; echo b >&2; exit 3'), sh('kill -15 $$'), sh('printf "a\\r\\nb\\rc"'), sh(f'echo early; sleep 30 & echo $! >> "{pids}"; sleep 30'), sh('(sleep .3; echo late) & echo now'),
                  sh('cat; echo "$#"'), sh('exec >&- 2>&-; sleep .2; exit 4'), sh('head -c 300000 /dev/zero | tr "\\0" x; head -c 300000 /dev/zero | tr "\\0" y >&2'), [str(base / 'gone')], [str(base)], [str(base / 'no-x')], [str(base / 'plain')], ['no-such-program', "it's"]):
        done = hereby_jobs.child(words, 1)
        rows.append({'run': words, 'seconds': 1, 'alone': True, 'input': None, 'code': done.returncode, 'out': done.stdout, 'err': done.stderr})
        code, out, err = ends(words, 1, input='given\n' * 40_000)
        rows.append({'run': words, 'seconds': 1, 'alone': False, 'input': 'given\n' * 40_000, 'code': code, 'out': out, 'err': err})
    put(base / 'rows.jsonl', ''.join(json.dumps(r) + '\n' for r in rows))
    before = len(pids.read_text().split())
    r = subprocess.run([BUILT, 'selftest', str(base / 'rows.jsonl')], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    # Each run left one sleeping: the one that a job started must be gone, in Blood as in Python.
    alive = [Path(f'/proc/{pid}').exists() if Path('/proc').exists() else subprocess.run(['ps', '-p', pid], capture_output=True).returncode == 0 for pid in pids.read_text().split()]
    for pid, on in zip(pids.read_text().split(), alive):
        if on: os.kill(int(pid), 9)
    print(f'started programs: {r.stderr.strip()[:1500]}; left running, job then message: python {alive[:before]}, blood {alive[before:]}')
    return bool(r.returncode) or alive[:before] != alive[before:]


def show(name, p, b):
    """From just before the first place they differ."""
    p, b = str(p), str(b)
    i = max(next((i for i, (x, y) in enumerate(zip(p, b)) if x != y), min(len(p), len(b))) - 80, 0)
    print(f'  {name}: python {p[i:i + 400]!r}\n  {" " * len(name)}  blood  {b[i:i + 400]!r}')


def main():
    mode, n = sys.argv[1], int(sys.argv[2])
    base = Path(tempfile.mkdtemp(prefix='hereby-bench-', dir=os.environ.get('BENCH_DIR')))
    cases = [run_case] * 5 + [install_case] * 4 + [health_case] * 3 + [cli_case] * 3 + [args_case]
    try:
        prepare(base)
        first = int(sys.argv[3]) if len(sys.argv) > 3 else 1
        if mode == 'parity':
            failed = children(base)
            def both(i):
                now, make = datetime.now().astimezone(), cases[i % len(cases)]
                out = [one(k, base / f'{i}-{k}', first * 100_000 + i, now, make) for k in ('python', 'blood')]
                for k in ('python', 'blood'): shutil.rmtree(base / f'{i}-{k}', ignore_errors=True)
                return make.__name__, *out
            with ThreadPoolExecutor(3) as pool: rows = list(pool.map(both, range(n)))
            bad = [(m, p, b) for m, p, b in rows if p != b]
            for make, python, blood in bad[:8]:
                for p, b in zip(python, blood):
                    if p == b: continue
                    print('DIFFERS', make, p['case'])
                    for key in ('code', 'out', 'err'):
                        if p[key] != b[key]: show(key, p[key], b[key])
                    for name in sorted({*p['files'], *b['files']}):
                        if p['files'].get(name) != b['files'].get(name): show(name, p['files'].get(name), b['files'].get(name))
                    break
            kinds = {c.__name__[:-5]: sum(m == c.__name__ for m, _, _ in rows) for c in cases}
            print(f'parity: {n - len(bad)} of {n} identical ({kinds})')
            return bool(bad) or failed
        def quiet(rng, at, now, env): return [], None
        for label, name, args, more in (('job run nudge, a script that does nothing', 'job', ['run', 'nudge'], {}), ('health, nothing wrong', 'health', [], {}), ('install --dry-run, launchd', 'job', ['install', '--dry-run'], {'LML_LAUNCHCTL': str(base / 'bin/launchctl')}), ('hereby-cli --which', 'cli', ['--which'], {'HEREBY_BIN': str(base / 'bin/hereby')})):
            took = {'python': [], 'blood': []}
            for k in took: one(k, base / f'{label}-{k}', 1, datetime.now().astimezone(), quiet)
            for i in range(n + 1):
                for k in ('python', 'blood') if i % 2 else ('blood', 'python'):
                    at = base / f'{label}-{k}'
                    env = {'HOME': str(at / 'home'), 'PATH': f'{base}/bin:/usr/bin:/bin', 'LML_ROOT': str(at / 'root'), 'FAKE': str(at / 'fake'), 'HEREBY_PYTHON': str(base / 'bin/python3'), **more}
                    # The command as it is installed, on the Python that runs this.
                    words = command(k, name, args, at)
                    began = time.perf_counter(); subprocess.run(words, capture_output=True, env=env, cwd=at, check=True)
                    if i: took[k].append((time.perf_counter() - began) * 1e3)
            a, b = (statistics.median(took[k]) for k in ('python', 'blood'))
            print(f'{label}: python {a:.1f} ms, blood {b:.1f} ms, {a / b:.1f}x, {n} runs')
    finally: shutil.rmtree(base, ignore_errors=True)


raise SystemExit(main())
