"""mac/scripts/migrate-names.sh on its own, as install.sh and import/scripts/install.sh run it: the refusals, a machine
with only the importer (the mini), and the folders it must not merge."""
import os
import plistlib
import subprocess
import sys
from pathlib import Path

import pytest

from test_build_app import LAUNCHCTL, LABEL

REPO = Path(__file__).resolve().parents[2]
pytestmark = pytest.mark.skipif(sys.platform != 'darwin', reason='needs macOS plutil')
SCRIPT = REPO / 'mac' / 'scripts' / 'migrate-names.sh'


@pytest.fixture
def home(tmp_path):
    (tmp_path / 'bin').mkdir()
    (tmp_path / 'bin' / 'launchctl').write_text(LAUNCHCTL)
    (tmp_path / 'bin' / 'launchctl').chmod(0o755)
    (tmp_path / 'state').mkdir()
    home = tmp_path / 'home'
    (home / 'Library' / 'LaunchAgents').mkdir(parents=True)
    return home


def run(home, *arguments):
    environment = {**os.environ, 'HOME': str(home), 'LML_LAUNCHCTL': str(home.parent / 'bin' / 'launchctl'),
                   'STUB_STATE': str(home.parent / 'state')}
    environment.pop('LML_APP_DESTINATION', None)
    return subprocess.run(['bash', str(SCRIPT), *arguments], capture_output=True, text=True, env=environment)


def calls(home):
    path = home.parent / 'state' / 'calls'
    return [line for line in path.read_text().splitlines() if not line.startswith('print')] if path.exists() else []


def importer_only(home, loaded=True):
    """The mini: no app, the importer's binary and agent under the old names."""
    data = home / 'Library' / 'Application Support' / 'LiveMeetingListener'
    (data / 'bin').mkdir(parents=True)
    (data / 'imports').mkdir()
    (data / 'imports' / 'ledger.json').write_text('{}\n')
    (data / 'bin' / 'lml-import').write_text('#!/bin/sh\n')
    (data / 'bin' / 'lml-import').chmod(0o700)
    logs = home / 'Library' / 'Logs' / 'LiveMeetingListener'
    logs.mkdir(parents=True)
    label = f'{LABEL}.import.phone'
    (home / 'Library' / 'LaunchAgents' / f'{label}.plist').write_bytes(plistlib.dumps({
        'Label': label, 'ProgramArguments': [f'{data}/bin/lml-import', 'phone'],
        'StandardOutPath': f'{logs}/import-phone.log', 'StandardErrorPath': f'{logs}/import-phone.err'}))
    if loaded:
        (home.parent / 'state' / label).write_text(f'program = {data}/bin/lml-import\n')
    return label


def test_a_machine_with_nothing_from_before_the_rename_is_left_alone(home):
    result = run(home)
    assert result.returncode == 0 and 'nothing to move' in result.stdout
    assert calls(home) == [] and not (home / 'Library' / 'Application Support').exists()


def test_the_importer_alone_moves_and_its_loaded_agent_comes_back(home):
    label = importer_only(home)
    result = run(home)
    assert result.returncode == 0, result.stderr
    support = home / 'Library' / 'Application Support'
    assert (support / 'Hereby' / 'imports' / 'ledger.json').read_text() == '{}\n'
    assert sorted(path.name for path in (support / 'Hereby' / 'bin').iterdir()) == ['hereby-import']
    value = plistlib.loads((home / 'Library' / 'LaunchAgents' / f'{label}.plist').read_bytes())
    assert value['ProgramArguments'] == [f'{support}/Hereby/bin/hereby-import', 'phone']
    assert value['StandardOutPath'] == f'{home}/Library/Logs/Hereby/import-phone.log'
    assert value['AssociatedBundleIdentifiers'] == [LABEL]
    assert calls(home) == [f'bootout gui/{os.getuid()}/{label}', f'bootstrap gui/{os.getuid()} {home}/Library/LaunchAgents/{label}.plist']
    assert run(home).stdout.strip().endswith('nothing to move.')


def test_an_agent_that_was_not_loaded_is_rewritten_but_not_started(home):
    label = importer_only(home, loaded=False)
    assert run(home).returncode == 0
    assert calls(home) == [] and b'hereby-import' in (home / 'Library' / 'LaunchAgents' / f'{label}.plist').read_bytes()


def test_it_refuses_while_hereby_runs_and_changes_nothing(home):
    importer_only(home)
    (home.parent / 'state' / LABEL).write_text('program = /Apps/Hereby.app/Contents/MacOS/hereby\n\tpid = 4242\n')
    result = run(home)
    assert result.returncode == 3 and 'while it runs' in result.stderr
    assert (home / 'Library' / 'Application Support' / 'LiveMeetingListener' / 'bin' / 'lml-import').exists()
    assert calls(home) == []


def test_it_refuses_while_the_old_app_is_still_installed(home):
    importer_only(home)
    (home / 'Applications' / 'LiveMeetingListener.app' / 'Contents').mkdir(parents=True)
    result = run(home)
    assert result.returncode == 1 and 'LiveMeetingListener.app is still installed' in result.stderr
    assert (home / 'Library' / 'Application Support' / 'LiveMeetingListener').is_dir() and calls(home) == []


def test_two_data_folders_are_never_merged(home):
    importer_only(home)
    (home / 'Library' / 'Application Support' / 'Hereby' / 'sessions').mkdir(parents=True)
    for arguments in ((), ('--check',)):
        result = run(home, *arguments)
        assert result.returncode == 1 and 'never merged' in result.stderr
    assert (home / 'Library' / 'Application Support' / 'LiveMeetingListener' / 'bin' / 'lml-import').exists()
    assert calls(home) == []


def test_old_logs_beside_new_ones_stay_and_the_agents_log_to_the_new_folder(home):
    label = importer_only(home)
    (home / 'Library' / 'Logs' / 'Hereby').mkdir()
    result = run(home)
    assert result.returncode == 0 and 'Leaving' in result.stderr
    assert (home / 'Library' / 'Logs' / 'LiveMeetingListener').is_dir()
    value = plistlib.loads((home / 'Library' / 'LaunchAgents' / f'{label}.plist').read_bytes())
    assert value['StandardErrorPath'] == f'{home}/Library/Logs/Hereby/import-phone.err'


def test_install_sh_moves_an_old_install_before_it_writes_the_agents(home):
    importer_only(home)
    app = home / 'Applications' / 'Hereby.app' / 'Contents'
    (app / 'Resources' / 'scripts').mkdir(parents=True)
    for script in ('install.sh', 'migrate-names.sh'):
        (app / 'Resources' / 'scripts' / script).write_bytes((REPO / 'mac' / 'scripts' / script).read_bytes())
    (app / 'Resources' / 'LaunchAgent').mkdir()
    for plist in (REPO / 'mac' / 'LaunchAgent').iterdir():
        (app / 'Resources' / 'LaunchAgent' / plist.name).write_bytes(plist.read_bytes())
    for path in (app / 'MacOS' / 'hereby', app / 'Helpers' / 'hereby-mic'):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text('#!/bin/sh\n')
        path.chmod(0o755)
    stubs = home.parent / 'stubs'
    stubs.mkdir()
    (stubs / 'tmutil').write_text('#!/bin/sh\n')
    (stubs / 'tmutil').chmod(0o755)
    (stubs / 'launchctl').symlink_to(home.parent / 'bin' / 'launchctl')
    environment = {**os.environ, 'HOME': str(home), 'PATH': f'{stubs}:/usr/bin:/bin:/usr/sbin:/sbin', 'STUB_STATE': str(home.parent / 'state')}
    result = subprocess.run(['bash', str(app / 'Resources' / 'scripts' / 'install.sh')], capture_output=True, text=True, env=environment)
    assert result.returncode == 0, result.stderr
    support = home / 'Library' / 'Application Support'
    assert os.readlink(support / 'LiveMeetingListener') == 'Hereby'
    assert (support / 'Hereby' / 'imports' / 'ledger.json').exists() and (support / 'Hereby' / 'bin' / 'hereby-mic').exists()
