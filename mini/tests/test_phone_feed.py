import json
import os
import signal
import stat
import subprocess
import sys
import time
from datetime import timedelta
from pathlib import Path
from types import SimpleNamespace
from zoneinfo import ZoneInfo

import pytest

import phone_feed
from conftest import event, make_session, part, row
from live_meeting_brief import maintenance
from lml_common import append_jsonl, atomic_write, read_jsonl
from lml_hermes import forget
from lml_status import Ledger, meeting_card, next_meeting
from test_sync_commands import argv

TZ = ZoneInfo('America/Chicago')
MEETINGS = '06 - Contacts/Meetings'
TASKS = '02 - Planning/Task Records'
SID = '20261013-082500-aaaa'
NOTE = '2026-10-13 0825 Kim call.md'
BODY = '''## Summary
Agreed the pilot starts in **November**. Pricing waits for the board.

## Decisions
- Pilot scope is the dashboard only.

## Action items
![[TaskNotes/Views/meeting-tasks.base#All]]
- [ ] Send the SOW by 2026-10-16
- [x] Share the deck

## Transcript
[08:25:10] Kim: Hello there.
[08:25:20] Sam: The pilot starts in November.
and continues here
'''
PUSH = '''import json, os, sys
path = sys.argv[1]
log = os.environ['PUSH_LOG']
with open(path) as src, open(log, 'a') as dst:
    for line in src:
        dst.write(line)
with open(log + '.calls', 'a') as calls:
    calls.write(path + '\\n')
sys.exit(int(open(log + '.exit').read()) if os.path.exists(log + '.exit') else 0)
'''


@pytest.fixture
def env(tmp_path, monkeypatch):
    script = tmp_path / 'fake_push.py'
    script.write_text(PUSH)
    log = tmp_path / 'push.log'
    monkeypatch.setenv('PUSH_LOG', str(log))
    return SimpleNamespace(root=tmp_path / 'live-meeting-test', vault=tmp_path / 'vault', processing=tmp_path / 'processing.json',
                           calendar=tmp_path / 'calendar-sync.json', log=log, command=f'{sys.executable} {script}')


def sent(env):
    """The (key, payload) records the fake `hereby phone push` received, in order."""
    if not env.log.exists():
        return []
    return [(item['key'], item['body']) for item in map(json.loads, env.log.read_text().splitlines())]


def calls(env):
    path = env.log.with_name('push.log.calls')
    return len(path.read_text().splitlines()) if path.exists() else 0


def clear(env):
    for path in env.log.parent.glob('push.log*'):
        path.unlink()


def start_with(command):
    """The command under this Python, or the Blood program with HEREBY_HELPERS."""
    return argv(command.name) if os.environ.get('HEREBY_HELPERS') else [sys.executable, str(command)]


def run(env, now, **kwargs):
    return phone_feed.sync(env.root, now, vault=env.vault, processing=env.processing, calendar=env.calendar,
                           command=env.command, **kwargs)


def write_note(env, name=NOTE, body=BODY, extra='', start='2026-10-13T08:25:00-05:00', end='2026-10-13T08:55:00-05:00'):
    atomic_write(env.vault / MEETINGS / name, f'---\nstart: {start}\nend: {end}\n{extra}---\n{body}')


def ledger_state(env, *, review=True):
    state = {'listener': {'processed': ['lm-' + SID]}, 'filed': {NOTE: {'note_id': 'lm-' + SID}}}
    if review:
        state['granola'] = {'reviews': {'rev-77': {'note_id': 'lm-' + SID, 'meeting': NOTE, 'created_at': '2026-10-13T10:00:00'}}}
    atomic_write(env.processing, state)


def capture(env, now, sid=SID, **meta):
    end = now - timedelta(minutes=80)
    return make_session(env.root, now, sid=sid, state='closed', started_at=(end - timedelta(minutes=30)).isoformat(),
                        ended_at=end.isoformat(), heartbeat_at=end.isoformat(), **meta)


def in_hours(now, start, length=1, **kwargs):
    return event(start=(now + timedelta(hours=start)).isoformat(), end=(now + timedelta(hours=start + length)).isoformat(), **kwargs)


# --- meeting_card -------------------------------------------------------------------------------------------------

def test_meeting_card_carries_people_and_calendar_ids_that_next_meeting_leaves_out(env, now):
    item = in_hours(now, 1, key='k', title='Sync', event_id='evt', people=['Kim Lee', ' Sam Ro '], meeting_url='https://meet.example/x')
    card = meeting_card(env.root, item, {}, env.vault)
    assert card['key'] == 'k' and card['people'] == ['Kim Lee', 'Sam Ro'] and card['ical_uid'] == 'evt'
    assert card['with'] is None and card['meeting_url'] == 'https://meet.example/x'
    assert meeting_card(env.root, {**item, 'ical_uid': 'uid-1'}, {}, env.vault)['ical_uid'] == 'uid-1'
    upcoming = next_meeting(env.root, [item], now, {}, env.vault)
    assert set(upcoming) == {'title', 'start', 'end', 'meeting_url', 'note', 'note_url', 'brief', 'owed', 'with', 'key', 'hermes'}


# --- the feed -----------------------------------------------------------------------------------------------------

def test_feed_is_the_meetings_in_the_next_36_hours_soonest_first(env, now):
    events = [in_hours(now, 35, key='late', title='Late', event_id='uid-late'),
              in_hours(now, 37, key='too-far', title='Too far'),
              in_hours(now, -3, key='over', title='Over'),
              in_hours(now, 1, key='soon', title='Soon', people=['Kim Lee'], meeting_url='https://meet.example/s'),
              {**in_hours(now, 2, key='solo', title='Solo block'), 'attendee_count': 1},
              in_hours(now, 35, key='late', title='Duplicate')]
    atomic_write(env.root / 'schedule.json', {'events': events})
    feed = phone_feed.build_feed(env.root, now, env.vault, {})
    assert feed['type'] == 'feed' and feed['v'] == 1 and feed['at'].endswith('Z')
    assert [m['key'] for m in feed['upcoming']] == ['soon', 'late']
    soon, late = feed['upcoming']
    assert soon == {'key': 'soon', 'title': 'Soon', 'start': events[3]['start'], 'end': events[3]['end'],
                    'people': ['Kim Lee'], 'brief': [], 'owed': [], 'meeting_url': 'https://meet.example/s'}
    assert late['ical_uid'] == 'uid-late' and 'meeting_url' not in late


def test_feed_carries_the_brief_and_owed_tasks(env, now):
    atomic_write(env.root / 'schedule.json', {'events': [in_hours(now, 1, key='k', title='Sync', event_id='evt')]})
    atomic_write(env.root / 'briefs/k.md', '# Sync\n')
    atomic_write(env.calendar, {'events': {'evt': {'path': f'{MEETINGS}/{NOTE}'}}})
    write_note(env, extra='people:\n  - "[[Dana Whitfield]]"\n')
    atomic_write(env.vault / TASKS / 'Send it.md', '---\nstatus: open\npeople:\n  - "[[Dana Whitfield]]"\n---\n')
    [entry] = phone_feed.build_feed(env.root, now, env.vault, json.loads(env.calendar.read_text()))['upcoming']
    assert entry['owed'] == ['Send it']


# --- meeting records ----------------------------------------------------------------------------------------------

def test_a_meeting_record_has_the_note_the_marks_and_the_ids(env, now):
    session = capture(env, now, relay_id='phone-1', rows=[row('Alpha line', ch='me', parts=[part('Alpha line', '2026-10-13T08:25:05-05:00', '2026-10-13T08:25:09-05:00')])])
    atomic_write(session / 'marks.jsonl', json.dumps({'at': '2026-10-13T08:25:07-05:00', 'note': None}) + '\n')
    write_note(env, extra='people:\n  - "[[Kay Porter|Kim]]"\n  - "[[Sam Ro]]"\n')
    ledger_state(env)
    [(key, record)] = phone_feed.build_meetings(env.root, now, env.vault, Ledger(json.loads(env.processing.read_text())), tz=TZ)
    assert key == 'meeting:' + record['ref'] == 'meeting:' + phone_feed.meeting_ref(env.vault / MEETINGS / NOTE)
    assert record == {
        'type': 'meeting', 'v': 1, 'ref': record['ref'], 'title': 'Kim call',
        'start': '2026-10-13T08:25:00-05:00', 'end': '2026-10-13T08:55:00-05:00', 'people': ['Kay Porter', 'Sam Ro'],
        'summary': ['Agreed the pilot starts in November.', 'Pricing waits for the board.'],
        'decisions': ['Pilot scope is the dashboard only.'],
        'tasks': [{'title': 'Send the SOW by 2026-10-16', 'due': '2026-10-16', 'done': False},
                  {'title': 'Share the deck', 'due': None, 'done': True}],
        'moments': [{'at': '2026-10-13T08:25:07-05:00', 'text': 'Alpha line'}],
        'transcript': [{'at': '2026-10-13T08:25:10-05:00', 'who': 'Kim', 'text': 'Hello there.'},
                       {'at': '2026-10-13T08:25:20-05:00', 'who': 'Sam', 'text': 'The pilot starts in November. and continues here'}],
        'sid': SID, 'phone_id': 'phone-1', 'review_id': 'rev-77'}


def test_optional_ids_are_left_out_when_unknown(env, now):
    write_note(env)
    [(_, record)] = phone_feed.build_meetings(env.root, now, env.vault, Ledger({}), tz=TZ)
    assert not {'sid', 'phone_id', 'review_id'} & set(record) and record['moments'] == []


def test_sid_comes_from_the_session_marker_in_the_note_when_the_ledger_has_none(env, now):
    capture(env, now, relay_id='phone-2')
    write_note(env, body=BODY.replace('## Transcript', f'Filed from (session {SID}).\n\n## Transcript'))
    [(_, record)] = phone_feed.build_meetings(env.root, now, env.vault, Ledger({}), tz=TZ)
    assert record['sid'] == SID and record['phone_id'] == 'phone-2' and 'review_id' not in record


def test_review_links_by_the_meeting_the_review_names(env, now):
    write_note(env)
    state = {'granola': {'reviews': {'r1': {'note_id': 'granola-9', 'meeting': NOTE, 'created_at': '2026-10-13T10:00:00'}}}}
    [(_, record)] = phone_feed.build_meetings(env.root, now, env.vault, Ledger(state), tz=TZ)
    assert record['review_id'] == 'r1' and 'sid' not in record


def test_transcript_is_capped_keeping_the_newest_lines(env, now):
    lines = '\n'.join(f'[08:{n // 60:02d}:{n % 60:02d}] Kim: line {n:05d} ' + 'x' * 400 for n in range(1, 1500))
    write_note(env, body=BODY.split('## Transcript')[0] + '## Transcript\n' + lines + '\n')
    [(_, record)] = phone_feed.build_meetings(env.root, now, env.vault, Ledger({}), tz=TZ)
    spoken = record['transcript']
    assert 0 < len(spoken) < 1499
    assert len(json.dumps(spoken, ensure_ascii=False).encode()) <= 200_000
    assert spoken[-1]['text'].startswith('line 01499') and spoken[0]['text'] < spoken[-1]['text']
    assert len(json.dumps(record).encode()) < 512 * 1024


def test_only_the_last_30_days_are_built(env, now):
    write_note(env, name='2026-09-01 0900 Old call.md', start='2026-09-01T09:00:00-05:00', end='2026-09-01T09:30:00-05:00')
    write_note(env)
    write_note(env, name='2026-10-14 0900 Tomorrow.md')
    titles = [record['title'] for _, record in phone_feed.build_meetings(env.root, now, env.vault, Ledger({}), tz=TZ)]
    assert titles == ['Kim call']


# --- sync ---------------------------------------------------------------------------------------------------------

def test_first_sync_pushes_everything_then_nothing_changes(env, now):
    atomic_write(env.root / 'schedule.json', {'events': [in_hours(now, 1, key='k', title='Soon')]})
    write_note(env)
    ledger_state(env)
    result = run(env, now)
    assert result == {'ok': True, 'pushed': 2, 'pending': 0}
    keys = [key for key, _ in sent(env)]
    assert keys[0] == 'feed' and keys[1].startswith('meeting:')
    state = env.root / 'phone' / 'pushed.json'
    assert stat.S_IMODE(state.stat().st_mode) == 0o600
    assert set(json.loads(state.read_text())['hashes']) == set(keys)
    clear(env)
    assert run(env, now + timedelta(minutes=5)) == {'ok': True, 'pushed': 0, 'pending': 0}
    assert calls(env) == 0, 'nothing changed, so the feed time alone does not push again'


def test_only_what_changed_is_pushed(env, now):
    atomic_write(env.root / 'schedule.json', {'events': [in_hours(now, 1, key='k', title='Soon')]})
    write_note(env)
    write_note(env, name='2026-10-12 0900 Other.md', start='2026-10-12T09:00:00-05:00', end='2026-10-12T09:30:00-05:00')
    run(env, now)
    clear(env)
    write_note(env, body=BODY.replace('November', 'December'))
    run(env, now)
    assert [(key.split(':')[0], record['type']) for key, record in sent(env)] == [('meeting', 'meeting')]
    assert sent(env)[0][1]['title'] == 'Kim call'


def test_a_removed_or_forgotten_meeting_is_pushed_gone_once(env, now):
    capture(env, now)
    write_note(env)
    write_note(env, name='2026-10-12 0900 Other.md', start='2026-10-12T09:00:00-05:00', end='2026-10-12T09:30:00-05:00')
    ledger_state(env, review=False)
    run(env, now)
    refs = {record['title']: record['ref'] for _, record in sent(env) if record['type'] == 'meeting'}
    clear(env)
    (env.vault / MEETINGS / '2026-10-12 0900 Other.md').unlink()
    append_jsonl(env.root / 'forgotten.jsonl', {'sid': SID})
    result = run(env, now)
    assert result['ok'] and result['pushed'] == 2
    assert sorted(sent(env)) == sorted([('meeting:' + refs['Kim call'], {'type': 'gone', 'v': 1, 'ref': refs['Kim call']}),
                                        ('meeting:' + refs['Other'], {'type': 'gone', 'v': 1, 'ref': refs['Other']})])
    assert not [key for key in json.loads((env.root / 'phone' / 'pushed.json').read_text())['hashes'] if key.startswith('meeting:')]
    clear(env)
    run(env, now)
    assert calls(env) == 0


def expire(env, later, hermes):
    maintenance(env.root, later, settings={'retention_days': 14}, runner=hermes)


def test_a_meeting_whose_session_expired_stays_on_the_phone_with_its_marks(env, now, hermes):
    session = capture(env, now, rows=[row('Alpha line', parts=[part('Alpha line', '2026-10-13T08:25:05-05:00', '2026-10-13T08:25:09-05:00')])])
    atomic_write(session / 'marks.jsonl', json.dumps({'at': '2026-10-13T08:25:07-05:00', 'note': None}) + '\n')
    write_note(env)
    ledger_state(env)
    run(env, now)
    assert [body['moments'][0]['text'] for _, body in sent(env) if body['type'] == 'meeting'] == ['Alpha line']
    clear(env)
    later = now + timedelta(days=15)
    expire(env, later, hermes)
    assert not session.exists()
    assert run(env, later) == {'ok': True, 'pushed': 0, 'pending': 0}
    assert run(env, later, backfill=True)['ok']
    assert [body['title'] for _, body in sent(env) if body['type'] == 'meeting'] == ['Kim call']


def test_a_forgotten_meeting_stays_off_the_phone_after_retention_clears_the_list(env, now, hermes):
    capture(env, now)
    write_note(env)
    ledger_state(env)
    run(env, now)
    # forget() stamps the real clock: day 3 for the owner's Forget, day 15 for the Mac's own retention.
    lines = [{'sid': SID, 'at': (now + timedelta(days=3)).isoformat()},
             {'sid': SID, 'at': (now + timedelta(days=15)).isoformat(), 'expired': True}]
    forget(env.root, SID, runner=hermes)
    clear(env)
    for day in (3, 16, 18, 29, 45):
        atomic_write(env.root / 'forgotten.jsonl', ''.join(json.dumps(line) + '\n' for line in lines))
        maintenance(env.root, now + timedelta(days=day), settings={'retention_days': 14}, runner=hermes)
        run(env, now + timedelta(days=day))
        lines = read_jsonl(env.root / 'forgotten.jsonl')
    assert [body['type'] for _, body in sent(env) if body['type'] != 'calendar'] == ['gone']
    assert [line.get('expired') for line in lines] == [None]


def test_a_sync_while_an_expired_session_is_still_being_deleted_keeps_the_marks(env, now, hermes):
    session = capture(env, now, rows=[row('Alpha line', parts=[part('Alpha line', '2026-10-13T08:25:05-05:00', '2026-10-13T08:25:09-05:00')])])
    atomic_write(session / 'marks.jsonl', json.dumps({'at': '2026-10-13T08:25:07-05:00', 'note': None}) + '\n')
    write_note(env)
    ledger_state(env)
    run(env, now)
    clear(env)
    append_jsonl(env.root / 'forgotten.jsonl', {'sid': SID, 'at': now.isoformat(), 'expired': True})
    assert session.exists() and run(env, now) == {'ok': True, 'pushed': 0, 'pending': 0}


@pytest.mark.parametrize('forgotten', ['before it expired', 'after it expired', 'never'])
def test_a_forgotten_meeting_leaves_the_phone_even_when_its_deletion_is_retried(env, now, hermes, forgotten):
    def broken(argv, timeout):
        return SimpleNamespace(returncode=1, stdout='', stderr='')
    capture(env, now)
    write_note(env)
    ledger_state(env)
    run(env, now)
    clear(env)
    later = now + timedelta(days=15)
    if forgotten == 'before it expired':
        with pytest.raises(Exception):
            forget(env.root, SID, runner=broken)
    for runner in (broken, hermes):
        try:
            expire(env, later, runner)
        except Exception:
            assert runner is broken
    if forgotten == 'after it expired':
        forget(env.root, SID, runner=hermes)
    run(env, later)
    assert [body['type'] for _, body in sent(env)] == ([] if forgotten == 'never' else ['gone'])


def test_a_meeting_older_than_the_window_is_kept_not_tombstoned(env, now):
    write_note(env)
    run(env, now)
    clear(env)
    run(env, now + timedelta(days=45))
    assert sent(env) == []
    assert any(key.startswith('meeting:') for key in json.loads((env.root / 'phone' / 'pushed.json').read_text())['hashes'])


def pushed(env):
    return json.loads((env.root / 'phone' / 'pushed.json').read_text())['hashes']


def test_a_notes_folder_that_is_away_removes_nothing_from_the_phone(env, now):
    write_note(env)
    run(env, now)
    before, folder = pushed(env), env.vault / MEETINGS
    folder.rename(folder.with_name('Away'))
    clear(env)
    assert run(env, now) == {'ok': False, 'pushed': 0, 'pending': 0}
    assert sent(env) == [] and pushed(env) == before
    folder.with_name('Away').rename(folder)
    assert run(env, now) == {'ok': True, 'pushed': 0, 'pending': 0}


def test_a_first_sync_needs_no_notes_folder(env, now):
    for _ in range(2):
        assert run(env, now)['ok'] is True
    assert [key for key, _ in sent(env)] == ['feed']


@pytest.mark.parametrize('broken', ['not utf-8', 'dead link'])
def test_a_note_that_cannot_be_read_stays_on_the_phone_until_it_is_forgotten(env, now, broken):
    write_note(env)
    write_note(env, name='2026-10-12 0900 Other.md')
    ledger_state(env)
    run(env, now)
    before, note = pushed(env), env.vault / MEETINGS / NOTE
    note.unlink()
    if broken == 'not utf-8':
        note.write_bytes(b'## Summary\ncaf\xe9\n')
    else:
        note.symlink_to(env.vault / 'away.md')
    clear(env)
    assert run(env, now) == {'ok': True, 'pushed': 0, 'pending': 0}
    assert sent(env) == [] and pushed(env) == before
    append_jsonl(env.root / 'forgotten.jsonl', {'sid': SID})
    run(env, now)
    assert [(key, body['type']) for key, body in sent(env)] == [('meeting:' + phone_feed.meeting_ref(note), 'gone')]


def test_backfill_pushes_everything_again(env, now):
    write_note(env)
    run(env, now)
    clear(env)
    assert run(env, now) == {'ok': True, 'pushed': 0, 'pending': 0}
    assert run(env, now, backfill=True)['pushed'] == 2
    assert sorted(record['type'] for _, record in sent(env)) == ['feed', 'meeting']


def test_backfill_still_tombstones_what_was_removed(env, now):
    write_note(env)
    run(env, now)
    clear(env)
    (env.vault / MEETINGS / NOTE).unlink()
    run(env, now, backfill=True)
    assert sorted(record['type'] for _, record in sent(env)) == ['feed', 'gone']


def test_backfill_includes_meetings_older_than_30_days_and_past_incremental_cap(env, now, monkeypatch):
    monkeypatch.setattr(phone_feed, 'MEETINGS_MAX', 2)
    write_note(env, name='2026-08-01 0900 Old call.md', start='2026-08-01T09:00:00-05:00', end='2026-08-01T09:30:00-05:00')
    write_note(env, name='2026-10-12 0900 Mid call.md', start='2026-10-12T09:00:00-05:00', end='2026-10-12T09:30:00-05:00')
    write_note(env)
    run(env, now)
    assert [record['title'] for _, record in sent(env) if record['type'] == 'meeting'] == ['Kim call', 'Mid call']
    clear(env)
    assert run(env, now, backfill=True)['ok'] is True
    assert [record['title'] for _, record in sent(env) if record['type'] == 'meeting'] == ['Kim call', 'Mid call', 'Old call']
    clear(env)
    assert run(env, now) == {'ok': True, 'pushed': 0, 'pending': 0}


def test_malformed_forgotten_entry_without_sid_does_not_tombstone_meetings(env, now):
    write_note(env)
    run(env, now)
    clear(env)
    append_jsonl(env.root / 'forgotten.jsonl', {'at': now.isoformat()})
    assert run(env, now) == {'ok': True, 'pushed': 0, 'pending': 0}
    assert sent(env) == []


def test_review_without_note_id_does_not_attach_to_unlinked_meetings(env, now):
    write_note(env)
    state = {'granola': {'reviews': {'rev-orphan': {'created_at': '2026-10-13T10:00:00'}}}}
    [(_, record)] = phone_feed.build_meetings(env.root, now, env.vault, Ledger(state), tz=TZ)
    assert 'review_id' not in record


def test_a_failed_push_leaves_pushed_json_alone_and_the_next_run_retries(env, now):
    write_note(env)
    env.log.with_name('push.log.exit').write_text('1')
    assert run(env, now) == {'ok': False, 'pushed': 0, 'pending': 2}
    assert not (env.root / 'phone' / 'pushed.json').exists()
    env.log.with_name('push.log.exit').write_text('0')
    clear(env)
    assert run(env, now)['pushed'] == 2
    before = (env.root / 'phone' / 'pushed.json').read_text()
    write_note(env, body=BODY.replace('November', 'December'))
    env.log.with_name('push.log.exit').write_text('3')
    assert run(env, now)['ok'] is False
    assert (env.root / 'phone' / 'pushed.json').read_text() == before


# Stores and prints the first PUSH_LANDS records the way `hereby phone push` does, then fails, or hangs when told to.
FLAKY_PUSH = '''import json, os, sys, time
lands = int(os.environ['PUSH_LANDS'])
with open(sys.argv[1]) as src, open(os.environ['PUSH_LOG'], 'a') as dst:
    for index, line in enumerate(src):
        if index == lands:
            print('hereby: the relay did not answer', file=sys.stderr)
            time.sleep(float(os.environ.get('PUSH_HANGS', '0')))
            sys.exit(1)
        dst.write(line)
        dst.flush()
        print(json.loads(line)['key'], 'drop-id', index + 1, sep='\\t', flush=True)
'''


@pytest.fixture
def flaky(env, monkeypatch):
    script = env.root.parent / 'flaky_push.py'
    script.write_text(FLAKY_PUSH)
    env.command = f'{sys.executable} {script}'
    env.lands = lambda count: monkeypatch.setenv('PUSH_LANDS', str(count))
    for number in range(4):
        write_note(env, name=NOTE.replace('.md', f' {number}.md'))
    return env


@pytest.mark.parametrize('hangs', [False, True])
def test_records_that_landed_before_a_drop_are_not_sent_again(flaky, now, monkeypatch, hangs):
    if hangs:
        monkeypatch.setenv('PUSH_HANGS', '30')
        monkeypatch.setattr(phone_feed, 'PUSH_S', 3)
    flaky.lands(3)
    assert run(flaky, now) == {'ok': False, 'pushed': 3, 'pending': 2}
    first = [key for key, _ in sent(flaky)]
    clear(flaky)
    flaky.lands(9)
    assert run(flaky, now) == {'ok': True, 'pushed': 2, 'pending': 0}
    rest = [key for key, _ in sent(flaky)]
    assert len(first) == 3 and len(rest) == 2 and len({*first, *rest}) == 5
    assert run(flaky, now)['pushed'] == 0


OLD = '2026-01-0{} Weekly sync.md'  # older than the days a normal run covers


@pytest.mark.parametrize('lands', [0, 2, 3])
def test_a_resend_cut_every_time_goes_on_where_it_stopped(flaky, now, lands):
    for day in range(1, 5):
        write_note(flaky, name=OLD.format(day))
    flaky.lands(lands)
    assert run(flaky, now, backfill=True)['ok'] is False
    if not lands:
        flaky.lands(2)
    for _ in range(9):
        if run(flaky, now)['ok']:
            break
    keys = [key for key, _ in sent(flaky)]
    assert len(keys) == len(set(keys)) == 9, 'the feed, 4 new and 4 old notes, each once'
    assert run(flaky, now) == {'ok': True, 'pushed': 0, 'pending': 0}


def test_a_note_deleted_after_a_cut_resend_still_leaves_the_phone(flaky, now):
    write_note(flaky, name=OLD.format(1))
    flaky.lands(9)
    run(flaky, now, backfill=True)
    flaky.lands(2)
    assert run(flaky, now, backfill=True)['ok'] is False
    (flaky.vault / MEETINGS / OLD.format(1)).unlink()
    clear(flaky)
    flaky.lands(9)
    assert run(flaky, now)['ok'] is True
    assert [record['type'] for _, record in sent(flaky)].count('gone') == 1


def test_a_missing_push_command_is_a_failure_not_a_crash(env, now):
    write_note(env)
    result = phone_feed.sync(env.root, now, vault=env.vault, processing=env.processing, calendar=env.calendar,
                             command='/nonexistent/hereby phone push')
    assert result['ok'] is False and not (env.root / 'phone' / 'pushed.json').exists()


def test_a_run_killed_during_a_push_leaves_no_meeting_text_in_a_file(flaky, tmp_path):
    temporary, command = tmp_path / 'temporary', Path(phone_feed.__file__).with_name('live-meeting-phone-sync')
    temporary.mkdir()
    # The job runner ends a run at its time limit this way: SIGKILL for the whole process group.
    process = subprocess.Popen([*start_with(command), '--backfill', '--command', flaky.command], start_new_session=True,
                               env={**os.environ, 'LML_ROOT': str(flaky.root), 'MEETING_VAULT': str(flaky.vault),
                                    'MEETING_PROCESSING_STATE': str(flaky.processing), 'TMPDIR': str(temporary),
                                    'CALENDAR_SYNC_STATE': str(flaky.calendar), 'PUSH_LANDS': '2', 'PUSH_HANGS': '60'})
    try:
        deadline = time.monotonic() + 30
        while len(sent(flaky)) < 2:
            assert process.poll() is None and time.monotonic() < deadline
            time.sleep(0.05)
    finally:
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGKILL)
            process.wait()
    assert 'Hello there.' in flaky.log.read_text()
    assert list(temporary.iterdir()) == []


def test_the_command_runs_from_a_shell_script_entrypoint(env, now):
    write_note(env)
    command = Path(__file__).resolve().parents[1] / 'live-meeting-phone-sync'
    assert os.access(command, os.X_OK)
    result = subprocess.run([*start_with(command), '--command', env.command], capture_output=True, text=True,
                            env={**os.environ, 'LML_ROOT': str(env.root), 'MEETING_VAULT': str(env.vault),
                                 'MEETING_PROCESSING_STATE': str(env.processing), 'CALENDAR_SYNC_STATE': str(env.calendar),
                                 'XDG_CONFIG_HOME': str(env.root.parent / 'xdg')}, timeout=60)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)['ok'] is True and 'feed' in [key for key, _ in sent(env)]


def test_meeting_notes_setting_is_where_filed_meetings_are_pushed_from(env, now, tmp_path):
    folder = tmp_path / 'Call notes'
    atomic_write(tmp_path / 'xdg/hereby/settings.toml', f'meeting_notes = "{folder}"\n')
    write_note(env, name='2026-10-12 0900 Old place.md')
    atomic_write(folder / NOTE, f'---\nstart: 2026-10-13T08:25:00-05:00\nend: 2026-10-13T08:55:00-05:00\n---\n{BODY}')
    assert run(env, now)['ok']
    assert [body['title'] for key, body in sent(env) if key.startswith('meeting:')] == ['Kim call']


def test_push_argv_keeps_paths_with_spaces_whole(monkeypatch):
    monkeypatch.delenv('HEREBY_PHONE_PUSH_CMD', raising=False)
    assert phone_feed.push_argv() == [str(phone_feed.HEREBY_CLI), 'phone', 'push']
    monkeypatch.setenv('HEREBY_PHONE_PUSH_CMD', "'/opt/Hereby CLI/hereby' phone push")
    assert phone_feed.push_argv() == ['/opt/Hereby CLI/hereby', 'phone', 'push']
    assert phone_feed.push_argv('node cli.js phone push') == ['node', 'cli.js', 'phone', 'push']
