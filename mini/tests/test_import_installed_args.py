"""import/scripts/installed-args.py: what import/scripts/install.sh keeps from the installed agents on a reinstall."""
import plistlib
import subprocess
import sys
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "import" / "scripts" / "installed-args.py"


def installed(home, label, arguments):
    agents = home / "Library" / "LaunchAgents"
    agents.mkdir(parents=True, exist_ok=True)
    with open(agents / f"{label}.plist", "wb") as handle:
        plistlib.dump({"Label": label, "ProgramArguments": arguments}, handle)


def read(home):
    output = subprocess.run([sys.executable, str(SCRIPT), str(home)], capture_output=True, text=True, check=True).stdout
    return output.split("\n")[:2]


def test_a_reinstall_keeps_the_installed_cutoff_and_inbox(tmp_path):
    installed(tmp_path, "sh.hereby.recorder.import.phone",
              ["/x/hereby-import", "phone", "--since", "2026-10-24", "--push", "--quiet"])
    installed(tmp_path, "sh.hereby.recorder.import.inbox",
              ["/x/hereby-import", "inbox", "/some/Inbox Folder", "--push", "--quiet"])
    assert read(tmp_path) == ["2026-10-24", "/some/Inbox Folder"]


def test_a_first_install_finds_nothing_to_keep(tmp_path):
    assert read(tmp_path) == ["", ""]


def test_the_installer_prefers_the_installed_values_over_its_defaults():
    text = (SCRIPT.parent / "install.sh").read_text()
    assert '${LML_IMPORT_SINCE:-${installed_since:-$(date +%F)}}' in text
    assert text.index("installed-args.py") > text.index("migrate-names.sh")
