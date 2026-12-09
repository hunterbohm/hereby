import json
import os
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
# build-app.sh reads and writes the app's Info.plist with plutil, which only macOS has.
pytestmark = pytest.mark.skipif(sys.platform != 'darwin', reason='needs macOS plutil')
LABEL = 'sh.hereby.recorder'

LAUNCHCTL = f'''#!{sys.executable}
import os, plistlib, sys
from pathlib import Path
state = Path(os.environ['STUB_STATE'])
with open(state / 'calls', 'a') as log:
    log.write(' '.join(sys.argv[1:]) + '\\n')
verb = sys.argv[1]
if verb == 'print':
    path = state / sys.argv[2].split('/')[-1]
    if not path.exists():
        sys.exit(113)
    print(path.read_text())
elif verb == 'bootout':
    (state / sys.argv[2].split('/')[-1]).unlink()
elif verb == 'bootstrap':
    value = plistlib.loads(Path(sys.argv[3]).read_bytes())
    program = value['ProgramArguments'][0]
    # Like launchd, a job whose program is missing loads but never gets a process.
    pid = '\\tpid = 999998\\n' if os.access(program, os.X_OK) else ''
    (state / value['Label']).write_text('program = ' + program + '\\n' + pid)
'''

SWIFT = '''#!/bin/sh
echo "swift $*" >> "$STUB_STATE/calls"
case "$*" in
    *--show-bin-path*) echo "$STUB_BIN" ;;
    *) mkdir -p "$STUB_BIN"
       printf '#!/bin/sh\\necho new build\\n' > "$STUB_BIN/hereby"; printf '#!/bin/sh\\necho new mic\\n' > "$STUB_BIN/hereby-mic"
       chmod +x "$STUB_BIN/hereby" "$STUB_BIN/hereby-mic" ;;
esac
'''


@pytest.fixture
def box(tmp_path):
    package = tmp_path / 'pkg'
    (package / 'mac' / 'scripts').mkdir(parents=True)
    (package / 'handoff').mkdir()
    (package / 'mini').mkdir()
    for script in ('build-app.sh', 'assemble-app.sh', 'install-app.sh', 'install.sh', 'migrate-names.sh'):
        shutil.copy(REPO / 'mac' / 'scripts' / script, package / 'mac' / 'scripts' / script)
    shutil.copytree(REPO / 'mac' / 'LaunchAgent', package / 'mac' / 'LaunchAgent')
    shutil.copy(REPO / 'mac' / 'Info.plist', package / 'mac' / 'Info.plist')
    shutil.copy(REPO / 'mac' / 'AppIcon.icns', package / 'mac' / 'AppIcon.icns')
    shutil.copytree(REPO / 'mac' / 'en.lproj', package / 'mac' / 'en.lproj')
    (package / 'mac' / 'scripts' / 'sign.sh').write_text('#!/bin/sh\nexit 0\n')
    (package / 'handoff' / 'hereby-handoff.sh').write_text('#!/bin/sh\nexit 0\n')
    for name in ('live-meeting-ask', 'live-meeting-quick', 'live_quick.py'):
        (package / 'mini' / name).write_text('#!/bin/sh\nexit 0\n')
        (package / 'mini' / name).chmod(0o755)
    for script in (package / 'mac' / 'scripts').iterdir():
        script.chmod(0o755)
    git = ['git', '-c', 'user.name=t', '-c', 'user.email=t@example.test']
    subprocess.run(['git', 'init', '-q'], cwd=package, check=True)
    subprocess.run(['git', 'add', '-A'], cwd=package, check=True)
    subprocess.run([*git, 'commit', '-q', '-m', 'x'], cwd=package, check=True)
    subprocess.run([*git, 'tag', 'v0.0.1'], cwd=package, check=True)
    (tmp_path / 'bin').mkdir()
    for name, text in (('swift', SWIFT), ('launchctl', LAUNCHCTL)):
        (tmp_path / 'bin' / name).write_text(text)
        (tmp_path / 'bin' / name).chmod(0o755)
    (tmp_path / 'state').mkdir()
    (tmp_path / 'home' / 'Library' / 'LaunchAgents').mkdir(parents=True)
    return tmp_path


APP = 'Hereby.app'
OLD_APP = 'LiveMeetingListener.app'


def installed_app(box, status='sid idle', app=APP, executable='hereby'):
    """The app already installed: Hereby.app, or LiveMeetingListener.app (executable lml) from before the rename."""
    path = box / 'Apps' / app / 'Contents' / 'MacOS' / executable
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f'#!/bin/sh\n[ "$1" = status ] && echo "{status}" && exit 0\necho old build\n')
    path.chmod(0o755)
    return path


def load(box, label=LABEL, program=None):
    program = program or box / 'Apps' / APP / 'Contents' / 'MacOS' / 'hereby'
    (box / 'home' / 'Library' / 'LaunchAgents' / f'{label}.plist').write_bytes(
        plistlib.dumps({'Label': label, 'ProgramArguments': [str(program), 'run'], 'AssociatedBundleIdentifiers': [LABEL]}))
    (box / 'state' / label).write_text(f'program = {program}\n\tpid = 999999\n')


def build(box, *flags, destination=APP):
    environment = {**os.environ, 'HOME': str(box / 'home'), 'PATH': f"{box / 'bin'}:{os.environ['PATH']}",
                   'LML_LAUNCHCTL': str(box / 'bin' / 'launchctl'), 'LML_APP_DESTINATION': str(box / 'Apps' / destination),
                   'STUB_STATE': str(box / 'state'), 'STUB_BIN': str(box / 'swiftbin')}
    return subprocess.run(['bash', str(box / 'pkg' / 'mac' / 'scripts' / 'build-app.sh'), *flags], capture_output=True, text=True, env=environment)


def calls(box):
    path = box / 'state' / 'calls'
    return path.read_text().splitlines() if path.exists() else []


def verbs(box, verb):
    return [line for line in calls(box) if line.startswith(verb)]


def installed(box):
    return (box / 'Apps' / APP / 'Contents' / 'MacOS' / 'hereby').read_text()


def test_the_build_stops_swaps_and_restarts_hereby(box):
    installed_app(box)
    load(box)
    result = build(box)
    assert result.returncode == 0, result.stderr
    assert 'new build' in installed(box)
    assert [line.endswith(LABEL) for line in verbs(box, 'bootout')] == [True]
    assert any(LABEL + '.plist' in line for line in verbs(box, 'bootstrap'))
    assert calls(box).index(verbs(box, 'bootout')[0]) < calls(box).index(verbs(box, 'bootstrap')[0])


def test_the_app_carries_the_helpers_ask_runs_without_a_mini(box):
    result = build(box)
    assert result.returncode == 0, result.stderr
    helpers = box / 'Apps' / APP / 'Contents' / 'Resources' / 'mini'
    assert sorted(path.name for path in helpers.iterdir()) == ['live-meeting-ask', 'live-meeting-quick', 'live_quick.py']
    assert os.access(helpers / 'live-meeting-ask', os.X_OK)


def test_the_build_refuses_while_a_session_is_active(box):
    installed_app(box, status='sid active 00:01:00')
    load(box)
    assert build(box).returncode == 3
    assert 'old build' in installed(box) and not verbs(box, 'bootout')


def test_with_hereby_not_loaded_the_build_installs_and_starts_nothing(box):
    installed_app(box)
    result = build(box)
    assert result.returncode == 0, result.stderr
    assert 'new build' in installed(box)
    assert not verbs(box, 'bootout') and not verbs(box, 'bootstrap') and not verbs(box, 'kickstart')


def installed_id(box, identifier, app=APP):
    path = box / 'Apps' / app / 'Contents' / 'Info.plist'
    path.write_bytes(plistlib.dumps({'CFBundleIdentifier': identifier}))


def test_a_build_that_changes_the_bundle_id_refuses_without_the_flag_and_stops_nothing(box):
    installed_app(box)
    load(box)
    installed_id(box, 'com.example.other')
    result = build(box)
    assert result.returncode == 1 and '--new-bundle-id' in result.stderr
    assert 'microphone and system audio' in result.stderr and 'Nothing was stopped or changed' in result.stderr
    assert 'old build' in installed(box) and not verbs(box, 'bootout') and not verbs(box, 'bootstrap')
    assert not any(line.startswith('swift') for line in calls(box))


def test_the_flag_lets_a_changed_bundle_id_through(box):
    installed_app(box)
    load(box)
    installed_id(box, 'com.example.other')
    result = build(box, '--new-bundle-id')
    assert result.returncode == 0, result.stderr
    assert 'new build' in installed(box) and len(verbs(box, 'bootout')) == 1


def test_the_same_bundle_id_needs_no_flag(box):
    installed_app(box)
    load(box)
    installed_id(box, LABEL)
    result = build(box)
    assert result.returncode == 0, result.stderr
    assert 'new build' in installed(box)


def test_with_no_installed_app_the_build_needs_no_flag(box):
    result = build(box)
    assert result.returncode == 0, result.stderr
    assert (box / 'Apps' / APP / 'Contents' / 'MacOS' / 'hereby').exists()
    assert not verbs(box, 'bootout') and not verbs(box, 'bootstrap')


def test_an_unknown_flag_is_a_usage_error(box):
    assert build(box, '--nope').returncode == 2


def test_the_app_records_the_clone_it_was_built_from(box):
    result = build(box)
    assert result.returncode == 0, result.stderr
    info = plistlib.loads((box / 'Apps' / APP / 'Contents' / 'Info.plist').read_bytes())
    assert os.path.realpath(info['HerebyCheckout']) == os.path.realpath(box / 'pkg')
    assert info['CFBundleShortVersionString'] == 'v0.0.1'


def test_the_app_is_named_hereby_everywhere_macos_shows_it(box):
    result = build(box)
    assert result.returncode == 0, result.stderr
    app = box / 'Apps' / APP
    info = plistlib.loads((app / 'Contents' / 'Info.plist').read_bytes())
    # macOS shows the localized name only while the plain display name matches the file name; otherwise the file name.
    assert info['CFBundleDisplayName'] == app.stem == 'Hereby' and info['LSHasLocalizedDisplayName'] is True
    assert info['CFBundleName'] == 'Hereby' and info['CFBundleExecutable'] == 'hereby'
    assert info['CFBundleIdentifier'] == LABEL
    assert os.access(app / 'Contents' / 'MacOS' / 'hereby', os.X_OK)
    strings = subprocess.run(['plutil', '-convert', 'json', '-o', '-', app / 'Contents' / 'Resources' / 'en.lproj' / 'InfoPlist.strings'],
                             capture_output=True, text=True, check=True)
    assert json.loads(strings.stdout) == {'CFBundleDisplayName': 'Hereby', 'CFBundleName': 'Hereby'}


def downloaded(box, identifier=LABEL, mic=False, starts=True):
    """A checked release the updater unpacked, as the install job hands it to install-app.sh: it carries the migration,
    and with mic, the mic helper. An app that does not start has no executable program, which the launchctl stub, like
    launchd, loads without a process."""
    app = box / 'download' / APP
    (app / 'Contents' / 'MacOS').mkdir(parents=True)
    (app / 'Contents' / 'MacOS' / 'hereby').write_text('#!/bin/sh\necho signed build\n')
    (app / 'Contents' / 'MacOS' / 'hereby').chmod(0o755 if starts else 0o644)
    if mic:
        (app / 'Contents' / 'Helpers').mkdir()
        (app / 'Contents' / 'Helpers' / 'hereby-mic').write_text('#!/bin/sh\necho signed mic\n')
        (app / 'Contents' / 'Helpers' / 'hereby-mic').chmod(0o755)
    (app / 'Contents' / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': identifier, 'CFBundleExecutable': 'hereby'}))
    (app / 'Contents' / 'Resources' / 'scripts').mkdir(parents=True)
    shutil.copy(REPO / 'mac' / 'scripts' / 'migrate-names.sh', app / 'Contents' / 'Resources' / 'scripts' / 'migrate-names.sh')
    return app


def install(box, new_app, *flags, destination=APP, plutil=None):
    """Runs install-app.sh the way the updater's job does: a copy of the script alone in the update folder, with the
    installed app's path in LML_APP_DESTINATION, then the job's status written to the update folder by its old path."""
    update = box / 'home' / 'Library' / 'Application Support' / ('LiveMeetingListener' if destination == OLD_APP else 'Hereby') / 'update'
    update.mkdir(parents=True, exist_ok=True)
    shutil.copy(REPO / 'mac' / 'scripts' / 'install-app.sh', update / 'install-app.sh')
    path = f"{plutil}:{os.environ['PATH']}" if plutil else os.environ['PATH']
    environment = {**os.environ, 'HOME': str(box / 'home'), 'LML_LAUNCHCTL': str(box / 'bin' / 'launchctl'), 'PATH': path,
                   'STUB_STATE': str(box / 'state')}
    job = ('installer="$1" app="$2" destination="$3" status_file="$4"; shift 4\n'
           'LML_APP_DESTINATION="$destination" /bin/bash "$installer" "$@" "$app"; code=$?\n'
           'printf "%s\\n" "$code" > "$status_file"; exit $code\n')
    return subprocess.run(['/bin/bash', '-c', job, 'hereby-update', str(update / 'install-app.sh'), str(new_app),
                           str(box / 'Apps' / destination), str(update / 'status'), *flags], capture_output=True, text=True, env=environment)


def test_a_downloaded_release_is_swapped_in_and_hereby_restarted(box):
    installed_app(box)
    load(box)
    installed_id(box, LABEL)
    result = install(box, downloaded(box))
    assert result.returncode == 0, result.stderr
    assert 'signed build' in installed(box)
    assert not (box / 'download' / APP).exists()
    assert [line.endswith(LABEL) for line in verbs(box, 'bootout')] == [True]
    assert calls(box).index(verbs(box, 'bootout')[0]) < calls(box).index(verbs(box, 'bootstrap')[0])
    assert not list((box / 'Apps').glob('.hereby-build.*'))
    assert 'nothing to move' in result.stdout


def test_a_downloaded_release_waits_for_the_call_to_end(box):
    installed_app(box, status='sid active 00:01:00')
    load(box)
    result = install(box, downloaded(box))
    assert result.returncode == 3 and 'Not installing' in result.stderr
    assert 'old build' in installed(box) and not verbs(box, 'bootout')
    assert (box / 'download' / APP).exists()


def test_a_downloaded_release_with_another_bundle_id_refuses(box):
    installed_app(box)
    load(box)
    installed_id(box, LABEL)
    result = install(box, downloaded(box, identifier='com.example.other'))
    assert result.returncode == 1 and '--new-bundle-id' in result.stderr
    assert 'old build' in installed(box) and not verbs(box, 'bootout')


def test_check_only_installs_nothing(box):
    installed_app(box)
    load(box)
    result = subprocess.run(['bash', str(REPO / 'mac' / 'scripts' / 'install-app.sh'), '--check-only', str(REPO / 'mac' / 'Info.plist')],
                            capture_output=True, text=True,
                            env={**os.environ, 'HOME': str(box / 'home'), 'LML_LAUNCHCTL': str(box / 'bin' / 'launchctl'),
                                 'LML_APP_DESTINATION': str(box / 'Apps' / APP), 'STUB_STATE': str(box / 'state')})
    assert result.returncode == 0, result.stderr
    assert 'old build' in installed(box) and not verbs(box, 'bootout')


def test_install_needs_an_app(box):
    assert install(box, box / 'nowhere.app').returncode == 1


# An install from before the rename, as v2.16.0 left it: LiveMeetingListener.app running `lml run`, its files under
# LiveMeetingListener, and four agents, two loaded and running, one loaded and idle, one not loaded.
def legacy_install(box, status='sid idle'):
    home = box / 'home'
    installed_app(box, status=status, app=OLD_APP, executable='lml')
    installed_id(box, LABEL, app=OLD_APP)
    data = home / 'Library' / 'Application Support' / 'LiveMeetingListener'
    session = data / 'sessions' / '20261208-140000-ab12'
    session.mkdir(parents=True)
    (session / 'transcript.jsonl').write_text('{"text": "the meeting"}\n')
    (data / 'schedule.json').write_text('{"events": []}\n')
    (data / 'bin').mkdir()
    for name in ('lml-mic', 'lml-import'):
        (data / 'bin' / name).write_text(f'#!/bin/sh\necho {name}\n')
        (data / 'bin' / name).chmod(0o700)
    (home / 'Library' / 'Application Support' / 'LiveMeetingListener-test' / 'sessions').mkdir(parents=True)
    logs = home / 'Library' / 'Logs' / 'LiveMeetingListener'
    logs.mkdir(parents=True)
    (logs / 'mic.log').write_text('earlier mic log\n')
    agents = home / 'Library' / 'LaunchAgents'
    inbox = str(home / 'Library' / 'Mobile Documents' / 'com~apple~CloudDocs' / 'Meeting Inbox')
    plists = {
        LABEL: {'ProgramArguments': [str(box / 'Apps' / OLD_APP / 'Contents' / 'MacOS' / 'lml'), 'run'], 'KeepAlive': True,
                'StandardOutPath': f'{logs}/stdout.log', 'StandardErrorPath': f'{logs}/stderr.log'},
        f'{LABEL}.mic': {'ProgramArguments': [f'{data}/bin/lml-mic'], 'KeepAlive': {'SuccessfulExit': False},
                         'StandardOutPath': f'{logs}/mic.log', 'StandardErrorPath': f'{logs}/mic.err'},
        f'{LABEL}.import.phone': {'ProgramArguments': [f'{data}/bin/lml-import', 'phone', '--since', '2026-10-24', '--push', '--quiet'],
                                  'StandardOutPath': f'{logs}/import-phone.log', 'StandardErrorPath': f'{logs}/import-phone.err'},
        f'{LABEL}.import.inbox': {'ProgramArguments': [f'{data}/bin/lml-import', 'inbox', inbox, '--push', '--quiet'],
                                  'WatchPaths': [inbox], 'StandardOutPath': f'{logs}/import-inbox.log', 'StandardErrorPath': f'{logs}/import-inbox.err'},
    }
    for label, value in plists.items():
        (agents / f'{label}.plist').write_bytes(plistlib.dumps({'Label': label, **value}))
    (box / 'state' / LABEL).write_text(f'program = {plists[LABEL]["ProgramArguments"][0]}\n\tpid = 999999\n')
    (box / 'state' / f'{LABEL}.mic').write_text(f'program = {data}/bin/lml-mic\n\tpid = 999997\n')
    (box / 'state' / f'{LABEL}.import.phone').write_text(f'program = {data}/bin/lml-import\n')
    return plists


def agent(box, label):
    return plistlib.loads((box / 'home' / 'Library' / 'LaunchAgents' / f'{label}.plist').read_bytes())


def assert_migrated(box, mic='#!/bin/sh\necho lml-mic\n'):
    home = box / 'home'
    support = home / 'Library' / 'Application Support'
    data = support / 'Hereby'
    assert 'signed build' in installed(box) or 'new build' in installed(box)
    assert not (box / 'Apps' / OLD_APP).exists() and not (box / 'Apps' / OLD_APP).is_symlink()
    # Meetings and settings files moved, not copied; the old folder is a link the old updater's job writes through.
    assert (data / 'sessions' / '20261208-140000-ab12' / 'transcript.jsonl').read_text() == '{"text": "the meeting"}\n'
    assert (data / 'schedule.json').exists()
    assert os.readlink(support / 'LiveMeetingListener') == 'Hereby'
    assert (support / 'Hereby-test' / 'sessions').is_dir() and not (support / 'LiveMeetingListener-test').exists()
    assert (home / 'Library' / 'Logs' / 'Hereby' / 'mic.log').read_text() == 'earlier mic log\n'
    assert not os.path.lexists(home / 'Library' / 'Logs' / 'LiveMeetingListener')
    assert sorted(path.name for path in (data / 'bin').iterdir()) == ['hereby-import', 'hereby-mic']
    assert (data / 'bin' / 'hereby-mic').read_text() == mic
    for path in (home / 'Library' / 'LaunchAgents').glob('*.plist'):
        assert b'LiveMeetingListener' not in path.read_bytes() and b'lml' not in path.read_bytes(), path.name
        assert agent(box, path.stem)['AssociatedBundleIdentifiers'] == [LABEL]
    assert agent(box, LABEL)['ProgramArguments'] == [str(box / 'Apps' / APP / 'Contents' / 'MacOS' / 'hereby'), 'run']
    assert agent(box, LABEL)['StandardErrorPath'] == f'{home}/Library/Logs/Hereby/stderr.log'
    assert agent(box, f'{LABEL}.mic')['ProgramArguments'] == [f'{data}/bin/hereby-mic']
    inbox = agent(box, f'{LABEL}.import.inbox')
    assert inbox['ProgramArguments'][0] == f'{data}/bin/hereby-import' and inbox['ProgramArguments'][1:3][0] == 'inbox'
    assert inbox['WatchPaths'] == [str(home / 'Library' / 'Mobile Documents' / 'com~apple~CloudDocs' / 'Meeting Inbox')]
    assert agent(box, f'{LABEL}.import.phone')['ProgramArguments'][1:] == ['phone', '--since', '2026-10-24', '--push', '--quiet']


def test_the_updater_of_a_release_from_before_the_rename_moves_everything_to_hereby(box):
    legacy_install(box)
    result = install(box, downloaded(box), destination=OLD_APP)
    assert result.returncode == 0, result.stderr
    assert_migrated(box)
    data = box / 'home' / 'Library' / 'Application Support' / 'Hereby'
    # The old updater's job wrote its status through the old path, and the new app finds it.
    assert (data / 'update' / 'status').read_text() == '0\n'
    # Hereby and the agents that were loaded run from the new paths; the one that was not loaded stays unloaded.
    assert (box / 'state' / LABEL).read_text().startswith(f"program = {box / 'Apps' / APP / 'Contents' / 'MacOS' / 'hereby'}\n")
    assert 'pid = ' in (box / 'state' / LABEL).read_text()
    assert (box / 'state' / f'{LABEL}.mic').read_text().startswith(f'program = {data}/bin/hereby-mic\n')
    assert (box / 'state' / f'{LABEL}.import.phone').read_text().startswith(f'program = {data}/bin/hereby-import\n')
    assert not (box / 'state' / f'{LABEL}.import.inbox').exists()
    # Hereby stopped before anything moved, and the helpers stopped before their files moved.
    order = calls(box)
    assert order.index(next(line for line in order if line == f'bootout gui/{os.getuid()}/{LABEL}')) < \
        order.index(next(line for line in order if line.endswith(f'/{LABEL}.mic')))
    assert [line for line in verbs(box, 'bootout') if 'import.inbox' in line] == []


def test_installing_again_after_the_move_changes_nothing_more(box):
    legacy_install(box)
    assert install(box, downloaded(box), destination=OLD_APP).returncode == 0
    snapshot = {path: path.read_bytes() for path in (box / 'home' / 'Library' / 'LaunchAgents').glob('*.plist')}
    shutil.rmtree(box / 'download')
    (box / 'state' / 'calls').unlink()
    result = install(box, downloaded(box))
    assert result.returncode == 0, result.stderr
    assert 'nothing to move' in result.stdout
    assert_migrated(box)
    assert snapshot == {path: path.read_bytes() for path in (box / 'home' / 'Library' / 'LaunchAgents').glob('*.plist')}
    assert [line.split('/')[-1] for line in verbs(box, 'bootout')] == [LABEL]


def test_a_source_build_moves_an_install_from_before_the_rename(box):
    legacy_install(box)
    result = build(box)
    assert result.returncode == 0, result.stderr
    # The source build's own mic helper replaces the one the move renamed.
    assert_migrated(box, mic='#!/bin/sh\necho new mic\n')
    assert 'pid = ' in (box / 'state' / LABEL).read_text()


def test_an_install_from_before_the_rename_is_not_moved_during_a_call(box):
    legacy_install(box, status='sid active 00:01:00')
    result = install(box, downloaded(box), destination=OLD_APP)
    assert result.returncode == 3 and 'Not installing' in result.stderr
    support = box / 'home' / 'Library' / 'Application Support'
    assert (support / 'LiveMeetingListener' / 'sessions').is_dir() and not (support / 'Hereby').exists()
    assert (box / 'Apps' / OLD_APP / 'Contents' / 'MacOS' / 'lml').exists() and not (box / 'Apps' / APP).exists()
    assert not verbs(box, 'bootout') and not verbs(box, 'bootstrap')


def test_two_data_folders_are_never_merged_and_nothing_is_stopped(box):
    legacy_install(box)
    (box / 'home' / 'Library' / 'Application Support' / 'Hereby' / 'sessions').mkdir(parents=True)
    result = install(box, downloaded(box), destination=OLD_APP)
    assert result.returncode == 1 and 'never merged' in result.stderr
    assert (box / 'Apps' / OLD_APP).is_dir() and not verbs(box, 'bootout')


def test_a_move_that_fails_halfway_leaves_hereby_running_and_a_second_run_finishes_it(box, tmp_path):
    legacy_install(box)
    # plutil refuses the first rewritten plist: the files have moved, the agents have not been rewritten.
    broken = tmp_path / 'broken'
    broken.mkdir()
    (broken / 'plutil').write_text('#!/bin/sh\ncase " $* " in *" -lint "*) exit 1 ;; esac\nexec /usr/bin/plutil "$@"\n')
    (broken / 'plutil').chmod(0o755)
    result = install(box, downloaded(box), destination=OLD_APP, plutil=broken)
    assert result.returncode != 0
    # Every agent that was running runs again, from a path that still leads to its program.
    for label in (LABEL, f'{LABEL}.mic'):
        state = (box / 'state' / label).read_text()
        assert 'pid = ' in state, label
        assert os.access(state.split('\n')[0].removeprefix('program = '), os.X_OK), label
    assert (box / 'state' / f'{LABEL}.import.phone').exists()
    shutil.rmtree(box / 'download')
    result = install(box, downloaded(box))
    assert result.returncode == 0, result.stderr
    assert_migrated(box)


MIC = f'{LABEL}.mic'


def mic_helper(box):
    return box / 'home' / 'Library' / 'Application Support' / 'Hereby' / 'bin' / 'hereby-mic'


def installed_mic(box, loaded=True):
    """The mic helper an earlier install left, and its agent, loaded and running unless loaded is False."""
    path = mic_helper(box)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text('#!/bin/sh\necho old mic\n')
    path.chmod(0o700)
    if loaded:
        (box / 'state' / MIC).write_text(f'program = {path}\n\tpid = 999997\n')


def mic_restarts(box):
    return [line for line in verbs(box, 'kickstart') if line == f'kickstart -k gui/{os.getuid()}/{MIC}']


def test_a_source_build_replaces_the_mic_helper_and_restarts_it(box):
    installed_app(box)
    load(box)
    installed_mic(box)
    result = build(box)
    assert result.returncode == 0, result.stderr
    assert mic_helper(box).read_text() == '#!/bin/sh\necho new mic\n'
    assert mic_helper(box).stat().st_mode & 0o777 == 0o700
    assert (box / 'Apps' / APP / 'Contents' / 'Helpers' / 'hereby-mic').exists()
    assert len(mic_restarts(box)) == 1
    # The helper restarts while Hereby is stopped, before Hereby comes back.
    order = calls(box)
    assert order.index(mic_restarts(box)[0]) < order.index(verbs(box, 'bootstrap')[0])


def test_a_downloaded_release_replaces_the_mic_helper_and_restarts_it(box):
    installed_app(box)
    load(box)
    installed_id(box, LABEL)
    installed_mic(box)
    result = install(box, downloaded(box, mic=True))
    assert result.returncode == 0, result.stderr
    assert 'signed build' in installed(box)
    assert mic_helper(box).read_text() == '#!/bin/sh\necho signed mic\n'
    assert len(mic_restarts(box)) == 1


def test_a_mic_helper_that_is_not_loaded_is_replaced_but_not_started(box):
    installed_app(box)
    load(box)
    installed_mic(box, loaded=False)
    result = build(box)
    assert result.returncode == 0, result.stderr
    assert mic_helper(box).read_text() == '#!/bin/sh\necho new mic\n'
    assert not mic_restarts(box)


def test_a_build_to_another_destination_leaves_the_running_mic_helper_alone(box):
    installed_mic(box)
    load(box, program=box / 'Elsewhere' / APP / 'Contents' / 'MacOS' / 'hereby')
    result = build(box)
    assert result.returncode == 0, result.stderr
    assert 'new build' in installed(box)
    assert mic_helper(box).read_text() == '#!/bin/sh\necho old mic\n'
    assert not mic_restarts(box) and not verbs(box, 'bootout')


def test_a_new_app_that_does_not_start_is_rolled_back_and_the_old_one_restarted(box):
    installed_app(box)
    load(box)
    installed_id(box, LABEL)
    installed_mic(box)
    result = install(box, downloaded(box, mic=True, starts=False))
    assert result.returncode == 1 and 'Hereby did not start' in result.stderr
    assert 'Putting the previous Hereby back' in result.stderr
    assert 'old build' in installed(box)
    assert (box / 'state' / LABEL).read_text() == f"program = {box / 'Apps' / APP / 'Contents' / 'MacOS' / 'hereby'}\n\tpid = 999998\n"
    assert agent(box, LABEL)['ProgramArguments'][0] == str(box / 'Apps' / APP / 'Contents' / 'MacOS' / 'hereby')
    # The mic helper went back too, and restarted after each change.
    assert mic_helper(box).read_text() == '#!/bin/sh\necho old mic\n'
    assert len(mic_restarts(box)) == 2
    # The new app was loaded, unloaded, and the old one loaded in its place.
    assert [line.split()[0] for line in calls(box) if line.split()[0] in ('bootout', 'bootstrap')] == \
        ['bootout', 'bootstrap', 'bootout', 'bootstrap']
    assert not list((box / 'Apps').glob('.hereby-build.*'))


def test_an_update_from_before_the_rename_that_does_not_start_puts_the_old_app_back(box):
    plists = legacy_install(box)
    result = install(box, downloaded(box, starts=False), destination=OLD_APP)
    assert result.returncode == 1 and 'Hereby did not start' in result.stderr
    legacy = box / 'Apps' / OLD_APP / 'Contents' / 'MacOS' / 'lml'
    assert 'old build' in legacy.read_text() and not (box / 'Apps' / APP).exists()
    # The agent runs the old program again, and logs where the move put the logs.
    assert agent(box, LABEL)['ProgramArguments'] == plists[LABEL]['ProgramArguments']
    assert agent(box, LABEL)['StandardErrorPath'] == f"{box / 'home'}/Library/Logs/Hereby/stderr.log"
    assert (box / 'state' / LABEL).read_text() == f'program = {legacy}\n\tpid = 999998\n'
    # A later update finishes the job.
    shutil.rmtree(box / 'download')
    result = install(box, downloaded(box), destination=OLD_APP)
    assert result.returncode == 0, result.stderr
    assert_migrated(box)


def test_install_sh_keeps_any_home_literal_and_installs_the_app_named_by_the_destination(tmp_path):
    home = tmp_path / 'ho&me|x'
    (home / 'Library' / 'LaunchAgents').mkdir(parents=True)
    clone = tmp_path / 'clone' / 'mac'
    (clone / 'scripts').mkdir(parents=True)
    for script in ('install.sh', 'migrate-names.sh'):
        shutil.copy(REPO / 'mac' / 'scripts' / script, clone / 'scripts' / script)
    shutil.copytree(REPO / 'mac' / 'LaunchAgent', clone / 'LaunchAgent')
    app = tmp_path / 'Elsewhere' / APP
    for path, text in ((app / 'Contents' / 'MacOS' / 'hereby', 'app'), (app / 'Contents' / 'Helpers' / 'hereby-mic', 'installed mic')):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f'#!/bin/sh\necho {text}\n')
        path.chmod(0o755)
    stubs = tmp_path / 'bin'
    stubs.mkdir()
    for name in ('launchctl', 'tmutil', 'swift'):
        (stubs / name).write_text(f'#!/bin/sh\necho "{name} $*" >> "{tmp_path}/calls"\n')
        (stubs / name).chmod(0o755)
    environment = {**os.environ, 'HOME': str(home), 'PATH': f"{stubs}:{os.environ['PATH']}", 'LML_APP_DESTINATION': str(app)}
    result = subprocess.run(['bash', str(clone / 'scripts' / 'install.sh')], capture_output=True, text=True, env=environment)
    assert result.returncode == 0, result.stderr
    agents = home / 'Library' / 'LaunchAgents'
    main = plistlib.loads((agents / f'{LABEL}.plist').read_bytes())
    assert main['ProgramArguments'] == [str(app / 'Contents' / 'MacOS' / 'hereby'), 'run']
    assert main['StandardOutPath'] == f'{home}/Library/Logs/Hereby/stdout.log'
    mic = plistlib.loads((agents / f'{MIC}.plist').read_bytes())
    helper = home / 'Library' / 'Application Support' / 'Hereby' / 'bin' / 'hereby-mic'
    assert mic['ProgramArguments'] == [str(helper)]
    assert mic['StandardErrorPath'] == f'{home}/Library/Logs/Hereby/mic.err' and mic['Label'] == MIC
    assert helper.read_text() == '#!/bin/sh\necho installed mic\n'
    used = (tmp_path / 'calls').read_text()
    assert 'swift' not in used and f'launchctl bootstrap gui/{os.getuid()} {agents / f"{MIC}.plist"}' in used
