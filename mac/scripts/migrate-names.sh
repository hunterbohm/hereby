#!/bin/bash
# Usage: migrate-names.sh [--check]
# Moves an install from before the rename to Hereby's names. Hereby's files leave "LiveMeetingListener":
#   ~/Library/Application Support/LiveMeetingListener(-test)  ->  ~/Library/Application Support/Hereby(-test)
#   ~/Library/Logs/LiveMeetingListener                         ->  ~/Library/Logs/Hereby
#   <data>/bin/lml-mic, <data>/bin/lml-import                  ->  <data>/bin/hereby-mic, <data>/bin/hereby-import
# and Hereby's LaunchAgents (sh.hereby.*) are rewritten to run and log there. Their labels and the app's bundle id stay,
# because macOS keys the microphone, system audio and screen grants to the bundle id.
# install-app.sh runs it once Hereby has stopped and Hereby.app is in place; install.sh and import/scripts/install.sh
# run it first. It refuses while Hereby runs or while LiveMeetingListener.app is still installed, and it never merges
# two data folders. --check runs only the refusals that do not depend on Hereby being stopped. Running it again changes
# nothing.
# Every step leaves an install that runs. A loaded agent is unloaded before its files move and loaded again after, even
# when a step fails. The old data folder becomes a link to the new one and stays: the update job of a release from before
# the rename writes its status through it. The helpers and the logs keep their old names, as a hard link and a link,
# until every agent runs from the new ones.
set -euo pipefail
umask 077
check=0
case "${1:-}" in
    --check) check=1 ;;
    "") ;;
    *) printf 'usage: migrate-names.sh [--check]\n' >&2; exit 2 ;;
esac
launchctl_bin="${LML_LAUNCHCTL:-launchctl}"
domain="gui/$(id -u)"
support="$HOME/Library/Application Support"
logs="$HOME/Library/Logs"
agents="$HOME/Library/LaunchAgents"
legacy_app="$(dirname "${LML_APP_DESTINATION:-$HOME/Applications/Hereby.app}")/LiveMeetingListener.app"
# Old and new text in the agents' plists. The first pair comes before the general data folder pair it overlaps.
renames=(
    "/Library/Application Support/LiveMeetingListener/bin/lml-|/Library/Application Support/Hereby/bin/hereby-"
    "/Library/Application Support/LiveMeetingListener/|/Library/Application Support/Hereby/"
    "/Library/Application Support/LiveMeetingListener<|/Library/Application Support/Hereby<"
    "/Library/Application Support/LiveMeetingListener-test/|/Library/Application Support/Hereby-test/"
    "/Library/Logs/LiveMeetingListener/|/Library/Logs/Hereby/"
    "/Library/Logs/LiveMeetingListener<|/Library/Logs/Hereby<"
    "/LiveMeetingListener.app/Contents/MacOS/lml<|/Hereby.app/Contents/MacOS/hereby<"
)

loaded() { "$launchctl_bin" print "$domain/$1" >/dev/null 2>&1; }
# Output is read whole: under pipefail, grep -q closing the pipe early would make a match look like a failure.
running() { local out; out="$("$launchctl_bin" print "$domain/$1" 2>/dev/null)" && grep -Eq '^[[:space:]]*pid = [0-9]+' <<<"$out"; }
# A folder still to move: anything at the old path except the link this script leaves.
pending() { [[ -e "$1" || -L "$1" ]] && ! [[ -L "$1" && "$(readlink "$1")" == "$(basename "$2")" ]]; }
xml_of() { plutil -convert xml1 -o - "$1"; }
needs_rewrite() {
    [[ "$(xml_of "$1")" == *LiveMeetingListener* ]] && return 0
    case "$(basename "$1")" in
        sh.hereby.recorder*) ! plutil -extract AssociatedBundleIdentifiers raw -o - "$1" >/dev/null 2>&1 ;;
        *) return 1 ;;
    esac
}

plists=()
for plist in "$agents"/sh.hereby.*.plist; do
    [[ -f "$plist" ]] && needs_rewrite "$plist" && plists+=("$plist")
done
moves=()
for pair in "$support/LiveMeetingListener|$support/Hereby" "$support/LiveMeetingListener-test|$support/Hereby-test" \
            "$logs/LiveMeetingListener|$logs/Hereby"; do
    pending "${pair%|*}" "${pair#*|}" && moves+=("$pair")
done
data_old="$support/LiveMeetingListener" data_new="$support/Hereby"
if pending "$data_old" "$data_new" && [[ -e "$data_new" || -L "$data_new" ]]; then
    printf 'Not moving Hereby'"'"'s data: both "%s" and "%s" exist, and they are never merged.\n' "$data_old" "$data_new" >&2
    printf 'Keep the one with your meetings in it (its sessions folder), move the other away, and run this again. Nothing was changed.\n' >&2
    exit 1
fi
[[ $check == 1 ]] && exit 0
helpers=()
for name in mic import; do
    for folder in "$data_old" "$data_new"; do
        if [[ -f "$folder/bin/lml-$name" && ! -L "$folder" ]]; then helpers+=("$name"); break; fi
    done
done
leftovers=0
{ [[ -L "$logs/LiveMeetingListener" ]] || [[ -L "$legacy_app" ]]; } && leftovers=1
if [[ ${#plists[@]} -eq 0 && ${#moves[@]} -eq 0 && ${#helpers[@]} -eq 0 && $leftovers == 0 ]]; then
    printf 'Hereby already uses its own names; nothing to move.\n'
    exit 0
fi
if [[ -d "$legacy_app" && ! -L "$legacy_app" ]]; then
    printf 'Not moving Hereby'"'"'s files: %s is still installed.\n' "$legacy_app" >&2
    printf 'Update Hereby from its panel, or run mac/scripts/build-app.sh, which installs Hereby.app in its place. Nothing was changed.\n' >&2
    exit 1
fi
if running sh.hereby.recorder; then
    printf 'Not moving Hereby'"'"'s files while it runs. Update it from its panel, or stop it when no meeting is on with\n' >&2
    printf '  launchctl bootout %s/sh.hereby.recorder\nand run this again. Nothing was changed.\n' "$domain" >&2
    exit 3
fi

reload=()
# Rewritten plists are written here first: launchd would load a stray file left in LaunchAgents.
scratch="$(mktemp -d "${TMPDIR:-/tmp}/hereby-migrate.XXXXXX")"
load_again() {
    local label
    for label in ${reload[@]+"${reload[@]}"}; do
        loaded "$label" && continue
        "$launchctl_bin" bootstrap "$domain" "$agents/$label.plist" ||
            printf 'Could not load %s again. Run: launchctl bootstrap %s "%s"\n' "$label" "$domain" "$agents/$label.plist" >&2
    done
    reload=()
}
trap 'load_again; rm -rf "$scratch"' EXIT

for plist in ${plists[@]+"${plists[@]}"}; do
    label="$(basename "$plist" .plist)"
    if loaded "$label"; then
        printf 'unload %s\n' "$label"
        "$launchctl_bin" bootout "$domain/$label"
        reload+=("$label")
    fi
done

for pair in ${moves[@]+"${moves[@]}"}; do
    old="${pair%|*}" new="${pair#*|}"
    if [[ -e "$new" || -L "$new" ]]; then
        printf 'Leaving %s where it is: %s already exists.\n' "$old" "$new" >&2
        continue
    fi
    printf 'move %s -> %s\n' "$old" "$new"
    mv "$old" "$new"
    # The test folder has nothing pointing at it; the logs link goes once the agents log to the new folder.
    [[ "$old" == "$support/LiveMeetingListener-test" ]] || ln -s "$(basename "$new")" "$old"
done

stale=()
for name in ${helpers[@]+"${helpers[@]}"}; do
    old="$data_new/bin/lml-$name" new="$data_new/bin/hereby-$name"
    [[ -f "$old" ]] || continue
    if [[ ! -e "$new" ]]; then
        printf 'rename %s -> %s\n' "$old" "$new"
        ln "$old" "$new"
    fi
    stale+=("$old")
done

for plist in ${plists[@]+"${plists[@]}"}; do
    xml="$(xml_of "$plist")"
    # The new text goes in unquoted: bash 3.2, which macOS runs, keeps quotes in a replacement.
    for pair in "${renames[@]}"; do from="${pair%%|*}" to="${pair#*|}"; xml="${xml//"$from"/$to}"; done
    temporary="$scratch/$(basename "$plist")"
    printf '%s\n' "$xml" > "$temporary"
    # System Settings lists the helpers under Hereby, with its icon, instead of under their file names.
    case "$(basename "$plist")" in
        sh.hereby.recorder*) plutil -replace AssociatedBundleIdentifiers -json '["sh.hereby.recorder"]' "$temporary" ;;
    esac
    plutil -lint -s "$temporary"
    chmod 600 "$temporary"
    mv "$temporary" "$plist"
    printf 'rewrite %s\n' "$plist"
done

load_again
for old in ${stale[@]+"${stale[@]}"}; do rm -f "$old"; done
[[ -L "$logs/LiveMeetingListener" ]] && rm -f "$logs/LiveMeetingListener"
[[ -L "$legacy_app" ]] && rm -f "$legacy_app"
printf 'Hereby now keeps its files in %s and its logs in %s.\n' "$data_new" "$logs/Hereby"
