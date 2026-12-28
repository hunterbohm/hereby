#!/usr/bin/env python3
"""Safe auto-updater for the mini checkout of Hereby.

Fast-forwards a clean checkout on `main` to `origin/main` once GitHub CI has passed
on that commit and no meeting recording or meeting bot is currently active. Runs a
syntax + import self-check (and mini/install.sh when the installer, the timed jobs or
the Hermes skills change) and rolls back automatically if any check fails.

It runs as one of Hereby's own timed jobs (`hereby-job run auto-update`), so an update
can re-run the installer that schedules it. The installer leaves the entry of the job
it is running under alone until this run has ended.
"""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import subprocess
import sys
from datetime import timedelta
from pathlib import Path

from hereby_jobs import FAILURES
from live_meeting_health import recording as live_recording
from lml_common import atomic_write, dt, now_local, read_json, root_path
from meeting_bot import ACTIVE as ACTIVE_BOT_PHASES

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
# A commit that failed FAILURES times, which is when the user is told, is left alone this long before each further try.
RETRY = timedelta(hours=6)
INSTALL_TRIGGERS = (
    'mini/install.sh',
    'mini/hereby_jobs.py',
    'mini/hereby-job',
    'mini/hereby-cli',
    'hermes/skills/',
)
SELF_CHECK_MODULES = (
    'lml_common',
    'live_meeting_health',
    'hereby_jobs',
    'meeting_bot',
    'meeting_board',
    'board_brain',
)
GITHUB_REMOTE = re.compile(r'github\.com[:/]([^/]+/[^/.]+?)(?:\.git)?$')


def run(argv, *, cwd=None, timeout=120, env=None):
    return subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=env)


def git(repo: Path, *args: str, timeout: int = 60):
    return run(['git', '-C', str(repo), *args], timeout=timeout)


def github_slug(repo: Path) -> str:
    res = git(repo, 'remote', 'get-url', 'origin')
    if res.returncode != 0:
        return ''
    match = GITHUB_REMOTE.search(res.stdout.strip())
    return match.group(1) if match else ''


def ci_green(slug: str, sha: str, *, runner=run) -> tuple[bool, str]:
    if not slug:
        return False, 'origin is not a GitHub repository'
    res = runner(
        ['gh', 'api', f'repos/{slug}/actions/workflows/ci.yml/runs?head_sha={sha}&event=push&status=completed&per_page=5'],
        timeout=60,
    )
    if res.returncode != 0:
        return False, f'could not read CI status ({res.stderr.strip()[:120]})'
    try:
        runs = json.loads(res.stdout).get('workflow_runs') or []
    except json.JSONDecodeError as exc:
        return False, f'invalid CI status response ({exc})'
    if not runs:
        return False, f'no completed CI run yet for {sha[:10]}'
    newest = sorted(runs, key=lambda r: r.get('run_number', 0), reverse=True)[0]
    conclusion = newest.get('conclusion') or 'unknown'
    if conclusion != 'success':
        return False, f'CI on {sha[:10]} ended {conclusion}'
    return True, f'CI passed for {sha[:10]}'


def active_bot_count(bot_root: Path) -> int:
    bots_dir = bot_root / 'bots'
    if not bots_dir.is_dir():
        return 0
    count = 0
    for path in sorted(bots_dir.glob('*.json')):
        data = read_json(path)
        if isinstance(data, dict) and data.get('phase') in ACTIVE_BOT_PHASES:
            count += 1
    return count


def call_busy(lml_root: Path, bot_root: Path, now=None) -> str:
    now = now or now_local()
    if lml_root.is_dir() and live_recording(lml_root, now):
        return 'a local recording is active'
    active = active_bot_count(bot_root)
    if active > 0:
        return f'{active} meeting bot(s) active'
    return ''


def needs_install(changed_files: list[str]) -> bool:
    for name in changed_files:
        if any(name == p or name.startswith(p) for p in INSTALL_TRIGGERS):
            return True
    return False


def self_check(repo: Path, *, python_bin: str = sys.executable, runner=run) -> tuple[bool, str]:
    mini_dir = repo / 'mini'
    py_files = sorted(str(p) for p in mini_dir.glob('*.py'))
    if py_files:
        compiled = runner([python_bin, '-m', 'py_compile', *py_files], cwd=repo, timeout=60)
        if compiled.returncode != 0:
            return False, f'py_compile failed: {(compiled.stderr or compiled.stdout).strip()[:200]}'
    import_code = '; '.join(f'import {m}' for m in SELF_CHECK_MODULES)
    env = {**os.environ, 'PYTHONPATH': str(mini_dir)}
    imported = runner([python_bin, '-c', import_code], cwd=repo, timeout=60, env=env)
    if imported.returncode != 0:
        return False, f'import check failed: {(imported.stderr or imported.stdout).strip()[:200]}'
    return True, 'ok'


def failed_before(bot_root: Path, target: str) -> dict:
    """What is kept about the last failed update when it was to `target`, else {}. Only when the rollback failed too, it
    has `before`, the commit that the checkout has to go back to, and `install`, whether an install is still owed."""
    failed = read_json(bot_root / 'auto-update-failed.json', {})
    return failed if failed.get('commit') == target else {}


def update_once(
    repo: Path,
    *,
    lml_root: Path,
    bot_root: Path,
    dry_run: bool = False,
    skip_ci_check: bool = False,
    skip_install: bool = False,
    runner=run,
    python_bin: str = sys.executable,
    now=None,
) -> tuple[int, str]:
    branch = git(repo, 'rev-parse', '--abbrev-ref', 'HEAD')
    if branch.returncode != 0 or branch.stdout.strip() != 'main':
        return 0, f'skipped: branch is {branch.stdout.strip() or "unknown"}, not main'

    head = git(repo, 'rev-parse', 'HEAD').stdout.strip()
    broken = failed_before(bot_root, head)
    before = broken.get('before', head)

    def later(reason):
        """Puts the update off: a clean run, unless the checkout is still on a commit whose rollback failed."""
        return (1, f'{reason}; {broken["message"]}') if before != head else (0, reason)

    dirty = git(repo, 'status', '--porcelain', '--untracked-files=no')
    if dirty.returncode != 0 or dirty.stdout.strip():
        return later('skipped: checkout has uncommitted tracked changes')

    fetched = git(repo, 'fetch', '--quiet', 'origin', 'main')
    if fetched.returncode != 0:
        return later(f'skipped: git fetch failed ({fetched.stderr.strip()[:120]})')

    target = git(repo, 'rev-parse', 'origin/main').stdout.strip()
    if before == target:
        return 0, ''

    # Still a failed run while it is left alone, so that the user hears of it and no clean run in between hides it.
    tried_at = now or now_local()
    failed = failed_before(bot_root, target)
    if failed.get('tries', 0) >= FAILURES and timedelta(0) <= tried_at - dt(failed['at']) < RETRY:
        return 1, f'skipped: {failed["message"]}'

    if not skip_ci_check:
        try:
            ok, reason = ci_green(github_slug(repo), target, runner=runner)
        except (OSError, subprocess.TimeoutExpired) as exc:
            # `gh` is not installed or hangs. A failed run, so that the user hears that updates have stopped.
            return 1, f'could not read CI status ({exc})'
        if not ok:
            return later(f'waiting: {reason}')

    busy = call_busy(lml_root, bot_root, now=now)
    if busy:
        return later(f'deferred: {busy}')

    changed_res = git(repo, 'diff', '--name-only', f'{before}..{target}')
    changed = [line.strip() for line in changed_res.stdout.splitlines() if line.strip()]
    run_install = (not skip_install) and (needs_install(changed) or broken.get('install', False))

    if dry_run:
        note = f'would update {before[:10]} -> {target[:10]} ({len(changed)} files)'
        if run_install:
            note += ' and run mini/install.sh'
        return 0, note

    merged = git(repo, 'merge', '--ff-only', target)
    if merged.returncode != 0:
        return 1, f'fast-forward to {target[:10]} failed: {merged.stderr.strip()[:160]}'

    try:
        ok, detail = self_check(repo, python_bin=python_bin, runner=runner)
        if ok and run_install:
            inst = runner(['sh', str(repo / 'mini' / 'install.sh')], cwd=repo, timeout=120)
            if inst.returncode != 0:
                ok = False
                detail = f'mini/install.sh failed: {(inst.stderr or inst.stdout).strip()[:200]}'
    except Exception as exc:
        ok = False
        detail = f'{type(exc).__name__}: {str(exc)[:200]}'

    if not ok:
        kept = {'commit': target, 'tries': failed.get('tries', 0) + 1, 'at': tried_at.isoformat()}
        try:
            reset = git(repo, 'reset', '--hard', before)
        except subprocess.TimeoutExpired as exc:
            reset = subprocess.CompletedProcess(exc.cmd, 124, '', str(exc))
        if reset.returncode != 0:
            # The checkout is left on the broken commit: say so, rather than that it was rolled back.
            message = (f'rollback of {target[:10]} to {before[:10]} FAILED, checkout left at {target[:10]}: '
                       f'{(reset.stderr or reset.stdout).strip()[:160]}; update failed because {detail}')
            kept.update(before=before, install=run_install)
        else:
            if run_install:
                try:
                    runner(['sh', str(repo / 'mini' / 'install.sh')], cwd=repo, timeout=120)
                except Exception:
                    pass
            message = f'rolled back {target[:10]} -> {before[:10]}: {detail}'
        atomic_write(bot_root / 'auto-update-failed.json', {**kept, 'message': message})
        return 1, message

    (bot_root / 'auto-update-failed.json').unlink(missing_ok=True)
    msg = f'updated {before[:10]} -> {target[:10]}'
    if run_install:
        msg += ' (ran mini/install.sh)'
    return 0, msg


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description='Safe auto-updater for the mini checkout of Hereby.')
    parser.add_argument('--repo', type=Path, default=REPO)
    parser.add_argument('--dry-run', action='store_true')
    parser.add_argument('--skip-ci-check', action='store_true')
    parser.add_argument('--skip-install', action='store_true')
    args = parser.parse_args(argv)

    bot_root = Path(os.environ.get('MEETING_BOT_ROOT') or '~/.local/state/meeting-bot').expanduser()
    bot_root.mkdir(parents=True, exist_ok=True)
    lock_path = bot_root / 'auto-update.lock'
    with lock_path.open('w') as lock_file:
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        rc, message = update_once(
            args.repo.resolve(),
            lml_root=root_path(),
            bot_root=bot_root,
            dry_run=args.dry_run,
            skip_ci_check=args.skip_ci_check,
            skip_install=args.skip_install,
        )
        if message:
            stamp = now_local().strftime('%Y-%m-%d %H:%M:%S')
            print(f'{stamp} {message}', file=sys.stderr if rc else sys.stdout)
        return rc


if __name__ == '__main__':
    raise SystemExit(main())
