import json
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import auto_update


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

    push_commit(seed, 'mini/hermes-meeting-bot-tick.sh', '#!/bin/sh\necho ok\n')
    rc, msg = auto_update.update_once(
        checkout,
        lml_root=tmp_path / 'lml',
        bot_root=tmp_path / 'bot',
        skip_ci_check=True,
        python_bin=sys.executable,
    )
    assert rc == 0 and 'ran mini/install.sh' in msg and marker.exists()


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


def test_a_rollback_that_fails_is_reported_as_failed(tmp_path, monkeypatch):
    _, seed, checkout = make_repo(tmp_path)
    push_commit(seed, 'mini/meeting_board.py', 'def broken(:\n')
    real = auto_update.git

    def refusing_reset(repo, *args, **kwargs):
        if args[:1] == ('reset',):
            return subprocess.CompletedProcess(args, 128, stdout='', stderr='fatal: index.lock exists')
        return real(repo, *args, **kwargs)
    monkeypatch.setattr(auto_update, 'git', refusing_reset)
    rc, msg = auto_update.update_once(checkout, lml_root=tmp_path / 'lml', bot_root=tmp_path / 'bot', skip_ci_check=True,
                                      skip_install=True, python_bin=sys.executable)
    assert rc == 1 and 'rolled back' not in msg
    assert 'FAILED' in msg and 'index.lock exists' in msg and 'py_compile failed' in msg, msg
