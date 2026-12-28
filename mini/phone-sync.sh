#!/bin/sh
# Hereby's iPhone sync job (`hereby-job run phone-sync`): collects iPhone recordings from Hereby Relay, then pushes
# upcoming meeting briefs and filed meetings to Relay for paired iPhones.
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
log="$state/phone-sync.log"
cli="$HOME/.local/bin/hereby-cli"
if "$cli" --which >/dev/null 2>&1; then
    # The checkout is found through the installed command's link, so a copy of this script works too.
    sync_cmd="$HOME/.local/bin/live-meeting-phone-sync"
    mini=$(dirname "$(readlink "$sync_cmd" || echo "$sync_cmd")")
    root=${LML_ROOT:-$(cd "$mini" && python3 -c 'import lml_settings; print(lml_settings.load().storage_root)' 2>/dev/null || true)}
    root=${root:-$HOME/.local/state/live-meeting}
    # Without Relay or a sync key this fails; the push below still runs.
    "$cli" pull-sessions "$root/sessions" >>"$log" 2>&1 || true
elif [ -z "${HEREBY_PHONE_PUSH_CMD:-}" ]; then
    exit 0
fi
exec "$HOME/.local/bin/live-meeting-phone-sync" >>"$log" 2>&1
