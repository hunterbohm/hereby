"""What the mini sends the iPhone through Hereby Relay: the next 36 hours of meetings and the filed past ones.

Each record is sealed by `hereby phone push` under a key (`feed`, `meeting:<ref>`), so Relay stores only ciphertext.
A hash per key in <root>/phone/pushed.json keeps a run to what changed, and a meeting that was removed or forgotten
becomes a `gone` record under its old key so the phone drops it too.
"""
import argparse
import hashlib
import json
import os
import re
import shlex
import subprocess
from datetime import datetime, timedelta, timezone
from pathlib import Path

import any_answer
from lml_common import atomic_write, dt, forgotten_sids, load_sessions, locked, now_local, read_json, root_path
from lml_events import is_meeting
from lml_notes import (as_dict, clip, front_text, meetings_dir, note_times, plain, read_text, section, section_items,
                       stamp)
from lml_status import Ledger, load_sources, marked_moments, meeting_card, schedule_events

FEED_WINDOW = timedelta(hours=36)
FEED_MAX = 40
PEOPLE_MAX = 30
WINDOW_DAYS = 30  # Relay keeps a drop 30 days, so older notes would only expire there.
MEETINGS_MAX = 400
BATCH = 25
LIST_MAX = 30
ITEM_CHARS = 280
LINE_CHARS = 2000
TRANSCRIPT_BYTES = 200_000
DROP_BYTES = 480_000  # Relay refuses a drop over 512 KiB.
PUSH_S = 180
HEREBY_CLI = Path(__file__).resolve().parent / 'hereby-cli'
TRANSCRIPT_LINE = re.compile(r'^\[(\d{1,2}:\d{2}(?::\d{2})?)\][ \t]*([^:\n]{1,80}):[ \t]*(.*)$')
CHECKBOX = re.compile(r'^[ \t]*[-*+][ \t]+\[([ xX])\][ \t]+(.+)$')
SESSION_MARK = re.compile(r'\(session ([^)\s]+)\)')
ISO_DAY = re.compile(r'\b\d{4}-\d{2}-\d{2}\b')
FEED = 'feed'


def _utc(now):
    return now.astimezone(timezone.utc).isoformat(timespec='seconds').replace('+00:00', 'Z')


def build_feed(root, now, vault, calendar):
    """The `feed` record: meetings that end after now and start within 36 hours, soonest first."""
    root, vault = Path(root), Path(vault)
    horizon, rows, seen = now + FEED_WINDOW, [], set()
    for event in schedule_events(root):
        try:
            start, end, key = dt(event['start']), dt(event['end']), str(event['key'])
            if end <= now or start >= horizon or key in seen or not is_meeting(event):
                continue
            card = meeting_card(root, event, calendar, vault)
        except (KeyError, TypeError, ValueError, AttributeError):
            continue
        seen.add(key)
        entry = {'key': key, 'title': card['title'], 'start': card['start'], 'end': card['end'],
                 'people': card['people'][:PEOPLE_MAX], 'brief': card['brief'], 'owed': card['owed']}
        for name in ('ical_uid', 'meeting_url'):
            if isinstance(card.get(name), str) and card[name]:
                entry[name] = card[name]
        rows.append((start, key, entry))
    upcoming = [entry for _, _, entry in sorted(rows, key=lambda row: row[:2])][:FEED_MAX]
    return {'type': 'feed', 'v': 1, 'at': _utc(now), 'upcoming': upcoming}


def meeting_ref(path):
    """A name for a filed note that stays the same while the note stays where it is."""
    return hashlib.sha256(Path(path).stem.encode('utf-8')).hexdigest()[:16]


def _sid_of(note_id):
    return note_id[3:] if isinstance(note_id, str) and note_id.startswith('lm-') and len(note_id) > 3 else None


class Found:
    """A filed meeting note and the capture, review and phone recording the mini knows about it."""

    def __init__(self, meeting, ref, sid, note_id):
        self.meeting, self.ref, self.sid, self.note_id = meeting, ref, sid, note_id

    @property
    def key(self):
        return 'meeting:' + self.ref


def scan(root, now, vault, ledger, meetings=None):
    """Every filed meeting note, except those of a forgotten capture; and the keys of the notes that are there but could
    not be read, or None when the folder could not be."""
    today, gone = now.date().isoformat(), forgotten_sids(root, expired=False)
    filed = {Path(name).stem: note_id for note_id, name in ledger.filed.items() if isinstance(name, str)}
    reviewed = {Path(review['meeting']).stem: note_id for note_id, review in ledger.reviews.items()
                if isinstance(review.get('meeting'), str)}
    folder, found, seen = Path(meetings or meetings_dir(vault)), [], set()

    def read(path):
        try:
            text = path.read_text(encoding='utf-8')
        except (OSError, ValueError):
            return ''
        seen.add(path.stem)
        return text

    for meeting in any_answer.meetings(folder, today, read):
        try:
            datetime.fromisoformat(meeting.date)
        except ValueError:
            continue
        if meeting.path is None:
            continue
        stem = meeting.path.stem
        note_id = filed.get(stem) or reviewed.get(stem)
        marker = SESSION_MARK.search(meeting.notes + meeting.transcript)
        sid = _sid_of(note_id) or (marker.group(1) if marker else None)
        if sid and sid in gone:
            continue
        found.append(Found(meeting, meeting_ref(meeting.path), sid, note_id or (sid and 'lm-' + sid)))
    try:
        unread = {'meeting:' + meeting_ref(path) for path in folder.iterdir() if path.suffix == '.md'
                  and path.stem not in seen and _sid_of(filed.get(path.stem) or reviewed.get(path.stem)) not in gone}
    except OSError:
        unread = None
    return found, unread


def _tasks(notes):
    tasks = []
    for name in ('Action items', 'Next steps'):
        for line in section(notes, [name]).splitlines():
            match = CHECKBOX.match(line)
            if not match:
                continue
            due = ISO_DAY.search(match.group(2))
            title = clip(plain(match.group(2)), ITEM_CHARS)
            if title:
                tasks.append({'title': title, 'due': due.group(0) if due else None, 'done': match.group(1) != ' '})
    return tasks[:LIST_MAX]


def _transcript(text, day, zone):
    """[{at, who, text}] for each `[HH:MM:SS] Name: words` line; a line without that lead continues the last one."""
    rows = []
    for line in text.splitlines():
        match = TRANSCRIPT_LINE.match(line.strip())
        if match:
            hour, minute, *second = match.group(1).split(':')
            clock = f'{int(hour):02d}:{minute}:{second[0] if second else "00"}'
            try:
                at = dt(f'{day}T{clock}{zone}').isoformat()
            except ValueError:
                at = f'{day}T{clock}'
            rows.append({'at': at, 'who': match.group(2).strip(), 'text': match.group(3).strip()})
        elif line.strip() and rows:
            rows[-1]['text'] += ' ' + line.strip()
        elif line.strip():
            rows.append({'at': f'{day}T00:00:00', 'who': '', 'text': line.strip()})
    return [dict(row, text=row['text'][:LINE_CHARS]) for row in rows if row['text']]


def _size(value):
    return len(json.dumps(value, ensure_ascii=False).encode('utf-8'))


def cap_transcript(rows, limit=TRANSCRIPT_BYTES):
    """The newest lines that fit in `limit` serialized bytes, still oldest first."""
    kept, used = [], 2
    for row in reversed(rows):
        used += _size(row) + 2
        if used > limit:
            break
        kept.append(row)
    return kept[::-1]


def _offset(start):
    seconds = int(start.utcoffset().total_seconds()) if start.utcoffset() is not None else 0
    sign, seconds = ('-' if seconds < 0 else '+'), abs(seconds)
    return f'{sign}{seconds // 3600:02d}:{seconds % 3600 // 60:02d}'


def meeting_record(item, sessions, ledger, tz):
    meeting, session = item.meeting, sessions.get(item.sid)
    text = read_text(meeting.path)
    times = note_times(front_text(text), tz)
    if times:
        start, end = times
    else:
        start = end = datetime.fromisoformat(meeting.date).replace(tzinfo=tz)
    people = [name for name in meeting.people.split(', ') if name]
    record = {'type': 'meeting', 'v': 1, 'ref': item.ref, 'title': meeting.title,
              'start': stamp(start, tz), 'end': stamp(end, tz), 'people': people[:PEOPLE_MAX],
              'summary': [clip(i, ITEM_CHARS) for i in section_items(section(meeting.notes, ['Summary']))][:LIST_MAX],
              'decisions': [clip(i, ITEM_CHARS) for i in section_items(section(meeting.notes, ['Decisions']))][:LIST_MAX],
              'tasks': _tasks(meeting.notes),
              'moments': marked_moments(session, tz)[:LIST_MAX] if session else [],
              'transcript': cap_transcript(_transcript(meeting.transcript, meeting.date, _offset(start)))}
    if item.sid:
        record['sid'] = item.sid
    relay_id = session.meta.get('relay_id') if session else None
    if isinstance(relay_id, str) and relay_id:
        record['phone_id'] = relay_id
    review_id = ledger.review_ids.get(item.note_id) if item.note_id else None
    if review_id:
        record['review_id'] = review_id
    while record['transcript'] and _size(record) > DROP_BYTES:
        record['transcript'] = record['transcript'][len(record['transcript']) // 4 + 1:]
    return record


def build_meetings(root, now, vault, ledger, *, tz=None, found=None, all_history=False, meetings=None):
    """[("meeting:<ref>", record)] for filed meetings, newest first (last 30 days by default; all on backfill)."""
    root, tz = Path(root), tz or now.tzinfo
    found = scan(root, now, vault, ledger, meetings)[0] if found is None else found
    if all_history:
        chosen = found
    else:
        cutoff = (now - timedelta(days=WINDOW_DAYS)).date().isoformat()
        chosen = (i for i in found if i.meeting.date >= cutoff)
    recent = sorted(chosen, key=lambda i: (i.meeting.date, i.ref), reverse=True)
    if not all_history:
        recent = recent[:MEETINGS_MAX]
    sessions = {s.sid: s for s in load_sessions(root, now)}
    return [(i.key, meeting_record(i, sessions, ledger, tz)) for i in recent]


def gone_record(key):
    return {'type': 'gone', 'v': 1, 'ref': key.split(':', 1)[1] if ':' in key else key}


def fingerprint(record):
    """A record's content hash. The feed's `at` is when it was built, not what it says, so it is left out."""
    body = {name: value for name, value in record.items() if name != 'at'} if record.get('type') == 'feed' else record
    return hashlib.sha256(json.dumps(body, sort_keys=True, ensure_ascii=False).encode('utf-8')).hexdigest()


def _pushed(root):
    value = read_json(Path(root) / 'phone' / 'pushed.json', {})
    hashes = as_dict(value).get('hashes')
    return {key: sha for key, sha in as_dict(hashes).items() if isinstance(key, str) and isinstance(sha, str)}


def _save(root, hashes):
    path = Path(root) / 'phone' / 'pushed.json'
    atomic_write(path, {'v': 1, 'hashes': hashes})
    path.chmod(0o600)


def push_argv(command=None):
    """The push command as argv: `command` or $HEREBY_PHONE_PUSH_CMD (a shell-quoted line) when given, else
    `hereby-cli phone push`, which finds the Hereby CLI and keeps a path with spaces whole."""
    line = command or os.environ.get('HEREBY_PHONE_PUSH_CMD')
    return shlex.split(line) if line else [str(HEREBY_CLI), 'phone', 'push']


def push(records, argv):
    """Hand records to `hereby phone push` (argv) through /dev/stdin, so that a killed run leaves no meeting text in a
    file. Returns the keys that landed: every key when it exits 0, else those it printed (one `key<TAB>id<TAB>seq` line
    per stored record) before it failed or ran out of time."""
    keys = {key for key, _ in records}
    text = ''.join(json.dumps({'key': key, 'body': record}, ensure_ascii=False) + '\n' for key, record in records)
    try:
        result = subprocess.run([*argv, '/dev/stdin'], input=text.encode(), capture_output=True, timeout=PUSH_S)
    except subprocess.TimeoutExpired as error:
        printed = error.stdout or b''
    except (OSError, subprocess.SubprocessError):
        return set()
    else:
        if result.returncode == 0:
            return keys
        printed = result.stdout
    lines = printed.decode('utf-8', 'replace').splitlines()
    return keys & {line.split('\t')[0] for line in lines if '\t' in line}


def sync(root=None, now=None, *, vault=None, processing=None, calendar=None, backfill=False, command=None):
    """Push what changed since each record last landed. With backfill, push everything again. Returns a summary."""
    root, now = Path(root or root_path()), now or now_local()
    argv = push_argv(command)
    state, cal, vault, meetings, tz = load_sources(now, processing=processing, calendar=calendar, vault=vault)
    ledger = Ledger(state)
    with locked(root / 'phone' / '.lock'):
        known = _pushed(root)
        found, unread = scan(root, now, vault, ledger, meetings)
        wanted = [(FEED, build_feed(root, now, vault, cal)),
                  *build_meetings(root, now, vault, ledger, tz=tz, found=found, all_history=backfill or '' in known.values())]
        # A note that could not be read is not a note that was removed, so the phone keeps what it has.
        alive = {FEED} | {i.key for i in found} | (set(known) if unread is None else unread)
        wanted += [(key, gone_record(key)) for key in sorted(known) if key.startswith('meeting:') and key not in alive]
        # '' = still to be resent: a cut resend goes on in the next run, all history included, and forgets no removal.
        hashes = dict.fromkeys([*known, *(key for key, _ in wanted)], '') if backfill else dict(known)
        if backfill:
            _save(root, hashes)
        # The marks went with an expired session, so the phone keeps the record that still has them.
        ended = forgotten_sids(root)
        whole = {i.key for i in found if i.sid and hashes.get(i.key)
                 and (i.sid in ended or not (root / 'sessions' / i.sid).is_dir())}
        todo = [(key, record) for key, record in wanted if key not in whole and hashes.get(key) != fingerprint(record)]
        done = 0
        for index in range(0, len(todo), BATCH):
            batch = todo[index:index + BATCH]
            landed = push(batch, argv)
            for key, record in batch:
                if key not in landed:
                    continue
                if record['type'] == 'gone':
                    hashes.pop(key, None)
                else:
                    hashes[key] = fingerprint(record)
            if landed:
                _save(root, hashes)
            done += len(landed)
            if len(landed) < len(batch):
                return {'ok': False, 'pushed': done, 'pending': len(todo) - done}
        return {'ok': unread is not None or set(known) <= {FEED}, 'pushed': done, 'pending': 0}


def main(argv=None):
    parser = argparse.ArgumentParser(prog='live-meeting-phone-sync', description='Push the iPhone feed and filed meetings.')
    parser.add_argument('--backfill', action='store_true', help='forget what was pushed and push everything again')
    parser.add_argument('--command', help='the push command (default: hereby phone push)')
    args = parser.parse_args(argv)
    result = sync(backfill=args.backfill, command=args.command)
    print(json.dumps(result))
    return 0 if result['ok'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
