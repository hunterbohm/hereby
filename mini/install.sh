#!/bin/sh
# Installs Hereby's helpers on the machine that receives meetings: links the commands and the Hermes skills, then
# schedules Hereby's timed jobs with the machine's own scheduler (launchd on macOS, the user's crontab elsewhere) and
# pauses the Hermes cron jobs that did that work before. Safe to run again; the updater runs it after an update that
# changes it. `--dry-run` prints what it would do and changes nothing.
set -eu

mini=$(cd "$(dirname "$0")" && pwd -P)

dry_run=0
case ${1-} in
    --dry-run) dry_run=1 ;;
    '') ;;
    *) echo "usage: $0 [--dry-run]" >&2; exit 2 ;;
esac

run() {
    if [ "$dry_run" = 1 ]; then
        for arg; do printf "'%s' " "$arg"; done
        echo
    else
        "$@"
    fi
}

# The helpers need Python 3.11 (tomllib). The jobs are scheduled with the one found here, by its full path, because
# launchd and cron start them with the system Python first on PATH.
python_bin=${HEREBY_PYTHON:-}
if [ -z "$python_bin" ]; then
    for candidate in /opt/homebrew/bin/python3 /usr/local/bin/python3 "$(command -v python3 || true)"; do
        if [ -n "$candidate" ] && [ -x "$candidate" ] &&
            "$candidate" -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
            python_bin=$candidate
            break
        fi
    done
fi
if [ -z "$python_bin" ]; then
    echo "Hereby's helpers need Python 3.11 or newer, and none was found." >&2
    exit 1
fi

run mkdir -p "$HOME/.local/bin"
for command in live-meeting-forget live-meeting-receive live-meeting-done live-meeting-sync-status live-meeting-ask live-meeting-quick live-meeting-phone live-meeting-phone-answer live-meeting-phone-sync meeting-bot hereby-cli hereby-job; do
    if [ -e "$mini/$command" ]; then
        run chmod +x "$mini/$command"
    fi
    run ln -sfn "$mini/$command" "$HOME/.local/bin/$command"
done

# Hermes skills that drive these commands: live-meeting answers questions about a call, meeting-bot runs the notetaker.
run mkdir -p "$HOME/.hermes/skills"
for skill in live-meeting meeting-bot; do
    run ln -sfn "${mini%/mini}/hermes/skills/$skill" "$HOME/.hermes/skills/$skill"
done

# The timed jobs (mini/hereby_jobs.py lists them): each one this machine is set up for gets a scheduler entry, an entry
# for one it is not set up for is removed, and only then are the old Hermes cron jobs paused.
HEREBY_PYTHON=$python_bin
export HEREBY_PYTHON
if [ "$dry_run" = 1 ]; then
    "$python_bin" "$mini/hereby-job" install --dry-run
else
    "$python_bin" "$mini/hereby-job" install
fi
