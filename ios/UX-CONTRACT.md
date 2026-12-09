# Hereby for iPhone: UX contract

## Scope

- Surface: Hereby's iPhone app. Home with Up next and search, the recording screen with live help, the task review, a
  recording's detail, a filed meeting, an approved review, and pairing and settings.
- Why this is meaningful UI/UX work: a new product surface with jobs the Mac cannot do: capture a conversation away
  from the desk, say yes to tasks from a notification, and carry the Mac's memory of every meeting into the room.
- Canonical product/domain sources: `mac/Sources/LMLPanel/` (the tally light), `hereby-review/web/` (the phone
  approval form and its answer contract), `hereby-cloud` (Hereby Relay routes).
- Evidence available: the shipped phone approval form and Mac panel, and their state tables.
- Assumptions still open: the Mac reads in-person sessions from Hereby Relay, sealed with the sync secret under kind
  `session` and the recording's id; the Mac shows the pairing code as a QR and as a link; a review answered on the
  phone leaves the inbox once the Mac picks it up; the Mac drops a brief for each meeting in its next 36 hours and a
  record of each meeting it files, and answers a live-help ask inside 8 seconds or this iPhone answers itself.

## JOBS

| Role | Trigger | Job | Outcome | Completion evidence | Failure cost |
|---|---|---|---|---|---|
| Owner, away from the desk | A conversation is about to start in a room, a car, a hallway | Capture it without managing a tool | Audio on the phone; notes, marks and transcript on the way to the Mac | The recording is in the list with a check, read aloud as "Sent to Mac" | A lost conversation cannot be recorded again |
| Owner, mid-conversation | Something was said that must not be lost | Flag the moment, or jot a rough line | A mark at that second; a note saved as typed | The mark count rises, a pin lands on the waveform and the button reads `Marked 12:04`; the note is there after a relaunch | The moment is buried in an hour of audio |
| Owner, after a meeting | A notification says a review is ready | Decide which proposed tasks to approve | The agent files exactly the approved tasks, as edited | `Sent` and the review leaves Home | Wrong tasks filed, or none, and the meeting's follow-ups drift |
| Owner, first run | Installed the app | Connect this iPhone to the Mac | Recordings sync and reviews arrive | The status dot on Home turns green; Settings reads `Paired with your Mac` | Recordings stay on the phone; no task alerts |
| Owner, later | Wants to recall what was said | Replay a recording, read its notes | Hears the audio, reads notes and marks | Playback runs | Minor |
| Owner, before a meeting | A meeting starts soon | Walk in knowing what matters and what is owed | Has read the Mac's brief and joined, or is recording | The card's brief was on screen; the recording carries the meeting's name and brief | Walks in cold; forgets a promise in front of the person it was made to |
| Owner, mid-conversation | Lost the thread, or needs a line | Get help without leaving the conversation | A short answer over the notes | The answer card, marked `On iPhone` when the Mac could not answer | Says the wrong number; misses a question that was asked |
| Owner, any time | "What did we decide about that?" | Find it across every meeting | The line, or an answer drawn from past meetings | A match with the words lit, or an answer card | Asks the same question twice; decides against an earlier decision |

The journey: the phone is the capture and approval end of a loop that the Mac and the owner's agent complete. Nothing
in the app requires pairing to record, because the first job cannot wait for setup.

## SCAN

Home, in the owner's words:

- Purpose: "Record a conversation. Say yes to my tasks."
- Current outcome/status: a dot beside the gear says this iPhone is paired and in sync. It grows a word only when
  something is wrong: `Not paired`, `Offline`, `Needs attention`.
- Needs attention: `Up next`, the meeting to walk into, then `Reviews`, with its count.
- Primary next action: `Record`, a red button in a ring, centered in a tray that grounds the bottom of the screen.
  A meeting on the card has its own way in: `Join` when it has a link, `Start` when it is in a room.

### Hierarchy

1. Must understand now: the next meeting and what is owed in it; reviews waiting; whether a recording failed to send.
2. Needed to decide: the meeting's time, people and brief; each review's meeting, date and task count; each earlier
   item's title, date and state.
3. Secondary actions: search or ask, pair, sync now, retry a send, delete a recording.
4. On-demand detail: the full brief, a filed meeting's summary and transcript, an approved review, marks, settings.

```
Hereby                                    ⌕  • ⚙
( Pair with your Mac …               Pair )   only while unpaired
Up next
( Design review                  in 12 min )   the soonest meeting, or the one picked below
( 2:00 PM · Dana, Sam · Studio B [2 owed] ⌄ )  amber only when something is owed
( Onboarding screens are the last piece…   )   two lines of the brief; a tap unfolds all of it
( [● Start]                                )   `Join` and `● Record` when the meeting has a link
( 2:30 PM  Customer kickoff                )   one line for what follows; a tap brings it up
Reviews 2
( Roadmap sync                [4 tasks]  > )   the count is an accent pill
( Today · Dana, Sam                        )
( Pricing check-in            [2 tasks]  > )
Earlier
( Roadmap sync                             )   a meeting the Mac filed
( Today · 30 min · Dana, Sam               )
( Vendor onboarding            ✓ Approved  )
( Site walkthrough                [↻ Retry] )   a recording; swipe left: Delete
( See all 12                             ⌄ )   five rows until asked

╭──────────────────────────────────────────╮
│                   (●)                    │   the tray
│                  Record                  │
╰──────────────────────────────────────────╯
```

### Density

The owner's review of the second build: it looks good, but there is too much text and too much empty screen. So every
screen follows three rules.

- One line until asked. A review's summary and each task are one line; a tap unfolds the rest in place. A recording
  shows its notes or its transcript, never both.
- A glyph where a state has one meaning. `Sent to Mac` is a check, `Waiting to send` an arrow, `On this iPhone` a
  phone. Each is still read aloud in words. A state that needs a reason keeps its words.
- Nothing twice. A recording the Mac has filed shows once in `Earlier`, as the meeting; the meeting links to its
  recording. A review approved here shows on its meeting, not as a second row. `Earlier` is five rows until asked.
- Help takes one row. Live help is a single row of chips above the tray, and `Ask…` turns that same row into the
  field. A meeting's brief is one line under the title until tapped. An answer is a card that can be put away.
- The bottom of a screen holds its instrument. Home and the recording screen end in the same tray. The recording
  screen's tray carries the clock and the room's sound, so the screen is a recorder with notes, not an empty page.
  Settings is only as tall as what it holds.

### Look

One sentence: quiet, exact and steady, like a notebook beside a studio tally light.

- Type: SF Pro only, in regular, medium and semibold. No serif, no rounded, no monospace. Timers and timestamps use
  SF Pro's tabular digits so they hold still. Sizes: 28 for `Hereby`, 24 for a screen's title, 20 for a title the
  owner types, 17 body, 15 metadata, 13 labels and chips. All follow Dynamic Type.
- Color: one neutral ramp (page, surface, three text roles: primary, secondary, tertiary), one blue accent, and three
  colors that only carry meaning: red while recording, green for done, amber for a warning. The accent marks approval
  (the check circles, the count of tasks waiting), a marked moment, and the one filled action. Nothing else. On Home
  the filled action is `Join`. A control that starts a recording carries the red dot instead: `Record`, `● Start`.
  Amber also marks what the owner owes someone in a meeting.
- Surfaces: every list and card is the same borderless surface, one step up from the page, with inset hairline
  dividers. Reading views (notes, transcript) sit flat on the page.
- Spacing: a 4 pt grid, a 20 pt side margin, 16 pt inside a surface, 28 pt between groups.
- Signature: the tally dot. Red and breathing while recording on the recording screen, the Lock Screen and the
  Dynamic Island; green or amber as the status dot on Home. Beside it, sound as rounded bars: scrolling live on the
  recording screen, and as the track to drag through on a recording. A mark is an accent bar with a pin above it.
- Motion: only what answers a tap or shows the microphone is live. It stops under Reduce Motion.

## PATHS

| Top job | Entry | Happy path | Important alternate/recovery path | Completion state |
|---|---|---|---|---|
| Record | `Record` on Home | The recording screen opens already recording. Type notes, tap `Mark`, tap `Stop & Send`. Back on Home the row shows a spinner, then a check | Microphone refused: the screen explains and offers `Open Settings`; nothing is recorded. No live transcript on this device: audio, notes and marks still record, and the Transcript tab says so. Unpaired: the button reads `Stop & Save` and the row shows a phone glyph. Offline or refused upload: the row shows `Retry`; every foreground and every sync retries. A call interrupts: the recording pauses and says so | The recording is on the phone, and its notes, marks and transcript are on Hereby Relay for the Mac |
| Mark a moment | `Mark`, the filled button in the tray at the bottom of the recording screen | One tap, a haptic, a pin on the waveform, `Marked 12:04` for two seconds | None. A mark has no failure | The mark count is one higher |
| Approve tasks | Notification tap, or a row under `Reviews` | Scan the task titles, tap a task's circle to drop or approve it, tap `Approve 4 tasks`, see `Sent` | Unfold the summary. Unfold a task to read why it was proposed, edit its title, add a note, set or clear a due date. Send fails: choices stay, a line above the button says why, the button retries. Review already answered or gone: say so and remove it | The review is gone from Home; the agent has the answer |
| Pair | The prompt on Home, the gear, or a `hereby://pair` link | Scan the code on the Mac. The sheet becomes Settings and reads `Paired with your Mac` | No camera, or camera refused: paste the link. Bad or expired code: one sentence naming the fix. Already paired: `Replace your Mac pairing?` asks first | The status dot is green; waiting recordings start sending |
| Recall | A recording row | Play, drag through the waveform, tap a mark or a transcript line to jump there, switch between `Notes` and `Transcript` | Audio missing: playback is disabled and says why. Delete asks first, from the detail or by swiping the row on Home | n/a |
| Walk in prepared | The `Up next` card on Home | Read two lines of the brief, tap to unfold the rest and what is owed, tap `Start` or `Join` | No calendar access yet: one line offers it, once. Refused: the card shows only meetings the Mac knows. A later meeting: tap its row to bring its brief up. A link and a wish to record: `● Record` beside `Join` | Recording under the meeting's name with its brief one tap away, or in the call |
| Get live help | A chip above the tray on the recording screen | Tap `What to say`, `Recap`, `Questions` or `Check`; the answer lands over the notes; swipe it up or tap `×` | `Ask…` turns the row into a field for a typed question. Mac unreachable or silent for 8 seconds: this iPhone answers, marked `On iPhone`. A new ask replaces the last | The answer was read and put away |
| Search and ask | The magnifying glass on Home | Type: matches appear as typed with the words lit; tap one to open it | Return, or `Ask past meetings`, asks the question itself; the answer sits above the matches. Nothing typed: everything remembered. `Cancel` returns to Home | The meeting, review or recording is open, or the answer was read |
| Recall a meeting | A row under `Earlier`, or a match | Read the summary, decisions, tasks and moments; switch to `Transcript` | A moment jumps to its place in the transcript. `Approved` opens what was approved; `Recording` opens the audio. No longer on this iPhone: says so | n/a |

### Comparable patterns

| Product or system | Same job | Pattern to reuse | Mismatch or risk |
|---|---|---|---|
| Apple Voice Memos | Record a room | One red button in a tray starts recording at once; the room's sound scrolls as bars while it records; a recording plays back on its waveform; the lock screen shows it is live | Its list is the whole app. Ours shares Home with reviews, so reviews go first |
| Granola (iPhone) | Notes over a live transcript | Rough notes are the main pane, the transcript is one tap away on a plain text tab, and nothing asks for attention while people talk | Granola rewrites notes with AI afterwards. Hereby sends them to the Mac as typed |
| Apple Reminders, Things | Triage a short list | A circle on the left is the decision; a row is one line until tapped, then its title edits in place with the note and due date under it | Their circle means done. Ours means approved, so every task starts filled and the button says how many will be approved |
| Hereby's phone approval form | Approve tasks | Its exact order and its answer contract: keep or drop, title, due, note, questions, notes | A web form with a `Keep / Drop` switch per task. The native screen uses check circles, the system date picker and haptics |
| Apple Wallet, Home (pairing) | Join a device to an account | A camera viewport first, a typed fallback second, one sentence of instruction | They pair over Bluetooth. Ours is a link, so pasting is a first-class path |

## STATES

Every control has a 44 pt target, a VoiceOver label, and follows Dynamic Type. Motion stops under Reduce Motion.

| Action or region | Trigger + immediate feedback | Selected/disabled/read-only | Loading/progress | Success + resulting state | Empty/no results | Validation/system/stale/offline/partial failure | Confirm/cancel/retry/undo | Accessible name/status |
|---|---|---|---|---|---|---|---|---|
| Status dot and gear (Home) | Tap opens Settings | n/a | A small spinner replaces the dot | Green dot, no word | `Not paired` and a hollow dot | `Offline` or `Needs attention` and an amber dot | Pull to refresh retries | "Hereby Relay, paired. Opens pairing and settings" |
| Reviews | Newest first. Tap a row pushes the review | n/a | Rows stay while a sync runs | A sent review leaves the list | Section hidden when nothing waits | A review that cannot be opened is skipped, not shown broken | n/a | "Roadmap sync, Today, 4 tasks" |
| Recordings | Tap a row pushes its detail. Swipe left shows `Delete` | n/a | A spinner, read as "Syncing" | A check, read as "Sent to Mac" | "Nothing recorded yet. The red button starts one." | An amber `Retry` pill retries that one. An arrow while it waits to send; a phone glyph, read as "On this iPhone", while unpaired | Delete asks first and says whether the Mac has a copy. No undo | "Coffee with Dana, Yesterday, 6 min" |
| Record | Tap opens the recording screen, already recording | Disabled never | n/a | The recording screen is up | n/a | Microphone refused: recovery panel on that screen | n/a | "Record. Starts recording at once" |
| Tally dot, timer and waveform | The dot breathes; the room's sound scrolls through the tray as bars, newest at the right | `Paused` or `Stopped` in words beside the clock; the dot and the bars go grey and hold still | Hollow dot and a row of dots until the first audio arrives | n/a | n/a | Interrupted by a call: pauses, timer holds | n/a | "Recording, 12 minutes 4 seconds" |
| Title field | Type; saved as typed | n/a | n/a | n/a | Placeholder is the default name, "In person, Dec 6 at 2:14 PM" | n/a | n/a | "Title" |
| Notes / Transcript tabs | Tap a word; a hairline slides under it | The one in view is primary, the other tertiary | n/a | n/a | n/a | n/a | n/a | "Notes, selected" |
| Notes | Type; a line that starts `- ` continues as a bullet; saved within a second. While the keyboard is up the tray folds to one row above it: clock, sound, Mark, Pause, and a key that hides the keyboard | n/a | n/a | n/a | "Rough notes. Hereby keeps the transcript." | "Couldn't save your notes" in red under the title | n/a | "Notes" |
| Transcript | Lines arrive with their time hanging in the margin; the unfinished line is dimmer | Read-only | "Listening" before the first line | n/a | n/a | "No live transcript on this device. The audio is still recording." | n/a | Each line reads its time and text |
| Pause / Resume (tray) | Tap: the dot goes grey and the timer holds | Disabled while starting and once stopped | n/a | n/a | n/a | Resume fails: says the microphone is busy. The audio file cannot be written: pauses and says so in red | n/a | "Pause recording" / "Resume recording" |
| Mark (tray) | Tap: haptic, `Marked 12:04` for two seconds, an accent pin on the waveform | Disabled while paused or stopped | n/a | Count rises | n/a | n/a | No undo. A stray mark costs nothing | "Mark this moment, 2 marked" |
| Stop & Send (tray, beside the clock) | Tap: haptic, the screen closes | `Stop & Save` while unpaired. Out of the folded row, so it cannot be hit while typing | n/a | Row on Home | n/a | Upload failure never blocks closing. Saving fails: the screen stays open, says why in red, Pause and Mark are off, and the button reads `Retry Save` | Stop cannot be undone. The recording is kept and can be deleted later | "Stop and send to your Mac" |
| Review summary | One row: `Summary`, the start of it in grey, and an arrow. Tap unfolds it in place | The arrow turns once open | n/a | n/a | Hidden when the meeting has no summary | n/a | n/a | "Summary", then its text. "Unfolds the summary" |
| Task circle | Tap: fills or empties at once, with a haptic, without unfolding the row | Filled with a check: approved. Hollow: dropped, title struck through and dimmed, and the row folds and stays folded | n/a | n/a | "No tasks came out of this meeting." | n/a | Tap again any time before sending | "Approved. Drop this task" / "Dropped. Approve this task" |
| Task row | One line: the title, its due date if it has one, a small glyph if it has a note. Tap unfolds why it was proposed, the note and the due date; one task is unfolded at a time | n/a | n/a | n/a | n/a | n/a | Tap the arrow to fold | "Send Dana the revised beta timeline, due Dec 8. Shows why, and its note and due date" |
| Task title | Unfolded: edit in place | Read-only while folded or dropped | n/a | n/a | n/a | A title cleared to nothing falls back to the proposed one | n/a | "Task title" |
| Task note | A field under an unfolded task | Folded, a small glyph says a note is there | n/a | n/a | "Note for your agent" | n/a | n/a | "Note for your agent" |
| Due chip | Under an unfolded task. Tap opens the system calendar | Shows the date when set, `Due date` when not. Folded, a set date shows at the end of the row | n/a | n/a | n/a | n/a | `Clear` removes the date | "Due December 12. Change" |
| Approve (review) | Tap: the button shows progress | Disabled while sending. Reads `Approve 4 tasks`, `Approve 3 of 4`, or `Send` when nothing is approved | Spinner in the button | Green check, `Sent` | n/a | "Couldn't send. Your choices are kept." above the button, which retries. Already answered elsewhere: `Already answered`. Picked up or removed: `Already handled`. Both remove the review | n/a | "Approve 3 of 4. 3 approved, 1 dropped" |
| Player (detail) | Tap play; tap or drag anywhere on the waveform. Elapsed on the left, time left on the right | Disabled when the audio is not on this iPhone, and says so | A row of dots until the audio has been read | What has played is lit; an accent bar and pin stand at each mark | n/a | n/a | n/a | "Position, 2 minutes 21 seconds", adjustable |
| Mark chips and transcript lines (detail) | Tap plays from that second. The chips sit inside the player | Disabled without audio | n/a | n/a | "No transcript was made for this recording." | n/a | n/a | "Mark at 52 seconds. Play from here" |
| Notes / Transcript (detail) | A segmented control shows one at a time: notes first when there are any | With no notes there is no control, only the transcript | n/a | n/a | n/a | n/a | n/a | "Notes, selected" |
| Sync state (detail) | At the end of the date line | n/a | `Syncing` | A check, read as "Sent to Mac" | n/a | "Not sent to your Mac." with the reason, and `Retry` | `Retry` sends again | "Retry sending to your Mac" |
| QR scanner | A code in view pairs at once, with a haptic | n/a | "Pairing" | Settings reads `Paired with your Mac` | No camera or refused: the paste field is the path, and it says so | "That isn't a Hereby pairing code." / "That code has expired or was already used. Show a new one on your Mac." in red | n/a | "Camera, scanning for a pairing code" |
| Sync now (Settings) | Tap syncs. It sits at the end of the pairing row | Replaced by the spinner while syncing | Spinner in the row | "Synced 3:12 PM" | n/a | `Offline` or `Needs attention` with the reason, in amber | n/a | "Sync now" |
| Review alerts (Settings) | `Turn on` asks the system | Refused earlier: the button becomes `Open Settings` | n/a | `On` | n/a | n/a | n/a | "Review alerts, off. Turn on" |
| Replace pairing | A pairing link arrives while paired: `Replace your Mac pairing?` | n/a | n/a | The new pairing replaces the old | n/a | A bad link says so in red under Hereby Relay | `Replace pairing` or `Cancel` | "Replace your Mac pairing?" |
| Unpair this iPhone | Tap asks first | n/a | n/a | Home reads `Not paired`; recordings stay | n/a | Offline: unpairs locally all the same | Confirm or cancel | "Unpair this iPhone" |
| Delete recording | Tap, or swipe the row on Home: asks first | n/a | n/a | Row removed | n/a | n/a | Confirm or cancel. No undo | "Delete recording" |
| Up next card | Tap unfolds the whole brief and what is owed | Not a button when the Mac sent no brief | n/a | n/a | Section hidden with no meeting in 36 hours. Never asked for the calendar: `Show upcoming meetings from Calendar`, `Allow` | Calendar refused: no prompt again; the Mac's meetings still show | n/a | "Design review, in 12 min, 2:00 PM, Dana, Sam, Studio B, You owe 2. Unfolds the brief" |
| Start / Join / Record (card) | `Start` and `Record` open the recording screen already recording, named for the meeting and carrying its brief. `Join` opens the meeting's link | `Join` only for an http or https link | n/a | The recording screen, or the meeting app | n/a | Microphone refused: recovery panel on that screen | n/a | "Start recording Design review. Starts recording at once" / "Join Customer kickoff" |
| Later row (Up next) | Tap brings that meeting up into the card | With more than one, the row shows `+2` and the first tap lists them | n/a | n/a | Hidden with one meeting | n/a | n/a | "2:30 PM, Customer kickoff. Shows its brief" |
| Earlier | Tap opens the meeting, the approved review or the recording. Recordings keep their sync glyph, `Retry` and swipe to delete | n/a | Rows stay while a sync runs | n/a | "Nothing recorded yet. The red button starts one." | Meetings did not arrive though reviews did: one amber line under the list; pull to refresh retries | `See all 12` / `Show fewer` | "Roadmap sync, Today, 30 min, Dana, Sam" |
| Search field (Home) | The magnifying glass swaps the header for the field and takes the keyboard; the Record tray steps aside | n/a | Matches follow the typing | Tap a match opens it; search is still there on the way back | Nothing typed: everything remembered. No match: only `Ask past meetings` | n/a | `Cancel` clears the search and any answer | "Search or ask past meetings. Return asks" |
| Ask past meetings | Return, or the row: the answer card appears above the matches | Hidden while the answer on screen is for the same words | `Thinking`, then the answer as it arrives, dimmer until whole | The answer, marked `On iPhone` when this iPhone gave it | n/a | Mac unreachable: this iPhone answers from its own memory | `×` puts the answer away | "Ask past meetings. Asks about beta date" |
| Brief (recording screen) | One line under the title: `Brief`, the start of it, what is owed. Tap unfolds it in place | Hidden when the recording was not started from a meeting with a brief | n/a | n/a | n/a | n/a | Tap again to fold | "Brief", then its first line. "Unfolds the brief" |
| Live help chips | Tap asks at once, with a haptic. A new ask replaces the one before | Hidden once the recording has stopped | `Thinking` in the card | The answer over the notes | n/a | Live help not wired: "Live help isn't available here." | n/a | "What to say. Suggests what to say next" |
| Ask… (recording screen) | The chip row becomes a field with the keyboard up; the tray folds as it does for notes | Send is dimmed with nothing typed | n/a | The answer card, headed with the question | n/a | n/a | `×`, or leaving the field empty, brings the chips back | "Ask a question" / "Question" / "Ask" |
| Answer card | Appears under the tabs, over the notes or transcript | n/a | `Thinking`; then text as it arrives, dimmer until whole | Primary text; `On iPhone` when the Mac did not answer | "No answer this time. Ask again in a moment." | A long answer scrolls inside the card. Still on its way when the recording stops: put away | `×`, swipe up, or VoiceOver's escape | The answer is announced when it arrives. "Dismiss" |
| Summary / Transcript (meeting) | A segmented control shows one at a time | With only one of them there is no control | Blank until the meeting is read from memory | n/a | "Your Mac hasn't filed notes for this meeting yet." | "This meeting is no longer on this iPhone." | n/a | "Summary, selected" |
| Tasks (meeting) | Read-only: a green check when done, a hollow ring when not, the due date at the end | Read-only | n/a | n/a | Section hidden with no tasks | n/a | n/a | "Send Dana the revised beta timeline, not done, due Dec 8" |
| Moments (meeting) | Tap shows that moment in the transcript | Not a button without a transcript | n/a | n/a | Section hidden with no moments | n/a | n/a | "Shows it in the transcript" |
| Approved / to review / Recording (meeting) | Chips under the title: open what was approved, the review still waiting, or the recording it came from | Each shows only when it exists on this iPhone | n/a | n/a | n/a | n/a | n/a | "Approved. Shows what you approved" |
| Approved review | Read-only: summary in one line, a filled circle for a task kept with its note and due date, a hollow circle and struck title for one dropped, the questions that were answered, the note sent | Read-only | n/a | n/a | "No tasks came out of this meeting." | "This review is no longer on this iPhone." | n/a | "Send Alex the signed order form, approved, due Today" |

Permission: one owner, one phone. Everything on the phone is the owner's to view, edit, send and delete.

## PROOF

- Prototype fidelity: the real app in the iOS Simulator, launched with `--demo` and `--demo-screen`.
- People and tasks: structured walkthrough by the builder of record, approve, pair, recall and each recovery state.
- Evidence level: internal concept proof.
- Artifact label: not client-validated.
- Observed failures, all fixed: the folder icon read as "Move" to VoiceOver; a recording in progress listed on Home
  with no name; the recording's clock started after the speech permission prompt, four seconds behind its audio; the
  newest review sat below an older one.
- The owner's review of the first build: good, but too many typefaces and too much chrome. The second pass set the
  whole app in SF Pro, replaced the `Keep / Drop` switches with check circles, moved Pause and Mark into one dock, and
  gave every list the same borderless surface. Failures seen and fixed in that pass: task text ran behind the floating
  send pill; a two-line task detail was cut to one; scrolled text showed through the status bar; the `Sent to Mac`
  check read as "Selected" to VoiceOver.
- The owner's review of the second build: looks good, but too much text and too much useless empty space. The third
  pass folded the review's summary and tasks to one line each, showed a recording's notes or transcript instead of
  both, turned status sentences into glyphs, gave Home and the recording screen a grounded tray with a live waveform,
  drew a recording's player as its waveform, and made Settings a sheet that hugs its four rows. Evidence for this
  pass so far: a clean build. Each `--demo-screen` is still to be looked at in the Simulator, light and dark.
- The fourth pass added the companion screens on the same grammar: `Up next` with the Mac's brief, `Earlier` in place
  of `Recordings`, search and Ask past meetings behind one magnifying glass, live help as one row of chips and one
  answer card on the recording screen, and read-only screens for a filed meeting and an approved review. Decisions
  made while building: `Ask…` takes the chip row's place instead of adding a row above it; the Record tray steps
  aside while searching, because the keyboard has its place; a recording the Mac has filed shows once, as the
  meeting. Evidence for this pass so far: a clean build. No screen of it has been looked at in the Simulator yet.
- A recording's waveform is read from its audio file. In `--demo` the audio is a synthetic hum, so the demo draws an
  invented conversation instead, on the recording screen and the player alike.
- Decision made while building: transcription is on-device or absent. Where the device cannot transcribe on its own,
  the Transcript tab says so and the audio, notes and marks still record. Audio never goes to a server.
- Accessibility checks: labels and Dynamic Type by construction; light and dark in the Simulator.
- Open risks: live transcription quality on a real device in a noisy room; background recording past an hour; APNs
  delivery end to end. None can be proven in the Simulator.
- Gate decision: pass for an internal build. Representative-user proof is owed before the App Store.
- Approver and date: the owner, pending.

## Visual/build handoff

- Approved design system/source: `HerebyApp/Theme.swift`. `Palette` holds the ramp, the accent and the three meaning
  colors; `Typo` the SF Pro scale; `Space` and `Radius` the grid. No screen sets a font design, a raw color or a
  border of its own.
- Required QA: each `--demo-screen` in light and dark; the largest Dynamic Type size on the review; VoiceOver order on
  Home and the review.
