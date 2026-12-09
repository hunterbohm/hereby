# Security policy

Hereby records meetings, so a security bug can expose what people said. Please report one privately, not in a public issue.

## Report a vulnerability

1. Open this repository's **Security** tab.
2. Choose **Report a vulnerability**. This is GitHub's private vulnerability reporting: only you and the maintainer see the report.
3. Say what an attacker can do, which part is affected (the Mac app, the iPhone importer, `handoff/`, `mini/`, or `bot/`), the Hereby version, your macOS version, and the steps to reproduce it.

Do not attach real transcripts, recordings, screenshots of a call, or anyone's name or address. Make up a short test meeting instead.

Please give the maintainer a chance to fix the bug before you publish it. The fix ships as a new release, and the advisory is published with it, crediting you unless you ask not to be named.

## Supported versions

Only the latest release gets security fixes. A downloaded app installs new releases by itself (see [Update it](README.md#update-it)); an app built from source must be rebuilt at the newest release tag.

| Version | Supported |
| --- | --- |
| Latest release | Yes |
| Any older release | No |
| Unreleased code on `main` or a branch | No |

## What counts

A security bug is something that lets another person, a meeting participant, a web page, or another app on the Mac:

- read or change transcripts, recordings, screen pictures, or settings it should not reach;
- make Hereby record when it should not, or keep audio or transcripts it should delete;
- run commands through Hereby, its helpers, or its update channel;
- install an update that is not a signed, notarized Hereby release.

Meeting text is untrusted input: a transcript that steers the agent you named in `agent_command` or `done_command` into running tools counts when Hereby's own handling makes it possible. Bugs in your own agent, in macOS, or in a service you connected (Hermes, a model gateway, Cloudflare, Deepgram) belong with that project.
