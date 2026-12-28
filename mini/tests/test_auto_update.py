import json
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

import pytest

import auto_update
from conftest import make_session


def git(cwd, *args):
    res = subprocess.run(['git', '-C', str(cwd), *args], capture_output=True, text=True, check=True)
    return res.stdout.strip()


def make_repo(tmp_path):
    origin = tmp_path / 'origin.git'
    git(tmp_path, 'init', '--bare', '-b', 'main', str(origin))

    seed = tmp_path / 'seed'
    git(tmp_path, 'clone', str(origin), str(seed))
    git(seed, 'config', 'user.email', 'test@example.com')
    git(seed, 'config', 'user.name', 'Test')
    mini = seed / 'mini'
    mini.mkdir()
    for mod in auto_update.SELF_CHECK_MODULES:
        (mini / f'{mod}.py').write_text(f'VALUE = 1  # {mod}\n')
    (mini / 'install.sh').write_text('#!/bin/sh\necho installed >> "$INSTALL_MARKER"\n')
    git(seed, 'add', '.')
    git(seed, 'commit', '-m', 'init')
    git(seed, 'push', '-u', 'origin', 'main')

    checkout = tmp_path / 'checkout'
    git(tmp_path, 'clone', str(origin), str(checkout))
    git(checkout, 'config', 'user.email', 'test@example.com')
    git(checkout, 'config', 'user.name', 'Test')
    return origin, seed, checkout


def push_commit(seed, rel_path, content, message='update'):
    target = seed / rel_path
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content)
    git(seed, 'add', rel_path)
    git(seed, 'commit', '-m', message)
    git(seed, 'push', 'origin', 'main')
    return git(seed, 'rev-parse', 'HEAD')


def fake_ci(conclusion='success'):
    def runner(argv, **kwargs):
        if argv[:2] == ['gh', 'api']:
            body = {'workflow_runs': [{'run_number': 7, 'conclusion': conclusion}]} if conclusion else {'workflow_runs': []}
            return subprocess.CompletedProcess(argv, 0, stdout=json.dumps(body), stderr='')
        return auto_update.run(argv, **kwargs)
    return runner


def test_fast_forwards_when_ci_green_and_idle(tmp_path):
    _, seed, checkout = make_repo(tmp_path)
    new_sha = push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')
    # Untracked local folder (like evidence/) must not block updates.
    (checkout / 'evidence').mkdir()
    (checkout / 'evidence' / 'note.txt').write_text('keep\n')

    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        skip_ci_check=True,
        skip_install=True,
        python_bin=sys.executable,
    )
    assert rc == 0 and 'updated' in msg
    assert git(checkout, 'rev-parse', 'HEAD') == new_sha
    assert (checkout / 'evidence' / 'note.txt').read_text() == 'keep\n'


def test_waits_when_ci_not_green(tmp_path, monkeypatch):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')
    monkeypatch.setattr(auto_update, 'github_slug', lambda _: 'owner/repo')

    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        runner=fake_ci('failure'),
        skip_install=True,
        python_bin=sys.executable,
    )
    assert rc == 0 and 'ended failure' in msg
    assert git(checkout, 'rev-parse', 'HEAD') == before


@pytest.mark.parametrize('error,reason', [
    (FileNotFoundError(2, 'No such file or directory', 'gh'), "[Errno 2] No such file or directory: 'gh'"),
    (subprocess.TimeoutExpired('gh', 60), "Command 'gh' timed out after 60 seconds"),
])
def test_a_missing_or_hanging_gh_is_a_failed_run_that_names_it(tmp_path, monkeypatch, capsys, error, reason):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')
    monkeypatch.setattr(auto_update, 'github_slug', lambda _: 'owner/repo')
    real = subprocess.run

    def run(argv, **kwargs):
        if argv[0] == 'gh':
            raise error
        return real(argv, **kwargs)
    monkeypatch.setattr(subprocess, 'run', run)
    assert auto_update.main(['--repo', str(checkout), '--skip-install']) == 1
    said = capsys.readouterr()
    assert said.out == '' and said.err.endswith(f' could not read CI status ({reason})\n') and said.err.count('\n') == 1
    assert git(checkout, 'rev-parse', 'HEAD') == before


def test_defers_while_meeting_bot_is_active(tmp_path):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')

    bot_root = tmp_path / 'bot'
    (bot_root / 'bots').mkdir(parents=True)
    (bot_root / 'bots' / 'call1.json').write_text(json.dumps({'phase': 'in_call'}))

    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=bot_root,
        skip_ci_check=True,
        skip_install=True,
        python_bin=sys.executable,
        now=datetime(2026, 11, 29, 12, 0, tzinfo=timezone.utc),
    )
    assert rc == 0 and 'deferred' in msg
    assert git(checkout, 'rev-parse', 'HEAD') == before


def test_defers_when_a_recording_starts_while_ci_is_asked(tmp_path, monkeypatch):
    monkeypatch.setattr(auto_update, 'github_slug', lambda _: 'owner/repo')
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')

    def runner(argv, **kwargs):
        if argv[:2] == ['gh', 'api']:
            make_session(tmp_path / 'lml', auto_update.now_local())
        return fake_ci()(argv, **kwargs)

    assert auto_update.update_once(checkout, lml_root=tmp_path / 'lml', bot_root=tmp_path / 'bot', runner=runner) == (
        0, 'deferred: a local recording is active')
    assert git(checkout, 'rev-parse', 'HEAD') == before


def test_skips_dirty_tracked_checkout(tmp_path):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')
    (checkout / 'mini' / 'lml_common.py').write_text('LOCAL_EDIT = True\n')

    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        skip_ci_check=True,
        skip_install=True,
        python_bin=sys.executable,
    )
    assert rc == 0 and 'uncommitted tracked changes' in msg
    assert git(checkout, 'rev-parse', 'HEAD') == before


def test_rolls_back_automatically_on_broken_python_syntax(tmp_path):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    push_commit(seed, 'mini/meeting_board.py', 'def broken(:\n')

    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        skip_ci_check=True,
        skip_install=True,
        python_bin=sys.executable,
    )
    assert rc == 1 and 'rolled back' in msg
    assert git(checkout, 'rev-parse', 'HEAD') == before


def test_runs_install_script_only_when_installer_files_change(tmp_path, monkeypatch):
    _, seed, checkout = make_repo(tmp_path)
    marker = tmp_path / 'installed.log'
    monkeypatch.setenv('INSTALL_MARKER', str(marker))

    push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')
    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        skip_ci_check=True,
        python_bin=sys.executable,
    )
    assert rc == 0 and not marker.exists()

    push_commit(seed, 'mini/hereby_jobs.py', 'VALUE = 2\n')
    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        skip_ci_check=True,
        python_bin=sys.executable,
    )
    assert rc == 0 and 'ran mini/install.sh' in msg and marker.exists()


def test_a_commit_whose_install_fails_is_left_alone_after_three_tries_and_tried_again_hours_later(tmp_path, monkeypatch):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    marker = tmp_path / 'installed.log'
    monkeypatch.setenv('INSTALL_MARKER', str(marker))
    start = datetime(2026, 11, 29, 12, 0, tzinfo=timezone.utc)

    def update(**after):
        marker.unlink(missing_ok=True)
        rc, msg = auto_update.update_once(checkout, lml_root=tmp_path / 'lml', bot_root=tmp_path / 'bot', skip_ci_check=True,
                                          python_bin=sys.executable, now=start + timedelta(**after))
        return rc, msg, marker.read_text().split() if marker.exists() else []

    push_commit(seed, 'mini/install.sh', '#!/bin/sh\necho failed >> "$INSTALL_MARKER"\necho no disk space >&2\nexit 1\n')
    for minutes in (0, 5, 10):
        rc, msg, installs = update(minutes=minutes)
        assert rc == 1 and msg.startswith('rolled back') and installs == ['failed', 'installed']
    # Left alone, and each run still counts as a failed one that names the cause.
    for minutes in (15, 20, 6 * 60):
        assert update(minutes=minutes) == (1, f'skipped: {msg}', []) and 'no disk space' in msg
        assert git(checkout, 'rev-parse', 'HEAD') == before
    assert update(minutes=6 * 60 + 10) == (1, msg, ['failed', 'installed'])
    assert update(minutes=6 * 60 + 15) == (1, f'skipped: {msg}', [])

    # A later commit is taken at once.
    fixed = push_commit(seed, 'mini/install.sh', '#!/bin/sh\necho fixed >> "$INSTALL_MARKER"\n')
    rc, msg, installs = update(minutes=6 * 60 + 20)
    assert rc == 0 and 'ran mini/install.sh' in msg and installs == ['fixed']
    assert git(checkout, 'rev-parse', 'HEAD') == fixed


def test_an_install_that_fails_once_is_tried_again_by_the_next_run(tmp_path, monkeypatch):
    _, seed, checkout = make_repo(tmp_path)
    monkeypatch.setenv('INSTALL_MARKER', str(tmp_path / 'installed.log'))
    new_sha = push_commit(seed, 'mini/install.sh', '#!/bin/sh\n[ -e "$INSTALL_MARKER" ]\n')
    results = [auto_update.update_once(checkout, lml_root=tmp_path / 'lml', bot_root=tmp_path / 'bot', skip_ci_check=True,
                                       python_bin=sys.executable)[0] for _ in range(2)]
    assert results == [1, 0] and git(checkout, 'rev-parse', 'HEAD') == new_sha


def test_rolls_back_on_self_check_timeout(tmp_path):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    push_commit(seed, 'mini/meeting_board.py', 'VALUE = 3\n')

    def timing_out_runner(argv, **kwargs):
        raise subprocess.TimeoutExpired(argv, kwargs.get('timeout', 60))

    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        skip_ci_check=True,
        skip_install=True,
        runner=timing_out_runner,
        python_bin=sys.executable,
    )
    assert rc == 1 and 'rolled back' in msg and 'TimeoutExpired' in msg
    assert git(checkout, 'rev-parse', 'HEAD') == before


@pytest.mark.parametrize('hangs', [False, True])
def test_a_rollback_that_fails_is_reported_as_failed(tmp_path, monkeypatch, hangs):
    _, seed, checkout = make_repo(tmp_path)
    push_commit(seed, 'mini/meeting_board.py', 'def broken(:\n')
    real = auto_update.git

    def refusing_reset(repo, *args, **kwargs):
        if args[:1] == ('reset',):
            if hangs:
                raise subprocess.TimeoutExpired('git reset (index.lock exists)', 60)
            return subprocess.CompletedProcess(args, 128, stdout='', stderr='fatal: index.lock exists')
        return real(repo, *args, **kwargs)
    monkeypatch.setattr(auto_update, 'git', refusing_reset)
    rc, msg = auto_update.update_once(checkout, lml_root=tmp_path / 'lml', bot_root=tmp_path / 'bot', skip_ci_check=True,
                                      skip_install=True, python_bin=sys.executable)
    assert rc == 1 and 'rolled back' not in msg
    assert 'FAILED' in msg and 'index.lock exists' in msg and 'py_compile failed' in msg, msg


@pytest.mark.parametrize('then', ['it installs', 'it rolls back', 'a later commit installs', 'it is reverted'])
def test_an_update_whose_rollback_failed_is_not_done_yet(tmp_path, monkeypatch, then):
    _, seed, checkout = make_repo(tmp_path)
    before = git(checkout, 'rev-parse', 'HEAD')
    full, marker, lock = tmp_path / 'full', tmp_path / 'installed.log', checkout / '.git/index.lock'
    monkeypatch.setenv('INSTALL_MARKER', str(marker))
    monkeypatch.setenv('DISK_FULL', str(full))
    start = datetime(2026, 11, 29, 12, 0, tzinfo=timezone.utc)

    def update(**after):
        rc, msg = auto_update.update_once(checkout, lml_root=tmp_path / 'lml', bot_root=tmp_path / 'bot', skip_ci_check=True,
                                          python_bin=sys.executable, now=start + timedelta(**after))
        return rc, msg, git(checkout, 'rev-parse', 'HEAD')

    target = push_commit(seed, 'mini/install.sh', '#!/bin/sh\n[ ! -e "$DISK_FULL" ] || { echo no disk space >&2; exit 1; }\n'
                                                  'echo new >> "$INSTALL_MARKER"\n')
    # Another git command holds the checkout, so git refuses the rollback.
    full.touch()
    monkeypatch.setattr(auto_update, 'self_check', lambda *args, **kwargs: (lock.touch(), (True, 'ok'))[1])
    for minutes in (0, 5):
        rc, msg, head = update(minutes=minutes)
        assert (rc, head) == (1, target) and 'FAILED' in msg and 'index.lock' in msg and 'no disk space' in msg
    # Files that it left half rolled back are not touched, and the run still fails.
    changed = checkout / 'mini/meeting_bot.py'
    changed.write_text('HALF = 1\n')
    assert update(minutes=10) == (1, f'skipped: checkout has uncommitted tracked changes; {msg}', target)
    assert changed.read_text() == 'HALF = 1\n'
    changed.write_text('VALUE = 1  # meeting_bot\n')

    monkeypatch.setattr(auto_update, 'self_check', lambda *args, **kwargs: (True, 'ok'))
    lock.unlink()
    if then == 'it rolls back':
        rc, msg, head = update(minutes=15)
        assert (rc, head) == (1, before) and msg.startswith('rolled back') and marker.read_text() == 'installed\n'
        return
    full.unlink()
    if then == 'a later commit installs':
        target = push_commit(seed, 'mini/meeting_board.py', 'VALUE = 2\n')
        # Until it can be installed the checkout is still broken, so no run is a clean one.
        with monkeypatch.context() as during:
            during.setattr(auto_update, 'call_busy', lambda *args, **kwargs: 'a call is being recorded')
            assert update(minutes=12)[:2] == (1, f'deferred: a call is being recorded; {msg}')
        with monkeypatch.context() as red:
            red.setattr(auto_update, 'github_slug', lambda repo: 'owner/repo')
            assert auto_update.update_once(checkout, lml_root=tmp_path / 'lml', bot_root=tmp_path / 'bot',
                                           runner=fake_ci('failure'), now=start + timedelta(minutes=13))[0] == 1
    if then == 'it is reverted':
        # No file differs from the last good commit, but the install that failed halfway is still to be put right.
        git(seed, 'revert', '--no-edit', 'HEAD')
        git(seed, 'push', 'origin', 'main')
        target = git(seed, 'rev-parse', 'HEAD')
    assert update(minutes=15) == (0, f'updated {before[:10]} -> {target[:10]} (ran mini/install.sh)', target)
    assert update(minutes=20) == (0, '', target)
    assert marker.read_text() == ('installed\n' if then == 'it is reverted' else 'new\n')
