import http.server
import json
import threading
import time

import pytest

import lml_screen
from lml_screen import ScreenFailed, credential, parse, screen


def message(text, stop='end_turn'):
    return {'stop_reason': stop, 'content': [{'type': 'text', 'text': text}]}


@pytest.mark.parametrize('text', ['{"nudge":false}', '```json\n{"nudge":false}\n```', '{"nudge":false}\nNo issue found.'])
def test_parse_reads_the_first_json_object(text):
    assert parse(message(text)) == {'nudge': False}


@pytest.mark.parametrize('text,stop', [('No issue found.', 'end_turn'), ('[1, 2]', 'end_turn'),
                                       ('{"nudge":false', 'end_turn'), ('{"nudge":false}', 'max_tokens'),
                                       ('{"nudge":false}', 'refusal'), ('{}', 'end_turn'),
                                       ('{"nudge":"true"}', 'end_turn'), ('{"result":{"nudge":true}}', 'end_turn')])
def test_parse_rejects_unusable_replies(text, stop):
    with pytest.raises(ScreenFailed):
        parse(message(text, stop))


def test_the_key_comes_from_the_file_named_for_it(tmp_path):
    path = tmp_path / 'client.key'
    chosen = {'secret': 'NAME', 'key_file': str(path)}
    for held in (None, ' \n'):
        if held:
            path.write_text(held)
        with pytest.raises(ScreenFailed) as failure:
            lml_screen.key(chosen, 5)
        assert failure.value.reason == 'credential'
    path.write_text('value\n')
    assert lml_screen.key(chosen, 5) == 'value'


ASK = lml_screen.ask


@pytest.mark.parametrize('status,reason', [(200, None), (529, 'api_529')])
def test_a_check_asks_the_gateway_with_nothing_installed(tmp_path, monkeypatch, status, reason):
    asked = []

    class Gateway(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            asked.append((self.path, self.headers['authorization'],
                          json.loads(self.rfile.read(int(self.headers['content-length'])))))
            body = json.dumps(message('{"nudge":false}')).encode()
            self.send_response(status)
            self.send_header('content-length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    (tmp_path / 'client.key').write_text('value\n')
    server = http.server.HTTPServer(('127.0.0.1', 0), Gateway)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    monkeypatch.setattr(lml_screen, 'settings', lambda: {
        **lml_screen.SETTINGS, 'base_url': f'http://127.0.0.1:{server.server_port}/', 'key_file': str(tmp_path / 'client.key')})
    try:
        if reason:
            with pytest.raises(ScreenFailed) as failure:
                ASK('Is this right?')
            assert failure.value.reason == reason
        else:
            assert parse(ASK('Is this right?')) == {'nudge': False}
    finally:
        server.shutdown()
        server.server_close()
    path, key, body = asked[0]
    assert (path, key, body['messages']) == ('/v1/messages', 'Bearer value', [{'role': 'user', 'content': 'Is this right?'}])


def test_hung_credential_lookup_is_killed_at_the_deadline(tmp_path, monkeypatch):
    tool = tmp_path / 'cc-secret'
    tool.write_text('#!/bin/sh\nsleep 30 &\nwait\n')
    tool.chmod(0o755)
    monkeypatch.setattr('lml_screen.SECRET_TOOL', tool)
    start = time.monotonic()
    with pytest.raises(ScreenFailed):
        credential('NAME', 0.5)
    assert time.monotonic() - start < 3


def test_credential_lookup_returns_the_trimmed_value(tmp_path, monkeypatch):
    tool = tmp_path / 'cc-secret'
    tool.write_text('#!/bin/sh\nprintf "  value-for-%s\\n" "$1"\n')
    tool.chmod(0o755)
    monkeypatch.setattr('lml_screen.SECRET_TOOL', tool)
    assert credential('NAME', 5) == 'value-for-NAME'


def test_detached_lookup_child_cannot_hold_the_deadline_open(tmp_path, monkeypatch):
    tool = tmp_path / 'cc-secret'
    tool.write_text('#!/bin/sh\npython3 -c "import os, time; os.setsid(); time.sleep(6)" &\nwait\n')
    tool.chmod(0o755)
    monkeypatch.setattr('lml_screen.SECRET_TOOL', tool)
    start = time.monotonic()
    with pytest.raises(ScreenFailed):
        credential('NAME', 0.5)
    assert time.monotonic() - start < 3


def test_screen_gives_up_at_the_wall_clock_deadline(monkeypatch):
    def hung(prompt, **kwargs):
        time.sleep(5)
    monkeypatch.setattr(lml_screen, 'ask', hung)
    start = time.monotonic()
    with pytest.raises(ScreenFailed) as failure:
        screen('prompt', deadline_s=0.2)
    assert failure.value.reason == 'timeout'
    assert time.monotonic() - start < 2


def test_screen_returns_the_parsed_reply_and_passes_errors_through(monkeypatch):
    monkeypatch.setattr(lml_screen, 'ask', lambda prompt, **kwargs: message('{"nudge":false}'))
    assert screen('prompt') == {'nudge': False}
    def failing(prompt, **kwargs):
        raise ScreenFailed('api_429')
    monkeypatch.setattr(lml_screen, 'ask', failing)
    with pytest.raises(ScreenFailed) as failure:
        screen('prompt')
    assert failure.value.reason == 'api_429'
