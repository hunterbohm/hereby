import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

import any_answer
import live_quick
import phone_answer
import phone_feed
from conftest import make_session
from lml_common import atomic_write
from lml_hermes import CallFailed, TimedOut
from test_sync_commands import argv

BIN = Path(__file__).resolve().parents[1] / 'live-meeting-phone'
LINES = [{'speaker': 'them', 'text': 'Can you do twenty seats?', 'at': '2026-10-13T10:14:40-05:00'}]


class Captured:
    def __init__(self):
        self.prompts = []

    def __call__(self, text, emit, image=None):
        self.prompts.append(text)
        emit('Say hello.')


def ask(request, monkeypatch=None):
    out = []
    code = phone_answer.run(request, out.append)
    return code, out


@pytest.fixture
def streamer(monkeypatch, now):
    captured = Captured()
    monkeypatch.setattr(live_quick, 'now_local', lambda: now)
    monkeypatch.setattr(live_quick, 'stream', captured)
    return captured


# --- live_quick reads the brief of the phone's calendar event --------------------------------------------------------

def test_key_adds_the_events_brief_when_the_call_has_not_synced(root, now, tmp_path):
    atomic_write(root / 'briefs/phone-event.md', '# Kim\n\nLast met Oct 6. Pricing is open.\n')
    streamer = Captured()
    live_quick.answer({'kind': 'say', 'sid': 'not-on-the-mini', 'key': 'phone-event', 'lines': LINES}, lambda t: None,
                      root=root, now=now, streamer=streamer)
    [prompt] = streamer.prompts
    assert 'Pricing is open.' in prompt and 'Question: ' + live_quick.KINDS['say'] in prompt
    assert 'Can you do twenty seats? (not yet attributed)' in prompt
    assert prompt.index('Pricing is open.') < prompt.index('Can you do twenty seats?')


def test_a_key_with_a_brief_and_no_lines_still_answers(root, now):
    atomic_write(root / 'briefs/phone-event.md', 'Pricing is open.\n')
    streamer, said = Captured(), []
    live_quick.answer({'kind': 'say', 'sid': 'not-on-the-mini', 'key': 'phone-event'}, said.append, root=root, now=now,
                      streamer=streamer)
    assert said == ['Say hello.'] and 'Pricing is open.' in streamer.prompts[0]
    assert 'nothing has been said yet' in streamer.prompts[0]


@pytest.mark.parametrize('key', [None, '', 'no-such-event', '../escape', '../../escape', 7])
def test_no_key_or_no_brief_changes_nothing(root, now, key):
    atomic_write(root / 'escape.md', 'Secret.\n')
    atomic_write(root.parent / 'escape.md', 'Secret.\n')
    request = {'kind': 'say', 'sid': 'not-on-the-mini', 'lines': LINES, 'key': key}
    streamer = Captured()
    live_quick.answer(request, lambda t: None, root=root, now=now, streamer=streamer)
    assert 'Brief for this meeting' not in streamer.prompts[0] and 'Secret.' not in streamer.prompts[0]
    said = []
    live_quick.answer({'kind': 'say', 'sid': 'not-on-the-mini', 'key': key}, said.append, root=root, now=now, streamer=Captured())
    assert said == ['No meeting is being transcribed right now.']


# --- phone_answer routing ---------------------------------------------------------------------------------------------

@pytest.mark.parametrize('kind', ['say', 'recap', 'asked', 'check'])
def test_live_buttons_stream_through_live_quick(root, streamer, kind):
    code, out = ask({'v': 1, 'kind': kind, 'question': 'ignored'})
    assert code == 0 and out == [{'d': 'Say hello.'}, {'done': True}]
    assert 'Question: ' + live_quick.KINDS[kind] in streamer.prompts[0]


def test_ask_passes_the_question_sid_key_and_lines(root, now, monkeypatch):
    seen = []
    monkeypatch.setattr(live_quick, 'answer', lambda request, emit, **kw: seen.append(request) or emit('ok'))
    code, out = ask({'v': 1, 'kind': 'ask', 'question': 'What did they ask?', 'sid': 's1', 'key': 'k1', 'lines': LINES,
                     'extra': 'dropped', 'screen': 'dropped'})
    assert code == 0 and out == [{'d': 'ok'}, {'done': True}]
    assert seen == [{'kind': 'ask', 'question': 'What did they ask?', 'sid': 's1', 'key': 'k1', 'lines': LINES}]


def test_an_empty_ask_is_an_error_line(root, streamer):
    code, out = ask({'v': 1, 'kind': 'ask', 'question': '  '})
    assert code == 1 and out == [{'error': 'question'}]


def test_live_key_brief_reaches_the_model_through_the_command(root, now, streamer):
    atomic_write(root / 'briefs/k1.md', 'Pricing is open.\n')
    code, out = ask({'v': 1, 'kind': 'say', 'sid': 'on-phone-only', 'key': 'k1', 'lines': [
        {'speaker': 'them', 'text': 'Twenty seats?', 'at': now.isoformat()}]})
    assert code == 0 and 'Pricing is open.' in streamer.prompts[0]


def test_past_answers_from_any_answer(monkeypatch):
    seen = []
    monkeypatch.setattr(any_answer, 'answer', lambda question: seen.append(question) or 'Budget was $90k (Sync, Oct 6).')
    code, out = ask({'v': 1, 'kind': 'past', 'question': ' What was the budget? '})
    assert code == 0 and seen == ['What was the budget?']
    assert out == [{'d': 'Budget was $90k (Sync, Oct 6).'}, {'done': True}]


@pytest.mark.parametrize('failure,reason', [(TimedOut(), 'timeout'), (CallFailed(), 'failed'), (RuntimeError('x'), 'failed')])
def test_past_failures_are_error_lines(monkeypatch, failure, reason):
    def fail(question):
        raise failure
    monkeypatch.setattr(any_answer, 'answer', fail)
    assert ask({'kind': 'past', 'question': 'Budget?'}) == (1, [{'error': reason}])


def test_past_needs_a_question(monkeypatch):
    monkeypatch.setattr(any_answer, 'answer', lambda question: pytest.fail('asked the model with no question'))
    assert ask({'kind': 'past'}) == (1, [{'error': 'question'}])


def test_backfill_spawns_detached_sync_so_large_archives_do_not_timeout(monkeypatch):
    started = []

    def fake_popen(argv, **kwargs):
        started.append((argv, kwargs))
        return None

    monkeypatch.setattr(phone_answer.subprocess, 'Popen', fake_popen)
    assert ask({'v': 1, 'kind': 'backfill'}) == (0, [{'d': 'Syncing meetings.'}, {'done': True}])
    assert len(started) == 1
    argv, kwargs = started[0]
    assert argv[0] == sys.executable and argv[1].endswith('live-meeting-phone-sync') and argv[2:] == ['--backfill']
    assert kwargs['start_new_session'] is True


def test_failed_backfill_spawn_is_an_error_line(monkeypatch):
    def fail(*args, **kwargs):
        raise OSError('boom')
    monkeypatch.setattr(phone_answer.subprocess, 'Popen', fail)
    assert ask({'kind': 'backfill'}) == (1, [{'error': 'push_failed'}])


@pytest.mark.parametrize('request_', [{'kind': 'shout'}, {'kind': 'screen'}, {'kind': 7}, {}, [], 'text', None])
def test_unknown_kind_is_refused(request_):
    assert ask(request_) == (1, [{'error': 'Unsupported ask kind.'}])


# --- the executable ---------------------------------------------------------------------------------------------------

def command(root, text):
    env = {'LML_ROOT': str(root), 'PATH': '/usr/bin:/bin', 'HOME': str(root), 'XDG_CONFIG_HOME': str(root / 'xdg')}
    return subprocess.run(argv('live-meeting-phone', python=sys.executable), input=text, capture_output=True, text=True, env=env, timeout=30)


def test_command_refuses_an_unknown_kind_with_one_error_line_and_exit_1(root):
    assert os.access(BIN, os.X_OK)
    result = command(root, '{"v": 1, "kind": "shout"}')
    assert result.returncode == 1 and [json.loads(line) for line in result.stdout.splitlines()] == [{'error': 'Unsupported ask kind.'}]


def test_command_refuses_input_that_is_not_json(root):
    result = command(root, 'not json')
    assert result.returncode == 1 and json.loads(result.stdout) == {'error': 'Unsupported ask kind.'}


def test_command_with_no_call_returns_no_meeting_error_so_phone_falls_back(root):
    for path in (root / 'sessions').glob('*/meta.json'):
        path.unlink()
    result = command(root, '{"v": 1, "kind": "say"}')
    assert result.returncode == 1
    assert [json.loads(line) for line in result.stdout.splitlines()] == [{'error': 'no_meeting'}]
    phone_only = command(root, '{"v": 1, "kind": "say", "sid": "phone-rec", "lines": []}')
    assert phone_only.returncode == 1
    assert [json.loads(line) for line in phone_only.stdout.splitlines()] == [{'error': 'no_meeting'}]
