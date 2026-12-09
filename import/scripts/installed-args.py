#!/usr/bin/env python3
"""Prints the importer's installed --since date and inbox folder, one per line, empty where no agent holds one.
import/scripts/install.sh keeps them on a reinstall, so pending calls from before the reinstall date still import."""
import os, plistlib, sys

agents = os.path.join(sys.argv[1], 'Library', 'LaunchAgents')

def arguments(label):
    """An agent that is not installed holds nothing. One that cannot be read stops the reinstall, because guessing
    would reset --since to today and silently skip every pending call from before."""
    path = os.path.join(agents, label + '.plist')
    try:
        with open(path, 'rb') as handle:
            return plistlib.load(handle).get('ProgramArguments', [])
    except FileNotFoundError:
        return []
    except Exception as error:
        sys.exit(f'installed-args.py: cannot read {path}: {error}')

phone = arguments('sh.hereby.recorder.import.phone')
inbox = arguments('sh.hereby.recorder.import.inbox')
print(phone[phone.index('--since') + 1] if '--since' in phone[:-1] else '')
print(inbox[inbox.index('inbox') + 1] if 'inbox' in inbox[:-1] else '')
