#!/bin/sh
# Hermes cron script (no-agent): pushes upcoming meeting briefs and filed meetings to Hereby Relay for paired iPhones.
set -eu
PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin:$HOME/.npm-global/bin:${PATH:-}"
export PATH
phone_env="${HEREBY_PHONE_ENV:-$HOME/.config/hereby/phone.env}"
if [ -r "$phone_env" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$phone_env"
    set +a
fi
state="${MEETING_BOT_ROOT:-$HOME/.local/state/meeting-bot}"
mkdir -p "$state" && chmod 700 "$state"
if [ -z "${HEREBY_PHONE_PUSH_CMD:-}" ]; then
    review_cli="${HEREBY_REVIEW_REPO:-$HOME/code/products/hereby-review}/dist/src/cli.js"
    if [ -n "${HEREBY_BIN:-}" ] && [ -x "$HEREBY_BIN" ]; then
        HEREBY_PHONE_PUSH_CMD="$HEREBY_BIN phone push"
    elif command -v hereby >/dev/null 2>&1; then
        HEREBY_PHONE_PUSH_CMD="$(command -v hereby) phone push"
    elif command -v node >/dev/null 2>&1 && [ -f "$review_cli" ]; then
        HEREBY_PHONE_PUSH_CMD="$(command -v node) $review_cli phone push"
    else
        exit 0
    fi
    export HEREBY_PHONE_PUSH_CMD
fi
exec "$HOME/.local/bin/live-meeting-phone-sync" >>"$state/phone-sync.log" 2>&1
