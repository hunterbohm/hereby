# Install hereby-import on your Mac

These steps start automatic imports of iPhone call recordings and of files dropped into a folder. Install only after your mini (the server running `mini/`) serves `live-meeting-receive` and `live-meeting-done`, because both agents run with `--push`.

Requires Hereby's Mac app to download on-device speech assets. `hereby-import` transcribes calls without Apple's transcript, and audio files, with the same on-device speech model, and it does not download the model itself. Until Hereby's Mac app has downloaded them, those recordings fail with `speech assets not installed` and are tried again on the next run.

The phone agent runs when the Notes database changes, every 15 minutes, and at login. The inbox agent runs when the inbox folder changes, every 15 minutes, and at login. Both write one line per handled recording to `~/Library/Logs/Hereby/import-*.log`.

1. From the repository folder, build and place the binary and the agents:

   ```bash
   import/scripts/install.sh
   ```

   The script builds a release binary into `~/Library/Application Support/Hereby/bin/hereby-import`, creates the inbox, and writes both agents to `~/Library/LaunchAgents`. It prints the `launchctl` commands and starts nothing.

   - To import calls recorded before today, set `LML_IMPORT_SINCE=YYYY-MM-DD`.
   - To use another inbox, set `LML_IMPORT_INBOX`. The default is `iCloud Drive/Meeting Inbox`, which the iPhone Files app can save to.

2. Give the binary Full Disk Access in **System Settings > Privacy & Security > Full Disk Access**. It needs this to read the Notes group container and iCloud Drive. The binary is signed with Hereby's certificate, so a rebuild keeps the grant.

3. Start the agents with the two `launchctl bootstrap` commands that the script printed.

To reinstall, run the script again. It keeps the installed `--since` date and inbox, and stops without changing anything if it cannot read an installed agent. Then stop the running agents before you start them again, because `launchctl bootstrap` fails for an agent that is already loaded:

```bash
launchctl bootout gui/$(id -u)/sh.hereby.recorder.import.phone
launchctl bootout gui/$(id -u)/sh.hereby.recorder.import.inbox
```

Then run the two `launchctl bootstrap` commands the script printed.

To stop the agents, run `launchctl bootout gui/$(id -u)/sh.hereby.recorder.import.phone` and `launchctl bootout gui/$(id -u)/sh.hereby.recorder.import.inbox`.
