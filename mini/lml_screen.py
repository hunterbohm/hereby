import http.client
import json
import os
import queue
import signal
import subprocess
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

from lml_common import config

SETTINGS = {'model': 'claude-haiku-5-5', 'base_url': 'http://127.0.0.1:8317', 'secret': 'CLIPROXY_API_KEY',
            'auth': 'bearer'}
DEADLINE_S = 10
SECRET_TOOL = Path.home() / '.local/bin/cc-secret'


class ScreenFailed(Exception):
    def __init__(self, reason):
        super().__init__('Meeting screen failed: ' + reason)
        self.reason = reason


def settings():
    value = config().get('screen')
    return {**SETTINGS, **(value if isinstance(value, dict) else {})}


def key(chosen, timeout):
    """The key: from the file `key_file` names, else from the credential tool by its name."""
    path = chosen.get('key_file')
    if not isinstance(path, str) or not path:
        return credential(chosen['secret'], timeout)
    try:
        value = Path(path).expanduser().read_text(encoding='utf-8').strip()
    except (OSError, ValueError, RuntimeError):
        raise ScreenFailed('credential') from None
    if not value:
        raise ScreenFailed('credential')
    return value


def credential(name, timeout):
    # Hermes scrubs secrets from cron script environments, so the key is fetched per check.
    path = os.environ.get('PATH') or '/usr/bin:/bin'
    env = dict(os.environ, PATH=path + ':/usr/local/bin:/opt/homebrew/bin')
    try:
        process = subprocess.Popen([str(SECRET_TOOL), name], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                   text=True, env=env, start_new_session=True)
    except OSError:
        raise ScreenFailed('credential') from None
    try:
        value, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        # The lookup's own children would otherwise hold the pipe open past the deadline.
        os.killpg(process.pid, signal.SIGKILL)
        process.wait()
        process.stdout.close()
        raise ScreenFailed('credential') from None
    if process.returncode or not value.strip():
        raise ScreenFailed('credential')
    return value.strip()


def ask(prompt, *, deadline_s=DEADLINE_S, options=None):
    deadline = time.monotonic() + deadline_s
    chosen = settings()
    bearer = key(chosen, max(0.5, deadline - time.monotonic()))
    remaining = deadline - time.monotonic()
    if remaining <= 0.5:
        raise ScreenFailed('timeout')
    body = {'model': chosen['model'], 'max_tokens': 4096, 'thinking': {'type': 'adaptive'},
            'messages': [{'role': 'user', 'content': prompt}], **(options or {})}
    request = urllib.request.Request(chosen['base_url'].rstrip('/') + '/v1/messages', data=json.dumps(body).encode(),
                                     headers={'content-type': 'application/json', 'anthropic-version': '2026-10-21',
                                              'authorization': 'Bearer ' + bearer})
    try:
        with urllib.request.urlopen(request, timeout=remaining) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raise ScreenFailed(f'api_{exc.code}') from None
    except TimeoutError:
        raise ScreenFailed('timeout') from None
    except (urllib.error.URLError, http.client.HTTPException, OSError) as exc:
        raise ScreenFailed('timeout' if isinstance(getattr(exc, 'reason', None), TimeoutError) else 'api') from None
    return json.loads(raw)


def parse(message):
    if message.get('stop_reason') != 'end_turn':
        raise ScreenFailed('stop_' + str(message.get('stop_reason')))
    text = ''.join(block['text'] for block in message.get('content') if block.get('type') == 'text')
    try:
        value = json.JSONDecoder().raw_decode(text, text.index('{'))[0]
    except ValueError:
        raise ScreenFailed('format') from None
    if type(value.get('nudge')) is not bool:
        raise ScreenFailed('format')
    return value


def screen(prompt, *, deadline_s=DEADLINE_S):
    # urllib's timeout is per wait for the network, so a daemon thread enforces the wall-clock cap.
    result = queue.SimpleQueue()
    def run():
        try:
            result.put(parse(ask(prompt, deadline_s=deadline_s)))
        except Exception as exc:
            result.put(exc)
    threading.Thread(target=run, daemon=True).start()
    try:
        value = result.get(timeout=deadline_s + 0.5)
    except queue.Empty:
        raise ScreenFailed('timeout') from None
    if isinstance(value, Exception):
        raise value
    return value
