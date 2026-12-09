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
for command in live-meeting-forget live-meeting-receive live-meeting-done live-meeting-sync-status live-meeting-ask live-meeting-quick live-meeting-phone live-meeting-phone-answer live-meeting-phone-sync meeting-bot hereby-cli; do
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

# Copies mini/SOURCE to ~/.hermes/scripts/SCRIPT and points Hermes job NAME at it, editing the job when it exists and
# creating it otherwise. Hermes refuses a cron script that resolves outside ~/.hermes/scripts, so this is a copy, not a
# link; removing first keeps cp from writing through an old symlink. A PROMPT makes it an agent job; OPTIONs follow.
install_cron() {
    cron_name=$1 cron_script=$2 cron_source=$3 cron_schedule=$4 cron_prompt=$5
    shift 5
    cron_target=$HOME/.hermes/scripts/$cron_script
    if [ -L "$cron_target" ] || ! cmp -s "$mini/$cron_source" "$cron_target"; then
        run rm -f "$cron_target"
        run cp "$mini/$cron_source" "$cron_target"
    fi
    run chmod +x "$cron_target"
    cron_state=$(hermes_python -c "from cron.jobs import resolve_job_ref; print(\"present\" if resolve_job_ref(\"$cron_name\") else \"absent\")")
    case $cron_state in
        present)
            if [ -n "$cron_prompt" ]; then
                run hermes cron edit "$cron_name" --schedule "$cron_schedule" --script "$cron_script" "$@" \
                    --agent --prompt "$cron_prompt"
            else
                run hermes cron edit "$cron_name" --schedule "$cron_schedule" --script "$cron_script" "$@"
            fi ;;
        absent)
            if [ -n "$cron_prompt" ]; then
                run hermes cron create --name "$cron_name" --script "$cron_script" "$@" "$cron_schedule" "$cron_prompt"
            else
                run hermes cron create --name "$cron_name" --script "$cron_script" "$@" "$cron_schedule"
            fi ;;
        *)
            echo "Unexpected Hermes job lookup output: $cron_state" >&2
            exit 1 ;;
    esac
}

# The notetaker's tick: starts a bot a minute before a call the user picked, watches it, and files the call. Its output
# is delivered to the user (iMessage through photon, or HEREBY_BOT_DELIVER=local), so it prints only when something
# needs them. A script failure is not delivered (every minute).
# A cron expression, not 'every 1m'. Hermes's scheduler looks for due jobs once a minute, at the same second each time.
# An 'every 1m' job is due 60 seconds after its last run finished, which is just after that look, so it ran every 2
# minutes. A '* * * * *' job is due at the next whole minute after its last run finished, so it runs every minute as long
# as each run ends before that minute: the tick returns at once and leaves the slow work to `meeting-bot follow`.
install_cron meeting-bot-tick meeting-bot-tick.sh hermes-meeting-bot-tick.sh '* * * * *' '' \
    --no-agent --deliver "${HEREBY_BOT_DELIVER:-photon}" --failure-deliver local

# Safe checkout auto-updater: fast-forwards to green origin/main when no call or bot is active.
install_cron hereby-auto-update hereby-auto-update.sh hermes-hereby-auto-update.sh '*/5 * * * *' '' \
    --no-agent --deliver local --failure-deliver local

# iPhone sync: collects iPhone recordings from Hereby Relay and pushes changed briefs and filed meetings every 5 minutes.
install_cron hereby-phone-sync hereby-phone-sync.sh hermes-phone-sync.sh '*/5 * * * *' '' \
    --no-agent --deliver local --failure-deliver local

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

# Meeting processing files each capture through the user's meeting-processing skill. It is opt-in: without that skill's
# watcher script there is nothing for the hourly agent job to run, so the job is left out.
processing_script="${HEREBY_PROCESSING_SCRIPT:-$HOME/command-center/skills/custom-skills/meeting-processing/scripts/listener-watch.sh}"
if [ -x "$processing_script" ]; then
    install_cron "$job" listener-watch.sh hermes-listener-watch.sh 'every 60m' "$prompt" \
        --skill meeting-processing --deliver local
    run hermes_python -c "import json, sys; from tools.cronjob_tools import cronjob; result = json.loads(cronjob(action=\"update\", job_id=\"$job\", enabled_toolsets=[\"terminal\", \"file\", \"skills\"])); sys.exit(0 if result.get(\"success\") else result.get(\"error\", \"update failed\"))"
else
    stale_state=$(hermes_python -c "from cron.jobs import resolve_job_ref; print(\"present\" if resolve_job_ref(\"$job\") else \"absent\")")
    if [ "$stale_state" = present ]; then
        run hermes cron remove "$job"
    fi
    if [ -e "$HOME/.hermes/scripts/listener-watch.sh" ] || [ -L "$HOME/.hermes/scripts/listener-watch.sh" ]; then
        run rm -f "$HOME/.hermes/scripts/listener-watch.sh"
    fi
    echo "Skipped $job: no meeting-processing watcher at $processing_script (set HEREBY_PROCESSING_SCRIPT to use one)."
fi
