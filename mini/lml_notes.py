"""Reading the user's meeting notes: front matter, sections, plain text, and where filed meetings live."""
import re
from datetime import datetime
from pathlib import Path

import lml_settings

MEETINGS = '06 - Contacts/Meetings'
LINE = 140
BULLET = re.compile(r'^[ \t]*(?:>[ \t]*)*(?:[-*+]|\d+\.)[ \t]+')


def meetings_dir(vault, settings=None):
    """The filed meeting notes: settings.meeting_notes when set, else the vault's meetings folder."""
    settings = settings or lml_settings.load()
    return settings.meeting_notes or Path(vault) / MEETINGS


def as_dict(value):
    return value if isinstance(value, dict) else {}


def read_text(path):
    """A file's text, or '' when it cannot be read."""
    try:
        return Path(path).read_text(encoding='utf-8')
    except (OSError, ValueError):
        return ''


def stamp(moment, tz):
    return moment.astimezone(tz).isoformat(timespec='seconds')


def front_text(text):
    """A note's raw front matter block, without the --- lines."""
    match = re.match(r'---\n(.*?\n)---[ \t]*(?:\n|$)', text, re.S)
    return match.group(1) if match else ''


def _scalar(front, key):
    match = re.search(rf'^{key}:[ \t]*(.*)$', front, re.M)
    return match.group(1).strip().strip('"\'') if match else ''


def note_times(front, tz):
    """(start, end) from a front matter block's start/end, in `tz` when they carry no zone; None when unreadable."""
    start_s = _scalar(front, 'start')
    try:
        start, end = (datetime.fromisoformat(value) for value in (start_s, _scalar(front, 'end') or start_s))
    except ValueError:
        return None
    return tuple(t if t.tzinfo else t.replace(tzinfo=tz) for t in (start, end))


def plain(text):
    """Markdown and Obsidian links reduced to one line of plain words."""
    text = re.sub(r'!\[\[[^\]]*\]\]', ' ', text)
    text = re.sub(r'\[\[([^\]|]*)\|([^\]]*)\]\]', r'\2', text)
    text = re.sub(r'\[\[([^\]]*)\]\]', lambda m: m.group(1).split('#')[0].split('/')[-1], text)
    text = re.sub(r'\[([^\]]*)\]\([^)]*\)', r'\1', text)
    text = re.sub(r'(?m)^[ \t]*(?:>[ \t]*)*(?:\[![^\]]*\][+-]?[ \t]*)?(?:#+[ \t]+|[-*+][ \t]+(?:\[.\][ \t]+)?|\d+\.[ \t]+)?', '', text)
    text = re.sub(r'\*\*|__|~~|`|\*', '', text)
    return ' '.join(text.split())


def clip(text, limit=LINE):
    if len(text) <= limit:
        return text
    cut = text[:limit - 1]
    return (cut.rsplit(' ', 1)[0] if ' ' in cut[limit // 2:] else cut).rstrip(' ,;:.') + '…'


def section_items(text):
    """A section's bullets, one item each; a plain paragraph gives one item per sentence. Lead-ins ending in ':' are dropped."""
    chunks = []
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith('#'):
            chunks.append(None)
        elif BULLET.match(line) or not chunks or chunks[-1] is None:
            chunks.append([bool(BULLET.match(line)), line])
        else:
            chunks[-1].append(line)
    found = []
    for bullet, *lines in filter(None, chunks):
        words = plain('\n'.join(lines))
        found.extend([words] if bullet else re.split(r'(?<=[.!?])\s+(?=[A-Z0-9"“])', words))
    return [item for item in found if item and not item.endswith(':')]


def front_matter(text):
    values = {}
    if not text.startswith('---\n'):
        return values, text
    head, separator, body = text[4:].partition('\n---')
    if not separator:
        return values, text
    key = None
    for line in head.splitlines():
        item = re.match(r'^([\w-]+):\s*(.*)$', line)
        if item:
            key, value = item.groups()
            value = value.strip()
            if value.startswith('[') and value.endswith(']'):
                value = [x.strip().strip('"\'') for x in re.split(r',\s*(?![^\[]*\]\])', value[1:-1])]
            else:
                value = value.strip('"\'')
            values[key] = value
        elif key and line.strip().startswith('- '):
            if not isinstance(values[key], list):
                values[key] = []
            values[key].append(line.strip()[2:].strip('"\''))
    return values, body.lstrip('\n')


def section(body, names):
    match = re.search(r'^##\s+(?:' + '|'.join(map(re.escape, names)) + r')\s*\n(.*?)(?=^##\s|\Z)', body, re.M | re.S | re.I)
    return match.group(1).strip() if match else ''


def links(value):
    if isinstance(value, list):
        value = ' '.join(value)
    return {name.split('|')[0].split('/')[-1].casefold() for name in re.findall(r'\[\[([^\]]+)\]\]', value or '')}
