"""Hereby's timed jobs on the receiver host: what runs, when, and what happens when one keeps failing.

Hereby keeps its own clock: launchd on macOS, the user's crontab anywhere else. Each entry runs `hereby-job run NAME`,
which runs the job once, keeps its last result in <storage root>/jobs/NAME.json, and sends one alert through Hereby's
alert path (live_meeting_health.deliver) when a job fails three runs in a row or stops running. Hermes is called only
to send a message to the user and for the AI step of meeting processing; it schedules nothing of Hereby's.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import platform
import plistlib
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import tomllib
from dataclasses import dataclass
from datetime import timedelta
from pathlib import Path

import lml_settings
from live_meeting_health import deliver
from lml_common import atomic_write, dt, locked, now_local, private_dir, read_json, root_path

MINI = Path(__file__).resolve().parent
COMMAND = MINI / 'hereby-job'
LABEL = 'sh.hereby.'
FAILURES = 3
# A job that fails, works once and fails again, over and over, is still reported at most this often.
QUIET = timedelta(hours=24)
# A gap this long between any two job runs means the host was off or asleep, so no job is called stopped for it.
AWAKE_GAP = timedelta(minutes=10)
LOG_BYTES = 1_000_000
# What `crontab -l` says when the user has none: vixie-cron, cronie and macOS, then busybox. Any other failure says
# nothing about what is in it.
NO_CRONTAB = re.compile(r"no crontab for |can't open '[^'/]*': No such file or directory")
BLOCK = ('# BEGIN Hereby timed jobs (written by mini/install.sh)', '# END Hereby timed jobs')
# A line that runs a job of Hereby's, wherever Hereby and Python are. The quote is shlex.quote()'s.
JOB_LINE = re.compile(r"/hereby-job'? run [\w-]")
# What a job is installed with, kept for its later runs: launchd and cron start it with none of the installer's
# environment.
KEPT = ('HEREBY_BOT_DELIVER', 'HEREBY_PROCESSING_SCRIPT', 'HEREBY_REPO', 'HEREBY_RELAY_URL', 'HEREBY_BIN',
        'HEREBY_REVIEW_REPO', 'HEREBY_PHONE_ENV', 'HEREBY_KEYCHAIN_SERVICE', 'HEREBY_PHONE_PUSH_CMD', 'MEETING_BOT_ROOT')
PROCESSING_PROMPT = (
    'The hourly check found a meeting waiting. Run the meeting-processing skill now. The script output lists what is '
    'not filed yet: "listener" captures (check_listener.py, the primary source) and "granola" notes '
    '(check_granola.py, the fallback). Process each meeting once, oldest first, through every step of the skill. When '
    'a meeting has both a listener capture and a Granola note, file the listener capture; the other then counts as a '
    'duplicate. A meeting is finished only when its watcher\'s --mark prints "processed": true; a refusal names the '
    'step you skipped: do that step, then mark again. After each mark, list both watchers again. You are done only '
    'when both print []. Report every --mark output verbatim. Never say a meeting is processed without the gate\'s '
    '"processed": true.')


@dataclass(frozen=True)
class Job:
    name: str
    # How an alert names it.
    title: str
    # Seconds between runs. 0 keeps it running; None means an event starts it, so it has no scheduler entry.
    every: int | None
    cron: str = ''
    # The Hermes cron jobs that did this work before Hereby scheduled itself.
    hermes: tuple = ()
    timeout: int = 300
    # Its standard output is a message for the user.
    speaks: bool = False


JOBS = {job.name: job for job in (
    Job('meeting-bot-tick', 'notetaker check', 60, '* * * * *', ('meeting-bot-tick',), 120, speaks=True),
    Job('health', 'recording health check', 60, '* * * * *', ('live-meeting-nudge',), 120),
    Job('auto-update', 'update check', 300, '*/5 * * * *', ('hereby-auto-update',), 600),
    Job('meeting-brief', 'meeting brief', 300, '*/5 * * * *', ('live-meeting-brief',), 600),
    Job('phone-sync', 'iPhone sync', 300, '*/5 * * * *', ('hereby-phone-sync',), 600),
    Job('phone-answer', 'iPhone answer service', 0),
    Job('meeting-processing', 'hourly meeting processing check', 3600, '7 * * * *', ('listener-meeting-processing',), 2700),
    Job('nudge', 'live nudge check', None, timeout=120),
)}


def processing_script(env=os.environ):
    return Path(env.get('HEREBY_PROCESSING_SCRIPT')
                or Path.home() / 'command-center/skills/custom-skills/meeting-processing/scripts/listener-watch.sh')


def child(argv, timeout, **kwargs):
    """Runs a command to its end or to `timeout` seconds. It gets its own process group, so one that runs over is
    stopped along with whatever it started, and nothing is left holding its output open."""
    argv = [str(word) for word in argv]
    try:
        process = subprocess.Popen(argv, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                   start_new_session=True, **kwargs)
    except OSError as exc:
        return subprocess.CompletedProcess(argv, 127, '', f'could not start ({exc.strerror})')
    try:
        out, err = process.communicate(timeout=timeout)
        return subprocess.CompletedProcess(argv, process.returncode, out, err)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            process.communicate(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        return subprocess.CompletedProcess(argv, 124, '', f'timed out after {timeout} seconds')


def wake(output):
    """Whether a watcher's output asks for the AI step: anything but nothing or a last line of {"wakeAgent": false}."""
    lines = [line for line in output.splitlines() if line.strip()]
    if not lines:
        return False
    try:
        gate = json.loads(lines[-1])
    except ValueError:
        return True
    return not isinstance(gate, dict) or gate.get('wakeAgent', True) is not False


def process_meetings(job, root):
    """The hourly net under the call-end handoff: the user's watcher lists what is not filed, and only then is Hermes
    asked to file it. What Hermes prints can quote a meeting, so none of it is kept."""
    listed = child([processing_script()], 300)
    if listed.returncode:
        return listed
    if not wake(listed.stdout):
        return subprocess.CompletedProcess(listed.args, 0, '', '')
    fd, name = tempfile.mkstemp(dir=private_dir(root / 'queries'), prefix='query-processing-')
    try:
        with os.fdopen(fd, 'w', encoding='utf-8') as stream:
            stream.write(PROCESSING_PROMPT + '\n\n## Script Output\n' + listed.stdout)
        hermes = shlex.split(os.environ.get('LML_LLM_CMD', 'hermes'))
        result = child([*hermes, 'chat', '-Q', '--oneshot', '-s', 'meeting-processing', '-t', 'terminal,file,skills',
                        '--source', 'tool', '--query-file', name], job.timeout)
    finally:
        Path(name).unlink(missing_ok=True)
    return subprocess.CompletedProcess(result.args, result.returncode, '',
                                       'Hermes could not file the waiting meetings' if result.returncode else '')


def perform(job, root):
    """One run of `job`: its exit status, what it printed and what it said went wrong."""
    python = sys.executable
    if job.name == 'meeting-bot-tick':
        return child([python, MINI / 'meeting-bot', 'tick'], job.timeout)
    if job.name == 'health':
        return child([python, MINI / 'live_meeting_health.py'], job.timeout)
    if job.name == 'nudge':
        return child([python, MINI / 'live_meeting_nudge.py'], job.timeout)
    if job.name == 'auto-update':
        return child([python, MINI / 'auto_update.py', '--repo', os.environ.get('HEREBY_REPO') or MINI.parent], job.timeout)
    if job.name == 'meeting-brief':
        return child([python, MINI / 'live_meeting_brief.py'], job.timeout)
    if job.name == 'phone-sync':
        return child(['sh', MINI / 'phone-sync.sh'], job.timeout)
    if job.name == 'phone-answer':
        # It answers until it is stopped, so nothing waits a set time for it or holds what it prints.
        try:
            code = subprocess.run([str(MINI / 'live-meeting-phone-answer')], stdin=subprocess.DEVNULL).returncode
        except OSError:
            code = 127
        return subprocess.CompletedProcess([], code, '', '')
    return process_meetings(job, root)


def jobs_dir(root):
    return private_dir(Path(root) / 'jobs')


def log(root, name, now, text):
    path = jobs_dir(root) / f'{name}.log'
    try:
        if path.stat().st_size > LOG_BYTES:
            path.write_bytes(path.read_bytes()[-LOG_BYTES // 2:])
    except OSError:
        pass
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    with os.fdopen(fd, 'a', encoding='utf-8') as stream:
        for line in text.strip().splitlines():
            stream.write(f'{now.strftime("%Y-%m-%d %H:%M:%S")} {line}\n')


def claim(root, name, key, now):
    """True for the one caller that may send the `key` alert about job `name`. It holds until the job runs clean, and
    for a day after any alert about that job."""
    with locked(jobs_dir(root) / '.lock'):
        state = read_json(jobs_dir(root) / f'{name}.json', {}) or {}
        last = _when(state.get('last_alert'))
        if state.get(key) or (last and now - last < QUIET):
            return False
        atomic_write(jobs_dir(root) / f'{name}.json', {**state, key: now.isoformat(), 'last_alert': now.isoformat()})
        return True


def release(root, name, key):
    with locked(jobs_dir(root) / '.lock'):
        state = read_json(jobs_dir(root) / f'{name}.json', {}) or {}
        state.pop(key, None)
        state.pop('last_alert', None)
        atomic_write(jobs_dir(root) / f'{name}.json', state)


def alert(root, name, key, now, text, send):
    """One alert per failing stretch. An alert that could not be sent is tried again on the next run."""
    if not claim(root, name, key, now):
        return
    try:
        sent = send(text)
    except Exception:
        sent = False
    if not sent:
        release(root, name, key)


def _when(value):
    try:
        return dt(value)
    except (TypeError, ValueError):
        return None


def clock(value):
    return value.strftime('%I:%M %p').lstrip('0')


def record(root, job, code, note, started, now, send=deliver):
    """Keeps the run's result, and alerts once when it is the third failure in a row."""
    lasted = (now - started).total_seconds()
    with locked(jobs_dir(root) / '.lock'):
        path = jobs_dir(root) / f'{job.name}.json'
        state = read_json(path, {}) or {}
        # A service that ran for a while before it stopped starts a new stretch.
        if code == 0 or (job.every == 0 and lasted > 600):
            state = {'failures': 0, **{key: state[key] for key in ('last_alert',) if key in state}}
        if code:
            state['failures'] = state.get('failures', 0) + 1
            state['last_error'] = note
        else:
            state['last_ok'] = now.isoformat()
        state['last_run'] = now.isoformat()
        state.pop('stopped', None)
        atomic_write(path, state)
    if state.get('failures', 0) >= FAILURES:
        alert(root, job.name, 'alerted', now,
              f"Hereby's {job.title} has failed {state['failures']} runs in a row ({note}). It keeps trying; you will "
              f"not be told again until it has worked once, and at most once a day. Its log is {jobs_dir(root) / (job.name + '.log')} on the "
              'machine that receives your meetings.', send)


def sweep(root, now, send=deliver):
    """Alerts once for each scheduled job that has stopped running, which its own run could never report."""
    with locked(jobs_dir(root) / '.lock'):
        awake = read_json(jobs_dir(root) / 'awake.json', {}) or {}
        try:
            since = dt(awake['since']) if now - dt(awake['seen']) <= AWAKE_GAP else now
        except (KeyError, TypeError, ValueError):
            since = now
        atomic_write(jobs_dir(root) / 'awake.json', {'since': since.isoformat(), 'seen': now.isoformat()})
    installed = read_json(jobs_dir(root) / 'install.json', {}) or {}
    for name, every in (installed.get('jobs') or {}).items():
        if not every or name not in JOBS:
            continue
        state = read_json(jobs_dir(root) / f'{name}.json', {}) or {}
        try:
            last = max(dt(state.get('last_run') or installed['at']), since)
        except (KeyError, TypeError, ValueError):
            continue
        # Three missed turns, and the longest one run may take, before it is called stopped.
        if now - last > timedelta(seconds=3 * every + JOBS[name].timeout):
            ran = _when(state.get('last_run'))
            since_text = f'{ran:%a} {clock(ran)}' if ran else 'it was scheduled'
            alert(root, name, 'stopped', now,
                  f"Hereby's {JOBS[name].title} has not run since {since_text}. It should run every "
                  f"{every // 60} minute{'s' if every >= 120 else ''}. Run mini/install.sh again on the machine that "
                  'receives your meetings.', send)


def kept_env(root):
    kept = (read_json(jobs_dir(root) / 'install.json', {}) or {}).get('env')
    return kept if isinstance(kept, dict) else {}


def installed_root():
    """Where this install keeps its jobs when the settings file has a mistake in it: the storage_root the file still
    names, else the default. None when no install is there, because then nothing says where its messages go."""
    try:
        named = tomllib.loads(lml_settings.path().read_text(encoding='utf-8')).get('storage_root')
    except (OSError, ValueError):
        named = None
    valid, _ = lml_settings.FIELDS['storage_root']
    root = Path(named).expanduser() if valid(named) else lml_settings.Settings.storage_root
    return root if (root / 'jobs/install.json').is_file() else None


def run(name, *, root=None, send=deliver, clock_now=now_local):
    job, mistake = JOBS[name], None
    try:
        root = Path(root or root_path())
    except lml_settings.SettingsError as exc:
        root, mistake = installed_root(), exc
        if root is None:
            raise
        # deliver() looks the root up again to keep a `local` message.
        os.environ['LML_ROOT'] = str(root)
    for key, value in kept_env(root).items():
        os.environ.setdefault(key, str(value))
    home = Path.home()
    os.environ['PATH'] = os.pathsep.join(['/opt/homebrew/bin', '/usr/local/bin', '/usr/bin', '/bin', str(home / '.local/bin'),
                                          str(home / '.npm-global/bin'), os.environ.get('PATH', '')])
    # The installer reads these to leave the job it is running under alone until that job has ended.
    os.environ['HEREBY_JOB'], os.environ['HEREBY_JOB_PID'] = name, str(os.getpid())
    with open(jobs_dir(root) / f'{name}.run.lock', 'a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            # Its last run is still going. cron starts a job again regardless; an event can arrive mid-run.
            return 0
        started = clock_now()
        try:
            result = subprocess.CompletedProcess([], 1, '', str(mistake)) if mistake else perform(job, root)
            code, said, error = result.returncode, (result.stdout or '').strip(), (result.stderr or '').strip()
        except Exception as exc:
            code, said, error = 1, '', type(exc).__name__
        if code == 0 and said and job.speaks and not send(said):
            code, said, error = 1, '', 'a message for you could not be sent'
        now = clock_now()
        note = f'exit {code}'
        if code:
            log(root, name, now, f'{note}: {error[-2000:]}' if error else note)
        elif said and not job.speaks:
            log(root, name, now, said)
        record(root, job, code, note, started, now, send)
    try:
        sweep(root, now, send)
    except Exception:
        pass
    if mistake:
        raise mistake
    return code


# Installing: which jobs this host is set up for, their scheduler entries, and the Hermes cron jobs they replace.

def phone_missing(env=os.environ):
    """'' when the iPhone features are set up, else what is missing (hereby-cli --ready says it)."""
    result = child([MINI / 'hereby-cli', '--ready'], 30, env=dict(env))
    return '' if result.returncode == 0 else (result.stderr.strip() or 'the Hereby CLI is not set up')


def left_out(kind, env=os.environ):
    """Job name -> why it is not scheduled on this host, for each job that is not."""
    result = {}
    try:
        collector = lml_settings.load().calendar_collector
    except lml_settings.SettingsError as exc:
        collector, result['meeting-brief'] = True, str(exc)
    if collector is None:
        result['meeting-brief'] = 'calendar_collector is not set in the settings file'
    phone = phone_missing(env)
    if phone and not env.get('HEREBY_PHONE_PUSH_CMD'):
        result['phone-sync'] = phone
    if phone:
        result['phone-answer'] = phone
    elif kind != 'launchd':
        result['phone-answer'] = 'it needs launchd to keep it running'
    watcher = processing_script(env)
    if not os.access(watcher, os.X_OK):
        result['meeting-processing'] = f'no meeting-processing watcher at {watcher} (set HEREBY_PROCESSING_SCRIPT to use one)'
    return result


def scheduler(env=os.environ):
    """('launchd', launchctl) on macOS and ('cron', crontab) elsewhere. $HEREBY_SCHEDULER picks one; $LML_LAUNCHCTL
    and $LML_CRONTAB name the programs."""
    kind = env.get('HEREBY_SCHEDULER') or ('launchd' if env.get('LML_LAUNCHCTL') or platform.system() == 'Darwin' else 'cron')
    if kind == 'launchd':
        return kind, env.get('LML_LAUNCHCTL') or shutil.which('launchctl') or shutil.which('launchctl', path='/bin')
    return 'cron', env.get('LML_CRONTAB') or shutil.which('crontab')


def start_soon(name):
    """Asks launchd to run a timed job now instead of at its next time, in the job's own session. It does not wait:
    launchd keeps 10 seconds between two starts of a job, and `kickstart` returns only then. Under cron, or with the job
    not installed, it runs at its next time as usual."""
    kind, launchctl = scheduler()
    if kind != 'launchd' or not launchctl:
        return
    try:
        subprocess.Popen([launchctl, 'kickstart', f'gui/{os.getuid()}/{LABEL}{name}'], stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError:
        pass


def plist(job, python, home):
    logs = home / 'Library/Logs/Hereby'
    data = {'Label': LABEL + job.name, 'ProgramArguments': [python, str(COMMAND), 'run', job.name],
            'RunAtLoad': True, 'StandardOutPath': str(logs / 'jobs.log'), 'StandardErrorPath': str(logs / 'jobs.log')}
    if job.every:
        # What a run starts and leaves going, like the notetaker's follower, must outlive the run.
        data.update(StartInterval=job.every, AbandonProcessGroup=True)
    else:
        data.update(KeepAlive=True, ThrottleInterval=30)
    return plistlib.dumps(data)


class Launchd:
    def __init__(self, launchctl, home, say, dry_run):
        self.launchctl, self.home, self.say, self.dry_run = launchctl, home, say, dry_run
        self.domain = f'gui/{os.getuid()}'
        self.added = []

    def path(self, name):
        return self.home / 'Library/LaunchAgents' / f'{LABEL}{name}.plist'

    def loaded(self, name):
        return child([self.launchctl, 'print', f'{self.domain}/{LABEL}{name}'], 30).returncode == 0

    def bootstrap(self, name):
        # launchd can still be taking the old job down for a moment after bootout.
        for wait in (0, 1, 3):
            time.sleep(wait)
            result = child([self.launchctl, 'bootstrap', self.domain, self.path(name)], 30)
            if result.returncode == 0:
                return
        raise RuntimeError(f'launchctl could not load {LABEL}{name}: {result.stderr.strip() or result.returncode}')

    def reload_after(self, name, pid):
        """Reloads the job this installer is running under once that run has ended: booting it out now would kill the
        update that is doing the installing. The helper has its own session, so launchd does not take it down with the
        job."""
        script = ('while kill -0 "$1" 2>/dev/null; do sleep 1; done; "$2" bootout "$3/$4" 2>/dev/null; sleep 1; '
                  '"$2" bootstrap "$3" "$5" || { sleep 5; "$2" bootstrap "$3" "$5"; }')
        subprocess.Popen(['/bin/sh', '-c', script, 'sh', pid, self.launchctl, self.domain, LABEL + name, str(self.path(name))],
                         start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL)

    def install(self, job, python):
        path, data = self.path(job.name), plist(job, python, self.home)
        same = path.is_file() and path.read_bytes() == data
        loaded = self.loaded(job.name)
        if same and loaded:
            return
        self.say(f'schedule {LABEL}{job.name}' + (f' every {job.every} seconds' if job.every else ', kept running'))
        if self.dry_run:
            return
        private_dir(self.home / 'Library/Logs/Hereby')
        path.parent.mkdir(parents=True, exist_ok=True)
        if not same:
            temporary = path.with_suffix('.plist.tmp')
            temporary.write_bytes(data)
            temporary.chmod(0o600)
            os.replace(temporary, path)
        if not loaded:
            self.added.append(job.name)
        if loaded and os.environ.get('HEREBY_JOB') == job.name and os.environ.get('HEREBY_JOB_PID'):
            self.reload_after(job.name, os.environ['HEREBY_JOB_PID'])
            return
        if loaded:
            child([self.launchctl, 'bootout', f'{self.domain}/{LABEL}{job.name}'], 30)
        self.bootstrap(job.name)

    def restart(self, name):
        """Starts a kept-running job again: it reads what the install was given once, when it starts."""
        self.say(f'restart {LABEL}{name}')
        child([self.launchctl, 'bootout', f'{self.domain}/{LABEL}{name}'], 30)
        self.bootstrap(name)

    def remove(self, name, why):
        path, loaded = self.path(name), self.loaded(name)
        if not loaded and not path.exists():
            return
        self.say(f'remove {LABEL}{name}: {why}')
        if self.dry_run:
            return
        if loaded:
            child([self.launchctl, 'bootout', f'{self.domain}/{LABEL}{name}'], 30)
        path.unlink(missing_ok=True)

    def undo(self):
        for name in self.added:
            child([self.launchctl, 'bootout', f'{self.domain}/{LABEL}{name}'], 30)
            self.path(name).unlink(missing_ok=True)


def crontab_lines(jobs, python):
    return [BLOCK[0], *(f'{job.cron} {shlex.quote(python)} {shlex.quote(str(COMMAND))} run {job.name} >/dev/null 2>&1'
                        for job in jobs), BLOCK[1]]


def install_cron(crontab, jobs, python, say, dry_run):
    """Hereby's lines in the user's crontab, between two marker lines. Each install writes them anew, also one that the
    user changed. Every line that runs no job of Hereby's is left as it is, also below a block whose last marker is gone."""
    listed = child([crontab, '-l'], 30)
    if listed.returncode and not NO_CRONTAB.search(listed.stderr):
        raise RuntimeError(listed.stderr.strip() or f'exit {listed.returncode}')
    current = listed.stdout.splitlines() if listed.returncode == 0 else []
    kept, inside = [], False
    for line in current:
        if line.strip() == BLOCK[0]:
            inside = True
        elif line.strip() == BLOCK[1]:
            inside = False
        elif not inside or not JOB_LINE.search(line):
            kept.append(line)
    wanted = kept + crontab_lines(jobs, python)
    if wanted == current:
        return
    say('write Hereby\'s lines in your crontab: ' + ', '.join(job.name for job in jobs))
    if dry_run:
        return
    written = subprocess.run([crontab, '-'], input='\n'.join(wanted) + '\n', capture_output=True, text=True, timeout=30)
    if written.returncode:
        raise RuntimeError(f'crontab refused Hereby\'s lines: {written.stderr.strip() or written.returncode}')


def hermes_jobs(env=os.environ):
    """Hermes's cron jobs by name, read from its own file; {} when Hermes keeps none here."""
    store = Path(env.get('HERMES_HOME') or Path.home() / '.hermes') / 'cron/jobs.json'
    data = read_json(store, [])
    rows = data.get('jobs') if isinstance(data, dict) else data
    return {row['name']: row for row in rows if isinstance(row, dict) and isinstance(row.get('name'), str)} \
        if isinstance(rows, list) else {}


def retire_hermes(say, dry_run, env=os.environ):
    """Pauses each Hermes cron job whose work Hereby now schedules itself, or that this host is not set up for. It runs
    only once Hereby's own entries are in place. Nothing is deleted, so `hermes cron resume NAME` brings one back. A
    pause that fails is said and left for the next install, never an error: both schedulers running a job is safe,
    because every job holds a lock while it runs, and an installer that failed here would be rolled back by the
    updater with some jobs already paused."""
    existing = hermes_jobs(env)
    for job in JOBS.values():
        for name in job.hermes:
            row = existing.get(name)
            if not row or row.get('enabled', True) is False or row.get('state') == 'paused':
                continue
            say(f'pause the Hermes cron job {name}: Hereby keeps its own schedule now')
            if dry_run:
                continue
            paused = child(['hermes', 'cron', 'pause', name], 30, env=dict(env))
            if paused.returncode:
                print(f'Could not pause the Hermes cron job {name} ({paused.stderr.strip() or paused.returncode}). '
                      f'Run `hermes cron pause {name}`.', file=sys.stderr)


def install(*, dry_run=False, root=None, env=os.environ, out=sys.stdout):
    """Schedules every job this host is set up for, removes the ones it is not, then pauses the Hermes cron jobs that
    did the same work. Safe to run again: an entry that is already right is not touched."""
    def say(text):
        print(('Would ' if dry_run else 'Hereby: ') + text, file=out)
    # The path the installer chose, not this interpreter's own: Homebrew's resolves to a versioned folder that the
    # next Python upgrade removes, and every entry would then fail to start with nothing left to say so.
    python = env.get('HEREBY_PYTHON') or sys.executable
    kind, program = scheduler(env)
    if not program:
        raise RuntimeError("Hereby's timed jobs need launchd (macOS) or a crontab command, and this machine has neither.")
    missing = left_out(kind, env)
    wanted = [job for job in JOBS.values() if job.every is not None and job.name not in missing]
    for name, why in missing.items():
        print(f'Skipped {LABEL}{name}: {why}.', file=out)
    root = Path(root or root_path())
    if kind == 'launchd':
        launchd = Launchd(program, Path.home(), say, dry_run)
        try:
            for job in wanted:
                launchd.install(job, python)
        except Exception:
            # Nothing of Hermes's has been paused yet, so the old schedule still runs everything.
            launchd.undo()
            raise
        for name, why in missing.items():
            launchd.remove(name, why)
    else:
        install_cron(program, wanted, python, say, dry_run)
    if not dry_run:
        kept = {**kept_env(root), **{key: env[key] for key in KEPT if env.get(key)}}
        deliver_to = (hermes_jobs(env).get('meeting-bot-tick') or {}).get('deliver')
        if isinstance(deliver_to, str) and deliver_to and 'HEREBY_BOT_DELIVER' not in kept:
            # An install that chose where the notetaker's messages go keeps that choice.
            kept['HEREBY_BOT_DELIVER'] = deliver_to
        previous = read_json(jobs_dir(root) / 'install.json', {}) or {}
        record_now = {'jobs': {job.name: job.every for job in wanted}, 'env': kept}
        if {key: previous.get(key) for key in record_now} != record_now:
            atomic_write(jobs_dir(root) / 'install.json', {**record_now, 'at': now_local().isoformat()})
            if kind == 'launchd' and previous.get('env') != kept:
                for job in wanted:
                    if not job.every:
                        launchd.restart(job.name)
    retire_hermes(say, dry_run, env)
    try:
        done = lml_settings.load().done_command
    except lml_settings.SettingsError:
        done = ''
    if 'cron run listener-meeting-processing' in done:
        print('done_command still runs the Hermes cron job listener-meeting-processing, which starts that job again. '
              'Set done_command = "hereby-job run meeting-processing" in the settings file.', file=out)
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(prog='hereby-job', description="Hereby's timed jobs on the receiver host.")
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('run', help='run one job now').add_argument('name', choices=sorted(JOBS))
    commands.add_parser('install', help='schedule the jobs with launchd or cron').add_argument('--dry-run', action='store_true')
    args = parser.parse_args(argv)
    try:
        if args.command == 'run':
            return run(args.name)
        return install(dry_run=args.dry_run)
    except (lml_settings.SettingsError, RuntimeError) as exc:
        print(exc, file=sys.stderr)
        return 1
