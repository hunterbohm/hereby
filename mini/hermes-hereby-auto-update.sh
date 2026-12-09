#!/bin/sh
# Hermes cron script (no-agent): safely fast-forwards the mini checkout of Hereby
# to green origin/main when no call or bot is active. Silent on no-op.
set -eu
PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin"
export PATH
repo="${HEREBY_REPO:-$HOME/code/products/hereby}"
state="${MEETING_BOT_ROOT:-$HOME/.local/state/meeting-bot}"
mkdir -p "$state" && chmod 700 "$state"
python_bin="python3"
[ -x /opt/homebrew/bin/python3 ] && python_bin="/opt/homebrew/bin/python3"
exec "$python_bin" "$repo/mini/auto_update.py" --repo "$repo" >>"$state/auto-update.log" 2>&1
