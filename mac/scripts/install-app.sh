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
# files and agents to the new names while Hereby is stopped.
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

# The new bundle waits beside the old one and is renamed into place. Copying over the binary of a running recorder
# rewrites pages it has mapped, and the kernel kills it for an invalid signature.
mkdir -p "$(dirname "$app_dir")"
staging="$(mktemp -d "$(dirname "$app_dir")/.hereby-build.XXXXXX")"
stopped=0
restart() {
    [[ $stopped == 1 ]] || return 0
    stopped=0
    "$launchctl_bin" bootstrap "$domain" "$plist"
    "$launchctl_bin" kickstart "$domain/$label" 2>/dev/null || true
}
# A failure between stop and restart must not leave Hereby down.
finish() { rm -rf "$staging"; restart || printf 'Hereby not restarted. Run: launchctl bootstrap %s "%s"\n' "$domain" "$plist" >&2; }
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
[[ -e "$app_dir" ]] && mv "$app_dir" "$staging/old.app"
[[ -d "$legacy_app" && ! -L "$legacy_app" ]] && mv "$legacy_app" "$staging/legacy.app"
mv "$staging/new.app" "$app_dir"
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
        ;;
esac
# A Hereby still running here runs from somewhere else, so its files stay where they are.
if [[ -z "$(job_field pid)" ]]; then bash "$migrate"; else printf 'Hereby runs from elsewhere, so its files were not moved.\n'; fi
if [[ $managed == 1 ]]; then
    restart
    for _ in $(seq 1 100); do [[ -n "$(job_field pid)" ]] && break; sleep 0.1; done
    [[ -n "$(job_field pid)" ]] || { printf 'Hereby did not start.\n' >&2; exit 1; }
    printf 'Hereby running as pid %s\n' "$(job_field pid)"
fi
printf '%s\n' "$app_dir"
