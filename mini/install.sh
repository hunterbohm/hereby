#!/bin/sh
set -eu

mini=$(cd "$(dirname "$0")" && pwd -P)
job=listener-meeting-processing
prompt='A meeting ended, or the hourly check found one waiting. Run the meeting-processing skill now. The script output lists what is not filed yet: "listener" captures (check_listener.py, the primary source) and "granola" notes (check_granola.py, the fallback). Process each meeting once, oldest first, through every step of the skill. When a meeting has both a listener capture and a Granola note, file the listener capture; the other then counts as a duplicate. A meeting is finished only when its watcher'\''s --mark prints "processed": true; a refusal names the step you skipped: do that step, then mark again. After each mark, list both watchers again. You are done only when both print []. Report every --mark output verbatim. Never say a meeting is processed without the gate'\''s "processed": true.'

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

hermes_python() {
    (
        eval "$(grep -E '^export (HERMES_HOME|VIRTUAL_ENV|PYTHONPATH)=' "$(command -v hermes)")"
        exec "$VIRTUAL_ENV/bin/python" "$@"
    )
}

run mkdir -p "$HOME/.local/bin" "$HOME/.hermes/scripts"
for command in live-meeting-forget live-meeting-receive live-meeting-done live-meeting-sync-status live-meeting-ask live-meeting-quick live-meeting-phone live-meeting-phone-answer live-meeting-phone-sync meeting-bot; do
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

# Hermes refuses a cron script that resolves outside ~/.hermes/scripts, so this is a copy, not a link.
# Removing first keeps cp from writing through an old symlink into command-center.
watch=$HOME/.hermes/scripts/listener-watch.sh
if [ -L "$watch" ] || ! cmp -s "$mini/hermes-listener-watch.sh" "$watch"; then
    run rm -f "$watch"
    run cp "$mini/hermes-listener-watch.sh" "$watch"
fi

# The notetaker's tick: starts a bot a minute before a call the user picked, watches it, and files the call. Its output
# is texted to the user, so it prints only when something needs them. A script failure is not texted (every minute).
tick=$HOME/.hermes/scripts/meeting-bot-tick.sh
if [ -L "$tick" ] || ! cmp -s "$mini/hermes-meeting-bot-tick.sh" "$tick"; then
    run rm -f "$tick"
    run cp "$mini/hermes-meeting-bot-tick.sh" "$tick"
fi
run chmod +x "$tick"
tick_job=meeting-bot-tick
# A cron expression, not 'every 1m'. Hermes's scheduler looks for due jobs once a minute, at the same second each time.
# An 'every 1m' job is due 60 seconds after its last run finished, which is just after that look, so it ran every 2
# minutes. A '* * * * *' job is due at the next whole minute after its last run finished, so it runs every minute as long
# as each run ends before that minute: the tick returns at once and leaves the slow work to `meeting-bot follow`.
tick_schedule='* * * * *'
tick_state=$(hermes_python -c "from cron.jobs import resolve_job_ref; print(\"present\" if resolve_job_ref(\"$tick_job\") else \"absent\")")
case $tick_state in
    present)
        run hermes cron edit "$tick_job" --schedule "$tick_schedule" --script meeting-bot-tick.sh --no-agent \
            --deliver photon --failure-deliver local ;;
    absent)
        run hermes cron create --name "$tick_job" --script meeting-bot-tick.sh --no-agent \
            --deliver photon --failure-deliver local "$tick_schedule" ;;
    *)
        echo "Unexpected Hermes job lookup output: $tick_state" >&2
        exit 1 ;;
esac

# Safe checkout auto-updater: fast-forwards to green origin/main when no call or bot is active.
updater=$HOME/.hermes/scripts/hereby-auto-update.sh
if [ -L "$updater" ] || ! cmp -s "$mini/hermes-hereby-auto-update.sh" "$updater"; then
    run rm -f "$updater"
    run cp "$mini/hermes-hereby-auto-update.sh" "$updater"
fi
run chmod +x "$updater"
updater_job=hereby-auto-update
updater_schedule='*/5 * * * *'
updater_state=$(hermes_python -c "from cron.jobs import resolve_job_ref; print(\"present\" if resolve_job_ref(\"$updater_job\") else \"absent\")")
case $updater_state in
    present)
        run hermes cron edit "$updater_job" --schedule "$updater_schedule" --script hereby-auto-update.sh --no-agent \
            --deliver local --failure-deliver local ;;
    absent)
        run hermes cron create --name "$updater_job" --script hereby-auto-update.sh --no-agent \
            --deliver local --failure-deliver local "$updater_schedule" ;;
    *)
        echo "Unexpected Hermes job lookup output: $updater_state" >&2
        exit 1 ;;
esac

# iPhone feed & meeting sync: pushes changed briefs and filed meetings to Hereby Relay every 5 minutes.
phone_sync=$HOME/.hermes/scripts/hereby-phone-sync.sh
if [ -L "$phone_sync" ] || ! cmp -s "$mini/hermes-phone-sync.sh" "$phone_sync"; then
    run rm -f "$phone_sync"
    run cp "$mini/hermes-phone-sync.sh" "$phone_sync"
fi
run chmod +x "$phone_sync"
phone_sync_job=hereby-phone-sync
phone_sync_schedule='*/5 * * * *'
phone_sync_state=$(hermes_python -c "from cron.jobs import resolve_job_ref; print(\"present\" if resolve_job_ref(\"$phone_sync_job\") else \"absent\")")
case $phone_sync_state in
    present)
        run hermes cron edit "$phone_sync_job" --schedule "$phone_sync_schedule" --script hereby-phone-sync.sh --no-agent \
            --deliver local --failure-deliver local ;;
    absent)
        run hermes cron create --name "$phone_sync_job" --script hereby-phone-sync.sh --no-agent \
            --deliver local --failure-deliver local "$phone_sync_schedule" ;;
    *)
        echo "Unexpected Hermes job lookup output: $phone_sync_state" >&2
        exit 1 ;;
esac

# iPhone ask answerer: keeps `hereby phone answer --run live-meeting-phone` running via launchd on macOS.
phone_label=sh.hereby.phone-answer
phone_plist="$HOME/Library/LaunchAgents/$phone_label.plist"
launchctl_bin=${LML_LAUNCHCTL:-}
if [ -z "$launchctl_bin" ] && [ "$(uname -s)" = Darwin ]; then
    launchctl_bin=$(command -v launchctl || true)
fi
if [ -n "$launchctl_bin" ]; then
    run mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs/Hereby"
    run chmod 700 "$HOME/Library/Logs/Hereby"
    run hermes_python - "$phone_label" "$phone_plist" "$HOME" <<'PY'
import os, plistlib, sys
from pathlib import Path
label, plist_path, home = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
logs = home / 'Library' / 'Logs' / 'Hereby'
data = {
    'Label': label,
    'ProgramArguments': [str(home / '.local' / 'bin' / 'live-meeting-phone-answer')],
    'RunAtLoad': True,
    'KeepAlive': True,
    'ThrottleInterval': 30,
    'StandardOutPath': str(logs / 'phone-answer.out.log'),
    'StandardErrorPath': str(logs / 'phone-answer.err.log'),
}
env_vars = {k: os.environ[k] for k in ('HEREBY_RELAY_URL', 'HEREBY_BIN', 'HEREBY_REVIEW_REPO', 'HEREBY_PHONE_ENV')
            if os.environ.get(k)}
if env_vars:
    data['EnvironmentVariables'] = env_vars
tmp = plist_path.with_suffix('.plist.tmp')
tmp.write_bytes(plistlib.dumps(data))
os.chmod(tmp, 0o600)
os.replace(tmp, plist_path)
PY
    if [ "$dry_run" = 1 ]; then
        run "$launchctl_bin" bootout "gui/$(id -u)/$phone_label"
        run "$launchctl_bin" bootstrap "gui/$(id -u)" "$phone_plist"
    else
        "$launchctl_bin" bootout "gui/$(id -u)/$phone_label" 2>/dev/null || true
        "$launchctl_bin" bootstrap "gui/$(id -u)" "$phone_plist"
    fi
fi

state=$(hermes_python -c "from cron.jobs import resolve_job_ref; print(\"present\" if resolve_job_ref(\"$job\") else \"absent\")")
case $state in
    present)
        run hermes cron edit "$job" --schedule 'every 60m' --prompt "$prompt" --skill meeting-processing \
            --script listener-watch.sh --agent --deliver local ;;
    absent)
        run hermes cron create --name "$job" --skill meeting-processing --script listener-watch.sh \
            --deliver local 'every 60m' "$prompt" ;;
    *)
        echo "Unexpected Hermes job lookup output: $state" >&2
        exit 1 ;;
esac
run hermes_python -c "import json, sys; from tools.cronjob_tools import cronjob; result = json.loads(cronjob(action=\"update\", job_id=\"$job\", enabled_toolsets=[\"terminal\", \"file\", \"skills\"])); sys.exit(0 if result.get(\"success\") else result.get(\"error\", \"update failed\"))"
