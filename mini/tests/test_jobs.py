"""Hereby's own timed jobs (mini/hereby_jobs.py) and the installer that schedules them: launchd on macOS, the user's
crontab elsewhere, only the pieces that are set up, the move off Hermes cron, and the one alert for a job that keeps
failing."""
import json
import os
import plistlib
import shutil
import stat
import subprocess
import sys
import time
from datetime import timedelta
from pathlib import Path

import pytest

import hereby_jobs
import live_meeting_health
from conftest import event, make_session, row
from hereby_jobs import JOBS, record
from lml_common import atomic_write, dt, read_json
from test_sync_commands import argv

MINI = Path(__file__).resolve().parents[1]
ALWAYS = ['auto-update', 'health', 'meeting-bot-tick']
OLD_HERMES = ['meeting-bot-tick', 'hereby-auto-update', 'hereby-phone-sync', 'listener-meeting-processing',
              'live-meeting-brief', 'live-meeting-nudge']
NOT_HEREBYS = ['calendar-note-sync', 'ambient-hermes-meeting-prep-trigger']

# The stand-in for launchctl. Each call is appended to $CALLS in order, and $FAKE_LOADED holds one file per loaded label.
# It is a shell script because one install calls it about ten times and Python takes ten times as long to start.
LAUNCHCTL = r'''#!/bin/sh
line='"launchctl"'
for last; do line="$line, \"$last\""; done
echo "[$line]" >> "$CALLS"
case $1 in
    print) [ -e "$FAKE_LOADED/${last##*/}" ] || exit 113 ;;
    bootstrap)
        label=$(sed -n '/<key>Label</{n;s/.*<string>\(.*\)<.*/\1/p;}' "$last")
        [ -n "$label" ] || exit 1
        if [ "$label" = "${FAKE_BOOTSTRAP_FAILS:-}" ]; then
            echo 'Bootstrap failed: 5: Input/output error' >&2
            exit 5
        fi
        : > "$FAKE_LOADED/$label" ;;
    bootout) rm "$FAKE_LOADED/${last##*/}" 2>/dev/null || exit 3 ;;
esac
'''
# One stand-in for crontab, hermes and security, which logs to $CALLS too. crontab keeps its lines in $FAKE_STATE.
FAKE = '''#!{python}
import json, os, sys
from pathlib import Path
name, args = Path(sys.argv[0]).name, sys.argv[1:]
state_file = Path(os.environ['FAKE_STATE'])
state = json.loads(state_file.read_text()) if state_file.exists() else {{'crontab': None}}
stdin = '' if sys.stdin.isatty() or name not in ('crontab', 'hermes') or args[:1] == ['cron'] else sys.stdin.read()
with open(os.environ['CALLS'], 'a') as stream:
    stream.write(json.dumps([name, *args] + ([stdin] if stdin else [])) + '\\n')
code = 0
if name == 'crontab':
    if args == ['-l']:
        if 'FAKE_CRONTAB_ERROR' in os.environ:
            sys.stderr.write(os.environ['FAKE_CRONTAB_ERROR'])
            code = 1
        elif state['crontab'] is None:
            sys.stderr.write('no crontab for user\\n')
            code = 1
        else:
            sys.stdout.write(state['crontab'])
    else:
        state['crontab'] = stdin
elif name == 'hermes' and args[:2] == ['cron', 'pause']:
    store = Path(os.environ['HOME']) / '.hermes/cron/jobs.json'
    data = json.loads(store.read_text())
    for job in data['jobs']:
        if job['name'] == args[2]:
            job.update(enabled=False, state='paused')
    store.write_text(json.dumps(data))
    code = int(os.environ.get('FAKE_PAUSE_EXIT', '0'))
elif name == 'hermes':
    code = int(os.environ.get('FAKE_HERMES_EXIT', '0'))
elif name == 'security':
    code = 0 if os.environ.get('FAKE_SIGNED_IN') == args[args.index('-a') + 1] else 44
state_file.write_text(json.dumps(state))
sys.exit(code)
'''


@pytest.fixture
def host(tmp_path):
    """A receiver host with nothing installed: a home, stand-ins on PATH for every program the installer and the jobs
    call, and an install that runs the real mini/install.sh."""
    home, bin_dir, loaded = tmp_path / 'home', tmp_path / 'bin', tmp_path / 'loaded'
    for folder in (home, bin_dir, loaded):
        folder.mkdir()
    for name in ('launchctl', 'crontab', 'hermes', 'security'):
        (bin_dir / name).write_text(LAUNCHCTL if name == 'launchctl' else FAKE.format(python=sys.executable))
        (bin_dir / name).chmod(0o755)
    env = {**{key: value for key, value in os.environ.items() if not key.startswith('HEREBY_')},
           'HOME': str(home), 'PATH': f'{bin_dir}{os.pathsep}{os.environ["PATH"]}', 'HEREBY_PYTHON': sys.executable,
           'CALLS': str(tmp_path / 'calls.jsonl'), 'FAKE_STATE': str(tmp_path / 'state.json'), 'FAKE_LOADED': str(loaded),
           'LML_LAUNCHCTL': str(bin_dir / 'launchctl'), 'LML_SECURITY': str(bin_dir / 'security'),
           'HEREBY_REVIEW_REPO': str(tmp_path / 'no-review'),
           'HEREBY_PROCESSING_SCRIPT': str(tmp_path / 'no-watcher.sh')}

    class Host:
        root = Path(os.environ['LML_ROOT'])
        agents = home / 'Library/LaunchAgents'

        def __init__(self):
            self.home, self.tmp, self.env, self.bin = home, tmp_path, env, bin_dir

        def install(self, *args, code=0, **extra):
            env = {**self.env, **extra}
            if os.environ.get('HEREBY_HELPERS'):
                # install.sh runs `hereby-job install` with $HEREBY_PYTHON. This one hands that to the Blood program.
                python = bin_dir / 'python for install.sh'
                python.write_text(f'#!/bin/sh\ncase $1 in */hereby-job) shift; HEREBY_PYTHON="{env["HEREBY_PYTHON"]}" '
                                  f'exec "{os.environ["HEREBY_HELPERS"]}" job "$@" ;; esac\nexec "{env["HEREBY_PYTHON"]}" "$@"\n')
                python.chmod(0o755)
                env['HEREBY_PYTHON'] = str(python)
            result = subprocess.run(['sh', str(MINI / 'install.sh'), *args], env=env,
                                    capture_output=True, text=True, timeout=120)
            assert result.returncode == code, result.stdout + result.stderr
            return result

        def calls(self, *names, clear=True):
            path = Path(env['CALLS'])
            lines = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
            if clear:
                path.unlink(missing_ok=True)
            return [line for line in lines if not names or line[0] in names]

        def loaded(self):
            return sorted(path.name for path in loaded.iterdir())

        def plists(self):
            return sorted(path.name.removeprefix('sh.hereby.').removesuffix('.plist') for path in self.agents.glob('*.plist'))

        def hermes(self, names=tuple(OLD_HERMES + NOT_HEREBYS), **fields):
            store = home / '.hermes/cron/jobs.json'
            store.parent.mkdir(parents=True, exist_ok=True)
            store.write_text(json.dumps({'jobs': [{'name': name, 'enabled': True, 'state': 'scheduled', 'deliver': 'photon',
                                                   **fields} for name in names]}))

        def hermes_states(self):
            return {job['name']: job['state'] for job in read_json(home / '.hermes/cron/jobs.json')['jobs']}

        def set_up_phone(self):
            cli = tmp_path / 'hereby'
            cli.write_text('#!/bin/sh\nexit 0\n')
            cli.chmod(0o755)
            self.env.update(HEREBY_BIN=str(cli), HEREBY_RELAY_URL='https://relay.example/', FAKE_SIGNED_IN='https://relay.example')

        def set_up_processing(self, output='{"wakeAgent": false}'):
            watcher = Path(env['HEREBY_PROCESSING_SCRIPT'])
            watcher.write_text(f"#!/bin/sh\necho '{output}'\n")
            watcher.chmod(0o755)
    return Host()


def settings(**values):
    path = Path(os.environ['XDG_CONFIG_HOME']) / 'hereby' / 'settings.toml'
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(''.join(f'{key} = {json.dumps(value)}\n' for key, value in values.items()))


# The installer on macOS: one LaunchAgent per job.

def test_install_on_macos_schedules_each_job_with_launchd_and_changes_nothing_when_run_again(host):
    host.set_up_processing()
    settings(calendar_collector='~/collect.py')
    preview = host.install('--dry-run').stdout
    assert 'Would schedule sh.hereby.meeting-bot-tick every 60 seconds' in preview
    assert not (host.home / '.local').exists() and not host.agents.exists() and host.loaded() == []
    host.calls()

    host.install()
    scheduled = ['auto-update', 'health', 'meeting-bot-tick', 'meeting-brief', 'meeting-processing']
    assert host.plists() == scheduled and host.loaded() == [f'sh.hereby.{name}' for name in scheduled]
    every = {}
    for name in scheduled:
        path = host.agents / f'sh.hereby.{name}.plist'
        assert stat.S_IMODE(path.stat().st_mode) == 0o600
        agent = plistlib.loads(path.read_bytes())
        assert agent['Label'] == f'sh.hereby.{name}' and agent['RunAtLoad'] is True and 'KeepAlive' not in agent
        assert agent['AbandonProcessGroup'] is True
        assert agent['ProgramArguments'] == [sys.executable, str(MINI / 'hereby-job'), 'run', name]
        every[name] = agent['StartInterval']
    assert every == {'meeting-bot-tick': 60, 'health': 60, 'auto-update': 300, 'meeting-brief': 300, 'meeting-processing': 3600}
    links = {path.name: os.readlink(path) for path in (host.home / '.local/bin').iterdir()}
    assert links['hereby-job'] == str(MINI / 'hereby-job') and links['live-meeting-receive'] == str(MINI / 'live-meeting-receive')
    assert {path.name for path in (host.home / '.hermes/skills').iterdir()} == {'live-meeting', 'meeting-bot'}
    assert read_json(host.root / 'jobs/install.json')['jobs'] == {name: every[name] for name in every}
    # No Hermes cron job is made, and nothing asks Hermes to schedule anything.
    assert not (host.home / '.hermes/cron').exists() and host.calls('hermes') == []

    before = {path.name: path.read_bytes() for path in host.agents.iterdir()}, (host.root / 'jobs/install.json').read_bytes()
    host.install()
    assert ({path.name: path.read_bytes() for path in host.agents.iterdir()}, (host.root / 'jobs/install.json').read_bytes()) == before
    assert {call[1] for call in host.calls('launchctl')} == {'print'}


def test_the_entries_name_the_python_the_installer_chose_not_the_folder_it_resolves_to(host):
    """Homebrew's python3 reports a versioned folder as its own path, and the next upgrade removes that folder."""
    stable = host.bin / 'python3'
    stable.write_text(f'#!/bin/sh\nexec "{sys.executable}" "$@"\n')
    stable.chmod(0o755)
    host.install(HEREBY_PYTHON=str(stable))
    agent = plistlib.loads((host.agents / 'sh.hereby.health.plist').read_bytes())
    assert agent['ProgramArguments'][0] == str(stable) != sys.executable


def test_an_entry_that_was_stopped_by_hand_is_started_again(host):
    host.install()
    subprocess.run([host.env['LML_LAUNCHCTL'], 'bootout', 'gui/1/sh.hereby.health'], env=host.env, check=True)
    host.calls()
    host.install()
    assert 'sh.hereby.health' in host.loaded()
    assert [call[1] for call in host.calls('launchctl') if call[1] != 'print'] == ['bootstrap']


def test_a_job_whose_entry_changed_is_reloaded(host):
    host.install()
    path = host.agents / 'sh.hereby.health.plist'
    path.write_bytes(plistlib.dumps({**plistlib.loads(path.read_bytes()), 'StartInterval': 5}))
    host.calls()
    host.install()
    assert plistlib.loads(path.read_bytes())['StartInterval'] == 60
    assert [call[1] for call in host.calls('launchctl') if call[1] != 'print'] == ['bootout', 'bootstrap']


def test_the_update_job_does_not_stop_itself_while_it_replaces_its_own_entry(host):
    """auto_update.py re-runs the installer from inside the auto-update job. Booting that job out would kill the
    update mid-install, so its entry is rewritten at once and reloaded only after the run that is installing ends."""
    from test_lock_protocol import wait_for
    host.install()
    path = host.agents / 'sh.hereby.auto-update.plist'
    path.write_bytes(plistlib.dumps({**plistlib.loads(path.read_bytes()), 'StartInterval': 5}))
    # The reload checks whether that run has ended, then sleeps a second. Here each sleep is logged and short.
    (host.bin / 'sleep').write_text('#!/bin/sh\necho \'["sleep"]\' >> "$CALLS"\nexec /bin/sleep 0.05\n')
    (host.bin / 'sleep').chmod(0o755)
    running = subprocess.Popen(['/bin/sleep', '30'])
    host.calls()
    try:
        host.install(HEREBY_JOB='auto-update', HEREBY_JOB_PID=str(running.pid))
        assert plistlib.loads(path.read_bytes())['StartInterval'] == 300
        wait_for(lambda: len(host.calls('sleep', clear=False)) >= 5, 15)
        assert [call[1] for call in host.calls('launchctl', clear=False) if call[1] != 'print'] == []
        assert 'sh.hereby.auto-update' in host.loaded()
    finally:
        running.kill()
        running.wait()
    # The stand-in logs a call before it has carried it out, so wait for the entry to be loaded too.
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline and (len([c for c in host.calls('launchctl', clear=False) if c[1] != 'print']) < 2
                                           or 'sh.hereby.auto-update' not in host.loaded()):
        time.sleep(0.1)
    reloads = [call for call in host.calls('launchctl') if call[1] != 'print']
    assert [call[1] for call in reloads] == ['bootout', 'bootstrap'] and reloads[0][2].endswith('/sh.hereby.auto-update')
    assert 'sh.hereby.auto-update' in host.loaded()


# The installer anywhere else: a marked block in the user's crontab.

def test_install_off_macos_writes_a_marked_block_in_the_crontab_and_keeps_every_other_line(host):
    env = {'HEREBY_SCHEDULER': 'cron', 'LML_CRONTAB': str(host.bin / 'crontab'), 'LML_LAUNCHCTL': ''}
    atomic_write(host.env['FAKE_STATE'], {'crontab': '0 4 * * * /usr/local/bin/backup\n'})
    host.set_up_phone()
    host.install(**env)
    job = f"{sys.executable} {MINI / 'hereby-job'} run"
    assert read_json(host.env['FAKE_STATE'])['crontab'].splitlines() == [
        '0 4 * * * /usr/local/bin/backup',
        '# BEGIN Hereby timed jobs (written by mini/install.sh)',
        f'* * * * * {job} meeting-bot-tick >/dev/null 2>&1',
        f'* * * * * {job} health >/dev/null 2>&1',
        f'*/5 * * * * {job} auto-update >/dev/null 2>&1',
        f'*/5 * * * * {job} phone-sync >/dev/null 2>&1',
        '# END Hereby timed jobs']
    # The answer service needs something to keep it running, which cron is not.
    assert 'Skipped sh.hereby.phone-answer: it needs launchd to keep it running.' in host.install(**env).stdout
    assert host.calls('launchctl') == [] and not host.agents.exists()
    host.calls()
    host.install(**env)
    assert host.calls('crontab') == [['crontab', '-l']]
    # A job that is no longer set up leaves the block.
    host.env.pop('FAKE_SIGNED_IN')
    host.install(**env)
    assert 'phone-sync' not in read_json(host.env['FAKE_STATE'])['crontab']


@pytest.mark.parametrize('end_marker', [True, False])
def test_a_line_inside_the_block_or_below_one_with_no_end_marker_is_kept(host, end_marker):
    env = {'HEREBY_SCHEDULER': 'cron', 'LML_CRONTAB': str(host.bin / 'crontab'), 'LML_LAUNCHCTL': ''}
    atomic_write(host.env['FAKE_STATE'], {'crontab': '0 4 * * * /usr/local/bin/backup\n'})
    host.install(**env)
    first, begin, *jobs, end = read_json(host.env['FAKE_STATE'])['crontab'].splitlines()
    # A block from another checkout, in a folder with a space and with a job that is gone since, is replaced too.
    old = [*(line.replace(str(MINI / 'hereby-job'), "'/old place/mini/hereby-job'") for line in jobs),
           "5 * * * * /usr/bin/python3 '/old place/mini/hereby-job' run gone >/dev/null 2>&1",
           # One that the user changed is Hereby's too: kept, it would run beside the new one.
           jobs[0].replace('>/dev/null', '>>/tmp/job.log').replace('* * * * *', '0 9 * * *')]
    own = ['MAILTO=me@example.com', '30 2 * * * /usr/local/bin/other-backup >/dev/null 2>&1']
    atomic_write(host.env['FAKE_STATE'], {'crontab': '\n'.join([first, begin, *old, *own, *([end] if end_marker else [])]) + '\n'})
    for _ in range(2):
        host.install(**env)
        assert read_json(host.env['FAKE_STATE'])['crontab'].splitlines() == [first, *own, begin, *jobs, end]


@pytest.mark.parametrize('error', [
    'no crontab for user\n',  # vixie-cron and cronie
    'crontab: no crontab for user\n',  # macOS
    "crontab: can't open 'user': No such file or directory\n",  # busybox
])
def test_a_user_with_no_crontab_yet_gets_one(host, error):
    host.install(HEREBY_SCHEDULER='cron', LML_CRONTAB=str(host.bin / 'crontab'), LML_LAUNCHCTL='', FAKE_CRONTAB_ERROR=error)
    assert read_json(host.env['FAKE_STATE'])['crontab'].count('hereby-job run') == len(ALWAYS)


@pytest.mark.parametrize('error,said', [
    ('/var/spool/cron/user: Permission denied\n', '/var/spool/cron/user: Permission denied'),
    ("crontab: can't change directory to '/var/spool/cron/crontabs': No such file or directory\n",
     "crontab: can't change directory to '/var/spool/cron/crontabs': No such file or directory"),
    ("crontab: can't open '/etc/cron.allow': No such file or directory\n", "crontab: can't open '/etc/cron.allow': No such file or directory"),
    ('', 'exit 1'),
])
def test_a_crontab_that_cannot_be_read_stops_the_install_and_is_left_as_it_is(host, error, said):
    atomic_write(host.env['FAKE_STATE'], {'crontab': '0 4 * * * /usr/local/bin/backup\n'})
    host.hermes()
    result = host.install(code=1, HEREBY_SCHEDULER='cron', LML_CRONTAB=str(host.bin / 'crontab'), LML_LAUNCHCTL='',
                          FAKE_CRONTAB_ERROR=error)
    assert result.stderr == said + '\n'
    assert read_json(host.env['FAKE_STATE'])['crontab'] == '0 4 * * * /usr/local/bin/backup\n'
    assert host.calls('crontab', 'hermes') == [['crontab', '-l']]


def test_install_with_no_scheduler_says_so_and_fails(monkeypatch, capsys):
    # In this process, with the lookup replaced: a real crontab or launchctl on the machine running the tests is
    # never reached.
    monkeypatch.setattr(hereby_jobs, 'scheduler', lambda env=None: ('cron', None))
    monkeypatch.setattr('sys.argv', ['hereby-job', 'install'])
    assert hereby_jobs.main() == 1
    assert "Hereby's timed jobs need launchd (macOS) or a crontab command" in capsys.readouterr().err


def test_the_scheduler_is_launchd_on_macos_and_cron_elsewhere(monkeypatch):
    monkeypatch.setattr(hereby_jobs.shutil, 'which', lambda name, path=None: f'/found/{name}')
    monkeypatch.setattr(hereby_jobs.platform, 'system', lambda: 'Darwin')
    assert hereby_jobs.scheduler({}) == ('launchd', '/found/launchctl')
    monkeypatch.setattr(hereby_jobs.platform, 'system', lambda: 'Linux')
    assert hereby_jobs.scheduler({}) == ('cron', '/found/crontab')
    assert hereby_jobs.scheduler({'LML_LAUNCHCTL': '/my/launchctl'}) == ('launchd', '/my/launchctl')
    assert hereby_jobs.scheduler({'HEREBY_SCHEDULER': 'cron', 'LML_CRONTAB': '/my/crontab'}) == ('cron', '/my/crontab')


def test_a_job_asked_to_run_soon_is_kickstarted_only_under_launchd(monkeypatch):
    started = []
    monkeypatch.setattr(hereby_jobs.subprocess, 'Popen', lambda argv, **kwargs: started.append(argv))
    monkeypatch.setenv('LML_LAUNCHCTL', '/my/launchctl')
    hereby_jobs.start_soon('meeting-bot-tick')
    assert started == [['/my/launchctl', 'kickstart', f'gui/{os.getuid()}/sh.hereby.meeting-bot-tick']]
    monkeypatch.setenv('HEREBY_SCHEDULER', 'cron')
    hereby_jobs.start_soon('meeting-bot-tick')
    assert len(started) == 1


# Only the pieces that are set up.

@pytest.mark.parametrize('missing,why', [
    ('HEREBY_BIN', 'the Hereby CLI is not installed'),
    ('HEREBY_RELAY_URL', 'HEREBY_RELAY_URL is not set'),
    ('FAKE_SIGNED_IN', 'this machine is not signed in to Hereby Relay'),
])
def test_the_iphone_jobs_are_not_started_until_the_cli_and_the_sign_in_are_there(host, missing, why):
    host.set_up_phone()
    host.env.pop(missing)
    result = host.install()
    assert f'Skipped sh.hereby.phone-answer: {why}' in result.stdout and f'Skipped sh.hereby.phone-sync: {why}' in result.stdout
    assert host.plists() == ALWAYS and not any('phone' in label for label in host.loaded())


def test_the_iphone_jobs_are_started_once_set_up_and_removed_when_that_goes_away(host):
    host.set_up_phone()
    host.install()
    assert host.plists() == ['auto-update', 'health', 'meeting-bot-tick', 'phone-answer', 'phone-sync']
    answer = plistlib.loads((host.agents / 'sh.hereby.phone-answer.plist').read_bytes())
    assert answer['KeepAlive'] is True and 'StartInterval' not in answer and 'AbandonProcessGroup' not in answer
    assert answer['ProgramArguments'] == [sys.executable, str(MINI / 'hereby-job'), 'run', 'phone-answer']
    assert read_json(host.root / 'jobs/install.json')['env']['HEREBY_RELAY_URL'] == 'https://relay.example/'
    # The sign-in goes away: both entries are stopped and removed, and the rest are left alone.
    host.env.pop('FAKE_SIGNED_IN')
    host.calls()
    result = host.install()
    assert 'Hereby: remove sh.hereby.phone-answer' in result.stdout
    assert host.plists() == ALWAYS and host.loaded() == [f'sh.hereby.{name}' for name in ALWAYS]
    assert sorted(call[2].split('/')[-1] for call in host.calls('launchctl') if call[1] == 'bootout') == [
        'sh.hereby.phone-answer', 'sh.hereby.phone-sync']


def test_a_kept_running_job_is_started_again_when_the_relay_address_changes(host):
    host.set_up_phone()
    host.install()
    host.calls()
    host.install()
    assert [call[1] for call in host.calls('launchctl') if call[1] != 'print'] == []
    host.env.update(HEREBY_RELAY_URL='https://other.example/', FAKE_SIGNED_IN='https://other.example')
    assert 'Hereby: restart sh.hereby.phone-answer' in host.install().stdout
    assert read_json(host.root / 'jobs/install.json')['env']['HEREBY_RELAY_URL'] == 'https://other.example/'
    assert [(call[1], call[-1].split('/')[-1].removesuffix('.plist')) for call in host.calls('launchctl') if call[1] != 'print'] == [
        ('bootout', 'sh.hereby.phone-answer'), ('bootstrap', 'sh.hereby.phone-answer')]
    assert 'sh.hereby.phone-answer' in host.loaded()


def test_a_phone_answer_service_installed_before_it_was_set_up_is_removed(host):
    """What an earlier installer left on a machine with no Hereby CLI: the plist, loaded and crashing every 30 seconds,
    or stopped by hand with the plist still on disk."""
    stale = host.agents / 'sh.hereby.phone-answer.plist'
    stale.parent.mkdir(parents=True)
    stale.write_bytes(plistlib.dumps({'Label': 'sh.hereby.phone-answer', 'KeepAlive': True, 'RunAtLoad': True,
                                      'ProgramArguments': [str(host.home / '.local/bin/live-meeting-phone-answer')]}))
    subprocess.run([host.env['LML_LAUNCHCTL'], 'bootstrap', 'gui/1', str(stale)], env=host.env, check=True)
    host.install()
    assert not stale.exists() and 'sh.hereby.phone-answer' not in host.loaded()
    stale.write_bytes(plistlib.dumps({'Label': 'sh.hereby.phone-answer'}))
    host.install()
    assert not stale.exists()


def test_processing_and_briefs_are_scheduled_only_with_a_watcher_and_a_collector(host):
    result = host.install()
    assert 'Skipped sh.hereby.meeting-processing: no meeting-processing watcher at' in result.stdout
    assert 'Skipped sh.hereby.meeting-brief: calendar_collector is not set in the settings file.' in result.stdout
    assert host.plists() == ALWAYS


# The move off Hermes cron.

def test_install_pauses_the_old_hermes_jobs_only_after_its_own_are_running_and_deletes_none(host):
    host.hermes()
    host.set_up_processing()
    settings(calendar_collector='~/collect.py')
    assert 'Would pause the Hermes cron job live-meeting-nudge' in host.install('--dry-run').stdout
    assert set(host.hermes_states().values()) == {'scheduled'} and host.calls('hermes') == []

    host.install()
    states = host.hermes_states()
    assert {name: states[name] for name in OLD_HERMES} == dict.fromkeys(OLD_HERMES, 'paused')
    assert {name: states[name] for name in NOT_HEREBYS} == dict.fromkeys(NOT_HEREBYS, 'scheduled')
    assert len(states) == len(OLD_HERMES) + len(NOT_HEREBYS)
    calls = host.calls()
    first_pause = next(index for index, call in enumerate(calls) if call[:3] == ['hermes', 'cron', 'pause'])
    assert all(call[0] != 'launchctl' for call in calls[first_pause:])
    assert sorted(call[3] for call in calls if call[0] == 'hermes') == sorted(OLD_HERMES)
    assert len([call for call in calls if call[:2] == ['launchctl', 'bootstrap']]) == 5

    # Again: nothing is paused twice, loaded twice or created in Hermes.
    host.install()
    assert host.calls('hermes') == [] and host.hermes_states() == states


def test_a_failed_install_pauses_nothing_and_takes_its_new_entries_back(host):
    """The updater rolls a failed install back to the commit before it, whose installer knows nothing of these entries
    and would not resume a paused Hermes job. So a failure leaves Hermes running everything and no half-made entry."""
    host.hermes()
    result = host.install(code=1, FAKE_BOOTSTRAP_FAILS='sh.hereby.auto-update')
    assert 'launchctl could not load sh.hereby.auto-update' in result.stderr
    assert set(host.hermes_states().values()) == {'scheduled'} and host.calls('hermes') == []
    assert host.plists() == [] and host.loaded() == []


def test_a_hermes_job_that_will_not_pause_is_said_and_does_not_fail_the_install(host):
    host.hermes()
    result = host.install(FAKE_PAUSE_EXIT='1')
    assert 'Could not pause the Hermes cron job meeting-bot-tick' in result.stderr and 'hermes cron pause meeting-bot-tick' in result.stderr
    assert host.loaded() == [f'sh.hereby.{name}' for name in ALWAYS]


def test_a_host_that_is_not_set_up_for_a_job_still_gets_its_old_hermes_job_paused(host):
    # No Hereby CLI: phone sync was a Hermes job that did nothing every 5 minutes. It is paused, and nothing replaces it.
    host.hermes(['hereby-phone-sync'])
    host.install()
    assert host.hermes_states() == {'hereby-phone-sync': 'paused'} and 'phone-sync' not in host.plists()


def test_the_install_keeps_where_the_old_notetaker_job_delivered(host):
    host.hermes(['meeting-bot-tick'], deliver='local')
    host.install()
    assert read_json(host.root / 'jobs/install.json')['env']['HEREBY_BOT_DELIVER'] == 'local'
    # A later install, run by the updater with none of this in its environment, keeps it.
    host.install()
    assert read_json(host.root / 'jobs/install.json')['env']['HEREBY_BOT_DELIVER'] == 'local'


def test_a_done_command_that_would_start_the_paused_hermes_job_again_is_named(host):
    settings(done_command='hermes cron run listener-meeting-processing')
    assert 'Set done_command = "hereby-job run meeting-processing"' in host.install().stdout


# Running a job, and the one alert when it keeps failing.

@pytest.fixture
def fake_job(monkeypatch, tmp_path):
    """Replaces what the update job does with a result the test chooses, and collects what would be sent to the user."""
    result, sent = {'code': 0, 'out': '', 'err': '', 'delivers': True}, []

    def perform(job, root):
        return subprocess.CompletedProcess([], result['code'], result['out'], result['err'])

    def send(text):
        sent.append(text)
        return result['delivers']
    monkeypatch.setattr(hereby_jobs, 'perform', perform)
    monkeypatch.setenv('HOME', str(tmp_path / 'home'))
    clock = {'now': dt('2026-12-19T09:00:00-06:00')}

    def run(name='auto-update', minutes=5):
        clock['now'] += timedelta(minutes=minutes)
        return hereby_jobs.run(name, send=send, clock_now=lambda: clock['now'])
    return result, sent, run


def test_a_job_that_keeps_failing_alerts_once_and_again_only_after_it_has_worked(fake_job):
    result, sent, run = fake_job
    root = Path(os.environ['LML_ROOT'])
    result.update(code=1, err='fatal: unable to access origin')
    assert [run(), run()] == [1, 1] and sent == []
    assert run() == 1
    assert len(sent) == 1 and sent[0].startswith("Hereby's update check has failed 3 runs in a row (exit 1).")
    assert str(root / 'jobs/auto-update.log') in sent[0]
    for _ in range(20):
        run()
    assert len(sent) == 1
    assert read_json(root / 'jobs/auto-update.json')['failures'] == 23
    assert 'exit 1: fatal: unable to access origin' in (root / 'jobs/auto-update.log').read_text()
    result.update(code=0, err='')
    assert run() == 0 and len(sent) == 1
    assert read_json(root / 'jobs/auto-update.json')['failures'] == 0
    # Failing again the same day says nothing more, however often it works in between.
    for code in (2, 2, 2, 2, 0, 2, 2, 2, 2):
        result['code'] = code
        run()
    assert len(sent) == 1
    # A day later it is a new failure.
    result['code'] = 0
    run(minutes=24 * 60)
    result['code'] = 2
    for _ in range(5):
        run()
    assert len(sent) == 2 and '(exit 2)' in sent[1]


def test_an_alert_that_could_not_be_sent_is_tried_again_and_then_sent_once(fake_job):
    result, sent, run = fake_job
    result.update(code=1, delivers=False)
    for _ in range(4):
        run()
    assert len(sent) == 2
    result['delivers'] = True
    for _ in range(4):
        run()
    assert len(sent) == 3


def test_two_failures_then_a_success_never_alert(fake_job):
    result, sent, run = fake_job
    for code in (1, 1, 0, 1, 1, 0):
        result['code'] = code
        run()
    assert sent == []


def test_what_a_speaking_job_prints_is_sent_to_the_user_and_a_quiet_one_is_only_logged(fake_job):
    result, sent, run = fake_job
    root = Path(os.environ['LML_ROOT'])
    result['out'] = 'Your notetaker joined Budget sync.\n'
    assert run('meeting-bot-tick') == 0 and sent == ['Your notetaker joined Budget sync.']
    assert not (root / 'jobs/meeting-bot-tick.log').exists()
    assert run('auto-update') == 0 and len(sent) == 1
    assert 'Your notetaker joined' in (root / 'jobs/auto-update.log').read_text()
    # A message that cannot be sent counts as a failed run, so three in a row are reported like any other failure.
    result['delivers'] = False
    assert run('meeting-bot-tick') == 1
    assert read_json(root / 'jobs/meeting-bot-tick.json')['failures'] == 1


def test_a_job_that_stops_running_is_reported_once_by_the_jobs_that_still_run(fake_job):
    result, sent, run = fake_job
    root = Path(os.environ['LML_ROOT'])
    start = dt('2026-12-19T09:00:00-06:00')
    atomic_write(root / 'jobs/install.json', {'at': start.isoformat(), 'jobs': {'auto-update': 300, 'meeting-brief': 300,
                                                                               'phone-answer': 0}})
    run('meeting-brief')
    for _ in range(5):
        run('auto-update')
    assert sent == []
    run('auto-update')
    assert len(sent) == 1 and sent[0].startswith("Hereby's meeting brief has not run since Sat 9:05 AM. It should run every 5 minutes.")
    for _ in range(6):
        run('auto-update')
    assert len(sent) == 1
    # It runs again, then stops again the same day: nothing more is said. A day later it is reported again.
    run('meeting-brief', minutes=0)
    for _ in range(8):
        run('auto-update')
    assert len(sent) == 1
    run('meeting-brief', minutes=24 * 60)
    for _ in range(8):
        run('auto-update')
    assert len(sent) == 2


def test_a_host_that_was_asleep_is_not_told_its_jobs_stopped(fake_job):
    result, sent, run = fake_job
    root = Path(os.environ['LML_ROOT'])
    atomic_write(root / 'jobs/install.json', {'at': '2026-12-19T09:00:00-06:00', 'jobs': {'auto-update': 300, 'meeting-brief': 300}})
    run('auto-update')
    run('meeting-brief', minutes=0)
    run('auto-update', minutes=8 * 60)
    run('meeting-brief', minutes=1)
    assert sent == []


def test_a_run_that_overlaps_the_last_one_is_skipped(fake_job, monkeypatch):
    result, sent, run = fake_job
    root = Path(os.environ['LML_ROOT'])
    seen = []
    monkeypatch.setattr(hereby_jobs, 'perform', lambda job, root: seen.append(run()) or subprocess.CompletedProcess([], 0, '', ''))
    assert run() == 0 and seen == [0]
    assert read_json(root / 'jobs/auto-update.json')['failures'] == 0


def test_a_run_gets_what_the_install_was_given(fake_job, monkeypatch):
    result, sent, run = fake_job
    root = Path(os.environ['LML_ROOT'])
    atomic_write(root / 'jobs/install.json', {'at': '2026-12-19T09:00:00-06:00', 'jobs': {}, 'env': {'HEREBY_BOT_DELIVER': 'local'}})
    monkeypatch.delenv('HEREBY_BOT_DELIVER', raising=False)
    seen = {}
    monkeypatch.setattr(hereby_jobs, 'perform', lambda job, root: seen.update(os.environ) or subprocess.CompletedProcess([], 0, '', ''))
    run()
    assert seen['HEREBY_BOT_DELIVER'] == 'local' and seen['HEREBY_JOB'] == 'auto-update'
    assert seen['PATH'].startswith('/opt/homebrew/bin:') and f"{Path.home() / '.local/bin'}" in seen['PATH']


def test_the_failure_alert_goes_out_the_way_health_alerts_do(host, monkeypatch):
    """One channel: the job's alert and the health check's alert are both `hermes send` to the same place."""
    for key, value in host.env.items():
        monkeypatch.setenv(key, value)
    monkeypatch.delenv('HEREBY_BOT_DELIVER', raising=False)
    job, now = JOBS['auto-update'], dt('2026-12-19T09:00:00-06:00')
    for _ in range(4):
        record(host.root, job, 1, 'exit 1', now, now)
    assert live_meeting_health.deliver('Hereby problem before Budget sync at 10:20 AM.') is True
    sends = host.calls('hermes')
    assert [call[:-1] for call in sends] == [['hermes', 'send', '--to', 'photon', '--quiet', '--file', '-']] * 2
    assert sends[0][-1].startswith("Hereby's update check has failed 3 runs in a row") and sends[1][-1].startswith('Hereby problem before')
    monkeypatch.setenv('FAKE_HERMES_EXIT', '1')
    assert live_meeting_health.deliver('x') is False
    # `local` sends nothing and keeps the line.
    monkeypatch.setenv('HEREBY_BOT_DELIVER', 'local')
    host.calls()
    assert live_meeting_health.deliver('Kept\nhere.') is True and host.calls('hermes') == []
    assert (host.root / 'jobs/messages.log').read_text().endswith(' Kept here.\n')


# The jobs themselves.

def run_job(host, name, **extra):
    command = argv('hereby-job') if os.environ.get('HEREBY_HELPERS') else [sys.executable, str(MINI / 'hereby-job')]
    return subprocess.run([*command, 'run', name], env={**host.env, **extra},
                          capture_output=True, text=True, timeout=60)


def test_the_health_job_sends_its_alert_through_hermes_once(host):
    from test_health import call, schedule
    now = hereby_jobs.now_local()
    schedule(host.root, now, call(now))
    assert run_job(host, 'health').returncode == 0
    sends = host.calls('hermes')
    assert len(sends) == 1 and sends[0][1:4] == ['send', '--to', 'photon']
    assert sends[0][-1].startswith('Hereby problem before Budget sync at ')
    assert run_job(host, 'health').returncode == 0 and host.calls('hermes') == []


def test_a_notetaker_message_that_hermes_could_not_send_is_sent_by_the_next_run_once(host):
    bots = Path(os.environ['MEETING_BOT_ROOT'])
    line = {'at': '2026-12-19T09:00:00-06:00', 'text': 'The notetaker is waiting to be admitted to Budget review.'}
    atomic_write(bots / 'outbox.jsonl', json.dumps(line) + '\n')
    texts = []
    for exit_code in ('1', '0', '0'):
        run_job(host, 'meeting-bot-tick', FAKE_HERMES_EXIT=exit_code)
        texts.append([call[-1] for call in host.calls('hermes') if call[1] == 'send'])
    assert texts == [[line['text']], [line['text']], []]
    assert read_json(host.root / 'jobs/meeting-bot-tick.json')['failures'] == 0


def test_hourly_processing_asks_hermes_only_when_the_watcher_lists_a_meeting(host):
    host.set_up_processing()
    assert run_job(host, 'meeting-processing').returncode == 0 and host.calls('hermes') == []
    host.set_up_processing('{"listener": [{"note_id": "lm-1"}]}')
    seen = host.tmp / 'query.txt'
    hermes = host.bin / 'hermes'
    hermes.write_text(f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{host.tmp}/chat.log"\n'
                      f'for last; do :; done\ncat "$last" > "{seen}"\necho "PRIVATE MEETING TEXT"\n')
    assert run_job(host, 'meeting-processing').returncode == 0
    chat = (host.tmp / 'chat.log').read_text()
    assert chat.startswith('chat -Q --oneshot -s meeting-processing -t terminal,file,skills --source tool --query-file ')
    query = seen.read_text()
    assert query.startswith('The hourly check found a meeting waiting.') and query.endswith('## Script Output\n{"listener": [{"note_id": "lm-1"}]}\n')
    assert list((host.root / 'queries').iterdir()) == []
    assert not (host.root / 'jobs/meeting-processing.log').exists()
    # A watcher that fails is a failed run, and Hermes is not asked.
    Path(host.env['HEREBY_PROCESSING_SCRIPT']).write_text('#!/bin/sh\necho broken >&2\nexit 3\n')
    (host.tmp / 'chat.log').unlink()
    assert run_job(host, 'meeting-processing').returncode == 3 and not (host.tmp / 'chat.log').exists()


@pytest.mark.parametrize('text,named', [
    ('storage_root = "{root}"\nretention_dayz = 14\n', True),
    ('retention_days = = 14\n', False),
])
def test_a_mistake_in_the_settings_file_is_a_failed_run_and_reported_like_any_other(host, text, named):
    root = host.tmp / 'kept' if named else host.home / '.local/state/live-meeting'
    host.env.pop('LML_ROOT')
    settings()
    file = Path(os.environ['XDG_CONFIG_HOME']) / 'hereby/settings.toml'
    file.write_text(text.format(root=root))
    # With nothing installed under that root, nothing says where a message goes: none is sent and no folder is made.
    result = run_job(host, 'health')
    assert result.returncode == 1 and str(file) in result.stderr
    assert not root.exists() and host.calls('hermes') == []

    atomic_write(root / 'jobs/install.json', {'at': '2026-12-19T09:00:00-06:00', 'jobs': {}, 'env': {'HEREBY_BOT_DELIVER': 'sms'}})
    for failures in (1, 2, 3, 4):
        result = run_job(host, 'health')
        assert result.returncode == 1 and str(file) in result.stderr
        assert read_json(root / 'jobs/health.json', {}).get('failures') == failures
    sends = host.calls('hermes')
    assert len(sends) == 1 and sends[0][1:4] == ['send', '--to', 'sms']
    assert sends[0][-1].startswith("Hereby's recording health check has failed 3 runs in a row (exit 1).")
    assert f'exit 1: {result.stderr.strip()}' in (root / 'jobs/health.log').read_text()
    # An install that keeps its messages here still does.
    atomic_write(root / 'jobs/nudge.json', {'failures': 2})
    assert run_job(host, 'nudge', HEREBY_BOT_DELIVER='local').returncode == 1 and host.calls('hermes') == []
    assert "Hereby's live nudge check has failed 3 runs in a row" in (root / 'jobs/messages.log').read_text()
    file.unlink()
    assert run_job(host, 'health', LML_ROOT=str(root)).returncode == 0
    assert read_json(root / 'jobs/health.json')['failures'] == 0


def test_new_transcript_lines_start_the_nudge_check_without_holding_up_receive(host):
    """The nudge check runs when lines arrive, not on a timer. It is started detached, so a check that takes a long
    time (a model call) never keeps the Mac's ssh call open; with no schedule there is nothing to check and none is
    started."""
    sid, line = '20261219-090000-abcd', b'{"seq": 1, "text": "hello"}\n'
    slow = host.tmp / 'slow checkout/mini'
    slow.mkdir(parents=True)
    for path in MINI.iterdir():
        if path.is_file():
            (slow / path.name).symlink_to(path)
    (slow / 'hereby-job').unlink()
    (slow / 'hereby-job').write_text(f'#!{sys.executable}\nimport sys, time\n'
                                     f'open({str(host.tmp / "started.log")!r}, "a").write(" ".join(sys.argv[1:]) + "\\n")\n'
                                     'time.sleep(20)\n')
    (slow / 'hereby-job').chmod(0o755)
    (slow / 'live-meeting-receive').unlink()
    (slow / 'live-meeting-receive').write_bytes((MINI / 'live-meeting-receive').read_bytes())
    command = [sys.executable, str(slow / 'live-meeting-receive')]
    # HEREBY_HELPERS names the Blood program, which finds the job from its own place in the checkout.
    if os.environ.get('HEREBY_HELPERS'):
        built = slow.parent / 'blood/build/hereby-helpers'
        built.parent.mkdir(parents=True)
        shutil.copy(os.environ['HEREBY_HELPERS'], built)
        command = [str(built), 'receive']

    def receive(name, offset, data):
        began = time.monotonic()
        result = subprocess.run([*command, sid, name, str(offset)], input=data,
                                env=host.env, capture_output=True, timeout=10)
        assert result.returncode == 0, result.stderr
        return time.monotonic() - began
    receive('transcript.jsonl', 0, line)
    assert not (host.tmp / 'started.log').exists()
    atomic_write(host.root / 'schedule.json', {'events': []})
    receive('meta.json', 0, b'{}')
    assert not (host.tmp / 'started.log').exists()
    assert receive('transcript.jsonl', len(line), line) < 5
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline and not (host.tmp / 'started.log').exists():
        time.sleep(0.05)
    assert (host.tmp / 'started.log').read_text() == 'run nudge\n'


def test_the_nudge_job_checks_the_live_call_and_prints_and_sends_nothing(host):
    now = hereby_jobs.now_local()
    start = now - timedelta(minutes=10)
    make_session(host.root, now, sid='20261219-090000-abcd', started_at=start.isoformat(), rows=[row(seq=1, text='Hello there')])
    atomic_write(host.root / 'schedule.json', {'events': [event(start=start.isoformat(), end=(now + timedelta(minutes=30)).isoformat())]})
    atomic_write(host.root / 'briefs/event.md', '# Brief\n')
    result = run_job(host, 'nudge')
    assert (result.returncode, result.stdout) == (0, '')
    assert read_json(host.root / 'jobs/nudge.json')['failures'] == 0
    assert host.calls('hermes') == []


def test_a_health_alert_that_could_not_be_sent_is_sent_by_the_next_run_if_it_is_still_true(host):
    from test_health import call, heartbeat, schedule
    now, health = hereby_jobs.now_local(), host.root / 'jobs/health.json'
    under_way = call(now, minutes=-4)
    schedule(host.root, now, under_way)
    heartbeat(host.root, now)
    for failures in (1, 2):
        assert run_job(host, 'health', FAKE_HERMES_EXIT='1').returncode == 1
        assert read_json(health)['failures'] == failures and len(host.calls('hermes')) == 1
    assert 'exit 1: a message for you could not be sent' in (host.root / 'jobs/health.log').read_text()
    assert run_job(host, 'health').returncode == 0 and read_json(health)['failures'] == 0
    sends = host.calls('hermes')
    assert len(sends) == 1 and sends[0][-1].startswith('Hereby is not recording Budget sync ')
    assert run_job(host, 'health').returncode == 0 and host.calls('hermes') == []
    # The next call: its alert fails too, and by the next run that call is being recorded.
    schedule(host.root, now, {**under_way, 'key': 'next'})
    assert run_job(host, 'health', FAKE_HERMES_EXIT='1').returncode == 1 and len(host.calls('hermes')) == 1
    make_session(host.root, now)
    assert run_job(host, 'health').returncode == 0 and host.calls('hermes') == []


def test_every_scheduled_job_names_the_hermes_job_it_replaced_and_none_is_left_out():
    replaced = sorted(name for job in JOBS.values() for name in job.hermes)
    assert replaced == sorted(OLD_HERMES)
    assert all(job.cron and job.hermes for job in JOBS.values() if job.every)
    assert JOBS['nudge'].every is None and not JOBS['nudge'].speaks and not JOBS['phone-answer'].speaks


def test_hereby_cli_ready_reads_the_relay_address_from_the_phone_env_file(host):
    host.set_up_phone()
    phone_env = host.tmp / 'phone.env'
    phone_env.write_text('HEREBY_RELAY_URL=https://relay.example\n')
    env = {key: value for key, value in host.env.items() if key != 'HEREBY_RELAY_URL'}
    ready = subprocess.run(argv('hereby-cli', '--ready'), env={**env, 'HEREBY_PHONE_ENV': str(phone_env)},
                           capture_output=True, text=True)
    assert (ready.returncode, ready.stdout, ready.stderr) == (0, '', '')
    asked = host.calls('security')
    # Only whether the sign-in is there is asked: never -w, which would print the secret.
    assert asked == [['security', 'find-generic-password', '-s', 'hereby-relay', '-a', 'https://relay.example']]


def test_a_job_that_runs_over_is_stopped_with_everything_it_started(tmp_path):
    from test_lock_protocol import process_gone, wait_for
    grandchild = tmp_path / 'grandchild.pid'
    began = time.monotonic()
    result = hereby_jobs.child(['sh', '-c', f'sleep 30 & echo $! > "{grandchild}"; sleep 30'], 1)
    assert result.returncode == 124 and 'timed out after 1 seconds' in result.stderr and time.monotonic() - began < 10
    pid = int(grandchild.read_text())
    wait_for(lambda: process_gone(pid))
    assert hereby_jobs.child([tmp_path / 'missing'], 1).returncode == 127
