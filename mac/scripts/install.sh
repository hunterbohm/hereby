#!/bin/bash
# Writes Hereby's two LaunchAgents and installs the mic helper, then prints the command that starts Hereby.
# It runs from a clone (mac/scripts/install.sh, which builds the mic helper) or from inside a downloaded release
# (Hereby.app/Contents/Resources/scripts/install.sh, which carries a signed mic helper). LML_APP_DESTINATION, as for
# install-app.sh, names an app installed somewhere other than ~/Applications/Hereby.app.
set -euo pipefail
umask 077
package_dir="$(cd "$(dirname "$0")/.." && pwd)"
label=sh.hereby.recorder
plist="$HOME/Library/LaunchAgents/$label.plist"
app_dir="${LML_APP_DESTINATION:-$HOME/Applications/Hereby.app}"
app="$app_dir/Contents/MacOS/hereby"
if [[ ! -x "$app" ]]; then
    printf 'Put Hereby.app at %s first: download a release, or build it with mac/scripts/build-app.sh.\n' "$app_dir" >&2
    exit 1
fi
# An install from before the rename moves to Hereby's names first, so nothing below starts a second copy of its files.
bash "$(dirname "$0")/migrate-names.sh"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs/Hereby" "$HOME/Library/Application Support/Hereby/sessions" "$HOME/Library/Application Support/Hereby-test/sessions"
chmod 700 "$HOME/Library/Logs/Hereby" "$HOME/Library/Application Support/Hereby" "$HOME/Library/Application Support/Hereby/sessions" "$HOME/Library/Application Support/Hereby-test" "$HOME/Library/Application Support/Hereby-test/sessions"
# Writes LaunchAgents/LABEL.plist from the template, running PROGRAM and logging under this $HOME. plutil ships with
# macOS, so a downloaded install needs no developer tools. The templates' paths start with __HOME__, and cutting that
# prefix keeps any character in $HOME literal (bash 5.2's ${x//p/r} reads & in r as the match).
write_agent() {
    local target="$HOME/Library/LaunchAgents/$1.plist" key value
    cp "$package_dir/LaunchAgent/$1.plist" "$target"
    chmod 600 "$target"
    for key in StandardOutPath StandardErrorPath; do
        value="$(plutil -extract "$key" raw -o - "$target")"
        [[ "$value" == __HOME__* ]] && value="$HOME${value#__HOME__}"
        plutil -replace "$key" -string "$value" "$target"
    done
    # -replace on an array index inserts, so the program path is removed and inserted.
    plutil -remove ProgramArguments.0 "$target"
    plutil -insert ProgramArguments.0 -string "$2" "$target"
}
write_agent "$label" "$app"
mic_label=sh.hereby.recorder.mic
mic_plist="$HOME/Library/LaunchAgents/$mic_label.plist"
mic="$HOME/Library/Application Support/Hereby/bin/hereby-mic"
mkdir -p "$(dirname "$mic")"
# The signed helper in the release this runs from, then the one in the installed app; a clone without either builds it.
if [[ -x "$package_dir/../Helpers/hereby-mic" ]]; then
    install -m 700 "$package_dir/../Helpers/hereby-mic" "$mic"
elif [[ -x "$app_dir/Contents/Helpers/hereby-mic" ]]; then
    install -m 700 "$app_dir/Contents/Helpers/hereby-mic" "$mic"
else
    swift build -c release --package-path "$package_dir" --product hereby-mic
    install -m 700 "$package_dir/.build/release/hereby-mic" "$mic"
fi
write_agent "$mic_label" "$mic"
launchctl bootout "gui/$(id -u)/$mic_label" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$mic_plist"
tmutil addexclusion "$HOME/Library/Application Support/Hereby" "$HOME/Library/Application Support/Hereby-test"
printf 'launchctl bootstrap gui/$(id -u) "%s"\n' "$plist"
