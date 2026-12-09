#!/usr/bin/env python3
"""Prints the importer's installed --since date and inbox folder, one per line, empty where no agent holds one.
import/scripts/install.sh keeps them on a reinstall, so pending calls from before the reinstall date still import."""
import os, plistlib, sys

agents = os.path.join(sys.argv[1], 'Library', 'LaunchAgents')

def arguments(label):
    try:
        with open(os.path.join(agents, label + '.plist'), 'rb') as handle:
            return plistlib.load(handle).get('ProgramArguments', [])
    except (OSError, plistlib.InvalidFileException):
        return []

phone = arguments('sh.hereby.recorder.import.phone')
inbox = arguments('sh.hereby.recorder.import.inbox')
print(phone[phone.index('--since') + 1] if '--since' in phone[:-1] else '')
print(inbox[inbox.index('inbox') + 1] if 'inbox' in inbox[:-1] else '')
