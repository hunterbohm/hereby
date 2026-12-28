# Hereby's helpers in Blood

A port of `mini/` to [Blood](https://github.com/anomalyco/blood) 0.0.19, one command at a time. Nothing installs or runs
it yet: the Python commands in `mini/` are still the ones in use.

| Python command | Here |
|---|---|
| `live-meeting-receive` | `hereby-helpers receive` |
| `live-meeting-done` | `hereby-helpers done` |
| `live-meeting-forget` | `hereby-helpers forget` |
| `live-meeting-ask` | `hereby-helpers ask` |
| `live-meeting-quick` | `hereby-helpers quick` |
| `live-meeting-phone` | `hereby-helpers phone-answer` |
| `live_meeting_nudge.py` | `hereby-helpers nudge` |
| `live_meeting_brief.py` | `hereby-helpers brief`. It still needs a Python (`$HEREBY_PYTHON`, else the first `python3`), for the user's own calendar collector is one |
| `lml_supervise.py` | `hereby-helpers supervise`, which the others start for every chat |
| `live-meeting-sync-status` | `hereby-helpers sync-status`, and `status [--now TIME]` to print the feed only |
| `hereby-job` | `hereby-helpers job` |
| `live_meeting_health.py` | `hereby-helpers health` |
| `auto_update.py` | `hereby-helpers auto-update` |
| `live-meeting-phone-sync` | `hereby-helpers phone-sync` |
| `hereby-cli` | `hereby-helpers cli` |
| `meeting-bot` | `hereby-helpers bot`. It reads the calendar as `brief` does |

`scripts/build` makes `build/hereby-helpers`.

## Check it against Python

`scripts/compare` runs all of these but the last few, as CI does on every pull request; `scripts/compare mac` runs the ones
for what macOS does differently. A Python that is kept waiting by a busy machine can give up where the Blood program did
not, so run a check again by itself before believing a difference in `answers.py` or `supervise.py`.

| Command | What it compares |
|---|---|
| `HEREBY_HELPERS=$PWD/build/hereby-helpers sh ../mini/run_tests.sh` | The tests of the ported commands, run on this program |
| `python3 bench/receive.py parity 250` | What `receive` says, exits with and leaves on disk, for random calls |
| `python3 bench/meetings.py parity 200` | The same for `done` and `forget`, and what they ask of a made-up `hermes` |
| `python3 bench/jobs.py parity 320` | Jobs, installs, the health check and `hereby-cli`, in made-up homes with made-up `crontab`, `launchctl` and `hermes` |
| `python3 bench/auto_update.py parity 240` | The updater, on throwaway repositories with a made-up `gh` |
| `python3 bench/phone_feed.py parity 300` | What `phone-sync` pushes, and what it remembers, over several runs |
| `python3 bench/note_cases.py 6000 > build/cases.jsonl; build/hereby-helpers selftest build/cases.jsonl` | Dates, Markdown and front matter |
| `python3 bench/patterns.py 80 > build/patterns.jsonl; build/hereby-helpers selftest build/patterns.jsonl` | What every regular expression in `mini/` finds, in text made to fit it |
| `python3 bench/speech.py 9000 > build/speech.jsonl; build/hereby-helpers selftest build/speech.jsonl` | Numbers in speech, exactly, and who said what. Rows with full-width digits (`１２`) differ, about one in fifteen: `helpers.pattern` reads only 0 to 9 as digits |
| `python3 bench/answers.py parity 400` | `ask`, `quick`, `phone-answer` and `nudge` on random calls: every prompt and API request to the byte, what they say and what they leave on disk |
| The same with `limits 0` | What is left running, and how long the meeting stays locked, when a model, a key or the API hangs or the command is killed |
| `python3 bench/supervise.py` | `supervise`: exits, signals, the deadline, what is left running, and its time |
| `python3 bench/brief.py parity 250` | `brief`, twice on each random calendar, set of notes and store of old meetings |
| `python3 bench/web.py` | Web requests, sent to a server it makes itself |
| `python3 bench/boards.py 2500 > build/boards.jsonl; build/hereby-helpers selftest build/boards.jsonl` | The whiteboard's rules: what a spoken line asks for, and what each edit does to a board |
| `python3 bench/brain.py commands 60`, `calls 40`, `waits` | Carrying out whiteboard commands and following a call, against a room and a model it makes itself: every request, answer and file |
| `python3 bench/bot.py parity 100`, `boards 60`, `args 20000` | `bot` on made-up calls, each side with its own made-up bot service, calendar, `hermes` and importer, on a clock that stands still (`bench/clock.c`, so Linux only): every request, file, message and exit status. Run it with Python 3.12 |
| `python3 bench/status.py 30` | The status feed on this machine's own meetings. It reads only, and names the fields that differ, never their text |

`bench/receive.py speed 80`, `bench/answers.py speed 30`, `bench/brief.py speed 30`, `bench/brain.py time 31`,
`bench/bot.py speed 30`, `bench/status.py`, and `speed 40` on the jobs, updater and phone checks also time both. Set
`BENCH_DIR` to a folder on a real disk for `receive`: on a memory disk its flushes cost nothing, and the difference looks
far bigger than it is.

## Timings

Medians from 27 December 2026, with every outside service made up and answering at once (`bench/stand_in.c`), so what is
left is Hereby's own work and the starting of programs. The first group is from the M-series Mac mini that runs Hereby, the
second from a busy Linux laptop. `done`, `forget` and `brief` were timed while the mini was busier than for the rest.

| Mac mini | Python | Blood | |
|---|---|---|---|
| `receive` | 38.9 ms | 4.0 ms | 10x |
| `done` | 82.8 ms | 13.0 ms | 6x |
| `ask`, up to the model | 76.5 ms | 7.9 ms | 10x |
| `quick`, up to the model | 83.8 ms | 7.5 ms | 11x |
| `phone-answer`, up to the model | 85.2 ms | 7.7 ms | 11x |
| `nudge` | 736 ms | 19.2 ms | 38x |
| `phone-sync`, nothing changed | 43.9 ms | 3.8 ms | 12x |
| `phone-sync`, nothing changed, 400 notes | 145 ms | 23.0 ms | 6x |
| `forget` | 65.0 ms | 9.7 ms | 7x |
| `brief`, first run on a calendar | 100 ms | 69.5 ms | 1.4x |
| `brief`, run again with nothing new | 72.1 ms | 41.5 ms | 1.7x |

| Linux laptop | Python | Blood | |
|---|---|---|---|
| `job`, a script that does nothing | 121 ms | 11.3 ms | 11x |
| `health` | 89.1 ms | 1.3 ms | 68x |
| `auto-update`, nothing new | 205 ms | 28.6 ms | 7x |
| `bot tick` | 137 ms | 1.6 ms | 87x |
| `bot join` | 119 ms | 7.0 ms | 17x |
| `bot file` | 365 ms | 28.4 ms | 13x |
| `bot board`, one change | 130 ms | 10.1 ms | 13x |
| `bot follow`, a whole call | 210 ms | 60.2 ms | 3.5x |
| A whiteboard command, up to "drawing" | 2.5 ms | 1.1 ms | 2x |
| A whiteboard edit, up to "done" | 10.2 ms | 6.2 ms | 1.6x |

Starting any program takes 2 to 3 ms on the mini, `true` included. `brief` and `follow` start a Python for the calendar
collector, `forget` starts Hermes for each chat, `done` runs your command, `auto-update` starts Git, and a whiteboard edit is six requests. Reading a
real week of three calendars took the collector 2.7 s. `hereby-cli --which` is a shell script today, and takes 1.6 ms there
and 1.8 ms here.
