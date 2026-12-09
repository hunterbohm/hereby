# Hereby

Hereby's Mac app, iPhone app, mini helpers, iPhone importer, and meeting bot live in this repo (`~/code/products/hereby`, private dev repo `hereby-private`, public copy `hereby`).

## Peer repos

| Local folder | Repo | What it is |
| --- | --- | --- |
| `~/code/products/hereby` | `hereby-private` (dev); `hereby` (clean public copy) | Hereby's Mac app (`mac/`), iPhone app (`ios/`), mini helpers (`mini/`), iPhone importer (`import/`), and meeting bot (`bot/`). |
| `~/code/products/hereby-review` | `hereby-review` | Agent setup prompt, phone approval form, and the no-AI script that files approved tasks. Goes public at launch. |
| `~/code/products/hereby-cloud` | `hereby-cloud` | Hereby Relay (paid encrypted mailbox), Stripe billing, site, and launch plan (`docs/plan.md`). Stays private. |

## Naming rules (strict)

- Always call this app **Hereby** when writing to the owner or in docs, or **"Hereby's Mac app"** when distinguishing it from Hereby Review or Hereby Relay.
- **Never** call it "the recorder", "Hereby Recorder", "recorder/", "lml", or "LiveMeetingListener" in chat or public docs. The app installs as `~/Applications/Hereby.app` (program `hereby`), keeps its files in `~/Library/Application Support/Hereby` and its logs in `~/Library/Logs/Hereby`, and its helpers are `hereby-mic` and `hereby-import`.
- Legacy identifiers that stay on purpose: the bundle id and LaunchAgent labels `sh.hereby.recorder*` (macOS keys permissions to the bundle id), the local signing identity "LiveMeetingListener Local Signing" and its folder `~/.config/live-meeting/signing` (source builds' permissions are keyed to it), the Swift module names (`LMLCore`, `LMLPanel`) and `LML_*` environment variables, and the `recorder.toml` fallback. The old names otherwise appear only in `mac/scripts/migrate-names.sh`, `install-app.sh` and their tests, which move installs from before the rename.
- The public `hereby` repo is a clean-history copy of this repo. Never add it as a remote or push private history to it; update it only from a scanned snapshot of `main`.
- Personal settings live in `~/.config/hereby/settings.toml` (or, on an install from before the rename, `recorder.toml`), outside every repo. Tracked files never hold personal values, real emails, or client names (`mini/tests/test_no_personal.py` enforces this).
- Make worktrees under `~/code/.worktrees/hereby-private/`.
