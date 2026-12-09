#!/usr/bin/env python3
"""Answers an ask from the iPhone, streamed as JSON lines: {"d": text} pieces, then {"done": true}.

The ask is one JSON object on stdin: {"v": 1, "kind": ..., "question": ..., "sid"?: ..., "key"?: ..., "lines"?: [...]}.
`hereby phone answer --run` starts this command for each ask and relays the lines to the phone.
  say, recap, asked, check, ask   live help during a call (live_quick)
  past                            a question about earlier meetings (any_answer)
  backfill                        push every filed meeting to the phone again (phone_feed)
A failure prints {"error": reason} and exits 1.
"""
import json
import subprocess
import sys
from pathlib import Path

import any_answer
import live_quick
from lml_hermes import CallFailed, TimedOut

LIVE = ('say', 'recap', 'asked', 'check', 'ask')
FORWARDED = ('kind', 'question', 'sid', 'key', 'lines')
MAX_QUESTION = 2000


def live_request(request):
    return {name: request[name] for name in FORWARDED if request.get(name) not in (None, '')}


def past(request, out):
    question = request.get('question')
    if not isinstance(question, str) or not question.strip():
        out({'error': 'question'})
        return 1
    try:
        reply = any_answer.answer(question.strip()[:MAX_QUESTION])
    except TimedOut:
        out({'error': 'timeout'})
        return 1
    except (CallFailed, Exception):
        out({'error': 'failed'})
        return 1
    out({'d': reply})
    out({'done': True})
    return 0


def spawn_backfill():
    """Start `live-meeting-phone-sync --backfill` detached so large archives finish past the 45s ask timeout."""
    sync_bin = Path(__file__).resolve().parent / 'live-meeting-phone-sync'
    subprocess.Popen([sys.executable, str(sync_bin), '--backfill'], start_new_session=True,
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def backfill(out, *, starter=None):
    try:
        (starter or spawn_backfill)()
    except Exception:
        out({'error': 'push_failed'})
        return 1
    out({'d': 'Syncing meetings.'})
    out({'done': True})
    return 0


def run(request, out):
    """Answer one ask through `out`; the exit code is 0, or 1 after an {"error"} line."""
    kind = request.get('kind') if isinstance(request, dict) else None
    if kind in LIVE:
        return live_quick.respond(live_request(request), out, no_meeting_error=True)
    if kind == 'past':
        return past(request, out)
    if kind == 'backfill':
        return backfill(out)
    out({'error': 'Unsupported ask kind.'})
    return 1


def main():
    try:
        request = json.loads(sys.stdin.buffer.read().decode('utf-8', errors='replace'))
    except ValueError:
        request = None
    return run(request, live_quick.emit_line)


if __name__ == '__main__':
    raise SystemExit(main())
