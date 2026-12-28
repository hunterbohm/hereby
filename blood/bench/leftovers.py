"""What a case left running, told by the folder it runs in, so another run of the same check on this machine is not counted."""
import os, subprocess
from pathlib import Path


def folder_of(pid):
    """Where a process runs; nothing once it has ended."""
    if Path('/proc').exists():
        try: return os.readlink(f'/proc/{pid}/cwd')
        except OSError: return ''
    return subprocess.run(['/usr/sbin/lsof', '-a', '-p', pid, '-d', 'cwd', '-Fn'], capture_output=True, text=True).stdout


def left_running(pattern, folder):
    found = subprocess.run(['pgrep', '-f', pattern], capture_output=True, text=True).stdout.split()
    return sum(str(folder) in folder_of(pid) for pid in found)
