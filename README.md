# Hereby

Hereby is a Mac menu bar app that records your meetings on your own machine, transcribes them on the device, and hands the finished transcript to your own agent. It listens to the call in your meeting app and to your microphone, writes a transcript with who said what, and runs a command you choose when the meeting ends. It sends nothing to a service run by its author. [Privacy](#privacy) lists every network request it makes.

## How each part ships

This repository holds three runtime surfaces that share protocol contracts and tests:

| Folder | What it is | How it ships |
|---|---|---|
| `mac/` (+ `import/`, `handoff/`) | Mac menu bar app and iPhone importer | Signed, notarized GitHub Releases (`mac/scripts/release.sh`); installed Macs auto-update every 6 hours when not on a call. |
| `mini/` (+ `hermes/`) | Python helpers and Hermes skills on the receiver host | `mini/auto_update.py` (one of Hereby's own timed jobs, which `mini/install.sh` schedules with launchd on macOS or the user's crontab elsewhere) fast-forwards to green-CI `origin/main` every 5 minutes when no recording or bot is active, self-checks, and rolls back on failure. |
| `bot/` | Meeting bot Cloudflare Worker, Chrome container, and live whiteboard | `.github/workflows/deploy-bot.yml` deploys on green-CI merges to `main` touching `bot/` (test copy -> smoke check -> active-call guard -> production -> automatic rollback on failure). See `bot/README.md`. |

## What it records

- Your microphone and the audio of the meeting app, only while a meeting app you listed is on a call. The default list is Zoom, Google Meet in common browsers, FaceTime, Teams, Slack huddles, Discord, and Webex. Change it with `meeting_apps` in the settings file.
- Hereby transcribes both sides on the Mac with Apple's speech model. The transcript is a plain `transcript.jsonl` per meeting, in `~/Library/Application Support/Hereby/sessions/`.
- The other side's audio stays on the Mac only until its speakers are labeled, then it is deleted. Speaker labeling runs on the Mac with open models that download on first use (see `THIRD-PARTY-NOTICES.md`). No voiceprints are kept: Hereby stores who spoke when, never a voice profile.
- Finished meetings are deleted after `retention_days` (14 by default).

## Privacy

Recording, transcription and speaker labeling all run on the Mac. Hereby has no account, no analytics and no crash reporting. With the default settings, audio, transcripts and screen pictures never leave the Mac. They leave it only for a place you set up yourself: your second machine (`ssh_host`), a command you name (`done_command`, `agent_command`), or the model gateway that Read screen sends a screen picture and recent transcript lines to (`base_url` under `screen`, which is on the Mac itself by default but can name another machine).

### Every request the Mac app makes

| What | Destination | When | What is sent | How to turn it off |
|---|---|---|---|---|
| Update check, downloaded app | `appcast.json` on this repository's latest GitHub Release, over HTTPS. The address is stamped into the app when it is released. | At launch and every hour the panel asks; Hereby fetches the file at most once every 6 hours. | A plain GET with no cookies and no identifiers. GitHub sees your IP address. | No setting stops the check. `auto_update = false` stops automatic installs only. To stop it, block it with a firewall, or build from source with a `local-build` tag. |
| Update download, downloaded app | The release zip the feed names, on GitHub Releases (HTTPS only). | When an update installs: by itself when no call is on, or when you click Update with `auto_update = false`. | A plain GET. Before installing, Hereby checks the zip's signature and runs macOS's Gatekeeper check (`spctl`), which can ask Apple about the app's notarization. | `auto_update = false`, then never click Update. |
| Update check, built from source | The `origin` remote of the clone the app was built from, with `git ls-remote --tags origin`. | At launch, then at most once a day. | Git's normal tag listing request, with your own git credentials if that remote needs them. Git never asks for a password. | Build at a tag that is not a release (`git tag local-build`); that build never checks. |
| Update install, built from source | The same `origin` remote, then the Swift package host (github.com, for FluidAudio) when the build needs packages it does not have. | Only when you click Update. | `git fetch --tags origin`, then `mac/scripts/build-app.sh`. | Do not click Update. |
| Speech model | Apple, through macOS (`AssetInventory`). | The first time Hereby transcribes, if the English speech model is not installed yet. | macOS downloads the model. Hereby sends no audio or text. | None: Hereby cannot transcribe without it. |
| Speaker models | `https://huggingface.co`, repository `FluidInference/speaker-diarization-coreml`, through FluidAudio 0.17.7. | When the first call is labeled, and again only if the files in `~/Library/Application Support/FluidAudio/Models` are missing or from another model version. | File downloads. No audio leaves the Mac. | None in settings. |
| Sync to your second machine | `ssh <ssh_host>`. | While a meeting records (new lines every 30 seconds), when it ends, when you Forget one or `retention_days` deletes one, and a status heartbeat every 60 seconds while Hereby runs. `hereby doctor` also runs `ssh <ssh_host> true`. | Each meeting's `transcript.jsonl`, `marks.jsonl`, `live.json`, `speakers.json` and `meta.json`. Never audio. The heartbeat holds the time, the app version, whether Hereby is idle, armed, recording or paused, the meeting's id, and whether the microphone and call audio work. | Leave `ssh_host` unset (the default). |
| Ask about this call and the live buttons, with `ssh_host` | `ssh <ssh_host>`, which runs the helpers in `mini/` there. | When you ask a question during a call or press a live button. | Your question, up to 40 recent transcript lines, and a JPEG of the screen under the pointer (the overlay left out). If that answer fails, the question is sent again alone. | Leave `ssh_host` unset. `screen_context = false` sends the screen only when you press Read screen. |
| Ask about any meeting, with `ssh_host` | `ssh <ssh_host>`, which runs the helpers in `mini/` there. | When you ask. | Your question only. | Leave `ssh_host` unset. |
| Notetaker buttons, with `ssh_host` | `ssh <ssh_host>`, which runs `meeting-bot` there. | When you press opt in, opt out, or chat on or off for a calendar meeting. | The calendar meeting's key. | Leave `ssh_host` unset; the buttons then send nothing. |
| Ask about this call and the live buttons other than Read screen, with no `ssh_host` | The command in `agent_command`, run on the Mac. Where it connects is up to that command. | When you ask a question during a call or press a live button. | The question and the call's transcript on its standard input. Never a screen picture. | Leave `agent_command` unset; Ask is then off. |
| Ask about any meeting, with no `ssh_host` | The command in `agent_command`, run on the Mac, after Hereby searches your filed notes and runs `kb search` (or `$LML_KB_CMD`) if a `kb` command is on its PATH. Where those commands connect is up to them. | When you ask. | The question's search words to `kb`; then matching meeting notes from `meeting_notes` (or the vault), the `kb` results and the question to `agent_command`. | Leave `agent_command` unset; Ask is then off. |
| Read screen, with no `ssh_host` | `<base_url>/v1/messages`. `base_url` defaults to `http://127.0.0.1:8317`, a model gateway on the Mac itself, and can be changed under `screen` in `~/.config/live-meeting/config.json`. Its key comes from `~/.local/bin/cc-secret`. | Only when you press Read screen, and only when `agent_command` is set (without it, Ask and Read screen are off). | The screen picture, recent transcript lines and the question. | Leave `agent_command` unset, or do not press Read screen. Without that key tool, it stops before sending anything. |
| Done command | The command in `done_command`, run on the Mac when meetings stay on it. | When a meeting is filed. | The meeting's folder path. | The default, `handoff/hereby-handoff.sh`, only prints the transcript's path and connects to nothing. |
| iPhone call importer | `ssh <ssh_host>`, only with `hereby-import --push`. Its two LaunchAgents pass `--push`. | When a run finds a call it has not sent yet. The agents run when they load, every 15 minutes, and when the inbox folder or Apple Notes' database changes; a run with nothing new connects to nothing. | Each imported call's `meta.json` and `transcript.jsonl`, then a done signal. Never audio. | Run `hereby-import` without `--push`, or do not load its agents. It never downloads a speech model. |

Links you click in the panel, such as a meeting's join link or a System Settings page, open in your browser or in System Settings; Hereby itself fetches nothing for them. Building from source also downloads FluidAudio from github.com once, and the Python tests download Python, pytest and pytest-xdist through `uv`.

GitHub keeps download counts for each release file, which the author can see as totals. That is the only trace a Hereby install leaves with its author.

### The optional parts

`mini/` and `bot/` run only if you install them, on machines and accounts you own. They make their own requests:

- **`mini/`, on your second machine.** It receives the Mac's files over ssh and runs `done_command` there when a meeting is filed. Hereby schedules its own timed jobs there (see [Timed jobs on the second machine](#timed-jobs-on-the-second-machine)); Hermes schedules none of them. Ask and nudges ask Hermes, which calls the model provider you set up in it; with `agent_command` set there, that command answers instead. A nudge shows only in Hereby's live call window on the Mac; it is never sent to a phone. Alerts and the notetaker's messages go out with `hermes send`, on the channel you set up in Hermes. Live answers send the question, transcript lines, the meeting's brief (calendar, vault and email context), and the screen picture when the Mac sent one, straight to the model gateway named under `screen` in `~/.config/live-meeting/config.json` (by default `http://127.0.0.1:8317` on that machine; its key is in the file `key_file` names there, else comes from `~/.local/bin/cc-secret`); with `agent_command` set on that machine, only Read screen uses that gateway. Nudges first send new transcript lines and the meeting's brief there, text only, to decide whether to speak up. The whiteboard's edits go to the gateway in `board-model.json`, or through Hermes (or `agent_command`) when that file is absent. Ask about any meeting reads your filed meeting notes and runs `kb search` there. Meeting briefs run your `calendar_collector` script, which reads your calendar and your recent email threads with the meeting's people; their subjects and snippets go into the brief, which later goes into Ask and nudge prompts. `mini/auto_update.py` runs `git fetch` against the clone's `origin` and asks GitHub's API (`gh api`) whether CI passed, every 5 minutes. With the iPhone features set up, the iPhone jobs talk to Hereby Relay at `HEREBY_RELAY_URL`. `meeting-bot` calls the bot service at the address you put in its `service-url` file.
- **`bot/`, on your Cloudflare account.** A Worker starts a Chrome container that signs in to Google as your notetaker account and joins a Google Meet or Zoom call. When a Deepgram key is set, it streams the call's audio to Deepgram (`wss://api.deepgram.com/v1/listen`) while anyone else is in the call, to catch spoken commands. The live whiteboard page loads its scripts and fonts from `cdn.jsdelivr.net`, and the Chrome container fetches the camera tile's fonts from there too. Your mini downloads the call's recording from the Worker. See `bot/README.md`.

### Timed jobs on the second machine

`mini/install.sh` links the commands and schedules Hereby's timed jobs with the machine's own scheduler: one LaunchAgent each on macOS (`~/Library/LaunchAgents/sh.hereby.<name>.plist`), or a marked block in the user's crontab anywhere else. Each entry runs `hereby-job run <name>`. Run the installer again at any time; an entry that is already right is left alone, and `--dry-run` prints what it would do.

| Job | When | What it does | Scheduled when |
|---|---|---|---|
| `meeting-bot-tick` | every minute | Starts the notetaker for calls you picked and passes on its messages. | always |
| `health` | every minute | Tells you when a call is about to start, or has started, and Hereby is not recording it. | always |
| `auto-update` | every 5 minutes | `mini/auto_update.py`, above. | always |
| `meeting-brief` | every 5 minutes | Reads your calendar and writes the brief for a meeting about to start. | `calendar_collector` is set |
| `phone-sync` | every 5 minutes | Collects iPhone recordings from Hereby Relay and pushes briefs and filed meetings to it. | the Hereby CLI is installed, `HEREBY_RELAY_URL` is set and this machine is signed in to it (`hereby login`) |
| `phone-answer` | kept running, macOS only | Answers questions asked from the iPhone. | the same |
| `meeting-processing` | every hour | A net under `done_command`: runs your meeting-processing watcher and asks Hermes to file a meeting only when the watcher lists one still waiting. | the watcher script exists (`HEREBY_PROCESSING_SCRIPT`) |

The nudge check has no timer. `live-meeting-receive` starts it when new transcript lines arrive during a call, so it runs only while a call is live.

A job this machine is not set up for is not scheduled, and an entry left from an earlier install is removed. To run processing at the end of every meeting as well, set `done_command = "hereby-job run meeting-processing"`.

When a job fails three runs in a row, or stops running, you get one message about it, sent the same way as the health alerts (`hermes send` to the channel `HEREBY_BOT_DELIVER` names, `photon` unless you set it at install; `local` keeps messages in `jobs/messages.log` and sends nothing). You are not told again until that job has worked once, and at most once a day for any one job. Each job's last result and log are in `jobs/` under the storage root (`~/.local/state/live-meeting/jobs` by default).

**Coming from an install that used Hermes cron.** Hereby's jobs used to be Hermes cron jobs (`meeting-bot-tick`, `hereby-auto-update`, `hereby-phone-sync`, `listener-meeting-processing`, `live-meeting-brief`, `live-meeting-nudge`). The installer pauses each of them once Hereby's own entry for the same work is in place. It deletes nothing: `hermes cron resume <name>` brings one back, and `launchctl bootout gui/$(id -u)/sh.hereby.<name>` stops Hereby's entry.

## Consent

You are responsible for telling people they are being recorded. Many places require every person on a call to agree before it is recorded or transcribed, and some require it for anyone who is not you. Tell people at the start of the call, and do not record where the law or your host forbids it. The panel has a Not a meeting button that stops a recording and deletes it.

## Requirements

- A Mac running macOS 26 or later.
- To build it yourself instead of downloading it: Xcode or the Xcode Command Line Tools with Swift 6, `git`, `openssl`, and `python3` (all ship with the Command Line Tools). Install the tools with `xcode-select --install`.
- The downloaded app needs no developer tools, except that Ask and the live buttons, with no second machine set, run small Python helpers, which need `python3` from the Command Line Tools.
- Optional: a second machine you can reach with `ssh`, where meetings sync. Without one, meetings stay on the Mac, which is the default.

## Download the app

Each release on this repository's Releases page has `Hereby-vX.Y.Z.zip`: the app, signed with a Developer ID and notarized by Apple, so it opens without a warning.

1. Download the zip and open it. Make the folder `Applications` in your home folder if it is not there, and move `Hereby.app` into it, so it is at `~/Applications/Hereby.app`. Finder and System Settings show it as Hereby.
2. Run `~/Applications/Hereby.app/Contents/Resources/scripts/install.sh`. It writes the two LaunchAgents (`sh.hereby.recorder` and `sh.hereby.recorder.mic`) to `~/Library/LaunchAgents`, installs the mic helper, and prints the `launchctl bootstrap` command that starts Hereby. It starts nothing itself.
3. Run the printed command, then grant the permissions below when macOS asks.

The app updates itself from then on (see Update it).

## Permissions

When a permission Hereby needs is missing, it opens a small setup window by itself, with one Allow button per permission. Each button asks macOS as Hereby, so the app appears in System Settings > Privacy & Security, and each row turns on the moment the grant lands.

- Microphone, to hear you.
- System audio recording, to hear the other side of the call.
- Screen Recording, optional, so quick answers can see your screen (see below).
- Full Disk Access, only for the optional iPhone call importer in `import/`.

Run `hereby doctor` from the built app to see which are missing.

## Or build and sign it locally

Instead of downloading it, you can build and sign the app on your Mac. You or your own agent run these steps from a clean clone. Nothing here needs an Apple developer account: the signing certificate is a local self-signed one that `mac/scripts/sign.sh` makes once, so macOS keeps your permission grants across rebuilds.

```sh
git clone <this repository> hereby
cd hereby
git checkout "$(git tag --list 'v*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1)"
mac/scripts/build-app.sh
mac/scripts/install.sh
```

1. `git checkout` moves to the newest release, like `v2.13.0`. The build only runs on a tagged commit, because it stamps the app with the tag. To build unreleased code instead, tag it yourself (`git tag local-build`); that build never offers updates, since there is no release to compare it to.
2. `mac/scripts/build-app.sh` builds a release binary with Swift Package Manager, assembles `~/Applications/Hereby.app`, signs it with the local certificate, and prints the app path. The first build downloads FluidAudio 0.17.7 and takes a few minutes.
3. `mac/scripts/install.sh` writes the two LaunchAgents (`sh.hereby.recorder` and `sh.hereby.recorder.mic`) to `~/Library/LaunchAgents` and prints the `launchctl bootstrap` command that starts Hereby. It starts nothing itself. Run the printed command when you are ready.
4. Open System Settings and grant the permissions above when macOS asks.

Check the build with `~/Applications/Hereby.app/Contents/MacOS/hereby doctor`. To stop Hereby, run `launchctl bootout gui/$(id -u)/sh.hereby.recorder`.

## Update it

- **A downloaded app** checks for a newer release every six hours and installs it by itself when you are not on a call. A release that comes out during a call waits until the call ends. It fetches the new release's zip, checks it is signed with the app's update key and by the same developer, and that Apple notarized it, then swaps it in and restarts Hereby. Permissions carry over, because every release has the same identity. To install updates only when you click, set `auto_update = false` in `settings.toml`; the panel then shows "Update to v2.14.0" at the bottom of its list. The same link comes back if an install fails, and that release is not tried again on its own.
- **An app you built** checks about once a day and never installs by itself: the panel shows "Update to v2.14.0" at the bottom of its list. Nothing pops up. Click it when you are not on a call; it will not start during one. It remembers the folder you built it from and asks the place you cloned it from. The update downloads the release into that folder, builds it, and restarts Hereby. It will not start if you changed files in that folder, or if the folder is not on a release (for example, you are working on a branch). To update by hand instead, run `git fetch --tags`, `git checkout` the new tag, then `mac/scripts/build-app.sh`.

The panel says why when an update will not start. If an update fails, the panel shows where its log is: `~/Library/Application Support/Hereby/update/update.log`.

Releases are made with `mac/scripts/release.sh`; `mac/RELEASING.md` has the one-time setup.

## Settings

Copy `settings.example.toml` to `~/.config/hereby/settings.toml` and edit it. Every key is optional. The code names no one: without a file, no user name is set, meetings stay on the Mac, and the done command is `handoff/hereby-handoff.sh`.

### Which microphone

When a meeting app starts recording from the Mac's default input, the mic helper (`hereby-mic`) switches the default to the mic you want most, then leaves it alone until the next call. With no `mic_order` it picks by kind: a plugged-in mic (USB, Thunderbolt and the like) first, then the Mac's own, then anything else, and a Bluetooth headset's mic last, because recording from it switches the headset to call-quality audio. Virtual devices like BlackHole are never picked unless `mic_order` names them. To choose, open **Mic for calls** in Hereby's panel and click the mic you want first: Hereby saves it to `mic_order` in the settings file, changing only that line, and the helper uses it from the next call. The list is numbered in the order the helper tries them. A mic you chose that is unplugged keeps its place there, marked "Not connected", and the next one down is used until it is back. `hereby-mic --list` prints the connected mics in that order.

### With a tiling window manager

The call overlay floats above every window, so a tiler leaves it alone. Two settings make it fit in:

- `overlay_command` runs each time the overlay shows, hides, or changes style, so the tiler can keep windows beside the side strip instead of under it. HyprMac's `reserve` dispatcher does this; the example file has the line. Hereby frees the room again when the call ends and when it quits, and frees every screen when it starts, in case it stopped without saying so.
- `overlay_toggle_key` and `overlay_say_key` move the overlay's shortcuts off keys the tiler already uses, like Option-Return for a terminal.

### Reading the screen

During a call, every question in the overlay also sends a picture of the screen under the pointer, with the overlay left out, so answers can use a shared slide or the doc you have open. The Read screen button asks about the screen itself. It needs Screen Recording for Hereby in System Settings. Set `screen_context = false` to send the screen only when you press Read screen.

## When a meeting ends

A call counts as over once no meeting app has used audio for 15 seconds, or 2 minutes after the call left the microphone if a meeting app still plays something, such as a browser tab. Hereby then stops listening and files the call at once. A calendar event's end time does not end a call, so one that runs late or starts early is filed the same way. Its calendar event matters in one case: until it ends, a meeting app that only plays audio counts as being on a call, so one you only listen to is kept.

If the same call comes back within 7 minutes (the same meeting app, and no new calendar meeting), it records into the same transcript and is filed again when it ends: the done command runs a second time for the same session folder, and `resumed` in its `meta.json` counts how often that happened. A done command should update what it filed the first time. A different call, Stop, Pause, quitting, or the Mac going to sleep ends that wait.

Hereby runs `handoff/hereby-handoff.sh <session folder>`, which prints the path of that meeting's transcript once. Your agent reads the transcript and does the rest. To run something else, set `done_command` in the settings file. See `handoff/README.md`.

## Tests

The Swift tests need only the Command Line Tools. CI runs them, and the build script's tests, on a self-hosted Mac:

```sh
mac/scripts/test.sh
import/scripts/test.sh
```

The Python tests need [uv](https://docs.astral.sh/uv/), which is not part of the Command Line Tools. Install it with `brew install uv` or `curl -LsSf https://astral.sh/uv/install.sh | sh`. On first run it downloads Python 3.12, pytest and pytest-xdist, so it needs a network connection. Then:

```sh
mini/run_tests.sh                          # every test, in four processes
mini/run_tests.sh mini/tests/test_jobs.py  # only these, in one
```

The script uses `timeout` or `gtimeout` when one is installed and runs without a time limit when neither is.

## Upgrading from LiveMeetingListener

Releases up to v2.16 installed Hereby as `~/Applications/LiveMeetingListener.app` (its program `lml`), with its files in `~/Library/Application Support/LiveMeetingListener` and its logs in `~/Library/Logs/LiveMeetingListener`. The first update after that moves everything to Hereby's names by itself, with the app stopped and never during a call:

- the app becomes `~/Applications/Hereby.app`, and its program `hereby`;
- the meetings and other files move to `~/Library/Application Support/Hereby` (the old folder stays as a link to it), and the logs to `~/Library/Logs/Hereby`;
- the helpers become `hereby-mic` and `hereby-import`, and the LaunchAgents run them from there. Their labels stay `sh.hereby.recorder*`, and so does the app's bundle id, so the microphone, system audio and Screen Recording permissions carry over.

`mac/scripts/build-app.sh` does the same for an app built from a clone. The move refuses, changing nothing, if both the old and the new data folder exist; keep the one whose `sessions` folder holds your meetings and update again. If you use the iPhone importer, give `~/Library/Application Support/Hereby/bin/hereby-import` Full Disk Access again: macOS keeps that permission for the old path.

Settings are read from `~/.config/hereby/settings.toml`. Until that file exists, Hereby keeps reading `~/.config/hereby/recorder.toml`. An update replaces the mic helper but not the importer binaries, which read only `recorder.toml`, so rename the file only after running `~/Applications/Hereby.app/Contents/Resources/scripts/install.sh` (or `mac/scripts/install.sh` from a clone) and, if you use the importer, `import/scripts/install.sh` (it keeps the inbox folder and `--since` date its agents already have).

## License

MIT, see `LICENSE`. FluidAudio (Apache 2.0) and the speaker models (CC BY 4.0) are credited in `THIRD-PARTY-NOTICES.md`.
