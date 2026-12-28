#!/bin/sh
# Every test, in four processes. With arguments (files, -k ...), only those, in one process, since a file or two ends
# sooner than the workers start; add `-n 4` to spread them too.
set -eu
cd "$(dirname "$0")/.."
# Four, not `-n auto`: it is what CI's Linux machine has, and auto would take every core of a machine others share.
# worksteal, because a few slow tests sit next to each other in one file.
[ "$#" -eq 0 ] && set -- -n 4 --dist worksteal mini/tests
limit=
for tool in timeout gtimeout; do
    if command -v "$tool" >/dev/null 2>&1; then limit="$tool 180"; break; fi
done
# shellcheck disable=SC2086
exec $limit uv run -q --no-project --python 3.12 --with pytest --with pytest-xdist pytest -q -p no:cacheprovider "$@"
