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


def test_an_unreadable_agent_stops_the_reinstall_instead_of_resetting_the_cutoff(tmp_path):
    agents = tmp_path / "Library" / "LaunchAgents"
    agents.mkdir(parents=True)
    (agents / "sh.hereby.recorder.import.phone.plist").write_text("<?xml version='1.0'?><plist><dict><key>Label")
    result = subprocess.run([sys.executable, str(SCRIPT), str(tmp_path)], capture_output=True, text=True)
    assert result.returncode != 0
    assert result.stdout == ""
    assert "sh.hereby.recorder.import.phone.plist" in result.stderr


def test_the_installer_reads_the_installed_values_where_a_failure_stops_it(tmp_path):
    """install.sh runs under set -e, which ignores a failure inside < <(...) but not in an assignment."""
    text = (SCRIPT.parent / "install.sh").read_text()
    line = next(line for line in text.splitlines() if "installed-args.py" in line)
    assert line.startswith('installed="$(python3 ') and line.endswith(')"')
    for output, expected in [("2026-10-24\n/some/Inbox\n", ["2026-10-24", "/some/Inbox"]), ("\n\n", ["", ""]),
                             ("2026-10-24\n\n", ["2026-10-24", ""])]:
        script = ('set -euo pipefail\ninstalled="$(printf %s "$OUTPUT")"\n'
                  + next(line for line in text.splitlines() if line.startswith("{ read -r installed_since"))
                  + '\nprintf "%s|%s" "$installed_since" "$installed_inbox"\n')
        result = subprocess.run(["bash", "-c", script], env={"OUTPUT": output, "PATH": "/usr/bin:/bin"},
                                capture_output=True, text=True, check=True)
        assert result.stdout.split("|") == expected


def test_the_installer_prefers_the_installed_values_over_its_defaults():
    text = (SCRIPT.parent / "install.sh").read_text()
    assert '${LML_IMPORT_SINCE:-${installed_since:-$(date +%F)}}' in text
    assert text.index("installed-args.py") > text.index("migrate-names.sh")
