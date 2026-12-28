# Hereby for iPhone

Hereby's iPhone app records a conversation in person, takes rough notes and marks beside a live transcript, and lets
the owner say yes to the tasks a meeting produced. Notes, marks, transcripts and answers are sealed on the phone and
travel through Hereby Relay to the Mac. The audio stays on the phone.

`UX-CONTRACT.md` says what each screen is for and how every state behaves. Read it before changing a screen.

## Layout

| Path | What it is |
| --- | --- |
| `HerebyCore/` | Swift package: the sealed box, the wire models, the Hereby Relay client, the recording store, the Keychain. Builds and tests on a Mac. |
| `HerebyApp/` | The SwiftUI app. `AppStore` holds the state; each screen is one file. |
| `HerebyLiveActivity/` | The Lock Screen and Dynamic Island view of a live recording. |
| `Shared/` | Types both targets compile. |
| `project.yml` | The XcodeGen project. `Hereby.xcodeproj` is generated and not tracked. |

## Build and test

CI runs the first line's tests when `HerebyCore` changes. Nothing in CI builds the app.

```sh
swift test --package-path ios/HerebyCore
cd ios && xcodegen generate
xcodebuild -project Hereby.xcodeproj -scheme Hereby -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

To run on an iPhone, sign with your own Apple team: set `HEREBY_TEAM_ID` to your Team ID (Xcode › Settings › Accounts,
or developer.apple.com › Membership) before `xcodegen generate`. A Simulator build needs no team.

```sh
HEREBY_TEAM_ID=ABCDE12345 xcodegen generate
```

`HerebyCore` seals exactly what `hereby-review/web/box.mjs` seals. The tests open boxes that file made. To also have
`hereby-review`'s own reader accept an answer sealed here, build that repo and point the tests at it:

```sh
HEREBY_REVIEW_REPO=/path/to/hereby-review swift test --package-path ios/HerebyCore
```

## See every screen without a Mac

Launch with `--demo` for invented reviews and recordings, a relay that lives in memory, and a recording screen that plays a
script instead of listening. Nothing in the demo runs unless that argument is passed.

| Argument | Shows |
| --- | --- |
| `--demo` | Home, paired, with two reviews and two recordings |
| `--demo --demo-screen review` | A review, ready to approve |
| `--demo --demo-screen recorder` | The recording screen, twelve minutes in |
| `--demo --demo-screen detail` | A past recording with playable audio |
| `--demo --demo-screen settings` | Settings for a paired iPhone |
| `--demo --demo-unpaired` | Home and pairing before this iPhone is paired |

## What a Simulator cannot prove

- Live transcription. It runs only where the device can transcribe on its own, which a Simulator cannot. Hereby never
  sends audio to a server to transcribe it; without on-device recognition the recording has audio, notes and marks.
- Push notifications. `aps-environment` is `development`; a real device and Hereby Relay's APNs key are needed.
- Recording for an hour in the background, and a phone call arriving mid-recording.
