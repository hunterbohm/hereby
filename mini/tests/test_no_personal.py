import os
import re
import subprocess
import warnings
from bisect import bisect_right
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[2]
# The owner's name, already in LICENSE. Client and people names never go in this repo, not even here: this repo has a
# public copy. The scan reads them, one per line, from the file HEREBY_PRIVATE_NAMES names, or from
# ~/.config/hereby/private-names.txt, and checks them too where that file exists.
NAMES = ['hun' + 'ter']
HOLDER = {'LICENSE': 'Copyright (c) 2026 Hun' + 'ter Bohm'}


def private_source(env, home):
    """A file that HEREBY_PRIVATE_NAMES names must exist and list a name, so a typo or an unexpanded ~ fails the scan
    instead of skipping it. Only the default file may be missing."""
    if env is None:
        return home / '.config' / 'hereby' / 'private-names.txt', False
    return Path(env), True


def private_names(file, required=False):
    if not required and not file.exists():
        return []
    try:
        text = file.read_text()
    except (OSError, UnicodeDecodeError) as error:
        raise AssertionError(f'HEREBY_PRIVATE_NAMES is set to "{file}", which is missing or unreadable') from error
    names = [line for line in (line.strip() for line in text.splitlines()) if line and not line.startswith('#')]
    if required and not names:
        raise AssertionError(f'HEREBY_PRIVATE_NAMES is set to "{file}", which lists no names')
    return names


def terms_of(names, private=False):
    """A name matches in any case. A name of several words also matches with any run of spaces, line breaks, - or _
    between its words, or nothing. A private name is reported by its number in the private file, never by its text."""
    return [(re.compile('[\\s_-]*'.join(map(re.escape, re.split(r'[\s_-]+', name.strip()))), re.IGNORECASE),
             f'private term #{index}' if private else None) for index, name in enumerate(names, 1)]


TERMS = terms_of(NAMES)


def candidates(root):
    listed = subprocess.run(['git', 'ls-files', '--cached', '--others', '--exclude-standard', '-z'], cwd=root,
                            capture_output=True, check=True).stdout.decode().split('\0')
    return [name for name in listed if name and (root / name).is_file()]


def labels(terms):
    return ', '.join(dict.fromkeys(label for _, label in terms if label))


def offenders(root, names, terms=TERMS):
    found = []
    for name in names:
        in_name = [term for term in terms if term[0].search(name)]
        hidden = any(label for _, label in in_name)
        if in_name:
            found.append(f'a file name: {labels(in_name)}' if hidden else f'{name}: the file name')
        shown = f'(a file named with {labels(in_name)})' if hidden else name
        try:
            text = (root / name).read_text()
        except UnicodeDecodeError:
            continue
        lines = text.split('\n')
        starts, offset = [], 0
        for line in lines:
            starts.append(offset)
            offset += len(line) + 1
        hits, secret = {}, {}
        for term in terms:
            for match in term[0].finditer(text):
                first = bisect_right(starts, match.start()) - 1
                last = bisect_right(starts, max(match.end() - 1, match.start())) - 1
                if first == last and lines[first].strip() == HOLDER.get(name):
                    continue
                hits.setdefault(first, []).append(term)
                if term[1]:
                    for line in range(first, last + 1):
                        secret.setdefault(line, []).append(term)
        for first in sorted(hits):
            # A line that holds any part of a private name shows only its labels, never its text.
            hidden_line = secret.get(first)
            found.append(f'{shown}:{first + 1}: ' + (labels(hidden_line) if hidden_line else lines[first].strip()[:80]))
    return found


def test_no_tracked_file_names_a_person_or_client():
    # Not Path.home(), which conftest.py makes an empty folder.
    file, required = private_source(os.environ.get('HEREBY_PRIVATE_NAMES'), Path(os.environ['HEREBY_TESTS_REAL_HOME']))
    extra = private_names(file, required)
    if not extra:
        warnings.warn(f'no private names at {file}, so client and people names were not checked')
    # Computed outside the assert, so pytest's failure report shows only the redacted list, never the private names.
    found = offenders(REPO, candidates(REPO), TERMS + terms_of(extra, private=True))
    assert not found, '\n'.join(found)


def test_the_scan_adds_the_private_names_skips_comments_and_never_prints_them(tmp_path):
    repo, outside = tmp_path / 'repo', tmp_path / 'outside'
    repo.mkdir()
    outside.mkdir()
    subprocess.run(['git', 'init', '-q'], cwd=repo, check=True)
    file = outside / 'private-names.txt'
    file.write_text('# invented names for this test\n\nZorblax Studio\nquux.io\n')
    names = private_names(file, required=True)
    assert names == ['Zorblax Studio', 'quux.io']
    (repo / 'a.md').write_text('Met ZORBLAX STUDIO today\n')
    (repo / 'b.md').write_text('quuxaio is a different word\n')
    (repo / 'c.md').write_text('mail quux.io\n')
    (repo / 'd.md').write_text('clean\nruns at zorblax\nstudio and zorblax-studio and ZorblaxStudio\n')
    (repo / 'Zorblax Studio.md').write_text('Zorblax Studio\n')
    found = offenders(repo, candidates(repo), TERMS + terms_of(names, private=True))
    assert found == ['a file name: private term #1', '(a file named with private term #1):1: private term #1',
                     'a.md:1: private term #1', 'c.md:1: private term #2', 'd.md:2: private term #1',
                     'd.md:3: private term #1']
    assert not any(re.search('zorblax|quux', entry, re.IGNORECASE) for entry in found)
    assert offenders(repo, candidates(repo)) == []
    (repo / 'e.md').write_text(f'met zorblax\nstudio with {NAMES[0]}\n')
    tail = offenders(repo, ['e.md'], TERMS + terms_of(names, private=True))
    assert tail == ['e.md:1: private term #1', 'e.md:2: private term #1']


def test_a_named_private_file_must_exist_and_list_a_name(tmp_path):
    home = tmp_path / 'home'
    home.mkdir()
    default, required = private_source(None, home)
    assert (default, required) == (home / '.config' / 'hereby' / 'private-names.txt', False)
    assert private_names(default, required) == []
    for env in [str(home / 'typo.txt'), '~/.config/hereby/private-names.txt', '', str(home)]:
        with pytest.raises(AssertionError, match='missing or unreadable'):
            private_names(*private_source(env, home))
    empty = tmp_path / 'empty.txt'
    empty.write_text('# only a comment\n\n')
    with pytest.raises(AssertionError, match='lists no names'):
        private_names(*private_source(str(empty), home))


def test_the_scan_fails_on_each_name(tmp_path):
    subprocess.run(['git', 'init', '-q'], cwd=tmp_path, check=True)
    for index, name in enumerate(NAMES):
        (tmp_path / f'note{index}.txt').write_text(f'a line that names {name.title()}\nand a clean line\n')
    (tmp_path / 'clean.txt').write_text('nothing personal here\n')
    found = offenders(tmp_path, candidates(tmp_path))
    assert len(found) == len(NAMES) and all(entry.startswith('note') for entry in found)


def test_the_scan_catches_a_name_in_a_file_name(tmp_path):
    subprocess.run(['git', 'init', '-q'], cwd=tmp_path, check=True)
    (tmp_path / f'{NAMES[0]}.plist').write_text('clean\n')
    assert offenders(tmp_path, candidates(tmp_path)) == [f'{NAMES[0]}.plist: the file name']


def test_only_the_license_holder_line_is_allowed(tmp_path):
    subprocess.run(['git', 'init', '-q'], cwd=tmp_path, check=True)
    (tmp_path / 'LICENSE').write_text(HOLDER['LICENSE'] + '\n')
    (tmp_path / 'README.md').write_text(HOLDER['LICENSE'] + '\n')
    assert offenders(tmp_path, candidates(tmp_path)) == ['README.md:1: ' + HOLDER['LICENSE']]


def test_every_launch_agent_uses_the_recorder_prefix():
    plists = sorted(REPO.glob('*/LaunchAgent/*.plist'))
    assert len(plists) == 4
    for plist in plists:
        assert plist.name.startswith('sh.hereby.recorder'), plist
        assert f'<string>{plist.stem}</string>' in plist.read_text(), plist
