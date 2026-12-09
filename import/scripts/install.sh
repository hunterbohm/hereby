#!/bin/bash
set -euo pipefail
umask 077
package_dir="$(cd "$(dirname "$0")/.." && pwd)"
support="$HOME/Library/Application Support/Hereby"
export TMPDIR="$package_dir/.tmp" CLANG_MODULE_CACHE_PATH="$package_dir/.cache/clang" SWIFTPM_MODULECACHE_OVERRIDE="$package_dir/.cache/swift"
mkdir -p "$TMPDIR"
# An install from before the rename moves to Hereby's names first, so the importer's files are not split across two folders.
bash "$package_dir/../mac/scripts/migrate-names.sh"
# A reinstall keeps the installed cutoff and inbox, so calls recorded before today that are still pending import.
# Captured first so set -e stops here when an installed agent cannot be read.
installed="$(python3 "$package_dir/scripts/installed-args.py" "$HOME")"
{ read -r installed_since || true; read -r installed_inbox || true; } <<< "$installed"
inbox="${LML_IMPORT_INBOX:-${installed_inbox:-$HOME/Library/Mobile Documents/com~apple~CloudDocs/Meeting Inbox}}"
since="${LML_IMPORT_SINCE:-${installed_since:-$(date +%F)}}"
swift build -c release --disable-sandbox --package-path "$package_dir" --cache-path "$package_dir/.cache" --config-path "$package_dir/.config" --security-path "$package_dir/.security"
mkdir -p "$support/bin" "$support/imports" "$HOME/Library/Logs/Hereby" "$HOME/Library/LaunchAgents" "$inbox"
chmod 700 "$support" "$support/bin" "$support/imports" "$HOME/Library/Logs/Hereby"
# Signed with Hereby's certificate so the Full Disk Access grant survives a rebuild, and
# renamed into place so a running import keeps its own binary.
staged="$(mktemp "$support/bin/.hereby-import.XXXXXX")"
trap 'rm -f "$staged"' EXIT
cp "$package_dir/.build/release/hereby-import" "$staged"
chmod 700 "$staged"
"$package_dir/../mac/scripts/sign.sh" "$staged" sh.hereby.recorder.import
mv "$staged" "$support/bin/hereby-import"
for label in sh.hereby.recorder.import.phone sh.hereby.recorder.import.inbox; do
    python3 - "$package_dir/LaunchAgent/$label.plist" "$HOME/Library/LaunchAgents/$label.plist" "$HOME" "$since" "$inbox" <<'PY'
import os, plistlib, sys
source, target, home, since, inbox = sys.argv[1:]
def fill(text): return text.replace('__HOME__', home).replace('__SINCE__', since).replace('__INBOX__', inbox)
with open(source, 'rb') as handle:
    value = plistlib.load(handle)
value['ProgramArguments'] = [fill(item) for item in value['ProgramArguments']]
value['WatchPaths'] = [fill(item) for item in value['WatchPaths']]
for key in ('StandardOutPath', 'StandardErrorPath'):
    value[key] = fill(value[key])
with open(target, 'wb') as handle:
    plistlib.dump(value, handle)
os.chmod(target, 0o600)
PY
    printf 'launchctl bootstrap gui/$(id -u) "%s"\n' "$HOME/Library/LaunchAgents/$label.plist"
done
