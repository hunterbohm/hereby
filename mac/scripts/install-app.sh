#!/bin/bash
# Installs an assembled, signed app bundle and restarts Hereby.
# Usage: install-app.sh [--force] [--new-bundle-id] APP
#        install-app.sh --check-only [--force] [--new-bundle-id] INFO_PLIST
# build-app.sh runs it after a source build; a signed release carries it in Contents/Resources/scripts, and the in-app
# updater runs that copy on the downloaded, checked bundle. --check-only runs only the refusals, against the Info.plist
# the new build will have, so build-app.sh refuses before it spends minutes building.
# Installing never cuts off a recording: it refuses while a session is active or paused (unless --force),
# stops Hereby through launchd so it closes its session, and swaps the bundle only after it has exited.
# A build whose bundle id differs from the installed app's refuses unless --new-bundle-id is given: macOS keys the
# microphone and system audio permissions to the bundle id, so Hereby would run without them.
# It installs Hereby.app. An install from before the rename (LiveMeetingListener.app, whose updater passes that path as
# LML_APP_DESTINATION) is replaced by Hereby.app, and migrate-names.sh, beside this script or in the new app, moves its
# files and agents to the new names while Hereby is stopped. It then installs the app's mic helper and restarts it.
# If the new app does not start, or any step after the old bundle moves aside fails, the previous app, agent and mic
# helper are put back and Hereby restarted.
set -euo pipefail
umask 077
force=0
new_bundle_id=0
check_only=0
new_app=""
usage() { printf 'usage: install-app.sh [--check-only] [--force] [--new-bundle-id] APP|INFO_PLIST\n' >&2; exit 2; }
for argument in "$@"; do
    case "$argument" in
        --force) force=1 ;;
        --new-bundle-id) new_bundle_id=1 ;;
        --check-only) check_only=1 ;;
        -*) usage ;;
        *) [[ -z "$new_app" ]] || usage; new_app="$argument" ;;
    esac
done
[[ -n "$new_app" ]] || usage
if [[ $check_only == 1 ]]; then new_info="$new_app"; else new_info="$new_app/Contents/Info.plist"; fi
if [[ ! -f "$new_info" ]]; then printf 'No app at %s.\n' "$new_app" >&2; exit 1; fi
destination="${LML_APP_DESTINATION:-$HOME/Applications/Hereby.app}"
case "$destination" in
    */LiveMeetingListener.app) app_dir="${destination%/*}/Hereby.app" ;;
    *) app_dir="$destination" ;;
esac
legacy_app="${app_dir%/*}/LiveMeetingListener.app"
launchctl_bin="${LML_LAUNCHCTL:-launchctl}"
label=sh.hereby.recorder
domain="gui/$(id -u)"
support="$HOME/Library/Application Support"
plist="$HOME/Library/LaunchAgents/$label.plist"
# The app this one replaces: Hereby.app, or LiveMeetingListener.app from before the rename.
installed_app="$app_dir"
[[ -d "$app_dir" || ! -d "$legacy_app" || -L "$legacy_app" ]] || installed_app="$legacy_app"
installed_bin="${LML_BIN:-}"
for name in hereby lml; do
    [[ -z "$installed_bin" && -x "$installed_app/Contents/MacOS/$name" ]] && installed_bin="$installed_app/Contents/MacOS/$name"
done
script_dir="$(cd "$(dirname "$0")" && pwd)"
# The updater runs a copy of this script alone, so the new app carries the migration.
migrate="$script_dir/migrate-names.sh"
[[ -f "$migrate" ]] || migrate="$new_app/Contents/Resources/scripts/migrate-names.sh"
if [[ ! -f "$migrate" ]]; then printf 'Not installing: no migrate-names.sh beside this script or in %s.\n' "$new_app" >&2; exit 1; fi

# Nothing has been stopped or changed yet. A changed identity needs the person at the Mac to allow the permissions again.
if [[ $new_bundle_id == 0 && -f "$installed_app/Contents/Info.plist" ]]; then
    installed_id="$(plutil -extract CFBundleIdentifier raw -o - "$installed_app/Contents/Info.plist" 2>/dev/null || true)"
    new_id="$(plutil -extract CFBundleIdentifier raw -o - "$new_info")"
    if [[ "$installed_id" != "$new_id" ]]; then
        printf 'Not installing: this build changes the app identity from "%s" to "%s".\n' "${installed_id:-unknown}" "$new_id" >&2
        printf 'macOS will ask again for microphone and system audio access, and Hereby runs without them until you allow them.\n' >&2
        printf 'Run it again with --new-bundle-id when you are at the Mac, and allow the permissions.\nNothing was stopped or changed.\n' >&2
        exit 1
    fi
fi

job_field() { "$launchctl_bin" print "$domain/$label" 2>/dev/null | sed -n "s/^[[:space:]]*$1 = //p" | head -1; }

# Only a job that runs this bundle, or the one it replaces, needs stopping; a build to another destination leaves
# Hereby alone.
managed=0
case "$(job_field program)" in
    "$app_dir/Contents/MacOS/"*|"$legacy_app/Contents/MacOS/"*) managed=1 ;;
esac

busy_reason() {
    [[ $managed == 1 && -n "$(job_field pid)" ]] || return 0
    [[ -n "$installed_bin" ]] || return 0
    local line state root
    if ! line="$("$installed_bin" status 2>/dev/null)"; then printf 'the status command failed'; return 0; fi
    state="$(awk '{print $2}' <<<"$line")"
    case "$state" in
        active|stale) printf 'a session is %s (%s)' "$state" "$line"; return 0 ;;
    esac
    for root in "$support/Hereby" "$support/LiveMeetingListener"; do
        [[ -e "$root/pause.json" ]] && { printf 'recording is paused for the current meeting (%s)' "$root/pause.json"; return 0; }
    done
    return 0
}
refuse_if_busy() {
    local reason; reason="$(busy_reason)"
    [[ -z "$reason" || $force == 1 ]] && return 0
    printf 'Not installing: %s.\nStopping Hereby now would cut that recording. Wait for the meeting to end, or rerun with --force.\n' "$reason" >&2
    exit 3
}
refuse_if_busy
bash "$migrate" --check
[[ $check_only == 1 ]] && exit 0

# The new bundle waits beside the old one and is renamed into place. Copying over the binary of a running Hereby
# rewrites pages it has mapped, and the kernel kills it for an invalid signature.
mkdir -p "$(dirname "$app_dir")"
staging="$(mktemp -d "$(dirname "$app_dir")/.hereby-build.XXXXXX")"
mic_label="$label.mic"
mic="$support/Hereby/bin/hereby-mic"
stopped=0
# What has changed so far, so a failure undoes exactly that: the old bundles moved aside, the new one moved in, the
# agent's program rewritten, the mic helper replaced. ok marks the install done.
moved_old=0 moved_legacy=0 swapped=0 plist_changed=0 mic_replaced=0 started_new=0 ok=0
restart() {
    [[ $stopped == 1 ]] || return 0
    stopped=0
    "$launchctl_bin" bootstrap "$domain" "$plist"
    "$launchctl_bin" kickstart "$domain/$label" 2>/dev/null || true
}
restart_mic() {
    "$launchctl_bin" print "$domain/$mic_label" >/dev/null 2>&1 || return 0
    "$launchctl_bin" kickstart -k "$domain/$mic_label"
}
# Runs with errexit off (it is called as a condition), so every step checks itself.
roll_back() {
    [[ $moved_old == 1 || $moved_legacy == 1 || $swapped == 1 || $plist_changed == 1 || $mic_replaced == 1 ]] || return 0
    printf 'Putting the previous Hereby back.\n' >&2
    # A new app that loaded but never ran is unloaded, so restart can load the previous one.
    if [[ $started_new == 1 && $stopped == 0 ]]; then
        "$launchctl_bin" print "$domain/$label" >/dev/null 2>&1 && { "$launchctl_bin" bootout "$domain/$label" 2>/dev/null || true; }
        stopped=1
    fi
    if [[ $swapped == 1 ]]; then mv "$app_dir" "$staging/failed.app" || return 1; fi
    if [[ $moved_old == 1 ]]; then mv "$staging/old.app" "$app_dir" || return 1; fi
    if [[ $moved_legacy == 1 ]]; then mv "$staging/legacy.app" "$legacy_app" || return 1; fi
    # Only the program goes back: migrate-names.sh may have moved the log folders the old plist names.
    if [[ $plist_changed == 1 ]]; then
        cp "$plist" "$staging/restore.plist" &&
            plutil -remove ProgramArguments.0 "$staging/restore.plist" &&
            plutil -insert ProgramArguments.0 -string "$program" "$staging/restore.plist" &&
            mv "$staging/restore.plist" "$plist" || return 1
    fi
    if [[ $mic_replaced == 1 ]]; then
        install -m 700 "$staging/old-mic" "$mic" || return 1
        restart_mic 2>/dev/null || true
    fi
}
# A failure between stop and restart must not leave Hereby down, nor a new app that does not start in place of one that did.
finish() {
    local kept=0
    if [[ $ok == 0 ]] && ! roll_back; then
        kept=1
        printf 'Could not put the previous Hereby back; its bundle and agent are in %s.\n' "$staging" >&2
    fi
    restart || printf 'Hereby not restarted. Run: launchctl bootstrap %s "%s"\n' "$domain" "$plist" >&2
    [[ $kept == 1 ]] || rm -rf "$staging"
}
trap finish EXIT
mv "$new_app" "$staging/new.app"
[[ "$migrate" == "$new_app/"* ]] && migrate="$staging/new.app/${migrate#"$new_app/"}"

if [[ $managed == 1 ]]; then
    old_pid="$(job_field pid)"
    if [[ -n "$old_pid" ]]; then
        # bootout sends SIGTERM and waits for the exit, so Hereby closes its session first. Unlike
        # kill, it also stops launchd's KeepAlive from relaunching the old binary mid-swap.
        started=$SECONDS
        stopped=1
        "$launchctl_bin" bootout "$domain/$label"
        for _ in $(seq 1 600); do kill -0 "$old_pid" 2>/dev/null || break; sleep 0.1; done
        if kill -0 "$old_pid" 2>/dev/null; then printf 'Hereby (pid %s) did not exit; bundle not replaced.\n' "$old_pid" >&2; exit 1; fi
        printf 'Hereby exited after %ss\n' "$((SECONDS - started))"
    fi
fi
if [[ -e "$app_dir" ]]; then mv "$app_dir" "$staging/old.app"; moved_old=1; fi
if [[ -d "$legacy_app" && ! -L "$legacy_app" ]]; then mv "$legacy_app" "$staging/legacy.app"; moved_legacy=1; fi
mv "$staging/new.app" "$app_dir"
swapped=1
[[ "$migrate" == "$staging/new.app/"* ]] && migrate="$app_dir/${migrate#"$staging/new.app/"}"
# The agent runs the app's executable by path, which the rename changes, so it is pointed at the new one before
# anything can restart it.
program="$(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null || true)"
executable="$(plutil -extract CFBundleExecutable raw -o - "$app_dir/Contents/Info.plist" 2>/dev/null || echo hereby)"
case "$program" in
    "$app_dir/Contents/MacOS/$executable") ;;
    "$app_dir/Contents/MacOS/"*|"$legacy_app/Contents/MacOS/"*)
        cp "$plist" "$staging/agent.plist"
        plutil -remove ProgramArguments.0 "$staging/agent.plist"
        plutil -insert ProgramArguments.0 -string "$app_dir/Contents/MacOS/$executable" "$staging/agent.plist"
        mv "$staging/agent.plist" "$plist"
        plist_changed=1
        ;;
esac
# A Hereby still running here runs from somewhere else, so its files, and the mic helper, stay where they are.
if [[ -z "$(job_field pid)" ]]; then
    bash "$migrate"
    # The mic helper runs on its own, so an update replaces it here; the copy makes a new file, leaving the running one's
    # pages alone until the restart.
    if [[ -x "$app_dir/Contents/Helpers/hereby-mic" ]]; then
        mkdir -p "$support/Hereby/bin"
        if [[ -f "$mic" ]]; then cp -p "$mic" "$staging/old-mic"; mic_replaced=1; fi
        install -m 700 "$app_dir/Contents/Helpers/hereby-mic" "$mic"
        restart_mic
    fi
else
    printf 'Hereby runs from elsewhere, so its files and mic helper were not changed.\n'
fi
if [[ $managed == 1 ]]; then
    started_new=$stopped
    restart
    new_pid=""
    # Ten seconds for the real launchctl. The tests' stub answers at once, so waiting on it only burns CI time.
    tries=100
    [[ -z "${LML_LAUNCHCTL:-}" ]] || tries=3
    for _ in $(seq 1 "$tries"); do new_pid="$(job_field pid)"; [[ -n "$new_pid" ]] && break; sleep 0.1; done
    [[ -n "$new_pid" ]] || { printf 'Hereby did not start.\n' >&2; exit 1; }
    # Confirm the new process stays up past immediate launch crashes (dyld, bad signature, init failure).
    [[ -n "${LML_LAUNCHCTL:-}" ]] || sleep 1
    [[ "$(job_field pid)" == "$new_pid" ]] || { printf 'Hereby exited immediately after starting.\n' >&2; exit 1; }
    printf 'Hereby running as pid %s\n' "$new_pid"
fi
ok=1
printf '%s\n' "$app_dir"
